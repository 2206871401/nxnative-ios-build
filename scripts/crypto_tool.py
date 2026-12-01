#!/usr/bin/env python3
"""Streaming AES-256-CBC + PBKDF2-HMAC-SHA256 + Encrypt-then-MAC (HMAC-SHA256) tool.

Format (NXENC001):
  [0..8)     magic = b"NXENC001"
  [8..24)    salt  (16 bytes)
  [24..40)   iv    (16 bytes)
  [40..N-32) AES-256-CBC PKCS7-padded ciphertext
  [N-32..N)  HMAC-SHA256(mac_key, bytes[0..N-32])

Key derivation:
  dk = PBKDF2-HMAC-SHA256(password.strip().encode('utf-8'), salt, iterations=100000, dklen=64)
  aes_key = dk[0:32], mac_key = dk[32:64]
"""
import hashlib
import hmac
import os
import secrets
import subprocess
import sys

MAGIC = b"NXENC001"
ITERATIONS = 100_000
CHUNK = 4 * 1024 * 1024


def derive_keys(password: str, salt: bytes):
    pw = password.strip().encode("utf-8")
    if not pw:
        sys.exit("[ERROR] Empty encryption key (BOTW_AES_KEY)")
    dk = hashlib.pbkdf2_hmac("sha256", pw, salt, ITERATIONS, dklen=64)
    return dk[:32], dk[32:]


def encrypt_file(in_path: str, out_path: str, password: str):
    salt = secrets.token_bytes(16)
    iv = secrets.token_bytes(16)
    aes_key, mac_key = derive_keys(password, salt)

    tmp_ct = str(out_path) + ".ct.tmp"
    try:
        subprocess.run(
            [
                "openssl", "enc", "-e", "-aes-256-cbc",
                "-K", aes_key.hex(),
                "-iv", iv.hex(),
                "-in", in_path,
                "-out", tmp_ct,
            ],
            check=True,
        )
        mac = hmac.new(mac_key, digestmod=hashlib.sha256)
        header = MAGIC + salt + iv
        mac.update(header)
        with open(out_path, "wb") as fout:
            fout.write(header)
            with open(tmp_ct, "rb") as fct:
                while True:
                    buf = fct.read(CHUNK)
                    if not buf:
                        break
                    mac.update(buf)
                    fout.write(buf)
            fout.write(mac.digest())
    finally:
        if os.path.exists(tmp_ct):
            os.remove(tmp_ct)


def decrypt_file(in_path: str, out_path: str, password: str):
    size = os.path.getsize(in_path)
    if size < 8 + 16 + 16 + 16 + 32:
        sys.exit(f"[ERROR] Encrypted file {in_path} is too small ({size} bytes)")

    with open(in_path, "rb") as fin:
        header = fin.read(40)
        if header[:8] != MAGIC:
            sys.exit(f"[ERROR] {in_path} does not have NXENC001 header (got {header[:8]!r})")
        salt = header[8:24]
        iv = header[24:40]
        aes_key, mac_key = derive_keys(password, salt)

        mac = hmac.new(mac_key, digestmod=hashlib.sha256)
        mac.update(header)
        ct_len = size - 40 - 32
        rem = ct_len
        while rem > 0:
            buf = fin.read(min(CHUNK, rem))
            if not buf:
                sys.exit("[ERROR] Unexpected EOF while verifying HMAC")
            mac.update(buf)
            rem -= len(buf)
        expected_tag = fin.read(32)

    if not hmac.compare_digest(mac.digest(), expected_tag):
        sys.exit("[ERROR] HMAC-SHA256 verification failed! Check that Secret BOTW_AES_KEY matches botw_aes_key.txt and upload is complete.")

    tmp_ct = str(out_path) + ".ct.tmp"
    try:
        with open(in_path, "rb") as fin, open(tmp_ct, "wb") as fct:
            fin.seek(40)
            rem = ct_len
            while rem > 0:
                buf = fin.read(min(CHUNK, rem))
                fct.write(buf)
                rem -= len(buf)

        subprocess.run(
            [
                "openssl", "enc", "-d", "-aes-256-cbc",
                "-K", aes_key.hex(),
                "-iv", iv.hex(),
                "-in", tmp_ct,
                "-out", out_path,
            ],
            check=True,
        )
    finally:
        if os.path.exists(tmp_ct):
            os.remove(tmp_ct)


def main():
    if len(sys.argv) != 4 or sys.argv[1] not in ("encrypt", "decrypt"):
        sys.exit("Usage: crypto_tool.py <encrypt|decrypt> <in_file> <out_file>  (reads BOTW_AES_KEY from env)")
    key = os.environ.get("BOTW_AES_KEY", "")
    if sys.argv[1] == "encrypt":
        encrypt_file(sys.argv[2], sys.argv[3], key)
    else:
        decrypt_file(sys.argv[2], sys.argv[3], key)


if __name__ == "__main__":
    main()
