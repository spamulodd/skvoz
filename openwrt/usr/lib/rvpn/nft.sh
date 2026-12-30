#!/bin/sh
# nft: TPROXY FakeIP+CIDR; zapret NFQUEUE; optional QUIC drop (YT thumbs).

. /usr/lib/rvpn/common.sh
# shellcheck source=/dev/null
[ -f /usr/lib/rvpn/bulk-wg.sh ] && . /usr/lib/rvpn/bulk-wg.sh
# shellcheck source=/dev/null
[ -f /usr/lib/rvpn/fast.sh ] && . /usr/lib/rvpn/fast.sh

NFT_VPN_SCHEMA=8

nft_bulk_mark() {
	if command -v bulk_wg_mark >/dev/null 2>&1; then
		bulk_wg_mark
	else
		printf '%s' 0x20
	fi
}

nft_flush_vpn() {
	nft list table inet rvpn_vpn >/dev/null 2>&1 && nft delete table inet rvpn_vpn || true
	nft list table inet rvpn_vpn_nat >/dev/null 2>&1 && nft delete table inet rvpn_vpn_nat || true
	rm -f "$RVPN_RUN/nft_vpn.port" "$RVPN_RUN/nft_vpn.fp" "$RVPN_RUN/nft_vpn.bypass" 2>/dev/null || true
	ip rule del fwmark 0x1 lookup 100 2>/dev/null || true
	ip route flush table 100 2>/dev/null || true
}

nft_flush_zapret() {
	nft list table inet rvpn_zapret >/dev/null 2>&1 && nft delete table inet rvpn_zapret || true
	rvpn_ui_cache_flush
}

nft_flush_quic() {
	nft list table inet rvpn_quic >/dev/null 2>&1 && nft delete table inet rvpn_quic || true
}

nft_flush_doh() {
	nft list table inet rvpn_doh >/dev/null 2>&1 && nft delete table inet rvpn_doh || true
	nft list table inet rvpn_dns >/dev/null 2>&1 && nft delete table inet rvpn_dns || true
}

nft_flush_mss() {
	nft list table inet rvpn_mss >/dev/null 2>&1 && nft delete table inet rvpn_mss || true
}

nft_flush_offload() {
	nft list table inet rvpn_offload >/dev/null 2>&1 && nft delete table inet rvpn_offload || true
}

# Collect active bridge ports and WAN lower physical device(s) for flowtable.
# Mode: "all" (bridge ports + WAN dev) or "eth" (wired interfaces only, excluding Wi-Fi).
nft_offload_devs() {
	mode=${1:-all}
	seen=" "
	out=""
	_add_dev() {
		d=$1
		[ -n "$d" ] || return 0
		[ -d "/sys/class/net/$d" ] || return 0
		if [ "$mode" = "eth" ]; then
			case "$d" in
			phy*|wlan*) return 0 ;;
			esac
		fi
		case "$seen" in
		*" $d "*) return 0 ;;
		esac
		seen="$seen$d "
		if [ -n "$out" ]; then
			out="$out, \"$d\""
		else
			out="\"$d\""
		fi
	}
	for p in /sys/class/net/br-lan/brif/*; do
		[ -e "$p" ] || continue
		_add_dev "$(basename "$p")"
	done
	for ukey in network.wan6.device network.wan.device network.wan.ifname; do
		wd=$(uci -q get "$ukey" 2>/dev/null || true)
		[ -n "$wd" ] && _add_dev "$wd"
	done
	_add_dev "wan"
	printf '%s' "$out"
}

# Zapret-safe nft flowtable offload (after fw4 filter; skips VPN/bulk-wg & initial TCP 80/443 packets).
nft_apply_offload() {
	nft_flush_offload
	off=$(uci_get flow_offloading)
	[ "$off" = "0" ] && return 0

	all_devs=$(nft_offload_devs all)
	eth_devs=$(nft_offload_devs eth)
	[ -n "$all_devs" ] || {
		log "WARN: nft flow offload skipped — no devices"
		return 0
	}

	bifc=wgfi
	command -v bulk_wg_iface >/dev/null 2>&1 && bifc=$(bulk_wg_iface)
	[ -n "$bifc" ] || bifc=wgfi
	bmark=$(nft_bulk_mark)

	_try_offload() {
		_devs=$1
		_hw=$2
		[ -n "$_devs" ] || return 1
		nft_flush_offload
		nft -f - 2>/dev/null <<EOF
table inet rvpn_offload {
	flowtable ft {
		hook ingress priority 0;
		devices = { $_devs };
		counter;
		$_hw
	}
	chain forward {
		type filter hook forward priority filter + 5; policy accept;
		meta mark { 0x1, $bmark } return
		oifname "$bifc" return
		iifname "$bifc" return
		meta l4proto tcp tcp dport { 80, 443 } ct original packets 1-8 return
		meta l4proto tcp tcp sport { 80, 443 } ct original packets 1-8 return
		ct state established meta l4proto { tcp, udp } flow add @ft
	}
}
EOF
	}

	if _try_offload "$all_devs" "flags offload;"; then
		log "nft flow offload hw ($all_devs)"
		return 0
	fi
	if [ -n "$eth_devs" ] && [ "$eth_devs" != "$all_devs" ] && _try_offload "$eth_devs" "flags offload;"; then
		log "nft flow offload hw ($eth_devs)"
		return 0
	fi
	if _try_offload "$all_devs" ""; then
		log "nft flow offload sw ($all_devs)"
		return 0
	fi
	nft_flush_offload
	log "WARN: nft flow offload apply failed"
	return 1
}

# PPPoE WAN is 1492: LAN hosts send MSS 1460 and black-hole without clamp.
nft_apply_mss() {
	nft_flush_mss
	if nft -f - <<'EOF'
table inet rvpn_mss {
	chain forward {
		type filter hook forward priority -140; policy accept;
		oifname "pppoe-*" tcp flags syn / syn,rst ct state new tcp option maxseg size set rt mtu
		oifname "wgfi" tcp flags syn / syn,rst ct state new tcp option maxseg size set rt mtu
	}
}
EOF
	then
		log "nft PPPoE MSS clamp on pppoe-*"
	else
		log "WARN: nft MSS clamp failed"
	fi
}

nft_flush_all() {
	nft_flush_zapret
	nft_flush_vpn
	nft_flush_quic
	nft_flush_doh
	nft_flush_mss
	nft_flush_offload
	command -v bulk_wg_flush >/dev/null 2>&1 && bulk_wg_flush
	log "nft flushed"
}

nft_build_bypass_elements() {
	raw=$(uci_get bypass_ips)
	[ -n "$raw" ] || return 0
	printf '%s\n' "$raw" | tr ',' ' ' | awk '
		{
			for (i = 1; i <= NF; i++) {
				if ($i ~ /^[0-9]{1,3}(\.[0-9]{1,3}){3}(\/[0-9]{1,2})?$/) {
					if (n++) printf ", "
					printf "%s", $i
				}
			}
		}
	'
}

nft_build_doh_elements() {
	f="$RVPN_RULES/doh-cidr.txt"
	[ -f "$f" ] || return 0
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
	' "$f"
}

nft_apply_doh() {
	# Force browsers back to router DNS (block DoH/DoT)
	zap=$(uci_get zapret_enabled)
	vpn=$(uci_get vpn_enabled)
	nft_flush_doh
	if [ "$zap" != "1" ] && [ "$vpn" != "1" ]; then
		return 0
	fi
	elems=$(nft_build_doh_elements)
	bypass_elems=$(nft_build_bypass_elements)
	bypass_rule=""
	[ -n "$bypass_elems" ] && bypass_rule="
		iifname \"br-lan\" ip saddr { $bypass_elems } return"
	set_block=""
	cidr_rules=""
	if [ -n "$elems" ]; then
		set_block="
	set doh_cidr {
		type ipv4_addr
		flags interval
		auto-merge
		elements = { $elems }
	}"
		cidr_rules="
		iifname \"br-lan\" ip daddr @doh_cidr tcp dport 443 reject
		iifname \"br-lan\" ip daddr @doh_cidr udp dport 443 reject"
	fi
	if nft -f - <<EOF
table inet rvpn_doh {
$set_block
	chain prerouting {
		type filter hook prerouting priority -160; policy accept;$bypass_rule
		iifname "br-lan" meta l4proto tcp tcp dport 853 reject
		iifname "br-lan" meta l4proto udp udp dport 853 reject
$cidr_rules
	}
}
EOF
	then
		log "nft DoH/DoT block on br-lan"
	else
		log "WARN: nft doh apply failed"
	fi

	# NAT redirect: force LAN DNS to router (filter-hook redirect unsupported on mt7621)
	nft list table inet rvpn_dns >/dev/null 2>&1 && nft delete table inet rvpn_dns || true
	if nft -f - <<EOF
table inet rvpn_dns {
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;$bypass_rule
		iifname "br-lan" meta l4proto udp udp dport 53 redirect to :53
		iifname "br-lan" meta l4proto tcp tcp dport 53 redirect to :53
	}
}
EOF
	then
		log "nft DNS redirect (nat) on br-lan"
	else
		log "WARN: nft DNS redirect unsupported"
	fi
}

nft_build_cidr_elements() {
	f="$RVPN_RULES/vpn-cidr.txt"
	[ -f "$f" ] || return 0
	# Only IPv4 CIDR — reject junk before splicing into nft -f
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
	' "$f"
}

# Fingerprint of CIDR set (+ ports/fake) to skip full table recreate.
nft_vpn_fp() {
	port=$1
	redir=$2
	tcp_redir=$3
	fake=$4
	elems=$5
	bypass=$6
	printf '%s|%s|%s|%s|%s|%s' "$port" "$redir" "$tcp_redir" "$fake" "$elems" "$bypass" | md5sum 2>/dev/null | awk '{print $1}'
}

nft_apply_quic() {
	# Reject QUIC on WAN and FakeIP (UDP/443 on HY2 stalls Chrome/YT/TikTok until TCP fallback).
	# Keep @vpn_cidr (TG/Discord real IPs), Proton, and bulk-wg (meta mark 0x20) allowed.
	# Discord voice uses UDP 19294-19344 / 50000-50100 (untouched by dport 443 reject).
	dq=$(uci_get disable_quic)
	zap=$(uci_get zapret_enabled)
	vpn=$(uci_get vpn_enabled)
	nft_flush_quic
	if [ "$dq" != "1" ]; then
		return 0
	fi
	if [ "$zap" != "1" ] && [ "$vpn" != "1" ]; then
		return 0
	fi
	elems=$(nft_build_cidr_elements)
	bypass_elems=$(nft_build_bypass_elements)
	bypass_rule=""
	[ -n "$bypass_elems" ] && bypass_rule="
		iifname \"br-lan\" ip saddr { $bypass_elems } accept"
	set_block=""
	skip_cidr=""
	if [ -n "$elems" ]; then
		set_block="
	set vpn_cidr {
		type ipv4_addr
		flags interval
		auto-merge
		elements = { $elems }
	}"
		skip_cidr="
		iifname \"br-lan\" ip daddr @vpn_cidr accept"
	fi
	# Proton AG CDN (mail.proton.me etc.) — allow HTTP/3; global UDP/443 reject
	# otherwise browsers stall on QUIC while TCP path is fine from the router.
	if nft -f - <<EOF
table inet rvpn_quic {
$set_block
	chain prerouting {
		type filter hook prerouting priority -155; policy accept;$bypass_rule
$skip_cidr
		iifname "br-lan" ip daddr 185.70.40.0/22 accept
		iifname "br-lan" ip daddr { 17.0.0.0/8, 146.75.119.0/24, 146.75.123.0/24, 199.232.175.0/24, 140.248.139.0/24, 151.101.3.6, 151.101.67.6, 151.101.131.6, 151.101.247.6 } accept
		meta mark $(nft_bulk_mark) accept
		iifname "br-lan" meta l4proto udp udp dport 443 reject
	}
}
EOF
	then
		log "nft QUIC reject (reject FakeIP QUIC; skip vpn_cidr/proton/bulk-wg)"
	else
		log "WARN: nft quic apply failed"
	fi
}

nft_apply_vpn() {
	vpn=$(uci_get vpn_enabled)
	[ "$vpn" = "1" ] || { nft_flush_vpn; rm -f "$RVPN_RUN/nft_vpn.fp"; return 0; }

	port=$(uci_get tproxy_port)
	[ -n "$port" ] || port=12345
	redir_port=$((port + 1))
	tcp_redir_port=$redir_port
	if command -v fast_alive >/dev/null 2>&1 && fast_alive; then
		tcp_redir_port=$(fast_local_port)
	fi
	fake=$(uci_get fakeip_inet4_range)
	[ -n "$fake" ] || fake=198.18.0.0/15

	elems=$(nft_build_cidr_elements)
	bypass_elems=$(nft_build_bypass_elements)
	fp=$(nft_vpn_fp "$port" "$redir_port" "$tcp_redir_port" "$fake" "$elems" "$bypass_elems")
	# Fast/hot paths only touch the set; bump NFT_VPN_SCHEMA when chain rules change.
	schema_ok=0
	[ "$(cat "$RVPN_RUN/nft_vpn.schema" 2>/dev/null)" = "$NFT_VPN_SCHEMA" ] && schema_ok=1
	# Fast path: tables exist and fingerprint unchanged
	if [ "$schema_ok" = "1" ] && [ -n "$fp" ] && [ -f "$RVPN_RUN/nft_vpn.fp" ] && \
		[ "$(cat "$RVPN_RUN/nft_vpn.fp" 2>/dev/null)" = "$fp" ] && \
		nft list table inet rvpn_vpn >/dev/null 2>&1 && \
		nft list table inet rvpn_vpn_nat >/dev/null 2>&1; then
		if [ -n "$elems" ] && nft list set inet rvpn_vpn vpn_cidr >/dev/null 2>&1; then
			return 0
		fi
		if [ -z "$elems" ]; then
			return 0
		fi
	fi

	# Hot update: atomic flush/add vpn_cidr in both tables (only when redirect port and bypass_ips unchanged)
	if [ "$schema_ok" = "1" ] && [ -n "$fp" ] && [ -n "$elems" ] && \
		[ "$(cat "$RVPN_RUN/nft_vpn.port" 2>/dev/null)" = "$tcp_redir_port" ] && \
		[ "$(cat "$RVPN_RUN/nft_vpn.bypass" 2>/dev/null)" = "$bypass_elems" ] && \
		nft list table inet rvpn_vpn >/dev/null 2>&1 && \
		nft list table inet rvpn_vpn_nat >/dev/null 2>&1 && \
		nft list set inet rvpn_vpn vpn_cidr >/dev/null 2>&1; then
		if nft -f - 2>/dev/null <<EOF
flush set inet rvpn_vpn vpn_cidr
add element inet rvpn_vpn vpn_cidr { $elems }
flush set inet rvpn_vpn_nat vpn_cidr
add element inet rvpn_vpn_nat vpn_cidr { $elems }
EOF
		then
			echo "$fp" >"$RVPN_RUN/nft_vpn.fp"
			log "nft vpn_cidr set updated (hot, nat+tproxy)"
			return 0
		fi
		log "WARN: nft vpn hot update failed — full recreate"
	fi

	set_block=""
	cidr_udp_pre=""
	cidr_tcp_nat=""
	cidr_udp_out=""
	if [ -n "$elems" ]; then
		set_block="
	set vpn_cidr {
		type ipv4_addr
		flags interval
		auto-merge
		elements = { $elems }
	}"
		cidr_udp_pre="
		iifname \"br-lan\" ip daddr @vpn_cidr meta l4proto udp tproxy ip to :$port meta mark set 0x1"
		cidr_tcp_nat="
		iifname \"br-lan\" ip daddr @vpn_cidr meta l4proto tcp redirect to :$tcp_redir_port"
		cidr_udp_out="
		ip daddr @vpn_cidr meta l4proto udp meta mark set 0x1"
	fi

	nft_flush_vpn
	bmark=$(nft_bulk_mark)
	bypass_rule=""
	[ -n "$bypass_elems" ] && bypass_rule="
		iifname \"br-lan\" ip saddr { $bypass_elems } return"

	ip rule del fwmark 0x1 lookup 100 2>/dev/null || true
	ip rule add fwmark 0x1 lookup 100 priority 100 2>/dev/null || true
	ip route replace local default dev lo table 100 2>/dev/null || true

	if nft -f - <<EOF
table inet rvpn_vpn {
$set_block
	chain prerouting {
		type filter hook prerouting priority mangle; policy accept;$bypass_rule
		meta mark $bmark return
		iifname "br-lan" meta l4proto udp udp dport 53 return
		iifname "br-lan" ip daddr $fake meta l4proto udp tproxy ip to :$port meta mark set 0x1
		iifname "br-lan" meta l4proto udp udp dport $DISCORD_VOICE_UDP_NFT tproxy ip to :$port meta mark set 0x1
		iifname "br-lan" meta l4proto udp udp dport $PHOTON_UDP_NFT tproxy ip to :$port meta mark set 0x1
		iifname "br-lan" meta l4proto udp udp dport $VIBER_UDP_NFT tproxy ip to :$port meta mark set 0x1
$cidr_udp_pre
	}
	chain output {
		type route hook output priority mangle; policy accept;
		meta mark $bmark return
		ip daddr $fake meta l4proto udp meta mark set 0x1
$cidr_udp_out
	}
}
table inet rvpn_vpn_nat {
$set_block
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;$bypass_rule
		meta mark $bmark return
		iifname "br-lan" meta l4proto tcp tcp dport 53 return
		iifname "br-lan" ip daddr $fake meta l4proto tcp redirect to :$tcp_redir_port
		iifname "br-lan" meta l4proto tcp tcp dport $VIBER_TCP_NFT redirect to :$redir_port
$cidr_tcp_nat
	}
}
EOF
	then
		[ -n "$fp" ] && echo "$fp" >"$RVPN_RUN/nft_vpn.fp"
		echo "$NFT_VPN_SCHEMA" >"$RVPN_RUN/nft_vpn.schema"
		echo "$tcp_redir_port" >"$RVPN_RUN/nft_vpn.port"
		printf '%s' "$bypass_elems" >"$RVPN_RUN/nft_vpn.bypass"
		log "nft vpn udp tproxy :$port tcp redirect :$tcp_redir_port (sb :$redir_port) fake=$fake cidr=$([ -n "$elems" ] && echo yes || echo no)"
	else
		log "ERROR: nft vpn apply failed"
		rm -f "$RVPN_RUN/nft_vpn.fp"
		nft_flush_vpn
		return 1
	fi
}

nft_apply_zapret() {
	zap=$(uci_get zapret_enabled)
	[ "$zap" = "1" ] || { nft_flush_zapret; return 0; }

	qnum=$(uci_get zapret_qnum)
	[ -n "$qnum" ] || qnum=200
	fake=$(uci_get fakeip_inet4_range)
	[ -n "$fake" ] || fake=198.18.0.0/15
	elems=$(nft_build_cidr_elements)
	bypass_elems=$(nft_build_bypass_elements)
	bypass_rule=""
	[ -n "$bypass_elems" ] && bypass_rule="
		ip saddr { $bypass_elems } return"
	set_block=""
	skip_cidr=""
	if [ -n "$elems" ]; then
		set_block="
	set vpn_cidr {
		type ipv4_addr
		flags interval
		auto-merge
		elements = { $elems }
	}"
		skip_cidr="
		ip daddr @vpn_cidr return"
	fi

	nft_flush_zapret

	# Early TCP → nfqws. Never touch FakeIP / Telegram·Meta CIDR / marked
	# tproxy/VPN / kernel WireGuard bulk (mark or oif). nfqws desync on top of
	# WG breaks YouTube TLS even when handshake/ping through the tunnel is OK.
	bifc=wgfi
	command -v bulk_wg_iface >/dev/null 2>&1 && bifc=$(bulk_wg_iface)
	[ -n "$bifc" ] || bifc=wgfi
	bmark=$(nft_bulk_mark)
	if nft -f - <<EOF
table inet rvpn_zapret {
$set_block
	chain postrouting {
		type filter hook postrouting priority mangle; policy accept;$bypass_rule
		oifname "lo" return
		oifname "$bifc" return
		meta mark 0x1 return
		meta mark $bmark return
		meta mark and 0x40000000 != 0 return
		meta l4proto tcp tcp dport { 80, 443 } ct original packets 1-6 goto zapret_check
	}
	chain zapret_check {
		ip daddr $fake return
$skip_cidr
		ip daddr 17.0.0.0/8 return
		queue flags bypass to $qnum
	}
}
EOF
	then
		log "nft zapret queue $qnum (skip FakeIP/vpn_cidr/bulk-wg/$bifc)"
	else
		log "ERROR: nft zapret apply failed"
		return 1
	fi
}
