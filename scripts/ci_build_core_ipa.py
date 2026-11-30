#!/usr/bin/env python3
"""Cloud CI builder for Breath of the Wild (01007EF00011E000) core IPA on xcode-27.

Steps:
1. Decrypt botw_input.enc -> botw_input.zip and unpack into $WORK/input
2. Validate and normalize patched/{main,subsdk0,sdk}.{patched.bin,fixups.tsv,gates.tsv,cuts.tsv,obs.tsv}
3. Prepare control.nacp, app metadata (Bundle ID, Display Name, Version, Language), and AppIcon
4. Synthesize uncompressed NSO0 wrapper main_for_split.nso from main.patched.bin for shader_split.py
5. Run shader_split.py -> shader_pkg + profile shader tables
6. Run own_compilers.py (dmsh_build.py, DMSH_TARGETS=ios) -> msl_ios/b-<chain>.img + c1_full.tsv + cb_extent.tsv
7. Run dm/ios/tools/build_ipa.sh (DM_COPY_ROMFS=NO, DM_PSO_GPUS=<gpus>, DM_PSO_HOST=none) -> BotW_Core_Upstream.ipa
8. Verify core IPA entries and encrypt -> BotW_Core_Upstream.ipa.enc
"""
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import time
import zipfile
from pathlib import Path

GAME_ID = "01007EF00011E000"
DEFAULT_BUILDS = {
    "main": "cd57b23fa4bbad65803d9788c01821ee",
    "subsdk0": "f39f4c431234c72eb520cfdd1001bbcf",
    "sdk": "574284b40c06cf1821a44857939083be",
}


def log(msg: str):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def run_cmd(cmd, env=None, cwd=None):
    log("RUN: " + " ".join(map(str, cmd)))
    subprocess.run(list(map(str, cmd)), env=env, cwd=cwd, check=True)


def parse_fixups(path: Path) -> dict:
    hdr = {}
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        m = re.match(r"^#\s*(\S+)\s+(\S+)", line)
        if m:
            hdr[m.group(1)] = m.group(2)
    return hdr


def make_botw_nacp(dst: Path):
    """Synthesize a valid 0x4000-byte NACP for BotW 1.9.0 when the old IPA omitted dm/control.nacp."""
    buf = bytearray(0x4000)
    title = b"The Legend of Zelda: Breath of the Wild"
    pub = b"Nintendo"
    for i in range(16):
        buf[i * 0x300 : i * 0x300 + len(title)] = title
        buf[i * 0x300 + 0x200 : i * 0x300 + 0x200 + len(pub)] = pub
    # SupportedLanguageFlag at 0x302C: en-US, en-GB, ja, fr, de, es-419, es, it, nl, fr-CA, ru, ko, zh-Hant, zh-Hans
    lang_bits = (
        (1 << 0) | (1 << 1) | (1 << 2) | (1 << 3) | (1 << 4)
        | (1 << 5) | (1 << 6) | (1 << 7) | (1 << 8) | (1 << 9)
        | (1 << 11) | (1 << 12) | (1 << 13) | (1 << 14)
    )
    struct.pack_into("<I", buf, 0x302C, lang_bits)
    ver = b"1.9.0"
    buf[0x3060 : 0x3060 + len(ver)] = ver
    # AddOnContentBaseId (0x3070), SaveDataOwnerId (0x3078)
    struct.pack_into("<QQ", buf, 0x3070, 0x01007EF00011F000, 0x01007EF00011E000)
    # UserAccountSaveDataSize (0x3080) = 64 MiB, UserAccountSaveDataJournalSize (0x3088) = 16 MiB
    struct.pack_into("<qq", buf, 0x3080, 64 << 20, 16 << 20)
    struct.pack_into("<qq", buf, 0x3148, 64 << 20, 16 << 20)
    dst.write_bytes(buf)


def build_synthetic_nso(patched_bin: Path, fixups_tsv: Path, out_nso: Path):
    """Wrap [0, data_end) of main.patched.bin in an uncompressed NSO0 header (flags=0) for shader_split.py."""
    hdr = parse_fixups(fixups_tsv)
    ro_off = int(hdr["RO_OFF"], 16)
    data_off = int(hdr["DATA_OFF"], 16)
    patch_off = int(hdr["PATCH_OFF"], 16)
    data_end = int(hdr["FILE_IMAGE_LEN"], 16) if patch_off < 0 else int(hdr["KEY_PAGE_OFF"], 16)
    bid_hex = hdr.get("BUILD_ID", DEFAULT_BUILDS["main"])
    bid = bytes.fromhex(bid_hex[:64].ljust(64, "0"))[:32]

    raw_size = patched_bin.stat().st_size
    if data_end > raw_size or not (0 < ro_off <= data_off <= data_end):
        sys.exit(
            f"[ERROR] Invalid segment bounds for synthetic NSO: ro={ro_off:#x} data={data_off:#x} "
            f"end={data_end:#x} file={raw_size:#x}"
        )

    text_sz = ro_off
    ro_sz = data_off - ro_off
    data_sz = data_end - data_off

    nso_hdr = bytearray(0x100)
    nso_hdr[0:4] = b"NSO0"
    struct.pack_into("<I", nso_hdr, 0x0C, 0)  # flags = 0 (uncompressed, no hash check)
    struct.pack_into("<III", nso_hdr, 0x10, 0x100, 0, text_sz)
    struct.pack_into("<III", nso_hdr, 0x20, 0x100 + ro_off, ro_off, ro_sz)
    struct.pack_into("<III", nso_hdr, 0x30, 0x100 + data_off, data_off, data_sz)
    struct.pack_into("<I", nso_hdr, 0x3C, 0)  # bss
    nso_hdr[0x40:0x60] = bid
    struct.pack_into("<III", nso_hdr, 0x60, text_sz, ro_sz, data_sz)

    with open(patched_bin, "rb") as fin, open(out_nso, "wb") as fout:
        fout.write(nso_hdr)
        rem = data_end
        while rem > 0:
            chunk = fin.read(min(4 * 1024 * 1024, rem))
            if not chunk:
                sys.exit("[ERROR] Unexpected EOF reading main.patched.bin")
            fout.write(chunk)
            rem -= len(chunk)


def read_orig_plist(plist_path: Path) -> dict:
    if not plist_path.is_file():
        return {}
    try:
        r = subprocess.run(
            ["plutil", "-convert", "json", "-o", "-", str(plist_path)],
            capture_output=True,
            text=True,
            check=True,
        )
        return json.loads(r.stdout)
    except Exception as e:
        log(f"WARN: Could not parse orig_Info.plist ({e}); using defaults")
        return {}


def main():
    nx_repo = Path(os.environ["NXNATIVE_DIR"]).resolve()
    enc_input = Path(os.environ["INPUT_ENC"]).resolve()
    work = Path(os.environ["WORK_DIR"]).resolve()
    out_enc = Path(os.environ["OUTPUT_ENC"]).resolve()
    pso_gpus = os.environ.get("PSO_GPUS", "g19p").strip() or "g19p"
    bundle_override = os.environ.get("BUNDLE_ID_OVERRIDE", "").strip()
    name_override = os.environ.get("DISPLAY_NAME_OVERRIDE", "").strip()
    lang_override = os.environ.get("LANG_OVERRIDE", "").strip()

    work.mkdir(parents=True, exist_ok=True)
    scripts_dir = Path(__file__).resolve().parent

    # 1. Decrypt & unpack input
    zip_path = work / "botw_input.zip"
    log(f"Decrypting {enc_input} ({enc_input.stat().st_size / (1 << 20):.1f} MB)...")
    run_cmd([sys.executable, scripts_dir / "crypto_tool.py", "decrypt", enc_input, zip_path])

    in_dir = work / "input"
    log("Unpacking botw_input.zip...")
    with zipfile.ZipFile(zip_path, "r") as zf:
        zf.extractall(in_dir)
    zip_path.unlink()

    patched = in_dir / "patched"
    romfs = in_dir / "romfs"
    aoc = in_dir / "aoc"
    meta = in_dir / "meta"

    if not (romfs / "Pack/Bootup_Graphics.pack").is_file():
        sys.exit("[ERROR] romfs/Pack/Bootup_Graphics.pack missing from extracted input!")

    # 2. Normalize TSV line endings & ensure required TSVs/BUILD_IDs exist
    for mod, def_bid in DEFAULT_BUILDS.items():
        bin_p = patched / f"{mod}.patched.bin"
        fix_p = patched / f"{mod}.fixups.tsv"
        gat_p = patched / f"{mod}.gates.tsv"
        cut_p = patched / f"{mod}.cuts.tsv"
        obs_p = patched / f"{mod}.obs.tsv"
        if not bin_p.is_file() or not fix_p.is_file() or not gat_p.is_file():
            sys.exit(f"[ERROR] Missing required module file for {mod} in patched/")

        for p in (fix_p, gat_p, cut_p, obs_p):
            if p.is_file():
                txt = p.read_bytes().replace(b"\r\n", b"\n").decode("utf-8", errors="replace")
                if not txt.endswith("\n"):
                    txt += "\n"
                p.write_text(txt, encoding="utf-8")

        bid = None
        for p in (fix_p, cut_p, obs_p):
            if p.is_file():
                m = re.search(r"^#\s*BUILD_ID\s+(\w+)", p.read_text(encoding="utf-8"), re.M)
                if m:
                    bid = m.group(1)
                    break
        if not bid:
            bid = def_bid
        fix_txt = fix_p.read_text(encoding="utf-8")
        if not re.search(r"^#\s*BUILD_ID\s+", fix_txt, re.M):
            fix_p.write_text(fix_txt + f"# BUILD_ID\t{bid}\n", encoding="utf-8")
        if not cut_p.is_file():
            cut_p.write_text(f"# BUILD_ID\t{bid}\n", encoding="utf-8")
        if not obs_p.is_file():
            obs_p.write_text(f"# BUILD_ID\t{bid}\n", encoding="utf-8")
        log(f"Module {mod}: {bin_p.stat().st_size / (1 << 20):.2f} MB, BUILD_ID={bid}")

    # 3. Prepare control.nacp & Info.plist metadata & icon
    nacp_p = meta / "control.nacp"
    if not nacp_p.is_file() or nacp_p.stat().st_size < 0x4000:
        log("Synthesizing BotW 1.9.0 control.nacp (not present in old IPA)...")
        nacp_p.parent.mkdir(parents=True, exist_ok=True)
        make_botw_nacp(nacp_p)

    orig_info = read_orig_plist(meta / "Info.plist")
    bundle_id = bundle_override or orig_info.get("CFBundleIdentifier") or f"org.nxnative.{GAME_ID.lower()}"
    disp_name = name_override or orig_info.get("CFBundleDisplayName") or orig_info.get("CFBundleName") or ""
    app_ver = orig_info.get("CFBundleShortVersionString") or "1.9.0"
    dm_lang = lang_override or orig_info.get("DMLanguage") or "zh-Hans"

    icon_candidates = sorted(
        list(meta.glob("*.png")) + list(meta.glob("*.jpg")),
        key=lambda p: p.stat().st_size,
        reverse=True,
    ) if meta.is_dir() else []
    best_icon = icon_candidates[0] if icon_candidates else None
    log(f"App identity: name='{disp_name or '(from NACP)'}', bundle='{bundle_id}', ver='{app_ver}', lang='{dm_lang}', icon={best_icon.name if best_icon else 'none'}")

    # 4. Synthesize main_for_split.nso & verify with nso.py
    main_nso = work / "main_for_split.nso"
    build_synthetic_nso(patched / "main.patched.bin", patched / "main.fixups.tsv", main_nso)
    sys.path.insert(0, str(nx_repo / "dm/tools"))
    import nso as nx_nso  # type: ignore
    mod_check = nx_nso.read(str(main_nso))
    log(f"Verified synthetic NSO0: image={len(mod_check.image):#x} bytes, build_id={mod_check.build_id[:16].hex()}")

    # 5. Run shader_split.py
    gd = nx_repo / "dm/games" / GAME_ID
    shader_pkg = work / "shader_pkg"
    dlc_dirs = sorted(str(p) for p in aoc.iterdir() if p.is_dir() or p.suffix == ".img") if aoc.is_dir() else []
    split_cmd = [
        sys.executable,
        nx_repo / "dm/gfx/tools/shader_split.py",
        "--json-paths",
        json.dumps([str(romfs)]),
        json.dumps([str(main_nso)]),
        shader_pkg,
        gd / "shader_map.tsv",
        gd / "shader_facts.tsv",
        gd / "shader_pairs.tsv",
        gd / "pso_pairs.tsv",
    ]
    if dlc_dirs:
        split_cmd.append(json.dumps(dlc_dirs))

    base_env = dict(os.environ, DM_GAME=GAME_ID, J=str(os.cpu_count() or 4))
    t0 = time.time()
    run_cmd(split_cmd, env=base_env, cwd=nx_repo)
    main_nso.unlink()

    n_shaders = sum(
        1 for ln in (gd / "shader_map.tsv").read_text(encoding="utf-8").splitlines()
        if ln.strip() and not ln.startswith("#") and not ln.startswith("package\t")
    )
    n_pairs = sum(
        1 for ln in (gd / "shader_pairs.tsv").read_text(encoding="utf-8").splitlines()
        if ln.strip() and not ln.startswith("#")
    )
    n_pso_pairs = sum(
        1 for ln in (gd / "pso_pairs.tsv").read_text(encoding="utf-8").splitlines()
        if ln.strip() and not ln.startswith("#")
    )
    log(f"shader_split finished in {time.time() - t0:.1f}s: {n_shaders} shaders, {n_pairs} BNSH pairs, {n_pso_pairs} BAHS pairs")
    if n_shaders < 17000:
        sys.exit(f"[ERROR] Expected >= 17,665 shaders for BotW 1.9.0, but only found {n_shaders}! Check shader extraction.")

    # 6. Build iOS shader library (own_compilers.py -> dmsh_build.py)
    import threading
    sh_cache = work / "sh_cache"
    msl_ios = work / "msl_ios"
    prog_json = work / "dmsh_progress.json"
    sh_cache.mkdir(parents=True, exist_ok=True)
    msl_ios.mkdir(parents=True, exist_ok=True)

    sh_env = dict(
        base_env,
        IOSOUT=str(msl_ios),
        DMSH_TARGETS="ios",
        DMSH_TABLE_MEMO=str(sh_cache),
        DMSH_PROGRESS=str(prog_json),
    )
    stop_watch = threading.Event()

    def watch_progress():
        while not stop_watch.wait(20.0):
            try:
                if prog_json.is_file():
                    d = json.loads(prog_json.read_text(encoding="utf-8"))
                    st = d.get("step", "working")
                    dn, tot = d.get("done"), d.get("total")
                    if dn is not None and tot:
                        log(f"  [dmsh_build] {st}: {dn:,} / {tot:,} ({dn * 100.0 / tot:.1f}%)")
                    else:
                        log(f"  [dmsh_build] {st}...")
            except Exception:
                pass

    wt = threading.Thread(target=watch_progress, daemon=True)
    wt.start()
    t1 = time.time()
    try:
        run_cmd([sys.executable, nx_repo / "dm/gfx/tools/own_compilers.py", shader_pkg, sh_cache], env=sh_env, cwd=nx_repo)
    finally:
        stop_watch.set()
    log(f"iOS shader build finished in {time.time() - t1:.1f}s")

    # Free intermediate Mac shader staging & raw pkg to save runner disk space
    shutil.rmtree(shader_pkg, ignore_errors=True)
    shutil.rmtree(sh_cache, ignore_errors=True)

    # 7. Build Core Unsigned IPA (DM_COPY_ROMFS=NO + offline Metal 4 archive for pso_gpus)
    core_ipa = work / "BotW_Core_Upstream.ipa"
    ipa_work = work / "ipa_work"
    ipa_work.mkdir(parents=True, exist_ok=True)

    ipa_env = dict(
        os.environ,
        GAME=GAME_ID,
        W=str(ipa_work),
        PATCHED=str(patched),
        ROMFS=str(romfs),
        MSL_IOS=str(msl_ios),
        AOC="",
        CONTROL=str(nacp_p),
        DM_BUNDLE_ID=bundle_id,
        DM_APP_VERSION=app_ver,
        DM_LANG=dm_lang,
        DM_SHOW_FPS="1",
        DM_COPY_ROMFS="NO",
        DM_PSO_GPUS=pso_gpus,
        DM_PSO_HOST="none",
        DM_PYTHON=sys.executable,
    )
    if disp_name:
        ipa_env["DM_DISPLAY_NAME"] = disp_name
    if best_icon:
        ipa_env["DM_ICON"] = str(best_icon)

    t2 = time.time()
    run_cmd(["bash", nx_repo / "dm/ios/tools/build_ipa.sh", core_ipa], env=ipa_env, cwd=nx_repo)
    log(f"build_ipa.sh finished in {time.time() - t2:.1f}s: {core_ipa.stat().st_size / (1 << 20):.1f} MB")

    # 8. Verify Core IPA contents
    with zipfile.ZipFile(core_ipa, "r") as zf:
        names = set(zf.namelist())
        must_have = [
            "Payload/DmIOS.app/DmIOS",
            "Payload/DmIOS.app/Info.plist",
            "Payload/DmIOS.app/dm/launcher.json",
            "Payload/DmIOS.app/dm/c1_full.tsv",
            "Payload/DmIOS.app/dm/cb_extent.tsv",
        ]
        for req in must_have:
            if req not in names:
                sys.exit(f"[ERROR] Core IPA missing required entry: {req}")
        if "Payload/DmIOS.app/romfs.id" in names:
            sys.exit("[ERROR] Core IPA unexpectedly contains romfs.id (would block folder romfs)!")
        pso_entries = sorted(n for n in names if n.startswith("Payload/DmIOS.app/pso/"))
        msl_entries = sorted(n for n in names if n.startswith("Payload/DmIOS.app/msl/"))
        log(f"Verified Core IPA: {len(names)} entries; msl={msl_entries}; pso={pso_entries}")
        if pso_gpus != "none" and not any(n.endswith(".mtl4a") for n in pso_entries):
            sys.exit(f"[ERROR] Offline Metal 4 pipeline archive (.mtl4a) was not built for {pso_gpus}!")

    # 9. Encrypt Core IPA -> OUTPUT_ENC
    out_enc.parent.mkdir(parents=True, exist_ok=True)
    log(f"Encrypting Core IPA -> {out_enc}...")
    run_cmd([sys.executable, scripts_dir / "crypto_tool.py", "encrypt", core_ipa, out_enc])
    log(f"Encrypted artifact ready: {out_enc} ({out_enc.stat().st_size / (1 << 20):.1f} MB)")

    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_path:
        nx_head = subprocess.run(
            ["git", "-C", str(nx_repo), "rev-parse", "--short=12", "HEAD"],
            capture_output=True, text=True, check=False,
        ).stdout.strip()
        with open(summary_path, "a", encoding="utf-8") as sf:
            sf.write(
                f"## BotW Upstream Core IPA Build Succeeded\n\n"
                f"- **Upstream Commit**: `{nx_head}` (`seedds/nxnative`)\n"
                f"- **Shaders Compiled**: `{n_shaders:,}` (BNSH pairs: `{n_pairs:,}`, BAHS pairs: `{n_pso_pairs:,}`)\n"
                f"- **Offline Metal 4 Pipeline Archive (`pso/`)**: `{', '.join(Path(p).name for p in pso_entries if not p.endswith('/'))}`\n"
                f"- **Bundle ID**: `{bundle_id}`\n"
                f"- **Encrypted Core Artifact Size**: `{out_enc.stat().st_size / (1 << 20):.1f} MB`\n\n"
                f"Download the **BotW_Core_Upstream** artifact from this workflow run and run `2_融合生成新IPA.ps1` on Windows.\n"
            )


if __name__ == "__main__":
    main()
