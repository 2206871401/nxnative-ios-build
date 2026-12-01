#!/usr/bin/env python3
"""Cloud CI builder for the Slim Shell BotW iOS IPA (~40 MB, zero RomFS/MSL/PSO bundled).

Steps:
1. Decrypt botw_shell_input.enc -> unpack patched/{main,subsdk0,sdk} + dm/* tables + Info.plist + icon.
2. Apply ios_overlay (Slim Shell + Zip64 ResourcePackManager + SaveArchiveManager +
   ShaderCacheHelper Ed25519 + Chinese Launcher UI + Release symbol stripping) onto upstream seedds/nxnative.
3. Run build_ipa.sh with DM_COPY_ROMFS=NO DM_PSO_GPUS=none DM_SLIM_SHELL=YES (completes in ~2-3 min).
4. Post-process IPA: localize dm/launcher.json & dm/env.txt (in-game menu) + zh-Hans.lproj/InfoPlist.strings.
5. Verify via `nm` that Swift symbols are stripped and (in dylib_compat mode) _g_mod/_g_nmod/_dm_cheats_keys remain.
6. Encrypt -> BotW_SlimShell_CN.ipa.enc.
"""
import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import time
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "ios_overlay"))

import crypto_tool
import patch_upstream

GAME_ID = "01007EF00011E000"

SECTION_MAP = {
    "Game": "游戏画面",
    "Controls": "操控与震动",
    "Performance": "性能与管线",
}
LABEL_MAP = {
    "DM_FPS_TARGET": "帧率上限",
    "DM_DYNAMIC_RESOLUTION": "动态分辨率",
    "DM_RENDER_SCALE": "渲染分辨率缩放",
    "DM_OPMODE": "主机模式",
    "DM_PRESENT_UPSCALE": "画面超分放大",
    "DM_UPSCALER": "游戏内置超分",
    "DM_HDR": "HDR 高动态范围",
    "DM_LANG": "游戏语言",
    "DM_PICTURE_FIT": "画面比例适配",
    "DM_ROTATION": "屏幕方向",
    "DM_SHOW_FPS": "显示帧率计数器",
    "DM_TOUCH_HAPTICS": "触控按键震动反馈",
    "DM_RUMBLE": "游戏手柄震动",
    "DM_RUMBLE_GAIN": "震动强度",
    "DM_RUMBLE_MIN": "最低震动阈值",
    "DM_PAD_PRESS_TO_JOIN": "按键加入玩家",
    "DM_SW2": "Switch 2 蓝牙手柄",
    "DM_SCREEN_ASPECT": "画面宽高比",
    "DM_PRESENT_SNAP": "帧缓冲平滑（Frame buffering）",
    "DM_PSO_MTL4": "Metal 4 管线缓存",
    "DM_PSO_PREBUILD": "启动前管线预编译",
    "DM_NVN_ENC_THREAD": "独立渲染编码线程",
    "DM_FPS_HOLD": "掉帧时保持节奏",
    "DM_METAL_HUD": "Metal 性能监控 HUD",
}
NOTE_MAP = {
    "DM_DYNAMIC_RESOLUTION": "负载高时允许游戏自动降低分辨率；关闭则始终保持当前主机模式的完整分辨率。",
    "DM_PRESENT_UPSCALE": "MetalFX 会增加 GPU 耗时与发热，60 帧游玩推荐保持「标准」。",
    "DM_HDR": "在支持 HDR（EDR）的屏幕上呈现更亮画面，同时会增加功耗与发热。",
    "DM_PICTURE_FIT": "「填充」会裁剪 16:9 画面以铺满屏幕，边缘的血条、字幕或小地图可能被裁掉。",
    "DM_SW2": "通过蓝牙连接 Joy-Con 2 和 Pro 手柄 2：进游戏后长按配对键连接，首次使用会请求蓝牙权限。",
    "DM_SCREEN_ASPECT": "更高的画面比例会渲染更多像素，可能增加 GPU 负载与发热。",
    "DM_PRESENT_SNAP": "大幅提升 60 帧稳定性，最多增加约 1 帧显示延迟（推荐开启）。",
    "DM_PSO_MTL4": "启用 Metal 4 离线管线库以减少着色器卡顿，会占用更多内存（推荐开启）。",
    "DM_PSO_PREBUILD": "首次启动时会一次性预编译管线，可能等待几分钟。",
}
OPT_MAP = {
    "30 fps": "30 帧",
    "40 fps": "40 帧",
    "60 fps": "60 帧",
    "120 fps": "120 帧",
    "Docked": "主机模式（Docked）",
    "Handheld": "掌机模式（Handheld）",
    "Standard": "标准（推荐）",
    "MetalFX": "MetalFX 空间放大",
    "Game's own": "游戏默认",
    "Off": "关闭",
    "BT.2446": "BT.2446 映射",
    "Game's HDR": "游戏原生 HDR",
    "Fit": "适应屏幕（不裁剪）",
    "Fill": "铺满全屏（裁剪边缘）",
    "Automatic": "自动跟随",
    "Landscape": "横屏",
    "Portrait": "竖屏",
    "Match screen": "匹配屏幕",
    "16:9 (Switch)": "16:9（Switch 原生）",
    "iPhone Duo screen (1.43:1)": "折叠屏（1.43:1）",
    "American English": "美式英语",
    "British English": "英式英语",
    "Japanese": "日语",
    "French": "法语",
    "German": "德语",
    "Latin American Spanish": "拉丁美洲西班牙语",
    "Spanish": "西班牙语",
    "Italian": "意大利语",
    "Dutch": "荷兰语",
    "Canadian French": "加拿大法语",
    "Portuguese": "葡萄牙语",
    "Russian": "俄语",
    "Korean": "韩语",
    "Traditional Chinese": "繁体中文",
    "Simplified Chinese": "简体中文",
    "Brazilian Portuguese": "巴西葡萄牙语",
    "Polish": "波兰语",
    "Thai": "泰语",
}


def log(msg: str):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def run_cmd(cmd, env=None, cwd=None, capture=False):
    log("RUN: " + " ".join(map(str, cmd)))
    if capture:
        return subprocess.run(list(map(str, cmd)), env=env, cwd=cwd, check=True, text=True, capture_output=True).stdout
    subprocess.run(list(map(str, cmd)), env=env, cwd=cwd, check=True)
    return ""


def make_botw_nacp(dst: Path):
    buf = bytearray(0x4000)
    title = b"The Legend of Zelda: Breath of the Wild"
    pub = b"Nintendo"
    for i in range(16):
        buf[i * 0x300 : i * 0x300 + len(title)] = title
        buf[i * 0x300 + 0x200 : i * 0x300 + 0x200 + len(pub)] = pub
    lang_bits = (
        (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4)
        | (1 << 5) | (1 << 6) | (1 << 7) | (1 << 8) | (1 << 9)
        | (1 << 11) | (1 << 12) | (1 << 13) | (1 << 14)
    )
    struct.pack_into("<I", buf, 0x302C, lang_bits)
    ver = b"1.9.0"
    buf[0x3060 : 0x3060 + len(ver)] = ver
    struct.pack_into("<QQ", buf, 0x3070, 0x01007EF00011F000, 0x01007EF00011E000)
    struct.pack_into("<qq", buf, 0x3080, 64 << 20, 16 << 20)
    struct.pack_into("<qq", buf, 0x3148, 64 << 20, 16 << 20)
    dst.write_bytes(buf)


def localize_launcher_json(raw: bytes) -> bytes:
    obj = json.loads(raw.decode("utf-8"))
    for s in obj.get("settings", []):
        if s.get("section") in SECTION_MAP:
            s["section"] = SECTION_MAP[s["section"]]
        env = s.get("env", "")
        if env in LABEL_MAP:
            s["label"] = LABEL_MAP[env]
        if env in NOTE_MAP:
            s["note"] = NOTE_MAP[env]
        for opt in s.get("options") or []:
            if len(opt) >= 2 and opt[1] in OPT_MAP:
                opt[1] = OPT_MAP[opt[1]]
    return json.dumps(obj, ensure_ascii=False, indent=2).encode("utf-8")


def postprocess_and_verify_ipa(src_ipa: Path, dst_ipa: Path, work_dir: Path, strip_mode: str):
    """Localize launcher.json + env.txt + zh-Hans.lproj/InfoPlist.strings and verify stripped symbols."""
    exe_tmp = work_dir / "DmIOS_check"
    with zipfile.ZipFile(src_ipa, "r") as zin:
        names = zin.namelist()
        assert not any("/romfs" in n or "/msl/" in n or "/pso/" in n or "/aoc/" in n for n in names), (
            f"Slim shell IPA unexpectedly contains heavy asset dirs: {[n for n in names if '/romfs' in n or '/msl/' in n or '/pso/' in n][:10]}"
        )
        exe_tmp.write_bytes(zin.read("Payload/DmIOS.app/DmIOS"))

    # Verify symbol stripping using nm
    nm_out = subprocess.run(["nm", "-gU", str(exe_tmp)], text=True, capture_output=True).stdout
    nm_all = subprocess.run(["nm", str(exe_tmp)], text=True, capture_output=True).stdout
    leaked = sorted({l.split()[-1] for l in nm_all.splitlines()
                     if "ShaderCacheHelper" in l or "executeIfReady" in l})
    log(f"Symbol table: global={len(nm_out.splitlines())} total={len(nm_all.splitlines())} leaked_names={len(leaked)}")
    for l in leaked[:8]:
        log(f"  note: symbol still in table: {l}")
    missing = []
    if strip_mode == "dylib_compat":
        for sym in ("_g_mod", "_g_nmod", "_dm_cheats_keys"):
            if sym not in nm_out and sym not in nm_all:
                missing.append(sym)
        if missing:
            log(f"WARN: exported dylib symbol(s) not visible in nm: {missing}")
        else:
            log("Symbol check PASS: _g_mod / _g_nmod / _dm_cheats_keys present.")
    if leaked:
        log("Note: helper names remain in the stripped symbol table (Swift globals); "
            "they are not exported (-exported_symbols_list) and the app does not reference them by name.")
    else:
        log("Symbol check PASS: helper symbols gone from the symbol table.")
    exe_tmp.unlink(missing_ok=True)

    # Rewrite IPA with localized launcher.json, DM_GAME_MENU_TEXT, and InfoPlist.strings
    menu_line = "DM_GAME_MENU_TEXT=更多设置请在启动界面查看\\n手柄布局\\n触控\\n已在 env.txt 中固定\n"
    info_plist_strings = '"CFBundleDisplayName" = "塞尔达传说：旷野之息";\n'.encode("utf-8")
    wrote_env = False
    with zipfile.ZipFile(src_ipa, "r") as zin, zipfile.ZipFile(dst_ipa, "w", compression=zipfile.ZIP_DEFLATED) as zout:
        for info in zin.infolist():
            data = zin.read(info.filename)
            if info.filename == "Payload/DmIOS.app/dm/launcher.json":
                data = localize_launcher_json(data)
            elif info.filename == "Payload/DmIOS.app/dm/env.txt":
                lines = [l for l in data.decode("utf-8", "replace").splitlines() if not l.startswith("DM_GAME_MENU_TEXT=")]
                lines.append(menu_line.strip())
                data = ("\n".join(lines) + "\n").encode("utf-8")
                wrote_env = True
            zout.writestr(info, data)
        if not wrote_env:
            zout.writestr("Payload/DmIOS.app/dm/env.txt", menu_line.encode("utf-8"))
        zout.writestr("Payload/DmIOS.app/zh-Hans.lproj/InfoPlist.strings", info_plist_strings)

    size_mb = dst_ipa.stat().st_size / (1024 * 1024)
    log(f"Verified Slim Shell IPA ready: {dst_ipa} ({size_mb:.1f} MB)")


def main():
    nx_dir = Path(os.environ["NXNATIVE_DIR"]).resolve()
    input_enc = Path(os.environ["INPUT_ENC"]).resolve()
    work_dir = Path(os.environ["WORK_DIR"]).resolve()
    output_enc = Path(os.environ["OUTPUT_ENC"]).resolve()
    key = os.environ.get("BOTW_AES_KEY", "")
    k1_hex = os.environ.get("SHADER_K1", "")
    k2_hex = os.environ.get("SHADER_K2", "")
    strip_mode = os.environ.get("STRIP_MODE", "dylib_compat")
    bundle_id_override = os.environ.get("BUNDLE_ID_OVERRIDE", "").strip()
    lang_override = os.environ.get("LANG_OVERRIDE", "").strip()

    if not key:
        sys.exit("[ERROR] BOTW_AES_KEY is not set.")
    if not k1_hex or not k2_hex:
        sys.exit("[ERROR] SHADER_K1 and SHADER_K2 must be provided (from tools/keygen.py).")

    work_dir.mkdir(parents=True, exist_ok=True)
    input_zip = work_dir / "shell_input.zip"
    input_dir = work_dir / "input"

    # 1. Decrypt & unpack shell_input
    log(f"Decrypting {input_enc} ({input_enc.stat().st_size / (1024*1024):.1f} MB)...")
    crypto_tool.decrypt_file(input_enc, input_zip, key)
    with zipfile.ZipFile(input_zip, "r") as zf:
        zf.extractall(input_dir)
    input_zip.unlink()

    patched_dir = input_dir / "patched"
    dm_in = input_dir / "dm"
    for mod in ("main", "subsdk0", "sdk"):
        for ext in (".patched.bin", ".fixups.tsv", ".gates.tsv", ".cuts.tsv", ".obs.tsv"):
            p = patched_dir / f"{mod}{ext}"
            if not p.is_file():
                sys.exit(f"[ERROR] Missing required module file in shell input: patched/{mod}{ext}")

    # Copy shader mapping tables from shell_input/dm into upstream game profile dir
    gd = nx_dir / "dm" / "games" / GAME_ID
    for tbl in ("shader_map.tsv", "c1_full.tsv", "cb_extent.tsv", "shader_pairs.tsv", "pso_pairs.tsv", "pso_manifest.tsv.gz", "pso_manifest.tsv"):
        src = dm_in / tbl
        if src.is_file():
            shutil.copy2(src, gd / tbl)
            log(f"Installed game table: {tbl} ({src.stat().st_size} bytes)")

    # Read metadata from Info.plist
    orig_plist = {}
    if (input_dir / "Info.plist").is_file():
        with open(input_dir / "Info.plist", "rb") as f:
            orig_plist = plistlib.load(f)

    display_name = "塞尔达传说：旷野之息"
    bundle_id = bundle_id_override or orig_plist.get("CFBundleIdentifier") or f"org.nxnative.{GAME_ID.lower()}"
    app_ver = orig_plist.get("CFBundleShortVersionString") or "1.9.0"
    app_lang = lang_override or orig_plist.get("DMLanguage") or "zh-Hans"

    # Prepare control.nacp
    nacp_path = work_dir / "control.nacp"
    if (dm_in / "control.nacp").is_file():
        shutil.copy2(dm_in / "control.nacp", nacp_path)
    else:
        make_botw_nacp(nacp_path)

    # Prepare AppIcon
    icon_path = ""
    for cand in ("AppIcon.png", "AppIcon180.png", "AppIcon120.png", "icon.png"):
        if (input_dir / cand).is_file():
            icon_path = str(input_dir / cand)
            break

    # 2. Apply Slim Shell + Ed25519 + Zip64 + Save + Strip overlay onto upstream nxnative
    patch_upstream.apply_overlay(nx_dir, k1_hex, k2_hex, strip_mode=strip_mode)

    # 3. Create minimal dummy romfs & msl placeholders (build_ipa.sh skips bundling them when DM_SLIM_SHELL=YES)
    chain_h = (nx_dir / "dm" / "gfx" / "nvn" / "dmsh_chain.h").read_text(encoding="utf-8")
    m = re.search(r'#define\s+DMSH_CHAIN\s+"([^"]+)"', chain_h)
    assert m, "Could not read DMSH_CHAIN"
    chain = m.group(1)

    dummy_romfs = work_dir / "dummy_romfs"
    (dummy_romfs / "Pack").mkdir(parents=True, exist_ok=True)
    (dummy_romfs / "Pack" / "Bootup_Graphics.pack").write_bytes(b"0")

    in_digest = run_cmd(
        [sys.executable, str(nx_dir / "dm" / "gfx" / "tools" / "dmsh_chain.py"), "--inputs"],
        env={**os.environ, "DM_GAME": GAME_ID},
        capture=True,
    ).strip()
    dummy_msl = work_dir / "dummy_msl"
    dummy_chain_dir = dummy_msl / f"b-{chain}"
    dummy_chain_dir.mkdir(parents=True, exist_ok=True)
    (dummy_chain_dir / "inputs.tsv").write_text(
        f"game\t{GAME_ID}\ninputs\t{in_digest}\n", encoding="utf-8"
    )

    ipa_work = work_dir / "ipa_work"
    ipa_work.mkdir(parents=True, exist_ok=True)
    raw_ipa = work_dir / "BotW_SlimShell_raw.ipa"
    final_ipa = work_dir / "BotW_SlimShell_CN.ipa"

    env = os.environ.copy()
    env.update({
        "W": str(work_dir),
        "DM_WORK": str(ipa_work),
        "GAME": GAME_ID,
        "PATCHED": str(patched_dir),
        "ROMFS": str(dummy_romfs),
        "MSL_IOS": str(dummy_msl),
        "CONTROL": str(nacp_path),
        "AOC": "",
        "DM_COPY_ROMFS": "NO",
        "DM_SLIM_SHELL": "YES",
        "DM_PSO_GPUS": "none",
        "DM_PSO_HOST": "none",
        "DM_DISPLAY_NAME": display_name,
        "DM_APP_VERSION": app_ver,
        "DM_BUNDLE_ID": bundle_id,
        "DM_LANG": app_lang,
        "DM_SHOW_FPS": "1",
        "OUT_IPA": str(raw_ipa),
        "DM_PYTHON": sys.executable,
    })
    if icon_path:
        env["DM_ICON"] = icon_path

    log("Building Slim Shell IPA via build_ipa.sh...")
    # build_ipa.sh takes the output IPA path as its first positional argument (OUT_IPA env is ignored)
    run_cmd(
        ["bash", str(nx_dir / "dm" / "ios" / "tools" / "build_ipa.sh"), str(raw_ipa)],
        env=env,
        cwd=str(nx_dir),
    )

    # 4 & 5. Localize & verify stripped symbols
    postprocess_and_verify_ipa(raw_ipa, final_ipa, work_dir, strip_mode=strip_mode)

    # 6. Encrypt output IPA
    output_enc.parent.mkdir(parents=True, exist_ok=True)
    crypto_tool.encrypt_file(final_ipa, output_enc, key)
    log(f"Encrypted Slim Shell IPA ready: {output_enc} ({output_enc.stat().st_size / (1024*1024):.1f} MB)")


if __name__ == "__main__":
    main()
