// SPDX-License-Identifier: AGPL-3.0-only
import BackgroundTasks
import Foundation

/// 后台任务：BGAppRefreshTask + BGProcessingTask 注册、调度。
/// 触发时检查 72 小时内到期的 App 并发本地通知提醒（与到期提醒梯度对齐）（后台开不了回环通道，
/// 真续签靠快捷指令自动化或手动；这里只做到期雷达提醒，不假装已续签）。
/// 注意：iOS 不保证准时执行，触发时机由系统决定。
enum BackgroundProbe {
    static let refreshID = "com.iosjs520.signkeeper.refresh"
    static let processingID = "com.iosjs520.signkeeper.processing"

    /// 必须在 App 启动完成前调用（SignKeeperApp.init）。
    static func registerAll() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshID, using: nil) { task in
            handle(task, kind: "BGAppRefreshTask")
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: processingID, using: nil) { task in
            handle(task, kind: "BGProcessingTask")
        }
    }

    private static func handle(_ task: BGTask, kind: String) {
        ProbeLog.shared.add("后台任务", "\(kind) 被系统触发，检查到期")
        Task { @MainActor in
            let soon = SignedAppsStore.shared.records.filter {
                $0.profileExpiration.timeIntervalSinceNow < 72 * 3600
            }
            if !soon.isEmpty {
                NotificationProbe.schedule(
                    id: "expiry.radar.\(Int(Date().timeIntervalSince1970))",
                    title: "\(soon.count) 个 App 将在 72 小时内到期",
                    body: soon.map(\.name).joined(separator: "、") + "。打开续签管家续签（先开回环工具）。",
                    after: 1,
                    logCategory: "后台任务")
            }
        }
        task.expirationHandler = {
            ProbeLog.shared.add("后台任务", "\(kind) 即将超时被系统回收")
        }
        scheduleAll(source: "\(kind) 触发后自动重新调度")
        task.setTaskCompleted(success: true)
    }

    /// 调度两个后台任务；结果写日志，并通过 completion 回报给设置页。
    static func scheduleAll(source: String, completion: ((String) -> Void)? = nil) {
        var results: [String] = []

        let refresh = BGAppRefreshTaskRequest(identifier: refreshID)
        refresh.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(refresh)
            results.append("刷新任务已调度（最早 15 分钟后）")
        } catch {
            results.append("刷新任务调度失败：\(error.localizedDescription)")
        }

        let processing = BGProcessingTaskRequest(identifier: processingID)
        processing.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
        processing.requiresNetworkConnectivity = false
        processing.requiresExternalPower = false
        do {
            try BGTaskScheduler.shared.submit(processing)
            results.append("处理任务已调度（最早 1 小时后）")
        } catch {
            results.append("处理任务调度失败：\(error.localizedDescription)")
        }

        let summary = results.joined(separator: "；")
        ProbeLog.shared.add("后台任务", "\(source)：\(summary)")
        completion?(summary)
    }

    static func pendingStatus(completion: @escaping (String) -> Void) {
        BGTaskScheduler.shared.getPendingTaskRequests { requests in
            let text: String
            if requests.isEmpty {
                text = "当前没有待执行的后台任务"
            } else {
                text = requests.map { req in
                    let when = req.earliestBeginDate.map {
                        $0.formatted(date: .abbreviated, time: .shortened)
                    } ?? "未指定"
                    return "\(req.identifier)（最早 \(when)）"
                }.joined(separator: "\n")
            }
            DispatchQueue.main.async { completion(text) }
        }
    }
}
