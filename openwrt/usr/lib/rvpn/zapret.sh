#!/bin/sh
# zapret / nfqws — DPI bypass via Flowseal strategies + dpi hostlists

. /usr/lib/rvpn/common.sh
. /usr/lib/rvpn/zapret-strat.sh

NFQWS_BIN=/opt/rvpn/nfqws
NFQWS2_BIN=/opt/rvpn/nfqws2
NFQWS2_DIR=/opt/rvpn/zapret2
NFQWS_ALT=/usr/bin/nfqws
ZAP_DIR=/opt/rvpn
ZAP_PID=$RVPN_NFQ_RUN/nfqws.pid

zapret_v2_ready() {
	[ -x "$NFQWS2_BIN" ] && \
		[ -f "$NFQWS2_DIR/lua/blobs.lua" ] && \
		[ -f "$NFQWS2_DIR/lua/zapret-lib.lua" ] && \
		[ -f "$NFQWS2_DIR/lua/zapret-antidpi.lua" ]
}

zapret_use_v2() {
	eng=$(uci_get zapret_engine)
	case "$eng" in
	v1|legacy|0) return 1 ;;
	esac
	zapret_v2_ready
}

zapret_bin() {
	if zapret_use_v2; then
		echo "$NFQWS2_BIN"
		return 0
	fi
	if [ -x "$NFQWS_BIN" ]; then
		echo "$NFQWS_BIN"
	elif [ -x "$NFQWS_ALT" ]; then
		echo "$NFQWS_ALT"
	elif command -v nfqws >/dev/null 2>&1; then
		command -v nfqws
	else
		echo ""
	fi
}

zapret_ensure_bin() {
	b=$(zapret_bin)
	[ -n "$b" ] && [ -x "$b" ] && return 0
	mkdir -p "$ZAP_DIR"
	for cand in "$ZAP_DIR/nfqws" /usr/share/rvpn/bin/nfqws /tmp/rvpn-nfqws; do
		if [ -f "$cand" ]; then
			cp -f "$cand" "$NFQWS_BIN"
			chmod +x "$NFQWS_BIN"
			[ -x "$NFQWS_BIN" ] && return 0
		fi
	done
	log "WARN: nfqws binary missing — place at $NFQWS_BIN"
	return 1
}

nfqws_pid_is_ours() {
	p=$1
	case "$p" in ''|*[!0-9]*) return 1 ;; esac
	[ -r "/proc/$p/cmdline" ] || return 1
	first=$(tr '\0' '\n' <"/proc/$p/cmdline" 2>/dev/null | head -1)
	case "$first" in
	/opt/rvpn/nfqws2|/opt/rvpn/nfqws|/usr/bin/nfqws|/usr/share/rvpn/bin/nfqws) return 0 ;;
	esac
	return 1
}

# Kill only validated Skvoz nfqws/nfqws2 processes — never trust a reused pidfile PID.
zapret_kill_ours() {
	killed=0
	if [ -f "$ZAP_PID" ]; then
		p=$(cat "$ZAP_PID" 2>/dev/null)
		if nfqws_pid_is_ours "$p"; then
			kill "$p" 2>/dev/null || true
			killed=1
		fi
		rm -f "$ZAP_PID"
	fi
	pids=$(pgrep -f '^/opt/rvpn/nfqws' 2>/dev/null || true)
	for p in $pids; do
		if nfqws_pid_is_ours "$p"; then
			kill "$p" 2>/dev/null || true
			killed=1
		fi
	done
	if [ "$killed" = "1" ]; then
		i=0
		while [ "$i" -lt 2 ] && pgrep -f '^/opt/rvpn/nfqws' >/dev/null 2>&1; do
			sleep 1
			i=$((i + 1))
		done
		for p in $(pgrep -f '^/opt/rvpn/nfqws' 2>/dev/null || true); do
			nfqws_pid_is_ours "$p" && kill -9 "$p" 2>/dev/null || true
		done
	fi
}

zapret_running() {
	if [ -f "$ZAP_PID" ]; then
		p=$(cat "$ZAP_PID" 2>/dev/null)
		nfqws_pid_is_ours "$p" && return 0
	fi
	# legacy pid path (pre RVPN_NFQ_RUN)
	if [ -f "$RVPN_RUN/nfqws.pid" ]; then
		p=$(cat "$RVPN_RUN/nfqws.pid" 2>/dev/null)
		nfqws_pid_is_ours "$p" && return 0
	fi
	pgrep -f '^/opt/rvpn/nfqws' >/dev/null 2>&1
}

zapret_start() {
	zap=$(uci_get zapret_enabled)
	[ "$zap" = "1" ] || return 0

	zapret_ensure_bin || return 1
	b=$(zapret_bin)
	qnum=$(uci_get zapret_qnum)
	[ -n "$qnum" ] || qnum=200
	case "$qnum" in
	''|*[!0-9]*) qnum=200 ;;
	esac

	id=$(zapret_strat_id)
	hl=$(zapret_hostlist_build)
	use_v2=0
	[ "$b" = "$NFQWS2_BIN" ] && use_v2=1
	if [ "$use_v2" = "1" ]; then
		zapret_strat_resolve_v2_args "$id" "$hl" || {
			log "WARN: zapret2 profile failed — falling back to nfqws v1"
			use_v2=0
			b=$NFQWS_BIN
			[ -x "$b" ] || return 1
		}
	fi
	if [ "$use_v2" != "1" ]; then
		zapret_strat_resolve_args "$id" "$hl" || {
			log "ERROR: cannot resolve strategy $id — fallback ALT11 inline"
			# minimal fallback matching general_alt11
			fake_dir=/usr/share/rvpn/fake
			printf '%s\n' \
				"--filter-tcp=80,443" \
				"--hostlist=$hl" \
				"--dpi-desync=fake,multisplit" \
				"--dpi-desync-split-seqovl=664" \
				"--dpi-desync-split-pos=1" \
				"--dpi-desync-fooling=ts" \
				"--dpi-desync-repeats=8" \
				>"$ZAP_STRAT_ARGS"
			[ -f "$fake_dir/stun.bin" ] && \
				echo "--dpi-desync-fake-tls=$fake_dir/stun.bin" >>"$ZAP_STRAT_ARGS"
			[ -f "$fake_dir/tls_clienthello_max_ru.bin" ] && {
				echo "--dpi-desync-fake-tls=$fake_dir/tls_clienthello_max_ru.bin" >>"$ZAP_STRAT_ARGS"
				echo "--dpi-desync-fake-http=$fake_dir/tls_clienthello_max_ru.bin" >>"$ZAP_STRAT_ARGS"
				echo "--dpi-desync-split-seqovl-pattern=$fake_dir/tls_clienthello_max_ru.bin" >>"$ZAP_STRAT_ARGS"
			}
		}
	fi

	zapret_kill_ours
	sleep 1

	mkdir -p "$RVPN_NFQ_RUN" 2>/dev/null || true
	chmod 755 "$RVPN_NFQ_RUN" 2>/dev/null || true
	# Stay root: nobody cannot read RVPN_RUN(700) or write pid under /var/run
	set -- --daemon --pidfile="$ZAP_PID" --qnum="$qnum" --uid=0
	while IFS= read -r a || [ -n "$a" ]; do
		a=$(printf '%s' "$a" | tr -d '\r')
		[ -n "$a" ] || continue
		set -- "$@" "$a"
	done <"$ZAP_STRAT_ARGS"

	# nfqws/nfqws2 daemonizes itself. Close service/reload locks before exec or its
	# child keeps rc.common FD 1000 forever and every later restart blocks.
	/bin/sh -c 'exec 8>&- 1000>&-; exec "$@"' sh "$b" "$@" \
		>/tmp/rvpn/nfqws.log 2>&1

	sleep 2
	if zapret_running; then
		if [ "$use_v2" = "1" ]; then
			log "nfqws2 (zapret2) started qnum=$qnum strategy=$id"
		else
			log "nfqws started qnum=$qnum strategy=$id"
		fi
		return 0
	fi
	log "ERROR: nfqws failed strategy=$id engine=$([ "$use_v2" = "1" ] && echo v2 || echo v1)"
	tail -30 /tmp/rvpn/nfqws.log >>"$RVPN_LOG" 2>/dev/null
	return 1
}

zapret_stop() {
	zapret_kill_ours
	log "nfqws stopped"
}
