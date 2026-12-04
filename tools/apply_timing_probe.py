#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 起流耗时探针。

只加日志，不改协议行为：
1. start() 记下会话起点（systemUptime）
2. respond() 里每个 RTSP 请求打一行「+N ms」（跳过 /feedback 免得刷屏）
3. 第一帧视频到达时打「首帧到达：启动后 N ms」
"""
import io
import os
import sys

RECEIVER_SWIFT = os.path.join("App", "NativeReceiver.swift")

PROPS = '    private var generation = UUID()\n'
PROPS_NEW = PROPS + \
    '    private var sessionStartUptime: TimeInterval?\n' \
    '    private var loggedFirstVideo = false\n'

START_OLD = '            self.stopOnQueue()\n'
START_NEW = '            self.stopOnQueue()\n' \
    '            self.sessionStartUptime = ProcessInfo.processInfo.systemUptime\n' \
    '            self.loggedFirstVideo = false\n'

RESPOND_OLD = ('    private func respond(_ request: RTSPRequest, state: SessionState, configuration: ReceiverConfiguration,\n'
               '                         identity: AccessoryIdentity) throws -> RTSPResponse {\n')
RESPOND_NEW = RESPOND_OLD + \
    '        let requestPath = request.target.components(separatedBy: "?").first ?? request.target\n' \
    '        if requestPath != "/feedback", let start = sessionStartUptime {\n' \
    '            log(CWL("RTSP {1} {2}（+{3} ms）", [request.method, requestPath,\n' \
    '                String(format: "%.0f", (ProcessInfo.processInfo.systemUptime - start) * 1000)]))\n' \
    '        }\n'

VIDEO_OLD = ('                media.onVideo = { [weak self, weak media, weak state] data, codec in\n'
             '                    guard let self, let media, !self.usesKoveVideoLifecycle || state?.media === media else { return }\n')
VIDEO_NEW = VIDEO_OLD + \
    '                    if !self.loggedFirstVideo {\n' \
    '                        self.loggedFirstVideo = true\n' \
    '                        let elapsed = self.sessionStartUptime.map { (ProcessInfo.processInfo.systemUptime - $0) * 1000 } ?? 0\n' \
    '                        self.log(CWL("首帧到达：启动后 {1} ms（{2} 字节）", [String(format: "%.0f", elapsed), String(describing: data.count)]))\n' \
    '                    }\n'

EDITS = [
    (RECEIVER_SWIFT, PROPS, PROPS_NEW),
    (RECEIVER_SWIFT, START_OLD, START_NEW),
    (RECEIVER_SWIFT, RESPOND_OLD, RESPOND_NEW),
    (RECEIVER_SWIFT, VIDEO_OLD, VIDEO_NEW),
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
    print("timing probe applied")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else ".")
