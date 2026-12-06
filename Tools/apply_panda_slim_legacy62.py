#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""删除未使用的「老极核 6.2 寸」输出通路（Zeeho62Legacy，约 972 行）。

为什么确定没用：
  档位菜单 `HeadUnitOutput.menuOrder` 只有 [.zeehoAE5i, .browser] 两项，老 6.2 寸档位
  在界面上根本选不到；熊猫 MINI 走的是 `configuration.zeehoProfile == .zeehoAE5i`
  → ZeehoOutput + TailingConnection，从来不经过 `Zeeho62Legacy.ReconnectingOutput`。
  本机浏览器档（.browser）也不经过它。

删什么：
  App/Zeeho62Legacy.swift（955 行）、App/Zeeho62MediaSize.swift（17 行，只被前者使用），
  以及 NativeReceiver / ReceiverViewController 里那条独立通路的 10 处引用。
  保留 `TailingDisplayProfile.zeeho62`：它只是「老 6.2 寸 1024×480/484」的尺寸枚举，
  仍被码率、尺寸、握手逻辑使用；删掉 legacy 实现后，该 profile 统一由 ZeehoOutput 处理。

幂等：锚点已处理、文件已删时自动跳过；重跑不报错。
"""
import pathlib, sys

# 与既有补丁脚本一致：第一个参数为工作树根，缺省为当前目录。
root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
NR = 'App/NativeReceiver.swift'
RVC = 'App/ReceiverViewController.swift'
files = ['App/Zeeho62Legacy.swift', 'App/Zeeho62MediaSize.swift']
errors = []

def read(rel):
    path = root / rel
    return path.read_text(encoding='utf-8') if path.exists() else None

def write(rel, text):
    (root / rel).write_text(text, encoding='utf-8')

def cut(rel, old, new, label):
    text = read(rel)
    if text is None:
        print(f'  skip {label}：{rel} 不存在')
        return
    hits = text.count(old)
    if hits == 0:
        print(f'  skip {label}：锚点已处理')
        return
    if hits != 1:
        errors.append(f'{label}：锚点命中 {hits} 次（应为 1 次）')
        return
    write(rel, text.replace(old, new, 1))
    print(f'  ok   {label}')

print('== 老极核 6.2 寸 legacy 通路 ==')

# 1) 属性
cut(NR, '    private lazy var zeeho62 = Zeeho62Legacy.ReconnectingOutput(queue: queue)\n',
    '', 'NR：属性 zeeho62')

# 2) ReconnectingInstrument 去掉 .zeeho62
cut(NR, '        case ninebot, zeeho62, cfmoto\n', '        case ninebot, cfmoto\n',
    'NR：枚举 case 列表')
cut(NR, '            case .zeeho62: return "极核 6.2 寸"\n', '', 'NR：枚举 name 分支')

# 3) BMS 叠加
cut(NR, '            self.zeeho62.setBMSOverlay(image, configuration: configuration)\n',
    '', 'NR：setBMSOverlay')

# 4) 启动时的 if .zeeho62 / else 折叠成单一 ZeehoOutput 通路
text = read(NR) or ''
head = '                if configuration.zeehoProfile == .zeeho62 {\n'
start = text.find(head)
if start < 0:
    print('  skip NR：启动 if/else 已折叠')
else:
    mid = '                } else {\n'
    end = text.find(mid, start)
    body_start = end + len(mid) if end >= 0 else -1
    close = text.find('\n                }\n            }\n', body_start) if body_start >= 0 else -1
    if body_start < 0 or close < 0:
        errors.append('NR：启动 if/else 结构不符合预期，无法安全折叠')
    else:
        body = text[body_start:close + 1]
        body = '\n'.join(line[4:] if line.startswith('    ') else line for line in body.split('\n'))
        removed = text[start:body_start].count('\n')
        write(NR, text[:start] + body + text[close + len('\n                }'):])
        print(f'  ok   NR：折叠启动分支（删 {removed} 行）')

# 5) 停止
cut(NR, '        zeeho62.stop()\n', '', 'NR：stop()')

# 6) 投喂画面
cut(NR,
    '                        if configuration.zeehoProfile == .zeeho62 { self.zeeho62.append(data, codec: codec, keyframe: keyframe) }\n'
    '                        else { self.zeeho.append(data, codec: codec, keyframe: keyframe) }\n',
    '                        self.zeeho.append(data, codec: codec, keyframe: keyframe)\n',
    'NR：投喂 append')

# 7) 首帧判据不再包含老 6.2 寸
cut(NR,
    '                    if configuration.ninebotAddress != nil || configuration.cfmotoProfile != nil ||\n'
    '                        (configuration.zeehoAddress != nil && configuration.zeehoProfile == .zeeho62) {\n',
    '                    if configuration.ninebotAddress != nil || configuration.cfmotoProfile != nil {\n',
    'NR：首帧判据')

# 8) 折叠后留下的多余空行
cut(NR,
    'requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: CWL("极核解码恢复")) })\n\n            }\n',
    'requestKeyframe: { [weak self] in self?.requestKeyFrame(reason: CWL("极核解码恢复")) })\n            }\n',
    'NR：收尾空行')

# 9) 回连回调里去掉 .zeeho62 分支
cut(RVC,
    '            case .zeeho62:\n                guard self.outputMode == .zeeho else { return }\n',
    '', 'RVC：onStaleInstrumentSource 分支')

# 10) 先查残留，再删文件（残留未清就中止，别留下半删的树）
leaks = []
for path in sorted((root / 'App').glob('*.swift')):
    if path.name in ('Zeeho62Legacy.swift', 'Zeeho62MediaSize.swift'):
        continue
    body = path.read_text(encoding='utf-8', errors='ignore')
    for token in ('Zeeho62Legacy', 'Zeeho62MediaSize', 'zeeho62.append', 'zeeho62.stop', 'zeeho62.start'):
        if token in body:
            leaks.append(f'{path.name}: {token}')
if leaks:
    errors.append('仍有残留引用：' + ', '.join(leaks))
else:
    print('  ok   无残留引用')

if errors:
    print('\n中止：')
    for item in errors:
        print('  -', item)
    sys.exit(1)

for rel in files:
    path = root / rel
    if path.exists():
        size = path.stat().st_size
        path.unlink()
        print(f'  rm   {rel}（{size} 字节）')

print('\n老极核 6.2 寸 legacy 通路已移除（1 个类 + 1 个尺寸结构 + 10 处引用）。')