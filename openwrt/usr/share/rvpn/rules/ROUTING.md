# Skvoz Routing Matrix

Lists live in git (`dpi.txt`, `vpn-domains.txt`, `vpn-cidr.txt`, `games-domains.txt`, and per-service files). No manual router-side shunting is required.

| Resource | Layer | File |
|----------|-------|------|
| Local / private networks | DIRECT | geoip / default |
| Games (Steam, Epic, etc.) | DIRECT | `games-domains.txt` |
| Backrooms: Escape Together / EOS P2P | **DIRECT** | `games-domains.txt` (`epicgames.dev`, `stun.l.google.com`, etc.); prevents FakeIP from hijacking STUN `:3478` |
| CurseForge | **VPN** | `vpn-domains.txt` (`curseforge.com`, `forgecdn.net`); Overwolf and Turnstile remain DIRECT |
| Phasmophobia / Photon PUN | **UDP 5055–5058 → HY2 `urltest`** | nft TPROXY + `photon_udp_rule` (kept off Reality to avoid sharing VLESS with Cursor HTTP/2); `exitgames.com` / `photonengine.com` stay in `games-domains.txt` |
| Rockstar Launcher / Social Club | **DIRECT + zapret** | `games-domains.txt` + `dpi.txt` (avoid FakeIP: dead `mux.*` hosts stall the launcher; FB SDK/Graph stay DIRECT) |
| YouTube site / API / thumbnails / video | **VPN FakeIP → HY2 `urltest`** | `youtube-domains.txt` + `googlevideo.com` in `vpn-domains.txt`; handles WAN SYN-drops on Google frontends and GGC nodes |
| Google API / Gemini | **VPN** | `vpn-domains.txt` (`google.com` / `googleapis.com`); narrow Drive/Play exclusions match earlier |
| Google Places (Spotify address lookup) | **DIRECT** | `games-domains.txt` (`maps.googleapis.com`, `places.googleapis.com`) |
| Google Play (APK/OBB downloads) | **DIRECT** | `games-domains.txt` (`play.*`, `android.clients`, `gvt1–3`, `dl.google`) — avoids mid-transfer stalls over VPN |
| `gstatic` | **DIRECT** | `games-domains.txt` |
| Cursor / Anysphere + model APIs | **VPN FakeIP → TCP `role=cursor`** | `cursor-domains.txt` (+ CDN/auth: `cursor-cdn.com`, `accounts.x.ai`, `accounts.spacex.ai`); kept off HY2 UDP to prevent WebSocket drops |
| Telegram text + media/stickers | **VPN** | `vpn-domains.txt` + `vpn-cidr.txt`; when `bulk_wg` is active, DC CIDRs use kernel WireGuard instead of TPROXY |
| Manga / media libraries | **VPN** | `vpn-domains.txt` |
| Geode / Mega Hack (`absolllute`) | **VPN** | `vpn-domains.txt` (`geode-sdk.org`, `absolllute.com`); prevents TCP resets on mod index fetches |
| Pionex | **VPN FakeIP → HY2** | `vpn-user.txt` (`pionex.com`, `pionex.cc`, `pionexapp.com`, `pioneerex.org`, `pionex.ai`, `bituniverse.org`) |
| Fandom images | **VPN FakeIP → HY2** | `vpn-user.txt` (`wikia.nocookie.net`); HTML loads directly, image CDN requires VPN |
| Tsunami Cash | **VPN FakeIP → HY2** | `vpn-user.txt` (`tsunami.cash`, `tsunami.kg`) |
| Custom domains (quick-add) | **VPN** | `vpn-user.txt` (`rvpnctl add-domain`) |
| Discord (chat + voice/video RTC) | **VPN FakeIP → Reality TCP+xudp** | `discord-domains.txt` (+ CIDR AS49544); kept off HY2 UDP to prevent RTC drops |
| Twitch site / API / HLS | **VPN FakeIP → Reality** | `twitch-domains.txt` (avoids HY2 HLS edge timeouts) |
| Rumble | **VPN** | `vpn-domains.txt` (`rumble.com`, `rumble.cloud`, `rmbl.ws`) |
| Sweezy Cursors | **VPN** | `vpn-domains.txt` (`sweezy-cursors.com`, `sweezy-wallpapers.com`, `sweezy.community`) |
| Instagram / Meta / TikTok / X (+ notify/CDN companions) | **VPN** | `vpn-domains.txt` (+ Meta ranges in `vpn-cidr.txt`) |
| Spotify | **VPN FakeIP → `role=spotify`** | `spotify-domains.txt` (DNS remains in `vpn-domains.txt`; falls back to `urltest` if no dedicated node) |
| SoundCloud / Reddit | **VPN** | `vpn-domains.txt` |
| Patreon | **dnsmasq → `198.19.0.0/24` → `role=patreon`** | `patreon-domains.txt` (isolated FakeIP range before general sniffing) |
| Bybit | **DIRECT** | `bybit-domains.txt` (real DNS, bypasses SOCKS and `198.19.1`) |
| LinkedIn / Notion / Figma / Canva | **VPN** | `vpn-domains.txt` |
| APNs (`push.apple.com`) | **VPN** | `vpn-domains.txt` |
| App Store / Music CDN | **DIRECT** | HTTPS/SVCB reject applies **only** to `vpn-domains` to avoid iOS host lookup errors |
| Google FCM HTTPS | **VPN** | covered by `googleapis.com`; **`mtalk:5228` DIRECT** (`games-domains.txt`) |
| Microsoft / WNS (`notify.windows.com` / `wns.windows.com`) | **DIRECT** | `games-domains.txt` (`windows.com`; Store/Download remain direct) |
| ChatGPT / Claude / Kimi / x.ai / OpenRouter | **VPN** | `vpn-domains.txt`, `claude-domains.txt` |
| Archive of Our Own (`archiveofourown.org`) | **VPN** | `vpn-domains.txt` |
| Other DPI-filtered streaming/sites | **zapret** | `dpi.txt` (`nfqws`, default `general_alt11`) |
| Ads / trackers | **Adblock (DNS)** | dnsmasq `address=/.../0.0.0.0` (OISD small + seed/user/allow) |
| Everything else | DIRECT | default |

LAN clients (Wi-Fi/Ethernet) are picked up automatically via DHCP → router DNS → nft redirect `:53` + FakeIP/TPROXY. No per-PC configuration is needed beyond disabling browser-level DoH.

Optional DNS adblock (UCI `adblock_enabled`): local dnsmasq sinkhole evaluated before FakeIP/`sing-box`. Uses OISD `small` (`adblock_list_url`), plus `adblock-user.txt` / `adblock-allow.txt`, and offline `adblock-seed.txt`. CLI: `rvpnctl enable-adblock|disable-adblock|adblock-update|adblock-status`. Cron: `skvoz-adblock` (`adblock_update_hours`).

Hourly load monitoring: cron `skvoz-load` → `/tmp/rvpn/load-hourly.log`, CLI `rvpnctl load`, displayed in UI badges.

Node subscriptions: cron `skvoz-sub` (hourly tick checking `refresh_hours` / `Profile-Update-Interval`). See [SUBSCRIPTIONS.md](SUBSCRIPTIONS.md). CLI: `rvpnctl sub-import`, `sub-refresh`, `nodes-probe`, `pool-optimize`.

CIDRs (IP → VPN) refresh weekly (cron `skvoz-cidr`, Sun 04:17) or manually via `rvpnctl sync-cidr` / `sh tools/sync-vpn-cidr.sh`. Sources: official Telegram CIDR list + ipverse ASNs (Meta/X/Discord/Telegram).

## Router Processing Order

1. DNS adblock (if enabled): `address=/bad/0.0.0.0` in dnsmasq — before FakeIP
2. DNS: `vpn-domains.txt` → FakeIP `198.18.0.0/15` (YouTube excluded while `bulk_wg` is active)
3. nft `bulk-wg`: Google/YouTube + Telegram CIDRs → mark `0x20`, table `120` → `wgfi` (bypasses TPROXY)
4. nft QUIC: accept FakeIP + `vpn_cidr` + mark `0x20`, reject all other `udp/443`
5. nft TPROXY: skip mark `0x20`; FakeIP + `vpn_cidr` → `sing-box` → VPS
6. nft `zapret`: early TCP 80/443 → `nfqws`, **excluding** FakeIP, `vpn_cidr`, mark `0x1`, and mark `0x20`
7. Everything else → direct WAN

User override files (UI / quick-add): `vpn-user.txt`, `dpi-user.txt`, `games-user.txt`, `adblock-allow.txt`.

## Telegram Media & Tuning Notes

Telegram clients connect to media DCs **by raw IP**. An incomplete `vpn-cidr.txt` causes text to work while photos/videos/stickers stall on some chats.

- Domains (`telegram.org`, `t.me`, `cdn-telegram.org`, `telesco.pe`, `tg.dev`, `usercontent.dev`, etc.) live in `vpn-domains.txt` (FakeIP).
- DC/media IPs hit `vpn_cidr` **before** protocol sniffing for fast file transfers.
- While `bulk_wg` is off, throughput matches the active `urltest` node (HY2). When `bulk_wg` is active, CIDRs in `bulk-wg-cidr.txt` go over kernel WireGuard (with automatic fallback to FakeIP/`urltest` if the handshake goes stale).
- `role=patreon` and `role=cursor` stay out of both `urltest` and `bulk_wg`.
- **Cursor**: sniff → `role=cursor` (Reality TCP). Do not place `198.18/16` in early `urltest` before sniffing.
- **Patreon**: dnsmasq `address=/.../198.19.0.x` → early `198.19/16` → `role=patreon`. nft TPROXY covers all of `198.18.0.0/15`.
- **PPPoE**: MTU 1492, nft `rvpn_mss` clamps MSS on `pppoe-wan`; `tcp_mtu_probing=1`.
- **Hysteria2**: `hy2_up_mbps` / `hy2_down_mbps` default to `0` (omit). Existing values are ignored unless `hy2_use_bandwidth_hints=1`.
- **`urltest`**: `interval=3m`, `tolerance=30`, `idle_timeout=30m`, `interrupt_exist_connections=false`.
- **UDP media**: `udp_timeout=5m` on CIDR/Patreon/Cursor/VPN domains and FakeIP fallback.
- **DNS**: FakeIP `rewrite_ttl=600`, `cache_capacity=4096`, `independent_cache=false`; `cache.db` + `store_fakeip` + `store_rdrc`. `dnsmasq` `cachesize=4000`.
- **Dial**: `connect_timeout=5s` on VPN outbounds.
- **Startup**: `wan_wait_ready` waits for an IPv4 default route before bringing up FakeIP.
- **Domain reload**: uses Clash API hot-reload so active HY2 sessions survive; cold restart happens only if the API is unreachable.
- **OTA updates**: restart the service after install so `sing-box.json` is regenerated.

### `sing-box` Route Order

1. `dns-in`
2. Early `vpn_cidr` → `urltest` / Discord Reality
3. Sniff `300ms` (sing-box 1.13 automatically overrides destination with SNI)
4. Patreon domain + `198.19.0.0/24` → `role=patreon`
5. Bybit → `direct`
6. Cursor / Twitch / Discord → Reality (`role=cursor`)
7. YouTube → `urltest`
8. Games → `direct`
9. VPN domains → `urltest`
10. FakeIP `198.18.0.0/16` fallback → `urltest`
11. `ip_is_private` → `direct`

**Important:** Do not match all of `198.18.0.0/15` or `198.18.0.0/16` **before** sniffing. Do not add a second `type: fakeip` DNS server. Do not set inbound `sniff_override_destination` (removed in `sing-box` 1.13).

**QUIC:** `udp/443` is rejected on WAN, while FakeIP, `vpn_cidr`, and bulk mark `0x20` are **accepted**.

Sources: https://core.telegram.org/resources/cidr.txt and ipverse ASNs (Meta/X/Discord/Telegram).
Refresh with `sh tools/sync-vpn-cidr.sh` or `rvpnctl sync-cidr`.

## Kernel WireGuard Bulk Path

Controlled by UCI `bulk_wg_enabled` (default `0`). When enabled, YouTube and Telegram CIDRs route via mark `0x20`, table `120`, and `wgfi`. Cursor, Discord (including voice UDP `19294–19344`), Twitch, and Patreon stay on Reality / FakeIP. Disabling removes only nft `rvpn_bulk` and rule/table `120` — `sing-box`, HY2, mark `0x1`, and table `100` stay untouched.

**Required:** `zapret`/`nfqws` must skip `oifname wgfi` and mark `0x20` so desync never breaks TLS over WireGuard. Always probe `https://www.youtube.com/generate_204` through `wgfi` before enabling bulk mode.

Watchdog: if handshake age exceeds `bulk_wg_hs_stale_sec` (default `180`s), bulk rules are flushed and YouTube hot-reloads back to FakeIP/`urltest` with no cold restart of `sing-box`.

Benchmarking: run `tools/bench-vpn.sh` on the router to compare WAN / HY2 / VLESS / WireGuard throughput.

## DNS Protections

`filter_aaaa`, DoH/DoT blocking (`doh-cidr.txt`), QUIC reject **except** FakeIP, `vpn_cidr`, and bulk mark `0x20`. Adblock blocks only ad/tracker domains at DNS level.

## FakeIP and NXDOMAIN

`sing-box` FakeIP returns a synthetic `198.18.x.x` address for **any** query matching a `domain_suffix` in `vpn-domains.txt`, even if the real record is `NXDOMAIN`. Launchers may stall in `SYN_SENT`.

Rules:
1. Keep broad apex suffixes in VPN lists only for active services; put dead or platform utility subdomains in `games-domains.txt` (DNS `local` + route `direct`).
2. DNS: `games_dom` → `local` **before** the FakeIP rule; route: `games` → `direct` before VPN rules.
3. Avoid broadening Google rules: existing `google.com` / `googleapis.com` entries require narrow DIRECT exclusions (Play, Places, Drive where needed), and YouTube matches explicitly before `games`.
