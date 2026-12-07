#!/usr/bin/env python3
"""熊猫档位收尾补丁（第二批）：停止交还音频 + 保活 + 链路常热 + 码率档位 + 精简 + 界面一。

CI 位置不变（audio offload 之后、slim 之前），一次提交一次构建。
幂等：重复执行打印 already applied。
"""
import json
import pathlib
import sys

VC = "App/ReceiverViewController.swift"
DELEGATE = "App/AppDelegate.swift"
TC = "App/TailingConnection.swift"
KEEPALIVE = "App/BackgroundKeepAlive.swift"
PROFILE = "App/TailingDisplayProfile.swift"
XSTRINGS = "App/Localization/Localizable.xcstrings"
ASSETS = ("App/Support/support-wechat.png", "App/Support/support-alipay.png", "App/Support/supporters.json")

VC_PAIRS = [
    ('''        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("已停止")
        log(CWL("CarPlay 接收已停止"))
    }''',
     '''        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("已停止")
        log(CWL("CarPlay 接收已停止"))
        if !preservingBackgroundAudio { releaseCarPlayAudioRoute() }
    }'''),
    ('''    deinit {
        instrumentAutoStartTimer?.invalidate()
        wifiPathMonitor.cancel()
        networkStartupTask?.cancel()
    }''',
     '''    deinit {
        instrumentAutoStartTimer?.invalidate()
        wifiPathMonitor.cancel()
        networkStartupTask?.cancel()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }'''),
    ('''        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)''',
     '''        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(willTerminate),
            name: Notification.Name("TDSCarKit.willTerminate"), object: nil)'''),
    ('''    @objc private func backgrounded() {''',
     '''    /// 系统正常终止 App 时先把上一次的会话收干净。
    @objc private func willTerminate() {
        if running { stop() } else { releaseCarPlayAudioRoute() }
    }
    /// 停止后立刻交还音频通道：方案二下 hadAudio 恒为 false，这里必须无条件释放。
    private func releaseCarPlayAudioRoute() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        log(CWL("已交还音频通道"))
    }
    @objc private func backgrounded() {'''),
    ("        receiver.onFailure = { [weak self] in self?.stop() }\n",
     "        receiver.onFailure = { [weak self] in self?.handleReceiverFailure() }\n"),
    ("    private let keepAlive = BackgroundKeepAlive()\n",
     "    private let keepAlive = BackgroundKeepAlive()\n"
     "    /// 接收器连续重建次数：三次之后停下等用户。\n"
     "    private var receiverFailureRestarts = 0\n"),
    ("        if !restartingAutomatically { networkRestartCount = 0 }\n",
     "        if !restartingAutomatically { networkRestartCount = 0; receiverFailureRestarts = 0 }\n"),
    ("    private func stop(keepVehicleNavigation: Bool = false, preservingBackgroundAudio: Bool = false,\n",
     '''    /// 车机回主页或网络抖动不再整体停止：以前一次抖动全拆、6.4 秒后才回来。
    private func handleReceiverFailure() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background && !self.keepAlive.isRunning {
                self.log(CWL("接收器中断：后台且没有音频保持，停止投屏"))
                self.stop()
                return
            }
            guard self.receiverFailureRestarts < 3 else {
                self.log(CWL("接收器连续中断 3 次，停止投屏等用户处理"))
                self.stop()
                return
            }
            self.receiverFailureRestarts += 1
            self.log(CWL("接收器中断：原地重建接收（第 {1} 次）", [String(describing: self.receiverFailureRestarts)]))
            self.restartCarPlay(reason: CWL("接收器中断，原地重建"), preservingBackgroundAudio: self.keepAlive.isRunning)
        }
    }

    private func stop(keepVehicleNavigation: Bool = false, preservingBackgroundAudio: Bool = false,\n'''),
    ("    private let zeehoAE4iBitrateControl = ChoiceMenu(items: ZeehoBitrate.allCases.map(\\.title))\n",
     "    private let zeehoAE4iBitrateControl = ChoiceMenu(items: ZeehoBitrate.allCases.map(\\.title))\n"
     "    private let pandaBitrateControl = ChoiceMenu(items: ZeehoBitrate.allCases.map(\\.title))\n"),
    ("    private var selectedZeehoAE4iEncodeProfile: ZeehoEncodeProfile {\n",
     "    private var selectedPandaBitrate: ZeehoBitrate {\n"
     "        let options = ZeehoBitrate.allCases\n"
     "        let index = max(0, min(pandaBitrateControl.selectedSegmentIndex, options.count - 1))\n"
     "        return options[index]\n"
     "    }\n"
     "    private var selectedZeehoAE4iEncodeProfile: ZeehoEncodeProfile {\n"),
    ("        zeehoAE4iBitrateControl.addTarget(self, action: #selector(zeehoAE4iSettingsChanged), for: .valueChanged)\n",
     "        zeehoAE4iBitrateControl.addTarget(self, action: #selector(zeehoAE4iSettingsChanged), for: .valueChanged)\n"
     "        let savedPandaBitrate = ZeehoBitrate(rawValue: defaults.integer(forKey: \"pandaBitrate\")) ?? .auto\n"
     "        pandaBitrateControl.selectedSegmentIndex = ZeehoBitrate.allCases.firstIndex(of: savedPandaBitrate) ?? 0\n"
     "        pandaBitrateControl.addTarget(self, action: #selector(pandaQualityChanged), for: .valueChanged)\n"),
    ("    @objc private func zeehoFrameRateChanged() {\n",
     "    @objc private func pandaQualityChanged() {\n"
     "        guard !running else { return }\n"
     "        UserDefaults.standard.set(selectedPandaBitrate.rawValue, forKey: \"pandaBitrate\")\n"
     "        refreshVideoOutputSummary()\n"
     "        reloadVisibleSettings()\n"
     "    }\n"
     "    @objc private func zeehoFrameRateChanged() {\n"),
    ("            config.zeehoBitrate = (outputMode == .zeehoAE4i || outputMode == .zeehoAE6) ? selectedZeehoAE4iBitrate : .auto\n",
     "            config.zeehoBitrate = (outputMode == .zeehoAE4i || outputMode == .zeehoAE6) ? selectedZeehoAE4iBitrate\n"
     "                : (outputMode == .zeehoAE5i ? selectedPandaBitrate : .auto)\n"),
    ("                    SettingsSection(headUnitOutput.selectedTitle, [.info(CWL(\"仪表画面\"), \"\\(size) · H.264 · 目标 \\(selectedZeehoFrameRate.rawValue) FPS\")]),\n",
     "                    SettingsSection(headUnitOutput.selectedTitle, [\n"
     "                        .info(CWL(\"仪表画面\"), \"\\(size) · H.264 · 目标 \\(selectedZeehoFrameRate.rawValue) FPS\"),\n"
     "                        .control(CWL(\"画面码率\"), icon: (\"dial.high.fill\", .systemOrange), pandaBitrateControl)\n"
     "                    ]),\n"),
    ('            .page(CWL("赞赏与支持"), icon: ("hands.sparkles.fill", .systemOrange)) { ContributionsViewController() }\n', ""),
    ('                "thanks": { ContributionsViewController() }, "support": { DeveloperSupportViewController(openAlipayOnEntry: false) }, "support-auto": { DeveloperSupportViewController() },\n', ""),
    ("        if !running { updateNinebotStatus(\"等待启动 CarPlay · 仪表 IP：\\(activeNinebotAddressField.text ?? \"\")\") }\n",
     "        if !running {\n"
     "            let shown = activeNinebotAddressField.text?.isEmpty == false ? activeNinebotAddressField.text! : \"自动获取\"\n"
     "            updateNinebotStatus(\"等待启动 CarPlay · 仪表 IP：\\(shown)\")\n"
     "        }\n"),
    ("        heroStack.backgroundColor = .secondarySystemGroupedBackground\n"
     "        heroStack.layer.cornerRadius = 24; heroStack.layer.cornerCurve = .continuous\n",
     "        heroStack.backgroundColor = .secondarySystemGroupedBackground\n"
     "        heroStack.layer.cornerRadius = 24; heroStack.layer.cornerCurve = .continuous\n"
     "        heroStack.layer.shadowColor = UIColor.black.cgColor\n"
     "        heroStack.layer.shadowOpacity = 0.06\n"
     "        heroStack.layer.shadowRadius = 18\n"
     "        heroStack.layer.shadowOffset = CGSize(width: 0, height: 8)\n"),
    ("        startButton.configuration?.baseBackgroundColor = .systemTeal\n",
     "        startButton.configuration?.baseBackgroundColor = Self.pandaBrandBlue\n"
     "        startButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 56).isActive = true\n"),
    ("    private let startButton = UIButton(type: .system)\n",
     "    private let startButton = UIButton(type: .system)\n"
     "    static let pandaBrandBlue = UIColor(red: 0.10, green: 0.42, blue: 0.96, alpha: 1)\n"),
]

DELEGATE_PAIRS = [
    ('''        return configuration
    }
}''',
     '''        return configuration
    }

    func applicationWillTerminate(_ application: UIApplication) {
        NotificationCenter.default.post(name: Notification.Name("TDSCarKit.willTerminate"), object: nil)
    }
}'''),
]

TC_PAIRS = [
    ("    private var closed = false\n",
     "    private var closed = false\n    private var announcesStop = true\n"),
    ("        let reverse = failure == nil ? reverseControl : nil\n",
     "        let reverse = (failure == nil && announcesStop) ? reverseControl : nil\n"),
    ("    private func fail(_ error: Error) {\n        condition.lock()\n",
     "    private func fail(_ error: Error) {\n        condition.lock()\n        announcesStop = false\n"),
    ("        if isZeeho {\n            for extra in [UInt16(10920), UInt16(10921)]\n",
     "        if isZeeho {\n            for extra in [UInt16(10810), UInt16(10811), UInt16(10920), UInt16(10921)]\n"),
]

KEEPALIVE_PAIRS = [
    ("    /// One second of 8 kHz mono 16-bit silence.\n"
     "    private static let silentWAV: Data = {\n"
     "        let rate: UInt32 = 8_000, samples = rate\n",
     "    /// 44.1 kHz ±1 LSB 抖动：全零采样会被系统当成空闲，A2DP 链路进待机，导航第一句被吞。\n"
     "    private static let silentWAV: Data = {\n"
     "        let rate: UInt32 = 44_100, samples = rate\n"),
    ("        wav.append(Data(count: Int(dataBytes)))\n",
     "        var pcm = [UInt8](repeating: 0, count: Int(dataBytes))\n"
     "        for sample in 0..<Int(samples) where sample % 2 == 1 {\n"
     "            pcm[sample * 2] = 0xFF; pcm[sample * 2 + 1] = 0xFF\n"
     "        }\n"
     "        wav.append(contentsOf: pcm)\n"),
    ("            player.volume = 0\n", "            player.volume = 1\n"),
]

PROFILE_PAIRS = [
    ("    case auto = 0, m12 = 12, m15 = 15, m18 = 18, m24 = 24, m30 = 30\n",
     "    case auto = 0, m2 = 2, m3 = 3, m12 = 12, m15 = 15, m18 = 18, m24 = 24, m30 = 30\n"),
]


def patch(path, pairs):
    text = path.read_text(encoding="utf-8")
    changed = False
    for old, new in pairs:
        # 空替换 = 删除；幂等判据反过来。
        done = old not in text if new == "" else new in text
        if done:
            continue
        count = text.count(old)
        if count != 1:
            raise SystemExit(f"{path}: 锚点出现 {count} 次，应为 1 次：{old.splitlines()[0]}")
        text = text.replace(old, new)
        changed = True
    if changed:
        path.write_text(text, encoding="utf-8")
    return changed


def strip_english(root):
    target = root / XSTRINGS
    if not target.is_file():
        return 0
    data = json.loads(target.read_text(encoding="utf-8"))
    stripped = 0
    for entry in data.get("strings", {}).values():
        localizations = entry.get("localizations") or {}
        if "en" in localizations:
            stripped += 1
            entry["localizations"] = {k: v for k, v in localizations.items() if k != "en"}
        if not (entry.get("localizations") or {}):
            entry.pop("localizations", None)
    if stripped:
        target.write_text(json.dumps(data, ensure_ascii=False, separators=(",", ":")), encoding="utf-8")
    return stripped


def main():
    if len(sys.argv) != 2:
        raise SystemExit("用法：python3 apply_panda_teardown.py <工作树根>")
    root = pathlib.Path(sys.argv[1])
    for name in (VC, DELEGATE, TC, KEEPALIVE, PROFILE):
        if not (root / name).is_file():
            raise SystemExit(f"找不到 {root / name}")

    changed = [name for name, pairs in ((VC, VC_PAIRS), (DELEGATE, DELEGATE_PAIRS), (TC, TC_PAIRS),
                                        (KEEPALIVE, KEEPALIVE_PAIRS), (PROFILE, PROFILE_PAIRS))
               if patch(root / name, pairs)]
    stripped = strip_english(root)
    removed = [name for name in ASSETS if (root / name).is_file() and not (root / name).unlink()]

    vc = (root / VC).read_text(encoding="utf-8")
    tc = (root / TC).read_text(encoding="utf-8")
    ka = (root / KEEPALIVE).read_text(encoding="utf-8")
    pf = (root / PROFILE).read_text(encoding="utf-8")
    al = (root / DELEGATE).read_text(encoding="utf-8")
    checks = {
        "stop 去激活": "if !preservingBackgroundAudio { releaseCarPlayAudioRoute() }" in vc,
        "deinit 兜底": "networkStartupTask?.cancel()\n        try? AVAudioSession.sharedInstance().setActive(false" in vc,
        "通知监听": "#selector(willTerminate)" in vc,
        "释放函数": vc.count("private func releaseCarPlayAudioRoute()") == 1,
        "通知发送": "applicationWillTerminate" in al,
        "失败回调换新": "self?.handleReceiverFailure()" in vc,
        "失败处理函数": vc.count("private func handleReceiverFailure()") == 1,
        "重建计数": vc.count("receiverFailureRestarts") >= 4,
        "失败不发下线": "(failure == nil && announcesStop)" in tc,
        "旁听四端口": "UInt16(10810), UInt16(10811), UInt16(10920), UInt16(10921)" in tc,
        "44.1k 常热": "44_100" in ka and "sample % 2 == 1" in ka,
        "音量满格": "player.volume = 1" in ka,
        "码率两档": "m2 = 2, m3 = 3" in pf,
        "码率控件": vc.count("pandaBitrateControl") >= 4,
        "码率进配置": "outputMode == .zeehoAE5i ? selectedPandaBitrate" in vc,
        "精简入口": "hands.sparkles.fill" not in vc and "ContributionsViewController()" not in vc,
        "仪表 IP 兜底": "自动获取" in vc,
        "界面一": "Self.pandaBrandBlue" in vc and "heroStack.layer.shadowRadius" in vc,
    }
    for name, ok in checks.items():
        if not ok:
            raise SystemExit(f"校验失败：{name}")

    if changed or stripped or removed:
        detail = list(changed)
        if stripped:
            detail.append(f"xcstrings -{stripped}")
        if removed:
            detail.append(f"rm {len(removed)}")
        print("applied: " + ", ".join(detail))
    else:
        print("already applied")
    print("verify ok")


if __name__ == "__main__":
    main()
