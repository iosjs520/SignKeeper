// SPDX-License-Identifier: AGPL-3.0-only
import SideSign
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 设置页：账号与签名 / 外观与存储两大组（真功能，不画假按钮），
/// 另保留配对回环与帮助诊断入口。分组标题在卡外、行高 56、
/// 线性单色图标、行尾值+箭头、开关绿色。
struct SettingsView: View {
    @State private var notificationStatus = "查询中…"
    @State private var currentIcon = UIApplication.shared.alternateIconName
    @State private var iconError: String?
    @State private var backgroundStatus = "尚未查询"
    @State private var lastScheduleResult: String?
    @State private var refreshTick = 0
    @State private var lockAlert: String?
    @ObservedObject private var pairing = PairingManager.shared
    @ObservedObject private var appLock = AppLockManager.shared
    @AppStorage("sk.appearance") private var appearanceRaw = AppearanceMode.system.rawValue
    @AppStorage(SKPrefs.accentKey) private var accentRaw = AccentChoice.ink.rawValue
    @AppStorage(SKPrefs.startTabKey) private var startTab = 0
    @AppStorage(SKPrefs.remindEnabledKey) private var remindEnabled = true
    @AppStorage(SKPrefs.remindDaysKey) private var remindDays = 3

    @ObservedObject private var accounts = AccountManager.shared
    @ObservedObject private var localDAV = LocalDAVServer.shared
    @ObservedObject private var remoteDAV = RemoteDAVStore.shared
    @ObservedObject private var backupStore = BackupStore.shared
    @ObservedObject private var certs = CertStore.shared
    @AppStorage("sk.signMode") private var signModeRaw = SignMode.appleID.rawValue
    @State private var copiedUDID = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: SKMetrics.sectionSpacing) {
                    deviceHeader
                    tutorialCard
                    accountSignSection
                    loopbackSection
                    sourcesSection
                    filesSection
                    appearanceStorageSection
                    helpSection
                    VStack(spacing: 3) {
                        Text("续签管家 \(appVersionText)")
                            .font(SKText.footnote)
                            .foregroundStyle(SKPalette.inkTertiary)
                        Text("免费开源 · AGPL-3.0 · 源码公开")
                            .font(SKText.footnote)
                            .foregroundStyle(SKPalette.inkTertiary)
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, SKMetrics.pagePadding)
                .padding(.vertical, 12)
            }
            .skPage()
            .navigationTitle("设置")
            .onAppear {
                currentIcon = UIApplication.shared.alternateIconName
                refreshNotificationStatus()
                refreshBackgroundStatus()
                accounts.refreshSaved()
                WorkbenchStore.shared.refresh()
                BackupStore.shared.refresh()
                refreshTick += 1
            }
            .alert("应用锁", isPresented: Binding(
                get: { lockAlert != nil },
                set: { if !$0 { lockAlert = nil } })) {
                Button("知道了", role: .cancel) { lockAlert = nil }
            } message: {
                Text(lockAlert ?? "")
            }
        }
    }

    // MARK: 账号与签名

    private var accountSignSection: some View {
        SurfaceSection(title: "签名") {
            SigningIdentityRow()
            NavigationLink { AnisetteLineView() } label: {
                SKListRow(icon: "network", title: "验证线路",
                          value: currentLineName, showChevron: true)
            }.buttonStyle(.plain)
            NavigationLink { PairingView() } label: {
                SKListRow(icon: "link.circle", title: "配对信任",
                          subtitle: "无线信任（签装通道凭据）",
                          value: pairing.isPaired ? "已建立" : "未配对",
                          statusColor: pairing.isPaired
                              ? SKPalette.healthy : SKPalette.critical,
                          showChevron: true)
            }.buttonStyle(.plain)
            NavigationLink { ReminderSettingsView() } label: {
                SKListRow(icon: "bell.badge", title: "自动续签",
                          subtitle: "到期本地通知提醒（不自动签装）",
                          value: remindEnabled ? "提前 \(remindDays) 天提醒" : "已关闭",
                          showChevron: true)
            }.buttonStyle(.plain)
            NavigationLink { AppIDQuotaView() } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        Image(systemName: "number.square")
                            .font(.system(size: 17))
                            .foregroundStyle(SKPalette.rowIcon)
                            .frame(width: SKMetrics.iconFrame)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("App ID 明细与额度").font(SKText.rowTitle)
                                .foregroundStyle(SKPalette.ink)
                            Text("拉取已注册 App ID 列表与到期；已用额度苹果不下发")
                                .font(SKText.footnote)
                                .foregroundStyle(SKPalette.inkTertiary)
                        }
                        Spacer()
                        Text("--/10").font(SKText.secondary).monospacedDigit()
                            .foregroundStyle(SKPalette.inkSecondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(SKPalette.inkTertiary)
                    }
                    ProgressView(value: 0, total: 10)
                        .tint(SKPalette.accent)
                        .padding(.leading, 36)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: SKMetrics.rowMinHeight)
                .contentShape(Rectangle())
                .overlay(alignment: .bottom) {
                    Rectangle().fill(SKPalette.hairline).frame(height: 0.5)
                        .padding(.leading, 52)
                }
            }.buttonStyle(.plain)
            NavigationLink { SignImportPrefsView() } label: {
                SKListRow(icon: "slider.horizontal.3", title: "签名与导入偏好",
                          subtitle: "ID 与证书双模式默认配置 · 导入后自动签装",
                          value: defaultAccountText,
                          showChevron: true, showHairline: false)
            }.buttonStyle(.plain)
        }
    }

    private var loopbackSection: some View {
        SurfaceSection(title: "配对与回环") {
            NavigationLink { LoopbackView() } label: {
                SKListRow(icon: "arrow.triangle.2.circlepath.circle",
                          title: "回环通道", subtitle: "自检与网络要求",
                          showChevron: true)
            }.buttonStyle(.plain)
            NavigationLink { JITStatusView() } label: {
                SKListRow(icon: "bolt.circle",
                          title: "JIT 状态",
                          subtitle: "条件检测、工具跳转、需要 JIT 的 App",
                          value: JITSupport.needsJITApps.isEmpty
                              ? nil
                              : "\(JITSupport.needsJITApps.count) 个已标记",
                          showChevron: true, showHairline: false)
            }.buttonStyle(.plain)
        }
    }

    // MARK: 软件源

    private var sourcesSection: some View {
        SurfaceSection(title: "软件源") {
            Button { AppRouter.shared.tab = 3 } label: {
                SKListRow(icon: "square.stack.3d.up", title: "管理软件源",
                          subtitle: "添加自己的源地址、浏览下载签装",
                          value: "\(SourcesStore.shared.records.count) 个源",
                          showChevron: true)
            }.buttonStyle(.plain)
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 17))
                    .foregroundStyle(SKPalette.rowIcon)
                    .frame(width: SKMetrics.iconFrame)
                VStack(alignment: .leading, spacing: 1) {
                    Text("自动检查更新").font(SKText.rowTitle)
                        .foregroundStyle(SKPalette.ink)
                    Text("打开软件源时拉取最新版本并提示，不自动安装")
                        .font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkTertiary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { SourcesStore.shared.autoCheckEnabled },
                    set: { SourcesStore.shared.setAutoCheck($0) }))
                    .labelsHidden().tint(SKPalette.healthy)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: SKMetrics.rowMinHeight)
        }
    }

    // MARK: 文件与传输

    private var filesSection: some View {
        SurfaceSection(title: "文件与传输") {
            NavigationLink { WorkbenchView() } label: {
                SKListRow(icon: "folder", title: "文件工作台",
                          subtitle: "导入/下载文件统一管理，点 IPA 直接签装",
                          value: "\(WorkbenchStore.shared.files.count) 个文件",
                          showChevron: true)
            }.buttonStyle(.plain)
            NavigationLink { DownloadCenterView() } label: {
                SKListRow(icon: "arrow.down.circle", title: "下载管理中心",
                          subtitle: "软件源与直链下载统一管理，后台续传",
                          value: DownloadCenter.shared.activeCount > 0
                              ? "\(DownloadCenter.shared.activeCount) 个进行中" : "无进行中",
                          showChevron: true)
            }.buttonStyle(.plain)
            NavigationLink { ProcessingQueueView() } label: {
                SKListRow(icon: "list.bullet.rectangle.portrait", title: "处理队列",
                          subtitle: "签装/续签/下载任务状态、重试与取消",
                          value: TaskQueueStore.shared.activeCount > 0
                              ? "\(TaskQueueStore.shared.activeCount) 个进行中" : "无进行中",
                          showChevron: true)
            }.buttonStyle(.plain)
            NavigationLink { LocalDAVView() } label: {
                SKListRow(icon: "wifi.router", title: "无线文件传输",
                          subtitle: "局域网 HTTP/WebDAV，电脑浏览器传 IPA 进出工作台",
                          value: localDAV.isRunning ? "开启中" : "已关闭",
                          statusColor: localDAV.isRunning
                              ? SKPalette.healthy : nil,
                          showChevron: true)
            }.buttonStyle(.plain)
            NavigationLink { RemoteDAVServersView() } label: {
                SKListRow(icon: "externaldrive.badge.icloud", title: "远程网盘",
                          subtitle: "WebDAV 服务器浏览、下载进工作台、上传",
                          value: remoteDAV.servers.isEmpty
                              ? "未添加" : "\(remoteDAV.servers.count) 台服务器",
                          showChevron: true)
            }.buttonStyle(.plain)
            NavigationLink { BackupView() } label: {
                SKListRow(icon: "lock.shield", title: "备份与还原",
                          subtitle: "整包/单应用加密备份，密码保护",
                          showChevron: true)
            }.buttonStyle(.plain)
            NavigationLink { CloneSlotSnapshotView() } label: {
                SKListRow(icon: "plus.square.on.square",
                          title: "分身 · 槽位 · 快照",
                          subtitle: "多开副本、固定 ID 槽位换绑、快照回滚",
                          value: "副本 \(SignedAppsStore.shared.records.filter { $0.isClone }.count) · 槽位 \(SlotStore.shared.slots.count) · 快照 \(SnapshotStore.shared.snapshots.count)",
                          showChevron: true)
            }.buttonStyle(.plain)
            NavigationLink { PluginLibraryView() } label: {
                SKListRow(icon: "puzzlepiece.extension",
                          title: "插件库",
                          subtitle: "自备 dylib / deb 注入文件，签装时注入",
                          value: "\(PluginStore.shared.library.count) 个插件",
                          showChevron: true, showHairline: false)
            }.buttonStyle(.plain)
        }
    }

    // MARK: 外观与存储

    private var appearanceStorageSection: some View {
        SurfaceSection(title: "外观与存储") {
            pickerRow(icon: "circle.lefthalf.filled", title: "外观") {
                Picker("外观", selection: $appearanceRaw) {
                    ForEach(AppearanceMode.allCases, id: \.rawValue) { mode in
                        Text(mode.label).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.menu).labelsHidden()
            }
            NavigationLink { AccentPickerView() } label: {
                SKListRow(icon: "paintpalette", title: "强调色",
                          value: (AccentChoice(rawValue: accentRaw) ?? .ink).label,
                          showChevron: true)
            }.buttonStyle(.plain)
            pickerRow(icon: "house", title: "默认启动页") {
                Picker("默认启动页", selection: $startTab) {
                    Text("首页").tag(0)
                    Text("应用").tag(1)
                    Text("导入").tag(2)
                    Text("软件源").tag(3)
                    Text("设置").tag(4)
                }
                .pickerStyle(.menu).labelsHidden()
            }
            HStack(spacing: 12) {
                Image(systemName: "faceid")
                    .font(.system(size: 17))
                    .foregroundStyle(SKPalette.rowIcon)
                    .frame(width: SKMetrics.iconFrame)
                VStack(alignment: .leading, spacing: 1) {
                    Text("应用锁").font(SKText.rowTitle)
                        .foregroundStyle(SKPalette.ink)
                    Text("Face ID / 设备密码，冷启动与回前台验证")
                        .font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkTertiary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { SKPrefs.appLockEnabled },
                    set: { toggleAppLock($0) }))
                    .labelsHidden()
                    .tint(SKPalette.healthy)
                    .disabled(appLock.authenticating)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: SKMetrics.rowMinHeight)
            .overlay(alignment: .bottom) {
                Rectangle().fill(SKPalette.hairline).frame(height: 0.5)
                    .padding(.leading, 52)
            }
            NavigationLink { IconPickerView() } label: {
                HStack(spacing: 12) {
                    Image(iconPreviewName(currentIcon))
                        .resizable().frame(width: 28, height: 28)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                        .frame(width: SKMetrics.iconFrame)
                    Text("桌面图标").font(SKText.rowTitle)
                        .foregroundStyle(SKPalette.ink)
                    Spacer()
                    Text(iconStyleName(currentIcon))
                        .font(SKText.secondary)
                        .foregroundStyle(SKPalette.inkSecondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SKPalette.inkTertiary)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: SKMetrics.rowMinHeight)
                .contentShape(Rectangle())
                .overlay(alignment: .bottom) {
                    Rectangle().fill(SKPalette.hairline).frame(height: 0.5)
                        .padding(.leading, 52)
                }
            }.buttonStyle(.plain)
            NavigationLink { StorageManageView() } label: {
                SKListRow(icon: "internaldrive", title: "存储管理",
                          subtitle: "文档 / 缓存 / 已备包占用",
                          showChevron: true, showHairline: false)
            }.buttonStyle(.plain)
        }
    }

    private var helpSection: some View {
        SurfaceSection(title: "帮助与诊断") {
            NavigationLink { DeveloperGuideView() } label: {
                SKListRow(icon: "list.clipboard", title: "开通引导",
                          showChevron: true)
            }.buttonStyle(.plain)
            NavigationLink { NotificationBackgroundView() } label: {
                SKListRow(icon: "bell", title: "通知与后台",
                          value: notificationStatus, showChevron: true)
            }.buttonStyle(.plain)
            NavigationLink { ProbeLogView() } label: {
                SKListRow(icon: "list.bullet.rectangle", title: "日志",
                          showChevron: true)
            }.buttonStyle(.plain)
            Link(destination: URL(string: "https://t.me/iosjs520")!) {
                SKListRow(icon: "paperplane", title: "iOS鸡神频道",
                          showChevron: true, showHairline: false)
            }.buttonStyle(.plain)
        }
    }

    private func pickerRow<Content: View>(icon: String, title: String,
                                          @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17))
                .foregroundStyle(SKPalette.rowIcon)
                .frame(width: SKMetrics.iconFrame)
            Text(title).font(SKText.rowTitle)
                .foregroundStyle(SKPalette.ink)
            Spacer()
            content()
        }
        .padding(.horizontal, 16)
        .frame(minHeight: SKMetrics.rowMinHeight)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SKPalette.hairline).frame(height: 0.5)
                .padding(.leading, 52)
        }
    }

    // MARK: 行尾值

    private var primaryRecord: AccountStore.Record? {
        accounts.savedRecords.first(where: { $0.isPrimary })
            ?? accounts.savedRecords.first
    }
    private var primaryEmailText: String? {
        primaryRecord.map { AccountStore.maskedEmail($0.email) }
    }
    private var loginStateText: String {
        if accounts.savedRecords.isEmpty { return "未登录" }
        let expired = accounts.savedRecords.filter { $0.tokenExpired }.count
        if expired > 0 { return "\(accounts.savedRecords.count) 个 ID · \(expired) 个过期" }
        return "\(accounts.savedRecords.count) 个 ID · 已登录"
    }
    private var certValueText: String {
        if SignModeStore.isCertificate {
            guard let current = certs.current else { return "证书库为空" }
            return "\(current.name) · 到期 \(current.earliestExpiration.formatted(date: .abbreviated, time: .omitted))"
        }
        if !certs.entries.isEmpty {
            return "自备 \(certs.entries.count) 套"
        }
        guard let record = primaryRecord, record.certP12 != nil else { return "未就绪" }
        if let expiry = record.certExpiration {
            return "到期 \(expiry.formatted(date: .abbreviated, time: .omitted))"
        }
        return "已就绪"
    }
    private var currentLineName: String {
        _ = refreshTick
        guard let node = AccountStore.anisetteNodeURL else { return "本机生成（实验）" }
        if let line = AccountStore.anisetteLines.first(where: { $0.url == node }) {
            return String(line.name.split(separator: "·").first?
                .trimmingCharacters(in: .whitespaces) ?? line.name)
        }
        return node.host ?? "自定义"
    }
    private var defaultAccountText: String {
        _ = refreshTick
        guard let id = SKPrefs.defaultAccountID,
              let record = AccountStore.record(id: id) else { return "跟随主 ID" }
        return AccountStore.maskedEmail(record.email)
    }

    /// 开/关应用锁都先验证本人；设备无密码等不可用时不允许开启并说明。
    private func toggleAppLock(_ on: Bool) {
        if on {
            let availability = AppLockManager.availability()
            guard availability.ok else {
                lockAlert = availability.reason
                return
            }
            appLock.authenticate(reason: "开启应用锁前先验证") { success in
                if success {
                    UserDefaults.standard.set(true, forKey: SKPrefs.appLockKey)
                    appLock.locked = false
                    refreshTick += 1
                } else {
                    lockAlert = "验证没通过，应用锁没有开启。"
                }
            }
        } else {
            appLock.authenticate(reason: "关闭应用锁前先验证") { success in
                if success {
                    UserDefaults.standard.set(false, forKey: SKPrefs.appLockKey)
                    appLock.locked = false
                    refreshTick += 1
                } else {
                    lockAlert = "验证没通过，应用锁保持开启。"
                }
            }
        }
    }

    private var deviceHeader: some View {
        let device = pairing.storedDevice()
        return Button {
            if let udid = device?.udid {
                // 敏感复制 localOnly+2 分钟过期（#67）
                UIPasteboard.general.setItems(
                    [[UTType.plainText.identifier: udid]],
                    options: [.localOnly: true,
                              .expirationDate: Date()
                                  .addingTimeInterval(120)])
                copiedUDID = true
                Task {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    copiedUDID = false
                }
            }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "iphone")
                    .font(.system(size: 26))
                    .foregroundStyle(SKPalette.rowIcon)
                    .frame(width: 44, height: 44)
                    .background(SKPalette.surfaceSecondary,
                                in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    Text(UIDevice.current.name)
                        .font(SKText.rowTitleStrong)
                        .foregroundStyle(SKPalette.ink)
                        .lineLimit(1).truncationMode(.tail)
                    Text("iOS \(UIDevice.current.systemVersion)"
                         + (device.map { " · UDID 后四位 \(String($0.udid.suffix(4)))" } ?? ""))
                        .font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkSecondary)
                }
                Spacer()
                if device != nil {
                    Text(copiedUDID ? "已复制" : "复制 UDID")
                        .font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkTertiary)
                }
            }
            .padding(16)
            .background(SKPalette.surface,
                        in: RoundedRectangle(cornerRadius: SKMetrics.heroRadius))
            .contentShape(Rectangle())
        }
        .buttonStyle(SKPressStyle())
    }

    private var tutorialCard: some View {
        NavigationLink { TutorialView() } label: {
            HStack(spacing: 14) {
                Image(systemName: "book")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(SKPalette.onPrimary)
                    .frame(width: 44, height: 44)
                    .background(SKPalette.primaryFill,
                                in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    Text("使用教程（首次必看）")
                        .font(SKText.rowTitleStrong)
                        .foregroundStyle(SKPalette.ink)
                    Text("分系统七步开通，照着做一次")
                        .font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkSecondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SKPalette.inkTertiary)
            }
            .padding(16)
            .background(SKPalette.surface,
                        in: RoundedRectangle(cornerRadius: SKMetrics.heroRadius))
            .contentShape(Rectangle())
        }
        .buttonStyle(SKPressStyle())
    }

    private var appVersionText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "未知"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    private func iconStyleName(_ icon: String?) -> String {
        switch icon {
        case "AppIconInk": return "墨线小鸡"
        case "AppIconDark": return "酷小鸡"
        case "AppIconBlue": return "签名小鸡"
        case "AppIconGreen": return "破壳小鸡"
        case "AppIconChickDark": return "续签环 · 深色"
        default: return "续签环小鸡"
        }
    }

    private func iconPreviewName(_ icon: String?) -> String {
        switch icon {
        case "AppIconInk": return "IconPreview2"
        case "AppIconDark": return "IconPreview3"
        case "AppIconBlue": return "IconPreview4"
        case "AppIconGreen": return "IconPreview5"
        case "AppIconChickDark": return "IconPreview6"
        default: return "IconPreview1"
        }
    }

    private func refreshNotificationStatus() {
        NotificationProbe.authorizationStatus { notificationStatus = $0 }
    }

    private func refreshBackgroundStatus() {
        BackgroundProbe.pendingStatus { backgroundStatus = $0 }
    }
}

// MARK: - 设置子页（0.6.3）

/// 自动续签设置：提前天数 + 到期本地通知提醒，真实重排提醒。
/// 后台自动签装做不到，文案只写提醒、不承诺自动签。
struct ReminderSettingsView: View {
    @AppStorage(SKPrefs.remindEnabledKey) private var remindEnabled = true
    @AppStorage(SKPrefs.remindDaysKey) private var remindDays = 3
    @State private var notificationStatus = "查询中…"
    @ObservedObject private var store = SignedAppsStore.shared

    var body: some View {
        List {
            Section {
                Toggle("到期提醒", isOn: $remindEnabled)
                    .tint(SKPalette.healthy)
                    .onChange(of: remindEnabled) { _, on in
                        if on {
                            NotificationProbe.requestAuthorization { _, _ in
                                NotificationProbe.authorizationStatus {
                                    notificationStatus = $0
                                }
                            }
                        }
                        ExpiryReminders.rescheduleAll(records: store.records)
                    }
                Picker("提前提醒", selection: $remindDays) {
                    Text("提前 1 天").tag(1)
                    Text("提前 2 天").tag(2)
                    Text("提前 3 天").tag(3)
                }
                .disabled(!remindEnabled)
                .onChange(of: remindDays) { _, _ in
                    ExpiryReminders.rescheduleAll(records: store.records)
                }
                HStack {
                    Text("通知权限")
                    Spacer()
                    Text(notificationStatus).foregroundStyle(.secondary)
                }
                if notificationStatus == "已拒绝" {
                    Button("去系统设置开启通知") {
                        if let url = URL(
                            string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                } else if notificationStatus != "已授权" {
                    Button("请求通知权限") {
                        NotificationProbe.requestAuthorization { _, _ in
                            NotificationProbe.authorizationStatus {
                                notificationStatus = $0
                            }
                        }
                    }
                }
            } header: {
                Text("到期本地通知提醒")
            } footer: {
                Text("到提前天数时发一条本地通知，之后到期前 24 / 12 / 3 小时再提醒。改设置立即按新梯度重排全部已签 App 的提醒。")
            }
            Section {
                Text("这里只做提醒，不承诺后台自动签装：iOS 不保证给自签 App 后台机会，签装还要开回环通道。收到提醒后打开续签管家，首页一键续签即可。想半自动，可用快捷指令自动化定时打开本 App（见使用教程）。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .skListStyle()
        .navigationTitle("自动续签")
        .onAppear {
            NotificationProbe.authorizationStatus { notificationStatus = $0 }
        }
    }
}

/// App ID 明细（0.6.9）：能从苹果接口拉到已注册 App ID 列表
/// （名称/Bundle ID/到期）就如实列；「7 天已用额度」计数苹果
/// 不下发，列表条数不等于额度，界面分开写、不编造数字。
struct AppIDQuotaView: View {
    var initialAccountID: String? = nil
    @ObservedObject private var store = SignedAppsStore.shared
    @ObservedObject private var accounts = AccountManager.shared
    @State private var selectedAccountID: String?
    @State private var appIDs: [AppID] = []
    @State private var loading = false
    @State private var errorText: String?
    @State private var loadedAt: Date?
    @State private var loadGeneration = 0

    private var selectedRecord: AccountStore.Record? {
        selectedAccountID.flatMap { AccountStore.record(id: $0) }
            ?? AccountStore.primary
    }

    var body: some View {
        List {
            Section {
                if accounts.savedRecords.isEmpty {
                    Text("账号池为空，先去签名身份页添加 Apple ID，再回来拉 App ID 明细。")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("看哪个 ID 的 App ID", selection: Binding(
                        get: { selectedRecord?.id ?? "" },
                        set: { id in
                            loadGeneration += 1
                            selectedAccountID = id
                            appIDs = []; loadedAt = nil; errorText = nil
                        })) {
                        ForEach(accounts.savedRecords) { record in
                            Text("\(AccountStore.maskedEmail(record.email))\(record.isPrimary ? "（主 ID）" : "")")
                                .tag(record.id)
                        }
                    }
                    .disabled(loading)
                    Button {
                        Task { await load() }
                    } label: {
                        if loading {
                            HStack { ProgressView(); Text("正在向苹果拉取…") }
                        } else {
                            Label(appIDs.isEmpty ? "拉取 App ID 明细"
                                                 : "重新拉取",
                                  systemImage: "list.bullet.rectangle")
                        }
                    }
                    .disabled(loading || selectedRecord == nil)
                    if let loadedAt {
                        Text("已拉取 \(appIDs.count) 个已注册 App ID（\(loadedAt.formatted(date: .abbreviated, time: .shortened))）。这是注册列表条数，不是 7 天额度已用数。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let errorText {
                        Text(errorText).font(.footnote).foregroundStyle(SKPalette.critical)
                    }
                }
            } header: {
                Text("已注册 App ID 明细")
            } footer: {
                Text("拉取需要联网并用该 ID 的登录态（失效会自动刷新，刷不了会提示重新登录）。证书模式没有 Apple ID 登录态，拉不了明细。")
            }

            if !appIDs.isEmpty {
                Section("App ID 列表（按到期排序）") {
                    ForEach(appIDs) { appID in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(appID.name.isEmpty ? appID.bundleIdentifier
                                                         : appID.name)
                                    .font(.subheadline.bold()).lineLimit(1)
                                Spacer()
                                if let expiry = appID.expirationDate {
                                    Text(expiry < Date() ? "已过期" : "到期 \(expiry.formatted(date: .abbreviated, time: .omitted))")
                                        .font(.caption)
                                        .foregroundStyle(expiry < Date()
                                                         ? SKPalette.critical : .secondary)
                                } else {
                                    Text("到期未下发").font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(appID.bundleIdentifier)
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                                .textSelection(.enabled)
                            if !appID.features.isEmpty {
                                Text("已开能力：\(appID.features.keys.map(\.rawValue).sorted().joined(separator: "、"))")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            if store.records.contains(where: {
                                $0.bundleID == appID.bundleIdentifier
                                    || $0.originalBundleID == appID.bundleIdentifier
                            }) {
                                Text("本机已签列表里有这个 App")
                                    .font(.caption).foregroundStyle(SKPalette.healthy)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section("额度规则（苹果不下发已用数）") {
                HStack {
                    Text("本周已用")
                    Spacer()
                    Text("--/10").monospacedDigit().foregroundStyle(.secondary)
                }
                ProgressView(value: 0, total: 10).tint(SKPalette.accent)
                Text("苹果不向 App 下发「7 天已用额度」计数，所以这里不编造数字；上面的注册列表能帮你数清注册过哪些 ID、各自何时到期。额度不够时苹果会在签装那一步明确报错，错误卡会说明。")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("免费 ID：7 天内最多注册 10 个 App ID，主 App 和每个扩展各吃 1 个。删掉桌面 App 不释放额度，要等注册时间滚动过期；续签已有 App 复用已注册 ID，不吃新额度。")
                    .font(.subheadline)
                Text("付费账号没有这个 10 个上限。导入页体检会预估每个 IPA 吃几个 App ID，改包定制里关扩展能省额度。")
                    .font(.subheadline)
            }
            Section("本机记录（不是额度）") {
                HStack {
                    Text("已签 App 记录")
                    Spacer()
                    Text("\(store.records.count) 个").foregroundStyle(.secondary)
                }
                Text("这是本机已签列表的个数（含续签管家自己），和苹果侧 App ID 注册额度不是一回事，别拿它当额度。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .skListStyle()
        .navigationTitle("App ID 明细与额度")
        .onAppear {
            accounts.refreshSaved()
            if selectedAccountID == nil {
                selectedAccountID = initialAccountID
                    ?? AccountStore.primary?.id
            }
        }
    }

    private func load() async {
        guard let record = selectedRecord, !loading else { return }
        loadGeneration += 1
        let generation = loadGeneration
        loading = true; errorText = nil
        do {
            let fetched = try await accounts.fetchAppIDs(record: record)
            // 账号代次核对（#33）：拉取中切账号，旧结果不写新界面
            guard generation == loadGeneration,
                  selectedRecord?.id == record.id else {
                loading = false
                return
            }
            appIDs = fetched
            loadedAt = Date()
        } catch {
            if generation == loadGeneration {
                errorText = "拉取失败：\(AccountManager.chineseError(error))"
            }
        }
        loading = false
    }
}

/// 签名与导入偏好（0.6.5 做全）：快捷安装与自动化 / 文件自动化 /
/// 默认改包配置 / 打包与输出命名，每项真实影响导入/签名/导出流程；
/// 导入页单次调整可覆盖默认改包配置。版式与设置页一致：
/// 分组标题卡外、白卡、开关绿色、副标题说明。
struct SignImportPrefsView: View {
    @ObservedObject private var accounts = AccountManager.shared
    @ObservedObject private var localDAV = LocalDAVServer.shared
    @ObservedObject private var remoteDAV = RemoteDAVStore.shared
    @ObservedObject private var backupStore = BackupStore.shared
    @AppStorage(SKPrefs.defaultAccountKey) private var defaultAccountID = ""
    @AppStorage(SKPrefs.autoSignKey) private var autoSign = false
    @AppStorage("sk.signMode") private var signModeRaw = SignMode.appleID.rawValue
    @ObservedObject private var certs = CertStore.shared
    @AppStorage("sk.pref.externalQuick") private var externalQuick = true
    @AppStorage("sk.pref.autoInstall") private var autoInstall = true
    @AppStorage("sk.pref.cleanupAfterInstall") private var cleanupAfterInstall = false
    @AppStorage("sk.pref.skipPrecheck") private var skipPrecheck = false
    @AppStorage("sk.pref.dlAutoImport") private var dlAutoImport = true
    @AppStorage("sk.pref.delDlAfterImport") private var delDlAfterImport = false
    @AppStorage("sk.pref.cleanTempAfterImport") private var cleanTempAfterImport = false
    @AppStorage("sk.pref.folderMode") private var folderMode = false
    @AppStorage("sk.pref.antiAssoc") private var antiAssoc = false
    @AppStorage("sk.pref.fileSharing") private var fileSharing = false
    @AppStorage("sk.pref.removeDeviceLimit") private var removeDeviceLimit = false
    @AppStorage("sk.pref.removeWatch") private var removeWatch = false
    @AppStorage("sk.pref.removeURLSchemes") private var removeURLSchemes = false
    @AppStorage("sk.pref.fixWhiteIcon") private var fixWhiteIcon = false
    @AppStorage("sk.pref.fixDarkIcon") private var fixDarkIcon = false
    @AppStorage("sk.pref.gameMode") private var gameMode = false
    @AppStorage("sk.pref.extensionDefault") private var extensionDefault = "keep"
    @AppStorage("sk.pref.exportFormat") private var exportFormat = "ipa"
    @AppStorage("sk.pref.compression") private var compression = "standard"
    @AppStorage("sk.pref.stripProvision") private var stripProvision = false
    @AppStorage("sk.pref.pluginAutoMatch") private var pluginAutoMatch = true
    @AppStorage("sk.pref.newPluginOnTop") private var newPluginOnTop = false
    @AppStorage("sk.pref.nameTemplate") private var nameTemplate = "[displayName]-[version]"
    @AppStorage("sk.pref.nameSuffix") private var nameSuffix = ""
    @AppStorage("sk.pref.timestampFormat") private var timestampFormat = "yyyyMMddHHmmss"

    var body: some View {
        ScrollView {
            VStack(spacing: SKMetrics.sectionSpacing) {
                SurfaceSection(title: "签名身份（双模式）") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("签名方式", selection: $signModeRaw) {
                            ForEach(SignMode.allCases, id: \.self) { mode in
                                Text(mode.title).tag(mode.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                        Text((SignMode(rawValue: signModeRaw) ?? .appleID).detail)
                            .font(SKText.footnote)
                            .foregroundStyle(SKPalette.inkTertiary)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    if (SignMode(rawValue: signModeRaw) ?? .appleID) == .certificate {
                        if certs.entries.isEmpty {
                            NavigationLink { SigningIdentityView() } label: {
                                SKListRow(icon: "checkmark.seal",
                                          title: "默认签名证书",
                                          subtitle: "证书库为空，点这里导入 p12 + 描述文件",
                                          value: "未导入", showChevron: true,
                                          showHairline: false)
                            }.buttonStyle(.plain)
                        } else {
                            HStack(spacing: 12) {
                                Image(systemName: "checkmark.seal")
                                    .font(.system(size: 17))
                                    .foregroundStyle(SKPalette.rowIcon)
                                    .frame(width: SKMetrics.iconFrame)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text("默认签名证书").font(SKText.rowTitle)
                                        .foregroundStyle(SKPalette.ink)
                                    Text("导入/软件源/工作台签装默认用这套证书，仍可临时改选")
                                        .font(SKText.footnote)
                                        .foregroundStyle(SKPalette.inkTertiary)
                                }
                                Spacer()
                                Picker("默认签名证书", selection: Binding(
                                    get: { certs.current?.id ?? "" },
                                    set: { id in
                                        if let entry = certs.entry(id: id) {
                                            certs.setCurrent(entry)
                                        }
                                    })) {
                                    ForEach(certs.entries) { entry in
                                        Text(entry.name).tag(entry.id)
                                    }
                                }
                                .pickerStyle(.menu).labelsHidden()
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: SKMetrics.rowMinHeight)
                        }
                    } else {
                        accountRow
                    }
                }
                SurfaceSection(title: "快捷安装与自动化") {
                    toggleRow("导入后自动签装",
                              "导入/直链下载解析成功后立即按当前签名身份（默认 ID 或默认证书）签装，不用再点按钮；改包定制来不及改，介意就关",
                              $autoSign)
                    toggleRow("外部打开精简直装",
                              "从其它 App 打开 IPA 到续签管家时，直接用默认配置签装；关则只导入工作台等你确认",
                              $externalQuick)
                    toggleRow("签名后自动安装",
                              "开：导入页主按钮是「签名并安装」；关：主按钮变「只签名导出」，安装变次要按钮",
                              $autoInstall)
                    toggleRow("安装后自动清理产物缓存",
                              "装好后清理导入临时拷贝与下载暂存，不动存档原包和已签记录",
                              $cleanupAfterInstall)
                    toggleRow("跳过签名预检",
                              "跳过联网预检和导入体检警告直接签；材料缺失等硬错误仍会报",
                              $skipPrecheck, last: true)
                }
                SurfaceSection(title: "文件自动化") {
                    toggleRow("下载完成自动导入工作区",
                              "下好的 IPA 落文件工作台目录；关则留下载目录（工作台仍按来源列出）",
                              $dlAutoImport)
                    toggleRow("导入后删下载原文件",
                              "从工作台打开 IPA 进签装后，删掉原文件（存档原包不删）",
                              $delDlAfterImport)
                    toggleRow("导入后清理临时文件",
                              "导入解析后清理旧的导入临时拷贝与下载暂存",
                              $cleanTempAfterImport)
                    toggleRow("点击应用目录进文件夹",
                              "文件工作台先按来源显示文件夹，点进去看文件；关则平铺全部文件",
                              $folderMode, last: true)
                }
                SurfaceSection(title: "默认改包配置") {
                    toggleRow("防关联标识保护",
                              "签新包时 Bundle ID 加随机后缀，与原版 App 隔离成独立数据容器；续签已有记录不换 ID",
                              $antiAssoc)
                    toggleRow("开启文件文档共享",
                              "改包写 UIFileSharingEnabled，文件 App 里能看到 App 文档",
                              $fileSharing)
                    toggleRow("移除机型限制",
                              "删包内 UISupportedDevices，解除指定机型才能装的限制",
                              $removeDeviceLimit)
                    toggleRow("移除 Watch 伴侣包",
                              "删包内 Watch 目录，省体积和配额；手表端功能会没",
                              $removeWatch)
                    toggleRow("移除应用跳转",
                              "删 URL Scheme 注册与查询白名单，其它 App 跳不进来；可能影响登录回调等功能",
                              $removeURLSchemes)
                    toggleRow("修复白色图标",
                              "包内 loose 图标透明底填白重写，治桌面白块；只有 Assets.car 图标的包无效果",
                              $fixWhiteIcon)
                    toggleRow("修复深色图标",
                              "包内 loose 图标透明底填深色重写，治桌面黑块；只有 Assets.car 图标的包无效果",
                              $fixDarkIcon)
                    toggleRow("默认游戏模式",
                              "改包写 GCSupportsGameMode，系统支持时进游戏模式",
                              $gameMode)
                    pickerRow("默认内置扩展处理", selection: $extensionDefault) {
                        Text("保留").tag("keep")
                        Text("移除").tag("remove")
                    } subtitle: {
                        "移除省 App ID 配额，小组件/分享等扩展功能会没；导入页可单次改"
                    }
                }
                SurfaceSection(title: "插件注入") {
                    toggleRow("导入插件自动匹配",
                              "导入 IPA / 源内签装时，按 Bundle ID 匹配已签记录的注入配置（插件列表+需要 JIT 标记）自动带上，导入页可再改",
                              $pluginAutoMatch)
                    toggleRow("新插件默认置顶",
                              "新添加的插件插到加载顺序最前（最先加载）；关则加到最后。导入页可手动上下移调整",
                              $newPluginOnTop, last: true)
                }
                SurfaceSection(title: "打包与输出命名") {
                    pickerRow("默认导出格式", selection: $exportFormat) {
                        Text("IPA").tag("ipa")
                        Text("TIPA").tag("tipa")
                    } subtitle: { "只签名导出时的文件扩展名，包内容一样" }
                    pickerRow("压缩级别", selection: $compression) {
                        Text("快速").tag("fast")
                        Text("标准").tag("standard")
                        Text("最高").tag("max")
                    } subtitle: { "导出打包的 DEFLATE 级别：快速出包快、最高体积小" }
                    toggleRow("不写入描述文件",
                              "仅导出时移除包内描述文件，适合存档/再加工；这样的包不能直接安装",
                              $stripProvision)
                    textRow("输出文件名模板", text: $nameTemplate,
                            subtitle: "可用 [displayName] [name] [version] [build] [bundleId] [timestamp]")
                    textRow("附加自定义后缀", text: $nameSuffix,
                            subtitle: "拼在模板渲染结果后面、扩展名前面")
                    pickerRow("日期格式", selection: $timestampFormat) {
                        Text("20261220033000").tag("yyyyMMddHHmmss")
                        Text("2026-12-20").tag("yyyy-MM-dd")
                        Text("20261220").tag("yyyyMMdd")
                    } subtitle: { "[timestamp] 令牌的日期格式" }
                    HStack(spacing: 12) {
                        Image(systemName: "eye").font(.system(size: 17))
                            .foregroundStyle(SKPalette.rowIcon)
                            .frame(width: SKMetrics.iconFrame)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("导出文件名预览").font(SKText.rowTitle)
                                .foregroundStyle(SKPalette.ink)
                            Text(previewName).font(SKText.footnote)
                                .foregroundStyle(SKPalette.inkSecondary)
                                .lineLimit(2)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: SKMetrics.rowMinHeight)
                }
                Text("默认改包配置在导入页签装前可单次覆盖；软件源签装直接用这里的默认。")
                    .font(SKText.footnote).foregroundStyle(SKPalette.inkTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal, SKMetrics.pagePadding)
            .padding(.vertical, 12)
        }
        .skPage()
        .navigationTitle("签名与导入偏好")
        .onAppear { accounts.refreshSaved() }
    }

    private var previewName: String {
        SignPrefs.exportFileName(displayName: "示例应用", name: "示例应用",
                                 version: "1.2.3", build: "45",
                                 bundleID: "com.example.app")
    }

    @ViewBuilder
    private var accountRow: some View {
        if accounts.savedRecords.isEmpty {
            SKListRow(icon: "person.crop.circle", title: "默认签名账号",
                      subtitle: "账号池为空，先去签名身份页添加 Apple ID",
                      value: "未添加")
        } else {
            HStack(spacing: 12) {
                Image(systemName: "person.crop.circle").font(.system(size: 17))
                    .foregroundStyle(SKPalette.rowIcon)
                    .frame(width: SKMetrics.iconFrame)
                VStack(alignment: .leading, spacing: 1) {
                    Text("默认签名账号").font(SKText.rowTitle)
                        .foregroundStyle(SKPalette.ink)
                    Text("导入页与软件源签装默认用这个账号，仍可临时改选")
                        .font(SKText.footnote).foregroundStyle(SKPalette.inkTertiary)
                }
                Spacer()
                Picker("默认签名账号", selection: $defaultAccountID) {
                    Text("跟随主 ID").tag("")
                    ForEach(accounts.savedRecords) { record in
                        Text("\(AccountStore.maskedEmail(record.email))"
                             + (record.isPrimary ? "（主 ID）" : ""))
                            .tag(record.id)
                    }
                }
                .pickerStyle(.menu).labelsHidden()
            }
            .padding(.horizontal, 16)
            .frame(minHeight: SKMetrics.rowMinHeight)
            .overlay(alignment: .bottom) {
                Rectangle().fill(SKPalette.hairline).frame(height: 0.5)
                    .padding(.leading, 52)
            }
        }
    }

    private func toggleRow(_ title: String, _ subtitle: String,
                           _ value: Binding<Bool>, last: Bool = false) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(SKText.rowTitle).foregroundStyle(SKPalette.ink)
                Text(subtitle).font(SKText.footnote)
                    .foregroundStyle(SKPalette.inkTertiary)
            }
            Spacer()
            Toggle("", isOn: value).labelsHidden().tint(SKPalette.healthy)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: SKMetrics.rowMinHeight)
        .overlay(alignment: .bottom) {
            if !last {
                Rectangle().fill(SKPalette.hairline).frame(height: 0.5)
                    .padding(.leading, 16)
            }
        }
    }

    private func pickerRow(_ title: String, selection: Binding<String>,
                           @ViewBuilder options: () -> some View,
                           subtitle: () -> String) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(SKText.rowTitle).foregroundStyle(SKPalette.ink)
                Text(subtitle()).font(SKText.footnote)
                    .foregroundStyle(SKPalette.inkTertiary)
            }
            Spacer()
            Picker(title, selection: selection) { options() }
                .pickerStyle(.menu).labelsHidden()
        }
        .padding(.horizontal, 16)
        .frame(minHeight: SKMetrics.rowMinHeight)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SKPalette.hairline).frame(height: 0.5)
                .padding(.leading, 16)
        }
    }

    private func textRow(_ title: String, text: Binding<String>,
                         subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(SKText.rowTitle).foregroundStyle(SKPalette.ink)
            TextField(title, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(SKPalette.canvas,
                            in: RoundedRectangle(cornerRadius: 9))
            Text(subtitle).font(SKText.footnote)
                .foregroundStyle(SKPalette.inkTertiary)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            Rectangle().fill(SKPalette.hairline).frame(height: 0.5)
                .padding(.leading, 16)
        }
    }
}

/// 强调色选择：单色墨白（默认）/ 系统蓝 / 鸢尾 / 珊瑚，选完立即全局生效。
struct AccentPickerView: View {
    @AppStorage(SKPrefs.accentKey) private var accentRaw = AccentChoice.ink.rawValue
    var body: some View {
        List {
            Section {
                ForEach(AccentChoice.allCases, id: \.rawValue) { choice in
                    Button {
                        accentRaw = choice.rawValue
                    } label: {
                        HStack(spacing: 14) {
                            Circle()
                                .fill(swatch(choice))
                                .frame(width: 28, height: 28)
                                .overlay(Circle().strokeBorder(
                                    Color.primary.opacity(0.12), lineWidth: 1))
                            Text(choice.label).foregroundStyle(.primary)
                            if choice == .ink {
                                Text("默认").font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if accentRaw == choice.rawValue {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(SKPalette.healthy)
                            }
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("主按钮、底部选中胶囊、首页刻度、进度条等跟随强调色；开关保持绿色。单色墨白是原来的样子。")
            }
        }
        .skListStyle()
        .navigationTitle("强调色")
    }
    private func swatch(_ choice: AccentChoice) -> Color {
        switch choice {
        case .ink: return SKPalette.ink
        case .blue: return Color(red: 0x0A / 255, green: 0x84 / 255, blue: 1)
        case .iris: return Color(red: 0x5E / 255, green: 0x5C / 255, blue: 0xE6 / 255)
        case .coral: return Color(red: 0xD6 / 255, green: 0x3F / 255, blue: 0x2A / 255)
        }
    }
}

/// 存储管理：统计文档/存档 IPA/已备包/缓存占用；
/// 清缓存只清可再生缓存与导入临时文件，已备包单独按钮确认才清。
struct StorageManageView: View {
    @State private var documentsSize: Int64?
    @State private var archiveSize: Int64?
    @State private var preparedSize: Int64?
    @State private var cacheSize: Int64?
    @State private var message: String?
    @State private var confirmClearPrepared = false
    @ObservedObject private var installer = SignInstallManager.shared

    var body: some View {
        List {
            Section("占用") {
                sizeRow("App 文档（全部）", documentsSize)
                sizeRow("存档 IPA（续签要用）", archiveSize)
                sizeRow("已备包（等发送安装）", preparedSize)
                sizeRow("缓存与导入临时文件", cacheSize)
                if documentsSize == nil {
                    HStack { ProgressView(); Text("统计中…").foregroundStyle(.secondary) }
                }
            }
            Section {
                Button("清理缓存") { clearCache() }
                Text("只清可再生缓存和导入临时文件，不动账号、配对、已签记录、存档 IPA 和已备包。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Button("清理已备包（\(installer.preparedPackages.count) 个）",
                       role: .destructive) {
                    confirmClearPrepared = true
                }
                .disabled(installer.preparedPackages.isEmpty || installer.isBusy)
                Text("已备包是联网准备好的已签包，删了要重新联网准备。存档 IPA 是续签原包，这里不提供删除（删了对应 App 没法一键续签）。在「应用」页移除记录时：没有其它记录共用这份存档才会一并删原包，共用时原包保留；工作台里的存档原包也可在工作台单独删除。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
        }
        .skListStyle()
        .navigationTitle("存储管理")
        .onAppear { refresh() }
        .confirmationDialog("清理全部已备包？", isPresented: $confirmClearPrepared,
                            titleVisibility: .visible) {
            Button("清理", role: .destructive) {
                for meta in installer.preparedPackages {
                    installer.discardPrepared(meta)
                }
                message = "已备包已清理，需要时重新联网准备。"
                refresh()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删了之后这些 App 要重新联网准备才能发送安装。已签记录和存档 IPA 不受影响。")
        }
    }

    private func sizeRow(_ title: String, _ size: Int64?) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(size.map {
                ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
            } ?? "—").foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private func refresh() {
        installer.refreshPrepared()
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            let doc = Self.directorySize(docs)
            let archive = Self.directorySize(docs.appendingPathComponent("IPAs"))
            let prepared = Self.directorySize(
                docs.appendingPathComponent("PreparedPackages"))
            let cache = Self.directorySize(caches) + Self.importTempSize()
            DispatchQueue.main.async {
                documentsSize = doc; archiveSize = archive
                preparedSize = prepared; cacheSize = cache
            }
        }
    }

    private func clearCache() {
        // 排除活跃导入（#33）：当前已解析待签的临时 IPA 和签装中
        // 的临时文件不删；删除失败汇总，不误报已清理。
        let activeImportPath = ImportSession.shared.pickedURL?
            .standardizedFileURL.path
        let installerBusy = installer.isBusy
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            var failures = 0
            var skippedActive = 0
            let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            for item in (try? fm.contentsOfDirectory(
                at: caches, includingPropertiesForKeys: nil)) ?? [] {
                do { try fm.removeItem(at: item) } catch { failures += 1 }
            }
            if installerBusy {
                skippedActive += 1
            } else {
                for item in (try? fm.contentsOfDirectory(
                    at: fm.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
                where item.lastPathComponent.hasPrefix("sk-import-")
                    || item.lastPathComponent.hasPrefix("sk-dl-") {
                    if item.standardizedFileURL.path == activeImportPath {
                        skippedActive += 1
                        continue
                    }
                    do { try fm.removeItem(at: item) } catch { failures += 1 }
                }
            }
            URLCache.shared.removeAllCachedResponses()
            DispatchQueue.main.async {
                var text = failures == 0
                    ? "缓存已清理。账号、配对、已签记录、存档 IPA、已备包都没动。"
                    : "缓存清理部分完成：\(failures) 项删不掉（可能正被占用），其余已清。账号、配对、已签记录、存档 IPA、已备包都没动。"
                if skippedActive > 0 {
                    text += installerBusy
                        ? "签装进行中，导入临时文件未清，等签装完成再清。"
                        : "当前待签的导入文件已保留，没删。"
                }
                message = text
                refresh()
            }
        }
    }

    private static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }

    private static func importTempSize() -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for item in (try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        where item.lastPathComponent.hasPrefix("sk-import-")
            || item.lastPathComponent.hasPrefix("sk-dl-") {
            total += Int64((try? item.resourceValues(forKeys: [.fileSizeKey]))?
                .fileSize ?? 0)
        }
        return total
    }
}

/// 配对页（独立页）：首页「去配对」/设置/错误卡都直达这里，
/// 不再只切 Tab（旧 bug：设置页导航栈停在回环页时切过去看到的是回环页）。
struct PairingView: View {
    @State private var showPairingImporter = false
    @State private var pairingMessage: String?
    @State private var confirmDeletePairing = false
    @ObservedObject private var pairing = PairingManager.shared

    var body: some View {
        List {
            Section("配对通道") {
                HStack {
                    Text("配对文件")
                    Spacer()
                    Text(pairing.isPaired
                         ? "已就绪（\(PairingStore.sourceText() ?? "已保存")）"
                         : "缺失")
                        .foregroundStyle(pairing.isPaired ? SKPalette.healthy : SKPalette.critical)
                }
                pairingPhaseRow
                if let pin = pairing.pin {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("配对码（在设置里输入）")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(pin)
                            .font(.system(size: 44, weight: .bold, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                if let summary = pairing.deviceSummary {
                    Text(summary).font(.footnote).foregroundStyle(.secondary)
                }
                if pairing.isPairingInProgress {
                    if pairing.phase != .verifying {
                        Button(role: .destructive) {
                            pairing.stopPairing()
                        } label: {
                            Label("停止配对", systemImage: "stop.circle")
                        }
                    }
                } else {
                    Button {
                        pairingMessage = nil
                        pairing.startPairing()
                    } label: {
                        Label(pairing.isPaired ? "重新自配对（已有配对文件，一般不用）" : "开始自配对",
                              systemImage: "link.circle")
                    }
                    Button("验证通道（需回环通道任一已通）") {
                        Task {
                            await pairing.verifyStoredPairing()
                            pairingMessage = pairing.phase == .paired
                                ? "通道验证通过。" : nil
                        }
                    }
                    .disabled(!pairing.isPaired)
                    Button("手动导入配对文件（兜底）") { showPairingImporter = true }
                    if pairing.isPaired {
                        Button(role: .destructive) {
                            confirmDeletePairing = true
                        } label: {
                            Label("删除配对文件", systemImage: "trash")
                        }
                    }
                }
                if let pairingMessage {
                    Text(pairingMessage).font(.footnote).foregroundStyle(.secondary)
                }
                Text("已有配对文件（自配对/手动导入）就不用再配对。首次自配对（iOS 27）：点「开始自配对」（通知与本地网络权限点允许，此时还没有码）→ 不要杀掉本 App，切到 设置 → 隐私与安全性 → 开发者模式，拉到最底点「与续签管家配对」，输开机密码 → 稍等几秒，6 位配对码经通知弹出（本页也大字显示），把码输进设置 → 设置显示已配对后切回本 App。iOS 17.4–26 没有自配对，首次用电脑生成配对文件手动导入一次。配对文件是设备凭据，别把已签的主 App 包分享给别人。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .skListStyle()
        .navigationTitle("配对信任")
        .fileImporter(isPresented: $showPairingImporter,
                      allowedContentTypes: [.data, .plainText, .xml]) { outcome in
            switch outcome {
            case .success(let url):
                // 后台读取+大小上限（#65），误选大文件不冻 UI
                pairingMessage = "正在读取配对文件…"
                DispatchQueue.global(qos: .userInitiated).async {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let size = (try? url.resourceValues(
                        forKeys: [.fileSizeKey]))?.fileSize ?? 0
                    let result: Result<String, Error> = size > 5 * 1_048_576
                        ? .failure(InstallFlowError.message(
                            "这个文件太大了（上限 5MB），确认选的是 .mobiledevicepairing 配对文件本体。"))
                        : Result { try String(contentsOf: url, encoding: .utf8) }
                    DispatchQueue.main.async {
                        switch result {
                        case .success(let content):
                            do {
                                try pairing.importPairing(content: content)
                                pairingMessage = "配对文件已导入，点上面验证通道确认。"
                            } catch {
                                pairingMessage = error.localizedDescription
                            }
                        case .failure(let error):
                            pairingMessage = error.localizedDescription
                        }
                    }
                }
            case .failure(let error):
                pairingMessage = "选择文件失败：\(error.localizedDescription)"
            }
        }
        .confirmationDialog("删除配对文件？", isPresented: $confirmDeletePairing,
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                pairing.deletePairing()
                pairingMessage = "配对文件已删除。签装/续签前需重新自配对或手动导入。"
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删了之后签装/续签用不了，直到重新配对。只是想验证自配对的话不用先删——直接点「重新自配对」，失败旧文件还在。")
        }
    }

    @ViewBuilder
    private var pairingPhaseRow: some View {
        switch pairing.phase {
        case .idle:
            Label("未配对", systemImage: "link.circle").font(.subheadline)
        case .advertising:
            Label("等待配对：去设置 → 开发者模式 → 与续签管家配对，输开机密码后码会经通知发来",
                  systemImage: "antenna.radiowaves.left.and.right").font(.subheadline)
        case .waitingPin:
            Label("已连接，把下面的 6 位码输到设置里",
                  systemImage: "number.circle").font(.subheadline)
        case .verifying:
            VStack(alignment: .leading, spacing: 4) {
                HStack { ProgressView(); Text("正在验证通道…").foregroundStyle(.secondary) }
                if let progress = pairing.verifyProgressText {
                    Text(progress).font(.footnote).foregroundStyle(.secondary)
                }
            }
        case .paired:
            Label(pairing.isPaired ? "已配对" : "未配对",
                  systemImage: pairing.isPaired ? "checkmark.circle.fill" : "link.circle")
                .font(.subheadline)
                .foregroundStyle(pairing.isPaired ? SKPalette.healthy : .primary)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 4) {
                Label("没成功", systemImage: "xmark.circle")
                    .font(.subheadline).foregroundStyle(SKPalette.critical)
                Text(message).font(.footnote).foregroundStyle(SKPalette.critical)
            }
        }
    }

}


/// 图标选择页：带预览图，点选即换。
struct IconPickerView: View {
    @State private var currentIcon = UIApplication.shared.alternateIconName
    @State private var iconError: String?
    private let styles: [(String, String?)] = [
        ("续签环小鸡", nil), ("墨线小鸡", "AppIconInk"),
        ("酷小鸡", "AppIconDark"), ("签名小鸡", "AppIconBlue"),
        ("破壳小鸡", "AppIconGreen"), ("续签环 · 深色", "AppIconChickDark"),
    ]

    var body: some View {
        List {
            ForEach(Array(styles.enumerated()), id: \.offset) { index, style in
                Button {
                    UIApplication.shared.setAlternateIconName(style.1) { error in
                        DispatchQueue.main.async {
                            if let error {
                                iconError = "换图标失败：\(error.localizedDescription)"
                            } else {
                                currentIcon = style.1; iconError = nil
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 14) {
                        Image("IconPreview\(index + 1)")
                            .resizable().frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 13))
                        Text(style.0).foregroundStyle(.primary)
                        Spacer()
                        if currentIcon == style.1 {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(SKPalette.healthy)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            if let iconError {
                Text(iconError).font(.caption).foregroundStyle(SKPalette.critical)
            }
        }
        .skListStyle()
        .navigationTitle("桌面图标")
    }
}

/// 通知与后台（收进子页，设置首页保持简洁）。
struct NotificationBackgroundView: View {
    @State private var notificationStatus = "查询中…"
    @State private var backgroundStatus = "尚未查询"
    @State private var lastScheduleResult: String?
    @State private var testNoticeText: String?

    var body: some View {
        List {
            Section("本地通知") {
                HStack {
                    Text("权限状态")
                    Spacer()
                    Text(notificationStatus).foregroundStyle(.secondary)
                }
                if notificationStatus == "已拒绝" {
                    Button("去系统设置开启通知") {
                        if let url = URL(
                            string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                } else {
                    Button("请求通知权限") {
                        NotificationProbe.requestAuthorization { _, text in
                            notificationStatus = text
                            NotificationProbe.authorizationStatus { notificationStatus = $0 }
                        }
                    }
                }
                Button("发一条测试通知（5 秒后）") {
                    NotificationProbe.schedule(
                        id: "probe.test.\(Int(Date().timeIntervalSince1970))",
                        title: "续签管家测试通知",
                        body: "本地通知链路正常。",
                        after: 5)
                    testNoticeText = notificationStatus == "已授权"
                        ? "已安排：5 秒后弹一条测试通知（切到桌面看得更清楚）。"
                        : "已安排，但通知权限现在是「\(notificationStatus)」，可能不会弹出。先点上面请求权限。"
                }
                if let testNoticeText {
                    Text(testNoticeText).font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Section("后台任务") {
                Button("立即调度后台任务") {
                    BackgroundProbe.scheduleAll(source: "设置页手动调度") { summary in
                        lastScheduleResult = summary
                        BackgroundProbe.pendingStatus { backgroundStatus = $0 }
                    }
                }
                if let lastScheduleResult {
                    Text(lastScheduleResult).font(.footnote).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("待执行任务").font(.subheadline)
                    Text(backgroundStatus).font(.footnote).foregroundStyle(.secondary)
                }
                Text("系统挑时机触发，不保证准时。自动续签主要靠快捷指令自动化，见设置里「使用教程」。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .skListStyle()
        .navigationTitle("通知与后台")
        .onAppear {
            NotificationProbe.authorizationStatus { notificationStatus = $0 }
            BackgroundProbe.pendingStatus { backgroundStatus = $0 }
        }
    }
}


/// 使用教程：先选系统路线，再按第一步到第七步走。
/// iOS 27 自配对已真机验证；17.4–26 电脑生成配对文件导入
/// （iDevice Pair，SideStore 同款路线），我方尚未真机验证，文案如实标注。
struct TutorialView: View {
    @State private var route = 0 // 0 = iOS 27，1 = iOS 17.4–26

    var body: some View {
        List {
            Section {
                Picker("你的系统", selection: $route) {
                    Text("iOS 27").tag(0)
                    Text("iOS 17.4–26").tag(1)
                }
                .pickerStyle(.segmented)
                Text(route == 0
                     ? "不用电脑，手机上自己配对。照下面七步走。"
                     : "配对那一步要用一次电脑，之后不用。照下面七步走。")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("低于 iOS 17.4 暂不支持（App 最低 iOS 17.0，但配对路线未验证）。")
                    .font(.footnote).foregroundStyle(.secondary)
            } header: {
                Text("先选你的系统")
            }

            Section("照着做（只开通一次）") {
                step(1, "装上续签管家并信任",
                     "用电脑（AltStore / Sideloadly / 爱思助手等）或其它签名工具，把续签管家 IPA 用你自己的 Apple ID 签装到手机。",
                     "桌面出现续签管家；系统「设置 → 通用 → VPN 与设备管理」里信任刚签的证书，能打开 App。",
                     "打不开：先去上面路径点信任。")
                step(2, "开开发者模式",
                     "系统「设置 → 隐私与安全性 → 开发者模式」打开，按提示重启，重启后点「打开」并输开机密码。",
                     "开发者模式开关是开着的。",
                     "找不到这个选项：先连一次电脑或装一个自签 App 后再看。")
                if route == 0 {
                    step(3, "配对（不用电脑）",
                         "续签管家「设置 → 配对信任 → 开始自配对」，通知和本地网络权限点允许。不要杀掉 App，切到系统「设置 → 隐私与安全性 → 开发者模式」，拉到最底点「与续签管家配对」，输开机密码。等几秒，6 位配对码会经通知弹出（配对页也大字显示），把码输进系统设置。",
                         "系统设置显示已配对；切回续签管家，配对页显示「已就绪」。",
                         "没弹码：确认两个权限都允许、App 没被杀掉，等 10 秒再看通知。")
                } else {
                    step(3, "配对（用一次电脑）",
                         "电脑下载 iDevice Pair（GitHub 搜 jkcoxson/idevice_pair，Windows 先装官网 iTunes，Mac 直接下 dmg）。数据线连手机，解锁并点「信任」。打开 iDevice Pair，选中你的手机，点生成配对文件，得到一个 .mobiledevicepairing（或 .plist）文件。把文件传到手机（隔空投送/微信文件/网盘都行），在续签管家「设置 → 配对信任 → 手动导入配对文件」选中它。",
                         "配对页显示「已就绪（手动导入）」。",
                         "电脑认不到手机：换数据线、解锁屏幕、Windows 确认装的是官网 iTunes。导入后验证不过：重新生成一份再导入。此路线我方尚未真机验证，卡住截图日志发回。")
                }
                step(4, "开回环工具（任选一个）",
                     "签装那几十秒靠它把包反射回本机，平时不用开。\n• LocalDevVPN / StosVPN：装好直接开。\n• Quantumult X：配置 [general] 加一行 reflected_routes = 10.7.0.1/32，断开重连。\n网络分档：连 Wi-Fi 正式支持；只开 Wi-Fi 开关/个人热点/飞行模式实验性；Wi-Fi 开关关掉的纯蜂窝不支持。\n• 小火箭：设置 → 其它 → 打开「包含路由 10.7.0.1/32」，断开重连。\n• Clash Mi / Stash / Loon / Surge / Egern / sing-box：把 10.7.0.1/32 纳入隧道回环，断开重连。",
                     "回续签管家「设置 → 回环通道 → 一键自检」，显示 62078 已连上。",
                     "自检超时：工具没开，或改完配置没断开重连；QX 先确认连着 Wi-Fi。没配回环的普通代理不行。")
                step(5, "准备签名身份（ID 或证书二选一）",
                     "底部五页：首页看状态续签、应用管已签 App、导入签新包、软件源、设置。签名材料在「签名身份」页统一管（首页状态卡、导入页顶部、设置里都能进）：用 Apple ID 就添加登录（要验证码就输，密码只存本机钥匙串，可加多个）；用自备证书就切到「自备证书」导入 p12 + 描述文件，不用登录 ID。两种方式平级，顶部切换全局生效。",
                     "签名身份页顶部显示当前方式与材料就绪（ID 已登录或证书未过期）。",
                     "登录失败/503：换一条验证线路，或等一会儿重试，别连点。")
                step(6, "导入 IPA 签装",
                     "「导入」页选 IPA 文件，或粘贴 IPA 直链下载。看一眼体检信息，按需改名/改 Bundle ID。开好回环工具（QX 先连 Wi-Fi），点签装。",
                     "几步全绿，App 装到桌面能打开。",
                     "只支持解密 IPA 和直链；App Store 加密包、网盘分享页不行。")
                step(7, "续签（7 天一次）",
                     "免费 ID 约 7 天到期，付费 ID 约 1 年。到期前打开续签管家，首页点「立即续签全部」，或在「应用」页单个续签（含续签管家自己）。连 Wi-Fi 时一气呵成；没 Wi-Fi 时先联网点续签完成准备（已签包会缓存），再按提示开飞行模式（回环工具保持开着）自动发送，装完关飞行。",
                     "到期时间刷新到约 7 天后。一直续下去等于长期可用。",
                     "纯移动网络（Wi-Fi 开关关）不能直接发送，这是 iOS 系统限制；用上面两阶段，或回家连 Wi-Fi 续。")
            }

            Section("证书模式（自备证书）") {
                faq("证书模式是什么？和个人 Apple 账号有什么区别？",
                    "个人账号模式登录你的 Apple ID，描述文件签装时现申请（免费约 7 天一续）。证书模式用你自己导入的 .p12 证书 + .mobileprovision 描述文件直接签名，不登录 Apple ID、不联网申请，有效期以证书和描述文件到期为准（通常更长）。续签管家不内置任何第三方证书，也不提供购买渠道，只用你自己有权使用的证书。")
                faq("怎么导入证书？",
                    "签名身份页切到「自备证书」→ 管理证书库 → 导入证书：先选 .p12 文件、输 p12 密码（没有留空），再选配对的 .mobileprovision 描述文件，点「校验并导入」。导入会校验密码和证书与描述文件是否配对，并显示到期与覆盖范围（过期/覆盖不了会在导入后明确警告，签装时再判断）；私钥和密码只存本机钥匙串。导入后在签名身份页切到「自备证书」（导入页顶部也能切），导入/软件源/工作台签装和续签就都走证书。")
                faq("通配和精确描述文件有什么区别？",
                    "通配（如 com.example.* 或 *）能签覆盖范围内的任意 App，扩展也能签。精确描述文件只覆盖一个 Bundle ID：签别的 App 时会自动改成描述文件的 ID（独立数据容器），扩展会被移除。导入页签装前会提示匹配情况。")
                faq("提示本机 UDID 不在描述文件里怎么办？",
                    "开发/Ad Hoc 描述文件只允许名单里的设备安装。把本机 UDID（设置页顶部可复制）加到开发者后台的设备名单，重新生成描述文件再导入。企业描述文件不限设备，但装后要在系统「设置 → 通用 → VPN 与设备管理」里信任企业证书。App Store 分发描述文件不含设备，只能导出已签 IPA，不能直接装本机。")
                faq("证书过期/被吊销了怎么办？",
                    "证书库点进证书能看状态检测（证书到期、描述文件到期、Bundle 覆盖、UDID、在线吊销检测；查不成会如实标未知）。换新证书导入后，点「换证批量重签已签应用」逐个重签，失败不中断其余。企业证书滥用会被苹果吊销、签过的 App 全部打不开，只用自己有权使用的证书。")
                faq("证书模式还要配对和回环吗？",
                    "要。证书只解决签名，发送安装仍走配对+回环两阶段（连 Wi-Fi 或开飞行模式）。区别只是签名准备不用联网：飞行模式下也能完成签名准备再发送。")
            }

            Section("软件源（可选）") {
                faq("软件源怎么用？",
                    "续签管家不内置软件源。底部「软件源」页点「添加软件源」，粘贴你自己的源地址（兼容 AltStore / SideStore 通用 JSON 格式），添加后浏览/搜索应用，点进去「下载并签装」：先联网下载+签名准备，再按提示连 Wi-Fi 或开飞行模式发送安装。只添加你信任的源。")
                faq("源里有新版会提醒吗？",
                    "已签应用在源里出了新版，软件源页和首页会出现更新提示，点进去手动更新，不会自动装。设置 → 软件源 可关自动检查。")
                faq("截图、分类、资讯在哪看？",
                    "软件源页有「分类浏览」（源给了分类才显示）和「源内资讯」（源的 news，点进去看全文与相关应用）。点进应用详情有截图画廊，点截图全屏左右滑。")
                faq("源里签装能改包/注入插件吗？",
                    "应用详情页点「签装定制」先定好改名、改 Bundle ID、插件注入、需要 JIT 等，再点下载并签装就会带上，按应用存本机下次自动用。不定制就用设置「签名与导入偏好」的默认。关扩展/换图标要下载后在导入页做。")
            }

            Section("分身、槽位与快照") {
                faq("副本（分身）怎么建？数据隔离吗？",
                    "「应用」页长按已签 App 点「建副本」，或设置 → 文件与传输 → 分身 · 槽位 · 快照。副本改 Bundle ID 后缀独立签装到桌面，系统建独立数据容器、独立钥匙串、独立权限弹窗，真隔离。代价：占 1 个桌面名额（免费 ID 每台最多 3 个，含续签管家与原版），并吃 App ID 额度（主 App+每个扩展，7 天滚动 10 个）。到期单独续签副本保数据。")
                faq("槽位是什么？换绑会丢数据吗？",
                    "槽位是固定 Bundle ID 的桌面位置。把新应用签进槽位覆盖替换，不新增名额、复用已注册 App ID。新应用继承槽位数据容器：同 App 换版本保数据，不同 App 数据不兼容可能闪退/损坏，换绑前会警告，可先给当前占用拍快照。换绑要重新签装发送（两阶段），不是点一下秒换。")
                faq("快照含什么？回滚能救数据吗？",
                    "快照含已签记录、存档原包与改包配置，更新前一键拍，更新出问题回滚到快照版本重签装。不含目标 App 的容器数据：沙盒隔离，续签管家无权限读写其它 App 的数据与钥匙串。目标 App 开了文件共享时，可在文件 App 里自行拷贝它的文档。回滚保留数据容器，但旧版读新版数据可能不兼容，回滚前建议先给当前版本也拍一份。快照可加密导出/导入（复用备份引擎）。")
                faq("为什么没有容器内运行/无限分身？",
                    "容器内运行是把第三方 App 拉进续签管家进程里跑，客体代码能读到本 App 沙盒里的账号材料、证书私钥与配对文件，公开产品不能这么做。副本是系统级真隔离，代价是占名额；名额不够时用槽位换绑轮换应用。")
            }

            Section("文件与传输") {
                faq("文件工作台在哪？",
                    "导入页顶部或设置 → 文件与传输 → 文件工作台。导入、软件源下载、存档原包、已签导出都在这里统一管：可搜索、分享导出、删除；点 IPA 直接进签装流程。点「从文件 App 导入」可多选文件进来。")
                faq("下载能后台继续吗？",
                    "设置 → 文件与传输 → 下载管理中心统一管软件源和直链下载（最多同时下 2 个，其余排队），可暂停/继续/重试/删除。切后台、锁屏下载继续；手动上滑杀掉 App 后任务变暂停，回来点继续断点续传（服务器不支持断点时会从头下）。")
                faq("处理队列是干嘛的？",
                    "设置 → 文件与传输 → 处理队列：签装、续签、下载任务的状态都在这里。下载可暂停/取消/重试；签装等回环发送时可停下稍后继续发送，失败可点重试。")
                faq("无线文件传输怎么用？",
                    "设置 → 文件与传输 → 无线文件传输，打开开关（手机和电脑连同一 Wi-Fi）。电脑浏览器打开页面显示的地址（或扫码），用户名任意、密码填访问码，拖 IPA 进网页就传进文件工作台；也能下载/删除。Mac 访达按 ⌘K 填 WebDAV 地址可像文件夹一样用。用完记得关开关：开着时同局域网拿到访问码的人能访问工作台文件（账号/配对材料不在暴露范围）。")
                faq("远程网盘怎么加？",
                    "设置 → 文件与传输 → 远程网盘 → 添加服务器，填 WebDAV 地址、用户名、密码（网盘常要单独生成应用密码），先测试连接再保存。点进服务器浏览目录，点 IPA 下载进文件工作台签装，也能把工作台文件上传上去。密码只存本机钥匙串。")
                faq("备份与还原怎么做？",
                    "设置 → 文件与传输 → 备份与还原。整包备份含偏好、软件源、已签记录，可选账号材料/配对/存档原包；单应用备份含一条记录和原包。都用你设的密码 AES 加密，创建后分享保存到电脑/网盘。恢复时导入备份文件、输密码、先看清单再确认覆盖。备份密码忘了无法找回，记好。")
            }

            Section("插件注入（自备 dylib / deb）") {
                faq("怎么注入插件？",
                    "导入页选好 IPA 后，在「插件注入」区点添加插件，选你自备的 .dylib 或 .deb（deb 自动解出里面的 dylib），可多选。顺序即加载顺序，上下移调整，移除注入即去掉。签装时插件拷进 App 并注入主程序、整体重签；续签自动复用同一套。软件源应用在详情「签装定制」里同样能加。续签管家不内置任何插件。")
                faq("注入后闪退/没效果怎么办？",
                    "多半是插件不兼容这个 App 或系统版本，或插件依赖越狱环境库（添加时有橙色提醒）。回导入页移除注入重签即恢复原版。主程序头部没空闲空间的 App 注入不了，签装前会明确报错、不烧额度。")
                faq("插件文件存哪？换手机怎么办？",
                    "存本机插件库（设置 → 文件与传输 → 插件库可管理）。被已签记录引用的插件随整包/单应用/快照备份带走，恢复后自动登记；未被任何记录引用的库内插件不进备份。设置「签名与导入偏好 → 插件注入」可开关导入自动匹配（同 Bundle ID 自动带上次注入配置）与新插件默认置顶。")
            }

            Section("JIT（模拟器等需要时）") {
                faq("JIT 是什么？哪些 App 需要？",
                    "JIT 是即时编译，模拟器、部分虚拟机/脚本引擎类 App 靠它全速运行；不先开 JIT 直接打开会很慢或闪退。普通 App 不需要。「应用」页长按已签 App 标记「需要 JIT」，之后启动前会提示。")
                faq("开 JIT 要什么条件？",
                    "四件套：①目标 App 用个人 Apple ID/开发证书签（带 get-task-allow；企业/分发证书和 App Store 版开不了）；②开发者模式开着；③配对文件（StikDebug 里放一次，系统更新后可能要重放）；④回环工具开着（LocalDevVPN/StosVPN 或已配反射的代理工具）。开发者镜像由 StikDebug 联网下载挂载，重启手机后要重新挂。")
                faq("具体怎么开？",
                    "设置 → 配对与回环 → JIT 状态先看检测：系统判定、配对、回环、StikDebug 是否装好都在那。装好 StikDebug（官方 GitHub 下 IPA，用续签管家签装）后：开回环工具 → 打开 StikDebug 等它连上挂好镜像 → 点 Enable JIT 选目标 App → App 被拉起带 JIT 运行。重启手机或 App 被杀掉后要重开。")
                faq("iOS 26/27 能开吗？",
                    "受限：苹果改了 JIT 授予方式，只有开发者已适配新 JIT 协议的 App 能开，A15/M2 及更新芯片还要在 StikDebug 里给 App 配脚本（如 universal.js）。没适配的 App 开了会失败/闪退。iOS 17.4–18.x 基本通用；低于 17.4 本机开不了。续签管家不在自己进程里内置开 JIT，检测/标记/跳转在这里，开 JIT 本体用 StikDebug。")
            }

            Section("App ID 明细与额度") {
                faq("App ID 明细在哪看？",
                    "设置 → App ID 明细与额度，或签名身份页账号池每个 ID 下的「App ID 明细」：点拉取，列出该 ID 已注册的 App ID（名称、Bundle ID、到期、已开能力）。需要联网，登录态失效会自动刷新。")
                faq("列表条数就是已用额度吗？",
                    "不是。免费 ID 7 天注册 10 个的已用计数苹果不下发，列表是注册过的全部 ID（含早过期的）。续签已有 App 复用已注册 ID 不吃新额度；关扩展能省额度。")
            }

            Section("常见问题") {
                faq("回环自检不通？", "先查工具开没开、配置改完断开重连没有；QX 必须连 Wi-Fi。自检被拒绝多半是开发者模式没开或服务没起来，等几秒再测。")
                faq("配对失效？", "设置里删旧配对，iOS 27 重新自配对，17.4–26 重新生成配对文件导入。")
                faq("登录态失效？", "去签名身份页重新登录这个 ID 刷新材料，不影响已签 App。")
                faq("名额满了？", "免费 ID 每台设备最多 3 个自签 App（含续签管家）；删一个，或加另一个 ID 签。")
                faq("还是不行？", "截图当前页 + 设置里的日志页发回，注明系统版本、回环工具、连没连 Wi-Fi。")
            }
        }
        .skListStyle()
        .navigationTitle("使用教程")
    }

    private func step(_ n: Int, _ title: String, _ what: String,
                      _ ok: String, _ fail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("\(n)")
                    .font(.subheadline.bold())
                    .foregroundStyle(SKPalette.onPrimary)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(SKPalette.primaryFill))
                Text("第\(["一","二","三","四","五","六","七"][n - 1])步 · \(title)")
                    .font(.headline)
            }
            Text(what).font(.subheadline)
            Label(ok, systemImage: "checkmark.circle.fill")
                .font(.footnote).foregroundStyle(SKPalette.healthy)
            Label(fail, systemImage: "wrench.and.screwdriver")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func faq(_ q: String, _ a: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(q).font(.subheadline.bold())
            Text(a).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}
