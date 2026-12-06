#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""熊猫 MINI：车机回主页 / 退出投屏页后的保活与自动重连（仅极核 AE5i 这一路）。

现象：车机端点一次主页再回到 CarPlay 页面，画面不再出现，必须停一次再启动。

原因：车机离开投屏页会拆掉 10922/10711/10710 三条 TCP，`TailingConnection.fail()`
把 closed 置真并关掉全部 socket，而 `ZeehoOutput.Session.start()` 只跑一次、没有
重连循环——链路一断就彻底结束，App 里状态还挂着“已连接”。

本补丁：
  A. Session 里把连接参数留档，连接改成每次尝试新建（旧对象已经 closed，不能复用）；
  B. start() 外面套一层保活重试：断开后按 0.5s → 1s → 2s 退避重连，不限次数，
     直到用户主动停止（cancel 后 active 为假，循环退出）；
  C. 每次重连都先 requestKeyframe()，让 CarPlay 侧立刻产出一个 IDR，
     重连后第一帧就是关键帧；控制通道重新握手时会自动重推 0x20320 应用列表，
     触摸也随新连接自动恢复。

用法：python3 apply_panda_mini_reconnect.py <repo>   幂等。
"""

import pathlib
import sys

MARKER = "车机已离开投屏页面，正在保活等待其返回"

OLD_STATUS = '        private var status = ""\n'

OLD_PROPS = "        private let connection: TailingConnection\n"

NEW_PROPS = """        private var connection: TailingConnection
        // 连接参数留档：车机拆掉 TCP 后旧对象已 closed，重连必须新建一个。
        private let localIP: String
        private let targetIP: String
        private let profile: TailingDisplayProfile
        private let phone: TailingPhoneInfo
        private let qianjiang: Bool
        private let onInput: ((ZeehoInputEvent) -> Void)?
"""

OLD_INIT = """            self.connection = TailingConnection(localIP: localAddress, targetIP: targetAddress,
                profile: profile, phone: phone, qianjiang: qianjiang, onInput: onInput, log: onLog)
"""

NEW_INIT = """            self.localIP = localAddress
            self.targetIP = targetAddress
            self.profile = profile
            self.phone = phone
            self.qianjiang = qianjiang
            self.onInput = onInput
            self.connection = TailingConnection(localIP: localAddress, targetIP: targetAddress,
                profile: profile, phone: phone, qianjiang: qianjiang, onInput: onInput, log: onLog)
"""

NEW_START = '''        func start() {
            report(CWL("正在连接极核仪表…"))
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var attempt = 0
                while active {
                    do {
                        try runOnce()
                        break
                    } catch {
                        guard active else { break }
                        // 长时间正常投屏后再断开，把退避重置，回连仍然从 0.5 秒起步。
                        if ProcessInfo.processInfo.systemUptime - connectedAt > 20 { attempt = 0 }
                        // 车机回主页、退出投屏页、再点回来都会拆掉 10922/10711/10710 这几条 TCP。
                        // 这种断开不等于用户停止投屏：保持监听、退避重连，车机回来后画面自动恢复。
                        attempt += 1
                        onLog(CWL("极核链路中断：{1}，第 {2} 次重连", [String(describing: error.localizedDescription), String(describing: attempt)]))
                        if attempt == 1 { report(CWL("车机已离开投屏页面，正在保活等待其返回…")) }
                        // 先要一个新 IDR：重连成功后第一帧就是关键帧，避免黑屏等 1 秒。
                        requestKeyframe()
                        connection.close()
                        Thread.sleep(forTimeInterval: min(0.5 * Double(attempt), 2.0))
                        connection = makeConnection()
                    }
                }
                connection.close()
                queue.async { [self] in close() }
            }
        }

        private func makeConnection() -> TailingConnection {
            TailingConnection(localIP: localIP, targetIP: targetIP, profile: profile, phone: phone,
                qianjiang: qianjiang, onInput: onInput, log: onLog)
        }

        // 一次完整的“连接 + 推流”尝试；抛错交给 start() 的保活循环重连。
        private func runOnce() throws {
'''


def dedent_block(block: str, spaces: int) -> str:
    out = []
    for line in block.split("\n"):
        if not line.strip():
            out.append(line)
        else:
            assert line.startswith(" " * spaces), line[:40]
            out.append(line[spaces:])
    return "\n".join(out)


def patch(path: pathlib.Path) -> bool:
    text = path.read_text(encoding="utf-8")
    if MARKER in text:
        print(f"跳过（已是目标态）：{path}")
        return False

    # A. 记录最近一次连上的时刻，用于判断“长时间正常投屏后再断开”
    if OLD_STATUS not in text:
        raise SystemExit("锚点未命中：status 属性")
    text = text.replace(OLD_STATUS, OLD_STATUS.rstrip("\n") + "\n        private var connectedAt = 0.0\n", 1)

    # A2. 属性留档
    if OLD_PROPS not in text:
        raise SystemExit("锚点未命中：connection 属性")
    text = text.replace(OLD_PROPS, NEW_PROPS, 1)

    # B. init 里存参数
    if OLD_INIT not in text:
        raise SystemExit("锚点未命中：init 里构造 connection")
    text = text.replace(OLD_INIT, NEW_INIT, 1)

    # C. start() 拆成 保活循环 + runOnce()
    start_at = text.index("        func start() {\n")
    body_head = "                    let size = try connection.start()\n"
    body_at = text.index(body_head, start_at)
    body_end = text.index("                } catch {\n                    if active {\n", body_at)
    moved = text[body_at:body_end]
    # 去掉 body 末尾的空行，避免 runOnce 里多出一堆空行
    moved = moved.rstrip("\n")
    moved = dedent_block(moved, 8)
    moved = moved.replace("                    let size = try connection.start()",
                          "            let size = try connection.start()", 1)
    moved = moved.replace("if active {\n                onLog(\"极核使用兼容转码",
                          "if active {\n                onLog(\"极核使用兼容转码")
    tail = "\n        }\n\n        private var active: Bool"
    end_of_start = text.index("                connection.close()\n                queue.async { [self] in close() }\n            }\n        }\n", body_at)
    before = text[:start_at]
    after = text[text.index("        private var active: Bool", end_of_start):]
    text = before + NEW_START + moved + "\n        }\n\n" + after
    anchor = "            let size = try connection.start()\n            guard active else { return }\n"
    if anchor not in text:
        raise SystemExit("锚点未命中：runOnce 起点")
    text = text.replace(anchor, anchor + "            connectedAt = ProcessInfo.processInfo.systemUptime\n", 1)
    path.write_text(text, encoding="utf-8")
    print(f"已打补丁：{path}")
    return True


if __name__ == "__main__":
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
    target = root / "App" / "ZeehoOutput.swift"
    if not target.exists():
        raise SystemExit(f"找不到 {target}")
    patch(target)
    text = target.read_text(encoding="utf-8")
    if "func runOnce() throws" not in text or "makeConnection()" not in text:
        raise SystemExit("核对失败：runOnce / makeConnection 缺失")
    for a, b in [("{", "}"), ("(", ")"), ("[", "]")]:
        if text.count(a) != text.count(b):
            raise SystemExit(f"核对失败：{a}{b} 不平衡 {text.count(a)} vs {text.count(b)}")
    print("核对：runOnce / makeConnection / 括号平衡 均正常")