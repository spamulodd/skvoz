#!/bin/sh
# Node pool: Clash API delay probes → enable best / disable dead / fallback floor.
# Inspired by conflux urltest+prefer pipeline; works on UCI nodes already imported.
. /usr/lib/rvpn/common.sh
. /usr/lib/rvpn/health.sh

POOL_DIR=$RVPN_RUN/pool

# One uci show per pool_optimize / probe pass — avoid N× uci get on MT7621.
pool_uci_snap_refresh() {
	POOL_UCI_SNAP=$POOL_DIR/uci.snap
	mkdir -p "$POOL_DIR" 2>/dev/null || true
	uci -q show rvpn >"$POOL_UCI_SNAP" 2>/dev/null || : >"$POOL_UCI_SNAP"
}

pool_uci_get() {
	_id=$1
	_opt=$2
	_f=$POOL_UCI_SNAP
	[ -f "$_f" ] || return 1
	_v=$(sed -n "s/^rvpn\\.${_id}\\.${_opt}='\\(.*\\)'$/\\1/p" "$_f" 2>/dev/null | head -1)
	[ -n "$_v" ] && { printf '%s' "$_v"; return 0; }
	sed -n "s/^rvpn\\.${_id}\\.${_opt}=\\(.*\\)$/\\1/p" "$_f" 2>/dev/null | head -1
}

pool_uci_batch_commit() {
	_batch=$1
	[ -s "$_batch" ] || return 0
	uci batch <"$_batch" && uci commit rvpn
}

# URL-encode path segment for Clash API proxy name (BusyBox-safe subset).
pool_urlencode() {
	printf '%s' "$1" | awk '
		BEGIN {
			for (i = 0; i < 256; i++) ord[sprintf("%c", i)] = i
		}
		{
			n = length($0)
			for (i = 1; i <= n; i++) {
				c = substr($0, i, 1)
				if (c ~ /[A-Za-z0-9._~-]/) printf "%s", c
				else printf "%%%02X", ord[c]
			}
		}'
}

pool_probe_timeout_ms() {
	t=$(uci_get pool_probe_timeout_ms)
	[ -n "$t" ] || t=5000
	case "$t" in ''|*[!0-9]*) t=5000 ;; esac
	[ "$t" -ge 1000 ] || t=1000
	[ "$t" -le 30000 ] || t=30000
	echo "$t"
}

pool_keep() {
	k=$(uci_get pool_keep)
	[ -n "$k" ] || k=6
	case "$k" in ''|*[!0-9]*) k=6 ;; esac
	[ "$k" -ge 1 ] || k=1
	echo "$k"
}

pool_min_alive() {
	m=$(uci_get pool_min_alive)
	[ -n "$m" ] || m=2
	case "$m" in ''|*[!0-9]*) m=2 ;; esac
	[ "$m" -ge 1 ] || m=1
	echo "$m"
}

# Probe one outbound tag. Prints delay ms (0 = fail).
pool_probe_tag() {
	tag=$1
	api=$(clash_api_local)
	url=$(uci_get urltest_url)
	[ -n "$url" ] || url=https://www.gstatic.com/generate_204
	timeout=$(pool_probe_timeout_ms)
	enc=$(pool_urlencode "$tag")
	body=$(curl -sS --connect-timeout 2 --max-time $((timeout / 1000 + 3)) \
		-H "$(clash_auth_hdr)" \
		"http://${api}/proxies/${enc}/delay?url=$(pool_urlencode "$url")&timeout=${timeout}" 2>/dev/null) || {
		echo 0
		return 1
	}
	delay=$(echo "$body" | sed -n 's/.*"delay"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -1)
	case "$delay" in
	''|*[!0-9]*|0) echo 0; return 1 ;;
	*) echo "$delay"; return 0 ;;
	esac
}

# List UCI node section ids that are candidates (enabled or previously pool-managed).
pool_list_node_ids() {
	if [ -n "${POOL_UCI_SNAP:-}" ] && [ -f "$POOL_UCI_SNAP" ]; then
		sed -n 's/^rvpn\.\([^=]*\)=node$/\1/p' "$POOL_UCI_SNAP"
	else
		uci -q show rvpn | sed -n 's/^rvpn\.\([^=]*\)=node$/\1/p'
	fi
}

# RU / Yota / dead "notrigger" win urltest by RTT but break media (YT/TG) under RKN.
# xhttp: often lowest RTT, steals urltest from HY2 → YouTube video / TG media stall.
pool_skip_tag() {
	case "$1" in
	*moscow*|*Moscow*|*yota*|*Yota*|*mts-test*|*MTS-test*|*MSK*|*msk*|*notrigger*|*xhttp*|*XHTTP*) return 0 ;;
	esac
	return 1
}

# Prefer pinned HY2 (vps_hy2 / *hy2*) — never drop it when alive.
pool_is_hy2() {
	case "$1" in
	vps_hy2|vps-fi-hy2|*hy2*|*HY2*) return 0 ;;
	esac
	return 1
}

# Dedicated exits never managed by the general urltest pool.
pool_is_dedicated_role() {
	_role=$1
	[ "$_role" = "patreon" ] || [ "$_role" = "cursor" ] || [ "$_role" = "bybit" ] || [ "$_role" = "spotify" ]
}

# Probe all currently enabled nodes → $POOL_DIR/delays.tsv (delay tag id)
pool_probe_all() {
	mkdir -p "$POOL_DIR"
	out=$POOL_DIR/delays.tsv
	: >"$out"
	vpn=$(uci_get vpn_enabled)
	if [ "$vpn" != "1" ] || ! sb_alive; then
		log "pool: sing-box not running — skip probe"
		return 1
	fi
	# Bound concurrency (BusyBox: batch wait) — default 4 workers (faster pool pick)
	workers=$(uci_get pool_probe_workers)
	case "$workers" in ''|*[!0-9]*) workers=4 ;; esac
	[ "$workers" -ge 1 ] || workers=1
	[ "$workers" -le 6 ] || workers=6
	pool_uci_snap_refresh
	n=0
	batch=0
	rm -f "$POOL_DIR"/probe.*.tsv 2>/dev/null || true
	for id in $(pool_list_node_ids); do
		en=$(pool_uci_get "$id" enabled)
		role=$(pool_uci_get "$id" role)
		# Dedicated exits — never pool-managed
		if pool_is_dedicated_role "$role"; then
			continue
		fi
		# Disabled nodes are omitted from sing-box.json so Clash API always returns 404.
		[ "$en" = "1" ] || continue
		tag=$(pool_uci_get "$id" tag)
		[ -n "$tag" ] || tag="$id"
		if pool_skip_tag "$tag"; then
			continue
		fi
		(
			delay=$(pool_probe_tag "$tag")
			printf '%s\t%s\t%s\n' "${delay:-0}" "$tag" "$id" >"$POOL_DIR/probe.$id.tsv"
		) &
		n=$((n + 1))
		batch=$((batch + 1))
		if [ "$batch" -ge "$workers" ]; then
			wait
			batch=0
		fi
	done
	wait
	ok=0
	: >"$out"
	for f in "$POOL_DIR"/probe.*.tsv; do
		[ -f "$f" ] || continue
		cat "$f" >>"$out"
		d=$(awk -F'	' '{print $1; exit}' "$f")
		[ "${d:-0}" -gt 0 ] 2>/dev/null && ok=$((ok + 1))
		rm -f "$f"
	done
	log "pool: probed $n nodes, alive=$ok (workers=$workers)"
	# Allow 0 enabled nodes so pool_optimize / pool_run can recover via fallback.
	[ "$n" -eq 0 ] || [ -s "$out" ]
}

# Enable/disable UCI nodes from delays.tsv using keep/min_alive/fallback.
pool_optimize() {
	keep=$(pool_keep)
	min=$(pool_min_alive)
	delays=$POOL_DIR/delays.tsv
	[ -f "$delays" ] || { pool_probe_all || return 1; }
	[ -n "${POOL_UCI_SNAP:-}" ] && [ -f "$POOL_UCI_SNAP" ] || pool_uci_snap_refresh
	batch=$POOL_DIR/optimize.batch
	: >"$batch"
	rm -f "$POOL_DIR/changed" 2>/dev/null || true

	alive=$POOL_DIR/alive.tsv
	dead=$POOL_DIR/dead.tsv
	awk -F '\t' '$1+0 > 0 { print }' "$delays" | sort -t "$(printf '\t')" -k1,1n >"$alive"
	awk -F '\t' '$1+0 == 0 { print }' "$delays" >"$dead"

	alive_n=$(wc -l <"$alive" 2>/dev/null | tr -d ' ')
	[ -n "$alive_n" ] || alive_n=0
	alive_ips=$(while IFS="$(printf '\t')" read -r _d _t _id; do
		[ -n "$_id" ] || continue
		pool_uci_get "$_id" server
		printf '\n'
	done <"$alive" | awk 'NF && !seen[$0]++ { c++ } END { print c+0 }')
	[ -n "$alive_ips" ] || alive_ips=0

	if [ "$alive_n" -lt "$min" ] || [ "$alive_ips" -lt "$min" ]; then
		log "pool: alive=$alive_n distinct_ips=$alive_ips < min_alive=$min — fallback enable by priority/diversity"
		cand=$POOL_DIR/fallback.ids
		: >"$cand"
		for id in $(pool_list_node_ids); do
			pool_is_dedicated_role "$(pool_uci_get "$id" role)" && continue
			_ft=$(pool_uci_get "$id" tag)
			pool_skip_tag "$_ft" && continue
			_srv=$(pool_uci_get "$id" server)
			[ -n "$_srv" ] || continue
			pri=$(pool_uci_get "$id" priority)
			case "$pri" in ''|*[!0-9]*) pri=99 ;; esac
			if awk -F '\t' -v id="$id" '$3 == id { f=1 } END { exit !f }' "$alive" 2>/dev/null; then
				tier=0
			else
				_tp=$(pool_uci_get "$id" type)
				_pbk=$(pool_uci_get "$id" reality_public_key)
				_net=$(pool_uci_get "$id" network)
				if [ "$_tp" = "vless" ] && [ -n "$_pbk" ] && { [ "$_net" = "tcp" ] || [ -z "$_net" ]; }; then
					tier=1
				elif [ "$_tp" = "hysteria2" ] || [ "$_tp" = "hy2" ] || [ "$_tp" = "trojan" ] || [ -n "$_pbk" ]; then
					tier=2
				else
					tier=3
				fi
			fi
			printf '%d\t%02d\t%s\t%s\n' "$tier" "$pri" "$_srv" "$id" >>"$cand"
		done
		sort -t "$(printf '\t')" -k1,1n -k2,2n "$cand" | \
			awk -F '\t' '$3 != "" && !seen[$3]++ { print $4 }' | \
			head -n "$keep" >"$POOL_DIR/fallback.sel"
		while read -r id; do
			[ -n "$id" ] || continue
			if [ "$(pool_uci_get "$id" enabled)" != "1" ]; then
				printf 'set rvpn.%s.enabled=1\n' "$id" >>"$batch"
			fi
		done <"$POOL_DIR/fallback.sel"
		if [ -s "$batch" ]; then
			pool_uci_batch_commit "$batch" || return 1
			: >"$POOL_DIR/changed"
			log "pool: fallback enabled top $keep by priority/diversity — reload required"
		else
			log "pool: fallback selection unchanged"
		fi
		echo "# fallback by priority (id)"
		cat "$POOL_DIR/fallback.sel"
		return 0
	fi

	sel=$POOL_DIR/selected.ids
	: >"$sel"
	hy2_id=
	while IFS="$(printf '\t')" read -r delay tag id; do
		[ -n "$id" ] || continue
		pool_is_hy2 "$tag" || pool_is_hy2 "$id" || continue
		hy2_id=$id
		printf '%s\n' "$id" >>"$sel"
		break
	done <"$alive"
	while IFS="$(printf '\t')" read -r delay tag id; do
		[ -n "$id" ] || continue
		grep -qxF "$id" "$sel" 2>/dev/null && continue
		pool_skip_tag "$tag" && continue
		n=$(wc -l <"$sel" 2>/dev/null | tr -d ' ')
		[ "${n:-0}" -ge "$keep" ] && break
		printf '%s\n' "$id" >>"$sel"
	done <"$alive"

	changed=0
	if [ -n "$hy2_id" ]; then
		cur=$(pool_uci_get "$hy2_id" enabled)
		if [ "$cur" != "1" ]; then
			printf 'set rvpn.%s.enabled=1\n' "$hy2_id" >>"$batch"
			changed=1
		fi
	fi
	while IFS="$(printf '\t')" read -r delay tag id; do
		[ -n "$id" ] || continue
		role=$(pool_uci_get "$id" role)
		pool_is_dedicated_role "$role" && continue
		pool_is_hy2 "$tag" || pool_is_hy2 "$id" && continue
		if grep -qxF "$id" "$sel" 2>/dev/null; then
			cur=$(pool_uci_get "$id" enabled)
			if [ "$cur" != "1" ]; then
				printf 'set rvpn.%s.enabled=1\n' "$id" >>"$batch"
				changed=1
			fi
		else
			cur=$(pool_uci_get "$id" enabled)
			if [ "$cur" = "1" ]; then
				printf 'set rvpn.%s.enabled=0\n' "$id" >>"$batch"
				changed=1
			fi
		fi
	done <"$delays"

	if [ "$changed" = 1 ]; then
		pool_uci_batch_commit "$batch" || return 1
		: >"$POOL_DIR/changed"
		log "pool: optimized — keep=$keep alive=$alive_n (UCI updated)"
	else
		log "pool: optimize noop — keep=$keep alive=$alive_n"
	fi

	echo "# delay_ms tag id"
	head -n "$keep" "$alive"
}

# Full: probe → optimize. Does not restart sing-box (caller may).
pool_run() {
	pool_probe_all || return 1
	pool_optimize
}

# Cron: if VPN enabled and active node looks dead — re-probe and optimize.
pool_degraded_tick() {
	vpn=$(uci_get vpn_enabled)
	[ "$vpn" = "1" ] || return 0
	sb_alive || return 0
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/health.sh 2>/dev/null || true
	delay=0
	if command -v curl >/dev/null 2>&1; then
		body=$(clash_proxy_json 2>/dev/null || true)
		delay=$(clash_node_delay_ms "$body" 2>/dev/null || echo 0)
	fi
	case "$delay" in ''|*[!0-9]*) delay=0 ;; esac
	degraded=0
	[ -f "$RVPN_RUN/wd_degraded" ] && degraded=1
	if [ "$delay" -eq 0 ] || [ "$degraded" = "1" ]; then
		log "pool: degraded tick (delay=${delay}) — probe+optimize"
		if pool_run; then
			if [ -f "$POOL_DIR/changed" ]; then
				# shellcheck source=/dev/null
				. /usr/lib/rvpn/singbox.sh
				RVPN_SKIP_FAKEIP_FLUSH=1 sb_reload_domains >/dev/null 2>&1 || true
			else
				log "pool: node set unchanged — skip sing-box restart"
			fi
		fi
	fi
}
