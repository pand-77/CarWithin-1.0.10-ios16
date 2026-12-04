#!/usr/bin/env python3
"""可选补丁：Pair-Verify 遇到未知/失效控制端时，返回 TLV 错误而不是直接断开。

场景：重签名、换 bundle id 或重装后，Keychain 里留着旧的控制端配对记录。
iOS 16 会先尝试 pair-verify，签名对不上就把连接一关到底，表现在日志里就是
"Pair-Verify 成功后、/auth-setup 之前控制连接被关闭"。

改法来自上游 PR #156（作者 JohnWick2011，未合并）。它让本机按标准协议行为
回一个 (6=2, 7=1) 的 TLV 错误，告诉 iPhone "我不认识你，请重新 pair-setup"。

用法: python3 tools/apply_pairverify_tolerance.py <src_dir>
"""
import pathlib
import sys

OLD = '''                guard let idData = sub[1], let id = String(data: idData, encoding: .utf8),
                      let signature = sub[10], let trustedKey = lookup(id),
                      trustedKey.isValidSignature(signature, for: peerEphemeral + idData + localEphemeral) else {
                    throw ProtocolError.malformed("untrusted controller or invalid signature")
                }'''

NEW = '''                guard let idData = sub[1], let id = String(data: idData, encoding: .utf8),
                      let signature = sub[10] else {
                    throw ProtocolError.malformed("pair-verify identity fields")
                }
                // 旧配对记录失效（重签名/换 bundle id/重装后常见）不是报文错误：
                // 按标准 TLV 告知 iOS 重新走 pair-setup，而不是直接断链。
                guard let trustedKey = lookup(id),
                      trustedKey.isValidSignature(signature, for: peerEphemeral + idData + localEphemeral) else {
                    reset()
                    return TLV8.encode([(6, Data([2])), (7, Data([1]))])
                }'''


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: apply_pairverify_tolerance.py <src_dir>")
        return 2
    target = pathlib.Path(sys.argv[1]) / "Sources" / "TDSCarKitCore" / "Pairing.swift"
    text = target.read_text(encoding="utf-8")
    hits = text.count(OLD)
    if hits != 1:
        print(f"锚点命中 {hits} 次，中止")
        return 1
    target.write_text(text.replace(OLD, NEW, 1), encoding="utf-8")
    print(f"patched: {target}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
