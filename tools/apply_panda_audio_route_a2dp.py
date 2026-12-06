#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""熊猫 MINI 音频改走「方案 A」：CarPlay 的声音交给车机，手机音乐仍能走蓝牙。

背景（2026-12-06 实车日志）：
  apply_panda_audio_local.py 为了把声音留在手机上，做了两件事——category 用
  `.playback` 且**不申请** `.allowBluetoothA2DP`，然后无条件
  `overrideOutputAudioPort(.speaker)`。结果 CarPlay 的声音确实到了 iPhone 扬声器，
  但整机 A2DP 通路跟着被掐断：日志里 `当前声音路由：GEELY_BT（BluetoothA2DPOutput）`
  在 override 之后变成 `扬声器（Speaker）`，手机自己的音乐再也送不到车机。

  iOS 的 AVAudioSession 是进程级的，只要有一个活跃 session 不支持 A2DP，系统就会把
  蓝牙音频通路整体降级——"禁掉蓝牙"和"还能用蓝牙放音乐"不可能同时成立。

方案 A：
  category 恢复 `.allowBluetoothA2DP`（纯播放流），去掉 override。
  CarPlay 音频跟随系统路由——车机有 CarPlay 音频通道（CarAudio，日志里出现过），
  所以导航声从车机喇叭出；手机音乐照旧 A2DP 到车机，两者不打架。
  代价是 A2DP 固有的 150–250 ms 延迟，这是蓝牙本身的账，不是这个补丁的。

保留：需要麦克风的流（Siri/通话回传）仍用 `.playAndRecord + .defaultToSpeaker`。
幂等：锚点已处理时跳过。
"""
import pathlib, sys

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".").resolve()
AUDIO = 'App/CarPlayAudio.swift'
errors = []

def read(rel):
    path = root / rel
    return path.read_text(encoding='utf-8') if path.exists() else None

def cut(old, new, label):
    text = read(AUDIO)
    if text is None:
        errors.append(f'{label}：{AUDIO} 不存在')
        return
    hits = text.count(old)
    if hits == 0:
        print(f'  skip {label}：锚点已处理')
        return
    if hits != 1:
        errors.append(f'{label}：锚点命中 {hits} 次（应为 1 次）')
        return
    (root / AUDIO).write_text(text.replace(old, new, 1), encoding='utf-8')
    print(f'  ok   {label}')

print('== 熊猫音频方案 A（交给车机）==')

# 1) 纯播放流恢复 A2DP 能力
cut(
    '                var options: AVAudioSession.CategoryOptions = needsDuplexCategory ? [.defaultToSpeaker] : []\n'
    '                // 熊猫档位不把 CarPlay 声音交给蓝牙：连 A2DP 都不申请。\n'
    '                if BackgroundKeepAlive.holdsAudioSession { options.insert(.mixWithOthers) }\n',
    '                // 方案 A：纯播放流申请 A2DP，CarPlay 音频跟随系统路由（车机 CarAudio / 蓝牙 A2DP），\n'
    '                // 手机自己的音乐也才能继续走蓝牙送到车机。\n'
    '                var options: AVAudioSession.CategoryOptions = needsDuplexCategory ? [.defaultToSpeaker] : [.allowBluetoothA2DP]\n'
    '                if BackgroundKeepAlive.holdsAudioSession { options.insert(.mixWithOthers) }\n',
    'category 恢复 allowBluetoothA2DP')

# 2) 去掉把输出拉回扬声器的 override（含双工类别回退）
cut(
    '                // 熊猫档位：CarPlay 的声音固定交给本机（iPhone 扬声器），不交给蓝牙。\n'
    '                // 这里不再按当前路由分支——车机蓝牙即使连着，也把输出拉回扬声器。\n'
    '                do {\n'
    '                    try session.overrideOutputAudioPort(.speaker)\n'
    '                    Self.hasSpeakerOverride = true\n'
    '                    onLog?(CWL("CarPlay 音频固定在 iPhone 扬声器播放（不走蓝牙）"))\n'
    '                } catch {\n'
    '                    // 少数系统版本不允许在 .playback 下 override：退回双工类别 + defaultToSpeaker，\n'
    '                    // 效果同样是强制扬声器，且不抛错，免得整条音频流跟着停摆。\n'
    '                    do {\n'
    '                        try session.setCategory(.playAndRecord, mode: .default, options: options.union(.defaultToSpeaker))\n'
    '                        Self.hasSpeakerOverride = true\n'
    '                        onLog?(CWL("CarPlay 音频固定在 iPhone 扬声器播放（双工类别回退）"))\n'
    '                    } catch {\n'
    '                        Self.deactivateSessionIfIdle()\n'
    '                        throw error\n'
    '                    }\n'
    '                }\n',
    '                // 方案 A：不再 override 到扬声器，否则整条 A2DP 通路会被系统降级，\n'
    '                // 手机自己的音乐也就送不到车机了。这里只记录实际落到的路由。\n'
    '                onLog?(CWL("CarPlay 音频跟随系统路由：{1}", [String(describing: session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ", "))]))\n',
    '去掉 speaker override')

if errors:
    print('\n中止：')
    for item in errors:
        print('  -', item)
    sys.exit(1)

# 3) 残留检查：不该再有强制扬声器的逻辑
text = read(AUDIO) or ''
left = [token for token in ('overrideOutputAudioPort(.speaker)', '固定在 iPhone 扬声器播放') if token in text]
if left:
    print('  注意 仍有：' + ', '.join(left))
else:
    print('  ok   无强制扬声器残留')

print('\n完成：CarPlay 音频回到车机（CarAudio / A2DP），不再干涉系统蓝牙路由。')