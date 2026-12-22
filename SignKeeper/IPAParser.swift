// SPDX-License-Identifier: AGPL-3.0-only
import Compression
import Foundation

/// IPA 体检解析：自己实现 zip 中央目录解析（只读目录 + 需要的条目，不整包解压）。
/// 签名前体检用它算扩展数与 App ID 配额。

struct IPAExtensionInfo: Identifiable, Sendable {
    var id: String { bundleID.isEmpty ? name : bundleID }
    var name: String
    var bundleID: String
}

struct IPAInfoResult: Sendable {
    var appName: String
    var bundleID: String
    var version: String
    var build: String
    var minimumOS: String
    var fileSize: Int64
    var extensions: [IPAExtensionInfo]
    var hasProvision: Bool
    var provisionName: String?
    var provisionExpiry: Date?
    /// 主 App 1 个 + 每个扩展 1 个（免费 ID 7 天内 10 个 App ID 配额口径）
    var appIDCost: Int { 1 + extensions.count }
}

enum IPAParseError: LocalizedError {
    case notZip
    case zip64Unsupported
    case noAppBundle
    case noInfoPlist
    case badInfoPlist
    case unsupportedMethod(UInt16)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .notZip: return "这不是有效的 IPA（zip）文件：找不到中央目录。"
        case .zip64Unsupported: return "该 IPA 使用 ZIP64 格式，暂不支持解析。"
        case .noAppBundle: return "包里没有找到 Payload/*.app，这可能不是 iOS App 的 IPA。"
        case .noInfoPlist: return "App 包里缺少 Info.plist，无法读取应用信息。"
        case .badInfoPlist: return "Info.plist 解析失败，文件可能已损坏。"
        case .unsupportedMethod(let m): return "包内文件使用了不支持的压缩方式（method=\(m)）。"
        case .io(let s): return "读取文件失败：\(s)"
        }
    }
}

private struct ZipEntry {
    var name: String
    var method: UInt16
    var compressedSize: UInt32
    var uncompressedSize: UInt32
    var localHeaderOffset: UInt32
}

enum IPAParser {
    /// 后台解析：中央目录扫描 + plist 读取不占主线程（续签/建副本入口用）。
    static func parseInBackground(url: URL) async throws -> IPAInfoResult {
        try await Task.detached(priority: .userInitiated) {
            try parse(url: url)
        }.value
    }

    static func parse(url: URL) throws -> IPAInfoResult {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) }
        catch { throw IPAParseError.io(error.localizedDescription) }
        defer { try? handle.close() }

        let fileSize: Int64
        do {
            fileSize = Int64(try handle.seekToEnd())
        } catch { throw IPAParseError.io(error.localizedDescription) }
        guard fileSize > 22 else { throw IPAParseError.notZip }

        let entries = try readCentralDirectory(handle: handle, fileSize: fileSize)

        // 主 App：Payload/<Name>.app/Info.plist（路径恰好 3 段）
        guard let mainInfo = entries.first(where: { e in
            let parts = e.name.split(separator: "/")
            return parts.count == 3 && parts[0] == "Payload"
                && parts[1].hasSuffix(".app") && parts[2] == "Info.plist"
        }) else {
            let hasApp = entries.contains { $0.name.hasPrefix("Payload/") && $0.name.contains(".app/") }
            throw hasApp ? IPAParseError.noInfoPlist : IPAParseError.noAppBundle
        }
        let appDir = mainInfo.name.split(separator: "/")[1] // <Name>.app
        let plist = try readPlist(entry: mainInfo, handle: handle)

        // 扩展：Payload/<Name>.app/PlugIns/<Ext>.appex/Info.plist
        var extensions: [IPAExtensionInfo] = []
        for e in entries {
            let parts = e.name.split(separator: "/").map(String.init)
            guard parts.count == 5, parts[0] == "Payload", parts[1] == appDir,
                  parts[2] == "PlugIns", parts[3].hasSuffix(".appex"),
                  parts[4] == "Info.plist" else { continue }
            let fallback = String(parts[3].dropLast(".appex".count))
            if let p = try? readPlist(entry: e, handle: handle) {
                extensions.append(IPAExtensionInfo(
                    name: (p["CFBundleDisplayName"] as? String)
                        ?? (p["CFBundleName"] as? String) ?? fallback,
                    bundleID: (p["CFBundleIdentifier"] as? String) ?? ""))
            } else {
                extensions.append(IPAExtensionInfo(name: fallback, bundleID: ""))
            }
        }
        extensions.sort { $0.name < $1.name }

        // 描述文件（可选）
        var provisionName: String?
        var provisionExpiry: Date?
        let provisionEntry = entries.first {
            $0.name == "Payload/\(appDir)/embedded.mobileprovision"
        }
        if let provisionEntry,
           let data = try? readEntryData(entry: provisionEntry, handle: handle),
           let prov = extractProvisionPlist(data) {
            provisionName = prov["Name"] as? String
            provisionExpiry = prov["ExpirationDate"] as? Date
        }

        return IPAInfoResult(
            appName: (plist["CFBundleDisplayName"] as? String)
                ?? (plist["CFBundleName"] as? String)
                ?? String(appDir.dropLast(".app".count)),
            bundleID: (plist["CFBundleIdentifier"] as? String) ?? "（未知）",
            version: (plist["CFBundleShortVersionString"] as? String) ?? "（未知）",
            build: (plist["CFBundleVersion"] as? String) ?? "（未知）",
            minimumOS: (plist["MinimumOSVersion"] as? String) ?? "（未声明）",
            fileSize: fileSize,
            extensions: extensions,
            hasProvision: provisionEntry != nil,
            provisionName: provisionName,
            provisionExpiry: provisionExpiry
        )
    }

    // MARK: - zip 中央目录

    private static func readCentralDirectory(handle: FileHandle, fileSize: Int64) throws -> [ZipEntry] {
        // EOCD 在文件尾，注释最长 65535 字节
        let tailLen = min(fileSize, 22 + 65535)
        let tail = try read(handle, offset: UInt64(fileSize - tailLen), length: Int(tailLen))
        var eocdOffset: Int?
        if tail.count >= 22 {
            for i in stride(from: tail.count - 22, through: 0, by: -1) {
                if tail.u32(at: i) == 0x06054b50 { eocdOffset = i; break }
            }
        }
        guard let eocd = eocdOffset else { throw IPAParseError.notZip }
        let total = tail.u16(at: eocd + 10)
        let cdSize = tail.u32(at: eocd + 12)
        let cdOffset = tail.u32(at: eocd + 16)
        if total == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            throw IPAParseError.zip64Unsupported
        }
        // 伪造/截断包的中央目录范围可能越出文件：先校验再读，
        // 避免按伪造长度申请超大内存或读到垃圾数据。
        guard cdSize > 0, cdSize <= 67_108_864, Int64(cdOffset) <= fileSize,
              Int64(cdSize) <= fileSize - Int64(cdOffset) else {
            throw IPAParseError.notZip
        }
        let cd = try read(handle, offset: UInt64(cdOffset), length: Int(cdSize))
        guard cd.count == Int(cdSize) else { throw IPAParseError.notZip }

        var entries: [ZipEntry] = []
        var pos = 0
        while pos + 46 <= cd.count, cd.u32(at: pos) == 0x02014b50 {
            let method = cd.u16(at: pos + 10)
            let comp = cd.u32(at: pos + 20)
            let uncomp = cd.u32(at: pos + 24)
            let nameLen = Int(cd.u16(at: pos + 28))
            let extraLen = Int(cd.u16(at: pos + 30))
            let commentLen = Int(cd.u16(at: pos + 32))
            let localOffset = cd.u32(at: pos + 42)
            guard pos + 46 + nameLen + extraLen + commentLen <= cd.count
            else { break }
            let nameData = cd.subdata(in: (pos + 46)..<(pos + 46 + nameLen))
            let name = String(data: nameData, encoding: .utf8) ?? ""
            if comp == 0xFFFF_FFFF || uncomp == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF {
                throw IPAParseError.zip64Unsupported
            }
            entries.append(ZipEntry(name: name, method: method,
                                    compressedSize: comp, uncompressedSize: uncomp,
                                    localHeaderOffset: localOffset))
            pos += 46 + nameLen + extraLen + commentLen
        }
        if entries.isEmpty { throw IPAParseError.notZip }
        return entries
    }

    private static func readEntryData(entry: ZipEntry, handle: FileHandle) throws -> Data {
        let header = try read(handle, offset: UInt64(entry.localHeaderOffset), length: 30)
        guard header.count == 30, header.u32(at: 0) == 0x04034b50 else {
            throw IPAParseError.notZip
        }
        let nameLen = Int(header.u16(at: 26))
        let extraLen = Int(header.u16(at: 28))
        let dataOffset = UInt64(entry.localHeaderOffset) + 30 + UInt64(nameLen + extraLen)
        // 条目只读 Info.plist / 描述文件这类小文件：压缩与
        // 解压后大小都设 4MB 上限，伪造条目不能逼 App 申请大内存。
        guard entry.compressedSize <= 4_194_304,
              entry.uncompressedSize <= 4_194_304 else {
            throw IPAParseError.io("包内条目异常大，文件可能已损坏。")
        }
        let raw = try read(handle, offset: dataOffset, length: Int(entry.compressedSize))
        guard raw.count == Int(entry.compressedSize) else {
            throw IPAParseError.notZip
        }
        switch entry.method {
        case 0:
            return raw
        case 8:
            return try inflate(raw, expectedSize: Int(entry.uncompressedSize))
        default:
            throw IPAParseError.unsupportedMethod(entry.method)
        }
    }

    private static func inflate(_ raw: Data, expectedSize: Int) throws -> Data {
        guard expectedSize > 0 else { return Data() }
        guard !raw.isEmpty else {
            throw IPAParseError.io("解压失败（压缩数据为空）")
        }
        var dst = Data(count: expectedSize)
        let written: Int = dst.withUnsafeMutableBytes { dstPtr in
            raw.withUnsafeBytes { srcPtr in
                compression_decode_buffer(
                    dstPtr.bindMemory(to: UInt8.self).baseAddress!, expectedSize,
                    srcPtr.bindMemory(to: UInt8.self).baseAddress!, raw.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else {
            throw IPAParseError.io("解压失败（期望 \(expectedSize) 字节，得到 \(written)）")
        }
        return dst
    }

    private static func readPlist(entry: ZipEntry, handle: FileHandle) throws -> [String: Any] {
        let data = try readEntryData(entry: entry, handle: handle)
        guard let obj = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = obj as? [String: Any] else {
            throw IPAParseError.badInfoPlist
        }
        return dict
    }

    /// mobileprovision 是 CMS 签名包裹的 plist：截取其中 XML 段解析。
    private static func extractProvisionPlist(_ data: Data) -> [String: Any]? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)) else { return nil }
        let xml = data.subdata(in: start.lowerBound..<end.upperBound)
        guard let obj = try? PropertyListSerialization.propertyList(from: xml, format: nil)
        else { return nil }
        return obj as? [String: Any]
    }

    private static func read(_ handle: FileHandle, offset: UInt64, length: Int) throws -> Data {
        do {
            try handle.seek(toOffset: offset)
            return handle.readData(ofLength: length)
        } catch {
            throw IPAParseError.io(error.localizedDescription)
        }
    }
}

private extension Data {
    func u16(at i: Int) -> UInt16 {
        UInt16(self[i]) | (UInt16(self[i + 1]) << 8)
    }
    func u32(at i: Int) -> UInt32 {
        UInt32(self[i]) | (UInt32(self[i + 1]) << 8)
            | (UInt32(self[i + 2]) << 16) | (UInt32(self[i + 3]) << 24)
    }
}
