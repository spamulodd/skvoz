#!/bin/sh
# Subscription module (conflux-inspired): fetch → parse → filter → UCI nodes.
# Supports Clash Meta YAML (primary) and Base64/plaintext URI lists (vless/hy2/trojan/ss).
. /usr/lib/rvpn/common.sh

RVPN_SUB_DIR=$RVPN_RUN/sub
CLASH_AWK=/usr/lib/rvpn/clash-parse.awk
SUB_FILTER_AWK=/usr/lib/rvpn/sub-filter.awk
# ASCII Unit Separator — tab cannot carry empty fields through BusyBox ash `read`
SUB_FS=$(printf '\037')

sub_list_ids() {
	uci -q show rvpn | sed -n 's/^rvpn\.\([^=]*\)=subscription$/\1/p'
}

sub_fetch() {
	sid=$1
	url=$(uci -q get "rvpn.$sid.url")
	[ -n "$url" ] || { log "sub $sid: empty url"; return 1; }
	ua=$(uci -q get "rvpn.$sid.ua")
	[ -n "$ua" ] || ua='clash.meta'
	mkdir -p "$RVPN_SUB_DIR"
	out=$RVPN_SUB_DIR/$sid.raw
	hdr=$RVPN_SUB_DIR/$sid.hdr
	if command -v curl >/dev/null 2>&1; then
		curl -fsSL --connect-timeout 20 --max-time 120 \
			-A "$ua" -D "$hdr" "$url" -o "$out" || return 1
	elif command -v wget >/dev/null 2>&1; then
		wget -qT 120 -U "$ua" -O "$out" "$url" || return 1
		: >"$hdr"
	else
		log "sub: need curl or wget"
		return 1
	fi
	[ -s "$out" ] || return 1
	# HTML error page
	if head -c 64 "$out" | grep -qiE '<!doctype|<html'; then
		log "sub $sid: HTML body (auth/error page)"
		return 1
	fi
	# Persist update interval from headers if present
	iv=$(sed -n 's/[Pp]rofile-[Uu]pdate-[Ii]nterval:[[:space:]]*//p' "$hdr" 2>/dev/null | head -1 | tr -d '\r')
	case "$iv" in
	''|*[!0-9]*) ;;
	*)
		# header is hours if < 3600, else seconds
		if [ "$iv" -ge 3600 ]; then
			hours=$((iv / 3600))
		else
			hours=$iv
		fi
		[ "$hours" -ge 1 ] || hours=1
		uci -q set "rvpn.$sid.refresh_hours=$hours"
		;;
	esac
	echo "$out"
}

# Expand body to plaintext URI lines or Clash YAML path.
sub_expand() {
	raw=$1
	expanded=$2
	# Clash YAML?
	if grep -qE '^proxies:|^mixed-port:|^proxy-groups:' "$raw" 2>/dev/null; then
		cp -f "$raw" "$expanded"
		echo clash
		return 0
	fi
	# Base64 URI list?
	body=$(tr -d '\r\n' <"$raw")
	case "$body" in
	*[!A-Za-z0-9+/=_-]*)
		# plaintext URIs?
		if grep -qE '^(vless|vmess|ss|trojan|hysteria2|hy2)://' "$raw" 2>/dev/null; then
			cp -f "$raw" "$expanded"
			echo uri
			return 0
		fi
		log "sub: unknown format"
		return 1
		;;
	esac
	if echo "$body" | base64 -d >"$expanded" 2>/dev/null; then
		if grep -qE '^(vless|vmess|ss|trojan|hysteria2|hy2)://' "$expanded" 2>/dev/null; then
			echo uri
			return 0
		fi
	fi
	log "sub: base64 decode produced no URIs"
	return 1
}

# Minimal URI → TSV (subset). Clash path preferred for OverSecure-like panels.
sub_parse_uri_file() {
	infile=$1
	outfile=$2
	: >"$outfile"
	while IFS= read -r line || [ -n "$line" ]; do
		line=$(printf '%s' "$line" | tr -d '\r')
		[ -n "$line" ] || continue
		case "$line" in \#*) continue ;; esac
		scheme=${line%%://*}
		rest=${line#*://}
		frag=${rest#*#}
		[ "$frag" = "$rest" ] && frag=""
		main=${rest%%#*}
		case "$scheme" in
		hy2) scheme=hysteria2 ;;
		esac
		case "$scheme" in
		hysteria2)
			user=${main%%@*}
			hostport=${main#*@}
			hostport=${hostport%%/*}
			hostport=${hostport%%\?*}
			server=${hostport%%:*}
			port=${hostport##*:}
			# query
			q=${main#*\?}
			[ "$q" = "$main" ] && q=""
			q=${q%%#*}
			sni=$(echo "$q" | tr '&' '\n' | sed -n 's/^sni=//p' | head -1)
			ins=$(echo "$q" | tr '&' '\n' | sed -n 's/^insecure=//p' | head -1)
			tag=$(printf '%s' "$frag" | sed 's/[^A-Za-z0-9._-]/-/g' | cut -c1-40)
			[ -n "$tag" ] || tag="hy2-$server-$port"
			printf '%s\037hysteria2\037%s\037%s\037\037%s\037%s\037\037\037\037\037tcp\037\037\037\n' \
				"$tag" "$server" "$port" "$user" "$sni" >>"$outfile"
			;;
		vless)
			# uuid@host:port?query#tag
			user=${main%%@*}
			hostport=${main#*@}
			hostport=${hostport%%\?*}
			server=${hostport%%:*}
			port=${hostport##*:}
			q=${main#*\?}
			[ "$q" = "$main" ] && q=""
			q=${q%%#*}
			sni=$(echo "$q" | tr '&' '\n' | sed -n 's/^sni=//p;s/^servername=//p' | head -1)
			pbk=$(echo "$q" | tr '&' '\n' | sed -n 's/^pbk=//p' | head -1)
			sid=$(echo "$q" | tr '&' '\n' | sed -n 's/^sid=//p' | head -1)
			flow=$(echo "$q" | tr '&' '\n' | sed -n 's/^flow=//p' | head -1)
			fp=$(echo "$q" | tr '&' '\n' | sed -n 's/^fp=//p' | head -1)
			net=$(echo "$q" | tr '&' '\n' | sed -n 's/^type=//p' | head -1)
			[ -n "$net" ] || net=tcp
			path=$(echo "$q" | tr '&' '\n' | sed -n 's/^path=//p' | head -1 | sed 's|%2F|/|g')
			host=$(echo "$q" | tr '&' '\n' | sed -n 's/^host=//p' | head -1)
			tag=$(printf '%s' "$frag" | sed 's/[^A-Za-z0-9._-]/-/g' | cut -c1-40)
			[ -n "$tag" ] || tag="vless-$server-$port"
			printf '%s\037vless\037%s\037%s\037%s\037\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037\n' \
				"$tag" "$server" "$port" "$user" "$sni" "$pbk" "$sid" "$flow" "$fp" "$net" "$path" "$host" >>"$outfile"
			;;
		trojan)
			user=${main%%@*}
			hostport=${main#*@}
			hostport=${hostport%%\?*}
			server=${hostport%%:*}
			port=${hostport##*:}
			q=${main#*\?}
			[ "$q" = "$main" ] && q=""
			q=${q%%#*}
			sni=$(echo "$q" | tr '&' '\n' | sed -n 's/^sni=//p' | head -1)
			fp=$(echo "$q" | tr '&' '\n' | sed -n 's/^fp=//p' | head -1)
			net=$(echo "$q" | tr '&' '\n' | sed -n 's/^type=//p' | head -1)
			[ -n "$net" ] || net=tcp
			path=$(echo "$q" | tr '&' '\n' | sed -n 's/^path=//p' | head -1 | sed 's|%2F|/|g')
			host=$(echo "$q" | tr '&' '\n' | sed -n 's/^host=//p' | head -1)
			tag=$(printf '%s' "$frag" | sed 's/[^A-Za-z0-9._-]/-/g' | cut -c1-40)
			[ -n "$tag" ] || tag="trojan-$server-$port"
			printf '%s\037trojan\037%s\037%s\037\037%s\037%s\037\037\037\037%s\037%s\037%s\037%s\037\n' \
				"$tag" "$server" "$port" "$user" "$sni" "$fp" "$net" "$path" "$host" >>"$outfile"
			;;
		ss)
			# SIP002: ss://BASE64(method:pass)@host:port#tag  or  ss://method:pass@host:port
			userpart=${main%%@*}
			hostport=${main#*@}
			hostport=${hostport%%\?*}
			hostport=${hostport%%#*}
			server=${hostport%%:*}
			port=${hostport##*:}
			decoded=
			if echo "$userpart" | grep -q ':'; then
				decoded=$userpart
			else
				decoded=$(echo "$userpart" | base64 -d 2>/dev/null) || decoded=
			fi
			method=${decoded%%:*}
			password=${decoded#*:}
			tag=$(printf '%s' "$frag" | sed 's/[^A-Za-z0-9._-]/-/g' | cut -c1-40)
			[ -n "$tag" ] || tag="ss-$server-$port"
			printf '%s\037ss\037%s\037%s\037\037%s\037\037\037\037\037\037tcp\037\037\037%s\n' \
				"$tag" "$server" "$port" "$password" "$method" >>"$outfile"
			;;
		esac
	done <"$infile"
}

sub_parse() {
	sid=$1
	raw=$2
	fmt_file=$RVPN_SUB_DIR/$sid.fmt
	exp=$RVPN_SUB_DIR/$sid.exp
	tsv=$RVPN_SUB_DIR/$sid.tsv
	fmt=$(sub_expand "$raw" "$exp") || return 1
	echo "$fmt" >"$fmt_file"
	case "$fmt" in
	clash)
		[ -f "$CLASH_AWK" ] || { log "missing $CLASH_AWK"; return 1; }
		awk -f "$CLASH_AWK" "$exp" >"$tsv" || return 1
		;;
	uri)
		sub_parse_uri_file "$exp" "$tsv" || return 1
		;;
	*)
		return 1
		;;
	esac
	[ -s "$tsv" ] || { log "sub $sid: zero nodes after parse"; return 1; }
	echo "$tsv"
}

# Prefer list: comma-separated protocol tokens ranked left→right.
# Tokens: vless-reality, vless-ws, vless-grpc, vless, hysteria2, trojan, ss
sub_node_rank() {
	type=$1
	network=$2
	pbk=$3
	prefer=$4
	[ -n "$prefer" ] || prefer='vless-reality,hysteria2,trojan,vless-ws,vless-grpc,vless,ss'
	token=
	case "$type" in
	hysteria2|hy2) token=hysteria2 ;;
	trojan) token=trojan ;;
	ss|shadowsocks) token=ss ;;
	vless)
		if [ -n "$pbk" ]; then
			token=vless-reality
		else
			case "$network" in
			ws) token=vless-ws ;;
			grpc) token=vless-grpc ;;
			*) token=vless ;;
			esac
		fi
		;;
	*) token=other ;;
	esac
	idx=0
	oldifs=$IFS
	IFS=,
	for p in $prefer; do
		idx=$((idx + 1))
		if [ "$p" = "$token" ]; then
			IFS=$oldifs
			echo "$idx"
			return 0
		fi
	done
	IFS=$oldifs
	echo 99
}

sub_filter_tsv() {
	sid=$1
	infile=$2
	outfile=$3
	max=$(uci -q get "rvpn.$sid.max_nodes")
	[ -n "$max" ] || max=24
	case "$max" in ''|*[!0-9]*) max=24 ;; esac
	prefer=$(uci -q get "rvpn.$sid.prefer")
	skip=$(uci -q get "rvpn.$sid.skip_keywords")
	[ -n "$skip" ] || skip='expire,剩余,流量,官网,套餐'
	[ -n "$prefer" ] || prefer='vless-reality,hysteria2,trojan,vless-ws,vless-grpc,vless,ss'

	if [ -f "$SUB_FILTER_AWK" ]; then
		PREFER=$prefer SKIP=$skip MAX=$max awk -f "$SUB_FILTER_AWK" "$infile" >"$outfile"
		[ -s "$outfile" ]
		return $?
	fi

	# Fallback: shell loop (no awk helper)
	: >"$outfile.ranked"
	while IFS="$SUB_FS" read -r tag type server port uuid password sni pbk sid_r flow fp network path host method; do
		[ -n "$tag" ] || continue
		bad=0
		oldifs=$IFS
		IFS=,
		for kw in $skip; do
			kw=$(echo "$kw" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
			[ -n "$kw" ] || continue
			echo "$tag" | grep -qiF "$kw" && bad=1 && break
		done
		IFS=$oldifs
		[ "$bad" = 1 ] && continue
		rank=$(sub_node_rank "$type" "$network" "$pbk" "$prefer")
		printf '%02d\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n' \
			"$rank" "$tag" "$type" "$server" "$port" "$uuid" "$password" "$sni" "$pbk" "$sid_r" "$flow" "$fp" "$network" "$path" "$host" "$method" \
			>>"$outfile.ranked"
	done <"$infile"

	sort -t "$SUB_FS" -k1,1n -k3,3 -k4,4 "$outfile.ranked" | head -n "$max" | cut -d "$SUB_FS" -f2- >"$outfile"
	rm -f "$outfile.ranked"
	[ -s "$outfile" ]
}

sub_uci_clear_source() {
	sid=$1
	src="sub:$sid"
	_batch=$RVPN_RUN/sub-clear.$$.batch
	uci -q show rvpn 2>/dev/null | awk -v src="$src" '
		/^rvpn\.[^.]+\.source=/ {
			line = $0
			sub(/^rvpn\./, "", line)
			eq = index(line, ".source=")
			id = substr(line, 1, eq - 1)
			val = substr(line, eq + 8)
			gsub(/^'\''|'\''$/, "", val)
			if (val == src) printf "delete rvpn.%s\n", id
		}
	' >"$_batch"
	if [ -s "$_batch" ]; then
		uci batch <"$_batch" >/dev/null 2>&1 || true
	fi
	rm -f "$_batch"
}

# Sanitize UCI section id
sub_uci_id() {
	sid=$1
	tag=$2
	# uci section: [a-zA-Z0-9_]
	t=$(printf '%s' "$tag" | tr -c 'A-Za-z0-9_' '_' | cut -c1-48)
	echo "s_${sid}_$t"
}

sub_uci_import_tsv() {
	sid=$1
	tsv=$2
	src="sub:$sid"
	sub_uci_clear_source "$sid"
	batch=$RVPN_RUN/sub-import.$$.batch
	: >"$batch"
	# One uci-batch line. Newlines in a subscription field must not become commands.
	sub_uci_q() {
		case "$1" in
		*"'"*|*"$_RVPN_CR"*|*"$_RVPN_NL"*)
			printf '%s' "$1" | tr -d '\n\r' | sed "s/'/'\\\\''/g"
			;;
		*)
			printf '%s' "$1"
			;;
		esac
	}
	# Snapshot existing node section ids once instead of calling uci get per node.
	_existing_ids=" $(uci -q show rvpn 2>/dev/null | sed -n 's/^rvpn\.\([^=]*\)=node$/\1/p' | tr '\n' ' ') "
	n=0
	while IFS="$SUB_FS" read -r tag type server port uuid password sni pbk sid_r flow fp network path host method; do
		[ -n "$tag" ] || continue
		case "$type" in
		hy2) type=hysteria2 ;;
		shadowsocks) type=ss ;;
		esac
		id=$(sub_uci_id "$sid" "$tag")
		case "$port" in
		''|*[!0-9]*)
			log "sub: skip $tag — port is not numeric"
			continue
			;;
		esac
		c=0
		while :; do
			case "$_existing_ids" in
			*" $id "*)
				c=$((c + 1))
				id=$(sub_uci_id "$sid" "${tag}_$c")
				;;
			*) break ;;
			esac
		done
		_existing_ids="$_existing_ids$id "
		{
			printf 'set rvpn.%s=node\n' "$id"
			printf 'set rvpn.%s.enabled=0\n' "$id"
			printf "set rvpn.%s.tag='%s'\n" "$id" "$(sub_uci_q "$tag")"
			printf "set rvpn.%s.type='%s'\n" "$id" "$(sub_uci_q "$type")"
			printf "set rvpn.%s.server='%s'\n" "$id" "$(sub_uci_q "$server")"
			printf 'set rvpn.%s.port=%s\n' "$id" "$port"
			printf "set rvpn.%s.source='%s'\n" "$id" "$(sub_uci_q "$src")"
			printf "set rvpn.%s.network='%s'\n" "$id" "$(sub_uci_q "${network:-tcp}")"
			[ -n "$uuid" ] && printf "set rvpn.%s.uuid='%s'\n" "$id" "$(sub_uci_q "$uuid")"
			[ -n "$password" ] && printf "set rvpn.%s.password='%s'\n" "$id" "$(sub_uci_q "$password")"
			[ -n "$sni" ] && printf "set rvpn.%s.sni='%s'\n" "$id" "$(sub_uci_q "$sni")"
			[ -n "$pbk" ] && printf "set rvpn.%s.reality_public_key='%s'\n" "$id" "$(sub_uci_q "$pbk")"
			[ -n "$sid_r" ] && printf "set rvpn.%s.reality_short_id='%s'\n" "$id" "$(sub_uci_q "$sid_r")"
			[ -n "$flow" ] && printf "set rvpn.%s.flow='%s'\n" "$id" "$(sub_uci_q "$flow")"
			[ -n "$fp" ] && printf "set rvpn.%s.fingerprint='%s'\n" "$id" "$(sub_uci_q "$fp")"
			[ -n "$path" ] && printf "set rvpn.%s.path='%s'\n" "$id" "$(sub_uci_q "$path")"
			[ -n "$host" ] && printf "set rvpn.%s.host='%s'\n" "$id" "$(sub_uci_q "$host")"
			[ -n "$method" ] && printf "set rvpn.%s.method='%s'\n" "$id" "$(sub_uci_q "$method")"
			printf 'set rvpn.%s.priority=%s\n' "$id" "$n"
		} >>"$batch"
		n=$((n + 1))
	done <"$tsv"
	if [ "$n" -gt 0 ]; then
		uci batch <"$batch" || {
			log "ERROR: sub $sid batch import failed"
			rm -f "$batch"
			return 1
		}
	fi
	rm -f "$batch"
	uci set "rvpn.$sid.last_sync=$(date -u +%Y-%m-%dT%H:%MZ 2>/dev/null || date)"
	uci set "rvpn.$sid.last_count=$n"
	[ "${RVPN_SUB_DEFER_COMMIT:-0}" = "1" ] || uci commit rvpn
	log "sub $sid: imported $n nodes"
	echo "$n"
}

_sub_role_snapshot() {
	_want_role=$1
	_skip_vps=$2
	uci -q show rvpn 2>/dev/null | awk -v r="$_want_role" -v skip_vps="$_skip_vps" '
		/^rvpn\.[^.]+=node$/ {
			id = $0; sub(/^rvpn\./, "", id); sub(/=node$/, "", id)
			nodes[++cnt] = id; next
		}
		/^rvpn\.[^.]+\.(role|server|tag)=/ {
			line = $0; sub(/^rvpn\./, "", line)
			dot = index(line, "."); eq = index(line, "=")
			id = substr(line, 1, dot - 1)
			opt = substr(line, dot + 1, eq - dot - 1)
			val = substr(line, eq + 1); gsub(/^'\''|'\''$/, "", val)
			if (opt == "role") role[id] = val
			else if (opt == "server") srv[id] = val
			else if (opt == "tag") tag[id] = val
		}
		END {
			for (i = 1; i <= cnt; i++) {
				id = nodes[i]
				if (role[id] != r) continue
				if (skip_vps == "1" && (id ~ /^vps[_-]/)) continue
				printf "%s\037%s\n", srv[id], tag[id]
				exit
			}
		}
	'
}

_sub_role_restore() {
	_want_role=$1
	_want_tag=$2
	_want_srv=$3
	_res=$(uci -q show rvpn 2>/dev/null | awk -v wt="$_want_tag" -v ws="$_want_srv" '
		/^rvpn\.[^.]+=node$/ {
			id = $0; sub(/^rvpn\./, "", id); sub(/=node$/, "", id)
			nodes[++cnt] = id; next
		}
		/^rvpn\.[^.]+\.(server|tag)=/ {
			line = $0; sub(/^rvpn\./, "", line)
			dot = index(line, "."); eq = index(line, "=")
			id = substr(line, 1, dot - 1)
			opt = substr(line, dot + 1, eq - dot - 1)
			val = substr(line, eq + 1); gsub(/^'\''|'\''$/, "", val)
			if (opt == "server") srv[id] = val
			else if (opt == "tag") tag[id] = val
		}
		END {
			for (i = 1; i <= cnt; i++) {
				id = nodes[i]
				if ((wt != "" && tag[id] == wt) || (ws != "" && srv[id] == ws)) {
					printf "%s\037%s\037%s\n", id, tag[id], srv[id]
					exit
				}
			}
		}
	')
	if [ -n "$_res" ]; then
		_rid=${_res%%"$SUB_FS"*}
		_rest=${_res#*"$SUB_FS"}
		_rtag=${_rest%%"$SUB_FS"*}
		_rsrv=${_rest#*"$SUB_FS"}
		uci set "rvpn.$_rid.role=$_want_role"
		uci set "rvpn.$_rid.enabled=1"
		log "sub: restored role=$_want_role on $_rtag ($_rsrv)"
	else
		log "WARN: sub: could not restore $_want_role role after import"
	fi
	[ "${RVPN_SUB_DEFER_COMMIT:-0}" = "1" ] || uci commit rvpn
}

# Remember dedicated Patreon exit across wipe/reimport.
sub_patreon_snapshot() {
	_snap=$(_sub_role_snapshot patreon 0)
	_ps_server=${_snap%%"$SUB_FS"*}
	_ps_tag=${_snap#*"$SUB_FS"}
	[ "$_snap" = "$_ps_server" ] && _ps_tag=
	# Fallback: known Patreon tag from AEZA-isolated DE node
	[ -n "$_ps_tag" ] || _ps_tag=reality-vpn-46
}

sub_patreon_restore() {
	_sub_role_restore patreon "$_ps_tag" "$_ps_server"
}

# Remember dedicated Cursor TCP exit (Reality) across wipe/reimport.
sub_cursor_snapshot() {
	_snap=$(_sub_role_snapshot cursor 1)
	_cs_server=${_snap%%"$SUB_FS"*}
	_cs_tag=${_snap#*"$SUB_FS"}
	[ "$_snap" = "$_cs_server" ] && _cs_tag=
	# vps_* / vps-*) skipped inside _sub_role_snapshot
	[ -n "$_cs_tag" ] || _cs_tag=reality-vpn-21
}

sub_cursor_restore() {
	_sub_role_restore cursor "$_cs_tag" "$_cs_server"
}

# Full refresh one subscription → UCI (does not restart VPN).
sub_refresh() {
	sid=$1
	[ -n "$sid" ] || return 1
	en=$(uci -q get "rvpn.$sid.enabled")
	[ "$en" = "1" ] || { log "sub $sid: disabled"; return 0; }
	sub_patreon_snapshot
	sub_cursor_snapshot
	raw=$(sub_fetch "$sid") || return 1
	tsv=$(sub_parse "$sid" "$raw") || return 1
	filtered=$RVPN_SUB_DIR/$sid.filtered.tsv
	sub_filter_tsv "$sid" "$tsv" "$filtered" || return 1
	RVPN_SUB_DEFER_COMMIT=1 sub_uci_import_tsv "$sid" "$filtered" || return 1
	RVPN_SUB_DEFER_COMMIT=1 sub_patreon_restore
	RVPN_SUB_DEFER_COMMIT=1 sub_cursor_restore
	uci commit rvpn
	# Do not rebuild a multi-node cursor role here. That rotated the live
	# Discord/Cursor exit on every subscription refresh.
	# Prefer foreign exits; moscow/yota/notrigger excluded inside pool_skip_tag
	if [ -f /usr/lib/rvpn/node-pool.sh ]; then
		. /usr/lib/rvpn/node-pool.sh
		pool_run >/dev/null 2>&1 || true
	fi
	if [ -f /usr/lib/rvpn/singbox.sh ] && sb_alive 2>/dev/null; then
		. /usr/lib/rvpn/singbox.sh
		RVPN_SKIP_FAKEIP_FLUSH=1 sb_reload_domains >/dev/null 2>&1 || true
	fi
}

sub_refresh_all() {
	ok=0
	for sid in $(sub_list_ids); do
		if sub_refresh "$sid"; then
			ok=$((ok + 1))
		else
			log "sub $sid: refresh failed"
		fi
	done
	[ "$ok" -gt 0 ]
}

sub_iso_to_epoch() {
	printf '%s' "$1" | awk '
		/^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]Z$/ {
			y = substr($0, 1, 4) + 0
			m = substr($0, 6, 2) + 0
			d = substr($0, 9, 2) + 0
			H = substr($0, 12, 2) + 0
			M = substr($0, 15, 2) + 0
			if (m <= 2) { y -= 1; m += 9 } else { m -= 3 }
			era = int(y / 400)
			yoe = y - era * 400
			doy = int((153 * m + 2) / 5) + d - 1
			doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
			days = era * 146097 + doe - 719468
			print ((days * 86400) + (H * 3600) + (M * 60))
			exit
		}'
}

# Hours since last_sync (UTC ISO in UCI survives reboot; mtime fallback).
sub_hours_since_sync() {
	sid=$1
	last=$(uci -q get "rvpn.$sid.last_sync")
	[ -n "$last" ] || { echo 9999; return 0; }
	now=$(date +%s 2>/dev/null) || now=0
	if [ "$now" -gt 0 ]; then
		last_ep=$(sub_iso_to_epoch "$last")
		case "$last_ep" in
		''|*[!0-9]*) ;;
		*)
			if [ "$now" -ge "$last_ep" ]; then
				echo $(((now - last_ep) / 3600))
				return 0
			fi
			;;
		esac
	fi
	raw=$RVPN_SUB_DIR/$sid.raw
	if [ -f "$raw" ] && [ "$now" -gt 0 ]; then
		mtime=$(date -r "$raw" +%s 2>/dev/null) || mtime=0
		if [ "$mtime" -gt 0 ]; then
			echo $(((now - mtime) / 3600))
			return 0
		fi
	fi
	echo 9999
}

# Cron tick: refresh enabled subs whose refresh_hours elapsed.
sub_cron_tick() {
	for sid in $(sub_list_ids); do
		en=$(uci -q get "rvpn.$sid.enabled")
		[ "$en" = "1" ] || continue
		url=$(uci -q get "rvpn.$sid.url")
		[ -n "$url" ] || continue
		hours=$(uci -q get "rvpn.$sid.refresh_hours")
		[ -n "$hours" ] || hours=12
		case "$hours" in ''|*[!0-9]*) hours=12 ;; esac
		[ "$hours" -ge 1 ] || hours=1
		age=$(sub_hours_since_sync "$sid")
		if [ "$age" -ge "$hours" ]; then
			log "sub cron: refreshing $sid (age=${age}h >= ${hours}h)"
			sub_refresh "$sid" || log "sub cron: $sid failed"
		fi
	done
}
