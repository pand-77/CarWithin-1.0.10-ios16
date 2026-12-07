#!/usr/bin/env python3
"""删掉「检查更新 / 版本记录」整套（AppRelease*，31 KB）

熊猫专用版不需要从 GitHub Releases 拉更新信息，也没有发布页面。
删除 AppReleaseService.swift / AppReleaseViews.swift，并摘掉 ReceiverViewController
里的属性、自动检查计时器、调试路由、设置页两条入口、整套检查/展示逻辑与关闭回调。

幂等：文件已不在且锚点已消失时直接跳过。
用法: python3 tools/panda_cut_updates.py <src_dir>
"""
import pathlib
import sys

VC = 'App/ReceiverViewController.swift'
FILES = ('App/AppReleaseService.swift', 'App/AppReleaseViews.swift')


def _cut(t, old, new=''):
    n = t.count(old)
    if n == 0:
        return t
    if n != 1:
        raise SystemExit(f'锚点出现 {n} 次，无法安全替换：{old.splitlines()[0][:60]}')
    return t.replace(old, new, 1)


def apply(root):
    for rel in FILES:
        f = root / rel
        if f.exists():
            f.unlink()
            print(f'已删除 {rel}')
    p = root / VC
    t = p.read_text(encoding='utf-8')
    before = t

    t = _cut(t, """    private var checkingForUpdates = false
    private var updateCheckTask: Task<Void, Never>?
    private var updateTimer: Timer?
    private weak var updateSheet: UIViewController?
    private var updateSheetAutomatic = false
""")

    t = _cut(t, """        runPendingProjectionCommand()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.checkForUpdates(manual: false)
        }
        #if DEBUG""", """        runPendingProjectionCommand()
        #if DEBUG""")

    t = _cut(t, """        runPendingProjectionCommand()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.checkForUpdates(manual: false)
        }
        pictureInPicture.returnedToForeground()""", """        runPendingProjectionCommand()
        pictureInPicture.returnedToForeground()""")

    t = _cut(t, """                    self?.settingsNavigation?.pushViewController(make(), animated: false)
                    if arguments[index + 1] == "updates" { self?.checkForUpdates() }
                }
            } else if arguments.indices.contains(index + 1), arguments[index + 1] == "history" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.showVersionHistory()
                }
            }""", """                    self?.settingsNavigation?.pushViewController(make(), animated: false)
                }
            }""")

    t = _cut(t, """        updateTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.checkForUpdates(manual: false)
        }
""")
    t = t.replace('        updateCheckTask?.cancel()\n', '')

    t = _cut(t, """            .action(CWL("检查更新"), icon: ("arrow.clockwise.circle.fill", .systemBlue), detail: { [unowned self] in
                self.checkingForUpdates ? CWL("检查中…") : nil
            }) { [unowned self] in self.checkForUpdates() },
            .action(CWL("版本记录"), icon: ("clock.arrow.circlepath", .systemPurple)) { [unowned self] in
                self.showVersionHistory()
            },
""")

    start = t.find('    private var installedAppVersion: String {')
    end = t.find('    // MARK: Root')
    if start >= 0 and end > start:
        t = t[:start] + t[end:]

    t = _cut(t, """        if presentationController.presentedViewController === updateSheet {
            if updateSheetAutomatic { AppUpdatePolicy().snooze() }
            updateSheetAutomatic = false
        } else {
            settingsDismissed()
        }""", """        settingsDismissed()""")

    if t != before:
        p.write_text(t, encoding='utf-8')
        print('ReceiverViewController：更新功能已摘除')


def verify(root):
    t = (root / VC).read_text(encoding='utf-8')
    stale = [w for w in ('AppReleaseService', 'AppRelease(', 'AppUpdatePolicy', 'ReleaseHistoryView',
                         'ReleaseDetailView', 'checkForUpdates', 'updateCheckTask', 'updateSheet',
                         'checkingForUpdates', 'installedAppVersion', 'showVersionHistory',
                         'showVersionDetails', 'presentReleaseController', 'updateTimer') if w in t]
    checks = {
        '两个文件已删除': not any((root / f).exists() for f in FILES),
        'VC 无更新功能残留': not stale,
        'VC 括号配平': t.count('{') == t.count('}'),
        '设置页仍可打开': 'private func aboutLinks() -> [SettingsRow] {' in t,
    }
    for name, ok in checks.items():
        print(('OK   ' if ok else 'FAIL ') + name)
    if stale:
        print('  残留：', ', '.join(stale))
    if not all(checks.values()):
        raise SystemExit('校验失败')


def main():
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else '.').resolve()
    apply(root)
    verify(root)
    return 0


if __name__ == '__main__':
    sys.exit(main())
