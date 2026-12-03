#!/usr/bin/env python3
"""End-to-end cross-language unit test for DMENCFS1 ChaCha20 encryption and
Ed25519-bound key derivation against a patched upstream nxnative tree."""

import hashlib
import os
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))

import keygen  # noqa: E402

ENT = struct.Struct("<QQIHBB")
PLAIN_HEAD = struct.Struct("<8sQQQ")


def _rotl32(v: int, n: int) -> int:
    return ((v << n) | (v >> (32 - n))) & 0xFFFFFFFF


def _qr(x, a, b, c, d):
    x[a] = (x[a] + x[b]) & 0xFFFFFFFF; x[d] = _rotl32(x[d] ^ x[a], 16)
    x[c] = (x[c] + x[d]) & 0xFFFFFFFF; x[b] = _rotl32(x[b] ^ x[c], 12)
    x[a] = (x[a] + x[b]) & 0xFFFFFFFF; x[d] = _rotl32(x[d] ^ x[a], 8)
    x[c] = (x[c] + x[d]) & 0xFFFFFFFF; x[b] = _rotl32(x[b] ^ x[c], 7)


def chacha20_block(key: bytes, nonce: bytes, counter: int) -> bytes:
    st = [
        0x61707865, 0x3320646E, 0x79622D32, 0x6B206574,
        *struct.unpack("<8I", key),
        counter & 0xFFFFFFFF,
        *struct.unpack("<3I", nonce),
    ]
    x = list(st)
    for _ in range(10):
        _qr(x, 0, 4, 8, 12); _qr(x, 1, 5, 9, 13); _qr(x, 2, 6, 10, 14); _qr(x, 3, 7, 11, 15)
        _qr(x, 0, 5, 10, 15); _qr(x, 1, 6, 11, 12); _qr(x, 2, 7, 8, 13); _qr(x, 3, 4, 9, 14)
    return struct.pack("<16I", *(((x[i] + st[i]) & 0xFFFFFFFF) for i in range(16)))


def chacha20_xor_at(key: bytes, nonce: bytes, byte_off: int, data: bytes) -> bytes:
    out = bytearray(data)
    pos = byte_off
    idx = 0
    rem = len(out)
    while rem > 0:
        ctr = pos >> 6
        skip = pos & 63
        take = min(64 - skip, rem)
        ks = chacha20_block(key, nonce, ctr)
        for i in range(take):
            out[idx + i] ^= ks[skip + i]
        idx += take
        pos += take
        rem -= take
    return bytes(out)


def build_tree_images(files: dict[str, bytes], key: bytes, nonce: bytes) -> tuple[bytes, bytes]:
    """Return (plain_dmromfs1_bytes, enc_dmencfs1_bytes) for the given {rel_path: payload}."""
    tree: dict = {}
    for rel, payload in files.items():
        parts = rel.split("/")
        cur = tree
        for p in parts[:-1]:
            cur = cur.setdefault(p, {})
        cur[parts[-1]] = payload

    # Breadth-first flatten with unsigned UTF-8 byte order sorting
    flat = [[b"", True, tree, 0, 0]]
    i = 0
    while i < len(flat):
        _, isdir, node, _, _ = flat[i]
        if isdir:
            kids = sorted(((k.encode("utf-8"), isinstance(v, dict), v) for k, v in node.items()), key=lambda t: t[0])
            flat[i][3] = len(flat)
            flat[i][4] = len(kids)
            for nb, kd, kv in kids:
                flat.append([nb, kd, kv, 0, 0])
        i += 1

    # Build plaintext DMROMFS1
    plain_off = 32
    plain_data = bytearray()
    plain_idx = bytearray()
    pool = bytearray()
    for ent in flat:
        if not ent[1]:
            ent[3] = plain_off
            ent[4] = len(ent[2])
            plain_data += ent[2]
            plain_off += ent[4]
    for nb, isdir, _, a, b in flat:
        plain_idx += ENT.pack(a, b, len(pool), len(nb), 0 if isdir else 1, 0)
        pool += nb
    plain_idx += pool
    plain_img = PLAIN_HEAD.pack(b"DMROMFS1", plain_off, len(plain_idx), len(flat)) + bytes(plain_data) + bytes(plain_idx)

    # Build encrypted DMENCFS1 (48-byte header -> file offsets shift by +16)
    enc_ioff = 48 + len(plain_data)
    enc_idx_plain = bytearray()
    pool2 = bytearray()
    for nb, isdir, _, a, b in flat:
        ea = a if isdir else (a + 16)
        enc_idx_plain += ENT.pack(ea, b, len(pool2), len(nb), 0 if isdir else 1, 0)
        pool2 += nb
    enc_idx_plain += pool2

    meta = struct.pack("<QQQ", enc_ioff, len(enc_idx_plain), len(flat))
    enc_meta = chacha20_xor_at(key, nonce, 24, meta)
    enc_hdr = b"DMENCFS1" + nonce + struct.pack("<I", 0) + enc_meta
    enc_data = chacha20_xor_at(key, nonce, 48, bytes(plain_data))
    enc_idx = chacha20_xor_at(key, nonce, enc_ioff, bytes(enc_idx_plain))
    enc_img = enc_hdr + enc_data + enc_idx
    return plain_img, enc_img


def main():
    if len(sys.argv) < 2:
        sys.exit("Usage: test_pack_crypto.py <patched_nxnative_dir>")
    nx_dir = Path(sys.argv[1]).resolve()

    # 1. Verify Python ChaCha20 RFC 8439 Section 2.3.2 block 1 vector
    tkey = bytes(range(32))
    tnonce = bytes.fromhex("000000090000004a00000000")
    expect_blk1 = bytes.fromhex(
        "10f1e7e4d13b5915500fdd1fa32071c4"
        "c7d1f4c733c068030422aa9ac3d46c4e"
        "d2826446079faa0914c2d705d98b02a2"
        "b5129cd1de164eb9cbd083e8a2503c4e"
    )
    assert chacha20_block(tkey, tnonce, 1) == expect_blk1, "Python ChaCha20 RFC 8439 vector mismatch"
    print("[PASS] Python ChaCha20 RFC 8439 Section 2.3.2 vector verified")

    # 2. Verify keygen.py Ed25519-bound effective key derivation
    pack_secret = bytes.fromhex("33" * 32)
    pub_raw = bytes.fromhex("ff" * 32)
    good_key = keygen.derive_effective_pack_key(pack_secret, pub_raw)
    assert good_key == hashlib.sha256(b"dm.encfs.v1:" + pack_secret + pub_raw).digest()
    swapped_pub = bytes([pub_raw[0] ^ 1]) + pub_raw[1:]
    wrong_key = keygen.derive_effective_pack_key(pack_secret, swapped_pub)
    assert good_key != wrong_key
    print("[PASS] Ed25519-bound pack key derivation verified (swapping 1 bit of pubkey changes key)")

    # 3. Build test images and run compiled C test against patched romfs_image.h & msl_image.h
    files = {
        "Pack/Bootup_Graphics.pack": b"BOTW_BOOTUP_GRAPHICS_PACK!",
        "Actor/empty.bin": b"",
        "Actor/one.bin": b"\x42",
        "Actor/large_stream.bin": bytes(((i * 73 + 19) & 0xFF) for i in range(131072)),
        "01234567.metallib": b"MTLB" + bytes(((i * 29 + 7) & 0xFF) for i in range(4, 4111)),
    }
    nonce = bytes.fromhex("0123456789abcdef11223344")
    plain_img, enc_img = build_tree_images(files, good_key, nonce)

    bad_hdr = bytearray(enc_img)
    bad_hdr[28] ^= 0x80
    bad_idx = bytearray(enc_img)
    # Corrupt root img_ent type/flags inside the encrypted index table
    enc_ioff = 48 + sum(len(v) for v in files.values())
    bad_idx[enc_ioff + 22] ^= 0x01

    with tempfile.TemporaryDirectory(prefix="dmencfs_test_") as td:
        tdp = Path(td)
        enc_path = tdp / "enc.img"
        plain_path = tdp / "plain.img"
        bad_hdr_path = tdp / "bad_hdr.img"
        bad_idx_path = tdp / "bad_idx.img"
        bin_path = tdp / "test_pack_crypto"

        enc_path.write_bytes(enc_img)
        plain_path.write_bytes(plain_img)
        bad_hdr_path.write_bytes(bytes(bad_hdr))
        bad_idx_path.write_bytes(bytes(bad_idx))

        cc = os.environ.get("CC", "cc")
        cmd = [
            cc, "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
            "-I", str(nx_dir / "dm" / "host"),
            "-I", str(nx_dir / "dm" / "gfx" / "nvn"),
            str(ROOT / "ios_overlay" / "pack_crypto" / "test_pack_crypto.c"),
            str(nx_dir / "dm" / "ios" / "Sources" / "dm_pack_crypto.c"),
            "-o", str(bin_path),
            "-lpthread",
        ]
        subprocess.run(cmd, check=True)
        subprocess.run(
            [
                str(bin_path),
                str(enc_path),
                str(plain_path),
                str(bad_hdr_path),
                str(bad_idx_path),
                good_key.hex(),
                wrong_key.hex(),
            ],
            check=True,
        )

    print("[PASS] All cross-language DMENCFS1 Python <-> C tests passed!")


if __name__ == "__main__":
    main()
