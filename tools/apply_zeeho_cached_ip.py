#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""极核：断线重连优先直连上次的仪表 IP，别再每次扫整个 /24。

实车日志（2026-12-06）：
    10:27:44.260 极核链路中断：等待视频拉帧请求 … 第 1 次重连
    10:27:51.267 极核链路中断：仪表连接超时：自动查找未发现仪表 …
    10:27:52.203 极核 TCP10922 已回连
断一次白等 7.9 秒，原因在 `TailingConnection.start()`：`targetIP` 为空时
（自动查找档位）每次新建连接都会跑 `TailingDiscovery.connect`，按 /24 分 16 批、
每批 0.4 秒超时，最长约 6.4 秒，扫完才轮到真正的车机地址。

做法（不改握手、不动媒体协商）：
  1. 记住地址：发现成功、或对固定地址握手成功时，写 `zeehoLastGoodIP`；
  2. 重连先直连：`targetIP` 为空时，优先拿缓存地址直连（跳过扫描），日志写明；
  3. 有上限地退回：连续 6 次直连失败（约 9 秒，含退避）才回到自动查找，
     车机换了 IP 也不会被缓存卡死；一旦连上就把失败计数清零。

车机自己重开 10710 视频 socket 的那几秒不在这里，压不掉。

用法：python3 apply_zeeho_cached_ip.py <repo>   幂等。
"""
import pathlib
import sys

MARKER = "zeehoLastGoodIP"

OUTPUT = "App/ZeehoOutput.swift"
CONNECTION = "App/TailingConnection.swift"

EDITS = [
    # 1. 失败计数
    (
        OUTPUT,
        "        private var connectedAt = 0.0\n",
        "        private var connectedAt = 0.0\n"
        "        /// 直连缓存地址连续失败的次数；超过上限就回到自动查找，避免车机换 IP 后被缓存卡死。\n"
        "        private var directFailures = 0\n",
    ),
    # 2. 断开时计数
    (
        OUTPUT,
        "                        attempt += 1\n",
        "                        attempt += 1\n"
        "                        if targetIP.isEmpty { directFailures += 1 }\n",
    ),
    # 3. 连上就清零
    (
        OUTPUT,
        "            connectedAt = ProcessInfo.processInfo.systemUptime\n",
        "            connectedAt = ProcessInfo.processInfo.systemUptime\n"
        "            directFailures = 0\n",
    ),
    # 4. 重连优先直连缓存地址
    (
        OUTPUT,
        "        private func makeConnection() -> TailingConnection {\n"
        "            TailingConnection(localIP: localIP, targetIP: targetIP, profile: profile, phone: phone,\n"
        "                qianjiang: qianjiang, onInput: onInput, log: onLog)\n"
        "        }\n",
        "        private func makeConnection() -> TailingConnection {\n"
        "            var target = targetIP\n"
        "            if target.isEmpty, directFailures < 6,\n"
        "               let cached = UserDefaults.standard.string(forKey: \"zeehoLastGoodIP\"), !cached.isEmpty {\n"
        "                target = cached\n"
        "                onLog(CWL(\"极核重连优先直连缓存地址 {1}，跳过自动查找\", [cached]))\n"
        "            }\n"
        "            return TailingConnection(localIP: localIP, targetIP: target, profile: profile, phone: phone,\n"
        "                qianjiang: qianjiang, onInput: onInput, log: onLog)\n"
        "        }\n",
    ),
    # 5. 发现成功即记住地址
    (
        CONNECTION,
        "            targetIP = discovered.address\n",
        "            targetIP = discovered.address\n"
        "            UserDefaults.standard.set(targetIP, forKey: \"zeehoLastGoodIP\")\n",
    ),
    # 6. 固定地址握手成功也刷新缓存（换 IP 后能自动跟上）
    (
        CONNECTION,
        "                throw TailingError.protocolFailure(CWL(\"仪表未接受 iOS 投屏请求\"))\n"
        "            }\n",
        "                throw TailingError.protocolFailure(CWL(\"仪表未接受 iOS 投屏请求\"))\n"
        "            }\n"
        "            UserDefaults.standard.set(targetIP, forKey: \"zeehoLastGoodIP\")\n",
    ),
]


def patch(root: pathlib.Path) -> None:
    for name, old, new in EDITS:
        path = root / name
        text = path.read_text(encoding="utf-8")
        if new in text:
            continue
        if text.count(old) != 1:
            raise SystemExit(f"锚点异常：{name} 命中 {text.count(old)} 处，期望 1 处：{old.strip().splitlines()[0][:48]}")
        path.write_text(text.replace(old, new, 1), encoding="utf-8")
        print(f"已打补丁：{name}")
    if MARKER not in (root / OUTPUT).read_text(encoding="utf-8"):
        raise SystemExit("核对失败：ZeehoOutput 里没有缓存地址逻辑")
    if (root / CONNECTION).read_text(encoding="utf-8").count(MARKER) < 2:
        raise SystemExit("核对失败：TailingConnection 未写入缓存地址")


if __name__ == "__main__":
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
    patch(root)
    for a, b in (("{", "}"), ("(", ")"), ("[", "]")):
        for name in (OUTPUT, CONNECTION):
            s = (root / name).read_text(encoding="utf-8")
            if s.count(a) != s.count(b):
                raise SystemExit(f"核对失败：{name} 的 {a}{b} 不平衡 {s.count(a)}/{s.count(b)}")
    print("核对：括号平衡正常")