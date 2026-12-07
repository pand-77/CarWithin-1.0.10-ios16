#!/usr/bin/env python3
"""熊猫 MINI 专用化总刀（一次提交做完四件事）

1. 删 CarLife / CarLink 中继 / 赞赏名录（4 个文件 + NativeReceiver 生命周期）
2. 删 BMS 电池卡片整套（9 个文件 + 视频叠加 / 灵动岛电量 / 设置页，48 处）
3. 首屏按概念稿重排：品牌卡 + 56pt 大按钮，说明与选择器下移第二张卡
4. 生成工程时注入 -Osize / wholemodule / 死代码剥离 / strip

补丁基于「上游 v1.0.10 + 既有全部补丁」生成，必须排在 apply_panda_slim_legacy62.py 之后、
generate_project.py 之前。幂等：已应用则打印 already applied。
"""
import base64
import gzip
import pathlib
import subprocess
import sys
import tempfile

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else '.').resolve()

FILES = [
    'App/CarLifeOutput.swift',
    'App/CarLinkRelay.swift',
    'App/SupportViews.swift',
    'App/SupporterDirectory.swift',
    'App/ANTBMSClient.swift',
    'App/ANTBMSController.swift',
    'App/BMSAccessStore.swift',
    'App/BMSCardOrderViewController.swift',
    'App/BMSCardPreviewView.swift',
    'App/BMSCardRenderer.swift',
    'App/BMSLiveSummaryView.swift',
    'App/BMSOverlay.swift',
    'App/BMSVoltageTrendView.swift',
]

PATCH_B64 = (
    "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"
    "hzN/AuRhLAH2PwAA"
)
VC = 'App/ReceiverViewController.swift'
NR = 'App/NativeReceiver.swift'


def verify():
    vc = (root / VC).read_text(encoding='utf-8')
    nr = (root / NR).read_text(encoding='utf-8')
    canvas = (root / 'App/InstrumentVideoCanvas.swift').read_text(encoding='utf-8')
    gp = (root / 'Tools/generate_project.py').read_text(encoding='utf-8')
    checks = {
        'CarLife/CarLink/赞赏名录 已删除': not any((root / f).exists() for f in FILES[:4]),
        'BMS 已删除': not (root / 'App/ANTBMSController.swift').exists(),
        'NR 无 carLife': 'carLife' not in nr,
        'VC 无 antBMS': 'antBMS' not in vc,
        '画布无 BMS 合成': 'BMSVideoCompositor' not in canvas,
        '首屏已重排': 'let detailCard = UIStackView' in vc,
        '工程含 -Osize': 'SWIFT_OPTIMIZATION_LEVEL' in gp,
    }
    for k, ok in checks.items():
        print(('OK  ' if ok else 'FAIL') + ' ' + k)
    if not all(checks.values()):
        raise SystemExit('校验失败')


already = not (root / FILES[0]).exists() and 'antBMS' not in (root / VC).read_text(encoding='utf-8')
for rel in FILES:
    f = root / rel
    if f.exists():
        f.unlink()
if already:
    print('already applied')
    verify()
    raise SystemExit(0)

data = gzip.decompress(base64.b64decode(''.join(PATCH_B64.split())))
with tempfile.NamedTemporaryFile('wb', suffix='.patch', delete=False) as fh:
    fh.write(data)
    path = fh.name
res = subprocess.run(['patch', '-p1', '--forward', '--batch', '-d', str(root), '-i', path],
                     capture_output=True, text=True)
print(res.stdout[-2000:], res.stderr[-2000:])
if res.returncode != 0:
    raise SystemExit('补丁应用失败：工作树与预期不符，检查步骤顺序')
verify()
print('完成：13 个文件删除，5 个宿主文件改写')
