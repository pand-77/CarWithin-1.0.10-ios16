#!/usr/bin/env python3
# 首屏按概念稿重排（幂等）：车标 88 蓝、标题 34pt、状态胶囊、两行文案、连接卡、三列状态卡、64pt 胶囊按钮
import sys, pathlib
F = pathlib.Path(sys.argv[1]).resolve() / "App" / "ReceiverViewController.swift"
s = F.read_text(encoding="utf-8")
def rep(a, b):
    global s
    c = s.count(a)
    if c != 1:
        raise SystemExit("[home_ui] anchor %r hit %d" % (a[:50], c))
    s = s.replace(a, b)
if 'systemName: "car.fill"' not in s:
    rep('UIImage(systemName: "pawprint.fill")', 'UIImage(systemName: "car.fill")')
    rep("heroIcon.tintColor = .white", "heroIcon.tintColor = Self.pandaBrandBlue")
    rep("heroBadge.backgroundColor = Self.pandaBrandBlue", "heroBadge.backgroundColor = .clear")
    rep("heroBadge.layer.cornerRadius = 16\n        heroBadge.layer.cornerCurve = .continuous", "heroBadge.layer.cornerRadius = 0")
    for k in ("width", "height"):
        rep("heroIcon.%sAnchor.constraint(equalToConstant: 26)" % k, "heroIcon.%sAnchor.constraint(equalToConstant: 56)" % k)
        rep("heroBadge.%sAnchor.constraint(equalToConstant: 52)" % k, "heroBadge.%sAnchor.constraint(equalToConstant: 88)" % k)
if "ofSize: 34, weight: .bold" not in s:
    rep("heading.font = .systemFont(ofSize: 32, weight: .bold)", "heading.font = .systemFont(ofSize: 34, weight: .bold)")
    rep("statusLabel.textColor = .systemTeal", "statusLabel.textColor = Self.pandaBrandBlue")
    rep("statusIcon.tintColor = .systemTeal", "statusIcon.tintColor = Self.pandaBrandBlue")
    rep("statusRow.backgroundColor = UIColor.systemTeal.withAlphaComponent(0.12)", "statusRow.backgroundColor = Self.pandaBrandBlue.withAlphaComponent(0.12)")
if "panda-copy" not in s:
    rep("        let heroStack = UIStackView(arrangedSubviews: [titleStack, specLabel, statusRow])\n",
        '        let copyLabel = UILabel() // panda-copy\n'
        '        copyLabel.text = CWL("小巧灵动，出行更轻松\\n让每一段旅程，都有熊猫的陪伴")\n'
        '        copyLabel.numberOfLines = 0\n'
        '        copyLabel.font = .systemFont(ofSize: 16)\n'
        '        copyLabel.textColor = .secondaryLabel\n'
        '        let heroStack = UIStackView(arrangedSubviews: [titleStack, statusRow, copyLabel])\n')
if "startButton.configuration?.cornerStyle = .capsule" not in s:
    rep("startButton.configuration?.cornerStyle = .large", "startButton.configuration?.cornerStyle = .capsule")
if "panda-row" not in s:
    a = "    static let pandaBrandBlue = UIColor(red: 0.10, green: 0.42, blue: 0.96, alpha: 1)\n"
    rep(a, a + '''
    // panda-row
    private static func pandaRow(_ symbol: String, _ tint: UIColor, _ title: String, _ value: String) -> UIView {
        let ic = UIImageView(image: UIImage(systemName: symbol))
        ic.tintColor = tint; ic.contentMode = .scaleAspectFit; ic.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([ic.widthAnchor.constraint(equalToConstant: 24), ic.heightAnchor.constraint(equalToConstant: 24)])
        let n = UILabel(); n.text = title; n.font = .systemFont(ofSize: 17, weight: .semibold)
        let v = UILabel(); v.text = value; v.font = .systemFont(ofSize: 16); v.textColor = .secondaryLabel; v.textAlignment = .right
        let sp = UIView(); sp.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let r = UIStackView(arrangedSubviews: [ic, n, sp, v])
        r.axis = .horizontal; r.alignment = .center; r.spacing = 12
        r.isLayoutMarginsRelativeArrangement = true
        r.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 18, bottom: 16, trailing: 18)
        return r
    }

    // panda-tile
    private static func pandaTile(_ symbol: String, _ tint: UIColor, _ title: String, _ sub_: String) -> UIView {
        let ic = UIImageView(image: UIImage(systemName: symbol))
        ic.tintColor = .white; ic.backgroundColor = tint; ic.contentMode = .center
        ic.layer.cornerRadius = 14; ic.layer.cornerCurve = .continuous
        ic.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([ic.widthAnchor.constraint(equalToConstant: 28), ic.heightAnchor.constraint(equalToConstant: 28)])
        let n = UILabel(); n.text = title; n.font = .systemFont(ofSize: 15, weight: .semibold)
        let sub = UILabel(); sub.text = sub_; sub.font = .systemFont(ofSize: 12); sub.textColor = .secondaryLabel; sub.numberOfLines = 0
        let t = UIStackView(arrangedSubviews: [ic, n, sub])
        t.axis = .vertical; t.alignment = .leading; t.spacing = 6
        return t
    }
''')
if "panda-cards" not in s:
    rep("        stack.insertArrangedSubview(detailCard, at: 1)\n", "        stack.insertArrangedSubview(detailCard, at: 1)\n" + '''
        // panda-cards
        let conn = UIStackView(arrangedSubviews: [
            Self.pandaRow("wifi", Self.pandaBrandBlue, CWL("Wi-Fi 预设"), WiFiPresetStore.selected()?.ssid ?? CWL("GEELY_777777")),
            Self.pandaRow("steeringwheel", .label, CWL("当前输出"), CWL("熊猫"))
        ])
        conn.axis = .vertical; conn.spacing = 0
        conn.backgroundColor = .secondarySystemGroupedBackground
        conn.layer.cornerRadius = 20; conn.layer.cornerCurve = .continuous
        let stats = UIStackView(arrangedSubviews: [
            Self.pandaTile("leaf.fill", .systemGreen, CWL("低碳出行"), CWL("节能 · 环保")),
            Self.pandaTile("location.fill", .systemOrange, CWL("车辆定位"), CWL("查看车辆位置")),
            Self.pandaTile("speedometer", Self.pandaBrandBlue, CWL("画质链路"), CWL("1024×496 · 30 FPS"))
        ])
        stats.axis = .horizontal; stats.distribution = .fillEqually; stats.alignment = .top; stats.spacing = 12
        stats.isLayoutMarginsRelativeArrangement = true
        stats.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 18, leading: 18, bottom: 18, trailing: 18)
        stats.backgroundColor = .secondarySystemGroupedBackground
        stats.layer.cornerRadius = 20; stats.layer.cornerCurve = .continuous
        heroStack.removeArrangedSubview(startButton)
        startButton.removeFromSuperview()
        let cap = UILabel()
        cap.text = CWL("等待启动 · 自动查找车机 IP")
        cap.font = .systemFont(ofSize: 13); cap.textColor = .secondaryLabel; cap.textAlignment = .center
        let launch = UIStackView(arrangedSubviews: [startButton, cap])
        launch.axis = .vertical; launch.spacing = 10
        stack.insertArrangedSubview(conn, at: 1)
        stack.insertArrangedSubview(stats, at: 2)
        stack.insertArrangedSubview(launch, at: 3)
''')
F.write_text(s, encoding="utf-8")
t = F.read_text(encoding="utf-8")
for k, n in [('heroIcon.tintColor = Self.pandaBrandBlue', 1), ("equalToConstant: 88", 2), ("ofSize: 34, weight: .bold", 1),
             ("panda-copy", 1), ("panda-row", 1), ("panda-tile", 1), ("panda-cards", 1)]:
    if t.count(k) != n:
        raise SystemExit("[home_ui] verify %r=%d" % (k, t.count(k)))
if t.count("{") != t.count("}"):
    raise SystemExit("[home_ui] brace mismatch")
print("[home_ui] ok")
