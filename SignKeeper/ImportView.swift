// SPDX-License-Identifier: AGPL-3.0-only
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 导入 IPA：选文件/粘贴直链 → 体检 → 改包定制（改名/ID/版本/
/// 图标/扩展勾选）→ 选 ID → 签名安装/导出已签。
/// 导入会话放单例：TabView 多页共存时 SwiftUI fileImporter 回调
/// 可能丢/状态被重置（真机选完无反应），结果存这里不丢。
@MainActor
final class ImportSession: ObservableObject {
    static let shared = ImportSession()
    @Published var result: IPAInfoResult?
    @Published var fileName = ""
    @Published var errorText: String?
    @Published var parsing = false
    @Published var pickedURL: URL?
    private init() {}
}

struct ImportView: View {
    @State private var showImporter = false
    @ObservedObject private var session = ImportSession.shared
    private var result: IPAInfoResult? { get { session.result } nonmutating set { session.result = newValue } }
    private var fileName: String { get { session.fileName } nonmutating set { session.fileName = newValue } }
    private var errorText: String? { get { session.errorText } nonmutating set { session.errorText = newValue } }
    private var parsing: Bool { get { session.parsing } nonmutating set { session.parsing = newValue } }
    private var pickedURL: URL? { get { session.pickedURL } nonmutating set { session.pickedURL = newValue } }
    @State private var selectedAccountID: String?
    @State private var customize = CustomizeOptions()
    @State private var keepExtensions: Set<String> = []
    @State private var limitExtensions = false
    @State private var iconItem: PhotosPickerItem?
    @State private var iconLoading = false
    @State private var iconGeneration = 0
    @State private var confirmHTTPDownload = false
    @State private var directLink = ""
    @State private var directDownloadID: String?
    @ObservedObject private var center = DownloadCenter.shared
    @ObservedObject private var importGate = ImportSessionGate.shared
    @AppStorage("sk.recentLinks") private var recentLinksRaw = ""
    @State private var shareItem: ShareItem?
    @ObservedObject private var accounts = AccountManager.shared
    @ObservedObject private var installer = SignInstallManager.shared
    @ObservedObject private var pairing = PairingManager.shared
    @ObservedObject private var store = SignedAppsStore.shared
    @ObservedObject private var router = AppRouter.shared
    @ObservedObject private var certs = CertStore.shared
    @AppStorage("sk.signMode") private var signModeRaw = SignMode.appleID.rawValue
    private var signMode: SignMode {
        SignMode(rawValue: signModeRaw) ?? .appleID
    }

    private var directItem: DownloadItem? {
        directDownloadID.flatMap { center.item(id: $0) }
    }
    private var downloading: Bool {
        guard let item = directItem else { return false }
        return item.state == .waiting || item.state == .downloading
            || item.state == .verifying
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("签名方式", selection: $signModeRaw) {
                        ForEach(SignMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                    if signMode == .certificate {
                        if let cert = certs.current {
                            Label("用证书「\(cert.name)」签（\(cert.kind.title)，到期 \(cert.earliestExpiration.formatted(date: .abbreviated, time: .omitted))）",
                                  systemImage: cert.isExpired
                                      ? "exclamationmark.triangle"
                                      : "checkmark.seal.fill")
                                .foregroundStyle(cert.isExpired
                                                 ? SKPalette.critical : SKPalette.healthy)
                        } else {
                            Label("证书库为空，先导入一套 p12 + 描述文件",
                                  systemImage: "exclamationmark.triangle")
                                .foregroundStyle(SKPalette.warning)
                        }
                    } else if accounts.savedRecords.isEmpty {
                        Label("账号池为空，先添加 Apple ID，或切到自备证书",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(SKPalette.warning)
                    } else if let primary = accounts.savedRecords
                        .first(where: { $0.isPrimary })
                        ?? accounts.savedRecords.first,
                              primary.tokenExpired {
                        Label("主 ID 登录态过期，签装时尝试刷新（刷不了去账号池重新登录）",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(SKPalette.warning)
                    } else {
                        Label("用 Apple ID 签（账号池 \(accounts.savedRecords.count) 个，签装时可选具体 ID）",
                              systemImage: "person.crop.circle.fill")
                            .foregroundStyle(SKPalette.healthy)
                    }
                    NavigationLink { SigningIdentityView() } label: {
                        Label("签名身份（账号池 / 证书库管理）",
                              systemImage: "person.crop.circle")
                    }
                } header: {
                    Text("签名身份")
                } footer: {
                    Text("两种方式平级：个人 Apple 账号现申请描述文件；自备证书用导入的 p12 + 描述文件直签、不登录 ID。切换全局生效，软件源与续签同步。")
                }
                Section {
                    NavigationLink { WorkbenchView() } label: {
                        Label("文件工作台", systemImage: "folder")
                    }
                    NavigationLink { DownloadCenterView() } label: {
                        Label("下载管理中心", systemImage: "arrow.down.circle")
                    }
                    NavigationLink { ProcessingQueueView() } label: {
                        Label("处理队列", systemImage: "list.bullet.rectangle.portrait")
                    }
                }
                Section {
                    Button { showImporter = true } label: {
                        Label(parsing ? "解析中…" : "导入 IPA",
                              systemImage: "tray.and.arrow.down")
                    }
                    .disabled(parsing)
                    HStack {
                        TextField("粘贴 IPA 下载链接 https://…/xxx.ipa", text: $directLink)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("粘贴") {
                            if let text = UIPasteboard.general.string,
                               !text.trimmingCharacters(
                                   in: .whitespacesAndNewlines).isEmpty {
                                directLink = text.trimmingCharacters(in: .whitespacesAndNewlines)
                                errorText = nil
                            } else {
                                errorText = "剪贴板里没有链接：先在浏览器/聊天里复制 IPA 下载直链，再回来点粘贴。"
                            }
                        }
                        .disabled(downloading)
                        if downloading {
                            Button("暂停", role: .destructive) {
                                if let id = directDownloadID { center.pause(id: id) }
                            }
                        } else {
                            Button("下载") { downloadDirect() }
                                .disabled(directLink.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                    if let item = directItem, item.state != .done {
                        VStack(alignment: .leading, spacing: 4) {
                            if item.totalBytes > 0 {
                                ProgressView(value: item.progress)
                            } else if downloading {
                                ProgressView()
                            }
                            Text(directDetail(item))
                                .font(.footnote).foregroundStyle(.secondary)
                            if item.state == .paused || item.state == .failed {
                                Button(item.state == .paused ? "继续下载" : "重试下载") {
                                    center.retry(id: item.id)
                                }
                                .font(.footnote)
                            }
                        }
                    }
                    if directLinkIsHTTP {
                        Label("这是 http 明文链接：下载内容可能被中间人替换，签装前确认来源可信。优先用 https 直链。",
                              systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(SKPalette.warning)
                    }
                    ForEach(recentLinks, id: \.self) { link in
                        Button {
                            directLink = link
                        } label: {
                            Label(Self.maskedLink(link),
                                  systemImage: "clock.arrow.circlepath")
                                .font(.footnote).lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .buttonStyle(.borderless)
                        .disabled(downloading)
                    }
                    Text("先体检：App 名、Bundle ID、版本、最低系统、扩展数与预计吃的 App ID 配额。确认后改包定制、选签名方式签装；原包存档，之后首页一键续签（定制自动复用）。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("支持：文件 App 里的 .ipa、IPA 下载直链（如 GitHub Releases）。不支持：网盘分享页/网页链接（要能直接下载 .ipa 的直链）。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if result == nil && errorText == nil {
                    Section {
                        EmptyGuide(icon: "tray.and.arrow.down",
                                   title: "还没有选 IPA",
                                   detail: "从文件导入，或粘贴 IPA 下载链接（如 GitHub 发布直链）下载后签名安装。")
                    }
                }
                if let errorText {
                    ErrorCard(message: errorText)
                }
                if let r = result {
                    Section("应用信息") {
                        row("文件名", fileName)
                        row("App 名", r.appName)
                        row("Bundle ID", r.bundleID)
                        row("版本", "\(r.version) (\(r.build))")
                        row("最低系统", "iOS \(r.minimumOS)")
                        row("包大小", ByteCountFormatter.string(
                            fromByteCount: r.fileSize, countStyle: .file))
                        row("预计吃 App ID",
                            "\(r.appIDCost) 个（主 App 1 + 扩展 \(r.extensions.count)）")
                        if !SignPrefs.skipPrecheck,
                           let existing = store.record(bundleID: r.bundleID),
                           !existing.isSelf {
                            Text("桌面已有同 Bundle ID 记录（\(existing.name)）。同 ID 签是覆盖保数据；换 ID 签会被系统拒绝，或在定制里改 Bundle ID。")
                                .font(.footnote).foregroundStyle(SKPalette.warning)
                        }
                    }
                    customizeSection(r)
                    Section {
                        PluginEditorView(plugins: Binding(
                            get: { customize.injectPlugins ?? [] },
                            set: { customize.injectPlugins = $0.isEmpty ? nil : $0 }))
                    } header: {
                        Text("插件注入（自备 dylib / deb）")
                    } footer: {
                        Text("deb 会自动解出里面的 dylib。注入后整体重签，续签自动复用同一套插件与顺序；插件文件存本机插件库，被已签记录引用的随备份带走，未引用的不进备份。")
                    }
                    signSection(r)
                    Section("描述文件（包内原有）") {
                        if r.hasProvision {
                            row("embedded.mobileprovision", "有")
                            if let name = r.provisionName { row("名称", name) }
                            if let expiry = r.provisionExpiry {
                                row("到期日", expiry.formatted(
                                    date: .abbreviated, time: .shortened))
                            }
                        } else {
                            row("embedded.mobileprovision",
                                "无（未签名或已剥离，签名时重新申请/嵌入）")
                        }
                    }
                }
            }
            .skListStyle()
            .navigationTitle("导入")
            .sheet(isPresented: $showImporter) {
                IPADocumentPicker { url in
                    showImporter = false
                    parse(url)
                } onCancel: {
                    showImporter = false
                }
                .ignoresSafeArea()
            }
            .sheet(item: $shareItem) { item in
                ShareSheet(items: [item.url])
            }
            .onReceive(NotificationCenter.default.publisher(
                for: .skAppLockDismissSheets)) { _ in
                showImporter = false; shareItem = nil
            }
            .onChange(of: directItem?.state) { _, state in
                guard state == .done, let item = directItem,
                      let url = item.localURL else { return }
                rememberLink(item.urlString)
                SharedLog.add("导入", "直链下载完成：\(item.title)，开始解析")
                parse(url)
            }
            .onAppear {
                accounts.refreshSaved()
                // 设置「默认签名账号」真实影响导入页默认选择；
                // 已选好 IPA 时不打断当前选择。
                if result == nil {
                    selectedAccountID = SKPrefs.defaultAccountID
                        ?? AccountStore.primary?.id
                } else if selectedAccountID == nil
                            || !accounts.savedRecords.contains(where: { $0.id == selectedAccountID }) {
                    selectedAccountID = SKPrefs.defaultAccountID
                        ?? AccountStore.primary?.id
                }
            }
            .onChange(of: importGate.resetToken) { _, _ in
                        customize = CustomizeOptions(); keepExtensions = []; limitExtensions = false; iconItem = nil
                    }
                    .onChange(of: iconItem) { _, item in
                guard let item else { return }
                // generation 防旧图覆盖新图；后台降采样缩 1024（#47）
                iconGeneration += 1
                let generation = iconGeneration
                iconLoading = true
                Task {
                    var png: Data?
                    if let data = try? await item
                        .loadTransferable(type: Data.self) {
                        png = await Task.detached(priority: .userInitiated) {
                            CustomizeEngine.resizedIconPNG(from: data)
                        }.value
                    }
                    guard generation == iconGeneration else { return }
                    iconLoading = false
                    if let png {
                        customize.iconPNG = png
                    } else {
                        errorText = "这张图读不进来，换一张相册图片再试（换图标没生效，其余定制不受影响）。"
                    }
                }
            }
            .confirmationDialog("http 明文下载？",
                                isPresented: $confirmHTTPDownload,
                                titleVisibility: .visible) {
                Button("确认明文下载", role: .destructive) {
                    startDirectDownload()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("这个链接是 http 明文，下载的 IPA 可能被中间人替换。确认来源可信再下载；有 https 直链优先用 https。")
            }
            .onAppear { sanitizeStoredRecentLinks() }
        }
    }

    // MARK: 改包定制

    @ViewBuilder
    private func customizeSection(_ r: IPAInfoResult) -> some View {
        Section {
            TextField("改名（留空不改，原名 \(r.appName)）",
                      text: $customize.customName)
            TextField("改 Bundle ID（留空不改，改了是独立数据容器）",
                      text: $customize.customBundleID)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !customize.customBundleID.isEmpty,
               !CustomizeEngine.validBundleID(customize.customBundleID) {
                Text("Bundle ID 格式不对：至少两段、只用字母数字和连字符，如 com.example.app。")
                    .font(.footnote).foregroundStyle(SKPalette.critical)
            }
            HStack {
                TextField("改版本（\(r.version)）", text: $customize.customVersion)
                TextField("改构建号（\(r.build)）", text: $customize.customBuild)
            }
            PhotosPicker(selection: $iconItem, matching: .images) {
                Label(customize.iconPNG == nil ? "换图标（相册选图）" : "图标已选，点这里重选",
                      systemImage: "photo")
            }
            if iconLoading {
                HStack { ProgressView(); Text("正在处理图标…") }
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if customize.iconPNG != nil {
                Button("取消换图标", role: .destructive) {
                    iconGeneration += 1
                    iconLoading = false
                    customize.iconPNG = nil
                }
            }
            Toggle("文件共享（文件 App 里能看到 App 文档）",
                   isOn: Binding(get: { customize.fileSharing ?? false },
                                 set: { customize.fileSharing = $0 }))
            prefToggle("防关联标识保护（新包 Bundle ID 加随机后缀，与原版隔离）",
                       \.antiAssociation)
            prefToggle("移除机型限制", \.removeDeviceLimit)
            prefToggle("移除 Watch 伴侣包", \.removeWatch)
            prefToggle("移除应用跳转（URL Scheme）", \.removeURLSchemes)
            prefToggle("修复白色图标（透明底填白）", \.fixWhiteIcon)
            prefToggle("修复深色图标（透明底填深色）", \.fixDarkIcon)
            prefToggle("默认游戏模式", \.gameMode)
            Toggle("需要 JIT（模拟器等，「应用」页标记并在启动前提示开 JIT）",
                   isOn: Binding(get: { customize.needsJIT ?? false },
                                 set: { customize.needsJIT = $0 ? true : nil }))
            Text("上面开关的初始值来自设置「签名与导入偏好」的默认改包配置，这里改只影响本次签装。")
                .font(.footnote).foregroundStyle(.secondary)
            if !r.extensions.isEmpty {
                Toggle("只保留勾选的扩展（关扩展省 App ID 配额）",
                       isOn: $limitExtensions)
                if limitExtensions {
                    ForEach(r.extensions) { ext in
                        Toggle(isOn: Binding(
                            get: { keepExtensions.contains(ext.bundleID) },
                            set: { on in
                                if on { keepExtensions.insert(ext.bundleID) }
                                else { keepExtensions.remove(ext.bundleID) }
                            })) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(ext.name).lineLimit(1)
                                Text(ext.bundleID).font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                    Text("保留 \(keepExtensions.count)/\(r.extensions.count) 个扩展，预计吃 \(1 + keepExtensions.count) 个 App ID。被关的扩展功能（小组件/分享等）会没。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !effectiveCustomize.isEmpty {
                Text("当前定制：\(effectiveCustomize.summary)")
                    .font(.footnote).foregroundStyle(Theme.caramel)
            }
        } header: {
            Text("改包定制")
        } footer: {
            Text("图标走包内 loose PNG，个别只认 Assets.car 的 App 换图标可能不生效。")
        }
    }

    private func prefToggle(_ title: String,
                            _ keyPath: WritableKeyPath<CustomizeOptions, Bool?>)
        -> some View {
        Toggle(title, isOn: Binding(
            get: { customize[keyPath: keyPath] ?? false },
            set: { customize[keyPath: keyPath] = $0 ? true : nil }))
    }

    private var effectiveCustomize: CustomizeOptions {
        var options = customize
        options.keepExtensionIDs = limitExtensions ? Array(keepExtensions) : nil
        return options
    }

    // MARK: 签名安装

    @ViewBuilder
    private func signSection(_ r: IPAInfoResult) -> some View {
        Section {
            Picker("签名方式", selection: $signModeRaw) {
                ForEach(SignMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode.rawValue)
                }
            }
            .pickerStyle(.segmented)
            if signMode == .certificate {
                if certs.entries.isEmpty {
                    Label("证书库为空，先去签名身份页导入 p12 + 描述文件",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(SKPalette.warning)
                    NavigationLink { SigningIdentityView() } label: {
                        Label("去导入证书", systemImage: "checkmark.seal")
                    }
                    .buttonStyle(.borderless)
                } else {
                    Picker("用哪套证书签", selection: Binding(
                        get: { certs.current?.id ?? "" },
                        set: { id in
                            if let entry = certs.entry(id: id) {
                                certs.setCurrent(entry)
                            }
                        })) {
                        ForEach(certs.entries) { entry in
                            Text("\(entry.name) · \(entry.kind.title) · 到期 \(entry.earliestExpiration.formatted(date: .abbreviated, time: .omitted))")
                                .tag(entry.id)
                        }
                    }
                    if let cert = certs.current,
                       let mismatch = CertStatus.mismatchText(
                           entry: cert,
                           bundleID: effectiveBundleID(r),
                           exportOnly: false) {
                        Label(mismatch, systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(SKPalette.warning)
                    }
                }
            } else if accounts.savedRecords.isEmpty {
                Label("账号池为空，先去签名身份页添加 Apple ID",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(SKPalette.warning)
                NavigationLink { SigningIdentityView() } label: {
                    Label("去添加 ID", systemImage: "person.crop.circle.badge.plus")
                }
                .buttonStyle(.borderless)
            } else {
                Picker("用哪个 ID 签", selection: $selectedAccountID) {
                    ForEach(accounts.savedRecords) { record in
                        Text("\(AccountStore.maskedEmail(record.email))\(record.isPrimary ? "（主 ID）" : "") · 已签 \(store.usedSlots(accountID: record.id)) 个")
                            .tag(Optional(record.id))
                    }
                }
            }
            // 签名后自动安装偏好决定主按钮：开=签装，关=只导出
            StatefulButton(title: installer.isBusy ? "处理中…"
                               : SignPrefs.autoInstallAfterSign
                                   ? "签名并安装" : "只签名导出",
                           icon: "signature",
                           state: installer.isBusy ? .running
                               : canSign ? .idle : .disabled) {
                sign(r, exportOnly: !SignPrefs.autoInstallAfterSign)
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            Button { sign(r, exportOnly: SignPrefs.autoInstallAfterSign) } label: {
                Label(SignPrefs.autoInstallAfterSign
                      ? "只签名导出已签 IPA（不安装）" : "签名并安装",
                      systemImage: "square.and.arrow.up")
            }
            .disabled(!canSign)
            if let exportURL = installer.lastExportURL {
                Button { shareItem = ShareItem(url: exportURL) } label: {
                    Label("分享 / 保存已签 IPA", systemImage: "square.and.arrow.up.on.square")
                }
                .buttonStyle(.borderless)
            }
            ForEach(installer.steps) { step in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: stepIcon(step.state))
                        .foregroundStyle(stepColor(step.state))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.title)
                        if !step.detail.isEmpty {
                            Text(step.detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if !installer.statusText.isEmpty {
                Text(installer.statusText).font(.subheadline).foregroundStyle(.secondary)
            }
            if installer.awaitingLoopbackSwitch {
                Label("联网准备已完成。现在连上 Wi-Fi，或开飞行模式（回环工具保持开着），回环一通自动发送安装；装完记得关飞行模式。",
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
        } header: {
            Text("签名安装")
        } footer: {
            Text(signMode == .certificate
                 ? "证书模式：用导入的 p12 + 描述文件直接签名，不登录 Apple ID、不联网申请描述文件；发送安装仍是两阶段（连 Wi-Fi 或开飞行模式，回环工具开着）。有效期以证书/描述文件到期为准。"
                 : "两阶段：先联网准备（蜂窝也行），准备好后连 Wi-Fi 或开飞行模式发送安装（回环工具开着）；导出已签 IPA 不需要通道。免费 ID 每台设备同时最多 3 个自签 App；每个扩展再吃 1 个 App ID 配额（7 天 10 个）。")
        }
        if let error = installer.errorText {
            ErrorCard(message: error) { sign(r, exportOnly: false) }
        }
    }

    private func effectiveBundleID(_ r: IPAInfoResult) -> String {
        customize.customBundleID.isEmpty ? r.bundleID : customize.customBundleID
    }

    private var canSign: Bool {
        guard !installer.isBusy, !iconLoading, pickedURL != nil else { return false }
        if !customize.customBundleID.isEmpty,
           !CustomizeEngine.validBundleID(customize.customBundleID) { return false }
        return signMode == .certificate
            ? certs.current != nil
            : selectedAccountID != nil
    }

    private func sign(_ r: IPAInfoResult, exportOnly: Bool) {
        guard let pickedURL else { return }
        let options = effectiveCustomize
        if signMode == .certificate {
            guard let cert = certs.current else { return }
            Task {
                await installer.signAndInstallCert(
                    ipaURL: pickedURL, info: r, cert: cert,
                    customize: options, exportOnly: exportOnly)
            }
        } else if let account = accounts.savedRecords.first(
            where: { $0.id == selectedAccountID }) {
            Task {
                await installer.signAndInstall(
                    ipaURL: pickedURL, info: r, account: account,
                    customize: options, exportOnly: exportOnly)
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).foregroundStyle(.secondary)
                .fixedSize()
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
                .lineLimit(2).truncationMode(.middle)
        }
    }

    private func parse(_ url: URL) {
        // 立即给反馈：选完马上显示解析中，不再无反应。
        parsing = true
        errorText = nil
        result = nil
        fileName = url.lastPathComponent
        SharedLog.add("导入", "已选择文件：\(url.lastPathComponent)，开始拷贝解析")
        guard url.pathExtension.lowercased() == "ipa" else {
            parsing = false
            errorText = "选的不是 .ipa 文件（\(url.lastPathComponent)）。请选 IPA 文件。"
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                // 先拷贝到临时目录（安全作用域内），再解析拷贝，
                // 后续签装不受作用域失效影响；大包拷贝期间页面
                // 一直显示「解析中」。
                let copy = FileManager.default.temporaryDirectory
                    .appendingPathComponent("sk-import-\(UUID().uuidString).ipa")
                try? FileManager.default.removeItem(at: copy)
                try FileManager.default.copyItem(at: url, to: copy)
                let parsed = try IPAParser.parse(url: copy)
                DispatchQueue.main.async {
                    pickedURL = copy
                    selectedAccountID = SKPrefs.defaultAccountID
                        ?? AccountStore.primary?.id
                    // 默认改包配置来自签名与导入偏好，本页可单次覆盖
                    customize = SignPrefs.applyingPluginAutoMatch(
                        SignPrefs.defaultCustomize(
                            extensions: parsed.extensions),
                        bundleID: parsed.bundleID)
                    limitExtensions = customize.keepExtensionIDs != nil
                    keepExtensions = Set(customize.keepExtensionIDs
                        ?? parsed.extensions.map(\.bundleID))
                    if SignPrefs.cleanTempAfterImport {
                        TempCleaner.cleanImportTemps(except: copy)
                    }
                    result = parsed
                    parsing = false
                    // 设置「导入后自动签装」：解析成功立即用默认账号签装
                    if SKPrefs.autoSignAfterImport, !installer.isBusy,
                       SignModeStore.isCertificate
                           ? CertStore.shared.current != nil
                           : selectedAccountID != nil {
                        SharedLog.add("导入", "导入后自动签装已开，解析成功直接签装")
                        sign(parsed, exportOnly: false)
                    }
                    SharedLog.add("导入",
                        "解析成功：\(parsed.appName) \(parsed.version)，\(parsed.bundleID)，扩展 \(parsed.extensions.count) 个")
                }
            } catch {
                DispatchQueue.main.async {
                    errorText = "导入失败：\(error.localizedDescription)"
                    parsing = false
                    SharedLog.add("导入", "解析失败（\(url.lastPathComponent)）：\(error.localizedDescription)")
                }
            }
        }
    }

    private var recentLinks: [String] {
        recentLinksRaw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    /// 最近链接只存剥离版（#42）：去掉 userinfo/query/fragment，
    /// 带 token 的签名链接不落盘、不进备份。剥离后可能下不了，
    /// 那时重新粘贴完整链接即可。
    static func sanitizedLink(_ link: String) -> String? {
        guard var components = URLComponents(string: link),
              components.scheme == "https" || components.scheme == "http",
              components.host != nil else { return nil }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string
    }

    /// 展示打码（#42）：旧版本存下的完整链接也只显示剥离版。
    static func maskedLink(_ link: String) -> String {
        sanitizedLink(link) ?? "（链接已打码）"
    }

    private func sanitizeStoredRecentLinks() {
        let cleaned = recentLinks.compactMap(Self.sanitizedLink)
        let deduped = Array(NSOrderedSet(array: cleaned)) as? [String]
            ?? cleaned
        if deduped != recentLinks {
            recentLinksRaw = deduped.prefix(5).joined(separator: "\n")
        }
    }

    private func rememberLink(_ link: String) {
        guard let clean = Self.sanitizedLink(link) else { return }
        var links = recentLinks.filter { $0 != clean }
        links.insert(clean, at: 0)
        recentLinksRaw = links.prefix(5).joined(separator: "\n")
    }

    private var directLinkIsHTTP: Bool {
        directLink.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().hasPrefix("http://")
    }

    private func directDetail(_ item: DownloadItem) -> String {
        switch item.state {
        case .waiting:
            return "排队等待下载（同时最多下 2 个），可在下载管理中心管理。"
        case .downloading:
            var text = item.totalBytes > 0
                ? "下载中 \(Int(item.progress * 100))% · \(SourcesStore.sizeText(item.receivedBytes)) / \(SourcesStore.sizeText(item.totalBytes))"
                : "已下载 \(SourcesStore.sizeText(item.receivedBytes))"
            if let speed = center.speeds[item.id], speed > 0 {
                text += " · \(SourcesStore.sizeText(speed))/s"
            }
            return text
        case .verifying:
            return "校验文件中…"
        case .paused:
            return item.errorText ?? "已暂停，点继续下载断点续传。"
        case .failed:
            return item.errorText ?? "下载失败，点重试。"
        case .done:
            return "下载完成"
        }
    }

    /// 直链下载走下载管理中心（后台续传、排队、暂停/重试），
    /// 下完自动解析进签装流程，文件同时进文件工作台。
    private func downloadDirect() {
        let text = directLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil else {
            errorText = "链接不对：填完整的 IPA 下载地址，如 https://github.com/作者/仓库/releases/download/版本/xxx.ipa。"
            return
        }
        // http 明文先警告确认（#43）
        if scheme == "http" {
            confirmHTTPDownload = true
            return
        }
        startDirectDownload()
    }

    private func startDirectDownload() {
        let text = directLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), url.host != nil else { return }
        errorText = nil
        directDownloadID = center.startDirect(url: url)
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

/// UIKit 文件选择器：不用 SwiftUI fileImporter（TabView 多页
/// 共存时回调真机出现过丢失，选完无反应）。允许选任意文件，
/// 选完在 parse 里校验 .ipa 后缀并明确报错。
struct IPADocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.data], asCopy: false)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController,
                                context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let parent: IPADocumentPicker
        init(_ parent: IPADocumentPicker) { self.parent = parent }
        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { parent.onPick(url) }
            else { parent.onCancel() }
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onCancel()
        }
    }
}
