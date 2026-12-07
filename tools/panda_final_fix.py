#!/usr/bin/env python3
"""构建收尾修正（排在 apply_panda_diet.py 之后、generate_project.py 之前）

1. apply_panda_diet.py 的补丁把 fittedCanvas 末尾的
   `return BMSVideoCompositor.composite(...)` 整块删掉时漏了 return，
   Swift 报 `missing return in a function expected to return 'CIImage'`。这里补回。
2. 顺手清掉只为 BMS 叠加存在的死代码：preparedOverlay / compositeDirect
   和它们用的 scaledOverlay 预缩放缓存。
3. -Osize 上一版没真正写进 generate_project.py，这里补上（Release 才切）。

幂等：已修过的树再跑一遍什么都不做。
用法: python3 tools/panda_final_fix.py <src_dir>
"""
import pathlib
import sys

CANVAS = 'App/InstrumentVideoCanvas.swift'
PROJECT = 'Tools/generate_project.py'

TAIL = ("            canvas = positioned.composited(over: CIImage(color: .black)).cropped(to: bounds)\n"
        "        }\n    }\n")
TAIL_FIXED = ("            canvas = positioned.composited(over: CIImage(color: .black)).cropped(to: bounds)\n"
              "        }\n        return canvas\n    }\n")

DEAD_LINES = (
    '    private var scaledOverlay: CGImage?\n',
    '    private var scaledOverlaySourceID: ObjectIdentifier?\n',
    '    private var scaledOverlaySize = (0, 0)\n',
    '        scaledOverlay = nil\n        scaledOverlaySourceID = nil\n        scaledOverlaySize = (0, 0)\n',
)

OLD_PROJECT = ("        if scope=='target': settings.update({'SWIFT_OPTIMIZATION_LEVEL':'-O',"
               "'DEBUG_INFORMATION_FORMAT':'dwarf',"
               "'SWIFT_ACTIVE_COMPILATION_CONDITIONS':'DEBUG' if name=='Debug' else ''})")
NEW_PROJECT = ("        if scope=='target': settings.update({"
               "'SWIFT_OPTIMIZATION_LEVEL':'-Osize' if name=='Release' else '-O',"
               "'SWIFT_COMPILATION_MODE':'wholemodule' if name=='Release' else 'incremental',"
               "'DEAD_CODE_STRIPPING':'YES',"
               "'DEBUG_INFORMATION_FORMAT':'dwarf',"
               "'SWIFT_ACTIVE_COMPILATION_CONDITIONS':'DEBUG' if name=='Debug' else ''})")


def drop_func(text, sig):
    """按大括号配平删掉一个函数（从签名行到它自己的右括号）。"""
    i = text.find(sig)
    if i < 0:
        return text
    depth = 0
    k = text.index('{', i)
    while k < len(text):
        if text[k] == '{':
            depth += 1
        elif text[k] == '}':
            depth -= 1
            if depth == 0:
                break
        k += 1
    end = k + 1
    while end < len(text) and text[end] == '\n':
        end += 1
    return text[:i] + text[end:]


def fix_canvas(root):
    p = root / CANVAS
    t = p.read_text(encoding='utf-8')
    before = t
    if TAIL in t:
        t = t.replace(TAIL, TAIL_FIXED, 1)
    for sig in ('    private func preparedOverlay(', '    private func compositeDirect('):
        t = drop_func(t, sig)
    for line in DEAD_LINES:
        t = t.replace(line, '', 1)
    if t != before:
        p.write_text(t, encoding='utf-8')
        print('画布收尾：已补 return canvas，清掉 BMS 叠加死代码')


def fix_project(root):
    p = root / PROJECT
    t = p.read_text(encoding='utf-8')
    if "'-Osize'" in t:
        return
    if OLD_PROJECT not in t:
        raise SystemExit('generate_project.py 优化级别锚点未命中，检查上游是否变动')
    p.write_text(t.replace(OLD_PROJECT, NEW_PROJECT, 1), encoding='utf-8')
    print('工程收尾：Release 已切 -Osize / wholemodule / 死代码剥离')


def verify(root):
    canvas = (root / CANVAS).read_text(encoding='utf-8')
    gp = (root / PROJECT).read_text(encoding='utf-8')
    checks = {
        '画布已补 return canvas': 'return canvas' in canvas,
        '画布无 BMS 叠加死代码': not any(s in canvas for s in
                                  ('compositeDirect', 'preparedOverlay', 'scaledOverlay')),
        '画布括号配平': canvas.count('{') == canvas.count('}'),
        '工程含 -Osize': "'-Osize'" in gp,
    }
    for name, ok in checks.items():
        print(('OK   ' if ok else 'FAIL ') + name)
    if not all(checks.values()):
        raise SystemExit('收尾校验失败')


def main():
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else '.').resolve()
    fix_canvas(root)
    fix_project(root)
    verify(root)
    return 0


if __name__ == '__main__':
    sys.exit(main())
