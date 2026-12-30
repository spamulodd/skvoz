#!/bin/sh
# JSON helpers for Skvoz web UI (sourced by CGI).
. /usr/lib/rvpn/common.sh

RVPN_ADBLOCK_ALLOW=$RVPN_RULES/adblock-allow.txt
RVPN_ADBLOCK_USER=$RVPN_RULES/adblock-user.txt
RVPN_LAST_FAILOPEN=$RVPN_RUN/last_failopen
RVPN_WD_PID=${RVPN_WD_PID:-$RVPN_RUN/watchdog.pid}

# Count non-comment domains/CIDRs in a rules file.
ui_count_lines() {
	[ -f "$1" ] || { echo 0; return 0; }
	list_domains "$1" 2>/dev/null | wc -l | tr -d ' '
}

# Append domain to a user rules file (idempotent). Header comment optional.
ui_list_add() {
	file=$1
	header=$2
	raw=$3
	d=$(normalize_domain "$raw")
	valid_domain_token "$d" || return 1
	mkdir -p "$RVPN_RULES"
	if [ ! -f "$file" ]; then
		[ -n "$header" ] && printf '%s\n' "$header" >"$file"
		touch "$file"
	fi
	if domain_in_file "$file" "$d"; then
		echo "$d"
		return 0
	fi
	printf '%s\n' "$d" >>"$file"
	echo "$d"
}

ui_list_del() {
	file=$1
	raw=$2
	header=$3
	d=$(normalize_domain "$raw")
	valid_domain_token "$d" || return 1
	[ -f "$file" ] || return 0
	tmp=$RVPN_RUN/ui-list.$$
	list_domains "$file" | grep -vxF "$d" >"$tmp" || true
	{
		[ -n "$header" ] && printf '%s\n' "$header"
		cat "$tmp"
	} >"$file"
	rm -f "$tmp"
	echo "$d"
}

# True if host is sunk by dnsmasq adblock conf (exact or parent suffix).
ui_adblock_sinks_host() {
	host=$1
	conf=/tmp/dnsmasq.d/rvpn-adblock.conf
	[ -f "$conf" ] || return 1
	awk -v h="$host" '
		BEGIN { h = tolower(h) }
		/^address=\// {
			s = $0
			sub(/^address=\//, "", s)
			sub(/\/.*/, "", s)
			s = tolower(s)
			if (s == "") next
			if (h == s) { found = 1; exit }
			alen = length(s)
			hlen = length(h)
			if (hlen > alen && substr(h, hlen - alen, alen + 1) == ("." s)) { found = 1; exit }
		}
		END { exit found ? 0 : 1 }
	' "$conf"
}

# Suffix/exact match against list file. 0 = match.
ui_domain_in_list_suffix() {
	host=$1
	file=$2
	[ -f "$file" ] || return 1
	awk -v h="$host" '
		function clean(s) {
			sub(/#.*/, "", s)
			gsub(/[[:space:]]/, "", s)
			return tolower(s)
		}
		{
			a = clean($0)
			if (a == "") next
			if (h == a) { found=1; exit }
			alen = length(a)
			hlen = length(h)
			if (hlen > alen && substr(h, hlen - alen, alen + 1) == ("." a)) { found=1; exit }
		}
		END { exit found ? 0 : 1 }
	' "$file"
}

# Resolve layer for a hostname (adblock → games → vpn → dpi → direct).
ui_route_lookup() {
	raw=$1
	d=$(normalize_domain "$raw")
	valid_domain_token "$d" || {
		echo '{"ok":0,"error":"bad_domain"}'
		return 1
	}
	dj=$(json_escape "$d")
	layer=direct
	detail="default WAN"
	src=

	if [ "$(uci_get adblock_enabled)" = "1" ]; then
		# allow wins
		if ui_domain_in_list_suffix "$d" "$RVPN_ADBLOCK_ALLOW"; then
			:
		elif ui_adblock_sinks_host "$d"; then
			layer=adblock
			detail="DNS sink 0.0.0.0"
		fi
	fi

	route=direct
	route_detail="остальное → WAN"
	if ui_domain_in_list_suffix "$d" "$RVPN_RULES/patreon-domains.txt"; then
		route=vpn
		route_detail="Patreon → role=patreon (198.19.0/24)"
	elif ui_domain_in_list_suffix "$d" "$RVPN_RULES/bybit-domains.txt"; then
		route=direct
		route_detail="Bybit → DIRECT WAN"
	elif ui_domain_in_list_suffix "$d" "$RVPN_RULES/claude-domains.txt"; then
		route=vpn
		route_detail="FakeIP → Claude (vps-fi-hy2)"
	elif ui_domain_in_list_suffix "$d" "$RVPN_RULES/cursor-domains.txt"; then
		route=vpn
		route_detail="FakeIP → Cursor (sticky Reality)"
	elif ui_domain_in_list_suffix "$d" "$RVPN_RULES/twitch-domains.txt"; then
		route=vpn
		route_detail="FakeIP → Twitch (sticky Reality)"
	elif ui_domain_in_list_suffix "$d" "$RVPN_RULES/discord-domains.txt"; then
		route=vpn
		route_detail="FakeIP → Discord (sticky Reality)"
	elif ui_domain_in_list_suffix "$d" "$RVPN_RULES/youtube-domains.txt"; then
		route=vpn
		route_detail="FakeIP → YouTube (urltest)"
	elif ui_domain_in_list_suffix "$d" "$RVPN_RULES/games-domains.txt" || \
		ui_domain_in_list_suffix "$d" "$RVPN_GAMES_USER"; then
		route=games
		route_detail="DIRECT (games) + real DNS"
	elif ui_domain_in_list_suffix "$d" "$RVPN_RULES/spotify-domains.txt"; then
		route=vpn
		route_detail="FakeIP → Spotify (role=spotify HK)"
	elif ui_domain_in_list_suffix "$d" "$RVPN_RULES/vpn-domains.txt" || \
		ui_domain_in_list_suffix "$d" "$RVPN_USER_DOMAINS"; then
		route=vpn
		route_detail="FakeIP → VPN"
	elif ui_domain_in_list_suffix "$d" "$RVPN_RULES/dpi.txt" || \
		ui_domain_in_list_suffix "$d" "$RVPN_DPI_USER"; then
		route=zapret
		route_detail="DIRECT + nfqws DPI"
	fi

	if [ "$layer" = "adblock" ]; then
		printf '{"ok":1,"domain":"%s","layer":"adblock","detail":"%s","route":"%s","route_detail":"%s"}\n' \
			"$dj" "$(json_escape "$detail")" "$route" "$(json_escape "$route_detail")"
	else
		printf '{"ok":1,"domain":"%s","layer":"%s","detail":"%s","route":"%s","route_detail":"%s"}\n' \
			"$dj" "$route" "$(json_escape "$route_detail")" "$route" "$(json_escape "$route_detail")"
	fi
}

ui_matrix_json() {
	vpn_n=$(ui_count_lines "$RVPN_RULES/vpn-domains.txt")
	vpn_u=$(ui_count_lines "$RVPN_USER_DOMAINS")
	dpi_n=$(ui_count_lines "$RVPN_RULES/dpi.txt")
	dpi_u=$(ui_count_lines "$RVPN_DPI_USER")
	games_n=$(ui_count_lines "$RVPN_RULES/games-domains.txt")
	games_u=$(ui_count_lines "$RVPN_GAMES_USER")
	cidr_n=$(count_grep_cached '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/' "$RVPN_RULES/vpn-cidr.txt")
	adb_n=0
	adb_upd=
	[ -f "$RVPN_RUN/adblock.meta" ] && {
		adb_n=$(sed -n 's/^domains=//p' "$RVPN_RUN/adblock.meta" | head -1)
		adb_upd=$(sed -n 's/^updated=//p' "$RVPN_RUN/adblock.meta" | head -1)
	}
	cidr_age=-1
	if [ -f "$RVPN_RULES/vpn-cidr.txt" ]; then
		now=$(date +%s 2>/dev/null || echo 0)
		mt=$(date -r "$RVPN_RULES/vpn-cidr.txt" +%s 2>/dev/null || echo 0)
		if [ "$now" -gt 0 ] && [ "$mt" -gt 0 ]; then
			cidr_age=$(( (now - mt) / 86400 ))
		fi
	fi
	adb_upd_j=$(json_escape "${adb_upd:-}")
	printf '{"ok":1,"vpn_shipped":%s,"vpn_user":%s,"dpi_shipped":%s,"dpi_user":%s,"games_shipped":%s,"games_user":%s,"cidr":%s,"cidr_age_days":%s,"adblock_domains":%s,"adblock_updated":"%s"}\n' \
		"${vpn_n:-0}" "${vpn_u:-0}" "${dpi_n:-0}" "${dpi_u:-0}" "${games_n:-0}" "${games_u:-0}" \
		"${cidr_n:-0}" "${cidr_age:--1}" "${adb_n:-0}" "$adb_upd_j"
}

# Cached nft table probe (~30s) — delegates to common.sh helper.
ui_nft_table_ok() {
	rvpn_nft_table_ok "$1"
}

ui_dns_orphan() {
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/dns.sh
	dns_uci_points_to_fakeip || return 1
	dns_vpn_ready && return 1
	return 0
}

ui_health_detail_json() {
	dns_mode=$(cat "$RVPN_RUN/dns.applied" 2>/dev/null || echo off)
	dns_j=$(json_escape "$dns_mode")
	nft_vpn=0
	ui_nft_table_ok rvpn_vpn && nft_vpn=1
	nft_zap=0
	ui_nft_table_ok rvpn_zapret && nft_zap=1
	wd=0
	if [ -f "$RVPN_WD_PID" ] && kill -0 "$(cat "$RVPN_WD_PID" 2>/dev/null)" 2>/dev/null; then
		wd=1
	fi
	sb=0
	sb_alive && sb=1
	nfq=0
	if nfqws_alive; then
		nfq=1
	fi
	fo=
	[ -f "$RVPN_LAST_FAILOPEN" ] && fo=$(cat "$RVPN_LAST_FAILOPEN" 2>/dev/null)
	fo_j=$(json_escape "${fo:-}")
	degraded=0
	vpn=$(uci_get vpn_enabled)
	if [ "$vpn" = "1" ] && [ "$sb" = "1" ]; then
		echo "$dns_mode" | grep -q fakeip || degraded=1
		[ "$nft_vpn" = "1" ] || degraded=1
	fi
	dns_orphan=0
	ui_dns_orphan && dns_orphan=1
	[ "$dns_orphan" = "1" ] && degraded=1
	failsafe_hold=0
	rvpn_failsafe_hold_active && failsafe_hold=1 && degraded=1
	corrupt_nodes=$(rvpn_corrupt_node_count)
	case "$corrupt_nodes" in ''|*[!0-9]*) corrupt_nodes=0 ;; esac
	printf '{"ok":1,"singbox":%s,"nfqws":%s,"dns_mode":"%s","nft_vpn":%s,"nft_zapret":%s,"watchdog":%s,"last_failopen":"%s","degraded":%s,"dns_orphan":%s,"failsafe_hold":%s,"corrupt_nodes":%s}\n' \
		"$sb" "$nfq" "$dns_j" "$nft_vpn" "$nft_zap" "$wd" "$fo_j" "$degraded" "$dns_orphan" "$failsafe_hold" "$corrupt_nodes"
}

# Emergency: restore DNS/nft, stop engines.
# soft — keep layer toggles but set failsafe.hold (no auto-start until Start)
# hard — turn VPN+zapret off and clear hold
ui_failsafe_run() {
	mode=${1:-hard}
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/dns.sh
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/nft.sh
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/singbox.sh
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/zapret.sh
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/watchdog.sh
	# shellcheck source=/dev/null
	[ -f /usr/lib/rvpn/fast.sh ] && . /usr/lib/rvpn/fast.sh

	log "FAILSAFE mode=$mode"
	rvpn_ui_cache_flush
	watchdog_stop 2>/dev/null || true
	nft_flush_zapret 2>/dev/null || true
	nft_flush_vpn 2>/dev/null || true
	nft_flush_quic 2>/dev/null || true
	nft_flush_doh 2>/dev/null || true
	ip rule del fwmark 0x1 lookup 100 2>/dev/null || true
	ip route flush table 100 2>/dev/null || true
	command -v bulk_wg_flush >/dev/null 2>&1 && bulk_wg_flush 2>/dev/null || true
	command -v fast_stop >/dev/null 2>&1 && fast_stop 2>/dev/null || true
	zapret_stop 2>/dev/null || true
	sb_kill_ours 2>/dev/null || true
	rm -f "$RVPN_RUN/sing-box.pid" "$RVPN_RUN/nfqws.pid" 2>/dev/null || true
	dns_heal_orphan 2>/dev/null || true
	dns_restore 2>/dev/null || true
	adblock_apply 2>/dev/null || true
	if [ "$mode" = "hard" ]; then
		uci set rvpn.main.vpn_enabled='0'
		uci set rvpn.main.zapret_enabled='0'
		uci commit rvpn
		rvpn_failsafe_hold_clear
	else
		rvpn_failsafe_hold_set soft
	fi
	echo failsafe_hold >"$RVPN_STATE"
	[ "$mode" = "hard" ] && echo stopped >"$RVPN_STATE"
	date -u +%Y-%m-%dT%H:%MZ 2>/dev/null >"$RVPN_RUN/last_failopen" || date >"$RVPN_RUN/last_failopen"
	hold=0
	rvpn_failsafe_hold_active && hold=1
	log "FAILSAFE done mode=$mode hold=$hold"
	printf '{"ok":1,"mode":"%s","vpn_enabled":%s,"zapret_enabled":%s,"failsafe_hold":%s,"msg":"failsafe_done"}\n' \
		"$mode" "$(uci_get vpn_enabled)" "$(uci_get zapret_enabled)" "$hold"
}

ui_json_string_array_from_file() {
	file=$1
	[ -f "$file" ] || { echo -n '[]'; return 0; }
	# One-pass: strip comments/blank, JSON-escape, emit array
	awk '
		function esc(s,   t) {
			t = s
			gsub(/\\/, "\\\\", t)
			gsub(/"/, "\\\"", t)
			gsub(/\t/, "\\t", t)
			gsub(/\r/, "\\r", t)
			gsub(/\n/, "\\n", t)
			return t
		}
		{
			sub(/#.*/, "")
			gsub(/[[:space:]]/, "")
			if ($0 == "") next
			n++
			d[n] = $0
		}
		END {
			printf "["
			for (i = 1; i <= n; i++) {
				if (i > 1) printf ","
				printf "\"%s\"", esc(d[i])
			}
			printf "]"
		}
	' "$file"
}

ui_domains_json() {
	echo -n '{"ok":1,"user":'
	ui_json_string_array_from_file "$RVPN_USER_DOMAINS"
	echo -n ',"dpi_user":'
	ui_json_string_array_from_file "$RVPN_DPI_USER"
	echo -n ',"games_user":'
	ui_json_string_array_from_file "$RVPN_GAMES_USER"
	echo -n ',"adblock_allow":'
	ui_json_string_array_from_file "$RVPN_ADBLOCK_ALLOW"
	echo '}'
	echo
}

ui_domains_file_for_layer() {
	case "$1" in
	vpn|user) echo "$RVPN_USER_DOMAINS" ;;
	zapret|dpi) echo "$RVPN_DPI_USER" ;;
	games|direct) echo "$RVPN_GAMES_USER" ;;
	allow|adblock-allow) echo "$RVPN_ADBLOCK_ALLOW" ;;
	vpn-shipped|vpn_shipped) echo "$RVPN_RULES/vpn-domains.txt" ;;
	dpi-shipped|zapret-shipped|dpi_shipped) echo "$RVPN_RULES/dpi.txt" ;;
	games-shipped|games_shipped) echo "$RVPN_RULES/games-domains.txt" ;;
	*) return 1 ;;
	esac
}

ui_domains_text() {
	layer=$1
	f=$(ui_domains_file_for_layer "$layer") || {
		echo '{"error":"bad_layer"}'
		return 1
	}
	hdr="# User list ($layer). One domain per line."
	case "$layer" in
	vpn|user) hdr="# User VPN domains (quick-add / editor). Merged with vpn-domains.txt." ;;
	zapret|dpi) hdr="# User DPI hostlist. Merged with dpi.txt." ;;
	games|direct) hdr="# User games DIRECT. Merged with games-domains.txt." ;;
	allow|adblock-allow) hdr="# Adblock allowlist." ;;
	esac
	echo -n '{"ok":1,"layer":"'
	printf '%s' "$(json_escape "$layer")"
	echo -n '","text":"'
	{
		[ -f "$f" ] && list_domains "$f"
	} | awk 'BEGIN{first=1} NF{
		gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); gsub(/\r/,"");
		if(!first) printf "\\n"; first=0; printf "%s",$0
	}'
	echo '"}'
}

ui_domains_set() {
	layer=$1
	text=$2
	# Shipped base lists are read-only in UI — edit user overlays instead
	case "$layer" in
	vpn-shipped|vpn_shipped|dpi-shipped|zapret-shipped|dpi_shipped|games-shipped|games_shipped)
		printf '{"ok":0,"error":"shipped_readonly","hint":"use vpn / dpi / games user lists"}\n'
		return 1
		;;
	esac
	f=$(ui_domains_file_for_layer "$layer") || return 1
	mkdir -p "$(dirname "$f")" "$RVPN_RUN"
	tmp=$RVPN_RUN/domains-set.$$
	: >"$tmp"
	n=0
	# Accept newlines / commas / spaces
	printf '%s\n' "$text" | tr ',;' '\n\n' | while IFS= read -r line || [ -n "$line" ]; do
		line=$(printf '%s' "$line" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
		[ -n "$line" ] || continue
		case "$line" in \#*) continue ;; esac
		d=$(normalize_domain "$line" 2>/dev/null) || continue
		valid_domain_token "$d" 2>/dev/null || continue
		printf '%s\n' "$d"
	done | awk 'NF && !seen[$0]++' >"$tmp"
	n=$(wc -l <"$tmp" | tr -d ' ')
	case "$n" in ''|*[!0-9]*) n=0 ;; esac
	hdr="# User list ($layer) — edited from UI."
	{
		echo "$hdr"
		cat "$tmp"
	} >"$f"
	rm -f "$tmp"
	chmod 644 "$f" 2>/dev/null || true
	case "$layer" in
	vpn|user|games|direct|vpn-shipped|vpn_shipped|games-shipped|games_shipped)
		. /usr/lib/rvpn/singbox.sh 2>/dev/null || true
		sb_reload_domains >/dev/null 2>&1 || true
		;;
	zapret|dpi|dpi-shipped|zapret-shipped|dpi_shipped)
		if [ "$(uci_get zapret_enabled)" = "1" ]; then
			rvpn_with_lock /bin/sh -c '. /usr/lib/rvpn/zapret.sh; zapret_start' >>"$RVPN_LOG" 2>&1 || true
		fi
		;;
	allow|adblock-allow)
		if [ "$(uci_get adblock_enabled)" = "1" ]; then
			. /usr/lib/rvpn/adblock.sh
			adblock_apply >/dev/null 2>&1 || true
		fi
		;;
	esac
	printf '{"ok":1,"layer":"%s","count":%s}\n' "$(json_escape "$layer")" "$n"
}

ui_vps_json() {
	server=$(uci -q get rvpn.vps_hy2.server)
	port=$(uci -q get rvpn.vps_hy2.port)
	password=$(uci -q get rvpn.vps_hy2.password)
	sni=$(uci -q get rvpn.vps_hy2.sni)
	insecure=$(uci -q get rvpn.vps_hy2.insecure)
	en=$(uci -q get rvpn.vps_hy2.enabled)
	tag=$(uci -q get rvpn.vps_hy2.tag)
	type=$(uci -q get rvpn.vps_hy2.type)
	vpn=$(uci_get vpn_enabled)
	case "$en" in 1) en=1 ;; *) en=0 ;; esac
	case "$insecure" in 1) insecure=1 ;; *) insecure=0 ;; esac
	case "$vpn" in 1) vpn=1 ;; *) vpn=0 ;; esac
	[ -n "$port" ] || port=433
	[ -n "$sni" ] || sni=bing.com
	[ -n "$type" ] || type=hysteria2
	[ -n "$tag" ] || tag=vps-fi-hy2
	pw_set=0
	[ -n "$password" ] && pw_set=1
	# Never return plaintext password to the browser
	printf '{"ok":1,"configured":%s,"enabled":%s,"vpn_enabled":%s,"tag":"%s","type":"%s","server":"%s","port":"%s","password_set":%s,"sni":"%s","insecure":%s}\n' \
		"$([ -n "$server" ] && echo 1 || echo 0)" \
		"$en" "$vpn" \
		"$(json_escape "$tag")" \
		"$(json_escape "$type")" \
		"$(json_escape "$server")" \
		"$(json_escape "$port")" \
		"$pw_set" \
		"$(json_escape "$sni")" \
		"$insecure"
}

ui_route_add() {
	layer=$1
	raw=$2
	d=
	case "$layer" in
	vpn)
		vpn_user_add "$raw" || return 1
		d=$(normalize_domain "$raw")
		sb_reload_domains >/dev/null 2>&1 || true
		;;
	zapret|dpi)
		d=$(ui_list_add "$RVPN_DPI_USER" "# User DPI hostlist (quick-add). Merged with dpi.txt." "$raw") || return 1
		# Restart zapret under service lock (serialize vs init.d restart)
		if [ "$(uci_get zapret_enabled)" = "1" ]; then
			rvpn_with_lock /bin/sh -c '
				. /usr/lib/rvpn/zapret.sh
				zapret_start
			' >>"$RVPN_LOG" 2>&1 || true
		fi
		;;
	games|direct)
		d=$(ui_list_add "$RVPN_GAMES_USER" "# User games DIRECT (quick-add). Merged with games-domains.txt." "$raw") || return 1
		sb_reload_domains >/dev/null 2>&1 || true
		;;
	allow|adblock-allow)
		d=$(ui_list_add "$RVPN_ADBLOCK_ALLOW" "# Allowlist — never block (exact or suffix match)." "$raw") || return 1
		if [ "$(uci_get adblock_enabled)" = "1" ]; then
			. /usr/lib/rvpn/adblock.sh
			adblock_apply >/dev/null 2>&1 || true
		fi
		;;
	*)
		return 1
		;;
	esac
	dj=$(json_escape "$d")
	lj=$(json_escape "$layer")
	printf '{"ok":1,"domain":"%s","layer":"%s"}\n' "$dj" "$lj"
}

ui_subs_json() {
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/sub.sh
	echo -n '{"ok":1,"subs":['
	sep=
	for sid in $(sub_list_ids); do
		en=$(uci -q get "rvpn.$sid.enabled")
		url=$(uci -q get "rvpn.$sid.url")
		# Redact URL for UI: show scheme+host only
		url_show=
		if [ -n "$url" ]; then
			url_show=$(printf '%s' "$url" | sed -n 's|^\([a-zA-Z][a-zA-Z0-9+.-]*://[^/]*\).*|\1/…|p')
			[ -n "$url_show" ] || url_show='(set)'
		fi
		case "$en" in 1) en=1 ;; *) en=0 ;; esac
		cnt=$(uci -q get "rvpn.$sid.last_count")
		case "$cnt" in ''|*[!0-9]*) cnt=0 ;; esac
		last=$(uci -q get "rvpn.$sid.last_sync")
		hours=$(uci -q get "rvpn.$sid.refresh_hours")
		case "$hours" in ''|*[!0-9]*) hours=12 ;; esac
		age=$(sub_hours_since_sync "$sid" 2>/dev/null || echo -1)
		case "$age" in ''|*[!0-9-]*) age=-1 ;; esac
		printf '%s{"id":"%s","enabled":%s,"url_set":%s,"url_show":"%s","last_count":%s,"last_sync":"%s","refresh_hours":%s,"age_hours":%s}' \
			"$sep" \
			"$(json_escape "$sid")" \
			"$en" \
			"$([ -n "$url" ] && echo 1 || echo 0)" \
			"$(json_escape "$url_show")" \
			"$cnt" \
			"$(json_escape "${last:-}")" \
			"$hours" \
			"$age"
		sep=,
	done
	echo ']}'
	echo
}

ui_pool_json() {
	echo -n '{"ok":1,"nodes":['
	sep=
	delays=$RVPN_RUN/pool/delays.tsv
	uitmp=$RVPN_RUN/pool/ui.$$.tsv
	snap=$RVPN_RUN/pool/ui-uci.$$.snap
	uci -q show rvpn >"$snap" 2>/dev/null || : >"$snap"
	# Prefer last probe file; else list enabled UCI tags
	if [ -f "$delays" ] && [ -s "$delays" ]; then
		awk -F '\t' '
			NR==FNR {
				if ($0 ~ /^rvpn\.[^.]+\.enabled=/) {
					line = $0; sub(/^rvpn\./, "", line)
					eq = index(line, ".enabled=")
					id = substr(line, 1, eq - 1)
					val = substr(line, eq + 9); gsub(/^'\''|'\''$/, "", val)
					en[id] = val
				}
				next
			}
			$2 != "" {
				d = ($1 ~ /^[0-9]+$/) ? $1 : 0
				e = (en[$3] == "1") ? 1 : 0
				printf "%s\t%s\t%s\t%s\n", d, $2, $3, e
			}
		' "$snap" "$delays" | sort -t'	' -k1,1n >"$uitmp"
		while IFS='	' read -r delay tag id en; do
			[ -n "$tag" ] || continue
			printf '%s{"tag":"%s","id":"%s","delay_ms":%s,"enabled":%s}' \
				"$sep" "$(json_escape "$tag")" "$(json_escape "$id")" "${delay:-0}" "${en:-0}"
			sep=,
		done <"$uitmp"
		rm -f "$uitmp"
	else
		awk '
			/^rvpn\.[^.]+=node$/ {
				id = $0; sub(/^rvpn\./, "", id); sub(/=node$/, "", id)
				nodes[++cnt] = id; next
			}
			/^rvpn\.[^.]+\.(enabled|tag)=/ {
				line = $0; sub(/^rvpn\./, "", line)
				dot = index(line, "."); eq = index(line, "=")
				id = substr(line, 1, dot - 1)
				opt = substr(line, dot + 1, eq - dot - 1)
				val = substr(line, eq + 1); gsub(/^'\''|'\''$/, "", val)
				if (opt == "enabled") en[id] = val
				else if (opt == "tag") tag[id] = val
			}
			END {
				for (i = 1; i <= cnt; i++) {
					id = nodes[i]
					if (en[id] == "1") printf "%s\t%s\n", id, (tag[id] != "" ? tag[id] : id)
				}
			}
		' "$snap" >"$uitmp"
		while IFS='	' read -r id tag; do
			[ -n "$id" ] || continue
			printf '%s{"tag":"%s","id":"%s","delay_ms":0,"enabled":1}' \
				"$sep" "$(json_escape "$tag")" "$(json_escape "$id")"
			sep=,
		done <"$uitmp"
		rm -f "$uitmp"
	fi
	rm -f "$snap"
	echo ']}'
	echo
}

ui_load_json() {
	f=$RVPN_LOAD_LOG
	[ -n "$f" ] || f=$RVPN_RUN/load-hourly.log
	echo -n '{"ok":1,"samples":['
	sep=
	loadtmp=$RVPN_RUN/load-ui.$$.jsonl
	tail -n 48 "$f" 2>/dev/null | while IFS= read -r line; do
		case "$line" in
		\#*) continue ;;
		esac
		# ts load_x100 mem_avail_kb mem_total_kb lan_clients wan_rx wan_tx vpn zap
		set -- $line
		[ -n "$2" ] || continue
		printf '{"ts":"%s","load_x100":%s,"lan":%s,"vpn":%s,"zap":%s}\n' \
			"$(json_escape "$1")" "${2:-0}" "${5:-0}" "${8:-0}" "${9:-0}"
	done >"$loadtmp"
	while IFS= read -r obj; do
		[ -n "$obj" ] || continue
		printf '%s%s' "$sep" "$obj"
		sep=,
	done <"$loadtmp"
	rm -f "$loadtmp"
	echo ']}'
	echo
}

# Single UI poll: status + health + matrix + domains + subs + pool + spark samples.
ui_snapshot_json() {
	cache=$RVPN_RUN/ui_snapshot.json.cache
	now=$(date +%s 2>/dev/null || echo 0)
	if [ -f "$cache" ] && [ "$now" != 0 ]; then
		read -r ts <<EOF
$(sed -n '1p' "$cache" 2>/dev/null)
EOF
		case "$ts" in ''|*[!0-9]*) ;; *)
			age=$((now - ts))
			if [ "$age" -ge 0 ] && [ "$age" -lt 5 ]; then
				sed -n '2p' "$cache" 2>/dev/null
				return 0
			fi
			;;
		esac
	fi
	st=$(health_status_json | head -1 | tr -d '\r')
	he=$(ui_health_detail_json | head -1 | tr -d '\r')
	mx=$(ui_matrix_json | head -1 | tr -d '\r')
	dom=$(ui_domains_json | head -1 | tr -d '\r')
	subs=$(ui_subs_json | head -1 | tr -d '\r')
	pool=$(ui_pool_json | head -1 | tr -d '\r')
	load=$(ui_load_json | head -1 | tr -d '\r')
	[ -n "$st" ] || st='{}'
	[ -n "$he" ] || he='{}'
	[ -n "$mx" ] || mx='{}'
	[ -n "$dom" ] || dom='{"ok":1,"user":[],"dpi_user":[],"games_user":[],"adblock_allow":[]}'
	[ -n "$subs" ] || subs='{"ok":1,"subs":[]}'
	[ -n "$pool" ] || pool='{"ok":1,"nodes":[]}'
	[ -n "$load" ] || load='{"ok":1,"samples":[]}'
	out=$(printf '{"ok":1,"status":%s,"health":%s,"matrix":%s,"domains":%s,"subs":%s,"pool":%s,"load":%s}\n' \
		"$st" "$he" "$mx" "$dom" "$subs" "$pool" "$load")
	printf '%s\n%s\n' "$now" "$out" >"$cache.$$" 2>/dev/null && mv -f "$cache.$$" "$cache" 2>/dev/null || rm -f "$cache.$$"
	printf '%s\n' "$out"
}

ui_preset_apply() {
	name=$1
	case "$name" in
	movie|кино)
		uci set rvpn.main.vpn_enabled='1'
		uci set rvpn.main.zapret_enabled='1'
		uci set rvpn.main.adblock_enabled='1'
		;;
	game|игры)
		uci set rvpn.main.vpn_enabled='1'
		uci set rvpn.main.zapret_enabled='1'
		uci set rvpn.main.adblock_enabled='0'
		;;
	minimal|минимум)
		uci set rvpn.main.vpn_enabled='0'
		uci set rvpn.main.zapret_enabled='0'
		uci set rvpn.main.adblock_enabled='1'
		;;
	full|полный)
		uci set rvpn.main.vpn_enabled='1'
		uci set rvpn.main.zapret_enabled='1'
		uci set rvpn.main.adblock_enabled='1'
		;;
	*)
		return 1
		;;
	esac
	uci commit rvpn
	nj=$(json_escape "$name")
	printf '{"ok":1,"preset":"%s","async":1,"zapret_enabled":%s,"vpn_enabled":%s,"adblock_enabled":%s}\n' \
		"$nj" "$(uci_get zapret_enabled)" "$(uci_get vpn_enabled)" "$(uci_get adblock_enabled)"
}

ui_wifi_qr_json() {
	iface=$(uci -q show wireless | sed -n 's/wireless\.\(.*\)=wifi-iface/\1/p' | while read -r i; do
		mode=$(uci -q get "wireless.$i.mode")
		if [ "$mode" = "ap" ]; then
			echo "$i"
			break
		fi
	done)
	
	if [ -z "$iface" ]; then
		echo '{"ok":0,"error":"no_ap"}'
		return 1
	fi
	
	ssid=$(uci -q get "wireless.$iface.ssid")
	key=$(uci -q get "wireless.$iface.key")
	enc=$(uci -q get "wireless.$iface.encryption")
	
	case "$enc" in
		*wep*) t="WEP" ;;
		none) t="nopass" ;;
		*) t="WPA" ;;
	esac
	
	esc_wifi() {
		echo "$1" | sed 's/\([\\;,:"]\)/\\\1/g'
	}
	
	ssid_esc=$(esc_wifi "$ssid")
	key_esc=$(esc_wifi "$key")
	
	payload="WIFI:T:${t};S:${ssid_esc};P:${key_esc};;"
	svg=
	if command -v qrencode >/dev/null 2>&1; then
		svg=$(printf '%s' "$payload" | qrencode -t SVG -o - 2>/dev/null | tr -d '\n\r')
	fi
	printf '{"ok":1,"ssid":"%s","key":"%s","encryption":"%s","payload":"%s","svg":"%s"}\n' \
		"$(json_escape "$ssid")" "$(json_escape "${key:-}")" "$(json_escape "$enc")" \
		"$(json_escape "$payload")" "$(json_escape "${svg:-}")"
}

ui_categories_json() {
	cat_file="$RVPN_RULES/categories.json"
	if [ ! -f "$cat_file" ]; then
		echo '{"ok":0,"error":"no_categories"}'
		return 1
	fi
	
	pending_sync=0
	{ [ -f "$RVPN_RUN/zapret_sync.pending" ] || [ -f "$RVPN_RUN/nfqws_fetch.pending" ]; } && pending_sync=1
	
	eval $(awk '
		/"id":/ {
			sub(/.*"id":[ \t]*"/, "")
			sub(/".*/, "")
			id = $0
			ids = ids " " id
		}
		/"sources":/ {
			s = $0
			sub(/.*"sources":[ \t]*\[/, "", s)
			sub(/\].*/, "", s)
			gsub(/"/, "", s)
			gsub(/,/, " ", s)
			print "cat_sources_" id "=\"" s "\""
		}
		END {
			print "cat_ids=\"" ids "\""
		}
	' "$cat_file")
	
	counts=""
	sep=""
	for id in $cat_ids; do
		eval "srcs=\$cat_sources_$id"
		total=0
		for src in $srcs; do
			path="$RVPN_RULES/../$src"
			if [ -f "$path" ]; then
				c=$(ui_count_lines "$path")
				total=$((total + c))
			fi
		done
		counts="${counts}${sep}\"${id}\":${total}"
		sep=","
	done
	
	cat_json=$(cat "$cat_file")
	printf '{"ok":1,"pending_sync":%s,"counts":{%s},"categories":%s}\n' \
		"$pending_sync" "$counts" "$cat_json"
}

ui_setup_status_json() {
	setup_done=$(uci_get setup_done)
	[ -z "$setup_done" ] && setup_done=0
	
	setup_step="start"
	[ -f "/tmp/rvpn/setup.state" ] && setup_step=$(cat "/tmp/rvpn/setup.state" 2>/dev/null)
	
	secrets_present=0
	if uci -q show rvpn | grep -q -E '\.(url|token|password|key)='; then
		secrets_present=1
	fi
	
	zapret_enabled=$(uci_get zapret_enabled)
	[ -z "$zapret_enabled" ] && zapret_enabled=0
	
	vpn_enabled=$(uci_get vpn_enabled)
	[ -z "$vpn_enabled" ] && vpn_enabled=0
	
	adblock_enabled=$(uci_get adblock_enabled)
	[ -z "$adblock_enabled" ] && adblock_enabled=0
	
	pending_sync=0
	{ [ -f "$RVPN_RUN/zapret_sync.pending" ] || [ -f "$RVPN_RUN/nfqws_fetch.pending" ]; } && pending_sync=1
	warn=
	[ -f "$RVPN_RUN/zapret_sync.warn" ] && warn=$(cat "$RVPN_RUN/zapret_sync.warn" 2>/dev/null)
	
	printf '{"ok":1,"setup_done":%s,"setup_step":"%s","secrets_present":%s,"zapret_enabled":%s,"vpn_enabled":%s,"adblock_enabled":%s,"pending_sync":%s,"warn":"%s"}\n' \
		"$setup_done" "$(json_escape "$setup_step")" "$secrets_present" "$zapret_enabled" "$vpn_enabled" "$adblock_enabled" "$pending_sync" "$(json_escape "${warn:-}")"
}

ui_setup_done_set() {
	uci set rvpn.main.setup_done=1
	uci commit rvpn
	echo '{"ok":1}'
}

ui_fmt_uptime() {
	sec=$1
	case "$sec" in ''|*[!0-9]*) echo ""; return 0 ;; esac
	d=$((sec / 86400))
	h=$(((sec % 86400) / 3600))
	m=$(((sec % 3600) / 60))
	if [ "$d" -gt 0 ]; then
		echo "${d}д ${h}ч"
	elif [ "$h" -gt 0 ]; then
		echo "${h}ч ${m}м"
	else
		echo "${m}м"
	fi
}

ui_svc_item() {
	# id name status detail restartable
	printf '{"id":"%s","name":"%s","status":"%s","detail":"%s","restartable":%s}' \
		"$(json_escape "$1")" "$(json_escape "$2")" "$(json_escape "$3")" "$(json_escape "$4")" "$5"
}

ui_services_json() {
	# shellcheck source=/dev/null
	command -v sb_alive >/dev/null 2>&1 || . /usr/lib/rvpn/singbox.sh
	# shellcheck source=/dev/null
	[ -f /usr/lib/rvpn/fast.sh ] && . /usr/lib/rvpn/fast.sh
	# shellcheck source=/dev/null
	[ -f /usr/lib/rvpn/bulk-wg.sh ] && . /usr/lib/rvpn/bulk-wg.sh
	# shellcheck source=/dev/null
	command -v watchdog_pid_is_ours >/dev/null 2>&1 || . /usr/lib/rvpn/watchdog.sh
	# shellcheck source=/dev/null
	command -v health_lan_clients >/dev/null 2>&1 || . /usr/lib/rvpn/health.sh

	up_sec=$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0)
	up_str=$(ui_fmt_uptime "$up_sec")
	load1=$(awk '{print $1}' /proc/loadavg 2>/dev/null || echo "0")
	mem_avail_kb=$(awk '/MemAvailable/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
	mem_total_kb=$(awk '/MemTotal/{print $2}' /proc/meminfo 2>/dev/null || echo 0)
	mem_avail_mb=$(( ${mem_avail_kb:-0} / 1024 ))
	mem_total_mb=$(( ${mem_total_kb:-0} / 1024 ))
	clients=$(health_lan_clients 2>/dev/null || echo 0)
	case "$clients" in ''|*[!0-9]*) clients=0 ;; esac
	bypass=$(uci_get bypass_ips)
	fo=
	[ -f "$RVPN_LAST_FAILOPEN" ] && fo=$(cat "$RVPN_LAST_FAILOPEN" 2>/dev/null)
	hold=0
	rvpn_failsafe_hold_active && hold=1
	degraded=0
	[ -f "$RVPN_RUN/wd_degraded" ] && degraded=1

	# 1. WAN / PPPoE
	wan_st=down
	wan_det="нет маршрута"
	if wan_ok; then
		wan_st=ok
		wdev=$(ip -o route show default 2>/dev/null | awk '{print $5; exit}')
		wup=
		if [ -n "$wdev" ]; then
			for _nif in wan6 wan; do
				_l3=$(ifstatus "$_nif" 2>/dev/null | sed -n 's/.*"l3_device"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
				if [ "$_l3" = "$wdev" ]; then
					_ws=$(ifstatus "$_nif" 2>/dev/null | sed -n 's/.*"uptime"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' | head -1)
					[ -n "$_ws" ] && wup=$(ui_fmt_uptime "$_ws")
					break
				fi
			done
		fi
		wan_det="${wdev:-default}${wup:+ · аптайм $wup}"
	fi

	# 2. DNS (dnsmasq)
	dns_mode=$(cat "$RVPN_RUN/dns.applied" 2>/dev/null || echo off)
	dns_orphan=0
	ui_dns_orphan && dns_orphan=1
	if pgrep -x dnsmasq >/dev/null 2>&1; then
		if [ "$dns_orphan" = "1" ]; then
			dns_st=warn
			dns_det="ORPHAN FakeIP без sing-box"
			degraded=1
		else
			dns_st=ok
			dns_det="режим: $dns_mode"
		fi
	else
		dns_st=down
		dns_det="процесс не запущен"
		degraded=1
	fi

	# 3. VPN (sing-box)
	vpn_en=$(uci_get vpn_enabled)
	if [ "$vpn_en" != "1" ]; then
		sb_st=off
		sb_det="выключен"
	elif sb_alive; then
		sb_st=ok
		_cbody=$(clash_proxy_json 2>/dev/null || true)
		_node=$(clash_node_now "$_cbody" 2>/dev/null || true)
		_dly=$(clash_node_delay_ms "$_cbody" 2>/dev/null || echo 0)
		sb_det="узел: ${_node:-—} (${_dly:-0} ms)"
	else
		sb_st=down
		sb_det="процесс не запущен"
		degraded=1
	fi

	# 4. rvpn-fast
	if ! command -v fast_enabled >/dev/null 2>&1 || [ "$(uci_get fast_enabled)" != "1" ]; then
		fast_st=off
		fast_det="выключен"
	elif [ -f "$RVPN_RUN/fast.vps_down" ]; then
		fast_st=warn
		fast_det="VPS недоступен — фоллбэк на sing-box"
		degraded=1
	elif fast_alive; then
		fast_st=ok
		fast_det="порт $(fast_local_port) → $(uci_get fast_server):$(uci_get fast_port)"
	else
		fast_st=down
		fast_det="процесс не запущен (фоллбэк sing-box)"
		degraded=1
	fi

	# 5. WireGuard (wgfi)
	if [ "$(uci_get bulk_wg_enabled)" != "1" ]; then
		wg_st=off
		wg_det="выключен"
	else
		_age=$(bulk_wg_handshake_age 2>/dev/null || echo 99999)
		if bulk_wg_active 2>/dev/null; then
			wg_st=ok
			wg_det="wgfi · handshake ${_age}s назад"
		elif [ "${_age:-99999}" -lt 300 ]; then
			wg_st=warn
			wg_det="handshake ${_age}s назад (ожидание)"
		else
			wg_st=down
			wg_det="нет handshake (${_age}s) — фоллбэк FakeIP"
		fi
	fi

	# 6. Zapret (nfqws2)
	if [ "$(uci_get zapret_enabled)" != "1" ]; then
		zap_st=off
		zap_det="выключен"
	else
		_strat=$(uci_get zapret_strategy)
		if nfqws_alive; then
			if ui_nft_table_ok rvpn_zapret; then
				zap_st=ok
				zap_det="активен · ${_strat:-default}"
			else
				zap_st=warn
				zap_det="нет таблицы nft rvpn_zapret"
				degraded=1
			fi
		else
			zap_st=down
			zap_det="процесс nfqws не запущен"
			degraded=1
		fi
	fi

	# 7. Adblock
	if [ "$(uci_get adblock_enabled)" != "1" ]; then
		adb_st=off
		adb_det="выключен"
	else
		_adb_n=0
		[ -f "$RVPN_RUN/adblock.meta" ] && _adb_n=$(sed -n 's/^domains=//p' "$RVPN_RUN/adblock.meta" | head -1)
		if [ "${_adb_n:-0}" -gt 0 ]; then
			adb_st=ok
			adb_det="${_adb_n} доменов"
		else
			adb_st=warn
			adb_det="список пуст или не загружен"
		fi
	fi

	# 8. Watchdog
	_wpid=$(cat "${RVPN_WD_PID:-$RVPN_RUN/watchdog.pid}" 2>/dev/null || true)
	if [ "$hold" = "1" ]; then
		wd_st=warn
		wd_det="soft-hold (ожидает ручного запуска)"
		degraded=1
	elif watchdog_pid_is_ours "$_wpid"; then
		wd_st=ok
		wd_det="активен · pid $_wpid"
	elif [ "$vpn_en" != "1" ]; then
		wd_st=off
		wd_det="не требуется (VPN выкл)"
	else
		wd_st=down
		wd_det="остановлен (перезапустится кроном)"
		degraded=1
	fi

	# 9. Wi-Fi (hostapd)
	if pgrep hostapd >/dev/null 2>&1; then
		wifi_st=ok
		wifi_det="hostapd активен · клиентов: $clients"
	else
		wifi_st=down
		wifi_det="hostapd не запущен"
		degraded=1
	fi

	# Recent protection events
	events_json=$(
		if [ -f "$RVPN_LOG" ]; then
			grep -E 'WATCHDOG|ERROR|WARN|FAILSAFE|CRON:|reloaded|restarted|UI: service' "$RVPN_LOG" 2>/dev/null | tail -n 15
		fi | awk '
			function esc(s, t) {
				t = s
				gsub(/\\/, "\\\\", t)
				gsub(/"/, "\\\"", t)
				gsub(/\t/, "\\t", t)
				gsub(/\r/, "", t)
				gsub(/\n/, "\\n", t)
				return t
			}
			{ a[++n] = $0 }
			END {
				printf "["
				for (i = 1; i <= n; i++) {
					if (i > 1) printf ","
					printf "\"%s\"", esc(a[i])
				}
				printf "]"
			}
		'
	)
	[ -n "$events_json" ] || events_json='[]'

	printf '{"ok":1,"sys":{"uptime":"%s","load":"%s","mem_avail_mb":%s,"mem_total_mb":%s,"lan_clients":%s,"bypass_ips":"%s","failsafe_hold":%s,"last_failopen":"%s","degraded":%s},"services":[%s,%s,%s,%s,%s,%s,%s,%s,%s],"events":%s}\n' \
		"$(json_escape "$up_str")" "$(json_escape "$load1")" "$mem_avail_mb" "$mem_total_mb" "$clients" \
		"$(json_escape "${bypass:-}")" "$hold" "$(json_escape "${fo:-}")" "$degraded" \
		"$(ui_svc_item wan "WAN / PPPoE" "$wan_st" "$wan_det" 0)" \
		"$(ui_svc_item dns "DNS (dnsmasq)" "$dns_st" "$dns_det" 1)" \
		"$(ui_svc_item singbox "VPN ядро (sing-box)" "$sb_st" "$sb_det" 1)" \
		"$(ui_svc_item fast "Ускоритель (rvpn-fast)" "$fast_st" "$fast_det" 1)" \
		"$(ui_svc_item bulkwg "WireGuard (wgfi)" "$wg_st" "$wg_det" 1)" \
		"$(ui_svc_item zapret "DPI-обход (nfqws2)" "$zap_st" "$zap_det" 1)" \
		"$(ui_svc_item adblock "Adblock" "$adb_st" "$adb_det" 1)" \
		"$(ui_svc_item watchdog "Авто-защита (watchdog)" "$wd_st" "$wd_det" 1)" \
		"$(ui_svc_item wifi "Wi-Fi (hostapd)" "$wifi_st" "$wifi_det" 1)" \
		"$events_json"
}

ui_service_restart() {
	svc=$1
	case "$svc" in
	dns|singbox|fast|bulkwg|zapret|adblock|watchdog|nft|wifi|all|reboot) ;;
	*)
		echo '{"ok":0,"error":"bad_service"}'
		return 1
		;;
	esac
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/dns.sh
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/nft.sh
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/singbox.sh
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/zapret.sh
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/adblock.sh
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/watchdog.sh
	# shellcheck source=/dev/null
	[ -f /usr/lib/rvpn/bulk-wg.sh ] && . /usr/lib/rvpn/bulk-wg.sh
	# shellcheck source=/dev/null
	[ -f /usr/lib/rvpn/fast.sh ] && . /usr/lib/rvpn/fast.sh

	log "UI: service restart requested: $svc"
	rvpn_ui_cache_flush

	case "$svc" in
	dns)
		/etc/init.d/dnsmasq restart >/dev/null 2>&1 || true
		if [ "$(uci_get vpn_enabled)" = "1" ] && sb_alive; then
			dns_apply >/dev/null 2>&1 || true
		fi
		;;
	singbox)
		sb_start && nft_apply_vpn && dns_apply || {
			echo '{"ok":0,"svc":"singbox","error":"restart_failed"}'
			return 1
		}
		;;
	fast)
		rm -f "$RVPN_RUN/fast.vps_down" 2>/dev/null || true
		fast_start >/dev/null 2>&1 || true
		nft_apply_vpn >/dev/null 2>&1 || true
		command -v bulk_wg_apply >/dev/null 2>&1 && bulk_wg_apply >/dev/null 2>&1 || true
		;;
	bulkwg)
		ifup wgfi >/dev/null 2>&1 || true
		sleep 2
		command -v bulk_wg_apply >/dev/null 2>&1 && bulk_wg_apply >/dev/null 2>&1 || true
		;;
	zapret)
		zapret_stop >/dev/null 2>&1 || true
		zapret_start && nft_apply_zapret || {
			echo '{"ok":0,"svc":"zapret","error":"restart_failed"}'
			return 1
		}
		;;
	adblock)
		adblock_apply >/dev/null 2>&1 || true
		;;
	watchdog)
		watchdog_start >/dev/null 2>&1 || true
		;;
	nft)
		nft_apply_doh >/dev/null 2>&1 || true
		nft_apply_quic >/dev/null 2>&1 || true
		nft_apply_vpn >/dev/null 2>&1 || true
		nft_apply_zapret >/dev/null 2>&1 || true
		nft_apply_mss >/dev/null 2>&1 || true
		nft_apply_offload >/dev/null 2>&1 || true
		command -v bulk_wg_apply >/dev/null 2>&1 && bulk_wg_apply >/dev/null 2>&1 || true
		;;
	wifi)
		(sleep 1; wifi reload) >/dev/null 2>&1 &
		;;
	all)
		(rvpn_with_lock /bin/sh -c 'RVPN_CLEAR_HOLD=1 /etc/init.d/rvpn restart' >>"$RVPN_LOG" 2>&1) &
		;;
	reboot)
		(sleep 2; reboot) >/dev/null 2>&1 &
		;;
	esac
	printf '{"ok":1,"svc":"%s","msg":"restarted"}\n' "$(json_escape "$svc")"
}
