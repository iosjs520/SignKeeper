// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import Security
import SwiftUI

/// 远程网盘（0.6.6 批次 2）：添加远程 WebDAV 服务器（自建 NAS / 网盘
/// WebDAV 接口等），浏览目录、下载进文件工作台、上传工作台文件、
/// 新建文件夹、删除。密码存本机钥匙串（ThisDeviceOnly），不进日志。
/// 认证：Basic（预发送 + 挑战应答，Digest 挑战也应答）。
/// http 明文地址只建议局域网内用；公网 http 会被系统 ATS 拦下并给出中文说明。

struct RemoteDAVServer: Codable, Identifiable, Hashable {
    var id: String = UUID().uuidString
    var name: String
    var urlString: String
    var username: String
    var createdAt = Date()

    var baseURL: URL? { URL(string: urlString) }
    var hostText: String { baseURL?.host ?? urlString }
}

struct RemoteDAVItem: Identifiable, Hashable, Sendable {
    var name: String
    var url: URL
    var isDirectory: Bool
    var size: Int64
    var modified: Date?
    var id: String { url.absoluteString }
}

enum RemoteDAVError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

enum RemoteDAVKeychain {
    private static let service = "com.iosjs520.signkeeper.webdav"

    /// 保存密码并返回结果（#22：此前忽略 SecItemAdd 结果，
    /// 存失败也报成功，后续只看到 401 无从定位）。
    /// 先尝试更新已有项，更新失败保留旧密码不删；
    /// 没有已有项才新增。返回 nil = 成功，否则中文错误。
    @discardableResult
    static func save(password: String, serverID: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: serverID,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String:
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary,
                                         attributes as CFDictionary)
        if updateStatus == errSecSuccess { return nil }
        if updateStatus != errSecItemNotFound {
            return "密码没能存进钥匙串（系统错误 \(updateStatus)），旧密码保留未动。解锁手机后重试保存。"
        }
        var add = query
        for (key, value) in attributes { add[key] = value }
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus == errSecSuccess { return nil }
        return "密码没能存进钥匙串（系统错误 \(addStatus)），服务器没有保存。解锁手机后重试。"
    }

    static func load(serverID: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: serverID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func delete(serverID: String) -> Bool {
        let status = SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: serverID,
        ] as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

struct RemoteTransfer: Identifiable {
    enum State: Equatable { case running, done, failed }
    var id: String
    var title: String
    var detail: String = ""
    var progress: Double?
    var state: State = .running
}

@MainActor
final class RemoteDAVStore: ObservableObject {
    static let shared = RemoteDAVStore()
    private let serversKey = "dav.remote.servers.v1"

    @Published private(set) var servers: [RemoteDAVServer] = []
    @Published private(set) var transfers: [RemoteTransfer] = []

    private let delegate = RemoteDAVDelegate()
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 3600
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg, delegate: delegate,
                          delegateQueue: nil)
    }()
    /// 进行中传输的收尾信息（taskIdentifier → 上下文）。
    /// 带 serverID 与代次：删/改服务器时按 serverID 停传输，
    /// 取消后凭墓碑丢弃迟到回调（#21/#54）。
    private struct PendingTransfer {
        var transferID: String
        var fileName: String
        var serverID: String
        var generation: String
        /// 上传目标远端路径（同路径串行化用），下载为 nil。
        var remotePath: String?
    }
    private var pendingDownloads: [Int: PendingTransfer] = [:]
    private var pendingUploads: [Int: PendingTransfer] = [:]
    /// 进行中任务本体（transferID → task），供取消按钮用。
    private var activeTasks: [String: URLSessionTask] = [:]
    /// 已取消传输的墓碑（#21）：完成/进度回调先查它，
    /// 取消后已排队的回调不许落盘、不许把状态改回 done。
    private var cancelledTransfers: Set<String> = []
    /// 同远端路径上传排队（#54）：目标路径 → 等待中的上传。
    private struct QueuedUpload {
        var transferID: String
        var server: RemoteDAVServer
        var fileURL: URL
        var dirURL: URL
        var remotePath: String
    }
    private var queuedUploads: [QueuedUpload] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: serversKey),
           let decoded = try? JSONDecoder().decode(
               [RemoteDAVServer].self, from: data) {
            servers = decoded
        }
        delegate.store = self
    }

    // MARK: 服务器增删改

    func password(for server: RemoteDAVServer) -> String {
        RemoteDAVKeychain.load(serverID: server.id) ?? ""
    }

    /// 保存服务器。返回 nil = 成功；钥匙串存密码失败时
    /// 不落服务器记录、不报成功（#22）。
    /// 编辑已有服务器且地址/用户名/密码变化时，先停掉该服务器
    /// 在途传输，避免旧地址配新密码（#54）。
    @discardableResult
    func save(_ server: RemoteDAVServer, password: String) -> String? {
        if let error = RemoteDAVKeychain.save(password: password,
                                              serverID: server.id) {
            SharedLog.add("远程网盘", "保存服务器失败：\(error)")
            return error
        }
        if let i = servers.firstIndex(where: { $0.id == server.id }) {
            let old = servers[i]
            if old.urlString != server.urlString
                || old.username != server.username {
                cancelTransfers(serverID: server.id,
                                reason: "服务器配置已变更，传输已停止")
            }
            servers[i] = server
        } else {
            servers.append(server)
        }
        persist()
        SharedLog.add("远程网盘", "已保存服务器 \(server.name)（\(server.hostText)）")
        return nil
    }

    func delete(_ server: RemoteDAVServer) {
        // #54：删服务器先停它的全部传输（含排队上传），
        // 否则删完文件还会落进工作台。
        cancelTransfers(serverID: server.id,
                        reason: "服务器已删除，传输已停止")
        servers.removeAll { $0.id == server.id }
        if !RemoteDAVKeychain.delete(serverID: server.id) {
            SharedLog.add("远程网盘",
                          "服务器 \(server.name) 已删，但钥匙串里的密码没删掉（系统错误），重加同名服务器时会被新密码覆盖")
        }
        persist()
        SharedLog.add("远程网盘", "已删除服务器 \(server.name)")
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: serversKey)
        }
    }

    /// 备份导出/恢复用（密码只在加密备份里出现）。
    func exportAll() -> ([RemoteDAVServer], [String: String]) {
        var passwords: [String: String] = [:]
        for server in servers {
            passwords[server.id] = password(for: server)
        }
        return (servers, passwords)
    }

    /// 备份恢复替换全部服务器。返回钥匙串保存失败的说明
    /// （空数组 = 全部成功），调用方应把失败汇总给用户（#22）。
    @discardableResult
    func replaceAll(servers newServers: [RemoteDAVServer],
                    passwords: [String: String]) -> [String] {
        // 恢复即换配置：在途传输全部停掉，不拿旧快照继续传
        for server in servers {
            cancelTransfers(serverID: server.id,
                            reason: "备份恢复替换了服务器配置，传输已停止")
        }
        for old in servers where !newServers.contains(where: { $0.id == old.id }) {
            RemoteDAVKeychain.delete(serverID: old.id)
        }
        servers = newServers
        var failures: [String] = []
        for server in newServers {
            if let error = RemoteDAVKeychain.save(
                password: passwords[server.id] ?? "",
                serverID: server.id) {
                failures.append("「\(server.name)」\(error)")
            }
        }
        persist()
        if !failures.isEmpty {
            SharedLog.add("远程网盘",
                          "恢复服务器时密码保存失败：\(failures.joined(separator: "；"))")
        }
        return failures
    }

    /// 浏览器持有的 server 快照是否仍是当前配置（#54）：
    /// 已删返回 nil；地址/用户名改过也视为过期，须返回重开，
    /// 不许旧地址配新密码。
    func currentServer(_ snapshot: RemoteDAVServer) -> RemoteDAVServer? {
        guard let current = servers.first(where: { $0.id == snapshot.id }),
              current.urlString == snapshot.urlString,
              current.username == snapshot.username else { return nil }
        return current
    }

    // MARK: 地址规范化

    /// 用户输入 → 基础 URL（补 https、保证尾斜杠）。返回 nil = 地址不合法。
    static func normalizedURL(_ text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.lowercased().hasPrefix("http://")
            && !trimmed.lowercased().hasPrefix("https://") {
            trimmed = "https://" + trimmed
        }
        guard let url = URL(string: trimmed), url.host != nil else { return nil }
        var string = url.absoluteString
        if !string.hasSuffix("/") { string += "/" }
        return URL(string: string)
    }

    static func childURL(dir: URL, name: String, isDirectory: Bool) -> URL {
        var base = dir.absoluteString
        if !base.hasSuffix("/") { base += "/" }
        // 只放行 unreserved：文件名含 ' & + ; = # ? 空格中文
        // 时统一百分号编码，避免被服务器当路径参数/分隔符
        // 解析错位（与无线传输 encodeSegment 同口径）。
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = name.addingPercentEncoding(
            withAllowedCharacters: allowed) ?? name
        return URL(string: base + encoded + (isDirectory ? "/" : "")) ?? dir
    }

    // MARK: 请求基础

    /// 同源判断（#37）：scheme/host/有效端口全等才算同源；
    /// http→https 同 host 升级也放行（服务器常见跳转，凭据
    /// 只会发给同一台机器的加密端口）。其余一律跨源。
    nonisolated static func isSameOrigin(_ url: URL, as base: URL) -> Bool {
        guard let host = url.host?.lowercased(),
              let baseHost = base.host?.lowercased(),
              host == baseHost else { return false }
        let scheme = url.scheme?.lowercased() ?? ""
        let baseScheme = base.scheme?.lowercased() ?? ""
        func port(_ u: URL, _ scheme: String) -> Int {
            u.port ?? (scheme == "https" ? 443 : 80)
        }
        if scheme == baseScheme {
            return port(url, scheme) == port(base, baseScheme)
        }
        // http 配置 → https 同 host（默认端口）视为同源升级
        return baseScheme == "http" && scheme == "https"
            && port(url, scheme) == 443
    }

    /// 目标 URL 必须与配置的服务器同源，否则拒绝发请求
    /// （PROPFIND 返回的跨源 href、被改过的目录 URL 都挡在这里）。
    private func requireSameOrigin(server: RemoteDAVServer,
                                   url: URL) throws {
        guard let base = server.baseURL,
              Self.isSameOrigin(url, as: base) else {
            throw RemoteDAVError.message(
                "服务器返回了指向其它站点的地址（\(url.host ?? "未知主机")），已拒绝访问，凭据没有发出去。确认 WebDAV 地址没填错，或服务器被改过配置。")
        }
    }

    private func makeRequest(server: RemoteDAVServer, password: String,
                             method: String, url: URL) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("SignKeeper", forHTTPHeaderField: "User-Agent")
        // #37：Basic 凭据只发同源请求，跨源一律不带
        if let base = server.baseURL,
           Self.isSameOrigin(url, as: base),
           !server.username.isEmpty || !password.isEmpty {
            let raw = "\(server.username):\(password)"
            req.setValue("Basic " + Data(raw.utf8).base64EncodedString(),
                         forHTTPHeaderField: "Authorization")
        }
        return req
    }

    /// 数据请求响应上限（#49）：PROPFIND 目录列表正常几十 KB
    /// 到几 MB，超限拒绝整读，防恶意/填错服务器撑爆内存。
    private static let maxDataResponseBytes: Int64 = 16 * 1024 * 1024

    /// 带 completion 的数据请求（注册认证凭据后再 resume）。
    /// 响应由 delegate 分块累积并设上限（#49），超限即取消
    /// 任务报错，不整份无上限进内存；支持 Task 取消
    /// （#23 目录 load 可取消在途请求）。用 dataTask 而非
    /// downloadTask：PROPFIND 带请求体，downloadTask 可能丢 body。
    private func performData(_ req: URLRequest, server: RemoteDAVServer,
                             password: String) async throws -> (Data, Int) {
        let task = session.dataTask(with: req)
        // #37：凭据只注册给同源请求，挑战时 delegate 再核对来源
        if let base = server.baseURL, let url = req.url,
           Self.isSameOrigin(url, as: base) {
            delegate.register(
                credential: URLCredential(
                    user: server.username, password: password,
                    persistence: .none),
                origin: base, taskID: task.taskIdentifier)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.registerDataHandler(
                    taskID: task.taskIdentifier,
                    cap: Self.maxDataResponseBytes) {
                    [weak self] data, status, error in
                    self?.delegate.unregister(taskID: task.taskIdentifier)
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: (data ?? Data(), status))
                    }
                }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    static func statusMessage(_ status: Int, action: String) -> String {
        switch status {
        case 401:
            return "\(action)失败：账号或密码不对（401）。检查用户名和密码/应用专用密码，网盘类服务常要单独生成 WebDAV 密码。"
        case 403:
            return "\(action)失败：服务器拒绝（403）。账号可能没这个目录权限，或服务没开通 WebDAV。"
        case 404:
            return "\(action)失败：路径不存在（404）。检查地址里的路径是否填对。"
        case 405:
            return "\(action)失败：服务器不支持这个操作（405）。确认填的是 WebDAV 地址，不是网页分享链接。"
        case 409:
            return "\(action)失败：父目录不存在（409）。先建好上级文件夹再试。"
        case 413:
            return "\(action)失败：文件超过服务器大小限制（413）。"
        case 423:
            return "\(action)失败：文件被锁定（423），稍后再试。"
        case 507:
            return "\(action)失败：网盘空间不足（507）。"
        case 500...599:
            return "\(action)失败：服务器出错（\(status)），稍后再试或检查服务器状态。"
        default:
            return "\(action)失败：服务器返回 \(status)。"
        }
    }

    static func chinese(_ error: Error, action: String) -> String {
        if let e = error as? RemoteDAVError {
            return e.errorDescription ?? "\(action)失败"
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorAppTransportSecurityRequiresSecureConnection:
                return "\(action)失败：http 明文地址被系统拦截。公网服务器请用 https 地址；局域网 NAS 的 http 地址可直接填局域网 IP。"
            case NSURLErrorSecureConnectionFailed,
                 NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid:
                return "\(action)失败：https 证书有问题（自签证书/过期/域名对不上）。换正规证书，或确认地址没填错。"
            case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost:
                return "\(action)失败：连不上服务器。确认服务器开着、端口对、手机网络能到达（局域网地址要连同一 Wi-Fi）。"
            case NSURLErrorUserAuthenticationRequired:
                return "\(action)失败：账号或密码不对。检查用户名和密码/应用专用密码。"
            default:
                break
            }
        }
        return "\(action)失败：\(SourcesStore.chinese(error))"
    }

    // MARK: 浏览 / 测试 / 建文件夹 / 删除

    func list(server snapshot: RemoteDAVServer, at url: URL) async throws -> [RemoteDAVItem] {
        guard let server = currentServer(snapshot) else {
            throw RemoteDAVError.message(
                "这台服务器已被删除或配置已变更，返回服务器列表重新打开。")
        }
        try requireSameOrigin(server: server, url: url)
        var req = makeRequest(server: server, password: password(for: server),
                              method: "PROPFIND", url: url)
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8",
                     forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(
            "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:propfind xmlns:D=\"DAV:\"><D:prop><D:displayname/><D:resourcetype/><D:getcontentlength/><D:getlastmodified/></D:prop></D:propfind>".utf8)
        let (data, status) = try await performData(
            req, server: server, password: password(for: server))
        guard status == 207 || status == 200 else {
            throw RemoteDAVError.message(Self.statusMessage(status, action: "打开目录"))
        }
        // #49：XML 解析移后台，几千文件目录不冻主线程；
        // #37：解析时跨源 href 直接丢弃（parser 内过滤）。
        return try await Task.detached(priority: .userInitiated) {
            try RemoteDAVParser.parse(data: data, requestURL: url)
        }.value
    }

    /// 连接测试：返回 nil = 通；否则中文错误。
    /// 测试用表单草稿（可能还没保存），不走 currentServer。
    func test(server: RemoteDAVServer, password: String) async -> String? {
        guard let base = server.baseURL else {
            return "地址不合法：填完整的 WebDAV 地址，如 https://example.com/dav/"
        }
        var req = makeRequest(server: server, password: password,
                              method: "PROPFIND", url: base)
        req.setValue("0", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8",
                     forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(
            "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:propfind xmlns:D=\"DAV:\"><D:prop><D:resourcetype/></D:prop></D:propfind>".utf8)
        req.timeoutInterval = 20
        do {
            let (_, status) = try await performData(
                req, server: server, password: password)
            if status == 207 || status == 200 { return nil }
            return Self.statusMessage(status, action: "连接测试")
        } catch {
            return Self.chinese(error, action: "连接测试")
        }
    }

    func createFolder(server snapshot: RemoteDAVServer, at dirURL: URL,
                      name: String) async throws {
        guard let server = currentServer(snapshot) else {
            throw RemoteDAVError.message(
                "这台服务器已被删除或配置已变更，返回服务器列表重新打开。")
        }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.contains("/") else {
            throw RemoteDAVError.message("文件夹名不合法（不能为空、不能含 /）。")
        }
        try requireSameOrigin(server: server, url: dirURL)
        let url = Self.childURL(dir: dirURL, name: trimmed, isDirectory: true)
        let req = makeRequest(server: server, password: password(for: server),
                              method: "MKCOL", url: url)
        let (_, status) = try await performData(
            req, server: server, password: password(for: server))
        guard status == 201 || status == 200 || status == 204 else {
            if status == 405 {
                throw RemoteDAVError.message("新建文件夹失败：同名文件夹可能已存在，或服务器不支持建文件夹（405）。")
            }
            throw RemoteDAVError.message(Self.statusMessage(status, action: "新建文件夹"))
        }
        SharedLog.add("远程网盘", "在 \(server.name) 新建文件夹 \(trimmed)")
    }

    func deleteItem(server snapshot: RemoteDAVServer, item: RemoteDAVItem) async throws {
        guard let server = currentServer(snapshot) else {
            throw RemoteDAVError.message(
                "这台服务器已被删除或配置已变更，返回服务器列表重新打开。")
        }
        try requireSameOrigin(server: server, url: item.url)
        let req = makeRequest(server: server, password: password(for: server),
                              method: "DELETE", url: item.url)
        let (_, status) = try await performData(
            req, server: server, password: password(for: server))
        guard status == 200 || status == 204 || status == 207 else {
            throw RemoteDAVError.message(Self.statusMessage(status, action: "删除"))
        }
        SharedLog.add("远程网盘", "已删除 \(server.name) 上的 \(item.name)")
    }

    // MARK: 下载到工作台 / 上传工作台文件

    /// 返回 nil = 已开始；否则没开始的原因（调用方如实提示）。
    @discardableResult
    func download(server snapshot: RemoteDAVServer, item: RemoteDAVItem) -> String? {
        guard let server = currentServer(snapshot) else {
            return "这台服务器已被删除或配置已变更，返回服务器列表重新打开。"
        }
        guard let base = server.baseURL,
              Self.isSameOrigin(item.url, as: base) else {
            return "这个文件地址指向其它站点（\(item.url.host ?? "未知主机")），已拒绝下载，凭据没有发出去。"
        }
        let transferID = UUID().uuidString
        transfers.insert(RemoteTransfer(
            id: transferID, title: "下载 · \(item.name)",
            detail: "从 \(server.name) 下载到文件工作台"), at: 0)
        trimTransfers()
        let req = makeRequest(server: server, password: password(for: server),
                              method: "GET", url: item.url)
        let task = session.downloadTask(with: req)
        delegate.register(credential: URLCredential(
            user: server.username, password: password(for: server),
            persistence: .none), origin: base, taskID: task.taskIdentifier)
        pendingDownloads[task.taskIdentifier] = PendingTransfer(
            transferID: transferID, fileName: item.name,
            serverID: server.id, generation: transferID,
            remotePath: nil)
        activeTasks[transferID] = task
        task.resume()
        SharedLog.add("远程网盘", "开始下载 \(item.name)（\(server.name)）")
        return nil
    }

    /// 返回 nil = 已开始/已排队；否则没开始的原因。
    /// #54：同远端路径的上传串行化，后发起的排队等前一个
    /// 结束，不再并发覆盖、完成顺序随机。
    @discardableResult
    func upload(server snapshot: RemoteDAVServer, fileURL: URL, to dirURL: URL) -> String? {
        guard let server = currentServer(snapshot) else {
            return "这台服务器已被删除或配置已变更，返回服务器列表重新打开。"
        }
        guard let base = server.baseURL,
              Self.isSameOrigin(dirURL, as: base) else {
            return "目标目录指向其它站点（\(dirURL.host ?? "未知主机")），已拒绝上传，凭据没有发出去。"
        }
        let name = fileURL.lastPathComponent
        let dest = Self.childURL(dir: dirURL, name: name, isDirectory: false)
        let transferID = UUID().uuidString
        let samePathBusy = pendingUploads.values.contains {
            $0.remotePath == dest.absoluteString
        } || queuedUploads.contains {
            $0.remotePath == dest.absoluteString
        }
        transfers.insert(RemoteTransfer(
            id: transferID, title: "上传 · \(name)",
            detail: samePathBusy
                ? "排队等待同路径上传完成（\(server.name)）"
                : "上传到 \(server.name)"), at: 0)
        trimTransfers()
        if samePathBusy {
            queuedUploads.append(QueuedUpload(
                transferID: transferID, server: server,
                fileURL: fileURL, dirURL: dirURL,
                remotePath: dest.absoluteString))
            SharedLog.add("远程网盘",
                          "上传 \(name) 排队（同路径已有上传进行中）")
            return nil
        }
        startUpload(transferID: transferID, server: server,
                    fileURL: fileURL, dest: dest)
        return nil
    }

    private func startUpload(transferID: String,
                             server: RemoteDAVServer,
                             fileURL: URL, dest: URL) {
        let name = fileURL.lastPathComponent
        guard let base = server.baseURL else { return }
        let req = makeRequest(server: server, password: password(for: server),
                              method: "PUT", url: dest)
        let task = session.uploadTask(with: req, fromFile: fileURL)
        delegate.register(credential: URLCredential(
            user: server.username, password: password(for: server),
            persistence: .none), origin: base, taskID: task.taskIdentifier)
        pendingUploads[task.taskIdentifier] = PendingTransfer(
            transferID: transferID, fileName: name,
            serverID: server.id, generation: transferID,
            remotePath: dest.absoluteString)
        activeTasks[transferID] = task
        updateTransfer(transferID) {
            $0.detail = "上传到 \(server.name)"
        }
        task.resume()
        SharedLog.add("远程网盘", "开始上传 \(name) 到 \(server.name)")
    }

    /// 同路径上传结束后启动排队中的下一个（取消/失败也推进队列）。
    private func advanceUploadQueue(remotePath: String?) {
        guard let remotePath,
              let index = queuedUploads.firstIndex(
                  where: { $0.remotePath == remotePath }) else { return }
        let next = queuedUploads.remove(at: index)
        guard !cancelledTransfers.contains(next.transferID) else {
            advanceUploadQueue(remotePath: remotePath)
            return
        }
        // 排队期间服务器被删/改配置：不启动，标失败说明
        guard let server = currentServer(next.server) else {
            updateTransfer(next.transferID) {
                $0.state = .failed
                $0.detail = "服务器已被删除或配置已变更，排队上传已取消"
                $0.progress = nil
            }
            advanceUploadQueue(remotePath: remotePath)
            return
        }
        let dest = Self.childURL(dir: next.dirURL,
                                 name: next.fileURL.lastPathComponent,
                                 isDirectory: false)
        startUpload(transferID: next.transferID, server: server,
                    fileURL: next.fileURL, dest: dest)
    }

    /// 取消进行中的上传/下载（半成品不落工作台，记录标失败说明）。
    /// #21：先立墓碑并摘掉 pending 上下文，已排队的完成/进度
    /// 回调回来查到墓碑直接丢弃，不落盘、不改回 done。
    func cancelTransfer(id: String) {
        cancelTransfer(id: id, reason: "已取消（半成品未保存，可重新发起）")
    }

    private func cancelTransfer(id: String, reason: String) {
        // 排队中的上传直接出队
        if let index = queuedUploads.firstIndex(
            where: { $0.transferID == id }) {
            let queued = queuedUploads.remove(at: index)
            cancelledTransfers.insert(id)
            updateTransfer(id) {
                $0.state = .failed; $0.detail = reason; $0.progress = nil
            }
            advanceUploadQueue(remotePath: queued.remotePath)
            return
        }
        guard activeTasks[id] != nil
                || pendingDownloads.values.contains(
                    where: { $0.transferID == id })
                || pendingUploads.values.contains(
                    where: { $0.transferID == id }) else { return }
        cancelledTransfers.insert(id)
        var uploadPath: String?
        for (taskID, pending) in pendingDownloads
        where pending.transferID == id {
            pendingDownloads[taskID] = nil
            delegate.unregister(taskID: taskID)
            delegate.discardStaging(taskID: taskID)
        }
        for (taskID, pending) in pendingUploads
        where pending.transferID == id {
            uploadPath = pending.remotePath
            pendingUploads[taskID] = nil
            delegate.unregister(taskID: taskID)
        }
        let task = activeTasks.removeValue(forKey: id)
        task?.cancel()
        updateTransfer(id) {
            $0.state = .failed
            $0.detail = reason
            $0.progress = nil
        }
        SharedLog.add("远程网盘", "传输已取消")
        advanceUploadQueue(remotePath: uploadPath)
    }

    /// 停掉某台服务器的全部传输（删/改服务器、备份恢复时）。
    private func cancelTransfers(serverID: String, reason: String) {
        let queuedIDs = queuedUploads
            .filter { $0.server.id == serverID }.map(\.transferID)
        let activeIDs = (pendingDownloads.values.map(\.transferID)
            + pendingUploads.values.map(\.transferID))
        // 先收集再逐个取消（cancel 会改集合）
        var seen = Set<String>()
        for id in queuedIDs + activeIDs where !seen.contains(id) {
            seen.insert(id)
            // 只停这台服务器的：排队项按 serverID 过滤，
            // 进行中项再核对 pending 里的 serverID
            let isQueued = queuedIDs.contains(id)
            let isActive = pendingDownloads.values.contains {
                $0.transferID == id && $0.serverID == serverID
            } || pendingUploads.values.contains {
                $0.transferID == id && $0.serverID == serverID
            }
            if isQueued || isActive {
                cancelTransfer(id: id, reason: reason)
            }
        }
    }

    func clearFinishedTransfers() {
        transfers.removeAll { $0.state != .running }
        // 墓碑只留仍在列表里的，防无限增长
        let live = Set(transfers.map(\.id))
        cancelledTransfers = cancelledTransfers.intersection(live)
    }

    private func trimTransfers() {
        // 裁剪只裁已结束的，进行中的记录不能丢（完成回调要靠它反馈）
        guard transfers.count > 20 else { return }
        var kept: [RemoteTransfer] = []
        var finishedKept = 0
        for transfer in transfers {
            if transfer.state == .running {
                kept.append(transfer)
            } else if finishedKept < 20 {
                kept.append(transfer)
                finishedKept += 1
            }
        }
        transfers = kept
        let live = Set(transfers.map(\.id))
        cancelledTransfers = cancelledTransfers.intersection(live)
    }

    private func updateTransfer(_ id: String,
                                _ change: (inout RemoteTransfer) -> Void) {
        guard let i = transfers.firstIndex(where: { $0.id == id }) else { return }
        change(&transfers[i])
    }

    // delegate 回调（已跳主线程）

    func noteProgress(taskID: Int, fraction: Double) {
        if let pending = pendingDownloads[taskID],
           !cancelledTransfers.contains(pending.transferID) {
            updateTransfer(pending.transferID) { $0.progress = fraction }
        } else if let pending = pendingUploads[taskID],
                  !cancelledTransfers.contains(pending.transferID) {
            updateTransfer(pending.transferID) { $0.progress = fraction }
        }
    }

    func noteDownloadFinished(taskID: Int, staging: URL?, status: Int,
                              error: Error?) {
        delegate.unregister(taskID: taskID)
        guard let pending = pendingDownloads.removeValue(forKey: taskID),
              !cancelledTransfers.contains(pending.transferID)
        else {
            // #21：已取消传输的迟到完成回调，暂存文件直接删，
            // 不落工作台、不改传输状态。
            if let staging {
                TempCleaner.unregisterActive(staging)
                try? FileManager.default.removeItem(at: staging)
            }
            return
        }
        activeTasks[pending.transferID] = nil
        if let staging { TempCleaner.unregisterActive(staging) }
        if let error {
            if let staging { try? FileManager.default.removeItem(at: staging) }
            let text = Self.chinese(error, action: "下载")
            updateTransfer(pending.transferID) {
                $0.state = .failed; $0.detail = text; $0.progress = nil
            }
            SharedLog.add("远程网盘", "下载失败 \(pending.fileName)：\(text)")
            return
        }
        guard status == 200 || status == 206, let staging else {
            if let staging { try? FileManager.default.removeItem(at: staging) }
            let text = Self.statusMessage(status, action: "下载")
            updateTransfer(pending.transferID) {
                $0.state = .failed; $0.detail = text; $0.progress = nil
            }
            SharedLog.add("远程网盘", "下载失败 \(pending.fileName)：\(text)")
            return
        }
        let safeName = WorkbenchStore.safeFileName(pending.fileName)
        let dest = WorkbenchStore.uniqueDestination(
            in: SKDirs.workbench, name: safeName)
        do {
            try FileManager.default.moveItem(at: staging, to: dest)
            let size = Int64((try? dest.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            WorkbenchStore.shared.refresh()
            updateTransfer(pending.transferID) {
                $0.state = .done
                $0.progress = 1
                $0.detail = "已下载到文件工作台（\(SourcesStore.sizeText(size))）\(dest.pathExtension.lowercased() == "ipa" ? "，点它可签装" : "")"
            }
            SharedLog.add("远程网盘",
                          "下载完成 \(pending.fileName) → 文件工作台")
        } catch {
            try? FileManager.default.removeItem(at: staging)
            updateTransfer(pending.transferID) {
                $0.state = .failed
                $0.detail = "保存到工作台失败：\(error.localizedDescription)。检查剩余存储。"
                $0.progress = nil
            }
        }
    }

    func noteUploadFinished(taskID: Int, status: Int, error: Error?) {
        delegate.unregister(taskID: taskID)
        guard let pending = pendingUploads.removeValue(forKey: taskID),
              !cancelledTransfers.contains(pending.transferID)
        else {
            // 已取消：状态保持取消说明，只推进同路径队列
            if let pending = pendingUploads[taskID] {
                advanceUploadQueue(remotePath: pending.remotePath)
            }
            return
        }
        activeTasks[pending.transferID] = nil
        defer { advanceUploadQueue(remotePath: pending.remotePath) }
        if let error {
            let text = Self.chinese(error, action: "上传")
            updateTransfer(pending.transferID) {
                $0.state = .failed; $0.detail = text; $0.progress = nil
            }
            SharedLog.add("远程网盘", "上传失败 \(pending.fileName)：\(text)")
            return
        }
        if status == 201 || status == 204 || status == 200 {
            updateTransfer(pending.transferID) {
                $0.state = .done; $0.progress = 1
                $0.detail = status == 204 ? "已上传（覆盖了同名文件）" : "已上传"
            }
            SharedLog.add("远程网盘", "上传完成 \(pending.fileName)")
        } else {
            let text = Self.statusMessage(status, action: "上传")
            updateTransfer(pending.transferID) {
                $0.state = .failed; $0.detail = text; $0.progress = nil
            }
            SharedLog.add("远程网盘", "上传失败 \(pending.fileName)：\(text)")
        }
    }
}


/// URLSession 代理：认证挑战应答 + 下载/上传进度与收尾。
/// 回调在系统队列，先同步搬走下载临时文件，再跳主线程通知 store。
/// #37：凭据带配置源 origin，挑战来源不符不答；跨源重定向
/// 剥离 Authorization。#49：进度回调 0.25s 节流。
private final class RemoteDAVDelegate: NSObject, URLSessionTaskDelegate,
                                       URLSessionDownloadDelegate,
                                       URLSessionDataDelegate {
    weak var store: RemoteDAVStore?
    private let lock = NSLock()
    private var credentials: [Int: (credential: URLCredential,
                                    origin: URL)] = [:]
    private var downloadStaging: [Int: URL] = [:]
    /// 数据请求（PROPFIND 等）的收尾 handler 与分块累积缓冲。
    /// 累积超上限立即取消任务并报错（#49），不无上限进内存。
    private var dataHandlers: [Int: (Data?, Int, Error?) -> Void] = [:]
    private var dataBuffers: [Int: Data] = [:]
    private var dataCaps: [Int: Int64] = [:]
    private var dataOverflow: Set<Int> = []
    private var lastProgressAt: [Int: Date] = [:]

    func register(credential: URLCredential, origin: URL, taskID: Int) {
        lock.lock()
        credentials[taskID] = (credential, origin)
        lock.unlock()
    }
    func unregister(taskID: Int) {
        lock.lock()
        credentials[taskID] = nil
        lastProgressAt[taskID] = nil
        lock.unlock()
    }
    func registerDataHandler(taskID: Int, cap: Int64,
                             handler: @escaping (Data?, Int, Error?) -> Void) {
        lock.lock()
        dataHandlers[taskID] = handler
        dataBuffers[taskID] = Data()
        dataCaps[taskID] = cap
        lock.unlock()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        let taskID = dataTask.taskIdentifier
        lock.lock()
        guard dataHandlers[taskID] != nil else {
            lock.unlock()
            return
        }
        var buffer = dataBuffers[taskID] ?? Data()
        buffer.append(data)
        let cap = dataCaps[taskID] ?? Int64.max
        let overflow = Int64(buffer.count) > cap
        if overflow {
            dataOverflow.insert(taskID)
            dataBuffers[taskID] = Data()
        } else {
            dataBuffers[taskID] = buffer
        }
        lock.unlock()
        if overflow { dataTask.cancel() }
    }
    /// 取消传输时丢弃已搬到暂存区的下载文件（#21）。
    func discardStaging(taskID: Int) {
        lock.lock()
        let staging = downloadStaging.removeValue(forKey: taskID)
        lock.unlock()
        if let staging {
            TempCleaner.unregisterActive(staging)
            try? FileManager.default.removeItem(at: staging)
        }
    }
    private func credentialEntry(taskID: Int)
        -> (credential: URLCredential, origin: URL)? {
        lock.lock(); defer { lock.unlock() }
        return credentials[taskID]
    }
    /// 进度节流：同一任务 0.25s 内只报一次（完成 100% 必报）。
    private func shouldReportProgress(taskID: Int,
                                      fraction: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        if fraction < 1, let last = lastProgressAt[taskID],
           now.timeIntervalSince(last) < 0.25 {
            return false
        }
        lastProgressAt[taskID] = now
        return true
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (
                        URLSession.AuthChallengeDisposition,
                        URLCredential?) -> Void) {
        if challenge.previousFailureCount > 0 {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        // #37：只应答配置源的挑战。protectionSpace 的
        // host/protocol/port 与注册 origin 不符（跨源重定向
        // 到第三方等）一律不给凭据。
        guard let entry = credentialEntry(taskID: task.taskIdentifier)
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let space = challenge.protectionSpace
        var components = URLComponents()
        components.scheme = space.protocol
        components.host = space.host
        components.port = space.port > 0 ? space.port : nil
        guard let challengeURL = components.url,
              RemoteDAVStore.isSameOrigin(challengeURL, as: entry.origin)
        else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, entry.credential)
    }

    /// #37：跨源重定向剥离 Authorization，不把 Basic 凭据
    /// 带给第三方；同源（含 http→https 升级）照常跟随。
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let from = task.currentRequest?.url ?? response.url,
              let to = request.url,
              !RemoteDAVStore.isSameOrigin(to, as: from) else {
            completionHandler(request)
            return
        }
        var stripped = request
        stripped.setValue(nil, forHTTPHeaderField: "Authorization")
        completionHandler(stripped)
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten)
            / Double(totalBytesExpectedToWrite)
        let taskID = downloadTask.taskIdentifier
        guard shouldReportProgress(taskID: taskID, fraction: fraction)
        else { return }
        Task { @MainActor in
            self.store?.noteProgress(taskID: taskID, fraction: fraction)
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let staging = SKDirs.staging.appendingPathComponent(
            "davdl-\(UUID().uuidString).bin")
        TempCleaner.registerActive(staging)
        try? FileManager.default.removeItem(at: staging)
        do {
            try FileManager.default.moveItem(at: location, to: staging)
            lock.lock()
            downloadStaging[downloadTask.taskIdentifier] = staging
            lock.unlock()
        } catch {
            TempCleaner.unregisterActive(staging)
            // 搬运失败时 didComplete 会带状态，store 按失败处理
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let fraction = Double(totalBytesSent)
            / Double(totalBytesExpectedToSend)
        let taskID = task.taskIdentifier
        guard shouldReportProgress(taskID: taskID, fraction: fraction)
        else { return }
        Task { @MainActor in
            self.store?.noteProgress(taskID: taskID, fraction: fraction)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        let taskID = task.taskIdentifier
        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        lock.lock()
        let staging = downloadStaging.removeValue(forKey: taskID)
        let dataHandler = dataHandlers.removeValue(forKey: taskID)
        let buffer = dataBuffers.removeValue(forKey: taskID)
        let cap = dataCaps.removeValue(forKey: taskID) ?? 0
        let overflow = dataOverflow.remove(taskID) != nil
        lock.unlock()
        if let dataHandler {
            if let staging {
                TempCleaner.unregisterActive(staging)
                try? FileManager.default.removeItem(at: staging)
            }
            if overflow {
                dataHandler(nil, status, RemoteDAVError.message(
                    "服务器返回的数据过大（超过 \(SourcesStore.sizeText(cap))），已拒绝。目录文件太多时分小目录打开，或确认填的是 WebDAV 地址。"))
            } else {
                dataHandler(buffer, status, error)
            }
            return
        }
        let isDownload = task is URLSessionDownloadTask
        let isUpload = task is URLSessionUploadTask
        Task { @MainActor in
            if isDownload {
                self.store?.noteDownloadFinished(
                    taskID: taskID, staging: staging,
                    status: status, error: error)
            } else if isUpload {
                self.store?.noteUploadFinished(
                    taskID: taskID, status: status, error: error)
            } else if let staging {
                TempCleaner.unregisterActive(staging)
                try? FileManager.default.removeItem(at: staging)
            }
        }
    }
}

// MARK: - PROPFIND XML 解析

enum RemoteDAVParser {
    static func parse(data: Data, requestURL: URL) throws -> [RemoteDAVItem] {
        let delegate = ParserDelegate(requestURL: requestURL)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        guard parser.parse() else {
            throw RemoteDAVError.message(
                "服务器返回的不是 WebDAV 目录数据。确认填的是 WebDAV 地址，不是网页分享链接。")
        }
        let requestPath = normalizedPath(requestURL)
        var items = delegate.items.filter {
            normalizedPath($0.url) != requestPath
        }
        items.sort {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return items
    }

    private static func normalizedPath(_ url: URL) -> String {
        var path = url.path.removingPercentEncoding ?? url.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        let requestURL: URL
        var items: [RemoteDAVItem] = []
        private var href: String?
        private var displayName: String?
        private var isCollection = false
        private var contentLength: Int64 = 0
        private var modified: Date?
        private var currentElement = ""
        private var text = ""
        private var inResponse = false

        init(requestURL: URL) { self.requestURL = requestURL }

        private func localName(_ element: String) -> String {
            element.split(separator: ":").last.map(String.init) ?? element
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String]) {
            let name = localName(elementName)
            currentElement = name
            text = ""
            switch name {
            case "response":
                inResponse = true
                href = nil; displayName = nil; isCollection = false
                contentLength = 0; modified = nil
            case "collection":
                if inResponse { isCollection = true }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName: String?) {
            let name = localName(elementName)
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "href": href = value
            case "displayname": displayName = value
            case "getcontentlength": contentLength = Int64(value) ?? 0
            case "getlastmodified": modified = Self.parseDate(value)
            case "response":
                inResponse = false
                finishItem()
            default:
                break
            }
            if currentElement == name { text = "" }
        }

        private func finishItem() {
            guard let href, !href.isEmpty else { return }
            let url: URL?
            if href.lowercased().hasPrefix("http://")
                || href.lowercased().hasPrefix("https://") {
                url = URL(string: href)
            } else {
                url = URL(string: href, relativeTo: requestURL)?.absoluteURL
            }
            guard let url else { return }
            // #37：跨源 href 直接丢弃，不进列表、不给下载/删除
            // 入口，凭据更不会发过去（恶意服务器引流第三方）。
            guard RemoteDAVStore.isSameOrigin(url, as: requestURL)
            else { return }
            var name = displayName ?? ""
            if name.isEmpty {
                name = url.lastPathComponent.removingPercentEncoding
                    ?? url.lastPathComponent
            }
            if name.isEmpty { name = url.host ?? "未命名" }
            items.append(RemoteDAVItem(
                name: name, url: url, isDirectory: isCollection,
                size: contentLength, modified: modified))
        }

        // #49：formatter 静态复用（每条新建 + 试 3 格式是
        // 大目录卡顿主因）。格式固定不改，DateFormatter
        // 本身线程安全，后台解析并发用没问题。
        private static let formatters: [DateFormatter] = [
            "EEE, dd MMM yyyy HH:mm:ss 'GMT'",
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "yyyy-MM-dd'T'HH:mm:ss'Z'",
        ].map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            return formatter
        }

        private static func parseDate(_ text: String) -> Date? {
            for formatter in formatters {
                if let date = formatter.date(from: text) { return date }
            }
            return nil
        }
    }
}

// MARK: - 页面

struct RemoteDAVServersView: View {
    @ObservedObject private var store = RemoteDAVStore.shared
    @State private var editing: RemoteDAVServer?
    @State private var adding = false
    @State private var pendingDelete: RemoteDAVServer?

    var body: some View {
        List {
            Section {
                Text("添加远程 WebDAV 服务器（自建 NAS、网盘的 WebDAV 接口等），浏览目录、把 IPA 下载进文件工作台签装，或把工作台文件上传上去。密码只存本机钥匙串。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button { adding = true } label: {
                    Label("添加服务器", systemImage: "plus.circle")
                }
            }
            Section("我的服务器（\(store.servers.count)）") {
                if store.servers.isEmpty {
                    EmptyGuide(icon: "externaldrive.badge.icloud",
                               title: "还没有远程网盘",
                               detail: "点上面添加：填 WebDAV 地址、用户名、密码，先测试连接再保存。")
                }
                ForEach(store.servers) { server in
                    if let base = server.baseURL {
                        NavigationLink {
                            RemoteDAVBrowserView(server: server, dirURL: base,
                                                 title: server.name)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(server.name).font(SKText.rowTitleStrong)
                                Text(server.urlString)
                                    .font(SKText.footnote)
                                    .foregroundStyle(SKPalette.inkSecondary)
                                    .lineLimit(1)
                                Text("用户 \(server.username)")
                                    .font(SKText.footnote)
                                    .foregroundStyle(SKPalette.inkTertiary)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button("删除", role: .destructive) {
                                pendingDelete = server
                            }
                            Button("编辑") { editing = server }
                        }
                    }
                }
            }
            if !store.transfers.isEmpty {
                Section("传输记录") {
                    ForEach(store.transfers) { transfer in
                        transferRow(transfer)
                    }
                    if store.transfers.contains(where: { $0.state != .running }) {
                        Button("清除已结束记录") {
                            store.clearFinishedTransfers()
                        }
                    }
                }
            }
        }
        .skListStyle()
        .navigationTitle("远程网盘")
        .sheet(isPresented: $adding) {
            RemoteDAVServerForm(existing: nil)
        }
        .sheet(item: $editing) { server in
            RemoteDAVServerForm(existing: server)
        }
        .confirmationDialog("删除这台服务器？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let server = pendingDelete { store.delete(server) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("只删本机保存的地址和密码，服务器上的文件不动。")
        }
    }

    private func transferRow(_ transfer: RemoteTransfer) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: transfer.state == .done
                      ? "checkmark.circle"
                      : transfer.state == .failed
                          ? "exclamationmark.circle" : "arrow.up.arrow.down.circle")
                    .foregroundStyle(transfer.state == .done
                                     ? SKPalette.healthy
                                     : transfer.state == .failed
                                         ? SKPalette.critical
                                         : SKPalette.rowIcon)
                Text(transfer.title).font(SKText.rowTitle).lineLimit(1)
            }
            if transfer.state == .running {
                if let progress = transfer.progress {
                    ProgressView(value: progress)
                    Text("\(Int(progress * 100))%")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            Text(transfer.detail).font(.footnote)
                .foregroundStyle(transfer.state == .failed ? SKPalette.critical : .secondary)
            if transfer.state == .running {
                Button("取消传输", role: .destructive) {
                    store.cancelTransfer(id: transfer.id)
                }
                .font(.footnote)
                .buttonStyle(SKSmallButtonStyle())
            }
        }
        .padding(.vertical, 2)
    }
}

struct RemoteDAVServerForm: View {
    var existing: RemoteDAVServer?
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = RemoteDAVStore.shared
    @State private var name = ""
    @State private var urlText = ""
    @State private var username = ""
    @State private var password = ""
    @State private var testing = false
    @State private var testResult: String?
    @State private var testOK = false

    var body: some View {
        NavigationStack {
            Form {
                Section("服务器") {
                    TextField("名称（可空，默认用域名）", text: $name)
                    TextField("WebDAV 地址，如 https://example.com/dav/",
                              text: $urlText)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("用户名", text: $username)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("密码 / 应用专用密码", text: $password)
                }
                // #23：测试中锁表单，测试结果对应当前参数，
                // 不会出现测的是旧地址、保存的是新地址
                .disabled(testing)
                if urlText.lowercased().hasPrefix("http://") {
                    Section {
                        Text("这是 http 明文地址：账号密码和文件内容在网络上明文传输。局域网 NAS 可以用；公网服务器请换 https 地址（公网 http 还会被系统拦截）。")
                            .font(.footnote).foregroundStyle(SKPalette.warning)
                    }
                }
                Section {
                    Button(testing ? "测试中…" : "测试连接") { test() }
                        .disabled(testing || urlText.isEmpty)
                    if let testResult {
                        Text(testResult).font(.footnote)
                            .foregroundStyle(testOK ? SKPalette.healthy : SKPalette.critical)
                    }
                }
                Section {
                    Text("密码只存本机钥匙串，不上传、不进日志。网盘类服务常要单独生成 WebDAV 应用密码，用登录密码可能连不上。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(existing == nil ? "添加服务器" : "编辑服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(testing
                                  || RemoteDAVStore.normalizedURL(urlText) == nil
                                  || username.isEmpty)
                }
            }
            .onChange(of: urlText) { _, _ in testResult = nil; testOK = false }
            .onChange(of: username) { _, _ in testResult = nil; testOK = false }
            .onChange(of: password) { _, _ in testResult = nil; testOK = false }
            .onAppear {
                if let existing {
                    name = existing.name
                    urlText = existing.urlString
                    username = existing.username
                    password = store.password(for: existing)
                }
            }
        }
    }

    private func draft() -> RemoteDAVServer? {
        guard let url = RemoteDAVStore.normalizedURL(urlText) else { return nil }
        var server = existing ?? RemoteDAVServer(name: "", urlString: "",
                                                 username: "")
        server.urlString = url.absoluteString
        server.username = username.trimmingCharacters(in: .whitespaces)
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        server.name = trimmedName.isEmpty ? (url.host ?? "远程网盘") : trimmedName
        return server
    }

    private func test() {
        guard let server = draft() else {
            testOK = false
            testResult = "地址不合法：填完整的 WebDAV 地址，如 https://example.com/dav/"
            return
        }
        testing = true
        testResult = nil
        Task {
            let error = await store.test(server: server, password: password)
            testing = false
            testOK = error == nil
            testResult = error ?? "连接成功，可以保存了。"
        }
    }

    private func save() {
        guard let server = draft() else { return }
        // #22：钥匙串保存失败如实报错，不假装保存成功关页面
        if let error = store.save(server, password: password) {
            testOK = false
            testResult = error
            return
        }
        dismiss()
    }
}

struct RemoteDAVBrowserView: View {
    var server: RemoteDAVServer
    var dirURL: URL
    var title: String
    @ObservedObject private var store = RemoteDAVStore.shared
    @State private var items: [RemoteDAVItem] = []
    @State private var loading = true
    @State private var errorText: String?
    @State private var message: String?
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var showUploadPicker = false
    @State private var pendingDownload: RemoteDAVItem?
    @State private var pendingDelete: RemoteDAVItem?
    @State private var seenDoneTransfers: Set<String> = []
    /// 目录 load 代次（#23）：刷新/上传后刷新/删除后重载
    /// 乱序回来时只认最新一次，旧列表不复活、loading 不早关。
    @State private var loadGeneration = 0
    @State private var loadTask: Task<Void, Never>?

    var body: some View {
        List {
            Section {
                HStack(spacing: 18) {
                    Button { showUploadPicker = true } label: {
                        Label("上传工作台文件", systemImage: "arrow.up.circle")
                    }
                    Button { showNewFolder = true } label: {
                        Label("新建文件夹", systemImage: "folder.badge.plus")
                    }
                }
                .font(.footnote)
                .buttonStyle(SKSmallButtonStyle())
                if let message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
                let running = store.transfers.filter { $0.state == .running }
                ForEach(running) { transfer in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(transfer.title).font(SKText.secondary)
                        if let progress = transfer.progress {
                            ProgressView(value: progress)
                        } else {
                            ProgressView()
                        }
                    }
                }
            }
            Section(title) {
                if loading {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在打开目录…").foregroundStyle(.secondary)
                    }
                } else if let errorText {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(errorText).font(.footnote).foregroundStyle(SKPalette.critical)
                        Button("重试") { startLoad() }
                    }
                } else if items.isEmpty {
                    EmptyGuide(icon: "folder", title: "这个目录是空的",
                               detail: "点上面「上传工作台文件」把手机里的文件传上来。")
                }
                ForEach(items) { item in
                    row(item)
                }
            }
        }
        .skListStyle()
        .navigationTitle(title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { startLoad() } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .refreshable {
            startLoad()
            await loadTask?.value
        }
        .task { startLoad() }
        .onDisappear { loadTask?.cancel() }
        .onChange(of: store.transfers.map { $0.id + "\($0.state)" }) { _, _ in
            // 上传完成自动刷新目录
            let done = Set(store.transfers.filter { $0.state == .done }
                .map(\.id))
            if !done.subtracting(seenDoneTransfers).isEmpty {
                seenDoneTransfers = done
                startLoad()
            }
        }
        .alert("新建文件夹", isPresented: $showNewFolder) {
            TextField("文件夹名", text: $newFolderName)
            Button("取消", role: .cancel) { newFolderName = "" }
            Button("创建") {
                let name = newFolderName
                newFolderName = ""
                Task {
                    do {
                        try await store.createFolder(
                            server: server, at: dirURL, name: name)
                        message = "已新建文件夹「\(name)」。"
                        startLoad()
                    } catch {
                        message = RemoteDAVStore.chinese(
                            error, action: "新建文件夹")
                    }
                }
            }
        }
        .sheet(isPresented: $showUploadPicker) {
            RemoteDAVUploadPicker { file in
                showUploadPicker = false
                if items.contains(where: {
                    !$0.isDirectory && $0.name == file.name
                }) {
                    message = "服务器已有同名文件「\(file.name)」，上传会覆盖它。已开始上传，可在传输记录看进度。"
                } else {
                    message = "已开始上传「\(file.name)」，进度看上方/传输记录。"
                }
                if let error = store.upload(
                    server: server, fileURL: file.url, to: dirURL) {
                    message = error
                }
            }
        }
        .confirmationDialog("下载这个文件？", isPresented: Binding(
            get: { pendingDownload != nil },
            set: { if !$0 { pendingDownload = nil } }),
            titleVisibility: .visible) {
            Button("下载到文件工作台") {
                if let item = pendingDownload {
                    if let error = store.download(
                        server: server, item: item) {
                        message = error
                    } else {
                        message = "已开始下载「\(item.name)」，下完进文件工作台。"
                    }
                }
                pendingDownload = nil
            }
            Button("取消", role: .cancel) { pendingDownload = nil }
        } message: {
            if let item = pendingDownload {
                Text("「\(item.name)」\(item.size > 0 ? "（\(SourcesStore.sizeText(item.size))）" : "")会下载到手机文件工作台\(item.name.lowercased().hasSuffix(".ipa") ? "，下完点它可直接签装" : "")。")
            }
        }
        .confirmationDialog("删除服务器上的文件？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let item = pendingDelete {
                    Task {
                        do {
                            try await store.deleteItem(
                                server: server, item: item)
                            message = "已删除「\(item.name)」。"
                            startLoad()
                        } catch {
                            message = RemoteDAVStore.chinese(
                                error, action: "删除")
                        }
                    }
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            if let item = pendingDelete {
                Text("「\(item.name)」会从服务器上删掉\(item.isDirectory ? "（含里面全部文件）" : "")，不可恢复。确定删？")
            }
        }
    }

    @ViewBuilder
    private func row(_ item: RemoteDAVItem) -> some View {
        if item.isDirectory {
            NavigationLink {
                RemoteDAVBrowserView(server: server, dirURL: item.url,
                                     title: item.name)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(SKPalette.rowIcon)
                    Text(item.name).font(SKText.rowTitle).lineLimit(1)
                }
            }
            .swipeActions(edge: .trailing) {
                Button("删除", role: .destructive) { pendingDelete = item }
            }
        } else {
            HStack(spacing: 12) {
                Image(systemName: item.name.lowercased().hasSuffix(".ipa")
                      ? "app.badge" : "doc")
                    .foregroundStyle(SKPalette.rowIcon)
                    .frame(width: 36, height: 36)
                    .background(SKPalette.surfaceSecondary,
                                in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(SKText.rowTitle).lineLimit(1)
                    Text(detailText(item)).font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkSecondary)
                }
                Spacer()
                Image(systemName: "arrow.down.circle")
                    .foregroundStyle(SKPalette.rowIcon)
            }
            .contentShape(Rectangle())
            .onTapGesture { pendingDownload = item }
            .swipeActions(edge: .trailing) {
                Button("删除", role: .destructive) { pendingDelete = item }
                Button("下载") { pendingDownload = item }
            }
        }
    }

    private func detailText(_ item: RemoteDAVItem) -> String {
        var parts: [String] = []
        if item.size > 0 { parts.append(SourcesStore.sizeText(item.size)) }
        if let modified = item.modified {
            parts.append(modified.formatted(date: .abbreviated,
                                            time: .shortened))
        }
        return parts.isEmpty ? "文件" : parts.joined(separator: " · ")
    }

    private func startLoad() {
        loadTask?.cancel()
        loadTask = Task { await load() }
    }

    private func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        loading = true
        errorText = nil
        do {
            let loaded = try await store.list(server: server, at: dirURL)
            guard generation == loadGeneration, !Task.isCancelled
            else { return }
            items = loaded
        } catch {
            guard generation == loadGeneration, !Task.isCancelled
            else { return }
            // 取消不是错误，不给用户看「已取消」
            if (error as NSError).code != NSURLErrorCancelled {
                errorText = RemoteDAVStore.chinese(error, action: "打开目录")
            }
        }
        if generation == loadGeneration {
            loading = false
        }
    }
}

/// 上传选择器：从文件工作台选一个文件。
struct RemoteDAVUploadPicker: View {
    var onPick: (WorkbenchFile) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var workbench = WorkbenchStore.shared

    var body: some View {
        NavigationStack {
            List {
                if workbench.files.isEmpty {
                    EmptyGuide(icon: "folder", title: "工作台还没有文件",
                               detail: "先去文件工作台导入，或下载一个 IPA，再回来上传。")
                }
                ForEach(workbench.files) { file in
                    Button { onPick(file) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: file.icon)
                                .foregroundStyle(SKPalette.rowIcon)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(file.name).font(SKText.rowTitle)
                                    .foregroundStyle(SKPalette.ink)
                                    .lineLimit(1)
                                Text("\(file.origin) · \(SourcesStore.sizeText(file.size))")
                                    .font(SKText.footnote)
                                    .foregroundStyle(SKPalette.inkSecondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .skListStyle()
            .navigationTitle("选要上传的文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear { workbench.refresh() }
        }
    }
}
