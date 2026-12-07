#!/usr/bin/env python3
"""从 identity/*.b64 还原 CarPlay 身份文件到 App/BundledIdentity/。

没有这三份文件也能编译，但本机 CarPlay 起不来，所以构建前必须放好。
身份放好后顺带跑一次 panda_final_fix.py（补 return、清 BMS 叠加死代码、Release 切 -Osize）。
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
    fix = here / "panda_final_fix.py"
    if fix.exists():
        print("—— 收尾修正 ——")
        subprocess.run([sys.executable, str(fix), str(src)], check=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
