#!/usr/bin/env python3
"""CarWithin 1.0.10 —— iOS 16 起流补丁。

内容：
1. App/CarPlayInfo.swift
   - 音频 resource 无条件加入 modes
   - audioFormats / audioLatencies 用 do { } 无条件声明
   - features(audio:) 恒返回完整位图（不再因音频关闭剥掉音频位）
2. App/CarPlayAudio.swift
   - AudioDatagramPort 由 private 改为 internal
3. App/CarPlayMediaSession.swift
   - 音频关闭时分配端口静默接收，数据包直接丢弃
4. App/NativeReceiver.swift
   - /info 下发行加一行诊断日志（displays / features / audioFormats / modes 资源数）
"""
import io
import os
import sys

INFO_SWIFT = os.path.join("App", "CarPlayInfo.swift")
MEDIA_SWIFT = os.path.join("App", "CarPlayMediaSession.swift")
AUDIO_SWIFT = os.path.join("App", "CarPlayAudio.swift")
RECEIVER_SWIFT = os.path.join("App", "NativeReceiver.swift")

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

INFO_LOG = '''            log(CWL("/info 下发：displays={1}，features=0x{2}，audioFormats={3}，modes 资源={4}", [
                String(describing: (info["displays"] as? [Any])?.count ?? -1),
                String(format: "%llx", (info["features"] as? NSNumber)?.uint64Value ?? 0),
                String(describing: (info["audioFormats"] as? [Any])?.count ?? -1),
                String(describing: ((info["modes"] as? [String: Any])?["resources"] as? [Any])?.count ?? -1)]))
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
        INFO_SWIFT,
        '    static func features(audio: Bool) -> UInt64 { audio ? 0x615653aee2 : 0x615653aee2 & ~UInt64(0x10004540a00) }',
        '    // iOS 16：/info 与 Bonjour TXT 里的 features 恒带上音频位。\n'
        '    // iPhone 只要在发现阶段看到「无音频能力」，就不会进入媒体协商，110 视频流永远不会建立。\n'
        '    static func features(audio: Bool) -> UInt64 { _ = audio; return 0x615653aee2 }',
    ),
    (
        AUDIO_SWIFT,
        '\nprivate final class AudioDatagramPort {',
        '\nfinal class AudioDatagramPort {',
    ),
    (
        MEDIA_SWIFT,
        '    private var audio: [Int: CarPlayAudio] = [:]',
        '    private var audio: [Int: CarPlayAudio] = [:];\n'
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
    (
        RECEIVER_SWIFT,
        '            let info = CarPlayInfo.build(configuration)\n',
        '            let info = CarPlayInfo.build(configuration)\n' + INFO_LOG,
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
    print("iOS 16 patch applied")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else ".")
