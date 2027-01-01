# Builds the baseline and compares speed (--baseline).

# The workloads to stream from the baseline. Only the `timed` ones get a speed comparison.
compare_wls=()
for w in "${workloads[@]}"; do [ "${wl_baseline[$w]}" = 0 ] || compare_wls+=("$w"); done
timed() { jq -e 'index("server_latency") or index("smoothness")' <<< "${wl_measures[$1]}" > /dev/null; }

# compare: stream the baseline too. speed: also do timed streams from both builds.
compare=0 speed=0
if [ $baseline = 1 ] && [ ${#compare_wls[@]} -gt 0 ]; then
	compare=1 speed=1
	if [ -z "$watcher" ]; then
		speed=0
		row "Speed vs baseline" skipped "the comparison needs the statistics socket in the Moonshine under test"
	fi
	build base || compare=0
	if [ $compare = 1 ] && [ $speed = 1 ] && ! has_socket base; then
		speed=0
		row "Speed vs baseline" skipped "baseline Moonshine ${label[base/moonshine]} has no statistics socket; pick one that does with --baseline-moonshine REF"
	fi
fi

# bench_streams SIDE: $iterations timed streams per workload and codec, without decoding. moonshine-otel drops the first
# 2 s as warmup.
bench_streams() {
	local side=$1 w codec i before json args d bdir range what_
	[ $speed = 1 ] || return 0
	what_=$(what "$side")
	start_server "$side" $mwork/bench/$side || return 1
	client list > /dev/null 2>&1 || pair_client || return 1
	say "Timing $what_: $iterations streams per workload and codec"
	for w in "${compare_wls[@]}"; do
		timed "$w" || continue
		offered_codecs "${wl_hdr[$w]}"
		range=""
		[ "${wl_hdr[$w]}" = 0 ] || range=" HDR"
		for codec in "${offered[@]}"; do
			d=$mlogs/bench/$side/$(file "$w")/$codec bdir=$mwork/bench/$side/$(file "$w")/$codec
			mkdir -p "$d" "$bdir"
			for i in $(seq "$iterations"); do
				clear_progress
				progress "${wl_title[$w]}, $codec$range: $i/$iterations"
				before=$(results $mwork/bench/$side)
				args=(stream "$w" --codec "$codec" --seconds $((seconds + 2)) --decode none --quit --csv "$d/stream-$i.csv")
				[ "${wl_hdr[$w]}" = 0 ] || args+=(--hdr)
				if ! client "${args[@]}" > "$d/stream-$i.log" 2>&1 || ! json=$(new_result $mwork/bench/$side "$before"); then
					row "Benchmark $what_, ${wl_title[$w]}, $codec" FAIL "see ${d#"$mout"/}/stream-$i.log"
					rm -rf "$bdir"
					break
				fi
				mv "$json" "$bdir/"
				cp "$bdir/$(basename "$json")" "$d/"
				mv "${json%.json}.frames.csv" "$d/" 2>/dev/null || true
			done
			[ ! -d "$bdir" ] || { clear_progress; printf '    %-24s %s\n' "${wl_title[$w]}, $codec$range" "$i streams"; }
		done
	done
	stop_server
}

# verdict_counts COMPARE_MD: "; N improved, M changed" from a compare report's rows, or nothing.
verdict_counts() {
	awk -F'|' 'NF > 7 && !/^\|-/ { v = $8; gsub(/^ +| +$/, "", v); sub(/ \(.*/, "", v); if (v != "" && v != "unchanged" && v != "verdict") n[v]++ }
		END { for (v in n) out = out (out ? ", " : "") n[v] " " v; if (out) printf "; %s", out }' "$1"
}

# Compare both builds' timed streams.
compare_builds() {
	local w codec t b md status verdict result
	for w in "${compare_wls[@]}"; do
		for codec in h264 hevc av1; do
			t=$mwork/bench/test/$(file "$w")/$codec b=$mwork/bench/base/$(file "$w")/$codec
			[ $speed = 1 ] && [ -n "$(ls "$t"/*.json 2>/dev/null)" ] && [ -n "$(ls "$b"/*.json 2>/dev/null)" ] || continue
			md=$mlogs/bench/compare-$(file "$w")-$codec.md
			status=0
			"$watcher" compare "$b" "$t" --format markdown > "$md" 2>&1 || status=$?
			case $status in
			0) verdict="no regression$(verdict_counts "$md")" result=ok ;;
			1) verdict="slower$(verdict_counts "$md")" result=FAIL ;;
			*) verdict="no verdict" result=skipped ;;
			esac
			row "${wl_title[$w]}: speed $codec vs baseline" $result "$verdict (${md#"$out"/})"
		done
	done
}
