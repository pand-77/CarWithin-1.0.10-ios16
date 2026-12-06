#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""熊猫 MINI：视频-only —— CarPlay 只占屏，声音留给 iPhone 自己放。

依据（2026-12-06 实车日志）：
  * CarPlay 会话一建立就是 `当前声音路由：CarPlay车载（CarAudio）`，本 App 的音频输出
    被钉在这条回环上，`CarPlayAudio` 启动播放直接 `OSStatus -50`，一包都没播出去。
  * 只要回复音频流 SETUP 并给出端口，iPhone 就把 CarPlay 的声音送进来，不会在本地播。
    所以「由手机出声」与「申领音频流」互斥。

做法（完全不碰视频协商）：
  A. 熊猫档位下 `audioEnabled` 恒为 false，不再声明“我要出声”；
  B. `/info` 的音频资源、audioFormats、features 音频位保持 iOS 16 补丁的样子——
     iPhone 需要看到音频能力才会进入媒体协商、才会请求 110 视频流；
  C. 收到音频流 SETUP（100/101/102）时不分配端口、不回复，只记一行日志：
     没有端口，iPhone 就不建音频流，CarPlay 的声音回到 iOS 本机播放，
     再按系统蓝牙路由落到车机。这与 PandaPlay 的
     `initial_arbitration_screen_audio_inactive_apps_no_audio_streams` 同义。

静音保活仍由 BackgroundKeepAlive 承担（等同 PandaPlay 的 ProjectionSilentAudioPlayer）。

用法：python3 apply_panda_video_only.py <repo>   幂等。
"""
import pathlib
import re
import sys

MARKER = "已跳过音频流"

AUDIO_ENABLED_PATTERNS = [
    re.compile(r"audioEnabled: soundOutput != \.phone \|\| audioRequiredForInstrument \|\| outputMode == \.zeehoAE5i"),
    re.compile(r"audioEnabled: soundOutput != \.phone \|\| audioRequiredForInstrument"),
]
AUDIO_ENABLED_NEW = "audioEnabled: outputMode != .zeehoAE5i && (soundOutput != .phone || audioRequiredForInstrument)"

# 必须插在“静默接收”块和 audioEnabled 分支之前：CI 里 apply_ios16_audio_formats.py 会先插入
# 一个同样以 !audioEnabled 为条件的静默接收块，插在 audioEnabled 之前会被它抢走。
SKIP_ANCHOR = ('                onLog?(CWL("已请求媒体流 {1}，音频格式 {2}", '
               '[String(describing: type), String(describing: (stream["audioFormat"] as? NSNumber)?.stringValue ?? CWL("无"))]))\n')
SKIP_BLOCK = """                if [100, 101, 102].contains(type.intValue), !audioEnabled {
                    // 熊猫档位：只占屏不出声。一旦回复端口，iPhone 就会把 CarPlay 的声音
                    // 送进 CarAudio 回环（实车表现为 OSStatus -50），所以这里不分配端口、不回复，
                    // 让 iOS 自己在手机上播放，再按系统蓝牙路由落到车机。
                    onLog?(CWL("已跳过音频流 {1}：声音留在 iPhone 本机播放", [String(describing: type)]))
                    continue
                }
"""


def patch(root: pathlib.Path) -> None:
    view = root / "App" / "ReceiverViewController.swift"
    media = root / "App" / "CarPlayMediaSession.swift"

    text = view.read_text(encoding="utf-8")
    if AUDIO_ENABLED_NEW not in text:
        hits = 0
        for pattern in AUDIO_ENABLED_PATTERNS:
            text, count = pattern.subn(AUDIO_ENABLED_NEW, text)
            hits += count
            if hits:
                break
        if hits != 2:
            raise SystemExit(f"A 锚点异常：命中 {hits} 处，期望 2 处")
        view.write_text(text, encoding="utf-8")
        print(f"已关闭熊猫音频申领：{hits} 处")
    else:
        print("A 已是目标态")

    media_text = media.read_text(encoding="utf-8")
    if MARKER in media_text:
        print("C 已是目标态")
    else:
        if media_text.count(SKIP_ANCHOR) != 1:
            raise SystemExit(f"C 锚点异常：命中 {media_text.count(SKIP_ANCHOR)} 处，期望 1 处")
        media_text = media_text.replace(SKIP_ANCHOR, SKIP_ANCHOR + SKIP_BLOCK, 1)
        media.write_text(media_text, encoding="utf-8")
        print("已在 SETUP 阶段跳过音频流")


if __name__ == "__main__":
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
    patch(root)
    for a, b in (("{", "}"), ("(", ")"), ("[", "]")):
        for name in ("ReceiverViewController.swift", "CarPlayMediaSession.swift"):
            s = (root / "App" / name).read_text(encoding="utf-8")
            if s.count(a) != s.count(b):
                raise SystemExit(f"核对失败：{name} 的 {a}{b} 不平衡 {s.count(a)}/{s.count(b)}")
    print("核对：括号平衡正常")