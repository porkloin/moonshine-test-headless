# The workloads and modes to stream.

# GravityMark's license doesn't allow redistribution, so it's downloaded here and the user accepts its license.
gravitymark_version=1.89
gravitymark_sha256=de090c7b9e40f10f225d9393f2cf73a660ad4edc21f6b333eea3190a8722e005
gravitymark_dir=/cache/apps/gravitymark-$gravitymark_version

install_gravitymark() {
	[ -x "$gravitymark_dir/bin/GravityMark.x64" ] && return 0
	local installer=/cache/apps/GravityMark_$gravitymark_version.run
	mkdir -p /cache/apps
	if ! echo "$gravitymark_sha256  $installer" | sha256sum -c --quiet >/dev/null 2>&1; then
		say "Downloading GravityMark $gravitymark_version"
		curl -fL --progress-bar -o "$installer.part" "https://tellusim.com/download/GravityMark_$gravitymark_version.run" ||
			die "GravityMark didn't download"
		echo "$gravitymark_sha256  $installer.part" | sha256sum -c --quiet || die "GravityMark's download doesn't match its checksum"
		mv "$installer.part" "$installer"
	fi
	if [ $accept_gravitymark = 0 ]; then
		# Time out so a run with nobody at the terminal doesn't wait forever.
		say "GravityMark's license"
		LC_ALL=C awk '/^licensetxt="/ {f = 1} f {print} f && /"$/ {exit}' "$installer" |
			sed '1s/^licensetxt="//; $s/"$//' | fold -s -w 118
		local answer=""
		read -r -t 600 -p $'\nType y to accept GravityMark\'s license and install it: ' answer || true
		[ "$answer" = y ] ||
			die "GravityMark's license wasn't accepted (without a terminal, add --accept-gravitymark-license to accept it)"
	fi
	say "Installing GravityMark"
	rm -rf "$gravitymark_dir"
	echo y | sh "$installer" --noexec --nox11 --target "$gravitymark_dir" > "$logs/gravitymark-install.log" 2>&1 || true
	[ -x "$gravitymark_dir/bin/GravityMark.x64" ] || { rm -rf "$gravitymark_dir"; die "GravityMark wasn't installed (license not accepted?)"; }
}

# Workloads come from --app and --app-command, or else the tier.
[ -r "$battery" ] || die "can't read the battery file $battery"
[ -z "$targets" ] || jq -e '.metrics' "$targets" > /dev/null 2>&1 || die "$targets isn't a targets file (needs metrics)"
jq -e '.workloads and .tiers' "$battery" > /dev/null 2>&1 || die "$battery isn't a battery (needs workloads and tiers)"
if [ ${#apps[@]} -eq 0 ] && [ -z "$app_command" ]; then
	tier=${tier:-standard}
	mapfile -t apps < <(jq -r --arg t "$tier" '.tiers[$t][]?' "$battery")
	[ ${#apps[@]} -gt 0 ] || die "no tier '$tier' in $battery ($(jq -r '.tiers | keys | join(", ")' "$battery"))"
fi
declare -A wl_log wl_title wl_load wl_warmup wl_hdr wl_streams wl_measures wl_switch wl_baseline wl_cmd wl_client
workloads=() any_hdr=$hdr

# add_workload ID JSON COMMAND...: register a workload from its battery entry (JSON) and the command it runs.
add_workload() {
	local id=$1 def=$2
	shift 2
	workloads+=("$id")
	wl_title[$id]=$(jq -r '.title // empty' <<< "$def") wl_title[$id]=${wl_title[$id]:-$id}
	wl_load[$id]=$(jq -r '.load // ""' <<< "$def")
	wl_warmup[$id]=$(jq -r '.warmup_s // 0' <<< "$def")
	wl_hdr[$id]=$(jq -r --argjson force "$hdr" 'if .hdr == true or $force == 1 then 1 else 0 end' <<< "$def")
	wl_streams[$id]=$(jq -r '(.streams // ["clean"]) | join(" ")' <<< "$def")
	wl_measures[$id]=$(jq -c '.measures // ["correctness", "smoothness", "server_latency", "loss_recovery", "bitrate"]' <<< "$def")
	wl_switch[$id]=$(jq -r '.switch_every_s // empty' <<< "$def")
	wl_baseline[$id]=$(jq -r 'if .baseline == true then 1 else 0 end' <<< "$def")
	# One option per line.
	wl_client[$id]=$(jq -r '(.client_args // [])[]' <<< "$def")
	# The app reader follows this log.
	wl_log[$id]=$(jq -r 'if .log == true then 1 else 0 end' <<< "$def")
	if [ $traces = 1 ] && [ "${wl_log[$id]}" = 1 ]; then set -- "$@" --log /work/app-events.jsonl; fi
	wl_cmd[$id]=$(printf '%s\n' "$@" | jq -R . | jq -sc .)
	[ "${wl_hdr[$id]}" = 0 ] || any_hdr=1
}

for a in "${apps[@]}"; do
	base_id=${a%%:*}
	# gravitymark:4m is gravitymark with 4m asteroids; clickflash:no-vsync is its own entry.
	def=$(jq -c --arg a "$a" --arg b "$base_id" '.workloads[$a] // .workloads[$b] // empty' "$battery")
	[ -n "$def" ] || die "unknown workload '$a': $(jq -r '.workloads | keys | join(", ")' "$battery") (or --app-command)"
	mapfile -t cmd < <(jq -r --argjson h "$hdr" 'if $h == 1 and .command_hdr then .command_hdr[] else .command[] end' <<< "$def")
	if [ "${cmd[0]}" = "@gravitymark" ]; then
		asteroids=${a#gravitymark}; asteroids=${asteroids#:}; asteroids=${asteroids:-1m}
		[[ $asteroids =~ ^[0-9]+[km]?$ ]] || die "gravitymark asteroid count looks like 200k or 4m, not '$asteroids'"
		install_gravitymark
		# Moonshine sets these to the stream's size.
		cmd=(bash -c "cd $gravitymark_dir/bin && LD_LIBRARY_PATH=. exec ./GravityMark.x64 -vulkan -fullscreen 1 \
-width \${MOONSHINE_CLIENT_WIDTH:-1920} -height \${MOONSHINE_CLIENT_HEIGHT:-1080} -vsync 0 -asteroids $asteroids \
-nosensors 1 -fps 0 -info 0")
		def=$(jq -c --arg t "GravityMark $gravitymark_version, $asteroids asteroids" '.title = $t' <<< "$def")
	fi
	[ -z "${wl_title[$a]:-}" ] || die "workload '$a' given twice"
	add_workload "$a" "$def" "${cmd[@]}"
done
if [ -n "$app_command" ]; then
	add_workload custom "$(jq -cn --arg t "custom: $app_command" '{title: $t, baseline: true}')" bash -c "$app_command"
fi
# --loss adds a loss stream after the clean one.
if [ -n "$loss" ]; then
	if [ "$loss" != all ]; then
		for w in ${loss//,/ }; do
			[ -n "${wl_title[$w]:-}" ] || die "--loss $w: not a workload of this run (${workloads[*]})"
			[[ " ${wl_streams[$w]} " == *" clean "* ]] || die "--loss $w: it has no clean stream to lose packets from"
		done
	fi
	for w in "${workloads[@]}"; do
		[ "$loss" = all ] || [[ ",$loss," == *",$w,"* ]] || continue
		[[ " ${wl_streams[$w]} " != *" loss "* && " ${wl_streams[$w]} " == *" clean "* ]] || continue
		wl_streams[$w]=${wl_streams[$w]/clean/clean loss}
	done
fi
loss_wls=()
for w in "${workloads[@]}"; do [[ " ${wl_streams[$w]} " != *" loss "* ]] || loss_wls+=("$w"); done
[ ${#chaos[@]} -eq 0 ] || [ ${#loss_wls[@]} -gt 0 ] ||
	die "--chaos sets the packet-loss streams' conditions, and this run has none (add --loss, or a workload that has one)"
echo "    workloads: $(IFS=,; echo "${workloads[*]}" | sed 's/,/, /g')"
echo "    packet loss: $( [ ${#loss_wls[@]} -gt 0 ] && (IFS=,; echo "${loss_wls[*]}" | sed 's/,/, /g') || echo "none (--loss adds it)")"

# moonlight_kbps WIDTH HEIGHT FPS: moonlight-qt's getDefaultBitrate.
moonlight_kbps() {
	awk -v w="$1" -v h="$2" -v fps="$3" 'BEGIN {
		n = split("230400 409920 921600 2073600 3686400 8294400", px, " "); split("1 2 5 10 20 40", f, " ")
		p = w * h
		if (p <= px[1]) r = f[1]
		else if (p >= px[n]) r = f[n]
		else for (i = 2; i <= n; i++) if (p <= px[i]) { r = (p - px[i-1]) / (px[i] - px[i-1]) * (f[i] - f[i-1]) + f[i-1]; break }
		rate = (fps <= 60 ? fps : sqrt(fps / 60) * 60) / 30
		printf "%d\n", int(r * rate + 0.5) * 1000
	}'
}

# parse_mode MODE: a mode as "WIDTH HEIGHT FPS KBPS FROM", FROM being how the bitrate was chosen.
parse_mode() {
	local m=$1 named kbps="" from
	named=$(jq -r --arg m "$m" '.modes[$m] // empty' "$battery")
	[ -z "$named" ] || m=$named
	if [[ $m =~ ^([0-9]+)x([0-9]+)@([0-9]+)(:([0-9]+))?$ ]]; then
		kbps=${BASH_REMATCH[5]}
		if [ -n "$kbps" ]; then from=given
		elif [ -n "$default_kbps" ]; then kbps=$default_kbps from=given
		else kbps=$(moonlight_kbps "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}") from=moonlight
		fi
		echo "${BASH_REMATCH[1]} ${BASH_REMATCH[2]} ${BASH_REMATCH[3]} $kbps $from"
	else
		die "--mode looks like 1920x1080@60, 3840x2160@120:100000 or a name ($(jq -r '.modes // {} | keys | join(", ")' "$battery")), not '$1'"
	fi
}

# mode_parts MODE: set mw, mh, mfps, mkbps, mkbps_from and mlabel from a parsed mode.
mode_parts() {
	read -r mw mh mfps mkbps mkbps_from <<< "$1"
	mlabel="${mw}x${mh}@${mfps}"
}
mode_dir() { echo "${mw}x${mh}@${mfps}-${mkbps}k"; }
mode_text() { awk -v w="$mw" -v h="$mh" -v f="$mfps" -v k="$mkbps" 'BEGIN {printf "%s×%s at %s fps, %g Mb/s\n", w, h, f, k / 1000}'; }

[ ${#mode_args[@]} -gt 0 ] || mode_args=(1920x1080@60)
for m in "${mode_args[@]}"; do pm=$(parse_mode "$m") || exit 2; modes+=("$pm"); done
for m in "${modes[@]}"; do mode_parts "$m"; echo "    mode: $(mode_text)$( [ "$mkbps_from" = moonlight ] && echo " (Moonlight's default bitrate)")"; done
[ "$(printf '%s\n' "${modes[@]}" | sort | uniq -d)" = "" ] || die "a mode is given twice"
