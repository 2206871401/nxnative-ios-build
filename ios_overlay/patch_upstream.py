#!/usr/bin/env python3
"""Apply the Slim Shell + External Resource Pack + Ed25519 Offline Verification +
Save Import/Export + Symbol Stripping overlay onto an upstream seedds/nxnative checkout."""

import os
import re
import shutil
import sys
from pathlib import Path

OVERLAY_DIR = Path(__file__).resolve().parent


def inject_xor_keys(swift_path: Path, k1_hex: str, k2_hex: str, pk1_hex: str = "", pk2_hex: str = ""):
    k1 = bytes.fromhex(k1_hex.strip())
    k2 = bytes.fromhex(k2_hex.strip())
    if len(k1) != 32 or len(k2) != 32:
        raise ValueError(f"SHADER_K1 and SHADER_K2 must each be 64 hex chars (32 bytes); got {len(k1)} and {len(k2)}")
    if all((a ^ b) == 0 for a, b in zip(k1, k2)):
        raise ValueError("SHADER_K1 ^ SHADER_K2 must not be all zeros")
    pk1 = bytes.fromhex(pk1_hex.strip())
    pk2 = bytes.fromhex(pk2_hex.strip())
    if len(pk1) != 32 or len(pk2) != 32:
        raise ValueError(f"PACK_K1 and PACK_K2 must each be 64 hex chars (32 bytes); got {len(pk1)} and {len(pk2)}")
    if all((a ^ b) == 0 for a, b in zip(pk1, pk2)):
        raise ValueError("PACK_K1 ^ PACK_K2 must not be all zeros")

    k1_str = ", ".join(f"0x{b:02X}" for b in k1)
    k2_str = ", ".join(f"0x{b:02X}" for b in k2)
    p1_str = ", ".join(f"0x{b:02X}" for b in pk1)
    p2_str = ", ".join(f"0x{b:02X}" for b in pk2)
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
    text, n3 = re.subn(
        r"// __PACK_K1__\n\s*private static let p1: \[UInt8\] = \[[^\]]+\]",
        f"// __PACK_K1__\n    private static let p1: [UInt8] = [{p1_str}]",
        text,
        count=1,
    )
    text, n4 = re.subn(
        r"// __PACK_K2__\n\s*private static let p2: \[UInt8\] = \[[^\]]+\]",
        f"// __PACK_K2__\n    private static let p2: [UInt8] = [{p2_str}]",
        text,
        count=1,
    )
    if n1 != 1 or n2 != 1 or n3 != 1 or n4 != 1:
        raise RuntimeError(f"Failed to inject SHADER_K1/K2 or PACK_K1/K2 into ShaderCacheHelper.swift ({n1},{n2},{n3},{n4})")
    swift_path.write_text(text, encoding="utf-8")
    print("[overlay] Injected 32-byte XOR-masked Ed25519 pubkey + DMENCFS1 pack secret into ShaderCacheHelper.swift")


def patch_romfs_image_h(romfs_h: Path):
    text = romfs_h.read_text(encoding="utf-8")

    # 1. Include dm_pack_crypto.h and extend romfs_img struct with enc + nonce[12]
    old_struct = 'typedef struct { int fd; uint64_t n, damaged; img_ent *e; const char *names; } romfs_img;'
    assert old_struct in text, "romfs_img struct not found in romfs_image.h"
    new_struct = (
        '#include "dm_pack_crypto.h"\n'
        'typedef struct { int fd; uint64_t n, damaged; img_ent *e; const char *names; uint8_t enc; uint8_t nonce[12]; } romfs_img;'
    )
    text = text.replace(old_struct, new_struct, 1)

    # 2. Add romfs_image_read_dec right after romfs_image_read
    old_read_end = """        got += (size_t)n;
    }
    return 1;
}"""
    assert old_read_end in text, "romfs_image_read end not found in romfs_image.h"
    new_read_end = old_read_end + """
static int romfs_image_read_dec(const romfs_img *m, void *buf, size_t size, off_t off) {
    if (!m || !romfs_image_read(m->fd, buf, size, off)) return 0;
    if (m->enc && size > 0) {
        uint8_t k[32];
        if (!dm_pack_get_key(k)) { dm_memzero(buf, size); errno = EACCES; return 0; }
        dm_chacha20_xor_at(k, m->nonce, (uint64_t)off, buf, size);
        dm_memzero(k, sizeof k);
    }
    return 1;
}"""
    text = text.replace(old_read_end, new_read_end, 1)

    # 3. Replace romfs_image_open body with strict DMENCFS1 encrypted loader
    old_open = """static romfs_img *romfs_image_open(const char *path) {
    int fd = open(path, O_RDONLY); struct stat st; uint8_t h[32]; romfs_img *m = NULL; uint64_t ioff, isz, n;
    if (fd < 0) return NULL;
    if (fstat(fd, &st) || !romfs_image_read(fd, h, sizeof h, 0)) goto bad;
    errno = EINVAL;
    if (memcmp(h, "DMROMFS1", 8) || st.st_size < (off_t)sizeof h) goto bad;
    memcpy(&ioff, h + 8, 8); memcpy(&isz, h + 16, 8); memcpy(&n, h + 24, 8);
    if (!n || n > UINT32_MAX || ioff < sizeof h || ioff > (uint64_t)st.st_size || isz != (uint64_t)st.st_size - ioff || isz > SIZE_MAX || n > isz / sizeof(img_ent)) goto bad;
    if (!(m = calloc(1, sizeof *m))) goto bad;
    m->fd = fd;
    if (!(m->e = malloc((size_t)isz)) || !romfs_image_read(fd, m->e, (size_t)isz, (off_t)ioff)) goto bad;"""
    assert old_open in text, "romfs_image_open header block not found in romfs_image.h"

    new_open = """static romfs_img *romfs_image_open(const char *path) {
    int fd = open(path, O_RDONLY); struct stat st; uint8_t h[DM_ENCFS_HEADER_SIZE]; uint8_t key[32]; romfs_img *m = NULL; uint64_t ioff, isz, n; uint32_t flags = 0;
    memset(key, 0, sizeof key);
    if (fd < 0) return NULL;
    if (fstat(fd, &st) || st.st_size < (off_t)sizeof h || !romfs_image_read(fd, h, sizeof h, 0)) goto bad;
    errno = EINVAL;
    if (memcmp(h, DM_ENCFS_MAGIC, DM_ENCFS_MAGIC_LEN) != 0) goto bad;
    memcpy(&flags, h + 20, 4);
    if (flags != 0) goto bad;
    if (!dm_pack_get_key(key)) { errno = EACCES; goto bad; }
    uint8_t meta[DM_ENCFS_META_LEN];
    memcpy(meta, h + DM_ENCFS_META_OFF, sizeof meta);
    dm_chacha20_xor_at(key, h + 8, DM_ENCFS_META_OFF, meta, sizeof meta);
    memcpy(&ioff, meta + 0, 8); memcpy(&isz, meta + 8, 8); memcpy(&n, meta + 16, 8);
    dm_memzero(meta, sizeof meta);
    if (!n || n > UINT32_MAX || ioff < sizeof h || ioff > (uint64_t)st.st_size || isz != (uint64_t)st.st_size - ioff || isz > SIZE_MAX || n > isz / sizeof(img_ent)) goto bad;
    if (!(m = calloc(1, sizeof *m))) goto bad;
    m->fd = fd;
    m->enc = 1;
    memcpy(m->nonce, h + 8, DM_ENCFS_NONCE_LEN);
    if (!(m->e = malloc((size_t)isz)) || !romfs_image_read(fd, m->e, (size_t)isz, (off_t)ioff)) goto bad;
    dm_chacha20_xor_at(key, m->nonce, ioff, m->e, (size_t)isz);
    dm_memzero(key, sizeof key);"""
    text = text.replace(old_open, new_open, 1)

    old_bad = """bad: {
    int e = errno ? errno : EINVAL;"""
    assert old_bad in text, "bad label not found in romfs_image.h"
    new_bad = """bad: {
    dm_memzero(key, sizeof key);
    int e = errno ? errno : EINVAL;"""
    text = text.replace(old_bad, new_bad, 1)

    romfs_h.write_text(text, encoding="utf-8")
    print("[overlay] Patched romfs_image.h for strict DMENCFS1 ChaCha20 decryption")


def patch_hle_fs_c(hle_fs_c: Path):
    text = hle_fs_c.read_text(encoding="utf-8")

    # 1. Strict AOC .img only (disallow loose plaintext numeric folders)
    old_aoc_dir = """static int aoc_dir(char *dir, size_t n, int index) {
    const char *base = getenv("DM_AOC_DIR"); struct stat st;
    if (base && *base && snprintf(dir, n, "%s/%d.img", base, index) < (int)n && !stat(dir, &st) && S_ISREG(st.st_mode)) return 1;
    return base && *base && snprintf(dir, n, "%s/%d", base, index) < (int)n && !stat(dir, &st) && S_ISDIR(st.st_mode);
}"""
    assert old_aoc_dir in text, "aoc_dir not found in hle_fs.c"
    new_aoc_dir = """static int aoc_dir(char *dir, size_t n, int index) {
    const char *base = getenv("DM_AOC_DIR"); struct stat st;
    return base && *base && snprintf(dir, n, "%s/%d.img", base, index) < (int)n && !stat(dir, &st) && S_ISREG(st.st_mode);
}"""
    text = text.replace(old_aoc_dir, new_aoc_dir, 1)

    # 2. On-the-fly ChaCha20 decryption in h_fs_ReadFile for encrypted IMG_H handles
    old_read_setup = """    size_t got = 0; int reprep = 0, fd = (int)h; int64_t base = 0;
    if (IMG_H(h)) {   // an image entry: read the image's descriptor at the entry's offset, never past its end
        const img_ent *x = &g_mnt[IMG_M(h)].img->e[IMG_K(h)];
        fd = g_mnt[IMG_M(h)].img->fd; base = (int64_t)x->a;
        sz = off < 0 || (uint64_t)off >= x->b ? 0 : (size_t)(x->b - off) < sz ? (size_t)(x->b - off) : sz;
    }"""
    assert old_read_setup in text, "IMG_H block not found in h_fs_ReadFile"
    new_read_setup = """    size_t got = 0; int reprep = 0, fd = (int)h; int64_t base = 0;
    const romfs_img *rimg = NULL;
    if (IMG_H(h)) {   // an image entry: read the image's descriptor at the entry's offset, never past its end
        rimg = g_mnt[IMG_M(h)].img;
        const img_ent *x = &rimg->e[IMG_K(h)];
        fd = rimg->fd; base = (int64_t)x->a;
        sz = off < 0 || (uint64_t)off >= x->b ? 0 : (size_t)(x->b - off) < sz ? (size_t)(x->b - off) : sz;
    }"""
    text = text.replace(old_read_setup, new_read_setup, 1)

    old_read_done = """        if (r == 0) break;
        got += r;
    }
    *out = got;"""
    assert old_read_done in text, "ReadFile loop tail not found in hle_fs.c"
    new_read_done = """        if (r == 0) break;
        got += r;
    }
    if (rimg && rimg->enc && got > 0) {
        uint8_t k[32];
        if (!dm_pack_get_key(k)) { dm_memzero(buf, got); *out = 0; return RES_FAIL; }
        dm_chacha20_xor_at(k, rimg->nonce, (uint64_t)(base + off), buf, got);
        dm_memzero(k, sizeof k);
    }
    *out = got;"""
    text = text.replace(old_read_done, new_read_done, 1)

    # 3. Enforce strict encrypted .img on MountRom (reject loose romfs folder / overlay bypass)
    old_mount_rom = """    Result r = mount(name, envdir("DM_ROMFS", "romfs", b, sizeof b), 1);
    const char *overlay = getenv("DM_ROMFS_OVERLAY");
    if (r == RES_OK && overlay) {
        PATH_LOCK();
        for (int i = 0; i < g_nmnt; i++) if (mnt_named(&g_mnt[i], name)) {
            strlcpy(g_mnt[i].overlay, overlay, sizeof g_mnt[i].overlay); break;
        }
    }
    return r;"""
    assert old_mount_rom in text, "h_fs_MountRom body not found in hle_fs.c"
    new_mount_rom = """    const char *rp = envdir("DM_ROMFS", "romfs", b, sizeof b);
    struct stat rst;
    if (stat(rp, &rst) || !S_ISREG(rst.st_mode))
        die("encrypted DMENCFS1 romfs.img required (got %s)", rp);
    return mount(name, rp, 1);"""
    text = text.replace(old_mount_rom, new_mount_rom, 1)

    hle_fs_c.write_text(text, encoding="utf-8")
    print("[overlay] Patched hle_fs.c for on-the-fly DMENCFS1 ReadFile decryption + strict RomFS/AOC .img")


def patch_hle_misc_c(hle_misc_c: Path):
    text = hle_misc_c.read_text(encoding="utf-8")
    old_line = "if (ent->d_name[0] >= '1' && ent->d_name[0] <= '9' && (!*end || !strcmp(end, \".img\")) && i >= 1 && i <= 2000) seen[i] = 1;"
    assert old_line in text, "aoc_load entry check not found in hle_misc.c"
    new_line = "if (ent->d_name[0] >= '1' && ent->d_name[0] <= '9' && !strcmp(end, \".img\") && i >= 1 && i <= 2000) seen[i] = 1;"
    text = text.replace(old_line, new_line, 1)
    hle_misc_c.write_text(text, encoding="utf-8")
    print("[overlay] Patched hle_misc.c for strict AOC .img enumeration")


def patch_msl_image_h(msl_h: Path):
    text = msl_h.read_text(encoding="utf-8")
    old_map = """static int msl_image_map(const romfs_img *m, const img_ent *x, msl_map *out) {
    if (!x->b) { errno = EINVAL; return 0; }
    uint64_t delta = x->a % (uint64_t)getpagesize();"""
    assert old_map in text, "msl_image_map not found in msl_image.h"
    new_map = """static int msl_image_map(const romfs_img *m, const img_ent *x, msl_map *out) {
    if (!x->b) { errno = EINVAL; return 0; }
    if (m->enc) {
        void *p = mmap(NULL, (size_t)x->b, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) return 0;
        if (!romfs_image_read_dec(m, p, (size_t)x->b, (off_t)x->a)) {
            int e = errno ? errno : EIO;
            munmap(p, (size_t)x->b);
            errno = e;
            return 0;
        }
        out->base = p; out->base_len = (size_t)x->b; out->data = p; out->size = (size_t)x->b;
        return 1;
    }
    uint64_t delta = x->a % (uint64_t)getpagesize();"""
    text = text.replace(old_map, new_map, 1)
    msl_h.write_text(text, encoding="utf-8")
    print("[overlay] Patched msl_image.h for encrypted DMENCFS1 Metal shader mapping")


def patch_nvn_mtl_m(nvn_m: Path):
    text = nvn_m.read_text(encoding="utf-8")

    # 1. msl_data: strictly read through encrypted msl_image_file + romfs_image_read_dec
    old_msl_data = """static NSData *msl_data(NSString *path) {   // a file of the library, nil when it has none
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (d) return d;
    romfs_img *m; const img_ent *x = msl_image_file(path, &m);
    if (!x) {
        NSString *live = live_artifact(path.lastPathComponent);
        return live ? [NSData dataWithContentsOfFile:live] : nil;
    }
    NSMutableData *o = [NSMutableData dataWithLength:(NSUInteger)x->b];
    return romfs_image_read(m->fd, o.mutableBytes, (size_t)x->b, (off_t)x->a) ? o : nil;
}"""
    assert old_msl_data in text, "msl_data not found in nvn_mtl.m"
    new_msl_data = """static NSData *msl_data(NSString *path) {   // strict encrypted shader image reader
    romfs_img *m; const img_ent *x = msl_image_file(path, &m);
    if (!x) return nil;
    NSMutableData *o = [NSMutableData dataWithLength:(NSUInteger)x->b];
    return romfs_image_read_dec(m, o.mutableBytes, (size_t)x->b, (off_t)x->a) ? o : nil;
}"""
    text = text.replace(old_msl_data, new_msl_data, 1)

    # 2. shmap_read: check b-<chain>.img strictly
    old_msl_check = """    if (![NSFileManager.defaultManager fileExistsAtPath:g_msl_dir]) {
        NSString *image = [g_msl_dir stringByAppendingString:@".img"];
        if ([NSFileManager.defaultManager fileExistsAtPath:image]) MLOG("shader libraries: one file, %s", image.UTF8String);
        else MLOG("[RED] shader library %s (a folder or a .img file) does not exist: translation chain version %s of this source tree has not been built yet (dm/gfx/tools/dmsh_build.py)", g_msl_dir.UTF8String, DMSH_CHAIN);
    }"""
    assert old_msl_check in text, "shmap_read g_msl_dir check not found in nvn_mtl.m"
    new_msl_check = """    {
        NSString *image = [g_msl_dir stringByAppendingString:@".img"];
        if ([NSFileManager.defaultManager fileExistsAtPath:image]) MLOG("shader libraries: encrypted image %s", image.UTF8String);
        else MLOG("[RED] encrypted shader library %s does not exist (chain %s)", image.UTF8String, DMSH_CHAIN);
    }"""
    text = text.replace(old_msl_check, new_msl_check, 1)

    # 3. lib_from_file: strictly read through encrypted msl_image_file + msl_image_map
    old_lib_fn = """static id<MTLLibrary> lib_from_file(NSString *path, NSError **err) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY); struct stat st;
    if (fd < 0) {   // not in the folder: the library's image, whose one descriptor is shared, and only this file's pages are mapped
        int open_errno = errno; romfs_img *img; const img_ent *x = msl_image_file(path, &img); msl_map f;
        if (x && msl_image_map(img, x, &f)) return lib_from_map(f, err);
        NSString *live = !x ? live_artifact(path.lastPathComponent) : nil;
        if (live) {
            fd = open(live.fileSystemRepresentation, O_RDONLY);
            if (fd < 0) {
                NSString *sourcePath = [[live stringByDeletingPathExtension] stringByAppendingString:@".runtime.metal"];
                NSString *source = [NSString stringWithContentsOfFile:sourcePath encoding:NSUTF8StringEncoding error:nil];
                if (source) {
                    MTLCompileOptions *options = [MTLCompileOptions new];
                    options.languageVersion = MTLLanguageVersion4_0;
                    options.preserveInvariance = YES;
                    options.mathMode = MTLMathModeRelaxed;
                    plain_compile_begin();
                    NSError *error = nil;
                    id<MTLLibrary> lib = [g_dev newLibraryWithSource:source options:options error:&error];
                    return lib_tag(compile_done(lib, error, err), lib_digest(source.UTF8String, [source lengthOfBytesUsingEncoding:NSUTF8StringEncoding]));
                }
            }
        }
        else if (!x) errno = open_errno;
    }
    if (fd < 0 || fstat(fd, &st) || st.st_size <= 0) { if (fd >= 0) close(fd); if (err) *err = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"cannot open %@", path]}]; return nil; }
    size_t len = (size_t)st.st_size; void *m = mmap(NULL, len, PROT_READ, MAP_PRIVATE, fd, 0); int map_errno = errno; close(fd);
    if (m == MAP_FAILED) { if (err) *err = [NSError errorWithDomain:NSPOSIXErrorDomain code:map_errno userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"mmap failed %@", path]}]; return nil; }
    return lib_from_map((msl_map){.data = m, .size = len, .base = m, .base_len = len}, err);
}"""
    assert old_lib_fn in text, "lib_from_file anchor not found in nvn_mtl.m"
    new_lib_fn = """static id<MTLLibrary> lib_from_file(NSString *path, NSError **err) {
    romfs_img *img; const img_ent *x = msl_image_file(path, &img); msl_map f;
    if (x && msl_image_map(img, x, &f)) return lib_from_map(f, err);
    if (err) *err = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno ? errno : ENOENT userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"cannot open encrypted shader %@", path]}];
    return nil;
}"""
    text = text.replace(old_lib_fn, new_lib_fn, 1)

    # 4. msl_has: strictly check msl_image_file
    old_msl_has = "static int msl_has(NSString *path) { romfs_img *m; return !access(path.fileSystemRepresentation, F_OK) || msl_image_file(path, &m) != NULL; }"
    assert old_msl_has in text, "msl_has not found in nvn_mtl.m"
    new_msl_has = "static int msl_has(NSString *path) { romfs_img *m; return msl_image_file(path, &m) != NULL; }"
    text = text.replace(old_msl_has, new_msl_has, 1)

    nvn_m.write_text(text, encoding="utf-8")
    print("[overlay] Patched nvn_mtl.m for strict DMENCFS1 encrypted MSL shader loading")


def patch_main_m(main_m: Path):
    text = main_m.read_text(encoding="utf-8")

    # 1. Include dmsh_chain.h and dm_pack_crypto.h and declare dm_shader_cache_probe
    target_inc = '#include "player_env.h"'
    assert target_inc in text, "player_env.h include not found in main.m"
    text = text.replace(
        target_inc,
        '#include "player_env.h"\n#include "dmsh_chain.h"\n#include "dm_pack_crypto.h"\nextern int dm_shader_cache_probe(void);',
        1,
    )

    # 2. Strictly accept ONLY encrypted romfs.img in romfs_locate (no loose plaintext romfs/ fallback)
    old_romfs_locate = """    for (NSString *img in romfs_document_images(doc)) {
        if (!romfs_image_complete(img) || !romfs_identity_accepts(img)) continue;
        // A folder copy from before images is now dead weight of up to many GB (often cut off partway). Deleting its 300,000 files here took longer than iOS allows an app to start
        // (Tears of the Kingdom: killed on a black screen), so it is moved aside at once and deleted in the background, leftovers of an interrupted delete included
        NSString *old = [doc stringByAppendingPathComponent:@"romfs"], *tmp = NSTemporaryDirectory();
        if ([fm fileExistsAtPath:old] && [fm moveItemAtPath:old toPath:[tmp stringByAppendingPathComponent:[@"romfs-old-" stringByAppendingString:NSUUID.UUID.UUIDString]] error:nil])
            fprintf(stderr, "boot: Documents/romfs moved aside for deletion (Documents/%s replaces it)\\n", img.lastPathComponent.UTF8String);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
            NSFileManager *bfm = [NSFileManager new];
            for (NSString *n in [bfm contentsOfDirectoryAtPath:tmp error:nil]) if ([n hasPrefix:@"romfs-old-"]) [bfm removeItemAtPath:[tmp stringByAppendingPathComponent:n] error:nil];
        });
        return img;
    }
    NSString *bundledImage = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"romfs.img"];
    NSString *documentFolder = [doc stringByAppendingPathComponent:@"romfs"];
    if ([fm fileExistsAtPath:[documentFolder stringByAppendingPathComponent:@(DM_GAME_ROMFS_MARKER)]]) return documentFolder;
    if (romfs_image_complete(bundledImage)) return bundledImage;
    for (NSString *d in @[[doc stringByAppendingPathComponent:@"romfs"], [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"romfs"]])
        if ([fm fileExistsAtPath:[d stringByAppendingPathComponent:@(DM_GAME_ROMFS_MARKER)]]) return d;   // only a directory containing the game profile's romfs_marker path counts (Mario: System/Resource, the resource size table)
    return nil;"""
    assert old_romfs_locate in text, "romfs_locate body not found in main.m"
    new_romfs_locate = """    NSString *gd = [doc stringByAppendingPathComponent:@"GameData"];
    for (NSString *img in romfs_document_images(gd)) {
        if (romfs_image_complete(img) && romfs_identity_accepts(img)) return img;
    }
    for (NSString *img in romfs_document_images(doc)) {
        if (romfs_image_complete(img) && romfs_identity_accepts(img)) return img;
    }
    NSString *bundledImage = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"romfs.img"];
    if (romfs_image_complete(bundledImage)) return bundledImage;
    return nil;"""
    text = text.replace(old_romfs_locate, new_romfs_locate, 1)

    # 3. Enhance aoc_locate to search Documents/GameData/aoc first
    old_aoc = '    for (NSString *d in @[[doc stringByAppendingPathComponent:@"aoc"], [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"aoc"]]) {'
    assert old_aoc in text, "aoc_locate list not found in main.m"
    new_aoc = '    for (NSString *d in @[[[doc stringByAppendingPathComponent:@"GameData"] stringByAppendingPathComponent:@"aoc"], [doc stringByAppendingPathComponent:@"aoc"], [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"aoc"]]) {'
    text = text.replace(old_aoc, new_aoc, 1)

    # 4. Exclude GameData & Shaders from iCloud backup
    old_excl = '@[@"romfs", @"aoc", @"temp", @"save-backups"]'
    assert old_excl in text, "backup exclusion list not found in main.m"
    text = text.replace(old_excl, '@[@"GameData", @"Shaders", @"romfs", @"aoc", @"temp", @"save-backups"]', 1)

    # 5. Update boot_env(): run dm_shader_cache_probe() BEFORE front_ios_prepare_runtime()
    #    so an already-authorized device unlocks DMENCFS1 before romfs_image_open validates.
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
    int authed = dm_shader_cache_probe();
    int ready = authed ? front_ios_prepare_runtime() : 0;
    if (ready && authed) {
        dm_host_preload_start(g_argc, g_argv);
    } else if (!authed) {
        fprintf(stderr, "boot: awaiting device authorization before unlocking encrypted resource pack\\n");
    } else {
        romfs_identity_report(doc);
        fprintf(stderr, "boot: awaiting encrypted DMENCFS1 resource pack in Documents/GameData and Documents/Shaders\\n");
    }
    return ready;"""
    text = text.replace(old_boot_tail, new_boot_tail, 1)

    # 6. Update program_env() to strictly require encrypted b-<chain>.img (no loose b-<chain>/ folder)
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
    NSString *chosenMsl = nil;
    for (NSString *cand in @[[shRoot stringByAppendingPathComponent:@"msl"], shRoot, msl]) {
        NSString *candImg = [cand stringByAppendingPathComponent:mslImg];
        if ([fm fileExistsAtPath:candImg] && romfs_image_complete(candImg)) {
            chosenMsl = cand;
            break;
        }
    }
    if (!chosenMsl) return nil;
    fprintf(stderr, "boot: encrypted shaders %s\\n", chosenMsl.fileSystemRepresentation);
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
    if (dm_pack_is_unlocked() || dm_shader_cache_probe()) {
        return romfs_image_complete([NSString stringWithUTF8String:path]) ? 1 : 0;
    }
    return dm_pack_probe_header(path) ? 2 : 0;
}
int front_ios_msl_image_valid(const char *path) {
    if (!path || !*path) return 0;
    if (dm_pack_is_unlocked() || dm_shader_cache_probe()) {
        return romfs_image_complete([NSString stringWithUTF8String:path]) ? 1 : 0;
    }
    return dm_pack_probe_header(path) ? 2 : 0;
}
int front_ios_prepare_runtime(void) {
    if (!dm_shader_cache_probe()) { g_boot_ok = 0; return 0; }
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
    if (!dm_shader_cache_probe() || !dm_pack_is_unlocked()) { _exit(0); }
    static int once; if (once++ || !g_boot_ok) return;"""
    text = text.replace(old_boot_fn, helpers_and_guard, 1)

    main_m.write_text(text, encoding="utf-8")
    print("[overlay] Patched main.m for strict DMENCFS1 + Guard #3 before Metal/engine start")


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


def apply_overlay(
    nxnative_dir: Path,
    k1_hex: str,
    k2_hex: str,
    pk1_hex: str = "",
    pk2_hex: str = "",
    strip_mode: str = "dylib_compat",
):
    ios_dir = nxnative_dir / "dm" / "ios"
    src_dir = ios_dir / "Sources"
    host_dir = nxnative_dir / "dm" / "host"
    nvn_dir = nxnative_dir / "dm" / "gfx" / "nvn"

    # Copy shared DMENCFS1 ChaCha20 header into dm/host (on include path for host, nvn, and iOS Sources)
    shutil.copy2(OVERLAY_DIR / "pack_crypto" / "dm_pack_crypto.h", host_dir / "dm_pack_crypto.h")
    print(f"[overlay] Copied dm_pack_crypto.h -> {host_dir / 'dm_pack_crypto.h'}")

    # Copy overlay Swift/C/header sources (includes dm_pack_crypto.c)
    for f in (OVERLAY_DIR / "Sources").iterdir():
        if f.is_file():
            shutil.copy2(f, src_dir / f.name)
            print(f"[overlay] Copied {f.name} -> {src_dir / f.name}")

    # Copy exported_symbols.txt to dm/ios/
    shutil.copy2(OVERLAY_DIR / "exported_symbols.txt", ios_dir / "exported_symbols.txt")

    # Inject XOR-masked Ed25519 public key + DMENCFS1 pack secret shares
    inject_xor_keys(src_dir / "ShaderCacheHelper.swift", k1_hex, k2_hex, pk1_hex, pk2_hex)

    # Patch upstream C/ObjC engine for strict DMENCFS1 ChaCha20 on-the-fly decryption
    patch_romfs_image_h(host_dir / "romfs_image.h")
    patch_hle_fs_c(host_dir / "hle_fs.c")
    patch_hle_misc_c(host_dir / "hle_misc.c")
    patch_msl_image_h(nvn_dir / "msl_image.h")
    patch_nvn_mtl_m(nvn_dir / "nvn_mtl.m")

    # Patch upstream iOS launcher/build files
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
    pk1_hex = os.environ.get("PACK_K1", "")
    pk2_hex = os.environ.get("PACK_K2", "")
    if not k1_hex or not k2_hex:
        sys.exit("ERROR: SHADER_K1 and SHADER_K2 environment variables must be set (64 hex chars each, from tools/keygen.py)")
    if not pk1_hex or not pk2_hex:
        sys.exit("ERROR: PACK_K1 and PACK_K2 environment variables must be set (64 hex chars each, from tools/keygen.py --pack-key)")
    apply_overlay(nx_dir, k1_hex, k2_hex, pk1_hex, pk2_hex, strip_mode=strip_mode)


if __name__ == "__main__":
    main()
