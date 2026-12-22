// SPDX-License-Identifier: AGPL-3.0-only
import LocalAuthentication
import SwiftUI

/// 底部胶囊栏（自有设计）：墨白选中胶囊 + 图标文字，替代系统 TabBar。

/// 外观主题：跟随系统 / 浅色 / 深色，设置里选，记住选择。
enum AppearanceMode: String, CaseIterable {
    case system, light, dark
    var label: String {
        switch self { case .system: return "跟随系统"; case .light: return "浅色"; case .dark: return "深色" }
    }
    var colorScheme: ColorScheme? {
        switch self { case .system: return nil; case .light: return .light; case .dark: return .dark }
    }
}

/// 应用锁：Face ID / 设备密码（LocalAuthentication）。
/// 开启后冷启动与切后台回来都要验证；失败停留在锁屏页可重试，不锁死。
@MainActor
final class AppLockManager: ObservableObject {
    static let shared = AppLockManager()
    @Published var locked: Bool
    @Published var authenticating = false
    @Published var lastError: String?
    private init() { locked = SKPrefs.appLockEnabled }

    var enabled: Bool { SKPrefs.appLockEnabled }

    /// 设备能否验证（有密码或 Face ID/指纹）；不能时给中文原因。
    static func availability() -> (ok: Bool, reason: String?) {
        var error: NSError?
        let ok = LAContext().canEvaluatePolicy(
            .deviceOwnerAuthentication, error: &error)
        if ok { return (true, nil) }
        switch error?.code {
        case LAError.passcodeNotSet.rawValue:
            return (false, "设备没有设置开机密码，也没有可用的 Face ID / 指纹，无法开启应用锁。先在系统设置里设好密码再来开。")
        case LAError.biometryNotEnrolled.rawValue:
            return (false, "没有录入 Face ID / 指纹，且设备密码不可用，无法开启应用锁。")
        default:
            return (false, "这台设备暂时不能做身份验证（\(error?.localizedDescription ?? "未知原因")），无法开启应用锁。")
        }
    }

    func authenticate(reason: String, completion: @escaping (Bool) -> Void) {
        guard !authenticating else { completion(false); return }
        authenticating = true
        let context = LAContext()
        context.localizedFallbackTitle = "输入设备密码"
        context.evaluatePolicy(.deviceOwnerAuthentication,
                               localizedReason: reason) { success, error in
            DispatchQueue.main.async {
                self.authenticating = false
                if success {
                    self.locked = false
                    self.lastError = nil
                } else if let error = error as? LAError,
                          error.code != .userCancel, error.code != .systemCancel {
                    self.lastError = "验证没通过：\(error.localizedDescription)。点下面按钮重试。"
                }
                completion(success)
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject private var router = AppRouter.shared
    @ObservedObject private var appLock = AppLockManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("sk.appearance") private var appearanceRaw = AppearanceMode.system.rawValue
    @AppStorage(SKPrefs.accentKey) private var accentRaw = AccentChoice.ink.rawValue
    private let tabs: [(String, String)] = [
        ("首页", "timer"), ("应用", "square.grid.2x2"),
        ("导入", "tray.and.arrow.down"),
        ("软件源", "square.stack.3d.up"), ("设置", "gearshape"),
    ]

    var body: some View {
        TabView(selection: $router.tab) {
            HomeView(mode: .home).tag(0)
            HomeView(mode: .apps).tag(1)
            ImportView().tag(2)
            SourcesView().tag(3)
            SettingsView().tag(4)
        }
        .preferredColorScheme(AppearanceMode(rawValue: appearanceRaw)?.colorScheme)
        .toolbar(.hidden, for: .tabBar)
        .tint(SKPalette.accent)
        .overlay {
            // 锁屏盖在 TabView 之上；inactive（任务切换快照）也加
            // 隐私遮罩，防快照里露出账号/证书等敏感页（#34）。
            if appLock.enabled && (appLock.locked || scenePhase != .active) {
                lockScreen
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // 切后台即上锁并关掉全部 sheet：锁屏只是 overlay，
            // 已打开的 sheet 呈现层级在它之上，不关会绕过应用锁（#34）。
            if phase == .background, appLock.enabled {
                appLock.locked = true
                router.showLog = false
                router.showPairing = false
                router.showIdentity = false
                NotificationCenter.default.post(
                    name: .skAppLockDismissSheets, object: nil)
            } else if phase == .active, appLock.enabled, appLock.locked {
                appLock.authenticate(reason: "解锁续签管家") { _ in }
            }
        }
        .onAppear {
            if appLock.enabled && appLock.locked {
                appLock.authenticate(reason: "解锁续签管家") { _ in }
            }
        }
        .safeAreaInset(edge: .bottom) { capsuleBar }
        .sheet(isPresented: $router.showLog) { ProbeLogView() }
        .sheet(isPresented: $router.showPairing) {
            NavigationStack { PairingView() }
        }
        .sheet(isPresented: $router.showIdentity) {
            NavigationStack { SigningIdentityView() }
        }
        .onOpenURL { url in
            ExternalOpenHandler.handle(url)
        }
    }

    private var lockScreen: some View {
        ZStack {
            SKPalette.canvas.ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 44))
                    .foregroundStyle(SKPalette.accent)
                Text("续签管家已锁定")
                    .font(SKText.moduleTitle).foregroundStyle(SKPalette.ink)
                Text(appLock.lastError ?? "用 Face ID 或设备密码解锁")
                    .font(SKText.secondary).foregroundStyle(SKPalette.inkSecondary)
                    .multilineTextAlignment(.center)
                StatefulButton(title: appLock.authenticating ? "验证中…" : "解锁",
                               icon: "faceid",
                               state: appLock.authenticating ? .running : .idle) {
                    appLock.authenticate(reason: "解锁续签管家") { _ in }
                }
                .frame(maxWidth: 240)
            }
            .padding(24)
        }
    }

    private var capsuleBar: some View {
        HStack(spacing: 2) {
            ForEach(Array(tabs.enumerated()), id: \.offset) { index, tab in
                Button {
                    router.tab = index
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: tab.1).font(.system(size: 19))
                        Text(tab.0).font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .foregroundStyle(router.tab == index
                        ? SKPalette.onPrimary : SKPalette.inkSecondary)
                    .background(router.tab == index
                        ? SKPalette.primaryFill : Color.clear,
                        in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(5)
        .liquidGlassCapsule()
        .shadow(color: Color.black.opacity(0.08), radius: 12, y: 3)
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
    }
}

extension Notification.Name {
    /// 应用锁上锁时广播：各页收到后 dismiss 自己打开的 sheet，
    /// 防止已打开的 sheet 绕过锁屏（#34）。ContentView 只管
    /// 路由上的三个 sheet，其余页面自理。
    static let skAppLockDismissSheets =
        Notification.Name("sk.appLock.dismissSheets")
}

/// 底部液态玻璃：iOS 26+ 用系统 glassEffect，旧系统退回毛玻璃。
extension View {
    func liquidGlassCapsule() -> some View {
        // 液态玻璃观感：毛玻璃 + 顶部高光渐变描边 + 底部折射暗边
        // （Xcode 16.2 SDK 无 glassEffect API，手动实现同等观感）
        self.background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.65), .white.opacity(0.08),
                                            .black.opacity(0.10)],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 1))
            .overlay(
                Capsule().inset(by: 1)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
            .shadow(color: Color.black.opacity(0.14), radius: 16, y: 6)
    }
}
