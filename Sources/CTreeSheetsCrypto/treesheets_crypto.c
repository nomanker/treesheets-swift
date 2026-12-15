#include "treesheets_crypto.h"
#include <stdlib.h>
#include <string.h>

/* =========================================================================
 * Endianness & Bit Manipulation Helpers
 * ========================================================================= */

static inline uint32_t load32_le(const uint8_t *src) {
    return ((uint32_t)src[0])
         | ((uint32_t)src[1] << 8)
         | ((uint32_t)src[2] << 16)
         | ((uint32_t)src[3] << 24);
}

static inline uint64_t load64_le(const uint8_t *src) {
    return ((uint64_t)src[0])
         | ((uint64_t)src[1] << 8)
         | ((uint64_t)src[2] << 16)
         | ((uint64_t)src[3] << 24)
         | ((uint64_t)src[4] << 32)
         | ((uint64_t)src[5] << 40)
         | ((uint64_t)src[6] << 48)
         | ((uint64_t)src[7] << 56);
}

static inline void store32_le(uint8_t *dst, uint32_t w) {
    dst[0] = (uint8_t)(w);
    dst[1] = (uint8_t)(w >> 8);
    dst[2] = (uint8_t)(w >> 16);
    dst[3] = (uint8_t)(w >> 24);
}

static inline void store64_le(uint8_t *dst, uint64_t w) {
    dst[0] = (uint8_t)(w);
    dst[1] = (uint8_t)(w >> 8);
    dst[2] = (uint8_t)(w >> 16);
    dst[3] = (uint8_t)(w >> 24);
    dst[4] = (uint8_t)(w >> 32);
    dst[5] = (uint8_t)(w >> 40);
    dst[6] = (uint8_t)(w >> 48);
    dst[7] = (uint8_t)(w >> 56);
}

static inline uint32_t rotl32(uint32_t x, unsigned int n) {
    return (x << n) | (x >> (32U - n));
}

static inline uint64_t rotr64(uint64_t x, unsigned int n) {
    return (x >> n) | (x << (64U - n));
}

static void secure_zero(void *ptr, size_t len) {
    if (!ptr || len == 0) return;
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    while (len--) {
        *p++ = 0;
    }
}

/* =========================================================================
 * BLAKE2b (RFC 7693)
 * ========================================================================= */

static const uint64_t BLAKE2B_IV[8] = {
    0x6a09e667f3bcc908ULL, 0xbb67ae8584caa73bULL,
    0x3c6ef372fe94f82bULL, 0xa54ff53a5f1d36f1ULL,
    0x510e527fade682d1ULL, 0x9b05688c2b3e6c1fULL,
    0x1f83d9abfb41bd6bULL, 0x5be0cd19137e2179ULL
};

static const uint8_t BLAKE2B_SIGMA[12][16] = {
    {  0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15 },
    { 14, 10,  4,  8,  9, 15, 13,  6,  1, 12,  0,  2, 11,  7,  5,  3 },
    { 11,  8, 12,  0,  5,  2, 15, 13, 10, 14,  3,  6,  7,  1,  9,  4 },
    {  7,  9,  3,  1, 13, 12, 11, 14,  2,  6,  5, 10,  4,  0, 15,  8 },
    {  9,  0,  5,  7,  2,  4, 10, 15, 14,  1, 11, 12,  6,  8,  3, 13 },
    {  2, 12,  6, 10,  0, 11,  8,  3,  4, 13,  7,  5, 15, 14,  1,  9 },
    { 12,  5,  1, 15, 14, 13,  4, 10,  0,  7,  6,  3,  9,  2,  8, 11 },
    { 13, 11,  7, 14, 12,  1,  3,  9,  5,  0, 15,  4,  8,  6,  2, 10 },
    {  6, 15, 14,  9, 11,  3,  0,  8, 12,  2, 13,  7,  1,  4, 10,  5 },
    { 10,  2,  8,  4,  7,  6,  1,  5, 15, 11,  9, 14,  3, 12, 13,  0 },
    {  0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15 },
    { 14, 10,  4,  8,  9, 15, 13,  6,  1, 12,  0,  2, 11,  7,  5,  3 }
};

typedef struct {
    uint64_t h[8];
    uint64_t t[2];
    uint8_t buf[128];
    size_t buflen;
    size_t outlen;
} blake2b_ctx;

#define BLAKE2B_G(v, a, b, c, d, x, y) do { \
    (v)[a] = (v)[a] + (v)[b] + (x);         \
    (v)[d] = rotr64((v)[d] ^ (v)[a], 32);   \
    (v)[c] = (v)[c] + (v)[d];               \
    (v)[b] = rotr64((v)[b] ^ (v)[c], 24);   \
    (v)[a] = (v)[a] + (v)[b] + (y);         \
    (v)[d] = rotr64((v)[d] ^ (v)[a], 16);   \
    (v)[c] = (v)[c] + (v)[d];               \
    (v)[b] = rotr64((v)[b] ^ (v)[c], 63);   \
} while (0)

static void blake2b_increment_counter(blake2b_ctx *ctx, uint64_t inc) {
    ctx->t[0] += inc;
    if (ctx->t[0] < inc) {
        ctx->t[1] += 1;
    }
}

static void blake2b_compress(blake2b_ctx *ctx, int is_last) {
    uint64_t m[16];
    uint64_t v[16];

    for (size_t i = 0; i < 16; i++) {
        m[i] = load64_le(ctx->buf + i * 8);
    }
    for (size_t i = 0; i < 8; i++) {
        v[i] = ctx->h[i];
        v[i + 8] = BLAKE2B_IV[i];
    }

    v[12] ^= ctx->t[0];
    v[13] ^= ctx->t[1];
    if (is_last) {
        v[14] = ~v[14];
    }

    for (size_t r = 0; r < 12; r++) {
        const uint8_t *s = BLAKE2B_SIGMA[r];
        BLAKE2B_G(v, 0, 4,  8, 12, m[s[ 0]], m[s[ 1]]);
        BLAKE2B_G(v, 1, 5,  9, 13, m[s[ 2]], m[s[ 3]]);
        BLAKE2B_G(v, 2, 6, 10, 14, m[s[ 4]], m[s[ 5]]);
        BLAKE2B_G(v, 3, 7, 11, 15, m[s[ 6]], m[s[ 7]]);
        BLAKE2B_G(v, 0, 5, 10, 15, m[s[ 8]], m[s[ 9]]);
        BLAKE2B_G(v, 1, 6, 11, 12, m[s[10]], m[s[11]]);
        BLAKE2B_G(v, 2, 7,  8, 13, m[s[12]], m[s[13]]);
        BLAKE2B_G(v, 3, 4,  9, 14, m[s[14]], m[s[15]]);
    }

    for (size_t i = 0; i < 8; i++) {
        ctx->h[i] ^= v[i] ^ v[i + 8];
    }

    secure_zero(m, sizeof(m));
    secure_zero(v, sizeof(v));
}

static void blake2b_init(blake2b_ctx *ctx, size_t outlen) {
    memset(ctx, 0, sizeof(*ctx));
    for (size_t i = 0; i < 8; i++) {
        ctx->h[i] = BLAKE2B_IV[i];
    }
    ctx->h[0] ^= 0x01010000ULL ^ (uint64_t)outlen;
    ctx->outlen = outlen;
}

static void blake2b_update(blake2b_ctx *ctx, const uint8_t *in, size_t inlen) {
    if (inlen == 0) return;
    while (inlen > 0) {
        if (ctx->buflen == 128) {
            blake2b_increment_counter(ctx, 128);
            blake2b_compress(ctx, 0);
            ctx->buflen = 0;
        }
        size_t left = 128 - ctx->buflen;
        size_t fill = (inlen < left) ? inlen : left;
        memcpy(ctx->buf + ctx->buflen, in, fill);
        ctx->buflen += fill;
        in += fill;
        inlen -= fill;
    }
}

static void blake2b_update_u32(blake2b_ctx *ctx, uint32_t val) {
    uint8_t le[4];
    store32_le(le, val);
    blake2b_update(ctx, le, 4);
}

static void blake2b_final(blake2b_ctx *ctx, uint8_t *out) {
    uint8_t digest[64];
    blake2b_increment_counter(ctx, (uint64_t)ctx->buflen);
    if (ctx->buflen < 128) {
        memset(ctx->buf + ctx->buflen, 0, 128 - ctx->buflen);
    }
    blake2b_compress(ctx, 1);
    for (size_t i = 0; i < 8; i++) {
        store64_le(digest + i * 8, ctx->h[i]);
    }
    memcpy(out, digest, ctx->outlen);
    secure_zero(digest, sizeof(digest));
    secure_zero(ctx, sizeof(*ctx));
}

/* =========================================================================
 * Argon2id v1.3 (RFC 9106)
 * ========================================================================= */

#define ARGON2_SYNC_POINTS 4U
#define ARGON2_VERSION_13  0x13U
#define ARGON2_TYPE_ID     2U

typedef struct {
    uint64_t v[128];
} argon2_block;

static void argon2_hp(uint8_t *out, size_t out_len, const uint8_t *in, size_t in_len) {
    blake2b_ctx bctx;
    if (out_len <= 64) {
        blake2b_init(&bctx, out_len);
        blake2b_update_u32(&bctx, (uint32_t)out_len);
        blake2b_update(&bctx, in, in_len);
        blake2b_final(&bctx, out);
        return;
    }

    uint8_t V[64];
    blake2b_init(&bctx, 64);
    blake2b_update_u32(&bctx, (uint32_t)out_len);
    blake2b_update(&bctx, in, in_len);
    blake2b_final(&bctx, V);

    memcpy(out, V, 32);
    size_t pos = 32;

    while (out_len - pos > 64) {
        blake2b_init(&bctx, 64);
        blake2b_update(&bctx, V, 64);
        blake2b_final(&bctx, V);
        memcpy(out + pos, V, 32);
        pos += 32;
    }

    size_t rem = out_len - pos;
    blake2b_init(&bctx, rem);
    blake2b_update(&bctx, V, 64);
    blake2b_final(&bctx, out + pos);
    secure_zero(V, sizeof(V));
}

static void argon2_load_block(argon2_block *dst, const uint8_t bytes[1024]) {
    for (size_t i = 0; i < 128; i++) {
        dst->v[i] = load64_le(bytes + i * 8);
    }
}

static void argon2_store_block(uint8_t bytes[1024], const argon2_block *src) {
    for (size_t i = 0; i < 128; i++) {
        store64_le(bytes + i * 8, src->v[i]);
    }
}

static inline uint64_t argon2_blamka(uint64_t x, uint64_t y) {
    const uint64_t mask = 0xffffffffULL;
    const uint64_t xy = (x & mask) * (y & mask);
    return x + y + 2ULL * xy;
}

#define ARGON2_GB(a, b, c, d) do {                        \
    (a) = argon2_blamka((a), (b));                        \
    (d) = rotr64((d) ^ (a), 32);                          \
    (c) = argon2_blamka((c), (d));                        \
    (b) = rotr64((b) ^ (c), 24);                          \
    (a) = argon2_blamka((a), (b));                        \
    (d) = rotr64((d) ^ (a), 16);                          \
    (c) = argon2_blamka((c), (d));                        \
    (b) = rotr64((b) ^ (c), 63);                          \
} while (0)

#define ARGON2_PERMUTE(v0, v1, v2, v3, v4, v5, v6, v7,    \
                       v8, v9, v10, v11, v12, v13, v14, v15) do { \
    ARGON2_GB(v0, v4, v8,  v12);                          \
    ARGON2_GB(v1, v5, v9,  v13);                          \
    ARGON2_GB(v2, v6, v10, v14);                          \
    ARGON2_GB(v3, v7, v11, v15);                          \
    ARGON2_GB(v0, v5, v10, v15);                          \
    ARGON2_GB(v1, v6, v11, v12);                          \
    ARGON2_GB(v2, v7, v8,  v13);                          \
    ARGON2_GB(v3, v4, v9,  v14);                          \
} while (0)

static void argon2_fill_block(
    const argon2_block *prev_block,
    const argon2_block *ref_block,
    argon2_block *next_block,
    int with_xor
) {
    argon2_block blockR;
    argon2_block blockQ;

    for (size_t i = 0; i < 128; i++) {
        uint64_t r = prev_block->v[i] ^ ref_block->v[i];
        blockR.v[i] = r;
        blockQ.v[i] = r;
    }

    /* Apply P row-wise across 8 rows of 16 uint64 words */
    for (size_t i = 0; i < 8; i++) {
        uint64_t *q = &blockQ.v[i * 16];
        ARGON2_PERMUTE(
            q[0], q[1], q[2],  q[3],  q[4],  q[5],  q[6],  q[7],
            q[8], q[9], q[10], q[11], q[12], q[13], q[14], q[15]
        );
    }

    /* Apply P column-wise across 8 columns of 2x8 uint64 words */
    for (size_t i = 0; i < 8; i++) {
        size_t c = i * 2;
        uint64_t *q = blockQ.v;
        ARGON2_PERMUTE(
            q[c +   0], q[c +   1], q[c +  16], q[c +  17],
            q[c +  32], q[c +  33], q[c +  48], q[c +  49],
            q[c +  64], q[c +  65], q[c +  80], q[c +  81],
            q[c +  96], q[c +  97], q[c + 112], q[c + 113]
        );
    }

    if (with_xor) {
        for (size_t i = 0; i < 128; i++) {
            next_block->v[i] ^= blockR.v[i] ^ blockQ.v[i];
        }
    } else {
        for (size_t i = 0; i < 128; i++) {
            next_block->v[i] = blockR.v[i] ^ blockQ.v[i];
        }
    }
}

static void argon2_next_addresses(
    argon2_block *address_block,
    argon2_block *input_block,
    const argon2_block *zero_block
) {
    input_block->v[6] += 1;
    argon2_fill_block(zero_block, input_block, address_block, 0);
    argon2_fill_block(zero_block, address_block, address_block, 0);
}

static uint32_t argon2_index_alpha(
    uint32_t pass,
    uint32_t slice,
    uint32_t lane_length,
    uint32_t segment_length,
    uint32_t index,
    uint32_t pseudo_rand,
    int same_lane
) {
    uint32_t reference_area_size;
    if (pass == 0) {
        if (slice == 0) {
            reference_area_size = index - 1;
        } else if (same_lane) {
            reference_area_size = slice * segment_length + index - 1;
        } else {
            reference_area_size = slice * segment_length - (index == 0 ? 1U : 0U);
        }
    } else {
        if (same_lane) {
            reference_area_size = lane_length - segment_length + index - 1;
        } else {
            reference_area_size = lane_length - segment_length - (index == 0 ? 1U : 0U);
        }
    }

    uint64_t relative_position = pseudo_rand;
    relative_position = (relative_position * relative_position) >> 32;
    relative_position = (uint64_t)reference_area_size - 1ULL
        - (((uint64_t)reference_area_size * relative_position) >> 32);

    uint32_t start_position = 0;
    if (pass != 0) {
        start_position = (slice == ARGON2_SYNC_POINTS - 1U) ? 0U : (slice + 1U) * segment_length;
    }

    return (uint32_t)(((uint64_t)start_position + relative_position) % (uint64_t)lane_length);
}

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
    if (!out_key || out_key_len < 4 || out_key_len > UINT32_MAX) {
        return -1;
    }
    if (password_len > 0 && !password) {
        return -1;
    }
    if (password_len > UINT32_MAX) {
        return -1;
    }
    if (!salt || salt_len < 8 || salt_len > UINT32_MAX) {
        return -1;
    }
    if (parallelism < 1 || parallelism >= (1U << 24)) {
        return -1;
    }
    if (iterations < 1) {
        return -1;
    }
    if (memory_kib < 8U * parallelism || memory_kib > (1U << 21)) {
        return -1;
    }

    uint32_t segment_length = memory_kib / (parallelism * ARGON2_SYNC_POINTS);
    uint32_t lane_length = segment_length * ARGON2_SYNC_POINTS;
    uint32_t memory_blocks = lane_length * parallelism;

    argon2_block *B = (argon2_block *)calloc((size_t)memory_blocks, sizeof(argon2_block));
    if (!B) {
        return -1;
    }

    /* 1. Compute H_0 (64 bytes) + 8 bytes suffix space */
    uint8_t H0[72];
    blake2b_ctx bctx;
    blake2b_init(&bctx, 64);
    blake2b_update_u32(&bctx, parallelism);
    blake2b_update_u32(&bctx, (uint32_t)out_key_len);
    blake2b_update_u32(&bctx, memory_kib);
    blake2b_update_u32(&bctx, iterations);
    blake2b_update_u32(&bctx, ARGON2_VERSION_13);
    blake2b_update_u32(&bctx, ARGON2_TYPE_ID);
    blake2b_update_u32(&bctx, (uint32_t)password_len);
    if (password_len > 0) {
        blake2b_update(&bctx, password, password_len);
    }
    blake2b_update_u32(&bctx, (uint32_t)salt_len);
    blake2b_update(&bctx, salt, salt_len);
    blake2b_update_u32(&bctx, 0); /* secret len = 0 */
    blake2b_update_u32(&bctx, 0); /* associated data len = 0 */
    blake2b_final(&bctx, H0);

    /* 2. Initialize first two blocks of each lane */
    uint8_t block_bytes[1024];
    for (uint32_t l = 0; l < parallelism; l++) {
        store32_le(H0 + 64, 0);
        store32_le(H0 + 68, l);
        argon2_hp(block_bytes, 1024, H0, 72);
        argon2_load_block(&B[(size_t)l * lane_length + 0], block_bytes);

        store32_le(H0 + 64, 1);
        store32_le(H0 + 68, l);
        argon2_hp(block_bytes, 1024, H0, 72);
        argon2_load_block(&B[(size_t)l * lane_length + 1], block_bytes);
    }
    secure_zero(H0, sizeof(H0));

    /* 3. Fill segments across passes and slices */
    argon2_block zero_block;
    argon2_block input_block;
    argon2_block address_block;
    memset(&zero_block, 0, sizeof(zero_block));

    for (uint32_t r = 0; r < iterations; r++) {
        int with_xor = (r != 0);
        for (uint32_t s = 0; s < ARGON2_SYNC_POINTS; s++) {
            int data_independent = (r == 0 && s < 2U);
            for (uint32_t l = 0; l < parallelism; l++) {
                if (data_independent) {
                    memset(&input_block, 0, sizeof(input_block));
                    input_block.v[0] = r;
                    input_block.v[1] = l;
                    input_block.v[2] = s;
                    input_block.v[3] = memory_blocks;
                    input_block.v[4] = iterations;
                    input_block.v[5] = ARGON2_TYPE_ID;
                    input_block.v[6] = 0;
                }

                uint32_t start_index = 0;
                if (r == 0 && s == 0) {
                    start_index = 2;
                    if (data_independent) {
                        argon2_next_addresses(&address_block, &input_block, &zero_block);
                    }
                }

                size_t lane_base = (size_t)l * lane_length;
                size_t curr_offset = lane_base + (size_t)s * segment_length + start_index;

                for (uint32_t index = start_index; index < segment_length; index++, curr_offset++) {
                    size_t prev_offset = (curr_offset % lane_length != 0)
                        ? (curr_offset - 1)
                        : (curr_offset + lane_length - 1);

                    uint64_t pseudo_rand64;
                    if (data_independent) {
                        uint32_t i128 = index % 128U;
                        if (i128 == 0) {
                            argon2_next_addresses(&address_block, &input_block, &zero_block);
                        }
                        pseudo_rand64 = address_block.v[i128];
                    } else {
                        pseudo_rand64 = B[prev_offset].v[0];
                    }

                    uint32_t j1 = (uint32_t)(pseudo_rand64 & 0xffffffffULL);
                    uint32_t j2 = (uint32_t)(pseudo_rand64 >> 32);

                    uint32_t ref_lane = (r == 0 && s == 0) ? l : (j2 % parallelism);
                    uint32_t ref_index = argon2_index_alpha(
                        r,
                        s,
                        lane_length,
                        segment_length,
                        index,
                        j1,
                        ref_lane == l
                    );
                    size_t ref_offset = (size_t)ref_lane * lane_length + ref_index;

                    argon2_fill_block(&B[prev_offset], &B[ref_offset], &B[curr_offset], with_xor);
                }
            }
        }
    }

    /* 4. Finalize: XOR last column of all lanes and apply H'^out_key_len */
    argon2_block final_block = B[(size_t)lane_length - 1];
    for (uint32_t l = 1; l < parallelism; l++) {
        const argon2_block *last_in_lane = &B[(size_t)l * lane_length + lane_length - 1];
        for (size_t i = 0; i < 128; i++) {
            final_block.v[i] ^= last_in_lane->v[i];
        }
    }

    argon2_store_block(block_bytes, &final_block);
    argon2_hp(out_key, out_key_len, block_bytes, 1024);

    secure_zero(&final_block, sizeof(final_block));
    secure_zero(&input_block, sizeof(input_block));
    secure_zero(&address_block, sizeof(address_block));
    secure_zero(block_bytes, sizeof(block_bytes));
    secure_zero(B, (size_t)memory_blocks * sizeof(argon2_block));
    free(B);

    return 0;
}

/* =========================================================================
 * XChaCha20-Poly1305 AEAD (RFC 8439 + draft-irtf-cfrg-xchacha)
 * ========================================================================= */

#define CHACHA_QR(a, b, c, d) do {         \
    (a) += (b); (d) = rotl32((d) ^ (a), 16); \
    (c) += (d); (b) = rotl32((b) ^ (c), 12); \
    (a) += (b); (d) = rotl32((d) ^ (a),  8); \
    (c) += (d); (b) = rotl32((b) ^ (c),  7); \
} while (0)

static void chacha20_rounds(uint32_t x[16]) {
    for (int i = 0; i < 10; i++) {
        /* Column rounds */
        CHACHA_QR(x[0], x[4], x[ 8], x[12]);
        CHACHA_QR(x[1], x[5], x[ 9], x[13]);
        CHACHA_QR(x[2], x[6], x[10], x[14]);
        CHACHA_QR(x[3], x[7], x[11], x[15]);
        /* Diagonal rounds */
        CHACHA_QR(x[0], x[5], x[10], x[15]);
        CHACHA_QR(x[1], x[6], x[11], x[12]);
        CHACHA_QR(x[2], x[7], x[ 8], x[13]);
        CHACHA_QR(x[3], x[4], x[ 9], x[14]);
    }
}

static void hchacha20(const uint8_t key[32], const uint8_t nonce16[16], uint8_t subkey[32]) {
    uint32_t x[16];
    x[ 0] = 0x61707865U;
    x[ 1] = 0x3320646eU;
    x[ 2] = 0x79622d32U;
    x[ 3] = 0x6b206574U;
    for (int i = 0; i < 8; i++) {
        x[4 + i] = load32_le(key + i * 4);
    }
    for (int i = 0; i < 4; i++) {
        x[12 + i] = load32_le(nonce16 + i * 4);
    }

    chacha20_rounds(x);

    for (int i = 0; i < 4; i++) {
        store32_le(subkey + i * 4, x[i]);
    }
    for (int i = 0; i < 4; i++) {
        store32_le(subkey + 16 + i * 4, x[12 + i]);
    }
    secure_zero(x, sizeof(x));
}

static void chacha20_block(
    const uint8_t key[32],
    uint32_t counter,
    const uint8_t nonce12[12],
    uint8_t out_block[64]
) {
    uint32_t state[16];
    uint32_t x[16];

    state[ 0] = 0x61707865U;
    state[ 1] = 0x3320646eU;
    state[ 2] = 0x79622d32U;
    state[ 3] = 0x6b206574U;
    for (int i = 0; i < 8; i++) {
        state[4 + i] = load32_le(key + i * 4);
    }
    state[12] = counter;
    state[13] = load32_le(nonce12 + 0);
    state[14] = load32_le(nonce12 + 4);
    state[15] = load32_le(nonce12 + 8);

    memcpy(x, state, sizeof(state));
    chacha20_rounds(x);

    for (int i = 0; i < 16; i++) {
        store32_le(out_block + i * 4, x[i] + state[i]);
    }
    secure_zero(state, sizeof(state));
    secure_zero(x, sizeof(x));
}

static int chacha20_xor_stream(
    const uint8_t key[32],
    uint32_t initial_counter,
    const uint8_t nonce12[12],
    const uint8_t *in,
    uint8_t *out,
    size_t len
) {
    uint8_t block[64];
    uint32_t counter = initial_counter;
    size_t pos = 0;

    while (pos < len) {
        if (counter == UINT32_MAX) {
            secure_zero(block, sizeof(block));
            return -1;
        }
        chacha20_block(key, counter, nonce12, block);
        counter++;

        size_t take = (len - pos < 64) ? (len - pos) : 64;
        for (size_t i = 0; i < take; i++) {
            out[pos + i] = in[pos + i] ^ block[i];
        }
        pos += take;
    }

    secure_zero(block, sizeof(block));
    return 0;
}

/* Poly1305 (RFC 8439 §2.5) using 5 x 26-bit limbs */
typedef struct {
    uint32_t r[5];
    uint32_t h[5];
    uint32_t pad[4];
    uint8_t buf[16];
    size_t leftover;
} poly1305_ctx;

static void poly1305_init(poly1305_ctx *ctx, const uint8_t key[32]) {
    uint8_t rb[16];
    memcpy(rb, key, 16);
    rb[ 3] &= 15U;
    rb[ 7] &= 15U;
    rb[11] &= 15U;
    rb[15] &= 15U;
    rb[ 4] &= 252U;
    rb[ 8] &= 252U;
    rb[12] &= 252U;

    uint64_t lo = load64_le(rb);
    uint64_t hi = load64_le(rb + 8);

    memset(ctx, 0, sizeof(*ctx));
    ctx->r[0] = (uint32_t)(lo & 0x3ffffffULL);
    ctx->r[1] = (uint32_t)((lo >> 26) & 0x3ffffffULL);
    ctx->r[2] = (uint32_t)(((lo >> 52) | (hi << 12)) & 0x3ffffffULL);
    ctx->r[3] = (uint32_t)((hi >> 14) & 0x3ffffffULL);
    ctx->r[4] = (uint32_t)(hi >> 40);

    for (int i = 0; i < 4; i++) {
        ctx->pad[i] = load32_le(key + 16 + i * 4);
    }
    secure_zero(rb, sizeof(rb));
}

static void poly1305_blocks(poly1305_ctx *ctx, const uint8_t *m, size_t bytes, uint32_t hibit) {
    uint32_t r0 = ctx->r[0];
    uint32_t r1 = ctx->r[1];
    uint32_t r2 = ctx->r[2];
    uint32_t r3 = ctx->r[3];
    uint32_t r4 = ctx->r[4];

    uint32_t s1 = r1 * 5U;
    uint32_t s2 = r2 * 5U;
    uint32_t s3 = r3 * 5U;
    uint32_t s4 = r4 * 5U;

    uint32_t h0 = ctx->h[0];
    uint32_t h1 = ctx->h[1];
    uint32_t h2 = ctx->h[2];
    uint32_t h3 = ctx->h[3];
    uint32_t h4 = ctx->h[4];

    while (bytes >= 16) {
        uint64_t lo = load64_le(m);
        uint64_t hi = load64_le(m + 8);

        h0 += (uint32_t)(lo & 0x3ffffffULL);
        h1 += (uint32_t)((lo >> 26) & 0x3ffffffULL);
        h2 += (uint32_t)(((lo >> 52) | (hi << 12)) & 0x3ffffffULL);
        h3 += (uint32_t)((hi >> 14) & 0x3ffffffULL);
        h4 += (uint32_t)(hi >> 40) + hibit;

        uint64_t d0 = (uint64_t)h0 * r0 + (uint64_t)h1 * s4 + (uint64_t)h2 * s3 + (uint64_t)h3 * s2 + (uint64_t)h4 * s1;
        uint64_t d1 = (uint64_t)h0 * r1 + (uint64_t)h1 * r0 + (uint64_t)h2 * s4 + (uint64_t)h3 * s3 + (uint64_t)h4 * s2;
        uint64_t d2 = (uint64_t)h0 * r2 + (uint64_t)h1 * r1 + (uint64_t)h2 * r0 + (uint64_t)h3 * s4 + (uint64_t)h4 * s3;
        uint64_t d3 = (uint64_t)h0 * r3 + (uint64_t)h1 * r2 + (uint64_t)h2 * r1 + (uint64_t)h3 * r0 + (uint64_t)h4 * s4;
        uint64_t d4 = (uint64_t)h0 * r4 + (uint64_t)h1 * r3 + (uint64_t)h2 * r2 + (uint64_t)h3 * r1 + (uint64_t)h4 * r0;

        uint32_t c;
        c = (uint32_t)(d0 >> 26); h0 = (uint32_t)d0 & 0x3ffffffU; d1 += c;
        c = (uint32_t)(d1 >> 26); h1 = (uint32_t)d1 & 0x3ffffffU; d2 += c;
        c = (uint32_t)(d2 >> 26); h2 = (uint32_t)d2 & 0x3ffffffU; d3 += c;
        c = (uint32_t)(d3 >> 26); h3 = (uint32_t)d3 & 0x3ffffffU; d4 += c;
        c = (uint32_t)(d4 >> 26); h4 = (uint32_t)d4 & 0x3ffffffU; h0 += c * 5U;
        c = h0 >> 26; h0 &= 0x3ffffffU; h1 += c;

        m += 16;
        bytes -= 16;
    }

    ctx->h[0] = h0;
    ctx->h[1] = h1;
    ctx->h[2] = h2;
    ctx->h[3] = h3;
    ctx->h[4] = h4;
}

static void poly1305_update(poly1305_ctx *ctx, const uint8_t *m, size_t bytes) {
    if (bytes == 0) return;

    if (ctx->leftover) {
        size_t want = 16 - ctx->leftover;
        if (want > bytes) want = bytes;
        memcpy(ctx->buf + ctx->leftover, m, want);
        bytes -= want;
        m += want;
        ctx->leftover += want;
        if (ctx->leftover < 16) return;
        poly1305_blocks(ctx, ctx->buf, 16, 1U << 24);
        ctx->leftover = 0;
    }

    if (bytes >= 16) {
        size_t want = bytes & ~(size_t)15;
        poly1305_blocks(ctx, m, want, 1U << 24);
        m += want;
        bytes -= want;
    }

    if (bytes > 0) {
        memcpy(ctx->buf, m, bytes);
        ctx->leftover = bytes;
    }
}

static void poly1305_update_padded16(poly1305_ctx *ctx, const uint8_t *m, size_t len) {
    static const uint8_t zeros16[16] = {0};
    if (len > 0) {
        poly1305_update(ctx, m, len);
        size_t rem = len % 16;
        if (rem != 0) {
            poly1305_update(ctx, zeros16, 16 - rem);
        }
    }
}

static void poly1305_final(poly1305_ctx *ctx, uint8_t mac[16]) {
    if (ctx->leftover) {
        size_t i = ctx->leftover;
        ctx->buf[i++] = 1;
        while (i < 16) {
            ctx->buf[i++] = 0;
        }
        poly1305_blocks(ctx, ctx->buf, 16, 0);
    }

    uint32_t h0 = ctx->h[0];
    uint32_t h1 = ctx->h[1];
    uint32_t h2 = ctx->h[2];
    uint32_t h3 = ctx->h[3];
    uint32_t h4 = ctx->h[4];

    uint32_t c;
    c = h1 >> 26; h1 &= 0x3ffffffU; h2 += c;
    c = h2 >> 26; h2 &= 0x3ffffffU; h3 += c;
    c = h3 >> 26; h3 &= 0x3ffffffU; h4 += c;
    c = h4 >> 26; h4 &= 0x3ffffffU; h0 += c * 5U;
    c = h0 >> 26; h0 &= 0x3ffffffU; h1 += c;

    uint32_t g0 = h0 + 5U; c = g0 >> 26; g0 &= 0x3ffffffU;
    uint32_t g1 = h1 + c;  c = g1 >> 26; g1 &= 0x3ffffffU;
    uint32_t g2 = h2 + c;  c = g2 >> 26; g2 &= 0x3ffffffU;
    uint32_t g3 = h3 + c;  c = g3 >> 26; g3 &= 0x3ffffffU;
    uint32_t g4 = h4 + c - (1U << 26);

    uint32_t mask = (g4 >> 31) - 1U;
    g0 &= mask;
    g1 &= mask;
    g2 &= mask;
    g3 &= mask;
    g4 &= mask;
    mask = ~mask;
    h0 = (h0 & mask) | g0;
    h1 = (h1 & mask) | g1;
    h2 = (h2 & mask) | g2;
    h3 = (h3 & mask) | g3;
    h4 = (h4 & mask) | g4;

    __uint128_t h128 = ((__uint128_t)h0)
                     | ((__uint128_t)h1 << 26)
                     | ((__uint128_t)h2 << 52)
                     | ((__uint128_t)h3 << 78)
                     | ((__uint128_t)(h4 & 0xffffffU) << 104);

    __uint128_t s128 = ((__uint128_t)ctx->pad[0])
                     | ((__uint128_t)ctx->pad[1] << 32)
                     | ((__uint128_t)ctx->pad[2] << 64)
                     | ((__uint128_t)ctx->pad[3] << 96);

    __uint128_t tag = h128 + s128;
    store64_le(mac, (uint64_t)tag);
    store64_le(mac + 8, (uint64_t)(tag >> 64));

    secure_zero(ctx, sizeof(*ctx));
}

static void compute_poly1305_aead_tag(
    const uint8_t subkey[32],
    const uint8_t subnonce[12],
    const uint8_t *aad,
    size_t aad_len,
    const uint8_t *ciphertext,
    size_t ciphertext_len,
    uint8_t out_tag[16]
) {
    uint8_t block0[64];
    chacha20_block(subkey, 0, subnonce, block0);

    poly1305_ctx pctx;
    poly1305_init(&pctx, block0);
    secure_zero(block0, sizeof(block0));

    poly1305_update_padded16(&pctx, aad, aad_len);
    poly1305_update_padded16(&pctx, ciphertext, ciphertext_len);

    uint8_t lengths[16];
    store64_le(lengths, (uint64_t)aad_len);
    store64_le(lengths + 8, (uint64_t)ciphertext_len);
    poly1305_update(&pctx, lengths, 16);

    poly1305_final(&pctx, out_tag);
    secure_zero(lengths, sizeof(lengths));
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
    if (!key || !nonce || !out_tag) {
        return -1;
    }
    if (aad_len > 0 && !aad) {
        return -1;
    }
    if (plaintext_len > 0 && (!plaintext || !out_ciphertext)) {
        return -1;
    }

    uint8_t subkey[32];
    uint8_t subnonce[12];
    hchacha20(key, nonce, subkey);
    memset(subnonce, 0, 4);
    memcpy(subnonce + 4, nonce + 16, 8);

    if (plaintext_len > 0) {
        if (chacha20_xor_stream(subkey, 1, subnonce, plaintext, out_ciphertext, plaintext_len) != 0) {
            secure_zero(subkey, sizeof(subkey));
            secure_zero(subnonce, sizeof(subnonce));
            return -1;
        }
    }

    compute_poly1305_aead_tag(subkey, subnonce, aad, aad_len, out_ciphertext, plaintext_len, out_tag);

    secure_zero(subkey, sizeof(subkey));
    secure_zero(subnonce, sizeof(subnonce));
    return 0;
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
    if (!key || !nonce || !tag) {
        return -1;
    }
    if (aad_len > 0 && !aad) {
        return -1;
    }
    if (ciphertext_len > 0 && (!ciphertext || !out_plaintext)) {
        return -1;
    }

    uint8_t subkey[32];
    uint8_t subnonce[12];
    hchacha20(key, nonce, subkey);
    memset(subnonce, 0, 4);
    memcpy(subnonce + 4, nonce + 16, 8);

    uint8_t computed_tag[16];
    compute_poly1305_aead_tag(subkey, subnonce, aad, aad_len, ciphertext, ciphertext_len, computed_tag);

    /* Constant-time 16-byte tag verification */
    uint8_t diff = 0;
    for (size_t i = 0; i < 16; i++) {
        diff |= computed_tag[i] ^ tag[i];
    }
    secure_zero(computed_tag, sizeof(computed_tag));

    if (diff != 0) {
        secure_zero(subkey, sizeof(subkey));
        secure_zero(subnonce, sizeof(subnonce));
        return -1;
    }

    int rc = 0;
    if (ciphertext_len > 0) {
        rc = chacha20_xor_stream(subkey, 1, subnonce, ciphertext, out_plaintext, ciphertext_len);
    }

    secure_zero(subkey, sizeof(subkey));
    secure_zero(subnonce, sizeof(subnonce));
    return rc;
}
