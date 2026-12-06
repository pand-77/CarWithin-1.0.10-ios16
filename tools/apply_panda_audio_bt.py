#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 熊猫 MINI：声音走蓝牙（A2DP），不走 Wi-Fi。

现状：
  - 声音设置选「由 iPhone 输出」时 `audioEnabled = soundOutput != .phone` 为 false，
    而 iOS 16 补丁又把音频 resource 无条件声明出去、并在 CarPlayMediaSession 里静默接收丢包，
    结果是「广告有音频、实际不出声」，日志里那句「音频已关闭」就是这个。
  - 就算开了音频，`CarPlayAudio` 一旦发现输出路由是本机虚拟的 CarAudio，
    会强制 `overrideOutputAudioPort(.speaker)`，把声音按回手机扬声器，蓝牙没法接管。

改法（PandaPlay 的目标：视频走 Wi-Fi，声音落到车机蓝牙）：
  1. 熊猫这一档在「由 iPhone 输出」下也声明音频，让 CarPlay 真的把 PCM 送上来，
     由 CarPlayAudio 解码后用 AVAudioEngine 放到当前路由；
  2. 音频会话加上 `.allowBluetoothA2DP` —— `.playAndRecord` 下不显式允许，A2DP 拿不到路由；
  3. 如果当前输出里已经有蓝牙端口（A2DP/HFP/LE），就不再强制改回扬声器；
     没有蓝牙时才保留原来的扬声器兜底。

说明：PandaPlay 本体是「只占屏、音频不申领」，靠 iPhone 自己把声音路由到蓝牙；
我们这边不能直接照抄，因为 iOS 16 补丁靠「广告音频 resource」才让 iPhone 下发 110 视频流。
所以取等价效果：声明音频 -> 自己渲染 -> 输出到 A2DP。

验证：日志里会打「音频输出路由：...」，出现 BluetoothA2DPOutput 就是走蓝牙了，
且不再出现「改走扬声器」。
风险：A2DP 有 100–300 ms 延迟，导航播报会慢半拍；Wi-Fi 与蓝牙同在 2.4G，
噪流可能被挤，先按 30 FPS 观察有没掉帧。
"""
import os
import re
import sys

VIEW_SWIFT = os.path.join("App", "ReceiverViewController.swift")
AUDIO_SWIFT = os.path.join("App", "CarPlayAudio.swift")

failures = []


def replace(text, old, new, label, expected=1):
    count = text.count(old)
    if count == expected:
        return text.replace(old, new)
    pattern = re.compile(r"\s*".join(re.escape(part) for part in re.split(r"[ \t\n]+", old)))
    hits = list(pattern.finditer(text))
    if len(hits) != expected:
        failures.append("%s（原文命中 %d 次，正则命中 %d 次，期望 %d）" % (label, count, len(hits), expected))
        return text
    for hit in reversed(hits):
        text = text[:hit.start()] + new + text[hit.end():]
    return text


def patch(root):
    view_path = os.path.join(root, VIEW_SWIFT)
    audio_path = os.path.join(root, AUDIO_SWIFT)

    with open(view_path, "r", encoding="utf-8") as handle:
        view = handle.read()
    with open(audio_path, "r", encoding="utf-8") as handle:
        audio = handle.read()

    already = (
        "allowBluetoothA2DP" in audio
        and "音频输出已交给蓝牙" in audio
        and view.count("|| outputMode == .zeehoAE5i,") == 2
    )
    if already:
        print("已是补丁状态（already applied）")
        return True

    original_view, original_audio = view, audio

    # --- A. 熊猫这一档在「由 iPhone 输出」下也声明音频 ----------------
    view = replace(
        view,
        "audioEnabled: soundOutput != .phone || audioRequiredForInstrument,",
        "audioEnabled: soundOutput != .phone || audioRequiredForInstrument || outputMode == .zeehoAE5i,",
        "audioEnabled 声明音频",
        expected=2,
    )

    # --- B. 音频会话允许 A2DP ------------------------------------------
    if "allowBluetoothA2DP" not in audio:
        audio = replace(
            audio,
            "                var options: AVAudioSession.CategoryOptions = needsDuplexCategory ? [.defaultToSpeaker] : []\n",
            "                var options: AVAudioSession.CategoryOptions = needsDuplexCategory ? [.defaultToSpeaker] : []\n"
            "                // .playAndRecord 下不显式允许 A2DP，蓝牙耳机/车机就拿不到音频路由。\n"
            "                options.insert(.allowBluetoothA2DP)\n",
            "A2DP 选项",
        )

    # --- C. 有蓝牙端口就不要抢回扬声器 ----------------------------------
    if "bluetoothPorts" not in audio:
        audio = replace(
            audio,
            "                if session.currentRoute.outputs.contains(where: { $0.portType == .carAudio }) {\n",
            "                let bluetoothPorts: Set<AVAudioSession.Port> = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE]\n"
            "                if session.currentRoute.outputs.contains(where: { bluetoothPorts.contains($0.portType) }) {\n"
            "                    onLog?(CWL(\"音频输出已交给蓝牙，不再改走扬声器\"))\n"
            "                } else if session.currentRoute.outputs.contains(where: { $0.portType == .carAudio }) {\n",
            "蓝牙优先",
        )

    if failures:
        print("补丁未应用，锚点不匹配：")
        for item in failures:
            print("  -", item)
        return False

    if view == original_view and audio == original_audio:
        print("没有可改的内容（already applied）")
        return True

    with open(view_path, "w", encoding="utf-8") as handle:
        handle.write(view)
    with open(audio_path, "w", encoding="utf-8") as handle:
        handle.write(audio)
    print("已应用：熊猫档声明音频 + A2DP 允许 + 蓝牙优先不改扬声器")
    return True


if __name__ == "__main__":
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    sys.exit(0 if patch(root) else 1)
