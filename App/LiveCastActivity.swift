import Foundation
import AppIntents
#if canImport(ActivityKit)
import ActivityKit
#endif

/// 锁屏 / 灵动岛胶囊：「熊猫投屏 · 后台投放」+ 已投时长 + 一个停止按钮。
/// 胶囊本身由 PandaActivity 扩展画，这里负责起、更新、结束。
enum LiveCastActivity {
    static func begin(deviceName: String) { LiveCastRunner.shared.begin(deviceName: deviceName) }

    static func refresh(detail: String) { LiveCastRunner.shared.refresh(detail: detail) }

    static func end() { LiveCastRunner.shared.end() }

    static func clearStale() { LiveCastRunner.shared.clearStale() }
}

final class LiveCastRunner {
    static let shared = LiveCastRunner()

    private var activity: Any?   // Activity<PandaCastAttributes>，用 Any 存避免低版本系统编译问题
    /// 把实时活动的启动结果写进 App 日志，锁屏没卡片时能直接看出卡在哪一步。
    var onLog: ((String) -> Void)?

    private init() {}

    private func log(_ text: String) {
        DispatchQueue.main.async { [weak self] in self?.onLog?(text) }
    }

    /// 设置页「测试实时活动」用：立刻挂一张，不必先开投屏。
    func test() {
        guard #available(iOS 16.2, *) else { log(CWL("实时活动需要 iOS 16.2 以上，本机系统不支持")); return }
        let enabled = ActivityAuthorizationInfo().areActivitiesEnabled
        log(CWL("实时活动开关：") + (enabled ? CWL("已打开") : CWL("被系统关闭，去 设置→熊猫车机互联 打开「实时活动」")))
        guard enabled else { return }
        clearStale()
        let attributes = PandaCastAttributes(deviceName: CWL("测试设备"))
        let state = PandaCastAttributes.ContentState(startedAt: Date(), detail: CWL("后台投放"))
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(30))
        do {
            activity = try Activity.request(attributes: attributes, content: content, pushType: nil)
            log(CWL("测试实时活动已发出，回桌面锁屏看看有没有卡片"))
        } catch {
            log(CWL("实时活动启动失败：") + error.localizedDescription)
        }
    }

    func begin(deviceName: String) {
        guard #available(iOS 16.2, *) else { log(CWL("实时活动需要 iOS 16.2 以上，本机系统不支持")); return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            log(CWL("实时活动未开启：设置→熊猫车机互联→实时活动 需要打开"))
            return
        }
        guard activity == nil else {
            log(CWL("实时活动已在运行，只更新文字"))
            return
        }
        clearStale()
        let attributes = PandaCastAttributes(deviceName: deviceName)
        let state = PandaCastAttributes.ContentState(startedAt: Date(), detail: "后台投放")
        let content = ActivityContent(state: state, staleDate: nil)
        do {
            activity = try Activity.request(attributes: attributes, content: content, pushType: nil)
            log(CWL("实时活动已挂上锁屏"))
        } catch {
            log(CWL("实时活动启动失败：") + error.localizedDescription)
        }
    }

    func refresh(detail: String) {
        guard #available(iOS 16.2, *), let activity = activity as? Activity<PandaCastAttributes> else { return }
        let state = PandaCastAttributes.ContentState(startedAt: activity.content.state.startedAt, detail: detail)
        let content = ActivityContent(state: state, staleDate: nil)
        Task { await activity.update(content) }
    }

    func end() {
        guard #available(iOS 16.2, *), let activity = activity as? Activity<PandaCastAttributes> else {
            activity = nil
            return
        }
        self.activity = nil
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }

    func clearStale() {
        guard #available(iOS 16.2, *) else { return }
        Task {
            for item in Activity<PandaCastAttributes>.activities {
                await item.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}

/// 胶囊上的停止按钮。openAppWhenRun 让这段代码在 App 进程里跑，所以能直接把投屏停掉。
struct StopCastIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "停止投屏"
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            NotificationCenter.default.post(name: .pandaStopRequested, object: nil)
        }
        return .result()
    }
}

extension Notification.Name {
    static let pandaStopRequested = Notification.Name("panda.stopRequested")
    /// 小组件 / 控制中心点了「开始连接」：URL 深链或 AppIntent 都会转成这条通知。
    static let pandaConnectRequested = Notification.Name("panda.connectRequested")
}
