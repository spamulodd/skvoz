#!/bin/sh
# rvpn-fast: C zero-copy splice(2) accelerator for OpenWrt + VPS.
[ "${RVPN_FAST_SOURCED:-0}" = "1" ] && return 0
RVPN_FAST_SOURCED=1

. /usr/lib/rvpn/common.sh

FAST_BIN=/opt/rvpn/rvpn-fast-client
FAST_KEY=/etc/rvpn/fast.key
FAST_PID=$RVPN_RUN/rvpn-fast.pid
FAST_VPS_DOWN=$RVPN_RUN/fast.vps_down
FAST_DOMAINS=$RVPN_RUN/fast-delegate-domains.txt
FAST_CIDRS=$RVPN_RUN/fast-delegate-cidrs.txt

fast_local_port() {
	p=$(uci_get fast_local_port)
	valid_port "$p" || p=12347
	echo "$p"
}

fast_server_addr() {
	s=$(uci_get fast_server)
	p=$(uci_get fast_port)
	valid_port "$p" || p=2083
	[ -n "$s" ] && printf '%s:%s' "$s" "$p"
}

fast_enabled() {
	[ "$(uci_get fast_enabled)" = "1" ] || return 1
	[ -x "$FAST_BIN" ] || return 1
	[ -s "$FAST_KEY" ] || return 1
	srv=$(uci_get fast_server)
	[ -n "$srv" ] || return 1
	return 0
}

# Check TCP/TLS reachability of the remote rvpn-fast VPS port.
# Returns 0 if reachable (even on TLS/HTTP error), 1 if refused/timeout/unresolvable.
fast_vps_probe() {
	srv=$(uci_get fast_server)
	[ -n "$srv" ] || return 1
	port=$(uci_get fast_port)
	valid_port "$port" || port=2083
	curl -k -s -o /dev/null --connect-timeout 2 --max-time 3 "https://${srv}:${port}/" 2>/dev/null
	rc=$?
	case "$rc" in
	6|7|28) return 1 ;;
	*) return 0 ;;
	esac
}

fast_pid_is_ours() {
	p=$1
	case "$p" in ''|*[!0-9]*) return 1 ;; esac
	[ -r "/proc/$p/cmdline" ] || return 1
	first=$(tr '\0' '\n' <"/proc/$p/cmdline" 2>/dev/null | head -1)
	[ "$first" = "$FAST_BIN" ]
}

fast_alive() {
	if [ -f "$FAST_PID" ]; then
		p=$(cat "$FAST_PID" 2>/dev/null)
		fast_pid_is_ours "$p" && return 0
	fi
	pgrep -f "^${FAST_BIN}" >/dev/null 2>&1
}

fast_kill_ours() {
	killed=0
	if [ -f "$FAST_PID" ]; then
		p=$(cat "$FAST_PID" 2>/dev/null)
		if fast_pid_is_ours "$p"; then
			kill "$p" 2>/dev/null || true
			killed=1
		fi
		rm -f "$FAST_PID"
	fi
	for p in $(pgrep -f "^${FAST_BIN}" 2>/dev/null || true); do
		if fast_pid_is_ours "$p"; then
			kill "$p" 2>/dev/null || true
			killed=1
		fi
	done
	if [ "$killed" = "1" ]; then
		i=0
		while [ "$i" -lt 2 ] && pgrep -f "^${FAST_BIN}" >/dev/null 2>&1; do
			sleep 1
			i=$((i + 1))
		done
		for p in $(pgrep -f "^${FAST_BIN}" 2>/dev/null || true); do
			fast_pid_is_ours "$p" && kill -9 "$p" 2>/dev/null || true
		done
	fi
}

# Build delegation lists (domains + CIDRs that must stay on sing-box roles).
fast_build_delegate_lists() {
	mkdir -p "$RVPN_RUN" 2>/dev/null || true
	dtmp=$FAST_DOMAINS.$$
	: >"$dtmp"
	games_mrg=$(games_domains_merged_file 2>/dev/null || true)
	for f in \
		"$RVPN_RULES/patreon-domains.txt" \
		"$RVPN_RULES/spotify-domains.txt" \
		"$RVPN_RULES/cursor-domains.txt" \
		"$RVPN_RULES/discord-domains.txt" \
		"$RVPN_RULES/twitch-domains.txt" \
		"$RVPN_RULES/claude-domains.txt" \
		"$RVPN_RULES/bybit-domains.txt" \
		"$games_mrg"; do
		[ -n "$f" ] && [ -f "$f" ] && list_domains "$f" >>"$dtmp"
	done
	printf '%s\n' \
		v9.tiktokcdn.com \
		v9.tiktokcdn-eu.com \
		v9.tiktokcdn-us.com \
		ecdnx.com \
		copilot.microsoft.com \
		telegram.org \
		t.me \
		telesco.pe \
		tdesktop.com \
		tg.dev \
		telegram.me >>"$dtmp"
	awk 'NF && !seen[$0]++' "$dtmp" >"$FAST_DOMAINS"
	rm -f "$dtmp"

	ctmp=$FAST_CIDRS.$$
	: >"$ctmp"
	if [ -f "$RVPN_RULES/vpn-cidr.txt" ]; then
		awk '
			BEGIN { insec = 0 }
			/^# --- / { insec = (index($0, "Discord") > 0 || index($0, "Telegram") > 0) ? 1 : 0; next }
			/^[[:space:]]*#/ { next }
			/^[[:space:]]*$/ { next }
			{
				gsub(/[[:space:]]/, "")
				if (insec && $0 ~ /^[0-9]{1,3}(\.[0-9]{1,3}){3}\/[0-9]{1,2}$/) print
			}
		' "$RVPN_RULES/vpn-cidr.txt" >>"$ctmp"
	fi
	mv -f "$ctmp" "$FAST_CIDRS"
}

fast_start() {
	fast_enabled || {
		fast_kill_ours
		return 0
	}
	[ "$(uci_get vpn_enabled)" = "1" ] || {
		fast_kill_ours
		return 0
	}
	fast_build_delegate_lists
	fast_kill_ours

	lport=$(fast_local_port)
	srv=$(fast_server_addr)
	sni=$(uci_get fast_sni)
	[ -n "$sni" ] || sni=www.samsung.com

	/bin/sh -c 'exec 7>&- 8>&- 1000>&-; exec "$@"' sh \
		"$FAST_BIN" \
		--listen "0.0.0.0:${lport}" \
		--server "$srv" \
		--key "$FAST_KEY" \
		--sni "$sni" \
		--socks "127.0.0.1:10808" \
		--delegate-domains "$FAST_DOMAINS" \
		--delegate-cidrs "$FAST_CIDRS" \
		--pidfile "$FAST_PID" \
		>/tmp/rvpn/rvpn-fast.log 2>&1 &

	i=0
	while [ "$i" -lt 6 ]; do
		sleep 1
		if fast_alive; then
			rm -f "$FAST_VPS_DOWN"
			log "rvpn-fast started :$lport -> $srv (sni=$sni)"
			return 0
		fi
		i=$((i + 1))
	done
	log "WARN: rvpn-fast failed to start — fallback sing-box"
	tail -20 /tmp/rvpn/rvpn-fast.log >>"$RVPN_LOG" 2>/dev/null || true
	return 1
}

fast_stop() {
	fast_kill_ours
	log "rvpn-fast stopped"
}

fast_reload() {
	fast_enabled || {
		fast_kill_ours
		return 0
	}
	fast_build_delegate_lists
	if [ -f "$FAST_PID" ]; then
		p=$(cat "$FAST_PID" 2>/dev/null)
		if fast_pid_is_ours "$p"; then
			kill -HUP "$p" 2>/dev/null || true
			return 0
		fi
	fi
	fast_start >/dev/null 2>&1 || true
}
