# Streams the workloads to Nightjar's client (--nightjar).

# Runs where the client is. nightjar-cli can't pair or launch, so this launches the app with the test client's pairing.
# Arguments: KEYS HOST HTTPS_PORT APP MODE HDR TIMEOUT CLI, then CLI's after the URL.
nightjar_session='
keys=$1 base=https://$2:$3 app=$4 mode=$5 hdr=$6 limit=$7 cli=$8
shift 8
get() { curl -sk --max-time 30 --cert "$keys/client.pem" --key "$keys/key.pem" "$base/$1"; }
id=$(get applist | tr -d "\n" | sed "s/<App>/\n&/g" | grep -F "<AppTitle>$app</AppTitle>" | sed "s:.*<ID>\([0-9]*\)</ID>.*:\1:")
[ -n "$id" ] || { echo "Moonshine does not list the app $app"; exit 1; }
reply=$(get "launch?appid=$id&mode=$mode&hdrMode=$hdr&corever=1&rikey=000102030405060708090a0b0c0d0e0f&rikeyid=123")
url=$(printf %s "$reply" | tr -d "\n" | sed -n "s:.*<sessionUrl0>\(.*\)</sessionUrl0>.*:\1:p")
[ -n "$url" ] || { echo "launch failed: $reply"; exit 1; }
timeout "$limit" "$cli" "$url" "$@"
status=$?
get cancel > /dev/null
exit $status
'

# Copy nightjar-cli to the remote and check that it starts there, since its FFmpeg and Opus versions can differ.
nightjar_dir='~/.cache/mth-client/nightjar'
nightjar_remote() {
	local status=0
	mkdir -p /work/nightjar
	cp /usr/local/bin/nightjar-cli /work/nightjar/
	printf %s "$nightjar_session" > /work/nightjar/session.sh
	rsh "mkdir -p $nightjar_dir $remote_out" &&
		tar -C /work/nightjar -c nightjar-cli session.sh |
		ssh "${ssh_opts[@]}" -o BatchMode=yes "$remote" "tar -x -C $nightjar_dir" 2>> "$logs/remote.log" || return 1
	# With no arguments it exits 2.
	rsh "podman run --rm -v $nightjar_dir:/nightjar:ro,Z --entrypoint /nightjar/nightjar-cli $client_image" > /dev/null || status=$?
	[ $status = 2 ]
}

# nightjar_stream WORKLOAD CODEC HDR CSV: one clean stream to nightjar-cli, here or on the remote client.
nightjar_stream() {
	local codec=$2 status=0 args=() opts=(BUTTERPOLLO_TEST_RFI=1 "BUTTERPOLLO_TEST_HOST=$host_addr")
	next_session || return 1
	[ "$3" = 0 ] || codec+=-hdr
	[ -z "$dec_dev" ] || opts+=(BUTTERPOLLO_TEST_HW_DECODER=vaapi "BUTTERPOLLO_TEST_HW_DEVICE=$dec_dev")
	# Nightjar's own video FEC, which the Moonlight client can't ask for, when Moonshine has it.
	[[ $serverinfo != *"<FecGf16Version>1<"* ]] || opts+=(NIGHTJAR_CLI_GF16=1)
	args=("$host_addr" $((base_port - 5)) "$1" "${mw}x${mh}x${mfps}" "$3" $((seconds + 30)))
	local stream_args=("$codec" "$mw" "$mh" "$mfps" "$seconds" "$mkbps")
	if [ -z "$remote" ]; then
		env "${opts[@]}" "BUTTERPOLLO_TEST_TIMING_CSV=$4" \
			sh -c "$nightjar_session" sh /work/keys "${args[@]}" nightjar-cli "${stream_args[@]}"
		return
	fi
	rsh "podman run --rm --network host --device /dev/dri --group-add keep-groups $(printf -- '-e %q ' "${opts[@]}") \
-e BUTTERPOLLO_TEST_TIMING_CSV=/out/nightjar.csv -v mth-client-keys:/keys -v $remote_out:/out:Z -v $nightjar_dir:/nightjar:ro,Z \
--entrypoint sh $client_image /nightjar/session.sh /keys $(printf '%q ' "${args[@]}") /nightjar/nightjar-cli \
$(printf '%q ' "${stream_args[@]}") 2>&1" || status=$?
	rsh "cat $remote_out/nightjar.csv && rm -f $remote_out/nightjar.csv" > "$4" 2>/dev/null || rm -f "$4"
	return $status
}

# nightjar_row NAME LOG CSV STATUS SHOWN: missing frames count against the client if it decodes too slowly.
nightjar_row() {
	local result=ok notes missing decode_p99
	if ! grep -q '^RESULT ' "$2" || [ ! -s "$3" ]; then
		row "$1" FAIL "Nightjar's client didn't stream; see ${2#"$mout"/}" "$5"
		return
	fi
	# Frame numbers that never came, between the first and the last.
	missing=$(awk -F, 'NR > 1 && $1 != "" {if (!n++) first = $1; last = $1} END {print n ? last - first + 1 - n : 0}' "$3")
	# Decode p99 in ms, after 2 s of warmup, when it's over the frame interval.
	decode_p99=$(awk -F, 'NR == 2 {start = $2 + 2000} NR > 1 && $2 >= start {print $4}' "$3" | sort -n |
		awk -v f="$mfps" '{d[NR] = $1} END {p = d[int((NR - 1) * 0.99) + 1]; if (p > 1000 / f) printf "%.1f", p}')
	notes=$(awk -v missing="$missing" '
		# value NAME: the NAME=VALUE on this line.
		function value(name,  i) {
			for (i = 2; i <= NF; i++) if (index($i, name "=") == 1) return substr($i, length(name) + 2)
		}
		/^RESULT / {decoded = value("decoded_frames"); failures = value("failures"); audio = value("audio_packets")}
		/^STEADY / {fps = sprintf(" at %.1f fps", value("fps"))}
		/^STEADY_HOST / {host = sprintf(", host latency p50 %.1f ms, p99 %.1f ms", value("p50_ms"), value("p99_ms"))}
		/^FEC gf16/ {fec = ", GF(2^16) FEC"}
		END {
			printf "%d frames decoded%s, %d missing, %d failures%s%s%s", decoded, fps, missing, failures, host, fec,
				audio ? "" : ", no audio"
		}' "$2")
	if [ -n "$decode_p99" ]; then
		notes+=", client-limited: decode p99 $decode_p99 ms"
		[ "$missing" = 0 ] || result=client
	fi
	[ "$4" = 0 ] || result=FAIL notes+="; see ${2#"$mout"/}"
	row "$1" $result "$notes" "$5"
}

# Stream every workload to nightjar-cli. These are checks only and don't go in the report card.
nightjar_streams() {
	local w codec range label f status watcher="" ldir=$mlogs/nightjar
	if [ -n "$remote" ] && ! nightjar_remote; then
		row "Nightjar" skipped "nightjar-cli doesn't start in $client_image on $remote (logs/remote.log)"
		return 0
	fi
	start_server test "$mwork/server-nightjar" || return 1
	client list > /dev/null 2>&1 || pair_client || { stop_server; return 1; }
	mkdir -p "$ldir"
	for w in "${workloads[@]}"; do
		say "${wl_title[$w]}, Nightjar's client"
		# In an HDR stream nightjar-cli fails every picture that isn't HDR10, and Moonshine sends SDR ones as SDR.
		if jq -e 'index("hdr_transitions")' <<< "${wl_measures[$w]}" > /dev/null; then
			row "Nightjar, ${wl_title[$w]}" skipped "nightjar-cli takes only HDR10 pictures in an HDR stream, and this switches to SDR" "all codecs"
			continue
		fi
		range=""
		[ "${wl_hdr[$w]}" = 0 ] || range=" HDR"
		offered_codecs "${wl_hdr[$w]}"
		for codec in "${offered[@]}"; do
			label="$codec$range"
			progress "$label"
			f=$ldir/$(file "$w")-$codec status=0
			nightjar_stream "$w" "$codec" "${wl_hdr[$w]}" "$f.csv" > "$f.log" 2>&1 || status=$?
			nightjar_row "Nightjar, ${wl_title[$w]}: $label" "$f.log" "$f.csv" $status "$label"
		done
	done
	stop_server
}
