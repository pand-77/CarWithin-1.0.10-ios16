#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 把 1.0.5( v13 ) 已经验证过的「iOS 16 音频声明 + 静默接收」搬过来。

1.0.5 那棵树的原文（已对真机验证过，日志有首帧）：
    App/CarPlayInfo.swift:
        音频 resource 无条件加入 modes
        audioFormats / audioLatencies 用 do { } 无条件声明
    App/CarPlayMediaSession.swift:
        if [100,101,102].contains(type.intValue), !audioEnabled { … 分配 data/control 两个
        AudioDatagramPort，收下的包直接丢弃，照常回 dataPort/controlPort/streamConnectionID }
        teardown 时 silentAudio.values.forEach { $0.data.stop(); $0.control.stop() }
    App/CarPlayAudio.swift:
        AudioDatagramPort 由 private 改为 internal（跨文件使用）

注意：1.0.5 没有改 CarPlayInfo.features(audio:)，这里也不改，保持一致。
"""
import io
import os
import sys

INFO_SWIFT = os.path.join("App", "CarPlayInfo.swift")
MEDIA_SWIFT = os.path.join("App", "CarPlayMediaSession.swift")
AUDIO_SWIFT = os.path.join("App", "CarPlayAudio.swift")

SILENT_BLOCK = '''                if [100, 101, 102].contains(type.intValue), !audioEnabled {
                    guard let connectionID = stream["streamConnectionID"] as? NSNumber else {
                        throw ProtocolError.malformed(CWL("音频 SETUP 字段"))
                    }
                    silentAudio[type.intValue]?.data.stop()
                    silentAudio[type.intValue]?.control.stop()
                    let silentData = try AudioDatagramPort(queue: queue, peerAddress: peerAddress)
                    let silentControl = try AudioDatagramPort(queue: queue, peerAddress: peerAddress)
                    silentData.onPacket = { _ in }
                    silentControl.onPacket = { _ in }
                    silentAudio[type.intValue] = (silentData, silentControl)
                    replies.append(["type": type, "dataPort": silentData.port, "controlPort": silentControl.port,
                                    "streamConnectionID": connectionID])
                    onLog?(CWL("音频流 {1} 静默接收（输出关闭，端口 {2} 已分配）", [String(describing: type), String(describing: silentData.port)]))
                    continue
                }
'''

EDITS = [
    (
        INFO_SWIFT,
        '        var resources = [resource]\n'
        '        if config.audioEnabled { var audio = resource; audio["resourceID"] = 2; resources.append(audio) }',
        '        // iOS 16：音频 resource 无条件声明，否则 iPhone 不会请求 110 视频流。\n'
        '        var resources = [resource]\n'
        '        var audioResource = resource; audioResource["resourceID"] = 2; resources.append(audioResource)',
    ),
    (
        INFO_SWIFT,
        '        if config.audioEnabled {\n'
        '            // Wireless CarPlay requires a compressed codec for every interactive',
        '        do {\n'
        '            // iOS 16：音频关闭时仍然声明音频格式。iPhone 需要看到音频资源才会请求 110 视频流，\n'
        '            // 实际请求到的音频流在 CarPlayMediaSession 里静默接收、不输出。\n'
        '            // Wireless CarPlay requires a compressed codec for every interactive',
    ),
    (
        AUDIO_SWIFT,
        '\nprivate final class AudioDatagramPort {',
        '\nfinal class AudioDatagramPort {',
    ),
    (
        MEDIA_SWIFT,
        '    private var audio: [Int: CarPlayAudio] = [:]',
        '    private var audio: [Int: CarPlayAudio] = [:]\n'
        '    /// 音频关闭时仍然接受音频流，分配端口静默接收，收下的包直接丢弃。\n'
        '    private var silentAudio: [Int: (data: AudioDatagramPort, control: AudioDatagramPort)] = [:]',
    ),
    (
        MEDIA_SWIFT,
        '                if [100, 101, 102].contains(type.intValue), audioEnabled {',
        SILENT_BLOCK + '                if [100, 101, 102].contains(type.intValue), audioEnabled {',
    ),
    (
        MEDIA_SWIFT,
        '        audio.values.forEach { $0.stop() }; audio.removeAll()',
        '        audio.values.forEach { $0.stop() }; audio.removeAll()\n'
        '        silentAudio.values.forEach { $0.data.stop(); $0.control.stop() }; silentAudio.removeAll()',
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
    print("iOS 16 audio-declaration + silent-receive patch applied")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else ".")
