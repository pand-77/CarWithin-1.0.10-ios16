#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 补上 iOS 16 的「音频声明」兼容。

背景（A 包 1.0.5+ios16fix 的日志原文）：
    iOS 16 兼容：音频关闭时仍在 /info 声明音频格式；iPhone 请求的音频流会被跳过，不会出声

1.0.10 在 App 里关掉音频时，/info 会同时把 audioFormats、modes 里的音频 resource
以及 features 里的音频能力位全部去掉。iOS 16 在配件没有声明音频时会停在媒体协商
之前——连 SETUP(streams) 都不发，于是 RECORD 之后永远等不到视频（日志停在
“已接受 CarPlay RECORD，正在等待视频”）。

改法：能力照旧全部声明，音频是否真的出声交给媒体会话判断。
"""
import io
import os
import sys

INFO_SWIFT = os.path.join("App", "CarPlayInfo.swift")
MEDIA_SWIFT = os.path.join("App", "CarPlayMediaSession.swift")

EDITS = [
    (
        INFO_SWIFT,
        '    static func features(audio: Bool) -> UInt64 { audio ? 0x615653aee2 : 0x615653aee2 & ~UInt64(0x10004540a00) }',
        '    // iOS 16 在配件未声明音频能力时会停在媒体协商之前，连视频流都不请求。\n'
        '    // 因此这里始终声明完整能力（含音频位）；是否真的出声由 CarPlayMediaSession 决定。\n'
        '    static func features(audio: Bool) -> UInt64 { 0x615653aee2 }',
    ),
    (
        INFO_SWIFT,
        '        var resources = [resource]\n'
        '        if config.audioEnabled { var audio = resource; audio["resourceID"] = 2; resources.append(audio) }',
        '        // iOS 16 兼容：音频关闭时也在 modes 里保留音频资源，避免 iPhone 提前放弃协商。\n'
        '        var resources = [resource]\n'
        '        var audioResource = resource; audioResource["resourceID"] = 2; resources.append(audioResource)',
    ),
    (
        INFO_SWIFT,
        '        if config.audioEnabled {\n'
        '            // Wireless CarPlay requires a compressed codec for every interactive',
        '        do {\n'
        '            // iOS 16 兼容：音频关闭时仍在 /info 声明音频格式（iPhone 请求的音频流会被跳过）。\n'
        '            // Wireless CarPlay requires a compressed codec for every interactive',
    ),
    (
        MEDIA_SWIFT,
        '                if [100, 101, 102].contains(type.intValue), audioEnabled {',
        '                if [100, 101, 102].contains(type.intValue) {\n'
        '                    // iOS 16 兼容：音频关闭时也要应答音频 SETUP，否则整个 SETUP 会被判失败。',
    ),
    (
        MEDIA_SWIFT,
        '                    let microphonePort = requestsMicrophone ? (stream["dataPort"] as? NSNumber).flatMap { UInt16(exactly: $0.intValue) }.flatMap { $0 > 0 ? $0 : nil } : nil',
        '                    let microphonePort = (audioEnabled && requestsMicrophone) ? (stream["dataPort"] as? NSNumber).flatMap { UInt16(exactly: $0.intValue) }.flatMap { $0 > 0 ? $0 : nil } : nil',
    ),
    (
        MEDIA_SWIFT,
        '                    // Keep calls and Siri on the iPhone; only intended playback goes to LAN viewers.\n'
        '                    if let onBrowserAudio, !requestsMicrophone, !["telephony", "speechrecognition"].contains(audioType) {',
        '                    if !audioEnabled {\n'
        '                        // 音频关闭：照常解码但把结果丢掉，既不出声也不占用音频会话。\n'
        '                        output.onBrowserAudio = { _, _ in }\n'
        '                        onLog?(CWL("音频流 {1} 已应答但被跳过（iOS 16 兼容，不出声）", [String(describing: type)]))\n'
        '                    } else if let onBrowserAudio, !requestsMicrophone, !["telephony", "speechrecognition"].contains(audioType) {',
    ),
]


def main(root):
    for name, old, new in EDITS:
        path = os.path.join(root, name)
        with io.open(path, encoding="utf-8") as f:
            text = f.read()
        if new in text:
            print("already applied:", name)
            continue
        if text.count(old) != 1:
            sys.exit("failed: %s pattern found %d times" % (name, text.count(old)))
        with io.open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write(text.replace(old, new))
        print("patched:", name)
    print("iOS 16 audio-declaration patch applied")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else ".")
