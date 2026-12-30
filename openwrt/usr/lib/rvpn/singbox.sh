#!/bin/sh
# Generate / run sing-box for hard-block VPN (FakeIP domains + CIDR).

. /usr/lib/rvpn/common.sh
# shellcheck source=/dev/null
[ -f /usr/lib/rvpn/bulk-wg.sh ] && . /usr/lib/rvpn/bulk-wg.sh

SB_BIN=/usr/bin/sing-box

# JSON string array from domain list (escaped, validated).
sb_build_json_array() {
	awk '
		function esc(s,   t) {
			t = s
			gsub(/\\/, "\\\\", t)
			gsub(/"/, "\\\"", t)
			return t
		}
		/^[[:space:]]*#/ { next }
		/^[[:space:]]*$/ { next }
		{
			gsub(/[[:space:]]/, "")
			if ($0 ~ /^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$/) {
				n++
				d[n] = $0
			}
		}
		END {
			printf "["
			for (i = 1; i <= n; i++) {
				if (i > 1) printf ","
				printf "\"%s\"", esc(d[i])
			}
			printf "]"
		}
	' "$1"
}

# JSON string array from IPv4 CIDR list only.
sb_build_cidr_json_array() {
	awk '
		/^[[:space:]]*#/ { next }
		/^[[:space:]]*$/ { next }
		{
			gsub(/[[:space:]]/, "")
			if ($0 ~ /^[0-9]{1,3}(\.[0-9]{1,3}){3}\/[0-9]{1,2}$/) {
				if (!seen[$0]++) {
					n++
					d[n] = $0
				}
			}
		}
		END {
			printf "["
			for (i = 1; i <= n; i++) {
				if (i > 1) printf ","
				printf "\"%s\"", d[i]
			}
			printf "]"
		}
	' "$1"
}

# CIDRs under a section header in vpn-cidr.txt (e.g. "Discord"). mode=only|except
sb_build_cidr_section_json() {
	file=$1
	sec=$2
	mode=$3
	[ -f "$file" ] || { echo '[]'; return 0; }
	awk -v sec="$sec" -v mode="$mode" '
		BEGIN { insec=0 }
		/^# --- / {
			insec = (index($0, sec) > 0) ? 1 : 0
			next
		}
		/^[[:space:]]*#/ { next }
		/^[[:space:]]*$/ { next }
		{
			gsub(/[[:space:]]/, "")
			if ($0 !~ /^[0-9]{1,3}(\.[0-9]{1,3}){3}\/[0-9]{1,2}$/) next
			keep = (mode == "only") ? insec : !insec
			if (keep && !seen[$0]++) { n++; d[n] = $0 }
		}
		END {
			printf "["
			for (i = 1; i <= n; i++) {
				if (i > 1) printf ","
				printf "\"%s\"", d[i]
			}
			printf "]"
		}
	' "$file"
}

sb_generate() {
	vpn=$(uci_get vpn_enabled)
	if [ "$vpn" != "1" ]; then
		rm -f "$RVPN_SB_JSON"
		return 0
	fi

	listen=$(uci_get dns_listen)
	[ -n "$listen" ] || listen=127.0.0.42
	tproxy=$(uci_get tproxy_port)
	[ -n "$tproxy" ] || tproxy=12345
	valid_port "$tproxy" || tproxy=12345
	redir_port=$((tproxy + 1))
	valid_port "$redir_port" || redir_port=$((tproxy + 1))
	mark=$(uci_get tproxy_mark)
	case "$mark" in
	0x*|0X*) mark=$(printf '%d' "$mark" 2>/dev/null) || mark=1 ;;
	''|*[!0-9]*) mark=1 ;;
	esac
	fake=$(uci_get fakeip_inet4_range)
	[ -n "$fake" ] || fake=198.18.0.0/15
	valid_ipv4_cidr "$fake" || fake=198.18.0.0/15
	# Dual pools inside nft-covered 198.18.0.0/15 (sing-box allows only ONE fakeip server):
	#  198.18.0.0/16 — VPN/YouTube FakeIP (sing-box) → early urltest
	#  198.19.0.0/24 — Patreon via dnsmasq address=/… → early role=patreon
	# Bybit is real DNS + direct (no 198.19.1 pool, no SOCKS).
	fake_fast=198.18.0.0/16
	fake_pat=198.19.0.0/24
	case "$fake" in
	198.18.0.0/15) ;;
	*)
		log "WARN: fakeip_inet4_range=$fake — dual pools need nft on 198.18.0.0/15"
		fake=198.18.0.0/15
		;;
	esac
	ut_url=$(uci_get urltest_url)
	[ -n "$ut_url" ] || ut_url=https://www.gstatic.com/generate_204
	ut_iv=$(uci_get urltest_interval)
	[ -n "$ut_iv" ] || ut_iv=3m
	case "$ut_iv" in
	*[!A-Za-z0-9.]*) ut_iv=3m ;;
	esac
	ut_tol=$(uci_get urltest_tolerance)
	[ -n "$ut_tol" ] || ut_tol=30
	case "$ut_tol" in
	''|*[!0-9]*) ut_tol=30 ;;
	esac
	# HY2 bandwidth hints (mbps). Default 0 = omit — wrong values hurt CC badly.
	# Legacy routers can still carry 40/40; only emit hints after explicit opt-in.
	hy2_bw_hints=$(uci_get hy2_use_bandwidth_hints)
	[ "$hy2_bw_hints" = "1" ] || hy2_bw_hints=0
	hy2_up=$(uci_get hy2_up_mbps)
	hy2_down=$(uci_get hy2_down_mbps)
	[ -n "$hy2_up" ] || hy2_up=0
	[ -n "$hy2_down" ] || hy2_down=0
	case "$hy2_up" in ''|*[!0-9]*) hy2_up=0 ;; esac
	case "$hy2_down" in ''|*[!0-9]*) hy2_down=0 ;; esac
	ll=$(uci_get log_level)
	case "$ll" in
	trace|debug|info|warn|error|fatal|panic) ;;
	*) ll=warn ;;
	esac

	clash_secret=$(ensure_clash_secret) || return 1
	clash_secret_j=$(json_escape "$clash_secret")
	ut_url_j=$(json_escape "$ut_url")
	listen_j=$(json_escape "$listen")
	fake_j=$(json_escape "$fake")
	fake_fast_j=$(json_escape "$fake_fast")
	fake_pat_j=$(json_escape "$fake_pat")
	ll_j=$(json_escape "$ll")
	ut_iv_j=$(json_escape "$ut_iv")

	merged=$(vpn_domains_merged_file)
	vpn_dom=$(sb_build_json_array "$merged")
	games_merged=$(games_domains_merged_file)
	games_dom=$(sb_build_json_array "$games_merged")
	patreon_file=$RVPN_RULES/patreon-domains.txt
	patreon_dom='[]'
	[ -f "$patreon_file" ] && patreon_dom=$(sb_build_json_array "$patreon_file")
	bybit_file=$RVPN_RULES/bybit-domains.txt
	bybit_dom='[]'
	[ -f "$bybit_file" ] && bybit_dom=$(sb_build_json_array "$bybit_file")
	cursor_file=$RVPN_RULES/cursor-domains.txt
	cursor_dom='[]'
	[ -f "$cursor_file" ] && cursor_dom=$(sb_build_json_array "$cursor_file")
	claude_file=$RVPN_RULES/claude-domains.txt
	claude_dom='[]'
	[ -f "$claude_file" ] && claude_dom=$(sb_build_json_array "$claude_file")
	youtube_file=$RVPN_RULES/youtube-domains.txt
	youtube_dom='[]'
	[ -f "$youtube_file" ] && youtube_dom=$(sb_build_json_array "$youtube_file")
	twitch_file=$RVPN_RULES/twitch-domains.txt
	twitch_dom='[]'
	[ -f "$twitch_file" ] && twitch_dom=$(sb_build_json_array "$twitch_file")
	discord_file=$RVPN_RULES/discord-domains.txt
	discord_dom='[]'
	[ -f "$discord_file" ] && discord_dom=$(sb_build_json_array "$discord_file")
	# Spotify stays in vpn-domains (FakeIP DNS). This list only pins the exit.
	spotify_file=$RVPN_RULES/spotify-domains.txt
	spotify_dom='[]'
	[ -f "$spotify_file" ] && spotify_dom=$(sb_build_json_array "$spotify_file")
	# YouTube site+API: WAN TCP/443 to Google frontends SYN-drops on this
	# PPPoE (same class as GGC). FakeIP → HY2 urltest; zapret cannot SYN.
	yt_dns_server=fakeip
	yt_dns_ttl=', "rewrite_ttl": 600'
	yt_out=rvpn-urltest
	yt_udp=', "udp_timeout": "5m"'
	discord_cidr='[]'
	vpn_cidr_other='[]'
	if [ -f "$RVPN_RULES/vpn-cidr.txt" ]; then
		discord_cidr=$(sb_build_cidr_section_json "$RVPN_RULES/vpn-cidr.txt" "Discord" only)
		vpn_cidr_other=$(sb_build_cidr_section_json "$RVPN_RULES/vpn-cidr.txt" "Discord" except)
	fi

	outbounds_tmp="$RVPN_RUN/outbounds.jsonl"
	tags_tmp="$RVPN_RUN/tags.txt"
	patreon_tag_file=$RVPN_RUN/patreon.tag
	bybit_tag_file=$RVPN_RUN/bybit.tag
	cursor_tag_file=$RVPN_RUN/cursor.tag
	hy2_tag_file=$RVPN_RUN/hy2.tag
	spotify_tag_file=$RVPN_RUN/spotify.tag
	: >"$outbounds_tmp"
	: >"$tags_tmp"
	: >"$patreon_tag_file"
	: >"$bybit_tag_file"
	: >"$cursor_tag_file"
	: >"$hy2_tag_file"
	: >"$spotify_tag_file"

	# One uci show — avoid hundreds of uci get per node field
	uci_show=$RVPN_RUN/uci-rvpn.show
	uci -q show rvpn >"$uci_show" 2>/dev/null || : >"$uci_show"
	sb_uci_get() {
		# $1=id $2=option → value (OpenWrt: rvpn.id.opt='val')
		v=$(sed -n "s/^rvpn\\.$1\\.$2='\\(.*\\)'$/\\1/p" "$uci_show" | head -1)
		[ -n "$v" ] && { printf '%s' "$v"; return 0; }
		sed -n "s/^rvpn\\.$1\\.$2=\\(.*\\)$/\\1/p" "$uci_show" | head -1
	}

	# Register outbound tag for urltest, or a dedicated role (not in HY2 urltest).
	# role=patreon: single Patreon exit — must not join urltest (CF 1005 on AEZA).
	# role=cursor: one or more TCP Reality exits → rvpn-cursor urltest (Discord/Cursor/Twitch).
	# role=spotify: Hong Kong exit for the family plan. Not in urltest.
	sb_register_tag() {
		_id=$1
		_tag=$2
		_role=$(sb_uci_get "$_id" role)
		_pri=$(sb_uci_get "$_id" priority)
		case "$_pri" in ''|*[!0-9]*) _pri=99 ;; esac
		if [ "$_role" = "patreon" ]; then
			if [ ! -s "$patreon_tag_file" ]; then
				printf '%s\n' "$_tag" >"$patreon_tag_file"
				log "patreon outbound: $_tag (not in urltest)"
			else
				log "WARN: ignore extra patreon node $_tag (already have $(cat "$patreon_tag_file"))"
			fi
			return 0
		fi
		if [ "$_role" = "bybit" ]; then
			if [ ! -s "$bybit_tag_file" ]; then
				printf '%s\n' "$_tag" >"$bybit_tag_file"
				log "bybit outbound: $_tag (not in urltest)"
			else
				log "WARN: ignore extra bybit node $_tag (already have $(cat "$bybit_tag_file"))"
			fi
			return 0
		fi
		if [ "$_role" = "cursor" ]; then
			printf '%s\n' "$_tag" >>"$cursor_tag_file"
			log "cursor pool member: $_tag"
			return 0
		fi
		if [ "$_role" = "spotify" ]; then
			if [ ! -s "$spotify_tag_file" ]; then
				printf '%s\n' "$_tag" >"$spotify_tag_file"
				log "spotify outbound: $_tag (not in urltest)"
			else
				log "WARN: ignore extra spotify node $_tag (already have $(cat "$spotify_tag_file"))"
			fi
			return 0
		fi
		# Own HY2 stays in urltest and is also the fixed Claude exit.
		if [ "$_tag" = "vps-fi-hy2" ] || [ "$_id" = "vps_hy2" ]; then
			printf '%s\n' "$_tag" >"$hy2_tag_file"
		fi
		printf '%02d\t%s\n' "$_pri" "$_tag" >>"$tags_tmp"
	}

	for id in $(sed -n 's/^rvpn\.\([^=]*\)=node$/\1/p' "$uci_show"); do
		en=$(sb_uci_get "$id" enabled)
		[ "$en" = "1" ] || continue
		type=$(sb_uci_get "$id" type)
		tag=$(sb_uci_get "$id" tag)
		[ -n "$tag" ] || tag="$id"
		server=$(sb_uci_get "$id" server)
		port=$(sb_uci_get "$id" port)
		valid_port "$port" || {
			log "ERROR: bad port for node $id"
			continue
		}
		tag_j=$(json_escape "$tag")
		server_j=$(json_escape "$server")
		case "$type" in
		hysteria2|hy2)
			pw=$(sb_uci_get "$id" password)
			sni=$(sb_uci_get "$id" sni)
			[ -n "$sni" ] || sni="$server"
			ins=$(sb_uci_get "$id" insecure)
			[ "$ins" = "1" ] && insecure=true || insecure=false
			pw_j=$(json_escape "$pw")
			sni_j=$(json_escape "$sni")
			bw=
			if [ "$hy2_bw_hints" = "1" ] && [ "$hy2_up" != "0" ] && [ "$hy2_down" != "0" ]; then
				bw=$(printf ',"up_mbps":%s,"down_mbps":%s' "$hy2_up" "$hy2_down")
			fi
			printf '{"type":"hysteria2","tag":"%s","server":"%s","server_port":%s,"password":"%s"%s,"tls":{"enabled":true,"server_name":"%s","insecure":%s},"connect_timeout":"5s"}\n' \
				"$tag_j" "$server_j" "$port" "$pw_j" "$bw" "$sni_j" "$insecure" >>"$outbounds_tmp"
			sb_register_tag "$id" "$tag"
			;;
		vless)
			uuid=$(sb_uci_get "$id" uuid)
			sni=$(sb_uci_get "$id" sni)
			[ -n "$sni" ] || sni="$server"
			pbk=$(sb_uci_get "$id" reality_public_key)
			sid=$(sb_uci_get "$id" reality_short_id)
			flow=$(sb_uci_get "$id" flow)
			fp=$(sb_uci_get "$id" fingerprint)
			ins=$(sb_uci_get "$id" insecure)
			[ "$ins" = "1" ] && insecure=true || insecure=false
			network=$(sb_uci_get "$id" network)
			[ -n "$network" ] || network=tcp
			path=$(sb_uci_get "$id" path)
			host=$(sb_uci_get "$id" host)
			# Heal fields scrambled by old tab-TSV import (ash collapsed empty password)
			case "$fp" in
			tcp|ws|grpc|http|h2|quic)
				network=$fp
				fp=
				;;
			esac
			case "$flow" in
			chrome|firefox|safari|ios|android|edge|360|qq|random)
				[ -n "$fp" ] || fp=$flow
				flow=
				;;
			esac
			case "$sid" in
			xtls-rprx-vision|xtls-rprx-vision-udp443)
				[ -n "$flow" ] || flow=$sid
				sid=
				;;
			esac
			# Reality public_key is ~43-char base64; short hex means corrupt import — skip
			if [ -n "$pbk" ] && [ "${#pbk}" -lt 20 ]; then
				log "WARN: skip node $id — corrupt reality key (re-fetch subscription)"
				continue
			fi
			case "$fp" in
			chrome|firefox|safari|ios|android|edge|360|qq|random|"") ;;
			*)
				log "WARN: node $id bad fingerprint '$fp' → chrome"
				fp=chrome
				;;
			esac
			[ -n "$fp" ] || fp=chrome
			uuid_j=$(json_escape "$uuid")
			sni_j=$(json_escape "$sni")
			fp_j=$(json_escape "$fp")
			tls_extra=
			flow_json=
			transport_json=
			if [ -n "$pbk" ]; then
				pbk_j=$(json_escape "$pbk")
				sid_j=$(json_escape "$sid")
				tls_extra=$(printf ',"reality":{"enabled":true,"public_key":"%s","short_id":"%s"}' "$pbk_j" "$sid_j")
				[ -n "$flow" ] || flow=xtls-rprx-vision
			fi
			[ -n "$flow" ] && flow_json=$(printf ',"flow":"%s"' "$(json_escape "$flow")")
			case "$network" in
			ws)
				path_j=$(json_escape "${path:-/}")
				if [ -n "$host" ]; then
					host_j=$(json_escape "$host")
					transport_json=$(printf ',"transport":{"type":"ws","path":"%s","headers":{"Host":"%s"}}' "$path_j" "$host_j")
				else
					transport_json=$(printf ',"transport":{"type":"ws","path":"%s"}' "$path_j")
				fi
				;;
			grpc)
				svc=$(json_escape "${path:-}")
				transport_json=$(printf ',"transport":{"type":"grpc","service_name":"%s"}' "$svc")
				;;
			esac
			printf '{"type":"vless","tag":"%s","server":"%s","server_port":%s,"uuid":"%s","packet_encoding":"xudp","tls":{"enabled":true,"server_name":"%s","insecure":%s,"utls":{"enabled":true,"fingerprint":"%s"}%s}%s%s,"connect_timeout":"5s"}\n' \
				"$tag_j" "$server_j" "$port" "$uuid_j" "$sni_j" "$insecure" "$fp_j" "$tls_extra" "$flow_json" "$transport_json" >>"$outbounds_tmp"
			sb_register_tag "$id" "$tag"
			;;
		trojan)
			pw=$(sb_uci_get "$id" password)
			sni=$(sb_uci_get "$id" sni)
			[ -n "$sni" ] || sni="$server"
			fp=$(sb_uci_get "$id" fingerprint)
			network=$(sb_uci_get "$id" network)
			[ -n "$network" ] || network=tcp
			path=$(sb_uci_get "$id" path)
			host=$(sb_uci_get "$id" host)
			case "$fp" in
			tcp|ws|grpc|http|h2|quic)
				network=$fp
				fp=
				;;
			esac
			case "$fp" in
			chrome|firefox|safari|ios|android|edge|360|qq|random|"") ;;
			*) fp=chrome ;;
			esac
			[ -n "$fp" ] || fp=chrome
			pw_j=$(json_escape "$pw")
			sni_j=$(json_escape "$sni")
			fp_j=$(json_escape "$fp")
			transport_json=
			case "$network" in
			ws)
				path_j=$(json_escape "${path:-/}")
				if [ -n "$host" ]; then
					host_j=$(json_escape "$host")
					transport_json=$(printf ',"transport":{"type":"ws","path":"%s","headers":{"Host":"%s"}}' "$path_j" "$host_j")
				else
					transport_json=$(printf ',"transport":{"type":"ws","path":"%s"}' "$path_j")
				fi
				;;
			grpc)
				svc=$(json_escape "${path:-}")
				transport_json=$(printf ',"transport":{"type":"grpc","service_name":"%s"}' "$svc")
				;;
			esac
			printf '{"type":"trojan","tag":"%s","server":"%s","server_port":%s,"password":"%s","tls":{"enabled":true,"server_name":"%s","utls":{"enabled":true,"fingerprint":"%s"}}%s,"connect_timeout":"5s"}\n' \
				"$tag_j" "$server_j" "$port" "$pw_j" "$sni_j" "$fp_j" "$transport_json" >>"$outbounds_tmp"
			sb_register_tag "$id" "$tag"
			;;
		ss|shadowsocks)
			pw=$(sb_uci_get "$id" password)
			method=$(sb_uci_get "$id" method)
			[ -n "$method" ] || method=aes-128-gcm
			pw_j=$(json_escape "$pw")
			method_j=$(json_escape "$method")
			printf '{"type":"shadowsocks","tag":"%s","server":"%s","server_port":%s,"method":"%s","password":"%s","connect_timeout":"5s"}\n' \
				"$tag_j" "$server_j" "$port" "$method_j" "$pw_j" >>"$outbounds_tmp"
			sb_register_tag "$id" "$tag"
			;;
		socks|socks5|http)
			user=$(sb_uci_get "$id" username)
			pw=$(sb_uci_get "$id" password)
			user_j=$(json_escape "$user")
			pw_j=$(json_escape "$pw")
			auth=
			[ -n "$user" ] && auth=$(printf ',"username":"%s","password":"%s"' "$user_j" "$pw_j")
			# Optional chain: WAN-blocked SOCKS → own HY2, then Georgia proxy (Bybit only).
			detour=$(sb_uci_get "$id" detour)
			detour_json=
			[ -n "$detour" ] && detour_json=$(printf ',"detour":"%s"' "$(json_escape "$detour")")
			if [ "$type" = "http" ]; then
				printf '{"type":"http","tag":"%s","server":"%s","server_port":%s%s%s,"connect_timeout":"8s"}\n' \
					"$tag_j" "$server_j" "$port" "$auth" "$detour_json" >>"$outbounds_tmp"
			else
				printf '{"type":"socks","tag":"%s","server":"%s","server_port":%s,"version":"5"%s%s,"network":"tcp","connect_timeout":"8s"}\n' \
					"$tag_j" "$server_j" "$port" "$auth" "$detour_json" >>"$outbounds_tmp"
			fi
			sb_register_tag "$id" "$tag"
			;;
		*)
			log "WARN: skip unsupported node type '$type' ($id)"
			;;
		esac
	done

	if [ ! -s "$tags_tmp" ]; then
		log "ERROR: no enabled VPN nodes for urltest"
		return 1
	fi

	patreon_tag=
	[ -s "$patreon_tag_file" ] && patreon_tag=$(head -1 "$patreon_tag_file")
	# Fail-closed: never send Patreon pool to urltest/AEZA (CF 1005).
	if [ -n "$patreon_tag" ]; then
		patreon_out=$patreon_tag
	else
		log "WARN: no role=patreon node — Patreon → direct (not urltest)"
		patreon_out=direct
	fi
	patreon_out_j=$(json_escape "$patreon_out")
	# Bybit stays off SOCKS and off urltest: real IPs, direct WAN.
	bybit_out=direct
	log "bybit outbound: direct"
	bybit_out_j=$(json_escape "$bybit_out")
	spotify_tag=
	[ -s "$spotify_tag_file" ] && spotify_tag=$(head -1 "$spotify_tag_file")
	if [ -n "$spotify_tag" ]; then
		spotify_out=$spotify_tag
		log "spotify outbound: $spotify_out"
	else
		log "WARN: no role=spotify node — Spotify → urltest"
		spotify_out=rvpn-urltest
	fi
	spotify_out_j=$(json_escape "$spotify_out")
	# Cursor / Discord / Twitch share Reality TCP: Rostelecom drops HY2 UDP
	# (Cursor WS + Discord RTC). Multiple role=cursor → urltest rvpn-cursor.
	cursor_n=0
	if [ -s "$cursor_tag_file" ]; then
		cursor_n=$(wc -l <"$cursor_tag_file" 2>/dev/null | tr -d ' \n')
	fi
	case "$cursor_n" in ''|*[!0-9]*) cursor_n=0 ;; esac
	cursor_urltest_json=
	discord_sticky=
	[ -s "$cursor_tag_file" ] && discord_sticky=$(head -1 "$cursor_tag_file")
	if [ "$cursor_n" -gt 1 ]; then
		c_out='['
		csep=
		while IFS= read -r ct; do
			[ -n "$ct" ] || continue
			ctj=$(json_escape "$ct")
			c_out="$c_out$csep\"$ctj\""
			csep=,
		done <"$cursor_tag_file"
		c_out="$c_out]"
		# Keep the pool for health/backup visibility, but do not route live Cursor
		# HTTP/2 streams through urltest: a node switch causes endless Reconnecting.
		cursor_urltest_json=$(printf '{"type":"urltest","tag":"rvpn-cursor","outbounds":%s,"url":"https://api2.cursor.sh/","interval":"2m","tolerance":50,"idle_timeout":"30m","interrupt_exist_connections":false}' "$c_out")
		cursor_out=$discord_sticky
		log "cursor pool urltest: $cursor_n exits; discord sticky=$discord_sticky"
	elif [ "$cursor_n" -eq 1 ]; then
		cursor_out=$discord_sticky
		log "cursor/discord outbound: $cursor_out (single Reality)"
	else
		log "WARN: no role=cursor node — Cursor/Discord → urltest"
		cursor_out=rvpn-urltest
		discord_sticky=
	fi
	cursor_out_j=$(json_escape "$cursor_out")
	hy2_tag=
	[ -s "$hy2_tag_file" ] && hy2_tag=$(head -1 "$hy2_tag_file")
	if [ -n "$hy2_tag" ]; then
		claude_out=$hy2_tag
		log "claude outbound: $claude_out (own HY2, stable IP)"
	else
		log "WARN: own HY2 missing — Claude → urltest"
		claude_out=rvpn-urltest
	fi
	claude_out_j=$(json_escape "$claude_out")
	# Discord chat+RTC: always sticky single Reality (urltest breaks UDP voice).
	if [ -n "$discord_sticky" ]; then
		discord_out=$discord_sticky
	else
		discord_out=$cursor_out
	fi
	discord_out_j=$(json_escape "$discord_out")
	# Twitch HLS: pin sticky Reality (same class of bug as Discord UDP).
	twitch_out=$discord_out
	twitch_out_j=$discord_out_j

	obs='['
	sep=
	while IFS= read -r line; do
		[ -n "$line" ] || continue
		obs="$obs$sep$line"
		sep=,
	done <"$outbounds_tmp"

	ut_sorted=$RVPN_RUN/tags.sorted
	sort -t "$(printf '\t')" -k1,1n -k2,2 "$tags_tmp" >"$ut_sorted" 2>/dev/null || cp "$tags_tmp" "$ut_sorted"
	ut_out='['
	sep=
	while IFS="$(printf '\t')" read -r _pri t; do
		[ -n "$t" ] || continue
		tj=$(json_escape "$t")
		ut_out="$ut_out$sep\"$tj\""
		sep=,
	done <"$ut_sorted"
	ut_out="$ut_out]"

	# interrupt_exist_connections=false: keep YT/TG streams on node switch.
	obs="$obs,{\"type\":\"urltest\",\"tag\":\"rvpn-urltest\",\"outbounds\":$ut_out,\"url\":\"$ut_url_j\",\"interval\":\"$ut_iv_j\",\"tolerance\":$ut_tol,\"idle_timeout\":\"30m\",\"interrupt_exist_connections\":false}"
	if [ -n "$cursor_urltest_json" ]; then
		obs="$obs,$cursor_urltest_json"
	fi
	# routing_mark 0: do not inherit default_mark 0x1 (tproxy table 100 loop).
	obs="$obs,{\"type\":\"direct\",\"tag\":\"direct\",\"routing_mark\":0}"
	obs="$obs]"

	# Persist FakeIP across reboot (/tmp is wiped; stale client FakeIPs → missing fakeip record).
	mkdir -p /opt/rvpn 2>/dev/null || true
	if [ -f /tmp/rvpn/cache.db ] && [ ! -f /opt/rvpn/cache.db ]; then
		cp -a /tmp/rvpn/cache.db /opt/rvpn/cache.db 2>/dev/null || true
	fi

	if [ "$vpn_cidr_other" != "[]" ] && [ -n "$vpn_cidr_other" ]; then
		inner=$(echo "$vpn_cidr_other" | sed 's/^\[//;s/\]$//')
		# Early: TG/Meta/X CIDR only. Discord CIDR → Reality (below). FakeIP waits for sniff.
		early_ip_rule="{\"ip_cidr\": [$inner], \"outbound\": \"rvpn-urltest\", \"udp_timeout\": \"5m\"},"
	else
		early_ip_rule=""
	fi
	discord_ip_rule=""
	if [ "$discord_cidr" != "[]" ] && [ -n "$discord_cidr" ]; then
		dinner=$(echo "$discord_cidr" | sed 's/^\[//;s/\]$//')
		discord_ip_rule="{\"ip_cidr\": [$dinner], \"outbound\": \"$discord_out_j\", \"udp_timeout\": \"5m\"},"
	fi
	# Discord voice: media IP from voice WS (Cloudflare), no DNS/SNI — UDP ports only.
	# Stick to a single Reality (not urltest): switching mid-call → "route not established".
	discord_voice_rule="{\"network\": \"udp\", \"port_range\": [\"$DISCORD_VOICE_UDP_SB_A\"], \"outbound\": \"$discord_out_j\", \"udp_timeout\": \"5m\"},{\"network\": \"udp\", \"port_range\": [\"$DISCORD_VOICE_UDP_SB_B\"], \"outbound\": \"$discord_out_j\", \"udp_timeout\": \"5m\"},"
	# Photon PUN: Name Server hands a raw Game Server IP (G-Core/CF), no SNI.
	# ClientTimeout if that UDP stays on WAN. Route via HY2 — keep Cursor Reality
	# free of game UDP (shared VLESS+xudp was killing HTTP/2 agent streams).
	photon_udp_rule="{\"network\": \"udp\", \"port_range\": [\"$PHOTON_UDP_SB\"], \"outbound\": \"rvpn-urltest\", \"udp_timeout\": \"5m\"},"
	# Viber voice/media: directory returns a raw IP, so the domain rule never matches.
	# HY2 urltest, not Cursor Reality — extra UDP on that VLESS mux kills Cursor HTTP/2.
	viber_port_rule="{\"network\": \"udp\", \"port\": [4244, 5242, 5243, 7985, 9785], \"outbound\": \"rvpn-urltest\", \"udp_timeout\": \"5m\"},{\"network\": \"tcp\", \"port\": [4244, 5242, 5243, 7985], \"outbound\": \"rvpn-urltest\"},"
	# Patreon pool from dnsmasq — early to dedicated node (no second fakeip server).
	patreon_ip_rule="{\"ip_cidr\": [\"$fake_pat_j\"], \"outbound\": \"$patreon_out_j\", \"udp_timeout\": \"5m\"},"
	# Sniff-miss FakeIP still goes to urltest, never to the Cursor Reality mux.
	# Discord/Twitch domain rules above already pin their own outbound.
	fakeip_fallback_rule="{\"ip_cidr\": [\"$fake_fast_j\"], \"outbound\": \"rvpn-urltest\", \"udp_timeout\": \"5m\"},"

	lan_ip=$(uci -q get network.lan.ipaddr 2>/dev/null | cut -d/ -f1 | awk '{print $1}')
	lan_socks_in=""
	lan_socks_rule=""
	case "$lan_ip" in
	[0-9]*.[0-9]*.[0-9]*.[0-9]*)
		lan_ip_j=$(json_escape "$lan_ip")
		lan_socks_in=",
    {
      \"type\": \"mixed\",
      \"tag\": \"lan-socks-in\",
      \"listen\": \"$lan_ip_j\",
      \"listen_port\": 10809
    }"
		lan_socks_rule='{"inbound": ["lan-socks-in"], "outbound": "rvpn-urltest", "udp_timeout": "5m"},'
		;;
	esac

	umask 077
	cat >"$RVPN_SB_JSON" <<EOF
{
  "log": {"level": "$ll_j", "timestamp": true},
  "experimental": {
    "clash_api": {
      "external_controller": "127.0.0.1:9090",
      "secret": "$clash_secret_j",
      "access_control_allow_origin": ["http://127.0.0.1", "http://192.168.1.1:81"],
      "access_control_allow_private_network": true
    },
    "cache_file": {
      "enabled": true,
      "path": "/opt/rvpn/cache.db",
      "store_fakeip": true,
      "store_rdrc": true
    }
  },
  "dns": {
    "servers": [
      {"tag": "yandex", "type": "udp", "server": "77.88.8.8"},
      {"tag": "local", "type": "udp", "server": "8.8.8.8"},
      {"tag": "fakeip", "type": "fakeip", "inet4_range": "$fake_fast_j"}
    ],
    "rules": [
      {"domain_suffix": $discord_dom, "query_type": ["HTTPS", "SVCB"], "action": "reject"},
      {"domain_suffix": $discord_dom, "query_type": ["A", "AAAA"], "server": "fakeip", "rewrite_ttl": 600},
      {"domain_suffix": $patreon_dom, "query_type": ["HTTPS", "SVCB"], "action": "reject"},
      {"domain_suffix": $youtube_dom, "query_type": ["HTTPS", "SVCB"], "action": "reject"},
      {"domain_suffix": $youtube_dom, "query_type": ["A", "AAAA"], "server": "$yt_dns_server"$yt_dns_ttl},
      {"domain_suffix": $games_dom, "server": "yandex"},
      {"domain_suffix": $vpn_dom, "query_type": ["HTTPS", "SVCB"], "action": "reject"},
      {"domain_suffix": $vpn_dom, "query_type": ["A", "AAAA"], "server": "fakeip", "rewrite_ttl": 600}
    ],
    "final": "local",
    "independent_cache": false,
    "cache_capacity": 4096,
    "strategy": "ipv4_only"
  },
  "inbounds": [
    {
      "type": "tproxy",
      "tag": "tproxy-in",
      "listen": "0.0.0.0",
      "listen_port": $tproxy
    },
    {
      "type": "redirect",
      "tag": "redirect-in",
      "listen": "0.0.0.0",
      "listen_port": $redir_port
    },
    {
      "type": "mixed",
      "tag": "mixed-in",
      "listen": "127.0.0.1",
      "listen_port": 10808
    },
    {
      "type": "direct",
      "tag": "dns-in",
      "listen": "$listen_j",
      "listen_port": 53
    }$lan_socks_in
  ],
  "outbounds": $obs,
  "route": {
    "default_mark": $mark,
    "default_domain_resolver": "local",
    "rules": [
      {"inbound": ["dns-in"], "action": "hijack-dns"},
      $lan_socks_rule
      $early_ip_rule
      $discord_ip_rule
      $discord_voice_rule
      $photon_udp_rule
      $viber_port_rule
      {"action": "sniff", "sniffer": ["http", "tls", "quic", "dns"], "timeout": "300ms"},
      {"protocol": "dns", "action": "hijack-dns"},
      {"domain_suffix": $patreon_dom, "outbound": "$patreon_out_j", "udp_timeout": "5m"},
      $patreon_ip_rule
      {"domain_suffix": $bybit_dom, "outbound": "$bybit_out_j"},
      {"domain_suffix": $claude_dom, "outbound": "$claude_out_j", "udp_timeout": "5m"},
      {"domain_suffix": $cursor_dom, "outbound": "$cursor_out_j", "udp_timeout": "5m"},
      {"domain_suffix": $twitch_dom, "outbound": "$twitch_out_j", "udp_timeout": "5m"},
      {"domain_suffix": $discord_dom, "outbound": "$discord_out_j", "udp_timeout": "5m"},
      {"domain_suffix": $youtube_dom, "outbound": "$yt_out"$yt_udp},
      {"domain_suffix": ["copilot.microsoft.com"], "outbound": "rvpn-urltest", "udp_timeout": "5m"},
      {"domain_suffix": $games_dom, "outbound": "direct"},
      {"domain_suffix": $spotify_dom, "outbound": "$spotify_out_j", "udp_timeout": "5m"},
      {"domain_suffix": ["v9.tiktokcdn.com", "v9.tiktokcdn-eu.com", "v9.tiktokcdn-us.com", "ecdnx.com"], "outbound": "$patreon_out_j", "udp_timeout": "5m"},
      {"domain_suffix": $vpn_dom, "outbound": "rvpn-urltest", "udp_timeout": "5m"},
      $fakeip_fallback_rule
      {"ip_is_private": true, "outbound": "direct"}
    ],
    "final": "direct",
    "auto_detect_interface": true
  }
}
EOF
	chmod 600 "$RVPN_SB_JSON" 2>/dev/null || true

	if ! "$SB_BIN" check -c "$RVPN_SB_JSON" >/tmp/rvpn/sb-check.log 2>&1; then
		log "ERROR: sing-box check failed"
		cat /tmp/rvpn/sb-check.log >>"$RVPN_LOG"
		return 1
	fi
	log "sing-box config OK"
	return 0
}

# Background: force Clash delay probe so urltest picks a live peer before first TG/YT.
# Priority-sorted cold start alone can stick on a dead HY2 until the first interval.
sb_urltest_warmup() {
	(
		exec 8>&- 9>&- 1000>&-
		api=127.0.0.1:9090
		sec=$(uci_get clash_secret)
		[ -n "$sec" ] || return 0
		url=$(uci_get urltest_url)
		[ -n "$url" ] || url=https://www.gstatic.com/generate_204
		enc=$(printf '%s' "$url" | sed 's/:/%3A/g;s/\//%2F/g;s/?/%3F/g;s/&/%26/g;s/=/%3D/g')
		i=0
		while [ "$i" -lt 10 ]; do
			sb_alive || {
				sleep 1
				i=$((i + 1))
				continue
			}
			code=$(curl -sS -o /dev/null -w '%{http_code}' -m 12 \
				-H "Authorization: Bearer $sec" \
				"http://${api}/proxies/rvpn-urltest/delay?url=${enc}&timeout=5000" 2>/dev/null) || code=0
			case "$code" in
			200)
				log "urltest warmup ok"
				exit 0
				;;
			esac
			sleep 1
			i=$((i + 1))
		done
	) &
}

sb_wait_alive() {
	# First check ~1s (was fixed sleep 2) — cold-start feels snappier when sing-box is quick.
	i=0
	while [ "$i" -lt 8 ]; do
		sleep 1
		if sb_alive; then
			return 0
		fi
		i=$((i + 1))
	done
	return 1
}

# Best-effort clear of FakeIP mappings (needed when a host leaves VPN→DIRECT).
sb_fakeip_flush() {
	command -v curl >/dev/null 2>&1 || return 0
	sb_alive || return 0
	api=$(uci_get clash_api)
	[ -n "$api" ] || api=127.0.0.1:9090
	sec=$(uci_get clash_secret)
	[ -n "$sec" ] || return 0
	code=$(curl -sS -o /tmp/rvpn/fakeip-flush.log -w '%{http_code}' \
		--connect-timeout 2 --max-time 4 \
		-X POST \
		-H "Authorization: Bearer $sec" \
		"http://${api}/cache/fakeip/flush" 2>/dev/null) || code=0
	case "$code" in
	200|204) log "FakeIP cache flushed ($code)" ;;
	*) ;;
	esac
	return 0
}

# Clash API PUT /configs returns 204 but sing-box never re-reads route rules.
# SIGHUP (sing-box >= 1.10) re-checks the file and restarts the box in-process:
# same pid, connections reset for ~1s. Older builds may exit on HUP → cold path.
sb_hot_reload() {
	sb_alive || return 1
	[ -f "$RVPN_SB_JSON" ] || return 1
	command -v curl >/dev/null 2>&1 || return 1
	ver=$("$SB_BIN" version 2>/dev/null | sed -n '1s/.*version \([0-9]*\)\.\([0-9]*\).*/\1 \2/p')
	set -- $ver
	[ -n "$1" ] && [ -n "$2" ] || return 1
	[ "$1" -gt 1 ] || [ "$2" -ge 10 ] || return 1
	pid=$(cat "$RVPN_RUN/sing-box.pid" 2>/dev/null)
	kill -0 "$pid" 2>/dev/null || pid=$(sb_pids | awk '{print $1}')
	[ -n "$pid" ] || return 1
	api=$(uci_get clash_api)
	[ -n "$api" ] || api=127.0.0.1:9090
	sec=$(uci_get clash_secret)
	kill -HUP "$pid" 2>/dev/null || return 1
	i=0
	while [ "$i" -lt 10 ]; do
		sleep 1
		kill -0 "$pid" 2>/dev/null || return 1
		code=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 1 --max-time 2 \
			-H "Authorization: Bearer $sec" "http://${api}/version" 2>/dev/null) || code=0
		if [ "$code" = "200" ]; then
			log "sing-box hot reload (SIGHUP, pid $pid)"
			return 0
		fi
		i=$((i + 1))
	done
	return 1
}

sb_start() {
	vpn=$(uci_get vpn_enabled)
	[ "$vpn" = "1" ] || return 0
	sb_generate || return 1
	sb_kill_ours
	# Close service/reload locks inside a wrapper before exec. This is more
	# reliable than a redirection on a background command in BusyBox ash.
	GOGC=200 GOMEMLIMIT=80MiB /bin/sh -c 'exec 8>&- 1000>&- 7>&-; exec "$1" run -c "$2"' \
		sh "$SB_BIN" "$RVPN_SB_JSON" >/tmp/rvpn/sing-box.log 2>&1 &
	echo $! >"$RVPN_RUN/sing-box.pid"
	chmod 600 "$RVPN_RUN/sing-box.pid" 2>/dev/null || true
	if ! sb_wait_alive; then
		log "ERROR: sing-box failed to start"
		tail -40 /tmp/rvpn/sing-box.log >>"$RVPN_LOG"
		return 1
	fi
	sb_urltest_warmup
	log "sing-box started"
	return 0
}

sb_stop() {
	sb_kill_ours
	rm -f "$RVPN_RUN/sing-box.pid"
	log "sing-box stopped"
}

# Reload FakeIP domain lists. Exclusive flock + timestamp lock for watchdog.
# Timestamp lock: watchdog clears if older than 180s (crash leftover).
sb_reload_domains() {
	vpn=$(uci_get vpn_enabled)
	[ "$vpn" = "1" ] || {
		log "vpn disabled — domain list saved, enable VPN to apply"
		return 0
	}
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/dns.sh
	# shellcheck source=/dev/null
	. /usr/lib/rvpn/nft.sh

	mkdir -p "$RVPN_RUN"
	if command -v flock >/dev/null 2>&1; then
		(
			i=0
			while ! flock -n 8; do
				i=$((i + 1))
				[ "$i" -gt 60 ] && {
					log "sb_reload_domains: flock timeout"
					exit 1
				}
				sleep 1
			done
			date +%s >"$RVPN_SB_RELOAD_LOCK" 2>/dev/null || echo 1 >"$RVPN_SB_RELOAD_LOCK"
			# The supervisor keeps FD 8 while the worker and descendants do not.
			( sb_reload_domains_inner ) 8>&-
			rc=$?
			rm -f "$RVPN_SB_RELOAD_LOCK"
			exit "$rc"
		) 8>"$RVPN_SB_RELOAD_FLOCK"
		return $?
	fi
	date +%s >"$RVPN_SB_RELOAD_LOCK" 2>/dev/null || echo 1 >"$RVPN_SB_RELOAD_LOCK"
	sb_reload_domains_inner
	rc=$?
	rm -f "$RVPN_SB_RELOAD_LOCK"
	return "$rc"
}

sb_reload_domains_inner() {
	sb_generate || return 1
	hot=0
	if sb_hot_reload; then
		hot=1
	else
		sb_kill_ours
		# This function runs under flock on FD 8 and may be called by rc.common,
		# which locks FD 1000. Close all lock FDs inside the child before exec.
		GOGC=200 GOMEMLIMIT=80MiB /bin/sh -c 'exec 8>&- 1000>&- 7>&-; exec "$1" run -c "$2"' \
			sh "$SB_BIN" "$RVPN_SB_JSON" >/tmp/rvpn/sing-box.log 2>&1 &
		echo $! >"$RVPN_RUN/sing-box.pid"
		chmod 600 "$RVPN_RUN/sing-box.pid" "$RVPN_SB_JSON" 2>/dev/null || true
		if ! sb_wait_alive; then
			log "ERROR: sing-box reload failed"
			rm -f "$RVPN_RUN/sing-box.pid"
			nft_flush_vpn
			dns_heal_orphan 2>/dev/null || true
			return 1
		fi
		sb_urltest_warmup
	fi
	# Domains moved VPN→DIRECT keep stale FakeIP in cache.db until flushed.
	# Node-only failover sets RVPN_SKIP_FAKEIP_FLUSH=1 to avoid dropping FakeIP.
	if [ "${RVPN_SKIP_FAKEIP_FLUSH:-0}" != "1" ]; then
		# Right after SIGHUP cache.db is still reopening (nil bbolt → handler panic).
		[ "$hot" = "1" ] && sleep 2
		sb_fakeip_flush
		dns_flush_cache
	fi
	# Reconcile only when fail-open left DNS/nft wrong
	dns_apply
	[ -f /usr/lib/rvpn/fast.sh ] && . /usr/lib/rvpn/fast.sh && fast_reload
	nft_apply_vpn || log "WARN: nft vpn re-apply failed after domain reload"
	if [ "$hot" = "1" ]; then
		log "sing-box reloaded (domains, hot — same pid)"
	else
		log "sing-box reloaded (domains)"
	fi
	return 0
}
