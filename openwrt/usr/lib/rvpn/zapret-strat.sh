#!/bin/sh
# Flowseal strategy catalog → nfqws args for Skvoz.
# Strategies live in /usr/share/rvpn/zapret-strategies/*.strategy
[ "${RVPN_ZAPRET_STRAT_SOURCED:-0}" = "1" ] && return 0
RVPN_ZAPRET_STRAT_SOURCED=1

. /usr/lib/rvpn/common.sh

ZAP_STRAT_DIR=/usr/share/rvpn/zapret-strategies
ZAP_FAKE_DIR=/usr/share/rvpn/fake
ZAP_STRAT_ACTIVE=$RVPN_RUN/zapret.strategy
ZAP_STRAT_ARGS=$RVPN_RUN/zapret.args

zapret_strat_default() {
	# Rostelecom PPPoE: ALT11 (fake+multisplit) beats ALT9 hostfakesplit on YT.
	echo general_alt11
}

zapret_strat_id() {
	id=$(uci_get zapret_strategy)
	[ -n "$id" ] || id=$(zapret_strat_default)
	# sanitize
	echo "$id" | tr -cd 'A-Za-z0-9_-'
}

zapret_strat_list() {
	if [ -f "$ZAP_STRAT_DIR/INDEX" ]; then
		cat "$ZAP_STRAT_DIR/INDEX"
		return 0
	fi
	for f in "$ZAP_STRAT_DIR"/*.strategy; do
		[ -f "$f" ] || continue
		basename "$f" .strategy
	done
}

zapret_strat_file() {
	id=$1
	[ -n "$id" ] || id=$(zapret_strat_id)
	f="$ZAP_STRAT_DIR/${id}.strategy"
	[ -f "$f" ] || return 1
	echo "$f"
}

# Merged hostlist: dpi shipped + user + Flowseal list-general (+ exclude applied via grep -v).
# Written under RVPN_NFQ_RUN so nobody (nfqws) can read it after priv-drop.
zapret_hostlist_build() {
	out=$1
	[ -n "$out" ] || out=$RVPN_NFQ_RUN/dpi.merged
	mkdir -p "$RVPN_NFQ_RUN" 2>/dev/null || true
	chmod 755 "$RVPN_NFQ_RUN" 2>/dev/null || true
	tmp=$RVPN_NFQ_RUN/dpi.build.$$
	: >"$tmp"
	list_domains "$RVPN_RULES/dpi.txt" >>"$tmp" 2>/dev/null || true
	list_domains "$RVPN_DPI_USER" >>"$tmp" 2>/dev/null || true
	fl=$ZAP_STRAT_DIR/lists/list-general.txt
	[ -f "$fl" ] && list_domains "$fl" >>"$tmp"
	# Do not merge list-google here. YouTube/googlevideo must hit the
	# dedicated --new Google profile (google.com CHLO), not max_ru.
	# Single pass: drop list-exclude + list-google (exact or parent apex) and dedup.
	ex=$ZAP_STRAT_DIR/lists/list-exclude.txt
	fg=$ZAP_STRAT_DIR/lists/list-google.txt
	[ -f "$ex" ] || ex=""
	[ -f "$fg" ] || fg=""
	if [ -s "$tmp" ]; then
		awk -v exfile="$ex" -v fgfile="$fg" '
			function load_excl(f, arr,   line) {
				if (f == "") return
				while ((getline line < f) > 0) {
					sub(/#.*/, "", line)
					gsub(/[[:space:]]/, "", line)
					line = tolower(line)
					if (line != "") arr[line] = 1
				}
				close(f)
			}
			function has_suffix(d, arr,   n, a, suf, i) {
				if (d in arr) return 1
				n = split(d, a, ".")
				if (n < 2) return 0
				suf = a[n]
				if (suf in arr) return 1
				for (i = n - 1; i >= 1; i--) {
					suf = a[i] "." suf
					if (suf in arr) return 1
				}
				return 0
			}
			BEGIN {
				load_excl(exfile, excl)
				load_excl(fgfile, excl)
			}
			{
				d = tolower($0)
				if (d == "" || seen[d]++) next
				if (has_suffix(d, excl)) next
				print d
			}
		' "$tmp" >"$out"
	else
		: >"$out"
	fi
	rm -f "$tmp"
	chmod 644 "$out" 2>/dev/null || true
	# keep a copy for UI/debug under private run dir
	cp -f "$out" "$RVPN_RUN/dpi.merged" 2>/dev/null || true
	echo "$out"
}

# Resolve HOSTLIST / FAKE: tokens in strategy → real paths. Writes arg file (one arg/line).
zapret_strat_resolve_args() {
	id=$1
	hl=$2
	[ -n "$hl" ] || hl=$(zapret_hostlist_build)
	sf=$(zapret_strat_file "$id") || {
		log "ERROR: strategy not found: $id"
		return 1
	}
	fake_dir=$ZAP_FAKE_DIR
	[ -d "$fake_dir" ] || fake_dir=/opt/rvpn/fake

	: >"$ZAP_STRAT_ARGS"
	while IFS= read -r line || [ -n "$line" ]; do
		line=$(printf '%s' "$line" | tr -d '\r')
		case "$line" in
		''|\#*) continue ;;
		esac
		# stop at reference section
		case "$line" in
		\#\ ---*) break ;;
		esac
		arg=$line
		# Flowseal .bat uses ^! (caret-escape); nfqws wants literal !
		case "$arg" in
		--dpi-desync-fake-tls=^!*)
			arg="--dpi-desync-fake-tls=!"
			;;
		esac
		case "$arg" in
		--hostlist=HOSTLIST|--hostlist=\"HOSTLIST\")
			arg="--hostlist=$hl"
			;;
		*=FAKE:*)
			key=${arg%%=FAKE:*}
			bin=${arg#*=FAKE:}
			bin=$(printf '%s' "$bin" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
			path="$fake_dir/$bin"
			if [ ! -f "$path" ]; then
				log "WARN: fake missing $bin — skip arg"
				continue
			fi
			arg="${key}=${path}"
			;;
		*=LIST:*)
			# remaining LIST: refs unused in primary profile
			continue
			;;
		--filter-tcp=*)
			# nft already queues 80,443; keep filter for nfqws host matching
			;;
		esac
		printf '%s\n' "$arg" >>"$ZAP_STRAT_ARGS"
	done <"$sf"

	# Always force our qnum/hostlist if strategy omitted hostlist
	if ! grep -q '^--hostlist=' "$ZAP_STRAT_ARGS" 2>/dev/null; then
		printf '%s\n' "--hostlist=$hl" >>"$ZAP_STRAT_ARGS"
	fi
	# Google/YT --new profile: google.com CHLO + fakedsplit (autotune winner on RT PPPoE).
	ghl=$RVPN_NFQ_RUN/list-google.merged
	mkdir -p "$RVPN_NFQ_RUN" 2>/dev/null || true
	: >"$ghl"
	[ -f "$ZAP_STRAT_DIR/lists/list-google.txt" ] && list_domains "$ZAP_STRAT_DIR/lists/list-google.txt" >>"$ghl"
	[ -f "$RVPN_RULES/youtube-domains.txt" ] && list_domains "$RVPN_RULES/youtube-domains.txt" >>"$ghl"
	awk 'NF && !seen[$0]++' "$ghl" >"$ghl.u" && mv "$ghl.u" "$ghl"
	gfake=$fake_dir/tls_clienthello_www_google_com.bin
	if [ -s "$ghl" ] && [ -f "$gfake" ]; then
		{
			printf '%s\n' "--new"
			printf '%s\n' "--filter-tcp=443"
			printf '%s\n' "--hostlist=$ghl"
			printf '%s\n' "--ip-id=zero"
			printf '%s\n' "--dpi-desync=fake,fakedsplit"
			printf '%s\n' "--dpi-desync-repeats=6"
			printf '%s\n' "--dpi-desync-fooling=ts"
			printf '%s\n' "--dpi-desync-fakedsplit-pattern=0x00"
			printf '%s\n' "--dpi-desync-fake-tls=$gfake"
		} >>"$ZAP_STRAT_ARGS"
		log "zapret_google_profile attached ($id)"
	fi
	echo "$id" >"$ZAP_STRAT_ACTIVE"
	return 0
}

# Resolve Flowseal 2.0.0 args for nfqws2 (LuaJIT + multi-strategy profiles).
zapret_strat_resolve_v2_args() {
	id=$1
	hl=$2
	[ -n "$hl" ] || hl=$(zapret_hostlist_build)
	z2dir=/opt/rvpn/zapret2
	[ -f "$z2dir/lua/blobs.lua" ] && [ -f "$z2dir/lua/zapret-lib.lua" ] && \
		[ -f "$z2dir/lua/zapret-antidpi.lua" ] || return 1

	mkdir -p "$RVPN_NFQ_RUN" 2>/dev/null || true
	ghl=$RVPN_NFQ_RUN/list-google.merged
	: >"$ghl"
	[ -f "$ZAP_STRAT_DIR/lists/list-google.txt" ] && list_domains "$ZAP_STRAT_DIR/lists/list-google.txt" >>"$ghl"
	[ -f "$RVPN_RULES/youtube-domains.txt" ] && list_domains "$RVPN_RULES/youtube-domains.txt" >>"$ghl"
	awk 'NF && !seen[$0]++' "$ghl" >"$ghl.u" && mv "$ghl.u" "$ghl"
	chmod 644 "$ghl" 2>/dev/null || true

	: >"$ZAP_STRAT_ARGS"
	printf '%s\n' \
		"--chdir=$z2dir" \
		"--blob=zero4:0x00000000" \
		"--lua-init=@$z2dir/lua/blobs.lua" \
		"--lua-init=@$z2dir/lua/zapret-lib.lua" \
		"--lua-init=@$z2dir/lua/zapret-antidpi.lua" \
		>>"$ZAP_STRAT_ARGS"

	case "$id" in
	general_fake_tls_auto_alt4)
		printf '%s\n' \
			"--name=Youtube" \
			"--filter-tcp=443" \
			"--hostlist=$ghl" \
			"--payload=tls_client_hello" \
			"--lua-desync=fake:blob=zero4:tcp_seq=-10000:tcp_ack=-66000:ip_id=zero:repeats=6" \
			"--lua-desync=fake:blob=fake_default_tls:tls_mod=rnd,dupsid,sni=www.google.com:tcp_seq=-10000:tcp_ack=-66000:ip_id=zero:repeats=5" \
			"--lua-desync=multisplit:pos=sld,sld+3,endhost-1:seqovl=600:seqovl_pattern=tls_google3:ip_id=zero" \
			"--new" \
			"--name=DomainTLS" \
			"--filter-tcp=80,443" \
			"--hostlist=$hl" \
			"--payload=tls_client_hello" \
			"--lua-desync=fake:blob=zero4:tcp_seq=-10000:tcp_ack=-66000:repeats=11" \
			"--lua-desync=fake:blob=fake_default_tls:tls_mod=rnd,dupsid,sni=www.google.com:tcp_seq=-10000:tcp_ack=-66000:repeats=11" \
			"--lua-desync=multidisorder:pos=1,midsld" \
			"--payload=http_req" \
			"--lua-desync=fake:blob=tls_sferum:tcp_seq=-10000:tcp_ack=-66000:repeats=11" \
			"--lua-desync=multidisorder:pos=1,midsld" \
			>>"$ZAP_STRAT_ARGS"
		;;
	*)
		# Flowseal 2.0.0 ALT14 winner on Rostelecom PPPoE
		printf '%s\n' \
			"--name=Youtube" \
			"--filter-tcp=443" \
			"--hostlist=$ghl" \
			"--payload=tls_client_hello" \
			"--lua-desync=fake:blob=zero4:tcp_seq=-10000:tcp_ack=-66000:ip_id=zero:repeats=11" \
			"--lua-desync=fake:blob=fake_default_tls:tls_mod=rnd,dupsid,sni=www.google.com:tcp_seq=-10000:tcp_ack=-66000:ip_id=zero:repeats=7" \
			"--lua-desync=multidisorder:pos=1,sld+2,midsld+2,endhost-3:ip_id=zero" \
			"--new" \
			"--name=DomainTLS" \
			"--filter-tcp=80,443" \
			"--hostlist=$hl" \
			"--payload=tls_client_hello,http_req" \
			"--lua-desync=fake:blob=stun2:tcp_seq=-10000:tcp_ack=-66000:repeats=3" \
			"--lua-desync=fake:blob=tls_sochi_park:tcp_seq=-10000:tcp_ack=-66000:repeats=6" \
			"--lua-desync=multidisorder:pos=1,midsld" \
			>>"$ZAP_STRAT_ARGS"
		;;
	esac
	log "zapret2 profile attached ($id -> ALT14/Flowseal2)"
	echo "$id" >"$ZAP_STRAT_ACTIVE"
	return 0
}

zapret_strat_set() {
	id=$1
	[ -n "$id" ] || return 1
	zapret_strat_file "$id" >/dev/null || return 1
	uci set rvpn.main.zapret_strategy="$id"
	uci commit rvpn
	log "zapret strategy → $id"
	echo "$id"
}

zapret_strat_json() {
	cur=$(zapret_strat_id)
	echo -n '{"ok":1,"current":"'
	printf '%s' "$(json_escape "$cur")"
	echo -n '","strategies":['
	sep=
	for id in $(zapret_strat_list); do
		printf '%s"%s"' "$sep" "$(json_escape "$id")"
		sep=,
	done
	echo -n '],"pending_sync":'
	if [ -f "$RVPN_RUN/zapret_sync.pending" ]; then
		echo -n '1'
	else
		echo -n '0'
	fi
	echo -n ',"last_test":'
	if [ -f "$RVPN_RUN/zapret_test.json" ]; then
		# already one-line json object
		tr -d '\n\r' <"$RVPN_RUN/zapret_test.json"
	else
		echo -n 'null'
	fi
	echo '}'
}
