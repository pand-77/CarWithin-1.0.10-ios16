#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 熊猫 MINI 车机：画布 1024×496 铺满 + 编码 30 FPS。

问题：车机屏四周黑边、画面发顿。
原因三条：
  1. 画布按 1024×600 向 CarPlay 请求，而车机面板只有 500 高，
     编码时把 600 等比塞进 500，只到 853 宽，左右留黑边；
  2. CarPlay 的 viewArea 用了用户存下的边距（上 104），画面又缩进中间一小块；
  3. 编码帧率是 AE5i 档写死的 25 FPS —— 那是电动两轮仪表的档位，
     车机上的 CarPlay 地图滚动、动画在 25 下会顿。

改法（对照 PandaPlay：面板尺寸直接当画布，不二次转码）：
  - `preferredSize` = 1024×496 —— CarPlay 一开始就按这个尺寸出画面；
  - `outputSize` 把车机上报的 500 / 496 都收敛到 496 —— 源与编码输出等值，不缩放；
  - 该档强制 `viewArea = .full` —— 画面铺满，不吃旧边距；
  - 该档编码帧率提到 30 FPS，码率随之 2.5 Mbps × 30 / 25 = 3 Mbps。

为什么取 496：车机面板报 1024×500，官方 App 实发 1024×496，差的 4 行是它自己的留边。
画布取 496 与官方一致，上下各留 2 行，肉眼不可见。
另：H.264 4:2:0 要求帧高为偶数，496 满足；以后若要改成奇数高度，得先在
`outputSize` 里补偶数对齐，否则会被校验挡掉、连画面都没有。
"""
import os
import re
import sys

PROFILE_SWIFT = os.path.join("App", "TailingDisplayProfile.swift")
VIEW_SWIFT = os.path.join("App", "ReceiverViewController.swift")

failures = []


def replace(text, old, new, label):
    if old in text and text.count(old) == 1:
        return text.replace(old, new, 1)
    if old in text:
        failures.append("%s（命中 %d 次）" % (label, text.count(old)))
        return text
    pattern = re.compile(r"\s*".join(re.escape(part) for part in re.split(r"[ \t\n]+", old)))
    hits = list(pattern.finditer(text))
    if len(hits) != 1:
        failures.append(label)
        return text
    return text[:hits[0].start()] + new + text[hits[0].end():]


def patch(root):
    profile_path = os.path.join(root, PROFILE_SWIFT)
    view_path = os.path.join(root, VIEW_SWIFT)

    with open(profile_path, "r", encoding="utf-8") as handle:
        profile = handle.read()
    with open(view_path, "r", encoding="utf-8") as handle:
        view = handle.read()

    if "height: 496)" in profile:
        print("已是补丁状态（already applied）")
        return True

    original_profile, original_view = profile, view

    # --- A. 档位说明与首选尺寸改成车机面板 --------------------------------
    profile = replace(
        profile,
        "    /// 极核 AE5i Pro 6.2 寸仪表：媒体协商上报 1024×600，按 1024×600 一比一请求 CarPlay 画面。\n"
        "    case zeehoAE5i\n",
        "    /// 熊猫 MINI 车机（HUName EC-GJ-6858，亿连/YL 家族）：媒体身份握手时上报面板 1024×500，\n"
        "    /// 官方 App 实发 1024×496。画布取 1024×496：源与编码输出等值，不缩放、四周不留黑边。\n"
        "    case zeehoAE5i\n",
        "档位说明",
    )

    profile = replace(
        profile,
        "        case .zeehoAE5i: return InstrumentFrameSize(width: 1024, height: 600)\n",
        "        // CarPlay 会在车机上报尺寸之前就起画面，这里直接给车机面板的宽高，\n"
        "        // 免得先按 600 起、再缩进面板时缩出黑边。\n"
        "        case .zeehoAE5i: return InstrumentFrameSize(width: 1024, height: 496)\n",
        "preferredSize",
    )

    # --- B. 输出尺寸收敛到同一处，源与输出等值 ----------------------------
    profile = replace(
        profile,
        "        case .zeehoAE4i, .zeehoAE5i:\n",
        "        case .zeehoAE4i:\n",
        "outputSize 拆分",
    )

    profile = replace(
        profile,
        "            return reported\n        }\n    }\n}\n",
        "            return reported\n"
        "        case .zeehoAE5i:\n"
        "            // 车机面板报 1024×500，官方 App 实际发的是 1024×496。\n"
        "            // 两个都认，但一律输出 1024×496，保证 CarPlay 源与编码输出等值。\n"
        "            guard reported.width == 1024, [496, 500].contains(reported.height) else { return nil }\n"
        "            return preferredSize\n"
        "        }\n    }\n}\n",
        "outputSize 收敛",
    )

    # --- C. 显示区域强制铺满 ------------------------------------------------
    view = replace(
        view,
        "        config.viewArea = DisplayViewArea.load(output: outputMode.rawValue)\n",
        "        // 熊猫 MINI 的画布就是车机面板本身，显示区域必须铺满；\n"
        "        // 用户存下的边距（例如上 104）会把画面缩进中间，四周留黑边。\n"
        "        config.viewArea = (outputMode == .zeehoAE5i)\n"
        "            ? DisplayViewArea.full : DisplayViewArea.load(output: outputMode.rawValue)\n",
        "viewArea 铺满",
    )

    # --- D. 该档编码帧率 25 -> 30 ------------------------------------------
    view = replace(
        view,
        "    private var selectedZeehoFrameRate: ZeehoFrameRate {\n"
        "        if outputMode == .zeehoAE4i || outputMode == .zeehoAE6 { return selectedZeehoAE4iFrameRate }\n",
        "    private var selectedZeehoFrameRate: ZeehoFrameRate {\n"
        "        if outputMode == .zeehoAE4i || outputMode == .zeehoAE6 { return selectedZeehoAE4iFrameRate }\n"
        "        // 熊猫 MINI 是车机，CarPlay 有地图滚动和动画，25 会顿；这一档提到 30，\n"
        "        // 码率随 ZeehoFrameRate.bitrate 自动变成 2.5 Mbps × 30 / 25 = 3 Mbps。\n"
        "        if outputMode == .zeehoAE5i { return .fps30 }\n",
        "帧率 30",
    )

    # --- E. 设置页文案同步 --------------------------------------------------
    view = replace(
        view,
        "            case .zeehoAE5i: name = \"极核 AE5i Pro 6.2 寸（1024×600）\"\n",
        "            case .zeehoAE5i: name = \"熊猫 MINI 车机（1024×496）\"\n",
        "档位名称",
    )

    view = replace(
        view,
        "                rows.append(.info(CWL(\"画面规格\"), \"1024×600 · H.264\"))\n",
        "                rows.append(.info(CWL(\"画面规格\"), \"1024×496 · H.264 · 30 FPS\"))\n",
        "画面规格文案",
    )

    if failures:
        print("补丁未应用，锚点不匹配：")
        for item in failures:
            print("  -", item)
        return False

    if profile == original_profile and view == original_view:
        print("没有可改的内容（already applied）")
        return True

    with open(profile_path, "w", encoding="utf-8") as handle:
        handle.write(profile)
    with open(view_path, "w", encoding="utf-8") as handle:
        handle.write(view)
    print("已应用：画布 1024×496 + 输出收敛 + viewArea 铺满 + 编码 30 FPS")
    return True


if __name__ == "__main__":
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    sys.exit(0 if patch(root) else 1)