#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 熊猫 MINI 本机 CarPlay 不再向 iPhone 声明音频（对齐 PandaPlay）。

问题：`ReceiverViewController` 拼配置时用
    audioEnabled: outputMode == .zeehoAE5i || soundOutput != .phone || audioRequiredForInstrument
把熊猫档位无条件强制成 true。于是 `/info` 声明 audioFormats，iPhone 发起音频 SETUP，
CarPlayMediaSession 分配端口、把声音拉进 CarAudio 虚拟回环，CarPlayAudio 每包都被
AVAudioConverter 以 OSStatus -50 拒绝 —— 结果是手机音乐（另一个 App，走 A2DP）能出声，
CarPlay 的导航/提示音完全没声。

做法：去掉 `.zeehoAE5i` 这一项。熊猫 + 由 iPhone 输出 时 audioEnabled=false，
CarPlayMediaSession 走已有的 `跳过音频流` 分支，iOS 自己播放、按系统路由落到车机蓝牙。
其它档位/其它声音选项行为不变（它们本来就被 soundOutput != .phone 覆盖）。

幂等：重复执行不会重复改。
用法: python3 tools/apply_panda_audio_offload.py <src_dir>
"""
import io
import os
import sys

VIEW_CONTROLLER = os.path.join("App", "ReceiverViewController.swift")

OLD = "audioEnabled: outputMode == .zeehoAE5i || soundOutput != .phone || audioRequiredForInstrument,"
NEW = "audioEnabled: soundOutput != .phone || audioRequiredForInstrument,"

ANCHOR_OLD = "    private var audioRequiredForInstrument: Bool {"
ANCHOR_NEW = (
    "    // 熊猫 MINI（本机 CarPlay）：不再强制 audioEnabled。\n"
    "    // 「由 iPhone 输出」= 不向 iPhone 声明音频，CarPlay 的声音留在系统里按路由走（车机蓝牙 A2DP）。\n"
    "    // 一旦声明，声音会被拉进 CarAudio 虚拟回环，交给本机解码，实测每包 OSStatus -50，等于无声。\n"
    "    // 对齐 PandaPlay 的 screen_audio_inactive_apps_no_audio_streams 策略。\n"
) + ANCHOR_OLD


def main(root):
    path = os.path.join(root, VIEW_CONTROLLER)
    with io.open(path, encoding="utf-8") as f:
        text = f.read()

    if NEW in text and OLD not in text:
        print("already applied:", VIEW_CONTROLLER)
    else:
        count = text.count(OLD)
        if count != 2:
            sys.exit("failed: %s pattern found %d times (expect 2)" % (VIEW_CONTROLLER, count))
        text = text.replace(OLD, NEW)
        print("patched: audioEnabled x%d" % count)

    if ANCHOR_NEW not in text:
        if text.count(ANCHOR_OLD) != 1:
            sys.exit("failed: anchor found %d times" % text.count(ANCHOR_OLD))
        text = text.replace(ANCHOR_OLD, ANCHOR_NEW)
        print("patched: comment anchor")

    with io.open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)

    # 落盘校验：旧表达式必须彻底消失，新表达式必须出现两次。
    with io.open(path, encoding="utf-8") as f:
        check = f.read()
    if OLD in check:
        sys.exit("verify failed: legacy expression still present")
    if check.count(NEW) != 2:
        sys.exit("verify failed: new expression count %d" % check.count(NEW))
    print("verify ok")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else ".")
