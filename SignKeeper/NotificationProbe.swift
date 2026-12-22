// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import UserNotifications

/// 本地通知探针：权限请求 + 定时测试通知。正式版到期前 24 小时 / 2 小时提醒也走这条路。
enum NotificationProbe {
    static func requestAuthorization(completion: @escaping (Bool, String) -> Void) {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
                DispatchQueue.main.async {
                    if let error {
                        ProbeLog.shared.add("通知", "请求权限失败：\(error.localizedDescription)")
                        completion(false, "请求失败：\(error.localizedDescription)")
                    } else {
                        ProbeLog.shared.add("通知", granted ? "通知权限已授予" : "用户拒绝了通知权限")
                        completion(granted, granted ? "已授予" : "已拒绝（可在系统设置里改）")
                    }
                }
            }
    }

    static func authorizationStatus(completion: @escaping (String) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let text: String
            switch settings.authorizationStatus {
            case .authorized: text = "已授权"
            case .denied: text = "已拒绝"
            case .notDetermined: text = "未请求"
            case .provisional: text = "临时授权"
            case .ephemeral: text = "临时（App Clip）"
            @unknown default: text = "未知"
            }
            DispatchQueue.main.async { completion(text) }
        }
    }

    /// after 秒后发一条本地通知；返回是否成功排进通知中心。
    static func schedule(id: String, title: String, body: String, after seconds: TimeInterval,
                         logCategory: String = "通知") {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, seconds), repeats: false)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                ProbeLog.shared.add(logCategory, "通知排队失败（\(title)）：\(error.localizedDescription)")
            } else {
                ProbeLog.shared.add(logCategory, "已排队通知「\(title)」，\(Int(seconds)) 秒后送达")
            }
        }
    }
}

// MARK: - 到期提醒梯度（0.3.2）

/// 每个已签 App 按到期时间预排本地通知：提前天数（设置 1/2/3 天，
/// 默认 3）主提醒 + 24/12/3h 梯度。续签成功/改设置后 cancel + 重排。
/// 通知由系统投递，App 没拿到后台机会也能提醒（GPT 6.3 建议）。
enum ExpiryReminders {
    /// 全部可能排过的提前小时数（取消时一并清，改设置不留旧提醒）。
    private static let allHours: [Double] = [72, 48, 24, 12, 3]

    /// 按设置「提前天数」生成的梯度：主提醒在提前天数处，
    /// 之后 24/12/3 小时加密。只发本地通知提醒，不自动签装。
    private static var ladder: [(hours: Double, label: String)] {
        let days = SKPrefs.remindDays
        var steps: [(Double, String)] = [(Double(days) * 24,
                                           "\(days) 天后到期，请提前续签")]
        if days > 1 { steps.append((24, "明天到期，请一键续签")) }
        steps.append((12, "12 小时后到期"))
        steps.append((3, "3 小时后到期，最后提醒"))
        return steps
    }

    private static func ids(bundleID: String) -> [String] {
        allHours.map { "expiry.\(bundleID).\($0)h" }
    }

    static func rescheduleAll(records: [SignedAppRecord]) {
        for record in records { reschedule(record: record) }
    }

    static func reschedule(record: SignedAppRecord) {
        cancel(bundleID: record.bundleID)
        guard SKPrefs.remindEnabled else { return }
        let now = Date()
        for step in ladder {
            let fire = record.profileExpiration.addingTimeInterval(-step.hours * 3600)
            guard fire > now.addingTimeInterval(60) else { continue }
            NotificationProbe.schedule(
                id: "expiry.\(record.bundleID).\(step.hours)h",
                title: "「\(record.name)」\(step.label)",
                body: "到期 \(record.profileExpiration.formatted(date: .abbreviated, time: .shortened))。打开续签管家一键续签（先开回环通道）。",
                after: fire.timeIntervalSince(now),
                logCategory: "到期提醒")
        }
    }

    static func cancel(bundleID: String) {
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: ids(bundleID: bundleID))
    }
}
