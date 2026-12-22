// SPDX-License-Identifier: AGPL-3.0-only
import CoreImage
import Darwin
import Foundation
import Network
import Security
import SwiftUI
import UIKit

/// 本机无线传输（0.6.6 批次 2）：局域网 HTTP + WebDAV 子集服务。
/// 自写轻量实现（Network 框架 TCP）：GET/HEAD/PUT/DELETE/PROPFIND/OPTIONS，
/// 支持 Content-Length 与 chunked 上传、Range 断点下载、Expect: 100-continue。
/// 只暴露文件工作台的四个目录（工作台导入可写，存档原包只读不删），
/// 账号材料、配对文件、钥匙串一律不在暴露范围内。
/// 认证：HTTP Basic，用户名任意、密码 = 访问码（随机生成、可刷新）。
/// 默认关闭；开启后同局域网可见，HTTP 明文只适合可信局域网，用完即关。
/// App 切后台会被系统挂起，传输期间保持 App 在前台（开启时防自动锁屏）。

struct DAVFolder {
    var name: String
    var dir: URL
    var writable: Bool
    var deletable: Bool
}

enum DAVFolders {
    static var all: [DAVFolder] {
        [
            DAVFolder(name: "工作台导入", dir: SKDirs.workbench,
                      writable: true, deletable: true),
            DAVFolder(name: "软件源下载", dir: SKDirs.sourceDownloads,
                      writable: false, deletable: true),
            DAVFolder(name: "存档原包", dir: SKDirs.archiveIPAs,
                      writable: false, deletable: false),
            DAVFolder(name: "已签导出", dir: SKDirs.exports,
                      writable: false, deletable: true),
        ]
    }
    static func folder(named name: String) -> DAVFolder? {
        all.first { $0.name == name }
    }
}

struct DAVLogEntry: Identifiable {
    var id = UUID()
    var time = Date()
    var text: String
    var ok: Bool
}

/// 访问码存放（#41）：进钥匙串（ThisDeviceOnly），不再存
/// UserDefaults。内存里留一份线程安全缓存供连接队列读，
/// 刷新时先写钥匙串成功才换缓存，失败保留旧码。
enum LocalDAVCodeStore {
    private static let service = "com.iosjs520.signkeeper.localdav"
    private static let account = "access-code"
    private static let lock = NSLock()
    private static var cached = ""

    static var current: String {
        lock.lock(); defer { lock.unlock() }
        return cached
    }
    static func setCached(_ code: String) {
        lock.lock(); cached = code; lock.unlock()
    }

    static func loadFromKeychain() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item)
                == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// 返回 nil = 成功，否则系统错误码。
    @discardableResult
    static func saveToKeychain(_ code: String) -> OSStatus? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(code.utf8),
            kSecAttrAccessible as String:
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let update = SecItemUpdate(query as CFDictionary,
                                   attributes as CFDictionary)
        if update == errSecSuccess { return nil }
        if update != errSecItemNotFound { return update }
        var add = query
        for (key, value) in attributes { add[key] = value }
        let added = SecItemAdd(add as CFDictionary, nil)
        return added == errSecSuccess ? nil : added
    }
}

/// 服务器代次（#24/#41）：每次 start/stop/刷新访问码递增，
/// listener 回调与连接落盘前核对，旧代次一律作废。
final class LocalDAVGeneration: @unchecked Sendable {
    /// 连接代次：stop/刷新访问码递增，作废在途连接落盘资格。
    static let shared = LocalDAVGeneration()
    /// Listener 代次：只在 start/stop 递增。刷新访问码不能
    /// 动它，否则新连接会被误拒（listener 还在跑）。
    static let listener = LocalDAVGeneration()
    private let lock = NSLock()
    private var value = 0
    func bump() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
    var current: Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
    func isCurrent(_ generation: Int) -> Bool {
        current == generation
    }
}

/// 传输计数（#25）：token exactly-once。开始登记 token、
/// 结束凭 token 注销，重复结束/乱序结束都不虚增虚减；
/// 发布带序号，主线程只认最新序号，旧快照不覆盖新值。
final class LocalDAVTransferCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: Set<UUID> = []
    private var sequence = 0
    func begin() -> (token: UUID, sequence: Int, count: Int) {
        lock.lock(); defer { lock.unlock() }
        let token = UUID()
        tokens.insert(token)
        sequence += 1
        return (token, sequence, tokens.count)
    }
    func end(_ token: UUID) -> (sequence: Int, count: Int)? {
        lock.lock(); defer { lock.unlock() }
        guard tokens.remove(token) != nil else { return nil }
        sequence += 1
        return (sequence, tokens.count)
    }
    func reset() -> (sequence: Int, count: Int) {
        lock.lock(); defer { lock.unlock() }
        tokens = []
        sequence += 1
        return (sequence, 0)
    }
}

/// 认证失败限速（#41）：按来源 IP 记失败，60 秒内失败
/// 5 次锁定 60 秒（回 429），失败响应逐次延迟，
/// 挡局域网内在线猜访问码。成功即清该 IP 记录。
final class LocalDAVAuthLimiter: @unchecked Sendable {
    static let shared = LocalDAVAuthLimiter()
    private let lock = NSLock()
    private var failures: [String: [Date]] = [:]
    private var lockedUntil: [String: Date] = [:]

    /// 返回还需等待的秒数（0 = 没锁定）。
    func lockoutRemaining(ip: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        guard let until = lockedUntil[ip] else { return 0 }
        let remaining = until.timeIntervalSinceNow
        if remaining <= 0 {
            lockedUntil[ip] = nil
            failures[ip] = nil
            return 0
        }
        return Int(remaining.rounded(.up))
    }

    /// 记录一次失败，返回本次响应应延迟的秒数。
    func recordFailure(ip: String) -> Double {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        var list = (failures[ip] ?? []).filter {
            now.timeIntervalSince($0) < 60
        }
        list.append(now)
        failures[ip] = list
        if list.count >= 5 {
            lockedUntil[ip] = now.addingTimeInterval(60)
        }
        return min(2.0, Double(list.count) * 0.5)
    }

    func recordSuccess(ip: String) {
        lock.lock()
        failures[ip] = nil
        lockedUntil[ip] = nil
        lock.unlock()
    }
}

@MainActor
final class LocalDAVServer: ObservableObject {
    static let shared = LocalDAVServer()
    static let port: UInt16 = 18080
    private static let codeKey = "dav.local.code.v1"

    @Published private(set) var isRunning = false
    @Published private(set) var accessCode: String
    @Published private(set) var lanAddress: String?
    @Published private(set) var logs: [DAVLogEntry] = []
    @Published private(set) var lastError: String?
    @Published private(set) var activeTransfers = 0

    private var listener: NWListener?
    /// 当前 listener 代次（#24），回调只处理这一代。
    private var listenerGeneration = 0
    nonisolated fileprivate let connectionBox = DAVConnectionBox()
    nonisolated fileprivate let transferCounter = LocalDAVTransferCounter()
    private var lastAppliedTransferSequence = 0
    private let queue = DispatchQueue(label: "sk.localdav", qos: .userInitiated)

    private init() {
        // #41：访问码进钥匙串。优先读钥匙串；旧版 UserDefaults
        // 里的码迁移进钥匙串后删 UD（迁移失败保留 UD 兜底，
        // 下次启动再试）；都没有才生成新码。
        if let saved = LocalDAVCodeStore.loadFromKeychain(),
           saved.count >= 6 {
            accessCode = saved
            UserDefaults.standard.removeObject(forKey: Self.codeKey)
        } else if let legacy = UserDefaults.standard.string(
                      forKey: Self.codeKey), legacy.count >= 6 {
            accessCode = legacy
            if LocalDAVCodeStore.saveToKeychain(legacy) == nil {
                UserDefaults.standard.removeObject(forKey: Self.codeKey)
            }
        } else {
            accessCode = Self.makeCode()
            if LocalDAVCodeStore.saveToKeychain(accessCode) != nil {
                lastError = "访问码没能存进钥匙串，本次打开可用，重启 App 会换新码。"
            }
        }
        LocalDAVCodeStore.setCached(accessCode)
        lanAddress = Self.lanIPv4()
    }

    /// 连接处理在后台队列读当前访问码（刷新后新连接立即用新码）。
    nonisolated static func currentCode() -> String {
        LocalDAVCodeStore.current
    }

    private static func makeCode() -> String {
        // #41：新码 12 位（31 字符字母表，约 59 bit），
        // 旧 8 位码迁移保留、刷新后换长码。
        let alphabet = Array("ABCDEFGHJKMNPQRSTUVWXYZ23456789")
        var bytes = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }

    func regenerateCode() {
        let newCode = Self.makeCode()
        // 先写钥匙串，成功才换码断连接；失败保留旧码如实报错
        if let status = LocalDAVCodeStore.saveToKeychain(newCode) {
            lastError = "新访问码没能存进钥匙串（系统错误 \(status)），旧码保留未换。解锁手机后重试。"
            addLog(lastError ?? "刷新访问码失败", ok: false)
            return
        }
        UserDefaults.standard.removeObject(forKey: Self.codeKey)
        // 代次递增：在途连接落盘前查代次，旧码连接写不进文件
        _ = LocalDAVGeneration.shared.bump()
        connectionBox.cancelAll()  // 旧码已授权的在途连接一并断开
        resetTransfers()
        accessCode = newCode
        LocalDAVCodeStore.setCached(newCode)
        addLog("访问码已刷新，旧码立即失效（已打开的电脑页面要重新输）", ok: true)
        SharedLog.add("无线传输", "访问码已刷新")
    }

    var browserURLText: String {
        "http://\(lanAddress ?? "手机局域网IP"):\(Self.port)/"
    }
    var davURLText: String {
        "http://\(lanAddress ?? "手机局域网IP"):\(Self.port)/dav/"
    }
    /// 二维码内容带账号密码，扫码打开浏览器免输（仅本机页面展示）。
    var qrURLText: String? {
        guard let lanAddress else { return nil }
        return "http://sk:\(accessCode)@\(lanAddress):\(Self.port)/"
    }

    func start() {
        guard !isRunning, listener == nil else { return }
        lastError = nil
        lanAddress = Self.lanIPv4()
        // #24：每次 start 新代次，handler 捕获它；快速
        // 启→停→启时旧 listener 的迟到回调验不过代次，
        // 不改新服务器状态、不清新 listener 引用。
        let generation = LocalDAVGeneration.listener.bump()
        listenerGeneration = generation
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(
                using: params, on: NWEndpoint.Port(rawValue: Self.port)!)
            self.listener = listener
            listener.newConnectionHandler = { [weak self] connection in
                guard let self,
                      LocalDAVGeneration.listener.isCurrent(generation)
                else { connection.cancel(); return }
                let handler = DAVConnection(
                    connection: connection, server: self,
                    generation: LocalDAVGeneration.shared.current)
                self.connectionBox.retain(handler)
                handler.start()
            }
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self,
                          self.listenerGeneration == generation,
                          self.listener === listener else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.lanAddress = Self.lanIPv4()
                        UIApplication.shared.isIdleTimerDisabled = true
                        self.addLog("服务已开启：\(self.davURLText)", ok: true)
                        SharedLog.add("无线传输",
                                      "局域网服务开启，端口 \(Self.port)")
                    case .failed(let error):
                        self.isRunning = false
                        self.listener = nil
                        UIApplication.shared.isIdleTimerDisabled = false
                        self.lastError = "开启失败：\(error.localizedDescription)。端口可能被占用，或本地网络权限没允许（系统设置 → 隐私与安全性 → 本地网络 里允许续签管家），处理后重试。"
                        self.addLog(self.lastError ?? "开启失败", ok: false)
                        SharedLog.add("无线传输", self.lastError ?? "开启失败")
                    case .cancelled:
                        self.isRunning = false
                        self.listener = nil
                        UIApplication.shared.isIdleTimerDisabled = false
                    default:
                        break
                    }
                }
            }
            listener.start(queue: queue)
        } catch {
            listener = nil
            lastError = "开启失败：\(error.localizedDescription)"
            addLog(lastError ?? "开启失败", ok: false)
        }
    }

    func stop() {
        // 停止要彻底：先递增代次作废在途连接的落盘资格，
        // 再关监听、断开所有已建立连接，否则电脑端已打开的
        // 页面/进行中的传输还能继续访问、PUT 还能落盘（#41）。
        _ = LocalDAVGeneration.shared.bump()
        listenerGeneration = LocalDAVGeneration.listener.bump()
        connectionBox.cancelAll()
        resetTransfers()
        listener?.cancel()
        listener = nil
        isRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
        addLog("服务已关闭", ok: true)
        SharedLog.add("无线传输", "局域网服务关闭")
    }

    func refreshAddress() {
        lanAddress = Self.lanIPv4()
    }

    func clearLogs() { logs = [] }

    // 连接回调（后台队列调用，内部跳主线程）
    nonisolated func noteLog(_ text: String, ok: Bool) {
        Task { @MainActor in self.addLog(text, ok: ok) }
    }
    /// #25：开始传输登记 token，结束凭 token 注销，
    /// exactly-once；发布带序号防乱序覆盖。
    nonisolated func transferBegan() -> UUID {
        let begun = transferCounter.begin()
        publishTransferCount(sequence: begun.sequence, count: begun.count)
        return begun.token
    }
    nonisolated func transferEnded(_ token: UUID?) {
        guard let token, let ended = transferCounter.end(token)
        else { return }
        publishTransferCount(sequence: ended.sequence, count: ended.count)
    }
    private nonisolated func publishTransferCount(sequence: Int, count: Int) {
        Task { @MainActor in
            guard sequence > self.lastAppliedTransferSequence else {
                return
            }
            self.lastAppliedTransferSequence = sequence
            self.activeTransfers = count
        }
    }
    private func resetTransfers() {
        let reset = transferCounter.reset()
        lastAppliedTransferSequence = reset.sequence
        activeTransfers = 0
    }
    nonisolated func filesChanged() {
        Task { @MainActor in WorkbenchStore.shared.refresh() }
    }

    private func addLog(_ text: String, ok: Bool) {
        logs.insert(DAVLogEntry(text: text, ok: ok), at: 0)
        if logs.count > 100 { logs = Array(logs.prefix(100)) }
    }

    /// 局域网 IPv4：优先 en0（Wi-Fi），其次其它非回环 IPv4。
    static func lanIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let interface = current.pointee
            if let addr = interface.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                               &host, socklen_t(host.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if name == "en0" { return ip }
                    if fallback == nil, !ip.hasPrefix("127."),
                       !ip.hasPrefix("169.254.") {
                        fallback = ip
                    }
                }
            }
            cursor = interface.ifa_next
        }
        return fallback
    }
}

// MARK: - 单连接处理

/// 连接处理器保活（NWConnection 不持有 handler，不保活会被释放断连）。
private final class DAVConnectionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [ObjectIdentifier: DAVConnection] = [:]
    func retain(_ handler: DAVConnection) {
        lock.lock(); handlers[ObjectIdentifier(handler)] = handler; lock.unlock()
    }
    func release(_ handler: DAVConnection) {
        lock.lock(); handlers[ObjectIdentifier(handler)] = nil; lock.unlock()
    }
    func cancelAll() {
        lock.lock(); let all = Array(handlers.values); handlers = [:]; lock.unlock()
        all.forEach { $0.cancelFromServer() }
    }
}

private final class DAVConnection {
    private let connection: NWConnection
    private weak var server: LocalDAVServer?
    /// 接入时的服务器代次（#41）：停止/刷新访问码后代次变化，
    /// 本连接的 PUT 落盘/DELETE 在执行前会被拒绝。
    private let generation: Int
    private var buffer = Data()
    private var request: DAVRequest?
    private var bodySink: BodySink?
    private var finished = false
    /// 传输计数 token（#25 exactly-once），PUT/GET 各一份。
    private var putTransferToken: UUID?
    private var getTransferToken: UUID?

    init(connection: NWConnection, server: LocalDAVServer,
         generation: Int) {
        self.connection = connection
        self.server = server
        self.generation = generation
    }

    private var generationIsCurrent: Bool {
        LocalDAVGeneration.shared.isCurrent(generation)
    }

    private var remoteIP: String {
        if case .hostPort(let host, _) = connection.endpoint {
            return "\(host)"
        }
        return "局域网设备"
    }

    func start() {
        connection.start(queue: DispatchQueue(
            label: "sk.localdav.conn", qos: .userInitiated))
        receive()
    }

    /// 服务关闭时由服务器主动断开（进行中的上传半成品由 abortBody 清理）。
    func cancelFromServer() {
        finished = true
        abortBody()
        connection.cancel()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1,
                           maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let data, !data.isEmpty {
                self.feed(data)
            }
            if self.finished { return }
            if isComplete || error != nil {
                self.abortBody()
                self.close()
                return
            }
            self.receive()
        }
    }

    private func feed(_ data: Data) {
        if let sink = bodySink {
            sink.feed(data)
            if sink.isDone { finishBody() }
            return
        }
        buffer.append(data)
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > 65_536 {
                respond(status: 431, text: "请求头过大")
            }
            return
        }
        let headerData = buffer.subdata(in: buffer.startIndex..<headerEnd.lowerBound)
        let rest = buffer.subdata(in: headerEnd.upperBound..<buffer.endIndex)
        buffer = Data()
        guard let parsed = DAVRequest.parse(headerData) else {
            respond(status: 400, text: "请求格式不对")
            return
        }
        request = parsed
        handle(parsed, initialBody: rest)
    }

    private func handle(_ req: DAVRequest, initialBody: Data) {
        // OPTIONS 不带认证也回能力声明（部分客户端先探活），不暴露任何文件信息
        if req.method == "OPTIONS" {
            respond(status: 200, headers: [
                "DAV": "1",
                "Allow": "OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND",
            ], body: Data())
            return
        }
        // #41：代次已作废（服务已停/访问码已刷新）的连接
        // 不再处理任何请求
        guard generationIsCurrent else {
            respond(status: 503, text: "服务已关闭或访问码已刷新，重新连接。")
            return
        }
        // #41 失败限速：锁定中直接 429，失败响应逐次延迟
        let lockout = LocalDAVAuthLimiter.shared.lockoutRemaining(
            ip: remoteIP)
        if lockout > 0 {
            server?.noteLog(
                "认证被限速（\(remoteIP)）：失败太多次，\(lockout) 秒后再试",
                ok: false)
            respond(status: 429, headers: [
                "Retry-After": "\(lockout)",
            ], text: "访问码输错太多次，\(lockout) 秒后再试。")
            return
        }
        guard isAuthorized(req) else {
            let delay = LocalDAVAuthLimiter.shared.recordFailure(
                ip: remoteIP)
            server?.noteLog("认证失败（\(remoteIP)）：访问码不对", ok: false)
            respondDelayed(status: 401, headers: [
                "WWW-Authenticate": "Basic realm=\"SignKeeper\"",
            ], text: "需要访问码：用户名任意，密码填手机上显示的访问码。",
                           delay: delay)
            return
        }
        LocalDAVAuthLimiter.shared.recordSuccess(ip: remoteIP)
        if req.headers["expect"]?.lowercased() == "100-continue" {
            connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
                            completion: .contentProcessed { _ in })
        }
        switch req.method {
        case "PUT":
            beginPut(req, initialBody: initialBody)
        case "GET", "HEAD", "DELETE", "PROPFIND":
            // 这些方法请求体很小（PROPFIND 的 XML），读完再处理
            let sink = BodySink.discard(
                contentLength: req.contentLength,
                chunked: req.isChunked, cap: 1_048_576)
            bodySink = sink
            sink.feed(initialBody)
            if sink.isDone { finishBody() }
        default:
            respond(status: 405, headers: [
                "Allow": "OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND",
            ], text: "不支持这个操作（\(req.method)）。本服务支持浏览、下载、上传、删除；建文件夹/改名/移动请在手机文件工作台里做。")
        }
    }

    private func isAuthorized(_ req: DAVRequest) -> Bool {
        guard let auth = req.headers["authorization"],
              auth.lowercased().hasPrefix("basic "),
              let decoded = Data(base64Encoded:
                    String(auth.dropFirst(6)).trimmingCharacters(in: .whitespaces)),
              let text = String(data: decoded, encoding: .utf8),
              let colon = text.firstIndex(of: ":") else { return false }
        let password = String(text[text.index(after: colon)...])
        let code = LocalDAVServer.currentCode()
        guard !code.isEmpty else { return false }
        // 常量时间比较，不给逐字符猜测留时序信号
        let a = Array(password.utf8)
        let b = Array(code.utf8)
        var diff = a.count ^ b.count
        for i in 0..<max(a.count, b.count) {
            let x: UInt8 = i < a.count ? a[i] : 0
            let y: UInt8 = i < b.count ? b[i] : 0
            diff |= Int(x ^ y)
        }
        return diff == 0
    }

    // MARK: PUT 上传（流式落盘，大 IPA 不进内存）

    private func beginPut(_ req: DAVRequest, initialBody: Data) {
        guard let target = DAVTarget.parse(req.path) else {
            respond(status: 404, text: "路径不对。上传到 /dav/工作台导入/文件名，或直接 /dav/文件名。")
            return
        }
        let folder: DAVFolder
        let fileName: String
        switch target {
        case .rootFile(let name):
            folder = DAVFolders.all[0]
            fileName = name
        case .file(let f, let name):
            folder = f
            fileName = name
        default:
            respond(status: 403, text: "不能往这里传文件。只能上传到「工作台导入」文件夹。")
            return
        }
        guard folder.writable else {
            respond(status: 403, text: "「\(folder.name)」是只读的，只能下载。上传请传到「工作台导入」。")
            return
        }
        guard req.isChunked || (req.contentLength ?? 0) > 0 else {
            // 无长度又非 chunked 的 PUT 会生成空文件覆盖同名文件，拒绝
            respond(status: 411, text: "上传缺少文件长度，已拒绝（避免空文件覆盖）。换浏览器/访达重传。")
            return
        }
        guard Self.isSafeFileName(fileName) else {
            respond(status: 400, text: "文件名不合法（不能含路径分隔符、不能以点开头）。改个名再传。")
            return
        }
        let temp = SKDirs.staging.appendingPathComponent(
            "dav-\(UUID().uuidString).part")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: temp) else {
            respond(status: 500, text: "手机上创建临时文件失败，检查剩余存储。")
            return
        }
        // #12：.part 登记活跃，TempCleaner 不许中途删
        TempCleaner.registerActive(temp)
        let sink = BodySink.file(
            handle: handle, tempURL: temp,
            contentLength: req.contentLength, chunked: req.isChunked)
        sink.putFolder = folder
        sink.putFileName = fileName
        bodySink = sink
        putTransferToken = server?.transferBegan()
        sink.feed(initialBody)
        if sink.isDone { finishBody() }
    }

    private func finishBody() {
        guard let req = request, let sink = bodySink else { return }
        bodySink = nil
        if sink.failed {
            abortSink(sink)
            respond(status: 400, text: "上传数据不完整或格式不对，已丢弃。重新传一次。")
            return
        }
        switch req.method {
        case "PUT":
            finishPut(sink)
        case "GET", "HEAD":
            handleGet(req, headOnly: req.method == "HEAD")
        case "DELETE":
            handleDelete(req)
        case "PROPFIND":
            handlePropfind(req)
        default:
            respond(status: 405, text: "不支持这个操作。")
        }
    }

    private func finishPut(_ sink: BodySink) {
        guard let folder = sink.putFolder, let name = sink.putFileName,
              let temp = sink.tempURL else {
            abortSink(sink)
            respond(status: 500, text: "上传处理出错，已丢弃。")
            return
        }
        sink.closeHandle()
        // #41：落盘前查代次——服务已停/访问码已刷新时，
        // 已接收完的 PUT 也不许写进工作台
        guard generationIsCurrent, !finished else {
            TempCleaner.unregisterActive(temp)
            try? FileManager.default.removeItem(at: temp)
            server?.transferEnded(putTransferToken)
            putTransferToken = nil
            server?.noteLog("上传被拒绝 \(name)：服务已关闭或访问码已刷新，未保存",
                            ok: false)
            respond(status: 503, text: "服务已关闭或访问码已刷新，文件未保存。重新连接后再传。")
            return
        }
        TempCleaner.unregisterActive(temp)
        let dest = folder.dir.appendingPathComponent(name)
        let existed = FileManager.default.fileExists(atPath: dest.path)
        do {
            if existed { try FileManager.default.removeItem(at: dest) }
            try FileManager.default.moveItem(at: temp, to: dest)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            server?.transferEnded(putTransferToken)
            putTransferToken = nil
            server?.noteLog("上传保存失败 \(name)：\(error.localizedDescription)",
                            ok: false)
            respond(status: 500,
                    text: "保存失败：\(error.localizedDescription)。检查手机剩余存储。")
            return
        }
        server?.transferEnded(putTransferToken)
        putTransferToken = nil
        server?.filesChanged()
        server?.noteLog(
            "已接收 \(name)（\(Self.sizeText(sink.receivedBytes))，来自 \(remoteIP)\(existed ? "，覆盖同名文件" : "")）→ 工作台导入",
            ok: true)
        SharedLog.add("无线传输", "接收文件 \(name)")
        respond(status: existed ? 204 : 201, body: Data())
    }

    private func abortBody() {
        if let sink = bodySink { abortSink(sink) }
        bodySink = nil
    }

    private func abortSink(_ sink: BodySink) {
        let wasPut = sink.tempURL != nil
        sink.closeHandle()
        if let temp = sink.tempURL {
            TempCleaner.unregisterActive(temp)
            try? FileManager.default.removeItem(at: temp)
        }
        if wasPut {
            server?.transferEnded(putTransferToken)
            putTransferToken = nil
            if let name = sink.putFileName {
                server?.noteLog("上传中断 \(name)（已收到 \(Self.sizeText(sink.receivedBytes))），未保存",
                                ok: false)
            }
        }
    }

    // MARK: GET / DELETE / PROPFIND

    private func handleGet(_ req: DAVRequest, headOnly: Bool) {
        guard let target = DAVTarget.parse(req.path) else {
            respond(status: 404, text: "找不到这个路径。")
            return
        }
        switch target {
        case .webRoot:
            let html = Data(DAVWebUI.html.utf8)
            respond(status: 200,
                    headers: ["Content-Type": "text/html; charset=utf-8"],
                    body: headOnly ? Data() : html,
                    contentLengthOverride: html.count)
        case .root, .folder:
            let html = Data(DAVWebUI.html.utf8)
            respond(status: 200,
                    headers: ["Content-Type": "text/html; charset=utf-8"],
                    body: headOnly ? Data() : html,
                    contentLengthOverride: html.count)
        case .rootFile, .file:
            let (folder, name): (DAVFolder, String)
            if case .rootFile(let n) = target {
                folder = DAVFolders.all[0]; name = n
            } else if case .file(let f, let n) = target {
                folder = f; name = n
            } else { return }
            serveFile(folder: folder, name: name, req: req, headOnly: headOnly)
        }
    }

    private func serveFile(folder: DAVFolder, name: String,
                           req: DAVRequest, headOnly: Bool) {
        guard Self.isSafeFileName(name) else {
            respond(status: 400, text: "文件名不合法。")
            return
        }
        let url = folder.dir.appendingPathComponent(name)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else {
            respond(status: 404, text: "文件不存在，可能已被删除。刷新列表再看。")
            return
        }
        var start: Int64 = 0
        var end: Int64 = size - 1
        var status = 200
        if let range = req.headers["range"],
           let parsed = Self.parseRange(range, size: size) {
            start = parsed.0
            end = parsed.1
            status = 206
        } else if req.headers["range"] != nil {
            respond(status: 416, headers: ["Content-Range": "bytes */\(size)"],
                    text: "请求的范围不对。")
            return
        }
        let length = max(0, end - start + 1)
        var headers: [String: String] = [
            "Content-Type": Self.contentType(for: name),
            "Accept-Ranges": "bytes",
        ]
        if status == 206 {
            headers["Content-Range"] = "bytes \(start)-\(end)/\(size)"
        }
        if req.query.contains("download=1") {
            let encoded = Self.encodeSegment(name)
            headers["Content-Disposition"] =
                "attachment; filename*=UTF-8''\(encoded)"
        }
        if headOnly || length == 0 {
            respond(status: status, headers: headers, body: Data(),
                    contentLengthOverride: Int(length))
            return
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            respond(status: 500, text: "打开文件失败，可能正被占用。")
            return
        }
        try? handle.seek(toOffset: UInt64(start))
        getTransferToken = server?.transferBegan()
        sendHead(status: status, headers: headers, contentLength: Int(length))
        streamFile(handle: handle, remaining: length) { [weak self] ok in
            guard let self else { return }
            try? handle.close()
            self.server?.transferEnded(self.getTransferToken)
            self.getTransferToken = nil
            if ok, status == 200 {
                self.server?.noteLog(
                    "已发送 \(name)（\(Self.sizeText(size))）给 \(self.remoteIP)",
                    ok: true)
            }
            self.close()
        }
    }

    private func streamFile(handle: FileHandle, remaining: Int64,
                            done: @escaping (Bool) -> Void) {
        if remaining <= 0 { done(true); return }
        let chunk = handle.readData(ofLength: Int(min(262_144, remaining)))
        if chunk.isEmpty { done(false); return }
        connection.send(content: chunk, completion: .contentProcessed {
            [weak self] error in
            guard let self else { return }
            if error != nil { done(false); return }
            self.streamFile(handle: handle,
                            remaining: remaining - Int64(chunk.count),
                            done: done)
        })
    }

    private func handleDelete(_ req: DAVRequest) {
        guard let target = DAVTarget.parse(req.path) else {
            respond(status: 404, text: "找不到这个路径。")
            return
        }
        let (folder, name): (DAVFolder, String)
        switch target {
        case .rootFile(let n): folder = DAVFolders.all[0]; name = n
        case .file(let f, let n): folder = f; name = n
        default:
            respond(status: 403, text: "文件夹不能删，只能删里面的文件（存档原包除外）。")
            return
        }
        guard folder.deletable else {
            respond(status: 403, text: "「存档原包」不允许远程删除（续签要用）。要删去手机文件工作台里删。")
            return
        }
        guard Self.isSafeFileName(name) else {
            respond(status: 400, text: "文件名不合法。")
            return
        }
        // #41：删除执行前查代次，停止/刷新访问码后不许再删
        guard generationIsCurrent, !finished else {
            respond(status: 503, text: "服务已关闭或访问码已刷新，未删除。")
            return
        }
        let url = folder.dir.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            respond(status: 404, text: "文件不存在，可能已被删除。")
            return
        }
        do {
            try FileManager.default.removeItem(at: url)
            server?.filesChanged()
            server?.noteLog("已删除 \(folder.name)/\(name)（来自 \(remoteIP)）",
                            ok: true)
            SharedLog.add("无线传输", "远程删除 \(folder.name)/\(name)")
            respond(status: 204, body: Data())
        } catch {
            respond(status: 500, text: "删除失败：\(error.localizedDescription)")
        }
    }

    private func handlePropfind(_ req: DAVRequest) {
        guard let target = DAVTarget.parse(req.path) else {
            respond(status: 404, text: "找不到这个路径。")
            return
        }
        let depth = req.headers["depth"] ?? "1"
        var entries: [DAVEntry] = []
        switch target {
        case .webRoot, .root:
            entries.append(DAVEntry(href: "/dav/", name: "续签管家",
                                    isDir: true, size: 0, modified: Date()))
            if depth != "0" {
                for folder in DAVFolders.all {
                    entries.append(DAVEntry(
                        href: "/dav/\(Self.encodeSegment(folder.name))/",
                        name: folder.name, isDir: true, size: 0,
                        modified: Date()))
                }
            }
        case .folder(let folder):
            entries.append(DAVEntry(
                href: "/dav/\(Self.encodeSegment(folder.name))/",
                name: folder.name, isDir: true, size: 0, modified: Date()))
            if depth != "0" {
                entries += Self.listFiles(folder)
            }
        case .rootFile(let name), .file(_, let name):
            let folder: DAVFolder
            if case .file(let f, _) = target { folder = f }
            else { folder = DAVFolders.all[0] }
            guard Self.isSafeFileName(name) else {
                respond(status: 400, text: "文件名不合法。")
                return
            }
            let url = folder.dir.appendingPathComponent(name)
            guard let attrs = try? FileManager.default
                    .attributesOfItem(atPath: url.path) else {
                respond(status: 404, text: "文件不存在。")
                return
            }
            entries.append(DAVEntry(
                href: "/dav/\(Self.encodeSegment(folder.name))/\(Self.encodeSegment(name))",
                name: name, isDir: false,
                size: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
                modified: (attrs[.modificationDate] as? Date) ?? Date()))
        }
        let xml = Self.propfindXML(entries)
        respond(status: 207, headers: [
            "Content-Type": "application/xml; charset=utf-8",
            "DAV": "1",
        ], body: Data(xml.utf8))
    }

    private static func listFiles(_ folder: DAVFolder) -> [DAVEntry] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(
            at: folder.dir,
            includingPropertiesForKeys: [.fileSizeKey,
                                         .contentModificationDateKey,
                                         .isRegularFileKey])) ?? []
        return items.compactMap { url in
            let name = url.lastPathComponent
            guard isSafeFileName(name),
                  let values = try? url.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey,
                              .isRegularFileKey]),
                  values.isRegularFile == true else { return nil }
            return DAVEntry(
                href: "/dav/\(encodeSegment(folder.name))/\(encodeSegment(name))",
                name: name, isDir: false,
                size: Int64(values.fileSize ?? 0),
                modified: values.contentModificationDate ?? Date())
        }.sorted { $0.name < $1.name }
    }

    // MARK: 响应

    private func sendHead(status: Int, headers: [String: String],
                          contentLength: Int) {
        var lines = ["HTTP/1.1 \(status) \(Self.reason(status))"]
        var merged = headers
        merged["Content-Length"] = "\(contentLength)"
        merged["Connection"] = "close"
        merged["Server"] = "SignKeeper"
        for (key, value) in merged.sorted(by: { $0.key < $1.key }) {
            lines.append("\(key): \(value)")
        }
        let head = lines.joined(separator: "\r\n") + "\r\n\r\n"
        connection.send(content: Data(head.utf8),
                        completion: .contentProcessed { _ in })
    }

    private func respond(status: Int, headers: [String: String] = [:],
                         body: Data, contentLengthOverride: Int? = nil) {
        guard !finished else { return }
        finished = true
        sendHead(status: status, headers: headers,
                 contentLength: contentLengthOverride ?? body.count)
        if body.isEmpty {
            connection.send(content: nil, isComplete: true,
                            completion: .contentProcessed { [weak self] _ in
                self?.connection.cancel()
                if let self { self.server?.connectionBox.release(self) }
            })
        } else {
            connection.send(content: body, isComplete: true,
                            completion: .contentProcessed { [weak self] _ in
                self?.connection.cancel()
                if let self { self.server?.connectionBox.release(self) }
            })
        }
    }

    /// 延迟响应（认证失败限速用）：延迟期间连接被取消/
    /// 代次作废就不再回。
    private func respondDelayed(status: Int,
                                headers: [String: String] = [:],
                                text: String, delay: Double) {
        guard delay > 0 else {
            respond(status: status, headers: headers, text: text)
            return
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + delay) { [weak self] in
            guard let self, !self.finished else { return }
            self.respond(status: status, headers: headers, text: text)
        }
    }

    private func respond(status: Int, headers: [String: String] = [:],
                         text: String) {
        var merged = headers
        merged["Content-Type"] = "text/plain; charset=utf-8"
        respond(status: status, headers: merged, body: Data(text.utf8))
    }

    private func close() {
        finished = true
        server?.connectionBox.release(self)
        connection.cancel()
    }

    // MARK: 工具

    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func isSafeFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.hasPrefix(".")
            && !name.contains("/") && !name.contains("\\")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
            && name.utf8.count <= 255
    }

    /// URL 路径段编码：只放行 unreserved（字母数字 -._~）。
    /// 此前用 urlPathAllowed，文件名里的 ' & + ; = 原样进
    /// href，网页 onclick 字符串/HTML 属性会被 ' 打破、
    /// & 被当实体解析，链接失效甚至页面破损（0.7.1 修复）。
    /// 空格/中文/特殊字符统一百分号编码，服务端解码还原。
    static func encodeSegment(_ segment: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed)
            ?? segment
    }

    static func parseRange(_ header: String, size: Int64) -> (Int64, Int64)? {
        guard size > 0, header.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(header.dropFirst(6))
            .split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let startText = parts[0].trimmingCharacters(in: .whitespaces)
        let endText = parts[1].trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            guard let suffix = Int64(endText), suffix > 0 else { return nil }
            return (max(0, size - suffix), size - 1)
        }
        guard let start = Int64(startText), start >= 0, start < size else {
            return nil
        }
        if endText.isEmpty { return (start, size - 1) }
        guard let end = Int64(endText), end >= start else { return nil }
        return (start, min(end, size - 1))
    }

    static func contentType(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "ipa", "zip", "deb": return "application/octet-stream"
        case "txt", "log", "md": return "text/plain; charset=utf-8"
        case "json": return "application/json"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "plist", "xml": return "application/xml"
        default: return "application/octet-stream"
        }
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 207: return "Multi-Status"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 416: return "Range Not Satisfiable"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 503: return "Service Unavailable"
        default: return "Internal Server Error"
        }
    }

    static func propfindXML(_ entries: [DAVEntry]) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        var out = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        out += "<D:multistatus xmlns:D=\"DAV:\">\n"
        for entry in entries {
            out += "<D:response><D:href>\(xmlEscape(entry.href))</D:href>"
            out += "<D:propstat><D:prop>"
            out += "<D:displayname>\(xmlEscape(entry.name))</D:displayname>"
            if entry.isDir {
                out += "<D:resourcetype><D:collection/></D:resourcetype>"
            } else {
                out += "<D:resourcetype/>"
                out += "<D:getcontentlength>\(entry.size)</D:getcontentlength>"
                out += "<D:getcontenttype>\(contentType(for: entry.name))</D:getcontenttype>"
            }
            out += "<D:getlastmodified>\(formatter.string(from: entry.modified))</D:getlastmodified>"
            out += "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>"
            out += "</D:response>\n"
        }
        out += "</D:multistatus>"
        return out
    }

    static func xmlEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

private struct DAVEntry {
    var href: String
    var name: String
    var isDir: Bool
    var size: Int64
    var modified: Date
}

/// 路径解析：/ 网页，/dav/ 根，/dav/<文件夹>/，/dav/<文件夹>/<文件>，
/// /dav/<文件> 视为工作台导入里的文件（方便客户端直接传根目录）。
private enum DAVTarget {
    case webRoot
    case root
    case folder(DAVFolder)
    case rootFile(String)
    case file(DAVFolder, String)

    static func parse(_ path: String) -> DAVTarget? {
        let decoded = path.removingPercentEncoding ?? path
        let parts = decoded.split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        if parts.isEmpty { return .webRoot }
        guard parts[0] == "dav" else { return nil }
        if parts.count == 1 { return .root }
        if parts.count == 2 {
            if let folder = DAVFolders.folder(named: parts[1]) {
                return .folder(folder)
            }
            return .rootFile(parts[1])
        }
        if parts.count == 3, let folder = DAVFolders.folder(named: parts[1]) {
            return .file(folder, parts[2])
        }
        return nil
    }
}

private struct DAVRequest {
    var method: String
    var path: String
    var query: String
    var headers: [String: String]

    var contentLength: Int64? {
        headers["content-length"].flatMap { Int64($0) }
    }
    var isChunked: Bool {
        headers["transfer-encoding"]?.lowercased().contains("chunked") == true
    }

    static func parse(_ headerData: Data) -> DAVRequest? {
        guard let text = String(data: headerData, encoding: .utf8) else {
            return nil
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return nil }
        var target = parts[1]
        // 代理式绝对 URI（http://host/path）取路径部分
        if target.lowercased().hasPrefix("http://")
            || target.lowercased().hasPrefix("https://"),
           let url = URL(string: target) {
            target = url.path.isEmpty ? "/" : url.path
            if let query = url.query { target += "?" + query }
        }
        var path = target
        var query = ""
        if let q = target.firstIndex(of: "?") {
            path = String(target[..<q])
            query = String(target[target.index(after: q)...])
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).lowercased()
                .trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        return DAVRequest(method: parts[0].uppercased(), path: path,
                          query: query, headers: headers)
    }
}

/// 请求体接收：Content-Length 或 chunked，流式写文件或丢弃（小请求体）。
private final class BodySink {
    private var handle: FileHandle?
    private(set) var tempURL: URL?
    var putFolder: DAVFolder?
    var putFileName: String?
    private(set) var receivedBytes: Int64 = 0
    private(set) var isDone = false
    private(set) var failed = false

    private let chunked: Bool
    private var remaining: Int64
    private let cap: Int64
    // chunked 解码状态
    private var chunkBuffer = Data()
    private var chunkRemaining: Int? = nil  // nil = 等待 chunk 大小行
    private var chunkTrailer = false

    private init(handle: FileHandle?, tempURL: URL?,
                 contentLength: Int64?, chunked: Bool, cap: Int64) {
        self.handle = handle
        self.tempURL = tempURL
        self.chunked = chunked
        self.remaining = contentLength ?? 0
        self.cap = cap
        if !chunked && remaining <= 0 { isDone = true }
    }

    static func file(handle: FileHandle, tempURL: URL,
                     contentLength: Int64?, chunked: Bool) -> BodySink {
        BodySink(handle: handle, tempURL: tempURL,
                 contentLength: contentLength, chunked: chunked,
                 cap: Int64.max)
    }

    static func discard(contentLength: Int64?, chunked: Bool,
                        cap: Int64) -> BodySink {
        BodySink(handle: nil, tempURL: nil, contentLength: contentLength,
                 chunked: chunked, cap: cap)
    }

    func closeHandle() {
        try? handle?.close()
        handle = nil
    }

    func feed(_ data: Data) {
        guard !isDone, !failed else { return }
        if chunked {
            feedChunked(data)
        } else {
            let take = min(Int64(data.count), remaining)
            if take > 0 {
                write(data.prefix(Int(take)))
                remaining -= take
            }
            if remaining <= 0 { isDone = true }
        }
        if receivedBytes > cap {
            failed = true
            isDone = true
        }
    }

    private func write(_ data: Data) {
        guard !data.isEmpty else { return }
        receivedBytes += Int64(data.count)
        if let handle {
            do {
                try handle.write(contentsOf: data)
            } catch {
                failed = true
                isDone = true
            }
        }
    }

    private func feedChunked(_ data: Data) {
        chunkBuffer.append(data)
        while !isDone && !failed {
            if chunkTrailer {
                // 尾部头直到空行
                if chunkBuffer.starts(with: Data("\r\n".utf8)) {
                    isDone = true
                    return
                }
                guard let end = chunkBuffer.range(of: Data("\r\n\r\n".utf8))
                else {
                    if chunkBuffer.count > 65_536 { failed = true; isDone = true }
                    return
                }
                _ = end
                isDone = true
                return
            }
            if let remaining = chunkRemaining {
                if remaining == 0 {
                    // chunk 数据后的 CRLF
                    guard chunkBuffer.count >= 2 else { return }
                    chunkBuffer.removeFirst(2)
                    chunkRemaining = nil
                    continue
                }
                let take = min(remaining, chunkBuffer.count)
                if take == 0 { return }
                write(chunkBuffer.prefix(take))
                chunkBuffer.removeFirst(take)
                chunkRemaining = remaining - take
                continue
            }
            // 等待 chunk 大小行
            guard let lineEnd = chunkBuffer.range(of: Data("\r\n".utf8)) else {
                if chunkBuffer.count > 8192 { failed = true; isDone = true }
                return
            }
            let line = String(
                data: chunkBuffer.subdata(
                    in: chunkBuffer.startIndex..<lineEnd.lowerBound),
                encoding: .utf8) ?? ""
            chunkBuffer.removeSubrange(chunkBuffer.startIndex..<lineEnd.upperBound)
            let sizeText = line.split(separator: ";").first
                .map(String.init) ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces),
                                 radix: 16), size >= 0 else {
                failed = true
                isDone = true
                return
            }
            if size == 0 {
                chunkTrailer = true
            } else {
                chunkRemaining = size
            }
        }
    }
}

// MARK: - 浏览器网页（自有页面，上传走 PUT 原始流，带进度）

private enum DAVWebUI {
    static let html = """
    <!DOCTYPE html>
    <html lang="zh-CN"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>续签管家 · 无线传输</title>
    <style>
    body{font-family:-apple-system,"PingFang SC",sans-serif;margin:0;background:#f4f4f5;color:#111}
    .wrap{max-width:760px;margin:0 auto;padding:20px 16px 40px}
    h1{font-size:22px;margin:8px 0 4px}.sub{color:#666;font-size:13px;margin-bottom:16px}
    .card{background:#fff;border-radius:14px;padding:16px;margin-bottom:14px}
    .drop{border:2px dashed #bbb;border-radius:12px;padding:26px;text-align:center;color:#555;cursor:pointer}
    .drop.over{border-color:#111;background:#fafafa}
    .row{display:flex;align-items:center;gap:10px;padding:10px 0;border-bottom:1px solid #eee}
    .row:last-child{border-bottom:none}
    .name{flex:1;word-break:break-all;font-size:15px}
    .meta{color:#888;font-size:12px}
    button{border:1px solid #ccc;background:#fff;border-radius:8px;padding:6px 12px;cursor:pointer;font-size:13px}
    button:hover{background:#f0f0f0}
    .folder{font-weight:600;cursor:pointer}
    #bar{height:8px;background:#e5e5e5;border-radius:4px;overflow:hidden;display:none;margin-top:10px}
    #fill{height:100%;width:0;background:#111}
    #msg{font-size:13px;color:#555;margin-top:8px;white-space:pre-wrap}
    </style></head><body><div class="wrap">
    <h1>续签管家 · 无线传输</h1>
    <div class="sub">传进来的文件进手机「文件工作台 → 工作台导入」，IPA 可直接在手机里签装。存档原包只能下载、不能删。</div>
    <div class="card">
      <div class="drop" id="drop">把文件拖到这里，或点这里选择文件上传<input type="file" id="pick" multiple hidden></div>
      <div id="bar"><div id="fill"></div></div><div id="msg"></div>
    </div>
    <div class="card"><div id="crumb" style="margin-bottom:6px"></div><div id="list">加载中…</div></div>
    </div>
    <script>
    let cur='/dav/';
    const listEl=document.getElementById('list'),msg=document.getElementById('msg');
    function fmt(n){if(n<1024)return n+' B';const u=['KB','MB','GB'];let i=-1;do{n/=1024;i++}while(n>=1024&&i<2);return n.toFixed(1)+' '+u[i]}
    async function load(path){
      cur=path;
      // 文件名/路径一律走 textContent 与闭包，不拼 innerHTML /
      // onclick 字符串：名字含 <>&"' 时页面不破、链接不失效。
      const crumb=document.getElementById('crumb');
      crumb.textContent='';
      if(path==='/dav/'){
        const b=document.createElement('b');b.textContent='全部文件夹';crumb.appendChild(b);
      }else{
        const back=document.createElement('button');back.textContent='← 全部文件夹';
        back.onclick=()=>load('/dav/');
        const b=document.createElement('b');
        try{b.textContent=decodeURIComponent(path.split('/')[2]||'')}catch(e){b.textContent=path.split('/')[2]||''}
        crumb.append(back,document.createTextNode(' '),b);
      }
      listEl.textContent='加载中…';
      try{
        const r=await fetch(path,{method:'PROPFIND',headers:{'Depth':'1'},credentials:'same-origin'});
        if(!r.ok){listEl.textContent='加载失败（'+r.status+'），刷新页面重试。';return}
        const xml=new DOMParser().parseFromString(await r.text(),'text/xml');
        const res=[...xml.getElementsByTagNameNS('DAV:','response')];
        listEl.textContent='';
        let shown=0;
        for(const item of res.slice(1)){
          const href=item.getElementsByTagNameNS('DAV:','href')[0].textContent;
          const name=item.getElementsByTagNameNS('DAV:','displayname')[0].textContent;
          const isDir=item.getElementsByTagNameNS('DAV:','collection').length>0;
          const sizeEl=item.getElementsByTagNameNS('DAV:','getcontentlength')[0];
          const size=sizeEl?fmt(parseInt(sizeEl.textContent)):'';
          const row=document.createElement('div');row.className='row';
          if(isDir){
            const span=document.createElement('span');
            span.className='name folder';span.textContent='📁 '+name;
            span.onclick=()=>load(href);
            row.appendChild(span);
          }else{
            const span=document.createElement('span');span.className='name';
            span.appendChild(document.createTextNode(name));
            const meta=document.createElement('div');meta.className='meta';meta.textContent=size;
            span.appendChild(meta);
            const link=document.createElement('a');link.href=href+'?download=1';
            const dlBtn=document.createElement('button');dlBtn.textContent='下载';
            link.appendChild(dlBtn);
            row.append(span,link);
            if(!cur.includes(encodeURIComponent('存档原包'))){
              const delBtn=document.createElement('button');delBtn.textContent='删除';
              delBtn.onclick=()=>del(href,name);
              row.appendChild(delBtn);
            }
          }
          listEl.appendChild(row);shown++;
        }
        if(!shown){
          const empty=document.createElement('div');empty.className='meta';
          empty.textContent='这个文件夹是空的。';listEl.appendChild(empty);
        }
      }catch(e){listEl.textContent='连不上手机：确认手机服务还开着、同一 Wi-Fi。'}
    }
    async function del(href,name){
      if(!confirm('删除手机上的「'+name+'」？'))return;
      const r=await fetch(href,{method:'DELETE',credentials:'same-origin'});
      msg.textContent=r.ok?'已删除 '+name:'删除失败（'+r.status+'）';
      load(cur);
    }
    function upload(file){
      return new Promise((resolve)=>{
        const xhr=new XMLHttpRequest();
        const url='/dav/'+encodeURIComponent('工作台导入')+'/'+encodeURIComponent(file.name);
        xhr.open('PUT',url);
        const bar=document.getElementById('bar'),fill=document.getElementById('fill');
        bar.style.display='block';
        xhr.upload.onprogress=e=>{if(e.lengthComputable)fill.style.width=(e.loaded/e.total*100)+'%'};
        xhr.onload=()=>{msg.textContent=(xhr.status<300?'已传完 ':'上传失败（'+xhr.status+'）')+file.name;resolve()};
        xhr.onerror=()=>{msg.textContent='上传中断：'+file.name+'，确认手机服务开着、同一 Wi-Fi。';resolve()};
        xhr.send(file);
      });
    }
    async function uploadAll(files){
      for(const f of files){msg.textContent='正在传 '+f.name+'（'+fmt(f.size)+'）…';await upload(f)}
      document.getElementById('bar').style.display='none';
      load('/dav/'+encodeURIComponent('工作台导入')+'/');
    }
    const drop=document.getElementById('drop'),pick=document.getElementById('pick');
    drop.onclick=()=>pick.click();
    pick.onchange=()=>uploadAll([...pick.files]);
    drop.ondragover=e=>{e.preventDefault();drop.classList.add('over')};
    drop.ondragleave=()=>drop.classList.remove('over');
    drop.ondrop=e=>{e.preventDefault();drop.classList.remove('over');uploadAll([...e.dataTransfer.files])};
    load('/dav/');
    </script></body></html>
    """
}

// MARK: - 页面

struct LocalDAVView: View {
    @ObservedObject private var server = LocalDAVServer.shared
    @State private var message: String?
    @State private var confirmRegenerate = false

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "wifi.router")
                        .font(.system(size: 17))
                        .foregroundStyle(SKPalette.rowIcon)
                        .frame(width: SKMetrics.iconFrame)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("无线文件传输").font(SKText.rowTitle)
                        Text(server.isRunning
                             ? "开启中\(server.activeTransfers > 0 ? " · \(server.activeTransfers) 个传输中" : "")"
                             : "已关闭（默认关）")
                            .font(SKText.footnote)
                            .foregroundStyle(server.isRunning
                                             ? SKPalette.healthy
                                             : SKPalette.inkTertiary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { server.isRunning },
                        set: { on in
                            if on { server.start() } else { server.stop() }
                        }))
                        .labelsHidden().tint(SKPalette.healthy)
                }
                Text("开启后，同一 Wi-Fi 下的电脑能访问手机文件工作台（拿到访问码的人可下载、上传、删除，存档原包只能下载）。账号材料和配对文件不在暴露范围。HTTP 明文传输，只在可信局域网开，用完关掉。传输时保持 App 在前台（已防自动锁屏），切后台服务会被系统挂起。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let error = server.lastError, !server.isRunning {
                    Text(error).font(.footnote).foregroundStyle(SKPalette.critical)
                }
                if server.lanAddress == nil {
                    Text("没拿到局域网 IP：先连上 Wi-Fi（纯移动网络没有局域网地址，电脑连不进来），再开服务。")
                        .font(.footnote).foregroundStyle(SKPalette.warning)
                }
            }
            if server.isRunning || server.lanAddress != nil {
                Section("连接地址") {
                    if let qr = server.qrURLText, server.isRunning {
                        HStack {
                            Spacer()
                            QRCodeView(text: qr)
                                .frame(width: 168, height: 168)
                            Spacer()
                        }
                        Text("电脑/平板扫码打开网页版（已带访问码），或手动输下面地址。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    copyRow(title: "浏览器地址", value: server.browserURLText)
                    copyRow(title: "WebDAV 地址", value: server.davURLText)
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("访问码（密码）").font(SKText.rowTitle)
                            Text("用户名任意填（如 sk），密码填访问码")
                                .font(SKText.footnote)
                                .foregroundStyle(SKPalette.inkTertiary)
                        }
                        Spacer()
                        Text(server.accessCode)
                            .font(.system(size: 20, weight: .bold, design: .monospaced))
                        Button("复制") { copy(server.accessCode) }
                            .font(.footnote)
                    }
                    Button("刷新访问码（旧码立即失效）", role: .destructive) {
                        confirmRegenerate = true
                    }
                }
            }
            Section("电脑怎么连") {
                guide("浏览器（最简单）",
                      "电脑浏览器打开上面的浏览器地址，输用户名（任意）和访问码，拖文件进网页即可上传，点文件可下载/删除。")
                guide("Mac 访达",
                      "访达按 ⌘K（前往 → 连接服务器），填 WebDAV 地址，连接后输用户名（任意）和访问码，像普通文件夹一样拖文件。")
                guide("Windows 资源管理器",
                      "此电脑 → 映射网络驱动器 → 文件夹填 WebDAV 地址。注意：Windows 默认禁止 HTTP 明文 Basic 认证，可能连不上；连不上就用浏览器方式，或用支持 WebDAV 的第三方文件管理器填同样地址。")
                guide("手机/平板文件管理器",
                      "支持 WebDAV 的文件 App 里添加服务器：地址填 WebDAV 地址，用户名任意，密码填访问码。")
            }
            Section("兼容范围（如实说明）") {
                Text("支持浏览、下载（含断点续传 Range）、上传（大文件流式接收）、删除。文件夹固定四个（工作台导入/软件源下载/存档原包/已签导出），不支持建文件夹、改名、移动、锁定；上传只能进「工作台导入」，存档原包不能远程删。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("传输日志") {
                if server.logs.isEmpty {
                    Text("暂无记录。开启服务后，连接、上传、下载、删除都会记在这里。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(server.logs) { entry in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: entry.ok
                              ? "checkmark.circle" : "exclamationmark.circle")
                            .foregroundStyle(entry.ok
                                             ? SKPalette.healthy
                                             : SKPalette.warning)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.text).font(SKText.secondary)
                            Text(entry.time.formatted(date: .omitted,
                                                      time: .standard))
                                .font(SKText.footnote)
                                .foregroundStyle(SKPalette.inkTertiary)
                        }
                    }
                }
                if !server.logs.isEmpty {
                    Button("清空日志") { server.clearLogs() }
                }
            }
            if let message {
                Section { Text(message).font(.footnote)
                    .foregroundStyle(.secondary) }
            }
        }
        .skListStyle()
        .navigationTitle("无线文件传输")
        .onAppear { server.refreshAddress() }
        .confirmationDialog("刷新访问码？", isPresented: $confirmRegenerate,
                            titleVisibility: .visible) {
            Button("刷新", role: .destructive) { server.regenerateCode() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("旧访问码立即失效，电脑上已打开的页面下次操作要重新输新码。")
        }
    }

    private func copyRow(title: String, value: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(SKText.rowTitle)
                Text(value).font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(SKPalette.inkSecondary)
                    .textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("复制") { copy(value) }.font(.footnote)
                .buttonStyle(SKSmallButtonStyle())
        }
    }

    private func copy(_ text: String) {
        UIPasteboard.general.string = text
        message = "已复制：\(text)"
    }

    private func guide(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(SKText.rowTitleStrong)
            Text(detail).font(SKText.secondary)
                .foregroundStyle(SKPalette.inkSecondary)
        }
        .padding(.vertical, 2)
    }
}

struct QRCodeView: View {
    var text: String
    var body: some View {
        if let image = Self.make(text) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(10)
                .background(Color.white,
                            in: RoundedRectangle(cornerRadius: 12))
        } else {
            EmptyGuide(icon: "qrcode", title: "二维码生成失败",
                       detail: "手动输下面地址连接。")
        }
    }

    private static func make(_ text: String) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent)
        else { return nil }
        return UIImage(cgImage: cg)
    }
}
