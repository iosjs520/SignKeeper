// SPDX-License-Identifier: AGPL-3.0-only
import AVFoundation
import CryptoKit
import Foundation
import Minimuxer
import DeviceGatewayAPI
import Network
import Security
import UIKit
import UserNotifications

/// 配对文件来源（主 App 版），三条路任一即可，已有就不重复要求配对：
/// 1. 安装包内嵌交接（pairing-record.plist，SideStore/AltStore
///    同款），首启读出存自己钥匙串，用户零额外步骤；
/// 2. 主 App 内置自配对：复用已真机
///    验证的 minimuxer wirelessPair 流程，主 App 自己宣告、用户去
///    设置 → 开发者模式点配对输 6 位码，配对文件存主 App 自己钥匙串。
///    自配对宣告走本地网络，不依赖回环隧道；配对完验证通道才需要通道。
/// 3. 设置页手动导入配对文件（电脑生成，iOS 17.4–26 首次配对走这条）。
/// 配对文件是设备凭据：不进日志；嵌包意味着别把已签的主 App 包分享给别人。
enum PairingStore {
    private static let service = "com.iosjs520.signkeeper.pairing"
    private static let account = "rppairing-record"
    private static let sourceKey = "pairing.source.v1"

    /// 配对文件来源（只用于设置页展示，不含凭据内容）。
    static func sourceText() -> String? {
        UserDefaults.standard.string(forKey: sourceKey)
    }

    static func save(_ content: String, source: String? = nil) throws {
        let data = Data(content.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw InstallFlowError.message("配对文件存钥匙串失败（\(status)），截图日志页发回。")
        }
        if let source {
            UserDefaults.standard.set(source, forKey: sourceKey)
        }
    }

    /// 已导入过的嵌包配对文件哈希（防回滚，见 load）。
    private static let importedBundleHashKey = "pairing.importedBundleHash.v1"

    private static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var existing: String?
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data, let text = String(data: data, encoding: .utf8),
           !text.isEmpty {
            existing = text
        }
        // 安装包内嵌交接（pairing-record.plist）：以嵌包为准，但同一嵌包只
        // 导入一次，防旧包把用户后来自配对/手动导入的新配对盖回去：
        // - 嵌包哈希没见过 = 首次安装或重新签装交接了新配对，
        //   覆盖钥匙串旧记录（2026-12-19 真机：安装包重配后主 App 钥匙串
        //   留旧记录、旧 load 只在钥匙串为空时导入，新交接永远盖不掉，
        //   pair verify 必失败）；
        // - 嵌包哈希见过 = 还是这个安装包，钥匙串里可能是用户之后自配对
        //   的新记录，一律不覆盖；用户删了配对也不会被旧嵌包复活；
        // - 升级迁移边角：旧版导入过但没记哈希，且来源是自配对/手动导入
        //   且内容不同——不覆盖，只补记哈希，避免修版首启先回滚一次。
        if let url = Bundle.main.url(forResource: "pairing-record", withExtension: "plist"),
           let bundled = try? String(contentsOf: url, encoding: .utf8), !bundled.isEmpty {
            let hash = sha256Hex(bundled)
            let seenHash = UserDefaults.standard.string(forKey: importedBundleHashKey)
            if seenHash != hash {
                let source = sourceText()
                if let existing, existing != bundled,
                   seenHash == nil, (source == "自配对" || source == "手动导入" || source == "备份恢复") {
                    UserDefaults.standard.set(hash, forKey: importedBundleHashKey)
                    SharedLog.add("配对", "安装包里的交接配对与本机现有配对不同，但现有配对来自\(source ?? "本机")，不覆盖（防旧包回滚）")
                    return existing
                }
                do {
                    if existing != bundled {
                        try save(bundled, source: "安装包交接")
                        SharedLog.add("配对", existing == nil
                            ? "已从安装包导入交接的配对文件并存钥匙串"
                            : "安装包交接了新配对文件，已覆盖钥匙串里的旧配对记录")
                    }
                    UserDefaults.standard.set(hash, forKey: importedBundleHashKey)
                    return bundled
                } catch {
                    // 存钥匙串失败不记哈希，下次 load 再试；本次先用嵌包内容。
                    SharedLog.add("配对", "安装包交接配对存钥匙串失败，本次先用安装包里的配对：\(error.localizedDescription)")
                    return bundled
                }
            }
        }
        return existing
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        UserDefaults.standard.removeObject(forKey: sourceKey)
        // 不清 importedBundleHash：删了就是删了，同一安装包的旧嵌包
        // 不能在下次 load 时把配对复活；重新签装（哈希变化）才再交接。
    }
}

/// 配对期间的后台保活（复用 PairingManager 同款实现，自有代码）：
/// 配对码在「设置」连进来之后才生成；用户切到设置时本 App 若被系统挂起，
/// 监听进程冻结、码永远不生成。用 audio 后台模式播无声循环保活
/// （仅配对期间，结束即停），配对码经本地通知直接发到设置界面上。
@MainActor
final class PairingKeepAlive {
    static let shared = PairingKeepAlive()
    private var player: AVAudioPlayer?
    private var bgTask: UIBackgroundTaskIdentifier = .invalid

    func start() {
        guard player == nil else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, options: [.mixWithOthers])
            try session.setActive(true)
            let p = try AVAudioPlayer(data: Self.silentWav())
            p.numberOfLoops = -1
            p.volume = 0.01
            p.prepareToPlay()
            p.play()
            player = p
            SharedLog.add("配对", "后台保活已开启（无声音频，切到设置不会被挂起）")
        } catch {
            SharedLog.add("配对", "后台保活开启失败：\(error.localizedDescription)（切到设置后可能被挂起）")
        }
        if bgTask == .invalid {
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "pairing") { [weak self] in
                Task { @MainActor in self?.endBgTask() }
            }
        }
    }

    func stop() {
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        endBgTask()
        SharedLog.add("配对", "后台保活已关闭")
    }

    private func endBgTask() {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    /// 1 秒近乎无声的 WAV（44.1kHz/16bit 单声道，极低振幅），代码生成不带资源文件。
    private static func silentWav() -> Data {
        let sampleRate = 44100
        let frames = sampleRate
        var data = Data()
        func append32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func append16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        let byteCount = frames * 2
        data.append("RIFF".data(using: .ascii)!); append32(UInt32(36 + byteCount))
        data.append("WAVEfmt ".data(using: .ascii)!); append32(16); append16(1); append16(1)
        append32(UInt32(sampleRate)); append32(UInt32(sampleRate * 2)); append16(2); append16(16)
        data.append("data".data(using: .ascii)!); append32(UInt32(byteCount))
        for i in 0..<frames {
            let sample = Int16(sin(Double(i) / Double(sampleRate) * 2 * .pi * 20) * 30)
            append16(UInt16(bitPattern: sample))
        }
        return data
    }
}

/// 本地通知：配对码生成时直接弹到设置界面上（码只进通知与页面大字，不进持久日志）。
enum PairingNotify {
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            SharedLog.add("配对", "通知权限：\(granted ? "已允许" : "未允许（码只能切回本 App 看）")")
        }
    }

    static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "pairing-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

/// 设备通道：经安装包回环隧道（10.7.0.1）+ 配对文件
/// 对话本机安装服务。主 App 无隧道权限也不需要——通道是系统 VPN，
/// 流量按目的地路由。自配对复用已真机验证的 minimuxer
/// wirelessPair 流程（设备通道组件 minimuxer，AGPL-3.0，见 NOTICE.md）。

/// RemotePairing 服务发现 + 四阶段诊断（2026-12-19，GPT 分析评估后落地）：
/// 阶段1 发现（Bonjour 完整记录）→ 阶段2 原始 TCP 探活（只记录、不作门禁，
/// 2026-12-18 教训：探活当门禁是 bug）→ 阶段3 minimuxer 握手
/// （tunnel_create_rppairing，TCP+pair verify 在 Rust 层合并）→
/// 阶段4 服务调用（fetchUDID / lockdownd_connect_rsd）。
/// 不采用 GPT 的 requiredInterfaceType=.cellular 探针：那会绕开回环隧道、
/// 必然误报；探活连的必须是隧道对端 10.7.0.1、走系统默认路由。
/// 也不采用 CoreDeviceProxy：它需要先有 lockdown 控制通道才能启动隧道
/// 服务，蜂窝下缺的正是这条通道，鸡生蛋（见 CELLULAR-EVIDENCE 追加）。
final class RemotePairingDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    struct Record: Sendable {
        var name: String
        var hostName: String
        var port: Int
        var txt: String
        var addresses: String
        var note: String
        var logText: String {
            "服务名=\(name) host=\(hostName.isEmpty ? "无" : hostName) "
                + "端口=\(port > 0 ? String(port) : "未解析") "
                + "地址=\(addresses.isEmpty ? "无" : addresses) "
                + "TXT=\(txt.isEmpty ? "无" : txt)"
                + (note.isEmpty ? "" : " 备注=\(note)")
        }
    }

    struct Result: Sendable {
        var records: [Record]
        var ports: [UInt16]
        var elapsedMs: Int
        var searchError: String?
    }

    private var browser: NetServiceBrowser?
    private var services: [NetService] = []
    private var records: [String: Record] = [:]
    private var searchError: String?
    private var continuation: CheckedContinuation<Result, Never>?
    private var startedAt = Date()
    private var finished = false

    // 强引用保留到 finish：NetServiceBrowser/NetService 的 delegate 都是弱引用，
    // 旧实现 discoverPorts 里 d 是局部变量，闭包一返回就可能被释放、
    // continuation 永不恢复，界面一直转圈「没反应」。这里显式保活。
    private static let retainedLock = NSLock()
    private static var retained: [ObjectIdentifier: RemotePairingDiscovery] = [:]

    static func discover(timeout: TimeInterval = 4) async -> Result {
        await withCheckedContinuation { cont in
            let d = RemotePairingDiscovery()
            d.continuation = cont
            d.startedAt = Date()
            retainedLock.lock()
            retained[ObjectIdentifier(d)] = d
            retainedLock.unlock()
            d.start(timeout: timeout)
        }
    }

    private func start(timeout: TimeInterval) {
        let b = NetServiceBrowser()
        browser = b
        b.delegate = self
        b.schedule(in: .main, forMode: .common)
        b.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.finish()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        browser?.stop()
        for s in services { s.stop() }
        let list = records.values.sorted { $0.name < $1.name }
        let ports = Array(Set(list.compactMap { r -> UInt16? in
            (r.port > 0 && r.port <= 65535) ? UInt16(r.port) : nil
        })).sorted()
        let result = Result(
            records: list,
            ports: ports,
            elapsedMs: ChannelDiagnostics.elapsedMs(since: startedAt),
            searchError: searchError)
        Self.retainedLock.lock()
        Self.retained.removeValue(forKey: ObjectIdentifier(self))
        Self.retainedLock.unlock()
        continuation?.resume(returning: result)
        continuation = nil
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service)
        if records[service.name] == nil {
            records[service.name] = Record(name: service.name, hostName: "",
                                           port: -1, txt: "", addresses: "",
                                           note: "已发现，解析中")
        }
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: 3)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        if var r = records[service.name] {
            r.note = "发现后又消失（didRemove）"
            records[service.name] = r
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        searchError = "Bonjour 搜索启动失败：\(errorDict)"
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        records[sender.name] = Record(
            name: sender.name,
            hostName: sender.hostName ?? "",
            port: sender.port,
            txt: Self.txtText(sender),
            addresses: (sender.addresses ?? []).compactMap(Self.addressText)
                .joined(separator: ","),
            note: "")
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        var r = records[sender.name] ?? Record(name: sender.name, hostName: "",
                                               port: -1, txt: "", addresses: "", note: "")
        r.hostName = sender.hostName ?? r.hostName
        r.note = "解析失败：\(errorDict)"
        records[sender.name] = r
    }

    /// TXT 全量记录（键=值）；长值截断并注明长度，防把认证标签类凭据整段写进可分享日志。
    private static func txtText(_ service: NetService) -> String {
        guard let data = service.txtRecordData() else { return "" }
        let dict = NetService.dictionary(fromTXTRecord: data)
        return dict.keys.sorted().map { key in
            let raw = dict[key] ?? Data()
            let value = String(data: raw, encoding: .utf8) ?? "<非文本 \(raw.count) 字节>"
            let shown = value.count > 24
                ? "\(value.prefix(8))…(共\(value.count)字符，已截断)"
                : value
            return "\(key)=\(shown)"
        }.joined(separator: "; ")
    }

    private static func addressText(_ data: Data) -> String? {
        data.withUnsafeBytes { raw -> String? in
            guard let base = raw.baseAddress, raw.count >= MemoryLayout<sockaddr>.size else { return nil }
            let family = base.loadUnaligned(as: sockaddr.self).sa_family
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if family == sa_family_t(AF_INET), raw.count >= MemoryLayout<sockaddr_in>.size {
                var addr = base.loadUnaligned(as: sockaddr_in.self).sin_addr
                guard inet_ntop(AF_INET, &addr, &buffer, socklen_t(buffer.count)) != nil else { return nil }
                return String(cString: buffer)
            }
            if family == sa_family_t(AF_INET6), raw.count >= MemoryLayout<sockaddr_in6>.size {
                var addr = base.loadUnaligned(as: sockaddr_in6.self).sin6_addr
                guard inet_ntop(AF_INET6, &addr, &buffer, socklen_t(buffer.count)) != nil else { return nil }
                return String(cString: buffer)
            }
            return nil
        }
    }
}

/// 通道四阶段诊断工具：NWPath 快照 + 原始 TCP 探活 + 失败阶段判定。
/// 探活只记录、不作门禁；禁止 requiredInterfaceType 强制接口
/// （会绕开回环隧道误报），连隧道对端 10.7.0.1 走默认路由。
enum ChannelDiagnostics {
    struct ProbeResult: Sendable {
        var port: UInt16
        /// ready / refused / waiting / failed / timeout / cancelled
        var outcome: String
        var detail: String
        var elapsedMs: Int
        var isReady: Bool { outcome == "ready" }
        var logText: String {
            "\(TunnelConstants.peerAddress):\(port) \(outcome) \(elapsedMs)ms"
                + (detail.isEmpty ? "" : "（\(detail)）")
        }
    }

    static func elapsedMs(since start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
    }

    /// 一次性 NWPath 快照：状态/wifi/蜂窝/expensive/constrained/接口清单。
    static func pathSnapshot() async -> String {
        await withCheckedContinuation { cont in
            let queue = DispatchQueue(label: "signkeeper.path-snapshot")
            let monitor = NWPathMonitor()
            var done = false
            let finish: (String) -> Void = { text in
                // monitor 回调与超时都在同一串行队列上，done 无竞态
                guard !done else { return }
                done = true
                monitor.cancel()
                cont.resume(returning: text)
            }
            monitor.pathUpdateHandler = { path in
                let status: String
                switch path.status {
                case .satisfied: status = "satisfied"
                case .unsatisfied: status = "unsatisfied"
                case .requiresConnection: status = "requiresConnection"
                @unknown default: status = "unknown"
                }
                let ifaces = path.availableInterfaces
                    .map { "\($0.name):\($0.type)" }.joined(separator: ",")
                finish("status=\(status) wifi=\(path.usesInterfaceType(.wifi)) "
                    + "cellular=\(path.usesInterfaceType(.cellular)) "
                    + "expensive=\(path.isExpensive) constrained=\(path.isConstrained) "
                    + "ipv4=\(path.supportsIPv4) ipv6=\(path.supportsIPv6) "
                    + "接口=[\(ifaces)]")
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 1) {
                finish("NWPath 快照超时（1s 内无回调）")
            }
        }
    }

    /// 原始 TCP 探活单个端口（默认 3s）：ready/refused/waiting/failed/timeout
    /// + 错误码 + 耗时。waiting 视为本轮结果（IP 字面量无 DNS 等待，
    /// waiting 带 ECONNREFUSED 即服务没监听），不无限等系统重试。
    static func tcpProbe(port: UInt16, timeout: TimeInterval = 3) async -> ProbeResult {
        let start = Date()
        return await withCheckedContinuation { cont in
            let queue = DispatchQueue(label: "signkeeper.tcp-probe.\(port)")
            let connection = NWConnection(
                host: NWEndpoint.Host(TunnelConstants.peerAddress),
                port: NWEndpoint.Port(rawValue: port)!,
                using: .tcp)
            var finished = false
            let finish: (String, String) -> Void = { outcome, detail in
                queue.async {
                    guard !finished else { return }
                    finished = true
                    connection.cancel()
                    cont.resume(returning: ProbeResult(
                        port: port, outcome: outcome, detail: detail,
                        elapsedMs: elapsedMs(since: start)))
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish("ready", "")
                case .waiting(let error):
                    finish(isRefused(error) ? "refused" : "waiting",
                           "waiting \(errorText(error))")
                case .failed(let error):
                    finish(isRefused(error) ? "refused" : "failed", errorText(error))
                case .cancelled:
                    finish("cancelled", "")
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish("timeout", "") }
        }
    }

    /// 并行探活多个端口（候选端口 + 62078），按端口排序返回。
    static func tcpProbes(ports: [UInt16]) async -> [ProbeResult] {
        await withTaskGroup(of: ProbeResult.self) { group in
            for port in ports {
                group.addTask { await tcpProbe(port: port) }
            }
            var out: [ProbeResult] = []
            for await r in group { out.append(r) }
            return out.sorted { $0.port < $1.port }
        }
    }

    private static func isRefused(_ error: NWError) -> Bool {
        if case .posix(let code) = error, code == .ECONNREFUSED { return true }
        return "\(error)".lowercased().contains("refused")
    }

    private static func errorText(_ error: NWError) -> String {
        switch error {
        case .posix(let code): return "posix(\(code.rawValue) \(code)) \(error)"
        case .dns(let code): return "dns(\(code)) \(error)"
        case .tls(let code): return "tls(\(code)) \(error)"
        @unknown default: return "\(error)"
        }
    }

    /// 结合探活结果判定 minimuxer 失败落在哪一层，写进日志免得对着原始错误猜。
    static func stageVerdict(probe: ProbeResult?, error: Error) -> String {
        let raw = String(describing: error).lowercased()
        if let probe {
            switch probe.outcome {
            case "ready":
                return "判定：TCP 已通（探活 ready），失败在握手/服务层"
                    + "（pair verify / RSD / lockdown 无响应），不是端口没监听"
            case "refused":
                return "判定：refused＝包已回环但该端口没服务监听/端口不对"
                    + "（或服务只绑 en0 不接回环，待真机验证）"
            case "timeout", "waiting":
                return "判定：探活 \(probe.outcome)＝反射或路由问题，或服务不回包"
            default:
                break
            }
        }
        if raw.contains("refused") {
            return "判定：minimuxer 报 refused＝服务没监听/端口不对（或只绑 en0，待验证）"
        }
        if raw.contains("timeout") || raw.contains("timed out") {
            return "判定：minimuxer 超时＝反射/路由问题，或握手层无响应"
        }
        return "判定：探活与原始错误都不足以定层，看本轮四阶段日志对照"
    }
}

@MainActor
final class PairingManager: ObservableObject {
    static let shared = PairingManager()

    enum Phase: Equatable {
        case idle                 // 未配对
        case advertising          // 已宣告，等待用户去设置里点配对
        case waitingPin           // 已连接，等待 PIN 显示/输入
        case verifying            // 配对完成，正在验证通道
        case paired               // 已配对且通道验证通过
        case failed(String)       // 中文报错
    }

    @Published private(set) var phase: Phase = .idle
    /// 通道验证四阶段进度（轮次+当前阶段），验证/签装等待期间 UI 直接显示，
    /// 不让用户对着转圈猜；验证结束自动清空。
    @Published private(set) var verifyProgressText: String?
    @Published private(set) var pin: String?
    @Published private(set) var deviceSummary: String?
    /// 飞行兜底：飞行模式下已建隧道的时间。恢复蜂窝后新 TCP 探针
    /// 可能仍被系统拒，但已建隧道可用——currentDevice 据此放行直验。
    private(set) var channelEstablishedAt: Date?
    @Published private(set) var lastError: String?

    private var minimuxer: Minimuxer { Minimuxer.shared }

    private init() {
        // 已有配对文件（安装包内嵌交接/自配对/手动导入）就不重复要求配对。
        if PairingStore.load() != nil {
            phase = .paired
        }
        // 诊断：记录配对期间的前后台切换，判断是否被系统挂起。
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.phase == .advertising || self.phase == .waitingPin else { return }
                SharedLog.add("配对", "App 进入后台（保活运行中，等待设置连接）")
            }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.phase == .advertising || self.phase == .waitingPin else { return }
                SharedLog.add("配对", "App 回到前台")
            }
        }
    }

    var isPaired: Bool { PairingStore.load() != nil }

    /// 配对文件里本身就带本机 UDID（旧格式 UDID / rppairing identifier）。
    /// 注册设备只需要 UDID，不需要活通道：蜂窝下设备服务不应答时
    /// 也能直接注册，不再误报「未配对或隧道没开」（2026-12-19 真机）。
    /// 只回 UDID+设备名，UDID 不进日志。
    func storedDevice() -> (udid: String, name: String)? {
        // 1. 包内描述文件 ProvisionedDevices（「当前应用配置读取」）：
        //    主 App 用自己 ID 签、profile 必含本机 UDID，不依赖配对文件格式。
        if let udid = Self.embeddedProfileUDID() {
            return (udid: udid, name: UIDevice.current.name)
        }
        // 2. 配对文件递归找 UDID 字段（新格式嵌套，旧版只看顶层会漏）
        if let content = PairingStore.load(),
           let data = content.data(using: .utf8),
           let obj = try? PropertyListSerialization.propertyList(from: data, format: nil),
           let udid = Self.findUDID(in: obj) {
            return (udid: udid, name: UIDevice.current.name)
        }
        // 3. 已保存账号材料
        if let udid = AccountStore.loadAll().compactMap(\.deviceUDID).first, !udid.isEmpty {
            return (udid: udid, name: UIDevice.current.name)
        }
        return nil
    }

    static func isUDIDShape(_ v: String) -> Bool {
        let hex = v.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
        return (hex.count == 24 || hex.count == 40) && hex.allSatisfy { $0.isHexDigit }
    }

    static func findUDID(in obj: Any) -> String? {
        if let dict = obj as? [String: Any] {
            for key in ["UDID", "DeviceUDID", "deviceUDID", "udid"] {
                if let v = dict[key] as? String, isUDIDShape(v) {
                    return v.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            for v in dict.values { if let u = findUDID(in: v) { return u } }
        } else if let arr = obj as? [Any] {
            for v in arr { if let u = findUDID(in: v) { return u } }
        }
        return nil
    }

    /// embedded.mobileprovision 是 CMS 签名包，中间嵌 XML plist。
    static func embeddedProfileUDID() -> String? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)) else { return nil }
        let xml = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let plist = (try? PropertyListSerialization.propertyList(from: xml, format: nil))
                as? [String: Any],
              let devices = plist["ProvisionedDevices"] as? [String],
              devices.count == 1 else { return nil }
        // 只认单设备 profile（免费 ID 必是本机）；多设备 profile 分不清哪台是本机，不猜
        return devices.first { isUDIDShape($0) }
    }

    var isPairingInProgress: Bool {
        phase == .advertising || phase == .waitingPin || phase == .verifying
    }

    // MARK: - 自配对（iOS 27）

    /// 主 App 自己宣告配对服务，用户去 设置 → 隐私与安全性 → 开发者模式
    /// 点「与续签管家配对」输开机密码，6 位码经通知发到设置界面。
    /// 宣告走本地网络、不依赖回环隧道；失败不删已有配对文件。
    func startPairing() {
        guard !isPairingInProgress else { return }
        pin = nil
        phase = .advertising
        SharedLog.add("配对", "开始自配对宣告（等待设置里点「与续签管家配对」；码在设置连进来后才生成）")
        PairingNotify.requestPermission()
        PairingKeepAlive.shared.start()

        let outDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pairing-out", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        minimuxer.wirelessPair.onReadyToPair = { [weak self] _, port in
            Task { @MainActor in
                guard let self, self.phase == .advertising else { return }
                SharedLog.add("配对", "配对服务已宣告（监听端口 \(port)），可去设置里配对")
            }
        }
        minimuxer.wirelessPair.onPinReceived = { [weak self] pin in
            Task { @MainActor in
                guard let self else { return }
                self.pin = pin
                self.phase = .waitingPin
                SharedLog.add("配对", "设置已连入，6 位配对码已生成并经通知发出（不在日志记录内容）")
                PairingNotify.post(title: "配对码 \(pin)",
                                   body: "在设置里输入这 6 位码完成与续签管家的配对。")
            }
        }
        // 本流程 PIN 由本 App 显示、用户在设置里输入；若上游反向索要 PIN，
        // 不自动提交假码，直接报错提示重试，避免误配。
        minimuxer.wirelessPair.onRequestPin = { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                PairingKeepAlive.shared.stop()
                self.phase = .failed("配对流程方向异常（系统反向索要配对码）。请停止后重试；仍出现请截图日志页发回。")
                SharedLog.add("配对", "上游反向索要 PIN，已中止提示重试")
                self.minimuxer.wirelessPair.stop()
            }
        }

        minimuxer.wirelessPair.start(
            hostName: "续签管家",
            hostModel: "Mac17,7",
            outPath: outDir.path,
            resolveFileName: nil
        ) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let record):
                    await self.handlePaired(record: record)
                case .failure(let error):
                    PairingKeepAlive.shared.stop()
                    let message = Self.chineseError(error)
                    PairingNotify.post(title: "配对没成功", body: message)
                    self.phase = .failed(message)
                    SharedLog.add("配对", "配对失败：\(message)")
                }
            }
        }
    }

    func stopPairing() {
        PairingKeepAlive.shared.stop()
        minimuxer.wirelessPair.stop()
        pin = nil
        phase = isPaired ? .paired : .idle
        SharedLog.add("配对", "已停止配对")
    }

    private func handlePaired(record: PairedDeviceRecord) async {
        phase = .verifying
        pin = nil
        do {
            let content = try String(contentsOfFile: record.pairingFilePath, encoding: .utf8)
            try PairingStore.save(content, source: "自配对")
            SharedLog.add("配对", "自配对成功，配对文件已存主 App 钥匙串")
        } catch {
            PairingKeepAlive.shared.stop()
            let message = Self.chineseError(error)
            phase = .failed("配对完成但配对文件没存上：\(message)")
            SharedLog.add("配对", "配对文件保存失败：\(message)")
            return
        }
        // 配对文件已存；验证通道需要回环通道（任一），没开不算配对失败。
        do {
            _ = try await currentDevice()
            phase = .paired
            PairingKeepAlive.shared.stop()
            PairingNotify.post(title: "配对成功", body: "已配对，通道已验证。回续签管家继续。")
        } catch {
            PairingKeepAlive.shared.stop()
            let message = error.localizedDescription
            phase = .failed("配对文件已保存，但通道还没验证通过：\(message)")
            SharedLog.add("配对", "自配对已存文件，通道待验证：\(message)")
        }
    }

    /// 用已存配对文件重新验证通道（设置页「验证通道」走这里）。
    func verifyStoredPairing() async {
        guard isPaired else {
            phase = .failed("还没有配对文件，先完成一次配对（设置页「开始自配对」或手动导入）。")
            return
        }
        phase = .verifying
        do {
            _ = try await currentDevice()
            phase = .paired
        } catch {
            let message = error.localizedDescription
            phase = .failed("通道验证没通过：\(message)")
            SharedLog.add("配对", "通道验证失败：\(message)")
        }
    }

    /// 备份恢复配对文件后刷新状态展示（不验证通道，验证走 verifyStoredPairing）。
    func refreshPhaseFromStore() {
        phase = isPaired ? .paired : .idle
    }

    func deletePairing() {
        PairingStore.delete()
        deviceSummary = nil
        pin = nil
        phase = .idle
        SharedLog.add("配对", "已删除配对文件")
    }

    /// 探测回环通道是否通：TCP 连 10.7.0.1:62078，3 秒超时。
    /// 回环工具通了才算通；连不上提前给中文提示，
    /// 不等安装超时。细节判定见 LoopbackProbe。
    func probeTunnel() async -> Bool {
        await LoopbackProbe.probe(port: TunnelConstants.lockdowndPort) == .connected
    }

    /// 安装/注册设备前调用：预探只记录不作门禁 + 八轮四阶段配对通道验证，
    /// 返回 UDID 与设备名。等待期间 verifyProgressText 显示轮次与状态。
    func currentDevice() async throws -> (udid: String, name: String) {
        guard let content = PairingStore.load() else {
            throw InstallFlowError.message("还没有配对文件。去 设置 → 配对通道 点「开始自配对」（iOS 27，去设置里输 6 位码），或手动导入配对文件；包内带交接配对的会自动导入，不用这一步。")
        }
        // 预探 62078 只记录不作门禁（2026-12-18 教训：探活当门禁是 bug；
        // 62078 被拒不等于 rppairing 通道不通）。照常进八轮四阶段验证，
        // 轮内每轮都探候选端口+62078 并写日志；隧道没开时进度文案会
        // 提示开热点/Wi-Fi/隧道，起来自动继续。
        verifyProgressText = "正在预探回环端口，马上进入八轮通道验证…"
        let preProbe = await ChannelDiagnostics.tcpProbe(port: TunnelConstants.lockdowndPort)
        SharedLog.add("配对", "[阶段2/TCP探活] 进入验证前预探 \(preProbe.logText)（lockdown，只记录不作门禁）")
        do {
            let result = try await verifyChannel(pairingFileContent: content)
            lastError = nil
            return result
        } catch {
            let message = Self.chineseError(error)
            lastError = message
            throw InstallFlowError.message(message)
        }
    }

    /// 飞行兜底第一步（飞行模式下调用）：建隧道并记住时间。
    /// 与 currentDevice 同路，只是语义上标记为已建立通道。
    func establishChannel() async throws -> (udid: String, name: String) {
        let result = try await currentDevice()
        channelEstablishedAt = Date()
        return result
    }

    @discardableResult
    private func verifyChannel(pairingFileContent: String) async throws -> (udid: String, name: String) {
        // 2026-12-19 蜂窝 FetchUDID 攻坚 + 四阶段诊断（证据见
        // CELLULAR-EVIDENCE-20261218.md 追加）：
        // 1) 端口会漂移：每轮先 Bonjour 发现 _remotepairing._tcp 实际端口，
        //    候选 = 发现端口 + 49152，逐个 setPort 试，不再写死。
        // 2) 纯蜂窝下设备服务可能根本不应答（公开实测：VPN 通、服务不通，
        //    需 Wi-Fi；StosVPN 蜂窝直通是旧 lockdown 方向，不能套 rppairing）。
        //    所以失败不立刻判死：约 90 秒内每轮重新发现+重试，用户这期间开
        //    个人热点或连 Wi-Fi，服务起来后自动继续，不用重新点。
        // 3) endpoint 强制 10.7.0.1；探活只记录不作门禁（2026-12-18 根因）。
        // 4) 每轮日志四阶段齐全：网络路径→发现完整记录→TCP 探活
        //    （候选端口+62078，ready/refused/timeout+耗时）→minimuxer
        //    耗时+原始错误+定层判定；UI 同步显示轮次与状态，不对着转圈猜。
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var lastError: Error?
        let overallStart = Date()
        defer { verifyProgressText = nil }
        for attempt in 1...8 {
            let roundStart = Date()
            verifyProgressText = "第 \(attempt)/8 轮：正在查网络路径并发现设备服务（Bonjour）…"
            let path = await ChannelDiagnostics.pathSnapshot()
            SharedLog.add("配对", "[阶段0/网络] 第 \(attempt)/8 轮 \(path)")
            let discovery = await RemotePairingDiscovery.discover()
            var candidates = discovery.ports
            if !candidates.contains(49152) { candidates.append(49152) }
            if discovery.records.isEmpty {
                SharedLog.add("配对", "[阶段1/发现] 第 \(attempt)/8 轮 Bonjour 发现为空"
                    + "（\(discovery.elapsedMs)ms"
                    + (discovery.searchError.map { "，\($0)" } ?? "")
                    + "），候选只剩默认 49152")
            } else {
                for record in discovery.records {
                    SharedLog.add("配对", "[阶段1/发现] 第 \(attempt)/8 轮 \(record.logText)")
                }
                SharedLog.add("配对", "[阶段1/发现] 第 \(attempt)/8 轮发现耗时 \(discovery.elapsedMs)ms，"
                    + "候选端口 \(candidates.map(String.init).joined(separator: ","))")
            }
            verifyProgressText = discovery.ports.isEmpty
                ? "第 \(attempt)/8 轮：没发现设备服务端口，正在探活默认端口…"
                : "第 \(attempt)/8 轮：已发现端口 \(discovery.ports.map(String.init).joined(separator: ","))，正在探活回环端口…"
            var probePorts = candidates
            if !probePorts.contains(TunnelConstants.lockdowndPort) {
                probePorts.append(TunnelConstants.lockdowndPort)
            }
            let probes = await ChannelDiagnostics.tcpProbes(ports: probePorts)
            for probe in probes {
                SharedLog.add("配对", "[阶段2/TCP探活] 第 \(attempt)/8 轮 \(probe.logText)"
                    + (probe.port == TunnelConstants.lockdowndPort ? "（lockdown）" : "")
                    + "（只记录不作门禁）")
            }
            var roundErrors: [Error] = []
            for port in candidates {
                let probe = probes.first { $0.port == port }
                verifyProgressText = "第 \(attempt)/8 轮：端口 \(port) 探活 \(probe?.outcome ?? "无结果")，"
                    + "正在经 minimuxer 验证（握手+读 UDID）…"
                await minimuxer.core.bindConnectionConfig(ConnectionConfigBinding(
                    setTunnelIfaceIp: { _ in },
                    setTunnelPeerIp: { _ in },
                    setTunnelPeerSubnetMask: { _ in },
                    setTunnelPeerReachable: { _ in },
                    setTunnelIfaceSubnetMask: { _ in },
                    getRemoteServerIp: { "" },
                    setRemoteReachable: { _ in },
                    getOverrideTunnelPeerIp: { TunnelConstants.peerAddress },
                    setOverrideTunnelPeerReachable: { _ in },
                    getConnectionMode: { .localVPN },
                    // 恒等解析：默认 resolver 在探活失败时会把发现端口
                    // 重置回默认 49152（端口漂移时等于把候选改错），禁用。
                    resolveServicePort: { $0 }
                ))
                // start 前先定 endpoint+候选端口：core.start 内的网络观察
                // 探活要用候选端口而不是上一轮残留端口；start 后再断言
                // 一次，防观察者异步把 endpoint 清空/端口改掉（探活门禁竞态）。
                minimuxer.gateway.setDeviceEndpointIp(TunnelConstants.peerAddress)
                minimuxer.gateway.setPort(port, for: .rppairing)
                let stageStart = Date()
                var stage = "阶段3/minimuxer.start（tunnel_create_rppairing：TCP+pair verify）"
                do {
                    try await minimuxer.core.start(pairingFile: pairingFileContent, mountPath: docs.path)
                    let startMs = ChannelDiagnostics.elapsedMs(since: stageStart)
                    minimuxer.gateway.setDeviceEndpointIp(TunnelConstants.peerAddress)
                    minimuxer.gateway.setPort(port, for: .rppairing)
                    stage = "阶段4/fetchUDID（lockdownd_connect_rsd→读 UDID）"
                    let fetchStart = Date()
                    let udid = try await minimuxer.core.fetchUDID()
                    let fetchMs = ChannelDiagnostics.elapsedMs(since: fetchStart)
                    SharedLog.add("配对", "[阶段3+4/minimuxer] 第 \(attempt)/8 轮端口 \(port) 成功："
                        + "start \(startMs)ms，fetchUDID \(fetchMs)ms，本轮共 "
                        + "\(ChannelDiagnostics.elapsedMs(since: roundStart))ms")
                    let name = (try? await minimuxer.gateway.getLockdownValue(key: "DeviceName")) ?? "本机"
                    let version = (try? await minimuxer.gateway.getLockdownValue(key: "ProductVersion")) ?? "未知"
                    deviceSummary = "\(name) · iOS \(version) · UDID 后四位 \(String(udid.suffix(4)))"
                    channelEstablishedAt = Date()
                    SharedLog.add("配对", "通道验证通过（第 \(attempt) 轮，端口 \(port)）：\(deviceSummary!)")
                    return (udid: udid, name: name)
                } catch {
                    lastError = error
                    roundErrors.append(error)
                    SharedLog.add("配对", "[\(stage)] 第 \(attempt)/8 轮端口 \(port) 失败"
                        + "（本阶段 \(ChannelDiagnostics.elapsedMs(since: stageStart))ms）："
                        + "\(String(describing: error))；"
                        + ChannelDiagnostics.stageVerdict(probe: probe, error: error))
                }
            }
            // 一轮所有候选端口全是 PairVerifyFailed = 配对凭据失效/不一致，
            // 不是网络问题，重试 8 轮没意义，快速失败给重配指引。
            // 先逐个试完一轮候选再判，防邻居设备端口误报；只要有一个端口
            // 是 refused/timeout 等网络错误，就照常走满重试（服务可能没起来）。
            if !roundErrors.isEmpty, roundErrors.allSatisfy({ Self.isPairVerifyFailure($0) }) {
                SharedLog.add("配对", "第 \(attempt)/8 轮所有候选端口均 PairVerifyFailed："
                    + "配对凭据已失效或与本机不一致，不是网络问题，停止重试")
                throw lastError ?? InstallFlowError.message("配对凭据已失效，请重新配对")
            }
            if attempt < 8 {
                verifyProgressText = "第 \(attempt)/8 轮设备服务未应答，5 秒后第 \(attempt + 1) 轮自动重试；"
                    + "连上 Wi-Fi 最稳（家里/公司/别人的热点都算）；没 Wi-Fi 可先试只开 Wi-Fi 开关不连网、或自己开个人热点（实验性，不保证）；还不行就先联网备好、再开飞行模式走安装一步；服务起来会自动继续，不用重新点。"
                SharedLog.add("配对", "第 \(attempt)/8 轮未通（本轮 "
                    + "\(ChannelDiagnostics.elapsedMs(since: roundStart))ms），5 秒后自动重试"
                    + "（这期间连上 Wi-Fi 最稳（家里/公司/别人的热点都算）；没 Wi-Fi 可先试只开 Wi-Fi 开关不连网、或自己开个人热点（实验性，不保证）；还不行就先联网备好、再开飞行模式走安装一步，起来会自动继续）")
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        SharedLog.add("配对", "通道验证 8 轮全失败，总耗时 "
            + "\(ChannelDiagnostics.elapsedMs(since: overallStart))ms；"
            + "看上面每轮四阶段日志定层（发现空/探活 refused/探活 timeout/探活 ready 但握手失败）")
        throw lastError ?? InstallFlowError.message("通道验证自动发现端口重试 8 轮仍失败")
    }


    func importPairing(content: String) throws {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("<plist") || trimmed.contains("DeviceCertificate") || trimmed.contains("HostID") else {
            throw InstallFlowError.message("这不像配对文件（plist）。确认选的是导出的 pairing 文件。")
        }
        try PairingStore.save(trimmed, source: "手动导入")
        if !isPairingInProgress { phase = .paired }
        SharedLog.add("配对", "已手动导入配对文件")
    }


    /// pair verify 被拒 = 凭据问题（过期/被撤销/新旧不一致），与网络无关。
    static func isPairVerifyFailure(_ error: Error) -> Bool {
        let lower = String(describing: error).lowercased()
        return lower.contains("pairverifyfailed")
            || lower.contains("pair verify failed")
            || (lower.contains("invalidpairing") && lower.contains("handshake failed"))
    }

    static func chineseError(_ error: Error) -> String {
        if let e = error as? InstallFlowError { return e.errorDescription ?? "\(e)" }
        let raw = String(describing: error)
        let lower = raw.lowercased()
        if isPairVerifyFailure(error) {
            return "配对凭据已失效或与本机不一致（握手到 pair verify 被拒，不是网络问题，重试没用）。下一步：连 Wi-Fi 开回环工具，在设置里删掉旧配对后重新自配对（iOS 27 去系统设置输 6 位码），再验证通道。原始错误：\(raw)"
        }
        if lower.contains("timeout") || lower.contains("timed out") {
            return "超时没等到设备响应。确认：开发者模式开着；配对时本地网络权限点允许，验证通道时回环工具已通（设置 → 回环通道 自检）。原始错误：\(raw)"
        }
        if lower.contains("pin") || lower.contains("code") {
            return "配对码不对或已过期。停止后重新开始配对，用新显示的 6 位码。原始错误：\(raw)"
        }
        if lower.contains("fetchudid") || lower.contains("refused") || lower.contains("connection") {
            return "配对文件已保存，不要删。设备服务还没应答：确认回环工具已开，设置 → 回环通道 自检）、开发者模式开着，等 10 秒重试；已自动发现端口重试；纯蜂窝（Wi-Fi 开关关）目前不支持，这是 iOS 系统限制。连上 Wi-Fi 最稳（家里/公司/别人的热点都算）；没 Wi-Fi 可先试只开 Wi-Fi 开关不连网、或自己开个人热点（实验性，不保证）；还不行就先联网备好、再开飞行模式走安装一步，仍失败截图本页+日志页发回。原始错误：\(raw)"
        }
        if lower.contains("cancel") {
            return "配对已取消。原始错误：\(raw)"
        }
        return "没成功。原始错误：\(raw)（截图本页 + 日志页发回）"
    }
}
