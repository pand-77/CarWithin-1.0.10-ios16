#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 让 AE5i（极核 6.2 / PXC）档应答 0x00010470，并旁听 10920/10921。

真车日志证据（00:02:10 那次“极核 AE5i Pro 6.2 寸”）：
  02:11.112  TCP10922 已回连
  02:11.129  仪表报告 HUName="EC-GJ-6858"
  02:11.143  极核已发送开始投屏通知
  02:11.308  [输入诊断] 会话控制 0x00010470 28947 字节（{"cmds":[{"FunId":...}]}）
  02:23.448  TCP10711 已回连 —— 12 秒之后
  02:23.456  仪表会话已关闭（0 字节）

0x00010470 在 TailingConnection 里落在 default 分支：只 logInput、continue，**不回 ack**。
而 TailingProtocol.zeehoExtensionReply 的名单只放了 zeehoSEPlus / zeehoAE4i 的 0x103b0，
AE5i 档不在名单里，所以那条功能清单没人应答，车机等 12 秒后去敲 10711，敲不通就撒手。

本补丁做两件事：
  A. 让 .zeehoAE5i 对 0x10470 回 cmd+1 的空 ack（identifier 回显），与官方 MotoPlay 语义一致；
  B. 旁听 10920/10921：只记录“车机是否来连、首 8 字节是什么”，不参与协商，
     确认这台车机到底是 10710/10711 这套，还是 10920/10921 那套布局。
"""
import os
import re
import sys

PROTOCOL_SWIFT = os.path.join("App", "TailingProtocol.swift")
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
    proto_path = os.path.join(root, PROTOCOL_SWIFT)
    conn_path = os.path.join(root, CONNECTION_SWIFT)

    with open(proto_path, "r", encoding="utf-8") as handle:
        proto = handle.read()
    with open(conn_path, "r", encoding="utf-8") as handle:
        conn = handle.read()

    if "accepted = request.command == 0x10470" in proto and "private func observe(_ server: TailingSocket" in conn:
        print("已是补丁状态（already applied）")
        return True

    original_proto, original_conn = proto, conn

    proto = replace(
        proto,
        "        guard profile == .zeehoSEPlus || (profile == .zeehoAE4i && request.command == 0x103b0) else { return nil }\n",
        "        // 熊猫 MINI 车机（HUName EC-GJ-6858）在 10922 上会下发 0x00010470 功能清单\n"
        "        // （28947 字节 JSON），要一个 cmd+1 的空 ack 才继续；AE5i 档原来不在名单里，\n"
        "        // 车机等 12 秒后去敲 10711 一次就放弃。\n"
        "        let accepted: Bool\n"
        "        switch profile {\n"
        "        case .zeehoSEPlus: accepted = true\n"
        "        case .zeehoAE4i: accepted = request.command == 0x103b0\n"
        "        case .zeehoAE5i: accepted = request.command == 0x10470\n"
        "        case .tailing43, .zeeho62, .zeehoAE2: accepted = false\n"
        "        }\n"
        "        guard accepted else { return nil }\n",
        "zeehoExtensionReply 名单",
    )

    conn = replace(
        conn,
        "        log(\"\\(dashboard) TCP 已监听 \\(localIP):\\(ports.control)/\\(ports.auxiliary)/\\(ports.video)，正在协商\")\n",
        "        log(\"\\(dashboard) TCP 已监听 \\(localIP):\\(ports.control)/\\(ports.auxiliary)/\\(ports.video)，正在协商\")\n"
        "        // 旁听 10920/10921：只确认车机会不会走另一家的端口布局，不参与协商。\n"
        "        if isZeeho {\n"
        "            for extra in [UInt16(10920), UInt16(10921)]\n"
        "            where extra != ports.control && extra != ports.auxiliary && extra != ports.video {\n"
        "                guard let server = try? TailingSocket.create() else { continue }\n"
        "                do { try server.listen(localIP: localIP, port: extra) }\n"
        "                catch { server.close(); continue }\n"
        "                log(\"旁听 TCP\\(extra) 已就绪（只记录，不参与协商）\")\n"
        "                DispatchQueue.global(qos: .userInitiated).async { [self] in observe(server, port: extra) }\n"
        "            }\n"
        "        }\n",
        "旁听口注册",
    )

    conn = replace(
        conn,
        "    private func accept(_ server: TailingSocket, port: UInt16) {\n",
        "    /// 旁听口：接受后只读最多 8 字节，记录完立刻断开，绝不参与协商。\n"
        "    private func observe(_ server: TailingSocket, port: UInt16) {\n"
        "        while true {\n"
        "            let socket: TailingSocket\n"
        "            do { socket = try server.accept(remoteIP: targetIP) }\n"
        "            catch { log(\"旁听 TCP\\(port) 结束：\\(error.localizedDescription)\"); return }\n"
        "            log(\"旁听 TCP\\(port) 收到回连\")\n"
        "            DispatchQueue.global(qos: .userInitiated).async { [self] in\n"
        "                defer { socket.close() }\n"
        "                do {\n"
        "                    let head = try socket.readExactly(8, timeout: 3)\n"
        "                    log(\"[旁听] TCP\\(port) 首 8 字节：\\(head.map { String(format: \"%02x\", $0) }.joined(separator: \" \"))\")\n"
        "                } catch {\n"
        "                    log(\"[旁听] TCP\\(port) 没有任何字节就断开\")\n"
        "                }\n"
        "            }\n"
        "        }\n"
        "    }\n"
        "\n"
        "    private func accept(_ server: TailingSocket, port: UInt16) {\n",
        "observe 实现",
    )

    if failures:
        print("补丁未应用，锚点不匹配：")
        for item in failures:
            print("  -", item)
        return False

    if proto == original_proto and conn == original_conn:
        print("没有可改的内容（already applied）")
        return True

    with open(proto_path, "w", encoding="utf-8") as handle:
        handle.write(proto)
    with open(conn_path, "w", encoding="utf-8") as handle:
        handle.write(conn)
    print("已应用：AE5i 应答 0x10470 + 旁听 10920/10921")
    return True


if __name__ == "__main__":
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    sys.exit(0 if patch(root) else 1)
