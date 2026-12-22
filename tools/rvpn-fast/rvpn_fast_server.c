#define _GNU_SOURCE
#include "rvpn_fast_common.h"
#include <stdatomic.h>

#define MAX_CONNS          1024
#define NONCE_RING_CAP     32768u
#define NONCE_HT_CAP       65536u
#define DNS_CACHE_CAP      1024u
#define DNS_TTL_SEC        300
#define HE_STAGGER_MS      200

typedef struct {
    uint8_t nonce[16];
} rv_nonce_entry;

typedef struct {
    char host[256];
    struct sockaddr_storage v4;
    socklen_t v4len;
    bool has_v4;
    struct sockaddr_storage v6;
    socklen_t v6len;
    bool has_v6;
    bool prefer_v6;
    uint8_t zero_dn_streak;
    time_t expires;
    bool valid;
} rv_dns_entry;

typedef struct {
    struct sockaddr_storage v4;
    socklen_t v4len;
    bool has_v4;
    struct sockaddr_storage v6;
    socklen_t v6len;
    bool has_v6;
    bool prefer_v6;
    uint32_t cache_slot;
    bool from_cache;
} rv_resolved;

static uint8_t g_psk[32];
static char g_decoy_host[256] = "www.samsung.com";
static char g_decoy_port[16] = "443";
static atomic_int g_active_conns = 0;

/* Replay defense structures */
static pthread_mutex_t g_nonce_mu = PTHREAD_MUTEX_INITIALIZER;
static rv_nonce_entry g_nonce_ring[NONCE_RING_CAP];
static uint32_t g_nonce_ht[NONCE_HT_CAP]; /* stores (ring_idx + 1), 0 = empty */
static uint64_t g_nonce_seq = 0;

/* DNS cache structures */
static pthread_mutex_t g_dns_mu = PTHREAD_MUTEX_INITIALIZER;
static rv_dns_entry g_dns_cache[DNS_CACHE_CAP];

static bool host_has_suffix(const char *host, const char *suffix) {
    size_t hlen = strlen(host);
    size_t slen = strlen(suffix);
    if (hlen == slen) return strcasecmp(host, suffix) == 0;
    if (hlen > slen && host[hlen - slen - 1] == '.') {
        return strcasecmp(host + (hlen - slen), suffix) == 0;
    }
    return false;
}

static bool is_youtube_cohort(const char *host) {
    return host_has_suffix(host, "youtube.com") ||
           host_has_suffix(host, "youtu.be") ||
           host_has_suffix(host, "googlevideo.com") ||
           host_has_suffix(host, "youtubei.googleapis.com") ||
           host_has_suffix(host, "youtube.googleapis.com");
}

static inline uint32_t hash16(const uint8_t n[16]) {
    uint64_t a, b;
    memcpy(&a, n, 8);
    memcpy(&b, n + 8, 8);
    uint64_t h = a ^ (b * 0x9e3779b97f4a7c15ull);
    h ^= h >> 30;
    h *= 0xbf58476d1ce4e5b9ull;
    h ^= h >> 27;
    return (uint32_t)(h & (NONCE_HT_CAP - 1u));
}

static void ht_remove_idx(uint32_t target_idx) {
    uint32_t bucket = hash16(g_nonce_ring[target_idx].nonce);
    for (uint32_t step = 0; step < NONCE_HT_CAP; step++) {
        uint32_t pos = (bucket + step) & (NONCE_HT_CAP - 1u);
        uint32_t val = g_nonce_ht[pos];
        if (val == 0) return;
        if (val == target_idx + 1u) {
            /* Backward-shift deletion */
            uint32_t hole = pos;
            for (uint32_t k = 1; k < NONCE_HT_CAP; k++) {
                uint32_t next = (pos + k) & (NONCE_HT_CAP - 1u);
                uint32_t nval = g_nonce_ht[next];
                if (nval == 0) {
                    g_nonce_ht[hole] = 0;
                    return;
                }
                uint32_t home = hash16(g_nonce_ring[nval - 1u].nonce);
                uint32_t dist_cur = (next - home) & (NONCE_HT_CAP - 1u);
                uint32_t dist_hole = (hole - home) & (NONCE_HT_CAP - 1u);
                if (dist_hole < dist_cur) {
                    g_nonce_ht[hole] = nval;
                    hole = next;
                }
            }
            g_nonce_ht[hole] = 0;
            return;
        }
    }
}

/* Returns true if fresh (and inserts it); false if replayed. */
static bool check_and_insert_nonce(const uint8_t crand[32]) {
    pthread_mutex_lock(&g_nonce_mu);
    uint32_t bucket = hash16(crand);
    uint32_t pos = bucket;
    for (uint32_t step = 0; step < NONCE_HT_CAP; step++) {
        pos = (bucket + step) & (NONCE_HT_CAP - 1u);
        uint32_t val = g_nonce_ht[pos];
        if (val == 0) break;
        if (memcmp(g_nonce_ring[val - 1u].nonce, crand, 16) == 0) {
            pthread_mutex_unlock(&g_nonce_mu);
            return false;
        }
    }
    uint32_t ridx = (uint32_t)(g_nonce_seq % NONCE_RING_CAP);
    if (g_nonce_seq >= NONCE_RING_CAP) {
        ht_remove_idx(ridx);
        /* Recompute insertion slot after removal */
        for (uint32_t step = 0; step < NONCE_HT_CAP; step++) {
            pos = (bucket + step) & (NONCE_HT_CAP - 1u);
            if (g_nonce_ht[pos] == 0) break;
        }
    }
    memcpy(g_nonce_ring[ridx].nonce, crand, 16);
    g_nonce_ht[pos] = ridx + 1u;
    g_nonce_seq++;
    pthread_mutex_unlock(&g_nonce_mu);
    return true;
}

static bool is_forbidden_ipv4_host(uint32_t h) {
    if ((h & 0xFF000000u) == 0x00000000u) return true; /* 0.0.0.0/8 */
    if ((h & 0xFF000000u) == 0x0A000000u) return true; /* 10.0.0.0/8 */
    if ((h & 0xFFC00000u) == 0x64400000u) return true; /* 100.64.0.0/10 CGNAT */
    if ((h & 0xFF000000u) == 0x7F000000u) return true; /* 127.0.0.0/8 loopback */
    if ((h & 0xFFFF0000u) == 0xA9FE0000u) return true; /* 169.254.0.0/16 link-local */
    if ((h & 0xFFF00000u) == 0xAC100000u) return true; /* 172.16.0.0/12 */
    if ((h & 0xFFFF0000u) == 0xC0A80000u) return true; /* 192.168.0.0/16 */
    if ((h & 0xFFFE0000u) == 0xC6120000u) return true; /* 198.18.0.0/15 FakeIP */
    if (h >= 0xE0000000u) return true;                 /* multicast / reserved */
    return false;
}

static bool is_forbidden_sa(const struct sockaddr *sa) {
    if (sa->sa_family == AF_INET) {
        const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
        return is_forbidden_ipv4_host(ntohl(sin->sin_addr.s_addr));
    }
    if (sa->sa_family == AF_INET6) {
        const struct sockaddr_in6 *sin6 = (const struct sockaddr_in6 *)sa;
        if (IN6_IS_ADDR_UNSPECIFIED(&sin6->sin6_addr) ||
            IN6_IS_ADDR_LOOPBACK(&sin6->sin6_addr) ||
            IN6_IS_ADDR_LINKLOCAL(&sin6->sin6_addr) ||
            IN6_IS_ADDR_SITELOCAL(&sin6->sin6_addr) ||
            IN6_IS_ADDR_MULTICAST(&sin6->sin6_addr)) {
            return true;
        }
        if ((sin6->sin6_addr.s6_addr[0] & 0xfeu) == 0xfcu) return true; /* fc00::/7 ULA */
        if (IN6_IS_ADDR_V4MAPPED(&sin6->sin6_addr)) {
            uint32_t v4;
            memcpy(&v4, sin6->sin6_addr.s6_addr + 12, 4);
            return is_forbidden_ipv4_host(ntohl(v4));
        }
        return false;
    }
    return true;
}

static uint32_t fnv1a_str(const char *s) {
    uint32_t h = 2166136261u;
    for (; *s; s++) {
        h ^= (uint8_t)tolower((unsigned char)*s);
        h *= 16777619u;
    }
    return h;
}

static void set_sa_port(struct sockaddr_storage *ss, uint16_t port) {
    if (ss->ss_family == AF_INET) {
        ((struct sockaddr_in *)ss)->sin_port = htons(port);
    } else if (ss->ss_family == AF_INET6) {
        ((struct sockaddr_in6 *)ss)->sin6_port = htons(port);
    }
}

static int resolve_host_dual(const char *host, uint16_t port, rv_resolved *out) {
    memset(out, 0, sizeof(*out));
    struct in_addr v4;
    if (inet_pton(AF_INET, host, &v4) == 1) {
        if (is_forbidden_ipv4_host(ntohl(v4.s_addr))) return -1;
        struct sockaddr_in *sin = (struct sockaddr_in *)&out->v4;
        sin->sin_family = AF_INET;
        sin->sin_addr = v4;
        sin->sin_port = htons(port);
        out->v4len = sizeof(*sin);
        out->has_v4 = true;
        return 0;
    }

    struct in6_addr v6;
    if (inet_pton(AF_INET6, host, &v6) == 1) {
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)&out->v6;
        sin6->sin6_family = AF_INET6;
        sin6->sin6_addr = v6;
        sin6->sin6_port = htons(port);
        if (is_forbidden_sa((const struct sockaddr *)sin6)) return -1;
        out->v6len = sizeof(*sin6);
        out->has_v6 = true;
        out->prefer_v6 = true;
        return 0;
    }

    time_t now = time(NULL);
    uint32_t slot = fnv1a_str(host) & (DNS_CACHE_CAP - 1u);

    pthread_mutex_lock(&g_dns_mu);
    if (g_dns_cache[slot].valid && g_dns_cache[slot].expires > now &&
        strcasecmp(g_dns_cache[slot].host, host) == 0) {
        out->v4 = g_dns_cache[slot].v4;
        out->v4len = g_dns_cache[slot].v4len;
        out->has_v4 = g_dns_cache[slot].has_v4;
        out->v6 = g_dns_cache[slot].v6;
        out->v6len = g_dns_cache[slot].v6len;
        out->has_v6 = g_dns_cache[slot].has_v6;
        out->prefer_v6 = g_dns_cache[slot].prefer_v6;
        out->cache_slot = slot;
        out->from_cache = true;
        pthread_mutex_unlock(&g_dns_mu);
        if (out->has_v4) set_sa_port(&out->v4, port);
        if (out->has_v6) set_sa_port(&out->v6, port);
        return 0;
    }
    pthread_mutex_unlock(&g_dns_mu);

    char portbuf[16];
    snprintf(portbuf, sizeof(portbuf), "%u", (unsigned)port);
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo *res = NULL;
    int gai = getaddrinfo(host, portbuf, &hints, &res);
    if (gai != 0 || !res) return -1;

    for (struct addrinfo *p = res; p; p = p->ai_next) {
        if (p->ai_addrlen > sizeof(struct sockaddr_storage) || is_forbidden_sa(p->ai_addr)) {
            continue;
        }
        if (p->ai_family == AF_INET && !out->has_v4) {
            memcpy(&out->v4, p->ai_addr, p->ai_addrlen);
            out->v4len = (socklen_t)p->ai_addrlen;
            out->has_v4 = true;
        } else if (p->ai_family == AF_INET6 && !out->has_v6) {
            memcpy(&out->v6, p->ai_addr, p->ai_addrlen);
            out->v6len = (socklen_t)p->ai_addrlen;
            out->has_v6 = true;
        }
        if (out->has_v4 && out->has_v6) break;
    }
    freeaddrinfo(res);
    if (!out->has_v4 && !out->has_v6) return -1;

    pthread_mutex_lock(&g_dns_mu);
    bool keep_pref = (g_dns_cache[slot].valid &&
                      strcasecmp(g_dns_cache[slot].host, host) == 0)
                         ? g_dns_cache[slot].prefer_v6
                         : out->has_v6;
    snprintf(g_dns_cache[slot].host, sizeof(g_dns_cache[slot].host), "%s", host);
    g_dns_cache[slot].v4 = out->v4;
    g_dns_cache[slot].v4len = out->v4len;
    g_dns_cache[slot].has_v4 = out->has_v4;
    g_dns_cache[slot].v6 = out->v6;
    g_dns_cache[slot].v6len = out->v6len;
    g_dns_cache[slot].has_v6 = out->has_v6;
    g_dns_cache[slot].prefer_v6 = keep_pref;
    g_dns_cache[slot].zero_dn_streak = 0;
    g_dns_cache[slot].expires = now + DNS_TTL_SEC;
    g_dns_cache[slot].valid = true;
    pthread_mutex_unlock(&g_dns_mu);

    out->prefer_v6 = keep_pref;
    out->cache_slot = slot;
    out->from_cache = true;
    return 0;
}

static int start_connect_nb(const struct sockaddr *sa, socklen_t salen,
                            bool try_bbr, bool *connected_now) {
    *connected_now = false;
    int fd = socket(sa->sa_family, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    rv_tune_sock(fd, try_bbr, false);
    int r = connect(fd, sa, salen);
    if (r == 0) {
        *connected_now = true;
        return fd;
    }
    if (errno == EINPROGRESS) return fd;
    close(fd);
    return -1;
}

static void update_prefer_v6(const char *host, const rv_resolved *r, bool win_is_v6) {
    if (is_youtube_cohort(host) || !r->from_cache) return;
    pthread_mutex_lock(&g_dns_mu);
    if (g_dns_cache[r->cache_slot].valid &&
        strcasecmp(g_dns_cache[r->cache_slot].host, host) == 0) {
        g_dns_cache[r->cache_slot].prefer_v6 = win_is_v6;
        g_dns_cache[r->cache_slot].zero_dn_streak = 0;
    }
    pthread_mutex_unlock(&g_dns_mu);
}

static void record_l7_outcome(const char *host, const rv_resolved *r,
                              bool used_v6, uint64_t up_bytes, uint64_t dn_bytes) {
    if (is_youtube_cohort(host)) return;
    if (dn_bytes > 0) {
        if (r->from_cache) {
            pthread_mutex_lock(&g_dns_mu);
            if (g_dns_cache[r->cache_slot].valid &&
                strcasecmp(g_dns_cache[r->cache_slot].host, host) == 0) {
                g_dns_cache[r->cache_slot].zero_dn_streak = 0;
            }
            pthread_mutex_unlock(&g_dns_mu);
        }
        return;
    }
    if (up_bytes == 0 || !r->has_v4 || !r->has_v6) return;
    if (!r->from_cache) return;
    bool should_flip = false;
    pthread_mutex_lock(&g_dns_mu);
    if (g_dns_cache[r->cache_slot].valid &&
        strcasecmp(g_dns_cache[r->cache_slot].host, host) == 0) {
        if (g_dns_cache[r->cache_slot].zero_dn_streak < 255) {
            g_dns_cache[r->cache_slot].zero_dn_streak++;
        }
        if (g_dns_cache[r->cache_slot].zero_dn_streak >= 2) {
            g_dns_cache[r->cache_slot].zero_dn_streak = 0;
            should_flip = true;
        }
    }
    pthread_mutex_unlock(&g_dns_mu);
    if (should_flip) {
        update_prefer_v6(host, r, !used_v6);
    }
}

/* RFC 8305 Happy Eyeballs: try preferred family first, stagger fallback by HE_STAGGER_MS. */
static int connect_happy_eyeballs(const char *host, const rv_resolved *r,
                                  int timeout_ms, bool *used_v6_out) {
    if (!r->has_v4 && !r->has_v6) return -1;
    if (is_youtube_cohort(host)) {
        if (r->has_v4) {
            int fd = rv_connect_nb((const struct sockaddr *)&r->v4, r->v4len, timeout_ms, true, false);
            if (fd >= 0) {
                if (used_v6_out) *used_v6_out = false;
                return fd;
            }
        }
        if (r->has_v6) {
            if (used_v6_out) *used_v6_out = true;
            return rv_connect_nb((const struct sockaddr *)&r->v6, r->v6len, timeout_ms, true, false);
        }
        return -1;
    }
    if (r->has_v4 && !r->has_v6) {
        if (used_v6_out) *used_v6_out = false;
        return rv_connect_nb((const struct sockaddr *)&r->v4, r->v4len, timeout_ms, true, false);
    }
    if (!r->has_v4 && r->has_v6) {
        if (used_v6_out) *used_v6_out = true;
        return rv_connect_nb((const struct sockaddr *)&r->v6, r->v6len, timeout_ms, true, false);
    }

    bool first_is_v6 = r->prefer_v6;
    const struct sockaddr *sa0 = first_is_v6 ? (const struct sockaddr *)&r->v6
                                             : (const struct sockaddr *)&r->v4;
    socklen_t len0 = first_is_v6 ? r->v6len : r->v4len;
    const struct sockaddr *sa1 = first_is_v6 ? (const struct sockaddr *)&r->v4
                                             : (const struct sockaddr *)&r->v6;
    socklen_t len1 = first_is_v6 ? r->v4len : r->v6len;

    bool cnow = false;
    int fd0 = start_connect_nb(sa0, len0, true, &cnow);
    if (fd0 >= 0 && cnow) {
        if (used_v6_out) *used_v6_out = first_is_v6;
        return fd0;
    }

    int fd1 = -1;
    bool started1 = false;
    uint64_t now = rv_now_ms();
    uint64_t deadline = now + (uint64_t)timeout_ms;
    uint64_t stagger_at = (fd0 >= 0) ? (now + HE_STAGGER_MS) : 0;

    while (fd0 >= 0 || !started1 || fd1 >= 0) {
        now = rv_now_ms();
        if (!started1 && now >= stagger_at) {
            started1 = true;
            fd1 = start_connect_nb(sa1, len1, true, &cnow);
            if (fd1 >= 0 && cnow) {
                if (fd0 >= 0) close(fd0);
                update_prefer_v6(host, r, !first_is_v6);
                if (used_v6_out) *used_v6_out = !first_is_v6;
                return fd1;
            }
        }
        if (fd0 < 0 && fd1 < 0) break;
        if (now >= deadline) break;

        int wait_ms = (int)(deadline - now);
        if (!started1 && stagger_at > now && (stagger_at - now) < (uint64_t)wait_ms) {
            wait_ms = (int)(stagger_at - now);
        }

        struct pollfd pfds[2];
        int map_idx[2];
        nfds_t nfds = 0;
        if (fd0 >= 0) {
            pfds[nfds].fd = fd0;
            pfds[nfds].events = POLLOUT;
            pfds[nfds].revents = 0;
            map_idx[nfds++] = 0;
        }
        if (fd1 >= 0) {
            pfds[nfds].fd = fd1;
            pfds[nfds].events = POLLOUT;
            pfds[nfds].revents = 0;
            map_idx[nfds++] = 1;
        }

        int pr = poll(pfds, nfds, wait_ms);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        for (nfds_t i = 0; i < nfds; i++) {
            if (pfds[i].revents == 0) continue;
            int cur_fd = pfds[i].fd;
            int err = 0;
            socklen_t elen = sizeof(err);
            if (getsockopt(cur_fd, SOL_SOCKET, SO_ERROR, &err, &elen) == 0 && err == 0 &&
                !(pfds[i].revents & (POLLERR | POLLHUP | POLLNVAL))) {
                if (map_idx[i] == 0) {
                    if (fd1 >= 0) close(fd1);
                    update_prefer_v6(host, r, first_is_v6);
                    if (used_v6_out) *used_v6_out = first_is_v6;
                    return fd0;
                } else {
                    if (fd0 >= 0) close(fd0);
                    update_prefer_v6(host, r, !first_is_v6);
                    if (used_v6_out) *used_v6_out = !first_is_v6;
                    return fd1;
                }
            }
            close(cur_fd);
            if (map_idx[i] == 0) fd0 = -1;
            else fd1 = -1;
            if (!started1) stagger_at = 0;
        }
    }

    if (fd0 >= 0) close(fd0);
    if (fd1 >= 0) close(fd1);
    return -1;
}

static int read_more(int fd, uint8_t *buf, size_t *len, size_t cap, int timeout_ms) {
    if (*len >= cap) return 0;
    struct pollfd pfd = { .fd = fd, .events = POLLIN };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr <= 0) return -1;
    ssize_t r = recv(fd, buf + *len, cap - *len, 0);
    if (r <= 0) return -1;
    *len += (size_t)r;
    return 1;
}

static void relay_to_decoy(int cfd, const uint8_t *pre_buf, size_t pre_len) {
    rv_resolved dres;
    uint16_t dport = (uint16_t)atoi(g_decoy_port);
    if (dport == 0) dport = 443;
    if (resolve_host_dual(g_decoy_host, dport, &dres) < 0) {
        close(cfd);
        return;
    }
    int dfd = connect_happy_eyeballs(g_decoy_host, &dres, 4000, NULL);
    if (dfd < 0) {
        close(cfd);
        return;
    }
    if (pre_len > 0 && rv_send_all(dfd, pre_buf, pre_len, 4000) < 0) {
        close(dfd);
        close(cfd);
        return;
    }
    uint8_t zero_key[32] = {0};
    uint8_t zero_nonce[12] = {0};
    rv_dir_state up, dn;
    rv_dir_init(&up, cfd, dfd, 0, zero_key, zero_nonce, NULL, 0);
    rv_dir_init(&dn, dfd, cfd, 0, zero_key, zero_nonce, NULL, 0);
    rv_relay_loop(&up, &dn, 30000);
    rv_dir_destroy(&up);
    rv_dir_destroy(&dn);
    close(dfd);
    close(cfd);
}

static void *client_thread(void *arg) {
    int cfd = (int)(intptr_t)arg;
    rv_set_nonblock(cfd);
    rv_tune_sock(cfd, true, false);

    uint8_t pre[8192];
    size_t pre_len = 0;

    /* Wait up to 55s for first bytes so client's pre-warmed socket pool stays valid. */
    if (read_more(cfd, pre, &pre_len, sizeof(pre), 55000) <= 0) {
        close(cfd);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }

    while (pre_len < 5) {
        if (read_more(cfd, pre, &pre_len, sizeof(pre), 5000) <= 0) {
            close(cfd);
            atomic_fetch_sub(&g_active_conns, 1);
            return NULL;
        }
    }

    if (pre[0] != 0x16 || pre[1] != 0x03) {
        relay_to_decoy(cfd, pre, pre_len);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }
    size_t rec_len = ((size_t)pre[3] << 8) | pre[4];
    if (rec_len < 44 || 5u + rec_len > 2048u) {
        relay_to_decoy(cfd, pre, pre_len);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }
    while (pre_len < 5u + rec_len) {
        if (read_more(cfd, pre, &pre_len, sizeof(pre), 5000) <= 0) {
            close(cfd);
            atomic_fetch_sub(&g_active_conns, 1);
            return NULL;
        }
    }

    /* Validate ClientHello auth tag & replay cache */
    if (pre[5] != 0x01 || pre[43] != 32) {
        relay_to_decoy(cfd, pre, pre_len);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }
    const uint8_t *crand = pre + 11;
    const uint8_t *sid = pre + 44;
    uint8_t expected_tag[32];
    rv_compute_auth_tag(g_psk, crand, expected_tag);
    if (rv_ct_memcmp(expected_tag, sid, 32) != 0 || !check_and_insert_nonce(crand)) {
        relay_to_decoy(cfd, pre, pre_len);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }

    size_t pos = 5u + rec_len;

    /* Flight 2 (Server -> Client): Send synthetic TLS 1.3 ServerHello + CCS
     * immediately before waiting for Flight 3 (CCS + encrypted tunnel header),
     * matching strict 2-step TLS 1.3 wire state machine for TSPU compliance. */
    uint8_t srv_prelude[RVPN_SERVER_PRELUDE_LEN];
    rv_build_server_prelude(srv_prelude);
    if (rv_send_all(cfd, srv_prelude, sizeof(srv_prelude), 4000) < 0) {
        close(cfd);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }

    /* Expect 6-byte ChangeCipherSpec + 5-byte AppData header */
    while (pre_len < pos + 11u) {
        if (read_more(cfd, pre, &pre_len, sizeof(pre), 5000) <= 0) {
            close(cfd);
            atomic_fetch_sub(&g_active_conns, 1);
            return NULL;
        }
    }
    if (pre[pos] != 0x14 || pre[pos + 6] != 0x17) {
        close(cfd);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }
    size_t hdr_len = ((size_t)pre[pos + 9] << 8) | pre[pos + 10];
    pos += 11u;
    if (hdr_len < 13u || hdr_len > 300u || pos + hdr_len > sizeof(pre)) {
        close(cfd);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }
    while (pre_len < pos + hdr_len) {
        if (read_more(cfd, pre, &pre_len, sizeof(pre), 5000) <= 0) {
            close(cfd);
            atomic_fetch_sub(&g_active_conns, 1);
            return NULL;
        }
    }

    uint8_t up_key[32], up_nonce[12], dn_key[32], dn_nonce[12];
    rv_derive_keys(g_psk, crand, up_key, up_nonce, dn_key, dn_nonce);

    uint8_t hdr[320];
    memcpy(hdr, pre + pos, hdr_len);
    rv_chacha20_xor(up_key, up_nonce, RVPN_HDR_COUNTER, 0, hdr, hdr_len);
    pos += hdr_len;

    if (hdr[0] != RVPN_MAGIC_0 || hdr[1] != RVPN_MAGIC_1 ||
        hdr[2] != RVPN_MAGIC_2 || hdr[3] != RVPN_MAGIC_3) {
        close(cfd);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }
    uint8_t flags = hdr[4];
    uint8_t atyp = hdr[5];
    uint16_t tport = (uint16_t)(((uint16_t)hdr[6] << 8) | hdr[7]);
    uint8_t alen = hdr[8];
    if (9u + alen > hdr_len || tport == 0) {
        close(cfd);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }

    int tfd = -1;
    char host[256];
    host[0] = '\0';
    rv_resolved r;
    memset(&r, 0, sizeof(r));
    bool has_domain = false;
    bool used_v6 = false;
    if (atyp == RVPN_ATYP_IPV4) {
        if (alen != 4) {
            close(cfd);
            atomic_fetch_sub(&g_active_conns, 1);
            return NULL;
        }
        uint32_t ip_net;
        memcpy(&ip_net, hdr + 9, 4);
        if (is_forbidden_ipv4_host(ntohl(ip_net))) {
            close(cfd);
            atomic_fetch_sub(&g_active_conns, 1);
            return NULL;
        }
        struct sockaddr_in sin;
        memset(&sin, 0, sizeof(sin));
        sin.sin_family = AF_INET;
        sin.sin_addr.s_addr = ip_net;
        sin.sin_port = htons(tport);
        tfd = rv_connect_nb((const struct sockaddr *)&sin, sizeof(sin), 5000, true, false);
    } else if (atyp == RVPN_ATYP_DOMAIN) {
        if (alen == 0 || alen > 253) {
            close(cfd);
            atomic_fetch_sub(&g_active_conns, 1);
            return NULL;
        }
        memcpy(host, hdr + 9, alen);
        host[alen] = '\0';
        if (resolve_host_dual(host, tport, &r) < 0) {
            close(cfd);
            atomic_fetch_sub(&g_active_conns, 1);
            return NULL;
        }
        has_domain = true;
        tfd = connect_happy_eyeballs(host, &r, 5000, &used_v6);
    } else {
        close(cfd);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }

    if (tfd < 0) {
        close(cfd);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }

    uint64_t mlim = (flags & RVPN_FLAG_FULL_XOR) ? UINT64_MAX : (uint64_t)RVPN_MASK_LIMIT;
    uint8_t ks_up[RVPN_MASK_LIMIT], ks_dn[RVPN_MASK_LIMIT];
    rv_dir_state up, dn;
    rv_dir_init(&up, cfd, tfd, mlim, up_key, up_nonce,
                (mlim == RVPN_MASK_LIMIT) ? ks_up : NULL, 0);
    rv_dir_init(&dn, tfd, cfd, mlim, dn_key, dn_nonce,
                (mlim == RVPN_MASK_LIMIT) ? ks_dn : NULL, 0);

    size_t leftover = pre_len - pos;
    if (leftover > 0) {
        if (rv_dir_feed_prebuf(&up, pre + pos, leftover, true) < 0) {
            rv_dir_destroy(&up);
            rv_dir_destroy(&dn);
            close(tfd);
            close(cfd);
            atomic_fetch_sub(&g_active_conns, 1);
            return NULL;
        }
    }

    rv_relay_loop(&up, &dn, 300000);
    /* L7/TLS blackhole self-healing: 2 consecutive zero-response streams flip family. */
    if (has_domain && (dn.offset > 0 || (up.offset > 0 && dn.offset == 0))) {
        record_l7_outcome(host, &r, used_v6, up.offset, dn.offset);
    }
    rv_dir_destroy(&up);
    rv_dir_destroy(&dn);
    close(tfd);
    close(cfd);
    atomic_fetch_sub(&g_active_conns, 1);
    return NULL;
}

static void parse_host_port(const char *s, char *host, size_t hcap, char *port, size_t pcap) {
    const char *colon = strrchr(s, ':');
    if (colon && colon != s) {
        size_t hlen = (size_t)(colon - s);
        if (hlen >= hcap) hlen = hcap - 1;
        memcpy(host, s, hlen);
        host[hlen] = '\0';
        snprintf(port, pcap, "%s", colon + 1);
    } else {
        snprintf(host, hcap, "0.0.0.0");
        snprintf(port, pcap, "%s", s);
    }
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    struct rlimit rl = { 65536, 65536 };
    setrlimit(RLIMIT_NOFILE, &rl);

    const char *listen_arg = "0.0.0.0:2053";
    const char *key_path = "/etc/rvpn-fast/fast.key";
    const char *dest_arg = "www.samsung.com:443";

    for (int i = 1; i < argc; i++) {
        if ((strcmp(argv[i], "--listen") == 0 || strcmp(argv[i], "-l") == 0) && i + 1 < argc) {
            listen_arg = argv[++i];
        } else if ((strcmp(argv[i], "--key") == 0 || strcmp(argv[i], "-k") == 0) && i + 1 < argc) {
            key_path = argv[++i];
        } else if ((strcmp(argv[i], "--dest") == 0 || strcmp(argv[i], "-d") == 0) && i + 1 < argc) {
            dest_arg = argv[++i];
        }
    }

    if (rv_load_psk_file(key_path, g_psk) < 0) {
        fprintf(stderr, "rvpn-fast-server: failed to load 64-hex PSK from %s\n", key_path);
        return 1;
    }

    char lhost[64], lport[16];
    parse_host_port(listen_arg, lhost, sizeof(lhost), lport, sizeof(lport));
    parse_host_port(dest_arg, g_decoy_host, sizeof(g_decoy_host), g_decoy_port, sizeof(g_decoy_port));

    int lfd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (lfd < 0) { perror("socket"); return 1; }
    int one = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
#ifdef SO_REUSEPORT
    setsockopt(lfd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));
#endif

    struct sockaddr_in lsa;
    memset(&lsa, 0, sizeof(lsa));
    lsa.sin_family = AF_INET;
    lsa.sin_port = htons((uint16_t)atoi(lport));
    if (inet_pton(AF_INET, lhost, &lsa.sin_addr) != 1) {
        lsa.sin_addr.s_addr = INADDR_ANY;
    }
    if (bind(lfd, (struct sockaddr *)&lsa, sizeof(lsa)) < 0) {
        perror("bind");
        close(lfd);
        return 1;
    }
    if (listen(lfd, 1024) < 0) {
        perror("listen");
        close(lfd);
        return 1;
    }

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&attr, 98304);

    fprintf(stderr, "rvpn-fast-server listening on %s:%s decoy=%s:%s\n",
            lhost, lport, g_decoy_host, g_decoy_port);

    for (;;) {
        int cfd = accept4(lfd, NULL, NULL, SOCK_CLOEXEC);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            struct timespec ts = { 0, 10000000L };
            nanosleep(&ts, NULL);
            continue;
        }
        int cur = atomic_load(&g_active_conns);
        if (cur >= MAX_CONNS) {
            close(cfd);
            continue;
        }
        atomic_fetch_add(&g_active_conns, 1);
        pthread_t th;
        if (pthread_create(&th, &attr, client_thread, (void *)(intptr_t)cfd) != 0) {
            atomic_fetch_sub(&g_active_conns, 1);
            close(cfd);
        }
    }
}
