// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import SwiftUI

/// 签名与导入偏好（0.6.5 做全，0.6.9 补插件两项）：每项都真实
/// 影响导入/签名/导出流程，导入页单次调整可覆盖默认改包配置。
enum SignPrefs {
    private static func bool(_ key: String, _ def: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? def
    }
    private static func string(_ key: String, _ def: String) -> String {
        let v = UserDefaults.standard.string(forKey: key) ?? ""
        return v.isEmpty ? def : v
    }

    // 快捷安装与自动化
    static var externalQuickInstall: Bool { bool("sk.pref.externalQuick", true) }
    static var autoInstallAfterSign: Bool { bool("sk.pref.autoInstall", true) }
    static var cleanupAfterInstall: Bool { bool("sk.pref.cleanupAfterInstall", false) }
    static var skipPrecheck: Bool { bool("sk.pref.skipPrecheck", false) }

    // 文件自动化
    static var downloadAutoImportWorkspace: Bool { bool("sk.pref.dlAutoImport", true) }
    static var deleteDownloadAfterImport: Bool { bool("sk.pref.delDlAfterImport", false) }
    static var cleanTempAfterImport: Bool { bool("sk.pref.cleanTempAfterImport", false) }
    static var folderModeWorkbench: Bool { bool("sk.pref.folderMode", false) }

    // 默认改包配置
    static var antiAssociation: Bool { bool("sk.pref.antiAssoc", false) }
    static var fileSharingDefault: Bool { bool("sk.pref.fileSharing", false) }
    static var removeDeviceLimit: Bool { bool("sk.pref.removeDeviceLimit", false) }
    static var removeWatch: Bool { bool("sk.pref.removeWatch", false) }
    static var removeURLSchemes: Bool { bool("sk.pref.removeURLSchemes", false) }
    static var fixWhiteIcon: Bool { bool("sk.pref.fixWhiteIcon", false) }
    static var fixDarkIcon: Bool { bool("sk.pref.fixDarkIcon", false) }
    static var gameModeDefault: Bool { bool("sk.pref.gameMode", false) }
    /// 内置扩展默认处理："keep" 保留 / "remove" 移除
    static var extensionDefault: String { string("sk.pref.extensionDefault", "keep") }

    // 插件注入（0.6.9）
    /// 导入插件自动匹配：导入 IPA / 源内签装时，按 Bundle ID 匹配
    /// 已签记录的注入配置（插件列表 + 需要 JIT 标记）自动带上。
    static var pluginAutoMatch: Bool { bool("sk.pref.pluginAutoMatch", true) }
    /// 新插件默认置顶：新添加的插件插到加载顺序最前（关则加到最后）。
    static var newPluginOnTop: Bool { bool("sk.pref.newPluginOnTop", false) }

    // 打包与输出命名
    static var exportFormat: String { string("sk.pref.exportFormat", "ipa") }
    /// 压缩级别："fast" / "standard" / "max"
    static var compressionLevel: String { string("sk.pref.compression", "standard") }
    static var stripProvisionOnExport: Bool { bool("sk.pref.stripProvision", false) }
    static var nameTemplate: String {
        string("sk.pref.nameTemplate", "[displayName]-[version]")
    }
    static var nameSuffix: String {
        UserDefaults.standard.string(forKey: "sk.pref.nameSuffix") ?? ""
    }
    static var timestampFormat: String {
        string("sk.pref.timestampFormat", "yyyyMMddHHmmss")
    }

    static var zipLevel: Int32 {
        switch compressionLevel {
        case "fast": return 1
        case "max": return 9
        default: return 6
        }
    }

    /// 按偏好生成默认改包配置（导入页可单次覆盖，软件源签装直接用）。
    static func defaultCustomize(extensions: [IPAExtensionInfo]) -> CustomizeOptions {
        var options = CustomizeOptions()
        options.antiAssociation = antiAssociation ? true : nil
        options.fileSharing = fileSharingDefault ? true : nil
        options.removeDeviceLimit = removeDeviceLimit ? true : nil
        options.removeWatch = removeWatch ? true : nil
        options.removeURLSchemes = removeURLSchemes ? true : nil
        options.fixWhiteIcon = fixWhiteIcon ? true : nil
        options.fixDarkIcon = fixDarkIcon ? true : nil
        options.gameMode = gameModeDefault ? true : nil
        if extensionDefault == "remove" {
            options.keepExtensionIDs = []
        }
        return options
    }

    /// 插件自动匹配：给默认定制带上同 Bundle ID 已签记录的
    /// 注入配置。偏好关、或没有匹配记录时原样返回。
    @MainActor
    static func applyingPluginAutoMatch(
        _ options: CustomizeOptions, bundleID: String) -> CustomizeOptions {
        guard pluginAutoMatch,
              (options.injectPlugins?.isEmpty ?? true),
              let record = SignedAppsStore.shared.records.first(where: {
                  ($0.originalBundleID ?? $0.bundleID) == bundleID
                      || $0.bundleID == bundleID
              }),
              let matched = record.customize,
              !(matched.injectPlugins?.isEmpty ?? true)
                || matched.needsJIT == true else {
            return options
        }
        var out = options
        out.injectPlugins = matched.injectPlugins
        if out.needsJIT == nil { out.needsJIT = matched.needsJIT }
        SharedLog.add("插件",
            "自动匹配到「\(record.name)」的注入配置（\(matched.injectPlugins?.count ?? 0) 个插件\(matched.needsJIT == true ? "，需要 JIT" : "")），已带入本次签装")
        return out
    }

    /// 导出文件名渲染：模板令牌 + 自定义后缀 + 导出格式扩展名。
    static func exportFileName(displayName: String, name: String,
                               version: String, build: String,
                               bundleID: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = timestampFormat
        formatter.locale = Locale(identifier: "en_US_POSIX")
        var rendered = nameTemplate
            .replacingOccurrences(of: "[displayName]", with: displayName)
            .replacingOccurrences(of: "[name]", with: name)
            .replacingOccurrences(of: "[version]", with: version)
            .replacingOccurrences(of: "[build]", with: build)
            .replacingOccurrences(of: "[bundleId]", with: bundleID)
            .replacingOccurrences(of: "[timestamp]",
                                  with: formatter.string(from: Date()))
        rendered += nameSuffix
        // 文件名安全化：路径分隔符与控制字符换成连字符
        let illegal = CharacterSet(charactersIn: "/\\:?%*|\"<>")
            .union(.controlCharacters)
        rendered = rendered.components(separatedBy: illegal)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
        if rendered.isEmpty { rendered = displayName }
        return rendered + "." + exportFormat
    }
}

/// 临时文件清理（导入临时拷贝/下载暂存），不动账号/配对/存档/已备包。
///
/// #12：只清孤儿/过期文件，绝不删活跃 staging。此前无条件删
/// DownloadStaging 全部文件，下载校验、RemoteDAV 下载、LocalDAV
/// PUT 的 .part 可能被中途删掉、传输成功后落盘失败。现在：
/// - 活跃文件由使用方 registerActive 登记，清理一律跳过；
/// - 未登记文件也要超过过期阈值（1 小时未修改）才删，给没来得及
///   登记/其它模块的在途文件留安全窗；刚产生的孤儿下轮再清。
/// 删除在后台队列执行，不冻主线程。
enum TempCleaner {
    private static let lock = NSLock()
    private static var activePaths: Set<String> = []
    /// 未登记文件视为孤儿的最小年龄。
    private static let orphanAge: TimeInterval = 3600

    static func registerActive(_ url: URL) {
        lock.lock()
        activePaths.insert(url.standardizedFileURL.path)
        lock.unlock()
    }

    static func unregisterActive(_ url: URL) {
        lock.lock()
        activePaths.remove(url.standardizedFileURL.path)
        lock.unlock()
    }

    static func isActive(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return activePaths.contains(url.standardizedFileURL.path)
    }

    static func cleanImportTemps(except keep: URL? = nil) {
        let keepPath = keep?.standardizedFileURL.path
        let staging = SKDirs.staging
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let cutoff = Date().addingTimeInterval(-orphanAge)
            var removed = 0
            var skippedActive = 0
            func sweep(_ dir: URL, prefixes: [String]?) {
                let items = (try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.contentModificationDateKey]))
                    ?? []
                for item in items {
                    if let prefixes,
                       !prefixes.contains(where: {
                           item.lastPathComponent.hasPrefix($0)
                       }) { continue }
                    let path = item.standardizedFileURL.path
                    if path == keepPath { continue }
                    if isActive(item) { skippedActive += 1; continue }
                    let modified = (try? item.resourceValues(
                        forKeys: [.contentModificationDateKey]))?
                        .contentModificationDate
                    // 没登记又没过期：可能是别的模块在途文件，不碰
                    guard let modified, modified < cutoff else { continue }
                    if (try? fm.removeItem(at: item)) != nil {
                        removed += 1
                    }
                }
            }
            sweep(fm.temporaryDirectory,
                  prefixes: ["sk-import-", "sk-dl-", "signkeeper-sign-"])
            sweep(staging, prefixes: nil)
            SharedLog.add("清理",
                "已清理过期临时文件 \(removed) 个"
                + (skippedActive > 0
                   ? "（跳过 \(skippedActive) 个正在使用的暂存文件）" : ""))
        }
    }
}

/// 导入会话代次门（#13）：工作台打开 / 外部打开 / 导入页选文件
/// 共用同一 ImportSession，此前无 generation，慢的旧 IPA 解析
/// 会覆盖新选择，定制状态（改名/Bundle ID/插件）跨 App 残留。
///
/// 用法：每次切换文件先 `let gen = ImportSessionGate.shared.begin(...)`
/// 原子重置会话字段并拿到代次；异步解析回来先
/// `guard ImportSessionGate.shared.isCurrent(gen)` 再写结果。
/// `resetToken` 每次切换递增，ImportView 应 onChange 它把本地
/// customize/keepExtensions/limitExtensions/iconItem 一并重置
/// （那几个是 ImportView 的 @State，本文件改不到，见巡查报告）。
@MainActor
final class ImportSessionGate: ObservableObject {
    static let shared = ImportSessionGate()
    @Published private(set) var generation = 0
    @Published private(set) var resetToken = 0
    private init() {}

    /// 切换到新文件：原子重置会话（旧结果/旧路径/旧错误全清），
    /// 返回本次代次。旧 pickedURL 的临时拷贝解除活跃登记，
    /// 之后可被 TempCleaner 按过期规则回收。
    @discardableResult
    func begin(fileName: String) -> Int {
        generation += 1
        resetToken += 1
        let session = ImportSession.shared
        if let old = session.pickedURL {
            TempCleaner.unregisterActive(old)
        }
        session.result = nil
        session.pickedURL = nil
        session.errorText = nil
        session.fileName = fileName
        session.parsing = true
        return generation
    }

    func isCurrent(_ gen: Int) -> Bool { gen == generation }

    /// 本次解析失败（仅当前代次才写错误，旧解析失败不覆盖新会话）。
    func fail(_ gen: Int, message: String) {
        guard isCurrent(gen) else { return }
        ImportSession.shared.parsing = false
        ImportSession.shared.errorText = message
    }
}

/// 外部打开文件（其它 App 分享/打开 IPA 到续签管家）：
/// 先拷贝进文件工作台；IPA 进导入页，精简直装开着且有账号时
/// 直接用默认配置签装，关着只导入等手动确认。
@MainActor
enum ExternalOpenHandler {
    static func handle(_ url: URL) {
        guard url.isFileURL else { return }
        // 先给反馈再后台拷贝（大 IPA 不冻主线程）；用导入返回的
        // 实际落盘路径定位文件，同名旧文件不会被误认成本次导入。
        // #13：begin 原子重置会话并拿代次，拷贝期间用户又打开
        // 另一个文件时，本次结果直接作废、不覆盖新会话。
        let gen = ImportSessionGate.shared.begin(
            fileName: url.lastPathComponent)
        AppRouter.shared.tab = 2
        Task {
            let (ok, failure, imported) = await WorkbenchStore.shared
                .importFiles([url])
            guard ImportSessionGate.shared.isCurrent(gen) else { return }
            guard ok > 0, let importedURL = imported.first else {
                ImportSessionGate.shared.fail(gen, message:
                    "外部打开的文件没导入成功：\(failure ?? "未知原因")。把文件先存到文件 App，再从文件工作台导入。")
                return
            }
            guard let file = WorkbenchStore.shared.files
                .first(where: { $0.url.path == importedURL.path }) else {
                // 此前这里静默 return：无文件无错误，用户一头雾水
                ImportSessionGate.shared.fail(gen, message:
                    "文件已导入，但没在工作台列表里找到它。去导入页顶部「文件工作台」下拉刷新后手动点开。")
                return
            }
            handleImported(file, generation: gen)
        }
    }

    private static func handleImported(_ file: WorkbenchFile,
                                       generation gen: Int) {
        guard ImportSessionGate.shared.isCurrent(gen) else { return }
        SharedLog.add("外部打开", "已导入工作台：\(file.name)")
        guard file.isIPA else {
            ImportSessionGate.shared.fail(gen, message:
                "已导入文件工作台：\(file.name)（不是 IPA，不进签装）。在导入页顶部「文件工作台」里管理它。")
            AppRouter.shared.tab = 2
            return
        }
        let quickAccount = SKPrefs.defaultAccountID
            .flatMap({ AccountStore.record(id: $0) }) ?? AccountStore.primary
        let quickCert = CertStore.shared.current
        if SignPrefs.externalQuickInstall,
           (SignModeStore.isCertificate ? quickCert != nil
                                        : quickAccount != nil),
           !SignInstallManager.shared.isBusy {
            // 精简直装：解析后用默认改包配置直接签装
            ImportSession.shared.parsing = true
            let source = file.url
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let info = try IPAParser.parse(url: source)
                    DispatchQueue.main.async {
                        // 解析期间会话已被新文件接管：旧结果作废，
                        // 更不能拿旧包去精简直装
                        guard ImportSessionGate.shared.isCurrent(gen)
                        else { return }
                        ImportSession.shared.parsing = false
                        AppRouter.shared.tab = 2
                        ImportSession.shared.result = info
                        ImportSession.shared.fileName = file.name
                        ImportSession.shared.pickedURL = source
                        Task {
                            let customize = SignPrefs.applyingPluginAutoMatch(
                                SignPrefs.defaultCustomize(
                                    extensions: info.extensions),
                                bundleID: info.bundleID)
                            if SignModeStore.isCertificate, let quickCert {
                                await SignInstallManager.shared
                                    .signAndInstallCert(
                                        ipaURL: source, info: info,
                                        cert: quickCert, customize: customize)
                            } else if let quickAccount {
                                await SignInstallManager.shared.signAndInstall(
                                    ipaURL: source, info: info,
                                    account: quickAccount,
                                    customize: customize)
                            }
                        }
                    }
                } catch {
                    DispatchQueue.main.async {
                        guard ImportSessionGate.shared.isCurrent(gen)
                        else { return }
                        ImportSessionGate.shared.fail(gen, message:
                            "外部打开的 IPA 解析不了：\(error.localizedDescription)。确认它是解密 IPA。")
                        AppRouter.shared.tab = 2
                    }
                }
            }
        } else {
            WorkbenchActions.openInImport(file) { _ in }
        }
    }
}
