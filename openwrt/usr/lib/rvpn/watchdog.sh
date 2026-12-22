#!/bin/sh
. /usr/lib/rvpn/common.sh
. /usr/lib/rvpn/dns.sh
. /usr/lib/rvpn/nft.sh
. /usr/lib/rvpn/singbox.sh
# shellcheck source=/dev/null
[ -f /usr/lib/rvpn/bulk-wg.sh ] && . /usr/lib/rvpn/bulk-wg.sh
# shellcheck source=/dev/null
[ -f /usr/lib/rvpn/cursor-pool.sh ] && . /usr/lib/rvpn/cursor-pool.sh
# shellcheck source=/dev/null
[ -f /usr/lib/rvpn/fast.sh ] && . /usr/lib/rvpn/fast.sh

# Fail-open when sing-box dies: one DNS path (aaaa if zapret, else restore).
watchdog_failopen() {
	log "WATCHDOG: sing-box dead — DNS/nft fail-open"
	date -u +%Y-%m-%dT%H:%MZ 2>/dev/null >"$RVPN_RUN/last_failopen" || date >"$RVPN_RUN/last_failopen"
	: >"$RVPN_RUN/wd_degraded"
	command -v bulk_wg_flush >/dev/null 2>&1 && bulk_wg_flush
	nft_flush_vpn
	zap=$(uci_get zapret_enabled)
	if [ "$zap" = "1" ]; then
		dns_apply_aaaa_only
	else
		dns_restore
	fi
}

watchdog_recover() {
	log "WATCHDOG: sing-box alive — restore FakeIP/nft"
	dns_apply
	nft_apply_vpn || log "WARN: nft vpn recover failed"
	command -v bulk_wg_apply >/dev/null 2>&1 && bulk_wg_apply || true
	rm -f "$RVPN_RUN/wd_degraded"
	# Drain deferred Flowseal/nfqws sync (GitHub was blocked at install)
	if [ -f /usr/lib/rvpn/zapret-sync.sh ]; then
		if [ -f "$RVPN_RUN/zapret_sync.pending" ] || [ -f "$RVPN_RUN/nfqws_fetch.pending" ]; then
			# shellcheck source=/dev/null
			. /usr/lib/rvpn/zapret-sync.sh
			zapret_after_vpn_ready >/dev/null 2>&1 || true
		fi
	fi
}

watchdog_reload_in_progress() {
	[ -f "$RVPN_SB_RELOAD_LOCK" ] || return 1
	ts=$(cat "$RVPN_SB_RELOAD_LOCK" 2>/dev/null || echo 0)
	now=$(date +%s 2>/dev/null || echo 0)
	case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
	case "$now" in ''|*[!0-9]*) now=0 ;; esac
	if [ "$now" -eq 0 ] || [ "$ts" -eq 0 ]; then
		if sb_alive; then
			rm -f "$RVPN_SB_RELOAD_LOCK"
			return 1
		fi
		return 0
	fi
	age=$((now - ts))
	if [ "$age" -gt 180 ]; then
		log "WATCHDOG: stale sb reload lock (${age}s) — clearing"
		rm -f "$RVPN_SB_RELOAD_LOCK"
		return 1
	fi
	return 0
}

# nfqws can die silently (nft queue has bypass → DPI sites just break).
# Called every ~1 min; after a failed start back off ~5 min.
watchdog_nfqws_tick() {
	[ "$(uci_get zapret_enabled)" = "1" ] || return 0
	if [ "${nfq_backoff:-0}" -gt 0 ]; then
		nfq_backoff=$((nfq_backoff - 1))
		return 0
	fi
	# shellcheck source=/dev/null
	command -v zapret_running >/dev/null 2>&1 || . /usr/lib/rvpn/zapret.sh
	zapret_running && return 0
	log "WATCHDOG: nfqws down (zapret on) — restarting"
	if zapret_start </dev/null; then
		nfq_backoff=0
	else
		nfq_backoff=5
	fi
}

watchdog_fast_tick() {
	command -v fast_enabled >/dev/null 2>&1 || return 0
	if ! fast_enabled; then
		if fast_alive; then
			fast_stop
			nft_apply_vpn || true
			command -v bulk_wg_apply >/dev/null 2>&1 && bulk_wg_apply || true
		fi
		return 0
	fi
	if fast_alive; then
		return 0
	fi
	log "WATCHDOG: rvpn-fast down — restarting"
	if fast_start; then
		nft_apply_vpn || true
		command -v bulk_wg_apply >/dev/null 2>&1 && bulk_wg_apply || true
	else
		log "WATCHDOG: rvpn-fast restart failed — fallback nft to sing-box"
		nft_apply_vpn || true
		command -v bulk_wg_apply >/dev/null 2>&1 && bulk_wg_apply || true
	fi
}

# Only check nft after fail-open / missing FakeIP mark (avoid nft list every tick).
watchdog_needs_recover() {
	[ -f "$RVPN_RUN/wd_degraded" ] && return 0
	grep -q fakeip /tmp/rvpn/dns.applied 2>/dev/null || return 0
	return 1
}

watchdog_loop() {
	miss=0
	tick=0
	vpn=$(uci_get vpn_enabled)
	while true; do
		sleep 15
		tick=$((tick + 1))
		# Re-read UCI every ~2 min (8 ticks) so toggle without WD restart works
		if [ $((tick % 8)) -eq 0 ]; then
			vpn=$(uci_get vpn_enabled)
		fi
		[ $((tick % 4)) -eq 0 ] && watchdog_nfqws_tick
		[ "$vpn" = "1" ] || {
			miss=0
			[ -f "$RVPN_RUN/bulk_wg.active" ] && command -v bulk_wg_flush >/dev/null 2>&1 && bulk_wg_flush
			continue
		}
		if watchdog_reload_in_progress; then
			miss=0
			continue
		fi
		if ! sb_alive; then
			miss=$((miss + 1))
			if [ "$miss" -ge 2 ]; then
				watchdog_failopen
				if sb_start; then
					watchdog_recover
					log "WATCHDOG: sing-box restarted after fail-open"
				else
					log "WATCHDOG: sing-box restart failed — stay fail-open"
				fi
				miss=0
			fi
		else
			miss=0
			watchdog_fast_tick
			[ $((tick % 2)) -eq 0 ] && command -v bulk_wg_tick >/dev/null 2>&1 && bulk_wg_tick
			# ~2 min: Discord/Cursor Reality pool self-heal (urltest + UCI re-pick)
			[ $((tick % 8)) -eq 0 ] && command -v cursor_pool_tick >/dev/null 2>&1 && cursor_pool_tick
			if watchdog_needs_recover; then
				# Confirm nft only when degraded/mark wrong
				if ! grep -q fakeip /tmp/rvpn/dns.applied 2>/dev/null || \
					! nft list table inet rvpn_vpn >/dev/null 2>&1; then
					watchdog_recover
				else
					rm -f "$RVPN_RUN/wd_degraded"
				fi
			fi
		fi
	done
}

watchdog_start() {
	watchdog_stop
	/bin/sh -c '
		exec 8>&- 1000>&-
		. /usr/lib/rvpn/common.sh
		. /usr/lib/rvpn/dns.sh
		. /usr/lib/rvpn/nft.sh
		. /usr/lib/rvpn/singbox.sh
		[ -f /usr/lib/rvpn/bulk-wg.sh ] && . /usr/lib/rvpn/bulk-wg.sh
		[ -f /usr/lib/rvpn/cursor-pool.sh ] && . /usr/lib/rvpn/cursor-pool.sh
		[ -f /usr/lib/rvpn/fast.sh ] && . /usr/lib/rvpn/fast.sh
		. /usr/lib/rvpn/watchdog.sh
		watchdog_loop
	' >/dev/null 2>&1 &
	echo $! >"$RVPN_WD_PID"
	log "watchdog started pid=$(cat "$RVPN_WD_PID")"
}

watchdog_pid_is_ours() {
	p=$1
	case "$p" in ''|*[!0-9]*) return 1 ;; esac
	[ -r "/proc/$p/cmdline" ] || return 1
	tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null | grep -q 'watchdog_loop'
}

watchdog_stop() {
	if [ -f "$RVPN_WD_PID" ]; then
		p=$(cat "$RVPN_WD_PID" 2>/dev/null)
		watchdog_pid_is_ours "$p" && kill "$p" 2>/dev/null || true
		rm -f "$RVPN_WD_PID"
	fi
}
