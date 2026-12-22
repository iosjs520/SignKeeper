// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import PhotosUI
import SwiftUI
import UIKit

/// 分身 / 主屏幕槽位 / 快照回滚（0.6.8 批次4）。
/// 探针结论（CONTAINER-PROBE-20261220.md）：真容器（宿主进程内
/// dlopen 客体）会让客体读到签名工具沙盒里的账号材料与私钥，
/// 公开产品不做、不画假按钮。本批做桌面独立真隔离：
/// - 副本：改 Bundle ID 后缀独立签装，系统建独立数据容器与
///   钥匙串组；占桌面名额、吃 App ID 额度，如实提示。
/// - 槽位：固定 Bundle ID，新应用签进槽位覆盖替换，不新增
///   名额、复用已注册 App ID；继承数据容器，替换前警告。
/// - 快照：已签记录+存档原包+改包配置，导出/导入复用备份
///   加密引擎；不含目标 App 容器数据（沙盒无权限读，如实说明）。

// MARK: - 槽位

struct SlotRecord: Codable, Identifiable {
    var id: String
    var label: String
    /// 固定 Bundle ID（槽位本体，换绑不换 ID）
    var bundleID: String
    var createdAt: Date
    var occupantName: String?
    var occupantOriginalBundleID: String?
    var lastBoundAt: Date?
}

@MainActor
final class SlotStore: ObservableObject {
    static let shared = SlotStore()
    // sk. 前缀：整包备份偏好白名单自动带上槽位登记
    private let key = "sk.slots.v1"
    @Published private(set) var slots: [SlotRecord] = []

    private init() { reload() }

    func reload() {
        // 无数据/解不出必须清内存：备份恢复后偏好键被清掉时，
        // 旧槽位不能留在内存里「复活」并被下次 persist 写回。
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode(
               [SlotRecord].self, from: data) {
            slots = decoded
        } else {
            slots = []
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(slots) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    func slot(id: String) -> SlotRecord? { slots.first { $0.id == id } }

    /// 建槽位。若该 Bundle ID 已有已签记录，直接认领为槽位占用者
    /// （记录标 slotID），桌面 App 不动。
    @discardableResult
    func create(label: String, bundleID: String) -> SlotRecord {
        var slot = SlotRecord(id: UUID().uuidString, label: label,
                              bundleID: bundleID, createdAt: Date())
        if let occupant = SignedAppsStore.shared.record(bundleID: bundleID) {
            slot.occupantName = occupant.name
            slot.occupantOriginalBundleID =
                occupant.originalBundleID ?? occupant.bundleID
            slot.lastBoundAt = occupant.signedAt
            var updated = occupant
            updated.slotID = slot.id
            SignedAppsStore.shared.upsert(updated)
        }
        slots.append(slot)
        persist()
        SharedLog.add("槽位", "新建槽位「\(label)」(\(bundleID))\(slot.occupantName.map { "，认领现有 App「\($0)」" } ?? "，空槽位")")
        return slot
    }

    func markOccupant(slotID: String, name: String,
                      originalBundleID: String) {
        guard let i = slots.firstIndex(where: { $0.id == slotID })
        else { return }
        slots[i].occupantName = name
        slots[i].occupantOriginalBundleID = originalBundleID
        slots[i].lastBoundAt = Date()
        persist()
    }

    /// 只删槽位登记：桌面 App 与已注册 App ID 都不动
    /// （App ID 额度等 7 天滚动过期才释放）。
    func remove(_ slot: SlotRecord) {
        slots.removeAll { $0.id == slot.id }
        if var occupant = SignedAppsStore.shared.record(
            bundleID: slot.bundleID), occupant.slotID == slot.id {
            occupant.slotID = nil
            SignedAppsStore.shared.upsert(occupant)
        }
        persist()
        SharedLog.add("槽位", "已删除槽位登记「\(slot.label)」(\(slot.bundleID))，桌面 App 未动")
    }
}

// MARK: - 快照

struct SnapshotRecord: Codable, Identifiable {
    var id: String
    /// 桌面 Bundle ID（回滚覆盖的目标）
    var bundleID: String
    var originalBundleID: String
    var name: String
    var version: String
    var label: String
    var createdAt: Date
    /// 拍快照时的已签记录（含改包定制/副本槽位归属）
    var record: SignedAppRecord
    /// 快照原包文件名（Documents/Snapshots/ 下），nil = 无原包不能回滚
    var ipaFileName: String?
    var ipaSize: Int64 = 0
    var ipaSHA256: String?
}

@MainActor
final class SnapshotStore: ObservableObject {
    static let shared = SnapshotStore()
    private let key = "sk.snapshots.v1"
    @Published private(set) var snapshots: [SnapshotRecord] = []
    /// 正在拍快照的 bundleID（防重复点建重复快照，#20）
    @Published private(set) var creatingBundleIDs: Set<String> = []
    /// 正在回滚准备/执行的快照 id（in-flight 守卫，#19）
    @Published private(set) var rollbackInFlightID: String?

    private init() { reload() }

    static var dir: URL { SKDirs.dir("Snapshots") }

    func reload() {
        // 同槽位：无数据清内存，防备份恢复后旧快照复活。
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode(
               [SnapshotRecord].self, from: data) {
            snapshots = decoded.sorted { $0.createdAt > $1.createdAt }
        } else {
            snapshots = []
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(snapshots) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    func snapshots(for bundleID: String) -> [SnapshotRecord] {
        snapshots.filter { $0.bundleID == bundleID }
    }

    func ipaURL(for snapshot: SnapshotRecord) -> URL? {
        // 路径字段净化（#39）：只认单段 .ipa 文件名，
        // 恢复的元数据带 ../ 也拼不出快照目录外。
        guard let name = snapshot.ipaFileName,
              name == (name as NSString).lastPathComponent,
              name.lowercased().hasSuffix(".ipa"),
              !name.hasPrefix(".") else { return nil }
        return Self.dir.appendingPathComponent(name)
    }

    /// 一键快照：拷贝当前存档原包 + 记录。原包不在本机则拒绝
    /// （没有原包的快照回滚不了，不做假快照）。
    /// 拷贝+SHA256 整包校验移后台（0.7.1），不冻主线程；
    /// 调用方先给「正在拍快照」反馈。
    func create(record: SignedAppRecord, label: String) async
        -> (SnapshotRecord?, String?) {
        guard !creatingBundleIDs.contains(record.bundleID) else {
            return (nil, "「\(record.name)」的快照正在拍，等拍完再点，不重复建。")
        }
        creatingBundleIDs.insert(record.bundleID)
        defer { creatingBundleIDs.remove(record.bundleID) }
        guard !record.isSelf else {
            return (nil, "续签管家自己不拍快照（自己续签走首页，版本更新靠覆盖装新版）。")
        }
        guard let archive = BackupStore.archiveURL(for: record) else {
            return (nil, "找不到「\(record.name)」的存档原包，拍不了快照。去导入页重新导入原 IPA 签一次，之后就能拍。")
        }
        let id = UUID().uuidString
        let fileName = "\(id).ipa"
        let dest = Self.dir.appendingPathComponent(fileName)
        do {
            let (size, sha) = try await Task.detached(
                priority: .userInitiated) { () -> (Int64, String) in
                // 先拷临时名再改名落位（#20），并发读不到半成品
                let staging = dest.appendingPathExtension(
                    "tmp-\(UUID().uuidString)")
                do {
                    try FileManager.default.copyItem(at: archive, to: staging)
                    try FileManager.default.moveItem(at: staging, to: dest)
                } catch {
                    try? FileManager.default.removeItem(at: staging)
                    throw error
                }
                let size = Int64((try dest.resourceValues(
                    forKeys: [.fileSizeKey])).fileSize ?? 0)
                let sha = try BackupEngine.sha256(ofFile: dest)
                return (size, sha)
            }.value
            let snapshot = SnapshotRecord(
                id: id, bundleID: record.bundleID,
                originalBundleID: record.originalBundleID ?? record.bundleID,
                name: record.name, version: record.version,
                label: label, createdAt: Date(), record: record,
                ipaFileName: fileName, ipaSize: size, ipaSHA256: sha)
            snapshots.insert(snapshot, at: 0)
            persist()
            SharedLog.add("快照", "已拍快照：\(record.name) \(record.version)（原包 \(SourcesStore.sizeText(size))，不含容器数据）")
            return (snapshot, nil)
        } catch {
            try? FileManager.default.removeItem(at: dest)
            return (nil, "拍快照失败：\(error.localizedDescription)。检查剩余存储后重试。")
        }
    }

    /// 返回错误文案，nil = 已删。回滚/拍摄中禁删；文件删失败
    /// 不删记录、不报已删（#20/#17 同类）。
    @discardableResult
    func delete(_ snapshot: SnapshotRecord) -> String? {
        if rollbackInFlightID == snapshot.id {
            return "这份快照正在回滚，等回滚完成再删。"
        }
        if creatingBundleIDs.contains(snapshot.bundleID) {
            return "正在给「\(snapshot.name)」拍快照，等拍完再删。"
        }
        if let url = ipaURL(for: snapshot),
           FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                return "快照原包删不掉（\(error.localizedDescription)），记录保留。检查存储后重试。"
            }
        }
        snapshots.removeAll { $0.id == snapshot.id }
        persist()
        SharedLog.add("快照", "已删除快照：\(snapshot.name) \(snapshot.version)")
        return nil
    }

    /// 回滚第一步（#19）：只校验 SHA256，不动共享存档。
    /// 调用方确认签装不忙后再 commitRollbackArchive 替换存档，
    /// 避免准备期间另一任务启动、回滚静默失败但存档已换旧版。
    func verifyRollback(_ snapshot: SnapshotRecord) async -> String? {
        guard CustomizeEngine.validBundleID(snapshot.originalBundleID),
              CustomizeEngine.validBundleID(snapshot.bundleID) else {
            return "快照的 Bundle ID 不合法，已停止回滚，现有存档没动。"
        }
        guard let url = ipaURL(for: snapshot),
              FileManager.default.fileExists(atPath: url.path) else {
            return "这份快照没有原包（导入时备份里就没有），不能回滚。只能看记录。"
        }
        guard let expected = snapshot.ipaSHA256 else { return nil }
        let ok = await Task.detached(priority: .userInitiated) {
            (try? BackupEngine.sha256(ofFile: url))?
                .lowercased() == expected.lowercased()
        }.value
        return ok ? nil
            : "快照原包校验（SHA256）没通过，文件可能损坏，已停止回滚，现有存档没动。"
    }

    /// 回滚第二步：把快照原包原子替换进共享存档（#19/#20），
    /// 并把替换前的存档备份到临时文件返回；签装 scope 没抢到时
    /// 调用方用 restoreArchiveBackup 还原，不留旧版存档。
    /// 返回 (存档备份URL, 错误文案)。
    func commitRollbackArchive(_ snapshot: SnapshotRecord) async
        -> (backupURL: URL?, error: String?) {
        guard let url = ipaURL(for: snapshot) else {
            return (nil, "这份快照没有原包，不能回滚。")
        }
        let dest = SignedAppsStore.storedIPAURL(
            bundleID: snapshot.originalBundleID)
        return await Task.detached(priority: .userInitiated) {
            () -> (URL?, String?) in
            let fm = FileManager.default
            var backup: URL?
            do {
                if fm.fileExists(atPath: dest.path) {
                    let backupURL = fm.temporaryDirectory
                        .appendingPathComponent(
                            "sk-archive-backup-\(UUID().uuidString).ipa")
                    try fm.copyItem(at: dest, to: backupURL)
                    backup = backupURL
                }
                try Self.atomicReplace(source: url, dest: dest)
                return (backup, nil)
            } catch {
                if let backup { try? fm.removeItem(at: backup) }
                return (nil,
                        "快照原包恢复回存档失败：\(error.localizedDescription)。现有存档没动。")
            }
        }.value
    }

    /// 还原 commit 前的存档（回滚没抢到签装 scope 时用）。
    func restoreArchiveBackup(_ backupURL: URL?,
                              snapshot: SnapshotRecord) async {
        guard let backupURL else { return }
        let dest = SignedAppsStore.storedIPAURL(
            bundleID: snapshot.originalBundleID)
        await Task.detached(priority: .userInitiated) {
            try? Self.atomicReplace(source: backupURL, dest: dest)
            try? FileManager.default.removeItem(at: backupURL)
        }.value
    }

    /// 拷贝到目标同目录临时名再原子替换（#20）：并发读到的
    /// 要么旧存档要么新存档，不会缺失/半成品；失败旧存档还在。
    nonisolated static func atomicReplace(source: URL, dest: URL) throws {
        let fm = FileManager.default
        if source.standardizedFileURL.path
            == dest.standardizedFileURL.path { return }
        let staging = dest.deletingLastPathComponent()
            .appendingPathComponent(
                ".sk-staging-\(UUID().uuidString).ipa")
        do {
            try fm.copyItem(at: source, to: staging)
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: dest)
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    func beginRollback(_ snapshot: SnapshotRecord) -> Bool {
        guard rollbackInFlightID == nil else { return false }
        rollbackInFlightID = snapshot.id
        return true
    }

    func endRollback(_ snapshot: SnapshotRecord) {
        if rollbackInFlightID == snapshot.id {
            rollbackInFlightID = nil
        }
    }

    /// 导入快照文件时接管原包（新 id 落盘，避免与现有快照撞名）。
    /// 无哈希时补算移后台（#51），不冻主线程。
    func adoptImported(_ snapshot: SnapshotRecord, ipaTempURL: URL)
        async throws -> SnapshotRecord {
        var adopted = Self.sanitized(snapshot)
        adopted.id = UUID().uuidString
        let fileName = "\(adopted.id).ipa"
        let dest = Self.dir.appendingPathComponent(fileName)
        try FileManager.default.moveItem(at: ipaTempURL, to: dest)
        adopted.ipaFileName = fileName
        adopted.ipaSize = Int64((try? dest.resourceValues(
            forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        if adopted.ipaSHA256 == nil {
            adopted.ipaSHA256 = await Task.detached(
                priority: .userInitiated) {
                try? BackupEngine.sha256(ofFile: dest)
            }.value
        }
        snapshots.insert(adopted, at: 0)
        persist()
        return adopted
    }

    func adoptRecordOnly(_ snapshot: SnapshotRecord) {
        var adopted = Self.sanitized(snapshot)
        adopted.id = UUID().uuidString
        adopted.ipaFileName = nil
        adopted.ipaSize = 0
        snapshots.insert(adopted, at: 0)
        persist()
    }

    /// 恢复元数据净化（#39）：插件文件名只认单段安全 .dylib，
    /// 不合规的注入项剔除；名称剥路径分隔符。
    static func sanitized(_ snapshot: SnapshotRecord) -> SnapshotRecord {
        var out = snapshot
        out.record = sanitizedRecord(snapshot.record)
        return out
    }

    static func sanitizedRecord(_ record: SignedAppRecord)
        -> SignedAppRecord {
        var out = record
        if var customize = out.customize,
           let plugins = customize.injectPlugins {
            customize.injectPlugins = plugins.compactMap { plugin in
                let stored = plugin.storedFileName
                guard stored == (stored as NSString).lastPathComponent,
                      stored.lowercased().hasSuffix(".dylib"),
                      !stored.hasPrefix(".") else { return nil }
                var cleaned = plugin
                cleaned.name = PluginStore.safeDylibName(plugin.name)
                return cleaned
            }
            if customize.injectPlugins?.isEmpty == true {
                customize.injectPlugins = nil
            }
            out.customize = customize
        }
        return out
    }
}

// MARK: - 名额口径

enum CloneQuota {
    /// 免费账号桌面名额文案（与首页同一口径：每台最多 3 个、
    /// 多 ID 不叠加；付费/证书模式不限此项）。
    @MainActor
    static var headline: String {
        if SignModeStore.isCertificate {
            return "当前自备证书模式：桌面名额以描述文件为准，不吃免费 ID 的 3 个上限。"
        }
        let accounts = AccountManager.shared.savedRecords
        guard let primary = accounts.first(where: { $0.isPrimary })
                ?? accounts.first else {
            return "账号池为空：先添加 Apple ID 或切自备证书模式，才能建副本/换绑槽位。"
        }
        if [1, 2].contains(primary.teamTypeRaw ?? 3) {
            return "付费账号：桌面名额不限，App ID 也没有免费版 10 个上限。"
        }
        let used = SignedAppsStore.shared.usedSlots(accountID: primary.id)
        return "免费 ID 桌面名额 \(used)/3（含续签管家、原版、副本、槽位各算 1 个，多 ID 不叠加）。"
            + (used >= 3 ? "名额已满：先删一个桌面 App 再建副本，或用槽位换绑（不新增名额）。" : "还可再装 \(3 - used) 个。")
    }

    static func appIDText(extensionCount: Int, reuse: Bool) -> String {
        if SignModeStore.isCertificate {
            return "自备证书模式不吃免费 ID 的 App ID 额度；新 Bundle ID 能不能签看描述文件覆盖范围（通配可签、精确 ID 会被改成描述文件的 ID 并移除扩展），签前会校验并说明。"
        }
        if reuse {
            return "复用槽位已注册的 Bundle ID，一般不烧新 App ID 额度（苹果侧计数不公开，不打包票；超过 7 天没用过可能重新计数）。"
        }
        return "新 Bundle ID 要吃 App ID 额度：主 App + \(extensionCount) 个扩展 = \(1 + extensionCount) 个（免费 ID 7 天滚动最多 10 个，删 App 不释放、等滚动过期；本机拿不到苹果侧已用数）。"
    }
}

// MARK: - 签装进度（副本/槽位/回滚共用，与导入页同一口径）

struct CloneInstallerProgress: View {
    @ObservedObject private var installer = SignInstallManager.shared
    var body: some View {
        if installer.isBusy || !installer.steps.isEmpty {
            Section("签装进度") {
                ForEach(installer.steps) { step in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: icon(step.state))
                            .foregroundStyle(color(step.state))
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
                    Label("联网准备已完成。现在连上 Wi-Fi，或开飞行模式（回环工具保持开着），回环一通自动发送安装；装完记得关飞行模式。",
                          systemImage: "airplane.circle")
                        .font(.subheadline).foregroundStyle(SKPalette.warning)
                    Button("先停下，稍后发送（已签包已缓存）") {
                        installer.cancelWaiting()
                    }
                    .buttonStyle(.borderless)
                }
                Text("任务状态也在设置 → 文件与传输 → 处理队列里。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        if let error = installer.errorText {
            ErrorCard(message: error)
        }
    }

    private func icon(_ state: SignInstallManager.StepItem.State) -> String {
        switch state {
        case .pending: return "circle"
        case .running: return "arrow.triangle.2.circlepath.circle"
        case .done: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.circle.fill"
        }
    }

    private func color(_ state: SignInstallManager.StepItem.State) -> Color {
        switch state {
        case .pending: return .secondary
        case .running: return SKPalette.warning
        case .done: return SKPalette.healthy
        case .warning: return SKPalette.warning
        case .failed: return SKPalette.critical
        }
    }
}

// MARK: - 主页：分身 · 槽位 · 快照

struct CloneSlotSnapshotView: View {
    @ObservedObject private var signed = SignedAppsStore.shared
    @ObservedObject private var slots = SlotStore.shared
    @ObservedObject private var snapshots = SnapshotStore.shared
    @ObservedObject private var installer = SignInstallManager.shared
    @State private var cloneSource: SignedAppRecord?
    @State private var showCreateSlot = false
    @State private var bindSlot: SlotRecord?
    @State private var exportSnapshot: SnapshotRecord?
    @State private var message: String?
    @State private var pendingDeleteClone: SignedAppRecord?
    @State private var pendingDeleteSlot: SlotRecord?
    @State private var pendingDeleteSnapshot: SnapshotRecord?
    @State private var pendingRollback: SnapshotRecord?
    @State private var showImporter = false
    @State private var restoreFile: URL?
    @State private var shareItem: ShareItem?

    private var clones: [SignedAppRecord] {
        signed.records.filter { $0.isClone }
            .sorted { $0.name < $1.name }
    }
    private var cloneSources: [SignedAppRecord] {
        signed.records.filter { !$0.isSelf }
            .sorted { $0.name < $1.name }
    }

    var body: some View {
        List {
            Section("名额与额度") {
                Text(CloneQuota.headline).font(SKText.secondary)
                Text("副本占 1 个桌面名额并吃 App ID 额度；槽位换绑不新增名额、复用已注册 ID。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let message {
                Section {
                    Text(message).font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            cloneSection
            slotSection
            snapshotSection
            CloneInstallerProgress()
            boundarySection
        }
        .skListStyle()
        .navigationTitle("分身 · 槽位 · 快照")
        .onAppear {
            WorkbenchStore.shared.refresh()
            BackupStore.shared.refresh()
        }
        .sheet(item: $cloneSource) { source in
            CreateCloneSheet(source: source)
        }
        .sheet(isPresented: $showCreateSlot) { CreateSlotSheet() }
        .onReceive(NotificationCenter.default.publisher(
            for: .skAppLockDismissSheets)) { _ in
            cloneSource = nil; showCreateSlot = false; bindSlot = nil
            exportSnapshot = nil; showImporter = false
            restoreFile = nil; shareItem = nil
        }
        .sheet(item: $bindSlot) { slot in BindSlotSheet(slot: slot) }
        .sheet(item: $exportSnapshot) { snapshot in
            SnapshotExportSheet(snapshot: snapshot) { url, error in
                exportSnapshot = nil
                if let url {
                    message = "快照已加密导出：\(url.lastPathComponent)，建议分享保存到电脑/网盘。"
                    shareItem = ShareItem(url: url)
                } else if let error {
                    message = error
                }
            }
        }
        .sheet(item: $shareItem) { item in ShareSheet(items: [item.url]) }
        .sheet(isPresented: $showImporter) {
            WorkbenchDocumentPicker { urls in
                showImporter = false
                guard let url = urls.first else { return }
                importSnapshotFile(url)
            } onCancel: { showImporter = false }
            .ignoresSafeArea()
        }
        .sheet(item: Binding(
            get: { restoreFile.map { ShareItem(url: $0) } },
            set: { if $0 == nil { restoreFile = nil } })) { item in
            RestoreFlowView(fileURL: item.url) { result in
                restoreFile = nil
                if let result { message = result }
                snapshots.reload()
            }
        }
        .confirmationDialog("删除副本记录？", isPresented: Binding(
            get: { pendingDeleteClone != nil },
            set: { if !$0 { pendingDeleteClone = nil } }),
            titleVisibility: .visible) {
            Button("删除记录", role: .destructive) {
                if let clone = pendingDeleteClone {
                    signed.remove(bundleID: clone.bundleID)
                    message = "已删除副本「\(clone.name)」的记录。桌面上的副本 App 还在，要腾名额去桌面长按删除它（数据随之删除）；App ID 额度等 7 天滚动过期才释放。"
                }
                pendingDeleteClone = nil
            }
            Button("取消", role: .cancel) { pendingDeleteClone = nil }
        } message: {
            Text("只删续签管家里的记录，不删桌面 App、不释放 App ID 额度。原版与其它副本的存档原包不受影响。")
        }
        .confirmationDialog("删除槽位登记？", isPresented: Binding(
            get: { pendingDeleteSlot != nil },
            set: { if !$0 { pendingDeleteSlot = nil } }),
            titleVisibility: .visible) {
            Button("删除登记", role: .destructive) {
                if let slot = pendingDeleteSlot {
                    slots.remove(slot)
                    message = "已删除槽位「\(slot.label)」登记，桌面 App 未动。之后再建同 ID 槽位可重新认领它。"
                }
                pendingDeleteSlot = nil
            }
            Button("取消", role: .cancel) { pendingDeleteSlot = nil }
        } message: {
            Text("只删登记，不删桌面 App。槽位 ID 已注册的 App ID 额度等 7 天滚动过期才释放。")
        }
        .confirmationDialog("删除这份快照？", isPresented: Binding(
            get: { pendingDeleteSnapshot != nil },
            set: { if !$0 { pendingDeleteSnapshot = nil } }),
            titleVisibility: .visible) {
            Button("删除快照", role: .destructive) {
                if let snapshot = pendingDeleteSnapshot {
                    message = snapshots.delete(snapshot)
                        ?? "已删除快照「\(snapshot.name) \(snapshot.version)」。导出过的加密文件不受影响。"
                }
                pendingDeleteSnapshot = nil
            }
            Button("取消", role: .cancel) { pendingDeleteSnapshot = nil }
        } message: {
            Text("只删手机里这份快照原包与记录，不动桌面 App 与当前存档。")
        }
        .confirmationDialog("回滚到这份快照？", isPresented: Binding(
            get: { pendingRollback != nil },
            set: { if !$0 { pendingRollback = nil } }),
            titleVisibility: .visible) {
            Button("回滚并重签装", role: .destructive) {
                if let snapshot = pendingRollback {
                    rollback(snapshot)
                }
                pendingRollback = nil
            }
            Button("取消", role: .cancel) { pendingRollback = nil }
        } message: {
            Text(rollbackWarning)
        }
    }

    private var rollbackWarning: String {
        guard let snapshot = pendingRollback else { return "" }
        var text = "把「\(snapshot.name)」恢复到快照版本 \(snapshot.version) 并重签装覆盖桌面 App。数据容器保留（同 ID 同团队），但旧版本读新版本写过的数据可能闪退或损坏；快照不含容器数据，回滚救不回数据。建议先给当前版本也拍一份快照再回滚。"
        let shared = signed.records.filter {
            $0.bundleID != snapshot.bundleID
                && ($0.originalBundleID ?? $0.bundleID)
                    == snapshot.originalBundleID
        }
        if !shared.isEmpty {
            text += "注意：存档原包与\(shared.map(\.name).joined(separator: "、"))共用，回滚后它们下次续签也会变成快照版本。"
        }
        return text
    }

    private func rollback(_ snapshot: SnapshotRecord) {
        // in-flight 守卫 + 先验签装不忙再替换共享存档（#19）
        guard snapshots.beginRollback(snapshot) else {
            message = "已有快照回滚在进行，等它完成再回滚。"
            return
        }
        guard !installer.isBusy else {
            snapshots.endRollback(snapshot)
            message = "正在签装/续签，回滚未开始，现有存档没动。等当前任务完成再回滚。"
            return
        }
        message = "正在校验快照原包（SHA256）…大包要等一会儿，页面不会卡住。"
        Task {
            defer { snapshots.endRollback(snapshot) }
            if let error = await snapshots.verifyRollback(snapshot) {
                message = error
                return
            }
            guard !installer.isBusy else {
                message = "校验期间有签装任务启动，回滚未开始，现有存档没动。等它完成再回滚。"
                return
            }
            let (backupURL, commitError) =
                await snapshots.commitRollbackArchive(snapshot)
            if let commitError {
                message = commitError
                return
            }
            // 替换存档期间若有任务抢先启动：还原原存档，
            // 不让后续续签意外用快照旧版（#19）。
            guard !installer.isBusy else {
                await snapshots.restoreArchiveBackup(
                    backupURL, snapshot: snapshot)
                message = "替换存档期间有签装任务启动，已还原原存档，回滚未执行。等它完成再回滚。"
                return
            }
            if let backupURL {
                try? FileManager.default.removeItem(at: backupURL)
            }
            message = nil
            await installer.rollbackSnapshot(snapshot)
        }
    }

    private func importSnapshotFile(_ url: URL) {
        if url.deletingLastPathComponent().path == SKDirs.backups.path {
            restoreFile = url
            return
        }
        Task {
            // 原子占名（#55）：并发同名导入不撞路径
            let dest = await Task.detached(priority: .userInitiated) {
                () -> URL? in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                for attempt in 0..<5 {
                    let name = attempt == 0
                        ? url.lastPathComponent
                        : "\(url.deletingPathExtension().lastPathComponent)-\(String(UUID().uuidString.prefix(8)).lowercased()).\(url.pathExtension)"
                    let target = attempt == 0
                        ? WorkbenchStore.uniqueDestination(
                            in: SKDirs.backups, name: name)
                        : SKDirs.backups.appendingPathComponent(name)
                    do {
                        try FileManager.default.copyItem(at: url, to: target)
                        return target
                    } catch let error as CocoaError
                        where error.code == .fileWriteFileExists {
                        continue
                    } catch {
                        return nil
                    }
                }
                return nil
            }.value
            if let dest {
                restoreFile = dest
            } else {
                message = "快照文件导入失败：拷贝不进来。确认文件还在、手机存储够，再试一次。"
            }
        }
    }

    // MARK: 副本

    private var cloneSection: some View {
        Section {
            if clones.isEmpty {
                Text("还没有副本。给已签 App 建副本后，桌面多一个独立 App，数据、钥匙串、权限都与原版隔离（系统独立容器）。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(clones) { clone in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(clone.name).font(SKText.rowTitle).lineLimit(1)
                        Spacer()
                        Text("副本").font(SKText.badge)
                            .foregroundStyle(SKPalette.healthy)
                    }
                    Text("\(clone.bundleID) · v\(clone.version) · 来源 \(clone.cloneOf ?? "")")
                        .font(SKText.footnote)
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(SKPalette.inkSecondary)
                    Text("到期 \(clone.profileExpiration.formatted(date: .abbreviated, time: .shortened))")
                        .font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkSecondary)
                    HStack(spacing: 18) {
                        Button("续签副本") {
                            Task { await installer.renew(clone) }
                        }
                        .disabled(installer.isBusy)
                        Button("拍快照") { takeSnapshot(clone) }
                            .disabled(installer.isBusy
                                      || snapshots.creatingBundleIDs
                                          .contains(clone.bundleID))
                        Button("删除记录", role: .destructive) {
                            pendingDeleteClone = clone
                        }
                        .disabled(installer.isBusy)
                    }
                    .font(.footnote)
                    .buttonStyle(SKSmallButtonStyle())
                }
                .padding(.vertical, 2)
            }
            if cloneSources.isEmpty {
                Text("还没有已签 App。先在导入页签装一个，再回来建副本。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(cloneSources) { source in
                Button { cloneSource = source } label: {
                    Label("给「\(source.name)」建副本",
                          systemImage: "plus.square.on.square")
                }
                .buttonStyle(.borderless)
                .disabled(installer.isBusy)
            }
        } header: {
            Text("多开副本 / 分身")
        } footer: {
            Text("副本是改 Bundle ID 后缀独立签装的真 App：独立数据容器、独立钥匙串、独立权限弹窗。代价：占桌面名额、吃 App ID 额度；URL 跳转/推送/App Group 可能与原版冲突或失效。数据隔离不等于账号防封，登录与否由目标 App 决定。")
        }
    }

    // MARK: 槽位

    private var slotSection: some View {
        Section {
            if slots.slots.isEmpty {
                Text("还没有槽位。槽位是一个固定 Bundle ID 的桌面位置：把新应用签进槽位覆盖替换，不新增名额、复用已注册 App ID。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(slots.slots) { slot in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(slot.label).font(SKText.rowTitle).lineLimit(1)
                        Spacer()
                        Text(slot.occupantName == nil ? "空槽位" : "槽位")
                            .font(SKText.badge)
                            .foregroundStyle(SKPalette.healthy)
                    }
                    Text(slot.bundleID).font(SKText.footnote)
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(SKPalette.inkSecondary)
                    Text(slot.occupantName.map {
                        "当前占用：\($0)\(slot.lastBoundAt.map { " · \($0.formatted(date: .abbreviated, time: .shortened)) 换绑" } ?? "")"
                    } ?? "还没装过应用，换绑第一个应用后开始占名额。")
                        .font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkSecondary)
                    HStack(spacing: 18) {
                        Button("换绑新应用") { bindSlot = slot }
                            .disabled(installer.isBusy)
                        if let occupant = signed.record(
                            bundleID: slot.bundleID) {
                            Button("续签") {
                                Task { await installer.renew(occupant) }
                            }
                            .disabled(installer.isBusy)
                            Button("拍快照") { takeSnapshot(occupant) }
                                .disabled(installer.isBusy
                                          || snapshots.creatingBundleIDs
                                              .contains(occupant.bundleID))
                        }
                        Button("删除登记", role: .destructive) {
                            pendingDeleteSlot = slot
                        }
                    }
                    .font(.footnote)
                    .buttonStyle(SKSmallButtonStyle())
                }
                .padding(.vertical, 2)
            }
            Button { showCreateSlot = true } label: {
                Label("新建槽位", systemImage: "square.grid.2x2")
            }
            .buttonStyle(.borderless)
        } header: {
            Text("主屏幕槽位（固定 ID 复用）")
        } footer: {
            Text("换绑要重新签装发送（两阶段不变），不是点一下秒换。新应用继承槽位数据容器：同 ID 保数据，但不同 App 数据不兼容可能闪退/损坏，换绑前会警告并可先拍快照。换签名团队覆盖会被系统拒绝。")
        }
    }

    // MARK: 快照

    private var snapshotSection: some View {
        Section {
            if snapshots.snapshots.isEmpty {
                Text("还没有快照。更新 App 前一键拍一份：记录+原包+改包配置存下来，更新出问题可回滚到快照版本重签装。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(snapshots.snapshots) { snapshot in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("\(snapshot.name) \(snapshot.version)")
                            .lineLimit(1)
                            .font(SKText.rowTitle)
                        Spacer()
                        Text(snapshot.ipaFileName == nil
                             ? "无原包" : SourcesStore.sizeText(snapshot.ipaSize))
                            .font(SKText.badge)
                            .foregroundStyle(SKPalette.inkSecondary)
                    }
                    Text("\(snapshot.createdAt.formatted(date: .abbreviated, time: .shortened))\(snapshot.label.isEmpty ? "" : " · \(snapshot.label)") · \(snapshot.bundleID)")
                        .font(SKText.footnote)
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(SKPalette.inkSecondary)
                    HStack(spacing: 18) {
                        Button("回滚到此快照") {
                            pendingRollback = snapshot
                        }
                        .disabled(installer.isBusy
                                  || snapshots.rollbackInFlightID != nil
                                  || snapshot.ipaFileName == nil)
                        Button("加密导出") { exportSnapshot = snapshot }
                        Button("删除", role: .destructive) {
                            pendingDeleteSnapshot = snapshot
                        }
                        .disabled(snapshots.rollbackInFlightID == snapshot.id
                                  || snapshots.creatingBundleIDs
                                      .contains(snapshot.bundleID))
                    }
                    .font(.footnote)
                    .buttonStyle(SKSmallButtonStyle())
                }
                .padding(.vertical, 2)
            }
            ForEach(cloneSources) { source in
                Button { takeSnapshot(source) } label: {
                    Label("给「\(source.name) \(source.version)」拍快照",
                          systemImage: "camera")
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.borderless)
                .disabled(installer.isBusy
                          || snapshots.creatingBundleIDs
                              .contains(source.bundleID))
            }
            Button { showImporter = true } label: {
                Label("从文件导入快照", systemImage: "tray.and.arrow.down")
            }
            .buttonStyle(.borderless)
        } header: {
            Text("快照回滚")
        } footer: {
            Text("快照含已签记录、存档原包与改包配置，不含目标 App 的容器数据：沙盒隔离，续签管家无权限直接读写其它 App 的数据与钥匙串。若目标 App 开了文件共享，可在文件 App 里看到它的文档，自行拷贝重要文件；没开就拿不到。导出用备份加密引擎（AES-256-GCM），导入先进快照列表、手动点回滚才覆盖。")
        }
    }

    private func takeSnapshot(_ record: SignedAppRecord) {
        message = "正在拍快照：拷贝原包并算校验…大包要等一会儿，页面不会卡住。"
        Task {
            let (snapshot, error) = await snapshots.create(
                record: record, label: "手动快照")
            if let snapshot {
                message = "已拍快照：\(snapshot.name) \(snapshot.version)（原包 \(SourcesStore.sizeText(snapshot.ipaSize))，不含容器数据）。更新前拍的这份，回滚在快照列表里点。"
            } else if let error {
                message = error
            }
        }
    }

    private var boundarySection: some View {
        Section("做不到的（如实说明）") {
            Text("真容器内运行（在续签管家进程里跑第三方 App）不做：客体代码能读到本 App 沙盒里的账号材料、证书私钥与配对文件，公开产品不能把钥匙串交给客体。虚拟钥匙串、替其它 App 建隔离宿主同样做不到（系统沙盒按 Bundle ID 建，无越狱改不了）。副本的系统级隔离比容器内目录隔离更强，代价是占名额。")
                .font(.footnote).foregroundStyle(.secondary)
            Text("整包备份带已签记录（含副本记录），槽位/快照登记与快照原包不进整包（防恢复他人备份静默改登记）；要搬快照用单份加密导出。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

// MARK: - 建副本

struct CreateCloneSheet: View {
    var source: SignedAppRecord
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var installer = SignInstallManager.shared
    @ObservedObject private var signed = SignedAppsStore.shared
    @State private var name = ""
    @State private var bundleID = ""
    @State private var iconItem: PhotosPickerItem?
    @State private var iconPNG: Data?
    @State private var limitExtensions = false
    @State private var keepExtensions: Set<String> = []
    @State private var started = false
    @State private var archiveInfo: IPAInfoResult?
    @State private var archiveParsing = false
    @State private var iconError: String?
    @State private var iconLoading = false
    @State private var iconGeneration = 0
    private var idValid: Bool {
        CustomizeEngine.validBundleID(bundleID)
            && bundleID != source.bundleID
            && signed.record(bundleID: bundleID) == nil
            && !SlotStore.shared.slots.contains { $0.bundleID == bundleID }
    }
    private var keptExtensionCount: Int {
        limitExtensions ? keepExtensions.count
            : (archiveInfo?.extensions.count ?? 0)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("副本信息") {
                    TextField("副本名称", text: $name)
                    TextField("副本 Bundle ID", text: $bundleID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !CustomizeEngine.validBundleID(bundleID) {
                        Text("Bundle ID 格式不对：至少两段、只用字母数字和连字符。")
                            .font(.footnote).foregroundStyle(SKPalette.critical)
                    } else if bundleID == source.bundleID {
                        Text("副本 ID 不能和原版一样，一样就是覆盖原版、不是副本。改个后缀。")
                            .font(.footnote).foregroundStyle(SKPalette.critical)
                    } else if signed.record(bundleID: bundleID) != nil {
                        Text("这个 ID 已有已签记录，换个后缀，避免覆盖已有 App。")
                            .font(.footnote).foregroundStyle(SKPalette.critical)
                    }
                    PhotosPicker(selection: $iconItem, matching: .images) {
                        Label(iconPNG == nil ? "换图标（可选，相册选图）"
                              : "图标已选，点这里重选",
                              systemImage: "photo")
                    }
                    if iconLoading {
                        HStack { ProgressView(); Text("正在处理图标…") }
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if iconPNG != nil {
                        Button("取消换图标", role: .destructive) {
                            iconGeneration += 1
                            iconLoading = false
                            iconPNG = nil
                        }
                    }
                    Text("来源：\(source.name) v\(source.version)（\(source.bundleID)）。副本用同一份存档原包改 ID 签装，桌面独立 App、独立数据容器。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let info = archiveInfo, !info.extensions.isEmpty {
                    Section("扩展（吃 App ID 额度）") {
                        Toggle("只保留勾选的扩展（关扩展省额度）",
                               isOn: $limitExtensions)
                        if limitExtensions {
                            ForEach(info.extensions) { ext in
                                Toggle(isOn: Binding(
                                    get: { keepExtensions.contains(ext.bundleID) },
                                    set: { on in
                                        if on {
                                            keepExtensions.insert(ext.bundleID)
                                        } else {
                                            keepExtensions.remove(ext.bundleID)
                                        }
                                    })) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(ext.name).lineLimit(1)
                                        Text(ext.bundleID).font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                            }
                        }
                        Text("保留 \(keptExtensionCount)/\(info.extensions.count) 个扩展。被关的扩展功能（小组件/分享等）会没。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("名额与额度（建之前看清）") {
                    Text(CloneQuota.headline).font(SKText.secondary)
                    Text(CloneQuota.appIDText(
                        extensionCount: keptExtensionCount, reuse: false))
                        .font(SKText.secondary)
                    Text("副本到期后单独续签（副本列表/首页都能续），续签复用同一 ID 保副本数据。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section {
                    StatefulButton(
                        title: installer.isBusy ? "建副本中…"
                            : "建副本并签装到桌面",
                        icon: "plus.square.on.square",
                        state: installer.isBusy ? .running
                            : (idValid && !name.isEmpty && !iconLoading
                               && archiveInfo != nil) ? .idle : .disabled) {
                        create()
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 16,
                                              bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    if archiveParsing {
                        HStack { ProgressView(); Text("正在读取存档原包…") }
                            .font(.footnote).foregroundStyle(.secondary)
                    } else if archiveInfo == nil {
                        Text("找不到存档原包，建不了副本。去导入页重新导入原 IPA 签一次。")
                            .font(.footnote).foregroundStyle(SKPalette.warning)
                    }
                    if let iconError {
                        Text(iconError).font(.footnote)
                            .foregroundStyle(SKPalette.critical)
                    }
                }
                CloneInstallerProgress()
            }
            .skListStyle()
            .navigationTitle("建副本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(started && !installer.isBusy ? "完成" : "取消") {
                        dismiss()
                    }
                }
            }
            .onAppear { prefill() }
            .onChange(of: iconItem) { _, item in
                guard let item else { return }
                // generation 防慢加载旧图覆盖新图（#20）；
                // 后台降采样缩 1024（#47），没处理完不许签装。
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
                        iconPNG = png
                        iconError = nil
                    } else {
                        iconError = "这张图读不进来，换一张相册图片再试（换图标没生效）。"
                    }
                }
            }
        }
    }

    private func prefill() {
        guard name.isEmpty else { return }
        var n = 1
        while signed.record(
            bundleID: "\(source.bundleID).clone\(n)") != nil {
            n += 1
        }
        bundleID = "\(source.bundleID).clone\(n)"
        name = n == 1 ? "\(source.name) 副本" : "\(source.name) 副本\(n)"
        let originalID = source.originalBundleID ?? source.bundleID
        archiveParsing = true
        Task {
            let parsed = try? await Task.detached(
                priority: .userInitiated) {
                try IPAParser.parse(
                    url: SignedAppsStore.storedIPAURL(bundleID: originalID))
            }.value
            archiveInfo = parsed
            keepExtensions = Set(parsed?.extensions.map(\.bundleID) ?? [])
            archiveParsing = false
        }
    }

    private func create() {
        var customize = source.customize ?? CustomizeOptions()
        customize.customName = name
        customize.customBundleID = bundleID
        customize.antiAssociation = nil
        if let iconPNG { customize.iconPNG = iconPNG }
        // 不限制 = 全保留（不继承来源的扩展勾选，界面计数与实际一致）
        customize.keepExtensionIDs = limitExtensions
            ? Array(keepExtensions) : nil
        started = true
        Task {
            await installer.createClone(source: source,
                                        customize: customize)
        }
    }
}

// MARK: - 建槽位

struct CreateSlotSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var signed = SignedAppsStore.shared
    @State private var label = ""
    @State private var bundleID = ""
    @State private var errorText: String?

    private var existingOccupant: SignedAppRecord? {
        signed.record(bundleID: bundleID)
    }
    private var duplicateSlot: Bool {
        SlotStore.shared.slots.contains { $0.bundleID == bundleID }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("槽位信息") {
                    TextField("槽位名称（如：常用槽位）", text: $label)
                    TextField("固定 Bundle ID", text: $bundleID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("随机生成一个 ID（降低撞 ID）") {
                        bundleID = Self.randomSlotID()
                    }
                    .buttonStyle(.borderless)
                    if !bundleID.isEmpty,
                       !CustomizeEngine.validBundleID(bundleID) {
                        Text("Bundle ID 格式不对：至少两段、只用字母数字和连字符。")
                            .font(.footnote).foregroundStyle(SKPalette.critical)
                    }
                    if duplicateSlot {
                        Text("已有同 ID 槽位，换一个 ID。")
                            .font(.footnote).foregroundStyle(SKPalette.critical)
                    }
                    if let occupant = existingOccupant {
                        Text("这个 ID 已有已签 App「\(occupant.name)」，建槽位会直接认领它为占用者，桌面 App 不动。")
                            .font(.footnote).foregroundStyle(SKPalette.warning)
                    }
                    if let errorText {
                        Text(errorText).font(.footnote)
                            .foregroundStyle(SKPalette.critical)
                    }
                }
                Section("说明") {
                    Text("槽位 ID 建议用自己域名反写；没域名就随机生成，降低被别的团队占用的概率（被占用时换绑会明确报错，不会偷偷换 ID）。空槽位不占名额，换绑第一个应用后占 1 个。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text(CloneQuota.headline).font(SKText.secondary)
                }
                Section {
                    StatefulButton(
                        title: "创建槽位", icon: "square.grid.2x2",
                        state: (!label.isEmpty
                                && CustomizeEngine.validBundleID(bundleID)
                                && !duplicateSlot) ? .idle : .disabled) {
                        SlotStore.shared.create(label: label,
                                                bundleID: bundleID)
                        dismiss()
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 16,
                                              bottom: 6, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
            .skListStyle()
            .navigationTitle("新建槽位")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                if label.isEmpty {
                    label = "槽位\(SlotStore.shared.slots.count + 1)"
                    bundleID = Self.randomSlotID()
                }
            }
        }
    }

    static func randomSlotID() -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        let random = String((0..<6).map { _ in chars.randomElement()! })
        return "com.sk\(random).slot"
    }
}

// MARK: - 槽位换绑

struct BindSlotSheet: View {
    var slot: SlotRecord
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var installer = SignInstallManager.shared
    @ObservedObject private var signed = SignedAppsStore.shared
    @ObservedObject private var workbench = WorkbenchStore.shared
    @State private var pickedURL: URL?
    @State private var info: IPAInfoResult?
    @State private var name = ""
    @State private var parseError: String?
    @State private var message: String?
    @State private var showPicker = false
    @State private var confirmBind = false
    @State private var started = false
    @State private var pickGeneration = 0
    @ObservedObject private var snapshotStore = SnapshotStore.shared

    private var occupant: SignedAppRecord? {
        signed.record(bundleID: slot.bundleID)
    }
    private var workbenchIPAs: [WorkbenchFile] {
        workbench.files.filter { $0.isIPA }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("槽位") {
                    Text("\(slot.label) · \(slot.bundleID)")
                        .font(SKText.rowTitle)
                    Text(occupant.map {
                        "当前占用：\($0.name) v\($0.version)，到期 \($0.profileExpiration.formatted(date: .abbreviated, time: .shortened))"
                    } ?? "空槽位：换绑第一个应用后占 1 个桌面名额。")
                        .font(SKText.secondary)
                        .foregroundStyle(SKPalette.inkSecondary)
                    if let occupant {
                        Button("换绑前先给当前占用拍快照") {
                            message = "正在拍快照…"
                            Task {
                                let (snapshot, error) = await SnapshotStore
                                    .shared.create(record: occupant,
                                                   label: "槽位换绑前")
                                message = snapshot.map {
                                    "已拍快照：\($0.name) \($0.version)，换绑出问题可在快照列表回滚。"
                                } ?? error
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(installer.isBusy
                                  || snapshotStore.creatingBundleIDs
                                      .contains(occupant.bundleID))
                    }
                    if let message {
                        Text(message).font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("选新应用 IPA") {
                    Button { showPicker = true } label: {
                        Label("从文件 App 选 IPA",
                              systemImage: "tray.and.arrow.down")
                    }
                    .buttonStyle(.borderless)
                    ForEach(workbenchIPAs) { file in
                        Button { pick(file.url) } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(file.name).font(SKText.rowTitle)
                                    .foregroundStyle(SKPalette.ink)
                                Text("\(file.origin) · \(SourcesStore.sizeText(file.size))")
                                    .font(SKText.footnote)
                                    .foregroundStyle(SKPalette.inkSecondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    if let parseError {
                        Text(parseError).font(.footnote)
                            .foregroundStyle(parseError.hasPrefix("正在")
                                             ? .secondary
                                             : SKPalette.critical)
                    }
                }
                if let info {
                    Section("换绑预览") {
                        Text("\(info.appName) v\(info.version)（原 ID \(info.bundleID)）→ 签进槽位 \(slot.bundleID)")
                            .font(SKText.secondary)
                        TextField("桌面名称", text: $name)
                        Text(CloneQuota.appIDText(
                            extensionCount: info.extensions.count,
                            reuse: true))
                            .font(SKText.secondary)
                        Text("扩展 \(info.extensions.count) 个会同步映射到槽位 ID 下；证书模式精确描述文件覆盖不了槽位 ID 时会明确报错，不会偷偷换 ID。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Section("数据继承警告") {
                        Text(occupant == nil
                             ? "空槽位没有旧数据，换绑后是全新数据容器。"
                             : "新应用将继承槽位现有数据容器（同 Bundle ID 保数据）。不同 App 的数据格式不兼容，可能闪退、数据损坏或读到旧应用的残留文件。重要数据先自行备份；已拍快照只能回滚版本、救不回容器数据。")
                            .font(SKText.secondary)
                            .foregroundStyle(SKPalette.warning)
                    }
                    Section {
                        StatefulButton(
                            title: installer.isBusy ? "换绑中…"
                                : "确认换绑并签装",
                            icon: "arrow.triangle.2.circlepath",
                            state: installer.isBusy ? .running
                                : name.isEmpty ? .disabled : .idle) {
                            confirmBind = true
                        }
                        .listRowInsets(EdgeInsets(top: 6, leading: 16,
                                                  bottom: 6, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
                CloneInstallerProgress()
            }
            .skListStyle()
            .navigationTitle("槽位换绑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(started && !installer.isBusy ? "完成" : "取消") {
                        dismiss()
                    }
                }
            }
            .onAppear { workbench.refresh() }
            .sheet(isPresented: $showPicker) {
                IPADocumentPicker { url in
                    showPicker = false
                    pick(url)
                } onCancel: { showPicker = false }
                .ignoresSafeArea()
            }
            .confirmationDialog("确认换绑槽位？", isPresented: $confirmBind,
                                titleVisibility: .visible) {
                Button("换绑并签装", role: .destructive) { bind() }
                Button("取消", role: .cancel) {}
            } message: {
                Text(occupant == nil
                     ? "把新应用签进空槽位 \(slot.bundleID)。"
                     : "槽位里的「\(occupant!.name)」将被新应用覆盖替换（记录也随之更换），数据容器继承。原应用想保留，先给它建副本或拍快照。")
            }
        }
    }

    private func pick(_ url: URL) {
        // generation：慢的旧选择不覆盖新选择（#20 槽位侧）
        pickGeneration += 1
        let generation = pickGeneration
        parseError = "正在拷贝并解析 IPA…"
        info = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                // 拷贝到临时目录再解析/签装，不受安全作用域失效影响；
                // 已在工作台/存档里的文件也拷贝一份，签装存档时不互删。
                let copy = FileManager.default.temporaryDirectory
                    .appendingPathComponent("sk-import-\(UUID().uuidString).ipa")
                try FileManager.default.copyItem(at: url, to: copy)
                let parsed = try IPAParser.parse(url: copy)
                DispatchQueue.main.async {
                    guard generation == pickGeneration else {
                        try? FileManager.default.removeItem(at: copy)
                        return
                    }
                    parseError = nil
                    pickedURL = copy
                    info = parsed
                    name = parsed.appName
                }
            } catch {
                DispatchQueue.main.async {
                    guard generation == pickGeneration else { return }
                    parseError = "IPA 解析失败：\(error.localizedDescription)。确认选的是解密 IPA 文件。"
                }
            }
        }
    }

    private func bind() {
        guard let pickedURL, let info else { return }
        var customize = CustomizeOptions()
        customize.customName = name == info.appName ? "" : name
        started = true
        Task {
            await installer.signIntoSlot(
                slot: slot, ipaURL: pickedURL, info: info,
                customize: customize)
        }
    }
}

// MARK: - 快照加密导出

struct SnapshotExportSheet: View {
    var snapshot: SnapshotRecord
    var onDone: (URL?, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = BackupStore.shared
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("加密导出「\(snapshot.name) \(snapshot.version)」快照（记录+原包+改包配置，不含容器数据）。导入时先进快照列表，手动点回滚才覆盖桌面 App。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("导出密码") {
                    SecureField("设密码（至少 6 位）", text: $password)
                    SecureField("再输一次确认", text: $confirmPassword)
                    if let errorText {
                        Text(errorText).font(.footnote)
                            .foregroundStyle(SKPalette.critical)
                    }
                }
            }
            .navigationTitle("加密导出快照")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("加密导出") {
                        Task {
                            let (url, error) = await store
                                .createSnapshotExport(
                                    snapshot: snapshot,
                                    password: password)
                            if let url {
                                onDone(url, nil)
                            } else {
                                errorText = error
                            }
                        }
                    }
                    .disabled(password.count < 6
                              || password != confirmPassword
                              || store.busyText != nil)
                }
            }
        }
    }
}
