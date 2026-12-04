#!/usr/bin/env python3
"""把 iOS 16 的 SETUP 兼容分支打上游源码上。

用法: python3 tools/apply_ios16_fix.py <src_dir>
锚点必须唯一命中一次，否则直接以非零码退出，避免改错位置还继续构建。
"""
import pathlib
import sys

OLD = '''        case ("SETUP", _):
            guard state.cipher != nil, state.authenticated, let secret = state.verify?.mediaSecret else {
                throw ProtocolError.malformed(CWL("在配件会话通过验证前收到 SETUP"))
            }'''

NEW = '''        case ("SETUP", _):
            // iOS 16 在已配对会话恢复时不会再发 POST /auth-setup，若仍要求 state.authenticated
            // 就会把 SETUP 判为「未验证」并直接失败（表现为收不到控制连接/画面）。
            // 只要 Pair-Verify 已完成（控制通道已加密且拿到媒体密钥），就按已配对会话继续。
            guard state.cipher != nil, let secret = state.verify?.mediaSecret else {
                throw ProtocolError.malformed(CWL("在配件会话通过验证前收到 SETUP"))
            }
            if !state.authenticated {
                log(CWL("SETUP 到达时尚未收到 auth-setup（iOS 16 行为），按已配对会话继续"))
            }'''


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: apply_ios16_fix.py <src_dir>")
        return 2
    target = pathlib.Path(sys.argv[1]) / "App" / "NativeReceiver.swift"
    text = target.read_text(encoding="utf-8")
    hits = text.count(OLD)
    if hits != 1:
        print(f"锚点命中 {hits} 次，中止（上游可能已改过这段，需要人工复核）")
        return 1
    target.write_text(text.replace(OLD, NEW, 1), encoding="utf-8")
    print(f"patched: {target}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
