#!/bin/sh
# Lightweight unit checks (no OpenWrt required).
# Usage: sh tools/test-unit.sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
fail=0

ok() { printf 'OK  %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fail=$((fail + 1)); }

# --- CIDR filter (same regex as nft.sh) ---
cidr_filter() {
	awk '
		/^[[:space:]]*#/ { next }
		/^[[:space:]]*$/ { next }
		{
			gsub(/[[:space:]]/, "")
			if ($0 ~ /^[0-9]{1,3}(\.[0-9]{1,3}){3}\/[0-9]{1,2}$/) print $0
		}
	'
}

got=$(printf '%s\n' '91.105.192.0/23' 'not-a-cidr' '1.2.3.4/33x' '149.154.160.0/20' | cidr_filter | tr '\n' ' ')
case "$got" in
*'91.105.192.0/23'*'149.154.160.0/20'*) ok "cidr filter" ;;
*) bad "cidr filter got='$got'" ;;
esac

# --- domain filter ---
dom_filter() {
	awk '
		/^[[:space:]]*#/ { next }
		{
			gsub(/[[:space:]]/, "")
			if ($0 ~ /^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$/) print $0
		}
	'
}
got=$(printf '%s\n' 'telegram.org' 'evil";drop' 't.me' | dom_filter | tr '\n' ' ')
case "$got" in
*'telegram.org'*'t.me'*) ok "domain filter" ;;
*) bad "domain filter got='$got'" ;;
esac
case "$got" in
*evil*) bad "domain filter leaked evil" ;;
esac

# --- json_escape from common.sh (extract function) ---
json_escape() {
	printf '%s' "$1" | awk '
		BEGIN { ORS="" }
		{
			gsub(/\\/, "\\\\")
			gsub(/"/, "\\\"")
			gsub(/\t/, "\\t")
			gsub(/\r/, "\\r")
			gsub(/\n/, "\\n")
			print
		}'
}
je=$(json_escape 'a"b\c')
[ "$je" = 'a\"b\\c' ] && ok "json_escape" || bad "json_escape='$je'"

# --- vpn-cidr.txt all lines valid ---
bad_lines=0
while IFS= read -r line || [ -n "$line" ]; do
	case "$line" in
	''|\#*) continue ;;
	esac
	line=$(echo "$line" | tr -d '[:space:]')
	echo "$line" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$' || bad_lines=$((bad_lines + 1))
done <"$ROOT/openwrt/usr/share/rvpn/rules/vpn-cidr.txt"
[ "$bad_lines" -eq 0 ] && ok "vpn-cidr.txt valid" || bad "vpn-cidr.txt invalid lines=$bad_lines"

# --- official TG range present ---
grep -q '91.105.192.0/23' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-cidr.txt" \
	&& ok "telegram 91.105.192.0/23 present" \
	|| bad "missing 91.105.192.0/23"

# --- config insecure default ---
grep -q "option insecure '0'" "$ROOT/openwrt/etc/config/rvpn" \
	&& ok "hy2 insecure default 0" \
	|| bad "hy2 insecure default"

# --- dns.sh must not re-fakeip blindly ---
grep -q 'dns_vpn_ready' "$ROOT/openwrt/usr/lib/rvpn/dns.sh" \
	&& ok "dns_vpn_ready gate" \
	|| bad "dns_vpn_ready missing"
grep -q 'dns_apply_aaaa_only' "$ROOT/openwrt/usr/lib/rvpn/watchdog.sh" \
	&& ok "watchdog aaaa-only fail-open" \
	|| bad "watchdog still broken"

# --- UI auth: cookie + header, no query token ---
grep -q "X-Skvoz-Token" "$ROOT/openwrt/www/rvpn/index.html" \
	&& ok "UI header token" || bad "UI header token"
grep -q "credentials: 'same-origin'" "$ROOT/openwrt/www/rvpn/index.html" \
	&& ok "UI same-origin cookies" || bad "UI same-origin cookies"
if grep -E "url \+= '&token='" "$ROOT/openwrt/www/rvpn/index.html" >/dev/null 2>&1; then
	bad "UI still appends token= to query"
else
	ok "UI no token in query"
fi

# --- postinst LAN bind ---
grep -q "rfc1918_filter='1'" "$ROOT/tools/postinst.sh" \
	&& ok "postinst rfc1918_filter=1" || bad "postinst rfc1918"
grep -q "zapret_enabled='0'" "$ROOT/tools/postinst.sh" \
	&& bad "postinst still forces layers off" \
	|| ok "postinst preserves layers on upgrade"

# --- update.sh: semver compare (source helpers without OpenWrt paths) ---
update_version_cmp() {
	a=$(printf '%s' "$1" | sed 's/^v//;s/\r//g;s/[^0-9A-Za-z.].*//')
	b=$(printf '%s' "$2" | sed 's/^v//;s/\r//g;s/[^0-9A-Za-z.].*//')
	[ -n "$a" ] || a=0
	[ -n "$b" ] || b=0
	if [ "$a" = "$b" ]; then echo 0; return 0; fi
	case "$a$b" in
	*[!0-9.]*) [ "$a" \> "$b" ] && echo 1 || echo -1; return 0 ;;
	esac
	IFS=.
	# shellcheck disable=SC2086
	set -- $a
	a1=${1:-0} a2=${2:-0} a3=${3:-0} a4=${4:-0}
	# shellcheck disable=SC2086
	set -- $b
	b1=${1:-0} b2=${2:-0} b3=${3:-0} b4=${4:-0}
	IFS=' '
	for pair in "$a1:$b1" "$a2:$b2" "$a3:$b3" "$a4:$b4"; do
		x=${pair%%:*}; y=${pair#*:}
		case "$x" in ''|*[!0-9]*) x=0 ;; esac
		case "$y" in ''|*[!0-9]*) y=0 ;; esac
		if [ "$x" -gt "$y" ]; then echo 1; return 0; fi
		if [ "$x" -lt "$y" ]; then echo -1; return 0; fi
	done
	echo 0
}
[ "$(update_version_cmp 0.2.2 0.2.1)" = "1" ] && ok "semver 0.2.2>0.2.1" || bad "semver gt"
[ "$(update_version_cmp 0.2.1 0.2.10)" = "-1" ] && ok "semver 0.2.1<0.2.10" || bad "semver lt"
[ "$(update_version_cmp 0.2.1 0.2.1)" = "0" ] && ok "semver eq" || bad "semver eq"
[ "$(update_version_cmp v1.0.0 0.9.9)" = "1" ] && ok "semver strip v" || bad "semver strip v"

# --- update.sh integrity / path guards present ---
grep -q 'update_tar_members_safe' "$ROOT/openwrt/usr/lib/rvpn/update.sh" \
	&& ok "tar member safety" || bad "tar member safety"
grep -q 'checksum mismatch' "$ROOT/openwrt/usr/lib/rvpn/update.sh" \
	&& ok "checksum verify" || bad "checksum verify"
grep -q 'adblock-allow.txt' "$ROOT/openwrt/usr/lib/rvpn/update.sh" \
	&& ok "preserve adblock-allow" || bad "preserve adblock-allow"
grep -q 'update_nfqws_needed' "$ROOT/openwrt/usr/lib/rvpn/update.sh" \
	&& ok "conditional nfqws fetch" || bad "conditional nfqws fetch"
grep -q 'update-status' "$ROOT/openwrt/www/rvpn/cgi-bin/rvpn.cgi" \
	&& ok "CGI update-status" || bad "CGI update-status"
grep -q 'shipped_readonly' "$ROOT/openwrt/usr/lib/rvpn/ui-api.sh" \
	&& ok "shipped lists readonly" || bad "shipped lists readonly"
grep -q 'password_set' "$ROOT/openwrt/usr/lib/rvpn/ui-api.sh" \
	&& ok "vps password masked" || bad "vps password masked"
grep -q 'cgi_read_body' "$ROOT/openwrt/www/rvpn/cgi-bin/rvpn.cgi" \
	&& ok "POST body reader" || bad "POST body reader"
grep -q "method: 'POST'" "$ROOT/openwrt/www/rvpn/index.html" \
	&& ok "UI domains-set POST" || bad "UI domains-set POST"
grep -q 'SHA256SUMS' "$ROOT/tools/build-release.sh" \
	&& ok "build emits SHA256SUMS" || bad "build emits SHA256SUMS"

# --- CRLF strip after OTA ---
grep -q "s/\\\\r\\$//" "$ROOT/openwrt/usr/lib/rvpn/update.sh" \
	&& ok "OTA CRLF strip" || bad "OTA CRLF strip"

# --- nfqws arch prefers DISTRIB_ARCH ---
grep -q 'DISTRIB_ARCH' "$ROOT/openwrt/usr/lib/rvpn/nfqws-fetch.sh" \
	&& ok "nfqws DISTRIB_ARCH" || bad "nfqws DISTRIB_ARCH"

# --- copy_safe path traversal reject (inline mirror) ---
reject_rel() {
	rel_path=$1
	case "$rel_path" in
	''|/*) return 0 ;;
	esac
	printf '%s\n' "$rel_path" | tr '/' '\n' | grep -qx '\.\.' && return 0
	return 1
}
reject_rel '../etc/passwd' && ok "reject .. path" || bad "reject .. path"
reject_rel 'usr/lib/rvpn/x.sh' && bad "false reject good path" || ok "allow good path"

grep -q 'patreon.com' "$ROOT/openwrt/usr/share/rvpn/rules/patreon-domains.txt" \
	&& ok "patreon domains file" || bad "patreon-domains missing"
grep -E '^[[:space:]]*patreon\.com[[:space:]]*$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& bad "patreon still in vpn-domains (urltest)" || ok "patreon not in vpn-domains urltest"
grep -q 'Always eligible for urltest' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& bad "patreon still eligible for urltest" || ok "patreon excluded from urltest"
grep -q 'role=cursor' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "cursor dedicated TCP role" || bad "cursor role missing"
grep -q 'rvpn-cursor' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "cursor Reality urltest pool" || bad "rvpn-cursor urltest missing"
grep -q 'cursor_pool_tick' "$ROOT/openwrt/usr/lib/rvpn/watchdog.sh" \
	&& ok "watchdog heals cursor pool" || bad "cursor_pool_tick not in watchdog"
[ -f "$ROOT/openwrt/usr/lib/rvpn/cursor-pool.sh" ] \
	&& ok "cursor-pool.sh present" || bad "cursor-pool.sh missing"
grep -q 'cursor-domains.txt' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "cursor-domains in singbox" || bad "cursor-domains not wired"
grep -q 'twitch-domains.txt' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" && \
	grep -q 'twitch-domains.txt' "$ROOT/openwrt/usr/lib/rvpn/common.sh" \
	&& ok "Twitch Reality/FakeIP list wired" || bad "Twitch domain list not wired"
grep 'twitch_out=' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" | grep -qE 'cursor_out|discord_out' && \
	! grep -q 'rvpn-twitch' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "Twitch pinned to Reality not HY2-urltest" || bad "Twitch still on HY2-preferring urltest"
grep -q '^rumble\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" && \
	grep -q '^rumble\.cloud$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& ok "Rumble on VPN" || bad "Rumble missing from VPN"
grep -q '^sweezy-cursors\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" && \
	grep -q '^sweezy-wallpapers\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& ok "Sweezy Cursors on VPN" || bad "Sweezy Cursors missing from VPN"
grep -q '^curseforge\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" && \
	! grep -q '^curseforge\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/games-domains.txt" \
	&& ok "CurseForge site on VPN" || bad "CurseForge still DIRECT or missing"
grep -q '^geode-sdk\.org$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" && \
	grep -q '^absolllute\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& ok "Geode and MegaHack on VPN" || bad "Geode/MegaHack missing from VPN"
grep -q '^ubisoft\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/games-domains.txt" \
	&& ! grep -q '^ubisoft\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& ok "Ubisoft login stays direct" || bad "Ubisoft still split across VPN"
grep -q 'sub_uci_q' "$ROOT/openwrt/usr/lib/rvpn/sub.sh" \
	&& ok "subscription fields quoted for uci" || bad "subscription uci values not quoted"
grep -q '^sherlokbot\.net$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& ok "Sherlokbot on VPN" || bad "Sherlokbot missing from VPN"
grep -q '^lumalabs\.ai$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& ok "Luma Labs on VPN" || bad "Luma Labs missing from VPN"
grep -q '^anthropic\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/claude-domains.txt" \
	&& grep -q '^claude\.ai$' "$ROOT/openwrt/usr/share/rvpn/rules/claude-domains.txt" \
	&& grep -q '^claude\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/claude-domains.txt" \
	&& grep -q 'claude-domains.txt' "$ROOT/openwrt/usr/lib/rvpn/common.sh" \
	&& grep -q 'claude outbound' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ! grep -q '^api\.anthropic\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/cursor-domains.txt" \
	&& ok "Claude pinned to own HY2" || bad "Claude HY2 pin missing"
! grep -q '^3\.75\.221\.85/32$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-cidr.txt" \
	&& ok "ephemeral Viber AWS addresses are not pinned" || bad "Viber AWS /32 still in cidr"
grep -q '^viber\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& grep -q '^vbcdn\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& ok "Viber domains on VPN" || bad "Viber domains missing"
grep -q 'VIBER_UDP_NFT' "$ROOT/openwrt/usr/lib/rvpn/common.sh" \
	&& grep -q 'udp dport $VIBER_UDP_NFT tproxy' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& grep -q 'tcp dport $VIBER_TCP_NFT redirect' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& grep -q '\$viber_port_rule' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& grep 'viber_port_rule' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" | grep -q 'rvpn-urltest' \
	&& ok "Viber call ports on HY2" || bad "Viber call ports missing"
grep -q '^zoom\.us$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& grep -q '^zoom\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& grep -q '^zoomgov\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& grep -q '^134\.224\.0\.0/16$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-cidr.txt" \
	&& ok "zoom domains and media cidr" || bad "zoom vpn route missing"
grep -q '^rule34scroll\.app$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" && \
	grep -q '^rule34\.xxx$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& ok "rule34scroll on VPN" || bad "rule34scroll missing from VPN"
grep -q '^v77\.tiktokcdn\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/games-domains.txt" \
	&& bad "TikTok CDN edge still DIRECT" || ok "TikTok CDN not split DIRECT"
grep -q '/opt/rvpn/cache.db' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "FakeIP cache on persistent storage" || bad "FakeIP cache still tmp-only"
grep -q 'youtube-domains.txt' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" && \
	! grep -q 'youtube-domains.txt' "$ROOT/openwrt/usr/lib/rvpn/common.sh" && \
	grep -q 'yt_out=rvpn-urltest' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" && \
	grep -q 'yt_dns_server=fakeip' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "YouTube site FakeIP HY2" || bad "YouTube site not on VPN FakeIP"
grep -q '^spotify\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/spotify-domains.txt" && \
	grep -q 'role=spotify' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" && \
	grep -q '\$spotify_dom, "outbound": "\$spotify_out_j"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" && \
	grep -q 'no role=spotify node' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "Spotify pinned to role=spotify" || bad "Spotify HK route missing"
grep -q '^googlevideo\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" && \
	! grep -q '^googlevideo\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/youtube-domains.txt" && \
	grep -q '^youtubei\.googleapis\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/youtube-domains.txt" \
	&& ok "YT API youtube-domains, googlevideo VPN" || bad "YouTube media routing wrong"
grep -q 'zapret_google_profile' "$ROOT/openwrt/usr/lib/rvpn/zapret-strat.sh" \
	&& grep -q 'dpi-desync=fake,fakedsplit' "$ROOT/openwrt/usr/lib/rvpn/zapret-strat.sh" \
	&& ok "nfqws has Flowseal Google/YT profile" || bad "Google nfqws profile missing"
grep -q 'fake,fakedsplit' "$ROOT/openwrt/usr/share/rvpn/zapret-strategies/skvoz_rt.strategy" \
	&& grep -q '^skvoz_rt$' "$ROOT/openwrt/usr/share/rvpn/zapret-strategies/INDEX" \
	&& ok "skvoz_rt strategy present" || bad "skvoz_rt strategy missing"
grep -q '^youtube\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/youtube-domains.txt" && \
	grep -q '^googlevideo\.com$' "$ROOT/openwrt/usr/share/rvpn/zapret-strategies/lists/list-google.txt" \
	&& ok "YouTube fallback zapret hostlist present" || bad "YouTube hostlists incomplete"
grep -q 'general_alt11' "$ROOT/openwrt/usr/lib/rvpn/zapret-strat.sh" \
	&& ok "zapret default ALT11" || bad "zapret default not ALT11"
grep -q 'exec 8>&- 1000>&-' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" && \
	grep -q 'exec 8>&- 1000>&-' "$ROOT/openwrt/usr/lib/rvpn/watchdog.sh" && \
	grep -q 'exec 8>&- 1000>&-' "$ROOT/openwrt/usr/lib/rvpn/zapret.sh" \
	&& ok "daemon children close service locks" || bad "daemon lock FD close missing"
grep -q 'nft_apply_mss' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "PPPoE MSS clamp helper" || bad "MSS clamp missing"
grep -q 'ct state new' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "nft MSS syn-only" || bad "nft MSS syn-only"
grep -q 'rvpn_vpn_nat' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "nft TCP redirect table" || bad "nft TCP redirect table"
grep -q 'zapret_check' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "nft zapret goto chain" || bad "nft zapret goto chain"
grep -q 'default_mark' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "singbox default_mark" || bad "singbox default_mark"
grep -q '"tag": "redirect-in"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "singbox redirect inbound" || bad "singbox redirect inbound"
grep -q 'udp dport 443 ct state established,related accept' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& bad "stale direct QUIC bypasses reject" || ok "stale direct QUIC cannot bypass reject"
grep -q 'pool_uci_snap_refresh' "$ROOT/openwrt/usr/lib/rvpn/node-pool.sh" \
	&& ok "pool uci snapshot" || bad "pool uci snapshot"
grep -q 'uci batch' "$ROOT/openwrt/usr/lib/rvpn/sub.sh" \
	&& ok "sub uci batch import" || bad "sub uci batch import"
grep -q 'DNS_RESTART_COOLDOWN' "$ROOT/openwrt/usr/lib/rvpn/dns.sh" \
	&& ok "dns restart coalesce" || bad "dns restart coalesce"
grep -q 'fakeip_fallback_rule' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "FakeIP fallback after sniff" || bad "FakeIP fallback missing"
grep 'fakeip_fallback_rule=' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" | grep -q 'rvpn-urltest' && \
	! grep 'fakeip_fallback_rule=' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" | grep -q 'discord_out' \
	&& ok "generic FakeIP fallback stays urltest" || bad "generic FakeIP fallback pinned to Discord"
grep -q '35\.213\.0\.0/16' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-cidr.txt" \
	&& bad "shared GCP aggregate in Discord CIDR" || ok "shared GCP Discord aggregates removed"
grep -q '66\.22\.216\.0/23' "$ROOT/tools/sync-vpn-cidr.sh" && \
	grep -q '66\.22\.216\.0/23' "$ROOT/openwrt/usr/lib/rvpn/cidr-sync.sh" \
	&& ok "Discord RU CIDR persists across sync" || bad "Discord RU CIDR missing from generator"
grep -q '^wide-youtube\.l\.google\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/youtube-domains.txt" && \
	grep -q '^yt-video-upload\.l\.google\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/youtube-domains.txt" \
	&& ok "YouTube companion VPN rules" || bad "YouTube companion rules missing"
grep -q '^googleusercontent\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/dpi.txt" \
	&& bad "all Drive googleusercontent traffic in nfqws" || ok "DPI googleusercontent narrowed to YouTube"
grep -q '^discord-attachments-uploads-prd\.storage\.googleapis\.com$' \
	"$ROOT/openwrt/usr/share/rvpn/rules/discord-domains.txt" \
	&& ok "Discord storage upload pinned" || bad "Discord storage upload missing"
grep -q 'role.*=.*patreon' "$ROOT/openwrt/usr/lib/rvpn/node-pool.sh" \
	&& ok "pool skips disabling patreon node" || bad "pool may disable patreon"
grep -q 'dns_patreon_synthetic_apply' "$ROOT/openwrt/usr/lib/rvpn/dns.sh" \
	&& ok "patreon dnsmasq 198.19 synthetic" || bad "patreon dnsmasq synthetic missing"
grep -q 'no role=patreon node' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& grep -q 'Patreon → direct' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "patreon fail-closed to direct" || bad "patreon still falls back to urltest"
grep 'patreon_out=rvpn-urltest' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& bad "patreon_out defaults to urltest" || ok "patreon_out not urltest default"
grep -A20 'dns_heal_orphan()' "$ROOT/openwrt/usr/lib/rvpn/dns.sh" | grep -q 'dns_patreon_synthetic_clear' \
	&& ok "heal_orphan clears Patreon synthetic" || bad "heal_orphan leaves Patreon 198.19"
grep -A25 'dns_heal_orphan()' "$ROOT/openwrt/usr/lib/rvpn/dns.sh" | grep -q 'dns_patreon_synthetic_apply' \
	&& ok "heal_orphan reapplies Patreon when healthy" || bad "heal_orphan no Patreon reapply"
grep -q 'confdir_changed' "$ROOT/openwrt/usr/lib/rvpn/dns.sh" \
	&& ok "confdir change forces dnsmasq restart" || bad "confdir change may skip restart"
grep -q '198.19.0.0/24' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "patreon IP pool 198.19.0/24" || bad "patreon range missing"
grep -q '^bybit\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/bybit-domains.txt" \
	&& grep -q 'bybit_out=direct' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& grep -q 'dns_synthetic_range_clear "\$BYBIT_DNSMASQ_CONF"' "$ROOT/openwrt/usr/lib/rvpn/dns.sh" \
	&& ! grep -q '198.19.1.0/24 udp dport 443 reject' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ! grep -q 'domain_suffix": \$bybit_dom, "query_type"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& grep -q '\$bybit_dom, "outbound": "\$bybit_out_j"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "Bybit direct, no SOCKS or QUIC pin" || bad "Bybit still forced through SOCKS"
grep -q 'type": "fakeip"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ! grep -qE 'fakeip-patreon|"tag": "fakeip-patreon"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "single FakeIP server only" || bad "multiple FakeIP servers"
grep -q '198.18.0.0/16' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "VPN FakeIP 198.18/16 pool" || bad "VPN FakeIP fast pool missing"
grep -q 'fake_fast_j' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "fake_fast pool var" || bad "fake_fast pool missing"

# --- Telegram: VPN lists, not games/dpi; time100 stays off VPN ---
grep -q 'cdn-telegram.org' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& ok "telegram CDN in vpn-domains" || bad "telegram CDN missing"
grep -q 'tg.dev' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& ok "tg.dev in vpn-domains" || bad "tg.dev missing"
grep -qi 'telegram' "$ROOT/openwrt/usr/share/rvpn/rules/games-domains.txt" \
	&& bad "telegram in games-domains" || ok "telegram not in games-domains"
grep -qi 'telegram\|^t\.me$' "$ROOT/openwrt/usr/share/rvpn/rules/dpi.txt" \
	&& bad "telegram in dpi.txt" || ok "telegram not in dpi.txt"
grep -E '^[[:space:]]*time100\.ru[[:space:]]*$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& bad "time100.ru in vpn-domains" || ok "time100.ru not on VPN"
grep -q 'time100.ru' "$ROOT/openwrt/usr/share/rvpn/rules/dpi.txt" \
	&& ok "time100.ru in dpi.txt" || bad "time100.ru missing from dpi"

# --- Google Play APK CDN must be DIRECT (games before vpn FakeIP) ---
for h in play.google.com play.googleapis.com play-fe.googleapis.com \
	android.clients.google.com android.googleapis.com dl.google.com \
	gvt1.com gvt2.com gvt3.com; do
	grep -E "^[[:space:]]*${h}[[:space:]]*$" "$ROOT/openwrt/usr/share/rvpn/rules/games-domains.txt" \
		&& ok "Play DIRECT $h" || bad "Play missing DIRECT $h"
	grep -E "^[[:space:]]*${h}[[:space:]]*$" "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
		&& bad "Play on VPN $h" || true
done

# --- App Store / iOS DNS: FakeIP domains only reject HTTPS/SVCB (global REFUSED breaks iOS lookups) ---
grep -E '^[[:space:]]*(itunes\.apple\.com|mzstatic\.com|music\.apple\.com|apps\.apple\.com)[[:space:]]*$' \
	"$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& bad "App Store domain on VPN" || ok "App Store domains not on VPN"
grep -q 'push.apple.com' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& ok "APNs push on VPN" || bad "push.apple.com missing"
grep -qiE 'apple\.com|itunes|mzstatic' "$ROOT/openwrt/usr/share/rvpn/rules/games-domains.txt" \
	&& bad "Apple in games-domains (App Store experiment)" || ok "no Apple in games-domains"
# Global reject breaks oversub.cloud / App Store host lookup on iOS — must be scoped to vpn_dom
grep -q '{"query_type": \["HTTPS", "SVCB"\], "action": "reject"}' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& bad "global HTTPS/SVCB reject (breaks iOS DNS)" || ok "no global HTTPS reject"
grep -q '"domain_suffix": \$vpn_dom, "query_type": \["HTTPS", "SVCB"\], "action": "reject"' \
	"$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "HTTPS reject scoped to vpn domains" || bad "HTTPS reject not scoped"
grep -q "disable_quic '1'" "$ROOT/openwrt/etc/config/rvpn" \
	&& ok "disable_quic default 1" || bad "disable_quic default changed"

# --- sing-box: dns-in; early cidr urltest; early 198.19 patreon; sniff; Cursor; FakeIP fallback ---
grep -q '"inbound": \["dns-in"\]' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "dns-in hijack first" || bad "dns-in hijack missing"
grep -q 'early_ip_rule=' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "singbox early vpn_cidr route" || bad "singbox early ip route"
grep -q 'patreon_ip_rule=' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "singbox Patreon IP catch" || bad "Patreon IP catch missing"
grep -q '"timeout": "300ms"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "singbox sniff 300ms" || bad "singbox sniff timeout"
grep -q '"timeout": "50ms"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& bad "stale sniff 50ms" || ok "no stale sniff 50ms"
din=$(grep -n '"inbound": \["dns-in"\]' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" | head -1 | cut -d: -f1)
early=$(grep -n 'early_ip_rule' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" | tail -1 | cut -d: -f1)
patip=$(grep -n 'patreon_ip_rule' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" | tail -1 | cut -d: -f1)
sniff=$(grep -n '"action": "sniff"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" | head -1 | cut -d: -f1)
pat=$(grep -n 'patreon_dom.*"outbound"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" | head -1 | cut -d: -f1)
priv=$(grep -n 'ip_is_private' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" | head -1 | cut -d: -f1)
[ -n "$din" ] && [ -n "$sniff" ] && [ "$din" -lt "$sniff" ] \
	&& ok "dns-in before sniff" || bad "dns-in order"
[ -n "$early" ] && [ -n "$patip" ] && [ "$early" -lt "$patip" ] \
	&& ok "vpn_cidr early before Patreon IP" || bad "Patreon IP before vpn_cidr"
[ -n "$patip" ] && [ -n "$sniff" ] && [ "$sniff" -lt "$patip" ] \
	&& ok "Patreon IP after sniff (SOCKS/VLESS get SNI dest)" || bad "Patreon IP before sniff"
[ -n "$sniff" ] && [ -n "$pat" ] && [ "$sniff" -lt "$pat" ] \
	&& ok "sniff before patreon domain backup" || bad "patreon domain before sniff"
grep -q 'fakeip_fallback_rule' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "early FakeIP is fallback after domains" || bad "FakeIP fallback missing"
grep -n 'fakeip_fallback_rule' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" | head -5 | grep -q 'fake_fast' \
	&& ok "fallback uses fake_fast pool" || bad "fallback not fake_fast"
grep -q 'up_mbps' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "HY2 bandwidth hints" || bad "HY2 bandwidth hints"
grep -q "hy2_up_mbps '0'" "$ROOT/openwrt/etc/config/rvpn" \
	&& ok "HY2 bw default omit" || bad "HY2 bw default"
grep -q "hy2_use_bandwidth_hints '0'" "$ROOT/openwrt/etc/config/rvpn" \
	&& ok "HY2 bw hints opt-in default" || bad "HY2 bw hints default"
grep -q 'hy2_use_bandwidth_hints' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "HY2 bw hints gated" || bad "HY2 bw hints not gated"
grep -q "urltest_interval '3m'" "$ROOT/openwrt/etc/config/rvpn" \
	&& ok "urltest default 3m" || bad "urltest interval default"
grep -q "urltest_tolerance '30'" "$ROOT/openwrt/etc/config/rvpn" \
	&& ok "urltest tolerance 30" || bad "urltest tolerance default"
grep -Fq 'interrupt_exist_connections\":false' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "urltest keep streams on switch" || bad "urltest interrupt streams"
grep -q 'udp_timeout.: .5m' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "vpn udp_timeout 5m" || bad "vpn udp_timeout missing"
grep -q 'rewrite_ttl.: 600' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "FakeIP rewrite_ttl 600" || bad "FakeIP rewrite_ttl"
grep -q '"independent_cache": false' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "dns independent_cache off" || bad "dns independent_cache"
grep -q '"cache_capacity": 4096' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "dns cache_capacity 4096" || bad "dns cache_capacity"
grep -q '"store_rdrc": true' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "cache store_rdrc" || bad "cache store_rdrc"
grep -q 'tags.sorted' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "urltest priority sort" || bad "urltest priority sort"
grep -q 'sb_urltest_warmup' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "urltest warmup after start" || bad "urltest warmup missing"
grep -q 'connect_timeout.:.5s' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "outbound connect_timeout 5s" || bad "connect_timeout missing"
grep -q 'sb_wait_alive' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "sb_wait_alive ready poll" || bad "sb_wait_alive missing"
grep -q 'sb_hot_reload' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "sing-box hot reload helper" || bad "hot reload missing"
grep -q 'sb_fakeip_flush' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "FakeIP flush after domain reload" || bad "FakeIP flush missing"
grep -q '19294-19344' "$ROOT/openwrt/usr/lib/rvpn/common.sh" \
	&& grep -q '50000-50100' "$ROOT/openwrt/usr/lib/rvpn/common.sh" \
	&& grep -q 'DISCORD_VOICE_UDP_SB_B' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "Discord voice keeps both published UDP ranges" || bad "Discord voice range missing"
grep -q 'discord sticky' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "Discord voice sticky Reality" || bad "Discord not sticky"
grep -q 'Welcome to Cursor' "$ROOT/openwrt/usr/lib/rvpn/cursor-pool.sh" \
	&& grep -q 'probe port not ready' "$ROOT/openwrt/usr/lib/rvpn/cursor-pool.sh" \
	&& grep -q 'pause 30m' "$ROOT/openwrt/usr/lib/rvpn/cursor-pool.sh" \
	&& grep -q 'cursor_pool_step_locked' "$ROOT/openwrt/usr/lib/rvpn/cursor-pool.sh" \
	&& grep -q 'port is not numeric' "$ROOT/openwrt/usr/lib/rvpn/sub.sh" \
	&& ! grep -q 'Solo this exit' "$ROOT/openwrt/usr/lib/rvpn/cursor-pool.sh" \
	&& grep -q 'await saveListEditor' "$ROOT/openwrt/www/rvpn/index.html" \
	&& ok "failover is one node per tick and lists save" || bad "discord failover guards missing"
grep -q 'vps_\*\|vps-\*)' "$ROOT/openwrt/usr/lib/rvpn/cursor-pool.sh" \
	&& grep -q 'vps_\*\|vps-\*)' "$ROOT/openwrt/usr/lib/rvpn/sub.sh" \
	&& ok "own VPS Reality excluded from Discord sticky" || bad "own VPS still a Discord candidate"
grep -q 'discord sticky' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "Discord sticky Reality (not urltest)" || bad "Discord not sticky"
grep -q 'udp dport $DISCORD_VOICE_UDP_NFT tproxy' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "Discord CF voice UDP ports tproxied" || bad "Discord voice ports not in nft"
grep -q '\$discord_voice_rule' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "Discord voice port rule → discord_out" || bad "Discord voice port rule missing"
grep -q 'udp dport $PHOTON_UDP_NFT tproxy' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "Photon PUN UDP ports tproxied" || bad "Photon UDP ports not in nft"
grep -q '\$photon_udp_rule' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "Photon UDP port rule wired" || bad "Photon UDP port rule missing"
grep -q 'cursor-cdn\.com' "$ROOT/openwrt/usr/share/rvpn/rules/cursor-domains.txt" && \
	grep -q 'accounts\.x\.ai' "$ROOT/openwrt/usr/share/rvpn/rules/cursor-domains.txt" \
	&& ok "Cursor CDN+auth domains listed" || bad "Cursor CDN/auth domains missing"
grep 'photon_udp_rule' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" | grep -q 'rvpn-urltest' \
	&& ok "Photon UDP on HY2 not Cursor Reality" || bad "Photon still shares Cursor Reality"
grep -q '^exitgames\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/games-domains.txt" \
	&& ok "Photon domains stay real DNS" || bad "Photon domains missing from games-domains"
grep -q '^stun\.l\.google\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/games-domains.txt" && \
	grep -q '^epicgames\.dev$' "$ROOT/openwrt/usr/share/rvpn/rules/games-domains.txt" \
	&& ok "EOS STUN + epicgames.dev stay DIRECT" || bad "EOS STUN/API still FakeIP"
grep -q 'watchdog_nfqws_tick' "$ROOT/openwrt/usr/lib/rvpn/watchdog.sh" \
	&& ok "watchdog heals dead nfqws" || bad "watchdog nfqws heal missing"
grep -q 'NFT_VPN_SCHEMA' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "nft vpn schema forces rule recreate" || bad "nft vpn schema missing"
grep -q 'One validation/dedup pass' "$ROOT/openwrt/usr/lib/rvpn/common.sh" \
	&& ok "vpn domains single merge pass" || bad "vpn domains merge not single-pass"
grep -Fq 'kill -HUP "$pid"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "hot reload via SIGHUP" || bad "hot reload SIGHUP missing"
grep -Fq 'configs?force=true' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& bad "Clash PUT /configs is a no-op reload" || ok "no fake Clash-API reload"
grep -q '"type": "doh"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& bad "DoH local DNS still present" || ok "no DoH local DNS"
grep -q 'via-vpn' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& bad "unused via-vpn DNS still present" || ok "no unused via-vpn DNS"
grep -q 'workers=4' "$ROOT/openwrt/usr/lib/rvpn/node-pool.sh" \
	&& ok "pool probe workers default 4" || bad "pool workers default"
grep -q 'POOL_DIR/changed' "$ROOT/openwrt/usr/lib/rvpn/node-pool.sh" \
	&& ok "pool skip reload if unchanged" || bad "pool always reloads"
grep -q 'wan_wait_ready' "$ROOT/openwrt/usr/lib/rvpn/common.sh" \
	&& ok "wan_wait_ready helper" || bad "wan_wait_ready missing"
grep -q 'wan_wait_ready 30' "$ROOT/openwrt/usr/lib/rvpn/health.sh" \
	&& ok "start waits for default route" || bad "health_preflight no WAN wait"
grep -q 'DNS_RESTART_PENDING' "$ROOT/openwrt/usr/lib/rvpn/dns.sh" \
	&& ok "dns confdir pending drain" || bad "dns coalesced restart drops"
grep -q 'dns_ensure_cachesize' "$ROOT/openwrt/usr/lib/rvpn/dns.sh" \
	&& ok "dnsmasq cachesize bump" || bad "dnsmasq cachesize missing"
grep -q 'DNS_CACHE_SIZE=4000' "$ROOT/openwrt/usr/lib/rvpn/dns.sh" \
	&& ok "dnsmasq cachesize 4000" || bad "dnsmasq cachesize value"
grep -Fq 'proxy|telegram.org|/' "$ROOT/openwrt/usr/lib/rvpn/selftest.sh" \
	&& ok "selftest telegram probe" || bad "selftest telegram missing"
grep -q 'dns_heal_orphan' "$ROOT/openwrt/usr/lib/rvpn/watchdog.sh" \
	&& bad "watchdog fail-open still multi DNS" || ok "watchdog single DNS fail-open"
grep -q 'dns_apply_aaaa_only' "$ROOT/openwrt/usr/lib/rvpn/watchdog.sh" \
	&& ok "watchdog aaaa when zapret" || bad "watchdog aaaa path missing"
grep -q 'tproxy ip to :$port meta mark set 0x1 counter' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& bad "nft UDP tproxy still has counter" || ok "nft UDP tproxy no counter"
grep -q 'update.restart' "$ROOT/openwrt/usr/lib/rvpn/update.sh" \
	&& ok "OTA flags restart" || bad "OTA no restart flag"

# --- nft QUIC skips vpn_cidr (TG real IPs) ---
grep -q 'ip daddr @vpn_cidr accept' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "nft quic skip vpn_cidr" || bad "nft quic skip vpn_cidr"

# --- DNS orphan heal / failsafe ---
grep -q 'dns_heal_orphan' "$ROOT/openwrt/usr/lib/rvpn/dns.sh" \
	&& ok "dns_heal_orphan" || bad "dns_heal_orphan missing"
grep -q 'DNS_PERSIST_DIR' "$ROOT/openwrt/usr/lib/rvpn/dns.sh" \
	&& ok "dns persistent backup" || bad "dns persistent backup"
grep -q 'dns_heal_orphan' "$ROOT/openwrt/etc/init.d/rvpn" \
	&& ok "init heal on start" || bad "init heal on start"
grep -q 'both layers off' "$ROOT/openwrt/etc/init.d/rvpn" \
	&& ok "init both-off cleanup" || bad "init both-off cleanup"
grep -q "sysCmd('start')" "$ROOT/openwrt/www/rvpn/index.html" \
	&& ok "UI start button wired" || bad "UI start missing"
grep -q 'doFailsafe' "$ROOT/openwrt/www/rvpn/index.html" \
	&& ok "UI failsafe" || bad "UI failsafe"
grep -q 'ui_failsafe_run' "$ROOT/openwrt/usr/lib/rvpn/ui-api.sh" \
	&& ok "ui_failsafe_run" || bad "ui_failsafe_run"
grep -q 'failsafe)' "$ROOT/openwrt/www/rvpn/cgi-bin/rvpn.cgi" \
	&& ok "CGI failsafe" || bad "CGI failsafe"
grep -q 'dns_orphan' "$ROOT/openwrt/usr/lib/rvpn/selftest.sh" \
	&& ok "selftest dns_orphan" || bad "selftest dns_orphan"
grep -q 'failsafe_hint' "$ROOT/openwrt/usr/lib/rvpn/selftest.sh" \
	&& ok "selftest failsafe_hint" || bad "selftest failsafe_hint"
grep -q '\\037' "$ROOT/openwrt/usr/lib/rvpn/clash-parse.awk" \
	&& ok "sub US delimiter" || bad "sub US delimiter"
grep -q 'corrupt reality' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "skip corrupt reality nodes" || bad "skip corrupt reality"
grep -q "tr -d '\\\\r'" "$ROOT/openwrt/usr/lib/rvpn/zapret.sh" \
	&& ok "nfqws CRLF strip" || bad "nfqws CRLF strip"
grep -q 'dns_lan_resolve_ok' "$ROOT/openwrt/usr/lib/rvpn/dns.sh" \
	&& ok "dns_lan_resolve_ok" || bad "dns_lan_resolve_ok"
grep -q 'dns_lan_resolve_ok' "$ROOT/openwrt/etc/init.d/rvpn" \
	&& ok "init DNS probe" || bad "init DNS probe"
grep -q 'rvpn_failsafe_hold' "$ROOT/openwrt/usr/lib/rvpn/common.sh" \
	&& ok "failsafe hold helpers" || bad "failsafe hold helpers"
grep -q 'failsafe_hold' "$ROOT/openwrt/etc/init.d/rvpn" \
	&& ok "init respects hold" || bad "init respects hold"
grep -q 'RVPN_CLEAR_HOLD=1' "$ROOT/openwrt/www/rvpn/cgi-bin/rvpn.cgi" \
	&& ok "CGI start clears hold" || bad "CGI start clears hold"
grep -q 'rvpn_with_lock_timeout' "$ROOT/openwrt/www/rvpn/cgi-bin/rvpn.cgi" \
	&& ok "failsafe short lock" || bad "failsafe short lock"
grep -q '^failsafe)' "$ROOT/openwrt/usr/bin/rvpnctl" \
	&& ok "rvpnctl failsafe" || bad "rvpnctl failsafe"
grep -q 'corrupt_nodes' "$ROOT/openwrt/usr/lib/rvpn/health.sh" \
	&& ok "status corrupt_nodes" || bad "status corrupt_nodes"
grep -q 'zapret-strategies/\*.strategy' "$ROOT/openwrt/usr/lib/rvpn/update.sh" \
	&& ok "OTA strip strategy CRLF" || bad "OTA strip strategy CRLF"
grep -q 'symlink escape' "$ROOT/openwrt/usr/lib/rvpn/update.sh" \
	&& ok "OTA symlink reject" || bad "OTA symlink reject"
grep -q 'failsafe_hold' "$ROOT/openwrt/www/rvpn/index.html" \
	&& ok "UI hold banner" || bad "UI hold banner"

# --- kernel WireGuard bulk path ---
test -f "$ROOT/openwrt/usr/lib/rvpn/bulk-wg.sh" \
	&& ok "bulk-wg.sh present" || bad "bulk-wg.sh missing"
test -f "$ROOT/openwrt/usr/share/rvpn/rules/bulk-wg-cidr.txt" \
	&& ok "bulk-wg-cidr.txt present" || bad "bulk-wg-cidr.txt missing"
test -f "$ROOT/tools/bench-vpn.sh" \
	&& ok "bench-vpn.sh present" || bad "bench-vpn.sh missing"
grep -q "option bulk_wg_enabled '0'" "$ROOT/openwrt/etc/config/rvpn" \
	&& ok "bulk_wg_enabled default off" || bad "bulk_wg_enabled not default off"
grep -q "option bulk_wg_mark '0x20'" "$ROOT/openwrt/etc/config/rvpn" && \
	grep -q "option bulk_wg_table '120'" "$ROOT/openwrt/etc/config/rvpn" \
	&& ok "bulk mark 0x20 table 120" || bad "bulk mark/table missing"
grep -q "option tproxy_mark '0x1'" "$ROOT/openwrt/etc/config/rvpn" && \
	grep -q "option route_table '100'" "$ROOT/openwrt/etc/config/rvpn" \
	&& ok "sing-box mark 0x1 table 100 unchanged" || bad "tproxy mark/table changed"
grep -q 'NFT_VPN_SCHEMA=8' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "nft vpn schema 8" || bad "nft vpn schema not 8"
grep -q 'meta mark \$bmark return' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" && \
	grep -q 'nft_bulk_mark' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "nft TPROXY/redirect skip bulk mark" || bad "nft does not skip bulk mark"
grep -q 'meta mark \$(nft_bulk_mark) accept' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "nft QUIC allows bulk mark" || bad "nft QUIC does not allow bulk"
grep -q 'meta mark \$bmark return' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" && \
	grep -q 'oifname "\$bifc" return' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "nft zapret skips bulk mark and wg iface" || bad "nft zapret still inspects bulk"
grep -q 'bulk_wg_tick' "$ROOT/openwrt/usr/lib/rvpn/watchdog.sh" && \
	grep -q 'bulk_wg_flush' "$ROOT/openwrt/usr/lib/rvpn/watchdog.sh" \
	&& ok "watchdog handshake failover" || bad "watchdog bulk failover missing"
grep -q 'bulk_wg_flush' "$ROOT/openwrt/etc/init.d/rvpn" && \
	grep -q 'bulk_wg_flush' "$ROOT/openwrt/usr/lib/rvpn/ui-api.sh" \
	&& ok "failopen strips only bulk path" || bad "failopen missing bulk flush"
grep -q 'bulk-wg YouTube probe failed' "$ROOT/openwrt/usr/lib/rvpn/bulk-wg.sh" \
	&& ok "bulk apply probes YouTube via tunnel" || bad "bulk apply has no YouTube probe"
	grep -q 'yt_out=rvpn-urltest' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" && \
	grep -q 'yt_dns_server=fakeip' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "YouTube FakeIP HY2" || bad "YouTube DNS path missing"
! grep -q 'youtube-domains.txt' "$ROOT/openwrt/usr/lib/rvpn/common.sh" \
	&& ok "FakeIP merge never includes YouTube" || bad "YouTube still merged into FakeIP"
grep -q '142.250.0.0/15' "$ROOT/openwrt/usr/share/rvpn/rules/bulk-wg-cidr.txt" && \
	grep -q '149.154.160.0/20' "$ROOT/openwrt/usr/share/rvpn/rules/bulk-wg-cidr.txt" \
	&& ok "bulk CIDR has Google+Telegram" || bad "bulk CIDR missing Google/Telegram"
! grep -qiE 'discord|cursor|twitch|patreon' "$ROOT/openwrt/usr/share/rvpn/rules/bulk-wg-cidr.txt" \
	&& ok "bulk CIDR excludes Discord/Cursor/Twitch/Patreon" || bad "bulk CIDR includes sensitive routes"
grep -q 'cursor_out_j' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" && \
	grep -q '\$cursor_dom, "outbound": "\$cursor_out_j"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "Cursor route unchanged" || bad "Cursor route changed"
grep -q '\$discord_dom, "outbound": "\$discord_out_j"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" && \
	grep -q '\$twitch_dom, "outbound": "\$twitch_out_j"' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "Discord/Twitch stay pinned" || bad "Discord/Twitch route changed"
grep -q 'udp dport \$DISCORD_VOICE_UDP_NFT tproxy' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "Discord voice still tproxied" || bad "Discord voice tproxy missing"
grep -q 'add_check "bulk_wg"' "$ROOT/openwrt/usr/lib/rvpn/selftest.sh" \
	&& ok "selftest reports bulk path" || bad "selftest bulk check missing"
grep -q 'lookup 100' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" && \
	grep -q 'lookup "\$tbl"' "$ROOT/openwrt/usr/lib/rvpn/bulk-wg.sh" \
	&& ok "fwmark tables 100 and 120 stay separate" || bad "fwmark table collision"

# --- dns backup sanity (no OpenWrt): empty/FakeIP files ---
tmpd=$(mktemp -d)
listen=127.0.0.42
printf '%s\n' '8.8.8.8' >"$tmpd/ok"
printf '%s\n' "$listen" >"$tmpd/bad"
: >"$tmpd/empty"
dns_backup_file_sane_test() {
	f=$1
	[ -f "$f" ] || return 1
	grep -Fq "$listen" "$f" 2>/dev/null && return 1
	return 0
}
dns_backup_file_sane_test "$tmpd/ok" && ok "backup sane ok" || bad "backup sane ok"
dns_backup_file_sane_test "$tmpd/bad" && bad "backup rejects fakeip" || ok "backup rejects fakeip"
dns_backup_file_sane_test "$tmpd/empty" && ok "empty backup sane" || bad "empty backup sane"
rm -rf "$tmpd"

# --- audit optimizations (P0/P1) ---
grep -q 'pool_is_dedicated_role' "$ROOT/openwrt/usr/lib/rvpn/node-pool.sh" && \
	grep -q '"spotify"' "$ROOT/openwrt/usr/lib/rvpn/node-pool.sh" \
	&& ok "pool protects role=spotify" || bad "pool may disable spotify"
grep -q '7>&-' "$ROOT/openwrt/usr/lib/rvpn/cursor-pool.sh" && \
	grep -q '7>&-' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "cursor-pool lock FD 7 closed in children" || bad "cursor-pool FD 7 leak"
grep -q 'flush set inet rvpn_vpn vpn_cidr' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "nft vpn_cidr atomic hot-update" || bad "nft vpn_cidr hot-update not atomic"
! sed -n '/^bulk_wg_tick()/,/^}/p' "$ROOT/openwrt/usr/lib/rvpn/bulk-wg.sh" | grep -q 'sb_reload_domains' \
	&& ok "bulk_wg_tick avoids unnecessary sing-box reloads" || bad "bulk_wg_tick still reloads sing-box"
grep -q 'spotify-domains.txt' "$ROOT/openwrt/usr/lib/rvpn/common.sh" \
	&& ok "spotify-domains merged into FakeIP" || bad "spotify-domains missing from FakeIP merge"
grep -q 'sub_iso_to_epoch' "$ROOT/openwrt/usr/lib/rvpn/sub.sh" \
	&& ok "sub_hours_since_sync parses last_sync across reboot" || bad "sub_hours_since_sync still tmp-only"
test -f "$ROOT/openwrt/etc/sysctl.d/99-rvpn-perf.conf" && \
	grep -q 'rmem_max' "$ROOT/openwrt/etc/sysctl.d/99-rvpn-perf.conf" \
	&& ok "router sysctl perf config present" || bad "router sysctl perf config missing"
grep -q 'oifname "pppoe-\*"' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "nft MSS clamp matches pppoe-*" || bad "nft MSS clamp hardcoded pppoe-wan"
grep -q -- '--resolve "www.youtube.com:443:' "$ROOT/openwrt/usr/lib/rvpn/bulk-wg.sh" && \
	grep -q 'ip rule add from "\$wg_ip/32"' "$ROOT/openwrt/usr/lib/rvpn/bulk-wg.sh" \
	&& ok "bulk-wg YouTube probe bypasses FakeIP and routes via wg" || bad "bulk-wg YouTube probe broken"
grep -q 'GOMEMLIMIT' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "sing-box Go memory ceiling set" || bad "sing-box GOMEMLIMIT missing"
grep -q 'v9\.tiktokcdn\.com' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" && \
	grep -q 'v9\.tiktokcdn\.com.*\$patreon_out_j' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "TikTok EdgeNext v9 steered off AEZA" || bad "TikTok v9 route missing"
grep -q '^ttwstatic\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" && \
	grep -q '^muscdn\.com$' "$ROOT/openwrt/usr/share/rvpn/rules/vpn-domains.txt" \
	&& ok "TikTok CDN companion domains present" || bad "TikTok CDN companion domains missing"
! sed -n '/^nft_apply_quic()/,/^}/p' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" | grep -q 'ip daddr \$fake accept' \
	&& ok "nft QUIC rejects FakeIP UDP/443 (fast TCP fallback)" || bad "nft QUIC still accepts FakeIP UDP/443"

# --- rvpn-fast zero-copy splice accelerator ---
test -f "$ROOT/openwrt/usr/lib/rvpn/fast.sh" \
	&& ok "fast.sh present" || bad "fast.sh missing"
test -f "$ROOT/tools/rvpn-fast/rvpn_fast_common.h" && \
	test -f "$ROOT/tools/rvpn-fast/rvpn_fast_client.c" && \
	test -f "$ROOT/tools/rvpn-fast/rvpn_fast_server.c" \
	&& ok "rvpn-fast C sources present" || bad "rvpn-fast C sources missing"
grep -q "option fast_enabled '0'" "$ROOT/openwrt/etc/config/rvpn" \
	&& ok "fast_enabled default off" || bad "fast_enabled not default off"
grep -q 'fast_alive' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" && \
	grep -q 'tcp_redir_port' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "nft redirects TCP via rvpn-fast when alive with sing-box fallback" || bad "nft missing rvpn-fast hook"
grep -q 'meta l4proto udp meta mark set \$mark' "$ROOT/openwrt/usr/lib/rvpn/bulk-wg.sh" \
	&& ok "bulk-wg yields TCP to rvpn-fast when alive" || bad "bulk-wg still steals TCP from rvpn-fast"
grep -q 'watchdog_fast_tick' "$ROOT/openwrt/usr/lib/rvpn/watchdog.sh" \
	&& ok "watchdog monitors rvpn-fast" || bad "watchdog missing rvpn-fast tick"
grep -q 'fast_stop' "$ROOT/openwrt/etc/init.d/rvpn" && \
	grep -q 'fast_stop' "$ROOT/openwrt/usr/lib/rvpn/ui-api.sh" \
	&& ok "failopen/failsafe stop rvpn-fast" || bad "failopen/failsafe missing fast_stop"
grep -q 'fast_reload' "$ROOT/openwrt/usr/lib/rvpn/singbox.sh" \
	&& ok "domain reload syncs rvpn-fast" || bad "singbox reload missing fast_reload"
grep -q 'is_forbidden_ipv4_host' "$ROOT/tools/rvpn-fast/rvpn_fast_server.c" \
	&& ok "rvpn-fast-server SSRF/private IP guard" || bad "rvpn-fast-server missing SSRF guard"
grep -q 'SO_MARK' "$ROOT/tools/rvpn-fast/rvpn_fast_common.h" \
	&& ok "rvpn-fast WAN socket clears SO_MARK" || bad "rvpn-fast missing SO_MARK zeroing"

# --- zapret2 / nfqws2 integration ---
grep -q 'NFQWS2_BIN=/opt/rvpn/nfqws2' "$ROOT/openwrt/usr/lib/rvpn/zapret.sh" && \
	grep -q 'zapret_use_v2' "$ROOT/openwrt/usr/lib/rvpn/zapret.sh" \
	&& ok "zapret.sh supports nfqws2 with v1 fallback" || bad "zapret.sh missing nfqws2 support"
grep -q 'zapret_strat_resolve_v2_args' "$ROOT/openwrt/usr/lib/rvpn/zapret-strat.sh" && \
	grep -q 'lua-desync=multidisorder' "$ROOT/openwrt/usr/lib/rvpn/zapret-strat.sh" \
	&& ok "zapret-strat.sh has Flowseal 2.0 ALT14 profile" || bad "zapret-strat.sh missing v2 profile"
grep -q '0x40000000' "$ROOT/openwrt/usr/lib/rvpn/nft.sh" \
	&& ok "nft zapret skips desync mark 0x40000000" || bad "nft zapret missing desync anti-loop mark"
grep -q "option zapret_engine 'auto'" "$ROOT/openwrt/etc/config/rvpn" \
	&& ok "zapret_engine default auto" || bad "zapret_engine default missing"
grep -q 'bulk_wg_discord_udp_enabled' "$ROOT/openwrt/usr/lib/rvpn/bulk-wg.sh" && \
	grep -q 'DISCORD_VOICE_UDP_NFT' "$ROOT/openwrt/usr/lib/rvpn/bulk-wg.sh" \
	&& ok "bulk-wg routes Discord media UDP over wgfi" || bad "bulk-wg Discord UDP missing"
grep -q 'alive_ips' "$ROOT/openwrt/usr/lib/rvpn/node-pool.sh" && \
	grep -q 'sb_reload_domains' "$ROOT/openwrt/usr/lib/rvpn/sub.sh" \
	&& ok "pool enforces distinct-IP diversity and sub_refresh reloads sing-box" || bad "pool diversity or sub_refresh reload missing"
grep -q 'connect_happy_eyeballs' "$ROOT/tools/rvpn-fast/rvpn_fast_server.c" && \
	grep -q 'AF_UNSPEC' "$ROOT/tools/rvpn-fast/rvpn_fast_server.c" && \
	grep -q 'out->has_v6' "$ROOT/tools/rvpn-fast/rvpn_fast_server.c" && \
	grep -q 'dn\.offset == 0' "$ROOT/tools/rvpn-fast/rvpn_fast_server.c" \
	&& ok "rvpn-fast-server uses RFC 8305 IPv6-first Happy Eyeballs with L7 fallback" || bad "rvpn-fast-server missing Happy Eyeballs"

if [ "$fail" -ne 0 ]; then
	printf '\n%d test(s) failed\n' "$fail"
	exit 1
fi
printf '\nall tests passed\n'
