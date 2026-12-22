//
//  Constants.swift
//  AnisetteKit
//
//  Created by Magesh K on 07/09/26.
//  Copyright © 2026 Magesh K. All rights reserved.
//

import Foundation

public enum AnisetteConstants {
    // SignKeeper 修改（2026-12-17）：ADI 库来自 Android 版 Apple Music，
    // 苹果自 2026-10 起校验 X-Mme-Client-Info 平台与 anisette 来源一致：
    // 自称 Mac 的 provisioning finish 被 401 ec=-29003 environment mismatch
    // 拒（真机实证，换 Mac 型号组合无效）。provisioning 与 GrandSlam 登录
    // 必须自称 Android；apptokens（Xcode token）与开发者门户请求反过来
    // 必须自称 Mac，否则 -80046。见 blog.illixion.com 2026-10 两篇实测。
    public static let defaultClientInfo     = "<Pixel 8><Android; 14; UQ1A.240205.004><com.apple.AuthKit/1 (com.apple.android.music/4.9.6)>"
    /// apptokens / 开发者门户阶段的 Mac 自称（与 Android 登录分段使用）。
    public static let macClientInfo         = "<Mac14,15> <Mac OS X;27.0.1;26A434> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    /// 与 macClientInfo 成对的 UA（Apparition 实证组合，SideStore#1745）。
    public static let macUserAgent          = "akd/1.0 CFNetwork/3896.100.1.1.1 Darwin/27.0.0"
    public static let defaultUserAgent      = "akd/1.0 CFNetwork/808.1.4"
    public static let defaultRoutingInfo    = "17106176"    // 0x01050500 default US routing code 
    public static let defaultLocalUserID    = "0000000000000000000000000000000000000000000000000000000000000001"
    public static let defaultSerialNumber   = "0"
    public static let defaultLocale         = "en_US"
    public static let defaultTimeZone       = "UTC"
    public static let posixLocaleIdentifier = "en_US_POSIX"
    public static let iso8601DateFormat     = "yyyy-MM-dd'T'HH:mm:ss'Z'"

    public enum URLs {
        public static let grandSlamLookup = URL(string: "https://gsa.apple.com/grandslam/GsService2/lookup")!
    }

    public enum Headers {
        // GrandSlam 两台服务器对 Content-Type 互斥封禁（gsd 拒 text/x-xml-plist、
        // gsa 拒 application/x-xml-plist），只有 text/xml 两边都通（2026-10-30
        // 实测；2026-12-17 本机复现：Android 自称时 SPIM 走 gsd，
        // text/x-xml-plist 得 403 HTML，text/xml 得 200）。
        public static let contentTypePlist = "text/xml"
        public static let acceptAll        = "*/*"
        public static let contentType      = "Content-Type"
        public static let accept           = "Accept"
        public static let userAgent        = "User-Agent"
        public static let clientInfo       = "X-Mme-Client-Info"
        public static let deviceID         = "X-Mme-Device-Id"
        public static let localUserID      = "X-Apple-I-MD-LU"
        public static let routingInfo      = "X-Apple-I-MD-RINFO"
        public static let oneTimePassword  = "X-Apple-I-MD"
        public static let machineID        = "X-Apple-I-MD-M"
        public static let serialNumber     = "X-Apple-I-SRL-NO"
        public static let clientTime       = "X-Apple-I-Client-Time"
        public static let locale           = "X-Apple-Locale"
        public static let timeZone         = "X-Apple-I-TimeZone"
    }

    public enum Files {
        public static let adiPb = "adi.pb"
        public static let rinfo = "rinfo"
    }

    public enum Libraries {
        public static let requiredNames = [
            "libstoreservicescore.so",
            "libCoreADI.so"
        ]
    }
}