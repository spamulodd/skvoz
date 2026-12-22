#define _GNU_SOURCE
#include "rvpn_fast_common.h"
#include <stdatomic.h>

#define MAX_CONNS     512
#define WARM_POOL_SZ  4
#define WARM_MAX_MS   12000ull

typedef struct {
    uint32_t net;
    uint32_t mask;
} rv_cidr_rule;

typedef struct {
    char **domains;
    size_t n_domains;
    rv_cidr_rule *cidrs;
    size_t n_cidrs;
} rv_delegate_table;

typedef struct {
    int fd;
    uint64_t born_ms;
} rv_warm_sock;

static uint8_t g_psk[32];
static char g_sni[256] = "www.samsung.com";
static struct sockaddr_in g_srv_sa;
static struct sockaddr_in g_socks_sa;
static bool g_has_socks = true;
static uint16_t g_listen_port = 12347;

static char g_dom_path[256] = "/tmp/rvpn/fast-delegate-domains.txt";
static char g_cidr_path[256] = "/tmp/rvpn/fast-delegate-cidrs.txt";

static pthread_rwlock_t g_rules_rw = PTHREAD_RWLOCK_INITIALIZER;
static rv_delegate_table g_rules = { NULL, 0, NULL, 0 };
static volatile sig_atomic_t g_reload_flag = 0;

static pthread_mutex_t g_pool_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_pool_cond = PTHREAD_COND_INITIALIZER;
static rv_warm_sock g_pool[WARM_POOL_SZ];
static int g_pool_count = 0;
static volatile sig_atomic_t g_running = 1;

static atomic_int g_active_conns = 0;
static atomic_int g_fail_streak = 0;
static atomic_uint g_circuit_until_sec = 0;

static inline uint32_t rv_now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint32_t)ts.tv_sec;
}

static void on_sighup(int sig) {
    (void)sig;
    g_reload_flag = 1;
}

static void parse_host_port_v4(const char *s, char *host, size_t hcap, uint16_t *port, const char *def_host) {
    const char *colon = strrchr(s, ':');
    if (colon && colon != s) {
        size_t hlen = (size_t)(colon - s);
        if (hlen >= hcap) hlen = hcap - 1;
        memcpy(host, s, hlen);
        host[hlen] = '\0';
        *port = (uint16_t)atoi(colon + 1);
    } else {
        snprintf(host, hcap, "%s", def_host);
        *port = (uint16_t)atoi(s);
    }
}

static void free_delegate_table(rv_delegate_table *t) {
    for (size_t i = 0; i < t->n_domains; i++) free(t->domains[i]);
    free(t->domains);
    free(t->cidrs);
    t->domains = NULL;
    t->n_domains = 0;
    t->cidrs = NULL;
    t->n_cidrs = 0;
}

static void load_delegate_tables(void) {
    rv_delegate_table nt = { NULL, 0, NULL, 0 };
    size_t dcap = 0, ccap = 0;

    FILE *fd = fopen(g_dom_path, "r");
    if (fd) {
        char line[512];
        while (fgets(line, sizeof(line), fd)) {
            char *p = line;
            char *hash = strchr(p, '#');
            if (hash) *hash = '\0';
            while (*p && isspace((unsigned char)*p)) p++;
            size_t l = strlen(p);
            while (l > 0 && isspace((unsigned char)p[l - 1])) p[--l] = '\0';
            if (l == 0) continue;
            rv_lowercase(p);
            if (nt.n_domains == dcap) {
                dcap = dcap ? dcap * 2 : 64;
                char **tmp = realloc(nt.domains, dcap * sizeof(char *));
                if (!tmp) break;
                nt.domains = tmp;
            }
            nt.domains[nt.n_domains] = strdup(p);
            if (nt.domains[nt.n_domains]) nt.n_domains++;
        }
        fclose(fd);
    }

    FILE *fc = fopen(g_cidr_path, "r");
    if (fc) {
        char line[128];
        while (fgets(line, sizeof(line), fc)) {
            char *p = line;
            char *hash = strchr(p, '#');
            if (hash) *hash = '\0';
            while (*p && isspace((unsigned char)*p)) p++;
            size_t l = strlen(p);
            while (l > 0 && isspace((unsigned char)p[l - 1])) p[--l] = '\0';
            char *sl = strchr(p, '/');
            if (!sl) continue;
            *sl = '\0';
            int pfx = atoi(sl + 1);
            if (pfx < 0 || pfx > 32) continue;
            struct in_addr addr;
            if (inet_pton(AF_INET, p, &addr) != 1) continue;
            uint32_t mask = (pfx == 0) ? 0u : (~0u << (32 - pfx));
            uint32_t net = ntohl(addr.s_addr) & mask;
            if (nt.n_cidrs == ccap) {
                ccap = ccap ? ccap * 2 : 32;
                rv_cidr_rule *tmp = realloc(nt.cidrs, ccap * sizeof(rv_cidr_rule));
                if (!tmp) break;
                nt.cidrs = tmp;
            }
            nt.cidrs[nt.n_cidrs].net = net;
            nt.cidrs[nt.n_cidrs].mask = mask;
            nt.n_cidrs++;
        }
        fclose(fc);
    }

    pthread_rwlock_wrlock(&g_rules_rw);
    rv_delegate_table old = g_rules;
    g_rules = nt;
    pthread_rwlock_unlock(&g_rules_rw);
    free_delegate_table(&old);
}

static bool should_delegate(uint32_t orig_ip_host, const char *host) {
    if (g_reload_flag) {
        g_reload_flag = 0;
        load_delegate_tables();
    }
    /* Synthetic Patreon pool 198.19.0.0/16 */
    if ((orig_ip_host & 0xFFFF0000u) == 0xC6130000u) return true;
    /* FakeIP 198.18.0.0/16 without sniffed SNI/Host -> let sing-box cache.db resolve */
    if ((orig_ip_host & 0xFFFF0000u) == 0xC6120000u && host[0] == '\0') return true;

    bool match = false;
    pthread_rwlock_rdlock(&g_rules_rw);
    for (size_t i = 0; i < g_rules.n_cidrs; i++) {
        if ((orig_ip_host & g_rules.cidrs[i].mask) == g_rules.cidrs[i].net) {
            match = true;
            break;
        }
    }
    if (!match && host[0] != '\0') {
        /* Keep YouTube avatar/asset hosts on rvpn-fast despite generic googleusercontent.com rule. */
        if (strcmp(host, "yt3.googleusercontent.com") == 0 ||
            strcmp(host, "yt4.googleusercontent.com") == 0) {
            pthread_rwlock_unlock(&g_rules_rw);
            return false;
        }
        size_t hlen = strlen(host);
        for (size_t i = 0; i < g_rules.n_domains; i++) {
            const char *d = g_rules.domains[i];
            size_t dlen = strlen(d);
            if (hlen == dlen) {
                if (strcmp(host, d) == 0) { match = true; break; }
            } else if (hlen > dlen) {
                if (host[hlen - dlen - 1] == '.' &&
                    strcmp(host + (hlen - dlen), d) == 0) {
                    match = true;
                    break;
                }
            }
        }
    }
    pthread_rwlock_unlock(&g_rules_rw);
    return match;
}

static bool warm_sock_alive(int fd) {
    uint8_t tmp;
    ssize_t r = recv(fd, &tmp, 1, MSG_PEEK | MSG_DONTWAIT);
    if (r == -1 && (errno == EAGAIN || errno == EWOULDBLOCK)) return true;
    return false;
}

static int pool_pop(void) {
    uint64_t now = rv_now_ms();
    int chosen = -1;
    pthread_mutex_lock(&g_pool_mu);
    while (g_pool_count > 0) {
        rv_warm_sock ws = g_pool[--g_pool_count];
        if (now - ws.born_ms < WARM_MAX_MS && warm_sock_alive(ws.fd)) {
            chosen = ws.fd;
            break;
        }
        close(ws.fd);
    }
    pthread_cond_signal(&g_pool_cond);
    pthread_mutex_unlock(&g_pool_mu);
    return chosen;
}

static void *pool_maintainer(void *arg) {
    (void)arg;
    while (g_running) {
        bool cb_open = (rv_now_sec() < atomic_load(&g_circuit_until_sec));
        pthread_mutex_lock(&g_pool_mu);
        uint64_t now = rv_now_ms();
        /* Prune expired or post-circuit-breaker sockets */
        int keep = 0;
        for (int i = 0; i < g_pool_count; i++) {
            if (!cb_open && now - g_pool[i].born_ms < WARM_MAX_MS && warm_sock_alive(g_pool[i].fd)) {
                g_pool[keep++] = g_pool[i];
            } else {
                close(g_pool[i].fd);
            }
        }
        g_pool_count = keep;
        int need = cb_open ? 0 : (WARM_POOL_SZ - g_pool_count);
        pthread_mutex_unlock(&g_pool_mu);

        if (need > 0 && !cb_open) {
            int fd = rv_connect_nb((struct sockaddr *)&g_srv_sa, sizeof(g_srv_sa), 2500, false, true);
            if (fd >= 0) {
                pthread_mutex_lock(&g_pool_mu);
                if (g_pool_count < WARM_POOL_SZ) {
                    g_pool[g_pool_count].fd = fd;
                    g_pool[g_pool_count].born_ms = rv_now_ms();
                    g_pool_count++;
                } else {
                    close(fd);
                }
                pthread_mutex_unlock(&g_pool_mu);
                continue;
            }
        }

        pthread_mutex_lock(&g_pool_mu);
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        long ns = ts.tv_nsec + (need > 0 ? 800000000L : 500000000L);
        ts.tv_sec += ns / 1000000000L;
        ts.tv_nsec = ns % 1000000000L;
        pthread_cond_timedwait(&g_pool_cond, &g_pool_mu, &ts);
        pthread_mutex_unlock(&g_pool_mu);
    }
    return NULL;
}

static int recv_exactly(int fd, uint8_t *buf, size_t need, int timeout_ms) {
    size_t got = 0;
    uint64_t deadline = rv_now_ms() + (uint64_t)timeout_ms;
    while (got < need) {
        ssize_t r = recv(fd, buf + got, need - got, MSG_DONTWAIT);
        if (r > 0) {
            got += (size_t)r;
            continue;
        }
        if (r == 0) return -1;
        if (errno == EINTR) continue;
        if (errno != EAGAIN && errno != EWOULDBLOCK) return -1;
        int rem = (int)((int64_t)deadline - (int64_t)rv_now_ms());
        if (rem <= 0) return -1;
        struct pollfd pfd = { .fd = fd, .events = POLLIN };
        if (poll(&pfd, 1, rem) <= 0) return -1;
    }
    return 0;
}

static void delegate_to_singbox(int lan_fd, const struct sockaddr_in *orig_sin,
                                const uint8_t *init_buf, size_t init_len) {
    if (!g_has_socks) {
        close(lan_fd);
        return;
    }
    int sfd = rv_connect_nb((struct sockaddr *)&g_socks_sa, sizeof(g_socks_sa), 3000, false, true);
    if (sfd < 0) {
        close(lan_fd);
        return;
    }

    uint8_t greet[3] = { 0x05, 0x01, 0x00 };
    if (rv_send_all(sfd, greet, 3, 2000) < 0) {
        close(sfd); close(lan_fd); return;
    }
    uint8_t gresp[2];
    if (recv_exactly(sfd, gresp, 2, 2000) < 0 || gresp[0] != 0x05 || gresp[1] != 0x00) {
        close(sfd); close(lan_fd); return;
    }

    uint8_t req[10];
    req[0] = 0x05; req[1] = 0x01; req[2] = 0x00; req[3] = 0x01;
    memcpy(req + 4, &orig_sin->sin_addr.s_addr, 4);
    memcpy(req + 8, &orig_sin->sin_port, 2);
    if (rv_send_all(sfd, req, 10, 2000) < 0) {
        close(sfd); close(lan_fd); return;
    }

    uint8_t rep[4];
    if (recv_exactly(sfd, rep, 4, 4000) < 0 || rep[0] != 0x05 || rep[1] != 0x00) {
        close(sfd); close(lan_fd); return;
    }
    uint8_t junk[260];
    if (rep[3] == 0x01) {
        if (recv_exactly(sfd, junk, 6, 2000) < 0) { close(sfd); close(lan_fd); return; }
    } else if (rep[3] == 0x03) {
        uint8_t dlen;
        if (recv_exactly(sfd, &dlen, 1, 2000) < 0) { close(sfd); close(lan_fd); return; }
        if (recv_exactly(sfd, junk, (size_t)dlen + 2u, 2000) < 0) { close(sfd); close(lan_fd); return; }
    } else if (rep[3] == 0x04) {
        if (recv_exactly(sfd, junk, 18, 2000) < 0) { close(sfd); close(lan_fd); return; }
    } else {
        close(sfd); close(lan_fd); return;
    }

    if (init_len > 0 && rv_send_all(sfd, init_buf, init_len, 4000) < 0) {
        close(sfd); close(lan_fd); return;
    }

    uint8_t zkey[32] = {0};
    uint8_t znonce[12] = {0};
    rv_dir_state up, dn;
    rv_dir_init(&up, lan_fd, sfd, 0, zkey, znonce, NULL, 0);
    rv_dir_init(&dn, sfd, lan_fd, 0, zkey, znonce, NULL, 0);
    rv_relay_loop(&up, &dn, 300000);
    rv_dir_destroy(&up);
    rv_dir_destroy(&dn);
    close(sfd);
    close(lan_fd);
}

static int send_iov_all(int fd, struct iovec *iov, int iovcnt, int timeout_ms) {
    uint64_t deadline = rv_now_ms() + (uint64_t)timeout_ms;
    int idx = 0;
    while (idx < iovcnt) {
        ssize_t w = writev(fd, iov + idx, iovcnt - idx);
        if (w > 0) {
            size_t rem = (size_t)w;
            while (idx < iovcnt && rem > 0) {
                if (rem >= iov[idx].iov_len) {
                    rem -= iov[idx].iov_len;
                    idx++;
                } else {
                    iov[idx].iov_base = (uint8_t *)iov[idx].iov_base + rem;
                    iov[idx].iov_len -= rem;
                    rem = 0;
                }
            }
            continue;
        }
        if (w < 0 && errno == EINTR) continue;
        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            int rem = (int)((int64_t)deadline - (int64_t)rv_now_ms());
            if (rem <= 0) return -1;
            struct pollfd pfd = { .fd = fd, .events = POLLOUT };
            if (poll(&pfd, 1, rem) <= 0) return -1;
            continue;
        }
        return -1;
    }
    return 0;
}

static void *conn_thread(void *arg) {
    int lan_fd = (int)(intptr_t)arg;
    rv_set_nonblock(lan_fd);
    rv_tune_sock(lan_fd, false, false);

    struct sockaddr_in orig_sin;
    socklen_t olen = sizeof(orig_sin);
    memset(&orig_sin, 0, sizeof(orig_sin));
    if (getsockopt(lan_fd, SOL_IP, SO_ORIGINAL_DST, &orig_sin, &olen) < 0 ||
        orig_sin.sin_family != AF_INET) {
        close(lan_fd);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }

    uint32_t orig_ip_host = ntohl(orig_sin.sin_addr.s_addr);
    uint16_t orig_port = ntohs(orig_sin.sin_port);
    if (orig_port == 0) {
        close(lan_fd);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }

    /* Self-loop guard */
    struct sockaddr_in loc_sin;
    socklen_t llen = sizeof(loc_sin);
    if (getsockname(lan_fd, (struct sockaddr *)&loc_sin, &llen) == 0 &&
        orig_port == g_listen_port &&
        (orig_ip_host == ntohl(loc_sin.sin_addr.s_addr) || (orig_ip_host & 0xFF000000u) == 0x7F000000u)) {
        close(lan_fd);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }
    if (orig_ip_host == ntohl(g_srv_sa.sin_addr.s_addr) &&
        orig_port == ntohs(g_srv_sa.sin_port)) {
        close(lan_fd);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }

    /* Sniff up to 4096 bytes of initial client payload (TLS ClientHello / HTTP req) */
    uint8_t init_buf[RVPN_MASK_LIMIT];
    size_t init_len = 0;
    struct pollfd pfd = { .fd = lan_fd, .events = POLLIN };
    int pr = poll(&pfd, 1, 250);
    if (pr > 0) {
        ssize_t r = recv(lan_fd, init_buf, sizeof(init_buf), MSG_DONTWAIT);
        if (r == 0) {
            close(lan_fd);
            atomic_fetch_sub(&g_active_conns, 1);
            return NULL;
        }
        if (r > 0) {
            init_len = (size_t)r;
            if (init_buf[0] == 0x16 && init_len >= 5) {
                size_t want = 5u + (((size_t)init_buf[3] << 8) | init_buf[4]);
                if (want <= sizeof(init_buf)) {
                    uint64_t dl = rv_now_ms() + 80ull;
                    while (init_len < want) {
                        int rem = (int)((int64_t)dl - (int64_t)rv_now_ms());
                        if (rem <= 0) break;
                        struct pollfd p2 = { .fd = lan_fd, .events = POLLIN };
                        if (poll(&p2, 1, rem) <= 0) break;
                        ssize_t r2 = recv(lan_fd, init_buf + init_len, want - init_len, MSG_DONTWAIT);
                        if (r2 > 0) init_len += (size_t)r2;
                        else break;
                    }
                }
            }
        }
    }

    char host[256];
    host[0] = '\0';
    if (init_len > 0) {
        if (!rv_extract_tls_sni(init_buf, init_len, host, sizeof(host))) {
            (void)rv_extract_http_host(init_buf, init_len, host, sizeof(host));
        }
    }

    if (should_delegate(orig_ip_host, host) ||
        rv_now_sec() < atomic_load(&g_circuit_until_sec)) {
        delegate_to_singbox(lan_fd, &orig_sin, init_buf, init_len);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }

    bool full_xor = (orig_port != 443 || init_len == 0 || init_buf[0] != 0x16);
    uint64_t mlim = full_xor ? UINT64_MAX : (uint64_t)RVPN_MASK_LIMIT;

    bool use_domain = ((orig_ip_host & 0xFFFF0000u) == 0xC6120000u && host[0] != '\0');
    uint8_t atyp = use_domain ? RVPN_ATYP_DOMAIN : RVPN_ATYP_IPV4;
    uint8_t alen = use_domain ? (uint8_t)strlen(host) : 4u;

    static const uint8_t ccs[6] = { 0x14, 0x03, 0x03, 0x00, 0x01, 0x01 };

    uint8_t ks_up[RVPN_MASK_LIMIT], ks_dn[RVPN_MASK_LIMIT];
    rv_dir_state up, dn;
    uint8_t masked_init[RVPN_MASK_LIMIT];

    bool sent_ok = false;
    bool fresh_failed = false;
    int wfd = -1;
    for (int attempt = 0; attempt < 2; attempt++) {
        bool from_pool = (attempt == 0);
        wfd = from_pool ? pool_pop() : -1;
        if (wfd < 0) {
            from_pool = false;
            wfd = rv_connect_nb((struct sockaddr *)&g_srv_sa, sizeof(g_srv_sa), 2500, false, true);
            if (wfd < 0) {
                fresh_failed = true;
                break;
            }
        }

        uint8_t rnd64[64];
        if (rv_rand_bytes(rnd64, sizeof(rnd64)) < 0) {
            close(wfd); wfd = -1; break;
        }
        const uint8_t *crand = rnd64;
        const uint8_t *dummy_ks = rnd64 + 32;

        uint8_t auth_tag[32];
        rv_compute_auth_tag(g_psk, crand, auth_tag);

        uint8_t up_key[32], up_nonce[12], dn_key[32], dn_nonce[12];
        rv_derive_keys(g_psk, crand, up_key, up_nonce, dn_key, dn_nonce);

        uint8_t ch_buf[600];
        size_t ch_len = rv_build_tls_client_hello(ch_buf, sizeof(ch_buf), g_sni, crand, auth_tag, dummy_ks);
        if (ch_len == 0) {
            close(wfd); wfd = -1; break;
        }

        /* Flight 1: Strictly standard TLS 1.3 ClientHello only */
        if (rv_send_all(wfd, ch_buf, ch_len, 2000) < 0) {
            close(wfd); wfd = -1;
            if (!from_pool) { fresh_failed = true; break; }
            continue;
        }

        /* Flight 2: Verify ServerHello + CCS within 3.5s before sending tunnel payload */
        uint8_t srv_pre[RVPN_SERVER_PRELUDE_LEN];
        if (recv_exactly(wfd, srv_pre, sizeof(srv_pre), 3500) < 0 ||
            srv_pre[0] != 0x16 || srv_pre[1] != 0x03) {
            close(wfd); wfd = -1;
            if (!from_pool) { fresh_failed = true; break; }
            continue;
        }

        atomic_store(&g_fail_streak, 0);

        uint8_t hdr[280];
        hdr[0] = RVPN_MAGIC_0; hdr[1] = RVPN_MAGIC_1; hdr[2] = RVPN_MAGIC_2; hdr[3] = RVPN_MAGIC_3;
        hdr[4] = full_xor ? RVPN_FLAG_FULL_XOR : 0u;
        hdr[5] = atyp;
        hdr[6] = (uint8_t)((orig_port >> 8) & 0xffu);
        hdr[7] = (uint8_t)(orig_port & 0xffu);
        hdr[8] = alen;
        if (use_domain) {
            memcpy(hdr + 9, host, alen);
        } else {
            memcpy(hdr + 9, &orig_sin.sin_addr.s_addr, 4);
        }
        size_t hdr_len = 9u + alen;
        rv_chacha20_xor(up_key, up_nonce, RVPN_HDR_COUNTER, 0, hdr, hdr_len);

        uint8_t app_hdr[5] = {
            0x17, 0x03, 0x03,
            (uint8_t)((hdr_len >> 8) & 0xffu),
            (uint8_t)(hdr_len & 0xffu)
        };

        rv_dir_init(&up, lan_fd, wfd, mlim, up_key, up_nonce,
                    (mlim == RVPN_MASK_LIMIT) ? ks_up : NULL, 0);
        rv_dir_init(&dn, wfd, lan_fd, mlim, dn_key, dn_nonce,
                    (mlim == RVPN_MASK_LIMIT) ? ks_dn : NULL, 0);

        if (init_len > 0) {
            memcpy(masked_init, init_buf, init_len);
            rv_dir_apply_mask(&up, masked_init, init_len, 0);
        }
        up.offset = init_len;

        /* Flight 3: CCS + encrypted tunnel header + masked initial client bytes */
        struct iovec iov[4];
        int iovcnt = 3;
        iov[0].iov_base = (void *)ccs; iov[0].iov_len = sizeof(ccs);
        iov[1].iov_base = app_hdr;     iov[1].iov_len = sizeof(app_hdr);
        iov[2].iov_base = hdr;         iov[2].iov_len = hdr_len;
        if (init_len > 0) {
            iov[3].iov_base = masked_init;
            iov[3].iov_len = init_len;
            iovcnt = 4;
        }
        if (send_iov_all(wfd, iov, iovcnt, 3000) == 0) {
            sent_ok = true;
            break;
        }
        rv_dir_destroy(&up);
        rv_dir_destroy(&dn);
        close(wfd);
        wfd = -1;
        fresh_failed = true;
        break;
    }

    if (!sent_ok || wfd < 0) {
        if (fresh_failed) {
            int streak = atomic_fetch_add(&g_fail_streak, 1) + 1;
            if (streak >= 5) {
                atomic_store(&g_circuit_until_sec, rv_now_sec() + 20u);
                atomic_store(&g_fail_streak, 0);
                fprintf(stderr, "rvpn-fast-client: handshake failed %d times, opening 20s circuit breaker -> sing-box\n", streak);
            }
        }
        delegate_to_singbox(lan_fd, &orig_sin, init_buf, init_len);
        atomic_fetch_sub(&g_active_conns, 1);
        return NULL;
    }

    rv_relay_loop(&up, &dn, 300000);
    rv_dir_destroy(&up);
    rv_dir_destroy(&dn);
    close(wfd);
    close(lan_fd);
    atomic_fetch_sub(&g_active_conns, 1);
    return NULL;
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sighup;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGHUP, &sa, NULL);

    struct rlimit rl = { 8192, 8192 };
    setrlimit(RLIMIT_NOFILE, &rl);

    const char *listen_arg = "0.0.0.0:12347";
    const char *server_arg = NULL;
    const char *key_path = "/etc/rvpn/fast.key";
    const char *socks_arg = "127.0.0.1:10808";
    const char *pid_path = NULL;

    for (int i = 1; i < argc; i++) {
        if ((strcmp(argv[i], "--listen") == 0 || strcmp(argv[i], "-l") == 0) && i + 1 < argc) {
            listen_arg = argv[++i];
        } else if ((strcmp(argv[i], "--server") == 0 || strcmp(argv[i], "-s") == 0) && i + 1 < argc) {
            server_arg = argv[++i];
        } else if ((strcmp(argv[i], "--key") == 0 || strcmp(argv[i], "-k") == 0) && i + 1 < argc) {
            key_path = argv[++i];
        } else if (strcmp(argv[i], "--sni") == 0 && i + 1 < argc) {
            snprintf(g_sni, sizeof(g_sni), "%s", argv[++i]);
        } else if (strcmp(argv[i], "--socks") == 0 && i + 1 < argc) {
            socks_arg = argv[++i];
        } else if (strcmp(argv[i], "--delegate-domains") == 0 && i + 1 < argc) {
            snprintf(g_dom_path, sizeof(g_dom_path), "%s", argv[++i]);
        } else if (strcmp(argv[i], "--delegate-cidrs") == 0 && i + 1 < argc) {
            snprintf(g_cidr_path, sizeof(g_cidr_path), "%s", argv[++i]);
        } else if (strcmp(argv[i], "--pidfile") == 0 && i + 1 < argc) {
            pid_path = argv[++i];
        }
    }

    if (!server_arg || !*server_arg) {
        fprintf(stderr, "rvpn-fast-client: --server IP:PORT required\n");
        return 1;
    }
    if (rv_load_psk_file(key_path, g_psk) < 0) {
        fprintf(stderr, "rvpn-fast-client: failed to load 64-hex PSK from %s\n", key_path);
        return 1;
    }

    char lhost[64], shost[128], khost[64];
    uint16_t sport = 2053, kport = 10808;
    parse_host_port_v4(listen_arg, lhost, sizeof(lhost), &g_listen_port, "0.0.0.0");
    parse_host_port_v4(server_arg, shost, sizeof(shost), &sport, "127.0.0.1");
    parse_host_port_v4(socks_arg, khost, sizeof(khost), &kport, "127.0.0.1");

    memset(&g_srv_sa, 0, sizeof(g_srv_sa));
    g_srv_sa.sin_family = AF_INET;
    g_srv_sa.sin_port = htons(sport);
    if (inet_pton(AF_INET, shost, &g_srv_sa.sin_addr) != 1) {
        struct addrinfo hints, *res = NULL;
        memset(&hints, 0, sizeof(hints));
        hints.ai_family = AF_INET;
        if (getaddrinfo(shost, NULL, &hints, &res) == 0 && res) {
            g_srv_sa.sin_addr = ((struct sockaddr_in *)res->ai_addr)->sin_addr;
            freeaddrinfo(res);
        } else {
            fprintf(stderr, "rvpn-fast-client: bad server addr %s\n", shost);
            return 1;
        }
    }

    memset(&g_socks_sa, 0, sizeof(g_socks_sa));
    g_socks_sa.sin_family = AF_INET;
    g_socks_sa.sin_port = htons(kport);
    if (inet_pton(AF_INET, khost, &g_socks_sa.sin_addr) != 1) {
        g_has_socks = false;
    }

    load_delegate_tables();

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
    lsa.sin_port = htons(g_listen_port);
    if (inet_pton(AF_INET, lhost, &lsa.sin_addr) != 1) {
        lsa.sin_addr.s_addr = INADDR_ANY;
    }
    if (bind(lfd, (struct sockaddr *)&lsa, sizeof(lsa)) < 0) {
        perror("bind");
        close(lfd);
        return 1;
    }
    if (listen(lfd, 512) < 0) {
        perror("listen");
        close(lfd);
        return 1;
    }

    if (pid_path && *pid_path) {
        FILE *pf = fopen(pid_path, "w");
        if (pf) {
            fprintf(pf, "%ld\n", (long)getpid());
            fclose(pf);
        }
    }

    pthread_t pth;
    pthread_create(&pth, NULL, pool_maintainer, NULL);
    pthread_detach(pth);

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&attr, 131072);

    fprintf(stderr, "rvpn-fast-client on %s:%u -> %s:%u (sni=%s, socks=%s)\n",
            lhost, (unsigned)g_listen_port, shost, (unsigned)sport, g_sni, socks_arg);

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
        if (pthread_create(&th, &attr, conn_thread, (void *)(intptr_t)cfd) != 0) {
            atomic_fetch_sub(&g_active_conns, 1);
            close(cfd);
        }
    }
}
