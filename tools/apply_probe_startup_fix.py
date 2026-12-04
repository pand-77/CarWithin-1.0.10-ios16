#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 探针启动与视频口长度上限修正（接在 apply_panda_probe.py 之后跑）。

两处都是探针自身的 bug：
1. NativeReceiver.start() 第一件事是 stopOnQueue() → pandaProbe.stop() 把 closed 置真，
   start() 里的 guard !closed 于是永远返回，探针一次都起不来（真机日志里零命中）；
2. 辅助帧长度上限 8192 会挡掉 10710 上的裸 H.264 大帧
   （7.62 Mbps / 22 fps，平均单帧 40 KB 左右），被判成“辅助头长度异常”卡死解析。
"""
import io
import os
import sys

TAILING_OUTPUT = os.path.join("App", "TailingOutput.swift")

CLOSED_OLD = "            guard !closed else { return }\n            startedAt = ProcessInfo.processInfo.systemUptime\n"
CLOSED_NEW = ("            // NativeReceiver.start() 第一件事就是 stopOnQueue()，那里会调 stop()；\n"
              "            // 若此处还留 closed 判断，探针永远起不来。\n"
              "            closed = false\n"
              "            startedAt = ProcessInfo.processInfo.systemUptime\n")

SIZE_OLD = "        guard size <= 8_192 else { return nil }\n"
SIZE_NEW = ("        // 视频口 10710 上是裸 H.264：7.6 Mbps / 22 fps 的单帧平均 40 KB 左右，\n"
            "        // 上限按 u16 取满，否则大帧会被判成“辅助头长度异常”而卡死解析。\n"
            "        guard size <= 65_535 else { return nil }\n")

EDITS = [(CLOSED_OLD, CLOSED_NEW), (SIZE_OLD, SIZE_NEW)]


def main(root):
    path = os.path.join(root, TAILING_OUTPUT)
    with io.open(path, encoding="utf-8") as f:
        text = f.read()
    for old, new in EDITS:
        if new in text:
            print("already applied:", TAILING_OUTPUT)
            continue
        if text.count(old) != 1:
            sys.exit("failed: %s pattern found %d times" % (TAILING_OUTPUT, text.count(old)))
        text = text.replace(old, new)
        print("patched:", TAILING_OUTPUT)
    with io.open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else ".")
