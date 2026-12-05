#!/usr/bin/env python3
"""CarWithin 1.0.10 —— 把仪表触摸（辅助通道 0x20）转成 CarPlay HID 触摸。

现状（改前）：
  - `TailingConnection.auxiliary()` 收到 `0x20` 只调 logInput，然后 `continue`，事件被丢掉；
  - `NativeReceiver.handleZeehoInput()` 的 guard 里写死 `case let .button(...)`，
    触摸事件就算传上来也会在函数开头被 return 掉。
  所以车机屏有画面、手指没反应。

改法（两处，都不改协议）：
  1. `0x20` 收到后先用 `ZeehoInputParsing.parseTouch` 解析，再交给 onInput 回调；
  2. `handleZeehoInput` 增加 `.touch` 分支：把面板像素归一化成 0…1，
     交给已有的 `touches(source:points:)` 统一映射到 CarPlay 画布并下发 HID。

坐标说明：熊猫 MINI 在媒体身份握手时上报面板 1024×500，触摸坐标就在这个空间里。
归一化后由 `touches()` 按 CarPlay 画布尺寸换算，所以画布尺寸变化时这里不用改。
若实车出现触点偏移，改的是这里的除数（面板宽高），不是 touches()。
"""
import os
import re
import sys

CONNECTION_SWIFT = os.path.join("App", "TailingConnection.swift")
RECEIVER_SWIFT = os.path.join("App", "NativeReceiver.swift")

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
    connection_path = os.path.join(root, CONNECTION_SWIFT)
    receiver_path = os.path.join(root, RECEIVER_SWIFT)

    with open(connection_path, "r", encoding="utf-8") as handle:
        connection = handle.read()
    with open(receiver_path, "r", encoding="utf-8") as handle:
        receiver = handle.read()

    if "触摸: 槽" in receiver:
        print("已是补丁状态（already applied）")
        return True

    original_connection, original_receiver = connection, receiver

    # --- A. 辅助通道 0x20：解析并上抛触摸 -----------------------------------
    connection = replace(
        connection,
        "            case 0x20:\n"
        "                logInput(\"反控触摸 0x20\", request.payload)\n"
        "                continue\n",
        "            case 0x20:\n"
        "                logInput(\"反控触摸 0x20\", request.payload)\n"
        "                // 车机屏触摸走辅助通道 0x20：type(u16) x(u16) y(u16) slot(u16)。\n"
        "                if let touch = ZeehoInputParsing.parseTouch(request.payload) {\n"
        "                    onInput?(.touch(x: touch.x, y: touch.y, slot: touch.slot, down: touch.down))\n"
        "                } else {\n"
        "                    log(\"反控触摸 0x20 载荷无法解析，已忽略\")\n"
        "                }\n"
        "                continue\n",
        "0x20 上抛触摸",
    )

    # --- B. handleZeehoInput 增加 .touch 分支 --------------------------------
    receiver = replace(
        receiver,
        "            guard let self, self.generation == generation, self.activeMedia != nil,\n"
        "                  case let .button(code, type) = event else { return }\n",
        "            guard let self, self.generation == generation, self.activeMedia != nil else { return }\n"
        "            if case let .touch(x, y, slot, down) = event {\n"
        "                // 仪表触摸坐标用的是它自己的面板尺寸（熊猫 MINI 上报 1024×500），\n"
        "                // 这里先归一化，再交给 touches() 按 CarPlay 画布换算，两处不重复写像素。\n"
        "                let nx = min(max(Double(x) / 1024.0, 0), 1)\n"
        "                let ny = min(max(Double(y) / 500.0, 0), 1)\n"
        "                log(\"触摸: 槽 \\(slot) \\(down ? \"按下\" : \"抬起\") 原始(\\(x),\\(y)) → 归一(\\(String(format: \"%.3f\", nx)), \\(String(format: \"%.3f\", ny)))\")\n"
        "                self.touches(source: \"zeeho\", down ? [TouchPoint(id: slot, x: nx, y: ny)] : [])\n"
        "                return\n"
        "            }\n"
        "            guard case let .button(code, type) = event else { return }\n",
        "handleZeehoInput 触摸分支",
    )

    if failures:
        print("补丁未应用，锚点不匹配：")
        for item in failures:
            print("  -", item)
        return False

    if connection == original_connection and receiver == original_receiver:
        print("没有可改的内容（already applied）")
        return True

    with open(connection_path, "w", encoding="utf-8") as handle:
        handle.write(connection)
    with open(receiver_path, "w", encoding="utf-8") as handle:
        handle.write(receiver)
    print("已应用：辅助通道 0x20 上抛 + handleZeehoInput 触摸分支")
    return True


if __name__ == "__main__":
    root = sys.argv[1] if len(sys.argv) > 1 else "."
    sys.exit(0 if patch(root) else 1)