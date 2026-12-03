"""把 KEYGEN_PRIV_HEX 写成 Android 侧的 XOR 掩码常量（对应 android_keygen/Sources 的 EmbeddedKey.java）。

与 iOS 版完全一致的方案：仓库只放空占位，CI 用 Secret 生成 32 字节掩码，
APP 运行时 mask[i] ^ sha256(salt)[i] 还原私钥。
"""

import hashlib
import os
import pathlib
import sys

SALT = "BotWKeygenApp-v1-salt"
PUB_HEX = "E4B7B1F53CAC41853BDAF12BE7CC8D39995AC3C756D8BD9E89E2C60E64B6BD4E"
OUT = pathlib.Path(__file__).resolve().parent.parent / "src" / "org" / "nxnative" / "botwkeygen" / "EmbeddedKey.java"


def main() -> int:
    priv_hex = (os.environ.get("KEYGEN_PRIV_HEX") or "").strip()
    if len(priv_hex) != 64:
        print("ERROR: secret KEYGEN_PRIV_HEX 缺失或不是 64 个 hex 字符", file=sys.stderr)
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
        "package org.nxnative.botwkeygen;\n\n"
        "/**\n"
        " * 构建期由 CI 生成：只写入 XOR 掩码，仓库里不留明文私钥。\n"
        " */\n"
        "public final class EmbeddedKey {\n"
        f'    public static final String XOR_MASK_HEX = "{mask.hex()}";\n'
        f'    public static final String SALT = "{SALT}";\n'
        "    /** 期望公钥，用于 APP 内自检。 */\n"
        f'    public static final String EXPECTED_PUBLIC_HEX = "{PUB_HEX}";\n\n'
        "    private EmbeddedKey() {\n"
        "    }\n"
        "}\n"
    )
    OUT.write_text(text, encoding="utf-8")
    print(f"wrote {OUT} ({len(text)} bytes)")
    print(f"mask = {mask.hex()}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
