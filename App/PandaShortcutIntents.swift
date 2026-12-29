import AppIntents
import Foundation

/// 锁屏 / 快捷指令 / 小组件共用的「开始连接」。
/// `openAppWhenRun = false`：意图在后台执行，**不拉起 App 界面**，所以锁屏状态下也能跑，
/// 不需要先解锁。动作本身只是给 App 进程发一条通知，复用已有的起流逻辑。
/// 这个文件同时编进主 App 和 PandaActivity 扩展两个 target；只放扩展里时系统找不到实现。
struct StartConnectIntent: AppIntent {
    static var title: LocalizedStringResource = "开始连接"
    static var description: IntentDescription = IntentDescription("在后台直接开始投屏，不解锁、不打开 App")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        // 冷启动时界面还没建好，延后一点再发，保证 ReceiverViewController 已经监听。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            NotificationCenter.default.post(name: .pandaConnectRequested, object: nil)
        }
        return .result(dialog: "已开始连接")
    }
}

/// 对应「停止连接」：同样后台执行，锁屏也能用。
struct StopConnectIntent: AppIntent {
    static var title: LocalizedStringResource = "停止连接"
    static var description: IntentDescription = IntentDescription("在后台停止投屏")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            NotificationCenter.default.post(name: .pandaStopRequested, object: nil)
        }
        return .result(dialog: "已停止连接")
    }
}
