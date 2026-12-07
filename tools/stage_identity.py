#!/usr/bin/env python3
"""从 identity/*.b64 还原 CarPlay 身份文件到 App/BundledIdentity/。

没有这三份文件也能编译，但本机 CarPlay 起不来，所以构建前必须放好。
身份放好后按顺序跑 tools/panda_*.py 收尾脚本（补 return、清死代码、删无关功能、Release 切 -Osize）。
用法: python3 tools/stage_identity.py <src_dir>
"""
import base64
import pathlib
import subprocess
import sys

FILES = ["certificate.p7b", "leaf.cer", "private.x963"]


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: stage_identity.py <src_dir>")
        return 2
    src = pathlib.Path(sys.argv[1])
    here = pathlib.Path(__file__).resolve().parent
    repo = here.parent / "identity"
    dst = src / "App" / "BundledIdentity"
    dst.mkdir(parents=True, exist_ok=True)
    for name in FILES:
        raw = base64.b64decode("".join((repo / f"{name}.b64").read_text(encoding="ascii").split()))
        (dst / name).write_bytes(raw)
        print(f"{name}: {len(raw)} bytes")
    for hook in ("panda_final_fix.py", "panda_cut_updates.py", "panda_home_ui.py"):
        hook_path = here / hook
        if hook_path.exists():
            print(f"—— 收尾：{hook} ——")
            subprocess.run([sys.executable, str(hook_path), str(src)], check=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
