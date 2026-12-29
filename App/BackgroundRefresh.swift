import Foundation
import BackgroundTasks
import UIKit

/// 后台刷新：iOS 在合适时机把 App 唤醒几秒到几十秒，用来把静音保活和投屏会话续上。
/// 声明见 Info.plist：BGTaskSchedulerPermittedIdentifiers + UIBackgroundModes(fetch / processing)。
/// 系统给的时间很短，这里只做两件事：重新拉起保活、把下一次唤醒排上，不做重活。
final class BackgroundRefresh {
    static let shared = BackgroundRefresh()

    static let refreshID = "com.guodutongxun.panda.refresh"
    static let castID = "com.guodutongxun.panda.cast"

    /// 唤醒时让外部把静音保活重新拉起来。
    var onWake: ((String) -> Void)?
    var onLog: ((String) -> Void)?

    private var registered = false
    private var inflight: Set<String> = []

    private init() {}

    func register() {
        guard !registered else { return }
        registered = true
        for identifier in [Self.refreshID, Self.castID] {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { [weak self] task in
                self?.handle(task, identifier: identifier)
            }
        }
    }

    /// 每次进后台都重新排一次，越靠后的请求越容易被系统执行。
    func schedule() {
        let refresh = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        refresh.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        let cast = BGProcessingTaskRequest(identifier: Self.castID)
        cast.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        cast.requiresNetworkConnectivity = false
        cast.requiresExternalPower = false
        for (request, label) in [(refresh as BGTaskRequest, "刷新"), (cast as BGTaskRequest, "处理")] {
            do {
                try BGTaskScheduler.shared.submit(request)
            } catch {
                onLog?("后台\(label)任务登记失败：\(error.localizedDescription)")
            }
        }
    }

    private func handle(_ task: BGTask, identifier: String) {
        schedule()
        guard inflight.insert(identifier).inserted else {
            task.setTaskCompleted(success: false)
            return
        }
        var finished = false
        let finish: (Bool) -> Void = { [weak self] success in
            guard !finished else { return }
            finished = true
            self?.inflight.remove(identifier)
            task.setTaskCompleted(success: success)
        }
        task.expirationHandler = { finish(false) }
        onWake?(identifier)
        // 保活重新拉起需要一点时间，给 20 秒再结束任务。
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { finish(true) }
    }
}
