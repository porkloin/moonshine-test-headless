# The results folder, the checks and the summary.

[ -d /results ] || die "/results isn't mounted: start it with 'podman container runlabel run ...'"
slug=""
for p in "${projects[@]}"; do
	case ${kind[test/$p]} in
	default) slug+=-$p ;;
	local) slug+=-$p-local ;;
	*) slug+=-$p-$(printf %s "${label[test/$p]#\#}" | cut -c1-12 | tr -c 'A-Za-z0-9.\n' -) ;;
	esac
done
out=/results/moonshine-test-$(date -u +%Y%m%d-%H%M%S)$slug
logs=$out/logs
mkdir -p "$logs"
# run.log leaves out color and progress lines.
exec > >(tee >(sed -u -e 's/.*\r//' -e 's/\x1b\[[0-9;]*[A-Za-z]//g' >> "$logs/run.log")) 2>&1

rows=()      # "name|result|notes"
failed=0
# row NAME RESULT NOTES [SHOWN_NAME [SHOWN_NOTES]]: add a check. The terminal shows the SHOWN_ versions if given.
row() {
	rows+=("$1|$2|$3")
	[ "$2" != FAIL ] || failed=1
	local c=""
	case $2 in ok) c=$c_ok ;; FAIL) c=$c_fail ;; *) c=$c_warn ;; esac
	clear_progress
	printf '    %-24s %s%-8s%s %s\n' "${4:-$1}" "$c" "$2" "$c_off" "${5-$3}"
}

server_pid="" watcher_pid="" sessions=0
stop_server() {
	local pid
	# moonshine-otel first, so it can finish writing its last result.
	for pid in "$watcher_pid" "$server_pid"; do
		[ -n "$pid" ] || continue
		kill "$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || true
	done
	server_pid="" watcher_pid=""
}

# The checks as a Markdown table.
checks_md() {
	local r name result notes
	echo "**Checks**"
	echo
	echo "| Check | Result | Notes |"
	echo "|---|---|---|"
	for r in "${rows[@]}"; do
		IFS='|' read -r name result notes <<< "$r"
		echo "| $name | $result | $notes |"
	done
}

# The current mode. mout is its results folder, mlogs the logs in it and mwork its working files.
run_name=""
mw="" mh="" mfps="" mkbps="" mkbps_from="" mlabel="" mout=$out mlogs=$logs mwork=/work mode_open=0 modes_done=0
summary_args=()
modes=()

# Write the mode's summary.md, from the telemetry if there is any, otherwise just the checks.
finish_mode() {
	mode_open=0
	# Preflight failures get here before /work exists.
	mkdir -p "$mwork"
	checks_md > "$mwork/checks.md"
	if [ $traces = 1 ] && [ -d /work/spool ]; then mkdir -p "$logs/otlp" && { cp -r --update=none /work/spool/. "$logs/otlp/" || true; }; fi
	if [ -n "${otel:-}" ] && [ -n "$run_name" ] &&
		"$otel" summary "$logs/otlp" --run "$run_name" --notes "$mwork/checks.md" --out "$mout/summary.md" \
			--queries /usr/share/moonshine-test-headless/test-runs-queries.json --targets "$targets" \
			--prometheus /usr/local/bin/prometheus "${summary_args[@]}" > "$mlogs/summary.log" 2>&1; then
		:
	else
		{
			echo "### Moonshine test: ${code_id[test]:-}"
			echo
			if [ $traces = 0 ]; then echo "Run with --no-traces, so this has the checks only."
			elif [ -z "${otel:-}" ]; then echo "moonshine-otel didn't build (logs/moonshine-otel-build.log), so this has the checks only."
			elif [ -z "$run_name" ]; then echo "No stream was recorded, so this has the checks only."
			else echo "The summary didn't come out of the telemetry (${mlogs#"$out"/}/summary.log), so this has the checks only."; fi
			echo
			cat "$mwork/checks.md"
		} > "$mout/summary.md"
	fi
	modes_done=$((modes_done + 1))
}

cleanup() {
	stop_server
	[ -z "${clock_pid:-}" ] || kill "$clock_pid" 2>/dev/null || true
	[ -z "${remote:-}" ] || ssh "${ssh_opts[@]}" -O exit "$remote" 2>/dev/null || true
	if [ $mode_open = 1 ] || [ $modes_done = 0 ]; then finish_mode; fi
	# Join the modes' summaries.
	if [ ${#modes[@]} -gt 1 ]; then
		local m
		for m in "${modes[@]}"; do
			mode_parts "$m"
			[ ! -s "$out/$(mode_dir)/summary.md" ] || { cat "$out/$(mode_dir)/summary.md"; echo; }
		done > "$out/summary.md"
	fi
	clear_progress
	(cd "$out" && tar -czf results.tar.gz --exclude=results.tar.gz -- *)
	local dir attach=results.tar.gz
	dir=$(basename "$out")
	# GitHub's attachment limit is 25 MB.
	if [ "$(stat -c %s "$out/results.tar.gz")" -gt 25000000 ] && [ -n "${otel:-}" ] && [ -d "$logs/otlp" ]; then
		attach=$(compact_bundle) || attach=results.tar.gz
	fi
	echo
	echo "${c_head}Results${c_off} in $dir/"
	echo "  summary.md        paste it into the pull request"
	if [ "$attach" = results.tar.gz ]; then
		echo "  results.tar.gz    and attach this (everything, with the telemetry)"
	else
		echo "  $attach    and attach this (results.tar.gz is over GitHub's 25 MB)"
	fi
	echo "  ${c_dim}open in Grafana:  podman container runlabel run ghcr.io/porkloin/moonshine-test-headless:view $dir/$attach${c_off}"
}

# Make a smaller results-compact.tar.gz, without traces if it's still over 25 MB. Prints its name.
compact_bundle() {
	local c=/work/otlp-compact name=results-compact.tar.gz
	rm -rf "$c"
	"$otel" compact "$logs/otlp" "$c" > /dev/null 2>&1 || return 1
	# Swap logs/otlp for the compacted spool.
	local f files=()
	for f in "$out"/*; do [[ $f == */results*.tar.gz ]] || files+=("${f#"$out"/}"); done
	pack() { tar -czf "$out/$1" --exclude='results*.tar.gz' --exclude=logs/otlp --transform 's,^otlp-compact,logs/otlp,' \
		-C "$out" "${files[@]}" -C /work otlp-compact; }
	pack "$name" || return 1
	if [ "$(stat -c %s "$out/$name")" -gt 25000000 ]; then
		find "$c" -name '*.traces.pb' -delete
		rm -f "$out/$name"
		name=results-compact-no-traces.tar.gz
		pack "$name" || return 1
	fi
	rm -rf "$c"
	echo "$name"
}
trap cleanup EXIT
