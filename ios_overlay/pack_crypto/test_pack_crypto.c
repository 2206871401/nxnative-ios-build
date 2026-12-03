// Standalone C unit test for DMENCFS1 ChaCha20 random-access decryption,
// patched romfs_image.h, and patched msl_image.h.
#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#include "dm_pack_crypto.h"
#include "romfs_image.h"
#include "msl_image.h"

int dm_shader_cache_probe(void) { return 0; }

static int parse_hex32(const char *hex, uint8_t out[32]) {
    if (!hex || strlen(hex) != 64) return 0;
    for (int i = 0; i < 32; i++) {
        unsigned v = 0;
        if (sscanf(hex + i * 2, "%2x", &v) != 1) return 0;
        out[i] = (uint8_t)v;
    }
    return 1;
}

static const img_ent *find_path(const romfs_img *m, const char *path) {
    uint64_t cur = 0;
    const char *p = path;
    while (*p == '/') p++;
    while (*p) {
        const char *slash = strchr(p, '/');
        size_t len = slash ? (size_t)(slash - p) : strlen(p);
        const img_ent *d = &m->e[cur];
        if (d->type != 0) return NULL;
        uint64_t lo = d->a, hi = d->a + d->b;
        int found = 0;
        while (lo < hi) {
            uint64_t mid = lo + (hi - lo) / 2;
            const img_ent *e = &m->e[mid];
            size_t clen = len < e->nlen ? len : e->nlen;
            int cmp = memcmp(p, m->names + e->name, clen);
            if (cmp == 0) cmp = (len < e->nlen) ? -1 : (len > e->nlen ? 1 : 0);
            if (cmp == 0) {
                cur = mid;
                found = 1;
                break;
            }
            if (cmp < 0) hi = mid;
            else lo = mid + 1;
        }
        if (!found) return NULL;
        if (!slash) return &m->e[cur];
        p = slash + 1;
        while (*p == '/') p++;
    }
    return &m->e[cur];
}

static void test_rfc8439_block_and_offsets(void) {
    uint8_t key[32];
    for (int i = 0; i < 32; i++) key[i] = (uint8_t)i;
    const uint8_t nonce[12] = {0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x4A, 0x00, 0x00, 0x00, 0x00};

    // RFC 8439 Section 2.3.2 block 1 (byte_off = 64) exact 64-byte keystream
    static const uint8_t expected_blk1[64] = {
        0x10, 0xf1, 0xe7, 0xe4, 0xd1, 0x3b, 0x59, 0x15,
        0x50, 0x0f, 0xdd, 0x1f, 0xa3, 0x20, 0x71, 0xc4,
        0xc7, 0xd1, 0xf4, 0xc7, 0x33, 0xc0, 0x68, 0x03,
        0x04, 0x22, 0xaa, 0x9a, 0xc3, 0xd4, 0x6c, 0x4e,
        0xd2, 0x82, 0x64, 0x46, 0x07, 0x9f, 0xaa, 0x09,
        0x14, 0xc2, 0xd7, 0x05, 0xd9, 0x8b, 0x02, 0xa2,
        0xb5, 0x12, 0x9c, 0xd1, 0xde, 0x16, 0x4e, 0xb9,
        0xcb, 0xd0, 0x83, 0xe8, 0xa2, 0x50, 0x3c, 0x4e,
    };

    uint8_t got[64];
    memset(got, 0, sizeof got);
    dm_chacha20_xor_at(key, nonce, 64, got, sizeof got);
    if (memcmp(got, expected_blk1, sizeof got) != 0) {
        fprintf(stderr, "FAIL: RFC 8439 block 1 mismatch!\n");
        exit(1);
    }

    // Verify arbitrary unaligned slices match full-buffer encryption
    const size_t total = 200000;
    uint8_t *plain = malloc(total);
    uint8_t *enc = malloc(total);
    assert(plain && enc);
    for (size_t i = 0; i < total; i++) plain[i] = (uint8_t)((i * 131u + 17u) & 0xFFu);
    memcpy(enc, plain, total);
    dm_chacha20_xor_at(key, nonce, 0, enc, total);

    const size_t offsets[] = {0, 1, 7, 63, 64, 65, 127, 128, 4095, 4096, 65537, 100000, 199990};
    const size_t lens[]    = {1, 63, 70, 2, 64, 130, 3, 19, 10, 4096, 333, 50000, 10};
    for (size_t t = 0; t < sizeof(offsets) / sizeof(offsets[0]); t++) {
        size_t o = offsets[t], l = lens[t];
        uint8_t *tmp = malloc(l);
        assert(tmp);
        memcpy(tmp, enc + o, l);
        dm_chacha20_xor_at(key, nonce, o, tmp, l);
        if (memcmp(tmp, plain + o, l) != 0) {
            fprintf(stderr, "FAIL: random-access decrypt mismatch at off=%zu len=%zu\n", o, l);
            exit(1);
        }
        free(tmp);
    }

    free(plain);
    free(enc);
    printf("[PASS] RFC 8439 ChaCha20 block vector + random-access unaligned offsets\n");
}

int main(int argc, char **argv) {
    if (argc < 7) {
        fprintf(stderr, "Usage: %s <enc.img> <plain.img> <tampered_hdr.img> <tampered_idx.img> <good_key_hex> <wrong_key_hex>\n", argv[0]);
        return 2;
    }
    const char *enc_path = argv[1];
    const char *plain_path = argv[2];
    const char *bad_hdr_path = argv[3];
    const char *bad_idx_path = argv[4];
    uint8_t good_key[32], wrong_key[32];
    assert(parse_hex32(argv[5], good_key));
    assert(parse_hex32(argv[6], wrong_key));

    test_rfc8439_block_and_offsets();

    // 1. Header probe works even while key is locked
    dm_pack_lock();
    assert(!dm_pack_is_unlocked());
    assert(dm_pack_probe_header(enc_path) == 1);
    assert(dm_pack_probe_header(plain_path) == 0);

    // 2. Locked key must reject open with EACCES
    errno = 0;
    assert(romfs_image_open(enc_path) == NULL);
    assert(errno == EACCES);
    printf("[PASS] Locked key rejects DMENCFS1 with EACCES while probe detects header\n");

    // 3. Wrong key (e.g. swapped Ed25519 pubkey) must reject with EINVAL
    dm_pack_unlock(wrong_key);
    assert(dm_pack_is_unlocked());
    errno = 0;
    assert(romfs_image_open(enc_path) == NULL);
    assert(errno == EINVAL);
    printf("[PASS] Wrong key / swapped Ed25519 pubkey rejects DMENCFS1 with EINVAL\n");

    // 4. Good key strictly rejects plaintext DMROMFS1 and tampered images
    dm_pack_unlock(good_key);
    errno = 0;
    assert(romfs_image_open(plain_path) == NULL);
    assert(errno == EINVAL);
    assert(romfs_image_open(bad_hdr_path) == NULL);
    assert(errno == EINVAL);
    assert(romfs_image_open(bad_idx_path) == NULL);
    assert(errno == EINVAL);
    printf("[PASS] Strict mode rejects plaintext DMROMFS1 and tampered header/index\n");

    // 5. Good key opens valid DMENCFS1 and decrypts files at full & unaligned offsets
    romfs_img *m = romfs_image_open(enc_path);
    assert(m != NULL && m->enc == 1);

    const img_ent *e_marker = find_path(m, "Pack/Bootup_Graphics.pack");
    assert(e_marker && e_marker->type == 1 && e_marker->b == 26);
    char marker_buf[32] = {0};
    assert(romfs_image_read_dec(m, marker_buf, (size_t)e_marker->b, (off_t)e_marker->a));
    assert(memcmp(marker_buf, "BOTW_BOOTUP_GRAPHICS_PACK!", 26) == 0);

    const img_ent *e_big = find_path(m, "Actor/large_stream.bin");
    assert(e_big && e_big->type == 1 && e_big->b == 131072);
    uint8_t *big = malloc((size_t)e_big->b);
    assert(big);
    assert(romfs_image_read_dec(m, big, (size_t)e_big->b, (off_t)e_big->a));
    for (size_t i = 0; i < (size_t)e_big->b; i++) {
        uint8_t want = (uint8_t)((i * 73u + 19u) & 0xFFu);
        if (big[i] != want) {
            fprintf(stderr, "FAIL: big file mismatch at %zu (got %02x want %02x)\n", i, big[i], want);
            return 1;
        }
    }

    // Unaligned partial slice reads (simulating h_fs_ReadFile random seeks)
    const size_t slice_offs[] = {0, 1, 17, 63, 64, 65, 4095, 4096, 65535, 130000};
    const size_t slice_lens[] = {1, 63, 129, 2, 64, 1000, 17, 8192, 500, 1072};
    for (size_t i = 0; i < sizeof(slice_offs) / sizeof(slice_offs[0]); i++) {
        uint8_t *part = malloc(slice_lens[i]);
        assert(part);
        assert(romfs_image_read_dec(m, part, slice_lens[i], (off_t)(e_big->a + slice_offs[i])));
        assert(memcmp(part, big + slice_offs[i], slice_lens[i]) == 0);
        free(part);
    }
    free(big);
    printf("[PASS] Full and unaligned random-access romfs_image_read_dec verified\n");

    // 6. Verify msl_image_map decrypts shader entry into anonymous mmap & cleans up
    const img_ent *e_sh = find_path(m, "01234567.metallib");
    assert(e_sh && e_sh->type == 1 && e_sh->b == 4111);
    msl_map sm;
    assert(msl_image_map(m, e_sh, &sm) == 1);
    assert(sm.size == 4111 && sm.data == sm.base && sm.base_len == 4111);
    assert(memcmp(sm.data, "MTLB", 4) == 0);
    for (size_t i = 4; i < sm.size; i++) {
        uint8_t want = (uint8_t)((i * 29u + 7u) & 0xFFu);
        if (((const uint8_t *)sm.data)[i] != want) {
            fprintf(stderr, "FAIL: msl_image_map byte mismatch at %zu\n", i);
            return 1;
        }
    }
    assert(munmap(sm.base, sm.base_len) == 0);
    printf("[PASS] msl_image_map encrypted anonymous mmap decrypt & munmap verified\n");

    // 7. Locking key zeroes buffer and refuses further reads on open image
    dm_pack_lock();
    uint8_t scrub[32];
    memset(scrub, 0xCC, sizeof scrub);
    errno = 0;
    assert(romfs_image_read_dec(m, scrub, 26, (off_t)e_marker->a) == 0);
    assert(errno == EACCES);
    for (int i = 0; i < 26; i++) assert(scrub[i] == 0);
    romfs_image_close(m);
    printf("[PASS] Re-locking vault fails subsequent reads with EACCES and scrubs output buffer\n");

    return 0;
}
