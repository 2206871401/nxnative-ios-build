// Custom encrypted RomFS / MSL image container (DMENCFS1) using RFC 8439 ChaCha20
// byte-exact random-access decryption + Ed25519-bound runtime key vault.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define DM_ENCFS_MAGIC       "DMENCFS1"
#define DM_ENCFS_MAGIC_LEN   8u
#define DM_ENCFS_NONCE_LEN   12u
#define DM_ENCFS_META_OFF    24u
#define DM_ENCFS_META_LEN    24u
#define DM_ENCFS_HEADER_SIZE 48u

#ifdef __cplusplus
extern "C" {
#endif

// Called by ShaderCacheHelper ONLY after Ed25519 signature verification passes.
// key32 = SHA256("dm.encfs.v1:" || pack_secret || ed25519_raw_pubkey).
void dm_pack_unlock(const uint8_t *key32);
void dm_pack_lock(void);
int dm_pack_is_unlocked(void);

// Copies the unlocked 32-byte key into out_key32. If not yet unlocked, invokes
// dm_shader_cache_probe() once so an already-bound device unlocks transparently.
// Returns 1 on success, 0 if unauthorized/locked.
int dm_pack_get_key(uint8_t out_key32[32]);

// Lightweight pre-auth check: returns 1 iff path begins with "DMENCFS1" and is >= 48 bytes.
int dm_pack_probe_header(const char *path);

// Volatile stack/buffer zeroing.
void dm_memzero(void *p, size_t n);

// RFC 8439 ChaCha20 random-access XOR stream at arbitrary byte offset (supports up to 256 GiB).
// Byte at stream position `byte_off` uses block_counter = (uint32_t)(byte_off >> 6)
// and offset_in_block = (size_t)(byte_off & 63u).
void dm_chacha20_xor_at(const uint8_t key32[32], const uint8_t nonce12[12],
                        uint64_t byte_off, void *buf, size_t len);

#ifdef __cplusplus
}
#endif
