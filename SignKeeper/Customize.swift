// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import ImageIO
import UIKit

/// 改包定制选项（自有设计）：改名 / Bundle ID / 版本 / 图标 /
/// 扩展勾选 / 文件共享。签装与续签（副本）共用，落盘随记录保存，
/// 续签时自动复用同一套定制，不用每次重填。
struct CustomizeOptions: Codable, Equatable {
    var customName: String = ""
    var customBundleID: String = ""
    var customVersion: String = ""
    var customBuild: String = ""
    /// nil = 保留全部扩展；非 nil = 只保留集合里的扩展 Bundle ID
    var keepExtensionIDs: [String]? = nil
    var fileSharing: Bool? = nil
    /// 图标 PNG 数据（相册选图后压缩存），nil = 不换
    var iconPNG: Data? = nil
    // 以下为可选字段（旧记录 JSON 无这些键也能解码）
    /// 防关联标识保护：签新包时 Bundle ID 加随机后缀，与原版隔离
    var antiAssociation: Bool? = nil
    /// 移除机型限制：删 UISupportedDevices
    var removeDeviceLimit: Bool? = nil
    /// 移除 Watch 伴侣包：删 Watch 目录
    var removeWatch: Bool? = nil
    /// 移除应用跳转：删 CFBundleURLTypes 与 LSApplicationQueriesSchemes
    var removeURLSchemes: Bool? = nil
    /// 修复白色图标：loose 图标透明底填白重写
    var fixWhiteIcon: Bool? = nil
    /// 修复深色图标：loose 图标透明底填深色重写
    var fixDarkIcon: Bool? = nil
    /// 游戏模式：写 GCSupportsGameMode
    var gameMode: Bool? = nil
    /// 注入插件（用户自备 dylib/deb，顺序即加载顺序）；旧记录无此键
    var injectPlugins: [InjectedPlugin]? = nil
    /// 标记需要 JIT（模拟器等）：首页徽标 + 启动前提示
    var needsJIT: Bool? = nil

    var isEmpty: Bool {
        customName.isEmpty && customBundleID.isEmpty && customVersion.isEmpty
            && customBuild.isEmpty && keepExtensionIDs == nil
            && fileSharing == nil && iconPNG == nil
            && antiAssociation != true && removeDeviceLimit != true
            && removeWatch != true && removeURLSchemes != true
            && fixWhiteIcon != true && fixDarkIcon != true
            && gameMode != true
            && (injectPlugins?.isEmpty ?? true) && needsJIT != true
    }

    var summary: String {
        var parts: [String] = []
        if !customName.isEmpty { parts.append("改名「\(customName)」") }
        if !customBundleID.isEmpty { parts.append("ID \(customBundleID)") }
        if !customVersion.isEmpty { parts.append("版本 \(customVersion)") }
        if keepExtensionIDs != nil { parts.append("扩展保留 \(keepExtensionIDs!.count) 个") }
        if iconPNG != nil { parts.append("换图标") }
        if antiAssociation == true { parts.append("防关联标识") }
        if fileSharing == true { parts.append("文件共享") }
        if removeDeviceLimit == true { parts.append("移除机型限制") }
        if removeWatch == true { parts.append("移除 Watch 包") }
        if removeURLSchemes == true { parts.append("移除应用跳转") }
        if fixWhiteIcon == true { parts.append("修复白色图标") }
        if fixDarkIcon == true { parts.append("修复深色图标") }
        if gameMode == true { parts.append("游戏模式") }
        if let plugins = injectPlugins, !plugins.isEmpty {
            parts.append("注入 \(plugins.count) 个插件")
        }
        if needsJIT == true { parts.append("需要 JIT") }
        return parts.isEmpty ? "未定制" : parts.joined(separator: " · ")
    }
}

enum CustomizeEngine {
    /// 把定制写进已解包的 .app（签名之前调用）。
    /// Bundle ID 本身不在这里改（要与描述文件申请联动，由
    /// SignInstallManager 的 rewriteBundleIDs 统一改主+扩展）。
    static func apply(_ options: CustomizeOptions, to appURL: URL) throws {
        let plistURL = appURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              var dict = (try? PropertyListSerialization.propertyList(
                  from: data, format: nil)) as? [String: Any] else {
            throw InstallFlowError.message("改包失败：读不到 App 的 Info.plist。")
        }
        if !options.customName.isEmpty {
            dict["CFBundleDisplayName"] = options.customName
            dict["CFBundleName"] = options.customName
        }
        if !options.customVersion.isEmpty {
            dict["CFBundleShortVersionString"] = options.customVersion
        }
        if !options.customBuild.isEmpty {
            dict["CFBundleVersion"] = options.customBuild
        }
        if let sharing = options.fileSharing {
            dict["UIFileSharingEnabled"] = sharing
            dict["LSSupportsOpeningDocumentsInPlace"] = sharing
        }
        if options.removeDeviceLimit == true {
            dict.removeValue(forKey: "UISupportedDevices")
            SharedLog.add("改包", "已移除机型限制（UISupportedDevices）")
        }
        if options.removeURLSchemes == true {
            dict.removeValue(forKey: "CFBundleURLTypes")
            dict.removeValue(forKey: "LSApplicationQueriesSchemes")
            SharedLog.add("改包", "已移除应用跳转（URL Scheme 注册与查询白名单）")
        }
        if options.gameMode == true {
            dict["GCSupportsGameMode"] = true
        }
        var failures: [String] = []
        if options.removeWatch == true {
            let watch = appURL.appendingPathComponent("Watch", isDirectory: true)
            if FileManager.default.fileExists(atPath: watch.path) {
                do {
                    try FileManager.default.removeItem(at: watch)
                    SharedLog.add("改包", "已移除 Watch 伴侣包")
                } catch {
                    failures.append("移除 Watch 伴侣包失败（\(error.localizedDescription)）")
                }
            }
            dict.removeValue(forKey: "WKCompanionAppBundleIdentifier")
        }
        if options.fixWhiteIcon == true {
            failures += fixLooseIcons(appURL: appURL, background: .white,
                                      label: "白色")
        }
        if options.fixDarkIcon == true {
            failures += fixLooseIcons(
                appURL: appURL,
                background: UIColor(white: 0.08, alpha: 1), label: "深色")
        }
        if let iconPNG = options.iconPNG {
            try applyIcon(iconPNG, appURL: appURL, dict: &dict)
        }
        let out = try PropertyListSerialization.data(
            fromPropertyList: dict, format: .binary, options: 0)
        try out.write(to: plistURL)
        // 删除/写失败不吞（#8）：汇总未生效项抛错，签装在烧额度前停下，
        // 不报假成功。Info.plist 已写回，其余定制已生效，重试即可。
        if !failures.isEmpty {
            throw InstallFlowError.message(
                "改包定制有未生效项：\(failures.joined(separator: "；"))。其余定制已写入，检查包内容后重试签装。")
        }
    }

    /// 换图标：生成各尺寸 PNG 写进包根目录并指向 CFBundleIcons。
    /// Assets.car 里的图标不改（系统优先读 CFBundleIcons 指向的
    /// loose PNG 时以它为准；个别 App 只认 Assets.car，换了没
    /// 生效属已知边界，UI 已注明）。
    private static func applyIcon(_ png: Data, appURL: URL,
                                  dict: inout [String: Any]) throws {
        guard let image = UIImage(data: png) else {
            throw InstallFlowError.message("改包失败：图标图片读不出来，换一张 PNG/JPG 再试。")
        }
        let sizes: [(String, CGFloat)] = [
            ("SKIcon60x60@2x", 120), ("SKIcon60x60@3x", 180),
            ("SKIcon76x76@2x", 152), ("SKIcon83.5x83.5@2x", 167),
            ("SKIcon1024", 1024),
        ]
        for (name, px) in sizes {
            let renderer = UIGraphicsImageRenderer(
                size: CGSize(width: px, height: px))
            let resized = renderer.image { _ in
                image.draw(in: CGRect(x: 0, y: 0, width: px, height: px))
            }
            guard let data = resized.pngData() else {
                throw InstallFlowError.message(
                    "改包失败：图标 \(name) 生成失败，换一张图片再试。")
            }
            try data.write(to: appURL.appendingPathComponent("\(name).png"))
        }
        let iconDict: [String: Any] = [
            "CFBundlePrimaryIcon": [
                "CFBundleIconFiles": ["SKIcon60x60", "SKIcon76x76", "SKIcon83.5x83.5"],
                "CFBundleIconName": "SKIcon",
                "UIPrerenderedIcon": false,
            ],
        ]
        dict["CFBundleIcons"] = iconDict
        dict["CFBundleIcons~ipad"] = iconDict
    }

    /// 按勾选移除扩展（PlugIns/*.appex），返回实际保留的扩展信息。
    /// 关扩展能省 App ID 配额；被关的扩展功能（小组件/分享等）会没。
    @discardableResult
    static func filterExtensions(_ options: CustomizeOptions, appURL: URL,
                                 extensions: [IPAExtensionInfo]) -> [IPAExtensionInfo] {
        guard let keep = options.keepExtensionIDs else { return extensions }
        let keepSet = Set(keep)
        let plugIns = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        let items = (try? FileManager.default.contentsOfDirectory(
            at: plugIns, includingPropertiesForKeys: nil)) ?? []
        var actuallyKept: [IPAExtensionInfo] = []
        for item in items where item.pathExtension == "appex" {
            let plist = item.appendingPathComponent("Info.plist")
            let bid = (try? Data(contentsOf: plist)).flatMap {
                ((try? PropertyListSerialization.propertyList(from: $0, format: nil))
                    as? [String: Any])?["CFBundleIdentifier"] as? String
            } ?? ""
            if !keepSet.contains(bid) {
                do {
                    try FileManager.default.removeItem(at: item)
                    SharedLog.add("改包", "已移除扩展 \(item.lastPathComponent)（\(bid)）")
                } catch {
                    // 删失败不吞（#8）：如实记日志并把该扩展算回保留，
                    // 调用方按实际保留申请 App ID，不与包内容不一致。
                    SharedLog.add("改包",
                        "移除扩展 \(item.lastPathComponent) 失败（\(error.localizedDescription)），该扩展仍在包内、按保留处理")
                    if let info = extensions.first(where: {
                        $0.bundleID == bid
                    }) {
                        actuallyKept.append(info)
                    }
                }
            }
        }
        for info in extensions where keepSet.contains(info.bundleID)
            && !actuallyKept.contains(where: { $0.bundleID == info.bundleID }) {
            actuallyKept.append(info)
        }
        return actuallyKept
    }

    static func validBundleID(_ s: String) -> Bool {
        let parts = s.split(separator: ".")
        guard parts.count >= 2 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy {
                $0.isLetter || $0.isNumber || $0 == "-"
            }
        }
    }
}

extension CustomizeEngine {
    /// 图标修复：把包根目录 loose 图标 PNG 的透明底填成指定底色重写，
    /// 解决透明图标在桌面显示成白块/黑块。只有 Assets.car 图标的包
    /// 没有 loose PNG，此项无效果（日志如实记）。
    /// 返回未生效项说明（空 = 全部生效或无 loose 图标无效果）。
    @discardableResult
    static func fixLooseIcons(appURL: URL, background: UIColor,
                              label: String) -> [String] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(
            at: appURL, includingPropertiesForKeys: nil)) ?? []
        var fixed = 0
        var failures: [String] = []
        for item in items where item.pathExtension.lowercased() == "png" {
            let name = item.lastPathComponent.lowercased()
            guard name.contains("icon") || name.contains("appicon") else { continue }
            guard let data = try? Data(contentsOf: item),
                  let image = UIImage(data: data) else {
                failures.append("修复\(label)图标：\(item.lastPathComponent) 读不出来")
                continue
            }
            let size = image.size
            let renderer = UIGraphicsImageRenderer(size: size)
            let flattened = renderer.image { ctx in
                background.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            guard let out = flattened.pngData() else {
                failures.append("修复\(label)图标：\(item.lastPathComponent) 生成失败")
                continue
            }
            do {
                try out.write(to: item)
                fixed += 1
            } catch {
                failures.append(
                    "修复\(label)图标：\(item.lastPathComponent) 写回失败（\(error.localizedDescription)）")
            }
        }
        SharedLog.add("改包", fixed > 0
            ? "已修复\(label)图标 \(fixed) 张（透明底填色）"
            : failures.isEmpty
                ? "修复\(label)图标：包内没有 loose 图标 PNG（只有 Assets.car），无效果"
                : "修复\(label)图标未生效：\(failures.joined(separator: "；"))")
        return failures
    }

    /// 换图标选图后缩到 1024 并转 PNG（#47）：用 ImageIO 降采样
    /// 解码，高像素原图不整图驻内存、PNG 不再几十 MB 进记录/备份。
    /// 调用方放后台执行。失败返回 nil。
    static func resizedIconPNG(from data: Data,
                               maxPixel: Int = 1024) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(
                  source, 0, options as CFDictionary) else {
            // 降采样失败时退回整图解码（小图/特殊格式），仍缩到上限
            guard let image = UIImage(data: data) else { return nil }
            let scale = min(1, CGFloat(maxPixel)
                            / max(image.size.width, image.size.height))
            if scale >= 1 { return image.pngData() }
            let size = CGSize(width: image.size.width * scale,
                              height: image.size.height * scale)
            return UIGraphicsImageRenderer(size: size).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }.pngData()
        }
        return UIImage(cgImage: cgImage).pngData()
    }
}
