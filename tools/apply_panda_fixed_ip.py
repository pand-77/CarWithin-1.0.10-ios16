#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""熊猫 MINI：给“固定车机 IP”一个入口，并且修掉重连退避永不累积的毛病。

要解决的两件事：

1. 熊猫档位把地址写死了。`ReceiverViewController` 里原本是
       config.zeehoAddress = outputMode == .zeehoAE5i ? "" : ...
   也就是说 AE5i（熊猫）永远走自动查找，设置页连地址框都不给显示
   （`:4157` 只印一行“连接时自动匹配”）。于是每次冷启动、每次车机退出
   主页再回来，都要重扫 /24：16 批 × 0.4 秒 ≈ 6.4 秒。
   本脚本加一个「固定车机 IP」开关（默认打开）：
       开 → 直连 192.168.0.1（可在设置页改），完全不扫网段；
       关 → 回到自动查找，给本机 Wi-Fi 下自测用。
   注意 192.168.0.1 是熊猫车机自己当 AP 时的网关，手机 192.168.0.2，
   所以固定得住；万一哪天变了，关掉开关手动扫一次即可。

2. `ZeehoOutput.start()` 的退避计数从来没累积过：
       if ProcessInfo.processInfo.systemUptime - connectedAt > 20 { attempt = 0 }
   `connectedAt` 初值是 0，从未连上时 uptime - 0 必然大于 20，于是每一轮
   都先被清零再 +1，日志里永远是“第 1 次重连”，退避形同虚设——没接车机
   时每 0.4 秒就重扫一次 /24（2026-12-06 本机日志 344 行里刷了 20 多轮）。
   这里加 `connectedAt > 0` 前置条件，未连通过就不会再把计数清零，
   退避按 0.5 / 1 / 1.5 / 2 秒封顶递增。

用法：python3 apply_panda_fixed_ip.py <repo>   幂等。
"""
import pathlib
import sys

FIXED_IP = "192.168.0.1"
MARKER = "pandaFixedIP"

VIEW = "App/ReceiverViewController.swift"
OUTPUT = "App/ZeehoOutput.swift"

EDITS = [
    # 1. 开关属性
    (
        VIEW,
        "    private let zeeho62AutomaticSwitch = UISwitch()\n",
        "    private let zeeho62AutomaticSwitch = UISwitch()\n"
        "    /// 熊猫 MINI：车机地址固定，默认直连 192.168.0.1，不扫网段；\n"
        "    /// 关掉后回到自动查找，本机 Wi-Fi 下自测时用。\n"
        "    private let pandaFixedIPSwitch = UISwitch()\n",
    ),
    # 2. 熊猫档位不再强制自动查找
    (
        VIEW,
        "        if outputMode == .zeehoAE5i { return true }\n",
        "        if outputMode == .zeehoAE5i { return !pandaFixedIPSwitch.isOn }\n",
    ),
    # 3. 恢复开关状态（默认固定）
    (
        VIEW,
        "        zeeho62AutomaticSwitch.addTarget(self, action: #selector(zeehoAutomaticAddressChanged), for: .valueChanged)\n",
        "        zeeho62AutomaticSwitch.addTarget(self, action: #selector(zeehoAutomaticAddressChanged), for: .valueChanged)\n"
        "        pandaFixedIPSwitch.isOn = defaults.object(forKey: \"pandaFixedIP\") as? Bool ?? true\n"
        "        pandaFixedIPSwitch.addTarget(self, action: #selector(pandaFixedIPChanged), for: .valueChanged)\n",
    ),
    # 4. 开关回调
    (
        VIEW,
        "    @objc private func zeehoAutomaticAddressChanged() {\n"
        "        UserDefaults.standard.set(zeehoSEPlusAutomaticSwitch.isOn, forKey: \"zeehoSEPlusAutomaticAddress\")\n"
        "        UserDefaults.standard.set(zeeho62AutomaticSwitch.isOn, forKey: \"zeeho62AutomaticAddress\")\n"
        "        refreshVideoOutputSummary()\n"
        "        reloadVisibleSettings()\n"
        "    }\n",
        "    @objc private func zeehoAutomaticAddressChanged() {\n"
        "        UserDefaults.standard.set(zeehoSEPlusAutomaticSwitch.isOn, forKey: \"zeehoSEPlusAutomaticAddress\")\n"
        "        UserDefaults.standard.set(zeeho62AutomaticSwitch.isOn, forKey: \"zeeho62AutomaticAddress\")\n"
        "        refreshVideoOutputSummary()\n"
        "        reloadVisibleSettings()\n"
        "    }\n"
        "    @objc private func pandaFixedIPChanged() {\n"
        "        UserDefaults.standard.set(pandaFixedIPSwitch.isOn, forKey: \"pandaFixedIP\")\n"
        "        refreshVideoOutputSummary()\n"
        "        reloadVisibleSettings()\n"
        "    }\n",
    ),
    # 5. 设置页入口
    (
        VIEW,
        "            if outputMode == .zeehoAE5i {\n"
        "                rows.append(.info(CWL(\"画面规格\"), \"1024×496 · H.264 · 30 FPS\"))\n",
        "            if outputMode == .zeehoAE5i {\n"
        "                rows.append(.info(CWL(\"画面规格\"), \"1024×496 · H.264 · 30 FPS\"))\n"
        "                rows.append(.control(CWL(\"固定车机 IP\"), icon: (\"network\", .systemBlue), pandaFixedIPSwitch))\n",
    ),
    # 6. 熊猫档位落地地址
    (
        VIEW,
        "            config.zeehoAddress = outputMode == .zeehoAE5i ? \"\" : (activeZeehoAddressField.text ?? \"\").trimmingCharacters(in: .whitespacesAndNewlines)\n",
        "            let typedZeehoAddress = (activeZeehoAddressField.text ?? \"\").trimmingCharacters(in: .whitespacesAndNewlines)\n"
        "            if outputMode == .zeehoAE5i {\n"
        "                // 固定 IP：空着就用熊猫车机的网关地址；关掉开关则留空，回到自动查找。\n"
        "                config.zeehoAddress = usesAutomaticZeehoAddress\n"
        "                    ? \"\"\n"
        "                    : (typedZeehoAddress.isEmpty ? \"192.168.0.1\" : typedZeehoAddress)\n"
        "            } else {\n"
        "                config.zeehoAddress = typedZeehoAddress\n"
        "            }\n",
    ),
    # 7. 运行中与其他开关一致地禁用
    (
        VIEW,
        "        zeeho62AutomaticSwitch.isEnabled = value\n",
        "        zeeho62AutomaticSwitch.isEnabled = value\n"
        "        pandaFixedIPSwitch.isEnabled = value\n",
    ),
    # 8. 退避计数别在“从未连上”时被清零
    (
        OUTPUT,
        "                        // 长时间正常投屏后再断开，把退避重置，回连仍然从 0.5 秒起步。\n"
        "                        if ProcessInfo.processInfo.systemUptime - connectedAt > 20 { attempt = 0 }\n",
        "                        // 长时间正常投屏后再断开，把退避重置，回连仍然从 0.5 秒起步。\n"
        "                        // connectedAt 初值 0 表示从没连上过，此时不能清零，否则退避永远停在“第 1 次”。\n"
        "                        if connectedAt > 0, ProcessInfo.processInfo.systemUptime - connectedAt > 20 { attempt = 0 }\n",
    ),
]


def patch(root: pathlib.Path) -> None:
    for name, old, new in EDITS:
        path = root / name
        text = path.read_text(encoding="utf-8")
        if new in text:
            continue
        if text.count(old) != 1:
            raise SystemExit(f"锚点异常：{name} 命中 {text.count(old)} 处，期望 1 处：{old.strip().splitlines()[0][:56]}")
        path.write_text(text.replace(old, new, 1), encoding="utf-8")
        print(f"已打补丁：{name}")

    view = (root / VIEW).read_text(encoding="utf-8")
    if view.count(MARKER) < 7:
        raise SystemExit("核对失败：熊猫固定 IP 开关没有完整接上（属性/恢复/回调/行/config）")
    if "if outputMode == .zeehoAE5i { return true }" in view:
        raise SystemExit("核对失败：熊猫档位仍是强制自动查找")
    if "pandaFixedIPSwitch)" not in view or "固定车机 IP" not in view:
        raise SystemExit("核对失败：设置页没有“固定车机 IP”这一行")
    if (root / OUTPUT).read_text(encoding="utf-8").count("if connectedAt > 0, ProcessInfo") != 1:
        raise SystemExit("核对失败：退避计数前置条件没打上")


if __name__ == "__main__":
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
    patch(root)
    for a, b in (("{", "}"), ("(", ")"), ("[", "]")):
        for name in (VIEW, OUTPUT):
            s = (root / name).read_text(encoding="utf-8")
            if s.count(a) != s.count(b):
                raise SystemExit(f"核对失败：{name} 的 {a}{b} 不平衡 {s.count(a)}/{s.count(b)}")
    print("核对：括号平衡正常")