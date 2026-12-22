// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI
import UIKit

/// 全局路由：错误卡/进度卡的动作按钮靠它跳 Tab、弹日志。
@MainActor
final class AppRouter: ObservableObject {
    static let shared = AppRouter()
    /// 冷启动初始页读设置「默认启动页」（0首页 1应用 2导入 3软件源 4设置）。
    @Published var tab = SKPrefs.startTab
    @Published var showLog = false
    @Published var showPairing = false  // 错误卡直达配对页（sheet，不受各 Tab 导航栈残留影响）
    @Published var showIdentity = false  // 签名身份统一页（sheet，账号池+证书库平级）
    private init() {}
}

// MARK: - 错误分型 + 动作按钮体系

/// 主要错误分型：中文说明 + 下一步动作，不甩堆栈。
/// 分类只看错误文案关键词（引擎层已给中文），未知归通用型。
enum ErrorKind: String {
    case loopback, pairing, login, twoFactor, certFull, appIDQuota
    case bundleConflict, profile, entitlement, revoked, network
    case storage, encrypted, arch, generic

    var title: String {
        switch self {
        case .loopback: return "回环通道没通"
        case .pairing: return "配对信任失效"
        case .login: return "登录态失效"
        case .twoFactor: return "双重认证没通过"
        case .certFull: return "证书名额满了"
        case .appIDQuota: return "App ID 配额不够"
        case .bundleConflict: return "Bundle ID 被占用"
        case .profile: return "描述文件有问题"
        case .entitlement: return "权限与描述文件不一致"
        case .revoked: return "证书可能已被吊销"
        case .network: return "网络不通"
        case .storage: return "存储空间不足"
        case .encrypted: return "这是加密包"
        case .arch: return "架构不兼容"
        case .generic: return "出了点问题"
        }
    }

    var advice: String {
        switch self {
        case .loopback: return "签装/续签要靠回环工具（QX/LocalDevVPN/小火箭任选）：连 Wi-Fi 正式支持；只开 Wi-Fi 开关/个人热点/飞行模式实验性；Wi-Fi 开关关掉的纯蜂窝不支持。小火箭先开包含路由 10.7.0.1/32 并重连。开好后去回环页自检，62078 已连上再试。"
        case .pairing: return "配对文件失效或通道没验证通过。先开回环，再去设置页重新自配对或验证通道。"
        case .login: return "登录态过期或被苹果限流。重新登录这个 ID 刷新材料；限流时先等一会儿，别连点。"
        case .twoFactor: return "验证码不对或已过期。等新码推送后再输，别用旧码；收不到码检查受信任设备。"
        case .certFull: return "这个团队的证书名额满了。登录时选一张不要的旧证吊销重建——吊销会让用它签的 App 失效，确认清楚再吊。"
        case .appIDQuota: return "免费 ID 7 天最多 10 个 App ID（主 App+每个扩展各吃 1 个）。等配额滚动恢复、换个 ID，或在改包定制里关掉不需要的扩展。"
        case .bundleConflict: return "这个 Bundle ID 已被别的团队注册。改包定制里换一个 Bundle ID 再签（会变成独立数据容器）。"
        case .profile: return "描述文件不含本机 UDID 或已过期。重新登录这个 ID 刷新材料。"
        case .entitlement: return "这个 IPA 用了当前签名给不了的权限（推送/iCloud 等）。免费 ID 常见；换付费 ID，或关扩展重试。"
        case .revoked: return "证书被吊销后用它签的 App 会打不开。去签名身份页重新登录这个 ID 重建材料再续签。"
        case .network: return "连不上苹果服务器。换网络后重试。"
        case .storage: return "本机剩余空间不够解包/签名。清理空间（建议留出 IPA 体积 2.5 倍）再重试。"
        case .encrypted: return "App Store 加密包没法直接重签。需要解密后的 IPA 才能导入签装。"
        case .arch: return "包的架构与本机不兼容（比如只有 arm64e/模拟器切片）。换兼容的 IPA。"
        case .generic: return "先看日志页定位卡在哪一步；重试一次仍失败，把本页和日志截图发回。"
        }
    }

    static func classify(_ message: String) -> ErrorKind {
        let m = message.lowercased()
        func has(_ keys: [String]) -> Bool { keys.contains { m.contains($0) } }
        if has(["回环通道没通", "回环没通", "loopback"]) { return .loopback }
        if has(["配对"]) && has(["失效", "没通", "失败", "缺失", "还没有"]) { return .pairing }
        if has(["双重认证", "验证码", "two-factor", "two factor"]) { return .twoFactor }
        if has(["证书名额", "证书数量", "maximum number of certificates", "certificates were"]) { return .certFull }
        if has(["app id", "appid"]) && has(["配额", "上限", "quota", "maximum", "10 个"]) { return .appIDQuota }
        if has(["9401", "bundle id"]) && has(["占用", "冲突", "unavailable", "已被"]) { return .bundleConflict }
        if has(["吊销", "revoked", "ocsp"]) { return .revoked }
        if has(["描述文件"]) && has(["udid", "过期", "不含", "问题", "0xe8008015"]) { return .profile }
        if has(["entitlement", "0xe8008016", "签名权限"]) { return .entitlement }
        if has(["加密包", "fairplay", "cryptid"]) { return .encrypted }
        if has(["架构", "arm64e", "architecture"]) { return .arch }
        if has(["空间不足", "no space", "存储"]) { return .storage }
        if has(["登录态", "重新登录", "token", "限流", "-22410", "账号被锁", "locked"]) { return .login }
        if has(["超时", "timeout", "timed out", "网络", "connection", "连不上"]) { return .network }
        return .generic
    }
}

/// 错误卡：分型标题 + 原文 + 建议 + 动作按钮（去回环自检/重新登录/重试/看日志等）。
struct ErrorCard: View {
    var message: String
    var retry: (() -> Void)? = nil
    @ObservedObject private var router = AppRouter.shared
    @State private var copied = false

    var body: some View {
        let kind = ErrorKind.classify(message)
        Card {
            Label(kind.title, systemImage: "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(SKPalette.critical)
            Text(message).font(.subheadline)
            Text(kind.advice).font(.footnote).foregroundStyle(.secondary)
            actions(kind)
        }
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    @ViewBuilder
    private func actions(_ kind: ErrorKind) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch kind {
            case .loopback, .pairing:
                LoopbackActionButtons()
                if kind == .pairing {
                    Button { router.showPairing = true } label: {
                        Label("去配对 / 验证通道", systemImage: "link.circle")
                    }
                }
            case .login, .twoFactor, .certFull:
                Button { router.showIdentity = true } label: {
                    Label("去签名身份页重新登录", systemImage: "person.crop.circle.badge.checkmark")
                }
            case .revoked, .profile:
                Button { router.showIdentity = true } label: {
                    Label("去签名身份页重新登录", systemImage: "person.crop.circle.badge.checkmark")
                }
            case .bundleConflict, .appIDQuota, .entitlement:
                Button { router.tab = 2 } label: {
                    Label("去导入页改包定制后重试", systemImage: "slider.horizontal.3")
                }
            default:
                EmptyView()
            }
            HStack(spacing: 16) {
                if let retry {
                    Button { retry() } label: {
                        Label("重试", systemImage: "arrow.clockwise")
                    }
                }
                Button { router.showLog = true } label: {
                    Label("看日志", systemImage: "list.bullet.rectangle")
                }
                Button {
                    UIPasteboard.general.string = message
                    copied = true
                } label: {
                    Label(copied ? "已复制" : "复制错误", systemImage: "doc.on.doc")
                }
            }
            .font(.subheadline)
        }
        .buttonStyle(.borderless)
    }
}

// MARK: - 状态三灯 + 准备进度

/// 回环状态共享探测：首页三灯/进度卡/引导页共用，避免各探各的。
@MainActor
final class LoopbackStatus: ObservableObject {
    static let shared = LoopbackStatus()
    enum State: Equatable { case unknown, checking, ready, down }
    @Published private(set) var state: State = .unknown
    @Published private(set) var detail = "还没检测"
    @Published private(set) var lastCheckedAt: Date?
    private init() {}

    func refresh() {
        guard state != .checking else { return }
        state = .checking
        Task {
            let kind = await NetworkKind.snapshot()
            let results = await LoopbackProbe.probeAll()
            let verdict = LoopbackProbe.verdict(results, network: kind)
            state = verdict.ready ? .ready : .down
            detail = verdict.ready ? "已通，可以签装/续签"
                : kind == .cellular
                    ? "纯蜂窝目前不支持：连 Wi-Fi，或去回环页看没 Wi-Fi 的试法"
                    : results.map { "\($0.label)：\($0.outcome.shortText)" }.joined(separator: "；")
            lastCheckedAt = Date()
        }
    }
}

private struct LightDot: View {
    var color: Color
    var body: some View {
        Circle().fill(color).frame(width: 12, height: 12)
            .overlay(Circle().strokeBorder(color.opacity(0.35), lineWidth: 4))
    }
}

/// 状态三灯卡：账号登录 / 回环通道 / 配对信任 + 剩余天数，首页顶部。
struct StatusLightsCard: View {
    @ObservedObject private var accounts = AccountManager.shared
    @ObservedObject private var loopback = LoopbackStatus.shared
    @ObservedObject private var pairing = PairingManager.shared
    @ObservedObject private var store = SignedAppsStore.shared

    var body: some View {
        Card {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("状态").font(.headline)
                    Text(checkText).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Button { loopback.refresh() } label: {
                    Label(loopback.state == .checking ? "检测中…" : "重新检测",
                          systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(SKSmallButtonStyle())
                .disabled(loopback.state == .checking)
            }
            HStack(spacing: 0) {
                light(title: SignModeStore.isCertificate
                          ? "自备证书" : "账号登录",
                      color: accountColor, text: accountText)
                light(title: "回环通道", color: loopbackColor, text: loopbackText)
                light(title: "配对信任", color: pairingColor, text: pairingText)
            }
        }
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .onAppear { if loopback.state == .unknown { loopback.refresh() } }
    }

    private func light(title: String, color: Color, text: String) -> some View {
        VStack(spacing: 5) {
            LightDot(color: color)
            Text(title).font(.caption.bold())
            Text(text).font(.caption2).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).lineLimit(2)
        }
        .frame(maxWidth: .infinity)
    }

    /// 不再重复 Hero 的剩余天数，改显示回环上次检测时间。
    private var checkText: String {
        if let at = loopback.lastCheckedAt {
            return "账号 / 回环 / 配对 · 回环检测于 \(at.formatted(date: .omitted, time: .shortened))"
        }
        return "账号 / 回环 / 配对三项就绪情况"
    }
    private var accountColor: Color {
        if SignModeStore.isCertificate {
            guard let cert = CertStore.shared.current else { return Theme.bad }
            return cert.isExpired ? Theme.bad : Theme.ok
        }
        guard let primary = accounts.savedRecords.first(where: { $0.isPrimary })
                ?? accounts.savedRecords.first else { return Theme.bad }
        return primary.tokenExpired ? Theme.warn : Theme.ok
    }
    private var accountText: String {
        if SignModeStore.isCertificate {
            guard let cert = CertStore.shared.current else {
                return "未导入证书"
            }
            return cert.isExpired ? "证书已过期" : "证书就绪"
        }
        if accounts.savedRecords.isEmpty { return "未添加 ID" }
        let expired = accounts.savedRecords.filter { $0.tokenExpired }.count
        return expired > 0 ? "\(accounts.savedRecords.count) 个 ID，\(expired) 个登录过期"
                           : "\(accounts.savedRecords.count) 个 ID 就绪"
    }
    private var loopbackColor: Color {
        switch loopback.state {
        case .ready: return Theme.ok
        case .down: return Theme.bad
        case .checking, .unknown: return Theme.warn
        }
    }
    private var loopbackText: String {
        switch loopback.state {
        case .ready: return "已通"
        case .down: return "没通，去自检"
        case .checking: return "检测中…"
        case .unknown: return "待检测"
        }
    }
    private var pairingColor: Color { pairing.isPaired ? Theme.ok : Theme.bad }
    private var pairingText: String {
        pairing.isPaired ? "已配对" : "未配对"
    }
}

/// 准备进度卡：配对 / 回环 / 登录三项勾选，未完成给引导按钮。
struct PrepProgressCard: View {
    @ObservedObject private var accounts = AccountManager.shared
    @ObservedObject private var loopback = LoopbackStatus.shared
    @ObservedObject private var pairing = PairingManager.shared
    @ObservedObject private var router = AppRouter.shared

    private var loginDone: Bool {
        if SignModeStore.isCertificate {
            return CertStore.shared.current != nil
                && CertStore.shared.current?.isExpired != true
        }
        let primary = accounts.savedRecords.first(where: { $0.isPrimary })
            ?? accounts.savedRecords.first
        return primary != nil && primary?.tokenExpired != true
    }
    private var doneCount: Int {
        [pairing.isPaired, loopback.state == .ready, loginDone].filter { $0 }.count
    }

    var body: some View {
        if doneCount < 3 {
            Card {
                HStack {
                    Text("准备进度").font(.headline)
                    Spacer()
                    Text("\(doneCount)/3").font(.subheadline.bold())
                        .foregroundStyle(Theme.caramel)
                }
                ProgressView(value: Double(doneCount), total: 3)
                    .tint(Theme.caramel)
                row(done: pairing.isPaired, title: "配对信任",
                    detail: pairing.isPaired ? "配对文件已就绪" : "首次需自配对（iOS 27）或导入配对文件") {
                    NavigationLink("去配对") { PairingView() }
                }
                row(done: loopback.state == .ready, title: "回环通道",
                    detail: loopback.detail) {
                    NavigationLink("去自检") { LoopbackView() }
                }
                row(done: loginDone,
                    title: SignModeStore.isCertificate
                        ? "自备证书" : "登录 ID",
                    detail: loginDone ? "签名材料已就绪"
                        : SignModeStore.isCertificate
                            ? "导入 p12 + 描述文件" : "添加 Apple ID") {
                    Button("去准备") { router.showIdentity = true }
                }
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
    }

    private func row<Btn: View>(done: Bool, title: String, detail: String,
                                 @ViewBuilder button: () -> Btn) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? Theme.ok : Color.secondary)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.bold())
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !done { button().font(.subheadline).buttonStyle(.borderless) }
        }
    }
}

// MARK: - 开发者模式 / 回环自动检测引导

/// 图文引导：检测回环状态，引导开开发者模式、开回环工具。
/// 开发者模式 iOS 不给第三方 App 直接读开关状态，这里用回环
/// 探测结果 + 配对状态侧面判断，并如实说明。
struct DeveloperGuideView: View {
    @ObservedObject private var loopback = LoopbackStatus.shared
    @ObservedObject private var pairing = PairingManager.shared

    var body: some View {
        List {
            Section("当前检测") {
                HStack {
                    Image(systemName: loopback.state == .ready
                          ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(loopback.state == .ready ? Theme.ok : Theme.bad)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("回环通道：\(loopback.state == .ready ? "已通" : "未通")")
                        Text(loopback.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("重新检测") { loopback.refresh() }
                        .buttonStyle(.borderless)
                }
                HStack {
                    Image(systemName: pairing.isPaired
                          ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(pairing.isPaired ? Theme.ok : Theme.bad)
                    Text("配对信任：\(pairing.isPaired ? "已配对" : "未配对")")
                }
                Text("开发者模式开关 iOS 不开放给 App 读取，没法直接检测；回环通+配对好基本说明它开着。回环怎么开都不通时，先按下面第一步确认开发者模式。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("第一步 · 开开发者模式") {
                step(1, "gearshape", "打开系统「设置」→「隐私与安全性」")
                step(2, "hammer", "拉到最底，点「开发者模式」并打开开关")
                step(3, "arrow.counterclockwise", "按提示重启手机，重启后点「打开」并输开机密码确认")
                step(4, "checkmark.seal", "找不到「开发者模式」入口：先连一次电脑/Xcode 或装一次自签 App 后再看；仍没有截图发回")
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("打开系统设置（再手动进隐私与安全性）", systemImage: "gear")
                }
            }
            Section("第二步 · 开回环工具") {
                step(1, "arrow.triangle.2.circlepath.circle",
                     "打开回环工具任选一个：QX（配置加 reflected_routes = 10.7.0.1/32 后断开重连）、LocalDevVPN/StosVPN、小火箭（设置 → 其它 → 包含路由 10.7.0.1/32 后断开重连）")
                step(2, "wifi", "连 Wi-Fi 正式支持；只开 Wi-Fi 开关/个人热点/飞行模式实验性；Wi-Fi 开关关掉的纯蜂窝不支持。等 VPN 图标出现")
                LoopbackActionButtons()
            }
            Section("第三步 · 回来验证") {
                step(1, "antenna.radiowaves.left.and.right", "回本页点「重新检测」，或去回环通道页一键自检")
                step(2, "checkmark.circle", "62078 已连上 = 能签装/续签；被拒绝 = 包回来了但服务没应答，确认开发者模式+Wi-Fi 等几秒再测；超时 = 通道没开或配置没生效")
                NavigationLink {
                    LoopbackView()
                } label: {
                    Label("去回环通道页自检", systemImage: "antenna.radiowaves.left.and.right")
                }
            }
        }
        .skListStyle()
            .navigationTitle("开通引导")
        .onAppear { loopback.refresh() }
    }

    private func step(_ n: Int, _ icon: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(Theme.caramelSoft).frame(width: 34, height: 34)
                Image(systemName: icon).foregroundStyle(Theme.caramel)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("步骤 \(n)").font(.caption.bold()).foregroundStyle(Theme.caramel)
                Text(text).font(.subheadline)
            }
        }
        .padding(.vertical, 2)
    }
}
