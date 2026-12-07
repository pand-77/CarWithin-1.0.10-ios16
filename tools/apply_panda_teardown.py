#!/usr/bin/env python3
"""熊猫档位收尾补丁：停止/退出时把 CarPlay 音频通道交还出去。

背景：CarPlay 会话由 iOS 持有，配件端进程消失后 iOS 仍会把导航提示挂在
CarAudio 上直到超时。方案二之后我们从不声明音频流，`CarPlayMediaSession.stop()`
里 `hadAudio` 恒为 false，保活未开启时 `keepAlive.stop()` 也直接返回，因此
`CarPlayAudio.endMediaSession()`（唯一一处 `setActive(false)`）实际上从未被调用过。

本补丁做三件小事，全部不碰视频与音频主路径：
1. `stop()` 末尾在非"保留后台音频"分支下无条件去激活音频会话；
2. `deinit` 里补一次去激活，作为视图控制器释放时的兜底；
3. 注册 `TDSCarKit.willTerminate` 通知，并让 AppDelegate 在
   `applicationWillTerminate` 时发出它，使系统正常终止时也走一次完整停止。

用法：python3 apply_panda_teardown.py <工作树根>
幂等：重复执行只打印 already applied，不改动文件。
"""

import pathlib
import sys

MARK = "releaseCarPlayAudioRoute"

VC = "App/ReceiverViewController.swift"
DELEGATE = "App/AppDelegate.swift"

STOP_OLD = '''        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("已停止")
        log(CWL("CarPlay 接收已停止"))
    }'''

STOP_NEW = '''        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("已停止")
        log(CWL("CarPlay 接收已停止"))
        if !preservingBackgroundAudio { releaseCarPlayAudioRoute() }
    }'''

DEINIT_OLD = '''    deinit {
        instrumentAutoStartTimer?.invalidate()
        wifiPathMonitor.cancel()
        networkStartupTask?.cancel()
    }'''

DEINIT_NEW = '''    deinit {
        instrumentAutoStartTimer?.invalidate()
        wifiPathMonitor.cancel()
        networkStartupTask?.cancel()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }'''

OBSERVER_OLD = '''        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)'''

OBSERVER_NEW = '''        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(willTerminate),
            name: Notification.Name("TDSCarKit.willTerminate"), object: nil)'''

HANDLER_OLD = '''    @objc private func backgrounded() {'''

HANDLER_NEW = '''    /// 系统正常终止 App 时（不是从任务切换器划掉）先把上一次的会话收干净。
    @objc private func willTerminate() {
        if running { stop() } else { releaseCarPlayAudioRoute() }
    }
    /// 停止后立刻交还音频通道。CarPlay 会话由 iOS 持有：不主动去激活时，CarPlay 导航提示
    /// 仍会挂在 CarAudio 上直到系统超时。方案二之后我们从不声明音频，hadAudio 恒为 false，
    /// 保活未开启时也不会走到 endMediaSession，所以这里必须无条件释放。
    private func releaseCarPlayAudioRoute() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        log(CWL("已交还音频通道"))
    }
    @objc private func backgrounded() {'''

TERMINATE_OLD = '''        return configuration
    }
}'''

TERMINATE_NEW = '''        return configuration
    }

    /// App 被系统正常终止时主动通知会话收尾；从任务切换器划掉挂起的 App 不会走到这里。
    func applicationWillTerminate(_ application: UIApplication) {
        NotificationCenter.default.post(name: Notification.Name("TDSCarKit.willTerminate"), object: nil)
    }
}'''


def patch(path, pairs):
    text = path.read_text(encoding="utf-8")
    changed = False
    for old, new in pairs:
        if new in text:
            continue
        count = text.count(old)
        if count != 1:
            raise SystemExit(f"{path}: 锚点出现 {count} 次，应为 1 次：{old.splitlines()[0]}")
        text = text.replace(old, new)
        changed = True
    if changed:
        path.write_text(text, encoding="utf-8")
    return changed


def main():
    if len(sys.argv) != 2:
        raise SystemExit("用法：python3 apply_panda_teardown.py <工作树根>")
    root = pathlib.Path(sys.argv[1])
    vc = root / VC
    delegate = root / DELEGATE
    for target in (vc, delegate):
        if not target.is_file():
            raise SystemExit(f"找不到 {target}")

    vc_changed = patch(vc, [
        (STOP_OLD, STOP_NEW),
        (DEINIT_OLD, DEINIT_NEW),
        (OBSERVER_OLD, OBSERVER_NEW),
        (HANDLER_OLD, HANDLER_NEW),
    ])
    delegate_changed = patch(delegate, [(TERMINATE_OLD, TERMINATE_NEW)])

    # 落盘校验：三条新逻辑必须各就位一次，旧的 deinit 不能还留着原样。
    vc_text = vc.read_text(encoding="utf-8")
    delegate_text = delegate.read_text(encoding="utf-8")
    checks = {
        "stop 去激活": "if !preservingBackgroundAudio { releaseCarPlayAudioRoute() }" in vc_text,
        "deinit 兜底": "networkStartupTask?.cancel()\n        try? AVAudioSession.sharedInstance().setActive(false" in vc_text,
        "通知监听": "#selector(willTerminate)" in vc_text,
        "释放函数": vc_text.count("private func releaseCarPlayAudioRoute()") == 1,
        "通知发送": "applicationWillTerminate" in delegate_text,
    }
    for name, ok in checks.items():
        if not ok:
            raise SystemExit(f"校验失败：{name}")

    if vc_changed or delegate_changed:
        print("applied: " + ", ".join(p for p, c in ((VC, vc_changed), (DELEGATE, delegate_changed)) if c))
    else:
        print("already applied: " + VC + ", " + DELEGATE)
    print("verify ok")


if __name__ == "__main__":
    main()
