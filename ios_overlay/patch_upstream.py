#!/usr/bin/env python3
"""Apply the Slim Shell + External Resource Pack + Ed25519 Offline Verification +
Save Import/Export + Symbol Stripping overlay onto an upstream seedds/nxnative checkout."""

import os
import re
import shutil
import sys
from pathlib import Path

OVERLAY_DIR = Path(__file__).resolve().parent


def inject_xor_keys(swift_path: Path, k1_hex: str, k2_hex: str):
    k1 = bytes.fromhex(k1_hex.strip())
    k2 = bytes.fromhex(k2_hex.strip())
    if len(k1) != 32 or len(k2) != 32:
        raise ValueError(f"SHADER_K1 and SHADER_K2 must each be 64 hex chars (32 bytes); got {len(k1)} and {len(k2)}")
    if all((a ^ b) == 0 for a, b in zip(k1, k2)):
        raise ValueError("SHADER_K1 ^ SHADER_K2 must not be all zeros")
    k1_str = ", ".join(f"0x{b:02X}" for b in k1)
    k2_str = ", ".join(f"0x{b:02X}" for b in k2)
    text = swift_path.read_text(encoding="utf-8")
    text, n1 = re.subn(
        r"// __SHADER_K1__\n\s*private static let k1: \[UInt8\] = \[[^\]]+\]",
        f"// __SHADER_K1__\n    private static let k1: [UInt8] = [{k1_str}]",
        text,
        count=1,
    )
    text, n2 = re.subn(
        r"// __SHADER_K2__\n\s*private static let k2: \[UInt8\] = \[[^\]]+\]",
        f"// __SHADER_K2__\n    private static let k2: [UInt8] = [{k2_str}]",
        text,
        count=1,
    )
    if n1 != 1 or n2 != 1:
        raise RuntimeError("Failed to inject SHADER_K1 / SHADER_K2 into ShaderCacheHelper.swift")
    swift_path.write_text(text, encoding="utf-8")
    print("[overlay] Injected 32-byte XOR-masked public key into ShaderCacheHelper.swift")


def patch_main_m(main_m: Path):
    text = main_m.read_text(encoding="utf-8")

    # 1. Include dmsh_chain.h and declare dm_shader_cache_probe
    target_inc = '#include "player_env.h"'
    assert target_inc in text, "player_env.h include not found in main.m"
    text = text.replace(
        target_inc,
        '#include "player_env.h"\n#include "dmsh_chain.h"\nextern int dm_shader_cache_probe(void);',
        1,
    )

    # 2. Enhance romfs_locate to search Documents/GameData first
    old_romfs_block = '    for (NSString *img in romfs_document_images(doc)) {'
    assert old_romfs_block in text, "romfs_document_images loop not found in main.m"
    gd_search = (
        '    NSString *gd = [doc stringByAppendingPathComponent:@"GameData"];\n'
        '    for (NSString *img in romfs_document_images(gd)) {\n'
        '        if (romfs_image_complete(img) && romfs_identity_accepts(img)) return img;\n'
        '    }\n'
        '    for (NSString *d in @[[gd stringByAppendingPathComponent:@"romfs"], gd]) {\n'
        '        if ([fm fileExistsAtPath:[d stringByAppendingPathComponent:@(DM_GAME_ROMFS_MARKER)]]) return d;\n'
        '    }\n'
        '    for (NSString *img in romfs_document_images(doc)) {'
    )
    text = text.replace(old_romfs_block, gd_search, 1)

    # 3. Enhance aoc_locate to search Documents/GameData/aoc first
    old_aoc = '    for (NSString *d in @[[doc stringByAppendingPathComponent:@"aoc"], [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"aoc"]]) {'
    assert old_aoc in text, "aoc_locate list not found in main.m"
    new_aoc = '    for (NSString *d in @[[[doc stringByAppendingPathComponent:@"GameData"] stringByAppendingPathComponent:@"aoc"], [doc stringByAppendingPathComponent:@"aoc"], [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"aoc"]]) {'
    text = text.replace(old_aoc, new_aoc, 1)

    # 4. Exclude GameData & Shaders from iCloud backup
    old_excl = '@[@"romfs", @"aoc", @"temp", @"save-backups"]'
    assert old_excl in text, "backup exclusion list not found in main.m"
    text = text.replace(old_excl, '@[@"GameData", @"Shaders", @"romfs", @"aoc", @"temp", @"save-backups"]', 1)

    # 5. Update boot_env() so missing RomFS/Shaders does NOT block UI startup,
    #    and expose front_ios_prepare_runtime / marker / chain / romfs_image_valid helpers.
    old_boot_tail = """    NSString *dm = program_env();
    if (!dm) { romfs_identity_report(doc); fprintf(stderr, "boot: game files not found (Documents/romfs.img, Documents/romfs or <App>/romfs)\\n"); return 0; }
    setenv("DM_SAVE", [doc stringByAppendingPathComponent:@"save"].fileSystemRepresentation, 0);
    setenv("DM_TEMP", [doc stringByAppendingPathComponent:@"temp"].fileSystemRepresentation, 0);
    setenv("DM_ALBUM_DIR", [doc stringByAppendingPathComponent:@"album"].fileSystemRepresentation, 0);   // local album screenshots (hle_album.c), visible in Files; created lazily on first save
    setenv("DM_SYSTEM_DIR", [doc stringByAppendingPathComponent:@"system"].fileSystemRepresentation, 0);
    setenv("DM_GUEST_FILE_DIR", NSTemporaryDirectory().fileSystemRepresentation, 0);   // DM_GUEST_FILE (hle_svc.c) keeps the guest's memory in files there
    setenv("DM_FONT_DIR", [[res stringByAppendingPathComponent:@"dm"] stringByAppendingPathComponent:@"font"].fileSystemRepresentation, 0);   // Shared-font stand-ins (standard.ttf / nintendo_ext.ttf): iOS lacks the macOS font path
    aoc_locate();   // add-on content: Documents/aoc, else <App>/aoc; an empty Documents/aoc explicitly selects no DLC
    NSString *pso = [res stringByAppendingPathComponent:@"pso"];   // the pipeline archive made offline (build_ipa.sh, dm/gfx/tools/pso_offline.py): the shader pairs' bases, which the device then does not build
    if ([fm fileExistsAtPath:pso]) setenv("DM_PSO_BUNDLE", pso.fileSystemRepresentation, 0);
    chdir(doc.fileSystemRepresentation);
    g_argv[0] = strdup("dmhost"); g_argv[1] = strdup(dm.fileSystemRepresentation); g_argc = 2;
    dm_host_preload_start(g_argc, g_argv);   // Module tables / relocation / takeover run early in the background, in parallel with UIKit startup (and the launcher: the settings it sets are read when the game starts)
    return 1;"""
    assert old_boot_tail in text, "boot_env tail not found in main.m"

    new_boot_tail = """    setenv("DM_SAVE", [doc stringByAppendingPathComponent:@"save"].fileSystemRepresentation, 0);
    setenv("DM_TEMP", [doc stringByAppendingPathComponent:@"temp"].fileSystemRepresentation, 0);
    setenv("DM_ALBUM_DIR", [doc stringByAppendingPathComponent:@"album"].fileSystemRepresentation, 0);
    setenv("DM_SYSTEM_DIR", [doc stringByAppendingPathComponent:@"system"].fileSystemRepresentation, 0);
    setenv("DM_GUEST_FILE_DIR", NSTemporaryDirectory().fileSystemRepresentation, 0);
    setenv("DM_FONT_DIR", [[res stringByAppendingPathComponent:@"dm"] stringByAppendingPathComponent:@"font"].fileSystemRepresentation, 0);
    setenv("DM_APP_DM", [res stringByAppendingPathComponent:@"dm"].fileSystemRepresentation, 0);
    chdir(doc.fileSystemRepresentation);
    int front_ios_prepare_runtime(void);
    int ready = front_ios_prepare_runtime();
    if (ready && dm_shader_cache_probe()) {
        dm_host_preload_start(g_argc, g_argv);
    } else if (!ready) {
        romfs_identity_report(doc);
        fprintf(stderr, "boot: awaiting external resource pack in Documents/GameData and Documents/Shaders\\n");
    }
    return ready;"""
    text = text.replace(old_boot_tail, new_boot_tail, 1)

    # 6. Update program_env() to resolve msl from Documents/Shaders/msl -> Documents/Shaders -> <App>/msl
    old_msl_set = """    setenv("DM_ROMFS", romfs.fileSystemRepresentation, 0);
    // The RomFS of the application's other programs (scripts/pack_nup.py, a Switch 2 Edition's Switch 1 program), which the game mounts by program index (hle_fs.c): in the app beside its
    // RomFS, also when that RomFS is Documents/romfs.img
    NSString *sib = [(prog ? [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:prog] : NSBundle.mainBundle.resourcePath) stringByAppendingPathComponent:@"romfs_programs"];
    if ([fm fileExistsAtPath:sib]) setenv("DM_ROMFS_PROGRAMS", sib.fileSystemRepresentation, 0);
    setenv("DM_NVN_SHMAP", [dmdir stringByAppendingPathComponent:@"shader_map.tsv"].fileSystemRepresentation, 0);
    setenv("DM_MSL_DIR", msl.fileSystemRepresentation, 0);"""
    assert old_msl_set in text, "DM_MSL_DIR block not found in main.m"

    new_msl_set = """    setenv("DM_ROMFS", romfs.fileSystemRepresentation, 1);
    NSString *sib = [(prog ? [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:prog] : NSBundle.mainBundle.resourcePath) stringByAppendingPathComponent:@"romfs_programs"];
    if ([fm fileExistsAtPath:sib]) setenv("DM_ROMFS_PROGRAMS", sib.fileSystemRepresentation, 0);
    setenv("DM_NVN_SHMAP", [dmdir stringByAppendingPathComponent:@"shader_map.tsv"].fileSystemRepresentation, 1);
    NSString *shRoot = [doc stringByAppendingPathComponent:@"Shaders"];
    NSString *mslImg = [NSString stringWithFormat:@"b-%s.img", DMSH_CHAIN];
    NSString *mslDir = [NSString stringWithFormat:@"b-%s", DMSH_CHAIN];
    NSString *chosenMsl = nil;
    for (NSString *cand in @[[shRoot stringByAppendingPathComponent:@"msl"], shRoot, msl]) {
        if ([fm fileExistsAtPath:[cand stringByAppendingPathComponent:mslImg]] ||
            [fm fileExistsAtPath:[cand stringByAppendingPathComponent:mslDir]]) {
            chosenMsl = cand;
            break;
        }
    }
    if (!chosenMsl) return nil;
    fprintf(stderr, "boot: shaders %s\\n", chosenMsl.fileSystemRepresentation);
    setenv("DM_MSL_DIR", chosenMsl.fileSystemRepresentation, 1);"""
    text = text.replace(old_msl_set, new_msl_set, 1)

    # 7. Add C helpers + Guard #3 inside front_ios_boot()
    old_boot_fn = """void front_ios_boot(void) {   // Called by front_ios.m once the window and Metal view exist
    static int once; if (once++ || !g_boot_ok) return;"""
    assert old_boot_fn in text, "front_ios_boot not found in main.m"

    helpers_and_guard = """const char *front_ios_romfs_marker(void) { return DM_GAME_ROMFS_MARKER; }
const char *front_ios_expected_msl_chain(void) { return DMSH_CHAIN; }
int front_ios_romfs_image_valid(const char *path) {
    if (!path || !*path) return 0;
    return romfs_image_complete([NSString stringWithUTF8String:path]);
}
int front_ios_prepare_runtime(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *doc = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES)[0];
    NSString *res = NSBundle.mainBundle.resourcePath;
    NSString *dm = program_env();
    if (!dm) { g_boot_ok = 0; return 0; }
    aoc_locate();
    NSString *shPso = [[doc stringByAppendingPathComponent:@"Shaders"] stringByAppendingPathComponent:@"pso"];
    NSString *appPso = [res stringByAppendingPathComponent:@"pso"];
    if ([fm fileExistsAtPath:[shPso stringByAppendingPathComponent:@"prebuilt.tsv"]]) {
        setenv("DM_PSO_BUNDLE", shPso.fileSystemRepresentation, 1);
    } else if ([fm fileExistsAtPath:[appPso stringByAppendingPathComponent:@"prebuilt.tsv"]]) {
        setenv("DM_PSO_BUNDLE", appPso.fileSystemRepresentation, 1);
    }
    if (!g_argv[0]) g_argv[0] = strdup("dmhost");
    if (g_argv[1]) free(g_argv[1]);
    g_argv[1] = strdup(dm.fileSystemRepresentation);
    g_argc = 2;
    g_boot_ok = 1;
    return 1;
}
void front_ios_boot(void) {   // Called by front_ios.m once the window and Metal view exist
    if (!dm_shader_cache_probe()) { _exit(0); }
    static int once; if (once++ || !g_boot_ok) return;"""
    text = text.replace(old_boot_fn, helpers_and_guard, 1)

    main_m.write_text(text, encoding="utf-8")
    print("[overlay] Patched main.m for external Documents/GameData + Documents/Shaders + Guard #3")


def patch_front_ios_m(front_m: Path):
    text = front_m.read_text(encoding="utf-8")

    # 1. Declare dm_shader_cache_probe
    decl_anchor = "void front_ios_boot(void);"
    assert decl_anchor in text, "front_ios_boot decl not found in front_ios.m"
    text = text.replace(
        decl_anchor,
        "void front_ios_boot(void);\nextern int dm_shader_cache_probe(void);\nint front_ios_prepare_runtime(void);",
        1,
    )

    # 2. In viewDidLoad: do NOT early-return with black hint when !front_ios_boot_ok()
    #    so the Launcher UI always appears and lets the user bind device & import resource pack.
    old_vdl = """    if (!front_ios_boot_ok()) {   // No game files: show a hint and do not start the host
        const char *why = front_ios_boot_message();
        [self showHint:why ? [NSString stringWithFormat:@"Game files unusable.\\n%s", why] : @"Game files not found.\\nPut the RomFS folder into this App's Documents as \\"romfs\\" (Files app), then restart."]; return;
    }"""
    assert old_vdl in text, "viewDidLoad boot check not found in front_ios.m"
    text = text.replace(old_vdl, "    // Slim shell: always continue into Launcher UI so user can bind device and import resources.", 1)

    # 3. Guard #3 at startGame entry (before creating Metal view / starting core engine)
    old_sg = """- (void)startGame {
    if (self.game) return;"""
    assert old_sg in text, "startGame not found in front_ios.m"
    new_sg = """- (void)startGame {
    if (self.game) return;
    if (!dm_shader_cache_probe()) { _exit(0); }
    if (!front_ios_boot_ok() && !front_ios_prepare_runtime()) { return; }"""
    text = text.replace(old_sg, new_sg, 1)

    # 4. In viewDidAppear: always present launcher regardless of front_ios_boot_ok()
    old_vda = """    if (!front_ios_boot_ok() && front_ios_boot_message() && !self.presentedViewController) {   // a slim build whose game file image is missing or another version (main.m)
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Game files" message:@(front_ios_boot_message()) preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:a animated:YES completion:nil];
    }
    if (self.launched || !front_ios_boot_ok()) return;"""
    assert old_vda in text, "viewDidAppear boot check not found in front_ios.m"
    text = text.replace(old_vda, "    if (self.launched) return;", 1)

    front_m.write_text(text, encoding="utf-8")
    print("[overlay] Patched front_ios.m for always-open Launcher + Guard #3 before Metal/engine start")


def patch_launcher_row_swift(row_swift: Path):
    text = row_swift.read_text(encoding="utf-8")
    text = text.replace('"Set at launch"', '"启动参数已固定"')
    text = text.replace('"Set by an env file"', '"已在 env.txt 中固定"')
    row_swift.write_text(text, encoding="utf-8")
    print("[overlay] Localized LauncherRow.swift fixed-setting notes")


def patch_project_yml(project_yml: Path, strip_mode: str = "dylib_compat"):
    text = project_yml.read_text(encoding="utf-8")

    # Replace DEBUG_INFORMATION_FORMAT: dwarf with Release build settings.
    # Disable Xcode's implicit Strip phase (DEPLOYMENT_POSTPROCESSING/STRIP_INSTALLED_PRODUCT/COPY_PHASE_STRIP = NO)
    # because Xcode strips exported C globals on MH_EXECUTE targets; instead build_ipa.sh runs
    # `xcrun strip -u -r -s exported_symbols.txt` (or `xcrun strip` for mode=all) right before ad-hoc codesign.
    old_dbg = "      DEBUG_INFORMATION_FORMAT: dwarf"
    assert old_dbg in text, "DEBUG_INFORMATION_FORMAT: dwarf not found in project.yml"

    if strip_mode == "all":
        strip_block = """      DEBUG_INFORMATION_FORMAT: dwarf-with-dsym
      DEPLOYMENT_POSTPROCESSING: NO
      STRIP_INSTALLED_PRODUCT: NO
      COPY_PHASE_STRIP: NO
      STRIP_SWIFT_SYMBOLS: YES
      DEAD_CODE_STRIPPING: YES
      SWIFT_COMPILATION_MODE: wholemodule
      SWIFT_OPTIMIZATION_LEVEL: -O
      OTHER_LDFLAGS: $(inherited) -lz"""
    else:
        strip_block = """      DEBUG_INFORMATION_FORMAT: dwarf-with-dsym
      DEPLOYMENT_POSTPROCESSING: NO
      STRIP_INSTALLED_PRODUCT: NO
      COPY_PHASE_STRIP: NO
      STRIP_SWIFT_SYMBOLS: YES
      DEAD_CODE_STRIPPING: YES
      SWIFT_COMPILATION_MODE: wholemodule
      SWIFT_OPTIMIZATION_LEVEL: -O
      OTHER_LDFLAGS: $(inherited) -lz -Wl,-u,_g_mod -Wl,-u,_g_nmod -Wl,-u,_dm_cheats_keys"""

    text = text.replace(old_dbg, strip_block, 1)
    project_yml.write_text(text, encoding="utf-8")
    print(f"[overlay] Updated project.yml with explicit post-link strip settings (mode={strip_mode}) + -lz")


def patch_stage_resources(stage_sh: Path):
    text = stage_sh.read_text(encoding="utf-8")
    # Allow DM_SLIM_SHELL=YES to skip copying romfs/msl/pso/aoc into .app bundle
    anchor = 'case "$APP" in /*.app) ;; *) die "Unexpected app resource destination: $APP";; esac'
    assert anchor in text, "anchor not found in stage_resources.sh"
    slim_guard = (
        anchor
        + '\nif [ "${DM_SLIM_SHELL:-NO}" = YES ]; then\n'
        + '    echo "Slim shell build: skipping RomFS / Shaders / PSO bundling (loaded from Documents/GameData & Documents/Shaders)"\n'
        + '    rm -rf "$APP/romfs" "$APP/romfs.img" "$APP/romfs.id" "$APP/msl" "$APP/pso" "$APP/aoc"\n'
        + '    exit 0\n'
        + 'fi'
    )
    text = text.replace(anchor, slim_guard, 1)
    stage_sh.write_text(text, encoding="utf-8")
    print("[overlay] Patched stage_resources.sh for DM_SLIM_SHELL=YES")


def patch_build_ipa_sh(build_sh: Path, strip_mode: str = "dylib_compat"):
    text = build_sh.read_text(encoding="utf-8")
    old_map = 'MAPS+=("$P/msl/$MSLDIR=$MSL_IOS/$MSLDIR" "$P=$APP")'
    assert old_map in text, "MSL map line not found in build_ipa.sh"
    new_map = (
        'if [ "${DM_SLIM_SHELL:-NO}" = YES ]; then\n'
        '  t "slim shell IPA: omitting msl/, pso/, romfs/, aoc/ (loaded at runtime from Documents/)"\n'
        '  MAPS=("$P=$APP")\n'
        'else\n'
        '  MAPS+=("$P/msl/$MSLDIR=$MSL_IOS/$MSLDIR" "$P=$APP")\n'
        'fi'
    )
    text = text.replace(old_map, new_map, 1)
    slim_old = 'else [ -n "$V" ] && lib_has "$MSL_IOS/b-$V" || die'
    slim_new = (
        'elif [ "${DM_SLIM_SHELL:-NO}" = YES ]; then t "slim shell: skipping NVN shader library / stamp checks (MSL comes from the external pack)"\n'
        'else [ -n "$V" ] && lib_has "$MSL_IOS/b-$V" || die'
    )
    assert slim_old in text, "NVN shader library check not found in build_ipa.sh"
    text = text.replace(slim_old, slim_new, 1)
    app_anchor = '[ -n "$APP" ] && [ -d "$APP" ] || die "no built app"; t "app: $APP"'
    assert app_anchor in text, "app check line not found in build_ipa.sh"
    app_strip = (
        app_anchor
        + '\nif [ "${DM_SLIM_SHELL:-NO}" = YES ]; then\n'
        + f'  SMODE=${{DM_STRIP_MODE:-{strip_mode}}}\n'
        + '  BEFORE_ALL=$(xcrun nm "$APP/DmIOS" 2>&1 | wc -l | tr -d " ")\n'
        + '  BEFORE_GLB=$(xcrun nm -gU "$APP/DmIOS" 2>&1 | wc -l | tr -d " ")\n'
        + '  t "slim shell: pre-strip DmIOS symbols: total=$BEFORE_ALL global_defined=$BEFORE_GLB"\n'
        + '  xcrun nm "$APP/DmIOS" | grep -E " (_g_mod|_g_nmod|_dm_cheats_keys)$" | while IFS= read -r ln; do t "  pre-strip: $ln"; done\n'
        + '  if [ "$SMODE" = all ]; then\n'
        + '    xcrun strip "$APP/DmIOS" || die "xcrun strip failed"\n'
        + '  else\n'
        + '    xcrun strip -u -r -s "$IOS_SOURCE/exported_symbols.txt" "$APP/DmIOS" || die "xcrun strip -u -r -s failed"\n'
        + '  fi\n'
        + '  AFTER_ALL=$(xcrun nm "$APP/DmIOS" 2>&1 | wc -l | tr -d " ")\n'
        + '  AFTER_GLB=$(xcrun nm -gU "$APP/DmIOS" 2>&1 | wc -l | tr -d " ")\n'
        + '  t "slim shell: post-strip DmIOS symbols (mode=$SMODE): total=$AFTER_ALL global_defined=$AFTER_GLB"\n'
        + '  xcrun nm -gU "$APP/DmIOS" | head -n 30 | while IFS= read -r ln; do t "  post-strip global: $ln"; done\n'
        + 'fi'
    )
    text = text.replace(app_anchor, app_strip, 1)
    build_sh.write_text(text, encoding="utf-8")
    print(f"[overlay] Patched build_ipa.sh for DM_SLIM_SHELL=YES (strip_mode={strip_mode})")


def apply_overlay(nxnative_dir: Path, k1_hex: str, k2_hex: str, strip_mode: str = "dylib_compat"):
    ios_dir = nxnative_dir / "dm" / "ios"
    src_dir = ios_dir / "Sources"

    # Copy overlay Swift/header sources
    for f in (OVERLAY_DIR / "Sources").iterdir():
        if f.is_file():
            shutil.copy2(f, src_dir / f.name)
            print(f"[overlay] Copied {f.name} -> {src_dir / f.name}")

    # Copy exported_symbols.txt to dm/ios/
    shutil.copy2(OVERLAY_DIR / "exported_symbols.txt", ios_dir / "exported_symbols.txt")

    # Inject XOR-masked public key bytes
    inject_xor_keys(src_dir / "ShaderCacheHelper.swift", k1_hex, k2_hex)

    # Patch upstream files
    patch_main_m(src_dir / "main.m")
    patch_front_ios_m(src_dir / "front_ios.m")
    patch_launcher_row_swift(src_dir / "LauncherRow.swift")
    patch_project_yml(ios_dir / "project.yml", strip_mode=strip_mode)
    patch_stage_resources(ios_dir / "tools" / "stage_resources.sh")
    patch_build_ipa_sh(ios_dir / "tools" / "build_ipa.sh", strip_mode=strip_mode)

    # Apply DMSH_CHAIN-preserving NVN 60fps stability & GPU DVFS backports
    import patch_nvn_perf
    patch_nvn_perf.apply_nvn_perf_patches(nxnative_dir)


def main():
    if len(sys.argv) < 2:
        sys.exit("Usage: patch_upstream.py <nxnative_dir> [dylib_compat|all]")
    nx_dir = Path(sys.argv[1]).resolve()
    strip_mode = sys.argv[2] if len(sys.argv) > 2 else os.environ.get("STRIP_MODE", "dylib_compat")
    k1_hex = os.environ.get("SHADER_K1", "")
    k2_hex = os.environ.get("SHADER_K2", "")
    if not k1_hex or not k2_hex:
        sys.exit("ERROR: SHADER_K1 and SHADER_K2 environment variables must be set (64 hex chars each, from tools/keygen.py)")
    apply_overlay(nx_dir, k1_hex, k2_hex, strip_mode=strip_mode)


if __name__ == "__main__":
    main()
