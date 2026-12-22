// SPDX-License-Identifier: AGPL-3.0-only
import CommonCrypto
import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// 备份与还原（0.6.6 批次 2）：整包备份 + 单应用备份，统一加密格式。
/// 格式 .skbackup：明文头（创建时间、内容计数、单应用名称及
/// 是否含账号/密码/配对等概要，不含凭据本身；盐/密文 SHA256）+
/// AES-256-GCM 分块密文（1MB/块，流式处理大原包不进内存）。
/// 密钥：用户设备份密码经 PBKDF2-HMAC-SHA256（21 万轮）派生。
/// 完整性：密文整体 SHA256 先验 + 每块 GCM 标签 + 每个原包文件 SHA256。
/// 账号材料/配对/网盘密码只在加密区内；记住的 Apple ID 密码默认不进备份，
/// 用户勾选后才进，且同样只在加密区。密码忘了无法找回（无后门）。
/// 整包内容：偏好配置、软件源列表、已签记录、账号材料（可选）、
/// 配对文件（可选，随账号材料）、远程网盘服务器（随账号材料）、
/// 存档原包 IPA（可选）。工作台普通文件、下载记录不在整包内。
/// 单应用备份：一条已签记录 + 其存档原包。

extension SKDirs {
    static var backups: URL { dir("Backups") }
}

struct BackupSummary: Codable {
    var kind: String  // whole / single
    var accounts: Int = 0
    var signedApps: Int = 0
    var sources: Int = 0
    var archiveFiles: Int = 0
    var archiveBytes: Int64 = 0
    var includesAccounts: Bool = false
    var includesPassword: Bool = false
    var includesPairing: Bool = false
    var remoteServers: Int = 0
    var singleAppName: String?
}

struct BackupHeader: Codable {
    var format: String
    var version: Int
    var createdAt: Date
    var appVersion: String
    var salt: Data
    var iterations: Int
    var chunkSize: Int
    var plaintextSize: Int64
    var ciphertextSHA256: String
    var summary: BackupSummary
}

struct BackupFileEntry: Codable {
    var path: String  // 形如 IPAs/<bundleID>.ipa
    var size: Int64
    var sha256: String
}

struct BackupCredential: Codable {
    var email: String
    var password: String
}

struct BackupManifest: Codable {
    var kind: String
    var createdAt: Date
    var appVersion: String
    var preferencesPlist: Data?
    var sourceRecords: [SourceRecord]?
    var signedRecords: [SignedAppRecord]?
    var accounts: [AccountStore.Record]?
    var credential: BackupCredential?
    var pairingContent: String?
    var remoteServers: [RemoteDAVServer]?
    var remotePasswords: [String: String]?
    /// 快照导出（kind=snapshot）携带的快照元数据；旧备份无此键。
    var snapshot: SnapshotRecord?
    var files: [BackupFileEntry] = []
}

enum BackupError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

struct DecryptedBackup {
    var header: BackupHeader
    var manifest: BackupManifest
    var plaintextURL: URL
    var manifestLength: Int
}

enum BackupEngine {
    static let magic = Data("SKBK1\n".utf8)
    static let chunkSize = 1_048_576
    static let iterations = 210_000

    /// 明文临时文件严格保护（#44）：completeUnlessOpen，
    /// 锁屏后新打开读不到；创建/解密/提取的临时文件都走这里。
    static func makeProtectedTemp(prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("skbk-\(prefix)-\(UUID().uuidString)")
        FileManager.default.createFile(
            atPath: url.path, contents: nil,
            attributes: [.protectionKey:
                            FileProtectionType.completeUnlessOpen])
        return url
    }

    /// 启动清理残留明文临时（#44）：上次被杀可能留下 skbk-*，
    /// BackupStore 首次初始化时清（此时没有进行中的备份任务）。
    static func cleanupStaleTemps() {
        let fm = FileManager.default
        for item in (try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
        where item.lastPathComponent.hasPrefix("skbk-") {
            try? fm.removeItem(at: item)
        }
    }

    // MARK: 创建

    /// fileURLs 与 manifest.files 一一对应（顺序即明文区文件顺序）。
    static func create(manifest: BackupManifest, fileURLs: [URL],
                       summary: BackupSummary, password: String,
                       destination: URL) throws {
        let fm = FileManager.default
        let plainTemp = makeProtectedTemp(prefix: "plain")
        let cipherTemp = makeProtectedTemp(prefix: "cipher")
        defer {
            try? fm.removeItem(at: plainTemp)
            try? fm.removeItem(at: cipherTemp)
        }
        // 1) 明文区：清单长度 + 清单 JSON + 文件数据依次拼接
        let manifestData = try JSONEncoder().encode(manifest)
        let plainHandle = try FileHandle(forWritingTo: plainTemp)
        try plainHandle.write(contentsOf: uint32BE(UInt32(manifestData.count)))
        try plainHandle.write(contentsOf: manifestData)
        for url in fileURLs {
            let read = try FileHandle(forReadingFrom: url)
            while true {
                let chunk = read.readData(ofLength: chunkSize)
                if chunk.isEmpty { break }
                try plainHandle.write(contentsOf: chunk)
            }
            try? read.close()
        }
        try plainHandle.close()
        let plaintextSize = Int64(
            (try plainTemp.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0)

        // 2) 分块加密，同时算密文区 SHA256
        var salt = Data(count: 16)
        let saltStatus = salt.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!)
        }
        guard saltStatus == errSecSuccess else {
            throw BackupError.message("生成加密盐失败，重启 App 再试。")
        }
        let key = deriveKey(password: password, salt: salt,
                            iterations: iterations)
        let cipherHandle = try FileHandle(forWritingTo: cipherTemp)
        let plainRead = try FileHandle(forReadingFrom: plainTemp)
        var hasher = SHA256()
        while true {
            let chunk = plainRead.readData(ofLength: chunkSize)
            if chunk.isEmpty { break }
            let sealed = try AES.GCM.seal(chunk, using: key)
            guard let combined = sealed.combined else {
                throw BackupError.message("加密失败，重启 App 再试。")
            }
            let record = uint32BE(UInt32(combined.count)) + combined
            hasher.update(data: record)
            try cipherHandle.write(contentsOf: record)
        }
        try? plainRead.close()
        try cipherHandle.close()
        let ciphertextSHA = hasher.finalize()
            .map { String(format: "%02x", $0) }.joined()

        // 3) 头 + 密文拼成最终文件
        let header = BackupHeader(
            format: "signkeeper-backup", version: 1,
            createdAt: manifest.createdAt, appVersion: manifest.appVersion,
            salt: salt, iterations: iterations, chunkSize: chunkSize,
            plaintextSize: plaintextSize,
            ciphertextSHA256: ciphertextSHA, summary: summary)
        let headerData = try JSONEncoder().encode(header)
        let finalTemp = makeProtectedTemp(prefix: "final")
        defer { try? fm.removeItem(at: finalTemp) }
        let finalHandle = try FileHandle(forWritingTo: finalTemp)
        try finalHandle.write(contentsOf: magic)
        try finalHandle.write(contentsOf: uint32BE(UInt32(headerData.count)))
        try finalHandle.write(contentsOf: headerData)
        let cipherRead = try FileHandle(forReadingFrom: cipherTemp)
        while true {
            let chunk = cipherRead.readData(ofLength: chunkSize)
            if chunk.isEmpty { break }
            try finalHandle.write(contentsOf: chunk)
        }
        try? cipherRead.close()
        try finalHandle.close()
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: finalTemp, to: destination)
    }

    // MARK: 读取 / 解密

    static func readHeader(url: URL) throws -> (BackupHeader, Int) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let prefix = handle.readData(ofLength: magic.count + 4)
        guard prefix.count == magic.count + 4,
              prefix.prefix(magic.count) == magic else {
            throw BackupError.message(
                "这不是续签管家的备份文件（.skbackup）。确认选对了文件。")
        }
        let headerLength = Int(readUInt32BE(
            prefix.subdata(in: magic.count..<(magic.count + 4))))
        guard headerLength > 0, headerLength <= 1_048_576 else {
            throw BackupError.message("备份文件头损坏，换一份备份试试。")
        }
        let headerData = handle.readData(ofLength: headerLength)
        guard headerData.count == headerLength,
              let header = try? JSONDecoder().decode(
                  BackupHeader.self, from: headerData),
              header.format == "signkeeper-backup" else {
            throw BackupError.message("备份文件头损坏或版本不支持，换一份备份试试。")
        }
        guard header.version == 1 else {
            throw BackupError.message(
                "这份备份是更新版本格式（v\(header.version)），先把续签管家升级到最新版再恢复。")
        }
        // 头字段来自文件本身，伪造/损坏值不能让解密崩溃或挂死：
        // iterations 负数转 UInt32 会崩、超大轮数会卡死 PBKDF，
        // chunkSize 超大做加法溢出，盐/明文长度异常同理拒绝。
        guard (1...2_000_000).contains(header.iterations),
              (1_024...16_777_216).contains(header.chunkSize),
              (8...64).contains(header.salt.count),
              header.plaintextSize >= 0 else {
            throw BackupError.message("备份文件头损坏，换一份备份试试。")
        }
        return (header, magic.count + 4 + headerLength)
    }

    static func decrypt(url: URL, password: String) throws -> DecryptedBackup {
        let (header, cipherOffset) = try readHeader(url: url)
        // 1) 密文整体哈希先验（文件被改动/截断先报出来）
        let actualSHA = try sha256(ofFile: url, offset: cipherOffset)
        guard actualSHA.lowercased() == header.ciphertextSHA256.lowercased()
        else {
            throw BackupError.message(
                "备份文件完整性校验没通过：文件可能损坏或被改动过。换一份完整的备份（重新拷贝/下载）再恢复。")
        }
        // 2) 分块解密
        let key = deriveKey(password: password, salt: header.salt,
                            iterations: header.iterations)
        let fm = FileManager.default
        let plainTemp = makeProtectedTemp(prefix: "dec")
        let write = try FileHandle(forWritingTo: plainTemp)
        let read = try FileHandle(forReadingFrom: url)
        defer { try? read.close() }
        try read.seek(toOffset: UInt64(cipherOffset))
        var firstChunk = true
        var plainBytes: Int64 = 0
        do {
            while true {
                let lengthData = read.readData(ofLength: 4)
                if lengthData.isEmpty { break }
                guard lengthData.count == 4 else {
                    throw BackupError.message("备份文件被截断，换一份完整的备份。")
                }
                let length = Int(readUInt32BE(lengthData))
                guard length > 28, length <= header.chunkSize + 1024 else {
                    throw BackupError.message("备份文件结构损坏，换一份备份试试。")
                }
                var combined = Data()
                while combined.count < length {
                    let part = read.readData(
                        ofLength: min(chunkSize, length - combined.count))
                    if part.isEmpty {
                        throw BackupError.message(
                            "备份文件被截断，换一份完整的备份。")
                    }
                    combined.append(part)
                }
                let sealed = try AES.GCM.SealedBox(combined: combined)
                let plain = try AES.GCM.open(sealed, using: key)
                try write.write(contentsOf: plain)
                plainBytes += Int64(plain.count)
                firstChunk = false
            }
        } catch let error as BackupError {
            try? write.close()
            try? fm.removeItem(at: plainTemp)
            throw error
        } catch {
            try? write.close()
            try? fm.removeItem(at: plainTemp)
            if firstChunk {
                throw BackupError.message(
                    "备份密码不对。确认输入的是创建这份备份时设的密码（不是 Apple ID 密码），再试一次。")
            }
            throw BackupError.message(
                "备份解密中途失败，文件可能损坏。换一份备份试试。")
        }
        try write.close()
        guard plainBytes == header.plaintextSize else {
            try? fm.removeItem(at: plainTemp)
            throw BackupError.message("备份内容长度对不上，文件可能损坏。")
        }
        // 3) 解析清单
        let plainRead = try FileHandle(forReadingFrom: plainTemp)
        defer { try? plainRead.close() }
        let lengthData = plainRead.readData(ofLength: 4)
        guard lengthData.count == 4 else {
            try? fm.removeItem(at: plainTemp)
            throw BackupError.message("备份清单损坏，换一份备份试试。")
        }
        let manifestLength = Int(readUInt32BE(lengthData))
        guard manifestLength > 0, manifestLength <= 16_777_216 else {
            try? fm.removeItem(at: plainTemp)
            throw BackupError.message("备份清单损坏，换一份备份试试。")
        }
        let manifestData = plainRead.readData(ofLength: manifestLength)
        guard let manifest = try? JSONDecoder().decode(
            BackupManifest.self, from: manifestData) else {
            try? fm.removeItem(at: plainTemp)
            throw BackupError.message("备份清单解析不了，换一份备份试试。")
        }
        guard ["whole", "single", "snapshot"].contains(manifest.kind),
              manifest.kind != "snapshot" || manifest.snapshot != nil,
              manifest.kind != "single"
                  || !(manifest.signedRecords ?? []).isEmpty else {
            try? fm.removeItem(at: plainTemp)
            throw BackupError.message(
                "备份类型不合法或清单不完整，已拒绝恢复。换一份备份试试。")
        }
        for entry in manifest.files {
            guard entry.size >= 0 else {
                try? fm.removeItem(at: plainTemp)
                throw BackupError.message(
                    "备份里有异常的文件大小，已拒绝恢复。")
            }
            guard isSafeEntryPath(entry.path) else {
                try? fm.removeItem(at: plainTemp)
                throw BackupError.message(
                    "备份里有不合法的文件路径，已拒绝恢复。")
            }
        }
        return DecryptedBackup(header: header, manifest: manifest,
                               plaintextURL: plainTemp,
                               manifestLength: manifestLength)
    }

    /// 只允许 IPAs/<安全文件名>.ipa 与 Plugins/<安全文件名>.dylib，
    /// 防路径穿越写到沙盒别处。（0.7.0 修：此前只认 IPAs，
    /// 含插件的备份创建成功但恢复必被拒。）
    static func isSafeEntryPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return false }
        let name = parts[1]
        guard !name.hasPrefix("."), !name.contains("\\"),
              name.count > 4 else { return false }
        switch parts[0] {
        case "IPAs": return name.hasSuffix(".ipa")
        case "Plugins": return name.hasSuffix(".dylib")
        default: return false
        }
    }

    /// 把清单里的文件逐个提取到临时目录并验 SHA256，
    /// 全部验过才返回（调用方再搬进存档目录，避免恢复一半）。
    static func extractFiles(_ backup: DecryptedBackup)
        throws -> [(entry: BackupFileEntry, tempURL: URL)] {
        let fm = FileManager.default
        var offset = Int64(4 + backup.manifestLength)
        var results: [(BackupFileEntry, URL)] = []
        let read = try FileHandle(forReadingFrom: backup.plaintextURL)
        defer { try? read.close() }
        do {
            for entry in backup.manifest.files {
                try read.seek(toOffset: UInt64(offset))
                let temp = makeProtectedTemp(prefix: "file")
                let write = try FileHandle(forWritingTo: temp)
                var hasher = SHA256()
                var remaining = entry.size
                while remaining > 0 {
                    let part = read.readData(
                        ofLength: Int(min(Int64(chunkSize), remaining)))
                    if part.isEmpty {
                        try? write.close()
                        throw BackupError.message(
                            "备份里的 \(entry.path) 数据不完整，已停止恢复。")
                    }
                    hasher.update(data: part)
                    try write.write(contentsOf: part)
                    remaining -= Int64(part.count)
                }
                try write.close()
                let sha = hasher.finalize()
                    .map { String(format: "%02x", $0) }.joined()
                guard sha.lowercased() == entry.sha256.lowercased() else {
                    try? fm.removeItem(at: temp)
                    throw BackupError.message(
                        "备份里的 \(entry.path) 校验（SHA256）没通过，已停止恢复，现有数据没动。")
                }
                results.append((entry, temp))
                offset += entry.size
            }
        } catch {
            for (_, temp) in results { try? fm.removeItem(at: temp) }
            throw error
        }
        return results
    }

    // MARK: 工具

    static func sha256(ofFile url: URL, offset: Int = 0) throws -> String {
        let read = try FileHandle(forReadingFrom: url)
        defer { try? read.close() }
        if offset > 0 { try read.seek(toOffset: UInt64(offset)) }
        var hasher = SHA256()
        while true {
            let chunk = read.readData(ofLength: chunkSize)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fileEntry(path: String, url: URL) throws -> BackupFileEntry {
        let size = Int64(
            (try url.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0)
        return BackupFileEntry(path: path, size: size,
                               sha256: try sha256(ofFile: url))
    }

    private static func uint32BE(_ value: UInt32) -> Data {
        var big = value.bigEndian
        return Data(bytes: &big, count: 4)
    }

    private static func readUInt32BE(_ data: Data) -> UInt32 {
        // 逐字节拼：load(as:) 对未对齐地址是未定义行为，
        // subdata 切出的片段不保证 4 字节对齐。
        guard data.count >= 4 else { return 0 }
        let b = [UInt8](data.prefix(4))
        return (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16)
            | (UInt32(b[2]) << 8) | UInt32(b[3])
    }

    static func deriveKey(password: String, salt: Data,
                          iterations: Int) -> SymmetricKey {
        var derived = [UInt8](repeating: 0, count: 32)
        let passwordBytes = Array(password.utf8)
        passwordBytes.withUnsafeBufferPointer { passwordBuffer in
            salt.withUnsafeBytes { saltBuffer in
                _ = CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passwordBuffer.baseAddress?.withMemoryRebound(
                        to: CChar.self, capacity: passwordBytes.count) { $0 },
                    passwordBytes.count,
                    saltBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    UInt32(iterations),
                    &derived, derived.count)
            }
        }
        return SymmetricKey(data: Data(derived))
    }
}

// MARK: - 备份仓库（创建 / 恢复应用）

struct BackupFileInfo: Identifiable {
    var url: URL
    var size: Int64
    var modified: Date
    var header: BackupHeader?
    var id: String { url.path }
    var name: String { url.lastPathComponent }
}

@MainActor
final class BackupStore: ObservableObject {
    static let shared = BackupStore()
    @Published private(set) var backups: [BackupFileInfo] = []
    @Published private(set) var busyText: String?
    /// store 级操作锁（#16）：整包/单项/快照创建与恢复互斥，
    /// 不同入口并发时后到者明确报错，不互相清 busy。
    private var operationToken: UUID?

    private init() {
        BackupEngine.cleanupStaleTemps()
        refresh()
    }

    var isBusy: Bool { operationToken != nil }

    private func beginOperation(_ text: String) -> UUID? {
        guard operationToken == nil else { return nil }
        let token = UUID()
        operationToken = token
        busyText = text
        return token
    }

    private func endOperation(_ token: UUID) {
        guard operationToken == token else { return }
        operationToken = nil
        busyText = nil
    }

    var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"]
            as? String ?? ""
    }

    func refresh() {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(
            at: SKDirs.backups,
            includingPropertiesForKeys: [.fileSizeKey,
                                         .contentModificationDateKey])) ?? []
        backups = items
            .filter { $0.pathExtension.lowercased() == "skbackup" }
            .map { url in
                let values = try? url.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey])
                return BackupFileInfo(
                    url: url,
                    size: Int64(values?.fileSize ?? 0),
                    modified: values?.contentModificationDate ?? .distantPast,
                    header: try? BackupEngine.readHeader(url: url).0)
            }
            .sorted { $0.modified > $1.modified }
    }

    /// 返回错误文案，nil = 已删。忙时禁删、删失败不报已删（#55）。
    @discardableResult
    func delete(_ info: BackupFileInfo) -> String? {
        guard !isBusy else {
            return "正在备份/恢复，等完成再删这份备份。"
        }
        do {
            try FileManager.default.removeItem(at: info.url)
        } catch {
            refresh()
            return "删除失败：\(error.localizedDescription)。这份备份还在，检查存储后重试。"
        }
        refresh()
        SharedLog.add("备份", "已删除本机备份 \(info.name)")
        return nil
    }

    // 偏好白名单（#38）：精确键名+类型/取值校验。默认排除
    // 应用锁、Anisette 节点、最近链接、自动化/破坏性开关、
    // 默认账号（含邮箱）、记住密码开关、槽位/快照登记与插件库
    // （登记类数据不随偏好静默覆盖）。恢复他人备份不会静默
    // 改这些。收集与恢复共用同一份口径。
    static let preferenceBoolKeys: Set<String> = [
        "sk.remindEnabled",
        "sk.pref.skipPrecheck", "sk.pref.folderMode",
        "sk.pref.antiAssoc", "sk.pref.fileSharing",
        "sk.pref.removeDeviceLimit", "sk.pref.removeWatch",
        "sk.pref.removeURLSchemes", "sk.pref.fixWhiteIcon",
        "sk.pref.fixDarkIcon", "sk.pref.gameMode",
        "sk.pref.pluginAutoMatch", "sk.pref.newPluginOnTop",
        "sk.pref.stripProvision",
    ]
    static let preferenceStringValues: [String: Set<String>] = [
        "sk.accent": ["ink", "blue", "iris", "coral"],
        "sk.appearance": ["system", "light", "dark"],
        "sk.signMode": ["appleID", "certificate"],
        "sk.pref.extensionDefault": ["keep", "remove"],
        "sk.pref.exportFormat": ["ipa", "tipa"],
        "sk.pref.compression": ["fast", "standard", "max"],
    ]
    /// 自由文本偏好：限长且不含路径分隔符（#39 exportFormat
    /// 已在枚举白名单，这里管模板/后缀/时间格式）。
    static let preferenceFreeStringKeys: Set<String> = [
        "sk.pref.nameTemplate", "sk.pref.nameSuffix",
        "sk.pref.timestampFormat",
    ]
    static let preferenceIntRanges: [String: ClosedRange<Int>] = [
        "sk.startTab": 0...4,
        "sk.remindDays": 1...3,
    ]

    /// 校验一个偏好键值是否允许进/出备份；不允许返回 nil。
    static func validatedPreference(key: String, value: Any) -> Any? {
        if preferenceBoolKeys.contains(key) {
            return value as? Bool
        }
        if let allowed = preferenceStringValues[key] {
            guard let string = value as? String,
                  allowed.contains(string) else { return nil }
            return string
        }
        if preferenceFreeStringKeys.contains(key) {
            guard let string = value as? String, string.count <= 200,
                  !string.contains("/"), !string.contains("\\"),
                  !string.contains("..") else { return nil }
            return string
        }
        if let range = preferenceIntRanges[key] {
            // plist 数字可能是 Int/Double/NSNumber，整数才收
            guard let number = value as? NSNumber,
                  number.doubleValue == Double(number.intValue),
                  range.contains(number.intValue) else { return nil }
            return number.intValue
        }
        return nil
    }

    static func isPreferenceKey(_ key: String) -> Bool {
        preferenceBoolKeys.contains(key)
            || preferenceStringValues[key] != nil
            || preferenceFreeStringKeys.contains(key)
            || preferenceIntRanges[key] != nil
    }

    private func collectPreferences() -> Data? {
        let all = UserDefaults.standard.dictionaryRepresentation()
        var filtered: [String: Any] = [:]
        for (key, value) in all {
            if let valid = Self.validatedPreference(key: key, value: value) {
                filtered[key] = valid
            }
        }
        return try? PropertyListSerialization.data(
            fromPropertyList: filtered, format: .binary, options: 0)
    }

    var archiveIPAURLs: [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: SKDirs.archiveIPAs, includingPropertiesForKeys: [.fileSizeKey]))
            ?? []
        return items.filter { $0.pathExtension.lowercased() == "ipa" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    var archiveTotalBytes: Int64 {
        archiveIPAURLs.reduce(0) { sum, url in
            sum + Int64((try? url.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    /// 记录引用到的插件文件（注入配置随记录走，文件要一起备份，
    /// 否则恢复后续签会报插件缺失）。
    static func pluginURLs(for records: [SignedAppRecord]) -> [URL] {
        var seen = Set<String>()
        var urls: [URL] = []
        for record in records {
            for plugin in record.customize?.injectPlugins ?? []
            where !seen.contains(plugin.storedFileName) {
                seen.insert(plugin.storedFileName)
                let url = PluginStore.fileURL(for: plugin)
                if FileManager.default.fileExists(atPath: url.path) {
                    urls.append(url)
                }
            }
        }
        return urls
    }

    static func archiveURL(for record: SignedAppRecord) -> URL? {
        let candidates = [record.originalBundleID, record.bundleID]
            .compactMap { $0 }
        for bundleID in candidates {
            let url = SignedAppsStore.storedIPAURL(bundleID: bundleID)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    private func backupFileName(prefix: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // 唯一后缀（#16）：同秒同前缀不互相覆盖
        let unique = String(UUID().uuidString.prefix(8)).lowercased()
        return "\(prefix)-\(formatter.string(from: Date()))-\(unique).skbackup"
    }

    /// 整包备份。返回 (文件, 错误文案)。
    func createWhole(includeAccounts: Bool, includePassword: Bool,
                     includeArchives: Bool,
                     password: String) async -> (URL?, String?) {
        guard let token = beginOperation(
            "正在加密整包备份…原包多时要等一会儿，别杀 App。") else {
            return (nil, "正在备份/恢复，等当前任务完成再创建整包备份。")
        }
        defer { endOperation(token) }
        let accounts = includeAccounts ? AccountStore.loadAll() : nil
        let credential: BackupCredential? = {
            guard includeAccounts, includePassword,
                  let saved = CredentialStore.load() else { return nil }
            return BackupCredential(email: saved.email,
                                    password: saved.password)
        }()
        let pairing = includeAccounts ? PairingStore.load() : nil
        var remoteServers: [RemoteDAVServer]?
        var remotePasswords: [String: String]?
        if includeAccounts {
            let all = RemoteDAVStore.shared.exportAll()
            remoteServers = all.0
            remotePasswords = all.1
        }
        var manifest = BackupManifest(
            kind: "whole", createdAt: Date(), appVersion: appVersion,
            preferencesPlist: collectPreferences(),
            sourceRecords: SourcesStore.shared.records,
            signedRecords: SignedAppsStore.shared.records,
            accounts: accounts, credential: credential,
            pairingContent: pairing,
            remoteServers: remoteServers,
            remotePasswords: remotePasswords)
        let archiveURLs = includeArchives ? archiveIPAURLs : []
        // 插件文件体积小且注入配置随记录恢复，整包总是带上
        let pluginURLs = Self.pluginURLs(
            for: manifest.signedRecords ?? [])
        let dest = SKDirs.backups.appendingPathComponent(
            backupFileName(prefix: "续签管家整包备份"))
        var summary = BackupSummary(
            kind: "whole",
            accounts: accounts?.count ?? 0,
            signedApps: manifest.signedRecords?.count ?? 0,
            sources: manifest.sourceRecords?.count ?? 0,
            includesAccounts: includeAccounts,
            includesPassword: credential != nil,
            includesPairing: pairing != nil,
            remoteServers: remoteServers?.count ?? 0)
        do {
            try await Task.detached(priority: .userInitiated) {
                var entries: [BackupFileEntry] = []
                for url in archiveURLs {
                    entries.append(try BackupEngine.fileEntry(
                        path: "IPAs/\(url.lastPathComponent)", url: url))
                }
                for url in pluginURLs {
                    entries.append(try BackupEngine.fileEntry(
                        path: "Plugins/\(url.lastPathComponent)", url: url))
                }
                manifest.files = entries
                summary.archiveFiles = entries.count
                summary.archiveBytes = entries.reduce(0) { $0 + $1.size }
                try BackupEngine.create(
                    manifest: manifest,
                    fileURLs: archiveURLs + pluginURLs,
                    summary: summary, password: password,
                    destination: dest)
            }.value
            refresh()
            SharedLog.add("备份",
                          "整包备份已创建（账号 \(summary.accounts) 个、已签 \(summary.signedApps) 个、原包 \(summary.archiveFiles) 个）")
            return (dest, nil)
        } catch {
            return (nil, "备份失败：\(error.localizedDescription)。检查剩余存储后重试。")
        }
    }

    /// 单应用备份（已签记录 + 存档原包）。
    func createSingle(record: SignedAppRecord,
                      password: String) async -> (URL?, String?) {
        guard let token = beginOperation("正在加密单应用备份…") else {
            return (nil, "正在备份/恢复，等当前任务完成再创建单应用备份。")
        }
        defer { endOperation(token) }
        let archive = Self.archiveURL(for: record)
        var manifest = BackupManifest(
            kind: "single", createdAt: Date(), appVersion: appVersion,
            signedRecords: [record])
        let safeName = record.name
            .replacingOccurrences(of: "/", with: "-")
        let dest = SKDirs.backups.appendingPathComponent(
            backupFileName(prefix: "\(safeName)-\(record.version)"))
        var summary = BackupSummary(kind: "single", signedApps: 1,
                                    singleAppName: record.name)
        let pluginURLs = Self.pluginURLs(for: [record])
        do {
            try await Task.detached(priority: .userInitiated) {
                var fileURLs: [URL] = []
                var entries: [BackupFileEntry] = []
                if let archive {
                    entries.append(try BackupEngine.fileEntry(
                        path: "IPAs/\(archive.lastPathComponent)",
                        url: archive))
                    fileURLs = [archive]
                }
                for url in pluginURLs {
                    entries.append(try BackupEngine.fileEntry(
                        path: "Plugins/\(url.lastPathComponent)", url: url))
                    fileURLs.append(url)
                }
                manifest.files = entries
                summary.archiveFiles = entries.count
                summary.archiveBytes = entries.reduce(0) { $0 + $1.size }
                try BackupEngine.create(
                    manifest: manifest, fileURLs: fileURLs,
                    summary: summary, password: password,
                    destination: dest)
            }.value
            refresh()
            SharedLog.add("备份", "单应用备份已创建：\(record.name)")
            return (dest, nil)
        } catch {
            return (nil, "备份失败：\(error.localizedDescription)。检查剩余存储后重试。")
        }
    }

    /// 快照导出：复用单应用加密格式（kind=snapshot），含快照
    /// 记录+定制+原包，不含目标 App 容器数据（无权限读，如实注明）。
    func createSnapshotExport(snapshot: SnapshotRecord,
                              password: String) async -> (URL?, String?) {
        guard let token = beginOperation("正在加密导出快照…") else {
            return (nil, "正在备份/恢复，等当前任务完成再导出快照。")
        }
        defer { endOperation(token) }
        let archive = SnapshotStore.shared.ipaURL(for: snapshot)
        var manifest = BackupManifest(
            kind: "snapshot", createdAt: Date(), appVersion: appVersion,
            signedRecords: [snapshot.record], snapshot: snapshot)
        let safeName = snapshot.name.replacingOccurrences(of: "/", with: "-")
        let dest = SKDirs.backups.appendingPathComponent(
            backupFileName(prefix: "\(safeName)-快照-\(snapshot.version)"))
        var summary = BackupSummary(kind: "snapshot", signedApps: 1,
                                    singleAppName: snapshot.name)
        let pluginURLs = Self.pluginURLs(for: [snapshot.record])
        do {
            try await Task.detached(priority: .userInitiated) {
                var fileURLs: [URL] = []
                var entries: [BackupFileEntry] = []
                if let archive,
                   FileManager.default.fileExists(atPath: archive.path) {
                    entries.append(try BackupEngine.fileEntry(
                        path: "IPAs/\(archive.lastPathComponent)",
                        url: archive))
                    fileURLs = [archive]
                }
                for url in pluginURLs {
                    entries.append(try BackupEngine.fileEntry(
                        path: "Plugins/\(url.lastPathComponent)", url: url))
                    fileURLs.append(url)
                }
                manifest.files = entries
                summary.archiveFiles = entries.count
                summary.archiveBytes = entries.reduce(0) { $0 + $1.size }
                try BackupEngine.create(
                    manifest: manifest, fileURLs: fileURLs,
                    summary: summary, password: password,
                    destination: dest)
            }.value
            refresh()
            SharedLog.add("快照", "快照已加密导出：\(snapshot.name) \(snapshot.version)")
            return (dest, nil)
        } catch {
            return (nil, "快照导出失败：\(error.localizedDescription)。检查剩余存储后重试。")
        }
    }

    /// 应用恢复（解密与预览已完成、用户已确认）。
    /// 先提取并校验全部原包，再逐段恢复；每段收集结果，
    /// 有失败报「部分恢复」明细，不报假完整（#17）。
    /// 明文临时由 store 持有并保证清理（#18），sheet 关掉也不残留。
    func applyRestore(_ backup: DecryptedBackup) async -> (result: String?, error: String?) {
        guard let token = beginOperation("正在恢复…") else {
            return (nil, "正在备份/恢复，等当前任务完成再恢复这份备份。")
        }
        defer {
            endOperation(token)
            try? FileManager.default.removeItem(at: backup.plaintextURL)
        }
        let extracted: [(entry: BackupFileEntry, tempURL: URL)]
        do {
            extracted = try await Task.detached(priority: .userInitiated) {
                try BackupEngine.extractFiles(backup)
            }.value
        } catch {
            return (nil, error.localizedDescription)
        }
        var notes: [String] = []
        var failures: [String] = []
        // 快照导入：原包进快照目录单独存，不覆盖当前存档原包；
        // 同名插件会覆盖插件库（如实披露，#17）。
        if backup.manifest.kind == "snapshot",
           let snapshot = backup.manifest.snapshot {
            var imported = snapshot
            var pluginsMoved = 0
            for item in extracted where item.entry.path.hasPrefix("Plugins/") {
                let dest = SKDirs.plugins.appendingPathComponent(
                    (item.entry.path as NSString).lastPathComponent)
                do {
                    try Self.moveReplacing(temp: item.tempURL, dest: dest)
                    pluginsMoved += 1
                } catch {
                    failures.append(
                        "插件 \((item.entry.path as NSString).lastPathComponent) 写入失败：\(error.localizedDescription)")
                    try? FileManager.default.removeItem(at: item.tempURL)
                }
            }
            PluginStore.shared.adoptRestoredFiles()
            if pluginsMoved > 0 {
                notes.append("同名插件 \(pluginsMoved) 个已覆盖插件库。")
            }
            let ipaItems = extracted.filter {
                !$0.entry.path.hasPrefix("Plugins/")
            }
            if let first = ipaItems.first {
                do {
                    imported = try await SnapshotStore.shared.adoptImported(
                        snapshot, ipaTempURL: first.tempURL)
                } catch {
                    for extra in ipaItems {
                        try? FileManager.default.removeItem(at: extra.tempURL)
                    }
                    let detail = (notes + failures).joined(separator: "\n")
                    return (nil, "快照原包写入失败：\(error.localizedDescription)。\(detail.isEmpty ? "现有数据没动" : "已动的部分：\n\(detail)")。检查存储后重试。")
                }
                for extra in ipaItems.dropFirst() {
                    try? FileManager.default.removeItem(at: extra.tempURL)
                }
            } else {
                imported.ipaFileName = nil
                SnapshotStore.shared.adoptRecordOnly(imported)
            }
            SharedLog.add("快照", "快照已导入：\(imported.name) \(imported.version)")
            var result = "快照「\(imported.name) \(imported.version)」已导入快照列表\(ipaItems.isEmpty ? "（备份里没有原包，只能看记录、不能回滚）" : "")。去「分身 · 槽位 · 快照」页点回滚才会重签装覆盖桌面 App。"
            if !notes.isEmpty {
                result += "\n" + notes.joined(separator: "\n")
            }
            if !failures.isEmpty {
                result = "部分恢复：\n" + failures.joined(separator: "\n")
                    + "\n" + result
            }
            return (result, nil)
        }
        // 原包搬进存档目录、插件搬进插件库（同名覆盖，逐个收集）
        var filesMoved = 0
        var pluginsMoved = 0
        for (entry, temp) in extracted {
            let isPlugin = entry.path.hasPrefix("Plugins/")
            let dest = (isPlugin ? SKDirs.plugins : SKDirs.archiveIPAs)
                .appendingPathComponent(
                    (entry.path as NSString).lastPathComponent)
            do {
                try Self.moveReplacing(temp: temp, dest: dest)
                filesMoved += 1
                if isPlugin { pluginsMoved += 1 }
            } catch {
                failures.append(
                    "\(entry.path) 写入失败：\(error.localizedDescription)")
                try? FileManager.default.removeItem(at: temp)
            }
        }
        if pluginsMoved > 0 {
            notes.append("同名插件 \(pluginsMoved) 个已覆盖插件库。")
        }
        let manifest = backup.manifest
        if manifest.kind == "single" {
            if let record = manifest.signedRecords?.first {
                if CustomizeEngine.validBundleID(record.bundleID) {
                    SignedAppsStore.shared.upsert(
                        SnapshotStore.sanitizedRecord(record))
                    notes.append("已恢复「\(record.name)」的已签记录\(extracted.isEmpty ? "（备份里没有原包，续签前要重新导入原 IPA）" : "和原包")。")
                } else {
                    failures.append(
                        "已签记录的 Bundle ID 不合法，已跳过这条记录。")
                }
            }
        } else {
            if let plist = manifest.preferencesPlist {
                if let dict = (try? PropertyListSerialization.propertyList(
                    from: plist, format: nil)) as? [String: Any] {
                    // 精确白名单恢复（#38）：只写允许键，
                    // 应用锁/节点/最近链接/自动化开关保持现状。
                    let defaults = UserDefaults.standard
                    var applied = 0
                    var skipped = 0
                    for (key, value) in dict {
                        if let valid = Self.validatedPreference(
                            key: key, value: value) {
                            defaults.set(valid, forKey: key)
                            applied += 1
                        } else {
                            skipped += 1
                        }
                    }
                    notes.append("偏好配置已恢复 \(applied) 项（外观/启动页等下次打开 App 完全生效）\(skipped > 0 ? "；\(skipped) 项不在白名单内已跳过（应用锁/验证节点/最近链接/自动化开关保持现状）" : "")。")
                } else {
                    failures.append("偏好配置解码失败，未恢复偏好。")
                }
            }
            if let sources = manifest.sourceRecords {
                do {
                    let data = try JSONEncoder().encode(sources)
                    UserDefaults.standard.set(data, forKey: "sources.records.v1")
                    SourcesStore.shared.reloadRecords()
                    notes.append("软件源 \(sources.count) 个已恢复。")
                } catch {
                    failures.append(
                        "软件源恢复失败：\(error.localizedDescription)，现有软件源保持现状。")
                }
            }
            if let records = manifest.signedRecords {
                let valid = records.filter {
                    CustomizeEngine.validBundleID($0.bundleID)
                }.map(SnapshotStore.sanitizedRecord)
                SignedAppsStore.shared.replaceRecords(valid)
                notes.append("已签记录 \(valid.count) 条已恢复（续签管家自己那条以当前包到期为准）。")
                if valid.count < records.count {
                    failures.append(
                        "\(records.count - valid.count) 条已签记录 Bundle ID 不合法，已跳过。")
                }
            }
            if let accounts = manifest.accounts {
                var deleteFailures = 0
                for old in AccountStore.loadAll() {
                    do { try AccountStore.delete(id: old.id) }
                    catch { deleteFailures += 1 }
                }
                var saved = 0
                for account in accounts {
                    if (try? AccountStore.save(account)) != nil {
                        saved += 1
                    }
                }
                AccountManager.shared.refreshSaved()
                notes.append("Apple ID 账号材料 \(saved)/\(accounts.count) 个已恢复（登录态可能已过期，签装失败就去签名身份页重新登录刷新）。")
                if saved < accounts.count {
                    failures.append(
                        "\(accounts.count - saved) 个账号材料未能落盘（钥匙串写入失败）。")
                }
                if deleteFailures > 0 {
                    failures.append(
                        "\(deleteFailures) 个旧账号没删掉，可能与恢复的账号并存，去账号池确认。")
                }
            }
            if let credential = manifest.credential {
                CredentialStore.rememberEnabled = true
                if CredentialStore.save(email: credential.email,
                                        password: credential.password) {
                    notes.append("记住的登录账号密码已恢复到本机钥匙串。")
                } else {
                    failures.append(
                        "记住的登录密码未能落盘（钥匙串写入失败），下次登录手动填。")
                }
            }
            if let pairing = manifest.pairingContent {
                do {
                    try PairingStore.save(pairing, source: "备份恢复")
                    PairingManager.shared.refreshPhaseFromStore()
                    notes.append("配对文件已恢复（换过手机/重装系统可能失效，去设置验证通道，不通就重新配对）。")
                } catch {
                    failures.append(
                        "配对文件恢复失败：\(error.localizedDescription)。")
                }
            }
            if let servers = manifest.remoteServers {
                RemoteDAVStore.shared.replaceAll(
                    servers: servers,
                    passwords: manifest.remotePasswords ?? [:])
                // replaceAll 无返回值，恢复后回读校验密码（#17）
                var passwordFailures = 0
                for server in servers {
                    let expected = manifest.remotePasswords?[server.id] ?? ""
                    if !expected.isEmpty,
                       RemoteDAVStore.shared.password(for: server) != expected {
                        passwordFailures += 1
                    }
                }
                notes.append("远程网盘服务器 \(servers.count) 台已恢复。")
                if passwordFailures > 0 {
                    failures.append(
                        "\(passwordFailures) 台网盘的密码未能落盘（钥匙串写入失败），连接时重新填密码。")
                }
            }
            if filesMoved > 0 {
                notes.append("存档原包/插件文件 \(filesMoved) 个已恢复。")
            }
        }
        PluginStore.shared.adoptRestoredFiles()
        WorkbenchStore.shared.refresh()
        SlotStore.shared.reload()
        SnapshotStore.shared.reload()
        if failures.isEmpty {
            SharedLog.add("备份", "恢复完成（\(manifest.kind)）")
            return (notes.joined(separator: "\n"), nil)
        }
        SharedLog.add("备份",
            "部分恢复（\(manifest.kind)）：\(failures.count) 项失败")
        return ("部分恢复：以下没恢复成功，其余已恢复。\n"
                + failures.joined(separator: "\n")
                + (notes.isEmpty ? "" : "\n" + notes.joined(separator: "\n")),
                nil)
    }

    /// 临时文件替换目标：先把旧目标挪开，新文件落位失败时
    /// 还原旧文件（#17），不留半覆盖。
    private static func moveReplacing(temp: URL, dest: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dest.path) else {
            try fm.moveItem(at: temp, to: dest)
            return
        }
        let stash = dest.deletingLastPathComponent()
            .appendingPathComponent(".sk-restore-stash-\(UUID().uuidString)")
        try fm.moveItem(at: dest, to: stash)
        do {
            try fm.moveItem(at: temp, to: dest)
            try? fm.removeItem(at: stash)
        } catch {
            try? fm.moveItem(at: stash, to: dest)
            throw error
        }
    }
}

// MARK: - 页面

struct BackupView: View {
    @ObservedObject private var store = BackupStore.shared
    @ObservedObject private var signed = SignedAppsStore.shared
    @State private var includeAccounts = true
    @State private var includePassword = false
    @State private var includeArchives = true
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var message: String?
    @State private var shareItem: ShareItem?
    @State private var singleTarget: SignedAppRecord?
    @State private var showImporter = false
    @State private var restoreFile: URL?
    @State private var pendingDelete: BackupFileInfo?

    private var passwordValid: Bool {
        password.count >= 6 && password == confirmPassword
    }

    var body: some View {
        List {
            if let busy = store.busyText {
                Section {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(busy).font(.footnote)
                    }
                }
            }
            if let message {
                Section {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
            wholeSection
            singleSection
            restoreSection
            explainSection
        }
        .skListStyle()
        .navigationTitle("备份与还原")
        .onAppear { store.refresh() }
        .sheet(item: $shareItem) { item in ShareSheet(items: [item.url]) }
        .sheet(item: $singleTarget) { record in
            SingleBackupSheet(record: record) { url, error in
                singleTarget = nil
                if let url {
                    message = "单应用备份已创建：\(url.lastPathComponent)，建议分享保存到电脑/网盘。"
                    shareItem = ShareItem(url: url)
                } else if let error {
                    message = error
                }
            }
        }
        .sheet(isPresented: $showImporter) {
            WorkbenchDocumentPicker { urls in
                showImporter = false
                guard let url = urls.first else { return }
                importAndRestore(url)
            } onCancel: { showImporter = false }
            .ignoresSafeArea()
        }
        .sheet(item: Binding(
            get: { restoreFile.map { ShareItem(url: $0) } },
            set: { if $0 == nil { restoreFile = nil } })) { item in
            RestoreFlowView(fileURL: item.url) { result in
                restoreFile = nil
                if let result { message = result }
                store.refresh()
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .skAppLockDismissSheets)) { _ in
            shareItem = nil; singleTarget = nil; showImporter = false
            // restoreFile 不在这里关：恢复中由 RestoreFlowView
            // 的 interactiveDismissDisabled 与 store 清理保证（#18/#34）
            if store.busyText == nil { restoreFile = nil }
        }
        .confirmationDialog("删除这份本机备份？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let info = pendingDelete {
                    message = store.delete(info)
                        ?? "已删除本机备份 \(info.name)。"
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("只删手机里这份，分享出去的副本不受影响。")
        }
    }

    private var wholeSection: some View {
        Section("整包备份") {
            VStack(alignment: .leading, spacing: 3) {
                Text("偏好配置 · 软件源 \(SourcesStore.shared.records.count) 个 · 已签记录 \(signed.records.count) 条")
                    .font(SKText.secondary)
                Text("账号材料 \(AccountStore.loadAll().count) 个 ID\(PairingStore.load() != nil ? " · 含配对文件" : "") · 远程网盘 \(RemoteDAVStore.shared.servers.count) 台")
                    .font(SKText.secondary)
                    .foregroundStyle(SKPalette.inkSecondary)
            }
            Toggle(isOn: $includeAccounts) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("包含账号材料").font(SKText.rowTitle)
                    Text("Apple ID 材料、配对文件、网盘服务器与密码（只在加密区内）")
                        .font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkTertiary)
                }
            }
            .tint(SKPalette.healthy)
            Toggle(isOn: $includePassword) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("包含记住的登录密码").font(SKText.rowTitle)
                    Text(CredentialStore.load() == nil
                         ? "本机没记住密码，这项不起作用"
                         : "默认不进备份；勾选后只在加密区内，备份密码要设强一点")
                        .font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkTertiary)
                }
            }
            .tint(SKPalette.healthy)
            .disabled(!includeAccounts || CredentialStore.load() == nil)
            Toggle(isOn: $includeArchives) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("包含存档原包").font(SKText.rowTitle)
                    Text("\(store.archiveIPAURLs.count) 个 IPA · \(SourcesStore.sizeText(store.archiveTotalBytes))（不含则恢复后续签要重新导入原包）")
                        .font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkTertiary)
                }
            }
            .tint(SKPalette.healthy)
            SecureField("设备份密码（至少 6 位）", text: $password)
            SecureField("再输一次确认", text: $confirmPassword)
            if !password.isEmpty && password.count < 6 {
                Text("密码至少 6 位，建议用长一点的口令。")
                    .font(.footnote).foregroundStyle(SKPalette.warning)
            } else if !confirmPassword.isEmpty && password != confirmPassword {
                Text("两次密码不一致。").font(.footnote).foregroundStyle(SKPalette.critical)
            }
            Button("创建整包备份") {
                Task {
                    let (url, error) = await store.createWhole(
                        includeAccounts: includeAccounts,
                        includePassword: includePassword,
                        includeArchives: includeArchives,
                        password: password)
                    if let url {
                        message = "整包备份已创建：\(url.lastPathComponent)。建议分享保存到电脑/网盘，别只放手机里。"
                        shareItem = ShareItem(url: url)
                        password = ""
                        confirmPassword = ""
                    } else {
                        message = error
                    }
                }
            }
            .disabled(!passwordValid || store.busyText != nil)
        }
    }

    private var singleSection: some View {
        Section("单应用备份") {
            let records = signed.records.filter { !$0.isSelf }
            if records.isEmpty {
                Text("还没有已签应用。签装一个 App 后，可在这里单独备份它的记录和原包。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(records) { record in
                Button { singleTarget = record } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "app.badge")
                            .foregroundStyle(SKPalette.rowIcon)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(record.name) \(record.version)")
                                .font(SKText.rowTitle)
                                .lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(SKPalette.ink)
                            Text(BackupStore.archiveURL(for: record) != nil
                                 ? "含存档原包 · 到期 \(record.profileExpiration.formatted(date: .abbreviated, time: .omitted))"
                                 : "原包不在本机，只能备份记录 · 到期 \(record.profileExpiration.formatted(date: .abbreviated, time: .omitted))")
                                .font(SKText.footnote)
                                .foregroundStyle(SKPalette.inkSecondary)
                        }
                        Spacer()
                        Text("备份").font(SKText.badge)
                            .foregroundStyle(SKPalette.healthy)
                    }
                }
                .buttonStyle(.plain)
                .disabled(store.busyText != nil)
            }
        }
    }

    private var restoreSection: some View {
        Section("恢复") {
            Button { showImporter = true } label: {
                Label("从文件导入备份恢复", systemImage: "tray.and.arrow.down")
            }
            .disabled(store.busyText != nil)
            if store.backups.isEmpty {
                Text("本机还没有备份文件。创建备份后会出现在这里，也可从文件 App 导入以前的备份。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(store.backups) { info in
                VStack(alignment: .leading, spacing: 3) {
                    Text(info.name).font(SKText.rowTitle).lineLimit(1)
                        .truncationMode(.middle)
                    Text(backupDetail(info)).font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkSecondary)
                    HStack(spacing: 18) {
                        Button("恢复") { restoreFile = info.url }
                            .disabled(store.busyText != nil)
                        Button("分享导出") {
                            shareItem = ShareItem(url: info.url)
                        }
                        Button("删除", role: .destructive) {
                            pendingDelete = info
                        }
                        .disabled(store.busyText != nil)
                    }
                    .font(.footnote)
                    .buttonStyle(SKSmallButtonStyle())
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func backupDetail(_ info: BackupFileInfo) -> String {
        var parts = [SourcesStore.sizeText(info.size),
                     info.modified.formatted(date: .abbreviated,
                                              time: .shortened)]
        if let header = info.header {
            let s = header.summary
            if s.kind == "snapshot" {
                parts.append("快照\(s.singleAppName.map { " · \($0)" } ?? "")")
            } else if s.kind == "single" {
                parts.append("单应用\(s.singleAppName.map { " · \($0)" } ?? "")")
            } else {
                parts.append("整包 · 账号 \(s.accounts) · 已签 \(s.signedApps) · 原包 \(s.archiveFiles)")
            }
        } else {
            parts.append("文件头读不了，可能损坏")
        }
        return parts.joined(separator: " · ")
    }

    private var explainSection: some View {
        Section("说明") {
            Text("备份文件用 AES-256-GCM 加密，密码经 PBKDF2 派生密钥，并带完整性校验（SHA256）。账号材料、配对文件、网盘密码只在加密区内；明文头含创建时间、内容计数、单应用名称及是否含账号/密码/配对等概要，不含凭据本身。备份密码忘了无法找回，没有后门，记好再分享出去。")
                .font(.footnote).foregroundStyle(.secondary)
            Text("整包不含：工作台普通文件、下载记录、各 App 自己的数据、自备证书库（p12 私钥只存本机钥匙串，换机重新导入）、槽位/快照登记。偏好只恢复白名单项（外观/启动页/改包默认等），应用锁、验证节点、最近链接、自动化开关不随备份恢复、保持现状。恢复会覆盖现有源/已签记录（账号材料勾选时才覆盖），同名插件会被备份里的覆盖，恢复前会先预览清单并确认。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func importAndRestore(_ url: URL) {
        // 拷贝进本机备份目录再走恢复流程（原文件在文件 App 里不动）
        if url.deletingLastPathComponent().path == SKDirs.backups.path {
            restoreFile = url
            return
        }
        Task {
            // 原子占名（#55）：并发同名导入不撞路径，撞了换唯一名重试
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
                store.refresh()
                restoreFile = dest
            } else {
                message = "备份文件导入失败：拷贝不进来。确认文件还在、手机存储够，再试一次。"
            }
        }
    }
}

struct SingleBackupSheet: View {
    var record: SignedAppRecord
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
                    Text("备份「\(record.name) \(record.version)」的已签记录\(BackupStore.archiveURL(for: record) != nil ? "和存档原包" : "（原包不在本机，只备记录）")，加密保存。恢复时覆盖这一条记录和原包；记录引用的同名插件也会被备份里的覆盖，其它数据不动。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("备份密码") {
                    SecureField("设备份密码（至少 6 位）", text: $password)
                    SecureField("再输一次确认", text: $confirmPassword)
                    if let errorText {
                        Text(errorText).font(.footnote).foregroundStyle(SKPalette.critical)
                    }
                }
            }
            .navigationTitle("单应用备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("创建备份") {
                        Task {
                            let (url, error) = await store.createSingle(
                                record: record, password: password)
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

/// 恢复流程：文件头预览 → 输密码解密 → 详细清单预览 → 确认恢复。
struct RestoreFlowView: View {
    var fileURL: URL
    var onDone: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = BackupStore.shared
    @State private var header: BackupHeader?
    @State private var headerError: String?
    @State private var password = ""
    @State private var decrypted: DecryptedBackup?
    @State private var errorText: String?
    @State private var working = false
    @State private var confirmRestore = false
    @State private var resultText: String?
    /// 解密代次（#18）：页面关闭后解密完成不落状态、直接删明文
    @State private var decryptGeneration = 0

    var body: some View {
        NavigationStack {
            List {
                if let resultText {
                    Section("恢复结果") {
                        Text(resultText).font(SKText.secondary)
                        Button("完成") { onDone(resultText) }
                    }
                } else if let decrypted {
                    manifestPreview(decrypted)
                } else {
                    headerPreview
                }
                if let errorText {
                    Section {
                        Text(errorText).font(.footnote)
                            .foregroundStyle(SKPalette.critical)
                    }
                }
            }
            .skListStyle()
            .navigationTitle("恢复备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        cleanup()
                        onDone(nil)
                    }
                    .disabled(working)
                }
            }
            // 解密/恢复中禁止下滑关 sheet（#18）
            .interactiveDismissDisabled(working)
            .onAppear {
                do {
                    header = try BackupEngine.readHeader(url: fileURL).0
                } catch {
                    headerError = error.localizedDescription
                }
            }
            .onDisappear {
                decryptGeneration += 1
                // 恢复进行中不删正在读的明文（#18）：
                // store.applyRestore 结束时自己保证清理。
                if !working { cleanup() }
            }
            .confirmationDialog("确认恢复？", isPresented: $confirmRestore,
                                titleVisibility: .visible) {
                Button("恢复并覆盖现有数据", role: .destructive) {
                    restore()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(confirmMessage)
            }
        }
    }

    /// 确认文案按实际清单披露（#17）：插件覆盖、账号/配对/
    /// 网盘是否覆盖、偏好白名单范围都如实说。
    private var confirmMessage: String {
        guard let manifest = decrypted?.manifest else { return "" }
        let pluginCount = manifest.files.filter {
            $0.path.hasPrefix("Plugins/")
        }.count
        let pluginNote = pluginCount > 0
            ? "记录引用的同名插件 \(pluginCount) 个会被备份里的覆盖。" : ""
        switch manifest.kind {
        case "snapshot":
            return "把快照加进快照列表，不覆盖当前 App；回滚要去快照列表手动点。\(pluginNote)"
        case "single":
            return "覆盖这一条已签记录和它的原包。\(pluginNote)其它数据不动。"
        default:
            var parts = ["现有软件源、已签记录会被备份覆盖"]
            if manifest.preferencesPlist != nil {
                parts.append("偏好只恢复白名单项（外观/启动页/改包默认等），应用锁/验证节点/最近链接/自动化开关保持现状")
            }
            if manifest.accounts != nil {
                parts.append("账号材料会被覆盖")
            }
            if manifest.credential != nil {
                parts.append("记住的登录密码会恢复")
            }
            if manifest.pairingContent != nil {
                parts.append("配对文件会被覆盖")
            }
            if manifest.remoteServers != nil {
                parts.append("远程网盘服务器与密码会被覆盖")
            }
            return parts.joined(separator: "；") + "。\(pluginNote)"
                + "建议先给当前状态也做一份备份再恢复。"
        }
    }

    @ViewBuilder
    private var headerPreview: some View {
        Section("备份文件") {
            Text(fileURL.lastPathComponent).font(SKText.rowTitle)
                .lineLimit(1).truncationMode(.middle)
            if let headerError {
                Text(headerError).font(.footnote).foregroundStyle(SKPalette.critical)
            } else if let header {
                let s = header.summary
                Text("创建于 \(header.createdAt.formatted(date: .abbreviated, time: .shortened)) · 续签管家 \(header.appVersion)")
                    .font(SKText.secondary)
                    .foregroundStyle(SKPalette.inkSecondary)
                if s.kind == "snapshot" {
                    Text("应用快照\(s.singleAppName.map { "：\($0)" } ?? "")\(s.archiveFiles > 0 ? "，含原包（\(SourcesStore.sizeText(s.archiveBytes))）" : "，不含原包")。导入后进快照列表，不直接覆盖桌面 App。")
                        .font(SKText.secondary)
                } else if s.kind == "single" {
                    Text("单应用备份\(s.singleAppName.map { "：\($0)" } ?? "")\(s.archiveFiles > 0 ? "，含原包（\(SourcesStore.sizeText(s.archiveBytes))）" : "，不含原包")")
                        .font(SKText.secondary)
                } else {
                    Text("整包备份：账号 \(s.accounts) 个 · 已签 \(s.signedApps) 条 · 软件源 \(s.sources) 个 · 原包 \(s.archiveFiles) 个（\(SourcesStore.sizeText(s.archiveBytes))）")
                        .font(SKText.secondary)
                    Text("含账号材料：\(s.includesAccounts ? "是" : "否") · 含记住的登录密码：\(s.includesPassword ? "是" : "否") · 含配对文件：\(s.includesPairing ? "是" : "否") · 远程网盘 \(s.remoteServers) 台")
                        .font(SKText.secondary)
                        .foregroundStyle(SKPalette.inkSecondary)
                }
            }
        }
        if header != nil {
            Section("输入备份密码") {
                SecureField("创建备份时设的密码", text: $password)
                Button(working ? "解密中…" : "解密并预览清单") { decrypt() }
                    .disabled(password.isEmpty || working)
                Text("先解密看详细清单，确认无误再恢复，不会直接覆盖。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func manifestPreview(_ backup: DecryptedBackup) -> some View {
        let manifest = backup.manifest
        Section("备份内容清单（已解密）") {
            Text(manifest.kind == "snapshot" ? "应用快照（记录+原包+配置，不含容器数据）"
                 : manifest.kind == "single" ? "单应用备份" : "整包备份")
                .font(SKText.rowTitleStrong)
            if let accounts = manifest.accounts {
                Text("Apple ID：\(accounts.isEmpty ? "无" : accounts.map { AccountStore.maskedEmail($0.email) }.joined(separator: "、"))")
                    .font(SKText.secondary)
            }
            if manifest.credential != nil {
                Text("含记住的登录账号密码（恢复到本机钥匙串）")
                    .font(SKText.secondary)
            }
            if manifest.pairingContent != nil {
                Text("含配对文件").font(SKText.secondary)
            }
            if let servers = manifest.remoteServers {
                Text("远程网盘：\(servers.isEmpty ? "无" : servers.map(\.name).joined(separator: "、"))")
                    .font(SKText.secondary)
            }
            if let sources = manifest.sourceRecords {
                Text("软件源：\(sources.isEmpty ? "无" : sources.map(\.name).joined(separator: "、"))")
                    .font(SKText.secondary)
            }
            if let records = manifest.signedRecords {
                ForEach(records) { record in
                    Text("已签：\(record.name) \(record.version)（到期 \(record.profileExpiration.formatted(date: .abbreviated, time: .omitted))）")
                        .font(SKText.secondary)
                }
            }
            if manifest.files.isEmpty {
                Text("不含存档原包").font(SKText.secondary)
                    .foregroundStyle(SKPalette.inkSecondary)
            } else {
                ForEach(manifest.files, id: \.path) { entry in
                    Text("原包：\(entry.path)（\(SourcesStore.sizeText(entry.size))）")
                        .font(SKText.secondary)
                }
            }
            if manifest.preferencesPlist != nil {
                Text("含偏好配置（只恢复白名单项：外观/启动页/改包默认等；应用锁/验证节点/最近链接/自动化开关保持现状）")
                    .font(SKText.secondary)
            }
        }
        Section {
            Button(working ? "恢复中…" : "确认恢复", role: .destructive) {
                confirmRestore = true
            }
            .disabled(working)
        }
    }

    private func decrypt() {
        guard !working else { return }
        working = true
        errorText = nil
        decryptGeneration += 1
        let generation = decryptGeneration
        let url = fileURL
        let password = password
        Task {
            do {
                let result = try await Task.detached(
                    priority: .userInitiated) {
                    try BackupEngine.decrypt(url: url, password: password)
                }.value
                if generation == decryptGeneration {
                    decrypted = result
                } else {
                    // 页面已关闭：明文直接删，不残留（#18）
                    try? FileManager.default.removeItem(
                        at: result.plaintextURL)
                }
            } catch {
                if generation == decryptGeneration {
                    errorText = error.localizedDescription
                }
            }
            working = false
        }
    }

    private func restore() {
        guard let decrypted else { return }
        working = true
        errorText = nil
        Task {
            let (result, error) = await store.applyRestore(decrypted)
            working = false
            // 明文已由 store 清理，这里只清引用
            self.decrypted = nil
            if let result {
                resultText = result
            } else {
                errorText = error ?? "恢复失败，现有数据未动。重试或换一份备份。"
            }
        }
    }

    private func cleanup() {
        decryptGeneration += 1
        if let decrypted {
            try? FileManager.default.removeItem(at: decrypted.plaintextURL)
            self.decrypted = nil
        }
    }
}
