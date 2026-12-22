// SPDX-License-Identifier: AGPL-3.0-only
import Compression
import CryptoKit
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import zlib

/// 插件注入（0.6.9 批次 6）：只注入用户自备的 dylib / deb，
/// 不内置任何插件。注入方式：dylib 拷进目标 App 的 Frameworks/，
/// 主程序 Mach-O 增加 LC_LOAD_DYLIB（@executable_path/Frameworks/…），
/// 之后走现有签名流程整体重签（签名引擎会签 Frameworks 里的 dylib）。
/// 注入配置随改包定制落盘，续签/副本自动复用；插件文件存本机
/// Documents/Plugins/，整包/单应用/快照备份会带上。

struct InjectedPlugin: Codable, Equatable, Identifiable {
    var id: String { storedFileName }
    /// 注入到 Frameworks 里的文件名（xxx.dylib）
    var name: String
    /// 本机插件库里的存储文件名（内容哈希前缀，防重名覆盖）
    var storedFileName: String
    /// 来源说明（原文件名 / deb 名）
    var origin: String
    var size: Int64
    /// 依赖缺失等提醒（导入时扫描 LC_LOAD_DYLIB 得出）
    var warnings: [String]? = nil
}

extension SKDirs {
    static var plugins: URL { dir("Plugins") }
}

enum PluginError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

// MARK: - 插件库（导入 / 存储 / 列表）

@MainActor
final class PluginStore: ObservableObject {
    static let shared = PluginStore()
    @Published private(set) var library: [InjectedPlugin] = []
    /// 导入 in-flight 守卫（#30 防重入）
    @Published private(set) var importing = false
    /// 大小上限（#46）：正常插件几 MB，超限明确拒绝不 OOM
    nonisolated static let maxDylibBytes = 100 * 1_048_576
    nonisolated static let maxDebBytes = 200 * 1_048_576
    nonisolated static let maxTotalBytes = 200 * 1_048_576
    private let key = "sk.plugins.library.v1"

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode(
               [InjectedPlugin].self, from: data) {
            library = decoded.filter {
                FileManager.default.fileExists(
                    atPath: Self.fileURL(for: $0).path)
            }
        }
    }

    nonisolated static func fileURL(for plugin: InjectedPlugin) -> URL {
        // 路径净化（#39）：存储名只取最后一段，恢复的元数据
        // 带 ../ 也拼不出插件库目录外。
        SKDirs.plugins.appendingPathComponent(
            (plugin.storedFileName as NSString).lastPathComponent)
    }

    func reload() {
        let before = library.count
        library = library.filter {
            FileManager.default.fileExists(atPath: Self.fileURL(for: $0).path)
        }
        // 文件已没的记录落盘也清掉，内存/持久化保持一致
        if library.count != before { persist() }
        objectWillChange.send()
    }

    @discardableResult
    private func persist() -> Bool {
        guard let data = try? JSONEncoder().encode(library) else {
            return false
        }
        UserDefaults.standard.set(data, forKey: key)
        return UserDefaults.standard.data(forKey: key) == data
    }

    /// 导入用户选的 dylib / deb 文件，返回新增的插件（deb 可能出多个）。
    /// 先完整校验全部候选再一次性提交（#30）：中途失败不留
    /// 半成品记录/文件；防重入；大小上限（#46）。
    func importFiles(_ urls: [URL]) async throws -> [InjectedPlugin] {
        guard !importing else {
            throw PluginError.message("正在导入插件，等这一批完成再添加。")
        }
        importing = true
        defer { importing = false }
        let candidates = try await Task.detached(
            priority: .userInitiated) {
            () throws -> [(name: String, data: Data, origin: String)] in
            var all: [(name: String, data: Data, origin: String)] = []
            var total = 0
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let ext = url.pathExtension.lowercased()
                switch ext {
                case "dylib":
                    let data = try Self.readFile(
                        url, maxBytes: Self.maxDylibBytes)
                    all.append((url.lastPathComponent, data,
                                url.lastPathComponent))
                case "deb":
                    let data = try Self.readFile(
                        url, maxBytes: Self.maxDebBytes)
                    all += try DebExtractor.extractDylibs(
                        from: data, debName: url.lastPathComponent)
                default:
                    throw PluginError.message(
                        "「\(url.lastPathComponent)」不是插件文件：只认 .dylib 和 .deb。")
                }
                total = all.reduce(0) { $0 + $1.data.count }
                guard all.count <= 64, total <= Self.maxTotalBytes else {
                    throw PluginError.message(
                        "这一批插件太多了（上限 64 个 / 总计 200MB），分批导入。")
                }
            }
            // 全部候选先校验（Mach-O/大小），一个不过整批不入库
            for cand in all {
                guard cand.data.count <= Self.maxDylibBytes else {
                    throw PluginError.message(
                        "插件「\(cand.name)」太大了（上限 100MB），确认选的是 dylib 本体。")
                }
                try await MachOTool.validateDylib(
                    data: cand.data, name: Self.safeDylibName(cand.name))
            }
            return all
        }.value
        // 校验全过才写文件；写失败清掉本批新写的文件，库不动
        var prepared: [(plugin: InjectedPlugin, data: Data)] = []
        for cand in candidates {
            let safeName = Self.safeDylibName(cand.name)
            let hash = SHA256.hash(data: cand.data)
                .map { String(format: "%02x", $0) }.joined()
            let stored = "\(String(hash.prefix(12)))-\(safeName)"
            prepared.append((InjectedPlugin(
                name: safeName, storedFileName: stored,
                origin: cand.origin, size: Int64(cand.data.count),
                warnings: MachOTool.dependencyWarnings(data: cand.data)),
                cand.data))
        }
        var newlyWritten: [URL] = []
        do {
            for item in prepared {
                let dest = Self.fileURL(for: item.plugin)
                if !FileManager.default.fileExists(atPath: dest.path) {
                    try item.data.write(to: dest, options: .atomic)
                    newlyWritten.append(dest)
                }
            }
        } catch {
            for url in newlyWritten {
                try? FileManager.default.removeItem(at: url)
            }
            throw PluginError.message(
                "插件文件写入失败：\(error.localizedDescription)。这一批没有入库，检查存储后重试。")
        }
        let previousLibrary = library
        for item in prepared {
            if let i = library.firstIndex(where: {
                $0.storedFileName == item.plugin.storedFileName
            }) {
                library[i] = item.plugin
            } else {
                library.append(item.plugin)
            }
        }
        guard persist() else {
            library = previousLibrary
            for url in newlyWritten {
                try? FileManager.default.removeItem(at: url)
            }
            throw PluginError.message(
                "插件库未能落盘，这一批没有入库。重启 App 后重试。")
        }
        for item in prepared {
            SharedLog.add("插件", "已导入插件 \(item.plugin.name)（来源 \(item.plugin.origin)，\(SourcesStore.sizeText(item.plugin.size))）")
        }
        return prepared.map(\.plugin)
    }

    nonisolated private static func readFile(_ url: URL,
                                             maxBytes: Int) throws -> Data {
        let scopedSize = (try? url.resourceValues(
            forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard scopedSize <= maxBytes else {
            throw PluginError.message(
                "「\(url.lastPathComponent)」太大了（上限 \(maxBytes / 1_048_576)MB），确认选的是插件本体，不是 IPA/压缩包。")
        }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= maxBytes else {
                throw PluginError.message(
                    "「\(url.lastPathComponent)」太大了（上限 \(maxBytes / 1_048_576)MB）。")
            }
            return data
        } catch let error as PluginError {
            throw error
        } catch {
            throw PluginError.message(
                "读不到「\(url.lastPathComponent)」：\(error.localizedDescription)。把文件先存到文件 App 再选。")
        }
    }

    nonisolated static func safeDylibName(_ name: String) -> String {
        var base = (name as NSString).lastPathComponent
        if !base.lowercased().hasSuffix(".dylib") { base += ".dylib" }
        let illegal = CharacterSet(charactersIn: "/\\:?%*|\"<>")
            .union(.controlCharacters).union(.whitespaces)
        return base.components(separatedBy: illegal).joined(separator: "-")
    }

    /// 从插件库删除（已签记录里引用它的注入配置不会自动改，
    /// 续签时会明确报插件文件缺失）。删文件/落盘失败如实返回，
    /// 不照常删记录（#30）。返回错误文案，nil = 已删。
    @discardableResult
    func remove(_ plugin: InjectedPlugin) -> String? {
        let previousLibrary = library
        library.removeAll { $0.storedFileName == plugin.storedFileName }
        guard persist() else {
            library = previousLibrary
            return "删除失败：插件库未能落盘，「\(plugin.name)」还在库里。重启 App 后重试。"
        }
        let url = Self.fileURL(for: plugin)
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                library = previousLibrary
                _ = persist()
                return "插件文件删不掉（\(error.localizedDescription)），记录保留。检查存储后重试。"
            }
        }
        SharedLog.add("插件", "已删除插件 \(plugin.name)")
        return nil
    }

    /// 备份恢复后把 Plugins/ 目录里的文件登记进库（按文件名对齐）。
    func adoptRestoredFiles() {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: SKDirs.plugins, includingPropertiesForKeys: [.fileSizeKey]))
            ?? []
        for item in items where item.pathExtension.lowercased() == "dylib" {
            let stored = item.lastPathComponent
            if library.contains(where: { $0.storedFileName == stored }) {
                continue
            }
            // 存储名形如 <12位哈希>-<原名>.dylib
            let name = stored.count > 13 && stored[stored.index(
                stored.startIndex, offsetBy: 12)] == "-"
                ? String(stored.dropFirst(13)) : stored
            let size = Int64((try? item.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            library.append(InjectedPlugin(
                name: name, storedFileName: stored,
                origin: "备份恢复", size: size))
        }
        persist()
        objectWillChange.send()
    }
}

// MARK: - deb 解包（ar + tar，支持 gz / xz / lzma / 无压缩）

enum DebExtractor {
    /// 解出上限（#46）：防 gzip 炸弹式构造把内存撑爆
    static let maxTarBytes = 500 * 1_048_576

    static func extractDylibs(from data: Data, debName: String) throws
        -> [(name: String, data: Data, origin: String)] {
        let members = try parseAr(data, debName: debName)
        guard let dataMember = members.first(where: {
            $0.name.hasPrefix("data.tar")
        }) else {
            throw PluginError.message(
                "「\(debName)」里没有 data.tar，这不是标准的 deb 包。")
        }
        let tar: Data
        if dataMember.name.hasSuffix(".gz") {
            tar = try gunzip(dataMember.data, debName: debName)
        } else if dataMember.name.hasSuffix(".xz")
                    || dataMember.name.hasSuffix(".lzma") {
            tar = try unlzma(dataMember.data, debName: debName)
        } else if dataMember.name == "data.tar" {
            tar = dataMember.data
        } else {
            throw PluginError.message(
                "「\(debName)」的 data 压缩格式（\(dataMember.name)）暂不支持（支持 gz/xz/lzma/无压缩，zst/bz2 不行）。换个打包方式的 deb，或先在电脑上解出 dylib 直接导入。")
        }
        let entries = try parseTar(tar, debName: debName)
        // 只取 dylib 本体；DynamicLibraries 下的同名 .plist 是
        // 越狱注入过滤表，本机注入用不上，不带。
        var seen = Set<String>()
        var out: [(String, Data, String)] = []
        for entry in entries
        where entry.path.lowercased().hasSuffix(".dylib")
            && !entry.data.isEmpty {
            let base = (entry.path as NSString).lastPathComponent
            if seen.contains(base) { continue }
            seen.insert(base)
            out.append((base, entry.data, debName))
        }
        guard !out.isEmpty else {
            throw PluginError.message(
                "「\(debName)」里没有找到 .dylib。有些 deb 只有 .framework 或资源文件，这类插件本机注入不了；确认 deb 里带 dylib 再导入。")
        }
        return out
    }

    private struct ArMember { var name: String; var data: Data }

    private static func parseAr(_ data: Data, debName: String) throws
        -> [ArMember] {
        let magic = Data("!<arch>\n".utf8)
        guard data.count > 8, data.prefix(8) == magic else {
            throw PluginError.message(
                "「\(debName)」不是 deb 文件（ar 归档头对不上），可能文件损坏或改了后缀。")
        }
        var members: [ArMember] = []
        var offset = 8
        while offset + 60 <= data.count {
            let header = data.subdata(in: offset..<(offset + 60))
            let nameField = String(decoding: header.prefix(16), as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            let sizeField = String(
                decoding: header.subdata(in: 48..<58), as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            guard let size = Int(sizeField), size >= 0,
                  offset + 60 + size <= data.count else {
                throw PluginError.message(
                    "「\(debName)」的 deb 结构损坏（成员大小读不出来）。")
            }
            var name = nameField
            if name.hasSuffix("/") { name.removeLast() }
            // GNU 长名表 / BSD 长名在本场景（data.tar.*）不会出现，跳过即可
            if name != "//" && !name.hasPrefix("#1/") {
                members.append(ArMember(
                    name: name,
                    data: data.subdata(in: (offset + 60)..<(offset + 60 + size))))
            }
            offset += 60 + size + (size % 2)
        }
        return members
    }

    private struct TarEntry { var path: String; var data: Data }

    private static func parseTar(_ data: Data, debName: String) throws
        -> [TarEntry] {
        var entries: [TarEntry] = []
        var offset = 0
        var longName: String?
        var paxPath: String?
        while offset + 512 <= data.count {
            let header = data.subdata(in: offset..<(offset + 512))
            if header.allSatisfy({ $0 == 0 }) { break }
            func field(_ range: Range<Int>) -> String {
                let bytes = header.subdata(in: range)
                let end = bytes.firstIndex(of: 0) ?? bytes.count
                return String(decoding: bytes.prefix(end), as: UTF8.self)
            }
            var name = field(0..<100)
            let prefix = field(345..<500)
            if !prefix.isEmpty { name = prefix + "/" + name }
            let sizeText = field(124..<136)
                .trimmingCharacters(in: CharacterSet(charactersIn: " \0"))
            // GNU base-256 大文件在本场景不出现；读不出就报错不猜
            guard let size = Int(sizeText, radix: 8), size >= 0,
                  offset + 512 + size <= data.count else {
                throw PluginError.message(
                    "「\(debName)」里的 tar 结构损坏（条目大小读不出来）。")
            }
            let type = header[156]
            let body = data.subdata(in: (offset + 512)..<(offset + 512 + size))
            switch type {
            case UInt8(ascii: "L"):  // GNU 长文件名
                longName = String(decoding: body.prefix(
                    body.firstIndex(of: 0) ?? body.count), as: UTF8.self)
            case UInt8(ascii: "x"):  // pax 扩展头，取 path=
                let text = String(decoding: body, as: UTF8.self)
                for line in text.split(separator: "\n") {
                    if let r = line.range(of: " path=") {
                        paxPath = String(line[r.upperBound...])
                    }
                }
            case UInt8(ascii: "0"), 0:  // 普通文件
                // 只保留 dylib 条目（#46），其余文件不驻内存；
                // 单条目超上限直接拒绝。
                let entryPath = paxPath ?? longName ?? name
                if entryPath.lowercased().hasSuffix(".dylib") {
                    guard size <= PluginStore.maxDylibBytes else {
                        throw PluginError.message(
                            "「\(debName)」里的 \((entryPath as NSString).lastPathComponent) 太大了（上限 100MB），已拒绝导入。")
                    }
                    entries.append(TarEntry(path: entryPath, data: body))
                }
                longName = nil; paxPath = nil
            default:
                longName = nil; paxPath = nil
            }
            offset += 512 + ((size + 511) / 512) * 512
        }
        return entries
    }

    /// gzip 解压：zlib inflateInit2 windowBits=31（gzip 头尾自动处理）。
    private static func gunzip(_ data: Data, debName: String) throws -> Data {
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, 31, ZLIB_VERSION,
                                       Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw PluginError.message("解压「\(debName)」失败（zlib 初始化 \(initStatus)）。")
        }
        defer { inflateEnd(&stream) }
        var out = Data()
        let chunk = 1 << 20
        var status: Int32 = Z_OK
        var overLimit = false
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            stream.next_in = UnsafeMutablePointer<Bytef>(
                mutating: raw.baseAddress?.assumingMemoryBound(to: Bytef.self))
            stream.avail_in = uInt(data.count)
            while status == Z_OK {
                var buffer = [UInt8](repeating: 0, count: chunk)
                let produced: Int = buffer.withUnsafeMutableBytes { buf in
                    stream.next_out = buf.baseAddress?
                        .assumingMemoryBound(to: Bytef.self)
                    stream.avail_out = uInt(chunk)
                    status = inflate(&stream, Z_NO_FLUSH)
                    return chunk - Int(stream.avail_out)
                }
                out.append(contentsOf: buffer.prefix(produced))
                if out.count > Self.maxTarBytes {
                    overLimit = true
                    status = Z_BUF_ERROR
                }
                if produced == 0 && status == Z_OK { status = Z_BUF_ERROR }
            }
        }
        guard !overLimit else {
            throw PluginError.message(
                "「\(debName)」解出后太大了（上限 500MB），已拒绝导入。先在电脑上解出 dylib 直接导入。")
        }
        guard status == Z_STREAM_END else {
            throw PluginError.message(
                "解压「\(debName)」失败（gzip 数据损坏或被截断，zlib \(status)）。")
        }
        return out
    }

    /// xz / lzma 解压：Compression 框架 COMPRESSION_LZMA 流式解。
    private static func unlzma(_ data: Data, debName: String) throws -> Data {
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE,
                                      COMPRESSION_LZMA)
                == COMPRESSION_STATUS_OK else {
            throw PluginError.message("解压「\(debName)」失败（LZMA 初始化）。")
        }
        defer { compression_stream_destroy(&stream) }
        var out = Data()
        let chunk = 1 << 20
        var status = COMPRESSION_STATUS_OK
        var overLimit = false
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            stream.src_ptr = raw.baseAddress?
                .assumingMemoryBound(to: UInt8.self)
                ?? UnsafePointer<UInt8>(bitPattern: 1)!
            stream.src_size = data.count
            while status == COMPRESSION_STATUS_OK {
                var buffer = [UInt8](repeating: 0, count: chunk)
                let produced: Int = buffer.withUnsafeMutableBytes { buf in
                    stream.dst_ptr = buf.baseAddress?
                        .assumingMemoryBound(to: UInt8.self)
                        ?? UnsafeMutablePointer<UInt8>(bitPattern: 1)!
                    stream.dst_size = chunk
                    let flags = stream.src_size == 0
                        ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                    status = compression_stream_process(&stream, flags)
                    return chunk - stream.dst_size
                }
                out.append(contentsOf: buffer.prefix(produced))
                if out.count > Self.maxTarBytes {
                    overLimit = true
                    status = COMPRESSION_STATUS_ERROR
                }
                if produced == 0 && status == COMPRESSION_STATUS_OK {
                    status = COMPRESSION_STATUS_ERROR
                }
            }
        }
        guard !overLimit else {
            throw PluginError.message(
                "「\(debName)」解出后太大了（上限 500MB），已拒绝导入。先在电脑上解出 dylib 直接导入。")
        }
        guard status == COMPRESSION_STATUS_END else {
            throw PluginError.message(
                "解压「\(debName)」失败（xz/lzma 数据损坏，或是 zst 误标）。换个 deb 或先在电脑上解出 dylib 导入。")
        }
        return out
    }
}

// MARK: - Mach-O 校验 / 依赖扫描 / 注入

enum MachOTool {
    private static let cpuArm64: UInt32 = 0x0100_000C
    private static let lcLoadDylib: UInt32 = 0x0C
    private static let lcLoadWeakDylib: UInt32 = 0x18 | 0x8000_0000
    private static let lcReexportDylib: UInt32 = 0x1F
    private static let lcIdDylib: UInt32 = 0x0D
    private static let lcSegment64: UInt32 = 0x19

    struct Slice { var offset: Int; var size: Int; var cpuType: UInt32 }

    static func slices(of data: Data) -> [Slice]? {
        guard data.count >= 8 else { return nil }
        let magicBE = data.u32BE(0)
        if magicBE == 0xCAFE_BABE || magicBE == 0xCAFE_BABF {
            let is64 = magicBE == 0xCAFE_BABF
            let count = Int(data.u32BE(4))
            guard count > 0, count < 32 else { return nil }
            var out: [Slice] = []
            var off = 8
            for _ in 0..<count {
                let entrySize = is64 ? 32 : 20
                guard off + entrySize <= data.count else { return nil }
                let cpu = data.u32BE(off)
                let sliceOff = is64 ? Int(data.u64BE(off + 8))
                                    : Int(data.u32BE(off + 8))
                let sliceSize = is64 ? Int(data.u64BE(off + 16))
                                     : Int(data.u32BE(off + 12))
                guard sliceOff >= 0, sliceSize > 0,
                      sliceOff + sliceSize <= data.count else { return nil }
                out.append(Slice(offset: sliceOff, size: sliceSize,
                                 cpuType: cpu))
                off += entrySize
            }
            return out
        }
        // 瘦 Mach-O（小端 64 位是 iOS 唯一形态）
        guard data.u32LE(0) == 0xFEED_FACF else { return nil }
        return [Slice(offset: 0, size: data.count, cpuType: data.u32LE(4))]
    }

    static func validateDylib(data: Data, name: String) throws {
        guard let slices = slices(of: data) else {
            throw PluginError.message(
                "「\(name)」不是有效的 Mach-O dylib（文件头对不上），可能损坏或不是 iOS 插件。")
        }
        guard slices.contains(where: { $0.cpuType == cpuArm64 }) else {
            throw PluginError.message(
                "「\(name)」里没有 arm64 切片（只有模拟器/旧架构），装到真机也加载不了。换 arm64 版插件。")
        }
        // filetype 必须是 MH_DYLIB(6) 或 MH_BUNDLE(8)
        for slice in slices where slice.cpuType == cpuArm64 {
            let fileType = data.u32LE(slice.offset + 12)
            guard fileType == 6 || fileType == 8 else {
                throw PluginError.message(
                    "「\(name)」不是 dylib 类型（Mach-O filetype=\(fileType)），注入不了。")
            }
        }
    }

    /// 扫描 arm64 切片的依赖，挑出本机大概率缺失的越狱环境库提醒。
    static func dependencyWarnings(data: Data) -> [String]? {
        guard let slices = slices(of: data),
              let slice = slices.first(where: { $0.cpuType == cpuArm64 })
        else { return nil }
        var warnings: [String] = []
        for dep in loadCommands(data: data, slice: slice)
        where [lcLoadDylib, lcLoadWeakDylib, lcReexportDylib]
            .contains(dep.type) {
            let path = dep.name
            if path.hasPrefix("/Library/") || path.hasPrefix("/usr/lib/libsubstrate")
                || path.contains("CydiaSubstrate") || path.contains("ellekit")
                || path.contains("libhooker") || path.contains("TweakInject") {
                warnings.append(
                    "依赖越狱环境库 \(path)，非越狱注入后可能加载失败/闪退（插件需自带依赖或为免越狱版）")
            }
        }
        return warnings.isEmpty ? nil : warnings
    }

    struct LoadCommand {
        var type: UInt32
        var offset: Int   // 在整个文件中的偏移
        var size: Int
        var name: String  // dylib 类命令的路径，其余为空
    }

    static func loadCommands(data: Data, slice: Slice) -> [LoadCommand] {
        let base = slice.offset
        guard base + 32 <= data.count else { return [] }
        let ncmds = Int(data.u32LE(base + 16))
        var out: [LoadCommand] = []
        var off = base + 32
        for _ in 0..<ncmds {
            guard off + 8 <= base + slice.size else { break }
            let type = data.u32LE(off)
            let size = Int(data.u32LE(off + 4))
            guard size >= 8, off + size <= base + slice.size else { break }
            var name = ""
            if [lcLoadDylib, lcLoadWeakDylib, lcReexportDylib, lcIdDylib]
                .contains(type), size > 24 {
                let nameOff = Int(data.u32LE(off + 8))
                if nameOff < size {
                    let start = off + nameOff
                    let end = min(off + size, data.count)
                    let bytes = data.subdata(in: start..<end)
                    let zero = bytes.firstIndex(of: 0) ?? bytes.count
                    name = String(decoding: bytes.prefix(zero), as: UTF8.self)
                }
            }
            out.append(LoadCommand(type: type, offset: off,
                                   size: size, name: name))
            off += size
        }
        return out
    }

    /// 把插件注入已解包的 .app：拷 dylib 进 Frameworks/，
    /// 主程序每个 arm64 切片追加 LC_LOAD_DYLIB（顺序即加载顺序）。
    /// 只读头部、原地 seek+write（#45）：主程序几百 MB 也不整份
    /// 驻内存。主程序头没有空闲空间时明确报错，不硬塞。
    static func inject(_ plugins: [InjectedPlugin], into appURL: URL) throws {
        guard !plugins.isEmpty else { return }
        let fm = FileManager.default
        let plistURL = appURL.appendingPathComponent("Info.plist")
        guard let plistData = try? Data(contentsOf: plistURL),
              let dict = (try? PropertyListSerialization.propertyList(
                  from: plistData, format: nil)) as? [String: Any],
              let rawExecutable = dict["CFBundleExecutable"] as? String,
              !rawExecutable.isEmpty,
              rawExecutable == (rawExecutable as NSString).lastPathComponent
        else {
            throw PluginError.message("注入失败：读不到 App 的主程序名（Info.plist 异常）。")
        }
        let executable = rawExecutable
        let exeURL = appURL.appendingPathComponent(executable)
        guard fm.fileExists(atPath: exeURL.path) else {
            throw PluginError.message("注入失败：找不到主程序文件 \(executable)。")
        }
        // 先校验插件文件都在，缺了在烧 App ID 额度前就拦下；
        // 插件名净化（#39），不拼出 Frameworks 外。
        var loadPaths: [String] = []
        var copies: [(source: URL, name: String)] = []
        for plugin in plugins {
            let url = PluginStore.fileURL(for: plugin)
            guard fm.fileExists(atPath: url.path) else {
                throw PluginError.message(
                    "插件文件「\(plugin.name)」不在本机插件库了（被删或备份没带过来）。去导入页重新添加这个插件再签装。")
            }
            let safeName = PluginStore.safeDylibName(plugin.name)
            copies.append((url, safeName))
            loadPaths.append("@executable_path/Frameworks/\(safeName)")
        }
        // 1) 只读头部规划全部切片的写入（失败还没动任何文件）
        let writes = try planLoadCommandWrites(
            exeURL: exeURL, loadPaths: loadPaths, executable: executable)
        // 2) 拷插件进 Frameworks（同名拒绝；中途失败清掉已拷的）
        let frameworks = appURL.appendingPathComponent(
            "Frameworks", isDirectory: true)
        try fm.createDirectory(at: frameworks, withIntermediateDirectories: true)
        var copied: [URL] = []
        do {
            for copy in copies {
                let dest = frameworks.appendingPathComponent(copy.name)
                if fm.fileExists(atPath: dest.path) {
                    throw PluginError.message(
                        "注入失败：App 的 Frameworks 里已有同名文件 \(copy.name)，覆盖会破坏原 App。把插件改个名再导入。")
                }
                try fm.copyItem(at: copy.source, to: dest)
                copied.append(dest)
            }
        } catch {
            for url in copied { try? fm.removeItem(at: url) }
            throw error
        }
        // 3) 原地写头部（seek+write 几 KB，不整包重写）
        do {
            let handle = try FileHandle(forUpdating: exeURL)
            defer { try? handle.close() }
            for write in writes {
                try handle.seek(toOffset: UInt64(write.offset))
                try handle.write(contentsOf: write.data)
            }
            try handle.synchronize()
        } catch {
            throw PluginError.message(
                "注入失败：主程序头部写入失败（\(error.localizedDescription)）。这个包可能已损坏，重新导入原 IPA 再签装。")
        }
        SharedLog.add("插件",
            "已注入 \(plugins.count) 个插件（顺序：\(copies.map(\.name).joined(separator: " → "))），签名时整体重签")
    }

    /// 读主程序头部（fat 头 + 每切片 mach_header+load commands，
    /// 上限几 MB）规划写入点；不读主程序本体。
    private static func planLoadCommandWrites(
        exeURL: URL, loadPaths: [String], executable: String)
        throws -> [(offset: Int, data: Data)] {
        let fileSize = Int64((try exeURL.resourceValues(
            forKeys: [.fileSizeKey])).fileSize ?? 0)
        guard fileSize > 32 else {
            throw PluginError.message(
                "注入失败：主程序不是 arm64 Mach-O（可能是加密包或损坏包），先确认 IPA 是解密包。")
        }
        let handle = try FileHandle(forReadingFrom: exeURL)
        defer { try? handle.close() }
        func readRegion(_ offset: Int, _ length: Int) throws -> Data {
            try handle.seek(toOffset: UInt64(offset))
            var data = Data()
            while data.count < length {
                let part = handle.readData(
                    ofLength: min(1 << 20, length - data.count))
                if part.isEmpty { break }
                data.append(part)
            }
            guard data.count == length else {
                throw PluginError.message(
                    "注入失败：主程序头部读不完整（文件可能损坏）。")
            }
            return data
        }
        let prefix = try readRegion(0, Int(min(fileSize, 4096)))
        let slices = try headerSlices(prefix: prefix, fileSize: fileSize)
        guard slices.contains(where: { $0.cpuType == cpuArm64 }) else {
            throw PluginError.message(
                "注入失败：主程序不是 arm64 Mach-O（可能是加密包或损坏包），先确认 IPA 是解密包。")
        }
        var writes: [(offset: Int, data: Data)] = []
        for slice in slices where slice.cpuType == cpuArm64 {
            let header = try readRegion(slice.offset, 32)
            guard header.u32LE(0) == 0xFEED_FACF else {
                throw PluginError.message(
                    "注入失败：主程序切片头异常（可能是加密包或损坏包）。")
            }
            let ncmds = Int(header.u32LE(16))
            let sizeofcmds = Int(header.u32LE(20))
            guard ncmds >= 0, ncmds <= 512,
                  sizeofcmds >= 0, sizeofcmds <= 4 * 1_048_576,
                  32 + sizeofcmds <= slice.size else {
                throw PluginError.message(
                    "注入失败：主程序头部结构异常（load commands 过大），拒绝注入。")
            }
            let local = header + (try readRegion(
                slice.offset + 32, sizeofcmds))
            let localSlice = Slice(offset: 0, size: local.count,
                                   cpuType: slice.cpuType)
            writes += try planSliceWrites(
                local: local, slice: localSlice, base: slice.offset,
                ncmds: ncmds, sizeofcmds: sizeofcmds,
                sliceSize: slice.size, paths: loadPaths,
                executable: executable)
        }
        return writes
    }

    /// 从文件头前缀解析切片表（按真实文件大小校验，不要求
    /// 前缀包含整个切片）。
    private static func headerSlices(prefix: Data, fileSize: Int64)
        throws -> [Slice] {
        let magicBE = prefix.u32BE(0)
        if magicBE == 0xCAFE_BABE || magicBE == 0xCAFE_BABF {
            let is64 = magicBE == 0xCAFE_BABF
            let count = Int(prefix.u32BE(4))
            guard count > 0, count < 32,
                  8 + count * (is64 ? 32 : 20) <= prefix.count else {
                throw PluginError.message("注入失败：主程序 fat 头异常。")
            }
            var out: [Slice] = []
            var off = 8
            for _ in 0..<count {
                let entrySize = is64 ? 32 : 20
                let cpu = prefix.u32BE(off)
                let sliceOff = is64 ? Int(prefix.u64BE(off + 8))
                                    : Int(prefix.u32BE(off + 8))
                let sliceSize = is64 ? Int(prefix.u64BE(off + 16))
                                     : Int(prefix.u32BE(off + 12))
                guard sliceOff >= 0, sliceSize > 0,
                      Int64(sliceOff) + Int64(sliceSize) <= fileSize else {
                    throw PluginError.message(
                        "注入失败：主程序切片范围异常（文件可能损坏）。")
                }
                out.append(Slice(offset: sliceOff, size: sliceSize,
                                 cpuType: cpu))
                off += entrySize
            }
            return out
        }
        guard prefix.u32LE(0) == 0xFEED_FACF else {
            throw PluginError.message(
                "注入失败：主程序不是 arm64 Mach-O（可能是加密包或损坏包），先确认 IPA 是解密包。")
        }
        return [Slice(offset: 0, size: Int(fileSize),
                      cpuType: prefix.u32LE(4))]
    }

    private static func planSliceWrites(
        local: Data, slice: Slice, base: Int, ncmds: Int,
        sizeofcmds: Int, sliceSize: Int, paths: [String],
        executable: String) throws -> [(offset: Int, data: Data)] {
        let existing = loadCommands(data: local, slice: slice)
        let existingNames = Set(existing.map(\.name))
        let newPaths = paths.filter { !existingNames.contains($0) }
        guard !newPaths.isEmpty else { return [] }
        func cmdSize(_ path: String) -> Int {
            let raw = 24 + path.utf8.count + 1
            return (raw + 7) / 8 * 8
        }
        let needed = newPaths.reduce(0) { $0 + cmdSize($1) }
        var firstData = sliceSize
        for cmd in existing where cmd.type == lcSegment64 {
            let nsects = Int(local.u32LE(cmd.offset + 64))
            for i in 0..<nsects {
                let sect = cmd.offset + 72 + i * 80
                guard sect + 80 <= local.count else { break }
                let sectOffset = Int(local.u32LE(sect + 48))
                let sectSize = Int(local.u64LE(sect + 40))
                if sectOffset > 0, sectSize > 0 {
                    firstData = min(firstData, sectOffset)
                }
            }
        }
        let cmdsEnd = 32 + sizeofcmds
        let slack = firstData - cmdsEnd
        guard slack >= needed else {
            throw PluginError.message(
                "注入失败：主程序 \(executable) 头部没有足够空闲空间加加载命令（需要 \(needed) 字节、只有 \(max(slack, 0)) 字节）。这个 App 注入不了，换个包或减少插件数量再试。")
        }
        var writes: [(offset: Int, data: Data)] = []
        var writeOff = cmdsEnd
        for path in newPaths {
            let size = cmdSize(path)
            var cmd = Data(count: size)
            cmd.putU32LE(lcLoadDylib, at: 0)
            cmd.putU32LE(UInt32(size), at: 4)
            cmd.putU32LE(24, at: 8)
            cmd.putU32LE(2, at: 12)
            cmd.putU32LE(0, at: 16)
            cmd.putU32LE(0, at: 20)
            cmd.replaceSubrange(24..<(24 + path.utf8.count),
                                with: Data(path.utf8))
            writes.append((base + writeOff, cmd))
            writeOff += size
        }
        var ncmdsData = Data(count: 4)
        ncmdsData.putU32LE(UInt32(ncmds + newPaths.count), at: 0)
        writes.append((base + 16, ncmdsData))
        var sizeData = Data(count: 4)
        sizeData.putU32LE(UInt32(sizeofcmds + needed), at: 0)
        writes.append((base + 20, sizeData))
        return writes
    }
}

private extension Data {
    func u32LE(_ offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return UInt32(self[offset]) | UInt32(self[offset + 1]) << 8
            | UInt32(self[offset + 2]) << 16 | UInt32(self[offset + 3]) << 24
    }
    func u32BE(_ offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return UInt32(self[offset]) << 24 | UInt32(self[offset + 1]) << 16
            | UInt32(self[offset + 2]) << 8 | UInt32(self[offset + 3])
    }
    func u64LE(_ offset: Int) -> UInt64 {
        UInt64(u32LE(offset)) | UInt64(u32LE(offset + 4)) << 32
    }
    func u64BE(_ offset: Int) -> UInt64 {
        UInt64(u32BE(offset)) << 32 | UInt64(u32BE(offset + 4))
    }
    mutating func putU32LE(_ value: UInt32, at offset: Int) {
        self[offset] = UInt8(value & 0xFF)
        self[offset + 1] = UInt8((value >> 8) & 0xFF)
        self[offset + 2] = UInt8((value >> 16) & 0xFF)
        self[offset + 3] = UInt8((value >> 24) & 0xFF)
    }
}

// MARK: - 注入编辑器（导入页 / 软件源定制共用）

struct PluginEditorView: View {
    @Binding var plugins: [InjectedPlugin]
    @ObservedObject private var store = PluginStore.shared
    @State private var showPicker = false
    @State private var errorText: String?
    @State private var showLibrary = false

    var body: some View {
        Group {
            if plugins.isEmpty {
                Text("未注入插件。添加你自备的 .dylib / .deb，签装时注入主程序并整体重签；续签自动复用。续签管家不内置任何插件。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(Array(plugins.enumerated()), id: \.element.id) { index, plugin in
                HStack(alignment: .top, spacing: 10) {
                    Text("\(index + 1)")
                        .font(.caption.bold())
                        .foregroundStyle(SKPalette.onPrimary)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(SKPalette.primaryFill))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(plugin.name).font(.subheadline)
                            .lineLimit(1).truncationMode(.middle)
                        Text("\(plugin.origin) · \(SourcesStore.sizeText(plugin.size))")
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        ForEach(plugin.warnings ?? [], id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(SKPalette.warning)
                        }
                        HStack(spacing: 14) {
                            Button("上移") { move(index, by: -1) }
                                .disabled(index == 0)
                            Button("下移") { move(index, by: 1) }
                                .disabled(index == plugins.count - 1)
                            Button("移除注入", role: .destructive) {
                                plugins.remove(at: index)
                            }
                        }
                        .font(.caption)
                        .buttonStyle(SKSmallButtonStyle())
                    }
                }
                .padding(.vertical, 2)
            }
            Button { showPicker = true } label: {
                Label(store.importing ? "正在导入插件…" : "添加插件（.dylib / .deb）",
                      systemImage: "puzzlepiece.extension")
            }
            .disabled(store.importing)
            if !store.library.isEmpty {
                Button { showLibrary = true } label: {
                    Label("从插件库添加（\(store.library.count) 个）",
                          systemImage: "books.vertical")
                }
            }
            Text("顺序即加载顺序（1 最先加载）。新插件加到最前还是最后由设置「签名与导入偏好 → 新插件默认置顶」决定。注入后 App 闪退多半是插件不兼容当前 App/系统版本，移除注入重签即可恢复。")
                .font(.footnote).foregroundStyle(.secondary)
            if let errorText {
                Text(errorText).font(.footnote)
                    .foregroundStyle(errorText.hasPrefix("正在")
                                     ? .secondary : SKPalette.critical)
            }
        }
        .sheet(isPresented: $showPicker) {
            PluginDocumentPicker { urls in
                showPicker = false
                add(urls: urls)
            } onCancel: { showPicker = false }
            .ignoresSafeArea()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .skAppLockDismissSheets)) { _ in
            showPicker = false; showLibrary = false
        }
        .sheet(isPresented: $showLibrary) {
            NavigationStack {
                List {
                    ForEach(store.library) { plugin in
                        Button {
                            insert([plugin])
                            showLibrary = false
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(plugin.name)
                                Text("\(plugin.origin) · \(SourcesStore.sizeText(plugin.size))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .disabled(plugins.contains {
                            $0.storedFileName == plugin.storedFileName
                        })
                    }
                }
                .navigationTitle("插件库")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showLibrary = false }
                    }
                }
            }
        }
    }

    private func move(_ index: Int, by delta: Int) {
        let target = index + delta
        guard plugins.indices.contains(target) else { return }
        plugins.swapAt(index, target)
    }

    private func add(urls: [URL]) {
        errorText = "正在导入插件…"
        Task {
            do {
                let added = try await store.importFiles(urls)
                errorText = nil
                insert(added)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    /// 新插件默认置顶偏好真实生效：开=插到加载顺序最前，关=加到最后。
    private func insert(_ newPlugins: [InjectedPlugin]) {
        let fresh = newPlugins.filter { candidate in
            !plugins.contains { $0.storedFileName == candidate.storedFileName }
        }
        guard !fresh.isEmpty else {
            errorText = "这些插件已经在注入列表里了。"
            return
        }
        if SignPrefs.newPluginOnTop {
            plugins.insert(contentsOf: fresh, at: 0)
        } else {
            plugins.append(contentsOf: fresh)
        }
    }
}

/// 插件库管理页（设置 → 文件与传输）：查看/删除本机存的插件文件。
struct PluginLibraryView: View {
    @ObservedObject private var store = PluginStore.shared
    @State private var showPicker = false
    @State private var errorText: String?

    var body: some View {
        List {
            Section {
                if store.library.isEmpty {
                    EmptyGuide(icon: "puzzlepiece.extension",
                               title: "插件库是空的",
                               detail: "在导入页给某个 App 添加插件时会自动存进这里，之后其它 App 也能从库里选。只存你自备的 .dylib / .deb，续签管家不内置插件。")
                }
                ForEach(store.library) { plugin in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(plugin.name).lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(plugin.origin) · \(SourcesStore.sizeText(plugin.size))")
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        ForEach(plugin.warnings ?? [], id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundStyle(SKPalette.warning)
                        }
                    }
                    .swipeActions {
                        Button("删除", role: .destructive) {
                            errorText = store.remove(plugin)
                        }
                    }
                }
                Button { showPicker = true } label: {
                    Label(store.importing ? "正在导入插件…" : "导入插件到库（.dylib / .deb）",
                          systemImage: "square.and.arrow.down")
                }
                .disabled(store.importing)
                if let errorText {
                    Text(errorText).font(.footnote)
                        .foregroundStyle(errorText.hasPrefix("已导入")
                                         || errorText.hasPrefix("正在")
                                         ? .secondary : SKPalette.critical)
                }
            } footer: {
                Text("删除库里的插件后，引用它的已签 App 续签时会明确报插件缺失，重新添加即可。被已签记录引用的插件随备份带走；未被引用的库内插件不进备份。")
            }
        }
        .skListStyle()
        .navigationTitle("插件库")
        .sheet(isPresented: $showPicker) {
            PluginDocumentPicker { urls in
                showPicker = false
                errorText = "正在导入插件…"
                Task {
                    do {
                        let added = try await store.importFiles(urls)
                        errorText = "已导入 \(added.count) 个插件到库。"
                    } catch {
                        errorText = error.localizedDescription
                    }
                }
            } onCancel: { showPicker = false }
            .ignoresSafeArea()
        }
    }
}

struct PluginDocumentPicker: UIViewControllerRepresentable {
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
        private let parent: PluginDocumentPicker
        init(_ parent: PluginDocumentPicker) { self.parent = parent }
        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            if urls.isEmpty { parent.onCancel() } else { parent.onPick(urls) }
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onCancel()
        }
    }
}
