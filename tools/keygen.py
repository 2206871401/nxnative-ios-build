#!/usr/bin/env python3
"""
离线一机一码 Ed25519 算号器 (keygen.py)
---------------------------------------
依赖: pip install cryptography

功能:
1. 首次运行在当前目录自动生成 Ed25519 私钥 private_key.pem（仅本地保存，严禁放进 App 或上传 GitHub）。
2. 将 32 字节原始公钥与 32 字节随机掩码做 XOR 异或拆分，输出 Swift 代码片段 (k1, k2)
   以及用于 GitHub Actions 构建参数的十六进制字符串 (SHADER_K1, SHADER_K2)。
3. 交互式或命令行输入买家机器码（自动去空格、转大写），输出 Base64 离线授权码。

用法:
  python keygen.py                          # 交互模式：打印 k1/k2 并循环签发授权码
  python keygen.py --show-swift             # 仅打印 Swift k1/k2 数组和 GitHub Secret 十六进制串
  python keygen.py --new-mask               # 重新随机生成一组 XOR 掩码 (k1, k2)（不影响已签发授权码）
  python keygen.py --code A1B2-C3D4-E5F6-7890          # 单次签发授权码
  python keygen.py --verify A1B2-C3D4-E5F6-7890 <BASE64>  # 本地验签测试
"""

import argparse
import base64
import hashlib
import json
import os
import secrets
import sys
from pathlib import Path

try:
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric import ed25519
except ImportError:
    sys.exit("缺少依赖 cryptography，请先运行: pip install cryptography")

BASE_DIR = Path(__file__).resolve().parent
KEY_FILE = BASE_DIR / "private_key.pem"
MASK_FILE = BASE_DIR / "public_mask.json"
PACK_KEY_FILE = BASE_DIR / "pack_key.json"
PACK_KEY_DOMAIN = b"dm.encfs.v1:"


def normalize_device_code(raw: str) -> str:
    """去除所有空白字符并转为大写，与 iOS 端 ShaderCacheHelper 规范化逻辑完全一致。"""
    return "".join(raw.split()).upper()


def load_or_create_private_key(key_path: Path) -> ed25519.Ed25519PrivateKey:
    if key_path.is_file():
        data = key_path.read_bytes()
        key = serialization.load_pem_private_key(data, password=None)
        if not isinstance(key, ed25519.Ed25519PrivateKey):
            raise RuntimeError(f"{key_path} 不是有效的 Ed25519 私钥文件")
        return key

    key = ed25519.Ed25519PrivateKey.generate()
    pem = key.private_bytes(
        encoding=serialization.Encoding.PEM,
        format=serialization.PrivateFormat.PKCS8,
        encryption_algorithm=serialization.NoEncryption(),
    )
    key_path.write_bytes(pem)
    try:
        os.chmod(key_path, 0o600)
    except OSError:
        pass
    print(f"[已生成] 全新 Ed25519 私钥已保存至: {key_path}")
    print("         ⚠️ 请妥善备份 private_key.pem，绝对不要放进 App 或上传到公开仓库！\n")
    return key


def load_or_create_xor_pair(pub_raw: bytes, mask_path: Path, force_new: bool = False):
    assert len(pub_raw) == 32
    if not force_new and mask_path.is_file():
        try:
            saved = json.loads(mask_path.read_text(encoding="utf-8"))
            k1 = bytes.fromhex(saved["k1"])
            k2 = bytes.fromhex(saved["k2"])
            if len(k1) == 32 and len(k2) == 32 and bytes(a ^ b for a, b in zip(k1, k2)) == pub_raw:
                return k1, k2
        except Exception:
            pass

    k2 = secrets.token_bytes(32)
    k1 = bytes(p ^ m for p, m in zip(pub_raw, k2))
    mask_path.write_text(
        json.dumps({"k1": k1.hex(), "k2": k2.hex()}, indent=2) + "\n",
        encoding="utf-8",
    )
    return k1, k2


def derive_effective_pack_key(pack_secret: bytes, pub_raw: bytes) -> bytes:
    """Derive 32-byte ChaCha20 key bound to BOTH pack_secret and Ed25519 public key.
    Matches ShaderCacheHelper.swift: SHA256("dm.encfs.v1:" || packSecret || rawPub)."""
    assert len(pack_secret) == 32 and len(pub_raw) == 32
    return hashlib.sha256(PACK_KEY_DOMAIN + pack_secret + pub_raw).digest()


def load_or_create_pack_key(pub_raw: bytes, pack_path: Path, force_new: bool = False):
    assert len(pub_raw) == 32
    if not force_new and pack_path.is_file():
        try:
            saved = json.loads(pack_path.read_text(encoding="utf-8"))
            p1 = bytes.fromhex(saved["p1"])
            p2 = bytes.fromhex(saved["p2"])
            if len(p1) == 32 and len(p2) == 32:
                secret = bytes(a ^ b for a, b in zip(p1, p2))
                if any(secret):
                    eff = derive_effective_pack_key(secret, pub_raw)
                    return p1, p2, eff
        except Exception:
            pass

    secret = secrets.token_bytes(32)
    while not any(secret):
        secret = secrets.token_bytes(32)
    p2 = secrets.token_bytes(32)
    p1 = bytes(s ^ m for s, m in zip(secret, p2))
    eff = derive_effective_pack_key(secret, pub_raw)
    pack_path.write_text(
        json.dumps(
            {
                "p1": p1.hex(),
                "p2": p2.hex(),
                "effective_pack_key": eff.hex(),
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
    try:
        os.chmod(pack_path, 0o600)
    except OSError:
        pass
    print(f"[已生成] 加密资源包密钥已保存至: {pack_path}（请妥善备份，切勿上传公开仓库）\n")
    return p1, p2, eff


def fmt_swift_bytes(name: str, data: bytes) -> str:
    items = ", ".join(f"0x{b:02X}" for b in data)
    return f"private static let {name}: [UInt8] = [{items}]"


def print_key_snippet(k1: bytes, k2: bytes, p1: bytes | None = None, p2: bytes | None = None, eff: bytes | None = None):
    print("=" * 72)
    print("1) Swift 端内嵌 XOR 混淆公钥（粘贴到 ShaderCacheHelper.swift）:")
    print("-" * 72)
    print(fmt_swift_bytes("k1", k1))
    print(fmt_swift_bytes("k2", k2))
    if p1 is not None and p2 is not None:
        print(fmt_swift_bytes("p1", p1))
        print(fmt_swift_bytes("p2", p2))
    print("-" * 72)
    print("2) GitHub Actions 云端构建参数 / Secrets（不含私钥）:")
    print(f"   SHADER_K1 = {k1.hex()}")
    print(f"   SHADER_K2 = {k2.hex()}")
    if p1 is not None and p2 is not None:
        print(f"   PACK_K1   = {p1.hex()}")
        print(f"   PACK_K2   = {p2.hex()}")
    if eff is not None:
        print("-" * 72)
        print("3) Windows 加密资源包密钥（传给 6_encrypt_resource_pack.ps1 / 4_split_for_shell.ps1）:")
        print(f"   BOTW_PACK_KEY = {eff.hex()}")
        print("   ⚠️ 该密钥与当前 Ed25519 公钥强绑定：篡改 IPA 公钥会导致所有加密资源包无法解密！")
    print("=" * 72)


def sign_device_code(priv: ed25519.Ed25519PrivateKey, raw_code: str) -> tuple[str, str]:
    norm = normalize_device_code(raw_code)
    if not norm:
        raise ValueError("机器码不能为空")
    sig = priv.sign(norm.encode("utf-8"))
    # 自检
    priv.public_key().verify(sig, norm.encode("utf-8"))
    return norm, base64.b64encode(sig).decode("ascii")


def verify_device_code(pub: ed25519.Ed25519PublicKey, raw_code: str, token_b64: str) -> bool:
    norm = normalize_device_code(raw_code)
    try:
        sig = base64.b64decode(token_b64.strip(), validate=True)
        if len(sig) != 64:
            return False
        pub.verify(sig, norm.encode("utf-8"))
        return True
    except Exception:
        return False


def main():
    ap = argparse.ArgumentParser(description="BotW iOS 离线 Ed25519 一机一码算号器 + DMENCFS1 资源包密钥生成")
    ap.add_argument("--key", type=Path, default=KEY_FILE, help="私钥路径 (默认: ./private_key.pem)")
    ap.add_argument("--mask", type=Path, default=MASK_FILE, help="掩码缓存路径 (默认: ./public_mask.json)")
    ap.add_argument("--pack-key-file", type=Path, default=PACK_KEY_FILE, help="资源包密钥文件路径 (默认: ./pack_key.json)")
    ap.add_argument("--show-swift", action="store_true", help="打印 Swift k1/k2/p1/p2 数组和十六进制参数")
    ap.add_argument("--pack-key", action="store_true", help="查看或生成 DMENCFS1 资源包密钥 (PACK_K1/PACK_K2/BOTW_PACK_KEY)")
    ap.add_argument("--new-mask", action="store_true", help="重新随机生成公钥 XOR 掩码 (k1, k2)（不影响已签发授权码）")
    ap.add_argument("--new-pack-key", action="store_true", help="重新随机生成资源包密钥（旧加密资源包将失效）")
    ap.add_argument("--code", type=str, help="直接为指定机器码签发授权码")
    ap.add_argument("--verify", nargs=2, metavar=("DEVICE_CODE", "TOKEN_B64"), help="本地验签测试")
    args = ap.parse_args()

    priv = load_or_create_private_key(args.key)
    pub = priv.public_key()
    pub_raw = pub.public_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PublicFormat.Raw,
    )
    k1, k2 = load_or_create_xor_pair(pub_raw, args.mask, force_new=args.new_mask)
    p1, p2, eff = load_or_create_pack_key(pub_raw, args.pack_key_file, force_new=args.new_pack_key)

    if args.verify:
        ok = verify_device_code(pub, args.verify[0], args.verify[1])
        print("验签结果:", "PASS ✅" if ok else "FAIL ❌")
        sys.exit(0 if ok else 1)

    if args.show_swift or args.new_mask or args.pack_key or args.new_pack_key:
        print_key_snippet(k1, k2, p1, p2, eff)
        if not args.code:
            return

    if args.code:
        norm, token = sign_device_code(priv, args.code)
        print(f"机器码 : {norm}")
        print(f"授权码 : {token}")
        return

    print_key_snippet(k1, k2, p1, p2, eff)
    print("\n进入交互算号模式（输入买家的机器码回车即可出码，输入 q 退出）：")
    while True:
        try:
            raw = input("\n请输入机器码 > ").strip()
        except (EOFError, KeyboardInterrupt):
            print("\n已退出。")
            break
        if not raw or raw.lower() in ("q", "quit", "exit"):
            print("已退出。")
            break
        norm, token = sign_device_code(priv, raw)
        print(f"规范化机器码 : {norm}")
        print(f"离线授权码   : {token}")


if __name__ == "__main__":
    main()
