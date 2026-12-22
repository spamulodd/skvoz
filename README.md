# skvoz

Hybrid policy-based routing engine for **OpenWrt**. LAN traffic is classified across **DIRECT**, **DPI filtering** (`zapret` / `nfqws`), **selective VPN** (`sing-box` with FakeIP + CIDR + role-based routing), and an optional **kernel WireGuard bulk path** (`nftables`, `TPROXY`, OpenWrt 24+/25.x).

Repository: https://github.com/spamulodd/skvoz

## Architecture

```mermaid
flowchart TB
  subgraph LAN["Home Network"]
    C["Client: browser / messaging / gaming"]
  end

  subgraph R["OpenWrt Router · Skvoz"]
    DNS["dnsmasq + adblock<br/>filter_aaaa + DoH/DoT block"]
    FIP["FakeIP 198.18.0.0/15<br/>vpn-domains + vpn-user<br/>198.19.0.0/24 role-isolated"]
    NFT{"nft prerouting"}
    BWG["bulk-wg (optional)<br/>mark 0x20 → table 120 → wg"]
    Q["rvpn_quic<br/>UDP/443 reject (except VPN/bulk)"]
    TP["TPROXY → sing-box<br/>FakeIP + vpn-cidr"]
    Z["nfqws / zapret<br/>dpi.txt · TCP 80/443"]
    SB["sing-box urltest + roles<br/>Hysteria2 / VLESS Reality / …"]
  end

  subgraph OUT["Egress"]
    WAN["Direct WAN"]
    VPS["External VPS"]
    NET["Internet"]
  end

  C --> DNS
  DNS -->|domain in VPN lists| FIP
  DNS -->|other| NFT
  FIP --> NFT
  C --> NFT

  NFT -->|bulk-wg CIDR| BWG --> VPS
  NFT -->|FakeIP or vpn-cidr| TP
  NFT -->|other UDP/443| Q
  Q -->|reject| C
  NFT -->|remaining TCP/UDP| WAN

  TP --> SB --> VPS --> NET
  WAN -->|hostlist dpi.txt| Z --> NET
  WAN -->|gaming / local / default| NET
```

| Layer | When | Examples |
|-------|------|----------|
| **DIRECT** | Private / gaming / default | Steam, Epic/EOS P2P, Google Play, local sites, regular traffic |
| **zapret** | DPI-filtered hosts on real IPs | Video/media hosts listed in `dpi.txt` |
| **VPN (`sing-box`)** | FakeIP by domain or TPROXY by IP | Telegram, Meta, Discord, Twitch, YouTube, AI/dev tools (`vpn-domains.txt`, `vpn-cidr.txt`) |
| **Role-based egress** | Dedicated node tags/roles | Cursor/Discord/Twitch on TCP Reality (`role=cursor`), Spotify (`role=spotify`), Patreon (`198.19.0.0/24` → `role=patreon`) |
| **Bulk WireGuard** | Optional (`bulk_wg_enabled=1`) | High-throughput media CIDRs (`bulk-wg-cidr.txt`) offloaded to kernel WireGuard with stale-handshake fallback to FakeIP |
| **rvpn-fast** | Optional (`fast_enabled=1`) | Experimental C zero-copy `splice(2)` TCP tunnel (`tools/rvpn-fast/`) |

Detailed matrix: [`openwrt/usr/share/rvpn/rules/ROUTING.md`](openwrt/usr/share/rvpn/rules/ROUTING.md).

## Requirements

- OpenWrt 24+/25.x (`apk` or `opkg`)
- `sing-box` 1.13+ (VPN layer)
- `nfqws` binary matching your router CPU → `/opt/rvpn/nfqws` (not bundled)
- `libnetfilter-queue`, `kmod-nft-queue`, `kmod-nft-tproxy`, `kmod-nft-socket`
- Optional: `wireguard-tools` / kernel WireGuard interface for `bulk_wg`

## Installation (single command on the router)

Requires root and internet access (if GitHub is throttled, override with `SKVOZ_URL` or a mirror).

```sh
# standard router (edition=standard)
curl -fsSL https://raw.githubusercontent.com/spamulodd/skvoz/main/tools/install.sh | sh

# low flash storage
SKVOZ_EDITION=tiny curl -fsSL https://raw.githubusercontent.com/spamulodd/skvoz/main/tools/install.sh | sh
SKVOZ_EDITION=slim curl -fsSL https://raw.githubusercontent.com/spamulodd/skvoz/main/tools/install.sh | sh

# full bundle + docs
SKVOZ_EDITION=full curl -fsSL https://raw.githubusercontent.com/spamulodd/skvoz/main/tools/install.sh | sh
```

| Edition | Flash | Contents |
|---------|-------|----------|
| **tiny** | 8–16 MB tight | 1 default strategy, minimal lists |
| **slim** | 16–32 MB | 4 strategies + `list-general` |
| **standard** | typical (32 MB+) | All bundled strategies (21) + lists + fake payloads |
| **full** | generous / USB | `standard` + markdown docs |

Details: [`tools/release-editions.md`](tools/release-editions.md).

The installer downloads `skvoz-VERSION-<edition>.tar.gz`, installs dependencies and `nfqws` for the target CPU architecture, and prints the Web UI URL and setup token.

```sh
git clone https://github.com/spamulodd/skvoz.git && cd skvoz && sh tools/install.sh
SKVOZ_URL='https://.../skvoz-0.2.30-slim.tar.gz' sh tools/install.sh
```

### Updates over VPN

When GitHub traffic is throttled and the VPN layer is active, `rvpnctl update`, `zapret-sync`, `nfqws-fetch`, and `cidr-sync` route GitHub requests through the **sing-box mixed** proxy at `127.0.0.1:10808`.

```sh
rvpnctl update-check
rvpnctl update-status
rvpnctl update          # preserves edition from /usr/share/rvpn/EDITION
```

After OTA update succeeds, the service restarts automatically so the new `sing-box.json` and nftables rules take effect.

Build all editions and release notes:

```sh
sh tools/build-release.sh 0.2.30
# dist/skvoz-0.2.30-{tiny,slim,standard,full}.tar.gz
# dist/RELEASE-NOTES-0.2.30.md
```

## VPN Configuration

Requires an external VPS running **Hysteria2** or **VLESS + Reality** (or a Clash Meta / URI subscription). Layers are disabled by default — configure a node first, then run `enable-vpn`.

### 1. Hysteria2 node

```sh
uci set rvpn.vps_hy2.server='YOUR_VPS_IP'
uci set rvpn.vps_hy2.port='433'
uci set rvpn.vps_hy2.password='YOUR_HY2_PASSWORD'
uci set rvpn.vps_hy2.sni='bing.com'
uci set rvpn.vps_hy2.insecure='0'    # 1 only for self-signed TLS
uci set rvpn.vps_hy2.enabled='1'
uci commit rvpn
```

Bandwidth hints (`hy2_up_mbps` / `hy2_down_mbps`) default to `0` (disabled). Set `hy2_use_bandwidth_hints='1'` only if you explicitly want to pin Hysteria2 congestion limits.

### 2. VLESS + Reality node

```sh
uci set rvpn.vps_vless=node
uci set rvpn.vps_vless.enabled='1'
uci set rvpn.vps_vless.tag='vps-vless'
uci set rvpn.vps_vless.type='vless'
uci set rvpn.vps_vless.server='YOUR_VPS_IP'
uci set rvpn.vps_vless.port='443'
uci set rvpn.vps_vless.uuid='YOUR_UUID'
uci set rvpn.vps_vless.sni='www.cloudflare.com'
uci set rvpn.vps_vless.reality_public_key='PUBLIC_KEY'
uci set rvpn.vps_vless.reality_short_id='SHORT_ID'
uci commit rvpn
```

### 3. Subscriptions & node pool

Clash Meta YAML and Base64/plaintext URI subscriptions (`vless`, `hysteria2`, `trojan`, `ss`) are supported. See [`openwrt/usr/share/rvpn/rules/SUBSCRIPTIONS.md`](openwrt/usr/share/rvpn/rules/SUBSCRIPTIONS.md).

```sh
uci set rvpn.sub1.url='https://YOUR_PANEL/TOKEN'
uci set rvpn.sub1.enabled='1'
uci commit rvpn
rvpnctl sub-import sub1
rvpnctl nodes-probe
rvpnctl pool-optimize
```

When multiple nodes are enabled, `sing-box` **urltest** automatically selects the fastest healthy node (`urltest_interval='3m'`, `urltest_tolerance='30'`). A dedicated TCP Reality pool (`cursor-pool.sh`) keeps sensitive interactive/streaming services off UDP/HY2 paths.

### 4. Validate and enable

```sh
rvpnctl gen-config          # prints OK /tmp/rvpn/sing-box.json
rvpnctl enable-vpn          # starts sing-box + FakeIP + nft
rvpnctl status              # vpn_running=1, wan_ok=1, bulk_wg=...
rvpnctl selftest            # end-to-end health check
```

Verify from the router:

```sh
nslookup www.youtube.com 127.0.0.1          # -> 198.18.x.x
curl -x socks5h://127.0.0.1:10808 -I https://www.youtube.com/
```

### 5. Web UI

```text
http://192.168.1.1:81/
```

Print the full UI token:

```sh
rvpnctl ui-secret
# or: uci get rvpn.main.ui_secret
```

UI features: layer toggles, health/self-test, failsafe reset, presets, subscriptions, node pool probe/optimize, domain routing lookup, per-layer domain editing, adblock updates/allowlist, CIDR sync, live counters, load sparkline, log viewer (cached secret fast-path), and Wi-Fi QR.

### 6. Custom VPN domains

```sh
rvpnctl add-domain example.com
rvpnctl del-domain example.com
rvpnctl list-domains
```

User list path: `/usr/share/rvpn/rules/vpn-user.txt` (preserved across shipped-list updates).

### 7. Zapret (optional, alongside VPN)

```sh
rvpnctl nfqws-fetch                    # download nfqws for router CPU
# or copy manually: cp nfqws /opt/rvpn/nfqws && chmod +x /opt/rvpn/nfqws
rvpnctl zapret-strategies              # list bundled strategies (default: general_alt11)
rvpnctl zapret-strategy general_alt11  # switch active strategy
rvpnctl zapret-autotune                # benchmark strategies
rvpnctl enable-zapret
```

### 8. Optional kernel WireGuard bulk path

```sh
uci set rvpn.main.bulk_wg_enabled='1'
uci set rvpn.main.bulk_wg_iface='wgfi'
uci commit rvpn
rvpnctl restart
```

Routes `bulk-wg-cidr.txt` via policy mark `0x20` and table `120`, bypassing `sing-box` and `nfqws`. If the WireGuard handshake becomes stale (`bulk_wg_hs_stale_sec`, default `180`s), the watchdog flushes bulk rules and hot-reloads traffic back onto FakeIP/`urltest` without a cold restart of `sing-box`.

## Routing Lists

| File | Purpose |
|------|---------|
| `vpn-domains.txt` | FakeIP → VPN (base set) |
| `vpn-user.txt` | FakeIP → VPN (user additions) |
| `vpn-cidr.txt` | IP → VPN (Telegram, Meta, X, Discord ASNs) |
| `youtube-domains.txt` | YouTube domains → FakeIP / `bulk_wg` fallback |
| `discord-domains.txt` | Discord chat + RTC → Reality TCP+xudp |
| `twitch-domains.txt` | Twitch site/API/HLS → Reality |
| `cursor-domains.txt` | Cursor / Anysphere + model APIs → `role=cursor` TCP |
| `spotify-domains.txt` | Spotify → `role=spotify` (fallback: `urltest`) |
| `claude-domains.txt` | Claude / Anthropic domains |
| `bybit-domains.txt` | Bybit → DIRECT (real DNS) |
| `bulk-wg-cidr.txt` | Kernel WireGuard bulk offload CIDRs |
| `dpi.txt` | `zapret` / `nfqws` hostlist |
| `games-domains.txt` | DIRECT (games, P2P/STUN, launcher & store exclusions) |
| `adblock-seed.txt` / `adblock-allow.txt` | DNS adblock seed & allowlist |
| `doh-cidr.txt` / `doh-hosts.txt` | Public DoH blocklist reference |

```sh
sh tools/sync-vpn-cidr.sh        # refresh VPN CIDRs (Telegram + Meta/X/Discord ASNs)
# on router: rvpnctl sync-cidr   (weekly cron: skvoz-cidr)
```

## `rvpnctl` Reference

| Command | Action |
|---------|--------|
| `status` | JSON health summary, processes, nft tables, and `bulk_wg` state |
| `start` / `stop` / `restart` | Service control (locked via `rvpn_with_lock`) |
| `failsafe [soft\|hard]` | Safe rollback restoring DNS and clearing nft rules |
| `enable-vpn` / `disable-vpn` | Toggle VPN layer |
| `enable-zapret` / `disable-zapret` | Toggle `zapret` layer |
| `enable-adblock` / `disable-adblock` | Toggle DNS adblock (`adblock-update`, `adblock-status`) |
| `gen-config` | Rebuild `/tmp/rvpn/sing-box.json` |
| `add-domain` / `del-domain` / `list-domains` | Manage `vpn-user.txt` with Clash API hot-reload |
| `sync-cidr` | Refresh `vpn-cidr.txt` |
| `sub-import <id>` / `sub-refresh [id]` | Import/refresh subscription nodes |
| `nodes-probe` / `pool-optimize` | Measure node delays and prune dead nodes |
| `zapret-strategies` / `zapret-strategy [id]` | List or switch `nfqws` strategies |
| `zapret-sync` / `zapret-test [id]` / `zapret-autotune` | Sync lists and benchmark strategies |
| `nfqws-fetch` | Fetch CPU-matched `nfqws` binary |
| `update-check` / `update-status` / `update` | Check and apply OTA updates |
| `selftest` / `load [N]` / `log [N]` | Diagnostics, hourly load history, and logs |
| `ui-secret` / `setup-done` / `wifi-qr` | Web UI token, wizard state, and Wi-Fi QR |

## DNS Protection and Fail-Open

When `zapret` or VPN is active: `filter_aaaa`, DoH/DoT blocking, LAN→router DNS redirect (`:53`), and QUIC reject (`udp/443`, except FakeIP, `vpn_cidr`, and `bulk_wg` mark `0x20`). Domain reloads use the Clash API hot-reload path when available to keep live sessions up.

If `sing-box` crashes, the watchdog removes FakeIP rules so direct internet remains reachable. On stop, `nft` rules are flushed **before** terminating processes.

## Performance & Tooling

- `openwrt/etc/sysctl.d/99-rvpn-perf.conf` — router UDP/TCP buffer, BBR, TFO, and MTU probing tuning
- `tools/bench-vpn.sh` — compare WAN, Hysteria2, VLESS, and kernel WireGuard throughput on the router
- `tools/vps-perf/` — opt-in VPS tuning reference (journald cap, UDP buffers, session resumption)
- `tools/rvpn-fast/` — experimental C zero-copy `splice(2)` tunnel client/server
- `tools/test-unit.sh` — shell unit tests (run via `sh tools/test-unit.sh`)
- `tools/rvpn-client-diag.ps1` — Windows LAN client routing diagnostic helper

## License

MIT — see [LICENSE](LICENSE).
