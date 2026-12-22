// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI
import UIKit

/// 后台下载完成事件：系统因下载完成唤醒 App 时把 completion handler
/// 交给下载中心，事件处理完再回调，系统才知道可以挂起。
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if identifier == DownloadCenter.sessionIdentifier {
            DownloadCenter.shared.backgroundCompletionHandler = completionHandler
        } else {
            completionHandler()
        }
    }
}

@main
struct SignKeeperApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // 后台任务必须在启动完成前注册
        BackgroundProbe.registerAll()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "未知"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        ProbeLog.shared.add("启动", "续签管家 \(version) (\(build)) 启动")
        _ = PairingStore.load() // 首启导入安装包交接的配对文件（如有）
        _ = AccountStore.importHandoffIfPresent() // 同步安装包交接的登录材料，账号池不空
        // 下载中心尽早建后台会话：重连进行中下载、恢复暂停任务
        _ = DownloadCenter.shared
        // 自更新恢复：上次续签任务若停在 running（覆盖安装重启），标记中断
        Task { @MainActor in
            RenewalTaskStore.recoverInterrupted()
            TaskQueueStore.shared.recoverInterruptedSigns()
            // 到期提醒梯度重排（记录可能来自旧版/自更新后到期已变）
            ExpiryReminders.rescheduleAll(records: SignedAppsStore.shared.records)
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
