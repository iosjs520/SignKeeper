// SPDX-License-Identifier: AGPL-3.0-only
import AppIntents
import Foundation

/// 快捷指令动作「续签全部」：真续签全部已签 App（含自己）。
///
/// LongRunningIntent 卡点（0.3.2 记录，GPT 6.3 建议）：iOS 27 的
/// LongRunningIntent + IntentExecutionTargets.main 可延长 Intent 后台
/// 执行（普通 Intent 约 30 秒）。但本机Xcode 16.2 / iOS 18.2 SDK
/// 不认识该类型（已实测 typecheck 报 cannot find type），availability
/// 守卫救不了未知符号，弱链接也不适用协议一致性。等构建机升 Xcode 26+
/// 后把 RefreshAllIntent/RenewDueIntent 改 conform LongRunningIntent 并
/// 用 performBackgroundTask 包住续签、持续报 progress。在此之前靠
/// 快捷指令前台/解锁场景 + 任务持久化兜底，不假装后台必达。
/// 前置：回环工具已通（QX 连 Wi-Fi / LocalDevVPN / 小火箭）。
/// 结构体名 RefreshAllIntent 为对外标识，勿改名（外部 .shortcut 文件按此调用）。
struct RefreshAllIntent: AppIntent {
    static var title: LocalizedStringResource = "续签全部"
    static var description = IntentDescription(
        "续签全部已签 App（含续签管家自己）。需要回环工具已通。"
    )
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        ProbeLog.shared.add("快捷指令", "「续签全部」被触发，开始续签")
        let installer = SignInstallManager.shared
        // 按三分结果如实报（#3/#4）：正忙没执行、等回环发送的
        // 都不能报「全部续签完成」，也不读共享 errorText 推断
        let outcome = await installer.renewAll()
        if let busy = outcome.busyScope {
            let message = "续签管家正忙（正在执行「\(busy)」），本次「续签全部」未执行。等当前任务结束后再试。"
            NotificationProbe.schedule(
                id: "refresh-all.busy.\(Int(Date().timeIntervalSince1970))",
                title: "自动续签未执行",
                body: message, after: 1, logCategory: "快捷指令")
            return .result(dialog: IntentDialog(stringLiteral: message))
        }
        if !outcome.failed.isEmpty || !outcome.skipped.isEmpty {
            var message = "续签没全部完成：成功 \(outcome.done.count) 个"
            if !outcome.waiting.isEmpty {
                message += "，已签好等发送 \(outcome.waiting.count) 个（\(outcome.waiting.joined(separator: "、"))）"
            }
            if !outcome.failed.isEmpty {
                message += "，失败：\(outcome.failed.joined(separator: "；"))"
            }
            if !outcome.skipped.isEmpty {
                message += "，未续：\(outcome.skipped.joined(separator: "、"))"
            }
            message += "。打开续签管家看处理队列。"
            NotificationProbe.schedule(
                id: "refresh-all.fail.\(Int(Date().timeIntervalSince1970))",
                title: "自动续签没完成",
                body: message, after: 1, logCategory: "快捷指令")
            return .result(dialog: IntentDialog(stringLiteral: message))
        }
        if !outcome.waiting.isEmpty {
            let message = "已签好 \(outcome.waiting.count) 个等发送（\(outcome.waiting.joined(separator: "、"))）：连上 Wi-Fi 或开飞行模式后回首页点「继续发送安装」。其余 \(outcome.done.count) 个已续签完成。"
            NotificationProbe.schedule(
                id: "refresh-all.waiting.\(Int(Date().timeIntervalSince1970))",
                title: "自动续签等发送",
                body: message, after: 1, logCategory: "快捷指令")
            return .result(dialog: IntentDialog(stringLiteral: message))
        }
        NotificationProbe.schedule(
            id: "refresh-all.ok.\(Int(Date().timeIntervalSince1970))",
            title: "自动续签完成",
            body: "全部已签 App 已续签。打开续签管家看新到期时间。",
            after: 1,
            logCategory: "快捷指令")
        return .result(dialog: "全部续签完成")
    }
}

struct SignKeeperShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RefreshAllIntent(),
            phrases: [
                "用 \(.applicationName) 续签全部",
                "\(.applicationName) 续签全部",
            ],
            shortTitle: "续签全部",
            systemImageName: "arrow.clockwise.circle"
        )
    }
}


/// 快捷指令动作「检查待续签」：只查不续，供自动化先判断再决定开不开隧道。
/// 返回 72 小时内到期的 App 数与名单（dialog 文本，快捷指令可接「如果」）。
struct CheckPendingRenewalIntent: AppIntent {
    static var title: LocalizedStringResource = "检查待续签"
    static var description = IntentDescription(
        "查看 72 小时内到期的已签 App。没有临期的就不必开隧道续签。"
    )
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<Int> {
        let due = SignInstallManager.dueApps
        if due.isEmpty {
            return .result(value: 0, dialog: "没有 72 小时内到期的 App，不用续签。")
        }
        let names = due.map(\.name).joined(separator: "、")
        return .result(value: due.count,
                       dialog: "\(due.count) 个 App 72 小时内到期：\(names)。")
    }
}

/// 快捷指令动作「续签临期」：只续 72 小时内到期的，没临期的直接跳过。
/// 自动化推荐用它（打开常用 App/定时触发），不频繁开隧道、不顶用户代理。
struct RenewDueIntent: AppIntent {
    static var title: LocalizedStringResource = "续签临期"
    static var description = IntentDescription(
        "只续签 72 小时内到期的已签 App；没有临期的直接跳过。需要回环通道已通。"
    )
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let due = SignInstallManager.dueApps
        guard !due.isEmpty else {
            ProbeLog.shared.add("快捷指令", "「续签临期」：没有临期 App，跳过")
            return .result(dialog: "没有临期 App，已跳过。")
        }
        ProbeLog.shared.add("快捷指令", "「续签临期」触发，临期 \(due.count) 个")
        let installer = SignInstallManager.shared
        // 三分结果如实报（#3/#4）：正忙/等待/失败都不报完成
        let outcome = await installer.renewDue()
        if let busy = outcome.busyScope {
            let message = "续签管家正忙（正在执行「\(busy)」），本次「续签临期」未执行。等当前任务结束后再试。"
            NotificationProbe.schedule(
                id: "renew-due.busy.\(Int(Date().timeIntervalSince1970))",
                title: "自动续签未执行",
                body: message, after: 1, logCategory: "快捷指令")
            return .result(dialog: IntentDialog(stringLiteral: message))
        }
        if !outcome.failed.isEmpty || !outcome.skipped.isEmpty {
            var message = "续签没全部完成（已续 \(outcome.done.count)/\(due.count)）"
            if !outcome.waiting.isEmpty {
                message += "，已签好等发送 \(outcome.waiting.count) 个（\(outcome.waiting.joined(separator: "、"))）"
            }
            if !outcome.failed.isEmpty {
                message += "，失败：\(outcome.failed.joined(separator: "；"))"
            }
            if !outcome.skipped.isEmpty {
                message += "，未续：\(outcome.skipped.joined(separator: "、"))"
            }
            message += "。打开续签管家看处理队列。"
            NotificationProbe.schedule(
                id: "renew-due.fail.\(Int(Date().timeIntervalSince1970))",
                title: "自动续签没完成",
                body: message, after: 1, logCategory: "快捷指令")
            return .result(dialog: IntentDialog(stringLiteral: message))
        }
        if !outcome.waiting.isEmpty {
            let message = "临期已签好 \(outcome.waiting.count) 个等发送（\(outcome.waiting.joined(separator: "、"))）：连上 Wi-Fi 或开飞行模式后回首页点「继续发送安装」。其余 \(outcome.done.count) 个已续签完成。"
            NotificationProbe.schedule(
                id: "renew-due.waiting.\(Int(Date().timeIntervalSince1970))",
                title: "自动续签等发送",
                body: message, after: 1, logCategory: "快捷指令")
            return .result(dialog: IntentDialog(stringLiteral: message))
        }
        NotificationProbe.schedule(
            id: "renew-due.ok.\(Int(Date().timeIntervalSince1970))",
            title: "自动续签完成",
            body: "临期 \(outcome.done.count) 个 App 已续签。", after: 1, logCategory: "快捷指令")
        return .result(dialog: "临期 \(outcome.done.count) 个 App 续签完成")
    }
}
