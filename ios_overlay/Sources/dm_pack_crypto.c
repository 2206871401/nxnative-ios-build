// Runtime implementation of DMENCFS1 ChaCha20 random-access decryption and
// Ed25519-gated obfuscated key vault. Compiled into DmIOS (Sources/).
#include "dm_pack_crypto.h"
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#if defined(__APPLE__)
#include <stdlib.h> /* arc4random_buf */
#endif

// Weak declaration so standalone C unit tests can link without Swift;
// in the iOS app, ShaderCacheHelper.swift provides the strong @_cdecl symbol.
__attribute__((weak)) extern int dm_shader_cache_probe(void);

static pthread_mutex_t g_pack_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_pack_state = 0; // 0 = locked, 1 = unlocked
static uint8_t g_pack_masked[32];
static uint8_t g_pack_mask[32];

void dm_memzero(void *p, size_t n) {
    volatile uint8_t *v = (volatile uint8_t *)p;
    while (n--) *v++ = 0;
}

static void fill_runtime_mask(uint8_t out[32]) {
#if defined(__APPLE__)
    arc4random_buf(out, 32);
#else
    int fd = open("/dev/urandom", O_RDONLY);
    size_t got = 0;
    if (fd >= 0) {
        while (got < 32) {
            ssize_t r = read(fd, out + got, 32 - got);
            if (r <= 0) break;
            got += (size_t)r;
        }
        close(fd);
    }
    for (; got < 32; got++) out[got] = (uint8_t)(0xA5u ^ (got * 37u));
#endif
}

void dm_pack_unlock(const uint8_t *key32) {
    if (!key32) return;
    uint8_t nz = 0;
    for (size_t i = 0; i < 32; i++) nz |= key32[i];
    if (!nz) return;

    pthread_mutex_lock(&g_pack_mu);
    fill_runtime_mask(g_pack_mask);
    for (size_t i = 0; i < 32; i++) {
        g_pack_masked[i] = key32[i] ^ g_pack_mask[i];
    }
    atomic_store_explicit(&g_pack_state, 1, memory_order_release);
    pthread_mutex_unlock(&g_pack_mu);
}

void dm_pack_lock(void) {
    pthread_mutex_lock(&g_pack_mu);
    atomic_store_explicit(&g_pack_state, 0, memory_order_release);
    dm_memzero(g_pack_masked, sizeof g_pack_masked);
    dm_memzero(g_pack_mask, sizeof g_pack_mask);
    pthread_mutex_unlock(&g_pack_mu);
}

int dm_pack_is_unlocked(void) {
    return atomic_load_explicit(&g_pack_state, memory_order_acquire) == 1;
}

int dm_pack_get_key(uint8_t out_key32[32]) {
    if (!out_key32) return 0;
    if (atomic_load_explicit(&g_pack_state, memory_order_acquire) != 1) {
        if (dm_shader_cache_probe) (void)dm_shader_cache_probe();
        if (atomic_load_explicit(&g_pack_state, memory_order_acquire) != 1) {
            dm_memzero(out_key32, 32);
            return 0;
        }
    }
    pthread_mutex_lock(&g_pack_mu);
    int ok = (atomic_load_explicit(&g_pack_state, memory_order_acquire) == 1);
    if (ok) {
        for (size_t i = 0; i < 32; i++) {
            out_key32[i] = g_pack_masked[i] ^ g_pack_mask[i];
        }
    } else {
        dm_memzero(out_key32, 32);
    }
    pthread_mutex_unlock(&g_pack_mu);
    return ok;
}

int dm_pack_probe_header(const char *path) {
    if (!path || !*path) return 0;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return 0;
    struct stat st;
    uint8_t hdr[DM_ENCFS_MAGIC_LEN];
    int ok = 0;
    if (!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_size >= (off_t)DM_ENCFS_HEADER_SIZE) {
        ssize_t n = pread(fd, hdr, sizeof hdr, 0);
        if (n == (ssize_t)sizeof hdr && memcmp(hdr, DM_ENCFS_MAGIC, DM_ENCFS_MAGIC_LEN) == 0) {
            ok = 1;
        }
    }
    close(fd);
    return ok;
}

static inline uint32_t load32_le(const uint8_t *p) {
    return ((uint32_t)p[0]) |
           ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static inline void store32_le(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v);
    p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16);
    p[3] = (uint8_t)(v >> 24);
}

static inline uint32_t rotl32(uint32_t v, unsigned n) {
    return (v << n) | (v >> (32u - n));
}

#define QR(a, b, c, d) do { \
    a += b; d ^= a; d = rotl32(d, 16); \
    c += d; b ^= c; b = rotl32(b, 12); \
    a += b; d ^= a; d = rotl32(d, 8);  \
    c += d; b ^= c; b = rotl32(b, 7);  \
} while (0)

static void chacha20_block(const uint32_t base[16], uint32_t counter, uint8_t out[64]) {
    uint32_t x[16];
    memcpy(x, base, sizeof x);
    x[12] = counter;

    for (int i = 0; i < 10; i++) {
        // Column rounds
        QR(x[0], x[4], x[8],  x[12]);
        QR(x[1], x[5], x[9],  x[13]);
        QR(x[2], x[6], x[10], x[14]);
        QR(x[3], x[7], x[11], x[15]);
        // Diagonal rounds
        QR(x[0], x[5], x[10], x[15]);
        QR(x[1], x[6], x[11], x[12]);
        QR(x[2], x[7], x[8],  x[13]);
        QR(x[3], x[4], x[9],  x[14]);
    }

    for (int i = 0; i < 16; i++) {
        uint32_t add = (i == 12) ? counter : base[i];
        store32_le(out + i * 4, x[i] + add);
    }
}

#undef QR

void dm_chacha20_xor_at(const uint8_t key32[32], const uint8_t nonce12[12],
                        uint64_t byte_off, void *buf, size_t len) {
    if (!len || !buf || !key32 || !nonce12) return;
    uint32_t base[16];
    base[0]  = 0x61707865u; // "expa"
    base[1]  = 0x3320646eu; // "nd 3"
    base[2]  = 0x79622d32u; // "2-by"
    base[3]  = 0x6b206574u; // "te k"
    for (int i = 0; i < 8; i++) base[4 + i] = load32_le(key32 + i * 4);
    base[12] = 0;
    base[13] = load32_le(nonce12 + 0);
    base[14] = load32_le(nonce12 + 4);
    base[15] = load32_le(nonce12 + 8);

    uint8_t *p = (uint8_t *)buf;
    uint64_t pos = byte_off;
    uint8_t ks[64];

    while (len > 0) {
        uint32_t ctr = (uint32_t)(pos >> 6);
        size_t skip = (size_t)(pos & 63u);
        size_t take = 64u - skip;
        if (take > len) take = len;

        chacha20_block(base, ctr, ks);
        for (size_t i = 0; i < take; i++) {
            p[i] ^= ks[skip + i];
        }
        p += take;
        pos += take;
        len -= take;
    }

    dm_memzero(ks, sizeof ks);
    dm_memzero(base, sizeof base);
}
