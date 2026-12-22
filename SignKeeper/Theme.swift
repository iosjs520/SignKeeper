// SPDX-License-Identifier: AGPL-3.0-only
import SwiftUI
import UIKit

/// 强调色（设置「外观与存储」可选，默认单色墨白保持原观感）。
/// 选择存 UserDefaults，主按钮/选中胶囊/刻度/链接色等 token 跟随。
enum AccentChoice: String, CaseIterable {
    case ink, blue, iris, coral
    var label: String {
        switch self {
        case .ink: return "单色墨白"
        case .blue: return "系统蓝"
        case .iris: return "鸢尾"
        case .coral: return "珊瑚"
        }
    }
    static var current: AccentChoice {
        AccentChoice(rawValue: UserDefaults.standard.string(forKey: SKPrefs.accentKey) ?? "")
            ?? .ink
    }
}

/// 设置项的 UserDefaults 键与读取（设置页/导入页/提醒/启动共用一份口径）。
enum SKPrefs {
    static let accentKey = "sk.accent"
    static let startTabKey = "sk.startTab"
    static let appLockKey = "sk.appLock"
    static let remindEnabledKey = "sk.remindEnabled"
    static let remindDaysKey = "sk.remindDays"
    static let defaultAccountKey = "sk.defaultAccountID"
    static let autoSignKey = "sk.autoSignAfterImport"

    static var startTab: Int {
        // 0.6.4 插入「软件源」Tab（索引2）：旧值 2账号/3设置各后移一位，只迁移一次
        let d = UserDefaults.standard
        if !d.bool(forKey: "sk.startTab.migrated064") {
            let old = d.integer(forKey: startTabKey)
            if old >= 2 { d.set(old + 1, forKey: startTabKey) }
            d.set(true, forKey: "sk.startTab.migrated064")
        }
        // 0.7.0 Tab 重构（首页/应用/导入/软件源/设置，撤账号）：
        // 旧 1导入→2、2软件源→3、3账号→4设置（签名身份在设置里）
        if !d.bool(forKey: "sk.startTab.migrated070") {
            switch d.integer(forKey: startTabKey) {
            case 1: d.set(2, forKey: startTabKey)
            case 2: d.set(3, forKey: startTabKey)
            case 3: d.set(4, forKey: startTabKey)
            default: break
            }
            d.set(true, forKey: "sk.startTab.migrated070")
        }
        let v = d.integer(forKey: startTabKey)
        return (0...4).contains(v) ? v : 0
    }
    static var appLockEnabled: Bool {
        UserDefaults.standard.bool(forKey: appLockKey)
    }
    static var remindEnabled: Bool {
        UserDefaults.standard.object(forKey: remindEnabledKey) as? Bool ?? true
    }
    /// 到期提醒提前天数（1/2/3，默认 3 与旧梯度一致）。
    static var remindDays: Int {
        let v = UserDefaults.standard.integer(forKey: remindDaysKey)
        return [1, 2, 3].contains(v) ? v : 3
    }
    /// 默认签名账号 id（空 = 跟随主 ID）；账号已不在池里时回退主 ID。
    static var defaultAccountID: String? {
        guard let id = UserDefaults.standard.string(forKey: defaultAccountKey),
              !id.isEmpty, AccountStore.record(id: id) != nil else { return nil }
        return id
    }
    static var autoSignAfterImport: Bool {
        UserDefaults.standard.bool(forKey: autoSignKey)
    }
}

/// 设计系统（自有实现，借鉴单色仪表式设计语言）：
/// 低饱和单色底 + 白/近黑卡片 + 状态色只作点缀；
/// 尺寸：边距 16 / 卡片间距 20 / 卡片圆角 16 / Hero 圆角 20 /
/// 行高 46 / 图标框 24 / hairline 0.5；字号九档 36…11。
enum SKPalette {
    private static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { trait in
            let v = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((v >> 16) & 0xFF) / 255,
                           green: CGFloat((v >> 8) & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
    static let canvas = dyn(0xF4F4F5, 0x0B0B0C)
    static let surface = dyn(0xFFFFFF, 0x161618)
    static let surfaceSecondary = dyn(0xEAEAEB, 0x232326)
    static let ink = dyn(0x111111, 0xF4F4F5)
    static let inkSecondary = dyn(0x58585E, 0xA6A6AF)
    static let inkTertiary = dyn(0x63636A, 0x8E8E97)  // 12pt 小字在画布/卡片上均 ≥4.5:1
    static let rowIcon = dyn(0x3A3A40, 0xB8B8C0)
    static let healthy = dyn(0x16803C, 0x34D399)
    static let warning = dyn(0xB45309, 0xFBBF24)
    static let critical = dyn(0xDC2626, 0xF87171)
    static let hairline = Color.primary.opacity(0.08)
    /// 强调色 token：墨白时即墨色（原观感），彩色时主按钮/选中态跟随。
    static var accent: Color {
        switch AccentChoice.current {
        case .ink: return ink
        case .blue: return dyn(0x0A84FF, 0x409CFF)
        case .iris: return dyn(0x5E5CE6, 0x7D7AFF)
        case .coral: return dyn(0xD63F2A, 0xFF8570)
        }
    }
    /// 主按钮填充：墨白浅色黑底白字/深色反转；彩色强调时用强调色+白字。
    static var primaryFill: Color {
        AccentChoice.current == .ink ? dyn(0x111111, 0xF4F4F5) : accent
    }
    static var onPrimary: Color {
        // 彩色强调深色模式填充偏亮，白字对比不足，改近黑字
        AccentChoice.current == .ink ? dyn(0xFFFFFF, 0x111111)
            : dyn(0xFFFFFF, 0x141416)
    }
    static let disabledFill = dyn(0xE2E2E5, 0x232326)
}

enum SKText {
    static let hero = Font.system(size: 36, weight: .bold)
    static let pageTitle = Font.system(size: 26, weight: .semibold)
    static let moduleTitle = Font.system(size: 21, weight: .semibold)
    static let rowTitle = Font.system(size: 16)
    static let rowTitleStrong = Font.system(size: 16, weight: .semibold)
    static let body = Font.system(size: 16)
    static let secondary = Font.system(size: 14)
    static let sectionHeader = Font.system(size: 13, weight: .medium)
    static let footnote = Font.system(size: 12)
    static let badge = Font.system(size: 11, weight: .medium)
}

enum SKMetrics {
    static let pagePadding: CGFloat = 16
    static let sectionSpacing: CGFloat = 20
    static let cardRadius: CGFloat = 16
    static let heroRadius: CGFloat = 20
    static let rowMinHeight: CGFloat = 56
    static let iconFrame: CGFloat = 24
}

/// 旧调用点兼容（墨白主题保留）。
enum Theme {
    static var caramel: Color { SKPalette.accent }
    static let deepBrown = SKPalette.ink
    static let caramelSoft = SKPalette.surfaceSecondary
    static let cardRadius: CGFloat = SKMetrics.cardRadius
    static let ok = SKPalette.healthy
    static let warn = SKPalette.warning
    static let bad = SKPalette.critical
}

/// 分节卡片：小标题头 + 圆角白卡，行间 hairline 由行组件自理。
struct SurfaceSection<Content: View>: View {
    var title: String? = nil
    var trailing: String? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                HStack {
                    Text(title).font(SKText.sectionHeader)
                        .foregroundStyle(SKPalette.inkSecondary)
                    Spacer()
                    if let trailing {
                        Text(trailing).font(SKText.footnote)
                            .foregroundStyle(SKPalette.inkTertiary)
                    }
                }
                .padding(.horizontal, 4)
            }
            VStack(spacing: 0) { content }
                .background(SKPalette.surface,
                            in: RoundedRectangle(cornerRadius: SKMetrics.cardRadius))
        }
    }
}

/// 标准列表行：24 图标框 + 主副文案 + 行尾值/状态/箭头，行高 ≥46。
struct SKListRow: View {
    var icon: String? = nil
    var title: String
    var subtitle: String? = nil
    var value: String? = nil
    var valueColor: Color? = nil
    var statusColor: Color? = nil
    var showChevron = false
    var showHairline = true
    var body: some View {
        HStack(spacing: 12) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 17))
                    .foregroundStyle(SKPalette.rowIcon)
                    .frame(width: SKMetrics.iconFrame)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(SKText.rowTitle)
                    .foregroundStyle(SKPalette.ink)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle).font(SKText.footnote)
                        .foregroundStyle(SKPalette.inkTertiary)
                        .lineLimit(2)
                }
            }
            Spacer()
            if let statusColor {
                Circle().fill(statusColor).frame(width: 8, height: 8)
            }
            if let value {
                Text(value).font(SKText.secondary)
                    .foregroundStyle(valueColor ?? SKPalette.inkSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
            }
            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(SKPalette.inkTertiary)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: SKMetrics.rowMinHeight)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            if showHairline {
                Rectangle().fill(SKPalette.hairline).frame(height: 0.5)
                    .padding(.leading, icon == nil ? 16 : 52)
            }
        }
    }
}

/// 有状态主按钮：胶囊、墨色填充，按状态变色/转圈，运行中防重复点。
struct StatefulButton: View {
    enum State { case idle, running, succeeded, failed, disabled }
    var title: String
    var icon: String? = nil
    var state: State = .idle
    var action: () -> Void
    @AppStorage(SKPrefs.accentKey) private var accentRaw = AccentChoice.ink.rawValue
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if state == .running {
                    ProgressView().tint(SKPalette.onPrimary)
                } else if let icon {
                    Image(systemName: state == .succeeded ? "checkmark"
                          : state == .failed ? "exclamationmark" : icon)
                        .font(.system(size: 16, weight: .semibold))
                }
                Text(title).font(SKText.rowTitleStrong)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(state == .disabled ? SKPalette.inkTertiary
                             : SKPalette.onPrimary)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(fill, in: Capsule())
        }
        .buttonStyle(SKPressStyle())
        .disabled(state == .running || state == .disabled)
    }
    private var fill: Color {
        switch state {
        case .idle, .running: return SKPalette.primaryFill
        case .succeeded: return SKPalette.healthy
        case .failed: return SKPalette.warning
        case .disabled: return SKPalette.disabledFill
        }
    }
}

extension View {
    /// 行内小按钮（footnote 字号）命中区补到约 36pt 高：
    /// 视觉不变，手指好点。用于下载/队列/副本等行内动作排。
    func skHitArea() -> some View {
        self.padding(.vertical, 8)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
    }
}

/// 行内小按钮样式：footnote 字号视觉不变，命中区补高到约
/// 36pt，按压变淡，删除类保持红色。套在动作排容器上，
/// 容器内按钮统一生效。
struct SKSmallButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.vertical, 8)
            .padding(.horizontal, 2)
            .contentShape(Rectangle())
            .foregroundStyle(configuration.role == .destructive
                             ? SKPalette.critical : SKPalette.accent)
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}

struct SKPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// 卡片容器（旧调用点兼容，新代码用 SurfaceSection）。
struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(SKPalette.surface,
                        in: RoundedRectangle(cornerRadius: SKMetrics.cardRadius))
    }
}

struct EmptyGuide: View {
    var icon: String
    var title: String
    var detail: String
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 34))
                .foregroundStyle(SKPalette.inkTertiary)
            Text(title).font(SKText.rowTitleStrong)
                .foregroundStyle(SKPalette.ink)
            Text(detail).font(SKText.secondary)
                .foregroundStyle(SKPalette.inkSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
    }
}

extension View {
    /// 全局列表语言：单色画布底 + insetGrouped 白卡。
    func skListStyle() -> some View {
        self.listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(SKPalette.canvas)
    }
    /// 滚动页画布底。
    func skPage() -> some View {
        self.background(SKPalette.canvas)
    }
}
