// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import SwiftUI
import UIKit

/// 这里只放主 App 自己的常量。
/// 回环通道靠回环工具（QX/LocalDevVPN/小火箭等）。主 App 连 10.7.0.1 的流量被路由进通道、
/// 反射回本机设备服务——主 App 自己不需要隧道权限。
enum TunnelConstants {
    static let peerAddress = "10.7.0.1"
    static let remotePairingPort: UInt16 = 49152
    static let lockdowndPort: UInt16 = 62078
}

/// 日志桥：复用 SharedLog 调用点，落到主 App 自己的日志页。
enum SharedLog {
    static func add(_ source: String, _ message: String) {
        ProbeLog.shared.add(source, message)
    }
}

struct ShareItem: Identifiable {
    var url: URL
    var id: String { url.absoluteString }
}

/// 系统分享面板（导出已签 IPA 用）。
struct ShareSheet: UIViewControllerRepresentable {
    var items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
