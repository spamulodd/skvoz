#!/bin/sh
# shellcheck disable=SC2034
# Idempotent source (CGI loads many libs that all pull common).
[ "${RVPN_COMMON_SOURCED:-0}" = "1" ] && return 0
RVPN_COMMON_SOURCED=1

RVPN_LIB=/usr/lib/rvpn
RVPN_RULES=/usr/share/rvpn/rules
RVPN_RUN=/tmp/rvpn
# nfqws hostlist/pid — world-traversable (nfqws may drop privs; not under RVPN_RUN 700)
RVPN_NFQ_RUN=${RVPN_NFQ_RUN:-/var/run/rvpn-nfq}
RVPN_CFG=/etc/config/rvpn
RVPN_SB_JSON=/tmp/rvpn/sing-box.json
RVPN_LOG=/tmp/rvpn/rvpn.log
RVPN_STATE=/tmp/rvpn/state
RVPN_WD_PID=$RVPN_RUN/watchdog.pid
RVPN_SVC_LOCK=$RVPN_RUN/service.lock
RVPN_SB_RELOAD_LOCK=$RVPN_RUN/sb_reloading
RVPN_SB_RELOAD_FLOCK=$RVPN_RUN/sb_reload.flock
# Soft failsafe: persist across reboot until explicit «Включить сервис»
RVPN_FAILSAFE_HOLD=/etc/rvpn/failsafe.hold
RVPN_FAILSAFE_HOLD_RUN=$RVPN_RUN/failsafe.hold
# Discord voice: hostname traffic is FakeIP, ASN traffic is vpn-cidr.
# 50000-50100 is the narrow published RTC range used when the client has only an IP.
DISCORD_VOICE_UDP_NFT="{ 19294-19344, 50000-50100 }"
DISCORD_VOICE_UDP_SB_A=19294:19344
DISCORD_VOICE_UDP_SB_B=50000:50100
# Compat alias (older scripts)
DISCORD_VOICE_UDP_SB=19294:19344
# Photon PUN (Phasmophobia etc.): Game Server IP has no DNS/SNI. Do NOT include
# 27000-27002 — that range is Steam.
PHOTON_UDP_NFT=5055-5058
PHOTON_UDP_SB=5055:5058
# Viber calls/media use raw IPs (no SNI) on these ports. 80/443 stay on the domain rule.
# UDP 9785 is the extra voice port; TCP uses the four ports from Viber's desktop guide.
VIBER_UDP_NFT="{ 4244, 5242, 5243, 7985, 9785 }"
VIBER_TCP_NFT="{ 4244, 5242, 5243, 7985 }"

[ -d "$RVPN_RUN" ] || {
	mkdir -p "$RVPN_RUN" 2>/dev/null || true
	chmod 700 "$RVPN_RUN" 2>/dev/null || true
}
[ -d "$RVPN_NFQ_RUN" ] || {
	mkdir -p "$RVPN_NFQ_RUN" 2>/dev/null || true
	chmod 755 "$RVPN_NFQ_RUN" 2>/dev/null || true
}

_RVPN_TAB=$(printf '\t')
_RVPN_CR=$(printf '\r')
_RVPN_NL=$(printf '\n')

log() {
	echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >>"$RVPN_LOG"
	logger -t rvpn "$*"
}

uci_get() {
	uci -q get "rvpn.main.$1"
}

# A carrier alone is not usable WAN: PPPoE exposes carrier before installing
# the default route. Starting sing-box in that gap causes a retry storm and
# slow DNS after every reboot.
wan_route_ready() {
	ip -4 route show default 2>/dev/null | grep -q '^default '
}

# Cached WAN probe (file, ~45s) — UI/status must not ping every request.
wan_ok() {
	c=$RVPN_RUN/wan_ok.cache
	now=$(date +%s 2>/dev/null || echo 0)
	if [ -f "$c" ] && [ "$now" != 0 ]; then
		# format: ts val
		read -r ts val <<EOF
$(cat "$c" 2>/dev/null)
EOF
		case "$ts" in ''|*[!0-9]*) ;; *)
			age=$((now - ts))
			if [ "$age" -ge 0 ] && [ "$age" -lt 45 ]; then
				# Never trust a cached success after the default route vanished.
				[ "$val" = "1" ] && wan_route_ready
				return $?
			fi
			;;
		esac
	fi
	ok=0
	# Fast path: route + PPPoE carrier (no ping wait).
	for _if in pppoe-wan6 pppoe-wan wan; do
		[ -f "/sys/class/net/$_if/carrier" ] || continue
		if [ "$(cat "/sys/class/net/$_if/carrier" 2>/dev/null)" = "1" ] && wan_route_ready; then
			ok=1
			break
		fi
	done
	if [ "$ok" != "1" ]; then
		if ping -c1 -W1 192.168.100.1 >/dev/null 2>&1 || ping -c1 -W1 1.1.1.1 >/dev/null 2>&1; then
			ok=1
		fi
	fi
	mkdir -p "$RVPN_RUN" 2>/dev/null || true
	echo "$now $ok" >"$c" 2>/dev/null || true
	[ "$ok" = "1" ]
}

# Cold boot helper: wait for a usable default route, not merely link carrier.
# Clears the health cache each pass so an early negative result cannot delay
# startup for its full TTL.
wan_wait_ready() {
	limit=${1:-30}
	case "$limit" in ''|*[!0-9]*) limit=30 ;; esac
	i=0
	while [ "$i" -lt "$limit" ]; do
		rm -f "$RVPN_RUN/wan_ok.cache" 2>/dev/null || true
		wan_ok && return 0
		i=$((i + 1))
		sleep 1
	done
	return 1
}

# Cached nft table existence (~30s) — status/health share one probe per window.
rvpn_nft_table_ok() {
	tbl=$1
	ttl=${2:-30}
	c=$RVPN_RUN/nft.${tbl}.cache
	now=$(date +%s 2>/dev/null || echo 0)
	if [ -f "$c" ] && [ "$now" != 0 ]; then
		read -r ts val <<EOF
$(cat "$c" 2>/dev/null)
EOF
		case "$ts" in ''|*[!0-9]*) ;; *)
			age=$((now - ts))
			if [ "$age" -ge 0 ] && [ "$age" -lt "$ttl" ]; then
				[ "$val" = "1" ]
				return $?
			fi
			;;
		esac
	fi
	ok=0
	nft list table inet "$tbl" >/dev/null 2>&1 && ok=1
	echo "$now $ok" >"$c" 2>/dev/null || true
	[ "$ok" = "1" ]
}

# nfqws running? pidfile first, pgrep last resort.
nfqws_alive() {
	if [ -f "${RVPN_NFQ_RUN}/nfqws.pid" ] && kill -0 "$(cat "${RVPN_NFQ_RUN}/nfqws.pid" 2>/dev/null)" 2>/dev/null; then
		return 0
	fi
	if [ -f "$RVPN_RUN/nfqws.pid" ] && kill -0 "$(cat "$RVPN_RUN/nfqws.pid" 2>/dev/null)" 2>/dev/null; then
		return 0
	fi
	if [ -f /tmp/rvpn/nfqws.pid ] && kill -0 "$(cat /tmp/rvpn/nfqws.pid 2>/dev/null)" 2>/dev/null; then
		return 0
	fi
	pgrep -f '^/opt/rvpn/nfqws2?( |$)' >/dev/null 2>&1 || pgrep -f '^/opt/rvpn/nfqws' >/dev/null 2>&1
}

# Drop UI/status caches after nft/DNS/service state changes.
rvpn_ui_cache_flush() {
	rm -f "$RVPN_RUN/health_status.json.cache" \
		"$RVPN_RUN/ui_snapshot.json.cache" \
		"$RVPN_RUN/nft.rvpn_vpn.cache" \
		"$RVPN_RUN/nft.rvpn_zapret.cache" 2>/dev/null || true
}

# sing-box alive via pidfile (cheap); falls back to pgrep.
sb_alive() {
	if [ -f "$RVPN_RUN/sing-box.pid" ]; then
		kill -0 "$(cat "$RVPN_RUN/sing-box.pid" 2>/dev/null)" 2>/dev/null && return 0
	fi
	[ -n "$(sb_pids)" ]
}

# Local mixed inbound (sing-box) — app-store / GitHub fetches when VPN is up.
RVPN_MIXED_PROXY=${RVPN_MIXED_PROXY:-127.0.0.1:10808}

# True when VPN layer is on and sing-box can proxy local curl.
rvpn_proxy_ready() {
	[ "$(uci_get vpn_enabled)" = "1" ] || return 1
	sb_alive || return 1
	return 0
}

# curl wrapper: prefer HTTP proxy via sing-box mixed-in (GitHub etc. → VPN).
# Falls back to direct if proxy fails or VPN off.
# Usage: rvpn_curl [curl args...]   (do not pass -x yourself)
rvpn_curl() {
	if rvpn_proxy_ready; then
		if curl --connect-timeout 5 --proxy "http://${RVPN_MIXED_PROXY}" "$@"; then
			return 0
		fi
		log "rvpn_curl: proxy ${RVPN_MIXED_PROXY} failed — retry direct"
	fi
	curl "$@"
}

# Escape string for JSON "..." (pure-shell fast path when no special chars).
json_escape() {
	case "$1" in
	*[\"\\]*|*"$_RVPN_TAB"*|*"$_RVPN_CR"*|*"$_RVPN_NL"*)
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
		;;
	*)
		printf '%s' "$1"
		;;
	esac
}

# Port 1–65535
valid_port() {
	case "$1" in
	''|*[!0-9]*) return 1 ;;
	esac
	[ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

# IPv4 CIDR a.b.c.d/n
valid_ipv4_cidr() {
	echo "$1" | grep -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$'
}

# Domain-ish token for lists
valid_domain_token() {
	echo "$1" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$'
}

# UCI section name safe for shell/uci (never main / nodes via this helper alone).
valid_uci_name() {
	case "$1" in
	''|*[!A-Za-z0-9_]*|main) return 1 ;;
	esac
	return 0
}

# Subscription URL: http(s) only; reject shell/uci metacharacters.
valid_sub_url() {
	case "$1" in
	https://*|http://*) ;;
	*) return 1 ;;
	esac
	case "$1" in
	*[\`\$\(\)\;\"\'\|\&\<\>\\]*) return 1 ;;
	esac
	# Reasonable length
	[ "${#1}" -ge 12 ] && [ "${#1}" -le 2048 ]
}

# True if rvpn.$1 is an existing subscription section.
uci_is_subscription() {
	sid=$1
	valid_uci_name "$sid" || return 1
	uci -q show "rvpn.$sid" 2>/dev/null | grep -q "^rvpn\\.$sid=subscription$"
}

# Count matching lines; never append a second "0" on grep exit 1.
count_grep() {
	# usage: count_grep PATTERN FILE
	pat=$1
	file=$2
	[ -f "$file" ] || { echo 0; return 0; }
	n=$(grep -cE "$pat" "$file" 2>/dev/null || true)
	case "$n" in
	''|*[!0-9]*) echo 0 ;;
	*) echo "$n" ;;
	esac
}

# Cached grep count — invalidated when file mtime changes (~60s TTL).
count_grep_cached() {
	pat=$1
	file=$2
	ttl=${3:-60}
	[ -f "$file" ] || { echo 0; return 0; }
	mt=$(date -r "$file" +%s 2>/dev/null || echo 0)
	safe=$(printf '%s' "$file" | tr '/.' '__')
	c=$RVPN_RUN/count.${safe}.cache
	now=$(date +%s 2>/dev/null || echo 0)
	if [ -f "$c" ] && [ "$now" != 0 ] && [ "$mt" != 0 ]; then
		read -r ts mts val <<EOF
$(cat "$c" 2>/dev/null)
EOF
		case "$ts" in ''|*[!0-9]*) ;; *)
			if [ "$mts" = "$mt" ]; then
				age=$((now - ts))
				if [ "$age" -ge 0 ] && [ "$age" -lt "$ttl" ]; then
					echo "$val"
					return 0
				fi
			fi
			;;
		esac
	fi
	val=$(count_grep "$pat" "$file")
	echo "$now $mt $val" >"$c" 2>/dev/null || true
	echo "$val"
}

norm_bool() {
	case "$1" in
	1|on|true|yes|ON|TRUE|YES) echo 1 ;;
	*) echo 0 ;;
	esac
}

# Strong random hex; empty on failure (no weak fallbacks).
rand_hex() {
	bytes=${1:-16}
	s=$(dd if=/dev/urandom bs="$bytes" count=1 2>/dev/null | hexdump -v -e '/1 "%02x"' 2>/dev/null)
	[ -n "$s" ] && [ "${#s}" -ge 16 ] && { echo "$s"; return 0; }
	if [ -r /proc/sys/kernel/random/uuid ]; then
		tr -d '-' </proc/sys/kernel/random/uuid
		return 0
	fi
	return 1
}

ensure_ui_secret() {
	s=$(uci_get ui_secret)
	if [ -z "$s" ] || [ "$s" = "CHANGE_ME" ]; then
		s=$(rand_hex 16) || {
			log "ERROR: cannot generate ui_secret (no entropy)"
			return 1
		}
		uci set rvpn.main.ui_secret="$s"
		uci commit rvpn
		log "generated ui_secret"
	fi
	if [ -n "$s" ]; then
		( umask 077; printf '%s\n' "$s" >"$RVPN_RUN/ui.secret" 2>/dev/null || true )
		chmod 600 "$RVPN_RUN/ui.secret" 2>/dev/null || true
	fi
	echo "$s"
}

ensure_clash_secret() {
	s=$(uci_get clash_secret)
	if [ -z "$s" ] || [ "$s" = "skvoz-local" ]; then
		s=$(rand_hex 12) || {
			log "ERROR: cannot generate clash_secret (no entropy)"
			return 1
		}
		uci set rvpn.main.clash_secret="$s"
		uci commit rvpn
		log "generated clash_secret"
	fi
	echo "$s"
}

clash_api_local() {
	echo "127.0.0.1:9090"
}

sb_pids() {
	if [ -f "$RVPN_RUN/sing-box.pid" ]; then
		pid=$(cat "$RVPN_RUN/sing-box.pid" 2>/dev/null)
		case "$pid" in
		''|*[!0-9]*) ;;
		*)
			if kill -0 "$pid" 2>/dev/null && \
				tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | \
					grep -q '^/usr/bin/sing-box run -c /tmp/rvpn/sing-box.json '; then
				echo "$pid"
				return 0
			fi
			;;
		esac
	fi
	# Anchor the executable: a loose config-path match also catches SSH/ash
	# command lines that mention the path and makes sb_kill_ours kill its caller.
	pgrep -f '^/usr/bin/sing-box run -c /tmp/rvpn/sing-box.json' 2>/dev/null
}

# TERM first (graceful), then KILL leftovers — less FakeIP/cache disruption.
sb_kill_ours() {
	pids=$(sb_pids)
	[ -n "$pids" ] || return 0
	for p in $pids; do
		kill "$p" 2>/dev/null || true
	done
	i=0
	while [ "$i" -lt 5 ]; do
		[ -z "$(sb_pids)" ] && return 0
		sleep 1
		i=$((i + 1))
	done
	pids=$(sb_pids)
	for p in $pids; do
		kill -9 "$p" 2>/dev/null || true
	done
}

# Serialize init.d actions (CGI / rvpnctl).
# BusyBox flock has no -w: poll flock -n on FD, then run under held lock.
rvpn_with_lock() {
	mkdir -p "$RVPN_RUN"
	if ! command -v flock >/dev/null 2>&1; then
		"$@"
		return $?
	fi
	(
		i=0
		while ! flock -n 9; do
			i=$((i + 1))
			if [ "$i" -gt 120 ]; then
				log "rvpn_with_lock: timeout after 120s"
				exit 1
			fi
			sleep 1
		done
		# Keep FD 9 in this supervisor, but never expose it to the command
		# subtree: daemons spawned by the command would retain the lock.
		( "$@" ) 9>&-
	) 9>"$RVPN_SVC_LOCK"
}

# Lock with short timeout (failsafe must not wait on long update/restart).
# Usage: rvpn_with_lock_timeout SECONDS cmd...
rvpn_with_lock_timeout() {
	secs=$1
	shift
	case "$secs" in ''|*[!0-9]*) secs=8 ;; esac
	mkdir -p "$RVPN_RUN"
	if ! command -v flock >/dev/null 2>&1; then
		"$@"
		return $?
	fi
	(
		i=0
		while ! flock -n 9; do
			i=$((i + 1))
			if [ "$i" -gt "$secs" ]; then
				log "rvpn_with_lock_timeout: busy after ${secs}s"
				exit 2
			fi
			sleep 1
		done
		( "$@" ) 9>&-
	) 9>"$RVPN_SVC_LOCK"
}

rvpn_failsafe_hold_active() {
	[ -f "$RVPN_FAILSAFE_HOLD" ] || [ -f "$RVPN_FAILSAFE_HOLD_RUN" ]
}

rvpn_failsafe_hold_set() {
	mode=${1:-soft}
	mkdir -p /etc/rvpn "$RVPN_RUN" 2>/dev/null || true
	printf '%s\n%s\n' "$mode" "$(date -u +%Y-%m-%dT%H:%MZ 2>/dev/null || date)" >"$RVPN_FAILSAFE_HOLD"
	cp -f "$RVPN_FAILSAFE_HOLD" "$RVPN_FAILSAFE_HOLD_RUN" 2>/dev/null || true
	log "failsafe hold set ($mode) — layers will not auto-start until cleared"
}

rvpn_failsafe_hold_clear() {
	rm -f "$RVPN_FAILSAFE_HOLD" "$RVPN_FAILSAFE_HOLD_RUN" 2>/dev/null || true
}

# Count UCI nodes with corrupt Reality import (short key / network-as-fingerprint).
rvpn_corrupt_node_count() {
	c=$RVPN_RUN/corrupt_nodes.cache
	now=$(date +%s 2>/dev/null || echo 0)
	if [ -f "$c" ] && [ "$now" != 0 ]; then
		read -r ts val <<EOF
$(cat "$c" 2>/dev/null)
EOF
		case "$ts" in ''|*[!0-9]*) ;; *)
			age=$((now - ts))
			if [ "$age" -ge 0 ] && [ "$age" -lt 45 ]; then
				echo "$val"
				return 0
			fi
			;;
		esac
	fi
	n=$(uci -q show rvpn 2>/dev/null | awk '
		/^rvpn\.[^.]+=node$/ {
			id = $0; sub(/^rvpn\./, "", id); sub(/=node$/, "", id)
			nodes[++cnt] = id
			next
		}
		/^rvpn\.[^.]+\.(enabled|reality_public_key|fingerprint)=/ {
			line = $0; sub(/^rvpn\./, "", line)
			dot = index(line, ".")
			eq = index(line, "=")
			id = substr(line, 1, dot - 1)
			opt = substr(line, dot + 1, eq - dot - 1)
			val = substr(line, eq + 1)
			gsub(/^'\''|'\''$/, "", val)
			if (opt == "enabled") en[id] = val
			else if (opt == "reality_public_key") pbk[id] = val
			else if (opt == "fingerprint") fp[id] = val
		}
		END {
			bad_n = 0
			for (i = 1; i <= cnt; i++) {
				id = nodes[i]
				if (en[id] == "0") continue
				if (pbk[id] != "" && length(pbk[id]) < 20) { bad_n++; continue }
				if (fp[id] ~ /^(tcp|ws|grpc|http|h2|quic)$/) bad_n++
			}
			print bad_n + 0
		}
	')
	case "$n" in ''|*[!0-9]*) n=0 ;; esac
	echo "$now $n" >"$c" 2>/dev/null || true
	echo "$n"
}

list_domains() {
	[ -f "$1" ] || return 0
	sed -e 's/#.*//' -e '/^[[:space:]]*$/d' -e 's/[[:space:]]//g' "$1"
}

RVPN_USER_DOMAINS=$RVPN_RULES/vpn-user.txt

# Normalize host: strip scheme/path, lowercase.
normalize_domain() {
	d=$1
	d=$(printf '%s' "$d" | sed -e 's|^[Hh][Tt][Tt][Pp][Ss]*://||' -e 's|/.*||' -e 's|:.*||' -e 's/^www\.//')
	printf '%s' "$d" | tr 'A-Z' 'a-z'
}

domain_in_file() {
	f=$1
	d=$2
	[ -f "$f" ] || return 1
	list_domains "$f" | grep -qxF "$d"
}

# Append to vpn-user.txt (idempotent).
vpn_user_add() {
	d=$(normalize_domain "$1")
	valid_domain_token "$d" || {
		log "ERROR: bad domain '$1'"
		return 1
	}
	mkdir -p "$RVPN_RULES"
	touch "$RVPN_USER_DOMAINS"
	if domain_in_file "$RVPN_RULES/vpn-domains.txt" "$d" || domain_in_file "$RVPN_USER_DOMAINS" "$d"; then
		log "domain already listed: $d"
		return 0
	fi
	printf '%s\n' "$d" >>"$RVPN_USER_DOMAINS"
	log "vpn-user add: $d"
	return 0
}

vpn_user_del() {
	d=$(normalize_domain "$1")
	[ -f "$RVPN_USER_DOMAINS" ] || return 0
	tmp=$RVPN_RUN/vpn-user.$$
	list_domains "$RVPN_USER_DOMAINS" | grep -vxF "$d" >"$tmp" || true
	{
		echo "# User VPN domains (quick-add). Merged with vpn-domains.txt."
		cat "$tmp"
	} >"$RVPN_USER_DOMAINS"
	rm -f "$tmp"
	log "vpn-user del: $d"
}

# Merge shipped + user into $1 path; echo path. Atomic replace.
rules_merge_lists() {
	out=$1
	shift
	_mrg=$out.$$
	: >"$_mrg"
	for f in "$@"; do
		[ -f "$f" ] && list_domains "$f" >>"$_mrg"
	done
	awk '!seen[$0]++' "$_mrg" >"$_mrg.u" && mv "$_mrg.u" "$out"
	rm -f "$_mrg"
	echo "$out"
}

RVPN_DPI_USER=$RVPN_RULES/dpi-user.txt
RVPN_GAMES_USER=$RVPN_RULES/games-user.txt

dpi_hostlist_merged_file() {
	# Prefer Flowseal-aware merge when strat lib is present
	if [ -f /usr/lib/rvpn/zapret-strat.sh ]; then
		# shellcheck source=/dev/null
		. /usr/lib/rvpn/zapret-strat.sh
		zapret_hostlist_build "$RVPN_NFQ_RUN/dpi.merged"
		return 0
	fi
	mkdir -p "$RVPN_NFQ_RUN" 2>/dev/null || true
	rules_merge_lists "$RVPN_NFQ_RUN/dpi.merged" "$RVPN_RULES/dpi.txt" "$RVPN_DPI_USER"
	chmod 644 "$RVPN_NFQ_RUN/dpi.merged" 2>/dev/null || true
}

games_domains_merged_file() {
	rules_merge_lists "$RVPN_RUN/games-domains.merged" "$RVPN_RULES/games-domains.txt" "$RVPN_GAMES_USER"
}

# Merge shipped + user + role-pinned domain lists into FakeIP.
vpn_domains_merged_file() {
	# One validation/dedup pass instead of a five-stage temp-file pipeline.
	# Never FakeIP YouTube: that forces the dead urltest path.
	rules_merge_lists "$RVPN_RUN/vpn-domains.merged" \
		"$RVPN_RULES/vpn-domains.txt" \
		"$RVPN_USER_DOMAINS" \
		"$RVPN_RULES/spotify-domains.txt" \
		"$RVPN_RULES/cursor-domains.txt" \
		"$RVPN_RULES/claude-domains.txt" \
		"$RVPN_RULES/discord-domains.txt" \
		"$RVPN_RULES/twitch-domains.txt"
}
