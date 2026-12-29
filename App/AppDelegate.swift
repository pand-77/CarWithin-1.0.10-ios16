import UIKit

import Darwin

/// 闪退自捕获：未捕获异常 + 常见信号，落盘到 Documents/Crashes/，
/// 下次导出日志时自动并入，客户点一次「分享日志」就能把崩溃现场带回来。
enum CrashReporter {
    private static var installed = false

    static var folder: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("Crashes", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func install() {
        guard !installed else { return }
        installed = true
        NSSetUncaughtExceptionHandler { exception in
            var text = "时间：\(ISO8601DateFormatter().string(from: Date()))\n"
            text += "类型：未捕获异常 \(exception.name.rawValue)\n"
            text += "原因：\(exception.reason ?? "-")\n"
            text += "调用栈：\n" + exception.callStackSymbols.joined(separator: "\n")
            CrashReporter.save(text, tag: "exception")
        }
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP] {
            signal(sig, { signo in
                let text = "时间：\(Date())\n类型：信号 \(signo)\n（无栈信息，信号型崩溃）"
                CrashReporter.save(text, tag: "signal")
            })
        }
    }

    fileprivate static func save(_ text: String, tag: String) {
        let stamp = Int(Date().timeIntervalSince1970)
        let url = folder.appendingPathComponent("crash-\(stamp)-\(tag).txt")
        try? text.write(to: url, atomically: true, encoding: .utf8)
        NSLog("[guodutongxun] 捕获崩溃 \(tag)")
        prune()
    }

    private static func prune() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        guard files.count > 8 else { return }
        let sorted = files.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for url in sorted.dropLast(8) { try? FileManager.default.removeItem(at: url) }
    }

    /// 最近几次崩溃正文，导出日志时拼在末尾。
    static func recentSummary(limit: Int = 3) -> String {
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        let picked = files.prefix(limit)
        guard !picked.isEmpty else { return "" }
        var parts: [String] = ["【崩溃记录】共 \(files.count) 条，显示最近 \(picked.count) 条"]
        for url in picked {
            let body = (try? String(contentsOf: url, encoding: .utf8)) ?? "(读不到)"
            parts.append("--- \(url.lastPathComponent) ---\n" + body)
        }
        return parts.joined(separator: "\n")
    }
}

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        CrashReporter.install()
        BackgroundRefresh.shared.register()
        LiveCastActivity.clearStale()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Receiver", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        // 本 App 只有一套浅色（樱花粉）界面，不跟随系统深色：强制浅色，
        // 免得深色模式下背景、卡片、文字对比度全乱。
        window.overrideUserInterfaceStyle = .light
        let navigation = UINavigationController(rootViewController: ReceiverViewController())
        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.titleTextAttributes = [.foregroundColor: UIColor.label]
        navigation.navigationBar.standardAppearance = appearance
        navigation.navigationBar.scrollEdgeAppearance = appearance
        // 全局强调色跟着主题走：樱花粉 → 玫红，竹叶青 → 青绿
        // （开关、段选、返回箭头、对勾都吃这个颜色）
        let accent = ThemeStore.current.accent
        window.tintColor = accent
        navigation.navigationBar.tintColor = accent
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        self.window = window
        if connectionOptions.urlContexts.contains(where: { Self.isConnectURL($0.url) }) {
            Self.requestConnect()
        }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard URLContexts.contains(where: { Self.isConnectURL($0.url) }) else { return }
        Self.requestConnect()
    }

    static func isConnectURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "panda" else { return false }
        let host = (url.host ?? "").lowercased()
        return host == "connect" || url.path.lowercased().contains("connect")
    }

    /// App 刚起来时页面还没建好，延后一点点再发，保证 ReceiverViewController 已经注册了观察者。
    static func requestConnect() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            NotificationCenter.default.post(name: .pandaConnectRequested, object: nil)
        }
    }
}
