// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI
import UIKit

/// JIT 评估接入（0.6.9 批次 5，探针结论见 JIT-PROBE-20261220.md）：
/// 续签管家不内置 debugserver 开 JIT——那需要整套 idevice DVT
/// 调试栈 + 开发者镜像下载挂载 + iOS 26/27 逐 App 脚本适配，
/// 且与签名工具同进程持有账号材料/私钥的风险面叠加（同容器探针
/// 的否决理由）。能真做的是：状态检测（系统版本判定 / 配对 /
/// 回环 / JIT 工具是否安装）、一键跳转、给已签 App 标记
/// 「需要 JIT」并在启动前提示、教程写清前提与步骤。

struct JITHelperApp: Identifiable {
    var id: String { name }
    var name: String
    var detail: String
    /// 依次试的 URL scheme（新旧名都试），需在 Info.plist
    /// LSApplicationQueriesSchemes 里声明 canOpenURL 才准。
    var schemes: [String]

    var installedScheme: String? {
        schemes.first {
            guard let url = URL(string: "\($0)://") else { return false }
            return UIApplication.shared.canOpenURL(url)
        }
    }
    var isInstalled: Bool { installedScheme != nil }

    func open() {
        guard let scheme = installedScheme,
              let url = URL(string: "\(scheme)://") else { return }
        UIApplication.shared.open(url)
    }
}

enum JITSupport {
    static let helpers: [JITHelperApp] = [
        JITHelperApp(
            name: "StikDebug",
            detail: "本机调试器：给已签 App 开 JIT 的主力工具（旧名 StikJIT）",
            schemes: ["stikdebug", "stikjit"]),
        JITHelperApp(
            name: "LocalDevVPN",
            detail: "回环 VPN：StikDebug / 签装通道共用的本机回环",
            schemes: ["localdevvpn"]),
        JITHelperApp(
            name: "SideStore",
            detail: "自带回环与内置 JIT（旧系统/无 TXM 设备），新系统仍靠 StikDebug",
            schemes: ["sidestore"]),
    ]

    /// 系统版本判定：17.4–18.x 通用；26/27 目标 App 须适配新
    /// JIT 协议（TXM 设备还要脚本），不是装了工具就全通；
    /// 低于 17.4 本机调试协议不同，不支持。
    static var systemVerdict: (title: String, detail: String, ok: Bool) {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let text = "iOS \(v.majorVersion).\(v.minorVersion)"
        if v.majorVersion >= 26 {
            return ("\(text)：受限支持",
                    "iOS 26 起苹果改了 JIT 授予方式：只有开发者已适配新 JIT 协议的 App 才能开（模拟器类陆续在适配），A15/M2 及更新芯片还要在 StikDebug 里给 App 配脚本（如 universal.js）。没适配的 App 开 JIT 会失败或闪退，不是工具坏了。iOS 27 同理，以 StikDebug 官方支持列表为准。",
                    true)
        }
        if v.majorVersion > 17 || (v.majorVersion == 17 && v.minorVersion >= 4) {
            return ("\(text)：可开 JIT",
                    "iOS 17.4–18.x 是本机 JIT 的成熟区间：目标 App 用个人 ID/开发证书签（带 get-task-allow）+ 配对文件 + 回环 + StikDebug 挂开发者镜像，基本都能开。",
                    true)
        }
        return ("\(text)：不支持",
                "低于 iOS 17.4 的本机调试协议不同，StikDebug 等本机 JIT 工具不支持；只能连电脑用 AltJIT 一类工具。",
                false)
    }

    @MainActor
    static var needsJITApps: [SignedAppRecord] {
        SignedAppsStore.shared.records.filter {
            !$0.isSelf && $0.customize?.needsJIT == true
        }
    }
}

/// JIT 状态页：检测 + 跳转 + 标记管理 + 前提步骤 + 边界说明。
struct JITStatusView: View {
    @ObservedObject private var store = SignedAppsStore.shared
    @ObservedObject private var pairing = PairingManager.shared
    @ObservedObject private var loopback = LoopbackStatus.shared
    @ObservedObject private var network = NetworkMonitor.shared
    @State private var refreshTick = 0
    @State private var promptApp: SignedAppRecord?

    var body: some View {
        List {
            Section("当前条件检测") {
                let verdict = JITSupport.systemVerdict
                statusRow(icon: verdict.ok ? "checkmark.circle.fill"
                                           : "xmark.circle.fill",
                          color: verdict.ok ? SKPalette.healthy : SKPalette.critical,
                          title: verdict.title, detail: verdict.detail)
                statusRow(icon: pairing.isPaired ? "checkmark.circle.fill"
                                                 : "exclamationmark.circle.fill",
                          color: pairing.isPaired ? SKPalette.healthy : SKPalette.warning,
                          title: pairing.isPaired ? "配对信任已建立"
                                                  : "还没配对",
                          detail: pairing.isPaired
                              ? "续签管家的配对与 JIT 工具用的是同一类配对凭据；StikDebug 里也要有它自己的配对文件（首次按它教程放一次，系统更新后可能要重放）。"
                              : "先在设置 → 配对信任完成配对；StikDebug 同样需要配对文件才能连本机调试服务。")
                statusRow(icon: loopback.state == .ready
                              ? "checkmark.circle.fill"
                              : "exclamationmark.circle.fill",
                          color: loopback.state == .ready ? SKPalette.healthy : SKPalette.warning,
                          title: "回环通道：\(loopbackText)",
                          detail: "当前网络 \(network.kind.text)。开 JIT 时回环工具要开着（LocalDevVPN/StosVPN 或已配反射的代理工具），和签装共用同一条通道。")
                Button {
                    loopback.refresh()
                    refreshTick += 1
                } label: {
                    Label("重新检测", systemImage: "arrow.clockwise")
                }
            }

            Section {
                ForEach(JITSupport.helpers) { helper in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: helper.isInstalled
                              ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(helper.isInstalled
                                             ? SKPalette.healthy : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(helper.name).font(.subheadline.bold())
                            Text(helper.detail)
                                .font(.caption).foregroundStyle(.secondary)
                            Text(helper.isInstalled ? "已检测到安装"
                                 : "未检测到（没装，或新版改了跳转协议检测不到）")
                                .font(.caption)
                                .foregroundStyle(helper.isInstalled
                                                 ? SKPalette.healthy : .secondary)
                        }
                        Spacer()
                        if helper.isInstalled {
                            Button("打开") { helper.open() }
                                .font(.subheadline).buttonStyle(.borderless)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("JIT 工具")
            } footer: {
                Text("续签管家不内置 JIT 工具、不捆绑下载。StikDebug 从其官方 GitHub 发布页下载 IPA 后，用续签管家导入签装即可（占 1 个名额）；LocalDevVPN 在 App Store。")
            }

            Section {
                if JITSupport.needsJITApps.isEmpty {
                    Text("还没有标记需要 JIT 的 App。「应用」页长按已签 App 点「标记需要 JIT」，或导入签装时在改包定制里打开「需要 JIT」。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(JITSupport.needsJITApps) { app in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name).lineLimit(1)
                            Text(app.bundleID).font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Button("启动前开 JIT") { promptApp = app }
                            .font(.subheadline).buttonStyle(.borderless)
                    }
                }
            } header: {
                Text("标记了需要 JIT 的 App（\(JITSupport.needsJITApps.count)）")
            } footer: {
                Text("这类 App（模拟器等）不先开 JIT 直接打开会慢或闪退。每次重启手机、或 App 被系统杀掉后，都要重新开一次。")
            }

            Section("开 JIT 的步骤（每次）") {
                stepText(1, "开回环工具（LocalDevVPN/StosVPN，或已配反射的代理工具），连 Wi-Fi 或飞行模式。")
                stepText(2, "打开 StikDebug，等它连上本机并挂好开发者镜像（重启手机后第一次会慢一点）。")
                stepText(3, "在 StikDebug 里点 Enable JIT，选目标 App；iOS 26/27 的 TXM 设备按提示给 App 配脚本（如 universal.js）。")
                stepText(4, "App 会被 StikDebug 拉起并带 JIT 运行。之后别杀掉它，杀掉或重启手机要重开。")
            }

            Section("前提与边界（如实）") {
                Text("目标 App 必须带 get-task-allow 权限：用个人 Apple ID / 开发证书签的才有；企业证书、分发证书、App Store 版没有，开不了 JIT。续签管家个人账号模式签的包带这个权限。")
                    .font(.subheadline)
                Text("开发者模式必须开着（设置 → 隐私与安全性 → 开发者模式）；开发者镜像由 StikDebug 联网下载挂载，重启后要重新挂。")
                    .font(.subheadline)
                Text("续签管家不在自己进程里内置开启 JIT：那要整套本机调试栈 + 镜像挂载 + 逐 App 脚本适配，和账号材料、证书私钥同进程风险叠加。检测、标记、跳转引导在这里做，开 JIT 本体交给 StikDebug。")
                    .font(.subheadline)
                Link(destination: URL(string: "https://github.com/StikDebug/StikDebug")!) {
                    Label("StikDebug 官方仓库（下载与支持列表）",
                          systemImage: "arrow.up.right.square")
                }
            }
        }
        .skListStyle()
        .navigationTitle("JIT 状态")
        .onAppear {
            loopback.refresh()
            refreshTick += 1
        }
        .sheet(item: $promptApp) { app in
            JITLaunchPromptView(app: app)
        }
        .id(refreshTick)
    }

    private var loopbackText: String {
        switch loopback.state {
        case .ready: return "已通"
        case .down: return "没通"
        case .checking: return "检测中…"
        case .unknown: return "还没检测"
        }
    }

    private func statusRow(icon: String, color: Color,
                           title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.bold())
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func stepText(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(n)").font(.caption.bold()).foregroundStyle(SKPalette.onPrimary)
                .frame(width: 20, height: 20)
                .background(Circle().fill(SKPalette.primaryFill))
            Text(text).font(.subheadline)
        }
        .padding(.vertical, 2)
    }
}

/// 启动前提示：标记了需要 JIT 的 App 打开前先走一遍检查再跳转。
struct JITLaunchPromptView: View {
    let app: SignedAppRecord
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var loopback = LoopbackStatus.shared
    @State private var refreshTick = 0

    private var stikDebug: JITHelperApp? {
        JITSupport.helpers.first { $0.name == "StikDebug" }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("「\(app.name)」标记了需要 JIT",
                          systemImage: "bolt.circle")
                        .font(.headline)
                    Text("直接从桌面打开它可能很慢或闪退。先按下面顺序开 JIT，再由 StikDebug 拉起它。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Section("启动前检查") {
                    checkRow(ok: loopback.state == .ready,
                             text: loopback.state == .ready
                                 ? "回环通道已通"
                                 : "回环通道没通：先开 LocalDevVPN/StosVPN 或已配反射的代理工具，连 Wi-Fi 或飞行模式")
                    checkRow(ok: stikDebug?.isInstalled == true,
                             text: stikDebug?.isInstalled == true
                                 ? "StikDebug 已安装"
                                 : "未检测到 StikDebug：先装它（官方 GitHub 下 IPA，用续签管家签装），或它改了跳转协议检测不到，去桌面手动打开")
                    checkRow(ok: PairingManager.shared.isPaired,
                             text: PairingManager.shared.isPaired
                                 ? "配对信任已建立（StikDebug 里也要有配对文件）"
                                 : "还没配对：先完成配对，StikDebug 里也要放配对文件")
                }
                Section {
                    if let stikDebug, stikDebug.isInstalled {
                        Button {
                            stikDebug.open()
                            dismiss()
                        } label: {
                            Label("打开 StikDebug 开 JIT",
                                  systemImage: "bolt.fill")
                        }
                    }
                    Button {
                        loopback.refresh()
                        refreshTick += 1
                    } label: {
                        Label("重新检测", systemImage: "arrow.clockwise")
                    }
                    Text("在 StikDebug 里点 Enable JIT 选「\(app.name)」；iOS 26/27 若提示配脚本，按它给的脚本（如 universal.js）选。开好后 App 自动拉起，别杀掉它。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .skListStyle()
            .navigationTitle("启动前开 JIT")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear { loopback.refresh() }
            .id(refreshTick)
        }
        .presentationDetents([.medium, .large])
    }

    private func checkRow(ok: Bool, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill"
                                 : "exclamationmark.circle.fill")
                .foregroundStyle(ok ? SKPalette.healthy : SKPalette.warning)
            Text(text).font(.subheadline)
        }
        .padding(.vertical, 2)
    }
}
