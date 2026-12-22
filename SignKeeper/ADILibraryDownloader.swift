// SPDX-License-Identifier: AGPL-3.0-only
import Compression
import Foundation

/// ADI 库运行时下载（红线实现）：
/// 苹果专有库 libCoreADI.so / libstoreservicescore.so 绝不打包进 IPA/仓库，
/// 只能在用户设备上运行时从苹果官方 CDN 的 Apple Music APK 里抽取。
/// 用 HTTP Range 只拉 ZIP 尾部中央目录 + 两支 .so 的压缩数据（合计约 2.6MB），
/// 不下载整个 APK；偏移全部从中央目录解析，不硬编码。
/// 条目不存在 / 大小异常 / CRC 不符 / 不是 AArch64 ELF，一律 fail-closed 中文报错。
enum ADILibraryDownloader {

    static let apkURL = URL(string: "https://apps.mzstatic.com/content/android-apple-music-apk/applemusic.apk")!
    static let requiredNames = ["libCoreADI.so", "libstoreservicescore.so"]
    private static let entryPrefix = "lib/arm64-v8a/"

    /// 存放目录：App 沙盒 ApplicationSupport 自有目录。
    static var libsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("SignKeeper/adi-libs", isDirectory: true)
    }

    static var provisioningDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("SignKeeper/adi-provisioning", isDirectory: true)
    }

    struct DownloadError: LocalizedError {
        var message: String
        var errorDescription: String? { message }
    }

    private static func fail(_ message: String) -> DownloadError {
        DownloadError(message: message)
    }

    /// 两支库是否已就位且像 AArch64 ELF（大小合理 + ELF 头）。
    static func librariesReady() -> Bool {
        for name in requiredNames {
            let url = libsDirectory.appendingPathComponent(name)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attrs[.size] as? NSNumber,
                  size.intValue > 100_000, size.intValue < 32 * 1024 * 1024,
                  let handle = try? FileHandle(forReadingFrom: url),
                  let head = try? handle.read(upToCount: 20), head.count == 20,
                  isAArch64ELF(head)
            else { return false }
        }
        return true
    }

    private static func isAArch64ELF(_ head: Data) -> Bool {
        let b = [UInt8](head)
        guard b.count >= 20, b[0] == 0x7F, b[1] == 0x45, b[2] == 0x4C, b[3] == 0x46 else { return false }
        let machine = UInt16(b[18]) | (UInt16(b[19]) << 8) // e_machine, little-endian
        return machine == 183 // EM_AARCH64
    }

    /// 确保 ADI 库就位；缺失则 Range 抽取。progress 回报中文阶段文案。
    static func ensureLibraries(progress: @escaping @Sendable (String) -> Void) async throws {
        if librariesReady() {
            progress("ADI 库已就位（本机缓存）")
            return
        }
        progress("正在从苹果官方 CDN 定位 ADI 库（只拉目录，不下整个安装包）…")
        let tail = try await fetchRange(suffix: 65_557) // EOCD 最大 22 + 注释 65535
        let (cdOffset, cdSize, totalSize) = try parseEOCD(tail.data, tailStart: tail.start)
        progress("已定位安装包目录（总大小约 \(totalSize / 1_048_576) MB），正在解析条目…")

        let cdData: Data
        if cdOffset >= tail.start, cdOffset + cdSize <= tail.start + UInt64(tail.data.count) {
            let from = Int(cdOffset - tail.start)
            cdData = tail.data.subdata(in: from..<(from + Int(cdSize)))
        } else {
            cdData = try await fetchRange(start: cdOffset, length: cdSize).data
        }
        let entries = try parseCentralDirectory(cdData)

        try FileManager.default.createDirectory(at: libsDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: provisioningDirectory, withIntermediateDirectories: true)

        for name in requiredNames {
            let path = entryPrefix + name
            guard let entry = entries[path] else {
                throw fail("苹果官方安装包里找不到 \(path)，可能苹果改了包结构。已中止，没有写入任何文件。请截图本页发回。")
            }
            guard entry.uncompressedSize > 100_000, entry.uncompressedSize < 32 * 1024 * 1024,
                  entry.compressedSize > 0, entry.compressedSize <= entry.uncompressedSize + 1024
            else {
                throw fail("\(name) 大小异常（压缩 \(entry.compressedSize) / 原始 \(entry.uncompressedSize)），已中止。请截图本页发回。")
            }
            progress("正在抽取 \(name)（约 \(entry.compressedSize / 1024) KB）…")
            let raw = try await extract(entry: entry)
            guard raw.count == Int(entry.uncompressedSize) else {
                throw fail("\(name) 解压后大小不符（\(raw.count) ≠ \(entry.uncompressedSize)），已丢弃。")
            }
            guard crc32(raw) == entry.crc32 else {
                throw fail("\(name) CRC32 校验不通过，已丢弃，不会使用损坏的库。")
            }
            guard isAArch64ELF(raw.prefix(20)) else {
                throw fail("\(name) 不是 AArch64 ELF 文件，已丢弃。请截图本页发回。")
            }
            let dest = libsDirectory.appendingPathComponent(name)
            try raw.write(to: dest, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            SharedLog.add("账号", "ADI 库 \(name) 已抽取落盘（\(raw.count) 字节，CRC 校验通过）")
        }
        guard librariesReady() else {
            throw fail("ADI 库抽取后复检未通过，已中止。请截图日志页发回。")
        }
        progress("ADI 库准备完成")
    }

    // MARK: - Range 请求

    private struct RangeResult { var data: Data; var start: UInt64; var total: UInt64 }

    private static func fetchRange(suffix: Int) async throws -> RangeResult {
        try await fetchRange(header: "bytes=-\(suffix)")
    }

    private static func fetchRange(start: UInt64, length: UInt64) async throws -> RangeResult {
        try await fetchRange(header: "bytes=\(start)-\(start + length - 1)")
    }

    private static func fetchRange(header: String) async throws -> RangeResult {
        var request = URLRequest(url: apkURL)
        request.setValue(header, forHTTPHeaderField: "Range")
        // 苹果 CDN 对 Range 响应默认 gzip 压缩切片，URLSession 解不开报 -1015；
        // 显式 identity 拿原始字节（2026-12-17 真机实证）。
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 60
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw fail("下载 ADI 库失败：没有收到 HTTP 响应。检查网络后重试。")
        }
        guard http.statusCode == 206 else {
            throw fail("下载 ADI 库失败：苹果 CDN 返回 HTTP \(http.statusCode)（期望 206 分段下载）。检查网络后重试；一直如此请截图发回。")
        }
        // Content-Range: bytes <start>-<end>/<total>
        guard let cr = http.value(forHTTPHeaderField: "Content-Range"),
              let parsed = parseContentRange(cr)
        else {
            throw fail("下载 ADI 库失败：响应缺少 Content-Range，已中止。")
        }
        return RangeResult(data: data, start: parsed.start, total: parsed.total)
    }

    private static func parseContentRange(_ value: String) -> (start: UInt64, total: UInt64)? {
        // bytes 123-456/789
        let parts = value.split(separator: " ").last?.split(separator: "/") ?? []
        guard parts.count == 2,
              let range = parts.first?.split(separator: "-"), range.count == 2,
              let start = UInt64(range[0]), let total = UInt64(parts[1])
        else { return nil }
        return (start, total)
    }

    // MARK: - ZIP 解析（只认中央目录，不猜偏移）

    private static func parseEOCD(_ tail: Data, tailStart: UInt64) throws -> (cdOffset: UInt64, cdSize: UInt64, total: UInt64) {
        let b = [UInt8](tail)
        guard b.count >= 22 else { throw fail("安装包尾部数据太短，无法定位目录，已中止。") }
        // 从尾部向前找 EOCD 签名 0x06054b50，且注释长度与位置吻合
        var i = b.count - 22
        while i >= 0 {
            if b[i] == 0x50, b[i + 1] == 0x4B, b[i + 2] == 0x05, b[i + 3] == 0x06 {
                let commentLen = Int(read16(b, i + 20))
                if i + 22 + commentLen == b.count {
                    let cdSize = UInt64(read32(b, i + 12))
                    let cdOffset = UInt64(read32(b, i + 16))
                    guard cdSize > 0, cdSize < 64 * 1024 * 1024, cdOffset > 0 else {
                        throw fail("安装包目录大小/偏移异常（size=\(cdSize), offset=\(cdOffset)），已中止。")
                    }
                    // ZIP64 哨兵值：本包若变成 ZIP64 需另行处理，fail-closed 不猜
                    guard cdSize != 0xFFFF_FFFF, cdOffset != 0xFFFF_FFFF else {
                        throw fail("苹果安装包已变为 ZIP64 格式，本版还不支持抽取，已中止。请截图发回。")
                    }
                    return (cdOffset, cdSize, tailStart + UInt64(b.count))
                }
            }
            i -= 1
        }
        throw fail("在安装包尾部找不到 ZIP 目录结束标记，苹果可能改了包格式，已中止。请截图发回。")
    }

    struct Entry {
        var method: UInt16
        var crc32: UInt32
        var compressedSize: UInt32
        var uncompressedSize: UInt32
        var localHeaderOffset: UInt32
    }

    private static func parseCentralDirectory(_ cd: Data) throws -> [String: Entry] {
        let b = [UInt8](cd)
        var entries: [String: Entry] = [:]
        var i = 0
        while i + 46 <= b.count {
            guard b[i] == 0x50, b[i + 1] == 0x4B, b[i + 2] == 0x01, b[i + 3] == 0x02 else {
                throw fail("安装包中央目录解析失败（偏移 \(i) 签名不对），已中止。")
            }
            let method = read16(b, i + 10)
            let crc = read32(b, i + 16)
            let comp = read32(b, i + 20)
            let uncomp = read32(b, i + 24)
            let nameLen = Int(read16(b, i + 28))
            let extraLen = Int(read16(b, i + 30))
            let commentLen = Int(read16(b, i + 32))
            let localOffset = read32(b, i + 42)
            let nameStart = i + 46
            guard nameStart + nameLen <= b.count else {
                throw fail("安装包中央目录条目越界，已中止。")
            }
            let name = String(bytes: b[nameStart..<(nameStart + nameLen)], encoding: .utf8) ?? ""
            if name.hasPrefix(entryPrefix) {
                entries[name] = Entry(method: method, crc32: crc, compressedSize: comp,
                                      uncompressedSize: uncomp, localHeaderOffset: localOffset)
            }
            i = nameStart + nameLen + extraLen + commentLen
        }
        return entries
    }

    private static func extract(entry: Entry) async throws -> Data {
        // 先拉本地文件头（30 字节 + 文件名 + extra），算出压缩数据起点
        let header = try await fetchRange(start: UInt64(entry.localHeaderOffset), length: 30).data
        let hb = [UInt8](header)
        guard hb.count == 30, hb[0] == 0x50, hb[1] == 0x4B, hb[2] == 0x03, hb[3] == 0x04 else {
            throw fail("条目本地头签名不对，已中止。")
        }
        let nameLen = UInt64(read16(hb, 26))
        let extraLen = UInt64(read16(hb, 28))
        let dataStart = UInt64(entry.localHeaderOffset) + 30 + nameLen + extraLen
        let compressed = try await fetchRange(start: dataStart, length: UInt64(entry.compressedSize)).data
        guard compressed.count == Int(entry.compressedSize) else {
            throw fail("条目数据下载不完整（\(compressed.count) ≠ \(entry.compressedSize)），已中止。")
        }
        switch entry.method {
        case 0: // stored
            return compressed
        case 8: // deflate
            return try inflate(compressed, expectedSize: Int(entry.uncompressedSize))
        default:
            throw fail("条目压缩方式 \(entry.method) 不支持（只支持 stored/deflate），已中止。")
        }
    }

    private static func inflate(_ data: Data, expectedSize: Int) throws -> Data {
        var output = Data(count: expectedSize)
        let written: Int = output.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_decode_buffer(
                    dst.bindMemory(to: UInt8.self).baseAddress!, expectedSize,
                    src.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, COMPRESSION_ZLIB // Apple Compression 的 ZLIB 即 raw DEFLATE
                )
            }
        }
        guard written == expectedSize else {
            throw fail("解压失败（得到 \(written) 字节，期望 \(expectedSize)），已丢弃。")
        }
        return output
    }

    // MARK: - CRC32 / 小端读取

    private static let crcTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static func read16(_ b: [UInt8], _ i: Int) -> UInt16 {
        UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
    }

    private static func read32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
    }
}
