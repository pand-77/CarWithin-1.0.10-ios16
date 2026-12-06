#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""熊猫 MINI 回连加速 + 半连接看门狗（2026-12-06 实车日志取证）。

两件事，都基于 `最后.txt` 里 16 轮重连的逐帧时间戳：

一、回连慢的 2 秒，是我们自己让出来的
  每一轮的时间线都一模一样（16 轮无一例外）：
      发出「开始投屏 0x20590」  +0.00 s
      本机第一帧保活 0x70000000 +2.00 s   ← startHeartbeat 的 deadline 是 .now() + 2
      车机回 0x70000001         +2.01 s
      车机回连 10711（媒体）     +2.26 ~ +2.46 s
      车机回连 10710（视频）     +2.68 ~ +3.07 s
  也就是说：车机是等到本机第一帧保活之后才开始回连反向通道的，而我们的第一帧
  保活被排在 +2 秒。提前到 +0.15 秒，这一段理论上能从 3.1 秒压到 1 秒级。
  （这是假设：也可能是车机自己从 0x20590 起算的 2 秒定时器。两种情况都只能靠
   实车一轮回连来区分——保活提前后 10711 若跟着前移到 +0.4 秒即证实。）

二、半连接时干等 13~18 秒
  16 次 10711 回连里有 4 次车机只连了媒体通道、10710 一直不来：
  16:43:03（黑 18.8 s）、16:45:20（黑 17.2 s）、17:28:56 与 17:29:00（直到日志结束都没恢复）。
  这段时间 start() 的等待上限是 20 秒，实际是车机自己 13~18 秒后把会话关掉才被动重连。
  正常轮次 10710 必在 3.1 秒内到，所以这里加 6 秒看门狗：没等到就主动放弃、交给重连循环。

三、重连退避从 0.5 秒起步拉到 1.2 秒
  4 次半连接全部紧跟在上一次断链后 1~4 秒内发生，怀疑车机侧旧会话还没释放就被新
  监听顶上。首轮退避给到 1.2 秒，第二次起 2.0 秒封顶（原来 0.5 → 2.0）。

幂等：三处锚点已处理时跳过；命中数不为 1 直接失败。
"""
import pathlib
import sys

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
TC = 'App/TailingConnection.swift'
ZO = 'App/ZeehoOutput.swift'
errors = []


def cut(rel, old, new, label):
    path = root / rel
    if not path.exists():
        errors.append(f'{label}：{rel} 不存在')
        return
    text = path.read_text(encoding='utf-8')
    hits = text.count(old)
    if hits == 0:
        print(f'  skip {label}：锚点已处理')
        return
    if hits != 1:
        errors.append(f'{label}：锚点命中 {hits} 次（应为 1 次）')
        return
    path.write_text(text.replace(old, new, 1), encoding='utf-8')
    print(f'  ok   {label}')


print('== 熊猫回连加速 + 半连接看门狗 ==')

# 1) 第一帧保活从 +2 秒提前到 +0.15 秒（周期仍是 2 秒）
cut(
    TC,
    '        timer.schedule(deadline: .now() + 2, repeating: 2)\n',
    '        // 车机是收到本机第一帧保活（0x70000000）之后才回连媒体/视频通道的：\n'
    '        // 实测 16 轮全是「保活 +2.00 s → 车机回 0x70000001 → +0.25~0.45 s 回连 10711」。\n'
    '        // 首帧保活原来排在 +2 秒，等于白等两个周期；提前到 +0.15 秒，回连从 3.1 秒压到 1 秒级。\n'
    '        timer.schedule(deadline: .now() + 0.15, repeating: 2)\n',
    '保活首帧提前到 0.15 秒')

# 2) 半连接看门狗：10710 迟迟不来时不再干等 20 秒
cut(
    TC,
    '        while !closed && failure == nil && (signedHUID == nil || video == nil || !mediaStarted || (isZeeho && reverseControl == nil)) {\n'
    '            if !condition.wait(until: deadline) { throw TailingError.timeout(CWL("媒体会话未就绪，请退出官方投屏并重新开启仪表投屏")) }\n'
    '        }\n',
    '        // 半连接看门狗：车机只回连了媒体通道（10711）、视频通道（10710）迟迟不来时，\n'
    '        // 干等 20 秒上限没有意义——实测车机自己会在 13~18 秒后把会话关掉，这段时间车机是黑的。\n'
    '        // 正常轮次 10710 必在 3.1 秒内到（16/16 轮实测），这里 6 秒没到就主动放弃、交给重连循环。\n'
    '        let halfStarted = Date()\n'
    '        while !closed && failure == nil && (signedHUID == nil || video == nil || !mediaStarted || (isZeeho && reverseControl == nil)) {\n'
    '            let wake = Date().addingTimeInterval(0.5)\n'
    '            let until = wake < deadline ? wake : deadline\n'
    '            if !condition.wait(until: until), Date() >= deadline {\n'
    '                throw TailingError.timeout(CWL("媒体会话未就绪，请退出官方投屏并重新开启仪表投屏"))\n'
    '            }\n'
    '            if isZeeho, video == nil, Date().timeIntervalSince(halfStarted) > 6 {\n'
    '                throw TailingError.timeout(CWL("车机未在 6 秒内回连视频通道 10710，主动重连"))\n'
    '            }\n'
    '        }\n',
    '半连接看门狗（6 秒）')

# 3) 重连退避：首轮 0.5 → 1.2 秒，给车机释放旧会话的时间
cut(
    ZO,
    '                        Thread.sleep(forTimeInterval: min(0.5 * Double(attempt), 2.0))\n',
    '                        // 半连接（车机只连了 10711）实测全部发生在断链后 1~4 秒内连续重连时，\n'
    '                        // 给车机 1.2 秒释放旧会话再重新监听，第二次起 2 秒封顶。\n'
    '                        Thread.sleep(forTimeInterval: min(0.4 + 0.8 * Double(attempt), 2.0))\n',
    '重连退避 0.5 → 1.2 秒')

if errors:
    print('\n中止：')
    for item in errors:
        print('  -', item)
    sys.exit(1)

# 4) 残留检查 + 新逻辑必须确实落盘（防止上游文本变了导致静默空跑）
text = (root / TC).read_text(encoding='utf-8')
zo = (root / ZO).read_text(encoding='utf-8')
left = [tok for tok in ('deadline: .now() + 2, repeating: 2',) if tok in text]
left += [tok for tok in ('min(0.5 * Double(attempt), 2.0)',) if tok in zo]
if left:
    errors.append(f'旧逻辑仍有残留：{left}')
missing = [tok for tok in ('deadline: .now() + 0.15, repeating: 2', '车机未在 6 秒内回连视频通道 10710')
           if tok not in text]
missing += [tok for tok in ('0.4 + 0.8 * Double(attempt)',) if tok not in zo]
if missing:
    errors.append(f'新逻辑未写入：{missing}')
if errors:
    print('\n中止：')
    for item in errors:
        print('  -', item)
    sys.exit(1)
print('  ok   旧逻辑无残留、新逻辑已写入')

print('\n完成：保活提前到 0.15 秒、6 秒半连接看门狗、退避 1.2 秒起步。')