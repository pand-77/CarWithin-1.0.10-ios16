#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""熊猫 MINI：画面我拿，声音留在 iPhone（CarPlay 不接管音频输出）。

目标只有一句话：CarPlay 连上以后，声音源仍然归手机，由手机自己播放，再按系统
蓝牙路由送到车机。做法就是让这台“车机”不接音频流——一旦接了端口，iOS 就把
CarPlay 的声音钉在 `CarAudio` 回环上，本机 `AVAudioEngine` 启动直接 `OSStatus -50`，
结果是手机和车机都不出声（2026-12-06 实车日志）。

`apply_ios16_audio_formats.py` 为了保住 110 视频协商，把音频广告改成了无条件：
    * modes 里无条件塞音频 resource
    * audioFormats / audioLatencies 用 do{} 无条件声明
    * features(audio:) 恒返回完整位图
于是「音频已关闭」的情况下 iPhone 仍然发起 100/101/102 的 SETUP，被静默接收块
分配端口接住，声音全进了回环。

本脚本在它之后运行，只动两处：
  A. 熊猫档位 audioEnabled 恒 false（不再声明“我要出声”）；
  B. audioFormats / audioLatencies 挂回 config.audioEnabled —— 熊猫档位下不声明码型表，
     iPhone 就没有可填的 (type, audioType, audioFormat) 三元组，不会发起音频 SETUP；
  C. 兜底：万一仍有音频 SETUP 过来，只记日志、不分配端口、不回复（删掉静默接收块）。

刻意保留不动的：音频 resource 与 features 音频位。PandaPlay 之所以能“整块不带音频”
还出画面，是因为它在 iOS 16 上另有一步 seed 仲裁
（`car_h264_ios16_controller_screen_seed_no_audio_v5`、
`receiver_initial_arbitration_scope=seed_not_received_ownership`）；我们没复刻那一步，
所以不去动 110 视频协商赖以成立的能力位图，只撤“具体码型”这一层。

用法：python3 apply_panda_video_only.py <repo>   幂等。
"""
import pathlib
import re
import sys

MARKER = "已跳过音频流"
SILENT_MARKER = "静默接收（输出关闭"
SILENT_PROPERTY = ("    /// 音频关闭时仍然接受音频流，分配端口静默接收，收下的包直接丢弃。\n"
                   "    private var silentAudio: [Int: (data: AudioDatagramPort, control: AudioDatagramPort)] = [:];\n")
SILENT_STOP = "\n        silentAudio.values.forEach { $0.data.stop(); $0.control.stop() }; silentAudio.removeAll()"

AUDIO_ENABLED_PATTERNS = [
    re.compile(r"audioEnabled: soundOutput != \.phone \|\| audioRequiredForInstrument \|\| outputMode == \.zeehoAE5i"),
    re.compile(r"audioEnabled: soundOutput != \.phone \|\| audioRequiredForInstrument"),
]
AUDIO_ENABLED_NEW = "audioEnabled: outputMode != .zeehoAE5i && (soundOutput != .phone || audioRequiredForInstrument)"

# 必须排在“静默接收”块和 audioEnabled 分支之前，否则会被同条件的静默块抢走。
SETUP_ANCHOR = ('                onLog?(CWL("已请求媒体流 {1}，音频格式 {2}", '
                '[String(describing: type), String(describing: (stream["audioFormat"] as? NSNumber)?.stringValue ?? CWL("无"))]))\n')
SILENT_HEAD = "                if [100, 101, 102].contains(type.intValue), !audioEnabled {"
SKIP_BLOCK = """                if [100, 101, 102].contains(type.intValue), !audioEnabled {
                    // 熊猫档位：只占屏不出声。回复端口就等于把 CarPlay 的声音拉进 CarAudio 回环，
                    // 所以这里不分配端口、不回复，让 iOS 自己在手机上播放，再按系统路由落到蓝牙。
                    // 对齐 PandaPlay：screen_audio_inactive_apps_no_audio_streams。
                    onLog?(CWL("已跳过音频流 {1}：声音留在 iPhone 本机播放", [String(describing: type)]))
                    continue
                }
"""

INFO_EDITS = [
    # 只撤“具体码型表”：resource 与 features 位保持原样，避免动到 110 视频协商的既有前提。
    # 依据：本仓库早前结论是「iOS 16 看不到音频资源/音频位就不进媒体协商」，
    # 而 PandaPlay 是整包自研、另有 iOS 16 的 seed 仲裁（car_h264_ios16_controller_screen_seed_no_audio_v5），
    # 我们没有那一步，所以只做风险最小的那一半改动。
    (
        '        do {\n'
        '            // iOS 16：音频关闭时仍然声明音频格式。iPhone 需要看到音频资源才会请求 110 视频流，\n'
        '            // 实际请求到的音频流在 CarPlayMediaSession 里静默接收、不输出。\n'
        '            // Wireless CarPlay requires a compressed codec for every interactive',
        '        if config.audioEnabled {\n'
        '            // 熊猫档位：不声明 audioFormats / audioLatencies，iPhone 拿不到码型就不会发起音频 SETUP。\n'
        '            // 音频 resource 与 features 音频位保持不动，避免影响 110 视频协商。\n'
        '            // Wireless CarPlay requires a compressed codec for every interactive',
    ),
]


def replace_block(text: str, head: str, new: str) -> str:
    """把以 head 开头的整段 if 块（按花括号配对）替换成 new。"""
    start = text.index(head)
    brace = text.index("{", start)
    depth, i = 0, brace
    while i < len(text):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                break
        i += 1
    end = text.index("\n", i) + 1
    return text[:start] + new + text[end:]


def patch(root: pathlib.Path) -> None:
    view = root / "App" / "ReceiverViewController.swift"
    info = root / "App" / "CarPlayInfo.swift"
    media = root / "App" / "CarPlayMediaSession.swift"

    # A. 熊猫档位不申领音频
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
        print(f"A 已关闭熊猫音频申领：{hits} 处")
    else:
        print("A 已是目标态")

    # B/D. 撤回无条件音频广告
    info_text = info.read_text(encoding="utf-8")
    if all(new in info_text for _, new in INFO_EDITS):
        print("B 已是目标态")
    else:
        changed = skipped = 0
        for old, new in INFO_EDITS:
            if new in info_text:
                continue
            if info_text.count(old) == 1:
                info_text = info_text.replace(old, new, 1)
                changed += 1
            else:
                # 基底没有 apply_ios16_audio_formats 的无条件广告，本项无需处理
                skipped += 1
        if changed:
            info.write_text(info_text, encoding="utf-8")
            print(f"B 已撤回音频广告 {changed} 项" + (f"（{skipped} 项基底已是条件式）" if skipped else ""))
        else:
            print(f"B 无需修改（{skipped} 项基底已是条件式）")

    # C. 音频 SETUP 不接端口
    media_text = media.read_text(encoding="utf-8")
    had_skip = SKIP_BLOCK in media_text
    # 旧版本可能已经插过一份跳过块，先清掉，避免重复。
    media_text = media_text.replace(SKIP_BLOCK, "")
    if SILENT_HEAD in media_text:
        media_text = replace_block(media_text, SILENT_HEAD, SKIP_BLOCK)
        print("C 已用“跳过”替换静默接收块（不分配端口）")
    elif had_skip:
        media_text = media_text.replace(SETUP_ANCHOR, SETUP_ANCHOR + SKIP_BLOCK, 1)
        print("C 已是目标态")
    else:
        if media_text.count(SETUP_ANCHOR) != 1:
            raise SystemExit(f"C 锚点异常：命中 {media_text.count(SETUP_ANCHOR)} 处，期望 1 处")
        media_text = media_text.replace(SETUP_ANCHOR, SETUP_ANCHOR + SKIP_BLOCK, 1)
        print("C 已在 SETUP 日志后插入跳过块")
    # 顺手清掉静默接收块留下的属性与停止清理，避免留无用状态
    media_text = media_text.replace(SILENT_PROPERTY, "").replace(SILENT_STOP, "")
    media.write_text(media_text, encoding="utf-8")

    if SILENT_MARKER in media.read_text(encoding="utf-8"):
        raise SystemExit("C 核对失败：静默接收块仍存在")


if __name__ == "__main__":
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
    patch(root)
    for a, b in (("{", "}"), ("(", ")"), ("[", "]")):
        for name in ("ReceiverViewController.swift", "CarPlayMediaSession.swift", "CarPlayInfo.swift"):
            s = (root / "App" / name).read_text(encoding="utf-8")
            if s.count(a) != s.count(b):
                raise SystemExit(f"核对失败：{name} 的 {a}{b} 不平衡 {s.count(a)}/{s.count(b)}")
    print("核对：括号平衡正常")