import AppIntents
import Foundation

/// 只编进主 App：让「开始连接 / 停止连接」出现在「快捷指令」的动作列表，
/// 并支持 Siri 口令。放在扩展里会和 App 重复注册，所以单独一个文件。
struct PandaShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartConnectIntent(),
                    phrases: ["用 \(.applicationName) 开始连接",
                              "\(.applicationName) 开始投屏"],
                    shortTitle: "开始连接",
                    systemImageName: "car.fill")
        AppShortcut(intent: StopConnectIntent(),
                    phrases: ["用 \(.applicationName) 停止连接"],
                    shortTitle: "停止连接",
                    systemImageName: "stop.circle.fill")
    }
}
