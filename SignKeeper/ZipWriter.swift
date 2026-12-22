// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import zlib

/// 最小 zip 写入器：导出已签 IPA / 证书导出共用。
/// 流式写出：每文件分块读 → DEFLATE 到临时文件（同时分块算 CRC）→
/// 压完不比原文件小则退回 store → 分块拷入目标 zip。
/// 整包与单文件都不驻内存，峰值只有分块缓冲。
/// 支持 ZIP64：单文件/总包 >4GB、文件数 >65535 都能写，不再溢出崩溃。
/// 只写普通文件条目。调用方负责移后台（压缩是 CPU 重活）。
enum ZipWriter {
    struct Entry {
        var path: String
        var data: Data
    }

    static func write(entries: [Entry], to url: URL,
                      compressionLevel: Int32 = 6) throws {
        try writeStreaming(to: url) { writer in
            for entry in entries {
                try writer.addData(path: entry.path, data: entry.data,
                                   level: compressionLevel)
            }
        }
    }

    /// 把目录递归打包（路径以 prefix 开头），导出已签 IPA 用。
    static func writeDirectory(_ dir: URL, prefix: String, to url: URL,
                               compressionLevel: Int32 = 6) throws {
        guard let enumerator = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            throw InstallFlowError.message("打包失败：读不到目录 \(dir.lastPathComponent)。")
        }
        let base = dir.deletingLastPathComponent().path
        var files: [(path: String, file: URL)] = []
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            // 符号链接不跟随：链接目标可能在包外，导出不该把包外文件带走
            guard values?.isRegularFile == true,
                  values?.isSymbolicLink != true else { continue }
            guard file.path.hasPrefix(base + "/") else {
                throw InstallFlowError.message("打包失败：文件路径不在包目录内（\(file.lastPathComponent)），已中止导出。")
            }
            let relative = String(file.path.dropFirst(base.count + 1))
            files.append((prefix + relative, file))
        }
        files.sort { $0.path < $1.path }
        try writeStreaming(to: url) { writer in
            for item in files {
                try writer.addFile(path: item.path, fileURL: item.file,
                                   level: compressionLevel)
            }
        }
    }

    /// 先流式写到目标同目录临时文件，成功再原子替换目标：
    /// 中途失败不留半成品、也不毁掉已有的旧导出文件。
    private static func writeStreaming(to url: URL,
                                       body: (StreamingWriter) throws -> Void) throws {
        let dir = url.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(
            ".sk-zip-\(UUID().uuidString).tmp")
        do {
            let writer = try StreamingWriter(url: tmp)
            try body(writer)
            try writer.finish()
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw InstallFlowError.message("打包失败：写不出目标文件 \(url.lastPathComponent)（\(error.localizedDescription)）。")
        }
    }

    // MARK: - CRC32（分块）

    private static let table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func crcUpdate(_ crc: UInt32, bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        var crc = crc
        for byte in bytes {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { raw in
            crc = crcUpdate(crc, bytes: raw.bindMemory(to: UInt8.self))
        }
        return crc ^ 0xFFFF_FFFF
    }

    /// 原始 DEFLATE（zip method 8）整份 Data 版，保留给小数据调用方；
    /// 大文件走 StreamingWriter 的分块路径，不经这里。
    static func deflate(_ data: Data, level: Int32) -> Data? {
        guard !data.isEmpty else { return nil }
        var output = Data()
        var offset = 0
        let result = try? deflateStream(level: level, readChunk: {
            guard offset < data.count else { return nil }
            let end = min(offset + (1 << 18), data.count)
            defer { offset = end }
            return data.subdata(in: offset..<end)
        }, writeChunk: { output.append($0) })
        return result == nil ? nil : output
    }

    /// 分块原始 DEFLATE：readChunk 逐块喂入（nil=结束），
    /// writeChunk 逐块收压缩结果。返回输入总字节数。
    /// 抛错 = 压缩失败，调用方退回 store。
    @discardableResult
    static func deflateStream(level: Int32,
                              readChunk: () throws -> Data?,
                              writeChunk: (Data) throws -> Void) throws -> UInt64 {
        var stream = z_stream()
        let initResult = deflateInit2_(&stream, level, Z_DEFLATED, -15, 8,
                                       Z_DEFAULT_STRATEGY, ZLIB_VERSION,
                                       Int32(MemoryLayout<z_stream>.size))
        guard initResult == Z_OK else {
            throw InstallFlowError.message("打包失败：压缩器初始化失败。")
        }
        defer { deflateEnd(&stream) }
        let outSize = 1 << 18
        var outBuf = [UInt8](repeating: 0, count: outSize)
        var totalIn: UInt64 = 0

        func pump(flush: Int32) throws -> Int32 {
            while true {
                let result: Int32 = outBuf.withUnsafeMutableBufferPointer { ob in
                    stream.next_out = ob.baseAddress
                    stream.avail_out = uInt(outSize)
                    return zlib.deflate(&stream, flush)
                }
                let produced = outSize - Int(stream.avail_out)
                if produced > 0 {
                    try writeChunk(Data(outBuf[0..<produced]))
                }
                if result == Z_STREAM_END { return result }
                guard result == Z_OK || result == Z_BUF_ERROR else {
                    throw InstallFlowError.message("打包失败：压缩出错（zlib \(result)）。")
                }
                if flush == Z_FINISH {
                    // 收尾必须等 Z_STREAM_END；无产出又没结束 = 卡死，报错退 store
                    guard produced > 0 else {
                        throw InstallFlowError.message("打包失败：压缩收尾无产出。")
                    }
                    continue
                }
                // 输入已吃完且输出缓冲没填满：本块处理完毕
                if stream.avail_in == 0 && produced < outSize { return result }
            }
        }

        while let chunk = try readChunk(), !chunk.isEmpty {
            totalIn += UInt64(chunk.count)
            var input = [UInt8](chunk)
            try input.withUnsafeMutableBufferPointer { inBuf in
                stream.next_in = inBuf.baseAddress
                stream.avail_in = uInt(chunk.count)
                _ = try pump(flush: Z_NO_FLUSH)
            }
        }
        stream.next_in = nil
        stream.avail_in = 0
        _ = try pump(flush: Z_FINISH)
        return totalIn
    }
}

// MARK: - 流式写入器（ZIP64）

private final class StreamingWriter {
    private struct CentralEntry {
        var name: Data
        var method: UInt16
        var crc: UInt32
        var compressedSize: UInt64
        var uncompressedSize: UInt64
        var offset: UInt64
        var versionNeeded: UInt16
    }

    private let handle: FileHandle
    private var offset: UInt64 = 0
    private var central: [CentralEntry] = []
    private let chunkSize = 1 << 18

    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        do {
            handle = try FileHandle(forWritingTo: url)
        } catch {
            throw InstallFlowError.message("打包失败：创建临时文件失败（\(error.localizedDescription)）。")
        }
    }

    private func writeRaw(_ data: Data) throws {
        try handle.write(contentsOf: data)
        offset += UInt64(data.count)
    }

    /// 文件条目：先分块压缩到临时文件并算 CRC/大小，
    /// 压不小就退回 store 原样拷入。任何时刻内存里只有分块。
    func addFile(path: String, fileURL: URL, level: Int32) throws {
        let name = Data(path.utf8)
        guard name.count <= 0xFFFF else {
            throw InstallFlowError.message("打包失败：文件路径太长（\(path)），已中止导出。")
        }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("sk-zip-entry-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: tmp) }

        var crc: UInt32 = 0
        var uncompressed: UInt64 = 0
        var compressed: UInt64 = 0
        var useDeflate = false
        do {
            let input = try FileHandle(forReadingFrom: fileURL)
            defer { try? input.close() }
            FileManager.default.createFile(atPath: tmp.path, contents: nil)
            let tmpHandle = try FileHandle(forWritingTo: tmp)
            defer { try? tmpHandle.close() }
            var runningCRC: UInt32 = 0xFFFF_FFFF
            uncompressed = try ZipWriter.deflateStream(level: level, readChunk: {
                let chunk = try input.read(upToCount: self.chunkSize)
                if let chunk, !chunk.isEmpty {
                    chunk.withUnsafeBytes { raw in
                        runningCRC = ZipWriter.crcUpdate(
                            runningCRC, bytes: raw.bindMemory(to: UInt8.self))
                    }
                }
                return chunk
            }, writeChunk: { data in
                try tmpHandle.write(contentsOf: data)
                compressed += UInt64(data.count)
            })
            crc = runningCRC ^ 0xFFFF_FFFF
            useDeflate = uncompressed > 0 && compressed < uncompressed
        } catch let error as InstallFlowError
            where (error.errorDescription ?? "").contains("压缩") {
            // 压缩失败退回 store：中途失败时大小/CRC 只是部分值，
            // 本地头在数据之前必须先有真值，单独扫一遍重算。
            useDeflate = false
            compressed = 0
            (crc, uncompressed) = try scanCRC(fileURL: fileURL)
        } catch let error as InstallFlowError {
            throw error
        } catch {
            throw InstallFlowError.message("打包失败：读写文件 \(fileURL.lastPathComponent) 出错（\(error.localizedDescription)），已中止导出。")
        }

        let entryOffset = offset
        let storedSize = useDeflate ? compressed : uncompressed
        let version = Self.versionNeeded(uncompressed: uncompressed,
                                         compressed: storedSize,
                                         offset: entryOffset)
        try writeLocalHeader(name: name, method: useDeflate ? 8 : 0,
                             crc: crc, compressed: storedSize,
                             uncompressed: uncompressed, version: version)
        if useDeflate {
            try copyFile(tmp)
        } else {
            try copyFile(fileURL)
        }
        central.append(CentralEntry(
            name: name, method: useDeflate ? 8 : 0, crc: crc,
            compressedSize: storedSize, uncompressedSize: uncompressed,
            offset: entryOffset, versionNeeded: version))
    }

    /// Data 条目（调用方已持有整份数据）：分块喂压缩器，
    /// 不再整份复制输入；压缩结果一份 Data（与输入同量级）。
    func addData(path: String, data: Data, level: Int32) throws {
        let name = Data(path.utf8)
        guard name.count <= 0xFFFF else {
            throw InstallFlowError.message("打包失败：文件路径太长（\(path)），已中止导出。")
        }
        let crc = ZipWriter.crc32(data)
        let uncompressed = UInt64(data.count)
        var compressedData: Data?
        if !data.isEmpty, let deflated = ZipWriter.deflate(data, level: level),
           deflated.count < data.count {
            compressedData = deflated
        }
        let stored = compressedData ?? data
        let entryOffset = offset
        let version = Self.versionNeeded(uncompressed: uncompressed,
                                         compressed: UInt64(stored.count),
                                         offset: entryOffset)
        try writeLocalHeader(name: name, method: compressedData != nil ? 8 : 0,
                             crc: crc, compressed: UInt64(stored.count),
                             uncompressed: uncompressed, version: version)
        var pos = 0
        while pos < stored.count {
            let end = min(pos + chunkSize, stored.count)
            try writeRaw(stored.subdata(in: pos..<end))
            pos = end
        }
        central.append(CentralEntry(
            name: name, method: compressedData != nil ? 8 : 0, crc: crc,
            compressedSize: UInt64(stored.count),
            uncompressedSize: uncompressed,
            offset: entryOffset, versionNeeded: version))
    }

    func finish() throws {
        let centralOffset = offset
        for entry in central {
            try writeCentralHeader(entry)
        }
        let centralSize = offset - centralOffset
        let count = UInt64(central.count)
        let needsZip64 = count >= 0xFFFF
            || centralSize >= 0xFFFF_FFFF || centralOffset >= 0xFFFF_FFFF
        if needsZip64 {
            let zip64Offset = offset
            var record = Data()
            record.appendU32(0x06064b50)   // ZIP64 EOCD
            record.appendU64(44)           // 本记录剩余字节数
            record.appendU16(45)           // version made by
            record.appendU16(45)           // version needed
            record.appendU32(0)            // disk
            record.appendU32(0)            // central directory disk
            record.appendU64(count)
            record.appendU64(count)
            record.appendU64(centralSize)
            record.appendU64(centralOffset)
            try writeRaw(record)
            var locator = Data()
            locator.appendU32(0x07064b50)  // ZIP64 EOCD locator
            locator.appendU32(0)
            locator.appendU64(zip64Offset)
            locator.appendU32(1)           // total disks
            try writeRaw(locator)
        }
        var eocd = Data()
        eocd.appendU32(0x06054b50)
        eocd.appendU16(0); eocd.appendU16(0)
        eocd.appendU16(count >= 0xFFFF ? 0xFFFF : UInt16(count))
        eocd.appendU16(count >= 0xFFFF ? 0xFFFF : UInt16(count))
        eocd.appendU32(centralSize >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(centralSize))
        eocd.appendU32(centralOffset >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(centralOffset))
        eocd.appendU16(0)
        try writeRaw(eocd)
        try handle.close()
    }

    // MARK: 头部

    private static func versionNeeded(uncompressed: UInt64,
                                      compressed: UInt64,
                                      offset: UInt64) -> UInt16 {
        (uncompressed >= 0xFFFF_FFFF || compressed >= 0xFFFF_FFFF
            || offset >= 0xFFFF_FFFF) ? 45 : 20
    }

    private func writeLocalHeader(name: Data, method: UInt16, crc: UInt32,
                                  compressed: UInt64, uncompressed: UInt64,
                                  version: UInt16) throws {
        // 任一大小超限时两个大小字段都写占位、真值进 ZIP64 extra
        // （本地头 extra 顺序：未压缩大小、压缩大小）
        let zip64Sizes = uncompressed >= 0xFFFF_FFFF || compressed >= 0xFFFF_FFFF
        var extra = Data()
        if zip64Sizes {
            extra.appendU16(0x0001)
            extra.appendU16(16)
            extra.appendU64(uncompressed)
            extra.appendU64(compressed)
        }
        var header = Data()
        header.appendU32(0x04034b50)
        header.appendU16(version)
        header.appendU16(0x0800)      // UTF-8 flag
        header.appendU16(method)
        header.appendU16(0); header.appendU16(0x21) // time/date (1980-01-01)
        header.appendU32(crc)
        header.appendU32(zip64Sizes ? 0xFFFF_FFFF : UInt32(compressed))
        header.appendU32(zip64Sizes ? 0xFFFF_FFFF : UInt32(uncompressed))
        header.appendU16(UInt16(name.count))
        header.appendU16(UInt16(extra.count))
        header.append(name)
        header.append(extra)
        try writeRaw(header)
    }

    private func writeCentralHeader(_ entry: CentralEntry) throws {
        // ZIP64 extra 只含占位字段的真值，顺序固定：
        // 未压缩大小、压缩大小、本地头偏移
        var extra = Data()
        var extraValues = Data()
        if entry.uncompressedSize >= 0xFFFF_FFFF {
            extraValues.appendU64(entry.uncompressedSize)
        }
        if entry.compressedSize >= 0xFFFF_FFFF {
            extraValues.appendU64(entry.compressedSize)
        }
        if entry.offset >= 0xFFFF_FFFF {
            extraValues.appendU64(entry.offset)
        }
        if !extraValues.isEmpty {
            extra.appendU16(0x0001)
            extra.appendU16(UInt16(extraValues.count))
            extra.append(extraValues)
        }
        var header = Data()
        header.appendU32(0x02014b50)
        header.appendU16(entry.versionNeeded) // version made by
        header.appendU16(entry.versionNeeded) // version needed
        header.appendU16(0x0800)
        header.appendU16(entry.method)
        header.appendU16(0); header.appendU16(0x21)
        header.appendU32(entry.crc)
        header.appendU32(entry.compressedSize >= 0xFFFF_FFFF
            ? 0xFFFF_FFFF : UInt32(entry.compressedSize))
        header.appendU32(entry.uncompressedSize >= 0xFFFF_FFFF
            ? 0xFFFF_FFFF : UInt32(entry.uncompressedSize))
        header.appendU16(UInt16(entry.name.count))
        header.appendU16(UInt16(extra.count))
        header.appendU16(0) // comment
        header.appendU16(0) // disk
        header.appendU16(0) // internal attrs
        header.appendU32(0o100644 << 16) // external attrs
        header.appendU32(entry.offset >= 0xFFFF_FFFF
            ? 0xFFFF_FFFF : UInt32(entry.offset))
        header.append(entry.name)
        header.append(extra)
        try writeRaw(header)
    }

    // MARK: 分块拷贝 / CRC 扫描

    private func copyFile(_ url: URL) throws {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty {
            try writeRaw(chunk)
        }
    }

    private func scanCRC(fileURL: URL) throws -> (crc: UInt32, size: UInt64) {
        let input = try FileHandle(forReadingFrom: fileURL)
        defer { try? input.close() }
        var running: UInt32 = 0xFFFF_FFFF
        var size: UInt64 = 0
        while let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty {
            size += UInt64(chunk.count)
            chunk.withUnsafeBytes { raw in
                running = ZipWriter.crcUpdate(
                    running, bytes: raw.bindMemory(to: UInt8.self))
            }
        }
        return (running ^ 0xFFFF_FFFF, size)
    }
}

private extension Data {
    mutating func appendU16(_ v: UInt16) {
        append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF))
    }
    mutating func appendU32(_ v: UInt32) {
        append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF))
        append(UInt8((v >> 16) & 0xFF)); append(UInt8((v >> 24) & 0xFF))
    }
    mutating func appendU64(_ v: UInt64) {
        appendU32(UInt32(v & 0xFFFF_FFFF))
        appendU32(UInt32((v >> 32) & 0xFFFF_FFFF))
    }
}
