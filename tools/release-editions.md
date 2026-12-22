# Skvoz Release Editions (Flash / RAM)

All editions are **arch-independent** tarballs containing the `openwrt/` tree. The `nfqws` binary is **never bundled** in release archives — it is fetched or installed on the router according to CPU architecture (`rvpnctl nfqws-fetch`).

| Edition | Archive | Target | Approx. Size* | Contents |
|---------|---------|--------|---------------|----------|
| **tiny** | `skvoz-VERSION-tiny.tar.gz` | 8–16 MB flash, tight storage | ~180–220 KB | Core code + 1 strategy (`general_alt11`) + minimal domain lists. Extra lists/payloads can be fetched after VPN is enabled. |
| **slim** | `skvoz-VERSION-slim.tar.gz` | 16–32 MB flash | ~230–280 KB | + 4 strategies, `list-general`, core TLS fake payloads. Long markdown docs omitted. |
| **standard** | `skvoz-VERSION-standard.tar.gz` | 32 MB+ / typical router | ~300–380 KB | All 21 strategies + lists + fake payloads. Long markdown docs omitted. |
| **full** | `skvoz-VERSION-full.tar.gz` | USB / generous storage | ~350–450 KB | Everything: strategies, lists, fake payloads, `ROUTING.md`, `SUBSCRIPTIONS.md`. |

\*Gzipped tarball excluding `nfqws` and `_raw_bats`. Exact sizes are listed in the GitHub release assets.

## Installation

```sh
# default (standard)
curl -fsSL https://raw.githubusercontent.com/spamulodd/skvoz/main/tools/install.sh | sh

# explicit edition
SKVOZ_EDITION=tiny   curl -fsSL https://raw.githubusercontent.com/spamulodd/skvoz/main/tools/install.sh | sh
SKVOZ_EDITION=slim   curl -fsSL https://raw.githubusercontent.com/spamulodd/skvoz/main/tools/install.sh | sh
SKVOZ_EDITION=full   curl -fsSL https://raw.githubusercontent.com/spamulodd/skvoz/main/tools/install.sh | sh

# direct asset URL
SKVOZ_URL='https://github.com/spamulodd/skvoz/releases/download/v0.2.30/skvoz-0.2.30-slim.tar.gz' sh install.sh
```

## Updates over VPN

Once VPN is enabled, GitHub downloads (`rvpnctl update`, `zapret-sync`, `nfqws-fetch`, `cidr-sync`) route through the local mixed proxy at `127.0.0.1:10808`.

## After Installing `tiny` / `slim`

1. Configure VPN in the Web UI wizard.
2. Run `rvpnctl zapret-sync` (or click "Lists" in UI) to download upstream lists.
3. Run `rvpnctl nfqws-fetch` if the binary is not installed yet.
4. Optionally switch to a larger edition via `rvpnctl update`.

## Never Stripped

- `/usr/lib/rvpn/*.sh`, CGI, `rvpnctl`, `init.d`
- Web UI (`index.html`) — required for setup wizard
- `vpn-domains.txt`, `dpi.txt`, `games-domains.txt`, user stubs
- `categories.json`

## Building

```sh
sh tools/build-release.sh 0.2.30
# -> dist/skvoz-0.2.30-{tiny,slim,standard,full}.tar.gz
# -> dist/RELEASE-NOTES-0.2.30.md
```
