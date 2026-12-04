#!/usr/bin/env python3
"""CarWithin 1.0.10 —— AE5i 会话的可见性补丁（不加功能，只让日志说清三件事）。

为什么加：
  1. 00:02 那次 AE5i 会话里，`0x00020000` 到达后我们连发 6 条能力/投屏通知，
     全程静默；车机若在其中某一条之后就不动了，日志里根本分不出来。
  2. 10711 那次回连只留下一句“仪表会话已关闭”，没有存活时长。
     8 ms 断开和 200 ms 断开是完全不同的含义（前者是被拒，后者是等超时）。
  3. 控制通道上的已知命令（0x10010 / 0x103e0 / 0x20000 ...）原来一条都不落日志，
     只有不认识的才走 logInput。

改动全部是 log 语句，不改任何协议行为。
"""
import os
import re
import sys

CONNECTION_SWIFT = os.path.join("App", "TailingConnection.swift")

failures = []


def replace(text, old, new, label):
    if old in text and text.count(old) == 1:
        return text.replace(old, new, 1)
    if old in text:
        failures.append("%s（命中 %d 次）" % (label, text.count(old)))
        return text
    # 兜底：锚点里的空白（缩进/换行/多余空格）不该让补丁失效
    pattern = re.compile(r"\s*".join(re.escape(part) for part in re.split(r"[ \t\n]+", old)))
    hits = list(pattern.finditer(text))
    if len(hits) != 1:
        failures.append(label)
        return text
    return text[:hits[0].start()] + new + text[hits[0].end():]

def patch(root):
    path = os.path.join(root, CONNECTION_SWIFT)
    with open(path, "r", encoding="utf-8") as handle:
        text = handle.read()

    if "能力与投屏通知已发送完毕" in text:
        print("已是补丁状态（already applied）")
        return True

    original = text

    # --- A. 控制通道逐条落日志 + 能力通知前后加边界 -------------------------
    text = replace(
        text,
        "            try replyControl(socket, request, payload: payload)\n"
        "            if request.command == 0x20000 && !reverseStarted {\n"
        "                reverseStarted = true\n",
        "            // 已知命令原来一条都不记，车机停在半路时无法定位是哪一条之后停的。\n"
        "            if request.command != 0x70000000 {\n"
        "                log(\"控制通道 ← 0x\\(String(format: \"%08x\", request.command))（\\(request.payload.count) 字节）\")\n"
        "            }\n"
        "            try replyControl(socket, request, payload: payload)\n"
        "            if request.command == 0x20000 && !reverseStarted {\n"
        "                reverseStarted = true\n"
        "                log(\"仪表请求开屏通道 0x20000，开始回送能力与投屏通知\")\n",
        "控制通道日志",
    )

    text = replace(
        text,
        "                if isZeeho { try startZeehoMirror(socket) }\n"
        "                startHeartbeat(socket)\n"
        "            }\n",
        "                if isZeeho { try startZeehoMirror(socket) }\n"
        "                startHeartbeat(socket)\n"
        "                log(\"能力与投屏通知已发送完毕（0x204c0 / 0x20020 / 0x20030 / 0x20050 / 0x205a0 / 0x20590）\")\n"
        "            }\n",
        "能力通知边界日志",
    )

    # --- B. 通道断开时记录存活时长 -----------------------------------------
    text = replace(
        text,
        "                    DispatchQueue.global(qos: .userInitiated).async { [self] in\n"
        "                        do {\n"
        "                            if port == ports.auxiliary { try auxiliary(socket) }\n"
        "                            else { try control(socket) }\n"
        "                        } catch {\n"
        "                            let channel = port == ports.auxiliary ? CWL(\"媒体控制 TCP{1}\", [String(describing: port)]) : CWL(\"会话控制 TCP{1}\", [String(describing: port)])\n"
        "                            fail(TailingError.channel(channel, error))\n"
        "                        }\n"
        "                    }\n",
        "                    DispatchQueue.global(qos: .userInitiated).async { [self] in\n"
        "                        let began = Date()\n"
        "                        do {\n"
        "                            if port == ports.auxiliary { try auxiliary(socket) }\n"
        "                            else { try control(socket) }\n"
        "                        } catch {\n"
        "                            let channel = port == ports.auxiliary ? CWL(\"媒体控制 TCP{1}\", [String(describing: port)]) : CWL(\"会话控制 TCP{1}\", [String(describing: port)])\n"
        "                            // 8 ms 断开是被拒，200 ms 断开是在等超时，两者含义完全不同。\n"
        "                            log(\"\\(channel) 断开：存活 \\(Int(Date().timeIntervalSince(began) * 1000)) ms（\\(error.localizedDescription)）\")\n"
        "                            fail(TailingError.channel(channel, error))\n"
        "                        }\n"
        "                    }\n",
        "通道存活时长",
    )

    if failures:
        print("补丁未应用，锚点不匹配：")
        for item in failures:
            print("  -", item)
        return False

    if text == original:
        print("没有可改的内容（already applied）")
        return True

    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
    print("已应用：控制通道逐条日志 + 能力通知边界 + 通道存活时长")
    return True


if __name__ == "__main__":
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    sys.exit(0 if patch(root) else 1)
