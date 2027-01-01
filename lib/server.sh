# Moonshine's config, starting it, and moonshine-otel.

socket=/run/user/0/moonshine/stats.sock watcher=""
has_socket() { [ -f "${dir[$1/moonshine]}/src/stats_socket.rs" ]; }

# set_config FILE KEY=VALUE: set a dotted key in a TOML file. VALUE is a string if it isn't valid TOML, since runlabel
# keeps quotes.
set_config() {
	local f=$1 key=${2%%=*} val=${2#*=} table="" name
	[[ $2 == *=* && $key =~ ^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*$ ]] ||
		die "--moonshine-config takes KEY=VALUE, e.g. stream.video.rate_control=vbr (got '$2')"
	name=${key##*.}
	[ "$name" = "$key" ] || table=${key%.*}
	python3 -c 'import sys, tomllib; tomllib.loads("v = " + sys.argv[1])' "$val" 2>/dev/null || val=$(jq -Rn --arg v "$val" '$v')
	# Top-level keys have to go before the first table.
	awk -v table="$table" -v name="$name" -v line="$name = $val" '
		BEGIN { here = (table == "") }
		/^\[/ {
			if (here && !done) { print line; done = 1 }
			here = ($0 == "[" table "]")
			print
			if (here && !done) { print line; done = 1 }
			next
		}
		here && $0 ~ "^" name "[ \t]*=" { next }
		{ print }
		END { if (!done) printf "%s%s\n", (table == "" ? "" : "\n[" table "]\n"), line }' "$f" > "$f.new"
	mv "$f.new" "$f"
}

# write_config SIDE: write Moonshine's config, with an app for each workload. Prints its path.
write_config() {
	local f=/work/$1-moonshine.toml mps=""
	[ -z "$max_packet_size" ] || mps="max_packet_size = $max_packet_size"
	# jq quotes each argument as a JSON string, which is valid TOML.
	cat > "$f" <<EOF
name = "moonshine-test-headless"
address = "0.0.0.0"
inhibit_sleep = false
application_scanner = []
EOF
	local w
	for w in "${workloads[@]}"; do
		printf '\n[[application]]\ntitle = %s\ncommand = %s\n' "$(jq -Rn --arg w "$w" '$w')" \
			"$(jq -c . <<< "${wl_cmd[$w]}" | sed 's/","/", "/g')" >> "$f"
	done
	# HDR is offered only when the GPU has the formats and the compositor is allowed to use it.
	[ $any_hdr = 0 ] || printf '\n[compositor]\nhdr = true\n' >> "$f"
	[ $serve = 1 ] || ! has_socket "$1" || printf '\n[stats]\nsocket = "%s"\n' "$socket" >> "$f"
	if [ "$base_port" != 47989 ]; then
		cat >> "$f" <<EOF

[webserver]
port = $base_port
port_https = $((base_port - 5))
certificate = "\$HOME/.config/moonshine/cert.pem"
private_key = "\$HOME/.config/moonshine/key.pem"

[stream]
port = $((base_port + 21))

[stream.video]
port = $((base_port + 9))
${mps}

[stream.control]
port = $((base_port + 10))

[stream.audio]
port = $((base_port + 11))
EOF
	fi
	# On the default ports there's no [stream.video] yet.
	[ -z "$max_packet_size" ] || [ "$base_port" != 47989 ] ||
		printf '\n[stream.video]\nmax_packet_size = %s\n' "$max_packet_size" >> "$f"
	local -n overrides=config_$1
	local o
	for o in "${overrides[@]}"; do set_config "$f" "$o"; done
	cp "$f" "$logs/"
	python3 -c 'import sys, tomllib; tomllib.load(open(sys.argv[1], "rb"))' "$f" ||
		die "--moonshine-config left the $1 side's Moonshine config invalid (logs/$(basename "$f"))"
	echo "$f"
}

# Host timings need a Moonshine with a statistics socket.
otel=""
if [ $serve = 0 ]; then
	say "Building moonshine-otel"
	if (cd /usr/share/moonshine-test-headless/moonshine-otel && CARGO_TARGET_DIR=/cache/target/otel-watch \
		cargo build --release -p moonshine-otel) > "$logs/moonshine-otel-build.log" 2>&1; then
		otel=/cache/target/otel-watch/release/moonshine-otel
	else
		row "moonshine-otel" skipped "didn't build: no host timing, telemetry or report card (logs/moonshine-otel-build.log)"
	fi
fi
if [ $serve = 0 ] && has_socket test; then
	watcher=$otel
elif [ $serve = 0 ]; then
	row "Host timing" skipped "Moonshine ${label[test/moonshine]} has no statistics socket"
	[ $any_hdr = 0 ] || row "HDR" skipped "not verified: without the statistics socket, nothing confirms the streams were HDR"
fi
export_args=(--no-export)
# One point a second for the timelines.
[ $traces = 0 ] || export_args=(--otlp-spool /work/spool --metric-interval 1)
# The stream key ties Moonshine's and the client's spans together.
watch_args=()
[ $traces = 0 ] || watch_args=(--stream-key-file /work/stream-key --trace-mode all)
# The client measures its clock offset against this.
clock_port=$((base_port + 22))
clock_pid=""
if [ $traces = 1 ] && [ $serve = 0 ]; then
	gamestream-test-client clock-serve --port "$clock_port" >> "$logs/clock-serve.log" 2>&1 &
	clock_pid=$!
fi

# start_server SIDE RESULTS_DIR: start Moonshine and record its streams. Sets serverinfo.
start_server() {
	local side=$1 config pre
	pre=$(prefix "$side")
	config=$(write_config "$side")
	say "Starting $(what "$side")"
	mkdir -p "$2" /work/spool
	MOONSHINE_LOG=$log_filter "${server[$side]}" "$config" >> "$logs/${pre}moonshine.log" 2>&1 &
	server_pid=$! server_side=$side server_dir=$2 sessions=0
	serverinfo=""
	for _ in $(seq 60); do
		serverinfo=$(curl -sf http://127.0.0.1:$base_port/serverinfo) && break
		kill -0 "$server_pid" 2>/dev/null || break
		sleep 1
	done
	[ -n "$serverinfo" ] || { row "Start $(what "$side")" FAIL "see logs/${pre}moonshine.log"; return 1; }
	if [ -n "$watcher" ] && has_socket "$side"; then
		"$watcher" watch --socket "$socket" --results-dir "$2" "${export_args[@]}" "${watch_args[@]}" \
			>> "$logs/${pre}moonshine-otel.log" 2>&1 &
		watcher_pid=$!
	fi
}

# The spool deletes files after 10 minutes, so copy them as they appear. cp -n would fail on existing files.
if [ $traces = 1 ]; then
	mkdir -p "$logs/otlp"
	(while sleep 15; do cp -r --update=none /work/spool/. "$logs/otlp/" 2>/dev/null || true; done) &
fi

if [ $serve = 1 ]; then
	start_server test /work/server || exit 1
	echo
	echo "Moonshine is serving the workloads as apps: ${workloads[*]}. In Moonlight, add this machine by its address, then type the PIN"
	echo "Moonlight shows here. Ctrl+C stops."
	while read -rp "PIN: " pin; do
		# Moonlight pairs with this fixed unique id.
		curl -sS -X POST http://127.0.0.1:$base_port/submit-pin -d "uniqueid=0123456789ABCDEF&pin=$pin" && echo
	done
	exit 0
fi

# ServerCodecModeSupport bits. HDR needs a 10-bit profile.
declare -A sdr_bit=([h264]=1 [hevc]=256 [av1]=65536) hdr_bit=([h264]=0 [hevc]=512 [av1]=131072) noted
list=${codecs//,/ }
for codec in $list; do [ -n "${sdr_bit[$codec]+set}" ] || die "unknown codec $codec"; done

# offered_codecs HDR: set `offered` to the codecs both Moonshine and the client support, and note the others once.
offered_codecs() {
	local codec want=$1 range="" b
	[ "$want" = 0 ] || range=" HDR"
	offered=()
	for codec in ${list:-h264 hevc av1}; do
		if [ "$want" = 1 ]; then b=${hdr_bit[$codec]}; else b=${sdr_bit[$codec]}; fi
		if (( (supported & b) != 0 )) && client_decodes "$codec" "$want"; then
			offered+=("$codec")
			continue
		fi
		[ -z "${noted[$codec$range]:-}" ] || continue
		noted[$codec$range]=1
		if [ "$want" = 1 ] && [ "$codec" = h264 ]; then
			row "h264$range streams" skipped "HDR streams are HEVC or AV1"
		elif (( (supported & b) == 0 )); then
			row "$codec$range streams" skipped "Moonshine doesn't offer $codec$range on this GPU"
		else
			row "$codec$range streams" skipped "the client's $(jq -r .name <<< "$dec_gpu") doesn't decode $codec$range"
		fi
	done
}
