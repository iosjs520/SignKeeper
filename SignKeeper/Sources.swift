// SPDX-License-Identifier: AGPL-3.0-only
import CryptoKit
import SwiftUI

/// 软件源：AltStore / SideStore 通用 JSON 源格式。
/// 不内置任何源，源地址由用户自己添加、本地持久化。
/// 下载统一走 DownloadCenter（后台续传），签装走现有两阶段逻辑。

// MARK: - 模型（容错解析：versions[] 新格式与平铺旧格式都认）

struct SourceAppVersion: Identifiable, Hashable, Sendable {
    var id: String { version + "|" + downloadURL }
    var version: String
    var buildVersion: String?
    var date: String?
    var localizedDescription: String?
    var downloadURL: String
    var size: Int64?
    var sha256: String?
    var minOSVersion: String?
}

struct SourceApp: Identifiable, Hashable, Sendable {
    var id: String { sourceURL + "|" + bundleIdentifier }
    var sourceURL: String
    var sourceName: String
    var name: String
    var bundleIdentifier: String
    var developerName: String?
    var subtitle: String?
    var localizedDescription: String?
    var iconURL: String?
    var tintColor: String?
    var category: String?
    var screenshotURLs: [String] = []
    var versions: [SourceAppVersion]
    var latest: SourceAppVersion? { versions.first }
}

struct SourceNews: Identifiable, Hashable, Sendable {
    var id: String { sourceURL + "|" + identifier }
    var sourceURL: String
    var sourceName: String
    var identifier: String
    var title: String
    var caption: String?
    var date: String?
    var imageURL: String?
    var tintColor: String?
    var url: String?
    var appBundleID: String?
}

struct AppSource: Identifiable, Hashable, Sendable {
    var id: String { url }
    var url: String
    var name: String
    var identifier: String?
    var subtitle: String?
    var iconURL: String?
    var apps: [SourceApp]
    var news: [SourceNews] = []
    var newsCount: Int { news.count }
}

struct SourceRecord: Codable, Identifiable, Hashable {
    var id: String { url }
    var url: String
    var name: String
    var builtin: Bool
}

enum SourceParser {
    static func parse(data: Data, url: String) throws -> AppSource {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SourceError.message("这不是软件源 JSON（顶层不是对象）。确认填的是源地址，不是网页。")
        }
        let name = str(obj, ["name", "title"]) ?? URL(string: url)?.host ?? "未命名源"
        var apps: [SourceApp] = []
        for raw in (obj["apps"] as? [[String: Any]]) ?? [] {
            // #36：bundleIdentifier 后续拼下载文件名，含路径分隔符/
            // 控制字符的直接跳过该应用（恶意源 ../ 穿越面）
            guard let bundleID = str(raw, ["bundleIdentifier", "bundleID", "bundleId"]),
                  isSafeSourceField(bundleID),
                  let appName = str(raw, ["name", "title"]) else { continue }
            var versions: [SourceAppVersion] = []
            if let list = raw["versions"] as? [[String: Any]] {
                for v in list {
                    guard let dl = str(v, ["downloadURL", "downloadUrl", "url"]),
                          let ver = str(v, ["version", "marketingVersion"]),
                          isSafeSourceField(ver) else { continue }
                    versions.append(SourceAppVersion(
                        version: ver,
                        buildVersion: str(v, ["buildVersion", "build"]),
                        date: str(v, ["date", "versionDate"]),
                        localizedDescription: str(v, ["localizedDescription", "versionDescription", "description"]),
                        downloadURL: dl,
                        size: int64(v, ["size", "fileSize"]),
                        sha256: str(v, ["sha256", "sha-256"]),
                        minOSVersion: str(v, ["minOSVersion", "minimumOSVersion"])))
                }
            }
            if versions.isEmpty, let dl = str(raw, ["downloadURL", "downloadUrl", "url"]),
               isSafeSourceField(
                   str(raw, ["version", "marketingVersion"]) ?? "未知") {
                versions.append(SourceAppVersion(
                    version: str(raw, ["version", "marketingVersion"]) ?? "未知",
                    buildVersion: str(raw, ["buildVersion", "build"]),
                    date: str(raw, ["versionDate", "date"]),
                    localizedDescription: str(raw, ["versionDescription", "localizedDescription", "description"]),
                    downloadURL: dl,
                    size: int64(raw, ["size", "fileSize"]),
                    sha256: str(raw, ["sha256"]),
                    minOSVersion: str(raw, ["minOSVersion", "minimumOSVersion"])))
            }
            guard !versions.isEmpty else { continue }
            apps.append(SourceApp(
                sourceURL: url, sourceName: name, name: appName,
                bundleIdentifier: bundleID,
                developerName: str(raw, ["developerName", "developer", "author"]),
                subtitle: str(raw, ["subtitle", "tagline"]),
                localizedDescription: str(raw, ["localizedDescription", "description"]),
                iconURL: str(raw, ["iconURL", "iconUrl", "icon"]),
                tintColor: str(raw, ["tintColor"]),
                category: str(raw, ["category"]),
                screenshotURLs: screenshotURLs(raw),
                versions: versions))
        }
        var news: [SourceNews] = []
        for (index, raw) in ((obj["news"] as? [[String: Any]]) ?? [])
            .enumerated() {
            guard let title = str(raw, ["title", "name"]) else { continue }
            news.append(SourceNews(
                sourceURL: url, sourceName: name,
                identifier: str(raw, ["identifier", "id"]) ?? "news-\(index)",
                title: title,
                caption: str(raw, ["caption", "description", "subtitle"]),
                date: str(raw, ["date"]),
                imageURL: str(raw, ["imageURL", "imageUrl", "image"]),
                tintColor: str(raw, ["tintColor"]),
                url: str(raw, ["url", "link"]),
                appBundleID: str(raw, ["appID", "bundleIdentifier",
                                        "bundleID"])))
        }
        return AppSource(url: url, name: name,
                         identifier: str(obj, ["identifier", "id"]),
                         subtitle: str(obj, ["subtitle", "description"]),
                         iconURL: str(obj, ["iconURL", "iconUrl", "icon"]),
                         apps: apps,
                         news: news)
    }

    /// 源字段安全检查（#36）：bundleIdentifier/version 会拼进
    /// 下载文件名，禁止路径分隔符、控制字符与纯点段。
    /// 正常版本号（1.0-beta+build）与 Bundle ID 都能通过；
    /// 落盘前 Files 侧还会再净化+目录包含校验，双保险。
    static func isSafeSourceField(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".."
            && value.utf8.count <= 200
            && value.rangeOfCharacter(
                from: CharacterSet(charactersIn: "/\\")
                    .union(.controlCharacters)) == nil
    }

    private static func str(_ d: [String: Any], _ keys: [String]) -> String? {
        for k in keys {
            if let s = d[k] as? String, !s.isEmpty { return s }
            if let n = d[k] as? NSNumber { return n.stringValue }
        }
        return nil
    }
    private static func int64(_ d: [String: Any], _ keys: [String]) -> Int64? {
        for k in keys {
            if let n = d[k] as? NSNumber { return n.int64Value }
            if let s = d[k] as? String, let v = Int64(s) { return v }
        }
        return nil
    }

    /// screenshotURLs 兼容字符串数组与 [{url:…}] 对象数组两种写法。
    private static func screenshotURLs(_ raw: [String: Any]) -> [String] {
        for key in ["screenshotURLs", "screenshots", "screenshotUrls"] {
            if let list = raw[key] as? [String] {
                return list.filter { !$0.isEmpty }
            }
            if let list = raw[key] as? [[String: Any]] {
                return list.compactMap { str($0, ["url", "imageURL", "image"]) }
            }
        }
        return []
    }

    /// 分类名中文化（AltStore 通用分类枚举），未知分类原样显示。
    static func categoryTitle(_ category: String) -> String {
        switch category.lowercased() {
        case "developer": return "开发工具"
        case "entertainment": return "娱乐"
        case "games", "game": return "游戏"
        case "lifestyle": return "生活"
        case "photo-video", "photo", "video": return "摄影与视频"
        case "productivity": return "效率"
        case "social": return "社交"
        case "utilities", "utility", "tools": return "工具"
        case "music": return "音乐"
        case "education": return "教育"
        case "finance": return "财务"
        case "health", "health-fitness": return "健康"
        case "other": return "其他"
        default: return category
        }
    }

    /// 版本号数值比较（1.10 > 1.9）；非数字段按字符串比。
    static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map(String.init)
        let pb = b.split(separator: ".").map(String.init)
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : "0"
            let y = i < pb.count ? pb[i] : "0"
            if let xi = Int(x), let yi = Int(y) {
                if xi != yi { return xi > yi }
            } else if x != y { return x > y }
        }
        return false
    }
}

/// 源缓存异步写的墓碑门（#14）：删源后在途的后台写缓存
/// 不许把缓存文件写回。token 每次写/删递增，写前核对。
final class SourceCacheWriteGate: @unchecked Sendable {
    static let shared = SourceCacheWriteGate()
    private let lock = NSLock()
    private var tokens: [String: Int] = [:]
    func nextToken(for url: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        let token = (tokens[url] ?? 0) + 1
        tokens[url] = token
        return token
    }
    func invalidate(for url: String) { _ = nextToken(for: url) }
    func isCurrent(_ token: Int, for url: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return tokens[url] == token
    }
}

enum SourceError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

// MARK: - 源仓库 + 下载管理

@MainActor
final class SourcesStore: NSObject, ObservableObject {
    static let shared = SourcesStore()
    private let recordsKey = "sources.records.v1"
    static let autoCheckKey = "sk.sourceAutoCheck"

    @Published private(set) var records: [SourceRecord] = [] {
        didSet { invalidateDerived() }
    }
    @Published private(set) var fetched: [String: AppSource] = [:] {
        didSet { invalidateDerived() }
    }
    @Published private(set) var loadingURLs: Set<String> = []
    @Published private(set) var errors: [String: String] = [:]
    @Published var lastCheckedAt: Date?
    /// 下载并签装进行中意图（#15）：appID → 状态。放 store 而非
    /// 视图本地 @State，离开详情页再进来仍看得到、防重复启动。
    @Published private(set) var pendingInstalls: [String: PendingInstall] = [:]
    /// 最近一次下载并签装的结果文案（appID → 错误，nil 不存）。
    @Published private(set) var installResults: [String: String] = [:]

    struct PendingInstall: Equatable {
        enum Phase: Equatable { case waitingDownload, installing }
        var appID: String
        var version: String
        var downloadID: String
        var phase: Phase
        var startedAt: Date
    }

    /// 每源刷新代次（#14）：删源/重载递增，在途刷新回来先验
    /// 代次，旧结果不许把已删源的 fetched/errors/缓存复活。
    private var refreshGenerations: [String: Int] = [:]
    private var addingURLs: Set<String> = []
    /// 下载并签装任务（appID → 任务），重复调用 join 同一个。
    private var installTasks: [String: (token: String,
                                        task: Task<String?, Never>)] = [:]

    // #64 派生列表缓存：fetched/records 变化才失效，body 反复
    // 求值（下载进度 0.25s 发布）不再全量 flatMap+过滤+排序。
    private var dataVersion = 0
    private var cachedAllApps: (version: Int, value: [SourceApp])?
    private var cachedAllNews: (version: Int, value: [SourceNews])?
    private var cachedUpdates: (key: String,
        value: [(record: SignedAppRecord, app: SourceApp)])?
    private var cachedVisible: (key: String, value: [SourceApp])?
    private var cachedCategories: (key: String,
        value: [(name: String, count: Int)])?
    private func invalidateDerived() {
        dataVersion += 1
        cachedAllApps = nil
        cachedAllNews = nil
        cachedUpdates = nil
        cachedVisible = nil
        cachedCategories = nil
    }

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: recordsKey),
           let decoded = try? JSONDecoder().decode([SourceRecord].self, from: data) {
            // 0.6.5 起不内置源：迁移只移除旧版内置条目，用户自己加的源保留
            records = decoded.filter { !$0.builtin }
            if records.count != decoded.count { persist() }
        } else {
            records = []
        }
        loadCachedSources()
    }

    var autoCheckEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.autoCheckKey) as? Bool ?? true
    }
    func setAutoCheck(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.autoCheckKey)
        objectWillChange.send()
    }

    var allApps: [SourceApp] {
        if let cached = cachedAllApps, cached.version == dataVersion {
            return cached.value
        }
        let value = records.flatMap { fetched[$0.url]?.apps ?? [] }
        cachedAllApps = (dataVersion, value)
        return value
    }

    var allNews: [SourceNews] {
        if let cached = cachedAllNews, cached.version == dataVersion {
            return cached.value
        }
        let value = records.flatMap { fetched[$0.url]?.news ?? [] }
            .sorted { ($0.date ?? "") > ($1.date ?? "") }
        cachedAllNews = (dataVersion, value)
        return value
    }

    /// 可见应用（源/分类/搜索过滤+排序），结果按条件缓存（#64）。
    func visibleApps(sourceURL: String?, category: String?,
                     search: String) -> [SourceApp] {
        let key = "\(dataVersion)|\(sourceURL ?? "")|\(category ?? "")|\(search)"
        if let cached = cachedVisible, cached.key == key {
            return cached.value
        }
        var apps = allApps
        if let sourceURL {
            apps = apps.filter { $0.sourceURL == sourceURL }
        }
        if let category {
            apps = apps.filter { $0.category == category }
        }
        if !search.isEmpty {
            let q = search.lowercased()
            apps = apps.filter {
                $0.name.lowercased().contains(q)
                    || $0.bundleIdentifier.lowercased().contains(q)
                    || ($0.developerName ?? "").lowercased().contains(q)
            }
        }
        let value = apps.sorted {
            $0.name.localizedCompare($1.name) == .orderedAscending
        }
        cachedVisible = (key, value)
        return value
    }

    func categories(sourceURL: String?) -> [(name: String, count: Int)] {
        let key = "\(dataVersion)|\(sourceURL ?? "")"
        if let cached = cachedCategories, cached.key == key {
            return cached.value
        }
        var apps = allApps
        if let sourceURL {
            apps = apps.filter { $0.sourceURL == sourceURL }
        }
        var counts: [String: Int] = [:]
        for app in apps {
            if let category = app.category, !category.isEmpty {
                counts[category, default: 0] += 1
            }
        }
        let value = counts.map { (name: $0.key, count: $0.value) }
            .sorted { $0.count > $1.count }
        cachedCategories = (key, value)
        return value
    }

    func visibleNews(sourceURL: String?) -> [SourceNews] {
        guard let sourceURL else { return allNews }
        return allNews.filter { $0.sourceURL == sourceURL }
    }

    // MARK: 源内签装定制（按源+Bundle ID 存本机，下次自动带上）

    private func customizeKey(for app: SourceApp) -> String {
        "sk.sourceCustomize." + SHA256.hash(
            data: Data((app.sourceURL + "|" + app.bundleIdentifier).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    func savedCustomize(for app: SourceApp) -> CustomizeOptions? {
        guard let data = UserDefaults.standard.data(
            forKey: customizeKey(for: app)) else { return nil }
        return try? JSONDecoder().decode(CustomizeOptions.self, from: data)
    }

    func saveCustomize(_ options: CustomizeOptions?, for app: SourceApp) {
        let key = customizeKey(for: app)
        if let options, !options.isEmpty,
           let data = try? JSONEncoder().encode(options) {
            UserDefaults.standard.set(data, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
        objectWillChange.send()
    }

    /// 已签应用在源里有新版（按原始/实际 Bundle ID 匹配，不自动装）。
    var availableUpdates: [(record: SignedAppRecord, app: SourceApp)] {
        // 缓存键含已签记录指纹：记录变化（续签后版本变）自动失效
        let fingerprint = SignedAppsStore.shared.records
            .map { "\($0.bundleID)=\($0.version)" }.joined(separator: ",")
        let key = "\(dataVersion)|\(fingerprint)"
        if let cached = cachedUpdates, cached.key == key {
            return cached.value
        }
        var out: [(SignedAppRecord, SourceApp)] = []
        for rec in SignedAppsStore.shared.records where !rec.isSelf {
            let ids = [rec.originalBundleID, rec.bundleID].compactMap { $0 }
            if let app = allApps.first(where: { ids.contains($0.bundleIdentifier) }),
               let latest = app.latest,
               SourceParser.isNewer(latest.version, than: rec.version) {
                out.append((rec, app))
            }
        }
        cachedUpdates = (key, out)
        return out
    }

    // MARK: 源增删

    func addSource(urlText: String) async -> String? {
        var text = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.lowercased().hasPrefix("http") { text = "https://" + text }
        guard let url = URL(string: text), url.host != nil else {
            return "地址不对：填完整的源地址，如 https://example.com/source.json"
        }
        let key = url.absoluteString
        if records.contains(where: { $0.url == key }) { return "这个源已经添加过了。" }
        // 防并发重复添加同一源（双击/两个入口同时加）
        guard !addingURLs.contains(key) else { return "这个源正在添加中，等一下。" }
        addingURLs.insert(key)
        defer { addingURLs.remove(key) }
        do {
            let (source, data) = try await fetch(url: key)
            // 拉取期间可能已被别的入口添加/恢复覆盖，不重复加
            guard !records.contains(where: { $0.url == key }) else {
                return "这个源已经添加过了。"
            }
            records.append(SourceRecord(url: key, name: source.name, builtin: false))
            fetched[key] = source
            errors[key] = nil
            writeCache(data, for: key)
            persist()
            SharedLog.add("软件源", "已添加源 \(source.name)，应用 \(source.apps.count) 个")
            return nil
        } catch {
            return "添加失败：\(Self.chinese(error))。确认地址是源 JSON、网络通、不用登录。"
        }
    }

    func removeSource(_ record: SourceRecord) {
        // #14：先作废刷新代次，在途刷新回来验不过代次，
        // fetched/errors/缓存都不会被复活写回。
        refreshGenerations[record.url, default: 0] += 1
        SourceCacheWriteGate.shared.invalidate(for: record.url)
        loadingURLs.remove(record.url)
        records.removeAll { $0.url == record.url }
        fetched[record.url] = nil
        errors[record.url] = nil
        try? FileManager.default.removeItem(at: cacheFile(for: record.url))
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: recordsKey)
        }
    }

    /// 备份恢复后重读源列表（恢复流程已写回 UserDefaults）。
    func reloadRecords() {
        // 在途刷新全部作废，恢复后的列表不被旧刷新覆盖
        for record in records {
            refreshGenerations[record.url, default: 0] += 1
        }
        loadingURLs = []
        if let data = UserDefaults.standard.data(forKey: recordsKey),
           let decoded = try? JSONDecoder().decode(
               [SourceRecord].self, from: data) {
            records = decoded.filter { !$0.builtin }
        } else {
            records = []
        }
        fetched = fetched.filter { key, _ in
            records.contains { $0.url == key }
        }
        errors = errors.filter { key, _ in
            records.contains { $0.url == key }
        }
        loadCachedSources()
    }

    // MARK: 拉取

    func refreshAll() async {
        // #14：lastCheckedAt 只在某个源实际完成刷新时更新
        // （见 refresh 内），并发第二次 refreshAll 全部跳过
        // 加载中源时不再假报「刚检查过」。
        for record in records { await refresh(record) }
    }

    /// 返回是否实际完成了一次拉取（成功或失败都算完成；
    /// 已在加载中被跳过、或源已删被作废则返回 false）。
    @discardableResult
    func refresh(_ record: SourceRecord) async -> Bool {
        guard records.contains(where: { $0.url == record.url }),
              !loadingURLs.contains(record.url) else { return false }
        let generation = (refreshGenerations[record.url] ?? 0) + 1
        refreshGenerations[record.url] = generation
        loadingURLs.insert(record.url)
        defer {
            // 只有本代次才清加载标记，删源后新加同源的刷新不受影响
            if refreshGenerations[record.url] == generation {
                loadingURLs.remove(record.url)
            }
        }
        func stillCurrent() -> Bool {
            refreshGenerations[record.url] == generation
                && records.contains(where: { $0.url == record.url })
                && !Task.isCancelled
        }
        do {
            let (source, data) = try await fetch(url: record.url)
            guard stillCurrent() else { return false }
            fetched[record.url] = source
            errors[record.url] = nil
            writeCache(data, for: record.url)
            if let i = records.firstIndex(where: { $0.url == record.url }),
               records[i].name != source.name {
                records[i].name = source.name
                persist()
            }
            lastCheckedAt = Date()
            return true
        } catch {
            guard stillCurrent() else { return false }
            errors[record.url] = Self.chinese(error)
            lastCheckedAt = Date()
            return true
        }
    }

    /// 源 JSON 大小上限（#48）：正常源几百 KB 到几 MB，
    /// 超过上限多半填错地址/恶意响应，拒绝整读防 OOM。
    private static let maxSourceBytes: Int64 = 32 * 1024 * 1024

    private func fetch(url: String) async throws -> (AppSource, Data) {
        guard let u = URL(string: url) else { throw SourceError.message("源地址无效") }
        var req = URLRequest(url: u)
        req.setValue("SignKeeper", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 30
        // #48：下载到文件再按大小设限读入，不整份进内存后才发现过大；
        // 解析移后台，主线程只赋值。
        let (fileURL, resp) = try await URLSession.shared.download(for: req)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw SourceError.message("源服务器返回 \(http.statusCode)")
        }
        let size = Int64((try? fileURL.resourceValues(
            forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        guard size <= Self.maxSourceBytes else {
            throw SourceError.message(
                "源数据过大（\(Self.sizeText(size))，上限 \(Self.sizeText(Self.maxSourceBytes))），确认填的是源 JSON 地址。")
        }
        let data = try Data(contentsOf: fileURL)
        let source = try await Task.detached(priority: .userInitiated) {
            try SourceParser.parse(data: data, url: url)
        }.value
        return (source, data)
    }

    private func writeCache(_ data: Data, for url: String) {
        let file = cacheFile(for: url)
        let token = SourceCacheWriteGate.shared.nextToken(for: url)
        DispatchQueue.global(qos: .utility).async {
            guard SourceCacheWriteGate.shared.isCurrent(token, for: url)
            else { return }
            try? data.write(to: file, options: .atomic)
        }
    }

    private func cacheFile(for url: String) -> URL {
        let hash = SHA256.hash(data: Data(url.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return Self.cacheDir.appendingPathComponent(hash + ".json")
    }

    private static var cacheDir: URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sources", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func loadCachedSources() {
        // #48：缓存读取+解析移后台，不再冷启动同步解析全部源；
        // 回来时只补仍存在、且还没被刷新结果覆盖的源。
        let snapshot = records
        guard !snapshot.isEmpty else { return }
        let files = snapshot.map { ($0.url, cacheFile(for: $0.url)) }
        Task.detached(priority: .utility) { [weak self] in
            var parsed: [String: AppSource] = [:]
            for (url, file) in files {
                let size = Int64((try? file.resourceValues(
                    forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                guard size > 0, size <= Self.maxSourceBytes,
                      let data = try? Data(contentsOf: file),
                      let source = try? SourceParser.parse(
                          data: data, url: url) else { continue }
                parsed[url] = source
            }
            guard !parsed.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                for (url, source) in parsed
                where self.records.contains(where: { $0.url == url })
                    && self.fetched[url] == nil {
                    self.fetched[url] = source
                }
            }
        }
    }

    // MARK: 下载（统一走下载管理中心）

    func download(for app: SourceApp) -> DownloadItem? {
        DownloadCenter.shared.item(forSourceAppID: app.id)
    }

    func startDownload(app: SourceApp, version: SourceAppVersion) {
        DownloadCenter.shared.startSource(app: app, version: version)
    }

    func isInstallPending(appID: String) -> Bool {
        pendingInstalls[appID] != nil
    }

    /// 取消下载并签装意图（下载本身不取消，去下载中心管）。
    func cancelDownloadAndInstall(appID: String) {
        installTasks[appID]?.task.cancel()
    }

    /// 下载并签装一条龙：没下载先下载，完成后走现有两阶段签装。
    /// 定制优先用源内保存的签装定制，没有则用签名偏好默认
    /// （插件自动匹配在下载中心签装时统一带上）。
    ///
    /// #15 状态机放 store：同 App 重复调用 join 同一任务不重复
    /// 启动；进行中切版本被拒绝；暂停后继续下载会自动接上
    /// 安装链（此前暂停即返回、恢复后断链）；轮询带取消与
    /// 总超时，不再无限等。
    func downloadAndInstall(app: SourceApp, version: SourceAppVersion) async -> String? {
        if let existing = installTasks[app.id] {
            if pendingInstalls[app.id]?.version == version.version {
                return await existing.task.value
            }
            return "正在处理 v\(pendingInstalls[app.id]?.version ?? "") 的下载并签装，等它结束或先取消，再切版本。"
        }
        let token = UUID().uuidString
        let task = Task<String?, Never> { [weak self] in
            guard let self else { return "已取消。" }
            return await self.runDownloadAndInstall(
                app: app, version: version)
        }
        installTasks[app.id] = (token, task)
        let result = await task.value
        if installTasks[app.id]?.token == token {
            installTasks[app.id] = nil
            pendingInstalls[app.id] = nil
        }
        if let result {
            installResults[app.id] = result
        } else {
            installResults[app.id] = nil
        }
        return result
    }

    private func runDownloadAndInstall(
        app: SourceApp, version: SourceAppVersion) async -> String? {
        let center = DownloadCenter.shared
        let customize = savedCustomize(for: app)
        // 只复用同版本已下载包：选了旧版本却装已下好的新版是装错包
        if let item = download(for: app), item.state == .done,
           item.version == version.version {
            pendingInstalls[app.id] = PendingInstall(
                appID: app.id, version: version.version,
                downloadID: item.id, phase: .installing,
                startedAt: Date())
            return await center.install(item: item, customize: customize)
        }
        let id = center.startSource(app: app, version: version)
        pendingInstalls[app.id] = PendingInstall(
            appID: app.id, version: version.version, downloadID: id,
            phase: .waitingDownload, startedAt: Date())
        // 总超时 12 小时（大包慢网也够）；暂停不算失败，继续等
        // 用户在下载中心/详情页点继续，恢复后自动接安装链。
        let deadline = Date().addingTimeInterval(12 * 3600)
        while true {
            do {
                try await Task.sleep(nanoseconds: 500_000_000)
            } catch {
                return "已取消下载并签装（下载本身没取消，去下载管理中心可继续或删除）。"
            }
            if Task.isCancelled {
                return "已取消下载并签装（下载本身没取消，去下载管理中心可继续或删除）。"
            }
            if Date() > deadline {
                return "等下载超时（12 小时还没下完），去下载管理中心看进度，下完后手动点签名并安装。"
            }
            guard let item = center.item(id: id) else {
                return "下载记录已删除，下载并签装已取消。"
            }
            switch item.state {
            case .done:
                pendingInstalls[app.id]?.phase = .installing
                return await center.install(
                    item: item, customize: customize)
            case .failed:
                return item.errorText ?? "下载失败，去下载管理中心点重试。"
            case .waiting, .downloading, .verifying, .paused:
                continue
            }
        }
    }

    nonisolated static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    nonisolated static func chinese(_ error: Error) -> String {
        if let e = error as? SourceError { return e.errorDescription ?? "\(e)" }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                return "网络断了，检查网络后重试"
            case NSURLErrorTimedOut: return "连接超时，换网络或稍后重试"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
                return "域名解析不到，确认地址没填错"
            case NSURLErrorCancelled: return "已取消"
            default: break
            }
        }
        return error.localizedDescription
    }
}

// MARK: - 软件源页

struct SourcesView: View {
    @ObservedObject private var store = SourcesStore.shared
    @ObservedObject private var center = DownloadCenter.shared
    @ObservedObject private var installer = SignInstallManager.shared
    @State private var search = ""
    @State private var selectedSourceURL: String?  // nil = 全部
    @State private var selectedCategory: String?  // nil = 全部分类
    @State private var showAdd = false
    @State private var addText = ""
    @State private var addError: String?
    @State private var adding = false

    // #64：派生列表走 store 缓存（数据/条件不变不重算），
    // body 里每份只求值一次（见 body 开头 let 绑定）。
    private var categories: [(name: String, count: Int)] {
        store.categories(sourceURL: selectedSourceURL)
    }
    private var visibleNews: [SourceNews] {
        store.visibleNews(sourceURL: selectedSourceURL)
    }
    private var visibleApps: [SourceApp] {
        store.visibleApps(sourceURL: selectedSourceURL,
                          category: selectedCategory, search: search)
    }

    /// #59 空状态文案分档：加载中 / 搜索无结果 / 分类为空 /
    /// 单源失败 / 单源无应用 / 全部失败，不再一律「没有应用」。
    private var emptyAppsText: String {
        if !store.loadingURLs.isEmpty, store.fetched.isEmpty {
            return "正在拉取源…"
        }
        if !search.isEmpty {
            return "没搜到「\(search)」：换个关键词，或清空搜索看全部。"
        }
        if let selectedCategory {
            return "「\(SourceParser.categoryTitle(selectedCategory))」分类下没有应用，换个分类或看全部。"
        }
        if let selectedSourceURL {
            if let error = store.errors[selectedSourceURL] {
                return "这个源拉取失败：\(error)下拉刷新重试，或检查源地址/网络。"
            }
            if store.loadingURLs.contains(selectedSourceURL) {
                return "正在拉取这个源…"
            }
            return "这个源里没有应用。下拉刷新，或换个源看。"
        }
        if !store.records.isEmpty,
           store.records.allSatisfy({ store.errors[$0.url] != nil }) {
            return "全部源都拉取失败，检查网络后下拉刷新，或逐个看源下面的错误说明。"
        }
        if !store.loadingURLs.isEmpty {
            return "正在拉取源…"
        }
        return "没有应用。下拉刷新，或检查源地址/网络。"
    }

    var body: some View {
        // 每份派生列表只求值一次（此前 visibleApps 一次 body 算 3 次）
        let updates = store.availableUpdates
        let news = visibleNews
        let cats = categories
        let apps = visibleApps
        return NavigationStack {
            List {
                if !updates.isEmpty {
                    Section("有新版本") {
                        ForEach(updates, id: \.record.bundleID) { pair in
                            NavigationLink { SourceAppDetailView(app: pair.app) } label: {
                                appRow(pair.app, badge: "已装 \(pair.record.version) → \(pair.app.latest?.version ?? "")")
                            }
                        }
                    }
                }

                Section("我的源") {
                    ForEach(store.records) { record in
                        sourceRow(record)
                    }
                    Button { showAdd = true } label: {
                        Label("添加软件源", systemImage: "plus.circle")
                    }
                    NavigationLink { DownloadCenterView() } label: {
                        Label("下载管理中心", systemImage: "arrow.down.circle")
                    }
                    if store.records.isEmpty {
                        EmptyGuide(icon: "square.stack.3d.up",
                                   title: "还没有软件源",
                                   detail: "点上面「添加软件源」，粘贴你自己的源地址（兼容 AltStore / SideStore 通用 JSON 格式）。只添加你信任的源，下载的 IPA 用你的签名身份（ID 或自备证书）签名。")
                    }
                }

                if !news.isEmpty {
                    Section("源内资讯") {
                        ForEach(news.prefix(20)) { news in
                            NavigationLink {
                                SourceNewsDetailView(news: news)
                            } label: {
                                newsRow(news)
                            }
                        }
                    }
                }

                if !cats.isEmpty {
                    Section("分类浏览") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                categoryChip(title: "全部", category: nil)
                                ForEach(cats, id: \.name) { item in
                                    categoryChip(
                                        title: "\(SourceParser.categoryTitle(item.name)) \(item.count)",
                                        category: item.name)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .listRowInsets(EdgeInsets(
                            top: 4, leading: 16, bottom: 4, trailing: 16))
                    }
                }

                if !store.records.isEmpty {
                Section(selectedCategory.map {
                    "\(SourceParser.categoryTitle($0))应用"
                } ?? (selectedSourceURL == nil ? "全部应用" : "源内应用")) {
                    if apps.isEmpty {
                        if !store.loadingURLs.isEmpty, store.fetched.isEmpty {
                            HStack { ProgressView(); Text(emptyAppsText).foregroundStyle(.secondary) }
                        } else {
                            Text(emptyAppsText)
                                .foregroundStyle(.secondary)
                        }
                    } else if !store.loadingURLs.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在刷新源，列表可能还会更新…")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(apps) { app in
                        NavigationLink { SourceAppDetailView(app: app) } label: {
                            appRow(app, badge: nil)
                        }
                    }
                }
                }
            }
            .skListStyle()
            .navigationTitle("软件源")
            .searchable(text: $search, prompt: "搜应用名 / 开发者 / Bundle ID")
            .refreshable { await store.refreshAll() }
            .task {
                if store.fetched.isEmpty || store.autoCheckEnabled {
                    await store.refreshAll()
                }
            }
            .sheet(isPresented: $showAdd) { addSheet }
        }
    }

    private func categoryChip(title: String, category: String?) -> some View {
        let selected = selectedCategory == category
        return Button {
            selectedCategory = category
        } label: {
            Text(title)
                .font(.subheadline.weight(selected ? .bold : .regular))
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(selected ? SKPalette.primaryFill
                                     : SKPalette.surfaceSecondary,
                            in: Capsule())
                .foregroundStyle(selected ? SKPalette.onPrimary
                                          : SKPalette.ink)
        }
        .buttonStyle(.plain)
    }

    private func newsRow(_ news: SourceNews) -> some View {
        HStack(spacing: 12) {
            if let imageURL = news.imageURL, let url = URL(string: imageURL) {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else {
                        iconPlaceholder(size: 44)
                    }
                }
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                Image(systemName: "newspaper")
                    .foregroundStyle(SKPalette.rowIcon)
                    .frame(width: SKMetrics.iconFrame)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(news.title).font(SKText.rowTitle).lineLimit(2)
                Text([news.sourceName,
                      news.date.map { String($0.prefix(10)) }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(SKText.footnote)
                    .foregroundStyle(SKPalette.inkTertiary).lineLimit(1)
                if let caption = news.caption, !caption.isEmpty {
                    Text(caption).font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkSecondary).lineLimit(2)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func sourceRow(_ record: SourceRecord) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "globe")
                .foregroundStyle(SKPalette.rowIcon)
                .frame(width: SKMetrics.iconFrame)
            VStack(alignment: .leading, spacing: 1) {
                Text(store.fetched[record.url]?.name ?? record.name)
                    .font(SKText.rowTitle).lineLimit(1)
                Text(record.url).font(SKText.footnote)
                    .foregroundStyle(SKPalette.inkTertiary)
                    .lineLimit(1).truncationMode(.middle)
                if let err = store.errors[record.url] {
                    Text(err).font(SKText.footnote)
                        .foregroundStyle(SKPalette.critical).lineLimit(2)
                }
            }
            Spacer()
            if store.loadingURLs.contains(record.url) {
                ProgressView()
            } else if let src = store.fetched[record.url] {
                Text("\(src.apps.count) 个应用").font(SKText.footnote)
                    .foregroundStyle(SKPalette.inkSecondary)
            }
            Image(systemName: selectedSourceURL == record.url ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selectedSourceURL == record.url ? SKPalette.healthy : SKPalette.inkTertiary)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            selectedSourceURL = selectedSourceURL == record.url ? nil : record.url
            selectedCategory = nil
        }
        .swipeActions {
            Button("删除源", role: .destructive) { store.removeSource(record) }
            Button("刷新") { Task { await store.refresh(record) } }
        }
    }

    private func appRow(_ app: SourceApp, badge: String?) -> some View {
        HStack(spacing: 12) {
            appIcon(app.iconURL, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(SKText.rowTitleStrong).lineLimit(1)
                Text([app.developerName, app.latest.map { "v\($0.version)" },
                      app.latest?.size.map { SourcesStore.sizeText($0) }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(SKText.footnote).foregroundStyle(SKPalette.inkSecondary)
                    .lineLimit(1)
                if let badge {
                    Text(badge).font(SKText.badge).foregroundStyle(SKPalette.healthy)
                }
            }
            Spacer()
            if let dl = store.download(for: app) {
                downloadBadge(dl)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func downloadBadge(_ dl: DownloadItem) -> some View {
        switch dl.state {
        case .downloading:
            Text("\(Int(dl.progress * 100))%").font(SKText.badge)
                .foregroundStyle(SKPalette.inkSecondary)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(SKPalette.healthy)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(SKPalette.critical)
        case .waiting:
            Image(systemName: "clock").foregroundStyle(SKPalette.inkSecondary)
        case .paused:
            Image(systemName: "pause.circle").foregroundStyle(SKPalette.warning)
        case .verifying:
            Text("校验中").font(SKText.badge)
                .foregroundStyle(SKPalette.inkSecondary)
        }
    }

    private var addSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("源地址，如 https://example.com/source.json", text: $addText)
                        .keyboardType(.URL).autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    if let addError {
                        Text(addError).font(.footnote).foregroundStyle(SKPalette.critical)
                    }
                } footer: {
                    Text("兼容 AltStore / SideStore 通用源格式。只添加你信任的源，下载的 IPA 会用你的签名身份（ID 或自备证书）签名。")
                }
            }
            .navigationTitle("添加软件源")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showAdd = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(adding ? "验证中…" : "添加") {
                        adding = true; addError = nil
                        Task {
                            let err = await store.addSource(urlText: addText)
                            adding = false
                            if let err { addError = err } else {
                                addText = ""; showAdd = false
                            }
                        }
                    }
                    .disabled(adding || addText.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

@ViewBuilder
func appIcon(_ urlText: String?, size: CGFloat) -> some View {
    if let urlText, let url = URL(string: urlText) {
        AsyncImage(url: url) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                iconPlaceholder(size: size)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.24))
    } else {
        iconPlaceholder(size: size)
    }
}

private func iconPlaceholder(size: CGFloat) -> some View {
    RoundedRectangle(cornerRadius: size * 0.24)
        .fill(SKPalette.surfaceSecondary)
        .frame(width: size, height: size)
        .overlay {
            Image(systemName: "app").foregroundStyle(SKPalette.inkTertiary)
        }
}

// MARK: - 应用详情

struct SourceAppDetailView: View {
    let app: SourceApp
    @ObservedObject private var store = SourcesStore.shared
    @ObservedObject private var center = DownloadCenter.shared
    @ObservedObject private var installer = SignInstallManager.shared
    @State private var selectedVersion: SourceAppVersion?
    // #15：working 不再是视图本地状态，读 store 的 pendingInstalls，
    // 离开详情页再进来仍显示进行中、不能重复启动。
    private var working: Bool { store.isInstallPending(appID: app.id) }
    private var pendingPhase: SourcesStore.PendingInstall.Phase? {
        store.pendingInstalls[app.id]?.phase
    }
    @State private var resultText: String?
    @State private var screenshotIndex: Int?
    @State private var confirmDeleteDownload = false

    private var version: SourceAppVersion? { selectedVersion ?? app.latest }

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    appIcon(app.iconURL, size: 64)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.name).font(SKText.moduleTitle)
                            .lineLimit(2)
                        if let dev = app.developerName {
                            Text(dev).font(SKText.secondary)
                                .foregroundStyle(SKPalette.inkSecondary)
                                .lineLimit(1)
                        }
                        Text(app.bundleIdentifier).font(SKText.footnote)
                            .foregroundStyle(SKPalette.inkTertiary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                if let sub = app.subtitle {
                    Text(sub).font(SKText.secondary)
                }
                infoRow("来源", app.sourceName)
                if let category = app.category, !category.isEmpty {
                    infoRow("分类", SourceParser.categoryTitle(category))
                }
                if let v = version {
                    infoRow("版本", v.version + (v.buildVersion.map { " (\($0))" } ?? ""))
                    if let size = v.size { infoRow("大小", SourcesStore.sizeText(size)) }
                    if let minOS = v.minOSVersion { infoRow("最低系统", "iOS \(minOS)") }
                    if let date = v.date { infoRow("发布日期", String(date.prefix(10))) }
                }
            }

            if !app.screenshotURLs.isEmpty {
                Section("截图") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        // #52：LazyHStack 只加载可见截图，不再一打开
                        // 详情全部原图同时解码驻内存
                        LazyHStack(spacing: 10) {
                            ForEach(Array(app.screenshotURLs.enumerated()),
                                    id: \.offset) { index, urlText in
                                Button { screenshotIndex = index } label: {
                                    AsyncImage(url: URL(string: urlText)) { phase in
                                        if let image = phase.image {
                                            image.resizable().scaledToFill()
                                        } else {
                                            RoundedRectangle(cornerRadius: 12)
                                                .fill(SKPalette.surfaceSecondary)
                                                .overlay { ProgressView() }
                                        }
                                    }
                                    .frame(width: 150, height: 300)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .listRowInsets(EdgeInsets(
                        top: 6, leading: 16, bottom: 6, trailing: 16))
                }
            }

            Section {
                NavigationLink {
                    SourceCustomizeView(app: app)
                } label: {
                    HStack {
                        Label("签装定制", systemImage: "slider.horizontal.3")
                        Spacer()
                        Text(store.savedCustomize(for: app)?.summary
                             ?? "用默认偏好")
                            .font(.footnote).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Text("改名/改 Bundle ID/插件注入/需要 JIT 等在这里先定好，点下载并签装时带上；不定制就用设置「签名与导入偏好」的默认。")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section {
                if app.versions.count > 1 {
                    Picker("选择版本", selection: Binding(
                        get: { version?.id ?? "" },
                        set: { id in selectedVersion = app.versions.first { $0.id == id } })) {
                        ForEach(app.versions) { v in
                            Text(v.version).tag(v.id)
                        }
                    }
                    // #53：下载并签装进行中不许切版本（装的和看的对不上）
                    .disabled(working)
                }
                SigningIdentityRow()
                downloadSection
                if let text = resultText ?? store.installResults[app.id] {
                    Text(text).font(SKText.secondary)
                        .foregroundStyle(SKPalette.critical)
                }
                if working {
                    HStack(spacing: 18) {
                        Text(pendingPhase == .installing
                             ? "正在签名安装…" : "下载完成后会自动签名安装，离开本页不影响。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("取消自动签装", role: .destructive) {
                            store.cancelDownloadAndInstall(appID: app.id)
                        }
                        .font(.footnote)
                    }
                }
                if installer.isBusy || !installer.steps.isEmpty {
                    ForEach(installer.steps) { step in
                        HStack {
                            stepIcon(step.state)
                            Text(step.title)
                            if !step.detail.isEmpty {
                                Text(step.detail).font(.footnote)
                                    .foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    if !installer.statusText.isEmpty {
                        Text(installer.statusText).font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("下载签装")
            } footer: {
                Text(SignModeStore.isCertificate
                     ? "当前自备证书模式：下载后用当前证书直接签名（不登录 Apple ID），再按提示连 Wi-Fi 或开飞行模式发送安装（两阶段）。"
                     : "先联网下载并完成签名准备，再按提示连 Wi-Fi 或开飞行模式发送安装（两阶段）。")
            }

            if let desc = version?.localizedDescription ?? app.localizedDescription,
               !desc.isEmpty {
                Section("版本说明") {
                    Text(desc).font(SKText.secondary)
                }
            }
        }
        .skListStyle()
        .navigationTitle(app.name)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: Binding(
            get: { screenshotIndex.map { ScreenshotPage(index: $0) } },
            set: { screenshotIndex = $0?.index })) { page in
            ScreenshotGalleryView(urls: app.screenshotURLs,
                                  startIndex: page.index)
        }
    }

    @ViewBuilder
    private var downloadSection: some View {
        if let v = version {
            let dl = store.download(for: app)
            if let dl, dl.version == v.version {
                switch dl.state {
                case .waiting:
                    VStack(alignment: .leading, spacing: 6) {
                        Text("排队等待下载（同时最多下 2 个），去下载管理中心可暂停/取消。")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("暂停", role: .destructive) { center.pause(id: dl.id) }
                    }
                case .downloading:
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: dl.progress)
                        Text("下载中 \(Int(dl.progress * 100))% · \(SourcesStore.sizeText(dl.receivedBytes))"
                             + (center.speeds[dl.id].map { " · \(SourcesStore.sizeText($0))/s" } ?? ""))
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("暂停", role: .destructive) { center.pause(id: dl.id) }
                    }
                case .paused:
                    if let msg = dl.errorText {
                        Text(msg).font(.footnote).foregroundStyle(SKPalette.warning)
                    }
                    // #15：有下载并签装意图时，继续下载后自动接安装链
                    Button(working ? "继续下载（下完自动签装）" : "继续下载") {
                        center.retry(id: dl.id)
                    }
                case .verifying:
                    HStack { ProgressView(); Text("校验文件中…") }
                case .failed:
                    Text(dl.errorText ?? "下载失败，点重试。")
                        .font(.footnote).foregroundStyle(SKPalette.critical)
                    Button("重试下载") { center.retry(id: dl.id) }
                case .done:
                    StatefulButton(title: working ? "签装中…" : "签名并安装",
                                   icon: "signature",
                                   state: working ? .running : .idle) {
                        runInstall(v)
                    }
                    Button("删除已下载文件", role: .destructive) {
                        confirmDeleteDownload = true
                    }
                    // #53：签装进行中不许删正在安装的文件
                    .disabled(working || center.isInstalling(id: dl.id))
                    .confirmationDialog("删除已下载文件？",
                                        isPresented: $confirmDeleteDownload,
                                        titleVisibility: .visible) {
                        Button("删除记录和文件", role: .destructive) {
                            center.remove(id: dl.id, deleteFile: true)
                        }
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("下载记录和文件都会删掉，想再装要重新下载。")
                    }
                }
            } else {
                StatefulButton(title: working ? "处理中…" : "下载并签装",
                               icon: "arrow.down.circle",
                               state: working ? .running : .idle) {
                    runInstall(v)
                }
            }
        }
    }

    private func runInstall(_ v: SourceAppVersion) {
        guard !working else { return }
        resultText = nil
        Task {
            resultText = await store.downloadAndInstall(app: app, version: v)
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary).fixedSize()
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
                .lineLimit(2).truncationMode(.middle)
        }
        .font(SKText.secondary)
    }

    @ViewBuilder
    private func stepIcon(_ state: SignInstallManager.StepItem.State) -> some View {
        switch state {
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(SKPalette.healthy)
        case .running: ProgressView()
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(SKPalette.critical)
        case .warning: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(SKPalette.warning)
        case .pending: Image(systemName: "circle").foregroundStyle(.secondary)
        }
    }
}


// MARK: - 截图画廊 / 资讯详情 / 源内签装定制（0.6.9）

private struct ScreenshotPage: Identifiable {
    var index: Int
    var id: Int { index }
}

struct ScreenshotGalleryView: View {
    let urls: [String]
    let startIndex: Int
    @Environment(\.dismiss) private var dismiss
    @State private var selection = 0

    var body: some View {
        NavigationStack {
            TabView(selection: $selection) {
                ForEach(Array(urls.enumerated()), id: \.offset) { index, urlText in
                    AsyncImage(url: URL(string: urlText)) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFit()
                        } else if phase.error != nil {
                            VStack(spacing: 8) {
                                Image(systemName: "photo.badge.exclamationmark")
                                    .font(.largeTitle)
                                Text("这张截图加载失败，检查网络后重试。")
                                    .font(.footnote)
                            }
                            .foregroundStyle(.secondary)
                        } else {
                            ProgressView()
                        }
                    }
                    .tag(index)
                    .padding()
                }
            }
            .tabViewStyle(.page)
            .navigationTitle("截图 \(selection + 1)/\(urls.count)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onAppear { selection = startIndex }
        }
    }
}

struct SourceNewsDetailView: View {
    let news: SourceNews
    @ObservedObject private var store = SourcesStore.shared

    private var relatedApp: SourceApp? {
        guard let bundleID = news.appBundleID else { return nil }
        return store.allApps.first { $0.bundleIdentifier == bundleID }
    }

    var body: some View {
        List {
            if let imageURL = news.imageURL, let url = URL(string: imageURL) {
                Section {
                    AsyncImage(url: url) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFit()
                        } else {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(SKPalette.surfaceSecondary)
                                .frame(height: 180)
                                .overlay { ProgressView() }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .listRowInsets(EdgeInsets(
                        top: 6, leading: 16, bottom: 6, trailing: 16))
                }
            }
            Section {
                Text(news.title).font(.headline)
                Text([news.sourceName,
                      news.date.map { String($0.prefix(10)) }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.footnote).foregroundStyle(.secondary)
                if let caption = news.caption, !caption.isEmpty {
                    Text(caption).font(.subheadline)
                }
            }
            if let app = relatedApp {
                Section {
                    NavigationLink { SourceAppDetailView(app: app) } label: {
                        Label("查看相关应用：\(app.name)",
                              systemImage: "app.badge")
                    }
                }
            }
            if let urlText = news.url, let url = URL(string: urlText),
               url.scheme == "https" || url.scheme == "http" {
                Section {
                    Link(destination: url) {
                        Label("打开原文链接", systemImage: "safari")
                    }
                } footer: {
                    Text("资讯内容来自你添加的软件源，续签管家只展示不背书。")
                }
            }
        }
        .skListStyle()
        .navigationTitle("源内资讯")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 源内签装定制：下载前先定好改包配置（含插件注入/需要 JIT），
/// 按源+Bundle ID 存本机，签装时带上；初始值来自签名偏好默认。
struct SourceCustomizeView: View {
    let app: SourceApp
    @ObservedObject private var store = SourcesStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var customize = CustomizeOptions()
    @State private var loaded = false

    var body: some View {
        List {
            Section {
                TextField("改名（留空不改，原名 \(app.name)）",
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
                    TextField("改版本", text: $customize.customVersion)
                    TextField("改构建号", text: $customize.customBuild)
                }
                Toggle("文件共享（文件 App 里能看到 App 文档）",
                       isOn: Binding(get: { customize.fileSharing ?? false },
                                     set: { customize.fileSharing = $0 }))
                Toggle("需要 JIT（模拟器等，启动前提示开 JIT）",
                       isOn: Binding(get: { customize.needsJIT ?? false },
                                     set: { customize.needsJIT = $0 ? true : nil }))
                prefToggle("防关联标识保护（新包 Bundle ID 加随机后缀）",
                           \.antiAssociation)
                prefToggle("移除机型限制", \.removeDeviceLimit)
                prefToggle("移除 Watch 伴侣包", \.removeWatch)
                prefToggle("移除应用跳转（URL Scheme）", \.removeURLSchemes)
                prefToggle("修复白色图标（透明底填白）", \.fixWhiteIcon)
                prefToggle("修复深色图标（透明底填深色）", \.fixDarkIcon)
                prefToggle("默认游戏模式", \.gameMode)
            } header: {
                Text("改包定制（\(app.name)）")
            } footer: {
                Text("扩展保留/移除要等下载后解析出扩展清单才能选：需要关扩展时，下载后去文件工作台点这个 IPA 进导入页签装。换图标同理在导入页。")
            }
            Section("插件注入（自备 dylib / deb）") {
                PluginEditorView(plugins: Binding(
                    get: { customize.injectPlugins ?? [] },
                    set: { customize.injectPlugins = $0.isEmpty ? nil : $0 }))
            }
            Section {
                Button("保存定制") {
                    store.saveCustomize(customize, for: app)
                    dismiss()
                }
                .disabled(!customize.customBundleID.isEmpty
                          && !CustomizeEngine.validBundleID(
                              customize.customBundleID))
                if store.savedCustomize(for: app) != nil {
                    Button("清除已保存定制（回到默认偏好）",
                           role: .destructive) {
                        store.saveCustomize(nil, for: app)
                        dismiss()
                    }
                }
                if !customize.isEmpty {
                    Text("当前定制：\(customize.summary)")
                        .font(.footnote).foregroundStyle(Theme.caramel)
                }
            }
        }
        .skListStyle()
        .navigationTitle("签装定制")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            customize = store.savedCustomize(for: app)
                ?? SignPrefs.applyingPluginAutoMatch(
                    SignPrefs.defaultCustomize(extensions: []),
                    bundleID: app.bundleIdentifier)
        }
    }

    private func prefToggle(_ title: String,
                            _ keyPath: WritableKeyPath<CustomizeOptions, Bool?>)
        -> some View {
        Toggle(title, isOn: Binding(
            get: { customize[keyPath: keyPath] ?? false },
            set: { customize[keyPath: keyPath] = $0 ? true : nil }))
    }
}
