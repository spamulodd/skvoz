#!/bin/sh
# DNS: FakeIP upstream when VPN on AND sing-box alive; filter-aaaa for zapret/VPN.
# Fail-open: never point dnsmasq at FakeIP while sing-box is dead.
# Critical: UCI dhcp survives reboot, /tmp backups do not — always heal orphans.

. /usr/lib/rvpn/common.sh

DNS_MARK_FILE=/tmp/rvpn/dns.applied
DNS_BACKUP=/tmp/rvpn/dns.backup
DNS_AAAA_BACKUP=/tmp/rvpn/dns.aaaa.backup
DNS_LOCALUSE_BACKUP=/tmp/rvpn/dns.localuse.backup
DNS_RESTART_COOLDOWN=/tmp/rvpn/dns.restart.ts
DNS_RESTART_PENDING=/tmp/rvpn/dns.restart.pending
DNS_RESTART_DRAIN_PID=/tmp/rvpn/dns.restart.drain.pid
DNS_RESTART_MIN_INTERVAL=3
# OpenWrt default cachesize is 150 — too small for FakeIP + Telegram DC churn.
DNS_CACHE_SIZE=4000
# Persistent copy — /tmp is wiped on reboot; FakeIP in UCI must not lose the real upstream.
DNS_PERSIST_DIR=/etc/rvpn/dns-backup
# Patreon synthetic IPs (198.19.0/24) — dnsmasq address=/… (sing-box allows only one FakeIP server)
PATREON_DNSMASQ_CONF=/tmp/dnsmasq.d/rvpn-patreon.conf
BYBIT_DNSMASQ_CONF=/tmp/dnsmasq.d/rvpn-bybit.conf

dns_reload() {
	/etc/init.d/dnsmasq reload >/dev/null 2>&1 || \
		killall -HUP dnsmasq >/dev/null 2>&1 || true
}

dns_confdir_restart_now() {
	now=$(date +%s 2>/dev/null || echo 0)
	echo "$now" >"$DNS_RESTART_COOLDOWN"
	rm -f "$DNS_RESTART_PENDING" 2>/dev/null || true
	/etc/init.d/dnsmasq restart >/dev/null 2>&1 || dns_reload
	i=0
	while [ "$i" -lt 8 ]; do
		if pgrep -x dnsmasq >/dev/null 2>&1 || pgrep dnsmasq >/dev/null 2>&1; then
			return 0
		fi
		i=$((i + 1))
		sleep 1
	done
	log "dns: dnsmasq failed after confdir restart — removing Patreon conf"
	rm -f "$PATREON_DNSMASQ_CONF" 2>/dev/null || true
	/etc/init.d/dnsmasq restart >/dev/null 2>&1 || dns_reload
	return 1
}

# confdir files need a real restart; HUP ignores new/removed files (same as adblock).
# Coalesce bursts (adblock + patreon + apply) and drain the last request after the window.
dns_confdir_restart() {
	now=$(date +%s 2>/dev/null || echo 0)
	if [ -f "$DNS_RESTART_COOLDOWN" ] && [ "$now" != 0 ]; then
		last=$(cat "$DNS_RESTART_COOLDOWN" 2>/dev/null)
		case "$last" in ''|*[!0-9]*) last=0 ;; esac
		if [ $((now - last)) -lt "$DNS_RESTART_MIN_INTERVAL" ]; then
			echo 1 >"$DNS_RESTART_PENDING"
			remain=$((DNS_RESTART_MIN_INTERVAL - (now - last) + 1))
			[ "$remain" -ge 1 ] || remain=1
			drain_pid=$(cat "$DNS_RESTART_DRAIN_PID" 2>/dev/null || true)
			if [ -z "$drain_pid" ] || ! kill -0 "$drain_pid" 2>/dev/null; then
				(
					sleep "$remain"
					rm -f "$DNS_RESTART_DRAIN_PID" 2>/dev/null || true
					[ -f "$DNS_RESTART_PENDING" ] || exit 0
					. /usr/lib/rvpn/common.sh
					. /usr/lib/rvpn/dns.sh
					dns_confdir_restart
				) >/dev/null 2>&1 &
				echo $! >"$DNS_RESTART_DRAIN_PID" 2>/dev/null || true
			fi
			log "dns: confdir restart coalesced (${DNS_RESTART_MIN_INTERVAL}s) — pending"
			return 0
		fi
	fi
	dns_confdir_restart_now
}

# Bump OpenWrt's tiny default cache. Leave a user-raised value alone.
# Returns 0 if UCI changed (caller must commit / restart).
dns_ensure_cachesize() {
	want=$DNS_CACHE_SIZE
	case "$want" in ''|*[!0-9]*) want=4000 ;; esac
	cur=$(uci -q get dhcp.@dnsmasq[0].cachesize 2>/dev/null || true)
	case "$cur" in
	''|150)
		uci set dhcp.@dnsmasq[0].cachesize="$want"
		return 0
		;;
	esac
	return 1
}

dns_synthetic_range_apply() {
	# $1=domains file $2=dnsmasq conf $3=198.19.X  $4=log label
	_pf=$1
	_conf=$2
	_octet=$3
	_label=$4
	mkdir -p /tmp/dnsmasq.d 2>/dev/null || true
	confdir_changed=0
	cur=$(uci -q get dhcp.@dnsmasq[0].confdir 2>/dev/null || true)
	if [ "$cur" != "/tmp/dnsmasq.d" ]; then
		uci set dhcp.@dnsmasq[0].confdir='/tmp/dnsmasq.d'
		uci commit dhcp
		confdir_changed=1
	fi
	tmp=${_conf}.$$
	: >"$tmp"
	n=1
	if [ -f "$_pf" ]; then
		while read -r d; do
			[ -n "$d" ] || continue
			[ "$n" -le 254 ] || break
			printf 'address=/%s/198.19.%s.%s\n' "$d" "$_octet" "$n" >>"$tmp"
			n=$((n + 1))
		done <<EOF
$(list_domains "$_pf" 2>/dev/null)
EOF
	fi
	changed=0
	if [ -s "$tmp" ]; then
		if [ ! -f "$_conf" ] || ! cmp -s "$tmp" "$_conf" 2>/dev/null; then
			mv -f "$tmp" "$_conf"
			chmod 644 "$_conf" 2>/dev/null || true
			changed=1
		else
			rm -f "$tmp"
		fi
		log "dns: $_label synthetic 198.19.$_octet/24 ($(wc -l <"$_conf" | tr -d ' ') domains)"
	else
		[ -f "$_conf" ] && changed=1
		rm -f "$tmp" "$_conf"
	fi
	if [ "$changed" = "1" ] || [ "$confdir_changed" = "1" ]; then
		dns_confdir_restart || true
	fi
}

dns_synthetic_range_clear() {
	_conf=$1
	if [ -f "$_conf" ]; then
		rm -f "$_conf" 2>/dev/null || true
		dns_confdir_restart
	fi
}

# Map patreon-domains.txt → 198.19.0.x so LAN hits nft FakeIP /15 + early patreon outbound.
dns_filter_https_apply() {
	mkdir -p /tmp/dnsmasq.d 2>/dev/null || true
	f=/tmp/dnsmasq.d/rvpn-filter-rr.conf
	printf 'filter-rr=HTTPS\nfilter-rr=SVCB\n' >"$f.$$"
	if [ ! -f "$f" ] || ! cmp -s "$f.$$" "$f" 2>/dev/null; then
		mv -f "$f.$$" "$f"
		chmod 644 "$f" 2>/dev/null || true
		dns_confdir_restart || true
	else
		rm -f "$f.$$"
	fi
}

dns_filter_https_clear() {
	f=/tmp/dnsmasq.d/rvpn-filter-rr.conf
	[ -f "$f" ] || return 0
	rm -f "$f"
	dns_confdir_restart || true
}

dns_patreon_synthetic_apply() {
	dns_synthetic_range_apply "$RVPN_RULES/patreon-domains.txt" "$PATREON_DNSMASQ_CONF" 0 Patreon
	# Bybit is direct: drop leftover address=/bybit…/198.19.1.x
	dns_synthetic_range_clear "$BYBIT_DNSMASQ_CONF"
	dns_filter_https_apply
}

dns_patreon_synthetic_clear() {
	dns_synthetic_range_clear "$PATREON_DNSMASQ_CONF"
	dns_synthetic_range_clear "$BYBIT_DNSMASQ_CONF"
	dns_filter_https_clear
}

dns_listen_addr() {
	listen=$(uci_get dns_listen)
	[ -n "$listen" ] || listen=127.0.0.42
	echo "$listen"
}

# True when dnsmasq upstream is the FakeIP listener (sing-box).
dns_uci_points_to_fakeip() {
	listen=$(dns_listen_addr)
	srv=$(uci -q get dhcp.@dnsmasq[0].server 2>/dev/null || true)
	case "$srv" in
	*"$listen"*) return 0 ;;
	esac
	return 1
}

dns_backup_file_sane() {
	f=$1
	[ -f "$f" ] || return 1
	listen=$(dns_listen_addr)
	# Empty backup is ok (means "no custom servers" / use resolv.conf)
	grep -Fq "$listen" "$f" 2>/dev/null && return 1
	return 0
}

dns_persist_load_to_tmp() {
	mkdir -p "$RVPN_RUN" "$DNS_PERSIST_DIR" 2>/dev/null || true
	if [ ! -f "$DNS_BACKUP" ] && dns_backup_file_sane "$DNS_PERSIST_DIR/server"; then
		cp -f "$DNS_PERSIST_DIR/server" "$DNS_BACKUP" 2>/dev/null || true
		[ -f "$DNS_PERSIST_DIR/noresolv" ] && cp -f "$DNS_PERSIST_DIR/noresolv" "$DNS_BACKUP.noresolv" 2>/dev/null || true
		[ -f "$DNS_PERSIST_DIR/aaaa" ] && cp -f "$DNS_PERSIST_DIR/aaaa" "$DNS_AAAA_BACKUP" 2>/dev/null || true
		[ -f "$DNS_PERSIST_DIR/localuse" ] && cp -f "$DNS_PERSIST_DIR/localuse" "$DNS_LOCALUSE_BACKUP" 2>/dev/null || true
	fi
}

_dns_cp_if_diff() {
	[ -f "$1" ] || return 0
	[ -f "$2" ] && cmp -s "$1" "$2" 2>/dev/null && return 0
	cp -f "$1" "$2" 2>/dev/null || true
}

dns_persist_save_from_tmp() {
	mkdir -p "$DNS_PERSIST_DIR" 2>/dev/null || true
	dns_backup_file_sane "$DNS_BACKUP" || return 1
	_dns_cp_if_diff "$DNS_BACKUP" "$DNS_PERSIST_DIR/server"
	_dns_cp_if_diff "$DNS_BACKUP.noresolv" "$DNS_PERSIST_DIR/noresolv"
	_dns_cp_if_diff "$DNS_AAAA_BACKUP" "$DNS_PERSIST_DIR/aaaa"
	_dns_cp_if_diff "$DNS_LOCALUSE_BACKUP" "$DNS_PERSIST_DIR/localuse"
	return 0
}

# One upstream per line (uci list may be space-separated on one line).
dns_write_server_backup() {
	: >"$DNS_BACKUP"
	i=0
	while s=$(uci -q get "dhcp.@dnsmasq[0].server[$i]"); do
		[ -n "$s" ] && printf '%s\n' "$s" >>"$DNS_BACKUP"
		i=$((i + 1))
	done
	if [ ! -s "$DNS_BACKUP" ]; then
		# shellcheck disable=SC2046
		for s in $(uci -q get dhcp.@dnsmasq[0].server 2>/dev/null); do
			[ -n "$s" ] && printf '%s\n' "$s" >>"$DNS_BACKUP"
		done
	fi
}

dns_restore_servers_from_backup() {
	uci -q delete dhcp.@dnsmasq[0].server
	if [ -s "$DNS_BACKUP" ]; then
		while IFS= read -r s || [ -n "$s" ]; do
			[ -n "$s" ] || continue
			for one in $s; do
				uci add_list dhcp.@dnsmasq[0].server="$one"
			done
		done <"$DNS_BACKUP"
	fi
}

dns_backup_once() {
	mkdir -p "$RVPN_RUN" "$DNS_PERSIST_DIR" 2>/dev/null || true
	dns_persist_load_to_tmp

	# Already have a sane backup — keep it (never overwrite with FakeIP).
	if dns_backup_file_sane "$DNS_BACKUP"; then
		dns_persist_save_from_tmp || true
		[ -f "$DNS_AAAA_BACKUP" ] || {
			uci -q get dhcp.@dnsmasq[0].filter_aaaa >"$DNS_AAAA_BACKUP" 2>/dev/null || true
		}
		[ -f "$DNS_LOCALUSE_BACKUP" ] || {
			uci -q get dhcp.@dnsmasq[0].localuse >"$DNS_LOCALUSE_BACKUP" 2>/dev/null || true
		}
		return 0
	fi

	# Never snapshot FakeIP upstream as "original" — that poisons restore forever.
	if dns_uci_points_to_fakeip; then
		log "dns backup skipped — UCI already FakeIP (no sane original)"
		return 0
	fi

	dns_write_server_backup
	uci -q get dhcp.@dnsmasq[0].noresolv >"$DNS_BACKUP.noresolv" 2>/dev/null || true
	if [ ! -f "$DNS_AAAA_BACKUP" ]; then
		uci -q get dhcp.@dnsmasq[0].filter_aaaa >"$DNS_AAAA_BACKUP" 2>/dev/null || true
	fi
	if [ ! -f "$DNS_LOCALUSE_BACKUP" ]; then
		uci -q get dhcp.@dnsmasq[0].localuse >"$DNS_LOCALUSE_BACKUP" 2>/dev/null || true
	fi
	dns_persist_save_from_tmp || true
}

# Strip FakeIP upstream; restore real servers or fall back to ISP resolv.conf.
dns_clear_fakeip_upstream() {
	dns_persist_load_to_tmp
	if dns_backup_file_sane "$DNS_BACKUP"; then
		dns_restore_servers_from_backup
	else
		uci -q delete dhcp.@dnsmasq[0].server
	fi
	# If no custom upstream servers, never leave noresolv=1 (REFUSED / blackhole)
	srv_left=$(uci -q get dhcp.@dnsmasq[0].server 2>/dev/null || true)
	if [ -z "$srv_left" ]; then
		uci -q delete dhcp.@dnsmasq[0].noresolv
	elif [ -f "$DNS_BACKUP.noresolv" ]; then
		nr=$(cat "$DNS_BACKUP.noresolv" 2>/dev/null)
		# Ignore poisoned backup that still says noresolv=1 from FakeIP era
		if [ "$nr" = "1" ]; then
			uci -q delete dhcp.@dnsmasq[0].noresolv
		elif [ -n "$nr" ]; then
			uci set dhcp.@dnsmasq[0].noresolv="$nr"
		else
			uci -q delete dhcp.@dnsmasq[0].noresolv
		fi
	else
		uci -q delete dhcp.@dnsmasq[0].noresolv
	fi
	if [ -f "$DNS_LOCALUSE_BACKUP" ]; then
		lu=$(cat "$DNS_LOCALUSE_BACKUP" 2>/dev/null)
		if [ -n "$lu" ]; then
			uci set dhcp.@dnsmasq[0].localuse="$lu"
		else
			uci -q delete dhcp.@dnsmasq[0].localuse
		fi
	else
		uci -q delete dhcp.@dnsmasq[0].localuse
	fi
}

dns_vpn_ready() {
	vpn=$(uci_get vpn_enabled)
	[ "$vpn" = "1" ] || return 1
	sb_alive || return 1
	return 0
}

# Desired mark: off | aaaa | fakeip
dns_desired_mark() {
	zap=$(uci_get zapret_enabled)
	vpn=$(uci_get vpn_enabled)
	if [ "$zap" != "1" ] && [ "$vpn" != "1" ]; then
		echo off
		return 0
	fi
	if [ "$vpn" = "1" ] && dns_vpn_ready; then
		echo fakeip
		return 0
	fi
	echo aaaa
}

# Boot / start / failsafe: if UCI still has FakeIP but sing-box is not ready — fix NOW.
# Without this, reboot leaves LAN with DNS → 127.0.0.42 and no internet until VPN is up.
dns_heal_orphan() {
	mkdir -p "$RVPN_RUN" 2>/dev/null || true
	dns_persist_load_to_tmp
	if ! dns_uci_points_to_fakeip; then
		return 0
	fi
	if dns_vpn_ready; then
		echo fakeip >"$DNS_MARK_FILE"
		# /tmp wipe on reboot drops rvpn-patreon.conf — re-apply while FakeIP is healthy
		dns_patreon_synthetic_apply
		return 0
	fi
	log "dns heal: FakeIP orphan (sing-box not ready) — restoring upstream"
	dns_patreon_synthetic_clear
	dns_clear_fakeip_upstream
	# Keep filter_aaaa if zapret/vpn still intended; full restore handles "off"
	zap=$(uci_get zapret_enabled)
	vpn=$(uci_get vpn_enabled)
	if [ "$zap" = "1" ] || [ "$vpn" = "1" ]; then
		uci set dhcp.@dnsmasq[0].filter_aaaa='1'
		uci commit dhcp
		dns_reload
		echo aaaa >"$DNS_MARK_FILE"
	else
		if [ -f "$DNS_AAAA_BACKUP" ]; then
			aa=$(cat "$DNS_AAAA_BACKUP" 2>/dev/null)
			if [ -n "$aa" ]; then
				uci set dhcp.@dnsmasq[0].filter_aaaa="$aa"
			else
				uci -q delete dhcp.@dnsmasq[0].filter_aaaa
			fi
		else
			uci -q delete dhcp.@dnsmasq[0].filter_aaaa
		fi
		uci commit dhcp
		dns_reload
		rm -f "$DNS_MARK_FILE"
	fi
	log "dns heal done"
	return 0
}

dns_apply_aaaa_only() {
	cur=$(cat "$DNS_MARK_FILE" 2>/dev/null || echo "")
	cache_changed=0
	dns_ensure_cachesize && cache_changed=1
	# Always strip FakeIP if present (reboot / poisoned mark)
	if dns_uci_points_to_fakeip; then
		:
	elif [ "$cur" = "aaaa" ]; then
		dns_patreon_synthetic_clear
		if [ "$cache_changed" = "1" ]; then
			uci commit dhcp
			dns_confdir_restart || true
		fi
		return 0
	fi
	dns_backup_once
	dns_patreon_synthetic_clear
	uci set dhcp.@dnsmasq[0].filter_aaaa='1'
	if dns_uci_points_to_fakeip || { [ -f "$DNS_MARK_FILE" ] && grep -q fakeip "$DNS_MARK_FILE" 2>/dev/null; }; then
		dns_clear_fakeip_upstream
	fi
	uci commit dhcp
	if [ "$cache_changed" = "1" ]; then
		dns_confdir_restart || true
	else
		dns_reload
	fi
	echo aaaa >"$DNS_MARK_FILE"
	log "dns applied → filter_aaaa (no FakeIP)"
}

dns_apply() {
	want=$(dns_desired_mark)
	cur=$(cat "$DNS_MARK_FILE" 2>/dev/null || echo "")

	if [ "$want" = "off" ]; then
		dns_restore
		return 0
	fi

	if [ "$want" = "aaaa" ]; then
		dns_apply_aaaa_only
		return 0
	fi

	# want=fakeip
	listen=$(dns_listen_addr)
	dns_patreon_synthetic_apply
	cache_changed=0
	dns_ensure_cachesize && cache_changed=1
	if [ "$cur" = "fakeip" ]; then
		srv=$(uci -q get dhcp.@dnsmasq[0].server 2>/dev/null || true)
		case "$srv" in
		*"$listen"*)
			if [ "$cache_changed" = "1" ]; then
				uci commit dhcp
				dns_confdir_restart || true
			fi
			# Already FakeIP — Patreon confdir handled inside apply (restart if changed)
			return 0
			;;
		esac
	fi

	dns_backup_once
	uci set dhcp.@dnsmasq[0].filter_aaaa='1'
	uci -q delete dhcp.@dnsmasq[0].server
	uci add_list dhcp.@dnsmasq[0].server="$listen"
	uci set dhcp.@dnsmasq[0].noresolv='1'
	uci set dhcp.@dnsmasq[0].localuse='1'
	uci commit dhcp
	if [ "$cache_changed" = "1" ]; then
		dns_confdir_restart || true
	else
		dns_reload
	fi
	echo fakeip >"$DNS_MARK_FILE"
	log "dns applied → FakeIP $listen + filter_aaaa"
}

# True when router DNS answers a simple A query (LAN path).
dns_lan_resolve_ok() {
	lan_ip=$(uci -q get network.lan.ipaddr 2>/dev/null | cut -d/ -f1)
	if command -v nslookup >/dev/null 2>&1; then
		target=${lan_ip:-127.0.0.1}
		nslookup openwrt.org "$target" >/dev/null 2>&1 && return 0
		nslookup ya.ru "$target" >/dev/null 2>&1 && return 0
		return 1
	fi
	if command -v resolveip >/dev/null 2>&1; then
		resolveip -t 3 openwrt.org >/dev/null 2>&1 && return 0
		resolveip -t 3 ya.ru >/dev/null 2>&1 && return 0
		return 1
	fi
	# No resolver tool — do not claim failure
	return 0
}

# Flush dnsmasq cache only (no UCI) — for domain list reloads.
dns_flush_cache() {
	killall -HUP dnsmasq 2>/dev/null || true
}

dns_restore() {
	dns_persist_load_to_tmp
	dns_patreon_synthetic_clear
	# Nothing to do if clean and no FakeIP leftover
	if [ ! -f "$DNS_MARK_FILE" ] && [ ! -f "$DNS_BACKUP" ] && [ ! -f "$DNS_AAAA_BACKUP" ] && \
		[ ! -f "$DNS_LOCALUSE_BACKUP" ] && ! dns_uci_points_to_fakeip; then
		dns_reload
		return 0
	fi

	if dns_uci_points_to_fakeip || [ -f "$DNS_MARK_FILE" ] || [ -f "$DNS_BACKUP" ]; then
		dns_clear_fakeip_upstream
	fi

	if [ -f "$DNS_AAAA_BACKUP" ]; then
		aa=$(cat "$DNS_AAAA_BACKUP" 2>/dev/null)
		if [ -n "$aa" ]; then
			uci set dhcp.@dnsmasq[0].filter_aaaa="$aa"
		else
			uci -q delete dhcp.@dnsmasq[0].filter_aaaa
		fi
	else
		# If we were in FakeIP/aaaa without backup, drop filter_aaaa for fail-open
		if [ -f "$DNS_MARK_FILE" ] || dns_uci_points_to_fakeip; then
			uci -q delete dhcp.@dnsmasq[0].filter_aaaa
		fi
	fi

	if [ -f "$DNS_LOCALUSE_BACKUP" ]; then
		lu=$(cat "$DNS_LOCALUSE_BACKUP" 2>/dev/null)
		if [ -n "$lu" ]; then
			uci set dhcp.@dnsmasq[0].localuse="$lu"
		else
			uci -q delete dhcp.@dnsmasq[0].localuse
		fi
	fi

	uci commit dhcp
	dns_reload
	rm -f "$DNS_MARK_FILE"
	# Keep persistent + tmp backups for next FakeIP cycle (do not delete persist)
	rm -f "$DNS_BACKUP" "$DNS_BACKUP.noresolv" "$DNS_AAAA_BACKUP" "$DNS_LOCALUSE_BACKUP"
	log "dns restored"
}
