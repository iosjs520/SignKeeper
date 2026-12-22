// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI
import UniformTypeIdentifiers

/// 首页：状态三灯 + 准备进度 + 名额 + 已签列表（续签/导出）。行直接挂 Section 下（旧教训：整表包一格
/// 会连带触发按钮）。
/// 首页（状态+续签）与应用页（已签管理）共用一份实现，按 mode 分区，
/// 避免两页各写一套续签/副本/快照逻辑漂移。
enum HomeMode { case home, apps }

struct HomeView: View {
    var mode: HomeMode = .home
    @ObservedObject private var store = SignedAppsStore.shared
    @ObservedObject private var installer = SignInstallManager.shared
    @ObservedObject private var pairing = PairingManager.shared
    @ObservedObject private var accounts = AccountManager.shared
    @ObservedObject private var router = AppRouter.shared
    @ObservedObject private var loopback = LoopbackStatus.shared
    @ObservedObject private var sources = SourcesStore.shared
    @State private var now = Date()
    // 快照/导出/检测独立状态+generation（#7），互不串话、
    // 旧任务完成不覆盖新状态。
    @State private var checkMessage: String?
    @State private var checkGeneration = 0
    @State private var snapshotMessage: String?
    @State private var snapshotGeneration = 0
    @State private var exportMessage: String?
    @State private var exportGeneration = 0
    @State private var shareItem: ShareItem?
    @State private var errorText: String?
    @State private var cloneSource: SignedAppRecord?
    @State private var jitPromptApp: SignedAppRecord?
    @ObservedObject private var slotStore = SlotStore.shared
    @ObservedObject private var snapshotStore = SnapshotStore.shared
    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            List {
                if mode == .home, sources.autoCheckEnabled,
                   !sources.availableUpdates.isEmpty {
                    Section {
                        Button { router.tab = 3 } label: {
                            Label("软件源有 \(sources.availableUpdates.count) 个应用可更新，点这里查看",
                                  systemImage: "arrow.up.circle.fill")
                                .font(.headline)
                        }
                        .buttonStyle(.borderless)
                    }
                }

                if mode == .home {
                    HeroRenewCard(now: now)
                    StatusLightsCard()
                    PrepProgressCard()
                    Section { SigningIdentityRow() }
                }

                if mode == .home, loopback.state == .down {
                    Section {
                        NavigationLink {
                            LoopbackView()
                        } label: {
                            Label("回环没通：点这里看网络要求 / 自检",
                                  systemImage: "antenna.radiowaves.left.and.right")
                                .font(.headline)
                        }
                        Text("签装/续签分两阶段：先联网准备（蜂窝也行，申请描述文件+签名），准备好后连 Wi-Fi 或开飞行模式发送安装。Wi-Fi 开关关掉的纯蜂窝回环目前不支持（iOS 系统限制，不是 App 坏了）。续签 7 天一次，回家连 Wi-Fi 续即可。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                if mode == .home, accounts.savedRecords.isEmpty,
                   CertStore.shared.entries.isEmpty {
                    Section {
                        EmptyGuide(icon: "person.crop.circle.badge.plus",
                                   title: "先准备签名材料",
                                   detail: "添加 Apple ID（免费约 7 天一续）或导入自备证书（p12 + 描述文件），二选一。然后在「导入」页选 IPA 签名安装。")
                        Button { router.showIdentity = true } label: {
                            Label("去准备签名身份", systemImage: "arrow.right.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                }

                if mode == .apps {
                Section("名额总览") {
                    if SignModeStore.isCertificate {
                        Text(CertStore.shared.current.map {
                            "当前自备证书模式：用证书「\($0.name)」签，桌面名额以描述文件为准，不吃免费 ID 的 3 个上限。"
                        } ?? "当前自备证书模式，但证书库为空：先去签名身份页导入 p12 + 描述文件。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button { router.showIdentity = true } label: {
                            Label("去签名身份页", systemImage: "checkmark.seal")
                        }
                        .buttonStyle(.borderless)
                    } else if accounts.savedRecords.isEmpty {
                        EmptyGuide(icon: "person.crop.circle.badge.plus",
                                   title: "账号池为空",
                                   detail: "添加 Apple ID 后这里显示每个 ID 的名额占用；也可以切自备证书模式。")
                        Button { router.showIdentity = true } label: {
                            Label("去准备签名身份", systemImage: "arrow.right.circle")
                        }
                        .buttonStyle(.borderless)
                    }
                    if SignModeStore.isCertificate {
                        if !accounts.savedRecords.isEmpty {
                            Text("账号池里有 \(accounts.savedRecords.count) 个 ID，当前证书模式未使用，不受免费 ID 3 个上限约束（切回个人 Apple 账号才按 ID 名额算）。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(accounts.savedRecords) { record in
                            quotaRow(record)
                        }
                    }
                    if !SignModeStore.isCertificate {
                        Text("免费 ID 每台设备最多 3 个自签 App（含续签管家），多 ID 不叠加。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section {
                    NavigationLink {
                        CloneSlotSnapshotView()
                    } label: {
                        Label("分身 · 槽位 · 快照",
                              systemImage: "plus.square.on.square")
                            .font(.headline)
                    }
                    Text("副本 \(store.records.filter { $0.isClone }.count) 个 · 槽位 \(slotStore.slots.count) 个 · 快照 \(snapshotStore.snapshots.count) 份。副本独立数据隔离（占名额），槽位固定 ID 换绑不新增名额，快照可回滚版本（不含容器数据）。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section {
                    NavigationLink {
                        JITStatusView()
                    } label: {
                        Label("JIT 状态", systemImage: "bolt.circle")
                            .font(.headline)
                    }
                    Text(JITSupport.needsJITApps.isEmpty
                         ? "模拟器等需要 JIT 的 App：长按已签记录标记「需要 JIT」，启动前这里提示开 JIT。\(JITSupport.systemVerdict.title)。"
                         : "已标记 \(JITSupport.needsJITApps.count) 个需要 JIT 的 App，打开前先开 JIT。\(JITSupport.systemVerdict.title)。")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section {
                    ForEach(store.sortedByExpiry) { app in
                        appRow(app, now: now)
                    }
                    if store.records.isEmpty {
                        EmptyGuide(icon: "app.badge", title: "还没有已签 App",
                                   detail: "准备好材料后去「导入」页：选 IPA 文件，或粘贴下载链接下载后签名安装。")
                        Button { router.tab = 2 } label: {
                            Label("去导入 IPA", systemImage: "tray.and.arrow.down")
                        }
                        .buttonStyle(.borderless)
                    }
                    Button {
                        checkGeneration += 1
                        let generation = checkGeneration
                        checkMessage = "正在检测已卸载 App…"
                        Task {
                            let result = await installer.checkUninstalled()
                            if generation == checkGeneration {
                                checkMessage = result
                            }
                        }
                    } label: {
                        Label("检测已卸载 App", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.borderless)
                    .disabled(installer.isBusy)
                    if let checkMessage {
                        Text(checkMessage).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let snapshotMessage {
                        Text(snapshotMessage).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let exportMessage {
                        Text(exportMessage).font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("已签 App · 到期倒计时")
                } footer: {
                    Text("单续签只签目标一个；全部续签才签全部。长按记录可导出已签 IPA、移除记录。已卸载记录不会自动消失。")
                }
                }

                if installer.isBusy || !installer.steps.isEmpty {
                    Section("进度") {
                        ForEach(installer.steps) { step in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: stepIcon(step.state))
                                    .foregroundStyle(stepColor(step.state))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(step.title)
                                    if !step.detail.isEmpty {
                                        Text(step.detail).font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        if !installer.statusText.isEmpty {
                            Text(installer.statusText).font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        if installer.awaitingLoopbackSwitch {
                            Label("现在连上 Wi-Fi，或开飞行模式（回环工具保持开着），回环一通自动发送安装；装完记得关飞行模式。",
                                  systemImage: "airplane.circle")
                                .font(.subheadline).foregroundStyle(SKPalette.warning)
                            Button("先停下，稍后发送（已签包已缓存）") {
                                installer.cancelWaiting()
                            }
                            .buttonStyle(.borderless)
                        }
                        if let progress = pairing.verifyProgressText {
                            Text(progress).font(.footnote).foregroundStyle(.secondary)
                        }
                        if let exportURL = installer.lastExportURL {
                            Button {
                                shareItem = ShareItem(url: exportURL)
                            } label: {
                                Label("分享 / 保存已签 IPA", systemImage: "square.and.arrow.up")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                if let error = installer.errorText {
                    ErrorCard(message: error)
                }
                if let errorText {
                    ErrorCard(message: errorText)
                }

                if !installer.preparedPackages.isEmpty {
                    Section {
                        ForEach(installer.preparedPackages) { meta in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(meta.name) 已备好，等发送安装").font(.headline)
                                Text("联网准备已完成（\(meta.preparedAt.formatted(date: .abbreviated, time: .shortened))），描述文件到期 \(meta.profileExpiration.formatted(date: .abbreviated, time: .shortened))。连上 Wi-Fi 或开飞行模式（回环工具开着）后点继续发送；装完记得关飞行模式。")
                                    .font(.caption).foregroundStyle(.secondary)
                                HStack {
                                    Button("继续发送安装") {
                                        Task { await installer.resumePrepared(meta) }
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(installer.isBusy)
                                    Spacer()
                                    Button("丢弃已签包", role: .destructive) {
                                        installer.discardPrepared(meta)
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(installer.isBusy)
                                }
                            }
                        }
                    } header: {
                        Text("已备好 · 待发送")
                    }
                }

                if mode == .home {
                Section {
                    StatefulButton(
                        title: installer.isBusy ? "续签中…"
                            : "立即续签全部（\(store.records.count)）",
                        icon: "arrow.clockwise",
                        state: installer.isBusy ? .running
                            : store.records.isEmpty ? .disabled : .idle) {
                        Task { await installer.renewAll() }
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } footer: {
                    Text("两阶段：先联网准备，再连 Wi-Fi/开飞行发送（回环工具开着）。覆盖安装保数据；换 ID/换团队续签会被系统拒绝。免费 ID 约 7 天续一次即可长期用。")
                }
                }

            }
            .skListStyle()
            .task {
                if sources.autoCheckEnabled, sources.fetched.isEmpty {
                    await sources.refreshAll()
                }
            }
            .navigationTitle(mode == .home ? "首页" : "应用")
            .onAppear {
                store.refreshSelfRecord()
                accounts.refreshSaved()
                installer.refreshPrepared()
            }
            .onReceive(ticker) { now = $0 }
            .sheet(item: $shareItem) { item in
                ShareSheet(items: [item.url])
            }
            .sheet(item: $cloneSource) { source in
                CreateCloneSheet(source: source)
            }
            .sheet(item: $jitPromptApp) { app in
                JITLaunchPromptView(app: app)
            }
            .onReceive(NotificationCenter.default.publisher(
                for: .skAppLockDismissSheets)) { _ in
                shareItem = nil; cloneSource = nil; jitPromptApp = nil
            }
        }
    }

    private func quotaRow(_ record: AccountStore.Record) -> some View {
        let paid = [1, 2].contains(record.teamTypeRaw ?? 3)
        let used = store.usedSlots(accountID: record.id)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(Theme.caramel)
                        .frame(width: 40, height: 40)
                    Image(systemName: "person.fill")
                        .foregroundStyle(Color(.systemBackground))
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(AccountStore.maskedEmail(record.email))
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1).truncationMode(.middle)
                        if record.isPrimary {
                            Text("主 ID")
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Theme.caramel, in: Capsule())
                                .foregroundStyle(Color(.systemBackground))
                        }
                    }
                    Text(quotaSubtitle(record, paid: paid))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if paid {
                    Text("不限名额").font(.subheadline.weight(.semibold))
                        .foregroundStyle(SKPalette.healthy)
                } else {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("\(used)/3")
                            .font(.title3.weight(.bold).monospacedDigit())
                            .foregroundStyle(used >= 3 ? SKPalette.warning : .primary)
                        Text(used >= 3 ? "名额已满" : "还可签 \(3 - used) 个")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if !paid {
                HStack(spacing: 6) {
                    ForEach(0..<3, id: \.self) { i in
                        Capsule()
                            .fill(i < used ? Theme.caramel
                                  : Color.secondary.opacity(0.2))
                            .frame(height: 8)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    /// 名额行副文案按实际效期：长效证书不写 7 天。
    private func quotaSubtitle(_ record: AccountStore.Record, paid: Bool) -> String {
        if paid { return "付费账号 · 约 1 年续签" }
        if let expiry = store.latestExpiry(accountID: record.id),
           expiry.timeIntervalSinceNow > 14 * 86400 {
            return "个人账号 · 长效证书"
        }
        return "免费账号 · 7 天续签"
    }

    private func appRow(_ app: SignedAppRecord, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(app.name).font(.headline)
                    .lineLimit(1).truncationMode(.tail)
                if app.isClone {
                    Text("副本").font(SKText.badge).fixedSize()
                        .foregroundStyle(SKPalette.healthy)
                }
                if app.slotID != nil {
                    Text("槽位").font(SKText.badge).fixedSize()
                        .foregroundStyle(SKPalette.healthy)
                }
                if app.customize?.needsJIT == true {
                    Text("需要 JIT").font(SKText.badge).fixedSize()
                        .foregroundStyle(SKPalette.warning)
                }
                if let plugins = app.customize?.injectPlugins,
                   !plugins.isEmpty {
                    Text("插件 \(plugins.count)").font(SKText.badge).fixedSize()
                        .foregroundStyle(SKPalette.healthy)
                }
                Spacer()
                Text(countdown(to: app.profileExpiration, now: now))
                    .font(.system(.body, design: .monospaced).bold())
                    .lineLimit(1).fixedSize()
                    .foregroundStyle(urgencyColor(app.profileExpiration, now: now))
            }
            Text("\(app.bundleID) · \(app.version.isEmpty ? "" : "v\(app.version) · ")\(signerText(app))")
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
            if let customize = app.customize, !customize.isEmpty {
                Text(customize.summary).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if app.maybeUninstalled == true {
                Label("可能已卸载（探针没通，确认不在桌面后移除记录）",
                      systemImage: "questionmark.circle")
                    .font(.caption).foregroundStyle(SKPalette.warning)
            }
            HStack {
                Text("到期：\(app.profileExpiration.formatted(date: .abbreviated, time: .standard))")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(app.isSelf ? "续签自己" : "续签") {
                    Task { await installer.renew(app) }
                }
                .font(.subheadline)
                .buttonStyle(.borderless)
                .disabled(installer.isBusy)
            }
        }
        .padding(.vertical, 2)
        .swipeActions {
            if !app.isSelf {
                Button(role: .destructive) {
                    store.remove(bundleID: app.bundleID)
                } label: {
                    Label("移除记录", systemImage: "trash")
                }
                // 签装中禁删（#6）：完成回调无条件 upsert 会让
                // 已删记录复活且存档已没。
                .disabled(installer.isBusy)
            }
        }
        .contextMenu {
            if !app.isSelf {
                Button {
                    cloneSource = app
                } label: {
                    Label("建副本（独立分身）",
                          systemImage: "plus.square.on.square")
                }
                .disabled(installer.isBusy)
                Button {
                    snapshotGeneration += 1
                    let generation = snapshotGeneration
                    snapshotMessage = "正在拍快照…"
                    Task {
                        let (snapshot, error) = await snapshotStore.create(
                            record: app, label: "手动快照")
                        if generation == snapshotGeneration {
                            snapshotMessage = snapshot.map {
                                "已拍快照：\($0.name) \($0.version)。回滚去「分身 · 槽位 · 快照」页。"
                            } ?? error
                        }
                    }
                } label: {
                    Label("拍快照（更新前）", systemImage: "camera")
                }
                .disabled(installer.isBusy
                          || snapshotStore.creatingBundleIDs
                              .contains(app.bundleID))
                Button {
                    Task { await exportSigned(app) }
                } label: {
                    Label("导出已签 IPA（重签打包）", systemImage: "square.and.arrow.up")
                }
                .disabled(installer.isBusy)
                if app.customize?.needsJIT == true {
                    Button {
                        jitPromptApp = app
                    } label: {
                        Label("启动前开 JIT", systemImage: "bolt.fill")
                    }
                    Button {
                        setNeedsJIT(app, false)
                    } label: {
                        Label("取消需要 JIT 标记", systemImage: "bolt.slash")
                    }
                    .disabled(installer.isBusy)
                } else {
                    Button {
                        setNeedsJIT(app, true)
                    } label: {
                        Label("标记需要 JIT", systemImage: "bolt.circle")
                    }
                    .disabled(installer.isBusy)
                }
                Button(role: .destructive) {
                    store.remove(bundleID: app.bundleID)
                } label: {
                    Label("移除记录（不删桌面 App）", systemImage: "trash")
                }
                .disabled(installer.isBusy)
            }
        }
    }

    private func setNeedsJIT(_ app: SignedAppRecord, _ on: Bool) {
        guard !installer.isBusy else {
            snapshotMessage = "正在签装，等完成后再改 JIT 标记。"
            return
        }
        // 以最新记录为底合并（#6），不用旧快照覆盖新到期/定制/账号
        var updated = store.record(bundleID: app.bundleID) ?? app
        var customize = updated.customize ?? CustomizeOptions()
        customize.needsJIT = on ? true : nil
        updated.customize = customize.isEmpty ? nil : customize
        store.upsert(updated)
        snapshotMessage = on
            ? "已标记「\(app.name)」需要 JIT：打开它之前先开 JIT（长按记录点「启动前开 JIT」看检查与跳转）。"
            : "已取消「\(app.name)」的需要 JIT 标记。"
    }

    private func signerText(_ app: SignedAppRecord) -> String {
        if let certID = app.certID {
            let name = CertStore.shared.entry(id: certID)?.name
            return name.map { "证书签 · \($0)" } ?? "证书签（证书已删）"
        }
        return app.accountEmail.map { AccountStore.maskedEmail($0) }
            ?? "未绑定 ID"
    }

    private func exportSigned(_ app: SignedAppRecord) async {
        exportGeneration += 1
        let generation = exportGeneration
        let originalID = app.originalBundleID ?? app.bundleID
        let ipa = SignedAppsStore.storedIPAURL(bundleID: originalID)
        exportMessage = "正在准备导出「\(app.name)」…"
        let info = try? await Task.detached(priority: .userInitiated) {
            try IPAParser.parse(url: ipa)
        }.value
        guard generation == exportGeneration else { return }
        guard let info else {
            exportMessage = nil
            errorText = "导出失败：找不到「\(app.name)」的存档 IPA，或存档已损坏。去导入页重新导入原 IPA 签一次再导出。"
            return
        }
        // 解析期间另一签装启动会撞 scope 静默失败（#7）：
        // 先查忙，给明确反馈，不停在「正在准备导出」。
        guard !installer.isBusy else {
            exportMessage = "正在签装/续签，导出未开始。等当前任务完成后再导出「\(app.name)」。"
            return
        }
        let customize = app.customize ?? CustomizeOptions()
        if let certID = app.certID,
           let cert = CertStore.shared.entry(id: certID) {
            await installer.signAndInstallCert(
                ipaURL: ipa, info: info, cert: cert,
                customize: customize, exportOnly: true)
        } else if let accountID = app.accountID,
                  let account = AccountStore.record(id: accountID) {
            await installer.signAndInstall(
                ipaURL: ipa, info: info, account: account,
                customize: customize, exportOnly: true)
        } else {
            exportMessage = nil
            errorText = "导出失败：绑定的签名材料已不在池里（证书被删或 ID 被移除，重新导入/添加后再导出）。"
            return
        }
        if generation == exportGeneration {
            exportMessage = installer.errorText == nil
                ? "导出处理完成，分享按钮在进度区（或导入页）。"
                : "导出未完成，看上面错误卡。"
        }
    }

    private func countdown(to expiry: Date, now: Date) -> String {
        let remain = Int(expiry.timeIntervalSince(now))
        if remain <= 0 { return "已到期" }
        let d = remain / 86400
        let h = (remain % 86400) / 3600
        let m = (remain % 3600) / 60
        let s = remain % 60
        return String(format: "%d天 %02d:%02d:%02d", d, h, m, s)
    }

    private func urgencyColor(_ expiry: Date, now: Date) -> Color {
        let remain = expiry.timeIntervalSince(now)
        if remain < 86400 { return SKPalette.critical }
        if remain < 2 * 86400 { return SKPalette.warning }
        return Theme.caramel
    }

    private func stepIcon(_ state: SignInstallManager.StepItem.State) -> String {
        switch state {
        case .pending: return "circle"
        case .running: return "arrow.triangle.2.circlepath.circle"
        case .done: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.circle.fill"
        }
    }

    private func stepColor(_ state: SignInstallManager.StepItem.State) -> Color {
        switch state {
        case .pending: return .secondary
        case .running: return SKPalette.warning
        case .done: return SKPalette.healthy
        case .warning: return SKPalette.warning
        case .failed: return SKPalette.critical
        }
    }
}


/// 首页 Hero（紧凑版）：左侧鸡神小鸡 + 细进度弧 + 右侧剩余大数字/
/// 模式说明/状态行，下方双列摘要。文案与刻度分母按实际效期自适应：
/// 长效证书（>14 天）不写 7 天、按年算比例；付费约 1 年；免费 7 天内写 7 天周期。
struct HeroRenewCard: View {
    var now: Date
    @ObservedObject private var store = SignedAppsStore.shared
    @ObservedObject private var accounts = AccountManager.shared
    @ObservedObject private var loopback = LoopbackStatus.shared
    @ObservedObject private var pairing = PairingManager.shared
    @AppStorage(SKPrefs.accentKey) private var accentRaw = AccentChoice.ink.rawValue

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 16) {
                ChickMark(fraction: progressFraction)
                    .frame(width: 92, height: 92)
                VStack(alignment: .leading, spacing: 3) {
                    Text(remainingHeadline)
                        .font(.system(size: 30, weight: .bold)).monospacedDigit()
                        .foregroundStyle(SKPalette.ink)
                        .lineLimit(1).minimumScaleFactor(0.7)
                    Text(modeText).font(SKText.secondary)
                        .foregroundStyle(SKPalette.inkSecondary)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        Circle().fill(statusColor).frame(width: 8, height: 8)
                        Text(statusText).font(SKText.footnote)
                            .foregroundStyle(SKPalette.inkSecondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 12) {
                summaryTile(title: "已签应用", value: "\(store.records.count) 个",
                            detail: store.records.isEmpty ? "去导入页签装" : "含续签管家自己")
                summaryTile(title: "名额", value: quotaValue, detail: quotaDetail)
            }
        }
        .padding(16)
        .background(SKPalette.surface,
                    in: RoundedRectangle(cornerRadius: SKMetrics.heroRadius))
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func summaryTile(title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(SKText.sectionHeader)
                .foregroundStyle(SKPalette.inkSecondary)
            Text(value).font(.system(size: 18, weight: .semibold)).monospacedDigit()
                .foregroundStyle(SKPalette.ink)
            Text(detail).font(SKText.footnote)
                .foregroundStyle(SKPalette.inkTertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(SKPalette.canvas,
                    in: RoundedRectangle(cornerRadius: 14))
    }

    private var soonest: SignedAppRecord? { store.sortedByExpiry.first }
    /// 最近到期记录对应账号是否付费（绑不到时看主 ID）。
    private var soonestIsPaid: Bool {
        let record = soonest?.accountID.flatMap { id in
            accounts.savedRecords.first { $0.id == id }
        } ?? accounts.savedRecords.first(where: { $0.isPrimary })
            ?? accounts.savedRecords.first
        return [1, 2].contains(record?.teamTypeRaw ?? 3)
    }
    private var remainingSeconds: TimeInterval {
        soonest?.profileExpiration.timeIntervalSince(now) ?? 0
    }
    private var remainingHeadline: String {
        guard soonest != nil else { return "还没签过" }
        if remainingSeconds <= 0 { return "已到期" }
        let d = Int(remainingSeconds) / 86400
        let h = (Int(remainingSeconds) % 86400) / 3600
        return d > 0 ? "还剩 \(d) 天 \(h) 时" : "还剩 \(h) 时"
    }
    /// 进度弧分母自适应：长效/付费按年，免费短周期按 7 天，中间段按 14 天。
    private var progressFraction: Double {
        guard soonest != nil, remainingSeconds > 0 else { return 0 }
        let cycle: TimeInterval = (soonestIsPaid || remainingSeconds > 14 * 86400)
            ? 365 * 86400
            : remainingSeconds > 7 * 86400 ? 14 * 86400 : 7 * 86400
        return min(1, max(0, remainingSeconds / cycle))
    }
    private var modeText: String {
        if SignModeStore.isCertificate {
            guard let cert = CertStore.shared.current else {
                return "自备证书模式 · 证书库为空，去签名身份页导入"
            }
            return "自备证书 · \(cert.name)（\(cert.kind.title)）"
        }
        guard let soonest else { return "准备签名身份后导入 IPA 签装" }
        if remainingSeconds <= 0 { return "\(soonest.name) 签名已到期，请续签" }
        if soonestIsPaid { return "付费 Apple 账号 · 约 1 年续签周期" }
        if remainingSeconds > 14 * 86400 {
            return "个人 Apple 账号 · 长效证书"
        }
        if remainingSeconds > 7 * 86400 {
            return "个人 Apple 账号 · 证书有效期较长"
        }
        return "个人 Apple 账号 · 7 天续签周期"
    }
    private var statusColor: Color {
        guard soonest != nil else { return SKPalette.warning }
        if remainingSeconds <= 0 { return SKPalette.critical }
        return pairing.isPaired && loopback.state == .ready
            ? SKPalette.healthy : SKPalette.warning
    }
    private var statusText: String {
        guard let soonest else { return "先添加 Apple ID" }
        let expiry = soonest.profileExpiration
            .formatted(date: .abbreviated, time: .shortened)
        if remainingSeconds <= 0 {
            return "\(soonest.name) 已到期 · \(expiry)"
        }
        return "\(soonest.name) 签名有效 · 到期 \(expiry)"
    }
    private var quotaValue: String {
        if SignModeStore.isCertificate { return "证书" }
        guard let primary = accounts.savedRecords.first(where: { $0.isPrimary })
                ?? accounts.savedRecords.first else { return "—" }
        if [1, 2].contains(primary.teamTypeRaw ?? 3) { return "不限" }
        return "\(store.usedSlots(accountID: primary.id))/3"
    }
    private var quotaDetail: String {
        if SignModeStore.isCertificate {
            return CertStore.shared.current.map {
                "到期 \($0.earliestExpiration.formatted(date: .abbreviated, time: .omitted))"
            } ?? "还没导入证书"
        }
        if accounts.savedRecords.isEmpty { return "还没添加 ID" }
        let primary = accounts.savedRecords.first(where: { $0.isPrimary })
            ?? accounts.savedRecords.first
        if let primary, [1, 2].contains(primary.teamTypeRaw ?? 3) {
            return "付费账号不限名额"
        }
        return "免费 ID 每台最多 3 个"
    }
}

/// 鸡神小鸡（与桌面图标同一只续签环小鸡）：图标图 + 一圈细进度弧
/// 表示剩余比例。深色模式下图片白底圆角呈现，与图标一致。
struct ChickMark: View {
    var fraction: Double
    var body: some View {
        ZStack {
            Circle()
                .stroke(SKPalette.surfaceSecondary, lineWidth: 3.5)
                .padding(3)
            Circle()
                .trim(from: 0, to: max(0.001, min(1, fraction)))
                .stroke(SKPalette.accent,
                        style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(3)
            Image("ChickLogo")
                .resizable()
                .scaledToFit()
                .clipShape(Circle())
                .padding(9)
        }
        .accessibilityLabel("续签环小鸡，剩余比例 \(Int(fraction * 100))%")
    }
}
