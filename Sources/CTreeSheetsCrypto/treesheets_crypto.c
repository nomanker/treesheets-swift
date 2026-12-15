#include "treesheets_crypto.h"
#include <string.h>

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
) {
    (void)password; (void)password_len;
    (void)salt; (void)salt_len;
    (void)memory_kib; (void)iterations; (void)parallelism;
    if (out_key && out_key_len > 0) {
        memset(out_key, 0, out_key_len);
    }
    return -1;
}

int ts_xchacha20_poly1305_encrypt(
    const uint8_t key[32],
    const uint8_t nonce[24],
    const uint8_t *aad,
    size_t aad_len,
    const uint8_t *plaintext,
    size_t plaintext_len,
    uint8_t *out_ciphertext,
    uint8_t out_tag[16]
) {
    (void)key; (void)nonce; (void)aad; (void)aad_len;
    (void)plaintext; (void)plaintext_len; (void)out_ciphertext; (void)out_tag;
    return -1;
}

int ts_xchacha20_poly1305_decrypt(
    const uint8_t key[32],
    const uint8_t nonce[24],
    const uint8_t *aad,
    size_t aad_len,
    const uint8_t *ciphertext,
    size_t ciphertext_len,
    const uint8_t tag[16],
    uint8_t *out_plaintext
) {
    (void)key; (void)nonce; (void)aad; (void)aad_len;
    (void)ciphertext; (void)ciphertext_len; (void)tag; (void)out_plaintext;
    return -1;
}
