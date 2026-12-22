// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import Foundation

// CustomizeOptions / InjectedPlugin 成员全是值类型，补 Sendable 一致性
// 供签装重活移后台时跨线程传值（定义在 Customize.swift / Plugin.swift）。
extension CustomizeOptions: Sendable {}
extension InjectedPlugin: Sendable {}

/// 已签 App 记录：首页倒计时、名额统计、续签绑定都靠它。
/// 原始 IPA 存 Documents/IPAs/<bundleID>.ipa，续签时解包重签覆盖安装保数据；
/// 续签管家自己不存 IPA（续签时复制自己当前包重签）。
struct SignedAppRecord: Codable, Identifiable, Sendable {
    var id: String { bundleID }
    /// 实际装到桌面的 Bundle ID（冲突改名后是改后的 ID）
    var bundleID: String
    /// IPA 原始 Bundle ID（与 bundleID 不同 = 签装时因 9401 自动改过名；
    /// 存档 IPA 按原始 ID 存，续签时靠它找回原包并复用改后 ID）
    var originalBundleID: String?
    var name: String
    var version: String
    /// 绑定的账号（AccountStore.Record.id）；自己续签前可能为空
    var accountID: String?
    var accountEmail: String?
    var teamID: String?
    var profileExpiration: Date
    var signedAt: Date
    var isSelf: Bool = false
    /// AFC 探针没通时标注「可能已卸载」（也可能是 App 未开文件共享，
    /// 只标注不自动删，移除记录由用户左滑/长按确认）。
    var maybeUninstalled: Bool?
    var lastInstallCheckAt: Date?
    /// 证书模式签装绑定的证书条目 id（CertStore）；账号模式为 nil
    var certID: String?
    /// 改包定制（改名/ID/版本/图标/扩展），续签自动复用
    var customize: CustomizeOptions?
    /// 副本来源的桌面 Bundle ID（非 nil = 多开副本，数据容器与
    /// 来源天然隔离；旧记录无此键也能解码）
    var cloneOf: String?
    /// 所属主屏幕槽位 id（SlotRecord.id，非 nil = 装在固定槽位 ID 里）
    var slotID: String?

    var isClone: Bool { cloneOf != nil }
}

/// 续签自己待核验记录：覆盖安装可能杀掉本进程，成功与否以
/// 下次启动时包内 embedded.mobileprovision 的到期为准核验。
struct PendingSelfRenew: Codable {
    var oldExpiration: Date
    var expectedExpiration: Date
    var startedAt: Date
    var version: String
}

/// 路径净化与后台文件操作（签装核心共用）：
/// Bundle ID 等外部字段拼路径前先过安全字符检查，不合规的改哈希名，
/// 删/拷前校验标准化路径确实在预期目录内，防 ../ 穿越覆盖沙盒其它文件。
enum SKFileOps {
    /// 能否原样当单段文件名/目录名：只允许字母数字 . _ -，
    /// 不以 . 开头、不是 . / ..、长度不超文件系统上限。
    /// 合规 Bundle ID（含下划线的旧记录）原样保留，存档路径与旧版兼容；
    /// 含 / 或其它字符的一律走哈希名，拼不出穿越路径。
    static func safeComponent(_ raw: String) -> String {
        let ok = !raw.isEmpty && raw.utf8.count <= 180
            && !raw.hasPrefix(".")
            && raw.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-" }
        if ok { return raw }
        let digest = SHA256.hash(data: Data(raw.utf8))
        return "sk-invalid-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 标准化后 url 是否在 dir 之内（dir 本身不算内）。
    static func isPath(_ url: URL, inside dir: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let base = dir.standardizedFileURL.path
        return path.hasPrefix(base + "/")
    }

    /// 后台删文件/目录树，不冻主线程。renameFirst 时先同步改名成
    /// 唯一临时名再后台删：同路径马上被新文件复用也不会被误删。
    static func deleteInBackground(_ url: URL, renameFirst: Bool = false) {
        var target = url
        if renameFirst {
            let renamed = url.deletingLastPathComponent()
                .appendingPathComponent(".sk-deleting-\(UUID().uuidString)")
            if (try? FileManager.default.moveItem(at: url, to: renamed)) != nil {
                target = renamed
            }
        }
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: target)
        }
    }
}

@MainActor
final class SignedAppsStore: ObservableObject {
    static let shared = SignedAppsStore()
    private let key = "signed.apps.v1"

    @Published private(set) var records: [SignedAppRecord] = []
    /// 删除墓碑：签装/续签进行中被移除的记录，完成回调不得复活
    /// （存档已删，复活了也续不了签）。新签装任务开始时清对应墓碑，
    /// 本进程内有效即可（跨重启没有进行中的签装回调）。
    private var deletionTombstones: Set<String> = []
    /// 本进程启动时间：待核验记录若在本进程内刚产生，先不下结论，
    /// 等覆盖安装后新进程启动再核验，避免拿旧包误判失败。
    private let processLaunchedAt = Date()
    private let pendingSelfRenewKey = "self.renew.pending.v1"

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([SignedAppRecord].self, from: data) {
            records = decoded
        }
        refreshSelfRecord()
    }

    /// 自己这条记录以包内 embedded.mobileprovision 为准（签装/自续签后
    /// 到期自动更新），账号绑定保留已有记录。
    func refreshSelfRecord() {
        guard let expiry = Self.embeddedProfileExpiration() else { return }
        verifyPendingSelfRenew(currentExpiry: expiry)
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        _ = AccountStore.importHandoffIfPresent()
        let primary = AccountStore.primary
        if let i = records.firstIndex(where: { $0.isSelf }) {
            records[i].profileExpiration = expiry
            records[i].version = version
            // 自己记录绑旧账号 ID（主 ID 已换/旧账号已移除）时重绑主 ID，
            // 否则名额统计数不到自己（已签 1 个却显示 0/3 的根因）。
            let poolIDs = Set(AccountStore.loadAll().map(\.id))
            if (records[i].accountID == nil
                || !poolIDs.contains(records[i].accountID!)), let primary {
                records[i].accountID = primary.id
                records[i].accountEmail = primary.email
                records[i].teamID = primary.teamID ?? records[i].teamID
            }
        } else {
            records.append(SignedAppRecord(
                bundleID: AccountManager.mainBundleID,
                name: "续签管家（自己）",
                version: version,
                accountID: primary?.id, accountEmail: primary?.email,
                teamID: primary?.teamID ?? Self.embeddedProfileTeamID(),
                profileExpiration: expiry,
                signedAt: Date(),
                isSelf: true))
        }
        persist()
    }

    /// respectingTombstone=true 为签装完成回调专用：记录在签装期间
    /// 被用户移除则不复活（返回 false）；记录还在时合并签装期间
    /// 用户改的 JIT 标记与卸载标注，不被旧快照覆盖。
    /// 其它调用方（备份恢复/JIT 标记等）保持原样直接写。
    @discardableResult
    func upsert(_ record: SignedAppRecord,
                respectingTombstone: Bool = false) -> Bool {
        if respectingTombstone {
            let ids = [record.bundleID, record.originalBundleID].compactMap { $0 }
            if ids.contains(where: { deletionTombstones.contains($0) }) {
                SharedLog.add("已签列表", "「\(record.name)」的记录已在签装期间被移除，完成回调不复活该记录（桌面 App 本身已装好，如需续签重新导入签一次）。")
                return false
            }
        }
        var merged = record
        if respectingTombstone,
           let existing = self.record(bundleID: record.bundleID) {
            if existing.customize?.needsJIT != merged.customize?.needsJIT {
                var customize = merged.customize ?? CustomizeOptions()
                customize.needsJIT = existing.customize?.needsJIT
                merged.customize = customize.isEmpty ? nil : customize
            }
            merged.maybeUninstalled = existing.maybeUninstalled
            merged.lastInstallCheckAt = existing.lastInstallCheckAt
        }
        if let i = records.firstIndex(where: { $0.bundleID == merged.bundleID }) {
            records[i] = merged
        } else {
            records.append(merged)
        }
        persist()
        // 到期提醒梯度：成功续签后撤销旧提醒、按新到期重排
        ExpiryReminders.reschedule(record: merged)
        return true
    }

    /// 新签装/发送任务开始时清墓碑：用户删完记录又主动重新签装
    /// 同一个 App，完成回调应正常建记录。任务开始之后再删，
    /// 墓碑重新立起、完成回调照样尊重。
    func clearTombstones(bundleIDs: [String]) {
        for id in bundleIDs { deletionTombstones.remove(id) }
    }

    /// 备份恢复：整表替换已签记录，自己那条以当前包到期为准修正，
    /// 到期提醒按新记录重排。
    func replaceRecords(_ newRecords: [SignedAppRecord]) {
        deletionTombstones.removeAll()
        records = newRecords
        persist()
        refreshSelfRecord()
        ExpiryReminders.rescheduleAll(records: records)
    }

    func setMaybeUninstalled(bundleID: String, _ flag: Bool) {
        guard let i = records.firstIndex(where: { $0.bundleID == bundleID }) else { return }
        records[i].maybeUninstalled = flag
        records[i].lastInstallCheckAt = Date()
        persist()
    }

    // MARK: - 续签自己核验

    func savePendingSelfRenew(old: Date?, expected: Date, version: String) {
        let pending = PendingSelfRenew(
            oldExpiration: old ?? expected, expectedExpiration: expected,
            startedAt: Date(), version: version)
        if let data = try? JSONEncoder().encode(pending) {
            UserDefaults.standard.set(data, forKey: pendingSelfRenewKey)
        }
        SharedLog.add("续签自己", "已提交覆盖安装：旧到期 \(pending.oldExpiration.formatted(date: .abbreviated, time: .standard))，新描述文件到期 \(expected.formatted(date: .abbreviated, time: .standard))，版本 \(version)。重启 App 后核验首页到期是否刷新。")
    }

    /// 启动核验：待核验记录产生于上个进程时，比对包内到期。
    /// 刷新了=真成功；没刷新=安装没生效或苹果返回的描述文件
    /// 到期未延长，原因写日志，不误报成功。
    private func verifyPendingSelfRenew(currentExpiry: Date) {
        guard let data = UserDefaults.standard.data(forKey: pendingSelfRenewKey),
              let pending = try? JSONDecoder().decode(PendingSelfRenew.self, from: data),
              pending.startedAt < processLaunchedAt else { return }
        UserDefaults.standard.removeObject(forKey: pendingSelfRenewKey)
        let fmt = { (d: Date) in d.formatted(date: .abbreviated, time: .standard) }
        if currentExpiry > pending.oldExpiration {
            SharedLog.add("续签自己", "核验成功：包内到期已从 \(fmt(pending.oldExpiration)) 刷新为 \(fmt(currentExpiry))。")
        } else {
            SharedLog.add("续签自己", "核验失败：包内到期仍是 \(fmt(currentExpiry))，未刷新（期望 \(fmt(pending.expectedExpiration))）。可能原因：覆盖安装未真正生效（进程被杀/安装被拒）、或苹果返回的描述文件到期未延长。请开回环通道后重试续签自己，失败截图日志页。")
        }
    }

    func remove(bundleID: String) {
        let target = record(bundleID: bundleID)
        // 立删除墓碑：该记录若正在签装/续签，完成回调不得复活它。
        // 自己那条记录删不掉（removeAll 排除 isSelf），不立墓碑，
        // 免得续签自己的完成回调被误拦。
        if target?.isSelf != true {
            deletionTombstones.insert(bundleID)
            if let original = target?.originalBundleID {
                deletionTombstones.insert(original)
            }
        }
        records.removeAll { $0.bundleID == bundleID && !$0.isSelf }
        // 存档原包按原始 ID 存、原版与多个副本共用同一份：
        // 还有别的记录引用同一原始 ID 时不能删，否则其余记录续签无包。
        let archiveIDs = Set([target?.bundleID, target?.originalBundleID]
            .compactMap { $0 })
        for archiveID in archiveIDs {
            let stillUsed = records.contains {
                $0.bundleID == archiveID || $0.originalBundleID == archiveID
            }
            if !stillUsed {
                // 存档 IPA 可能上 GB：先改名摘除、后台删，不冻主线程，
                // 同路径马上重新存档也不会被误删。
                let archive = Self.storedIPAURL(bundleID: archiveID)
                if SKFileOps.isPath(archive, inside: Self.archiveDir) {
                    SKFileOps.deleteInBackground(archive, renameFirst: true)
                }
            }
        }
        ExpiryReminders.cancel(bundleID: bundleID)
        persist()
    }

    /// 按 IPA 原始 Bundle ID 找记录（改过名的 App 记录里 bundleID 是新 ID）
    func record(originalBundleID: String) -> SignedAppRecord? {
        records.first { ($0.originalBundleID ?? $0.bundleID) == originalBundleID }
    }

    func record(bundleID: String) -> SignedAppRecord? {
        records.first { $0.bundleID == bundleID }
    }

    /// 某账号已签记录数（苹果官方表述每设备最多 3 个自签 App；多 ID 叠加为社区实测、不作保证，勿在 UI 承诺每 ID 独立 3 个）。
    /// 统一口径：未绑定、或绑定账号已不在池里的记录归主 ID 计数，
    /// 首页/账号页/导入页三处调用结果一致，不再出现已签与名额对不上。
    func usedSlots(accountID: String) -> Int {
        let poolIDs = Set(AccountStore.loadAll().map(\.id))
        let primaryID = AccountStore.primary?.id
        return records.filter { record in
            if record.accountID == accountID { return true }
            guard accountID == primaryID else { return false }
            return record.accountID == nil || !poolIDs.contains(record.accountID!)
        }.count
    }

    /// 某账号名下（含归主 ID 的未绑定记录）最远的到期时间，Hero/名额文案自适应效期用。
    func latestExpiry(accountID: String) -> Date? {
        let poolIDs = Set(AccountStore.loadAll().map(\.id))
        let primaryID = AccountStore.primary?.id
        return records.filter { record in
            record.accountID == accountID
                || (accountID == primaryID
                    && (record.accountID == nil || !poolIDs.contains(record.accountID!)))
        }.map(\.profileExpiration).max()
    }

    var sortedByExpiry: [SignedAppRecord] {
        records.sorted { $0.profileExpiration < $1.profileExpiration }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    // MARK: - IPA 存档

    nonisolated static var archiveDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("IPAs", isDirectory: true)
    }

    nonisolated static func storedIPAURL(bundleID: String) -> URL {
        let dir = archiveDir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 原始 Bundle ID 来自 IPA 的 Info.plist、未经校验：含 ../ 的
        // 恶意 ID 经 safeComponent 改哈希名，拼不出穿越路径；
        // 合规 ID 与旧版同名，旧存档照常找到。
        return dir.appendingPathComponent("\(SKFileOps.safeComponent(bundleID)).ipa")
    }

    nonisolated static func storeIPA(from source: URL, bundleID: String) throws {
        let dest = storedIPAURL(bundleID: bundleID)
        guard SKFileOps.isPath(dest, inside: archiveDir) else {
            throw InstallFlowError.message("存档路径不合规，已拒绝存档。")
        }
        // 建副本/槽位换绑的来源就是存档原包本身：同路径不删不拷，
        // 否则先删后拷会把原包删没。
        if source.standardizedFileURL.path == dest.standardizedFileURL.path {
            return
        }
        // 先拷到同目录临时文件再原子替换：拷贝失败不丢旧存档，
        // 并发读也读不到半成品。调用方负责移后台（大包拷贝）。
        let tmp = archiveDir.appendingPathComponent(".sk-storing-\(UUID().uuidString).ipa")
        do {
            try FileManager.default.copyItem(at: source, to: tmp)
            if FileManager.default.fileExists(atPath: dest.path) {
                _ = try FileManager.default.replaceItemAt(dest, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: dest)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    // MARK: - 包内描述文件

    private static func embeddedProfilePlist() -> [String: Any]? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)) else { return nil }
        let xml = data.subdata(in: start.lowerBound..<end.upperBound)
        return (try? PropertyListSerialization.propertyList(from: xml, format: nil)) as? [String: Any]
    }

    static func embeddedProfileExpiration() -> Date? {
        embeddedProfilePlist()?["ExpirationDate"] as? Date
    }

    static func embeddedProfileTeamID() -> String? {
        (embeddedProfilePlist()?["TeamIdentifier"] as? [String])?.first
    }
}

// MARK: - 续签任务持久化与自更新恢复（0.3.2，GPT 6.3 评估吸收）

/// 单次签装/续签任务记录，落盘 UserDefaults。续签自己会覆盖安装本 App，
/// 进程可能被系统重启；启动时把上次停在 running 的任务标 interrupted，
/// 首页/日志能看到「上次续签中断在哪」，不误报成功。
struct RenewalTaskRecord: Codable, Identifiable {
    enum State: String, Codable { case running, succeeded, failed, interrupted }
    var id: String
    var bundleID: String
    var name: String
    var kind: String          // 签装 / 续签 / 续签自己 / 仅刷新描述文件（探针）
    var state: State
    var startedAt: Date
    var finishedAt: Date?
    var detail: String = ""
}

@MainActor
enum RenewalTaskStore {
    private static let key = "renewal.tasks.v1"
    private static let keep = 30

    static func load() -> [RenewalTaskRecord] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([RenewalTaskRecord].self, from: data)
        else { return [] }
        return decoded
    }

    private static func save(_ tasks: [RenewalTaskRecord]) {
        if let data = try? JSONEncoder().encode(Array(tasks.prefix(keep))) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    @discardableResult
    static func begin(bundleID: String, name: String, kind: String) -> String {
        let task = RenewalTaskRecord(id: UUID().uuidString, bundleID: bundleID,
                                     name: name, kind: kind, state: .running,
                                     startedAt: Date())
        save([task] + load())
        TaskQueueStore.shared.signBegan(id: task.id, bundleID: bundleID,
                                        name: name, kind: kind)
        return task.id
    }

    /// queueState 非空时覆盖处理队列状态（如等回环发送 = 等待中，不是失败）。
    static func finish(id: String, succeeded: Bool, detail: String,
                       queueState: QueueRecord.State? = nil) {
        var tasks = load()
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[i].state = succeeded ? .succeeded : .failed
        tasks[i].finishedAt = Date()
        tasks[i].detail = detail
        save(tasks)
        TaskQueueStore.shared.signFinished(
            id: id,
            state: queueState ?? (succeeded ? .done : .failed),
            detail: detail)
    }

    /// 启动恢复：上次进程死在 running 的任务标 interrupted 并写日志。
    /// 返回被中断的任务（供首页提示），无则空。
    @discardableResult
    static func recoverInterrupted() -> [RenewalTaskRecord] {
        var tasks = load()
        var interrupted: [RenewalTaskRecord] = []
        for i in tasks.indices where tasks[i].state == .running {
            tasks[i].state = .interrupted
            tasks[i].finishedAt = Date()
            tasks[i].detail = "进程中断（自更新重启或被系统回收），结果未确认，请核对到期时间后再决定是否重试"
            interrupted.append(tasks[i])
        }
        if !interrupted.isEmpty {
            save(tasks)
            for task in interrupted {
                SharedLog.add("续签任务", "上次「\(task.kind) \(task.name)」中断未确认结果，启动时已标记")
            }
        }
        return interrupted
    }

    static var lastTask: RenewalTaskRecord? { load().first }
}
