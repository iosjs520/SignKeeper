// SPDX-License-Identifier: AGPL-3.0-only
import SideSign
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 「账号池」页：多 Apple ID 管理。添加 ID = 登录（含双重认证）→ 团队 →
/// 证书对账/申请 → 注册本机 → 存钥匙串。描述文件签 App 时现申请。
struct AccountsView: View {
    /// embedded=true 时作为签名身份页的子页（不自带导航栈）。
    var embedded = false
    @ObservedObject private var manager = AccountManager.shared
    @ObservedObject private var store = SignedAppsStore.shared
    @ObservedObject private var installer = SignInstallManager.shared
    /// 账号忙碌或签装中：禁删/禁切主 ID/禁重新登录（#26）
    private var accountActionsDisabled: Bool {
        manager.isBusy || installer.isBusy
    }
    @State private var showResetIdentity = false
    @State private var showLoginSheet = false
    @State private var copiedUDID = false
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var revokeCandidate: X509Certificate?
    @State private var deleteCandidate: AccountStore.Record?
    @State private var accountActionMessage: String?

    var body: some View {
        if embedded {
            content
        } else {
            NavigationStack { content }
        }
    }

    private var content: some View {
            List {
                if let accountActionMessage {
                    Section {
                        Text(accountActionMessage).font(.footnote)
                            .foregroundStyle(SKPalette.critical)
                    }
                }
                poolSection
                udidSection
                loginSection
                anisetteNodeSection
                if let request = manager.twoFactorRequest {
                    twoFactorSection(request)
                }
                if let repair = manager.repairPrompt {
                    repairSection(repair)
                }
                if manager.teams.count > 1, manager.finishedSummary.isEmpty {
                    teamSection
                }
                if manager.needsPairing {
                    pairingSection
                }
                if manager.awaitingCertDecision {
                    certDecisionSection
                }
                if manager.isBusy || !manager.finishedSummary.isEmpty {
                    stepsSection
                }
                if !manager.finishedSummary.isEmpty {
                    summarySection
                }
                resetIdentitySection
            }
            .skListStyle()
            .navigationTitle("账号池")
            .onAppear {
                AccountStore.ensureDefaultNodeVisible()
                manager.reloadSavedRecords()
            }
            .alert("吊销这张证书？", isPresented: Binding(
                get: { revokeCandidate != nil },
                set: { if !$0 { revokeCandidate = nil } }
            )) {
                Button("取消", role: .cancel) { revokeCandidate = nil }
                Button("确认吊销并重建", role: .destructive) {
                    if let cert = revokeCandidate {
                        revokeCandidate = nil
                        Task { await manager.resolveCertDecision(.revokeAndCreate(cert)) }
                    }
                }
            } message: {
                Text("吊销后，用这张证书签名的所有 App 都会失效（打不开/需重签）。如果这张证书是别的工具（全能签、SideStore 等）在用的，吊销会影响它们。确认这是你不要的证书再点。")
            }
            .alert("重置设备身份？", isPresented: $showResetIdentity) {
                Button("取消", role: .cancel) {}
                Button("确认重置", role: .destructive) { manager.resetDeviceIdentity() }
            } message: {
                Text("会清掉本机与节点的 ADI 设备身份、provisioning 材料和登录端点缓存（不清 ADI 库、不清账号材料和配对）。下次登录等于一台新设备：重新准备材料、大概率重新输验证码。登录反复报 -22410 时用；账号被限流时重置没用，先冷却。")
            }
            .alert("从账号池移除这个 ID？", isPresented: Binding(
                get: { deleteCandidate != nil },
                set: { if !$0 { deleteCandidate = nil } }
            )) {
                Button("取消", role: .cancel) { deleteCandidate = nil }
                Button("移除", role: .destructive) {
                    if let record = deleteCandidate {
                        deleteCandidate = nil
                        accountActionMessage =
                            manager.deleteRecord(id: record.id)
                    }
                }
            } message: {
                Text("只删本机钥匙串里的登录态和证书私钥；门户上的证书/App ID 不受影响。用这个 ID 签的 App 到期后将无法续签（除非重新添加）。")
            }
    }


    private var udidSection: some View {
        Section {
            if let device = PairingManager.shared.storedDevice() {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("本机 UDID").font(.subheadline)
                        Text(device.udid).font(.caption.monospaced()).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button {
                        // 敏感复制 localOnly+2 分钟过期（#67）
                        UIPasteboard.general.setItems(
                            [[UTType.plainText.identifier: device.udid]],
                            options: [.localOnly: true,
                                      .expirationDate: Date()
                                          .addingTimeInterval(120)])
                        copiedUDID = true
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            copiedUDID = false
                        }
                    } label: {
                        Label(copiedUDID ? "已复制" : "复制",
                              systemImage: copiedUDID
                                  ? "checkmark" : "doc.on.doc")
                    }
                        .font(.subheadline)
                }
            } else {
                Text("本机 UDID：配对后显示").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 说明

    private var poolSection: some View {
        Section {
            if manager.savedRecords.isEmpty {
                Text("还没有 ID，在下面添加第一个。")
                    .foregroundStyle(.secondary)
            }
            ForEach(manager.savedRecords) { record in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(AccountStore.maskedEmail(record.email)).font(.headline)
                            .lineLimit(1).truncationMode(.middle)
                        if record.isPrimary {
                            Text("主 ID").font(.caption).foregroundStyle(Theme.caramel)
                        }
                        Spacer()
                        Text([1, 2].contains(record.teamTypeRaw ?? 3) ? "付费团队" : "免费团队")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("\(record.teamName ?? "团队") · 已签 \(store.usedSlots(accountID: record.id)) 个 App" +
                         (record.certExpiration.map { " · 证书到期 \($0.formatted(date: .abbreviated, time: .omitted))" } ?? ""))
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    if record.tokenExpired {
                        Label("登录态已过期，签名前先在下面重新登录这个 ID", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(SKPalette.warning)
                    }
                    HStack(spacing: 16) {
                        if !record.isPrimary {
                            Button("设为主 ID") {
                                accountActionMessage =
                                    manager.setPrimary(id: record.id)
                            }
                                .font(.caption)
                                .disabled(accountActionsDisabled)
                        }
                        Button("重新登录刷新") {
                            email = record.email
                            showLoginSheet = true
                        }
                        .font(.caption)
                        .disabled(accountActionsDisabled)
                        NavigationLink {
                            AppIDQuotaView(initialAccountID: record.id)
                        } label: {
                            Text("App ID 明细").font(.caption)
                        }
                        Button(role: .destructive) { deleteCandidate = record } label: {
                            Text("移除").font(.caption)
                        }
                        .disabled(accountActionsDisabled)
                    }
                    .buttonStyle(SKSmallButtonStyle())
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("账号池（\(manager.savedRecords.count) 个 ID）")
        } footer: {
            Text("记住开关开时账号密码存本机钥匙串自动填，可清除。")
        }
    }

    // MARK: - 登录

    private var loginSection: some View {
        Section {
            Button {
                showLoginSheet = true
            } label: {
                if manager.isBusy {
                    HStack { ProgressView(); Text("处理中…") }
                } else {
                    Label("添加 Apple ID", systemImage: "person.crop.circle.badge.checkmark")
                }
            }
            .disabled(manager.isBusy)
            .sheet(isPresented: $showLoginSheet) { LoginSheetView(initialEmail: email) }
            .onReceive(NotificationCenter.default.publisher(
                for: .skAppLockDismissSheets)) { _ in
                showLoginSheet = false
            }
            if !manager.statusText.isEmpty {
                Text(manager.statusText).font(.subheadline).foregroundStyle(.secondary)
            }
            if let error = manager.errorText {
                Text(error).font(.subheadline).foregroundStyle(SKPalette.critical)
            }
        } header: {
            Text("添加 Apple ID")
        } footer: {
            Text("添加前确认回环工具已开（QX 连 Wi-Fi / LocalDevVPN / 小火箭）。")
        }
    }

    // MARK: - anisette 节点（用户自选兜底）

    private var anisetteNodeSection: some View {
        Section {
            NavigationLink {
                AnisetteLineView()
            } label: {
                HStack {
                    Label("验证线路", systemImage: "network")
                    Spacer()
                    Text(currentLineName).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var currentLineName: String {
        guard let node = AccountStore.anisetteNodeURL else { return "本机生成（实验）" }
        return AccountStore.anisetteLines.first { $0.url == node }?.name
            ?? (node.host ?? "自定义")
    }

    // MARK: - 双重认证

    @ViewBuilder
    private func twoFactorSection(_ request: TwoFactorRequest) -> some View {
        Section {
            switch request {
            case .selectDeliveryMethod(let preferred, let phones):
                Text("苹果要求双重认证。选择验证码发到哪里：")
                    .font(.subheadline)
                Button {
                    manager.respondTwoFactor(.requestTrustedDevice)
                } label: {
                    Label("发到受信任设备（推荐）", systemImage: "iphone")
                }
                ForEach(phones) { phone in
                    Button {
                        manager.respondTwoFactor(.requestSMS(phoneID: phone.id))
                    } label: {
                        Label("短信发到 \(phone.number)", systemImage: "message")
                    }
                    Button {
                        manager.respondTwoFactor(.requestVoice(phoneID: phone.id))
                    } label: {
                        Label("语音电话到 \(phone.number)", systemImage: "phone")
                    }
                }
                if preferred == .sms, phones.isEmpty {
                    Text("苹果没给出可用手机号，试试受信任设备。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            case .trustedDevice(let error), .sms(_, _, let error), .voice(_, _, let error):
                if let error, !error.isEmpty {
                    Text(error).font(.subheadline).foregroundStyle(SKPalette.critical)
                }
                Text(codePrompt(for: request)).font(.subheadline)
                TextField("6 位验证码", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                Button {
                    let c = code.trimmingCharacters(in: .whitespaces)
                    code = ""
                    manager.respondTwoFactor(.verificationCode(c))
                } label: {
                    Label("提交验证码", systemImage: "checkmark.circle")
                }
                .disabled(code.trimmingCharacters(in: .whitespaces).count < 4)
                // 换投递方式
                if case .sms(let phones, _, _) = request {
                    ForEach(phones) { phone in
                        Button("改用语音电话到 \(phone.number)") {
                            manager.respondTwoFactor(.requestVoice(phoneID: phone.id))
                        }
                    }
                    Button("改发到受信任设备") {
                        manager.respondTwoFactor(.requestTrustedDevice)
                    }
                }
                if case .trustedDevice = request {
                    Text("没收到？确认其它苹果设备已登录同一账号且联网；或取消后重来，选短信方式。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button(role: .destructive) {
                code = ""
                manager.respondTwoFactor(.cancel)
            } label: {
                Label("取消登录", systemImage: "xmark.circle")
            }
        } header: {
            Text("双重认证")
        } footer: {
            Text("验证码只用于这一次登录，不保存、不进日志。输错会回到这里重试，别连续乱试。")
        }
    }

    private func codePrompt(for request: TwoFactorRequest) -> String {
        switch request {
        case .trustedDevice:
            return "验证码已发到你的受信任设备，输入 6 位码："
        case .sms(let phones, let activeID, _):
            let number = phones.first(where: { $0.id == activeID })?.number ?? "受信任手机号"
            return "短信验证码已发到 \(number)，输入 6 位码："
        case .voice(let phones, let activeID, _):
            let number = phones.first(where: { $0.id == activeID })?.number ?? "受信任手机号"
            return "语音验证码将拨打 \(number)，接听后输入 6 位码："
        case .selectDeliveryMethod:
            return ""
        }
    }

    // MARK: - 账号修复

    private func repairSection(_ repair: (url: URL, message: String)) -> some View {
        Section {
            Text(repair.message).font(.subheadline)
            Link(destination: repair.url) {
                Label("打开苹果账号修复页面", systemImage: "safari")
            }
            Button {
                manager.respondRepair(.proceed)
            } label: {
                Label("我已处理，继续登录", systemImage: "checkmark.circle")
            }
            Button(role: .destructive) {
                manager.respondRepair(.cancel)
            } label: {
                Label("取消登录", systemImage: "xmark.circle")
            }
        } header: {
            Text("苹果要求修复账号")
        } footer: {
            Text("按苹果页面提示处理（可能要改密码/确认条款）。处理完回来点「继续登录」。")
        }
    }

    // MARK: - 团队 / 配对 / 证书决策

    private var teamSection: some View {
        Section {
            ForEach(manager.teams) { team in
                Button {
                    Task { await manager.chooseTeam(team) }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(team.name).foregroundStyle(.primary)
                            Text(team.isPaid ? "付费团队" : "免费团队（证书/名额受限）")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if manager.selectedTeam?.identifier == team.identifier {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(SKPalette.healthy)
                        }
                    }
                }
                .disabled(manager.isBusy)
            }
        } header: {
            Text("选择团队")
        }
    }

    private var pairingSection: some View {
        Section {
            Text("登录已成功，但注册设备需要配对通道。确认回环工具已开，然后回来点下面按钮（不用重新登录）。")
                .font(.subheadline)
            Button {
                Task { await manager.resumePrepare() }
            } label: {
                Label("通道已开，继续准备", systemImage: "arrow.right.circle")
            }
            .disabled(manager.isBusy)
        } header: {
            Text("还差隧道/配对")
        }
    }

    private var certDecisionSection: some View {
        Section {
            Text("门户已有下面这些开发证书，但本机没有对应私钥（私钥只在当初创建它的工具里）。二选一：")
                .font(.subheadline)
            ForEach(manager.certCandidates) { cert in
                VStack(alignment: .leading, spacing: 2) {
                    Text(cert.commonName ?? "开发证书").font(.subheadline)
                    Text(certDetail(cert)).font(.caption).foregroundStyle(.secondary)
                    Button(role: .destructive) {
                        revokeCandidate = cert
                    } label: {
                        Label("吊销这张并重建", systemImage: "trash")
                    }
                    .font(.caption)
                }
            }
            Button {
                Task { await manager.resolveCertDecision(.createKeepingExisting) }
            } label: {
                Label("保留旧证书，再新建一张", systemImage: "plus.circle")
            }
            .disabled(manager.isBusy)
            Button(role: .destructive) {
                Task { await manager.resolveCertDecision(.cancel) }
            } label: {
                Label("先不处理，取消", systemImage: "xmark.circle")
            }
            .disabled(manager.isBusy)
        } header: {
            Text("证书对账：需要你选")
        } footer: {
            Text("免费账号证书上限通常只有 1 张，「保留再新建」可能被苹果拒绝，那时只能吊销重建或换一个账号。吊销会影响用那张证书签的全部 App，点之前看清警告。")
        }
    }

    private func certDetail(_ cert: X509Certificate) -> String {
        var parts = ["序列号后四位 \(String(cert.serialNumberHex.suffix(4)))"]
        if let machine = cert.metadata["machineName"], !machine.isEmpty {
            parts.append("机器名 \(machine)")
        }
        if let expiry = cert.notAfter {
            parts.append("到期 \(expiry.formatted(date: .abbreviated, time: .omitted))")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - 步骤 / 结果

    private var stepsSection: some View {
        Section {
            ForEach(manager.steps.filter { $0.state != .pending }) { step in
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
        } header: {
            Text("准备进度")
        }
    }

    private func stepIcon(_ state: AccountManager.StepItem.State) -> String {
        switch state {
        case .pending: return "circle"
        case .running: return "arrow.triangle.2.circlepath.circle"
        case .done: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.circle.fill"
        }
    }

    private func stepColor(_ state: AccountManager.StepItem.State) -> Color {
        switch state {
        case .pending: return .secondary
        case .running: return SKPalette.warning
        case .done: return SKPalette.healthy
        case .warning: return SKPalette.warning
        case .failed: return SKPalette.critical
        }
    }

    private var summarySection: some View {
        Section {
            ForEach(manager.finishedSummary, id: \.self) { line in
                Text(line).font(.subheadline)
            }
            Label("这个 ID 已加入账号池。去「导入」页选 IPA 签名安装，或回首页续签。", systemImage: "checkmark.seal.fill")
                .font(.subheadline).foregroundStyle(SKPalette.healthy)
        } header: {
            Text("准备完成")
        }
    }

    private var resetIdentitySection: some View {
        Section {
            Button(role: .destructive) {
                showResetIdentity = true
            } label: {
                Label("重置设备身份", systemImage: "arrow.counterclockwise.circle")
            }
            .disabled(manager.isBusy)
        } header: {
            Text("故障处理")
        } footer: {
            Text("登录反复报 -22410 时用。账号被限流时重置没用，先冷却。")
        }
    }
}


/// 验证线路页：测速、点选、自定义。账号页只留一行入口。
struct AnisetteLineView: View {
    @ObservedObject private var manager = AccountManager.shared
    @State private var nodeText = AccountStore.anisetteNodeURL?.absoluteString ?? ""
    @State private var nodeValidating = false
    @State private var nodeError: String?
    @State private var lineSpeed: [String: String] = [:]
    @State private var speedTesting = false
    @State private var confirmLocalNode = false

    var body: some View {
        List {
            Section {
                ForEach(AccountStore.anisetteLines, id: \.url) { line in
                    HStack {
                        Button {
                            nodeText = line.url.absoluteString
                            Task { await saveNode() }
                        } label: {
                            Label(line.name, systemImage:
                                nodeText == line.url.absoluteString
                                ? "checkmark.circle.fill" : "circle")
                        }
                        Spacer()
                        Text(lineSpeed[line.url.absoluteString] ?? line.url.host ?? "")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .disabled(manager.isBusy || nodeValidating || speedTesting)
                }
                Button {
                    Task { await speedTestLines() }
                } label: {
                    if speedTesting {
                        HStack { ProgressView(); Text("测速中…") }
                    } else {
                        Label("测速验证全部线路", systemImage: "gauge.with.dots.needle.50percent")
                    }
                }
                .disabled(manager.isBusy || nodeValidating || speedTesting)
            } footer: {
                Text("默认线路 A，登录失败自动切换。测速通过再选。")
            }
            Section("自定义服务器") {
                TextField("节点 URL", text: $nodeText)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .disabled(manager.isBusy)
                HStack {
                    Button {
                        Task { await saveNode() }
                    } label: {
                        if nodeValidating {
                            HStack { ProgressView(); Text("正在验证…") }
                        } else {
                            Text("保存")
                        }
                    }
                    .disabled(manager.isBusy || nodeValidating)
                    Spacer()
                    if !AccountStore.isUsingDefaultAnisetteNode {
                        Button("恢复默认") {
                            AccountStore.restoreDefaultAnisetteNode()
                            nodeText = AccountStore.defaultAnisetteNodeURL.absoluteString
                            nodeError = nil
                        }
                        .disabled(manager.isBusy || nodeValidating)
                    }
                }
                if let nodeError {
                    Text(nodeError).font(.subheadline).foregroundStyle(SKPalette.critical)
                }
            }
            Section {
                if AccountStore.anisetteNodeURL != nil {
                    Button("改用本机生成（实验）", role: .destructive) {
                        AccountStore.anisetteNodeURL = nil
                        nodeText = ""
                        nodeError = nil
                    }
                    .disabled(manager.isBusy || nodeValidating)
                }
            } footer: {
                Text("本机路线目前被苹果一致性检查堵死（-22410），默认不要用。节点运营方能看到设备标识与登录时机，看不到密码。")
            }
        }
        .skListStyle()
            .navigationTitle("验证线路")
            .alert("改用本机生成（实验）？", isPresented: $confirmLocalNode) {
                Button("取消", role: .cancel) {}
                Button("确认改用本机", role: .destructive) {
                    AccountStore.anisetteNodeURL = nil
                    nodeText = ""
                    nodeError = nil
                }
            } message: {
                Text("清空节点保存等于切到本机实验路线：本机路线目前被苹果一致性检查堵死（-22410），登录大概率失败。确认要切？")
            }
        .onAppear {
            AccountStore.ensureDefaultNodeVisible()
            if nodeText.isEmpty {
                nodeText = AccountStore.anisetteNodeURL?.absoluteString
                    ?? AccountStore.defaultAnisetteNodeURL.absoluteString
            }
        }
    }

    private func speedTestLines() async {
        speedTesting = true; defer { speedTesting = false }
        for line in AccountStore.anisetteLines {
            let start = Date()
            do {
                _ = try await AnisetteDataManager.fetchRemoteServerInfo(url: line.url)
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                lineSpeed[line.url.absoluteString] = "\(ms) ms · 正常"
            } catch {
                lineSpeed[line.url.absoluteString] = "连不上"
            }
        }
    }

    private func saveNode() async {
        let s = nodeText.trimmingCharacters(in: .whitespacesAndNewlines)
        nodeError = nil
        if s.isEmpty {
            // 空节点保存先二次确认（#62），不直接切本机实验路线
            if AccountStore.anisetteNodeURL != nil {
                confirmLocalNode = true
            }
            return
        }
        guard let url = URL(string: s), url.scheme == "https", url.host != nil else {
            nodeError = "节点 URL 不对：要 https 开头的完整地址。"
            return
        }
        nodeValidating = true
        defer { nodeValidating = false }
        guard await AnisetteDataManager.validateServer(url: url) else {
            nodeError = "节点验证失败：\(url.host ?? s) 连不上，未保存。关代理 MITM 后重试，或直接添加 ID 自动切线路。"
            return
        }
        do {
            let info = try await AnisetteDataManager.fetchRemoteServerInfo(url: url)
            AccountStore.anisetteNodeURL = url
            AccountStore.anisetteNodeInfo = .init(clientInfo: info.clientInfo, userAgent: info.userAgent)
            nodeText = url.absoluteString
        } catch {
            nodeError = "取节点自称失败，未保存：\(error.localizedDescription)"
        }
    }
}

/// 登录弹窗（sheet）：账号密码行、记住开关、验证线路菜单测速、
/// 底部「验证并登录」大按钮。记住开时自动填钥匙串里存的账号密码。
struct LoginSheetView: View {
    var initialEmail: String = ""
    @ObservedObject private var manager = AccountManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var remember = CredentialStore.rememberEnabled
    @State private var lineSpeed: [String: String] = [:]
    @State private var speedTesting = false
    @State private var selectedLine = AccountStore.anisetteNodeURL

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                List {
                    Section("Apple ID") {
                        HStack {
                            Image(systemName: "person.crop.circle").foregroundStyle(.secondary)
                            TextField("Apple ID 邮箱", text: $email)
                                .keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        HStack {
                            Image(systemName: "lock").foregroundStyle(.secondary)
                            SecureField("密码", text: $password)
                        }
                        Toggle("记住账号密码", isOn: $remember)
                            .onChange(of: remember) { _, on in
                                CredentialStore.rememberEnabled = on
                                if !on { password = "" }
                            }
                        if CredentialStore.load() != nil {
                            Button(role: .destructive) {
                                if CredentialStore.clear() {
                                    email = ""; password = ""
                                }
                            } label: { Label("清除已记住的账号密码", systemImage: "trash") }
                        }
                    }
                    Section {
                        Menu {
                            ForEach(AccountStore.anisetteLines, id: \.url) { line in
                                Button {
                                    selectedLine = line.url
                                    AccountStore.anisetteNodeURL = line.url
                                } label: {
                                    Label("\(line.name)\(lineSpeed[line.url.absoluteString].map { " · \($0)" } ?? "")",
                                          systemImage: selectedLine == line.url ? "checkmark.circle.fill" : "circle")
                                }
                            }
                        } label: {
                            HStack {
                                Label("验证线路", systemImage: "network")
                                Spacer()
                                Text(currentLineName).foregroundStyle(.secondary)
                                Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Button {
                            Task { await speedTestLines() }
                        } label: {
                            if speedTesting {
                                HStack { ProgressView(); Text("测速中…") }
                            } else {
                                Label("测速验证全部线路", systemImage: "gauge.with.dots.needle.50percent")
                            }
                        }
                        .disabled(speedTesting)
                    } footer: {
                        Text(remember ? "记住已开：账号密码只存本机钥匙串，下次自动填；关掉或点清除立即删。密码只发给苹果、不发给验证节点；节点能看到设备标识与登录时机。" : "记住已关：密码不保存，只在本次登录时发给苹果、不发给验证节点；节点能看到设备标识与登录时机。")
                    }
                }
                Button {
                    CredentialStore.rememberEnabled = remember
                    let e = email, p = password
                    dismiss()
                    Task { await manager.login(email: e, password: p) }
                } label: {
                    Text("验证并登录")
                        .font(.headline)
                        .foregroundStyle(SKPalette.onPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(SKPalette.primaryFill)
                .disabled(manager.isBusy || email.isEmpty || password.isEmpty)
                .padding()
            }
            .skListStyle()
            .navigationTitle("登录 Apple ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                AccountStore.ensureDefaultNodeVisible()
                selectedLine = AccountStore.anisetteNodeURL
                if !initialEmail.isEmpty {
                    email = initialEmail
                    // 只在记住的正是这个 ID 时才带出密码
                    if let saved = CredentialStore.load(),
                       saved.email == initialEmail {
                        password = saved.password
                    }
                } else if email.isEmpty, let saved = CredentialStore.load() {
                    email = saved.email; password = saved.password
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var currentLineName: String {
        guard let node = selectedLine else { return "本机生成（实验）" }
        return AccountStore.anisetteLines.first { $0.url == node }?.name ?? (node.host ?? "自定义")
    }

    private func speedTestLines() async {
        speedTesting = true; defer { speedTesting = false }
        for line in AccountStore.anisetteLines {
            let start = Date()
            do {
                _ = try await AnisetteDataManager.fetchRemoteServerInfo(url: line.url)
                lineSpeed[line.url.absoluteString] = "\(Int(Date().timeIntervalSince(start) * 1000)) ms"
            } catch {
                lineSpeed[line.url.absoluteString] = "连不上"
            }
        }
    }
}
