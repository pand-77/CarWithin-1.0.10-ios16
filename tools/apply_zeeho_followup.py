#!/usr/bin/env python3
"""CarWithin 1.0.10 —— AE5i 会话“有问必答 + 帧级监听”补丁。

为什么加（三件事一起做，一次构建验证）：
  1. 官方驾驶伴侣抓包里，`0x10471` 之后收到的第一条是 `0x10610`，并且**回了 `0x10611`**；
     我们只 logInput 不回，随后沉默 12.3 秒被掐断。这是当前最大嫌疑。
     改动：把 default 分支恢复成 1.0.5 的语义——未识别命令一律回空确认。
  2. 官方在 `0x10611` 之后主动推 `0x20320{"cnt":8,"list":[...]}`、`0x201c0`、`0x20330`。
     我们一条都没发。改动：`0x10611` 之后补推一条空列表 `0x20320`（空列表是合法形态）。
  3. 出问题时日志分不清“卡在哪一帧之后多少毫秒”。
     改动：每一帧入站都记 相对毫秒 + 命令字 + 长度 + 前 16 字节，保留字与帧头直接可见。

行为变更只有第 1、2 条；第 3 条只是日志。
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

    if "已回空确认" in text:
        print("已是补丁状态（already applied）")
        return True

    original = text

    # --- A. 会话级状态：已确认集合 + 会话起始时刻 ---------------------------
    text = replace(
        text,
        "        var reverseStarted = false\n"
        "        var reportedUnsupported = false\n",
        "        var reverseStarted = false\n"
        "        var reportedUnsupported = false\n"
        "        // 同一条未识别命令只确认一次，避免和车机来回互相确认。\n"
        "        var ackedCommands = Set<UInt32>()\n"
        "        // 帧间空档是定位“卡在第几帧之后”的唯一线索，所以从会话起点计毫秒。\n"
        "        let sessionStart = Date()\n",
        "会话级状态",
    )

    # --- B. 每帧入站都落一条带毫秒与帧头的日志 -------------------------------
    text = replace(
        text,
        "            var payload = Data()\n"
        "            switch request.command {\n"
        "            case 0x10430 where qianjiang, 0x10630 where qianjiang:\n",
        "            // 帧级监听：保留字、帧头、命令字、长度全部可见，用来确认真实帧格式。\n"
        "            log(\"RX +\\(Int(Date().timeIntervalSince(sessionStart) * 1000))ms 0x\\(String(format: \"%08x\", request.command)) n=\\(request.payload.count) \\(TailingConnection.hexPrefix(request.payload, limit: 16))\")\n"
        "            var payload = Data()\n"
        "            switch request.command {\n"
        "            case 0x10430 where qianjiang, 0x10630 where qianjiang:\n",
        "入站帧监听",
    )

    # --- C. 0x10610 必须回 0x10611，并按官方顺序补推 0x20320 ----------------
    text = replace(
        text,
        "            case 0x20021, 0x20031, 0x204c1, 0x20491, 0x20051, 0x20591, 0x205a1, 0x70000001:\n"
        "                continue // 回应不再回应，避免往返循环。\n",
        "            case 0x20021, 0x20031, 0x204c1, 0x20491, 0x20051, 0x20591, 0x205a1, 0x70000001:\n"
        "                continue // 回应不再回应，避免往返循环。\n"
        "            case 0x10610 where isZeeho:\n"
        "                // 官方抓包：0x10610 → 0x10611，之后才进入主动推送阶段。\n"
        "                // 这里沉默是 12.4 秒被掐断的直接嫌疑。\n"
        "                try replyControl(socket, request, payload: Data())\n"
        "                log(\"媒体就绪 0x10610（\\(request.payload.count) 字节），已回 0x10611\")\n"
        "                do {\n"
        "                    try sendControl(socket, command: 0x20320, identifier: 200,\n"
        "                                    object: [\"cnt\": 0, \"list\": [[String: Any]]()])\n"
        "                    log(\"已主动推送应用列表 0x20320（空列表，cnt=0）\")\n"
        "                } catch {\n"
        "                    log(\"推送 0x20320 失败：\\(error.localizedDescription)\")\n"
        "                }\n"
        "                continue\n",
        "0x10610 回包",
    )

    # --- D. default 恢复 1.0.5 语义：未识别一律回空确认 ---------------------
    text = replace(
        text,
        "                // 车上按键可能从这条通道下来。先记录原始帧，不认识的命令只记日志、不中断会话，\n"
        "                // 方便确认真实字段格式（诊断用，不改变既有行为）。\n"
        "                logInput(String(format: \"会话控制 0x%08x\", request.command), request.payload)\n"
        "                continue\n",
        "                // 1.0.5 的语义：未识别命令一律回空确认，既沉默也不拆链路。\n"
        "                // 1.0.10 在这里退化成只记日志，是相对 1.0.5 的行为回归。\n"
        "                logInput(String(format: \"会话控制 0x%08x\", request.command), request.payload)\n"
        "                if ackedCommands.contains(request.command) {\n"
        "                    log(String(format: \"0x%08x 已确认过，不再回包\", request.command))\n"
        "                    continue\n"
        "                }\n"
        "                ackedCommands.insert(request.command)\n"
        "                try replyControl(socket, request, payload: Data())\n"
        "                log(String(format: \"未识别 0x%08x（%d 字节），已回空确认 0x%08x\",\n"
        "                           request.command, request.payload.count, request.command + 1))\n"
        "                continue\n",
        "default 空确认",
    )

    # --- E. 帧头十六进制辅助函数 -------------------------------------------
    text = replace(
        text,
        "    private func replyControl(_ socket: TailingSocket, _ request: TailingProtocol.Control, payload: Data) throws {\n"
        "        try socket.write(TailingProtocol.control(request.command &+ 1, identifier: request.identifier, payload: payload))\n"
        "    }\n",
        "    private func replyControl(_ socket: TailingSocket, _ request: TailingProtocol.Control, payload: Data) throws {\n"
        "        try socket.write(TailingProtocol.control(request.command &+ 1, identifier: request.identifier, payload: payload))\n"
        "    }\n"
        "\n"
        "    /// 帧级监听用：只取前若干字节，够认出帧头与保留字即可。\n"
        "    private static func hexPrefix(_ data: Data, limit: Int) -> String {\n"
        "        data.prefix(limit).map { String(format: \"%02x\", $0) }.joined(separator: \" \")\n"
        "    }\n",
        "帧头辅助",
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
    print("已应用：0x10610 回包 + 0x20320 空列表 + default 空确认 + 帧级监听")
    return True


if __name__ == "__main__":
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    sys.exit(0 if patch(root) else 1)