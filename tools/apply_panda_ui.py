#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 熊猫 MINI 界面收尾补丁。

在 apply_panda_brand.py 之后运行，做四件事：
1. 输出档位改成一级菜单的两个直选项（熊猫 / 浏览器），不再折叠成「其它」分组；
2. 一次性把默认输出切到「熊猫」；
3. 移除「检测到仪表后自动启动」的入口并永久关闭开关（功能不再触发）；
4. 主界面视觉改版（熊猫徽标、规格行、主题色）与残留 CarWithin 文案清理。

幂等：已应用则直接跳过。
"""
import os
import sys

VIEW = os.path.join("App", "ReceiverViewController.swift")

# (旧文本, 新文本, 文本中应出现的次数)
PAIRS = [
    # 1. 一级菜单：熊猫在前，浏览器在后
    (
        "        static let menuOrder: [Self] = [.browser, .zeehoAE5i]\n",
        "        static let menuOrder: [Self] = [.zeehoAE5i, .browser]\n",
        1,
    ),
    (
        "        let brands: [(String, [HeadUnitOutput])] = [\n"
        "            (CWL(\"熊猫\"), [.zeehoAE5i]),\n"
        "            (CWL(\"其它\"), [.browser])\n"
        "        ]\n"
        "        headUnitOutput.groups = brands.map { ChoiceMenu.Group(title: $0.0, indices: $0.1.map(\\.menuIndex)) }\n",
        "        // 两个输出直接作为一级菜单项，不再折叠成「熊猫 / 其它」分组。\n"
        "        headUnitOutput.groups = []\n",
        1,
    ),
    # 2. 默认输出一次性切到熊猫
    (
        "        let savedOutput = defaults.object(forKey: \"headUnitOutputV2\") as? Int\n",
        "        if !defaults.bool(forKey: \"didForcePandaOutputV1\") {\n"
        "            defaults.set(HeadUnitOutput.zeehoAE5i.rawValue, forKey: \"headUnitOutputV2\")\n"
        "            defaults.set(true, forKey: \"didForcePandaOutputV1\")\n"
        "        }\n"
        "        let savedOutput = defaults.object(forKey: \"headUnitOutputV2\") as? Int\n",
        1,
    ),
    # 3. 关闭自动启动开关
    (
        "        let automaticStartEnabled = UserDefaults.standard.bool(forKey: \"experimentalInstrumentAutoStart\")\n"
        "        for control in [instrumentAutoStartSwitch, connectionAutoStartSwitch] {\n"
        "            control.isOn = automaticStartEnabled\n"
        "            control.addTarget(self, action: #selector(instrumentAutoStartChanged(_:)), for: .valueChanged)\n"
        "        }\n",
        "        // 仪表自动启动功能已移除：开关保持关闭且不再响应。\n"
        "        UserDefaults.standard.set(false, forKey: \"experimentalInstrumentAutoStart\")\n"
        "        for control in [instrumentAutoStartSwitch, connectionAutoStartSwitch] {\n"
        "            control.isOn = false\n"
        "            control.isEnabled = false\n"
        "        }\n",
        1,
    ),
    # 4. 删除输出设置页里的自动启动分区
    (
        "            var sections = headUnitConnectionSections()\n"
        "            if supportsInstrumentAutoStart {\n"
        "                sections.append(instrumentAutoStartSection(control: connectionAutoStartSwitch))\n"
        "            }\n"
        "            return sections\n",
        "            headUnitConnectionSections()\n",
        1,
    ),
    # 5. 主界面视觉：熊猫徽标
    (
        "        let heroIcon = UIImageView(image: UIImage(systemName: \"car.side.fill\"))\n"
        "        heroIcon.tintColor = .systemBlue\n"
        "        heroIcon.contentMode = .scaleAspectFit\n"
        "        heroIcon.widthAnchor.constraint(equalToConstant: 48).isActive = true\n"
        "        heroIcon.heightAnchor.constraint(equalToConstant: 48).isActive = true\n"
        "        let titleStack = UIStackView(arrangedSubviews: [heroIcon, heading])\n",
        "        let heroIcon = UIImageView(image: UIImage(systemName: \"pawprint.fill\"))\n"
        "        heroIcon.tintColor = .white\n"
        "        heroIcon.contentMode = .scaleAspectFit\n"
        "        heroIcon.translatesAutoresizingMaskIntoConstraints = false\n"
        "        let heroBadge = UIView()\n"
        "        heroBadge.backgroundColor = .systemTeal\n"
        "        heroBadge.layer.cornerRadius = 16\n"
        "        heroBadge.layer.cornerCurve = .continuous\n"
        "        heroBadge.addSubview(heroIcon)\n"
        "        NSLayoutConstraint.activate([\n"
        "            heroIcon.centerXAnchor.constraint(equalTo: heroBadge.centerXAnchor),\n"
        "            heroIcon.centerYAnchor.constraint(equalTo: heroBadge.centerYAnchor),\n"
        "            heroIcon.widthAnchor.constraint(equalToConstant: 26),\n"
        "            heroIcon.heightAnchor.constraint(equalToConstant: 26),\n"
        "            heroBadge.widthAnchor.constraint(equalToConstant: 52),\n"
        "            heroBadge.heightAnchor.constraint(equalToConstant: 52)\n"
        "        ])\n"
        "        let titleStack = UIStackView(arrangedSubviews: [heroBadge, heading])\n",
        1,
    ),
    # 6. 主界面视觉：规格行
    (
        "        let heroStack = UIStackView(arrangedSubviews: [titleStack, explanation, statusRow, startupHint, connectionHelp, receiverPicker, networkSummary])\n",
        "        let specLabel = UILabel()\n"
        "        specLabel.text = CWL(\"熊猫 MINI 车机 · 1024×496 · 30 FPS\")\n"
        "        specLabel.font = .preferredFont(forTextStyle: .footnote)\n"
        "        specLabel.textColor = .secondaryLabel\n"
        "        specLabel.adjustsFontForContentSizeCategory = true\n"
        "        specLabel.isHidden = !isZeehoAE5iSelected\n"
        "        specLabel.tag = 7301\n"
        "        let heroStack = UIStackView(arrangedSubviews: [titleStack, specLabel, explanation, statusRow, startupHint, connectionHelp, receiverPicker, networkSummary])\n",
        1,
    ),
    # 7. 主界面视觉：按钮与状态主题色
    (
        "        startButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 18, leading: 24, bottom: 18, trailing: 24)\n",
        "        startButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 18, leading: 24, bottom: 18, trailing: 24)\n"
        "        startButton.configuration?.baseBackgroundColor = .systemTeal\n",
        1,
    ),
    (
        "        statusLabel.textColor = .systemBlue\n",
        "        statusLabel.textColor = .systemTeal\n",
        1,
    ),
    (
        "        statusIcon.tintColor = .systemBlue\n",
        "        statusIcon.tintColor = .systemTeal\n",
        1,
    ),
    (
        "        statusRow.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.1)\n",
        "        statusRow.backgroundColor = UIColor.systemTeal.withAlphaComponent(0.12)\n",
        1,
    ),
    # 8. 文案：CarWithin -> Panda
    ("先在 CarWithin 点“启动本机 CarPlay”", "先在 Panda 点“启动本机 CarPlay”", 2),
    ("保持 CarWithin 运行", "保持 Panda 运行", 3),
    ("再在 CarWithin 选择对应预设", "再在 Panda 里选择对应预设", 1),
    ("CarPlay › CarWithin」", "CarPlay › Panda」", 1),
    ("添加「打开 CarWithin」操作", "添加「打开 Panda」操作", 1),
    ("在 CarWithin 回到前台时应用", "在 Panda 回到前台时应用", 1),
    (
        "iPhone 锁定时，系统可能要求先解锁。需要自动投屏时，请在输出设置中启用「检测到仪表后自动启动」。",
        "iPhone 锁定时，系统可能要求先解锁。",
        1,
    ),
    # 9b. 主界面卡片标题改成熊猫
    (
        "configureConnectionCard(zeehoCard, title: \"极核仪表连接\"",
        "configureConnectionCard(zeehoCard, title: \"熊猫 MINI 仪表\"",
        1,
    ),
    # 10. 删除诊断页里的自动启动分区与构造函数
    (
        "    private func instrumentAutoStartSection(control: UISwitch) -> SettingsSection {\n"
        "        SettingsSection(CWL(\"仪表自动启动（实验）\"), footer: CWL(\"默认关闭。支持春风 5/6.2 寸、极核、九号、台铃 4.3 寸及首驱 4.3 寸。加入仪表 Wi-Fi 并填好 CarPlay 网络设置后，保持 App 在前台并退出设置，收到仪表应答后自动启动。手动停止后，可重新打开开关以在同一网络重试。\"), [\n"
        "            .control(CWL(\"检测到仪表后自动启动\"), icon: (\"bolt.car.fill\", .systemOrange), control)\n"
        "        ])\n"
        "    }\n"
        "\n",
        "",
        1,
    ),
    (
        "        var sections = [instrumentAutoStartSection(control: instrumentAutoStartSwitch), SettingsSection(CWL(\"实验性功能\")",
        "        var sections = [SettingsSection(CWL(\"实验性功能\")",
        1,
    ),
    # 9. 规格行随档位显隐
    (
        "    private var isZeehoAutoStartOutput: Bool {\n",
        "    /// 主界面规格行只在熊猫档位显示。\n"
        "    fileprivate var isZeehoAE5iSelected: Bool { headUnitOutput.selectedSegmentIndex == HeadUnitOutput.zeehoAE5i.menuIndex }\n"
        "\n"
        "    private var isZeehoAutoStartOutput: Bool {\n",
        1,
    ),
]

MARKERS = (
    "headUnitOutput.groups = []",
    "didForcePandaOutputV1",
    "仪表自动启动功能已移除",
    "heroBadge",
)


def patch(root):
    path = os.path.join(root, VIEW)
    text = open(path, encoding="utf-8").read()
    if all(marker in text for marker in MARKERS):
        print("已是补丁状态（already applied）")
        return True
    failures = []
    for old, new, expected in PAIRS:
        count = text.count(old)
        if count == 0 and new in text:
            continue
        if count != expected:
            failures.append("命中 %d 次（期望 %d）：%s" % (count, expected, old.splitlines()[0][:70]))
            continue
        text = text.replace(old, new)
    if failures:
        print("补丁未应用，锚点不匹配：")
        for item in failures:
            print("  -", item)
        return False
    open(path, "w", encoding="utf-8").write(text)
    print("已应用：一级菜单 / 默认熊猫 / 移除自动启动 / 界面视觉 / 文案清理")
    return True


if __name__ == "__main__":
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    sys.exit(0 if patch(root) else 1)
