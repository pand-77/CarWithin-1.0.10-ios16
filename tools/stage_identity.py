#!/usr/bin/env python3
"""从 identity/*.b64 还原 CarPlay 身份文件到 App/BundledIdentity/。

identity/ 不入库（公开仓库）；缺文件时跳过并警告，不让编译验证失败。
没有这三份文件也能编译，但本机 CarPlay 起不来，实车构建前必须本地放好。
源码已经全部入库在 src/，这里只做解码，不再跑任何补丁/收尾脚本。
用法: python3 tools/stage_identity.py <src_dir>
"""
import base64
import pathlib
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
    missing = [name for name in FILES if not (repo / f"{name}.b64").is_file()]
    if missing:
        print(f"WARNING: identity files missing {missing}, skipping identity staging; "
              "build will compile but CarPlay identity is not bundled.")
        return 0
    dst.mkdir(parents=True, exist_ok=True)
    for name in FILES:
        raw = base64.b64decode("".join((repo / f"{name}.b64").read_text(encoding="ascii").split()))
        (dst / name).write_bytes(raw)
        print(f"{name}: {len(raw)} bytes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
