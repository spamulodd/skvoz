#!/bin/sh
# Generate / run sing-box for hard-block VPN (FakeIP domains + CIDR).

. /usr/lib/rvpn/common.sh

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
				n++
				d[n] = $0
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
	fake=$(uci_get fakeip_inet4_range)
	[ -n "$fake" ] || fake=198.18.0.0/15
	valid_ipv4_cidr "$fake" || fake=198.18.0.0/15
	# Dual pools inside nft-covered 198.18.0.0/15 (sing-box allows only ONE fakeip server):
	#  198.18.0.0/16 — VPN/YouTube FakeIP (sing-box) → early urltest
	#  198.19.0.0/16 — Patreon via dnsmasq address=/… → early role=patreon
	fake_fast=198.18.0.0/16
	fake_pat=198.19.0.0/16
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
	[ -n "$ut_iv" ] || ut_iv=1m
	case "$ut_iv" in
	*[!A-Za-z0-9.]*) ut_iv=1m ;;
	esac
	ut_tol=$(uci_get urltest_tolerance)
	[ -n "$ut_tol" ] || ut_tol=30
	case "$ut_tol" in
	''|*[!0-9]*) ut_tol=30 ;;
	esac
	# HY2 bandwidth hints (mbps). Default 0 = omit — wrong values hurt CC badly.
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
	cursor_file=$RVPN_RULES/cursor-domains.txt
	cursor_dom='[]'
	[ -f "$cursor_file" ] && cursor_dom=$(sb_build_json_array "$cursor_file")
	vpn_cidr='[]'
	[ -f "$RVPN_RULES/vpn-cidr.txt" ] && vpn_cidr=$(sb_build_cidr_json_array "$RVPN_RULES/vpn-cidr.txt")

	outbounds_tmp="$RVPN_RUN/outbounds.jsonl"
	tags_tmp="$RVPN_RUN/tags.txt"
	patreon_tag_file=$RVPN_RUN/patreon.tag
	cursor_tag_file=$RVPN_RUN/cursor.tag
	: >"$outbounds_tmp"
	: >"$tags_tmp"
	: >"$patreon_tag_file"
	: >"$cursor_tag_file"

	# One uci show — avoid hundreds of uci get per node field
	uci_show=$RVPN_RUN/uci-rvpn.show
	uci -q show rvpn >"$uci_show" 2>/dev/null || : >"$uci_show"
	sb_uci_get() {
		# $1=id $2=option → value (OpenWrt: rvpn.id.opt='val')
		v=$(sed -n "s/^rvpn\\.$1\\.$2='\\(.*\\)'$/\\1/p" "$uci_show" | head -1)
		[ -n "$v" ] && { printf '%s' "$v"; return 0; }
		sed -n "s/^rvpn\\.$1\\.$2=\\(.*\\)$/\\1/p" "$uci_show" | head -1
	}

	# Register outbound tag for urltest, or a dedicated role (not in urltest).
	# role=patreon: Patreon 198.19 only — must not join urltest (CF 1005 on AEZA).
	# role=cursor: TCP Reality for Cursor WS — HY2 UDP on Rostelecom drops reconnects.
	sb_register_tag() {
		_id=$1
		_tag=$2
		_role=$(sb_uci_get "$_id" role)
		_pri=$(sb_uci_get "$_id" priority)
		case "$_pri" in ''|*[!0-9]*) _pri=99 ;; esac
		if [ "$_role" = "patreon" ] || [ "$_role" = "cursor" ]; then
			_tf=$patreon_tag_file
			[ "$_role" = "cursor" ] && _tf=$cursor_tag_file
			if [ ! -s "$_tf" ]; then
				printf '%s\n' "$_tag" >"$_tf"
				log "$_role outbound: $_tag (not in urltest)"
			else
				log "WARN: ignore extra $_role node $_tag (already have $(cat "$_tf"))"
			fi
			return 0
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
			if [ "$hy2_up" != "0" ] && [ "$hy2_down" != "0" ]; then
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
			printf '{"type":"vless","tag":"%s","server":"%s","server_port":%s,"uuid":"%s","packet_encoding":"xudp","tls":{"enabled":true,"server_name":"%s","utls":{"enabled":true,"fingerprint":"%s"}%s}%s%s,"connect_timeout":"5s"}\n' \
				"$tag_j" "$server_j" "$port" "$uuid_j" "$sni_j" "$fp_j" "$tls_extra" "$flow_json" "$transport_json" >>"$outbounds_tmp"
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
	cursor_tag=
	[ -s "$cursor_tag_file" ] && cursor_tag=$(head -1 "$cursor_tag_file")
	# Cursor WS needs TCP; if no dedicated node, stay on urltest (still VPN).
	if [ -n "$cursor_tag" ]; then
		cursor_out=$cursor_tag
	else
		log "WARN: no role=cursor node — Cursor → urltest"
		cursor_out=rvpn-urltest
	fi
	cursor_out_j=$(json_escape "$cursor_out")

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
	obs="$obs,{\"type\":\"direct\",\"tag\":\"direct\"}"
	obs="$obs]"

	if [ "$vpn_cidr" != "[]" ] && [ -n "$vpn_cidr" ]; then
		inner=$(echo "$vpn_cidr" | sed 's/^\[//;s/\]$//')
		# Early: real vpn_cidr only (TG media). FakeIP 198.18 waits for sniff so
		# Cursor can pin TCP Reality — early /16 forced all WS onto HY2 UDP.
		early_ip_rule="{\"ip_cidr\": [$inner], \"outbound\": \"rvpn-urltest\", \"udp_timeout\": \"5m\"},"
	else
		early_ip_rule=""
	fi
	# Patreon pool from dnsmasq — early to dedicated node (no second fakeip server).
	patreon_ip_rule="{\"ip_cidr\": [\"$fake_pat_j\"], \"outbound\": \"$patreon_out_j\", \"udp_timeout\": \"5m\"},"
	# After domain rules: sniff-miss FakeIP still VPN, not blackhole.
	fakeip_fallback_rule="{\"ip_cidr\": [\"$fake_fast_j\"], \"outbound\": \"rvpn-urltest\", \"udp_timeout\": \"5m\"},"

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
      "path": "/tmp/rvpn/cache.db",
      "store_fakeip": true,
      "store_rdrc": true
    }
  },
  "dns": {
    "servers": [
      {"tag": "yandex", "type": "udp", "server": "77.88.8.8"},
      {"tag": "local", "type": "https", "server": "8.8.8.8", "path": "/dns-query"},
      {"tag": "via-vpn", "type": "udp", "server": "8.8.8.8", "detour": "rvpn-urltest"},
      {"tag": "fakeip", "type": "fakeip", "inet4_range": "$fake_fast_j"}
    ],
    "rules": [
      {"domain_suffix": $games_dom, "server": "yandex"},
      {"domain_suffix": $vpn_dom, "query_type": ["HTTPS", "SVCB"], "action": "reject"},
      {"domain_suffix": $vpn_dom, "server": "fakeip", "rewrite_ttl": 600}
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
    }
  ],
  "outbounds": $obs,
  "route": {
    "default_domain_resolver": "local",
    "rules": [
      {"inbound": ["dns-in"], "action": "hijack-dns"},
      $early_ip_rule
      $patreon_ip_rule
      {"action": "sniff", "sniffer": ["http", "tls", "quic", "dns"], "timeout": "50ms"},
      {"protocol": "dns", "action": "hijack-dns"},
      {"domain_suffix": $patreon_dom, "outbound": "$patreon_out_j", "udp_timeout": "5m"},
      {"domain_suffix": $cursor_dom, "outbound": "$cursor_out_j", "udp_timeout": "5m"},
      {"domain_suffix": $games_dom, "outbound": "direct"},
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

sb_start() {
	vpn=$(uci_get vpn_enabled)
	[ "$vpn" = "1" ] || return 0
	sb_generate || return 1
	sb_kill_ours
	sleep 1
	"$SB_BIN" run -c "$RVPN_SB_JSON" >/tmp/rvpn/sing-box.log 2>&1 &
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
# Timestamp lock: watchdog clears if older than 120s (crash leftover).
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
			sb_reload_domains_inner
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
	sb_kill_ours
	# Keep cache.db. One HUP for cache flush (dns_apply is idempotent — no second reload if FakeIP ok).
	dns_flush_cache
	"$SB_BIN" run -c "$RVPN_SB_JSON" >/tmp/rvpn/sing-box.log 2>&1 &
	echo $! >"$RVPN_RUN/sing-box.pid"
	chmod 600 "$RVPN_RUN/sing-box.pid" "$RVPN_SB_JSON" 2>/dev/null || true
	if ! sb_wait_alive; then
		log "ERROR: sing-box reload failed"
		return 1
	fi
	sb_urltest_warmup
	# Reconcile only when fail-open left DNS/nft wrong
	dns_apply
	nft_apply_vpn || log "WARN: nft vpn re-apply failed after domain reload"
	log "sing-box reloaded (domains)"
	return 0
}
