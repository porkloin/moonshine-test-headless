# Streams the workloads to the test client.

verbose=()
[[ ! $log_filter =~ debug|trace ]] || verbose=(--verbose)
# Each session holds a Wayland socket until Moonshine exits, and there are only 32.
max_sessions=30
# next_session: restart Moonshine if it's running out of sockets.
next_session() {
	if [ "$sessions" -ge $max_sessions ]; then
		stop_server
		start_server "$server_side" "$server_dir" > /dev/null || return 1
		client list > /dev/null 2>&1 || pair_client > /dev/null || return 1
	fi
	sessions=$((sessions + 1))
}
client() {
	if [ "$1" = stream ]; then
		local app=$2 a decoding=("${dec_args[@]}")
		shift 2
		# Don't override --decode (the timed streams pass none).
		for a in "$@"; do [ "$a" != --decode ] || decoding=(); done
		# moonlight-common-c treats 127.0.0.1 as remote, so ask for LAN-sized packets.
		local lan=()
		[ "$client_where" != loopback ] || lan=(--packet-size 1392)
		set -- stream "$app" --mode "${mw}x${mh}x${mfps}" --bitrate "$mkbps" "${lan[@]}" "${decoding[@]}" "$@"
		if [ $traces = 1 ] && [ -n "$otel" ]; then
			traced "$@"
			return
		fi
	fi
	# traced calls client again, so only count the session here.
	if [ "$1" = stream ] && [ -n "$server_pid" ]; then next_session || return 1; fi
	if [ -z "$remote" ]; then
		gamestream-test-client --keys /work/keys --host 127.0.0.1 --port "$base_port" "${verbose[@]}" "$@"
		return
	fi
	# Output files go to $remote_out on the remote and get copied back.
	local a prev="" args=() fetch=() status=0 f
	for a in "$@"; do
		case $prev in --json | --csv | --dump | --stats) fetch+=("$a"); a=/out/$(basename "$a") ;; esac
		args+=("$a")
		prev=$a
	done
	rsh "mkdir -p $remote_out && podman run --rm --network host --device /dev/dri --group-add keep-groups \
-v mth-client-keys:/keys -v $remote_out:/out:Z $client_image --keys /keys --host $host_addr --port $base_port ${verbose[*]} \
$(printf '%q ' "${args[@]}")" || status=$?
	for f in "${fetch[@]}"; do
		rsh "cat $remote_out/$(basename "$f") && rm -f $remote_out/$(basename "$f")" > "$f" 2>/dev/null || rm -f "$f"
	done
	return $status
}

# --client-image can make the remote run another client version.
client_version_used() {
	if [ -n "$remote" ] && [ "$client_image" != "$(cat /usr/share/moonshine-test-headless/client-image 2>/dev/null)" ]; then
		echo "$client_image"
	else
		echo "$client_version"
	fi
}

write_versions() {
	local refs
	refs=$(for k in "${!commit[@]}"; do printf '%s\t%s\n' "$k" "${commit[$k]}"; done |
		jq -Rn '[inputs | split("\t") | {key: .[0], value: .[1]}] | from_entries')
	jq -n --arg h "$harness_version" --arg c "$(client_version_used)" --arg o "$otel_version" --argjson code "$refs" \
		--arg f "$(jq -r '.framestamp // "N/A"' <<< "$versions")" \
		--arg n "$([ $nightjar = 0 ] || jq -r '.nightjar // "N/A"' <<< "$versions")" \
		'{"moonshine-test-headless": $h, "gamestream-test-client": $c, "moonshine-otel": $o, framestamp: $f, code: $code}
			+ (if $n != "" then {"nightjar-cli": $n} else {} end)' \
		> "$out/versions.json"
}

run_info() {
	local b k side extra=()
	b=$(basename "$out") b=${b#moonshine-test-}
	run_name="${code_id[test]} · ${b:4:2}-${b:6:2} ${b:9:2}:${b:11:2}Z"
	# Each mode is its own run.
	[ ${#modes[@]} -le 1 ] || run_name+=" · $mlabel"
	info() { "$otel" info --label "run=$run_name" "$@" "${export_args[@]}" >> "$logs/info.log" 2>&1; }
	# machine JSON GPU DRIVER OTHER_GPUS: the same facts for either machine, N/A where the probe had none.
	machine() {
		jq -r --arg gpu "$2" --arg driver "$3" --arg other "$4" '
			def v(x): if x == null or x == "" then "N/A" else x end;
			[
				"machine=" + v([.hostname, .model] | map(select(. != null and . != "")) | join(", ")),
				"cpu=" + v(.cpu), "memory=" + v(if .memory_gb then "\(.memory_gb | floor) GB" else null end),
				"gpu=" + v($gpu), "driver=" + v($driver), "other_gpus=" + v($other),
				"os=" + v(.os), "kernel=" + v(.kernel),
				"network=" + v([.network[]? | if .wifi then "Wi-Fi \(.wifi.standard), \(.wifi.tx_mbps | floor) Mb/s"
					else (.kind // "") + (if .speed_mbps then ", \(.speed_mbps) Mb/s" else "" end) end] | join("; "))
			] | .[] | "--label", .' <<< "$1"
	}
	local host_other client_gpu client_driver client_other
	host_other=$(jq -r --arg pci "$gpu_pci" '[.gpus[]? | select(.pci != $pci) | .name] | join("; ")' <<< "$host_machine")
	mapfile -t k < <(machine "$host_machine" "$gpu" "$driver (Vulkan)" "$host_other")
	info --label role=host "${k[@]}"
	client_gpu="software decoding" client_driver=""
	if [ -n "$dec_dev" ]; then
		client_gpu=$(jq -r .name <<< "$dec_gpu")
		client_driver="$(jq -r .va_driver <<< "$dec_gpu") (VAAPI)"
	fi
	client_other=$(jq -r --arg dev "$dec_dev" '[.gpus[]? | select(.device != $dev) | .name] | join("; ")' <<< "$client_machine")
	mapfile -t k < <(machine "$client_machine" "$client_gpu" "$client_driver" "$client_other")
	info --label role=client "${k[@]}"
	# Record the route, never an address.
	local route=loopback
	[ "$client_where" = loopback ] || { [[ $host_addr =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]] && route=Tailscale || route=LAN; }
	[ -z "$client_rtt" ] || route+=", ${client_rtt} ms round trip"
	[ -z "${commit[base/moonshine]:-}" ] || extra+=(--label "baseline=${code_id[base]}")
	[ -z "${tier:-}" ] || extra+=(--label "tier=$tier")
	if [ ${#chaos[@]} -gt 0 ]; then extra+=(--label "chaos=${chaos[*]}"); else extra+=(--label "chaos=drop one frame in 120"); fi
	info --label role=run --label "code=${code_id[test]}" --label "ref=${code_ref[test]}" --label "commit=${commit[test/moonshine]}" \
		"${extra[@]}" --label "route=$route" --label "resolution=${mw}x${mh}" --label "fps=$mfps" \
		--label "bitrate=$(awk -v k="$mkbps" 'BEGIN {printf "%g Mb/s", k / 1000}')" --label "seconds=$seconds s" \
		--label "harness_version=$harness_version" --label "client_version=$(client_version_used)" \
		--label "otel_version=$otel_version" \
		${max_packet_size:+--label "max_packet_size=$max_packet_size B"} \
		${config_test[0]:+--label "config=${config_test[*]}"} ${config_base[0]:+--label "baseline_config=${config_base[*]}"}
	write_versions
}

# traced stream ARGS...: a stream with telemetry from both ends.
traced() {
	local key stats=/work/client-stats.jsonl reader="" status=0 a prev="" kind=clean labels=()
	for a in "$@"; do
		case $prev in --codec) labels+=(--label "codec=$a") ;; --decode) [ "$a" != none ] || kind=bench ;; esac
		case $a in --loss-* | --delay | --reorder | --duplicate | --rate) [ $kind = bench ] || kind=loss ;; --click-every) kind=click ;; esac
		prev=$a
	done
	[ -n "$run_name" ] || run_info
	# Not $side: that's left over from an earlier loop.
	local on=${server_side:-test}
	labels+=(--label "workload=$2" --label "stream=$kind" --label "run=$run_name" --label "side=$on"
		--label "code=${code_id[$on]}" --label "ref=${code_ref[$on]}" --label "commit=${commit[$on/moonshine]:0:7}")
	[ -z "${wl_load[$2]:-}" ] || labels+=(--label "load=${wl_load[$2]}")
	key=$(cat /proc/sys/kernel/random/uuid)
	echo "$key" > /work/stream-key
	rm -f "$stats"
	if [ -z "$remote" ]; then
		"$otel" client "$stats" --stream-key "$key" --warmup "${wl_warmup[$2]:-0}" "${labels[@]}" "${export_args[@]}" >> "$logs/client-traces.log" 2>&1 &
		reader=$!
	fi
	# The app appends to its log, so clear it first.
	local app_reader=""
	if [ "${wl_log[$2]:-0}" = 1 ]; then
		rm -f /work/app-events.jsonl
		"$otel" app /work/app-events.jsonl --stream-key "$key" "${labels[@]}" "${export_args[@]}" >> "$logs/app-traces.log" 2>&1 &
		app_reader=$!
	fi
	traces=0 client "$@" --stats "$stats" --clock "$host_addr:$clock_port" || status=$?
	if [ -n "$app_reader" ]; then
		kill -TERM "$app_reader" 2>/dev/null
		wait "$app_reader" 2>/dev/null
	fi
	if [ -n "$reader" ]; then
		kill -TERM "$reader" 2>/dev/null
		wait "$reader" 2>/dev/null
	elif [ -s "$stats" ]; then
		"$otel" client "$stats" --stream-key "$key" --warmup "${wl_warmup[$2]:-0}" --once "${labels[@]}" "${export_args[@]}" >> "$logs/client-traces.log" 2>&1
	fi
	return $status
}

# client_uniqueid: the id the client pairs with.
client_uniqueid() {
	if [ -n "$remote" ]; then
		rsh "podman run --rm -v mth-client-keys:/keys --entrypoint cat $client_image /keys/uniqueid.dat" 2>/dev/null
	else
		cat /work/keys/uniqueid.dat 2>/dev/null
	fi
}

# gpu_busy_start FILE: log how busy the GPU is every 200 ms, if the driver reports it.
busy_files=(/sys/class/drm/card*/device/gpu_busy_percent)
sampler_pid=""
gpu_busy_start() {
	sampler_pid=""
	if [ -r "${busy_files[0]}" ]; then
		(
			echo "ms,busy"
			while :; do
				b=0
				for f in "${busy_files[@]}"; do v=$(cat "$f" 2>/dev/null || echo 0); [ "$v" -le "$b" ] || b=$v; done
				echo "$(date +%s%3N),$b"
				sleep 0.2
			done
		) > "$1" 2>/dev/null &
		sampler_pid=$!
	elif command -v nvidia-smi > /dev/null 2>&1; then
		(echo "ms,busy"; nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits -lms 200 |
			awk '{printf "%d,%d\n", NR * 200, $1; fflush()}') > "$1" 2>/dev/null &
		sampler_pid=$!
	fi
}
gpu_busy_stop() {
	[ -n "$sampler_pid" ] || return 0
	kill "$sampler_pid" 2>/dev/null || true
	wait "$sampler_pid" 2>/dev/null || true
	sampler_pid=""
}

# results DIR: how many stream results moonshine-otel has written there.
results() { local f=("$1"/*.json); [ -e "${f[0]}" ] && echo ${#f[@]} || echo 0; }

# new_result DIR BEFORE: wait for the last stream's result and print its path.
new_result() {
	for _ in $(seq 30); do
		[ "$(results "$1")" -gt "$2" ] && break
		sleep 0.5
	done
	[ "$(results "$1")" -gt "$2" ] || return 1
	ls -t "$1"/*.json | head -1
}

# Pair with PIN 0000, submitting it on Moonshine's localhost-only endpoint.
pair_client() {
	say "Pairing the test client"
	(client pair 0000 >> "$mlogs/pair.log" 2>&1) &
	local pair_pid=$!
	local id=""
	for _ in $(seq 50); do id=$(client_uniqueid) && [ -n "$id" ] && break; sleep 0.2; done
	sleep 1
	curl -sf -X POST http://127.0.0.1:$base_port/submit-pin -d "uniqueid=$id&pin=0000" \
		>> "$mlogs/pair.log" 2>&1 || true
	wait $pair_pid || { row "Pair" FAIL "see logs/pair.log"; return 1; }
}

loss_label() { if [ ${#chaos[@]} -gt 0 ]; then echo "${chaos[*]}"; else echo "packet loss"; fi; }

# At least 30 s: the median from fewer clicks wanders by milliseconds.
click_every=300
click_seconds=$(( seconds > 30 ? seconds : 30 ))

# click_row NAME CLIENT_JSON [SHOWN]: ok when 90% of clicks flashed and every picture decoded.
click_row() {
	local notes result=ok
	notes=$(jq -r 'def ms: if . == null then "n/a" else (. * 10 | round / 10 | tostring) + " ms" end;
		"click to flash median \(.click_ms_p50 | ms), p95 \(.click_ms_p95 | ms); \(.click_flashes) of \(.clicks) clicks flashed"
		+ (if .click_ms_p50 != null and .click_ms_p95 > 3 * .click_ms_p50 then "; slow tail: p95 over 3× the median, \(.missing) frames missing" else "" end)' "$2")
	[ "$(jq '.click_flashes > 0 and .click_missed * 10 <= .clicks and .decode_errors + .corrupt == 0' "$2")" = true ] ||
		result=FAIL
	local short
	short=$(jq -r 'def ms: if . == null then "n/a" else (. * 10 | round / 10 | tostring) + " ms" end;
		"median \(.click_ms_p50 | ms), p95 \(.click_ms_p95 | ms), \(.click_flashes)/\(.clicks) flashed"' "$2")
	row "$1" $result "$notes" "${3:-}" "$short"
}

# client_kf counts the keyframes the client asked for because of its own trouble. Older clients don't report them.
client_jq='def client_kf: (.idr_requests_client_queue // 0) + (.idr_requests_client_decoder // 0);
	def limited: .decode_ms_p99 != null and .decode_ms_p99 > $interval;
	def client_notes: (if client_kf > 0 then "; the client asked for \(client_kf) keyframes itself (decode queue overflowed \(.idr_requests_client_queue), decoder failed \(.idr_requests_client_decoder))" else "" end)
		+ (if limited then "; client-limited: decode p99 \(.decode_ms_p99 * 10 | round / 10) ms, over the \($interval * 10 | round / 10) ms frame interval" else "" end);'

# stream_row NAME CLIENT_JSON [WARMUP_S [SHOWN]]
stream_row() {
	local notes result=ok why
	notes=$(jq -r "$client_jq"'def s: . / 1000 * 10 | round / 10;
		(if .dropped_frames > 0 then "\(.dropped_frames) frames dropped on purpose; " elif .dropped_packets > 0 then "\(.dropped_packets) packets dropped on purpose; " else "" end)
		+ "\(.frames) frames at \(.fps * 10 | round / 10) fps, \(.missing) missing, \(.idr) keyframes"
		+ (if .dropped_frames + .dropped_packets + .rfi_requests > 0 then ", \(.rfi_requests) RFI requests, \(.recovery_frames) recovery frames" else "" end)
		+ (if .decode_errors + .corrupt > 0 then ", \(.decode_errors) decode errors, \(.corrupt) corrupt" else "" end)
		+ ", \(.stalls) freezes (\(.stalled_ms | s) s of \(.seconds * 10 | round / 10) s frozen)"
		+ client_notes
		+ (if .picture_checked != null then "; picture: \(.picture_corrupt) corrupt of \(.picture_checked) checked"
			+ (if .picture_unreadable > 0 then ", \(.picture_unreadable) unreadable" else "" end)
			+ (if .picture_recovery_corrupt_max > 0 then ", corrupt \(.picture_recovery_corrupt_max) frames after a recovery" else "" end)
			+ (if (.picture_wrong_size // 0) > 0 then ", decoded at \(.picture_decoded_width)x\(.picture_decoded_height) (rows the encoder padded, which clients also show)" else "" end)
			+ (if (.picture_skipped // 0) > 0 then ", \(.picture_skipped) unchecked" else "" end)
			else "" end)' --argjson interval "$(awk -v f="$mfps" 'BEGIN {print 1000 / f}')" "$2")
	why=$(jq -r '[if .frames == 0 then "no frames" else empty end,
		if .decode_errors + .corrupt > 0 then "pictures that didn'"'"'t decode" else empty end,
		if .stalled_ms >= .seconds * 500 then "frozen half the stream or more" else empty end,
		if .picture_checked != null and .picture_unreadable * 2 >= .picture_checked then "picture not readable as framestamp'"'"'s" else empty end,
		if .picture_checked != null and .dropped_frames + .dropped_packets == 0 and .picture_corrupt > 0 then "corrupt pictures with nothing lost" else empty end,
		if .picture_checked != null and .picture_recovery_corrupt_max > 1 then "still corrupt \(.picture_recovery_corrupt_max) frames after a recovery" else empty end] | join(", ")' "$2")
	# If the client caused the freezing, don't fail the host.
	if [ -n "$why" ] && [ "$why" = "frozen half the stream or more" ] &&
		[ "$(jq --argjson interval "$(awk -v f="$mfps" 'BEGIN {print 1000 / f}')" "$client_jq"' client_kf > 0 or limited' "$2")" = true ]; then
		result=client notes="$why, caused by the client: $notes"
	elif [ -n "$why" ]; then
		result=FAIL notes="$why: $notes"
	fi
	[ "${3:-0}" = 0 ] || notes+=" (the whole stream; the report card leaves out its first $3 s, while the workload starts)"
	local short
	short=$(jq -r "$client_jq"'def r1: . * 10 | round / 10;
		def pad(n): tostring | (" " * ([n - length, 0] | max)) + .;
		"\(.fps | r1 | pad(5)) fps \(.missing | pad(4)) missing \(.idr | pad(3)) keyframes \(.stalled_ms / 1000 | r1 | pad(4)) s frozen"
		+ (if .dropped_frames + .dropped_packets + .rfi_requests > 0 then "  \(.rfi_requests) RFI, \(.recovery_frames) recovery frames" else "" end)
		+ (if .picture_checked != null then "  picture: \(.picture_corrupt) corrupt" else "" end)
		+ (if .decode_errors + .corrupt > 0 then "  \(.decode_errors + .corrupt) decode errors" else "" end)
		+ (if limited then "  client-limited" else "" end)' --argjson interval "$(awk -v f="$mfps" 'BEGIN {print 1000 / f}')" "$2")
	[ -z "$why" ] || short="$why: $short"
	row "$1" $result "$notes" "${4:-}" "$short"
}

# file WORKLOAD: a file-name-safe form of its id.
file() { echo "${1//[^A-Za-z0-9.-]/_}"; }

# battery_streams SIDE: stream every workload in every codec, with a check for each.
battery_streams() {
	local side=$1 w whdr range codec run label name before f args status sj sf json gb sfx="" ldir=$mlogs srv=$mwork/server heading=
	[ "$side" = test ] || { sfx=", baseline" ldir=$mlogs/baseline srv=$mwork/server-base; }
	start_server "$side" "$srv" || return 1
	supported=$(sed -n 's:.*<ServerCodecModeSupport>\([0-9]*\)</ServerCodecModeSupport>.*:\1:p' <<< "$serverinfo")
	supported=${supported:-0}
	if [ $stream = 0 ] || [ ${#workloads[@]} -eq 0 ]; then stop_server; return 0; fi
	if [ -n "$remote" ] && ! rsh "! command -v bash > /dev/null || timeout 5 bash -c '</dev/tcp/$host_addr/$base_port'" 2>/dev/null; then
		row "Remote client" FAIL "$remote can't reach Moonshine at $host_addr:$base_port: open $((base_port - 5)), $base_port, $((base_port + 21))/tcp and $((base_port + 9))-$((base_port + 11))/udp to it (firewall, tailnet grant, or the run-remote label)"
		stop_server
		return 1
	fi
	client list > /dev/null 2>&1 || pair_client || { stop_server; return 1; }
	mkdir -p "$ldir/timing"
	for w in "${workloads[@]}"; do
		[ "$side" = test ] || [ "${wl_baseline[$w]}" = 1 ] || continue
		whdr=${wl_hdr[$w]} range=""
		[ "$whdr" = 0 ] || range=" HDR"
		offered_codecs "$whdr"
		for codec in "${offered[@]}"; do
			for run in ${wl_streams[$w]}; do
				label="$codec$range"
				case $run in loss) label+=", $(loss_label)" ;; click) label+=", clicks" ;; esac
				name="${wl_title[$w]}: $label$sfx"
				[ "$heading" = "$w" ] || { say "${wl_title[$w]}$sfx"; heading=$w; }
				progress "$label"
				before=$(results "$srv")
				f=$ldir/$(file "$w")-$codec-$run
				# --quit ends the session, so the next stream starts a new one in its own codec.
				args=(stream "$w" --codec "$codec" --quit --json "$f.json" --csv "$f.csv")
				[ -z "${wl_client[$w]}" ] || mapfile -t -O "${#args[@]}" args <<< "${wl_client[$w]}"
				case $run in
				clean) args+=(--seconds "$seconds") ;;
				loss)
					args+=(--seconds "$seconds")
					# Drop by frame number so both builds lose the same frames. --seed comes first so --chaos can override it.
					args+=(--seed 1)
					if [ ${#chaos[@]} -gt 0 ]; then args+=("${chaos[@]}"); else args+=(--loss-frame-every 120); fi
					;;
				click) args+=(--seconds "$click_seconds" --click-every "$click_every") ;;
				*) die "workload $w asks for a stream '$run'; streams are clean, loss and click" ;;
				esac
				[ "$whdr" = 0 ] || args+=(--hdr)
				status=0 gb=""
				[ "$run" != clean ] || { gb=$f.gpu.csv; gpu_busy_start "$gb"; }
				client "${args[@]}" > "$f.log" 2>&1 || status=$?
				gpu_busy_stop
				if [ $status != 0 ] || [ ! -s "$f.json" ]; then
					row "$name" FAIL "the client stopped early; see ${f#"$mout"/}.log" "$label"
					continue
				fi
				if [ $run = click ]; then click_row "$name" "$f.json" "$label"; else stream_row "$name" "$f.json" "${wl_warmup[$w]}" "$label"; fi
				stream_row_index=$((${#rows[@]} - 1))
				sj="" sf=""
				if [ -n "$watcher" ] && json=$(new_result "$srv" "$before"); then
					sj=$ldir/timing/$(file "$w")-$codec-$run.json sf=${sj%.json}.frames.csv
					cp "$json" "$sj"
					cp "${json%.json}.frames.csv" "$sf" 2>/dev/null || sf=""
					# Check that Moonshine streamed what was asked for.
					if [ "$whdr" = 1 ] && [ "$(jq '.runs[0].config.hdr' "$sj")" != true ]; then
						row "$name" FAIL "asked for HDR, Moonshine streamed SDR" "$label"
					fi
					# The bitrate can be lower, since Moonshine may fit FEC and audio inside it.
					got=$(jq -r '.runs[0].config | "\(.width)x\(.height)@\(.target_fps) \(.bitrate / 1000 | floor)"' "$sj")
					kbps=${got#* }
					if [ "${got% *}" != "$mlabel" ] || ! [ "$kbps" -le "$mkbps" ] 2> /dev/null ||
						[ "$((kbps * 10))" -lt "$mkbps" ]; then
						row "$name" FAIL "asked for $mlabel at $mkbps kb/s, Moonshine streamed ${got% *} at $kbps kb/s" "$label"
					elif [ "$kbps" -lt "$mkbps" ]; then
						rows[stream_row_index]+="; video encoded at $kbps of the $mkbps kb/s asked for"
					fi
				fi
			done
		done
	done
	stop_server
}
