// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import Network
import Minimuxer
import DeviceGatewayAPI
import SideSign

/// 签名 + 安装引擎（主 App 真引擎，0.5.7 两阶段）：
/// 阶段 A 联网准备：检查材料 → 解包 → 申请描述文件（需联网，蜂窝即可，
/// 登录态失效静默重登）→ 签名 → 已签包缓存本地。
/// 阶段 B 发送安装：等回环通（连 Wi-Fi 或开飞行模式）自动经回环工具
/// 隧道发送安装。纯蜂窝回环不通、飞行没网申请不了描述文件，两阶段
/// 拆开解死结；连 Wi-Fi 时一气呵成不打断。缓存保留，中断可接着发送。
/// 续签 = 存档 IPA 解包 + 新描述文件重签 + 覆盖安装（同 Bundle ID 同团队保数据）。
/// 续签自己 = 复制自己当前 .app 包重签覆盖（数据容器不动）。
/// 签名身份：个人 Apple 账号（现申请描述文件）或自备证书
/// （p12+描述文件直签）。两阶段发送共用。
///
/// 单次签装/续签的明确结果：调用方按它报成功/等待/失败/正忙，
/// 不得再读共享 errorText 推断（忙时触发会把旧错误或等待态误报完成）。
enum SignTaskOutcome: Sendable, Equatable {
    case succeeded
    /// 阶段 A 已备好、等回环发送（不是完成、也不是失败）
    case waitingForLoopback(message: String)
    case failed(message: String)
    /// 已有任务在跑，本次未执行
    case busy(currentScope: String)

    var isSucceeded: Bool { self == .succeeded }
}

/// 批量续签三分结果（done/waiting/failed）+ 未处理名单。
struct BatchRenewOutcome: Sendable {
    var done: [String] = []
    var waiting: [String] = []
    var failed: [String] = []
    /// 失败后停止或记录已被移除而未处理的
    var skipped: [String] = []
    /// 非 nil = 触发时正忙，整批未执行
    var busyScope: String?

    mutating func record(_ outcome: SignTaskOutcome, name: String) {
        switch outcome {
        case .succeeded: done.append(name)
        case .waitingForLoopback: waiting.append(name)
        case .failed(let message): failed.append("\(name)（\(message)）")
        case .busy(let scope): busyScope = scope
        }
    }
}

enum SigningIdentity {
    case account(AccountStore.Record)
    case certificate(CertEntry)
    var isCertificate: Bool {
        if case .certificate = self { return true }
        return false
    }
}

@MainActor
final class SignInstallManager: ObservableObject {
    static let shared = SignInstallManager()

    struct StepItem: Identifiable {
        enum State { case pending, running, done, warning, failed }
        var id: String { title }
        var title: String
        var state: State = .pending
        var detail: String = ""
    }

    @Published private(set) var steps: [StepItem] = []
    @Published private(set) var isBusy = false
    @Published private(set) var statusText = ""
    @Published private(set) var errorText: String?
    @Published private(set) var lastInstalledBundleID: String?
    @Published private(set) var lastExportURL: URL?
    /// 阶段 A 已备好、等阶段 B 发送的已签包（缓存本地，重启还在）
    @Published private(set) var preparedPackages: [PreparedPackage] = []
    /// 正在等用户切 Wi-Fi/飞行模式让回环通（UI 显示切换提示+停下按钮）
    @Published private(set) var awaitingLoopbackSwitch = false

    /// 已签包缓存元数据：描述文件有效期内可直接发送，不用重新联网申请。
    struct PreparedPackage: Codable, Identifiable, Sendable {
        var bundleID: String
        var originalBundleID: String
        var name: String
        var version: String
        var accountID: String?
        var accountEmail: String?
        var certID: String?
        var teamID: String
        var profileExpiration: Date
        var preparedAt: Date
        var isSelf: Bool
        var appDirName: String
        var renameNote: String?
        var customize: CustomizeOptions?
        var cloneOf: String?
        var slotID: String?
        var id: String { bundleID }
        var isUsable: Bool { profileExpiration.timeIntervalSinceNow > 3600 }
    }

    /// 取消令牌（#5）：scope 代次 + 被取消的代次。点「先停下」记下
    /// 当前代次，等待/发送/安装前都核对；新任务代次递增，旧取消
    /// 不会误伤新任务，等待开始时也不再清掉先到的取消。
    private var scopeGeneration = 0
    private var cancelledGeneration: Int?
    private var cancelRequestedForCurrentScope: Bool {
        cancelledGeneration == scopeGeneration
    }
    /// refreshPrepared 后台扫描代次：扫描期间有 save/discard 就丢弃旧结果
    private var preparedRefreshGeneration = 0

    private init() {
        // 启动只同步读 meta（小文件）让首页立刻有缓存列表；
        // 过期包目录树后台删，不冻启动。
        let scan = Self.scanPrepared()
        preparedPackages = scan.metas
        for dir in scan.expiredDirs {
            SKFileOps.deleteInBackground(dir, renameFirst: true)
        }
    }

    /// 重活移后台（#1）：解包/拷贝/改包/注入/打包/删目录树都在
    /// detached 任务里跑，主线程只发布步骤状态。
    nonisolated static func offMain<T: Sendable>(
        _ work: @Sendable @escaping () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) { try work() }.value
    }

    // MARK: - 已签包缓存（阶段 A 产物）

    private nonisolated static var preparedRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PreparedPackages", isDirectory: true)
    }

    private static func preparedDir(bundleID: String) -> URL {
        // bundleID 可能来自磁盘 meta.json 或证书描述文件：含 ../ 的
        // 经 safeComponent 改哈希名，保存/丢弃删不到缓存目录外。
        preparedRoot.appendingPathComponent(
            SKFileOps.safeComponent(bundleID), isDirectory: true)
    }

    /// meta.appDirName 来自磁盘 JSON：必须是单段目录名，
    /// 含 / 或 .. 的视为缓存损坏，不拼路径。
    private nonisolated static func isSafeAppDirName(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && name != "." && name != ".."
    }

    /// 扫已签包缓存（只读 meta + 查 .app 存在），过期目录只收集不删，
    /// 删除由调用方后台做。nonisolated，可在后台跑。
    private nonisolated static func scanPrepared()
        -> (metas: [PreparedPackage], expiredDirs: [URL]) {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(
            at: preparedRoot, includingPropertiesForKeys: nil)) ?? []
        var found: [PreparedPackage] = []
        var expired: [URL] = []
        for dir in dirs {
            // 后台删除/暂存拷贝的目录不算缓存；超 1 小时的视为
            // 进程被杀留下的残留，收集起来后台清（正在拷贝/删除的
            // 不到 1 小时，不会误伤）
            if dir.lastPathComponent.hasPrefix(".sk-deleting-")
                || dir.lastPathComponent.hasPrefix(".sk-preparing-") {
                let modified = (try? dir.resourceValues(
                    forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
                if let modified, modified.timeIntervalSinceNow < -3600 {
                    expired.append(dir)
                }
                continue
            }
            let metaURL = dir.appendingPathComponent("meta.json")
            guard let data = try? Data(contentsOf: metaURL),
                  let meta = try? JSONDecoder().decode(PreparedPackage.self, from: data),
                  isSafeAppDirName(meta.appDirName)
            else { continue }
            if !meta.isUsable {
                expired.append(dir) // 描述文件已过期，缓存作废
                continue
            }
            guard fm.fileExists(atPath: dir.appendingPathComponent(meta.appDirName).path)
            else { continue }
            found.append(meta)
        }
        return (found.sorted { $0.preparedAt > $1.preparedAt }, expired)
    }

    /// 后台重扫缓存并发布；扫描期间发生 save/discard 则丢弃旧结果，
    /// 免得把刚存/刚删的包覆盖回去。过期目录树后台删。
    func refreshPrepared() {
        preparedRefreshGeneration += 1
        let generation = preparedRefreshGeneration
        Task.detached(priority: .utility) { [weak self] in
            let scan = Self.scanPrepared()
            for dir in scan.expiredDirs {
                SKFileOps.deleteInBackground(dir, renameFirst: true)
            }
            await MainActor.run {
                guard let self, self.preparedRefreshGeneration == generation
                else { return }
                self.preparedPackages = scan.metas
            }
        }
    }

    /// 阶段 A 收尾缓存已签包：整 .app 拷贝移后台，主线程只更新列表。
    private func savePrepared(appURL: URL, meta: PreparedPackage) async throws {
        let dir = Self.preparedDir(bundleID: meta.bundleID)
        guard SKFileOps.isPath(dir, inside: Self.preparedRoot),
              Self.isSafeAppDirName(meta.appDirName) else {
            throw InstallFlowError.message("已签包缓存路径不合规，已拒绝缓存。")
        }
        let metaData = try JSONEncoder().encode(meta)
        let root = Self.preparedRoot
        try await Self.offMain {
            let fm = FileManager.default
            // 先拷到同目录暂存区，成功再换入：拷贝失败旧缓存还在
            let staging = root.appendingPathComponent(
                ".sk-preparing-\(UUID().uuidString)", isDirectory: true)
            do {
                try fm.createDirectory(at: staging, withIntermediateDirectories: true)
                try fm.copyItem(at: appURL,
                                to: staging.appendingPathComponent(meta.appDirName))
                try metaData.write(to: staging.appendingPathComponent("meta.json"),
                                   options: .atomic)
            } catch {
                try? fm.removeItem(at: staging)
                throw error
            }
            // 旧缓存改名摘除后台删，暂存区改名就位（同卷 rename 快）
            if fm.fileExists(atPath: dir.path) {
                SKFileOps.deleteInBackground(dir, renameFirst: true)
            }
            try fm.moveItem(at: staging, to: dir)
        }
        preparedRefreshGeneration += 1
        preparedPackages.removeAll { $0.bundleID == meta.bundleID }
        preparedPackages.insert(meta, at: 0)
        SharedLog.add("签名", "阶段 A 完成：\(meta.name) 已签包已缓存（到期 \(meta.profileExpiration.formatted(date: .abbreviated, time: .shortened))），等回环通发送")
    }

    func discardPrepared(_ meta: PreparedPackage) {
        // 先同步摘除登记（批量续签靠列表判 waiting/done），
        // 目录树改名后后台删，不冻主线程。
        preparedRefreshGeneration += 1
        preparedPackages.removeAll { $0.bundleID == meta.bundleID }
        let dir = Self.preparedDir(bundleID: meta.bundleID)
        if SKFileOps.isPath(dir, inside: Self.preparedRoot) {
            SKFileOps.deleteInBackground(dir, renameFirst: true)
        }
        SharedLog.add("签名", "已丢弃 \(meta.name) 的已签包缓存")
    }

    /// 等回环时用户点「先停下」：记下当前任务代次，等待/发送/安装前
    /// 核对到就停。已签包缓存保留，稍后首页接着发送。
    func cancelWaiting() { cancelledGeneration = scopeGeneration }

    /// 一次停下只停当前这个 App 的等待：waiting 结果处理完就消费掉，
    /// 批量续签里下一个 App 照常等回环，不被上一次停下连带。
    private func consumeCancellation() {
        if cancelledGeneration == scopeGeneration {
            cancelledGeneration = nil
        }
    }

    /// 任务范围互斥：入口同步占位，单续签/全部续签/签装同一时间
    /// 只跑一个范围。修复真机问题「点续签自己连带签了 Clawket」：
    /// 首页旧结构把所有行包在一个 List 单元格里、按钮未设
    /// borderless，点一个会触发同格其它按钮；首页已改结构，
    /// 这里再加范围锁兜底，单续签绝不连带其它 App。
    private var activeScope: String?

    private func beginScope(_ scope: String) -> Bool {
        guard !isBusy, activeScope == nil else {
            SharedLog.add("签名", "忽略重复触发：当前正在执行「\(activeScope ?? "未知任务")」，本次「\(scope)」未执行。")
            return false
        }
        scopeGeneration += 1
        activeScope = scope
        isBusy = true
        SharedLog.add("签名", "开始范围：\(scope)")
        return true
    }

    /// 忙时明确结果（#3）：不碰共享 errorText/statusText，
    /// 免得覆盖正在跑的任务状态或把旧错误报成本次结果。
    private func busyOutcome() -> SignTaskOutcome {
        .busy(currentScope: activeScope ?? "未知任务")
    }

    private func endScope() {
        if let scope = activeScope {
            SharedLog.add("签名", "结束范围：\(scope)")
        }
        activeScope = nil
        isBusy = false
    }

    private func setStep(_ title: String, _ state: StepItem.State, detail: String = "") {
        if let i = steps.firstIndex(where: { $0.title == title }) {
            steps[i].state = state
            if !detail.isEmpty { steps[i].detail = detail }
        }
        if state == .running {
            TaskQueueStore.shared.updateActiveSignDetail(
                detail.isEmpty ? title : "\(title)：\(detail)")
        }
    }

    // MARK: - 签新 IPA

    @discardableResult
    func signAndInstall(ipaURL: URL, info: IPAInfoResult, account: AccountStore.Record,
                        customize: CustomizeOptions = CustomizeOptions(),
                        exportOnly: Bool = false) async -> SignTaskOutcome {
        await signNew(ipaURL: ipaURL, info: info, identity: .account(account),
                      customize: customize, exportOnly: exportOnly)
    }

    /// 证书模式签新 IPA（导入页/软件源/下载中心共用）。
    @discardableResult
    func signAndInstallCert(ipaURL: URL, info: IPAInfoResult, cert: CertEntry,
                            customize: CustomizeOptions = CustomizeOptions(),
                            exportOnly: Bool = false) async -> SignTaskOutcome {
        await signNew(ipaURL: ipaURL, info: info, identity: .certificate(cert),
                      customize: customize, exportOnly: exportOnly)
    }

    private func signNew(ipaURL: URL, info: IPAInfoResult, identity: SigningIdentity,
                         customize: CustomizeOptions, exportOnly: Bool,
                         cloneOf: String? = nil, slotID: String? = nil,
                         kindLabel: String? = nil) async -> SignTaskOutcome {
        guard beginScope("\(kindLabel ?? "签装") \(info.appName)（单个）") else {
            return busyOutcome()
        }
        defer { endScope() }
        // 原始 Bundle ID 来自 IPA Info.plist、此前未校验就拼存档路径：
        // 入口用与手填定制 ID 同一套规则校验，含 ../ 等非法字符直接拒，
        // 不给恶意 IPA 覆盖沙盒其它 .ipa 的机会。
        guard CustomizeEngine.validBundleID(info.bundleID) else {
            let message = "这个 IPA 的 Bundle ID「\(info.bundleID)」不合规（只能是字母、数字、连字符和点分隔，如 com.example.app），已拒绝签装。包可能被改过，换个来源重新下载再试。"
            errorText = message
            SharedLog.add("签名", "拒绝签装 \(info.appName)：原始 Bundle ID 不合规「\(info.bundleID)」")
            return .failed(message: message)
        }
        // 定制了 Bundle ID 就按定制装（副本/改 ID）；没定制复用
        // 之前改过名的 ID 覆盖安装保数据
        var knownFinal = customize.customBundleID.isEmpty
            ? SignedAppsStore.shared.record(originalBundleID: info.bundleID)?.bundleID
            : customize.customBundleID
        // 防关联标识保护：新包（无已有记录）Bundle ID 加随机后缀与原版隔离；
        // 已有记录续签复用原 ID 保数据，不每次换。
        if customize.antiAssociation == true, customize.customBundleID.isEmpty,
           SignedAppsStore.shared.record(originalBundleID: info.bundleID) == nil {
            knownFinal = "\(info.bundleID).sk\(Self.randomSuffix())"
            SharedLog.add("改包", "防关联标识保护：Bundle ID 改为 \(knownFinal ?? "")")
        }
        // 主动开始签装：清删除墓碑（删完又重签应正常建记录）。
        // 必须在任何 await 之前清：存档/解析期间用户删记录立的墓碑
        // 要留到完成回调尊重，不能被任务中途清掉（#6）。
        SignedAppsStore.shared.clearTombstones(
            bundleIDs: [info.bundleID, knownFinal].compactMap { $0 })
        do {
            let scoped = ipaURL.startAccessingSecurityScopedResource()
            defer { if scoped { ipaURL.stopAccessingSecurityScopedResource() } }
            // 存档拷贝可能上 GB，移后台；安全作用域在拷贝完成前保持
            let bundleID = info.bundleID
            try await Self.offMain {
                try SignedAppsStore.storeIPA(from: ipaURL, bundleID: bundleID)
            }
        } catch {
            let message = "存档 IPA 失败：\(error.localizedDescription)。换个位置重新导入再试。"
            errorText = message
            return .failed(message: message)
        }
        return await run(originalBundleID: info.bundleID, knownFinalBundleID: knownFinal,
                  name: customize.customName.isEmpty ? info.appName : customize.customName,
                  version: customize.customVersion.isEmpty ? info.version : customize.customVersion,
                  build: customize.customBuild.isEmpty ? info.build : customize.customBuild,
                  extensions: info.extensions, identity: identity, isSelf: false,
                  customize: customize, exportOnly: exportOnly,
                  cloneOf: cloneOf, slotID: slotID, kindLabel: kindLabel,
                  strictFinalID: cloneOf != nil || slotID != nil) {
            try Self.unpackIPA(at: SignedAppsStore.storedIPAURL(bundleID: info.bundleID))
        }
    }

    // MARK: - 续签已签 App

    /// 单续签：只签目标一个，绝不连带列表里其它 App。
    @discardableResult
    func renew(_ app: SignedAppRecord) async -> SignTaskOutcome {
        guard beginScope("单续签 \(app.name)") else { return busyOutcome() }
        defer { endScope() }
        SignedAppsStore.shared.clearTombstones(
            bundleIDs: [app.bundleID, app.originalBundleID].compactMap { $0 })
        return await renewOne(app)
    }

    /// 续签尊重当前签名方式：证书模式用当前证书重签，个人账号
    /// 模式用绑定/默认 ID。换签名团队覆盖装可能被系统拒绝，
    /// 签前在日志与状态里说明，不静默换团队。
    private func renewOne(_ app: SignedAppRecord,
                          kindLabel: String? = nil) async -> SignTaskOutcome {
        if SignModeStore.isCertificate {
            guard let cert = CertStore.shared.current else {
                let message = "当前是自备证书模式，但证书库还是空的。去「签名身份」页导入一套 p12 + 描述文件，或切回个人 Apple 账号模式再续签。"
                errorText = message
                return .failed(message: message)
            }
            return await renewWithCert(app, cert: cert, kindLabel: kindLabel)
        }
        if app.isSelf {
            return await renewSelfInternal()
        }
        let account = app.accountID.flatMap { AccountStore.record(id: $0) }
            ?? SKPrefs.defaultAccountID.flatMap { AccountStore.record(id: $0) }
            ?? AccountStore.primary
        guard let account else {
            let message = app.certID != nil
                ? "「\(app.name)」当初是证书签的，当前是个人 Apple 账号模式，但账号池还是空的。添加一个 Apple ID 再续签（换团队覆盖装可能被拒、需删旧 App），或切回自备证书模式用原证书续。"
                : "「\(app.name)」绑定的 ID 已不在账号池。重新添加当初签它的 ID 再续签（换 ID 覆盖装会被系统拒绝、数据保不住）。"
            errorText = message
            return .failed(message: message)
        }
        if app.certID != nil {
            SharedLog.add("签名", "「\(app.name)」由证书签切换为个人 Apple 账号续签，换团队覆盖装可能被系统拒绝")
        }
        // 阶段 A 已备好的已签包直接接着发送，不重新联网申请描述文件
        if let meta = preparedPackages.first(where: {
            $0.bundleID == app.bundleID && $0.isUsable && $0.certID == nil
        }) {
            return await sendPreparedInternal(meta)
        }
        let originalID = app.originalBundleID ?? app.bundleID
        let ipa = SignedAppsStore.storedIPAURL(bundleID: originalID)
        guard FileManager.default.fileExists(atPath: ipa.path) else {
            let message = "找不到「\(app.name)」的存档 IPA。去导入页重新导入原 IPA 签一次，之后就能续签。"
            errorText = message
            return .failed(message: message)
        }
        let info = try? await IPAParser.parseInBackground(url: ipa)
        return await run(originalBundleID: originalID, knownFinalBundleID: app.bundleID,
                  name: app.name, version: info?.version ?? app.version,
                  build: info?.build ?? "",
                  extensions: info?.extensions ?? [],
                  identity: .account(account), isSelf: false,
                  customize: app.customize ?? CustomizeOptions(),
                  cloneOf: app.cloneOf, slotID: app.slotID,
                  kindLabel: kindLabel ?? (app.isClone ? "续签副本" : nil)) {
            try Self.unpackIPA(at: ipa)
        }
    }

    /// 用指定证书重签一个已签 App（证书模式续签/换证批量共用）。
    /// 不走已签包缓存捷径：缓存可能是旧身份签的，换证必须真重签。
    private func renewWithCert(_ app: SignedAppRecord, cert: CertEntry,
                               kindLabel: String? = nil) async -> SignTaskOutcome {
        if app.isSelf {
            return await renewSelfWithCert(cert)
        }
        let originalID = app.originalBundleID ?? app.bundleID
        let ipa = SignedAppsStore.storedIPAURL(bundleID: originalID)
        guard FileManager.default.fileExists(atPath: ipa.path) else {
            let message = "找不到「\(app.name)」的存档 IPA，无法换证重签。去导入页重新导入原 IPA 用证书签一次。"
            errorText = message
            return .failed(message: message)
        }
        if let teamID = app.teamID, teamID != cert.teamID {
            SharedLog.add("签名", "「\(app.name)」换证重签：团队 \(teamID) → \(cert.teamID)，覆盖装可能被系统拒绝（需删旧 App 时数据会没）")
        }
        let info = try? await IPAParser.parseInBackground(url: ipa)
        return await run(originalBundleID: originalID, knownFinalBundleID: app.bundleID,
                  name: app.name, version: info?.version ?? app.version,
                  build: info?.build ?? "",
                  extensions: info?.extensions ?? [],
                  identity: .certificate(cert), isSelf: false,
                  customize: app.customize ?? CustomizeOptions(),
                  cloneOf: app.cloneOf, slotID: app.slotID,
                  kindLabel: kindLabel ?? (app.isClone ? "续签副本" : nil)) {
            try Self.unpackIPA(at: ipa)
        }
    }

    /// 换证批量重签：逐个进处理队列（每个 App 一条签装任务），
    /// 失败不中断其余，最后汇总。自己排最后（覆盖装可能杀进程）。
    @discardableResult
    func batchResign(cert: CertEntry,
                     apps: [SignedAppRecord]) async -> BatchRenewOutcome {
        guard beginScope("换证批量重签（\(apps.count) 个）") else {
            return BatchRenewOutcome(busyScope: activeScope ?? "未知任务")
        }
        defer { endScope() }
        let ordered = apps.sorted { !$0.isSelf && $1.isSelf }
        SharedLog.add("签名", "换证批量重签名单（\(ordered.count) 个，证书「\(cert.name)」）：\(ordered.map(\.name).joined(separator: "、"))")
        SignedAppsStore.shared.clearTombstones(
            bundleIDs: ordered.flatMap { [$0.bundleID, $0.originalBundleID].compactMap { $0 } })
        var outcome = BatchRenewOutcome()
        for app in ordered {
            // 批量进行中记录被移除：跳过，不把已删的 App 签回来
            if !app.isSelf,
               SignedAppsStore.shared.record(bundleID: app.bundleID) == nil {
                outcome.skipped.append(app.name)
                SharedLog.add("签名", "换证批量重签「\(app.name)」记录已被移除，跳过。")
                continue
            }
            errorText = nil
            // 旧身份的已签包缓存作废，避免误判等待/误发旧包
            if let stale = preparedPackages.first(where: { $0.bundleID == app.bundleID }) {
                discardPrepared(stale)
            }
            let result = await renewWithCert(app, cert: cert)
            outcome.record(result, name: app.name)
            if case .failed(let error) = result {
                SharedLog.add("签名", "换证批量重签「\(app.name)」失败，继续其余：\(error)")
            }
        }
        let done = outcome.done
        let waiting = outcome.waiting
        let failed = outcome.failed
        var summary = "换证批量重签完成：成功 \(done.count) 个"
        if !outcome.skipped.isEmpty {
            summary += "，记录已被移除跳过 \(outcome.skipped.count) 个（\(outcome.skipped.joined(separator: "、"))）"
        }
        if !waiting.isEmpty {
            summary += "，已签好等发送 \(waiting.count) 个（\(waiting.joined(separator: "、"))，连 Wi-Fi 或开飞行模式后回首页继续发送）"
        }
        if !failed.isEmpty {
            summary += "，失败 \(failed.count) 个：\(failed.joined(separator: "；"))"
        }
        summary += "。细状态看处理队列。"
        statusText = summary
        errorText = failed.isEmpty ? nil : summary
        SharedLog.add("签名", summary)
        return outcome
    }

    // MARK: - 副本 / 槽位（0.6.8 批次4）

    /// 当前签名方式下解析身份：证书模式用当前证书；账号模式优先
    /// 指定账号，其次默认账号、主 ID。解析不了返回中文原因。
    private func currentIdentity(preferredAccountID: String?)
        -> (identity: SigningIdentity?, error: String?) {
        if SignModeStore.isCertificate {
            guard let cert = CertStore.shared.current else {
                return (nil, "当前是自备证书模式，但证书库还是空的。去「签名身份」页导入一套 p12 + 描述文件，或切回个人 Apple 账号模式再试。")
            }
            return (.certificate(cert), nil)
        }
        let account = preferredAccountID.flatMap { AccountStore.record(id: $0) }
            ?? SKPrefs.defaultAccountID.flatMap { AccountStore.record(id: $0) }
            ?? AccountStore.primary
        guard let account else {
            return (nil, "账号池还是空的。先去账号池添加 Apple ID，或切到自备证书模式导入证书再试。")
        }
        return (.account(account), nil)
    }

    /// 建多开副本：用来源 App 的存档原包，改 Bundle ID 后缀+改名
    /// （+可选换图标）独立签装到桌面。不同 Bundle ID = 系统独立
    /// 数据容器与钥匙串组，真隔离；占 1 个桌面名额、吃 App ID 额度。
    /// 任务进处理队列（kind=建副本），两阶段发送不变。
    @discardableResult
    func createClone(source: SignedAppRecord,
                     customize: CustomizeOptions) async -> SignTaskOutcome {
        // 忙时直接明确返回，不先白解析一遍存档包
        guard !isBusy, activeScope == nil else { return busyOutcome() }
        let originalID = source.originalBundleID ?? source.bundleID
        let ipa = SignedAppsStore.storedIPAURL(bundleID: originalID)
        guard FileManager.default.fileExists(atPath: ipa.path),
              let info = try? await IPAParser.parseInBackground(url: ipa) else {
            let message = "找不到「\(source.name)」的存档原包，建不了副本。去导入页重新导入原 IPA 签一次，之后就能建副本。"
            errorText = message
            return .failed(message: message)
        }
        let (identity, identityError) = currentIdentity(
            preferredAccountID: source.accountID)
        guard let identity else {
            errorText = identityError
            return .failed(message: identityError ?? "签名身份不可用。")
        }
        SharedLog.add("副本", "建副本：\(source.name)（\(source.bundleID)）→ \(customize.customBundleID)，名额与 App ID 额度提示已在界面说明")
        return await signNew(ipaURL: ipa, info: info, identity: identity,
                             customize: customize, exportOnly: false,
                             cloneOf: source.bundleID, kindLabel: "建副本")
    }

    /// 把新应用签进固定槽位 ID：覆盖替换槽位里原来的 App，
    /// 不新增桌面名额、复用已注册 App ID。新应用继承槽位数据
    /// 容器，数据不兼容风险由界面替换前警告并确认。
    @discardableResult
    func signIntoSlot(slot: SlotRecord, ipaURL: URL, info: IPAInfoResult,
                      customize: CustomizeOptions) async -> SignTaskOutcome {
        let (identity, identityError) = currentIdentity(
            preferredAccountID: nil)
        guard let identity else {
            errorText = identityError
            return .failed(message: identityError ?? "签名身份不可用。")
        }
        var options = customize
        options.customBundleID = slot.bundleID
        SharedLog.add("槽位", "槽位「\(slot.label)」(\(slot.bundleID)) 换绑为 \(info.appName)（原 \(info.bundleID)），继承槽位数据容器")
        return await signNew(ipaURL: ipaURL, info: info, identity: identity,
                             customize: options, exportOnly: false,
                             slotID: slot.id, kindLabel: "槽位换绑")
    }

    /// 快照回滚：原包已由 SnapshotStore 恢复回存档位置，这里按
    /// 快照记录（名称/版本/定制/副本槽位归属）重签装覆盖桌面 App。
    /// 数据容器保留（同 ID 同团队），旧版读新版数据的不兼容风险
    /// 由界面回滚前警告。任务进处理队列（kind=快照回滚）。
    @discardableResult
    func rollbackSnapshot(_ snapshot: SnapshotRecord) async -> SignTaskOutcome {
        guard beginScope("快照回滚 \(snapshot.name)") else { return busyOutcome() }
        defer { endScope() }
        SignedAppsStore.shared.clearTombstones(
            bundleIDs: [snapshot.record.bundleID,
                        snapshot.record.originalBundleID].compactMap { $0 })
        var target = snapshot.record
        // 到期以当前记录为准（回滚重签成功后刷新），避免失败时
        // 把已过期快照到期写回记录误报。
        if let current = SignedAppsStore.shared.record(
            bundleID: target.bundleID) {
            target.profileExpiration = current.profileExpiration
            target.accountID = current.accountID ?? target.accountID
            target.accountEmail = current.accountEmail ?? target.accountEmail
            target.certID = current.certID ?? target.certID
            target.teamID = current.teamID ?? target.teamID
        }
        // 旧版本已签包缓存作废：否则续签捷径会把等发送的新版包
        // 发出去，回滚等于没回。
        if let stale = preparedPackages.first(
            where: { $0.bundleID == target.bundleID }) {
            discardPrepared(stale)
        }
        SharedLog.add("快照", "回滚「\(snapshot.name)」到快照版本 \(snapshot.version)（\(snapshot.createdAt.formatted(date: .abbreviated, time: .shortened)) 拍的），重签装覆盖")
        let outcome = await renewOne(target, kindLabel: "快照回滚")
        if outcome.isSucceeded, statusText.contains("已装到桌面") {
            statusText = "已回滚到快照版本 \(snapshot.version) 并装到桌面。数据容器保留，旧版读新版数据若闪退，先给当前数据想办法再处理（快照不含容器数据）。"
        }
        return outcome
    }

    // MARK: - 续签自己

    @discardableResult
    func renewSelf() async -> SignTaskOutcome {
        guard beginScope("单续签 续签管家（自己）") else { return busyOutcome() }
        defer { endScope() }
        return await renewSelfInternal()
    }

    private func renewSelfInternal() async -> SignTaskOutcome {
        if SignModeStore.isCertificate {
            guard let cert = CertStore.shared.current else {
                let message = "当前是自备证书模式，但证书库还是空的。去「签名身份」页导入一套 p12 + 描述文件，或切回个人 Apple 账号模式再续签自己。"
                errorText = message
                return .failed(message: message)
            }
            return await renewSelfWithCert(cert)
        }
        // 自己绑定的账号：记录里绑定的优先；没有则按包内团队匹配账号池；
        // 再没有用主 ID（首次自续签后绑定写回记录）。
        let store = SignedAppsStore.shared
        let selfRecord = store.record(bundleID: AccountManager.mainBundleID)
        let accounts = AccountStore.loadAll()
        let account = selfRecord?.accountID.flatMap { AccountStore.record(id: $0) }
            ?? accounts.first { $0.teamID != nil && $0.teamID == selfRecord?.teamID }
            ?? AccountStore.primary
        guard let account else {
            let message = "账号池还是空的。先去账号池添加当初签装续签管家的那个 ID，再回来续签自己。"
            errorText = message
            return .failed(message: message)
        }
        let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        if let meta = preparedPackages.first(where: {
            $0.isSelf && $0.isUsable && $0.version == currentVersion
        }) {
            return await sendPreparedInternal(meta)
        }
        if let teamID = selfRecord?.teamID, let accountTeam = account.teamID, teamID != accountTeam {
            let message = "选中的 ID 团队与续签管家当前签名团队不一致，换团队覆盖装会被系统拒绝。请添加当初签装它的 ID（团队 \(teamID)）再续签自己。"
            errorText = message
            return .failed(message: message)
        }
        return await run(originalBundleID: AccountManager.mainBundleID,
                  knownFinalBundleID: AccountManager.mainBundleID,
                  name: "续签管家（自己）",
                  version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
                  extensions: [], identity: .account(account), isSelf: true) {
            try Self.copyOwnBundle()
        }
    }

    /// 证书模式续签自己：描述文件必须覆盖续签管家自己的 Bundle ID
    /// （精确对不上不能改名，改了就不是续签管家了，签前直接说明）。
    private func renewSelfWithCert(_ cert: CertEntry) async -> SignTaskOutcome {
        let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        if let meta = preparedPackages.first(where: {
            $0.isSelf && $0.isUsable && $0.version == currentVersion
                && $0.certID == cert.id
        }) {
            return await sendPreparedInternal(meta)
        }
        if !cert.covers(bundleID: AccountManager.mainBundleID) {
            let message = "证书「\(cert.name)」的描述文件覆盖不了续签管家自己的 Bundle ID（\(AccountManager.mainBundleID)），描述文件是 \(cert.bundleRuleText)。续签自己不能改 Bundle ID：换一张通配或精确覆盖它的证书，或切回个人 Apple 账号模式续签自己。"
            errorText = message
            return .failed(message: message)
        }
        return await run(originalBundleID: AccountManager.mainBundleID,
                  knownFinalBundleID: AccountManager.mainBundleID,
                  name: "续签管家（自己）",
                  version: currentVersion,
                  extensions: [], identity: .certificate(cert), isSelf: true) {
            try Self.copyOwnBundle()
        }
    }

    /// 全部续签：快照名单逐个签，自己排最后（覆盖安装自己可能
    /// 杀进程，排前面会中断后面还没续的 App）。
    @discardableResult
    func renewAll() async -> BatchRenewOutcome {
        guard beginScope("全部续签") else {
            return BatchRenewOutcome(busyScope: activeScope ?? "未知任务")
        }
        defer { endScope() }
        let apps = SignedAppsStore.shared.sortedByExpiry
            .sorted { !$0.isSelf && $1.isSelf }
        SharedLog.add("签名", "全部续签名单（\(apps.count) 个）：\(apps.map(\.name).joined(separator: "、"))")
        SignedAppsStore.shared.clearTombstones(
            bundleIDs: apps.flatMap { [$0.bundleID, $0.originalBundleID].compactMap { $0 } })
        var outcome = BatchRenewOutcome()
        for (index, app) in apps.enumerated() {
            // 批量进行中记录被移除：跳过，不把已删的 App 签回来
            if !app.isSelf,
               SignedAppsStore.shared.record(bundleID: app.bundleID) == nil {
                outcome.skipped.append(app.name)
                SharedLog.add("签名", "全部续签「\(app.name)」记录已被移除，跳过。")
                continue
            }
            let result = await renewOne(app)
            outcome.record(result, name: app.name)
            if case .failed = result {
                // 保持原行为：失败后停批（多半是网络/账号问题，
                // 继续逐个试只会白烧 App ID 额度），后面名单如实记 skipped
                outcome.skipped.append(contentsOf: apps[(index + 1)...].map(\.name))
                SharedLog.add("签名", "全部续签在「\(app.name)」失败后停止，后面的未续。")
                break
            }
        }
        return outcome
    }

    /// 72 小时内到期的 App（自动续签尝试窗口，GPT 6.3 梯度）。
    static var dueApps: [SignedAppRecord] {
        SignedAppsStore.shared.sortedByExpiry.filter {
            $0.profileExpiration.timeIntervalSinceNow < 72 * 3600
        }
    }

    /// 只续临期（72h 内）的 App，供快捷指令自动化用：没临期的直接跳过，
    /// 不为续签而频繁开隧道。返回三分结果：等回环发送的只记 waiting，
    /// 不计入完成（#4，快捷指令不再误报全部完成）。
    @discardableResult
    func renewDue() async -> BatchRenewOutcome {
        guard beginScope("续签临期") else {
            return BatchRenewOutcome(busyScope: activeScope ?? "未知任务")
        }
        defer { endScope() }
        let apps = Self.dueApps.sorted { !$0.isSelf && $1.isSelf }
        SharedLog.add("签名", "续签临期名单（\(apps.count) 个）：\(apps.map(\.name).joined(separator: "、"))")
        SignedAppsStore.shared.clearTombstones(
            bundleIDs: apps.flatMap { [$0.bundleID, $0.originalBundleID].compactMap { $0 } })
        var outcome = BatchRenewOutcome()
        for (index, app) in apps.enumerated() {
            if !app.isSelf,
               SignedAppsStore.shared.record(bundleID: app.bundleID) == nil {
                outcome.skipped.append(app.name)
                SharedLog.add("签名", "续签临期「\(app.name)」记录已被移除，跳过。")
                continue
            }
            let result = await renewOne(app)
            outcome.record(result, name: app.name)
            if case .failed = result {
                outcome.skipped.append(contentsOf: apps[(index + 1)...].map(\.name))
                break
            }
        }
        return outcome
    }

    // MARK: - 检测已卸载（尽力而为）

    /// 经回环通道 AFC 探针逐个已签 App：容器能列目录=还在；
    /// 探针失败只标注「可能已卸载」（App 未开文件共享也会失败），
    /// 不自动删记录。通道没通时如实返回提示、不改任何标注。
    @discardableResult
    func checkUninstalled() async -> String {
        guard beginScope("检测已卸载") else { return "正忙，稍后再检测。" }
        defer { endScope() }
        guard await LoopbackProbe.probe(port: TunnelConstants.lockdowndPort, timeout: 3) == .connected else {
            let msg = "回环通道没通，无法检测已卸载。先开回环工具，再回来检测；也可以直接左滑或长按记录移除。"
            SharedLog.add("已签列表", msg)
            return msg
        }
        do {
            _ = try await PairingManager.shared.currentDevice()
        } catch {
            let msg = "配对通道没通，无法检测已卸载：\(Self.chineseError(error))"
            SharedLog.add("已签列表", msg)
            return msg
        }
        var missing: [String] = []
        for app in SignedAppsStore.shared.records where !app.isSelf {
            do {
                _ = try await Minimuxer.shared.gateway.afcListDirectory(
                    bundleId: app.bundleID, path: "/")
                SignedAppsStore.shared.setMaybeUninstalled(bundleID: app.bundleID, false)
            } catch {
                SignedAppsStore.shared.setMaybeUninstalled(bundleID: app.bundleID, true)
                missing.append(app.name)
                SharedLog.add("已签列表", "「\(app.name)」AFC 探针失败，标注可能已卸载（也可能是未开文件共享）：\(String(describing: error))")
            }
        }
        let msg = missing.isEmpty
            ? "检测完成：已签 App 都还在（AFC 探针均通）。"
            : "检测完成：\(missing.joined(separator: "、")) 可能已卸载，已标注。确认不在桌面后左滑或长按移除记录。"
        SharedLog.add("已签列表", msg)
        return msg
    }

    // MARK: - 仅刷新描述文件（探针，未真机验证）

    /// 探针：同证书/App ID 只换新描述文件、不重签不重装（SideStore #1405 先例）。
    /// 经 misagent installProvisioningProfile 装新 profile，理论上延长有效期、
    /// 省 IPA 传输与自更新中断。未真机验证：装成功不等于过期后能启动，
    /// 验收须跨过原到期时间确认。失败自动回退提示走完整续签，不误报成功。
    @discardableResult
    func refreshProfileOnly(_ app: SignedAppRecord) async -> SignTaskOutcome {
        guard beginScope("仅刷新描述文件 \(app.name)（单个）") else {
            return busyOutcome()
        }
        defer { endScope() }
        if SignModeStore.isCertificate || app.certID != nil {
            let message = "证书模式的描述文件是你导入的文件，苹果不会在线刷新。描述文件快到期时，重新生成一份 .mobileprovision 导入证书库，再点续签重签。"
            errorText = message
            return .failed(message: message)
        }
        guard let accountID = app.accountID,
              let account = AccountStore.record(id: accountID) else {
            let message = "「\(app.name)」绑定的 ID 已不在账号池，无法仅刷新描述文件。"
            errorText = message
            return .failed(message: message)
        }
        errorText = nil
        steps = ["检查材料", "申请描述文件", "安装描述文件（探针）"].map { StepItem(title: $0) }
        let taskID = RenewalTaskStore.begin(bundleID: app.bundleID, name: app.name,
                                            kind: "仅刷新描述文件（探针）")
        do {
            setStep("检查材料", .running)
            _ = try await PairingManager.shared.currentDevice()
            setStep("检查材料", .done)
            setStep("申请描述文件", .running)
            let profile = try await AccountManager.shared.profile(
                bundleID: app.bundleID, name: app.name, record: account)
            setStep("申请描述文件", .done,
                    detail: "新到期 \(profile.expirationDate.formatted(date: .abbreviated, time: .shortened))")
            setStep("安装描述文件（探针）", .running)
            try await Minimuxer.shared.gateway.installProvisioningProfile(profile: profile.data)
            setStep("安装描述文件（探针）", .done, detail: "已装入（未真机验证过期后可启动）")
            var updated = app
            updated.profileExpiration = profile.expirationDate
            updated.signedAt = Date()
            SignedAppsStore.shared.upsert(updated, respectingTombstone: true)
            statusText = "「\(app.name)」描述文件已刷新（探针），新到期 \(profile.expirationDate.formatted(date: .abbreviated, time: .shortened))。未真机验证：跨过原到期时间后能打开才算真续上。"
            SharedLog.add("签名", "\(app.name) 仅刷新描述文件完成（探针，未验证）")
            RenewalTaskStore.finish(id: taskID, succeeded: true, detail: statusText)
            return .succeeded
        } catch {
            let message = Self.chineseError(error)
            errorText = "仅刷新描述文件失败：\(message) 请改走完整续签。"
            for step in steps where step.state == .running { setStep(step.title, .failed) }
            SharedLog.add("签名", "仅刷新描述文件失败：\(message)")
            RenewalTaskStore.finish(id: taskID, succeeded: false, detail: message)
            return .failed(message: errorText ?? message)
        }
    }

    // MARK: - 主流程

    /// Bundle ID 策略（0.2.1 定）：先原样申请、冲突（9401）才改名。
    /// 默认就加团队后缀虽能避开冲突，但改 ID = 换数据容器、断 URL
    /// 跳转/Universal Link、与桌面原版 App 变成两个 App，代价对所有
    /// IPA 一刀切不划算；原样能注册的（自有/小众 ID）保持原样最好。
    /// 冲突时加团队 ID 后缀（确定性，续签可复现，SideStore 同款），
    /// 再冲突加随机短串。改后 ID 写进记录，续签复用、覆盖保数据。
    private func run(originalBundleID: String, knownFinalBundleID: String?,
                     name: String, version: String, build: String = "",
                     extensions inputExtensions: [IPAExtensionInfo], identity: SigningIdentity,
                     isSelf: Bool, customize: CustomizeOptions = CustomizeOptions(),
                     exportOnly: Bool = false,
                     cloneOf: String? = nil, slotID: String? = nil,
                     kindLabel: String? = nil, strictFinalID: Bool = false,
                     prepareApp: @Sendable @escaping () throws -> URL)
        async -> SignTaskOutcome {
        // isBusy/activeScope 由入口 beginScope 同步占位，本函数不重复管
        // 副本/槽位续签同样固定 ID：冲突/精确证书对不上时报错，不静默换 ID
        let strictFinalID = strictFinalID || cloneOf != nil || slotID != nil
        errorText = nil
        lastInstalledBundleID = nil
        let profileStep = identity.isCertificate ? "校验描述文件" : "申请描述文件"
        steps = (exportOnly
            ? ["检查材料", "解包", profileStep, "签名", "导出已签 IPA"]
            : ["检查材料", "解包", profileStep, "签名", "等待回环通道", "经回环通道发送", "安装到桌面"])
            .map { StepItem(title: $0) }
        lastExportURL = nil
        let taskID = RenewalTaskStore.begin(
            bundleID: knownFinalBundleID ?? originalBundleID, name: name,
            kind: (kindLabel ?? (exportOnly ? "导出已签 IPA" : (isSelf ? "续签自己" : "签装/续签")))
                + (identity.isCertificate ? "（证书）" : ""))
        // 续签自己核验基线：旧到期 + 当前版本，失败/未刷新时日志可对照
        let selfOldExpiry = isSelf ? SignedAppsStore.embeddedProfileExpiration() : nil
        if isSelf {
            SharedLog.add("续签自己", "开始：当前版本 \(version)，包内旧到期 \(selfOldExpiry?.formatted(date: .abbreviated, time: .standard) ?? "读不到")。")
        }

        do {
            // 1. 材料：账号模式取账号池 p12；证书模式取证书库
            // 钥匙串材料 + 导入的描述文件（不联网申请）。
            setStep("检查材料", .running)
            let keyStore: KeyStore
            let team: Team
            let teamID: String
            var accountRecord: AccountStore.Record?
            var certEntry: CertEntry?
            var certProfile: ProvisioningProfile?
            switch identity {
            case .account(let account):
                accountRecord = account
                guard let p12 = account.certP12 else {
                    throw InstallFlowError.message("「\(AccountStore.maskedEmail(account.email))」缺证书私钥，重新登录这个 ID。")
                }
                guard let tid = account.teamID else {
                    throw InstallFlowError.message("「\(AccountStore.maskedEmail(account.email))」缺团队信息，重新登录这个 ID。")
                }
                teamID = tid
                keyStore = try KeyStore(p12Data: p12)
                team = Team(identifier: tid, name: account.teamName ?? "",
                            type: TeamType(rawValue: account.teamTypeRaw ?? TeamType.free.rawValue) ?? .free)
                setStep("检查材料", .done,
                        detail: "\(AccountStore.maskedEmail(account.email)) · \(team.name)（\(team.isPaid ? "付费" : "免费")）")
                SharedLog.add("签名", "开始\(isSelf ? "续签自己" : "签装 \(name)")，账号 \(AccountStore.maskedEmail(account.email))")
            case .certificate(let entry):
                certEntry = entry
                let materials = try CertStore.shared.materials(for: entry)
                keyStore = materials.keyStore
                certProfile = materials.profile
                teamID = entry.teamID
                team = Team(identifier: entry.teamID, name: entry.teamName,
                            type: entry.kind == .enterprise ? .organization : .individual)
                setStep("检查材料", .done,
                        detail: "证书「\(entry.name)」（\(entry.kind.title)）· \(entry.teamName.isEmpty ? entry.teamID : entry.teamName)")
                SharedLog.add("签名", "开始\(isSelf ? "续签自己" : "签装 \(name)")，自备证书「\(entry.name)」（\(entry.kind.title)）")
            }

            // 两阶段（0.5.7）：阶段 A 只需联网（蜂窝/Wi-Fi 均可），
            // 不再前置等回环——纯蜂窝回环不通会把联网准备也堵死。
            // 回环等到阶段 B 发送前再等，通了自动继续。

            // 2. 解包（提前：冲突改名要改包内 Info.plist）。
            // 解包/改包/插件注入全是重活，移后台跑（#1），
            // 主线程先把「解包」步骤渲染出来再等结果，不再假卡死。
            setStep("解包", .running)
            statusText = "正在解包…"
            let appURL = try await Self.offMain { try prepareApp() }
            // 临时解包目录树后台删（defer 只派发不阻塞）
            defer { SKFileOps.deleteInBackground(appURL.deletingLastPathComponent()) }
            setStep("解包", .done, detail: appURL.lastPathComponent)
            // 改包定制 + 扩展勾选（签名之前），同在后台
            var extensions = inputExtensions
            if !isSelf {
                if let plugins = customize.injectPlugins, !plugins.isEmpty {
                    statusText = "正在改包并注入 \(plugins.count) 个插件…"
                } else if !customize.isEmpty {
                    statusText = "正在改包…"
                }
                let input = extensions
                extensions = try await Self.offMain {
                    let filtered = CustomizeEngine.filterExtensions(
                        customize, appURL: appURL, extensions: input)
                    try CustomizeEngine.apply(customize, to: appURL)
                    // 插件注入在申请描述文件之前：注入不了就先拦下，
                    // 不白烧 App ID 额度。注入后走整体重签。
                    if let plugins = customize.injectPlugins, !plugins.isEmpty {
                        try MachOTool.inject(plugins, into: appURL)
                    }
                    return filtered
                }
                if !customize.isEmpty {
                    SharedLog.add("改包", "\(name)：\(customize.summary)")
                }
            }

            // 3. 描述文件：账号模式向苹果申请（9401 冲突自动改名
            // 重试）；证书模式校验导入的描述文件（到期/Bundle 覆盖/
            // 本机 UDID），不联网。
            var bundleID = knownFinalBundleID ?? originalBundleID
            var renameNote: String?
            let profiles: [ProvisioningProfile]
            if let entry = certEntry, let profile = certProfile {
                setStep(profileStep, .running)
                statusText = "正在校验描述文件…"
                if entry.isExpired {
                    throw InstallFlowError.message(
                        "证书「\(entry.name)」已过期（到期 \(entry.earliestExpiration.formatted(date: .abbreviated, time: .omitted))），签了也装不上。换一张没过期的证书，或切回个人 Apple 账号模式。")
                }
                if !entry.covers(bundleID: bundleID) {
                    if entry.isWildcard {
                        throw InstallFlowError.message(
                            "描述文件是通配 \(entry.profileBundleID)，覆盖不了这个 App 的 Bundle ID「\(bundleID)」。在改包定制里把 Bundle ID 改成 \(entry.wildcardPrefix) 开头，或换一张覆盖它的证书。")
                    }
                    // 精确 ID：描述文件说了算，自动改 ID（自己除外，
                    // 续签自己改 ID 就不是续签管家了，前面已拦）。
                    // 副本/槽位是固定 ID，改了就不是那个副本/槽位了，
                    // 直接中文拦截，不静默换 ID。
                    if strictFinalID {
                        throw InstallFlowError.message(
                            "描述文件是精确 ID「\(entry.profileBundleID)」，覆盖不了目标 Bundle ID「\(bundleID)」。副本/槽位不能被自动改 ID：换一张通配证书，或把副本/槽位 ID 改成描述文件的 ID 再试。")
                    }
                    guard !isSelf else {
                        throw InstallFlowError.message(
                            "描述文件精确覆盖「\(entry.profileBundleID)」，与续签管家自己的 Bundle ID 对不上，不能用它续签自己。")
                    }
                    // 描述文件里的 ID 是外部字段：改入前校验，
                    // 非法（含 ../）不让它进缓存/导出路径（#35）。
                    // 只校验这条来源，不误伤存量记录续签的原 ID。
                    guard CustomizeEngine.validBundleID(entry.profileBundleID) else {
                        throw InstallFlowError.message(
                            "证书描述文件的 Bundle ID「\(entry.profileBundleID)」不合规（只能是字母、数字、连字符和点分隔），已中止签装。换一张描述文件再试。")
                    }
                    renameNote = "描述文件是精确 ID，已把 App 的 Bundle ID 从「\(bundleID)」改为「\(entry.profileBundleID)」。改名后是独立数据容器，与原版 App 数据不互通。"
                    bundleID = entry.profileBundleID
                    SharedLog.add("签名", "精确描述文件：Bundle ID 改为 \(bundleID)")
                }
                if !exportOnly {
                    let udid = CertStatus.udidCheck(for: entry)
                    if udid.level == .bad {
                        throw InstallFlowError.message(udid.detail + "。")
                    }
                    if udid.level == .unknown {
                        SharedLog.add("签名", "本机 UDID 未能核对：\(udid.detail)")
                    }
                }
                // 精确描述文件覆盖不了扩展（扩展 ID 不同）：移除扩展
                // 再签，否则 installd 校验 appex 权限对不上整包被拒。
                if !entry.isWildcard, !extensions.isEmpty {
                    let plugIns = appURL.appendingPathComponent("PlugIns")
                    try? await Self.offMain {
                        try FileManager.default.removeItem(at: plugIns)
                    }
                    SharedLog.add("签名", "精确描述文件不覆盖扩展，已移除 \(extensions.count) 个扩展再签")
                    renameNote = (renameNote.map { $0 + " " } ?? "")
                        + "精确描述文件不覆盖扩展，已移除 \(extensions.count) 个扩展。"
                    extensions = []
                }
                profiles = [profile]
            } else if let accountRecord {
                // 阶段 A 联网检查：飞行模式没网时明确提示先联网
                if !exportOnly, !SignPrefs.skipPrecheck {
                    try await Self.requireInternetForPrepare()
                }
                setStep(profileStep, .running)
                func fetchProfiles(mainID: String) async throws -> [ProvisioningProfile] {
                    statusText = "正在向苹果申请描述文件（主 App + \(extensions.count) 个扩展）…"
                    var result = [try await AccountManager.shared.profile(
                        bundleID: mainID, name: name, record: accountRecord)]
                    for ext in extensions where !ext.bundleID.isEmpty {
                        result.append(try await AccountManager.shared.profile(
                            bundleID: Self.mappedExtensionID(ext.bundleID,
                                                             originalMainID: originalBundleID,
                                                             finalMainID: mainID),
                            name: ext.name, record: accountRecord))
                    }
                    return result
                }
                do {
                    profiles = try await fetchProfiles(mainID: bundleID)
                } catch let conflict as BundleIDConflictError {
                    if strictFinalID {
                        throw InstallFlowError.message(
                            "目标 Bundle ID「\(bundleID)」已被别的团队占用（9401），副本/槽位不能自动换 ID。换一个没人占用的后缀/槽位 ID 再试；已烧掉的 App ID 额度要等 7 天滚动过期。")
                    }
                    guard !isSelf else { throw conflict }
                    var candidates = ["\(originalBundleID).\(teamID.lowercased())"]
                    candidates.append("\(candidates[0]).\(Self.randomSuffix())")
                    var fetched: [ProvisioningProfile]?
                    var lastConflict: Error = conflict
                    for candidate in candidates where candidate != bundleID {
                        statusText = "原 Bundle ID 已被别的团队占用，改用 \(candidate) 重试…"
                        SharedLog.add("签名", "Bundle ID \(conflict.bundleID) 被占用（9401），改用 \(candidate) 重试")
                        do {
                            fetched = try await fetchProfiles(mainID: candidate)
                            bundleID = candidate
                            break
                        } catch let next as BundleIDConflictError {
                            lastConflict = next
                        }
                    }
                    guard let fetched else { throw lastConflict }
                    profiles = fetched
                }
            } else {
                throw InstallFlowError.message("签名材料缺失，截图日志页发回。")
            }
            guard let mainProfile = profiles.first else {
                throw InstallFlowError.message("描述文件为空，截图日志页发回。")
            }
            if bundleID != originalBundleID {
                if renameNote == nil {
                    renameNote = customize.customBundleID.isEmpty
                        ? "原 Bundle ID「\(originalBundleID)」已被别的团队占用，已改为「\(bundleID)」。改名后是独立数据容器，与原版 App 数据不互通。"
                        : "Bundle ID 已按定制改为「\(bundleID)」（原「\(originalBundleID)」）。改名后是独立数据容器，与原版 App 数据不互通。"
                }
                let finalID = bundleID
                let exts = extensions
                try await Self.offMain {
                    try Self.rewriteBundleIDs(in: appURL,
                                              originalMainID: originalBundleID,
                                              finalMainID: finalID,
                                              extensions: exts)
                }
                SharedLog.add("签名", "已改 Bundle ID：\(originalBundleID) → \(bundleID)（扩展同步映射）")
            }
            setStep(profileStep, .done,
                    detail: "\(profiles.count) 份 · 到期 \(mainProfile.expirationDate.formatted(date: .abbreviated, time: .shortened))"
                        + (renameNote != nil ? " · 已改 Bundle ID 为 \(bundleID)" : ""))
            SharedLog.add("签名", identity.isCertificate
                ? "描述文件校验通过（\(certEntry?.bundleRuleText ?? "")），到期 \(mainProfile.expirationDate.formatted(date: .abbreviated, time: .shortened))"
                : "描述文件 \(profiles.count) 份已申请，到期 \(mainProfile.expirationDate.formatted(date: .abbreviated, time: .shortened))")
            if isSelf, let old = selfOldExpiry, mainProfile.expirationDate <= old {
                SharedLog.add("续签自己", "警告：新描述文件到期 \(mainProfile.expirationDate.formatted(date: .abbreviated, time: .standard)) 未晚于旧到期 \(old.formatted(date: .abbreviated, time: .standard))，这次续签可能不延长有效期。仍继续安装，重启后核验。")
            }

            // 4. 签名
            setStep("签名", .running)
            statusText = "正在签名…"
            let signer = AppBundleSigner(team: team, keyStore: keyStore)
            try await signer.signApp(at: appURL, provisioningProfiles: profiles)
            setStep("签名", .done, detail: "已嵌入描述文件并签名")
            SharedLog.add("签名", "\(name) 签名完成")

            if exportOnly {
                setStep("导出已签 IPA", .running)
                statusText = "正在打包已签 IPA…"
                let exportsDir = FileManager.default.urls(
                    for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Exports", isDirectory: true)
                let out = exportsDir.appendingPathComponent(
                    SignPrefs.exportFileName(
                        displayName: name, name: name, version: version,
                        build: build, bundleID: bundleID))
                // 导出文件名模板可能含 /：标准化后不在 Exports 内就拒绝，
                // 不让删旧文件/写包落到目录外
                guard SKFileOps.isPath(out, inside: exportsDir) else {
                    throw InstallFlowError.message(
                        "导出文件名不合规（含路径分隔符），已中止导出。去设置检查导出文件名模板。")
                }
                let stripProvision = SignPrefs.stripProvisionOnExport
                let zipLevel = SignPrefs.zipLevel
                // 删描述文件 + 流式打包全移后台（#1/#2），主线程只报状态
                try await Self.offMain {
                    try FileManager.default.createDirectory(
                        at: exportsDir, withIntermediateDirectories: true)
                    if stripProvision {
                        // 不写入描述文件（仅导出）：删主包与扩展的 embedded.mobileprovision。
                        // 这样的包不能直接安装，适合存档/再加工。
                        try? FileManager.default.removeItem(
                            at: appURL.appendingPathComponent("embedded.mobileprovision"))
                        let plugIns = appURL.appendingPathComponent("PlugIns")
                        for appex in (try? FileManager.default.contentsOfDirectory(
                            at: plugIns, includingPropertiesForKeys: nil)) ?? [] {
                            try? FileManager.default.removeItem(
                                at: appex.appendingPathComponent("embedded.mobileprovision"))
                        }
                    }
                    // ZipWriter 先写临时文件再原子替换，旧导出不用先删
                    try ZipWriter.writeDirectory(appURL, prefix: "Payload/", to: out,
                                                 compressionLevel: zipLevel)
                }
                if stripProvision {
                    SharedLog.add("签名", "导出已按偏好移除描述文件（此包不能直接安装）")
                }
                lastExportURL = out
                setStep("导出已签 IPA", .done, detail: out.lastPathComponent)
                statusText = "已签 IPA 已导出：\(out.lastPathComponent)，到期 \(mainProfile.expirationDate.formatted(date: .abbreviated, time: .shortened))。点下面分享保存；导出包含签名身份信息，别公开外传。"
                SharedLog.add("签名", "\(name) 导出已签 IPA 完成")
                RenewalTaskStore.finish(id: taskID, succeeded: true, detail: statusText)
                return .succeeded
            }

            // 阶段 A 收尾：已签包缓存本地（中断/切网络/重启都能接着发送）
            let meta = PreparedPackage(
                bundleID: bundleID, originalBundleID: originalBundleID,
                name: name, version: version,
                accountID: accountRecord?.id, accountEmail: accountRecord?.email,
                certID: certEntry?.id,
                teamID: teamID, profileExpiration: mainProfile.expirationDate,
                preparedAt: Date(), isSelf: isSelf,
                appDirName: appURL.lastPathComponent,
                renameNote: renameNote,
                customize: customize.isEmpty ? nil : customize,
                cloneOf: cloneOf, slotID: slotID)
            try await savePrepared(appURL: appURL, meta: meta)

            // 阶段 B：等回环通自动发送安装（连 Wi-Fi 一气呵成；
            // 纯蜂窝提示切 Wi-Fi/飞行模式，通了自动继续）
            try await sendPrepared(meta, taskID: taskID, selfOldExpiry: selfOldExpiry)
            RenewalTaskStore.finish(id: taskID, succeeded: true, detail: statusText)
            return .succeeded
        } catch let waiting as PreparedWaitingError {
            // 阶段 B 等待被停下/超时：已签包缓存保留，首页可接着发送
            errorText = nil
            statusText = waiting.message
            setStep("等待回环通道", .warning, detail: "已签包已缓存，稍后接着发送")
            SharedLog.add("签名", waiting.message)
            RenewalTaskStore.finish(id: taskID, succeeded: false, detail: waiting.message, queueState: .waiting)
            consumeCancellation()
            return .waitingForLoopback(message: waiting.message)
        } catch {
            let message = Self.chineseError(error)
            errorText = message
            statusText = ""
            for step in steps where step.state == .running {
                setStep(step.title, .failed)
            }
            SharedLog.add("签名", "失败：\(message)")
            RenewalTaskStore.finish(id: taskID, succeeded: false, detail: message)
            return .failed(message: message)
        }
    }

    struct PreparedWaitingError: Error { var message: String }

    // MARK: - 阶段 B 发送安装

    /// 首页「继续发送安装」入口（缓存的已签包）。
    @discardableResult
    func resumePrepared(_ meta: PreparedPackage) async -> SignTaskOutcome {
        guard beginScope("发送已备好的 \(meta.name)") else { return busyOutcome() }
        defer { endScope() }
        return await sendPreparedInternal(meta)
    }

    private func sendPreparedInternal(_ meta: PreparedPackage) async -> SignTaskOutcome {
        // 主动点「继续发送安装」：清删除墓碑，装完正常建记录；
        // 发送期间再删记录，墓碑重新立起、完成回调尊重（#6）
        SignedAppsStore.shared.clearTombstones(
            bundleIDs: [meta.bundleID, meta.originalBundleID])
        errorText = nil
        steps = ["检查材料", "解包", "申请描述文件", "签名", "等待回环通道",
                 "经回环通道发送", "安装到桌面"].map { StepItem(title: $0) }
        for title in ["检查材料", "解包", "申请描述文件", "签名"] {
            setStep(title, .done, detail: title == "签名"
                ? "已签包缓存（\(meta.preparedAt.formatted(date: .abbreviated, time: .shortened)) 备好）" : "")
        }
        let taskID = RenewalTaskStore.begin(
            bundleID: meta.bundleID, name: meta.name, kind: "发送已备好的已签包")
        do {
            try await sendPrepared(meta, taskID: taskID,
                                   selfOldExpiry: meta.isSelf
                                       ? SignedAppsStore.embeddedProfileExpiration() : nil)
            RenewalTaskStore.finish(id: taskID, succeeded: true, detail: statusText)
            return .succeeded
        } catch let waiting as PreparedWaitingError {
            errorText = nil
            statusText = waiting.message
            setStep("等待回环通道", .warning, detail: "已签包已缓存，稍后接着发送")
            RenewalTaskStore.finish(id: taskID, succeeded: false, detail: waiting.message, queueState: .waiting)
            consumeCancellation()
            return .waitingForLoopback(message: waiting.message)
        } catch {
            let message = Self.chineseError(error)
            errorText = message
            statusText = ""
            for step in steps where step.state == .running {
                setStep(step.title, .failed)
            }
            SharedLog.add("签名", "发送已备好的 \(meta.name) 失败：\(message)")
            RenewalTaskStore.finish(id: taskID, succeeded: false, detail: message)
            return .failed(message: message)
        }
    }

    /// 阶段 B 本体：等回环 → 验配对 → 发送 → 安装 → 写记录清缓存。
    private func sendPrepared(_ meta: PreparedPackage, taskID: String,
                              selfOldExpiry: Date?) async throws {
        guard Self.isSafeAppDirName(meta.appDirName) else {
            throw InstallFlowError.message("已签包缓存元数据损坏（包目录名不合规），丢弃缓存后重新点续签/签装走一遍联网准备。")
        }
        let appURL = Self.preparedDir(bundleID: meta.bundleID)
            .appendingPathComponent(meta.appDirName)
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            throw InstallFlowError.message("已签包缓存不见了，重新点续签/签装走一遍联网准备。")
        }
        // 等回环 + 验配对：探活通才验配对；配对凭据失效直接报错（重试无用），
        // 其它失败继续等（用户切网络期间服务可能还没起来）
        setStep("等待回环通道", .running)
        var channelAttempts = 0
        while true {
            try await waitForLoopbackSwitch()
            do {
                _ = try await PairingManager.shared.currentDevice()
                break
            } catch {
                if PairingManager.isPairVerifyFailure(error) { throw error }
                channelAttempts += 1
                SharedLog.add("签名", "回环探活通但配对通道未就绪（第 \(channelAttempts) 次）：\(String(describing: error))")
                if channelAttempts >= 3 { throw error }
                statusText = "回环已通，配对通道还没就绪，几秒后自动重试…"
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        awaitingLoopbackSwitch = false
        setStep("等待回环通道", .done, detail: "回环已通")

        // 发送前再核对取消（#5）：探活/配对期间点过「先停下」就停，
        // 已签包缓存保留，稍后接着发送
        if cancelRequestedForCurrentScope {
            throw PreparedWaitingError(
                message: "已停下发送。已签包已缓存：回首页点「继续发送安装」接着装，不用重新联网准备。")
        }
        setStep("经回环通道发送", .running)
        statusText = "正在经回环通道发送到本机安装服务…"
        try await Minimuxer.shared.gateway.sendAppBundleAfc(
            bundleId: meta.bundleID, appURL: appURL)
        setStep("经回环通道发送", .done)

        // 安装前再核对一次取消：发送期间点过停下就不触发安装
        if cancelRequestedForCurrentScope {
            throw PreparedWaitingError(
                message: "已停下安装。已签包已缓存：回首页点「继续发送安装」接着装，不用重新联网准备。")
        }
        setStep("安装到桌面", .running)
        statusText = "正在安装…"
        if meta.isSelf {
            SignedAppsStore.shared.savePendingSelfRenew(
                old: selfOldExpiry, expected: meta.profileExpiration, version: meta.version)
        }
        try await Minimuxer.shared.gateway.installAppBundle(
            bundleId: meta.bundleID, appName: meta.appDirName)
        if meta.isSelf {
            SharedLog.add("续签自己", "安装接口已返回成功，新描述文件到期 \(meta.profileExpiration.formatted(date: .abbreviated, time: .standard))。若 App 被系统重启，启动时自动核验包内到期并写日志。")
        }
        setStep("安装到桌面", .done, detail: "\(meta.name) 已装好")
        lastInstalledBundleID = meta.bundleID

        // 完成回调尊重删除墓碑（#6）：签装期间记录被移除就不复活，
        // 桌面 App 本身已装好，状态文案如实说明
        let recorded = SignedAppsStore.shared.upsert(SignedAppRecord(
            bundleID: meta.bundleID,
            originalBundleID: meta.bundleID == meta.originalBundleID ? nil : meta.originalBundleID,
            name: meta.name, version: meta.version,
            accountID: meta.accountID, accountEmail: meta.accountEmail,
            teamID: meta.teamID,
            profileExpiration: meta.profileExpiration,
            signedAt: Date(), isSelf: meta.isSelf,
            certID: meta.certID,
            customize: meta.customize,
            cloneOf: meta.cloneOf,
            slotID: meta.slotID), respectingTombstone: true)
        if let slotID = meta.slotID {
            SlotStore.shared.markOccupant(slotID: slotID, name: meta.name,
                                          originalBundleID: meta.originalBundleID)
        }
        discardPrepared(meta)
        if SignPrefs.cleanupAfterInstall {
            // 临时目录树删除移后台，不冻主线程（清哪些文件不变）
            Task.detached(priority: .utility) { TempCleaner.cleanImportTemps() }
        }
        statusText = !recorded
            ? "「\(meta.name)」已装到桌面，但记录已在签装期间被移除，没有恢复该记录。需要续签时重新导入原 IPA 签一次。"
            : meta.isSelf
            ? "续签自己已提交安装，新描述文件到期 \(meta.profileExpiration.formatted(date: .abbreviated, time: .shortened))。刚开了飞行模式记得关掉。重启 App 后首页到期应刷新为这个时间；数据都在。"
            : "「\(meta.name)」已装到桌面，到期 \(meta.profileExpiration.formatted(date: .abbreviated, time: .shortened))。\(meta.renameNote.map { $0 + " " } ?? "")刚开了飞行模式记得关掉。若提示未受信任，去 设置 → 通用 → VPN 与设备管理 信任团队。"
        SharedLog.add("签名", "\(meta.name) 安装成功，到期 \(meta.profileExpiration.formatted(date: .abbreviated, time: .shortened))")
    }

    /// 等回环通：已通立刻返回（连 Wi-Fi 一气呵成不打断）；没通则
    /// 明确提示切 Wi-Fi/飞行模式，每 2 秒探活，通了自动继续。
    /// 最多等约 10 分钟；用户可点停下（缓存保留）。
    private func waitForLoopbackSwitch() async throws {
        // 首次探活期间点的「先停下」不能被清掉（#5）：探活前后都核对代次
        if cancelRequestedForCurrentScope {
            throw PreparedWaitingError(
                message: "已停下等待。已签包已缓存：连上 Wi-Fi 或开飞行模式后，回首页点「继续发送安装」接着装，不用重新联网准备。")
        }
        if await LoopbackProbe.probe(port: TunnelConstants.lockdowndPort, timeout: 2) == .connected {
            if cancelRequestedForCurrentScope {
                throw PreparedWaitingError(
                    message: "已停下等待。已签包已缓存：回首页点「继续发送安装」接着装，不用重新联网准备。")
            }
            return
        }
        awaitingLoopbackSwitch = true
        defer { awaitingLoopbackSwitch = false }
        statusText = "联网准备已完成，已签包已缓存。现在连上 Wi-Fi，或开飞行模式（回环工具保持开着），回环一通自动发送安装；装完记得关飞行模式。纯蜂窝回环目前不支持（iOS 系统限制）。"
        setStep("等待回环通道", .running, detail: "等你连 Wi-Fi 或开飞行模式…")
        SharedLog.add("签名", "阶段 B 等待回环：提示切 Wi-Fi/飞行模式，探活中")
        let deadline = Date().addingTimeInterval(600)
        while Date() < deadline {
            if cancelRequestedForCurrentScope {
                throw PreparedWaitingError(
                    message: "已停下等待。已签包已缓存：连上 Wi-Fi 或开飞行模式后，回首页点「继续发送安装」接着装，不用重新联网准备。")
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if await LoopbackProbe.probe(port: TunnelConstants.lockdowndPort, timeout: 2) == .connected {
                SharedLog.add("签名", "回环已通，自动继续发送安装")
                return
            }
        }
        throw PreparedWaitingError(
            message: "等回环超时（约 10 分钟）。已签包已缓存：确认回环工具开着、连上 Wi-Fi 或开飞行模式后，回首页点「继续发送安装」接着装。")
    }

    /// 阶段 A 联网检查：飞行/无网时明确报错，不让申请描述文件干等。
    /// 只认 Wi-Fi/蜂窝/有线接口（隧道 utun 不算联网）。
    static func requireInternetForPrepare() async throws {
        let online: Bool = await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            var finished = false
            monitor.pathUpdateHandler = { path in
                guard !finished else { return }
                finished = true
                monitor.cancel()
                let ok = path.status == .satisfied && (
                    path.usesInterfaceType(.wifi)
                    || path.usesInterfaceType(.cellular)
                    || path.usesInterfaceType(.wiredEthernet))
                continuation.resume(returning: ok)
            }
            monitor.start(queue: DispatchQueue(label: "signkeeper.netcheck"))
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                guard !finished else { return }
                finished = true
                monitor.cancel()
                continuation.resume(returning: true) // 探不到不拦，交给请求本身报错
            }
        }
        guard online else {
            throw InstallFlowError.message(
                "现在没联网，申请不了描述文件。两阶段这样走：先关飞行模式、开蜂窝（或连 Wi-Fi）点续签/签装完成联网准备；准备好后 App 会提示你开飞行模式或连 Wi-Fi 发送安装。")
        }
    }

    // MARK: - 解包 / 复制自己

    private nonisolated static func unpackIPA(at ipaURL: URL) throws -> URL {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("signkeeper-sign-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        do {
            try FileManager.default.unzipArchive(at: ipaURL, to: workDir)
        } catch {
            try? FileManager.default.removeItem(at: workDir)
            throw InstallFlowError.message("IPA 解包失败：\(error.localizedDescription)。包可能已损坏，重新导入。")
        }
        let payload = workDir.appendingPathComponent("Payload", isDirectory: true)
        let apps = (try? FileManager.default.contentsOfDirectory(
            at: payload, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "app" } ?? []
        guard let appURL = apps.first else {
            try? FileManager.default.removeItem(at: workDir)
            throw InstallFlowError.message("IPA 里没有 Payload/*.app，这可能不是 iOS App 的 IPA。")
        }
        return appURL
    }

    /// 复制自己当前 .app 到临时目录重签（删旧签名目录，描述文件由签名器替换）。
    private nonisolated static func copyOwnBundle() throws -> URL {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("signkeeper-self-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let dest = workDir.appendingPathComponent("SignKeeper.app", isDirectory: true)
        do {
            try FileManager.default.copyItem(at: Bundle.main.bundleURL, to: dest)
        } catch {
            try? FileManager.default.removeItem(at: workDir)
            throw error
        }
        // 旧签名清掉再签，避免残留
        if let enumerator = FileManager.default.enumerator(at: dest, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.lastPathComponent == "_CodeSignature" {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return dest
    }

    // MARK: - Bundle ID 冲突改名

    /// 扩展 ID 映射：保持「主ID.扩展后缀」关系。原扩展 ID 以原主 ID
    /// 为前缀时换前缀；不合规（无前缀关系）时拼到新主 ID 后面，
    /// 否则 appex 与主 App 前缀不一致会被 installd 拒绝。
    nonisolated static func mappedExtensionID(_ extID: String, originalMainID: String,
                                  finalMainID: String) -> String {
        if finalMainID == originalMainID { return extID }
        if extID.hasPrefix(originalMainID + ".") {
            return finalMainID + extID.dropFirst(originalMainID.count)
        }
        let tail = extID.split(separator: ".").last.map(String.init) ?? "extension"
        return "\(finalMainID).\(tail)"
    }

    private nonisolated static func randomSuffix() -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<4).map { _ in chars.randomElement()! })
    }

    /// 改包内 Bundle ID：主 App、PlugIns/*.appex、Watch/*.app 的
    /// Info.plist 中 CFBundleIdentifier 按映射改；其余字符串值里
    /// 出现的原主 ID（App Group 的 group.<原ID>、WKCompanionAppBundleIdentifier
    /// 等引用）一并替换。框架（Frameworks/*.framework）的 ID 不吃
    /// App ID 配额、不改，避免破坏内部引用。
    /// 注：entitlements 里的 application-groups 由签名器按
    /// profile ∩ 本体 entitlements 交集决定，本函数只改 plist 引用。
    nonisolated static func rewriteBundleIDs(in appURL: URL, originalMainID: String,
                                 finalMainID: String,
                                 extensions: [IPAExtensionInfo]) throws {
        var idMap: [String: String] = [originalMainID: finalMainID]
        for ext in extensions where !ext.bundleID.isEmpty {
            idMap[ext.bundleID] = mappedExtensionID(
                ext.bundleID, originalMainID: originalMainID, finalMainID: finalMainID)
        }
        var plists: [URL] = [appURL.appendingPathComponent("Info.plist")]
        for sub in ["PlugIns", "Watch"] {
            let dir = appURL.appendingPathComponent(sub, isDirectory: true)
            let items = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil)) ?? []
            for item in items where ["appex", "app"].contains(item.pathExtension) {
                plists.append(item.appendingPathComponent("Info.plist"))
                // Watch App 内也可能有 PlugIns
                let watchPlugIns = item.appendingPathComponent("PlugIns", isDirectory: true)
                let watchExts = (try? FileManager.default.contentsOfDirectory(
                    at: watchPlugIns, includingPropertiesForKeys: nil)) ?? []
                for ext in watchExts where ext.pathExtension == "appex" {
                    plists.append(ext.appendingPathComponent("Info.plist"))
                }
            }
        }
        for plistURL in plists {
            guard let data = try? Data(contentsOf: plistURL),
                  var dict = (try? PropertyListSerialization.propertyList(
                      from: data, format: nil)) as? [String: Any] else { continue }
            if let current = dict["CFBundleIdentifier"] as? String {
                dict["CFBundleIdentifier"] = idMap[current]
                    ?? (current.hasPrefix(originalMainID + ".")
                        ? finalMainID + current.dropFirst(originalMainID.count)
                        : current)
            }
            dict = rewriteStrings(in: dict, original: originalMainID, final: finalMainID)
            let out = try PropertyListSerialization.data(
                fromPropertyList: dict, format: .binary, options: 0)
            try out.write(to: plistURL)
        }
    }

    /// 递归替换 plist 字符串值中的原主 ID 引用（App Group 等）。
    /// CFBundleIdentifier 已在上层按映射改过，这里替换不影响它
    /// （新 ID 不含原 ID 子串时无操作；含时如原ID.团队ID 后缀，
    /// 值已是新 ID，再替换会叠加——故跳过该键）。
    private nonisolated static func rewriteStrings(in dict: [String: Any],
                                       original: String, final: String) -> [String: Any] {
        var result = dict
        for (key, value) in dict {
            if key == "CFBundleIdentifier" { continue }
            result[key] = rewriteValue(value, original: original, final: final)
        }
        return result
    }

    private nonisolated static func rewriteValue(_ value: Any, original: String, final: String) -> Any {
        switch value {
        case let string as String:
            return string.replacingOccurrences(of: original, with: final)
        case let array as [Any]:
            return array.map { rewriteValue($0, original: original, final: final) }
        case let dict as [String: Any]:
            return rewriteStrings(in: dict, original: original, final: final)
        default:
            return value
        }
    }

    /// 等回环就绪：探测 62078，连上即返回；逐步退避最多约 15 秒。
    /// 超时不抛错，交给后面的配对检查给中文提示（区分没开隧道/配对失效）。
    static func waitLoopbackReady(maxSeconds: Double = 15) async {
        let deadline = Date().addingTimeInterval(maxSeconds)
        var delay: Double = 0.5
        while Date() < deadline {
            if await LoopbackProbe.probe(port: TunnelConstants.lockdowndPort, timeout: 2) == .connected {
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            delay = min(delay * 1.6, 3)
        }
    }

    static func chineseError(_ error: Error) -> String {
        if let e = error as? InstallFlowError { return e.errorDescription ?? "\(e)" }
        if let e = error as? BundleIDConflictError { return e.errorDescription ?? "\(e)" }
        if error is DeveloperPortalError || error is ServerError || error is AnisetteError {
            return AccountManager.chineseError(error)
        }
        let raw = String(describing: error)
        let lower = raw.lowercased()
        if PairingManager.isPairVerifyFailure(error) {
            return "配对凭据已失效或与本机不一致（pair verify 被拒，不是网络问题）。去设置删旧配对后重新自配对，再重试。原始错误：\(raw)"
        }
        if lower.contains("0xe8008015") || lower.contains("provisioning profile") {
            return "安装被拒：描述文件问题（可能不含本机 UDID 或已过期）。个人账号模式确认这个 ID 已注册本机设备并重新登录刷新材料；证书模式去证书库看这套证书的状态检测（UDID/到期/Bundle 覆盖）。原始错误：\(raw)"
        }
        if lower.contains("0xe8008016") || lower.contains("entitlement") {
            return "安装被拒：签名权限与描述文件不一致（这个 IPA 可能用了免费 ID 给不了的权限，如推送/iCloud）。截图本页 + 日志页发回。原始错误：\(raw)"
        }
        if lower.contains("applicationverificationfailed") || lower.contains("0xe8008001") {
            return "安装被拒：签名校验没通过。确认证书没被吊销、描述文件未过期；仍失败截图发回。原始错误：\(raw)"
        }
        if lower.contains("0xe8000067") || lower.contains("already") && lower.contains("install") {
            return "安装被拒：桌面已有同 Bundle ID 但不同团队的 App。先删掉旧的（数据会没）或用当初签它的 ID 续签。原始错误：\(raw)"
        }
        if lower.contains("timeout") || lower.contains("timed out") {
            return "超时：确认回环工具已通（设置 → 回环通道 自检）、开发者模式开着，再重试。原始错误：\(raw)"
        }
        if lower.contains("connection") || lower.contains("refused") {
            return "连不上本机安装服务。确认回环工具已开（设置 → 回环通道 自检），再重试。原始错误：\(raw)"
        }
        return "失败：\(error.localizedDescription)。原始错误：\(raw)（截图本页 + 日志页发回）"
    }
}
