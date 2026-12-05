#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 熊猫 MINI：档位改名、菜单只留熊猫与浏览器、精简设置页、App 更名 Panda。

以 v1.0.10 原始源码为基准，在画布补丁（apply_panda_mini_canvas.py）之后运行。
幂等：已应用则直接跳过。
"""
import os
import sys

VIEW = os.path.join("App", "ReceiverViewController.swift")
PLIST = os.path.join("App", "Info.plist")

PAIRS = [
    (
r"""        static let menuOrder: [Self] = [.browser, .carLife, .airPlay, .ninebot43, .ninebot, .ninebotSeven, .tailing, .pandaProbe, .zeeho, .zeehoAE5i, .zeehoSEPlus, .zeehoAE2, .zeehoAE4i, .zeehoAE6, .cfmoto5, .cfmoto62, .cfmoto700MT, .cfmoto800MT, .cfmoto675SRR, .shouqu, .shouqu5, .shouqu5JPEG, .shouqu62, .ns150la, .sundiroNS125LA, .ns150gx25, .wuyangNWG150, .zongshenRT150E, .ufr150vvl, .zxmoto820r, .zxmoto25, .zxmoto26, .benelliTRK, .vogeDS800X, .zontes368E, .zontes368G, .zontes703RR, .qjSRT550, .kove625X, .moriniXCape1200, .kove450Rally, .kove800X, .kove650, .qjSaisai450, .qjSaisai600RS, .cfmoto500SR, .vogeSR150C, .kove800XEasyConn, .kove800XTravel24, .kove450R, .kove450RR, .kove450RRHighPerf, .kove450RRManIsland2, .kove800XHard]
        var menuIndex: Int { Self.menuOrder.firstIndex(of: self)! }
""",
r"""        static let menuOrder: [Self] = [.browser, .zeehoAE5i]
        var menuIndex: Int { Self.menuOrder.firstIndex(of: self) ?? 0 }
"""),
    (
r"""            case .zeehoAE5i: return "极核 AE5i Pro 6.2 寸"
""",
r"""            case .zeehoAE5i: return "熊猫"
"""),
    (
r"""        title = "CarWithin"
""",
r"""        title = "Panda"
"""),
    (
r"""        nameField.text = savedName.map { legacyDefaults.contains($0) ? "CarWithin" : $0 } ?? "CarWithin"
""",
r"""        nameField.text = savedName.map { legacyDefaults.contains($0) ? "Panda" : $0 } ?? "Panda"
"""),
    (
r"""            (CWL("九号"), [.ninebot43, .ninebot, .ninebotSeven]),
            (CWL("台铃"), [.tailing]),
            (CWL("极核"), [.zeeho, .zeehoAE5i, .zeehoSEPlus, .zeehoAE2, .zeehoAE4i, .zeehoAE6]),
            (CWL("春风"), [.cfmoto5, .cfmoto62, .cfmoto700MT, .cfmoto800MT, .cfmoto675SRR, .cfmoto500SR]),
            (CWL("首驱"), [.shouqu, .shouqu5, .shouqu5JPEG, .shouqu62]),
            (CWL("本田"), [.ns150la, .sundiroNS125LA, .ns150gx25, .wuyangNWG150]),
            (CWL("赛科龙"), [.zongshenRT150E]),
            (CWL("豪爵"), [.ufr150vvl]),
            (CWL("张雪"), [.zxmoto820r, .zxmoto25, .zxmoto26]),
            (CWL("贝纳利"), [.benelliTRK]), (CWL("无极"), [.vogeDS800X, .vogeSR150C]),
            (CWL("升仕"), [.zontes368E, .zontes368G, .zontes703RR]),
            (CWL("钱江"), [.qjSRT550, .qjSaisai450, .qjSaisai600RS]),
            (CWL("凯越"), [.kove625X, .kove650, .kove450Rally, .kove450R, .kove450RR, .kove450RRManIsland2, .kove450RRHighPerf, .kove800X, .kove800XEasyConn, .kove800XTravel24, .kove800XHard]),
            (CWL("摩托莫里尼"), [.moriniXCape1200])
""",
r"""            (CWL("熊猫"), [.zeehoAE5i]),
            (CWL("其它"), [.browser])
"""),
    (
r"""        headUnitOutput.selectedSegmentIndex = HeadUnitOutput.menuOrder.firstIndex(of: restoredOutput) ?? HeadUnitOutput.browser.menuIndex
""",
r"""        headUnitOutput.selectedSegmentIndex = HeadUnitOutput.menuOrder.firstIndex(of: restoredOutput) ?? HeadUnitOutput.zeehoAE5i.menuIndex
"""),
    (
r"""            var connection: [SettingsRow] = [
                .page(CWL("使用说明"), icon: ("book.fill", .systemOrange)) { [unowned self] in self.usagePage() }
            ]
""",
r"""            var connection: [SettingsRow] = []
"""),
    (
r"""                    .control(CWL("驾驶位"), icon: ("steeringwheel", .systemTeal), driveControl),
                    .page(CWL("车辆名称与按钮"), icon: ("car.fill", .systemTeal)) { [unowned self] in self.vehiclePage() },
                    .page(CWL("车把按键（实验）"), icon: ("gamecontroller", .systemBlue)) { [unowned self] in self.handlebarPage() }
                ]),
                SettingsSection("电池", [
                    .page("电池与 BMS", icon: ("battery.100", .systemGreen)) { [unowned self] in self.antBMS.settingsPage() }
""",
r"""                    .page(CWL("车辆名称与按钮"), icon: ("car.fill", .systemTeal)) { [unowned self] in self.vehiclePage() }
"""),
    (
r"""                SettingsSection(CWL("支持"), [
                    .externalLink(CWL("关注作者"), icon: ("heart.fill", .systemRed), detail: CWL("抖音")) {
                        UIApplication.shared.open(Self.authorURL)
                    },
                    .page(CWL("请我喝杯咖啡"), icon: ("cup.and.saucer.fill", .systemOrange)) {
                        DeveloperSupportViewController()
                    },
                    .page(CWL("诊断与实验"), icon: ("stethoscope", .systemTeal)) { [unowned self] in self.diagnosticsPage() },
                    .externalLink(CWL("反馈与建议"), icon: ("bubble.left.and.bubble.right.fill", .systemBlue)) {
                        UIApplication.shared.open(URL(string: "https://v.wjx.cn/vm/e5IX6eZ.aspx")!)
                    },
                    .page(CWL("关于"), icon: ("info.circle.fill", .systemGray)) { [unowned self] in self.aboutPage() }
""",
r"""                SettingsSection(CWL("诊断"), [
                    .page(CWL("诊断与实验"), icon: ("stethoscope", .systemTeal)) { [unowned self] in self.diagnosticsPage() }
"""),
]

PLIST_PAIRS = [
    ("<key>CFBundleDisplayName</key>\n\t<string>CarWithin</string>",
     "<key>CFBundleDisplayName</key>\n\t<string>Panda</string>"),
    ("<key>CFBundleName</key>\n\t<string>CarWithin</string>",
     "<key>CFBundleName</key>\n\t<string>Panda</string>"),
]


def apply_pairs(text, pairs, label):
    failures = []
    for old, new in pairs:
        if new in text and old not in text:
            continue
        if text.count(old) != 1:
            failures.append("%s（命中 %d 次）" % (label, text.count(old)))
            continue
        text = text.replace(old, new, 1)
    return text, failures


def patch(root):
    view_path = os.path.join(root, VIEW)
    plist_path = os.path.join(root, PLIST)
    view = open(view_path, encoding="utf-8").read()
    if 'static let menuOrder: [Self] = [.browser, .zeehoAE5i]' in view:
        print("已是补丁状态（already applied）")
        return True
    view, f1 = apply_pairs(view, PAIRS, "ReceiverViewController")
    if f1:
        print("补丁未应用，锚点不匹配：")
        for item in f1:
            print("  -", item)
        return False
    open(view_path, "w", encoding="utf-8").write(view)
    if os.path.exists(plist_path):
        plist = open(plist_path, encoding="utf-8").read()
        plist, f2 = apply_pairs(plist, PLIST_PAIRS, "Info.plist")
        if f2:
            print("Info.plist 锚点不匹配：", f2)
        else:
            open(plist_path, "w", encoding="utf-8").write(plist)
    print("已应用：熊猫档位 + 双档菜单 + 设置精简 + App 更名为 Panda")
    return True


if __name__ == "__main__":
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    sys.exit(0 if patch(root) else 1)
