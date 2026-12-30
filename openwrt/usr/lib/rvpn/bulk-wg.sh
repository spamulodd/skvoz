#!/bin/sh
# Kernel WireGuard bulk path for YouTube/Telegram CIDR (bypass sing-box).
[ "${RVPN_BULK_WG_SOURCED:-0}" = "1" ] && return 0
RVPN_BULK_WG_SOURCED=1

. /usr/lib/rvpn/common.sh
# shellcheck source=/dev/null
[ -f /usr/lib/rvpn/fast.sh ] && . /usr/lib/rvpn/fast.sh

BULK_WG_STATE=$RVPN_RUN/bulk_wg.active
BULK_WG_CIDR=$RVPN_RULES/bulk-wg-cidr.txt

bulk_wg_uci_defaults() {
	changed=0
	uci -q get rvpn.main.bulk_wg_enabled >/dev/null || { uci set rvpn.main.bulk_wg_enabled='0'; changed=1; }
	uci -q get rvpn.main.bulk_wg_iface >/dev/null || { uci set rvpn.main.bulk_wg_iface='wgfi'; changed=1; }
	uci -q get rvpn.main.bulk_wg_mark >/dev/null || { uci set rvpn.main.bulk_wg_mark='0x20'; changed=1; }
	uci -q get rvpn.main.bulk_wg_table >/dev/null || { uci set rvpn.main.bulk_wg_table='120'; changed=1; }
	uci -q get rvpn.main.bulk_wg_mtu >/dev/null || { uci set rvpn.main.bulk_wg_mtu='1420'; changed=1; }
	uci -q get rvpn.main.bulk_wg_hs_stale_sec >/dev/null || { uci set rvpn.main.bulk_wg_hs_stale_sec='180'; changed=1; }
	[ "$changed" = "1" ] && uci commit rvpn
}

bulk_wg_iface() {
	ifc=$(uci_get bulk_wg_iface)
	[ -n "$ifc" ] || ifc=wgfi
	printf '%s' "$ifc"
}

bulk_wg_mark() {
	m=$(uci_get bulk_wg_mark)
	[ -n "$m" ] || m=0x20
	printf '%s' "$m"
}

bulk_wg_table() {
	t=$(uci_get bulk_wg_table)
	[ -n "$t" ] || t=120
	printf '%s' "$t"
}

bulk_wg_hs_stale_sec() {
	s=$(uci_get bulk_wg_hs_stale_sec)
	[ -n "$s" ] || s=180
	case "$s" in ''|*[!0-9]*) s=180 ;; esac
	printf '%s' "$s"
}

bulk_wg_enabled() {
	[ "$(uci_get bulk_wg_enabled)" = "1" ]
}

bulk_wg_discord_udp_enabled() {
	[ "$(uci_get bulk_wg_discord_udp)" != "0" ]
}

bulk_wg_ubisoft_udp_enabled() {
	[ "$(uci_get bulk_wg_ubisoft_udp)" != "0" ]
}

bulk_wg_handshake_age() {
	ifc=$(bulk_wg_iface)
	command -v wg >/dev/null 2>&1 || { echo 99999; return 1; }
	ip link show "$ifc" >/dev/null 2>&1 || { echo 99999; return 1; }
	now=$(date +%s)
	latest=$(wg show "$ifc" latest-handshakes 2>/dev/null | awk '{print $2}' | awk 'BEGIN{m=0} $1+0>m{m=$1+0} END{print m+0}')
	[ "$latest" -gt 0 ] || { echo 99999; return 1; }
	echo $((now - latest))
}

bulk_wg_handshake_ok() {
	age=$(bulk_wg_handshake_age 2>/dev/null) || return 1
	stale=$(bulk_wg_hs_stale_sec)
	[ "$age" -ge 0 ] && [ "$age" -le "$stale" ]
}

# True when nft/PBR may steal YouTube/Telegram from sing-box.
bulk_wg_active() {
	bulk_wg_enabled || return 1
	[ -f "$BULK_WG_STATE" ] || return 1
	bulk_wg_handshake_ok
}

bulk_wg_cidr_elements() {
	[ -f "$BULK_WG_CIDR" ] || return 0
	awk '
		/^[[:space:]]*#/ { next }
		/^[[:space:]]*$/ { next }
		{
			gsub(/[[:space:]]/, "")
			if ($0 ~ /^[0-9]{1,3}(\.[0-9]{1,3}){3}\/[0-9]{1,2}$/) {
				if (n++) printf ", "
				printf "%s", $0
			}
		}
	' "$BULK_WG_CIDR"
}

bulk_wg_tg_cidr_elements() {
	[ -f "$BULK_WG_CIDR" ] || return 0
	awk '
		BEGIN { insec = 0 }
		/^# --- / { insec = (index($0, "Telegram") > 0) ? 1 : 0; next }
		/^[[:space:]]*#/ { next }
		/^[[:space:]]*$/ { next }
		{
			if (!insec) next
			gsub(/[[:space:]]/, "")
			if ($0 ~ /^[0-9]{1,3}(\.[0-9]{1,3}){3}\/[0-9]{1,2}$/) {
				if (n++) printf ", "
				printf "%s", $0
			}
		}
	' "$BULK_WG_CIDR"
}

bulk_wg_flush() {
	ifc=$(bulk_wg_iface)
	mark=$(bulk_wg_mark)
	tbl=$(bulk_wg_table)
	wg_ip=$(ip -4 -o addr show dev "$ifc" 2>/dev/null | awk '{print $4; exit}' | cut -d/ -f1)
	nft list table inet rvpn_bulk >/dev/null 2>&1 && nft delete table inet rvpn_bulk || true
	ip rule del fwmark "$mark" lookup "$tbl" 2>/dev/null || true
	[ -n "$wg_ip" ] && ip rule del from "$wg_ip/32" lookup "$tbl" 2>/dev/null || true
	ip route flush table "$tbl" 2>/dev/null || true
	rm -f "$BULK_WG_STATE"
}

bulk_wg_ensure_link() {
	ifc=$(bulk_wg_iface)
	ip link show "$ifc" >/dev/null 2>&1 || return 1
	# /32 address has no on-link subnet — add the VPS WG prefix.
	ip route replace 10.66.66.0/24 dev "$ifc" 2>/dev/null || true
	mtu=$(uci_get bulk_wg_mtu)
	[ -n "$mtu" ] || mtu=1420
	case "$mtu" in ''|*[!0-9]*) mtu=1420 ;; esac
	ip link set dev "$ifc" mtu "$mtu" 2>/dev/null || true
	return 0
}

bulk_wg_apply() {
	bulk_wg_enabled || {
		bulk_wg_flush
		return 0
	}
	vpn=$(uci_get vpn_enabled)
	[ "$vpn" = "1" ] || {
		bulk_wg_flush
		return 0
	}
	ifc=$(bulk_wg_iface)
	mark=$(bulk_wg_mark)
	tbl=$(bulk_wg_table)
	fake=$(uci_get fakeip_inet4_range)
	[ -n "$fake" ] || fake=198.18.0.0/15

	if ! bulk_wg_ensure_link; then
		log "WARN: bulk-wg iface $ifc missing — fallback FakeIP"
		bulk_wg_flush
		return 1
	fi
	if ! bulk_wg_handshake_ok; then
		log "WARN: bulk-wg handshake stale — fallback FakeIP"
		bulk_wg_flush
		return 1
	fi
	# nfqws must not desync WG egress (breaks YouTube TLS). Apply skip first.
	if [ "${RVPN_INIT_START:-0}" != "1" ] && command -v nft_apply_zapret >/dev/null 2>&1; then
		nft_apply_zapret >/dev/null 2>&1 || true
	fi
	# Route local --interface probe through table $tbl and bypass FakeIP DNS.
	wg_ip=$(ip -4 -o addr show dev "$ifc" 2>/dev/null | awk '{print $4; exit}' | cut -d/ -f1)
	ip route replace default dev "$ifc" table "$tbl" 2>/dev/null || true
	if [ -n "$wg_ip" ]; then
		ip rule del from "$wg_ip/32" lookup "$tbl" 2>/dev/null || true
		ip rule add from "$wg_ip/32" lookup "$tbl" pref "$((tbl - 1))" 2>/dev/null || true
	fi
	yt_ip=
	if command -v nslookup >/dev/null 2>&1; then
		yt_ip=$(nslookup www.youtube.com 1.1.1.1 2>/dev/null | awk '/^Address: [0-9]+\./{print $2; exit}')
	fi
	if ! curl -4 -sS -o /dev/null -f --interface "$ifc" ${yt_ip:+--resolve "www.youtube.com:443:${yt_ip}"} \
		--connect-timeout 4 --max-time 8 https://www.youtube.com/generate_204 >/dev/null 2>&1; then
		if [ -z "$yt_ip" ] || ! curl -4 -sS -o /dev/null -f --interface "$ifc" \
			--connect-timeout 4 --max-time 8 https://www.youtube.com/generate_204 >/dev/null 2>&1; then
			log "WARN: bulk-wg YouTube probe failed via $ifc — fallback FakeIP"
			bulk_wg_flush
			return 1
		fi
	fi

	elems=$(bulk_wg_cidr_elements)
	[ -n "$elems" ] || {
		log "WARN: bulk-wg CIDR empty — fallback FakeIP"
		bulk_wg_flush
		return 1
	}

	tg_set_block=""
	tg_mark_rule=""
	mark_rule="iifname \"br-lan\" ip daddr @bulk_cidr meta mark set $mark"
	if command -v fast_alive >/dev/null 2>&1 && fast_alive; then
		# TCP Google/YouTube goes through zero-copy rvpn-fast; keep UDP on kernel WG.
		# Telegram DC TCP+UDP bypasses rvpn-fast -> sing-box double hop and rides wgfi directly.
		mark_rule="iifname \"br-lan\" ip daddr @bulk_cidr meta l4proto udp meta mark set $mark"
		tg_elems=$(bulk_wg_tg_cidr_elements)
		if [ -n "$tg_elems" ]; then
			tg_set_block="
	set tg_cidr {
		type ipv4_addr
		flags interval
		auto-merge
		elements = { $tg_elems }
	}"
			tg_mark_rule="		iifname \"br-lan\" ip daddr @tg_cidr meta mark set $mark"
		fi
	fi
	discord_udp_rule=""
	if bulk_wg_discord_udp_enabled && [ -n "${DISCORD_VOICE_UDP_NFT:-}" ]; then
		# Route Discord voice/Go Live UDP over native kernel WG (no TCP HoL blocking
		# or sing-box TPROXY jitter on MT7621); falls back to sing-box on bulk_wg_flush.
		discord_udp_rule="		iifname \"br-lan\" meta l4proto udp udp dport $DISCORD_VOICE_UDP_NFT meta mark set $mark"
	fi
	ubisoft_udp_rule=""
	if bulk_wg_ubisoft_udp_enabled; then
		# Route Ubisoft Storm STUN/AWS relays + Far Cry 5 P2P UDP over kernel WG
		# (bypasses ISP drops on AWS eu-central-1 UDP relays and keeps single exit IP).
		ubisoft_udp_rule="		iifname \"br-lan\" meta l4proto udp udp dport { 6570, 11000-11005, 12000 } meta mark set $mark
		iifname \"br-lan\" meta l4proto udp udp sport 9000 ip daddr != { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4 } meta mark set $mark"
	fi

	bypass_elems=""
	if command -v nft_build_bypass_elements >/dev/null 2>&1; then
		bypass_elems=$(nft_build_bypass_elements)
	else
		_braw=$(uci_get bypass_ips)
		[ -n "$_braw" ] && bypass_elems=$(printf '%s\n' "$_braw" | tr ',' ' ' | awk '
			{
				for (i = 1; i <= NF; i++) {
					if ($i ~ /^[0-9]{1,3}(\.[0-9]{1,3}){3}(\/[0-9]{1,2})?$/) {
						if (n++) printf ", "
						printf "%s", $i
					}
				}
			}
		')
	fi
	bypass_rule=""
	[ -n "$bypass_elems" ] && bypass_rule="
		iifname \"br-lan\" ip saddr { $bypass_elems } return"

	nft list table inet rvpn_bulk >/dev/null 2>&1 && nft delete table inet rvpn_bulk || true
	if ! nft -f - <<EOF
table inet rvpn_bulk {
	set bulk_cidr {
		type ipv4_addr
		flags interval
		auto-merge
		elements = { $elems }
	}$tg_set_block
	chain prerouting {
		type filter hook prerouting priority -160; policy accept;$bypass_rule
		iifname "br-lan" ip daddr $fake return
		$mark_rule
$tg_mark_rule
$discord_udp_rule
$ubisoft_udp_rule
	}
	chain forward {
		type filter hook forward priority -5; policy accept;
		iifname "br-lan" oifname "$ifc" accept
		iifname "$ifc" oifname "br-lan" ct state established,related accept
	}
	chain postrouting {
		type nat hook postrouting priority srcnat; policy accept;
		oifname "$ifc" masquerade
	}
}
EOF
	then
		log "ERROR: nft bulk-wg apply failed"
		bulk_wg_flush
		return 1
	fi

	ip rule del fwmark "$mark" lookup "$tbl" 2>/dev/null || true
	ip rule add fwmark "$mark" lookup "$tbl" pref "$tbl" 2>/dev/null || true
	ip route replace default dev "$ifc" table "$tbl" 2>/dev/null || true

	: >"$BULK_WG_STATE"
	log "bulk-wg on iface=$ifc mark=$mark table=$tbl"
	return 0
}

# Watchdog: apply or tear down without restarting sing-box unless YouTube DNS path must flip.
bulk_wg_tick() {
	want=0
	bulk_wg_enabled && [ "$(uci_get vpn_enabled)" = "1" ] && want=1
	have=0
	[ -f "$BULK_WG_STATE" ] && have=1

	if [ "$want" = "0" ]; then
		[ "$have" = "1" ] && bulk_wg_flush
		return 0
	fi

	if bulk_wg_handshake_ok; then
		if [ "$have" != "1" ]; then
			if bulk_wg_apply; then
				log "WATCHDOG: bulk-wg restored"
			fi
		fi
		return 0
	fi

	if [ "$have" = "1" ]; then
		log "WATCHDOG: bulk-wg handshake lost — FakeIP/urltest"
		bulk_wg_flush
	fi
}
