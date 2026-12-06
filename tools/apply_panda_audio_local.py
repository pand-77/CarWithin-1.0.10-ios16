#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""熊猫 MINI：CarPlay 的声音固定由本机（iPhone 扬声器）播放，不交给蓝牙。

背景（2026-12-06 实车 + 本机日志）：

* `apply_panda_video_only.py` 把音频 SETUP 整个掐掉了，想让声音“留在手机”。
  实测相反：CarPlay 里的导航一声都没有。CarPlay 的 App 音频只有“车机音频通道”
  一个出口，iOS 不会回落到手机扬声器，也不会转给 A2DP。断端口 = 彻底没声。
* 参照物 PandaPlay 也没做这件事：它的二进制里 `AVAudioEngine` / `AudioConverter` /
  `AudioQueue` / `audioFormats` / `audioType` 全是 0，只有一个
  `ProjectionSilentAudioPlayer` 占着 `.playback + mixWithOthers`，等于“不放 CarPlay 的声音”。

所以走回上游自带的通路：申领音频流 → `CarPlayAudio` 收包解密解码 →
`AVAudioEngine` 播放到**本机扬声器**，之后声音怎么出去不再管。

三处改动：

A. 熊猫档位重新申领音频（`audioEnabled` 恒真，两处构建 configuration 的地方）。
   `CarPlayInfo` 里的 `audioFormats` / `audioLatencies` 本来就挂在 `config.audioEnabled`
   上，这一条会一并打开；`CarPlayMediaSession` 的原始音频分支也才会构造 `CarPlayAudio`。

B. 播放路由改成“固定本机”：
   上游在 `CarPlayAudio` 里会先看当前路由——蓝牙优先（`音频输出已交给蓝牙`），
   否则 `carAudio` 时 override 到扬声器。现在按要求去掉蓝牙分支，**无条件**
   `overrideOutputAudioPort(.speaker)`，同时不再申请 `.allowBluetoothA2DP`，
   车机蓝牙即使连着也不会把这段声音接走。

C. 同时修掉 `OSStatus -50` 的来源：上游在 `carAudio` 分支里会先把类别升到
   `.playAndRecord` 再 override。同机 CarPlay 下对一个只有输出的虚拟路由做这套
   操作，参数校验直接 -50。改成只有真要麦克风的流（Siri/通话回传）才用双工类别，
   纯播放流保持 `.playback` 就能 override 到扬声器。

刻意不动：麦克风链路、`onBrowserAudio` 回灌、资源与 features 位（上一版已放在恒真状态）。

用法：python3 apply_panda_audio_local.py <repo>   幂等。
"""
import pathlib
import sys

VIEW = "App/ReceiverViewController.swift"
AUDIO = "App/CarPlayAudio.swift"

MARKER = "CarPlay 音频固定在 iPhone 扬声器播放"

ROUTE_OLD = (
    "                let bluetoothPorts: Set<AVAudioSession.Port> = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE]\n"
    "                if session.currentRoute.outputs.contains(where: { bluetoothPorts.contains($0.portType) }) {\n"
    "                    onLog?(CWL(\"音频输出已交给蓝牙，不再改走扬声器\"))\n"
    "                } else if session.currentRoute.outputs.contains(where: { $0.portType == .carAudio }) {\n"
    "                    // In the same-device session CarAudio is our own virtual CarPlay receiver.\n"
    "                    // Feeding decoded audio back into that route leaves the physical speaker silent.\n"
    "                    if session.category != .playAndRecord {\n"
    "                        try session.setCategory(.playAndRecord, mode: .default, options: options.union(.defaultToSpeaker))\n"
    "                    }\n"
    "                    do {\n"
    "                        try session.overrideOutputAudioPort(.speaker)\n"
    "                        Self.hasSpeakerOverride = true\n"
    "                        onLog?(CWL(\"本机音频避开 CarPlay 路由，改用 iPhone 扬声器\"))\n"
    "                    } catch {\n"
    "                        Self.deactivateSessionIfIdle()\n"
    "                        throw error\n"
    "                    }\n"
    "                }\n"
)

ROUTE_NEW = (
    "                // 熊猫档位：CarPlay 的声音固定交给本机（iPhone 扬声器），不交给蓝牙。\n"
    "                // 这里不再按当前路由分支——车机蓝牙即使连着，也把输出拉回扬声器。\n"
    "                do {\n"
    "                    try session.overrideOutputAudioPort(.speaker)\n"
    "                    Self.hasSpeakerOverride = true\n"
    "                    onLog?(CWL(\"" + MARKER + "（不走蓝牙）\"))\n"
    "                } catch {\n"
    "                    // 少数系统版本不允许在 .playback 下 override：退回双工类别 + defaultToSpeaker，\n"
    "                    // 效果同样是强制扬声器，且不抛错，免得整条音频流跟着停摆。\n"
    "                    do {\n"
    "                        try session.setCategory(.playAndRecord, mode: .default, options: options.union(.defaultToSpeaker))\n"
    "                        Self.hasSpeakerOverride = true\n"
    "                        onLog?(CWL(\"" + MARKER + "（双工类别回退）\"))\n"
    "                    } catch {\n"
    "                        Self.deactivateSessionIfIdle()\n"
    "                        throw error\n"
    "                    }\n"
    "                }\n"
)

EDITS = [
    # A. 熊猫档位重新申领音频（两处）
    (
        VIEW,
        "audioEnabled: outputMode != .zeehoAE5i && (soundOutput != .phone || audioRequiredForInstrument)",
        "audioEnabled: outputMode == .zeehoAE5i || soundOutput != .phone || audioRequiredForInstrument",
    ),
    # C1. 只有真要麦克风的流才用双工类别
    (
        AUDIO,
        "                let needsDuplexCategory = microphone != nil || Self.hasSpeakerOverride\n",
        "                // 只有真要麦克风的流（Siri/通话回传）才用双工类别；纯播放流保持 .playback。\n"
        "                // 同机 CarPlay 下把 .playback 提成 .playAndRecord 再 override 到扬声器，会直接 -50。\n"
        "                let needsDuplexCategory = microphone != nil\n",
    ),
    # B0. 不再申请 A2DP
    (
        AUDIO,
        "                // .playAndRecord 下不显式允许 A2DP，蓝牙耳机/车机就拿不到音频路由。\n"
        "                options.insert(.allowBluetoothA2DP)\n",
        "                // 熊猫档位不把 CarPlay 声音交给蓝牙：连 A2DP 都不申请。\n",
    ),
    # B1. 固定本机：去掉蓝牙/路由判断，无条件 override 到扬声器
    (AUDIO, ROUTE_OLD, ROUTE_NEW),
]


def patch(root: pathlib.Path) -> None:
    for name, old, new in EDITS:
        path = root / name
        text = path.read_text(encoding="utf-8")
        if new in text:
            continue
        count = text.count(old)
        expect = 2 if old.startswith("audioEnabled: outputMode != .zeehoAE5i") else 1
        if count != expect:
            raise SystemExit(f"锚点异常：{name} 命中 {count} 处，期望 {expect} 处：{old.strip().splitlines()[0][:56]}")
        path.write_text(text.replace(old, new), encoding="utf-8")
        print(f"已打补丁：{name}（{count} 处）")

    view = (root / VIEW).read_text(encoding="utf-8")
    if view.count("audioEnabled: outputMode == .zeehoAE5i ||") != 2:
        raise SystemExit("核对失败：熊猫档位没有恢复音频申领")
    if "audioEnabled: outputMode != .zeehoAE5i" in view:
        raise SystemExit("核对失败：仍有旧的不申领写法")

    audio = (root / AUDIO).read_text(encoding="utf-8")
    if "let needsDuplexCategory = microphone != nil || Self.hasSpeakerOverride" in audio:
        raise SystemExit("核对失败：双工类别判断没改掉")
    if "options.insert(.allowBluetoothA2DP)" in audio:
        raise SystemExit("核对失败：仍在申请 A2DP")
    if "bluetoothPorts" in audio or "音频输出已交给蓝牙" in audio:
        raise SystemExit("核对失败：蓝牙优先分支还在")
    if audio.count("try session.overrideOutputAudioPort(.speaker)") != 1:
        raise SystemExit("核对失败：扬声器 override 不唯一")
    if MARKER not in audio:
        raise SystemExit("核对失败：缺少固定本机播放日志")


if __name__ == "__main__":
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
    patch(root)
    for a, b in (("{", "}"), ("(", ")"), ("[", "]")):
        for name in (VIEW, AUDIO):
            s = (root / name).read_text(encoding="utf-8")
            if s.count(a) != s.count(b):
                raise SystemExit(f"核对失败：{name} 的 {a}{b} 不平衡 {s.count(a)}/{s.count(b)}")
    print("核对：括号平衡正常")