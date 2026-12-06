#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 打开熊猫 MINI 档的反控输入，让触摸真正上来。

根因（实车日志定位）：
  `NativeReceiver` 建 ZeehoOutput 时写的是
      onInput: configuration.zeehoHandlebarInput ? { ... } : nil
  而 `ReceiverViewController` 只给 AE6 档打开：
      config.zeehoHandlebarInput = outputMode == .zeehoAE6
  熊猫 MINI 用的是 AE5i 档，于是 onInput 是 nil —— `0x20` 触摸解析成功后
  `onInput?(...)` 是空操作，事件被静默丢掉。表现就是日志里只有
  「[输入诊断] 反控触摸 0x20 …」原文，既没有「触摸: 槽」也没有「无法解析」。

改法：AE5i 档同样打开反控输入。一行判断，不动其他档位。
"""
import os
import sys

VIEW_SWIFT = os.path.join("App", "ReceiverViewController.swift")
INPUT_SWIFT = os.path.join("App", "ZeehoInput.swift")

OLD = "            config.zeehoHandlebarInput = outputMode == .zeehoAE6\n"
NEW = (
    "            // 熊猫 MINI 要反控触屏：这个开关不开，onInput 为 nil，\n"
    "            // 触摸即使解析成功也会被静默丢掉（日志里只剩 0x20 原文）。\n"
    "            config.zeehoHandlebarInput = outputMode == .zeehoAE6 || outputMode == .zeehoAE5i\n"
)


PARSE_OLD = "            return (x, y, slot, type == 1 || type == 2)\n"
PARSE_NEW = (
    "            // 实车抓包：type 2 = 按下，type 3 = 移动，type 1 = 抬起。\n"
    "            // 移动必须继续算「按下」，否则拖动会被当成抬手；只有 1/4 才释放槽位。\n"
    "            return (x, y, slot, type != 1 && type != 4)\n"
)


def patch(root):
    path = os.path.join(root, VIEW_SWIFT)
    with open(path, "r", encoding="utf-8") as handle:
        text = handle.read()

    if "outputMode == .zeehoAE5i\n" in text and "zeehoHandlebarInput = outputMode == .zeehoAE6 ||" in text:
        print("已是补丁状态（already applied）")
        return True

    if text.count(OLD) != 1:
        print("补丁未应用，锚点命中 %d 次" % text.count(OLD))
        return False

    text = text.replace(OLD, NEW, 1)

    # --- B. 触摸三态映射：2=按下 3=移动 1=抬起 ----------------------------
    audio_note = ""
    input_path = os.path.join(root, INPUT_SWIFT)
    with open(input_path, "r", encoding="utf-8") as handle:
        parse = handle.read()
    if PARSE_OLD in parse:
        parse = parse.replace(PARSE_OLD, PARSE_NEW, 1)
        with open(input_path, "w", encoding="utf-8") as handle:
            handle.write(parse)
        audio_note = " + 触摸三态映射（2 按下 / 3 移动 / 1 抬起）"
    elif PARSE_NEW not in parse:
        print("补丁未应用，parseTouch 锚点不匹配")
        return False

    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)
    print("已应用：AE5i 档打开反控输入（zeehoHandlebarInput = true）" + audio_note)
    return True


if __name__ == "__main__":
    sys.exit(0 if patch(sys.argv[1] if len(sys.argv) > 1 else ".") else 1)
