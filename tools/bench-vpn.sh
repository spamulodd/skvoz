#!/bin/sh
# Compare WAN / mixed HY2 / dedicated VLESS / kernel WireGuard throughput.
# Run on the OpenWrt router. Prints Mbps and does not log secrets.
# Usage: sh bench-vpn.sh [url] [seconds]
# Env: WG_IFACE (wgfi), HY2_PROXY (127.0.0.1:10808), VLESS_PROXY (optional)

set -eu

URL=${1:-https://speed.cloudflare.com/__down?bytes=20000000}
SECS=${2:-20}
WG_IFACE=${WG_IFACE:-wgfi}
HY2_PROXY=${HY2_PROXY:-127.0.0.1:10808}
VLESS_PROXY=${VLESS_PROXY:-}

log() { printf '%s\n' "$*"; }

cpu_snap() {
	# busybox: usr nice sys idle iowait irq softirq
	awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8, $5}' /proc/stat
}

run_one() {
	name=$1
	shift
	i=1
	while [ "$i" -le 3 ]; do
		c1=$(cpu_snap)
		start=$(date +%s)
		out=$(curl -sS -o /dev/null -w '%{speed_download} %{time_total} %{http_code}' \
			--connect-timeout 8 --max-time "$SECS" "$@" "$URL" 2>/dev/null || echo '0 0 000')
		end=$(date +%s)
		c2=$(cpu_snap)
		bps=${out%% *}
		rest=${out#* }
		sec=${rest%% *}
		code=${rest##* }
		mbps=$(awk -v b="$bps" 'BEGIN{printf "%.2f", (b+0)*8/1000000}')
		mib=$(awk -v b="$bps" 'BEGIN{printf "%.2f", (b+0)/1048576}')
		t1=${c1%% *}; i1=${c1##* }
		t2=${c2%% *}; i2=${c2##* }
		cpu=$(awk -v t1="$t1" -v i1="$i1" -v t2="$t2" -v i2="$i2" 'BEGIN{
			dt=t2-t1; di=i2-i1;
			if (dt<=0) print "n/a";
			else printf "%.0f", (1-di/dt)*100
		}')
		log "run=$i path=$name http=$code Mbps=$mbps MiB/s=$mib cpu%=$cpu wall=$((end-start))s curl_s=$sec"
		i=$((i + 1))
		sleep 2
	done
}

log "bench start url=${URL%%\?*} secs=$SECS host=$(uname -n 2>/dev/null || echo router)"
log "--- WAN ---"
run_one wan

log "--- HY2 mixed 127.0.0.1:10808 (domain routing; cloudflare.com may be DIRECT) ---"
run_one hy2-mixed --proxy "http://$HY2_PROXY"

if [ -n "$VLESS_PROXY" ]; then
	log "--- VLESS $VLESS_PROXY ---"
	run_one vless --proxy "http://$VLESS_PROXY"
fi

if ip link show "$WG_IFACE" >/dev/null 2>&1; then
	log "--- kernel WireGuard --interface $WG_IFACE ---"
	if command -v wg >/dev/null 2>&1; then
		hs=$(wg show "$WG_IFACE" latest-handshakes 2>/dev/null | awk '{print $2}' | head -1)
		log "wg handshake_unix=${hs:-none}"
	fi
	run_one wireguard --interface "$WG_IFACE"
else
	log "skip wireguard: iface $WG_IFACE missing"
fi

log "bench done"
