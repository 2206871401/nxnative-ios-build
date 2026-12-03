#!/usr/bin/env python3
"""Build BotWCombatRush, BotWForwardSlide, and BotWFlyingRaijin dylibs
for the latest upstream seedds/nxnative DmIOS host ABI on macOS/Xcode."""

import os
import re
import shutil
import struct
import subprocess
import sys
import hashlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MODS_DIR = ROOT / "mods"
NXNATIVE_DIR = Path(os.environ.get("NXNATIVE_DIR", "/tmp/nxnative"))
OUT_DIR = Path(os.environ.get("OUT_DIR", str(ROOT / "out_mods")))


def run(cmd, cwd=None, capture=False):
    print("+", " ".join(str(c) for c in cmd), flush=True)
    if capture:
        res = subprocess.run(cmd, cwd=cwd, check=True, text=True, capture_output=True)
        return res.stdout
    subprocess.run(cmd, cwd=cwd, check=True)
    return ""


def probe_upstream_abi():
    """Compile a tiny C file against upstream dm/host/dm.h and hle.h using
    arm64 iphoneos clang -S and extract exact struct sizes/offsets."""
    probe_c = OUT_DIR / "_abi_probe.c"
    probe_s = OUT_DIR / "_abi_probe.s"
    probe_c.write_text(
        '#include <stddef.h>\n'
        '#include <stdint.h>\n'
        '#include "dm.h"\n'
        '#include "hle.h"\n'
        'const uint64_t abi_module_stride = sizeof(module_t);\n'
        'const uint64_t abi_module_base_off = offsetof(module_t, base);\n'
        'const uint64_t abi_module_size_off = offsetof(module_t, size);\n'
        'const uint64_t abi_hle_force_size = sizeof(hle_force_ent);\n'
        'const uint64_t abi_hle_force_fn_off = offsetof(hle_force_ent, fn);\n'
    )
    stub_gp = OUT_DIR / "game_profile.h"
    stub_gp.write_text("#pragma once\n#define DM_GAME_MEM_ALIAS 0\n")
    run([
        "xcrun", "-sdk", "iphoneos", "clang", "-arch", "arm64",
        "-miphoneos-version-min=16.0", "-std=gnu11", "-O2", "-S",
        f"-I{OUT_DIR}",
        f"-I{NXNATIVE_DIR / 'dm' / 'host'}",
        str(probe_c), "-o", str(probe_s),
    ])
    stub_gp.unlink(missing_ok=True)
    asm = probe_s.read_text()
    vals = {}
    for sym in [
        "abi_module_stride",
        "abi_module_base_off",
        "abi_module_size_off",
        "abi_hle_force_size",
        "abi_hle_force_fn_off",
    ]:
        m = re.search(rf"_{sym}:\s*\n\s*\.xword\s+(\d+)|_{sym}:\s*\n\s*\.quad\s+(\d+)", asm)
        if not m:
            raise RuntimeError(f"Could not extract {sym} from assembly:\n{asm}")
        vals[sym] = int(m.group(1) or m.group(2))

    print("Probed upstream arm64 DmIOS ABI:", vals, flush=True)
    assert vals["abi_module_base_off"] == 24, f"Unexpected base off: {vals}"
    assert vals["abi_module_size_off"] == 32, f"Unexpected size off: {vals}"
    assert vals["abi_hle_force_size"] == 32, f"Unexpected hle_force_ent size: {vals}"
    assert vals["abi_hle_force_fn_off"] == 8, f"Unexpected hle_force_ent fn off: {vals}"

    header = MODS_DIR / "UpstreamHostABI.h"
    header.write_text(
        "#ifndef UPSTREAM_HOST_ABI_H\n"
        "#define UPSTREAM_HOST_ABI_H\n"
        f"#define UPSTREAM_MODULE_STRIDE {vals['abi_module_stride']}u\n"
        f"#define UPSTREAM_MODULE_BASE_OFF {vals['abi_module_base_off']}u\n"
        f"#define UPSTREAM_MODULE_SIZE_OFF {vals['abi_module_size_off']}u\n"
        "#define UPSTREAM_MODULE_CAPACITY 32u\n"
        f"#define UPSTREAM_HLE_FORCE_SIZE {vals['abi_hle_force_size']}u\n"
        "#endif\n"
    )
    probe_c.unlink(missing_ok=True)
    probe_s.unlink(missing_ok=True)


def parse_macho_companion(dylib_path: Path, callback_sym: str, orig_cell_sym: str):
    """Parse 64-bit Mach-O dylib to extract LC_UUID, callback RVA + 64-byte code sig,
    and original cell RVA."""
    data = dylib_path.read_bytes()
    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, _ = struct.unpack_from("<IIIIIIII", data, 0)
    if magic != 0xFEEDFACF:
        raise RuntimeError(f"{dylib_path}: not 64-bit Mach-O")

    uuid_bytes = None
    symtab = None
    segments = []
    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x1B:  # LC_UUID
            uuid_bytes = data[off + 8 : off + 24]
        elif cmd == 0x2:  # LC_SYMTAB
            symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", data, off + 8)
            symtab = (symoff, nsyms, stroff, strsize)
        elif cmd == 0x19:  # LC_SEGMENT_64
            segname = data[off + 8 : off + 24].split(b"\x00", 1)[0].decode("ascii", "replace")
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", data, off + 24)
            segments.append((segname, vmaddr, vmsize, fileoff, filesize))
        off += cmdsize

    if not uuid_bytes or not symtab:
        raise RuntimeError(f"{dylib_path}: missing LC_UUID or LC_SYMTAB")

    symoff, nsyms, stroff, strsize = symtab
    strtab = data[stroff : stroff + strsize]
    syms = {}
    for i in range(nsyms):
        n_strx, n_type, n_sect, n_desc, n_value = struct.unpack_from("<IBBHQ", data, symoff + i * 16)
        if n_type & 0xE0:  # N_STAB
            continue
        if (n_type & 0x0E) != 0x0E:  # N_SECT
            continue
        end = strtab.find(b"\x00", n_strx)
        name = strtab[n_strx:end].decode("ascii", "replace")
        if name in (callback_sym, orig_cell_sym):
            syms[name] = n_value

    if callback_sym not in syms or orig_cell_sym not in syms:
        raise RuntimeError(f"{dylib_path}: missing {callback_sym} or {orig_cell_sym}; found {syms}")

    cb_rva = syms[callback_sym]
    cell_rva = syms[orig_cell_sym]

    # Map cb_rva to file offset
    cb_file_off = None
    for segname, vmaddr, vmsize, fileoff, filesize in segments:
        if vmaddr <= cb_rva < vmaddr + filesize:
            cb_file_off = fileoff + (cb_rva - vmaddr)
            break
    if cb_file_off is None:
        raise RuntimeError(f"{dylib_path}: could not map callback RVA {cb_rva:#x} to file")

    sig64 = data[cb_file_off : cb_file_off + 64]
    assert len(sig64) == 64
    return uuid_bytes, sig64, cb_rva, cell_rva


def fmt_c_bytes(b: bytes) -> str:
    return "{" + ",".join(f"0x{x:02x}" for x in b) + "}"


def compile_dylib(src: Path, out: Path, install_name: str, cur_ver: str = "1.1.0"):
    run([
        "xcrun", "-sdk", "iphoneos", "clang",
        "-arch", "arm64", "-miphoneos-version-min=16.0",
        "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror",
        "-dynamiclib",
        "-install_name", install_name,
        "-current_version", cur_ver, "-compatibility_version", "1.0.0",
        "-framework", "Foundation", "-framework", "UIKit",
        "-o", str(out), str(src),
    ], cwd=src.parent)


def run_unit_tests():
    tests = [
        (MODS_DIR / "CombatRush", ["test_core.c", "test_blink_plan.c", "test_early_exit.c"]),
        (MODS_DIR / "ForwardSlide", ["test_core.c"]),
        (MODS_DIR / "FlyingRaijin", ["test_flying_core.c", "test_hook_chain.c", "test_selection_memory.c", "test_sword_beam.c"]),
    ]
    for d, files in tests:
        for f in files:
            exe = OUT_DIR / f"_test_{d.name}_{Path(f).stem}"
            run(["clang", "-O2", "-Wall", "-Wextra", "-Werror", str(d / f), "-lm", "-o", str(exe)], cwd=d)
            run([str(exe)])
            exe.unlink(missing_ok=True)


def main():
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    probe_upstream_abi()

    # 1. Build BotWCombatRush.dylib
    cr_out = OUT_DIR / "BotWCombatRush.dylib"
    compile_dylib(
        MODS_DIR / "CombatRush" / "BotWCombatRush.m",
        cr_out,
        "@executable_path/Frameworks/BotWCombatRush.dylib",
        cur_ver="1.1.0",
    )
    cr_uuid, cr_sig, cr_post, cr_cell = parse_macho_companion(cr_out, "_brPlayerPost", "_brOriginalPlayerPost")
    print(f"BotWCombatRush: uuid={cr_uuid.hex()} post={cr_post:#x} cell={cr_cell:#x}", flush=True)

    # 2. Inject new CombatRush companion profile into ForwardSlide/BuildProfile.h and build BotWForwardSlide.dylib
    fs_bp = MODS_DIR / "ForwardSlide" / "BuildProfile.h"
    fs_text = fs_bp.read_text()
    new_fs_entry = f"{{{fmt_c_bytes(cr_uuid)},{fmt_c_bytes(cr_sig)},{cr_post:#x}u,{cr_cell:#x}u}}"
    idx = fs_text.rfind("};")
    assert idx != -1, "Could not find end of FS_COMPANIONS in ForwardSlide/BuildProfile.h"
    fs_bp.write_text(fs_text[:idx].rstrip() + ",\n" + new_fs_entry + "\n};\n")

    fs_out = OUT_DIR / "BotWForwardSlide.dylib"
    compile_dylib(
        MODS_DIR / "ForwardSlide" / "BotWForwardSlide.m",
        fs_out,
        "@executable_path/Frameworks/BotWForwardSlide.dylib",
        cur_ver="1.0.0",
    )
    fs_uuid, fs_sig, fs_post, fs_cell = parse_macho_companion(fs_out, "_fsTick", "_fsOriginalTick")
    print(f"BotWForwardSlide: uuid={fs_uuid.hex()} post={fs_post:#x} cell={fs_cell:#x}", flush=True)

    # 3. Inject new CombatRush + ForwardSlide companion profiles into FlyingRaijin/BuildProfile.h and build BotWFlyingRaijin.dylib
    fr_bp = MODS_DIR / "FlyingRaijin" / "BuildProfile.h"
    fr_text = fr_bp.read_text()
    new_fr_entries = (
        f"{{{fmt_c_bytes(cr_uuid)},{fmt_c_bytes(cr_sig)},1,{cr_post:#x}u,{cr_cell:#x}u}},\n"
        f"{{{fmt_c_bytes(fs_uuid)},{fmt_c_bytes(fs_sig)},2,{fs_post:#x}u,{fs_cell:#x}u}},\n"
    )
    idx = fr_text.rfind("};")
    assert idx != -1, "Could not find end of FR_COMPANIONS in FlyingRaijin/BuildProfile.h"
    fr_bp.write_text(fr_text[:idx] + new_fr_entries + fr_text[idx:])

    fr_out = OUT_DIR / "BotWFlyingRaijin.dylib"
    compile_dylib(
        MODS_DIR / "FlyingRaijin" / "BotWFlyingRaijin.m",
        fr_out,
        "@executable_path/Frameworks/BotWFlyingRaijin.dylib",
        cur_ver="0.7.3",
    )

    # 4. Run C unit tests
    run_unit_tests()

    # 5. Inspect outputs & write SHA256SUMS.txt
    sums = []
    for p in [cr_out, fs_out, fr_out]:
        run(["file", str(p)])
        out = run(["otool", "-l", str(p)], capture=True)
        for line in out.splitlines():
            if any(k in line for k in ("LC_ID_DYLIB", "name @executable_path", "uuid ")):
                print(" ", line.strip())
        h = hashlib.sha256(p.read_bytes()).hexdigest()
        sums.append(f"{h}  {p.name}")
    (OUT_DIR / "SHA256SUMS.txt").write_text("\n".join(sums) + "\n")
    print("\nAll 3 dylibs built and verified successfully!", flush=True)


if __name__ == "__main__":
    main()
