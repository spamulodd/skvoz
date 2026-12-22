# Skvoz Routing Lists

Domain and IP lists for Skvoz (`rvpn`). Tracked in git and deployed to `/usr/share/rvpn/rules/`; no manual router-side editing is required. See **[ROUTING.md](ROUTING.md)** for the full resource-to-layer routing matrix.

| File | Layer |
|------|-------|
| `games-domains.txt` | DIRECT (games, STUN/P2P, launcher & store exclusions) |
| `vpn-domains.txt` | VPN FakeIP (base set, includes notify/CDN companions) |
| `vpn-user.txt` | VPN FakeIP (quick-add via `rvpnctl add-domain`) |
| `vpn-cidr.txt` | VPN IP (Telegram/Meta/X/Discord ASNs); sync via `tools/sync-vpn-cidr.sh` / `rvpnctl sync-cidr` |
| `cursor-domains.txt` | Cursor / Anysphere → `role=cursor` TCP + auto-merged into FakeIP |
| `discord-domains.txt` | Discord chat + RTC → Reality TCP+xudp + FakeIP merge |
| `twitch-domains.txt` | Twitch site/API/HLS → Reality + FakeIP merge |
| `youtube-domains.txt` | YouTube site/API/media → FakeIP + `urltest`, or real DNS when `bulk_wg` is active |
| `claude-domains.txt` | Claude / Anthropic domains |
| `spotify-domains.txt` | Spotify → `role=spotify` (fallback: `urltest`) |
| `bybit-domains.txt` | Bybit → DIRECT (real DNS) |
| `bulk-wg-cidr.txt` | Kernel WireGuard PBR (YouTube/Google media + Telegram DCs) |
| `dpi.txt` | `zapret` / `nfqws` hostlist (default strategy: `general_alt11`) |
| `adblock-seed.txt` | DNS adblock offline seed (trackers) |
| `adblock-user.txt` | DNS adblock manual blocklist |
| `adblock-allow.txt` | DNS adblock allowlist (exceptions) |
| `../fake/*.bin` | `nfqws` fake TLS/HTTP payloads |
| `doh-hosts.txt` | DoH domains (reference) |
| `doh-cidr.txt` | DoH resolver IPs (reference) |
| `SUBSCRIPTIONS.md` | VPN node subscription import & pool optimization (Clash Meta / URIs) |
| `ROUTING.md` | Full resource-to-layer routing matrix |
