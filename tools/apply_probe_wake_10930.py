#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 探针补上 10930 探测（关键缺口）。

真车日志证据（CarWithin-diagnostics.txt）：
  1. 探针档跑 45 秒，车机 192.168.0.1 连了 10711 共 218 次，每次 0 字节、约 206 ms 断开。
  2. 同样这张网里，极核档启动后 +22 ms 就收到 TCP10922 回连，车机自报 HUName="EC-GJ-6858"，
     并下发 0x00010470 / 28947 字节 JSON（{"cmds":[{"FunId":...}]}）。
  3. 差别只有一处：极核档会先向 仪表:10930 发探测帧 0x70000010（PxcConnection / PxcAutoStartProbe），
     仪表回 0x70000011 {"status":true} 之后才回连 10922。探针从来不敲门，所以车机永远不连 10922。

本补丁给探针补三件事：
  A. 启动后向网关（本机 IP 的 .1）:10930 发 0x70000010 探测，最多 3 次，间隔 1.2 s；
  B. 0x00010470 到达时按官方 MotoPlay 语义回空 ack 0x00010471（identifier 回显），不再静默；
  C. 带 16 字节头且载荷以 '{' 开头的帧，按 UTF-8 记前 512 字节 —— 那条 28 KB JSON 的 FunId 清单才看得见；
  D. 10711 这种每 200 ms 一次的连接/断开日志按端口节流，别再把日志刷爆。
"""
import os
import re
import sys

OUTPUT_SWIFT = os.path.join("App", "TailingOutput.swift")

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
    path = os.path.join(root, OUTPUT_SWIFT)
    with open(path, "r", encoding="utf-8") as handle:
        text = handle.read()
    original = text

    if "private func wakeOnce(localAddress: String, gateway: String) {" in text:
        print("已是补丁状态（already applied）")
        return True

    # --- 属性 -------------------------------------------------------------
    text = replace(
        text,
        "    private var closed = false\n"
        "    private var startedAt = ProcessInfo.processInfo.systemUptime\n",
        "    private var closed = false\n"
        "    private var startedAt = ProcessInfo.processInfo.systemUptime\n"
        "    /// 10930 探测走独立队列：它是阻塞式 socket，不能占住接受连接的 queue。\n"
        "    private let wakeQueue = DispatchQueue(label: \"CarWithin.pandaProbe.wake\", qos: .userInitiated)\n"
        "    private var wakeAttempts = 0\n"
        "    private var acknowledgedJSON: [Int32: Bool] = [:]\n"
        "    private var connectCounts: [UInt16: Int] = [:]\n"
        "    private var closeCounts: [UInt16: Int] = [:]\n",
        "属性块",
    )

    # --- 启动日志文案 + 唤起 ------------------------------------------------
    text = replace(
        text,
        "            log(\"熊猫探针已监听 \\(opened) 个端口（10700–10730、10900–10940）：接受任意来源 IP，只记录不回包\")\n"
        "            state(\"熊猫探针就绪 · \\(opened) 个端口 · 等待车机回连\")\n",
        "            log(\"熊猫探针已监听 \\(opened) 个端口（10700–10730、10900–10940）：接受任意来源 IP，只记录；\"\n"
        "                + \"仅对 0x00010470 回空 ack，另发一次 10930 探测\")\n"
        "            state(\"熊猫探针就绪 · \\(opened) 个端口 · 等待车机回连\")\n"
        "            wakeControl(localAddress: localAddress)\n",
        "启动处唤起调用",
    )

    # --- 10930 探测实现 -----------------------------------------------------
    text = replace(
        text,
        "    private func open(port: UInt16, address: String) throws {\n",
        "    /// 车机只有在收到 10930 探测帧（0x70000010）之后才会回连 10922 控制通道。\n"
        "    /// 前几轮探针只监听不敲门，所以车机永远只在自己敲 10711。\n"
        "    private func wakeControl(localAddress: String) {\n"
        "        var parts = localAddress.split(separator: \".\").map(String.init)\n"
        "        guard parts.count == 4, Int(parts[3]) != nil else {\n"
        "            log(\"熊猫探针：本机地址 \\(localAddress) 推不出网关，跳过 10930 探测\")\n"
        "            return\n"
        "        }\n"
        "        parts[3] = \"1\"\n"
        "        let gateway = parts.joined(separator: \".\")\n"
        "        wakeAttempts = 0\n"
        "        wakeOnce(localAddress: localAddress, gateway: gateway)\n"
        "    }\n"
        "\n"
        "    private func wakeOnce(localAddress: String, gateway: String) {\n"
        "        wakeAttempts += 1\n"
        "        let attempt = wakeAttempts\n"
        "        wakeQueue.async { [weak self] in\n"
        "            guard let self else { return }\n"
        "            var accepted = false\n"
        "            do {\n"
        "                let socket = try TailingSocket.create()\n"
        "                defer { socket.close() }\n"
        "                try socket.connect(localIP: localAddress, remoteIP: gateway, port: 10930, timeout: 0.8)\n"
        "                let body = try TailingProtocol.json([\"phoneType\": \"iOS\",\n"
        "                                                     \"packageName\": Bundle.main.bundleIdentifier ?? \"CarWithin\"])\n"
        "                try socket.write(TailingProtocol.control(0x70000010, payload: body), timeout: 1.5)\n"
        "                self.log(\"熊猫探针：已向 \\(gateway):10930 发送投屏探测（第 \\(attempt) 次）\")\n"
        "                let reply = try TailingProtocol.readControl { count in\n"
        "                    guard count <= 1_024 else { throw TailingError.protocolFailure(CWL(\"探测应答过长\")) }\n"
        "                    return try socket.readExactly(count, timeout: 1.5)\n"
        "                }\n"
        "                accepted = reply.command == 0x70000011\n"
        "                let text = String(decoding: reply.payload, as: UTF8.self)\n"
        "                self.log(\"熊猫探针：10930 回答 cmd=0x\\(String(format: \"%08x\", reply.command)) \\(text)\")\n"
        "            } catch {\n"
        "                self.log(\"熊猫探针：10930 探测第 \\(attempt) 次失败：\\(error.localizedDescription)\")\n"
        "            }\n"
        "            if accepted || attempt >= 3 || self.closed { return }\n"
        "            self.queue.asyncAfter(deadline: .now() + 1.2) { [weak self] in\n"
        "                guard let self, !self.closed else { return }\n"
        "                self.wakeOnce(localAddress: localAddress, gateway: gateway)\n"
        "            }\n"
        "        }\n"
        "    }\n"
        "\n"
        "    private func open(port: UInt16, address: String) throws {\n",
        "10930 探测实现",
    )

    # --- 回连日志节流 -------------------------------------------------------
    text = replace(
        text,
        "            buffers[client] = Data(); frames[client] = 0; ports[client] = port\n"
        "            log(\"熊猫探针：\\(stamp()) TCP\\(port) 收到回连，来自 \\(peer):\\(peerPort)\")\n",
        "            buffers[client] = Data(); frames[client] = 0; ports[client] = port\n"
        "            let connects = (connectCounts[port] ?? 0) + 1\n"
        "            connectCounts[port] = connects\n"
        "            if connects <= 5 || connects % 50 == 0 {\n"
        "                log(\"熊猫探针：\\(stamp()) TCP\\(port) 收到回连（该口第 \\(connects) 次），来自 \\(peer):\\(peerPort)\")\n"
        "            }\n",
        "回连日志节流",
    )

    # --- 断开日志节流 -------------------------------------------------------
    text = replace(
        text,
        "        let table = counts[fd] ?? [:]\n"
        "        let tail = table.isEmpty ? \"无完整帧\" : distribution(table)\n"
        "        log(\"熊猫探针：\\(stamp()) TCP\\(ports[fd] ?? 0) 连接结束（\\(reason)，共 \\(frames[fd] ?? 0) 帧：\\(tail)）\")\n",
        "        let table = counts[fd] ?? [:]\n"
        "        let tail = table.isEmpty ? \"无完整帧\" : distribution(table)\n"
        "        let port = ports[fd] ?? 0\n"
        "        let closes = (closeCounts[port] ?? 0) + 1\n"
        "        closeCounts[port] = closes\n"
        "        // 车机在 10711 上每 200 ms 连一次断一次：只有带帧或前几次值得逐条看。\n"
        "        if !table.isEmpty || closes <= 5 || closes % 50 == 0 {\n"
        "            log(\"熊猫探针：\\(stamp()) TCP\\(port) 连接结束（\\(reason)，共 \\(frames[fd] ?? 0) 帧：\\(tail)，该口第 \\(closes) 次断开）\")\n"
        "        }\n",
        "断开日志节流",
    )

    # --- JSON 载荷 + 0x470 空 ack ------------------------------------------
    text = replace(
        text,
        "        // 同类命令前 5 条逐条记，之后每 50 条记一条：车机刷拉帧命令时不把日志冲爆。\n",
        "        // 0x00010470 是车机下发的功能清单（28947 字节 JSON），官方 MotoPlay 语义是回空 ack，\n"
        "        // 极核档不认识这条命令直接抛错退出，才有“未支持的协商命令”。\n"
        "        if frame.command == 0x0001_0470, frame.header == 16, acknowledgedJSON[fd] == nil {\n"
        "            acknowledgedJSON[fd] = true\n"
        "            replyAcknowledge(fd, port: port, buffer: buffer)\n"
        "        }\n"
        "        if frame.header == 16, buffer.count > frame.header {\n"
        "            // 只取这一帧自己的载荷：buffer 里可能还排着后续帧。\n"
        "            let bodyLength = frame.total - frame.header\n"
        "            let body = buffer.dropFirst(frame.header).prefix(min(512, bodyLength))\n"
        "            if body.first == 0x7b {  // 0x7b 是左花括号，车机 0x00010470 的载荷就是 JSON\n"
        "                let text = String(decoding: body, as: UTF8.self)\n"
        "                log(\"熊猫探针：\\(stamp()) TCP\\(port) JSON 载荷 \\(bodyLength) 字节：\\(text)\")\n"
        "            }\n"
        "        }\n"
        "        // 同类命令前 5 条逐条记，之后每 50 条记一条：车机刷拉帧命令时不把日志冲爆。\n",
        "JSON 载荷与 ack 入口",
    )

    # --- ack 实现 -----------------------------------------------------------
    text = replace(
        text,
        "    private func distribution(_ table: [Int: Int]) -> String {\n",
        "    /// 回显 identifier 的空 ack：cmd+1、len=16、无载荷。\n"
        "    private func replyAcknowledge(_ fd: Int32, port: UInt16, buffer: Data) {\n"
        "        guard buffer.count >= 16 else { return }\n"
        "        let head = [UInt8](buffer.prefix(16))\n"
        "        let identifier = UInt32(head[12]) | UInt32(head[13]) << 8\n"
        "            | UInt32(head[14]) << 16 | UInt32(head[15]) << 24\n"
        "        do {\n"
        "            let data = try TailingProtocol.control(0x0001_0471, identifier: identifier)\n"
        "            let sent = data.withUnsafeBytes { raw -> Int in\n"
        "                guard let base = raw.baseAddress else { return -1 }\n"
        "                return send(fd, base, raw.count, 0)\n"
        "            }\n"
        "            log(\"熊猫探针：\\(stamp()) TCP\\(port) 已对 0x00010470 回空 ack 0x00010471（id=\\(identifier)，写入 \\(sent) 字节）\")\n"
        "        } catch {\n"
        "            log(\"熊猫探针：\\(stamp()) TCP\\(port) 回 ack 失败：\\(error.localizedDescription)\")\n"
        "        }\n"
        "    }\n"
        "\n"
        "    private func distribution(_ table: [Int: Int]) -> String {\n",
        "ack 实现",
    )

    # --- 清理时一并重置 -----------------------------------------------------
    text = replace(
        text,
        "        counts[fd] = nil; nextSummary[fd] = nil; chunkLogs[fd] = nil; rawLogged[fd] = nil\n",
        "        counts[fd] = nil; nextSummary[fd] = nil; chunkLogs[fd] = nil; rawLogged[fd] = nil\n"
        "        acknowledgedJSON[fd] = nil\n",
        "断开清理",
    )

    if failures:
        print("补丁未应用，锚点不匹配：")
        for item in failures:
            print("  -", item)
        return False

    if text == original:
        print("已是补丁状态（already applied）")
        return True

    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
    print("已应用：10930 探测 + 0x10470 空 ack + JSON 载荷 + 连接日志节流")
    return True


if __name__ == "__main__":
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    sys.exit(0 if patch(root) else 1)
