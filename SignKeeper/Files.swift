// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 文件与传输（0.6.5 批次 1）：文件工作台 + 下载管理中心 + 处理队列。
/// 下载中心统一软件源下载与直链下载，后台 URLSession 承载：
/// App 被系统回收/切后台后下载继续，重启自动重连进行中任务；
/// 用户手动上滑杀掉 App 时系统会取消后台任务，重启后任务变暂停、
/// 点继续用断点数据续传（服务器不支持断点则从头下，界面如实说明）。

// MARK: - 沙盒目录

enum SKDirs {
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    static func dir(_ name: String) -> URL {
        let url = documents.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    static var workbench: URL { dir("Workbench") }
    static var sourceDownloads: URL { dir("SourceDownloads") }
    static var archiveIPAs: URL { dir("IPAs") }
    static var exports: URL { dir("Exports") }
    static var resumeData: URL { dir("DownloadResume") }
    static var staging: URL { dir("DownloadStaging") }
}

// MARK: - 文件工作台

struct WorkbenchFile: Identifiable {
    var url: URL
    var name: String
    var size: Int64
    var modified: Date
    var origin: String  // 工作台导入 / 软件源下载 / 存档原包 / 已签导出
    var id: String { url.path }
    var ext: String { url.pathExtension.lowercased() }
    var isIPA: Bool { ext == "ipa" }
    var icon: String {
        switch ext {
        case "ipa": return "app.badge"
        case "deb": return "shippingbox"
        case "dylib": return "puzzlepiece.extension"
        case "plist", "mobileprovision", "mobiledevicepairing": return "doc.text"
        case "zip", "tar", "gz", "xz", "7z", "rar": return "archivebox"
        case "p12", "cer", "crt", "pem": return "checkmark.seal"
        case "png", "jpg", "jpeg", "heic", "gif": return "photo"
        case "json", "txt", "md", "log": return "doc.plaintext"
        default: return "doc"
        }
    }
    var typeLabel: String { ext.isEmpty ? "文件" : ext.uppercased() }
}

@MainActor
final class WorkbenchStore: ObservableObject {
    static let shared = WorkbenchStore()
    @Published private(set) var files: [WorkbenchFile] = []
    private init() { refresh() }

    var totalSize: Int64 { files.reduce(0) { $0 + $1.size } }

    func refresh() {
        let fm = FileManager.default
        let groups: [(URL, String)] = [
            (SKDirs.workbench, "工作台导入"),
            (SKDirs.sourceDownloads, "软件源下载"),
            (SKDirs.archiveIPAs, "存档原包"),
            (SKDirs.exports, "已签导出"),
        ]
        var found: [WorkbenchFile] = []
        for (dir, origin) in groups {
            let items = (try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey,
                                             .isRegularFileKey])) ?? []
            for url in items {
                let values = try? url.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
                guard values?.isRegularFile == true else { continue }
                found.append(WorkbenchFile(
                    url: url, name: url.lastPathComponent,
                    size: Int64(values?.fileSize ?? 0),
                    modified: values?.contentModificationDate ?? .distantPast,
                    origin: origin))
            }
        }
        files = found.sorted { $0.modified > $1.modified }
    }

    /// 串行化导入拷贝：两个导入任务同时选同名文件时，
    /// uniqueDestination 的查重与拷贝不能交错（否则撞名失败/覆盖）。
    private nonisolated static let importLock = NSLock()

    /// 从文件 App 导入（可多选）：后台拷贝进工作台目录（大 IPA
    /// 不冻主线程），同名自动加序号。
    /// 返回 (成功数, 失败说明, 实际落盘文件)。调用方先给
    /// 「正在导入」反馈，await 回来再报结果。
    func importFiles(_ urls: [URL]) async -> (Int, String?, [URL]) {
        let workbench = SKDirs.workbench
        let result = await Task.detached(priority: .userInitiated) {
            () -> (Int, [String], [URL]) in
            Self.importLock.lock()
            defer { Self.importLock.unlock() }
            var ok = 0
            var failures: [String] = []
            var imported: [URL] = []
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                let dest = Self.uniqueDestination(
                    in: workbench, name: url.lastPathComponent)
                do {
                    try FileManager.default.copyItem(at: url, to: dest)
                    ok += 1
                    imported.append(dest)
                } catch {
                    failures.append(
                        "\(url.lastPathComponent)：\(error.localizedDescription)")
                }
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            return (ok, failures, imported)
        }.value
        refresh()
        if result.0 > 0 {
            SharedLog.add("文件工作台", "导入 \(result.0) 个文件")
        }
        return (result.0, result.1.isEmpty ? nil
                : "有 \(result.1.count) 个没导入成功：\(result.1.joined(separator: "；"))",
                result.2)
    }

    func delete(_ file: WorkbenchFile) -> String? {
        // #53：正在签装的文件不许删（解析/签装中途文件消失会
        // 报难懂的失败）。DownloadCenter.install 全程登记。
        if DownloadCenter.shared.isInstallingFile(at: file.url) {
            return "这个文件正在签装，等签装结束再删。"
        }
        do {
            try FileManager.default.removeItem(at: file.url)
            refresh()
            DownloadCenter.shared.forgetLocalFile(at: file.url)
            SharedLog.add("文件工作台", "已删除 \(file.name)（\(file.origin)）")
            return nil
        } catch {
            return "删除失败：\(error.localizedDescription)。文件可能正被签装/下载占用，等任务结束再删。"
        }
    }

    /// 文件名净化为单个安全路径段（#36）：软件源 bundleIdentifier/
    /// version、直链文件名、网盘文件名都可能含 ../ 或分隔符，
    /// 拼路径前一律过这里。保留中文/空格等正常字符，只换掉
    /// 路径分隔符、冒号与控制字符，去掉前导点（防 . / .. / 隐藏名）。
    nonisolated static func safeFileName(_ raw: String,
                                         fallback: String = "download.ipa")
        -> String {
        var name = raw.components(
            separatedBy: CharacterSet(charactersIn: "/\\:")
                .union(.controlCharacters)).joined(separator: "-")
        name = name.trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = fallback }
        // 单段长度上限（保留扩展名），防超长字段落盘失败
        if name.utf8.count > 200 {
            let ext = (name as NSString).pathExtension
            var base = (name as NSString).deletingPathExtension
            while base.utf8.count > 180 { base.removeLast() }
            name = ext.isEmpty ? base : base + "." + ext
        }
        return name
    }

    /// 目标路径必须落在预期目录内（标准化后前缀校验），
    /// 净化之外的第二道防线。
    nonisolated static func isContained(_ url: URL, in dir: URL) -> Bool {
        let base = dir.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return path == base || path.hasPrefix(base + "/")
    }

    nonisolated static func uniqueDestination(in dir: URL, name: String) -> URL {
        let fm = FileManager.default
        let name = safeFileName(name)
        var dest = dir.appendingPathComponent(name)
        // 净化后仍不在目录内（理论不该发生）：退回固定名
        if !isContained(dest, in: dir) {
            dest = dir.appendingPathComponent("download.ipa")
        }
        if !fm.fileExists(atPath: dest.path) { return dest }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 2
        while fm.fileExists(atPath: dest.path) {
            let candidate = ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)"
            dest = dir.appendingPathComponent(candidate)
            n += 1
        }
        return dest
    }
}

/// 点工作台里的 IPA：解析后进导入页签装流程（体检/定制/选 ID 全复用）。
@MainActor
enum WorkbenchActions {
    static func openInImport(_ file: WorkbenchFile,
                             onError: @escaping (String) -> Void) {
        // #13：begin 原子重置会话+递增代次；慢解析回来先验代次，
        // 旧文件结果不覆盖用户后来选的新文件。
        let gen = ImportSessionGate.shared.begin(fileName: file.name)
        let session = ImportSession.shared
        AppRouter.shared.tab = 2
        let source = file.url
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let copy = FileManager.default.temporaryDirectory
                    .appendingPathComponent("sk-import-\(UUID().uuidString).ipa")
                try? FileManager.default.removeItem(at: copy)
                try FileManager.default.copyItem(at: source, to: copy)
                let parsed = try IPAParser.parse(url: copy)
                DispatchQueue.main.async {
                    guard ImportSessionGate.shared.isCurrent(gen) else {
                        // 已被新文件接管：清掉本次临时拷贝，不写会话
                        try? FileManager.default.removeItem(at: copy)
                        return
                    }
                    TempCleaner.registerActive(copy)
                    session.pickedURL = copy
                    session.result = parsed
                    session.parsing = false
                    SharedLog.add("文件工作台",
                        "打开 \(file.name) 进签装：\(parsed.appName) \(parsed.version)")
                    if SignPrefs.deleteDownloadAfterImport,
                       file.origin != "存档原包" {
                        _ = WorkbenchStore.shared.delete(file)
                        SharedLog.add("文件工作台",
                            "已按偏好删除导入原文件 \(file.name)（签装用临时拷贝，存档原包不受影响）")
                    }
                    if SignPrefs.cleanTempAfterImport {
                        TempCleaner.cleanImportTemps(except: copy)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard ImportSessionGate.shared.isCurrent(gen) else {
                        return
                    }
                    let message = "这个 IPA 解析不了：\(error.localizedDescription)。确认它是解密 IPA（App Store 加密包签不了），或重新下载一份。"
                    ImportSessionGate.shared.fail(gen, message: message)
                    onError(message)
                }
            }
        }
    }
}

struct WorkbenchView: View {
    var originFilter: String? = nil
    @ObservedObject private var store = WorkbenchStore.shared
    @ObservedObject private var center = DownloadCenter.shared
    @State private var search = ""
    @State private var showImporter = false
    @State private var shareItem: ShareItem?
    @State private var pendingDelete: WorkbenchFile?
    @State private var message: String?

    private var visible: [WorkbenchFile] {
        var files = store.files
        if let originFilter {
            files = files.filter { $0.origin == originFilter }
        }
        guard !search.isEmpty else { return files }
        let q = search.lowercased()
        return files.filter {
            $0.name.lowercased().contains(q) || $0.origin.contains(search)
                || $0.typeLabel.lowercased().contains(q)
        }
    }

    private var folderMode: Bool {
        originFilter == nil && SignPrefs.folderModeWorkbench && search.isEmpty
    }
    private var origins: [(String, Int, Int64)] {
        ["工作台导入", "软件源下载", "存档原包", "已签导出"].compactMap { origin in
            let files = store.files.filter { $0.origin == origin }
            return files.isEmpty ? nil
                : (origin, files.count, files.reduce(0) { $0 + $1.size })
        }
    }

    var body: some View {
        List {
            Section {
                Button { showImporter = true } label: {
                    Label("从文件 App 导入", systemImage: "tray.and.arrow.down")
                }
                Text("沙盒里导入/下载的文件都在这里统一管：工作台导入、软件源下载、存档原包（续签要用）、已签导出。点 IPA 直接进签装流程；其它文件点开分享导出。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
            if folderMode {
                Section("文件夹") {
                    if origins.isEmpty {
                        EmptyGuide(icon: "folder", title: "还没有文件",
                                   detail: "点上面从文件 App 导入，或去软件源/导入页下载 IPA，下好的会出现在这里。")
                    }
                    ForEach(origins, id: \.0) { origin, count, size in
                        NavigationLink { WorkbenchView(originFilter: origin) } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(SKPalette.rowIcon)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(origin).font(SKText.rowTitle)
                                    Text("\(count) 个文件 · \(SourcesStore.sizeText(size))")
                                        .font(SKText.footnote)
                                        .foregroundStyle(SKPalette.inkSecondary)
                                }
                            }
                        }
                    }
                }
            } else {
                // #59：数量与大小同口径（都按当前可见列表算），
                // 此前数量是 visible、大小是全量，对不上。
                Section("文件（\(visible.count) 个 · \(SourcesStore.sizeText(visible.reduce(0) { $0 + $1.size }))）") {
                    if visible.isEmpty {
                        // #59 空状态分档：搜索无结果 / 来源为空 /
                        // 真的还没有文件，三种文案分开
                        if !search.isEmpty {
                            EmptyGuide(icon: "magnifyingglass",
                                       title: "没搜到「\(search)」",
                                       detail: "换个关键词，或清空搜索看全部文件。")
                        } else if let originFilter {
                            EmptyGuide(icon: "folder",
                                       title: "「\(originFilter)」里还没有文件",
                                       detail: "这个来源暂时没有文件，回上一级看其它来源。")
                        } else {
                            EmptyGuide(icon: "folder", title: "还没有文件",
                                       detail: "点上面从文件 App 导入，或去软件源/导入页下载 IPA，下好的会出现在这里。")
                        }
                    }
                    ForEach(visible) { file in
                        row(file)
                    }
                }
            }
        }
        .skListStyle()
        .navigationTitle(originFilter ?? "文件工作台")
        .searchable(text: $search, prompt: "搜文件名 / 类型 / 来源")
        .refreshable { store.refresh() }
        .onAppear { store.refresh() }
        .sheet(isPresented: $showImporter) {
            WorkbenchDocumentPicker { urls in
                showImporter = false
                message = "正在导入 \(urls.count) 个文件…大文件要等一会儿，页面不会卡住。"
                Task {
                    let (ok, failure, _) = await store.importFiles(urls)
                    message = failure ?? "已导入 \(ok) 个文件到工作台。"
                }
            } onCancel: { showImporter = false }
            .ignoresSafeArea()
        }
        .sheet(item: $shareItem) { item in ShareSheet(items: [item.url]) }
        .confirmationDialog("删除这个文件？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let file = pendingDelete {
                    message = store.delete(file) ?? "已删除 \(file.name)。"
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text(deleteWarning)
        }
    }

    private var deleteWarning: String {
        guard let file = pendingDelete else { return "" }
        switch file.origin {
        case "存档原包":
            return "「\(file.name)」是续签存档原包，删了对应 App 没法一键续签，要重新导入原 IPA 签一次。确定删？"
        case "已签导出":
            return "「\(file.name)」是已签导出的 IPA（含签名身份信息），删了本机就没有这份了。确定删？"
        default:
            return "「\(file.name)」（\(SourcesStore.sizeText(file.size))）会从本机删掉，不可恢复。确定删？"
        }
    }

    private func row(_ file: WorkbenchFile) -> some View {
        HStack(spacing: 12) {
            Image(systemName: file.icon)
                .font(.system(size: 19))
                .foregroundStyle(SKPalette.rowIcon)
                .frame(width: 36, height: 36)
                .background(SKPalette.surfaceSecondary,
                            in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).font(SKText.rowTitle).lineLimit(1)
                Text("\(file.typeLabel) · \(SourcesStore.sizeText(file.size)) · "
                     + file.modified.formatted(date: .abbreviated, time: .shortened))
                    .font(SKText.footnote).foregroundStyle(SKPalette.inkSecondary)
                Text(file.origin).font(SKText.badge)
                    .foregroundStyle(SKPalette.inkTertiary)
            }
            Spacer()
            if file.isIPA {
                Text("签装").font(SKText.badge).foregroundStyle(SKPalette.healthy)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SKPalette.inkTertiary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture {
            if file.isIPA {
                WorkbenchActions.openInImport(file) { message = $0 }
            } else {
                shareItem = ShareItem(url: file.url)
            }
        }
        .swipeActions(edge: .trailing) {
            // #53：正在签装的文件不给删
            Button("删除", role: .destructive) { pendingDelete = file }
                .disabled(center.isInstallingFile(at: file.url))
            Button("分享") { shareItem = ShareItem(url: file.url) }
        }
        .contextMenu {
            if file.isIPA {
                Button {
                    WorkbenchActions.openInImport(file) { message = $0 }
                } label: { Label("签名安装", systemImage: "signature") }
            }
            Button { shareItem = ShareItem(url: file.url) } label: {
                Label("分享 / 导出", systemImage: "square.and.arrow.up")
            }
            Button(role: .destructive) { pendingDelete = file } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(center.isInstallingFile(at: file.url))
        }
    }
}

/// 工作台导入选择器：可多选任意文件（UIKit，避免 SwiftUI fileImporter 回调丢失）。
struct WorkbenchDocumentPicker: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void
    let onCancel: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.data], asCopy: false)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = true
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController,
                                context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let parent: WorkbenchDocumentPicker
        init(_ parent: WorkbenchDocumentPicker) { self.parent = parent }
        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            if urls.isEmpty { parent.onCancel() } else { parent.onPick(urls) }
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onCancel()
        }
    }
}

// MARK: - 下载管理中心（软件源 + 直链统一，后台续传）

struct DownloadItem: Codable, Identifiable {
    enum Kind: String, Codable { case source, direct }
    enum State: String, Codable {
        case waiting, downloading, paused, verifying, done, failed
    }
    var id: String
    var kind: Kind
    var title: String
    var subtitle: String
    var urlString: String
    var state: State = .waiting
    var progress: Double = 0
    var receivedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var localRelativePath: String?
    var errorText: String?
    var createdAt = Date()
    var finishedAt: Date?
    var expectedSize: Int64?
    var sha256: String?
    var bundleID: String?
    var version: String?
    var sourceAppID: String?
    var fileName: String
    /// 本次下载尝试的代次（#9）。每次 startTask 换新 UUID，
    /// 回调/校验只认当前 attemptID；旧尝试的迟到回调直接丢弃。
    /// 可选字段，旧版 download-center.json 无此键也能解码。
    var attemptID: String?

    var localURL: URL? {
        localRelativePath.map { SKDirs.documents.appendingPathComponent($0) }
    }
    var isActive: Bool { state == .waiting || state == .downloading || state == .verifying }
}

@MainActor
final class DownloadCenter: NSObject, ObservableObject {
    static let shared = DownloadCenter()
    static let sessionIdentifier = "com.iosjs520.signkeeper.downloads"
    private static let maxConcurrent = 2

    @Published private(set) var items: [DownloadItem] = []
    /// 实时速度（字节/秒），不落盘。
    @Published private(set) var speeds: [String: Int64] = [:]
    /// 正在签装的下载条目（#53）：期间禁止删记录/删文件/切版本。
    @Published private(set) var installingIDs: Set<String> = []
    var backgroundCompletionHandler: (() -> Void)?

    private var tasks: [String: URLSessionDownloadTask] = [:]
    /// 条目当前尝试代次（#9）：id → attemptID。任务的
    /// taskDescription 编码为 "id\u{1}attemptID"，所有回调先验它。
    private var generations: [String: String] = [:]
    /// 暂停时等 resume data 回调的代次：回调回来时条目须仍存在、
    /// 仍暂停、且暂停令牌未被重试/删除清掉，才落 resume 文件。
    private var pauseTokens: [String: String] = [:]
    /// 正在校验的代次（校验完成只认它，删后重加同 ID 不串扰）。
    private var verifyingAttempts: [String: String] = [:]

    /// taskDescription 编解码（id 本身含 | 与 URL，用 \u{1} 分隔）。
    nonisolated static func taskTag(id: String, attempt: String) -> String {
        id + "\u{1}" + attempt
    }
    nonisolated static func parseTaskTag(_ tag: String?)
        -> (id: String, attempt: String?)? {
        guard let tag, !tag.isEmpty else { return nil }
        let parts = tag.split(separator: "\u{1}", maxSplits: 1,
                              omittingEmptySubsequences: false)
        guard let first = parts.first, !first.isEmpty else { return nil }
        return (String(first),
                parts.count > 1 && !parts[1].isEmpty
                    ? String(parts[1]) : nil)
    }
    /// 回调是否属于条目当前尝试。
    private func isCurrentAttempt(id: String, attempt: String?) -> Bool {
        guard let attempt else { return false }
        return generations[id] == attempt
    }
    func isInstalling(id: String) -> Bool { installingIDs.contains(id) }
    func isInstallingFile(at url: URL) -> Bool {
        items.contains {
            installingIDs.contains($0.id)
                && $0.localURL?.standardizedFileURL.path
                    == url.standardizedFileURL.path
        }
    }
    private var lastSample: [String: (bytes: Int64, at: Date)] = [:]
    private var lastPublish: [String: Date] = [:]

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.background(
            withIdentifier: Self.sessionIdentifier)
        cfg.sessionSendsLaunchEvents = true
        cfg.isDiscretionary = false
        cfg.waitsForConnectivity = true
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    private var storeFile: URL {
        SKDirs.documents.appendingPathComponent("download-center.json")
    }

    /// 旧版文件迁移只做一次（0.7.1 修复活：此前每次启动都扫
    /// SourceDownloads 补记录，「清理已完成记录」删掉的记录
    /// 重启后被文件扫描原样补回）。墓碑记用户明确清掉的
    /// 文件路径：迁移首跑（老用户从 0.7.0 升上来）也跳过它们。
    private let legacyMigratedKey = "downloadcenter.legacyMigrated.v1"
    private let clearedFilesKey = "downloadcenter.clearedFiles.v1"

    private var clearedFiles: Set<String> {
        get {
            Set(UserDefaults.standard.stringArray(
                forKey: clearedFilesKey) ?? [])
        }
        set {
            UserDefaults.standard.set(Array(newValue),
                                      forKey: clearedFilesKey)
        }
    }

    private func tombstone(_ item: DownloadItem) {
        guard let rel = item.localRelativePath else { return }
        var cleared = clearedFiles
        cleared.insert(rel)
        clearedFiles = cleared
    }

    private func untombstone(relativePath: String) {
        var cleared = clearedFiles
        if cleared.remove(relativePath) != nil {
            clearedFiles = cleared
        }
    }

    override init() {
        super.init()
        load()
        reconcileWithSystemTasks()
    }

    // MARK: 查询

    var activeCount: Int { items.filter { $0.isActive }.count }
    func item(id: String) -> DownloadItem? { items.first { $0.id == id } }
    func item(forSourceAppID appID: String) -> DownloadItem? {
        items.first { $0.sourceAppID == appID }
    }

    // MARK: 新建

    @discardableResult
    func startSource(app: SourceApp, version: SourceAppVersion) -> String {
        let id = "src|" + app.id + "|" + version.version
        if let existing = item(id: id) {
            switch existing.state {
            case .downloading, .waiting, .verifying, .done:
                return id
            case .paused, .failed:
                retry(id: id)
                return id
            }
        }
        var item = DownloadItem(
            id: id, kind: .source, title: app.name,
            subtitle: "软件源 · v\(version.version)",
            urlString: version.downloadURL,
            expectedSize: version.size, sha256: version.sha256,
            bundleID: app.bundleIdentifier, version: version.version,
            sourceAppID: app.id,
            // #36：源字段先净化再拼文件名，../ 之类进不了路径
            fileName: WorkbenchStore.safeFileName(
                "\(app.bundleIdentifier)__\(version.version).ipa"))
        item.totalBytes = version.size ?? 0
        insert(item)
        pump()
        SharedLog.add("下载中心", "加入下载 \(app.name) \(version.version)")
        return id
    }

    @discardableResult
    func startDirect(url: URL) -> String {
        let id = "direct|" + url.absoluteString
        if let existing = item(id: id) {
            switch existing.state {
            case .downloading, .waiting, .verifying:
                return id
            case .paused, .failed, .done:
                // #53：正在签装时不重下（remove 会被拒绝，
                // 再 insert 会出现同 ID 重复条目）
                if installingIDs.contains(id) { return id }
                // 直链重复下载视为重新下（文件可能已更新）
                remove(id: id, deleteFile: false)
            }
        }
        var name = WorkbenchStore.safeFileName(url.lastPathComponent)
        if !name.lowercased().hasSuffix(".ipa") { name += ".ipa" }
        let item = DownloadItem(
            id: id, kind: .direct, title: name,
            subtitle: "直链 · \(url.host ?? "")",
            urlString: url.absoluteString,
            fileName: name)
        insert(item)
        pump()
        SharedLog.add("下载中心", "加入直链下载 \(name)")
        return id
    }

    private func insert(_ item: DownloadItem) {
        items.insert(item, at: 0)
        persist()
        TaskQueueStore.shared.upsertDownload(item)
    }

    // MARK: 控制

    func pause(id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if items[i].state == .waiting {
            items[i].state = .paused
            afterChange(id)
            return
        }
        guard items[i].state == .downloading else { return }
        items[i].state = .paused  // 先标暂停，取消回调不误报失败
        speeds[id] = nil
        // #9：暂停即作废当前代次（迟到完成/失败回调全部丢弃），
        // resume data 回调凭 pauseToken 认领：条目删了/已重试
        // 继续下载时令牌被清，旧 resume 不许落盘覆盖新尝试。
        let attempt = generations[id] ?? items[i].attemptID ?? ""
        generations[id] = nil
        pauseTokens[id] = attempt
        afterChange(id)
        let task = tasks[id]
        tasks[id] = nil
        task?.cancel(byProducingResumeData: { [weak self] data in
            Task { @MainActor in
                guard let self, let data,
                      self.pauseTokens[id] == attempt,
                      let j = self.items.firstIndex(where: { $0.id == id }),
                      self.items[j].state == .paused else { return }
                self.pauseTokens[id] = nil
                self.saveResumeData(data, id: id)
            }
        })
        pump()
    }

    func retry(id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }),
              items[i].state == .paused || items[i].state == .failed else { return }
        items[i].state = .waiting
        items[i].errorText = nil
        pauseTokens[id] = nil  // 旧暂停的 resume 回调作废
        afterChange(id)
        pump()
    }

    /// 删除任务记录；deleteFile 时连已下载文件一起删。
    /// 不删文件时给文件路径记墓碑，防旧版迁移扫描把记录补回。
    /// #53：正在签装的条目拒绝删除（返回 false，调用方提示）。
    @discardableResult
    func remove(id: String, deleteFile: Bool) -> Bool {
        if installingIDs.contains(id) {
            SharedLog.add("下载中心", "正在签装，拒绝删除下载记录")
            return false
        }
        // #9：先作废代次再取消，迟到回调认不出当前尝试直接丢弃，
        // 不会清掉之后重加同 ID 的新任务跟踪。
        generations[id] = nil
        pauseTokens[id] = nil
        verifyingAttempts[id] = nil
        tasks[id]?.cancel()
        tasks[id] = nil
        speeds[id] = nil
        try? FileManager.default.removeItem(at: resumeFile(id))
        if let existing = item(id: id) {
            if deleteFile, let url = existing.localURL {
                try? FileManager.default.removeItem(at: url)
                WorkbenchStore.shared.refresh()
            } else {
                tombstone(existing)
            }
        }
        items.removeAll { $0.id == id }
        persist()
        TaskQueueStore.shared.removeDownload(id: id)
        pump()
        return true
    }

    /// 清理已完成记录（文件保留在文件工作台，不删文件）。
    /// 记墓碑：文件还在，但记录清了就是清了，重启不许复活。
    func clearFinished() {
        // #53：正在签装的已完成条目不清（装完下次再清）
        let done = items.filter {
            $0.state == .done && !installingIDs.contains($0.id)
        }
        for item in done {
            tombstone(item)
            TaskQueueStore.shared.removeDownload(id: item.id)
        }
        let doneIDs = Set(done.map(\.id))
        items.removeAll { doneIDs.contains($0.id) }
        persist()
    }

    /// 工作台删了文件后，下载记录的本地文件标记失效（状态回失败可重下）。
    func forgetLocalFile(at url: URL) {
        var changed = false
        for i in items.indices
        where items[i].localURL?.path == url.path
            && !installingIDs.contains(items[i].id) {
            items[i].localRelativePath = nil
            if items[i].state == .done {
                items[i].state = .failed
                items[i].errorText = "文件已在工作台删除，点重试重新下载。"
                items[i].progress = 0
                items[i].receivedBytes = 0
            }
            changed = true
            TaskQueueStore.shared.upsertDownload(items[i])
        }
        if changed { persist() }
    }

    // MARK: 调度（最多同时下 2 个，其余排队等待）

    private func pump() {
        // #10：按实际 tasks.count 占名额。无效 URL 在 startTask
        // 里直接标失败、不建任务，循环继续找下一个等待项，
        // 不再出现「两个无效项占满名额、有效下载永远不启动」。
        while tasks.count < Self.maxConcurrent {
            guard let next = items.reversed().first(
                where: { $0.state == .waiting }) else { break }
            if !startTask(next) {
                // startTask 已把该项标失败（或条目已不存在）；
                // 若状态没变说明异常，停下防死循环。
                if item(id: next.id)?.state == .waiting { break }
            }
        }
    }

    /// 返回是否真的建了下载任务（占并发名额）。
    @discardableResult
    private func startTask(_ item: DownloadItem) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == item.id }),
              items[i].state == .waiting, tasks[item.id] == nil
        else { return false }
        let task: URLSessionDownloadTask
        if let resume = try? Data(contentsOf: resumeFile(item.id)), !resume.isEmpty {
            task = session.downloadTask(withResumeData: resume)
            try? FileManager.default.removeItem(at: resumeFile(item.id))
        } else {
            guard let url = URL(string: item.urlString),
                  url.scheme == "http" || url.scheme == "https",
                  url.host != nil else {
                items[i].state = .failed
                items[i].errorText = "下载地址无效，检查链接后重新添加。"
                afterChange(item.id)
                return false
            }
            var req = URLRequest(url: url)
            req.setValue("SignKeeper", forHTTPHeaderField: "User-Agent")
            task = session.downloadTask(with: req)
            items[i].receivedBytes = 0
            items[i].progress = 0
        }
        // #9：每次尝试新代次，写进条目与 taskDescription，
        // 回调/校验/暂存文件名全部绑它。
        let attempt = UUID().uuidString
        generations[item.id] = attempt
        pauseTokens[item.id] = nil
        items[i].attemptID = attempt
        items[i].state = .downloading
        items[i].errorText = nil
        task.taskDescription = Self.taskTag(id: item.id, attempt: attempt)
        tasks[item.id] = task
        lastSample[item.id] = (items[i].receivedBytes, Date())
        afterChange(item.id)
        task.resume()
        return true
    }

    // MARK: 持久化与恢复

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: storeFile, options: .atomic)
        }
    }

    private func load() {
        var hadStore = false
        if let data = try? Data(contentsOf: storeFile),
           let decoded = try? JSONDecoder().decode([DownloadItem].self, from: data) {
            items = decoded
            hadStore = true
        }
        // 旧版软件源已下载文件（0.6.4）补进下载中心已完成，避免升级后
        // 记录消失。只迁移一次：每次启动都扫会把用户清理掉的
        // 已完成记录复活（文件按设计保留在工作台）。墓碑路径跳过。
        // 已有下载记录文件 = 早版本已迁移过，直接跳过扫描
        // （记录文件损坏解不出时仍扫一遍作恢复）。
        if hadStore {
            UserDefaults.standard.set(true, forKey: legacyMigratedKey)
            return
        }
        guard !UserDefaults.standard.bool(forKey: legacyMigratedKey)
        else { return }
        UserDefaults.standard.set(true, forKey: legacyMigratedKey)
        let known = Set(items.compactMap { $0.localRelativePath })
        let cleared = clearedFiles
        let files = (try? FileManager.default.contentsOfDirectory(
            at: SKDirs.sourceDownloads, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        for file in files where file.pathExtension.lowercased() == "ipa" {
            let rel = "SourceDownloads/\(file.lastPathComponent)"
            if known.contains(rel) || cleared.contains(rel) { continue }
            let parts = file.deletingPathExtension().lastPathComponent
                .components(separatedBy: "__")
            guard parts.count == 2 else { continue }
            var item = DownloadItem(
                id: "legacy|\(file.lastPathComponent)", kind: .source,
                title: parts[0], subtitle: "软件源 · v\(parts[1])",
                urlString: "", state: .done, progress: 1,
                localRelativePath: rel,
                bundleID: parts[0], version: parts[1],
                fileName: file.lastPathComponent)
            item.receivedBytes = Int64(
                (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            item.totalBytes = item.receivedBytes
            item.finishedAt = Date()
            items.append(item)
        }
        persist()
    }

    /// 重启恢复：后台会话里还活着的任务重新挂上继续下；
    /// 系统已取消的（手动杀 App 等）标暂停，点继续断点续传。
    private func reconcileWithSystemTasks() {
        // #11：先记下「快照时刻」哪些条目在下载/校验及其代次。
        // getAllTasks 是异步的，回调回来时用户可能已新启动下载，
        // 那些新任务不在系统快照里，绝不能误标暂停——只对账
        // 快照时已存在、且代次没变、且当前没有任务跟踪的条目。
        let snapshotIDs = Set(items.filter {
            $0.state == .downloading || $0.state == .verifying
        }.map(\.id))
        let snapshotAttempts = generations
        session.getAllTasks { [weak self] systemTasks in
            Task { @MainActor in
                guard let self else { return }
                var alive: Set<String> = []
                for case let task as URLSessionDownloadTask in systemTasks {
                    guard let tag = Self.parseTaskTag(task.taskDescription),
                          let i = self.items.firstIndex(
                              where: { $0.id == tag.id }) else {
                        continue
                    }
                    let id = tag.id
                    // 条目已被暂停/删除后重加/已完成：这个系统任务
                    // 是旧尝试，取消它，不许复活成下载中。
                    guard self.items[i].state == .downloading
                            || self.items[i].state == .verifying else {
                        task.cancel()
                        continue
                    }
                    if let current = self.generations[id] {
                        // 本进程已启动新尝试：只认同代次的系统任务
                        guard tag.attempt == current,
                              self.tasks[id] == nil else {
                            if tag.attempt != current { task.cancel() }
                            continue
                        }
                    } else if snapshotAttempts[id] != nil {
                        continue
                    }
                    // 认领：旧版任务无 attempt，补一个新代次写回
                    let attempt = tag.attempt ?? UUID().uuidString
                    if tag.attempt == nil {
                        task.taskDescription = Self.taskTag(
                            id: id, attempt: attempt)
                    }
                    self.generations[id] = attempt
                    self.items[i].attemptID = attempt
                    alive.insert(id)
                    self.tasks[id] = task
                    self.items[i].state = .downloading
                    self.items[i].receivedBytes = task.countOfBytesReceived
                    if task.countOfBytesExpectedToReceive > 0 {
                        self.items[i].totalBytes = task.countOfBytesExpectedToReceive
                        self.items[i].progress = Double(task.countOfBytesReceived)
                            / Double(task.countOfBytesExpectedToReceive)
                    }
                    if task.state == .suspended { task.resume() }
                }
                for i in self.items.indices
                where snapshotIDs.contains(self.items[i].id)
                    && (self.items[i].state == .downloading
                        || self.items[i].state == .verifying)
                    && !alive.contains(self.items[i].id)
                    && self.tasks[self.items[i].id] == nil
                    && self.generations[self.items[i].id]
                        == snapshotAttempts[self.items[i].id] {
                    self.items[i].state = .paused
                    self.items[i].errorText = "App 重启后下载已暂停，点继续断点续传（服务器不支持断点时会从头下）。"
                    SharedLog.add("下载中心",
                        "恢复任务 \(self.items[i].title)：已暂停待继续")
                }
                // 只镜像未结束的下载进处理队列：已完成/失败的
                // 历史记录用户可能已在队列里清掉，每次启动全量
                // upsert 会把清掉的记录复活（0.7.1 修复）。
                for item in self.items
                where item.state != .done && item.state != .failed {
                    TaskQueueStore.shared.upsertDownload(item)
                }
                // 队列里指向已不存在下载的孤儿记录一并清掉
                // （否则卡在进行中、没有按钮能处理）。
                TaskQueueStore.shared.pruneOrphanDownloads(
                    validIDs: Set(self.items.map(\.id)))
                self.persist()
                self.pump()
            }
        }
    }

    private func resumeFile(_ id: String) -> URL {
        let hash = SHA256.hash(data: Data(id.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return SKDirs.resumeData.appendingPathComponent(hash + ".resume")
    }

    private func saveResumeData(_ data: Data, id: String) {
        try? data.write(to: resumeFile(id), options: .atomic)
    }

    private func afterChange(_ id: String) {
        persist()
        if let item = item(id: id) { TaskQueueStore.shared.upsertDownload(item) }
    }

    // MARK: 完成校验与落盘

    /// 下载完成校验与落盘（0.7.1：整段移后台）。
    /// 此前在主线程整包读入内存算 SHA256、整包写回、再解析，
    /// 大 IPA 下完瞬间页面冻结数秒。现后台流式校验
    /// （魔数→大小→SHA256 分块→IPA 解析），全过才把暂存
    /// 文件 move 到落点（不再整包拷贝，解析失败也不污染
    /// 工作台/覆盖旧文件）；UI 全程显示「校验文件中…」。
    private func verifyAndStore(id: String, attempt: String,
                                stagingURL: URL) {
        // #9：校验只处理当前代次；条目已删/已重加新尝试时
        // 旧暂存直接丢弃，不许把新条目标完成绑旧文件。
        guard let i = items.firstIndex(where: { $0.id == id }),
              isCurrentAttempt(id: id, attempt: attempt) else {
            try? FileManager.default.removeItem(at: stagingURL)
            return
        }
        verifyingAttempts[id] = attempt
        TempCleaner.registerActive(stagingURL)
        items[i].state = .verifying
        afterChange(id)
        let item = items[i]
        // 下载完成自动导入工作区：开=落工作台目录；关=留下载目录
        // （工作台仍按「软件源下载」来源列出，不丢文件）
        let autoImport = SignPrefs.downloadAutoImportWorkspace
        let destDir = autoImport ? SKDirs.workbench : SKDirs.sourceDownloads
        let documentsPath = SKDirs.documents.standardizedFileURL.path
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome: Result<(relativePath: String, size: Int64,
                                 dest: URL), Error>
            do {
                let fm = FileManager.default
                let size = Int64((try stagingURL.resourceValues(
                    forKeys: [.fileSizeKey])).fileSize ?? 0)
                let headHandle = try FileHandle(forReadingFrom: stagingURL)
                let head = headHandle.readData(ofLength: 2)
                try? headHandle.close()
                guard size > 1024, head == Data([0x50, 0x4B]) else {
                    throw SourceError.message(
                        "下载到的不是 IPA（文件头不对），可能是网页或链接已失效。用能直接下载 .ipa 的直链，或换个源重试。")
                }
                if let expected = item.expectedSize, expected > 0,
                   abs(size - expected) > 1024 {
                    throw SourceError.message(
                        "文件大小对不上（标注 \(SourcesStore.sizeText(expected))，实际 \(SourcesStore.sizeText(size))），可能下载不完整，点重试。")
                }
                if let sha = item.sha256, !sha.isEmpty {
                    let got = try BackupEngine.sha256(ofFile: stagingURL)
                    guard got.lowercased() == sha.lowercased() else {
                        throw SourceError.message(
                            "文件校验（SHA256）没通过，文件可能损坏或被篡改，已丢弃。换个源或重试。")
                    }
                }
                _ = try IPAParser.parse(url: stagingURL)
                // #36：落盘名前再净化一次（旧记录/恶意源字段都挡住），
                // 且目标标准化后必须在下载目录内，否则拒绝落盘。
                let safeName = WorkbenchStore.safeFileName(item.fileName)
                let dest = autoImport
                    ? WorkbenchStore.uniqueDestination(
                        in: destDir, name: safeName)
                    : destDir.appendingPathComponent(safeName)
                guard WorkbenchStore.isContained(dest, in: destDir),
                      dest.standardizedFileURL.path
                        .hasPrefix(documentsPath + "/") else {
                    throw SourceError.message(
                        "下载文件名不合法，已拒绝保存。换个源或直链重试。")
                }
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: stagingURL, to: dest)
                outcome = .success((
                    relativePath: String(
                        dest.standardizedFileURL.path.dropFirst(
                            documentsPath.count + 1)),
                    size: size, dest: dest))
            } catch {
                outcome = .failure(error)
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                TempCleaner.unregisterActive(stagingURL)
                // 校验期间用户删了记录、或删后重加了同 ID 新尝试：
                // 旧校验结果作废，不许把记录/文件复活、更不许把
                // 新条目标完成绑旧文件；已落盘文件清掉。
                guard let j = self.items.firstIndex(
                        where: { $0.id == id }),
                      self.verifyingAttempts[id] == attempt,
                      self.isCurrentAttempt(id: id, attempt: attempt)
                else {
                    if case .success(let done) = outcome {
                        try? FileManager.default.removeItem(at: done.dest)
                    }
                    try? FileManager.default.removeItem(at: stagingURL)
                    WorkbenchStore.shared.refresh()
                    self.pump()
                    return
                }
                self.speeds[id] = nil
                self.verifyingAttempts[id] = nil
                self.generations[id] = nil
                switch outcome {
                case .success(let done):
                    self.items[j].localRelativePath = done.relativePath
                    self.items[j].progress = 1
                    self.items[j].receivedBytes = done.size
                    self.items[j].totalBytes = done.size
                    self.items[j].state = .done
                    self.items[j].finishedAt = Date()
                    self.items[j].errorText = nil
                    self.untombstone(relativePath: done.relativePath)
                    try? FileManager.default.removeItem(
                        at: self.resumeFile(id))
                    SharedLog.add("下载中心",
                                  "下载完成 \(item.title)，校验通过")
                case .failure(let error):
                    self.items[j].state = .failed
                    self.items[j].errorText = SourcesStore.chinese(error)
                    SharedLog.add("下载中心",
                        "下载校验失败 \(item.title)：\(SourcesStore.chinese(error))")
                }
                try? FileManager.default.removeItem(at: stagingURL)
                self.afterChange(id)
                WorkbenchStore.shared.refresh()
                self.pump()
            }
        }
    }

    /// 已完成下载直接签装（软件源/直链都行）：默认账号 + 两阶段。
    func install(item: DownloadItem,
                 customize override: CustomizeOptions? = nil) async -> String? {
        // #53：同一条目防重复签装；全程登记 installingIDs，
        // 期间删记录/删文件/清已完成都被拒绝（见 remove/delete）。
        guard !installingIDs.contains(item.id) else {
            return "这个应用正在签装，等它结束再操作。"
        }
        guard let url = item.localURL,
              FileManager.default.fileExists(atPath: url.path) else {
            return "下载文件不见了，点重试重新下载。"
        }
        installingIDs.insert(item.id)
        defer { installingIDs.remove(item.id) }
        do {
            // 解析移后台：大包中央目录+描述文件读取不冻主线程
            // （按钮已显示「签装中…」给反馈）。
            let info = try await Task.detached(priority: .userInitiated) {
                try IPAParser.parse(url: url)
            }.value
            let customize = SignPrefs.applyingPluginAutoMatch(
                override ?? SignPrefs.defaultCustomize(
                    extensions: info.extensions),
                bundleID: info.bundleID)
            if SignModeStore.isCertificate {
                guard let cert = CertStore.shared.current else {
                    return "当前是自备证书模式，但证书库还是空的。去「签名身份」页导入一套 p12 + 描述文件，或切回个人 Apple 账号模式。"
                }
                await SignInstallManager.shared.signAndInstallCert(
                    ipaURL: url, info: info, cert: cert, customize: customize)
            } else {
                guard let account = SKPrefs.defaultAccountID
                        .flatMap({ AccountStore.record(id: $0) })
                        ?? AccountStore.primary else {
                    return "还没有添加 Apple ID。先去签名身份页添加，再回来签装。"
                }
                await SignInstallManager.shared.signAndInstall(
                    ipaURL: url, info: info, account: account,
                    customize: customize)
            }
            return SignInstallManager.shared.errorText
        } catch {
            return "IPA 解析失败：\(SourcesStore.chinese(error))"
        }
    }
}

extension DownloadCenter: URLSessionDownloadDelegate {
    // #9：所有回调先解析 taskDescription 里的 attempt 并与
    // generations 核对。旧尝试（暂停/删除/重试前的任务）的
    // 迟到回调一律丢弃：不清新任务跟踪、不标失败、不写
    // resume、不落盘。暂存文件名也带 attempt，唯一不串扰。
    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard let tag = Self.parseTaskTag(downloadTask.taskDescription),
              let attempt = tag.attempt else { return }
        let id = tag.id
        Task { @MainActor in
            guard isCurrentAttempt(id: id, attempt: attempt),
                  let i = items.firstIndex(where: { $0.id == id }),
                  items[i].state == .downloading else { return }
            let now = Date()
            if let last = lastSample[id] {
                let dt = now.timeIntervalSince(last.at)
                if dt >= 0.5 {
                    speeds[id] = Int64(Double(totalBytesWritten - last.bytes) / dt)
                    lastSample[id] = (totalBytesWritten, now)
                }
            } else {
                lastSample[id] = (totalBytesWritten, now)
            }
            // 进度发布节流，避免大文件回调刷爆 UI
            if let published = lastPublish[id],
               now.timeIntervalSince(published) < 0.25 { return }
            lastPublish[id] = now
            items[i].receivedBytes = totalBytesWritten
            if totalBytesExpectedToWrite > 0 {
                items[i].totalBytes = totalBytesExpectedToWrite
                items[i].progress = Double(totalBytesWritten)
                    / Double(totalBytesExpectedToWrite)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        guard let tag = Self.parseTaskTag(downloadTask.taskDescription),
              let attempt = tag.attempt else { return }
        let id = tag.id
        // 临时文件回调返回即删，同步搬到本次尝试唯一的暂存区
        let staging = SKDirs.staging.appendingPathComponent(
            SHA256.hash(data: Data(id.utf8))
                .map { String(format: "%02x", $0) }.joined()
            + "-" + attempt + ".bin")
        TempCleaner.registerActive(staging)
        try? FileManager.default.removeItem(at: staging)
        do {
            try FileManager.default.moveItem(at: location, to: staging)
        } catch {
            TempCleaner.unregisterActive(staging)
            Task { @MainActor in
                guard isCurrentAttempt(id: id, attempt: attempt),
                      let i = items.firstIndex(where: { $0.id == id }),
                      items[i].state == .downloading else { return }
                items[i].state = .failed
                items[i].errorText = "下载文件保存失败：\(error.localizedDescription)。检查剩余存储后点重试。"
                generations[id] = nil
                tasks[id] = nil
                afterChange(id)
                pump()
            }
            return
        }
        Task { @MainActor in
            guard isCurrentAttempt(id: id, attempt: attempt),
                  let i = items.firstIndex(where: { $0.id == id }),
                  items[i].state == .downloading else {
                // 旧尝试的完成文件：直接丢弃，不落盘不改状态
                TempCleaner.unregisterActive(staging)
                try? FileManager.default.removeItem(at: staging)
                return
            }
            tasks[id] = nil
            verifyAndStore(id: id, attempt: attempt, stagingURL: staging)
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error,
              let tag = Self.parseTaskTag(task.taskDescription),
              let attempt = tag.attempt else { return }
        let id = tag.id
        let resume = (error as NSError)
            .userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        Task { @MainActor in
            // 暂停/删除/重试后旧任务的取消回调到这里代次已作废，
            // 直接丢弃：不清新任务、不写旧 resume、不标失败。
            guard isCurrentAttempt(id: id, attempt: attempt),
                  let i = items.firstIndex(where: { $0.id == id }),
                  items[i].state == .downloading else { return }
            tasks[id] = nil
            speeds[id] = nil
            generations[id] = nil
            if let resume { saveResumeData(resume, id: id) }
            items[i].state = .failed
            items[i].errorText = SourcesStore.chinese(error)
                + (resume != nil ? "（点重试断点续传）" : "（点重试重新下载）")
            afterChange(id)
            pump()
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            backgroundCompletionHandler?()
            backgroundCompletionHandler = nil
        }
    }
}

struct DownloadCenterView: View {
    @ObservedObject private var center = DownloadCenter.shared
    @State private var installingID: String?
    @State private var message: String?
    @State private var pendingDelete: DownloadItem?

    private var active: [DownloadItem] { center.items.filter { $0.state != .done } }
    private var finished: [DownloadItem] { center.items.filter { $0.state == .done } }

    var body: some View {
        List {
            Section {
                Text("软件源下载和导入页直链下载统一在这里管，最多同时下 2 个，其余排队。切后台/锁屏下载继续；手动上滑杀掉 App 后任务会变暂停，回来点继续断点续传。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let message {
                    Text(message).font(.footnote).foregroundStyle(SKPalette.critical)
                }
            }
            Section("进行中 / 未完成（\(active.count)）") {
                if active.isEmpty {
                    Text("暂无进行中的下载。去软件源选应用下载，或在导入页粘贴直链。")
                        .foregroundStyle(.secondary)
                }
                ForEach(active) { item in row(item) }
            }
            Section("已完成（\(finished.count)）") {
                if finished.isEmpty {
                    Text("还没有下完的。").foregroundStyle(.secondary)
                }
                ForEach(finished) { item in row(item) }
                if !finished.isEmpty {
                    Button("清理已完成记录（文件保留在工作台）") {
                        center.clearFinished()
                    }
                }
            }
        }
        .skListStyle()
        .navigationTitle("下载管理中心")
        .confirmationDialog("删除这个下载？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible) {
            Button("删除记录和文件", role: .destructive) {
                if let item = pendingDelete {
                    center.remove(id: item.id, deleteFile: true)
                    message = nil
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            // #59：「清理已完成记录」只对已完成项存在，未完成项
            // 不提它（此前所有状态都提，用户找不到那个按钮）
            Text(pendingDelete.map { item in
                item.state == .done
                    ? "「\(item.title)」的下载记录和已下载文件都会删掉，不可恢复。只想清记录、留文件，用下面「清理已完成记录」。"
                    : "「\(item.title)」还没下完，删除会取消下载并删掉记录，不可恢复。"
            } ?? "")
        }
    }

    private func row(_ item: DownloadItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: item.kind == .source
                      ? "square.stack.3d.up" : "link")
                    .foregroundStyle(SKPalette.rowIcon)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).font(SKText.rowTitleStrong).lineLimit(1)
                    Text(item.subtitle).font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkSecondary).lineLimit(1)
                }
                Spacer()
                stateBadge(item)
            }
            if item.state == .downloading || item.state == .waiting
                || item.state == .paused {
                if item.totalBytes > 0 {
                    ProgressView(value: item.progress)
                } else if item.state == .downloading {
                    ProgressView()
                }
                Text(progressText(item)).font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let error = item.errorText, item.state == .failed || item.state == .paused {
                Text(error).font(.footnote)
                    .foregroundStyle(item.state == .failed ? SKPalette.critical : SKPalette.warning)
            }
            HStack(spacing: 18) {
                switch item.state {
                case .downloading, .waiting:
                    Button("暂停") { center.pause(id: item.id) }
                case .paused, .failed:
                    Button(item.state == .paused ? "继续下载" : "重试") {
                        center.retry(id: item.id)
                    }
                case .done:
                    Button(installingID == item.id ? "签装中…" : "签名并安装") {
                        installingID = item.id
                        message = nil
                        Task {
                            message = await center.install(item: item)
                            installingID = nil
                        }
                    }
                    .disabled(installingID != nil)
                case .verifying:
                    HStack(spacing: 6) { ProgressView(); Text("校验文件中…") }
                }
                Button("删除", role: .destructive) {
                    pendingDelete = item
                }
                .disabled(center.isInstalling(id: item.id))
                if center.isInstalling(id: item.id) {
                    Text("签装中，不能删").foregroundStyle(.secondary)
                }
            }
            .font(.footnote)
            .buttonStyle(SKSmallButtonStyle())
        }
        .padding(.vertical, 3)
    }

    private func progressText(_ item: DownloadItem) -> String {
        var parts: [String] = []
        if item.totalBytes > 0 {
            parts.append("\(Int(item.progress * 100))%")
            parts.append("\(SourcesStore.sizeText(item.receivedBytes)) / \(SourcesStore.sizeText(item.totalBytes))")
        } else if item.receivedBytes > 0 {
            parts.append("已下载 \(SourcesStore.sizeText(item.receivedBytes))")
        }
        if item.state == .downloading, let speed = center.speeds[item.id], speed > 0 {
            parts.append("\(SourcesStore.sizeText(speed))/s")
        }
        if item.state == .waiting { parts.append("排队等待（同时最多下 2 个）") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func stateBadge(_ item: DownloadItem) -> some View {
        switch item.state {
        case .waiting:
            Text("等待中").font(SKText.badge).foregroundStyle(SKPalette.inkSecondary)
        case .downloading:
            Text("下载中").font(SKText.badge).foregroundStyle(SKPalette.healthy)
        case .paused:
            Text("已暂停").font(SKText.badge).foregroundStyle(SKPalette.warning)
        case .verifying:
            Text("校验中").font(SKText.badge).foregroundStyle(SKPalette.inkSecondary)
        case .done:
            Text("已完成").font(SKText.badge).foregroundStyle(SKPalette.healthy)
        case .failed:
            Text("失败").font(SKText.badge).foregroundStyle(SKPalette.critical)
        }
    }
}

// MARK: - 处理队列（签装 + 下载统一）

struct QueueRecord: Codable, Identifiable {
    enum Kind: String, Codable { case sign, download }
    enum State: String, Codable {
        case waiting, running, paused, done, failed, cancelled
    }
    var id: String
    var kind: Kind
    var title: String
    var detail: String = ""
    var state: State
    var createdAt = Date()
    var finishedAt: Date?
    var bundleID: String?
    var downloadID: String?
    /// 签装任务的原始类型（签装/续签/建副本/槽位换绑/导出…），
    /// #60：重试只对能原样重跑的类型开放，导出/建副本等不再
    /// 被「重试」偷换成续签安装。旧记录无此字段，标题前缀兜底。
    var signKind: String?
    var isFinished: Bool { state == .done || state == .failed || state == .cancelled }
    /// 能否在队列里原样重试（只有普通续签类可以：renew 同一记录）。
    var canRetrySign: Bool {
        guard kind == .sign else { return false }
        let label = signKind
            ?? title.components(separatedBy: " · ").first ?? ""
        return ["签装/续签", "续签", "续签自己", "续签副本"]
            .contains(label)
    }
}

@MainActor
final class TaskQueueStore: ObservableObject {
    static let shared = TaskQueueStore()
    private let key = "taskqueue.records.v1"
    private let keep = 60
    @Published private(set) var records: [QueueRecord] = []
    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([QueueRecord].self, from: data) {
            records = decoded
        }
    }

    var activeCount: Int { records.filter { !$0.isFinished }.count }

    private func persist() {
        // 内存与落盘裁同一份：此前只裁落盘的 prefix(keep)，
        // 内存里超出的旧记录删一条新的就被挤进落盘、重启
        // 「复活」，且内存/落盘长期不一致。裁剪保留全部
        // 未结束记录，已结束的最多留 keep 条。
        var finishedKept = 0
        records = records.filter { record in
            if !record.isFinished { return true }
            finishedKept += 1
            return finishedKept <= keep
        }
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// 清掉指向已不存在下载任务的队列记录（下载记录已删、
    /// 队列镜像残留时会卡在进行中且无按钮可处理）。
    func pruneOrphanDownloads(validIDs: Set<String>) {
        let before = records.count
        records.removeAll {
            $0.kind == .download
                && !validIDs.contains($0.downloadID ?? "")
        }
        if records.count != before { persist() }
    }

    // 签装任务镜像（RenewalTaskStore.begin/finish 调用，不改两阶段逻辑）
    func signBegan(id: String, bundleID: String, name: String, kind: String) {
        // 同一 App 之前「等待发送」的记录被这次继续动作接管，关闭旧记录
        for i in records.indices
        where records[i].kind == .sign && records[i].state == .waiting
            && records[i].bundleID == bundleID {
            records[i].state = .done
            records[i].detail = "已继续处理"
            records[i].finishedAt = Date()
        }
        records.insert(QueueRecord(id: id, kind: .sign,
                                   title: "\(kind) · \(name)",
                                   state: .running, bundleID: bundleID,
                                   signKind: kind), at: 0)
        persist()
    }

    func signFinished(id: String, state: QueueRecord.State, detail: String) {
        guard let i = records.firstIndex(where: { $0.id == id }) else { return }
        records[i].state = state
        records[i].detail = detail
        records[i].finishedAt = state == .waiting ? nil : Date()
        persist()
    }

    /// 签装步骤推进时更新进行中记录的详情（当前步骤名）。
    func updateActiveSignDetail(_ detail: String) {
        guard let i = records.firstIndex(where: {
            $0.kind == .sign && $0.state == .running
        }) else { return }
        records[i].detail = detail
        persist()
    }

    // 下载任务镜像（DownloadCenter 状态变化时调用）
    func upsertDownload(_ item: DownloadItem) {
        let state: QueueRecord.State
        switch item.state {
        case .waiting: state = .waiting
        case .downloading, .verifying: state = .running
        case .paused: state = .paused
        case .done: state = .done
        case .failed: state = .failed
        }
        let detail = item.state == .failed ? (item.errorText ?? "下载失败")
            : item.subtitle
        if let i = records.firstIndex(where: { $0.downloadID == item.id }) {
            records[i].state = state
            records[i].detail = detail
            records[i].finishedAt = item.finishedAt
        } else {
            records.insert(QueueRecord(
                id: "q|" + item.id, kind: .download,
                title: "下载 · \(item.title)", detail: detail,
                state: state, createdAt: item.createdAt,
                finishedAt: item.finishedAt, downloadID: item.id), at: 0)
        }
        persist()
    }

    func removeDownload(id: String) {
        records.removeAll { $0.downloadID == id }
        persist()
    }

    func clearFinished() {
        records.removeAll { $0.isFinished }
        persist()
    }

    /// 启动恢复：上次进程死时还标着进行中的签装任务，结果未确认，标失败待核对。
    func recoverInterruptedSigns() {
        var changed = false
        for i in records.indices
        where records[i].kind == .sign && records[i].state == .running {
            records[i].state = .failed
            records[i].detail = "进程中断（自更新重启或被系统回收），结果未确认。先核对首页到期时间，没续上再点重试。"
            records[i].finishedAt = Date()
            changed = true
        }
        if changed { persist() }
    }
}

struct ProcessingQueueView: View {
    @ObservedObject private var queue = TaskQueueStore.shared
    @ObservedObject private var center = DownloadCenter.shared
    @ObservedObject private var installer = SignInstallManager.shared
    @ObservedObject private var store = SignedAppsStore.shared
    @State private var message: String?
    @State private var pendingDeleteDownload: (id: String, title: String)?

    private var active: [QueueRecord] { queue.records.filter { !$0.isFinished } }
    private var finished: [QueueRecord] { queue.records.filter { $0.isFinished } }
    /// 已备好等发送、但队列里还没有等待记录的（旧版本备的包）
    private var orphanPrepared: [SignInstallManager.PreparedPackage] {
        installer.preparedPackages.filter { meta in
            !queue.records.contains {
                $0.kind == .sign && $0.state == .waiting && $0.bundleID == meta.bundleID
            }
        }
    }

    var body: some View {
        List {
            Section {
                Text("签装、续签和下载任务统一在这里看：进行中、等待、暂停、完成、失败。下载可暂停/继续/重试；签装等回环发送时可停下稍后继续，其它阶段不能中途取消（等它完成或失败）。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let message {
                    Text(message).font(.footnote).foregroundStyle(SKPalette.critical)
                }
            }
            if !orphanPrepared.isEmpty {
                Section("等待发送（已备好）") {
                    ForEach(orphanPrepared) { meta in
                        VStack(alignment: .leading, spacing: 5) {
                            Text("发送已备好的已签包 · \(meta.name)")
                                .font(SKText.rowTitleStrong)
                            Text("联网准备已完成，连 Wi-Fi 或开飞行模式（回环工具开着）后点继续发送。")
                                .font(.footnote).foregroundStyle(.secondary)
                            HStack(spacing: 18) {
                                Button("继续发送") {
                                    Task { await installer.resumePrepared(meta) }
                                }
                                .disabled(installer.isBusy)
                                Button("丢弃已备包", role: .destructive) {
                                    installer.discardPrepared(meta)
                                }
                                .disabled(installer.isBusy)
                            }
                            .font(.footnote)
                            .buttonStyle(SKSmallButtonStyle())
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
            Section("进行中 / 等待（\(active.count)）") {
                if active.isEmpty {
                    Text("暂无进行中的任务。签装、续签或下载时会出现在这里。")
                        .foregroundStyle(.secondary)
                }
                ForEach(active) { record in row(record) }
            }
            Section("已结束（\(finished.count)）") {
                if finished.isEmpty {
                    Text("还没有结束的任务记录。").foregroundStyle(.secondary)
                }
                ForEach(finished) { record in row(record) }
                if !finished.isEmpty {
                    Button("清除已结束记录", role: .destructive) {
                        queue.clearFinished()
                    }
                }
            }
        }
        .skListStyle()
        .navigationTitle("处理队列")
        .onAppear { installer.refreshPrepared() }
        .confirmationDialog("删除这个下载？", isPresented: Binding(
            get: { pendingDeleteDownload != nil },
            set: { if !$0 { pendingDeleteDownload = nil } }),
            titleVisibility: .visible) {
            Button("删除记录和文件", role: .destructive) {
                if let pending = pendingDeleteDownload {
                    center.remove(id: pending.id, deleteFile: true)
                }
                pendingDeleteDownload = nil
            }
            Button("取消", role: .cancel) { pendingDeleteDownload = nil }
        } message: {
            Text(pendingDeleteDownload.map {
                "「\($0.title)」的下载记录和已下载文件都会删掉，不可恢复。"
            } ?? "")
        }
    }

    private func row(_ record: QueueRecord) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: record.kind == .sign
                      ? "signature" : "arrow.down.circle")
                    .foregroundStyle(SKPalette.rowIcon)
                Text(record.title).font(SKText.rowTitleStrong).lineLimit(1)
                Spacer()
                stateBadge(record.state)
            }
            if record.kind == .download, let dlID = record.downloadID,
               let item = center.item(id: dlID) {
                if item.totalBytes > 0, item.state == .downloading
                    || item.state == .waiting || item.state == .paused {
                    ProgressView(value: item.progress)
                    Text("\(Int(item.progress * 100))% · \(SourcesStore.sizeText(item.receivedBytes)) / \(SourcesStore.sizeText(item.totalBytes))"
                         + (center.speeds[dlID].map { " · \(SourcesStore.sizeText($0))/s" } ?? ""))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !record.detail.isEmpty {
                Text(record.detail).font(.footnote)
                    .foregroundStyle(record.state == .failed ? SKPalette.critical : .secondary)
                    .lineLimit(3)
            }
            Text(timeText(record)).font(SKText.badge)
                .foregroundStyle(SKPalette.inkTertiary)
            actions(record)
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func actions(_ record: QueueRecord) -> some View {
        HStack(spacing: 18) {
            if record.kind == .download, let dlID = record.downloadID,
               let item = center.item(id: dlID) {
                switch item.state {
                case .downloading, .waiting:
                    Button("暂停") { center.pause(id: dlID) }
                    Button("取消下载", role: .destructive) {
                        pendingDeleteDownload = (dlID, item.title)
                    }
                case .paused, .failed:
                    Button(item.state == .paused ? "继续下载" : "重试") {
                        center.retry(id: dlID)
                    }
                    Button("删除", role: .destructive) {
                        pendingDeleteDownload = (dlID, item.title)
                    }
                case .done, .verifying:
                    EmptyView()
                }
            } else if record.kind == .sign {
                switch record.state {
                case .running:
                    if installer.awaitingLoopbackSwitch {
                        Button("停止等待（已签包保留）", role: .destructive) {
                            installer.cancelWaiting()
                        }
                    } else {
                        Text("签装进行中，不能中途取消")
                            .foregroundStyle(.secondary)
                    }
                case .waiting:
                    Button("继续发送") { continueWaiting(record) }
                        .disabled(installer.isBusy)
                case .failed:
                    if record.canRetrySign {
                        Button("重试") { retrySign(record) }
                            .disabled(installer.isBusy)
                    } else {
                        // #60：导出/建副本/槽位/快照等任务队列里
                        // 没存原参数，不能原样重试，不给假重试按钮
                        Text("这类任务不能在队列里原样重试，回原入口重新操作")
                            .foregroundStyle(.secondary)
                    }
                case .paused, .done, .cancelled:
                    EmptyView()
                }
            }
        }
        .font(.footnote)
        .buttonStyle(SKSmallButtonStyle())
    }

    private func continueWaiting(_ record: QueueRecord) {
        if let meta = installer.preparedPackages
            .first(where: { $0.bundleID == record.bundleID }) {
            Task { await installer.resumePrepared(meta) }
        } else {
            retrySign(record)
        }
    }

    private func retrySign(_ record: QueueRecord) {
        guard let bundleID = record.bundleID,
              let app = store.records.first(where: { $0.bundleID == bundleID }) else {
            message = "这个 App 的已签记录已不在了，去导入页重新导入原 IPA 签装。"
            return
        }
        message = nil
        Task { await installer.renew(app) }
    }

    private func timeText(_ record: QueueRecord) -> String {
        let start = record.createdAt.formatted(date: .abbreviated, time: .shortened)
        if let end = record.finishedAt {
            return "\(start) → \(end.formatted(date: .omitted, time: .shortened))"
        }
        return "开始于 \(start)"
    }

    @ViewBuilder
    private func stateBadge(_ state: QueueRecord.State) -> some View {
        switch state {
        case .waiting:
            Text("等待中").font(SKText.badge).foregroundStyle(SKPalette.warning)
        case .running:
            Text("进行中").font(SKText.badge).foregroundStyle(SKPalette.healthy)
        case .paused:
            Text("已暂停").font(SKText.badge).foregroundStyle(SKPalette.warning)
        case .done:
            Text("已完成").font(SKText.badge).foregroundStyle(SKPalette.healthy)
        case .failed:
            Text("失败").font(SKText.badge).foregroundStyle(SKPalette.critical)
        case .cancelled:
            Text("已取消").font(SKText.badge).foregroundStyle(SKPalette.inkSecondary)
        }
    }
}
