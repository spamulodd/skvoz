#ifndef RVPN_FAST_COMMON_H
#define RVPN_FAST_COMMON_H

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/netfilter_ipv4.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/random.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

#ifndef F_SETPIPE_SZ
#define F_SETPIPE_SZ 1031
#endif

#ifndef SPLICE_F_MOVE
#define SPLICE_F_MOVE 1
#endif
#ifndef SPLICE_F_NONBLOCK
#define SPLICE_F_NONBLOCK 2
#endif

#define RVPN_MAGIC_0 'R'
#define RVPN_MAGIC_1 'V'
#define RVPN_MAGIC_2 'F'
#define RVPN_MAGIC_3 '1'

#define RVPN_FLAG_FULL_XOR 0x01u
#define RVPN_ATYP_IPV4     1u
#define RVPN_ATYP_DOMAIN   3u

/* Only mask the first 4096 bytes of TLS streams before kernel splice(2). */
#define RVPN_MASK_LIMIT      4096u
/* Reserve ChaCha20 counters 0..15 (1024 bytes) for the encrypted header;
 * payload keystream for both upstream and downstream starts at counter 16. */
#define RVPN_HDR_COUNTER     0u
#define RVPN_DATA_COUNTER    16u
/* Fixed synthetic TLS 1.3 ServerHello + ChangeCipherSpec prelude (96 bytes). */
#define RVPN_SERVER_PRELUDE_LEN 96u
#define RVPN_PIPE_MAX_SZ     262144u
#define RVPN_PIPE_ENLARGE_AT 131072u

static inline uint32_t rv_load32_le(const uint8_t *p) {
    return ((uint32_t)p[0]) | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static inline uint32_t rv_load32_be(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | ((uint32_t)p[3]);
}

static inline void rv_store32_le(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
    p[2] = (uint8_t)((v >> 16) & 0xffu);
    p[3] = (uint8_t)((v >> 24) & 0xffu);
}

static inline void rv_store32_be(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)((v >> 24) & 0xffu);
    p[1] = (uint8_t)((v >> 16) & 0xffu);
    p[2] = (uint8_t)((v >> 8) & 0xffu);
    p[3] = (uint8_t)(v & 0xffu);
}

static inline uint32_t rv_rotl32(uint32_t x, int n) {
    return (x << n) | (x >> (32 - n));
}

static inline uint32_t rv_rotr32(uint32_t x, int n) {
    return (x >> n) | (x << (32 - n));
}

static inline uint64_t rv_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ull + (uint64_t)(ts.tv_nsec / 1000000ull);
}

static inline int rv_ct_memcmp(const uint8_t *a, const uint8_t *b, size_t n) {
    uint8_t diff = 0;
    for (size_t i = 0; i < n; i++) {
        diff |= (uint8_t)(a[i] ^ b[i]);
    }
    return diff != 0;
}

static inline int rv_rand_bytes(uint8_t *out, size_t n) {
    size_t got = 0;
    while (got < n) {
        ssize_t r = getrandom(out + got, n - got, 0);
        if (r > 0) {
            got += (size_t)r;
            continue;
        }
        if (r < 0 && errno == EINTR) continue;
        int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
        if (fd < 0) return -1;
        while (got < n) {
            ssize_t r2 = read(fd, out + got, n - got);
            if (r2 > 0) { got += (size_t)r2; continue; }
            if (r2 < 0 && errno == EINTR) continue;
            close(fd);
            return -1;
        }
        close(fd);
        return 0;
    }
    return 0;
}

/* -------------------- SHA-256 & HMAC-SHA256 -------------------- */

typedef struct {
    uint32_t state[8];
    uint64_t bitlen;
    uint8_t buf[64];
    size_t buflen;
} rv_sha256_ctx;

static const uint32_t RV_SHA256_K[64] = {
    0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u,
    0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
    0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u,
    0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
    0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu,
    0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
    0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u,
    0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
    0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u,
    0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
    0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u,
    0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
    0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u,
    0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
    0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u,
    0x90befffau, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u
};

static inline void rv_sha256_transform(rv_sha256_ctx *ctx, const uint8_t data[64]) {
    uint32_t m[64];
    for (int i = 0; i < 16; i++) m[i] = rv_load32_be(data + i * 4);
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = rv_rotr32(m[i - 15], 7) ^ rv_rotr32(m[i - 15], 18) ^ (m[i - 15] >> 3);
        uint32_t s1 = rv_rotr32(m[i - 2], 17) ^ rv_rotr32(m[i - 2], 19) ^ (m[i - 2] >> 10);
        m[i] = m[i - 16] + s0 + m[i - 7] + s1;
    }
    uint32_t a = ctx->state[0], b = ctx->state[1], c = ctx->state[2], d = ctx->state[3];
    uint32_t e = ctx->state[4], f = ctx->state[5], g = ctx->state[6], h = ctx->state[7];
    for (int i = 0; i < 64; i++) {
        uint32_t S1 = rv_rotr32(e, 6) ^ rv_rotr32(e, 11) ^ rv_rotr32(e, 25);
        uint32_t ch = (e & f) ^ ((~e) & g);
        uint32_t t1 = h + S1 + ch + RV_SHA256_K[i] + m[i];
        uint32_t S0 = rv_rotr32(a, 2) ^ rv_rotr32(a, 13) ^ rv_rotr32(a, 22);
        uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
        uint32_t t2 = S0 + maj;
        h = g; g = f; f = e; e = d + t1;
        d = c; c = b; b = a; a = t1 + t2;
    }
    ctx->state[0] += a; ctx->state[1] += b; ctx->state[2] += c; ctx->state[3] += d;
    ctx->state[4] += e; ctx->state[5] += f; ctx->state[6] += g; ctx->state[7] += h;
}

static inline void rv_sha256_init(rv_sha256_ctx *ctx) {
    ctx->state[0] = 0x6a09e667u; ctx->state[1] = 0xbb67ae85u;
    ctx->state[2] = 0x3c6ef372u; ctx->state[3] = 0xa54ff53au;
    ctx->state[4] = 0x510e527fu; ctx->state[5] = 0x9b05688cu;
    ctx->state[6] = 0x1f83d9abu; ctx->state[7] = 0x5be0cd19u;
    ctx->bitlen = 0;
    ctx->buflen = 0;
}

static inline void rv_sha256_update(rv_sha256_ctx *ctx, const uint8_t *data, size_t len) {
    ctx->bitlen += (uint64_t)len * 8ull;
    while (len > 0) {
        size_t take = 64u - ctx->buflen;
        if (take > len) take = len;
        memcpy(ctx->buf + ctx->buflen, data, take);
        ctx->buflen += take;
        data += take;
        len -= take;
        if (ctx->buflen == 64u) {
            rv_sha256_transform(ctx, ctx->buf);
            ctx->buflen = 0;
        }
    }
}

static inline void rv_sha256_final(rv_sha256_ctx *ctx, uint8_t out[32]) {
    size_t i = ctx->buflen;
    ctx->buf[i++] = 0x80;
    if (i > 56) {
        while (i < 64) ctx->buf[i++] = 0;
        rv_sha256_transform(ctx, ctx->buf);
        i = 0;
    }
    while (i < 56) ctx->buf[i++] = 0;
    for (int j = 0; j < 8; j++) {
        ctx->buf[56 + j] = (uint8_t)((ctx->bitlen >> ((7 - j) * 8)) & 0xffu);
    }
    rv_sha256_transform(ctx, ctx->buf);
    for (int j = 0; j < 8; j++) rv_store32_be(out + j * 4, ctx->state[j]);
}

static inline void rv_hmac_sha256(const uint8_t *key, size_t klen,
                                  const uint8_t *msg, size_t mlen,
                                  uint8_t out[32]) {
    uint8_t k0[64];
    memset(k0, 0, sizeof(k0));
    if (klen > 64) {
        rv_sha256_ctx hc;
        rv_sha256_init(&hc);
        rv_sha256_update(&hc, key, klen);
        rv_sha256_final(&hc, k0);
    } else {
        memcpy(k0, key, klen);
    }
    uint8_t ipad[64], opad[64];
    for (int i = 0; i < 64; i++) {
        ipad[i] = k0[i] ^ 0x36u;
        opad[i] = k0[i] ^ 0x5cu;
    }
    uint8_t inner[32];
    rv_sha256_ctx c1;
    rv_sha256_init(&c1);
    rv_sha256_update(&c1, ipad, 64);
    rv_sha256_update(&c1, msg, mlen);
    rv_sha256_final(&c1, inner);

    rv_sha256_ctx c2;
    rv_sha256_init(&c2);
    rv_sha256_update(&c2, opad, 64);
    rv_sha256_update(&c2, inner, 32);
    rv_sha256_final(&c2, out);
}

/* -------------------- ChaCha20 (RFC 7539) -------------------- */

#define RV_QR(a, b, c, d) \
    do { \
        a += b; d ^= a; d = rv_rotl32(d, 16); \
        c += d; b ^= c; b = rv_rotl32(b, 12); \
        a += b; d ^= a; d = rv_rotl32(d, 8);  \
        c += d; b ^= c; b = rv_rotl32(b, 7);  \
    } while (0)

static inline void rv_chacha20_block(const uint8_t key[32], const uint8_t nonce[12],
                                     uint32_t counter, uint8_t out[64]) {
    uint32_t st[16] = {
        0x61707865u, 0x3320646eu, 0x79622d32u, 0x6b206574u,
        rv_load32_le(key + 0),  rv_load32_le(key + 4),
        rv_load32_le(key + 8),  rv_load32_le(key + 12),
        rv_load32_le(key + 16), rv_load32_le(key + 20),
        rv_load32_le(key + 24), rv_load32_le(key + 28),
        counter,
        rv_load32_le(nonce + 0), rv_load32_le(nonce + 4), rv_load32_le(nonce + 8)
    };
    uint32_t w[16];
    memcpy(w, st, sizeof(w));
    for (int i = 0; i < 10; i++) {
        RV_QR(w[0], w[4], w[8],  w[12]);
        RV_QR(w[1], w[5], w[9],  w[13]);
        RV_QR(w[2], w[6], w[10], w[14]);
        RV_QR(w[3], w[7], w[11], w[15]);
        RV_QR(w[0], w[5], w[10], w[15]);
        RV_QR(w[1], w[6], w[11], w[12]);
        RV_QR(w[2], w[7], w[8],  w[13]);
        RV_QR(w[3], w[4], w[9],  w[14]);
    }
    for (int i = 0; i < 16; i++) rv_store32_le(out + i * 4, w[i] + st[i]);
}

static inline void rv_chacha20_xor(const uint8_t key[32], const uint8_t nonce[12],
                                   uint32_t base_counter, uint64_t byte_offset,
                                   uint8_t *buf, size_t len) {
    uint8_t blk[64];
    uint32_t cur_ctr = 0xffffffffu;
    size_t i = 0;
    while (i < len) {
        uint64_t pos = byte_offset + i;
        uint32_t ctr = base_counter + (uint32_t)(pos >> 6);
        size_t boff = (size_t)(pos & 63u);
        if (ctr != cur_ctr) {
            rv_chacha20_block(key, nonce, ctr, blk);
            cur_ctr = ctr;
        }
        size_t chunk = 64u - boff;
        if (chunk > len - i) chunk = len - i;
        for (size_t j = 0; j < chunk; j++) buf[i + j] ^= blk[boff + j];
        i += chunk;
    }
}

/* -------------------- Key Derivation & Auth -------------------- */

static inline void rv_compute_auth_tag(const uint8_t psk[32], const uint8_t client_random[32],
                                       uint8_t tag_out[32]) {
    uint8_t msg[12 + 32];
    memcpy(msg, "RVPN-FAST-V1", 12);
    memcpy(msg + 12, client_random, 32);
    rv_hmac_sha256(psk, 32, msg, sizeof(msg), tag_out);
}

static inline void rv_derive_dir_keys(const uint8_t psk[32], const uint8_t client_random[32],
                                      const char *key_lbl, const char *iv_lbl,
                                      uint8_t key_out[32], uint8_t nonce_out[12]) {
    rv_sha256_ctx c;
    uint8_t digest[32];

    rv_sha256_init(&c);
    rv_sha256_update(&c, psk, 32);
    rv_sha256_update(&c, client_random, 32);
    rv_sha256_update(&c, (const uint8_t *)key_lbl, strlen(key_lbl));
    rv_sha256_final(&c, key_out);

    rv_sha256_init(&c);
    rv_sha256_update(&c, psk, 32);
    rv_sha256_update(&c, client_random, 32);
    rv_sha256_update(&c, (const uint8_t *)iv_lbl, strlen(iv_lbl));
    rv_sha256_final(&c, digest);
    memcpy(nonce_out, digest, 12);
}

static inline void rv_derive_keys(const uint8_t psk[32], const uint8_t client_random[32],
                                  uint8_t up_key[32], uint8_t up_nonce[12],
                                  uint8_t dn_key[32], uint8_t dn_nonce[12]) {
    rv_derive_dir_keys(psk, client_random, "RVPN-UP-KEY", "RVPN-UP-IV", up_key, up_nonce);
    rv_derive_dir_keys(psk, client_random, "RVPN-DN-KEY", "RVPN-DN-IV", dn_key, dn_nonce);
}

static inline int rv_load_psk_file(const char *path, uint8_t psk[32]) {
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    char hex[256];
    size_t n = fread(hex, 1, sizeof(hex) - 1, f);
    fclose(f);
    hex[n] = '\0';
    char clean[65];
    size_t ci = 0;
    for (size_t i = 0; i < n && ci < 64; i++) {
        if (isxdigit((unsigned char)hex[i])) clean[ci++] = hex[i];
    }
    if (ci != 64) return -1;
    for (int i = 0; i < 32; i++) {
        unsigned int b = 0;
        if (sscanf(clean + i * 2, "%2x", &b) != 1) return -1;
        psk[i] = (uint8_t)b;
    }
    return 0;
}

/* -------------------- TLS ClientHello / HTTP Host Helpers -------------------- */

static inline void rv_lowercase(char *s) {
    for (; *s; s++) *s = (char)tolower((unsigned char)*s);
}

static inline int rv_extract_tls_sni(const uint8_t *buf, size_t len, char *out, size_t cap) {
    if (len < 44 || buf[0] != 0x16 || buf[1] != 0x03) return 0;
    size_t rec_len = ((size_t)buf[3] << 8) | buf[4];
    size_t end = 5 + rec_len;
    if (end > len) end = len;
    if (end < 48 || buf[5] != 0x01) return 0;

    size_t p = 5 + 4 + 2 + 32; /* skip hs header + ver + random */
    if (p >= end) return 0;
    size_t sid_len = buf[p++];
    if (p + sid_len + 2 > end) return 0;
    p += sid_len;

    size_t cs_len = ((size_t)buf[p] << 8) | buf[p + 1];
    p += 2;
    if (p + cs_len + 1 > end) return 0;
    p += cs_len;

    size_t comp_len = buf[p++];
    if (p + comp_len + 2 > end) return 0;
    p += comp_len;

    size_t ext_len = ((size_t)buf[p] << 8) | buf[p + 1];
    p += 2;
    size_t ext_end = p + ext_len;
    if (ext_end > end) ext_end = end;

    while (p + 4 <= ext_end) {
        uint16_t etype = (uint16_t)(((uint16_t)buf[p] << 8) | buf[p + 1]);
        size_t elen = ((size_t)buf[p + 2] << 8) | buf[p + 3];
        p += 4;
        if (p + elen > ext_end) break;
        if (etype == 0x0000 && elen >= 5) {
            size_t list_len = ((size_t)buf[p] << 8) | buf[p + 1];
            size_t q = p + 2;
            size_t qend = q + list_len;
            if (qend > p + elen) qend = p + elen;
            while (q + 3 <= qend) {
                uint8_t ntype = buf[q];
                size_t nlen = ((size_t)buf[q + 1] << 8) | buf[q + 2];
                q += 3;
                if (q + nlen > qend) break;
                if (ntype == 0x00 && nlen > 0 && nlen < cap) {
                    memcpy(out, buf + q, nlen);
                    out[nlen] = '\0';
                    rv_lowercase(out);
                    return 1;
                }
                q += nlen;
            }
        }
        p += elen;
    }
    return 0;
}

static inline int rv_extract_http_host(const uint8_t *buf, size_t len, char *out, size_t cap) {
    if (len < 12) return 0;
    if (!isalpha(buf[0])) return 0;
    const char *p = (const char *)buf;
    const char *end = p + len;
    while (p < end) {
        const char *nl = memchr(p, '\n', (size_t)(end - p));
        size_t llen = nl ? (size_t)(nl - p) : (size_t)(end - p);
        if (llen == 0 || (llen == 1 && p[0] == '\r')) break;
        if (llen > 5 && strncasecmp(p, "Host:", 5) == 0) {
            const char *v = p + 5;
            const char *lend = p + llen;
            while (v < lend && (*v == ' ' || *v == '\t')) v++;
            while (lend > v && (lend[-1] == '\r' || lend[-1] == ' ' || lend[-1] == '\t')) lend--;
            /* strip :port */
            if (v < lend && *v != '[') {
                const char *colon = memchr(v, ':', (size_t)(lend - v));
                if (colon) lend = colon;
            }
            size_t hlen = (size_t)(lend - v);
            if (hlen > 0 && hlen < cap) {
                memcpy(out, v, hlen);
                out[hlen] = '\0';
                rv_lowercase(out);
                return 1;
            }
            return 0;
        }
        if (!nl) break;
        p = nl + 1;
    }
    return 0;
}

static inline size_t rv_build_tls_client_hello(uint8_t *out, size_t cap,
                                               const char *sni,
                                               const uint8_t random_bytes[32],
                                               const uint8_t session_id[32],
                                               const uint8_t key_share[32]) {
    size_t sni_len = strlen(sni);
    if (cap < 320 + sni_len) return 0;
    uint8_t *p = out;

    /* TLS Record Header placeholder (5 bytes) */
    p[0] = 0x16; p[1] = 0x03; p[2] = 0x01;
    uint8_t *rec_len_p = p + 3;
    p += 5;

    /* Handshake Header placeholder (4 bytes) */
    p[0] = 0x01;
    uint8_t *hs_len_p = p + 1;
    p += 4;

    /* legacy_version = TLS 1.2 (0x0303) */
    *p++ = 0x03; *p++ = 0x03;
    /* random (32) */
    memcpy(p, random_bytes, 32); p += 32;
    /* legacy_session_id (1 + 32 = HMAC auth_tag) */
    *p++ = 32;
    memcpy(p, session_id, 32); p += 32;

    /* cipher_suites */
    static const uint8_t ciphers[] = {
        0x00, 0x0a,
        0x13, 0x01, 0x13, 0x02, 0x13, 0x03, 0xc0, 0x2b, 0xc0, 0x2f
    };
    memcpy(p, ciphers, sizeof(ciphers)); p += sizeof(ciphers);

    /* compression_methods */
    *p++ = 0x01; *p++ = 0x00;

    /* extensions */
    uint8_t *ext_len_p = p; p += 2;
    uint8_t *ext_start = p;

    /* 1. server_name (0x0000) */
    *p++ = 0x00; *p++ = 0x00;
    *p++ = (uint8_t)(((sni_len + 5) >> 8) & 0xffu);
    *p++ = (uint8_t)((sni_len + 5) & 0xffu);
    *p++ = (uint8_t)(((sni_len + 3) >> 8) & 0xffu);
    *p++ = (uint8_t)((sni_len + 3) & 0xffu);
    *p++ = 0x00;
    *p++ = (uint8_t)((sni_len >> 8) & 0xffu);
    *p++ = (uint8_t)(sni_len & 0xffu);
    memcpy(p, sni, sni_len); p += sni_len;

    /* 2. supported_groups (0x000a): x25519, secp256r1 */
    static const uint8_t ext_groups[] = {
        0x00, 0x0a, 0x00, 0x06, 0x00, 0x04, 0x00, 0x1d, 0x00, 0x17
    };
    memcpy(p, ext_groups, sizeof(ext_groups)); p += sizeof(ext_groups);

    /* 3. ec_point_formats (0x000b) */
    static const uint8_t ext_ecpf[] = {
        0x00, 0x0b, 0x00, 0x02, 0x01, 0x00
    };
    memcpy(p, ext_ecpf, sizeof(ext_ecpf)); p += sizeof(ext_ecpf);

    /* 4. signature_algorithms (0x000d) */
    static const uint8_t ext_sig[] = {
        0x00, 0x0d, 0x00, 0x0c, 0x00, 0x0a,
        0x04, 0x03, 0x08, 0x04, 0x04, 0x01, 0x05, 0x03, 0x08, 0x07
    };
    memcpy(p, ext_sig, sizeof(ext_sig)); p += sizeof(ext_sig);

    /* 5. psk_key_exchange_modes (0x002d) */
    static const uint8_t ext_psk[] = {
        0x00, 0x2d, 0x00, 0x02, 0x01, 0x01
    };
    memcpy(p, ext_psk, sizeof(ext_psk)); p += sizeof(ext_psk);

    /* 6. supported_versions (0x002b): TLS 1.3, TLS 1.2 */
    static const uint8_t ext_ver[] = {
        0x00, 0x2b, 0x00, 0x05, 0x04, 0x03, 0x04, 0x03, 0x03
    };
    memcpy(p, ext_ver, sizeof(ext_ver)); p += sizeof(ext_ver);

    /* 7. key_share (0x0033): x25519 (32 bytes) */
    *p++ = 0x00; *p++ = 0x33;
    *p++ = 0x00; *p++ = 38;
    *p++ = 0x00; *p++ = 36;
    *p++ = 0x00; *p++ = 0x1d;
    *p++ = 0x00; *p++ = 32;
    memcpy(p, key_share, 32); p += 32;

    size_t ext_total = (size_t)(p - ext_start);
    ext_len_p[0] = (uint8_t)((ext_total >> 8) & 0xffu);
    ext_len_p[1] = (uint8_t)(ext_total & 0xffu);

    size_t hs_total = (size_t)(p - (hs_len_p + 3));
    hs_len_p[0] = (uint8_t)((hs_total >> 16) & 0xffu);
    hs_len_p[1] = (uint8_t)((hs_total >> 8) & 0xffu);
    hs_len_p[2] = (uint8_t)(hs_total & 0xffu);

    size_t rec_total = (size_t)(p - (rec_len_p + 2));
    rec_len_p[0] = (uint8_t)((rec_total >> 8) & 0xffu);
    rec_len_p[1] = (uint8_t)(rec_total & 0xffu);

    return (size_t)(p - out);
}

static inline void rv_build_server_prelude(uint8_t out[RVPN_SERVER_PRELUDE_LEN]) {
    /* 5B TLS record (len=85) + 85B ServerHello + 6B ChangeCipherSpec = 96 bytes */
    memset(out, 0, RVPN_SERVER_PRELUDE_LEN);
    out[0] = 0x16; out[1] = 0x03; out[2] = 0x03; out[3] = 0x00; out[4] = 85;
    out[5] = 0x02; out[6] = 0x00; out[7] = 0x00; out[8] = 81;
    out[9] = 0x03; out[10] = 0x03;
    rv_rand_bytes(out + 11, 32);
    out[43] = 32;
    rv_rand_bytes(out + 44, 32);
    out[76] = 0x13; out[77] = 0x01; /* TLS_AES_128_GCM_SHA256 */
    out[78] = 0x00;                 /* compression null */
    out[79] = 0x00; out[80] = 0x09; /* extensions len */
    /* supported_versions */
    out[81] = 0x00; out[82] = 0x2b; out[83] = 0x00; out[84] = 0x02; out[85] = 0x03; out[86] = 0x04;
    /* short padding/key_share placeholder */
    out[87] = 0x00; out[88] = 0x15; out[89] = 0x00;
    out[90] = 0x14; out[91] = 0x03; out[92] = 0x03; out[93] = 0x00; out[94] = 0x01; out[95] = 0x01;
}

/* -------------------- Socket & Relay Helpers -------------------- */

static inline int rv_set_nonblock(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl < 0) return -1;
    return fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

static inline void rv_tune_sock(int fd, bool try_bbr, bool zero_mark) {
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
#ifdef SO_MARK
    if (zero_mark) {
        int z = 0;
        setsockopt(fd, SOL_SOCKET, SO_MARK, &z, sizeof(z));
    }
#else
    (void)zero_mark;
#endif
#ifdef TCP_CONGESTION
    if (try_bbr) {
        setsockopt(fd, IPPROTO_TCP, TCP_CONGESTION, "bbr", 3);
    }
#else
    (void)try_bbr;
#endif
}

static inline int rv_send_all(int fd, const uint8_t *buf, size_t len, int timeout_ms) {
    size_t sent = 0;
    uint64_t deadline = rv_now_ms() + (uint64_t)timeout_ms;
    while (sent < len) {
        ssize_t r = send(fd, buf + sent, len - sent, MSG_NOSIGNAL);
        if (r > 0) {
            sent += (size_t)r;
            continue;
        }
        if (r < 0 && errno == EINTR) continue;
        if (r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            int rem = (int)((int64_t)deadline - (int64_t)rv_now_ms());
            if (rem <= 0) return -1;
            struct pollfd pfd = { .fd = fd, .events = POLLOUT };
            int pr = poll(&pfd, 1, rem);
            if (pr <= 0) return -1;
            continue;
        }
        return -1;
    }
    return 0;
}

static inline int rv_connect_nb(const struct sockaddr *sa, socklen_t salen,
                                int timeout_ms, bool try_bbr, bool zero_mark) {
    int fd = socket(sa->sa_family, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    rv_tune_sock(fd, try_bbr, zero_mark);
    int r = connect(fd, sa, salen);
    if (r == 0) return fd;
    if (errno != EINPROGRESS) {
        close(fd);
        return -1;
    }
    struct pollfd pfd = { .fd = fd, .events = POLLOUT };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr <= 0) {
        close(fd);
        return -1;
    }
    int err = 0;
    socklen_t elen = sizeof(err);
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &elen) < 0 || err != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

/* -------------------- Hybrid Mask -> Kernel splice(2) Engine -------------------- */

typedef struct {
    int in_fd;
    int out_fd;
    uint64_t offset;       /* logical payload bytes read from in_fd */
    uint64_t mask_limit;   /* RVPN_MASK_LIMIT or UINT64_MAX */
    uint8_t key[32];
    uint8_t nonce[12];
    uint8_t *ks_4k;        /* precomputed 4096-byte keystream when mask_limit == 4096 */
    size_t prelude_skip;   /* client dn strips 96-byte server prelude before offset=0 */
    uint8_t ubuf[8192];
    size_t uoff;
    size_t ulen;
    int pipefd[2];
    size_t pipe_bytes;
    size_t pipe_cap;
    uint64_t total_spliced;
    bool pipe_enlarged;
    bool pipe_full;
    bool in_eof;
    bool out_shut;
} rv_dir_state;

static inline void rv_dir_init(rv_dir_state *d, int in_fd, int out_fd,
                               uint64_t mask_limit,
                               const uint8_t key[32], const uint8_t nonce[12],
                               uint8_t *ks_4k_storage, size_t prelude_skip) {
    memset(d, 0, sizeof(*d));
    d->in_fd = in_fd;
    d->out_fd = out_fd;
    d->mask_limit = mask_limit;
    memcpy(d->key, key, 32);
    memcpy(d->nonce, nonce, 12);
    d->ks_4k = ks_4k_storage;
    if (mask_limit == RVPN_MASK_LIMIT && ks_4k_storage) {
        memset(ks_4k_storage, 0, RVPN_MASK_LIMIT);
        rv_chacha20_xor(key, nonce, RVPN_DATA_COUNTER, 0, ks_4k_storage, RVPN_MASK_LIMIT);
    }
    d->prelude_skip = prelude_skip;
    d->pipefd[0] = -1;
    d->pipefd[1] = -1;
    d->pipe_cap = 65536u;
}

static inline void rv_dir_destroy(rv_dir_state *d) {
    if (d->pipefd[0] >= 0) close(d->pipefd[0]);
    if (d->pipefd[1] >= 0) close(d->pipefd[1]);
    d->pipefd[0] = -1;
    d->pipefd[1] = -1;
}

static inline void rv_dir_apply_mask(rv_dir_state *d, uint8_t *buf, size_t len, uint64_t start_off) {
    if (start_off >= d->mask_limit) return;
    size_t n = len;
    if (d->mask_limit != UINT64_MAX && start_off + n > d->mask_limit) {
        n = (size_t)(d->mask_limit - start_off);
    }
    if (d->ks_4k && d->mask_limit == RVPN_MASK_LIMIT) {
        for (size_t i = 0; i < n; i++) buf[i] ^= d->ks_4k[start_off + i];
    } else {
        rv_chacha20_xor(d->key, d->nonce, RVPN_DATA_COUNTER, start_off, buf, n);
    }
}

/* Feed already-read bytes (e.g., leftover bytes from handshake/initial recv). */
static inline int rv_dir_feed_prebuf(rv_dir_state *d, const uint8_t *data, size_t len, bool already_masked) {
    while (len > 0) {
        if (d->ulen >= sizeof(d->ubuf)) {
            /* Flush synchronously into out_fd if buffer full */
            ssize_t w = send(d->out_fd, d->ubuf + d->uoff, d->ulen - d->uoff, MSG_NOSIGNAL | MSG_DONTWAIT);
            if (w > 0) {
                d->uoff += (size_t)w;
                if (d->uoff == d->ulen) { d->uoff = 0; d->ulen = 0; }
                continue;
            }
            if (w < 0 && errno == EINTR) continue;
            /* Shouldn't exceed 16KB on initial prelude */
            return -1;
        }
        size_t take = sizeof(d->ubuf) - d->ulen;
        if (take > len) take = len;
        memcpy(d->ubuf + d->ulen, data, take);
        if (!already_masked) {
            rv_dir_apply_mask(d, d->ubuf + d->ulen, take, d->offset);
        } else if (d->offset < d->mask_limit) {
            rv_dir_apply_mask(d, d->ubuf + d->ulen, take, d->offset);
        }
        d->offset += take;
        d->ulen += take;
        data += take;
        len -= take;
    }
    return 0;
}

static inline int rv_dir_flush_ubuf(rv_dir_state *d) {
    while (d->uoff < d->ulen) {
        ssize_t w = send(d->out_fd, d->ubuf + d->uoff, d->ulen - d->uoff, MSG_NOSIGNAL | MSG_DONTWAIT);
        if (w > 0) {
            d->uoff += (size_t)w;
            continue;
        }
        if (w < 0 && errno == EINTR) continue;
        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
        return -1;
    }
    if (d->uoff == d->ulen) { d->uoff = 0; d->ulen = 0; }
    return 0;
}

static inline int rv_dir_step_read(rv_dir_state *d, bool *activity) {
    if (d->in_eof) return 0;

    if (d->prelude_skip > 0) {
        uint8_t sink[RVPN_SERVER_PRELUDE_LEN];
        while (d->prelude_skip > 0) {
            size_t want = d->prelude_skip;
            if (want > sizeof(sink)) want = sizeof(sink);
            ssize_t r = recv(d->in_fd, sink, want, MSG_DONTWAIT);
            if (r > 0) {
                d->prelude_skip -= (size_t)r;
                *activity = true;
                continue;
            }
            if (r == 0) { d->in_eof = true; return 0; }
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) return 0;
            return -1;
        }
    }

    if (d->offset < d->mask_limit) {
        while (d->offset < d->mask_limit && d->ulen < sizeof(d->ubuf)) {
            size_t space = sizeof(d->ubuf) - d->ulen;
            size_t rem_mask = (d->mask_limit == UINT64_MAX) ? space : (size_t)(d->mask_limit - d->offset);
            size_t want = space < rem_mask ? space : rem_mask;
            ssize_t r = recv(d->in_fd, d->ubuf + d->ulen, want, MSG_DONTWAIT);
            if (r > 0) {
                rv_dir_apply_mask(d, d->ubuf + d->ulen, (size_t)r, d->offset);
                d->offset += (size_t)r;
                d->ulen += (size_t)r;
                *activity = true;
                continue;
            }
            if (r == 0) { d->in_eof = true; break; }
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            return -1;
        }
        return 0;
    }

    /* Cannot enter splice until pending userspace buffer drains. */
    if (d->uoff < d->ulen) return 0;

    if (d->pipefd[0] < 0) {
        if (pipe2(d->pipefd, O_NONBLOCK | O_CLOEXEC) < 0) {
            /* Graceful fallback to userspace if OS out of pipe fds */
            d->mask_limit = UINT64_MAX;
            return 0;
        }
        int sz = fcntl(d->pipefd[0], F_SETPIPE_SZ, (int)RVPN_PIPE_MAX_SZ);
        if (sz > 0) {
            d->pipe_cap = (size_t)sz;
            d->pipe_enlarged = true;
        } else {
            int gsz = fcntl(d->pipefd[0], F_GETPIPE_SZ);
            d->pipe_cap = (gsz > 0) ? (size_t)gsz : 65536u;
        }
    }

    if (d->pipe_full) return 0;

    while (d->pipe_bytes < d->pipe_cap) {
        size_t chunk = d->pipe_cap - d->pipe_bytes;
        ssize_t r = splice(d->in_fd, NULL, d->pipefd[1], NULL, chunk,
                           SPLICE_F_MOVE | SPLICE_F_NONBLOCK);
        if (r > 0) {
            d->pipe_bytes += (size_t)r;
            *activity = true;
            continue;
        }
        if (r == 0) { d->in_eof = true; break; }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            /* Note: EAGAIN here can mean either in_fd is empty OR pipefd is full!
             * If pipe_bytes > 0, check whether pipe is writable or simply pause
             * polling in_fd while pipe is non-empty and poll(out_fd, POLLOUT) runs!
             * Wait: if in_fd is empty AND out_fd isn't blocked, step_write runs next
             * and drains pipe_bytes -> clears pipe_full immediately. Only when pipe
             * fails to shrink does pipe_full stay set until POLLOUT fires on out_fd! */
            if (d->pipe_bytes > 0) d->pipe_full = true;
            break;
        }
        return -1;
    }
    return 0;
}

static inline int rv_dir_step_write(rv_dir_state *d, bool *activity) {
    if (d->uoff < d->ulen) {
        size_t prev = d->uoff;
        if (rv_dir_flush_ubuf(d) < 0) return -1;
        if (d->uoff != prev) *activity = true;
    }

    if (d->uoff == d->ulen && d->pipefd[0] >= 0 && d->pipe_bytes > 0) {
        while (d->pipe_bytes > 0) {
            ssize_t w = splice(d->pipefd[0], NULL, d->out_fd, NULL, d->pipe_bytes,
                               SPLICE_F_MOVE | SPLICE_F_NONBLOCK);
            if (w > 0) {
                d->pipe_bytes -= (size_t)w;
                d->total_spliced += (uint64_t)w;
                d->pipe_full = false;
                *activity = true;
                continue;
            }
            if (w < 0 && errno == EINTR) continue;
            if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
            return -1;
        }
    }

    if (d->pipe_bytes == 0) d->pipe_full = false;

    if (d->in_eof && d->uoff == d->ulen && d->pipe_bytes == 0 && !d->out_shut) {
        shutdown(d->out_fd, SHUT_WR);
        d->out_shut = true;
    }
    return 0;
}

static inline void rv_relay_loop(rv_dir_state *up, rv_dir_state *dn, int idle_ms) {
    bool act = false;
    (void)rv_dir_flush_ubuf(up);
    (void)rv_dir_flush_ubuf(dn);

    uint64_t last_act = rv_now_ms();
    while (!(up->out_shut && dn->out_shut)) {
        act = false;
        /* Eagerly drain sockets <-> pipes before sleeping in poll */
        if (rv_dir_step_read(up, &act) < 0) break;
        if (rv_dir_step_write(up, &act) < 0) break;
        if (rv_dir_step_read(dn, &act) < 0) break;
        if (rv_dir_step_write(dn, &act) < 0) break;
        if (up->out_shut && dn->out_shut) break;
        if (act) {
            last_act = rv_now_ms();
            continue;
        }

        struct pollfd pfds[2];
        pfds[0].fd = up->in_fd;
        pfds[0].events = 0;
        pfds[0].revents = 0;
        if (!up->in_eof && (up->prelude_skip > 0 ||
                            (up->offset < up->mask_limit && up->ulen < sizeof(up->ubuf)) ||
                            (up->uoff == up->ulen && !up->pipe_full && up->pipe_bytes < up->pipe_cap))) {
            pfds[0].events |= POLLIN;
        }
        if (!dn->out_shut && (dn->uoff < dn->ulen || dn->pipe_bytes > 0)) {
            pfds[0].events |= POLLOUT;
        }

        pfds[1].fd = dn->in_fd;
        pfds[1].events = 0;
        pfds[1].revents = 0;
        if (!dn->in_eof && (dn->prelude_skip > 0 ||
                            (dn->offset < dn->mask_limit && dn->ulen < sizeof(dn->ubuf)) ||
                            (dn->uoff == dn->ulen && !dn->pipe_full && dn->pipe_bytes < dn->pipe_cap))) {
            pfds[1].events |= POLLIN;
        }
        if (!up->out_shut && (up->uoff < up->ulen || up->pipe_bytes > 0)) {
            pfds[1].events |= POLLOUT;
        }

        if (pfds[0].events == 0 && pfds[1].events == 0) break;

        int cur_idle = (up->out_shut || dn->out_shut) ? 15000 : idle_ms;
        int elapsed = (int)(rv_now_ms() - last_act);
        if (elapsed >= cur_idle) break;
        int wait_ms = cur_idle - elapsed;
        if (wait_ms > 15000) wait_ms = 15000;

        int pr = poll(pfds, 2, wait_ms);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) continue;

        if ((pfds[0].revents & (POLLERR | POLLNVAL)) ||
            (pfds[1].revents & (POLLERR | POLLNVAL))) {
            break;
        }
        if (pfds[0].revents & (POLLIN | POLLHUP)) {
            if (rv_dir_step_read(up, &act) < 0) break;
        }
        if (pfds[1].revents & (POLLIN | POLLHUP)) {
            if (rv_dir_step_read(dn, &act) < 0) break;
        }
        if (rv_dir_step_write(up, &act) < 0) break;
        if (rv_dir_step_write(dn, &act) < 0) break;
        if (act) last_act = rv_now_ms();
    }
}

#endif /* RVPN_FAST_COMMON_H */
