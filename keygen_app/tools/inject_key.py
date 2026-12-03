"""把 KEYGEN_PRIV_HEX 环境变量里的 Ed25519 私钥写成 XOR 掩码形式的 Swift 常量。

为什么这样做：仓库是 public，明文私钥绝不能进 git。CI 在构建前用 Secret 生成
EmbeddedKey.swift（只含 32 字节掩码），APP 运行时再用 sha256(salt) 异或还原。
掩码本身对搜索引擎/keyword 扫描不可读，但**拿到 IPA 的人仍然可以还原私钥** ——
所以这个 IPA 只装在自己设备上，不要发给买家。
"""

import hashlib
import os
import pathlib
import sys

SALT = "BotWKeygenApp-v1-salt"
OUT = pathlib.Path(__file__).resolve().parent.parent / "Sources" / "EmbeddedKey.swift"


def main() -> int:
    priv_hex = (os.environ.get("KEYGEN_PRIV_HEX") or "").strip()
    if len(priv_hex) != 64:
        print(
            "ERROR: secret KEYGEN_PRIV_HEX 缺失或不是 64 个 hex 字符（Ed25519 raw 私钥 32 字节）",
            file=sys.stderr,
        )
        return 1
    try:
        raw = bytes.fromhex(priv_hex)
    except ValueError:
        print("ERROR: KEYGEN_PRIV_HEX 不是合法十六进制", file=sys.stderr)
        return 1
    if len(raw) != 32:
        print(f"ERROR: KEYGEN_PRIV_HEX 解码后 {len(raw)} 字节，应为 32", file=sys.stderr)
        return 1

    ks = hashlib.sha256(SALT.encode()).digest()
    mask = bytes(a ^ b for a, b in zip(raw, ks))

    text = (
        "import Foundation\n\n"
        "// 构建期由 CI 生成：只写入 XOR 掩码，仓库里不留明文私钥。\n"
        "enum EmbeddedKey {\n"
        f'    static let xorMaskHex = "{mask.hex()}"\n'
        f'    static let salt = "{SALT}"\n'
        "}\n"
    )
    OUT.write_text(text, encoding="utf-8")
    print(f"wrote {OUT} ({len(text)} bytes)")
    print(f"mask = {mask.hex()}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
