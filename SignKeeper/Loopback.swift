// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import Network
import SwiftUI
import UIKit

/// 回环通道探测：靠回环工具（QX/LocalDevVPN/小火箭等）把 10.7.0.1 反射回本机。
/// 连 Wi-Fi 正式支持；纯蜂窝（Wi-Fi 开关关）目前不支持（iOS 系统限制）。
enum NetworkKind: Equatable {
    case wifi, cellular, offline, other
    var text: String {
        switch self {
        case .wifi: return "Wi-Fi"
        case .cellular: return "蜂窝（无 Wi-Fi）"
        case .offline: return "无网络（飞行模式/离线）"
        case .other: return "其他网络"
        }
    }
    static func from(_ path: NWPath) -> NetworkKind {
        if path.status != .satisfied { return .offline }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        return .other
    }
    /// 一次性快照（自检/判定用）。
    static func snapshot() async -> NetworkKind {
        await withCheckedContinuation { cont in
            let monitor = NWPathMonitor()
            var done = false
            monitor.pathUpdateHandler = { path in
                guard !done else { return }
                done = true
                monitor.cancel()
                cont.resume(returning: NetworkKind.from(path))
            }
            monitor.start(queue: DispatchQueue(label: "signkeeper.net-snapshot"))
        }
    }
}

/// 常驻网络类型监听（回环页/首页实时显示，切换 Wi-Fi/蜂窝自动更新）。
@MainActor
final class NetworkMonitor: ObservableObject {
    static let shared = NetworkMonitor()
    @Published private(set) var kind: NetworkKind = .other
    private let monitor = NWPathMonitor()
    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let kind = NetworkKind.from(path)
            Task { @MainActor in self?.kind = kind }
        }
        monitor.start(queue: DispatchQueue(label: "signkeeper.net-monitor"))
    }
}

enum LoopbackProbe {
    enum Outcome: Equatable {
        case connected          // TCP 连上，服务在应答
        case refused            // 包已回环到本机，但该端口没服务应答（被拒绝）
        case timeout            // 超时：大概率没有回环通道，包没回来
        case failed(String)     // 其他连接错误

        /// 包是否已回环到本机（连上或被拒绝都说明回环本身在工作）。
        var isLoopbackWorking: Bool {
            self == .connected || self == .refused
        }

        var shortText: String {
            switch self {
            case .connected: return "已连上"
            case .refused: return "已回环，但端口没应答（被拒绝）"
            case .timeout: return "超时（包没回来）"
            case .failed(let message): return "连接失败：\(message)"
            }
        }

        var iconName: String {
            switch self {
            case .connected: return "checkmark.circle.fill"
            case .refused: return "exclamationmark.circle.fill"
            case .timeout, .failed: return "xmark.circle.fill"
            }
        }

        var color: Color {
            switch self {
            case .connected: return SKPalette.healthy
            case .refused: return SKPalette.warning
            case .timeout, .failed: return SKPalette.critical
            }
        }
    }

    struct PortResult: Identifiable {
        let port: UInt16
        let label: String
        let outcome: Outcome
        var id: UInt16 { port }
    }

    /// TCP 探测单个端口，默认 3 秒超时。区分连上/被拒绝/超时/其他失败。
    static func probe(port: UInt16, timeout: TimeInterval = 3) async -> Outcome {
        await withCheckedContinuation { continuation in
            let connection = NWConnection(
                host: NWEndpoint.Host(TunnelConstants.peerAddress),
                port: NWEndpoint.Port(rawValue: port)!,
                using: .tcp)
            let queue = DispatchQueue(label: "signkeeper.loopback-probe.\(port)")
            var finished = false
            let finish: (Outcome) -> Void = { outcome in
                queue.async {
                    guard !finished else { return }
                    finished = true
                    connection.cancel()
                    continuation.resume(returning: outcome)
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.connected)
                case .failed(let error):
                    finish(classify(error))
                case .cancelled:
                    finish(.failed("连接已取消"))
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(.timeout) }
        }
    }

    private static func classify(_ error: NWError) -> Outcome {
        if case .posix(let code) = error, code == .ECONNREFUSED {
            return .refused
        }
        let text = "\(error)"
        if text.lowercased().contains("refused") {
            return .refused
        }
        return .failed(text)
    }

    /// 同时探测配对服务（49152）与 lockdown 安装服务（62078）。
    static func probeAll() async -> [PortResult] {
        async let pairing = probe(port: TunnelConstants.remotePairingPort)
        async let lockdown = probe(port: TunnelConstants.lockdowndPort)
        return [
            PortResult(port: TunnelConstants.remotePairingPort,
                       label: "配对服务", outcome: await pairing),
            PortResult(port: TunnelConstants.lockdowndPort,
                       label: "lockdown 安装服务", outcome: await lockdown),
        ]
    }

    /// 自有监听探针：本机随机端口监听，再连 10.7.0.1:该端口。
    /// 反射正常时包经回环工具换源目后回到本机监听——与系统服务无关。
    /// 通 = 反射没坏（系统服务/蜂窝策略不接）；超时 = 通道没反射。
    static func reflectionProbe(timeout: TimeInterval = 3) async -> Outcome {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "signkeeper.reflection-probe")
            var finished = false
            var listener: NWListener?
            var connection: NWConnection?
            let finish: (Outcome) -> Void = { outcome in
                queue.async {
                    guard !finished else { return }
                    finished = true
                    connection?.cancel()
                    listener?.cancel()
                    continuation.resume(returning: outcome)
                }
            }
            do {
                listener = try NWListener(using: .tcp)
            } catch {
                finish(.failed("监听建立失败：\(error)"))
                return
            }
            listener?.newConnectionHandler = { incoming in
                incoming.start(queue: queue)
                finish(.connected)
            }
            listener?.stateUpdateHandler = { state in
                if case .ready = state, let port = listener?.port {
                    let conn = NWConnection(
                        host: NWEndpoint.Host(TunnelConstants.peerAddress),
                        port: port, using: .tcp)
                    connection = conn
                    conn.stateUpdateHandler = { connState in
                        if case .failed(let error) = connState {
                            finish(classify(error))
                        }
                    }
                    conn.start(queue: queue)
                } else if case .failed(let error) = state {
                    finish(.failed("监听失败：\(error)"))
                }
            }
            listener?.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { finish(.timeout) }
        }
    }

    /// 综合判定：62078 连上才算能签装/续签；被拒绝说明回环在工作
    /// 但设备服务没应答；超时说明没有回环通道。
    static func verdict(_ results: [PortResult], network: NetworkKind = .other,
                        reflection: Outcome? = nil) -> (ready: Bool, text: String) {
        let lockdown = results.first { $0.port == TunnelConstants.lockdowndPort }?.outcome
        let pairing = results.first { $0.port == TunnelConstants.remotePairingPort }?.outcome
        switch lockdown {
        case .connected:
            return (true, "回环通道已通，可以签装/续签。")
        case .refused:
            return (false, "包已回环到本机，但 lockdown 安装服务没应答。确认回环工具开着、开发者模式开着，等几秒再自检一次；仍被拒绝截图本页 + 日志页发回。")
        default:
            if pairing?.isLoopbackWorking == true {
                return (false, "配对端口有回环迹象，但 lockdown 安装服务没通。确认回环工具已连接，再自检；仍不通截图本页发回。")
            }
            if network == .cellular {
                return (false, "当前纯蜂窝（Wi-Fi 开关关）目前不支持，这是 iOS 系统限制、不是 App 坏了。连上 Wi-Fi（别人的热点也算）+ 开回环工具再自检；没 Wi-Fi 可在本页下方试实验性办法。")
            }
            if reflection?.isLoopbackWorking == true {
                return (false, "反射探针已通，说明隧道反射没坏，是系统安装服务没接。确认开发者模式开着，等几秒再自检。")
            }
            return (false, "回环通道没通：打开你的回环工具（QX 连 Wi-Fi / LocalDevVPN / 小火箭）并确认配置生效，开好后回来重新自检。")
        }
    }

    /// 签装/续签前通道不通时的统一中文提示（不硬闯）。
    static let channelDownMessage =
        "回环通道没通：先打开回环工具（QX/LocalDevVPN/StosVPN/小火箭任选；小火箭先开 设置 → 其它 → 包含路由 10.7.0.1/32 并断开重连）。连 Wi-Fi 正式支持；只开 Wi-Fi 开关/个人热点/飞行模式实验性；Wi-Fi 开关关掉的纯蜂窝不支持。开好后去 设置 → 回环通道 一键自检，62078 已连上再回来重试。开发者模式保持开着。"
}

/// 「回环通道」页：回环工具说明 → 自检 → 无 Wi-Fi 实验性验证。
struct LoopbackView: View {
    @State private var results: [LoopbackProbe.PortResult] = []
    @State private var verdictText: String?
    @State private var verdictReady = false
    @State private var checking = false
    @ObservedObject private var network = NetworkMonitor.shared
    @State private var reflection: LoopbackProbe.Outcome?
    @State private var cellularBusy = false
    @State private var cellularMessage: String?
    @State private var cellularOK = false

    var body: some View {
        List {
            Section {
                Text("签装/续签时，本 App 要连 10.7.0.1 的本机设备服务，靠回环工具把包反射回本机。通道只在签装/续签那几十秒需要，平时不用开。\n\n支持的回环工具（任选一个）：\n• Quantumult X：配置 [general] 加 reflected_routes = 10.7.0.1/32，改完断开重连；必须连 Wi-Fi，纯移动网络不行（iOS 系统限制）。\n• LocalDevVPN / StosVPN：专门的回环 VPN，装好直接开。\n• 小火箭 Shadowrocket：设置 → 其它 → 打开「包含路由 10.7.0.1/32」，断开重连让路由生效。\n• Clash Mi/Stash/Loon/Surge/Egern/sing-box：把 10.7.0.1/32 纳入隧道回环（reflect/loopback），改完断开重连。\n\n网络分档：连 Wi-Fi 正式支持；只开 Wi-Fi 开关/个人热点/飞行模式实验性；Wi-Fi 开关关掉的纯蜂窝不支持。不支持：没配回环的普通代理/VPN。开好工具后点下面一键自检，62078 已连上才算通。")
                    .font(.subheadline)
                Text("免费 ID 约 7 天到期，续签一次就刷新 7 天，一直续下去等于长期可用；付费 ID 约 1 年。")
                    .font(.footnote).foregroundStyle(.secondary)
            } header: { Text("这是什么") }

            Section {
                Text("1. 打开你选的回环工具并连接（QX 先连 Wi-Fi）。\n2. 回本页点「一键自检回环通道」。\n3. 62078 已连上就可以签装/续签；超时先查配置改完有没有断开重连。")
                    .font(.subheadline)
            } header: { Text("开通道") }

            Section {
                HStack {
                    Label("当前网络", systemImage: network.kind == .wifi ? "wifi"
                          : network.kind == .cellular ? "antenna.radiowaves.left.and.right"
                          : "wifi.slash")
                    Spacer()
                    Text(network.kind.text).foregroundStyle(.secondary)
                }
                if network.kind == .cellular {
                    Text("当前是纯蜂窝：Wi-Fi 开关关掉时目前不支持签装/续签（iOS 系统限制，不是 App 坏了）。连上 Wi-Fi 最稳；没 Wi-Fi 看下面实验性试法。")
                        .font(.footnote).foregroundStyle(SKPalette.warning)
                }
            } header: { Text("网络状态") }

            Section {
                Text("签装/续签分两阶段：\n阶段一 联网准备：蜂窝或 Wi-Fi 都行，申请描述文件+签名，已签包缓存本地。\n阶段二 发送安装：回环工具开着。连 Wi-Fi 正式支持；没 Wi-Fi 就开飞行模式（回环工具保持开着，实验性），回环一通自动发送，装完关飞行。\n没 Wi-Fi 也可以先试（实验性，不保证）：①只开 Wi-Fi 开关、不连任何网络；②自己开个人热点。\nWi-Fi 开关关掉的纯蜂窝回环目前不支持（iOS 系统限制），所以纯蜂窝只能做阶段一、不能直接发送。续签 7 天一次，回家连 Wi-Fi 续即可。")
                    .font(.subheadline)
                Button { verifyCellularChannel() } label: {
                    Label(cellularBusy ? "验证中…" : "无 Wi-Fi 时验证（实验性，回环工具开着）",
                          systemImage: "antenna.radiowaves.left.and.right")
                }
                .disabled(cellularBusy)
                if let cellularMessage {
                    Text(cellularMessage).font(.subheadline)
                        .foregroundStyle(cellularOK ? SKPalette.healthy : SKPalette.warning)
                }
            } header: { Text("网络要求 / 没 Wi-Fi 时") }

            Section {
                Button { runCheck() } label: {
                    Label(checking ? "自检中…" : "一键自检回环通道",
                          systemImage: "antenna.radiowaves.left.and.right")
                }
                .disabled(checking)
                if checking {
                    HStack { ProgressView(); Text("正在探测 10.7.0.1 的两个端口…").foregroundStyle(.secondary) }
                }
                ForEach(results) { result in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: result.outcome.iconName)
                            .foregroundStyle(result.outcome.color)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(TunnelConstants.peerAddress):\(String(result.port)) \(result.label)")
                                .font(.subheadline)
                            Text(result.outcome.shortText)
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                if let reflection {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: reflection.iconName)
                            .foregroundStyle(reflection.color)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("反射探针（自有监听）").font(.subheadline)
                            Text(reflection.shortText)
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                if let verdictText {
                    Text(verdictText).font(.subheadline)
                        .foregroundStyle(verdictReady ? SKPalette.healthy : SKPalette.warning)
                }
            } header: {
                Text("自检")
            } footer: {
                Text("先开回环工具再自检。62078「已连上」才算能签装/续签；「被拒绝」说明包已回环到本机但服务没应答；「超时」说明隧道没开。")
            }
        }
        .skListStyle()
            .navigationTitle("回环通道")
    }

    private func runCheck() {
        checking = true
        verdictText = nil
        Task {
            let kind = await NetworkKind.snapshot()
            async let ports = LoopbackProbe.probeAll()
            async let refl = LoopbackProbe.reflectionProbe()
            let checked = await ports
            let reflectionOutcome = await refl
            results = checked
            reflection = reflectionOutcome
            let verdict = LoopbackProbe.verdict(
                checked, network: kind, reflection: reflectionOutcome)
            verdictReady = verdict.ready
            verdictText = verdict.text
            checking = false
            let summary = checked
                .map { "\($0.port) \($0.outcome.shortText)" }
                .joined(separator: "；")
            SharedLog.add("回环自检",
                "网络 \(kind.text)；\(summary)；反射探针 \(reflectionOutcome.shortText)。判定：\(verdict.ready ? "已通" : "未通")")
        }
    }

    private func verifyCellularChannel() {
        cellularBusy = true
        Task {
            do {
                let device = try await PairingManager.shared.currentDevice()
                cellularOK = true
                cellularMessage = "通道已通（\(device.name)），回首页续签/签装。别关隧道，装完再关。"
                SharedLog.add("无Wi-Fi验证", "通道验证通过：\(device.name)")
            } catch {
                cellularOK = false
                cellularMessage = "还没通：\(PairingManager.chineseError(error)) 确认回环工具 VPN 图标在，再点一次；仍不行截图本页+日志发回。"
                SharedLog.add("无Wi-Fi验证", "验证失败：\(error)")
            }
            cellularBusy = false
        }
    }
}

/// 回环没通时的入口：跳回环页看工具说明并自检。
struct LoopbackActionButtons: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            NavigationLink {
                LoopbackView()
            } label: {
                Label("去回环通道页看说明并自检", systemImage: "antenna.radiowaves.left.and.right")
            }
            Text("先打开回环工具（QX 连 Wi-Fi / LocalDevVPN / 小火箭），自检 62078 已连上后回本页重新点续签/签名。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}
