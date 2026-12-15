#ifndef TREESHEETS_CRYPTO_H
#define TREESHEETS_CRYPTO_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Derives a 32-byte key using Argon2id (RFC 9106), matching @noble/hashes/argon2idAsync
/// Parameters:
///   password, password_len: UTF-8 password bytes
///   salt, salt_len: salt bytes (typically 16 bytes in CTS v30)
///   memory_kib: memory cost in KiB (m, e.g. 65536)
///   iterations: time cost / passes (t, e.g. 3)
///   parallelism: lanes (p, always 1 in CTS v30)
///   out_key: output buffer of out_key_len bytes (32 in CTS v30)
/// Returns 0 on success, non-zero on error.
int ts_argon2id(
    const uint8_t *password,
    size_t password_len,
    const uint8_t *salt,
    size_t salt_len,
    uint32_t memory_kib,
    uint32_t iterations,
    uint32_t parallelism,
    uint8_t *out_key,
    size_t out_key_len
);

/// XChaCha20-Poly1305 IETF AEAD encryption (24-byte nonce, 16-byte tag).
/// Writes `plaintext_len` bytes to `out_ciphertext` and 16-byte tag to `out_tag`.
/// Returns 0 on success.
int ts_xchacha20_poly1305_encrypt(
    const uint8_t key[32],
    const uint8_t nonce[24],
    const uint8_t *aad,
    size_t aad_len,
    const uint8_t *plaintext,
    size_t plaintext_len,
    uint8_t *out_ciphertext,
    uint8_t out_tag[16]
);

/// XChaCha20-Poly1305 IETF AEAD decryption (24-byte nonce, 16-byte tag).
/// Verifies `tag` in constant time and writes `ciphertext_len` bytes to `out_plaintext`.
/// Returns 0 on authentication success, -1 on authentication failure.
int ts_xchacha20_poly1305_decrypt(
    const uint8_t key[32],
    const uint8_t nonce[24],
    const uint8_t *aad,
    size_t aad_len,
    const uint8_t *ciphertext,
    size_t ciphertext_len,
    const uint8_t tag[16],
    uint8_t *out_plaintext
);

#ifdef __cplusplus
}
#endif

#endif /* TREESHEETS_CRYPTO_H */
