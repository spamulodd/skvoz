#!/bin/sh
# Cursor/Discord/Twitch Reality pool: keep several TCP Reality exits as role=cursor.
# sing-box builds urltest rvpn-cursor over them; watchdog heals when Discord dies.
. /usr/lib/rvpn/common.sh

CURSOR_POOL_DIR=$RVPN_RUN/cursor-pool
CURSOR_POOL_KEEP=${CURSOR_POOL_KEEP:-4}
CURSOR_POOL_LOCK=$RVPN_RUN/cursor-pool.lock

cursor_pool_is_candidate() {
	_id=$1
	_tag=$2
	_pbk=$3
	# Own VPS Reality is Claude/HY2 adjacent — Discord/Cursor sticky must
	# never land on it (gateway 000, "connection to host lost").
	case "$_id" in
	vps_*|vps-*) return 1 ;;
	esac
	case "$_tag" in
	*vps-fi*|*vps_fi*) return 1 ;;
	esac
	_allow=$(uci_get cursor_candidate_ids)
	if [ -n "$_allow" ]; then
		case " $_allow " in
		*" $_id "*) return 0 ;;
		*) return 1 ;;
		esac
	fi
	# Without an explicit allow-list, only subscription Reality nodes qualify.
	[ -n "$_pbk" ]
}

cursor_pool_tcp_ok() {
	_ip=$1
	_port=$2
	[ -n "$_ip" ] && [ -n "$_port" ] || return 1
	# Any TCP accept counts (Reality presents a non-matching cert → curl 60).
	curl -4 -sS -o /dev/null --connect-timeout 2 --max-time 3 "https://${_ip}:${_port}/" >/dev/null 2>&1
	_rc=$?
	# 0=ok, 60=peer cert mismatch (TLS reached) — both mean the port is alive.
	[ "$_rc" = "0" ] || [ "$_rc" = "60" ]
}

# Legacy entry: never rebuild a 4-node cursor urltest. First UCI Reality
# (own VPS) became Discord sticky and dropped Gateway. Probe off-path instead.
cursor_pool_heal() {
	cursor_pool_failover
}

# Discord is healthy only when both control-plane Gateway and media edge are
# reachable. discord.com alone can return 200 while calls say "No Route".
cursor_pool_discord_ok() {
	gw=$(curl -4 -x http://127.0.0.1:10808 -o /dev/null -sS -w '%{http_code}' \
		--connect-timeout 5 --max-time 12 https://gateway.discord.gg/ 2>/dev/null) || gw=000
	media=$(curl -4 -x http://127.0.0.1:10808 -o /dev/null -sS -w '%{http_code}' \
		--connect-timeout 5 --max-time 12 https://discord.media/ 2>/dev/null) || media=000
	[ "$gw" = "404" ] || return 1
	[ "$media" != "000" ]
}

# Remember tags that present Cursor geo-block so heal skips them next time.
cursor_pool_region_bad_file() {
	echo "$CURSOR_POOL_DIR/region-bad.tags"
}

cursor_pool_mark_region_bad() {
	mkdir -p "$CURSOR_POOL_DIR" 2>/dev/null || true
	f=$(cursor_pool_region_bad_file)
	grep -qxF "$1" "$f" 2>/dev/null || printf '%s\n' "$1" >>"$f"
}


# Live node sweeps are disabled. Failover probes a spare port and keeps the current route.
cursor_pool_filter_region() {
	log "cursor-pool: region sweep disabled"
	return 0
}

cursor_pool_rank_discord() {
	log "cursor-pool: live rotation disabled"
	return 1
}

cursor_pool_run_inner() {
	# Manual/subscription entry: pick one sticky node without rotating the live set first.
	cursor_pool_failover || return 1
}

# Prevent watchdog/manual/subscription heals from rewriting UCI and selected.ids
# concurrently. A concurrent watchdog tick may safely skip this round.
cursor_pool_run() {
	mkdir -p "$RVPN_RUN" 2>/dev/null || true
	if command -v flock >/dev/null 2>&1; then
		(
			flock -n 7 || {
				log "cursor-pool: heal already running — skip"
				exit 0
			}
			( cursor_pool_run_inner ) 7>&-
		) 7>"$CURSOR_POOL_LOCK"
		return $?
	fi
	cursor_pool_run_inner
}

# Probe one Reality node on a side port. Does not touch the live route.
# Prints "gw media" . Returns 0 only when Gateway is 404 and media answered.
cursor_pool_probe_isolated() {
	id=$1
	srv=$(uci -q get "rvpn.$id.server")
	port=$(uci -q get "rvpn.$id.port")
	uuid=$(uci -q get "rvpn.$id.uuid")
	sni=$(uci -q get "rvpn.$id.sni")
	pbk=$(uci -q get "rvpn.$id.reality_public_key")
	sid=$(uci -q get "rvpn.$id.reality_short_id")
	fp=$(uci -q get "rvpn.$id.fingerprint")
	flow=$(uci -q get "rvpn.$id.flow")
	[ -n "$srv" ] && [ -n "$port" ] && [ -n "$uuid" ] && [ -n "$pbk" ] || return 1
	[ -n "$sni" ] || sni=$srv
	[ -n "$fp" ] || fp=chrome
	[ -n "$flow" ] || flow=xtls-rprx-vision
	mkdir -p "$CURSOR_POOL_DIR" 2>/dev/null || true
	cfg=$CURSOR_POOL_DIR/probe.json
	cat >"$cfg" <<EOF
{"log":{"level":"error"},"inbounds":[{"type":"mixed","listen":"127.0.0.1","listen_port":10819}],"outbounds":[{"type":"vless","tag":"probe","server":"$(json_escape "$srv")","server_port":$port,"uuid":"$(json_escape "$uuid")","flow":"$(json_escape "$flow")","tls":{"enabled":true,"server_name":"$(json_escape "$sni")","utls":{"enabled":true,"fingerprint":"$(json_escape "$fp")"},"reality":{"enabled":true,"public_key":"$(json_escape "$pbk")","short_id":"$(json_escape "$sid")"}}}]}
EOF
	chmod 600 "$cfg" 2>/dev/null || true
	/usr/bin/sing-box run -c "$cfg" >/dev/null 2>&1 &
	spid=$!
	ready=0
	i=0
	while [ "$i" -lt 6 ]; do
		kill -0 "$spid" 2>/dev/null || break
		if netstat -ln 2>/dev/null | grep -q ':10819 '; then
			ready=1
			break
		fi
		sleep 1
		i=$((i + 1))
	done
	if [ "$ready" != 1 ]; then
		kill "$spid" 2>/dev/null || true
		wait "$spid" 2>/dev/null || true
		rm -f "$cfg"
		log "cursor-pool: probe port not ready"
		return 2
	fi
	gw=$(curl -4 -x http://127.0.0.1:10819 -o /dev/null -sS -w '%{http_code}' \
		--connect-timeout 5 --max-time 12 https://gateway.discord.gg/ 2>/dev/null) || gw=000
	if [ "$gw" != "404" ]; then
		kill "$spid" 2>/dev/null || true
		wait "$spid" 2>/dev/null || true
		rm -f "$cfg"
		return 1
	fi
	media=$(curl -4 -x http://127.0.0.1:10819 -o /dev/null -sS -w '%{http_code}' \
		--connect-timeout 5 --max-time 12 https://discord.media/ 2>/dev/null) || media=000
	if [ -z "$media" ] || [ "$media" = "000" ]; then
		kill "$spid" 2>/dev/null || true
		wait "$spid" 2>/dev/null || true
		rm -f "$cfg"
		return 1
	fi
	body=$(curl -4 -x http://127.0.0.1:10819 -sS --connect-timeout 5 --max-time 12 \
		https://api2.cursor.sh/ 2>/dev/null | head -c 180)
	kill "$spid" 2>/dev/null || true
	wait "$spid" 2>/dev/null || true
	rm -f "$cfg"
	case "$body" in
	*"not supported in your region"*)
		cursor_pool_mark_region_bad "$(uci -q get "rvpn.$id.tag")"
		log "cursor-pool: $id region-blocked"
		return 1
		;;
	*"Welcome to Cursor"*) ;;
	*)
		log "cursor-pool: $id Cursor probe inconclusive — not a sticky candidate"
		return 1
		;;
	esac
	printf '%s %s\n' "$gw" "$media"
	return 0
}

# One Discord/Cursor exit. Other Reality nodes stay out of the live route
# until this one fails three watchdog rounds in a row.
cursor_pool_apply_one() {
	win=$1
	[ -n "$win" ] || return 1
	mkdir -p "$CURSOR_POOL_DIR" 2>/dev/null || true
	snap=$CURSOR_POOL_DIR/apply.snap
	batch=$CURSOR_POOL_DIR/apply.batch
	uci -q show rvpn >"$snap" 2>/dev/null || : >"$snap"
	awk -v win="$win" '
		/^rvpn\.[^.]+\=node$/ {
			id = $0
			sub(/^rvpn\./, "", id)
			sub(/=node$/, "", id)
			nodes[++n] = id
		}
		/^rvpn\.[^.]+\.role=/ {
			line = $0
			sub(/^rvpn\./, "", line)
			id = substr(line, 1, index(line, ".role=") - 1)
			val = substr(line, index(line, ".role=") + 6)
			gsub(/^'\''|'\''$/, "", val)
			role[id] = val
		}
		END {
			for (i = 1; i <= n; i++) {
				id = nodes[i]
				if (id == win) {
					printf "set rvpn.%s.enabled=1\n", id
					printf "set rvpn.%s.role=cursor\n", id
				} else if (role[id] == "cursor") {
					printf "delete rvpn.%s.role\n", id
					printf "set rvpn.%s.enabled=0\n", id
				}
			}
		}
	' "$snap" >"$batch"
	if [ -s "$batch" ]; then
		uci batch <"$batch" || {
			rm -f "$snap" "$batch"
			return 1
		}
	fi
	rm -f "$snap" "$batch"
	uci reorder "rvpn.$win=0" 2>/dev/null || true
	uci commit rvpn
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/singbox.sh
	RVPN_SKIP_FAKEIP_FLUSH=1 sb_reload_domains >/dev/null 2>&1 || return 1
	log "cursor-pool: sticky=$(uci -q get "rvpn.$win.tag")"
}

cursor_pool_failover() {
	mkdir -p "$CURSOR_POOL_DIR" 2>/dev/null || true
	snap=$CURSOR_POOL_DIR/uci.snap
	uci -q show rvpn >"$snap" 2>/dev/null || : >"$snap"
	for id in $(sed -n 's/^rvpn\.\([^=]*\)=node$/\1/p' "$snap"); do
		typ=$(sed -n "s/^rvpn\\.$id\\.type='\\(.*\\)'$/\\1/p" "$snap" | head -1)
		[ "$typ" = "vless" ] || continue
		role=$(sed -n "s/^rvpn\\.$id\\.role='\\(.*\\)'$/\\1/p" "$snap" | head -1)
		[ "$role" = "patreon" ] && continue
		[ "$role" = "bybit" ] && continue
		[ "$role" = "spotify" ] && continue
		pbk=$(sed -n "s/^rvpn\\.$id\\.reality_public_key='\\(.*\\)'$/\\1/p" "$snap" | head -1)
		tag=$(sed -n "s/^rvpn\\.$id\\.tag='\\(.*\\)'$/\\1/p" "$snap" | head -1)
		[ -n "$tag" ] || tag=$id
		cursor_pool_is_candidate "$id" "$tag" "$pbk" || continue
		case "$tag" in
		*moscow*|*Moscow*|*yota*|*Yota*|*MSK*|*msk*|*xhttp*|*XHTTP*) continue ;;
		esac
		if [ -f "$CURSOR_POOL_DIR/region-bad.tags" ] && grep -qxF "$tag" "$CURSOR_POOL_DIR/region-bad.tags" 2>/dev/null; then
			continue
		fi
		# Current sticky is already failing; try the others first, then it.
		[ "$role" = "cursor" ] && continue
		log "cursor-pool: probe $tag off the live path"
		if cursor_pool_probe_isolated "$id" >/dev/null; then
			cursor_pool_apply_one "$id"
			return $?
		fi
	done
	log "cursor-pool: no replacement Reality — keep current sticky"
	return 1
}

# One backup per watchdog tick. A full scan would stall sing-box/DNS/zapret checks.
cursor_pool_scan_reset() {
	rm -f "$CURSOR_POOL_DIR/fail.count" "$CURSOR_POOL_DIR/scan.ids" "$CURSOR_POOL_DIR/cooldown.ts"
}

cursor_pool_cooldown_active() {
	[ -f "$CURSOR_POOL_DIR/cooldown.ts" ] || return 1
	until=$(cat "$CURSOR_POOL_DIR/cooldown.ts" 2>/dev/null || echo 0)
	now=$(date +%s 2>/dev/null || echo 0)
	case "$until" in ''|*[!0-9]*) return 1 ;; esac
	case "$now" in ''|*[!0-9]*) return 1 ;; esac
	[ "$now" -lt "$until" ]
}

cursor_pool_arm_cooldown() {
	now=$(date +%s 2>/dev/null || echo 0)
	echo $((now + 1800)) >"$CURSOR_POOL_DIR/cooldown.ts"
	rm -f "$CURSOR_POOL_DIR/scan.ids" "$CURSOR_POOL_DIR/fail.count"
	log "cursor-pool: no replacement, pause 30m"
}

cursor_pool_fill_scan() {
	snap=$CURSOR_POOL_DIR/uci.snap
	scan=$CURSOR_POOL_DIR/scan.ids
	uci -q show rvpn >"$snap" 2>/dev/null || : >"$snap"
	: >"$scan"
	for id in $(sed -n 's/^rvpn\.\([^=]*\)=node$/\1/p' "$snap"); do
		typ=$(sed -n "s/^rvpn\\.$id\\.type='\\(.*\\)'$/\\1/p" "$snap" | head -1)
		[ "$typ" = "vless" ] || continue
		role=$(sed -n "s/^rvpn\\.$id\\.role='\\(.*\\)'$/\\1/p" "$snap" | head -1)
		[ "$role" = "patreon" ] && continue
		[ "$role" = "bybit" ] && continue
		[ "$role" = "spotify" ] && continue
		[ "$role" = "cursor" ] && continue
		pbk=$(sed -n "s/^rvpn\\.$id\\.reality_public_key='\\(.*\\)'$/\\1/p" "$snap" | head -1)
		tag=$(sed -n "s/^rvpn\\.$id\\.tag='\\(.*\\)'$/\\1/p" "$snap" | head -1)
		[ -n "$tag" ] || tag=$id
		cursor_pool_is_candidate "$id" "$tag" "$pbk" || continue
		case "$tag" in
		*moscow*|*Moscow*|*yota*|*Yota*|*MSK*|*msk*|*xhttp*|*XHTTP*) continue ;;
		esac
		if [ -f "$CURSOR_POOL_DIR/region-bad.tags" ] && grep -qxF "$tag" "$CURSOR_POOL_DIR/region-bad.tags" 2>/dev/null; then
			continue
		fi
		printf '%s\n' "$id" >>"$scan"
	done
}

# 0 = switched, 1 = this node failed or queue empty, 2 = lock busy or probe port down.
cursor_pool_step() {
	scan=$CURSOR_POOL_DIR/scan.ids
	[ -s "$scan" ] || cursor_pool_fill_scan
	[ -s "$scan" ] || {
		cursor_pool_arm_cooldown
		return 1
	}
	id=$(head -1 "$scan")
	cursor_pool_probe_isolated "$id"
	rc=$?
	if [ "$rc" = 2 ]; then
		return 2
	fi
	tail -n +2 "$scan" >"$scan.next" 2>/dev/null || : >"$scan.next"
	mv "$scan.next" "$scan"
	if [ "$rc" = 0 ]; then
		cursor_pool_apply_one "$id"
		rc=$?
		cursor_pool_scan_reset
		return $rc
	fi
	[ -s "$scan" ] || cursor_pool_arm_cooldown
	return 1
}

cursor_pool_step_locked() {
	if command -v flock >/dev/null 2>&1; then
		(
			flock -n 7 || exit 2
			( cursor_pool_step ) 7>&-
		) 7>"$CURSOR_POOL_LOCK"
		return $?
	fi
	cursor_pool_step
}

# Watchdog: three failed live probes, then one backup per tick.
cursor_pool_tick() {
	[ "$(uci_get vpn_enabled)" = "1" ] || return 0
	command -v sb_alive >/dev/null 2>&1 || . /usr/lib/rvpn/singbox.sh
	sb_alive || return 0
	failf=$CURSOR_POOL_DIR/fail.count
	mkdir -p "$CURSOR_POOL_DIR" 2>/dev/null || true
	if cursor_pool_discord_ok; then
		cursor_pool_scan_reset
		return 0
	fi
	if cursor_pool_cooldown_active; then
		return 0
	fi
	n=$(cat "$failf" 2>/dev/null || echo 0)
	case "$n" in ''|*[!0-9]*) n=0 ;; esac
	n=$((n + 1))
	echo "$n" >"$failf"
	log "cursor-pool: live Discord fail $n/3"
	[ "$n" -ge 3 ] || return 0
	cursor_pool_step_locked
	return 0
}

# 0 = switched, 1 = no candidate, 2 = another heal holds the lock.
cursor_pool_failover_locked() {
	if command -v flock >/dev/null 2>&1; then
		(
			flock -n 7 || exit 2
			( cursor_pool_failover ) 7>&-
		) 7>"$CURSOR_POOL_LOCK"
		return $?
	fi
	cursor_pool_failover
}
