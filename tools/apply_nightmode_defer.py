#!/usr/bin/env python3
"""CarWithin 1.0.10 —— iOS 16 外观命令延后。

诊断结论：事件通道一建好就发 setNightMode，iPhone 不回包，
拖到 5 秒超时（状态 408）才继续 GET /info，首帧因此晚 5 秒。

改法：外观命令等视频通道建立后再发；视频未建立时只记一行日志。
不影响外观最终生效时间以外的任何行为。
"""
import io
import os
import sys

SESSION_SWIFT = os.path.join("App", "CarPlayMediaSession.swift")

FLUSH_OLD = (
    "    private func flushNightMode() {\n"
    "        guard let night = pendingNightMode, hasEventChannel else { return }\n"
)
FLUSH_NEW = (
    "    private var loggedNightModeDeferral = false\n"
    "    /// iOS 16：事件通道刚连上就发外观命令，iPhone 会拖到 5 秒超时才继续 GET /info，\n"
    "    /// 首帧因此整体晚 5 秒。等视频通道建好后再发，外观只是晚一点生效。\n"
    "    private func flushNightMode() {\n"
    "        guard video != nil || screen != nil else {\n"
    "            if pendingNightMode != nil, !loggedNightModeDeferral {\n"
    "                loggedNightModeDeferral = true\n"
    "                onLog?(CWL(\"外观命令推迟到视频流建立后再发\"))\n"
    "            }\n"
    "            return\n"
    "        }\n"
    "        guard let night = pendingNightMode, hasEventChannel else { return }\n"
)

LEGACY_OLD = (
    "        screen = ScreenStream(secret: secret, connectionID: id, tracksOpeningPicture: false)\n"
)
LEGACY_NEW = LEGACY_OLD + "        flushNightMode()\n"

LEGACY_VIDEO_OLD = (
    "            self.video = connection; self.onLog?(CWL(\"视频 TCP 通道已连接\"))\n"
)
LEGACY_VIDEO_NEW = LEGACY_VIDEO_OLD + "            self.flushNightMode()\n"

VERIFIED_OLD = "        self.screen = screen; video = connection\n"
VERIFIED_NEW = VERIFIED_OLD + "        flushNightMode()\n"

EDITS = [
    (SESSION_SWIFT, FLUSH_OLD, FLUSH_NEW),
    (SESSION_SWIFT, LEGACY_OLD, LEGACY_NEW),
    (SESSION_SWIFT, LEGACY_VIDEO_OLD, LEGACY_VIDEO_NEW),
    (SESSION_SWIFT, VERIFIED_OLD, VERIFIED_NEW),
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
        text = text.replace(old, new)
        with io.open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
        print("patched:", name)


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else ".")