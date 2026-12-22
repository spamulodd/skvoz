# skvoz

Policy-based routing for **OpenWrt**. LAN traffic is classified onto **direct**, **filtered**, and **tunneled** paths (`nftables`, `TPROXY`, packaging for OpenWrt 24+/25.x).

Repository: https://github.com/spamulodd/skvoz

---

# Skvoz (implementation notes)

Hybrid policy routing engine for OpenWrt combining **zapret** (DPI / `nfqws`) + selective **VPN** (`sing-box`, FakeIP + CIDR). Local traffic, gaming, and everything else go directly over WAN.

## How it works

```mermaid
flowchart TB
  subgraph LAN["Home Network"]
    C["Client: browser / messaging / gaming"]
  end

  subgraph R["OpenWrt Router · Skvoz"]
    DNS["dnsmasq<br/>filter_aaaa + DoH/DoT block"]
    FIP["FakeIP 198.18.0.0/15<br/>vpn-domains + vpn-user"]
    NFT{"nft prerouting"}
    Q["rvpn_quic<br/>UDP/443 reject"]
    TP["TPROXY → sing-box<br/>FakeIP + vpn-cidr"]
    Z["nfqws / zapret<br/>dpi.txt · TCP 80/443"]
    SB["sing-box urltest<br/>Hysteria2 / VLESS…"]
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
| **DIRECT** | private / gaming / everything else | Steam, local sites / banking, regular traffic |
| **zapret** | DPI-filtered hosts on real IPs | Video streaming, DPI-filtered domains (`dpi.txt`) |
| **VPN** | FakeIP by domain or TPROXY by IP | Telegram, Meta, Discord, TikTok, AI/dev tools, news (`vpn-domains.txt` + `vpn-cidr.txt`) |

Detailed matrix: [`openwrt/usr/share/rvpn/rules/ROUTING.md`](openwrt/usr/share/rvpn/rules/ROUTING.md).

## Requirements

- OpenWrt 24+/25.x (`apk` or `opkg`)
- `sing-box` (VPN layer)
- `nfqws` binary for your router CPU → `/opt/rvpn/nfqws` (not bundled)
- `libnetfilter-queue`, `kmod-nft-queue`, `kmod-nft-tproxy`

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
| **tiny** | 8–16 MB tight | 1 ALT9 strategy, minimal lists |
| **slim** | 16–32 MB | 4 strategies + list-general |
| **standard** | typical | all Flowseal strategies |
| **full** | generous / USB | standard + markdown docs |

Details: [`tools/release-editions.md`](tools/release-editions.md).

The script downloads `skvoz-VERSION-<edition>.tar.gz`, installs dependencies and `nfqws` for the target arch, then prints the UI URL and password for the browser wizard.

```sh
git clone https://github.com/spamulodd/skvoz.git && cd skvoz && sh tools/install.sh
SKVOZ_URL='https://…/skvoz-0.2.0-slim.tar.gz' sh install.sh
```

### Updates over VPN

When GitHub traffic is impacted by DPI and the VPN layer is active, `rvpnctl update`, `zapret-sync`, `nfqws-fetch`, and `cidr-sync` route GitHub requests through the **sing-box mixed** proxy at `127.0.0.1:10808` (`github.com` / `githubusercontent.com` in the VPN list).

```sh
rvpnctl update-check
rvpnctl update          # same edition from /usr/share/rvpn/EDITION
```

If VPN is not enabled yet, an update may fail and set `update.pending`; after `enable-vpn` it retries automatically.

Build all editions and generate GitHub Release notes:

```sh
sh tools/build-release.sh 0.2.0
# dist/skvoz-0.2.0-{tiny,slim,standard,full}.tar.gz
# dist/RELEASE-NOTES-0.2.0.md
gh release create v0.2.0 dist/skvoz-0.2.0-*.tar.gz --notes-file dist/RELEASE-NOTES-0.2.0.md
```

## VPN Configuration

Requires an external VPS running **Hysteria2** or **VLESS+Reality**. Layers are disabled by default — configure a node first, then run `enable-vpn`.

### 1. Hysteria2 node (typical setup)

SSH into the router:

```sh
uci set rvpn.vps_hy2.server='YOUR_VPS_IP'
uci set rvpn.vps_hy2.port='433'
uci set rvpn.vps_hy2.password='HY2_PASSWORD'
uci set rvpn.vps_hy2.sni='bing.com'
uci set rvpn.vps_hy2.insecure='0'    # 1 only for self-signed TLS
uci set rvpn.vps_hy2.enabled='1'
uci commit rvpn
```

Or edit `/etc/config/rvpn` directly under `config node 'vps_hy2'`.

### 2. VLESS + Reality node (add section)

```sh
uci set rvpn.vps_vless=node
uci set rvpn.vps_vless.enabled='1'
uci set rvpn.vps_vless.tag='vps-vless'
uci set rvpn.vps_vless.type='vless'
uci set rvpn.vps_vless.server='VPS_IP'
uci set rvpn.vps_vless.port='443'
uci set rvpn.vps_vless.uuid='UUID'
uci set rvpn.vps_vless.sni='www.cloudflare.com'
uci set rvpn.vps_vless.reality_public_key='PUBLIC_KEY'
uci set rvpn.vps_vless.reality_short_id='SHORT_ID'
uci commit rvpn
```

When multiple nodes are enabled, `sing-box` **urltest** automatically picks the fastest one.

### 3. Validate config and enable

```sh
rvpnctl gen-config          # should print OK
rvpnctl enable-vpn          # starts sing-box + FakeIP + nft
rvpnctl status              # vpn_running=1, wan_ok=1
```

Verify from the router:

```sh
nslookup www.youtube.com 127.0.0.1          # → 198.18.x.x
curl -x socks5h://127.0.0.1:10808 -I https://www.youtube.com/
```

### 4. Web UI

```text
http://192.168.1.1:81/
```

Fetch the full UI token:

```sh
rvpnctl ui-secret
# or: uci get rvpn.main.ui_secret
```

UI features: layer toggles, health checks, presets, subscriptions, pool probe/optimize, domain routing lookup, add/remove per layer, adblock update/allowlist, CIDR sync, live counters, and load sparkline.

### 5. Custom VPN domains

```sh
rvpnctl add-domain example.com
rvpnctl del-domain example.com
rvpnctl list-domains
```

User list path: `/usr/share/rvpn/rules/vpn-user.txt` (preserved across shipped-list updates).

### 6. Zapret (optional, alongside VPN)

```sh
# binary matching your router CPU:
cp nfqws /opt/rvpn/nfqws && chmod +x /opt/rvpn/nfqws
rvpnctl enable-zapret
```

## Routing Lists

| File | Purpose |
|------|---------|
| `vpn-domains.txt` | FakeIP → VPN (base set) |
| `vpn-user.txt` | FakeIP → VPN (custom user domains) |
| `vpn-cidr.txt` | IP → VPN (Telegram DC/media, Meta) |
| `dpi.txt` | `zapret` hostlist |
| `games-domains.txt` | DIRECT |
| `doh-cidr.txt` | public DoH blocklist |

```sh
sh tools/sync-vpn-cidr.sh        # refresh VPN CIDRs (Telegram + Meta/X/Discord ASNs)
# on router: rvpnctl sync-cidr   (weekly cron: skvoz-cidr)
```

## `rvpnctl`

| Command | Action |
|---------|--------|
| `status` | Layers, processes, nft state |
| `start` / `stop` / `restart` | Service control |
| `enable-vpn` / `disable-vpn` | VPN layer |
| `enable-zapret` / `disable-zapret` | `zapret` layer |
| `gen-config` | Rebuild `sing-box.json` |
| `add-domain` / `del-domain` / `list-domains` | Manage custom VPN domains |
| `ui-secret` | Print UI token |
| `log [N]` | Show logs |

## DNS Protection and Fail-Open

When `zapret` or VPN is active: `filter_aaaa`, DoH/DoT blocking, LAN→router DNS redirect, and QUIC reject (except FakeIP/`vpn_cidr`).

If `sing-box` crashes, the watchdog removes FakeIP rules so plain internet stays up. On stop, `nft` rules are flushed **before** killing processes.

## License

MIT — see [LICENSE](LICENSE).
