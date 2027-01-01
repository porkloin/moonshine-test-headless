# Fetches the code, runs the GPU tests and builds Moonshine.

export CARGO_HOME=/cache/cargo
mkdir -p /cache/git /cache/target /work

# fetch SIDE/PROJECT: check out its ref into /work/SIDE/PROJECT through a cached bare clone.
fetch() {
	local key=$1 url="https://github.com/${owner[$1]}/${repo[$1]}" mirror="/cache/git/${owner[$1]}/${repo[$1]}.git" rev
	if [ "${kind[$key]}" = local ]; then
		# Include uncommitted changes.
		local src=${value[$key]}
		git config --global --add safe.directory "$src"
		commit[$key]=$(git -C "$src" rev-parse --short=12 HEAD) || return 1
		[ -z "$(git -C "$src" status --porcelain)" ] || commit[$key]+=-dirty
		dir[$key]=/work/$key
		rm -rf "${dir[$key]}" && mkdir -p "${dir[$key]}"
		# -m: with the original mtimes, cargo could mistake a cached build of another ref for this one.
		git -C "$src" ls-files -z --cached --others --exclude-standard |
			tar -C "$src" --null -T - -cf - | tar -C "${dir[$key]}" -xmf - || return 1
		return 0
	fi
	[ -d "$mirror" ] || git init -q --bare "$mirror"
	case ${kind[$key]} in
	pull) git -C "$mirror" fetch -q "$url" "pull/${value[$key]}/head" && rev=FETCH_HEAD ;;
	default) git -C "$mirror" fetch -q "$url" HEAD && rev=FETCH_HEAD ;;
	ref)
		# Branches, tags and full commit hashes fetch directly; a short hash needs everything first.
		if git -C "$mirror" fetch -q "$url" "${value[$key]}" 2>/dev/null; then
			rev=FETCH_HEAD
		else
			git -C "$mirror" fetch -q "$url" '+refs/heads/*:refs/remotes/origin/*' '+refs/tags/*:refs/tags/*'
			rev=${value[$key]}
		fi
		;;
	esac
	commit[$key]=$(git -C "$mirror" rev-parse --verify "$rev^{commit}") || return 1
	dir[$key]=/work/$key
	mkdir -p "$(dirname "${dir[$key]}")"
	# Forget checkouts earlier runs left in their containers.
	git -C "$mirror" worktree prune
	git -C "$mirror" worktree add -q --detach "${dir[$key]}" "${commit[$key]}" || return 1
	[ ! -f "${dir[$key]}/.gitmodules" ] || git -C "${dir[$key]}" submodule update -q --init --recursive || return 1
	commit[$key]=${commit[$key]:0:12}
}

# code_name SIDE: e.g. hgaiser/moonshine#257 or someone/moonshine@a-branch.
code_name() {
	local key=$1/moonshine
	case ${label[$key]:-} in
	"checkout "*) echo "local $(basename "${label[$key]#checkout }")" ;;
	"#"*) echo "${owner[$key]}/${repo[$key]}${label[$key]}" ;;
	"default branch" | "") echo "${owner[$key]:-}/${repo[$key]:-}" ;;
	*) echo "${owner[$key]}/${repo[$key]}@${label[$key]}" ;;
	esac
}

say "Fetching"
for side in "${sides[@]}"; do
	for p in "${projects[@]}"; do
		key=$side/$p
		if fetch "$key" > "$logs/fetch-${side}-$p.log" 2>&1; then
			echo "    $( [ "$side" = base ] && echo "baseline " )${owner[$key]}/${repo[$key]} ${label[$key]}: ${commit[$key]}"
		else
			row "Fetch ${owner[$key]}/${repo[$key]}" FAIL "see logs/fetch-${side}-$p.log"
			exit 1
		fi
	done
done
# code_id names the run, e.g. #257@5631ba0.
declare -A code_ref code_id
for side in "${sides[@]}"; do
	code_ref[$side]=$(code_name "$side")
	case ${label[$side/moonshine]:-} in
	"checkout "*) asked=local ;;
	"#"*) asked=${label[$side/moonshine]} ;;
	"default branch" | "") asked=default ;;
	*) asked=${label[$side/moonshine]} ;;
	esac
	c=${commit[$side/moonshine]%-dirty}
	code_id[$side]="$asked@${c:0:7}${commit[$side/moonshine]#"$c"}"
done

# Moonshine starts apps through the systemd user manager, which needs a journal and a session bus.
systemd-id128 new > /etc/machine-id
install -d -m 0755 /run/systemd/system /run/systemd/journal
install -d -m 0700 /run/user/0
install -d -m 1777 /tmp/.X11-unix /tmp/.ICE-unix
/usr/lib/systemd/systemd-journald > /dev/null 2>&1 &
for _ in $(seq 50); do [ -S /run/systemd/journal/socket ] && break; sleep 0.1; done
export XDG_RUNTIME_DIR=/run/user/0 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/0/bus
/usr/lib/systemd/systemd --user > "$logs/user-manager.log" 2>&1 &
for _ in $(seq 100); do [ -S /run/user/0/bus ] && break; sleep 0.1; done
[ -S /run/user/0/bus ] || { row "Session" FAIL "no session bus; see logs/user-manager.log"; exit 1; }

# gpu_tests PROJECT CARGO_TEST_ARGS...: run the project's ignored (GPU) tests and add a row.
gpu_tests() {
	local p=$1 logfile=$logs/$1-gpu-tests.log
	shift
	say "$p GPU tests"
	local status=0
	(cd "${dir[test/$p]}" && CARGO_TARGET_DIR=/cache/target/$p RUST_LOG=$log_filter VK_LOADER_LAYERS_ENABLE='*validation' \
		cargo test "$@") > "$logfile" 2>&1 || status=$?
	local passed failed_n names
	passed=$(awk '/^test result:/ {for (i = 1; i < NF; i++) if ($(i+1) ~ /^passed/) s += $i} END {print s+0}' "$logfile")
	failed_n=$(awk '/^test result:/ {for (i = 1; i < NF; i++) if ($(i+1) ~ /^failed/) s += $i} END {print s+0}' "$logfile")
	# libtest lists the failed tests, indented, under the second "failures:" of each test binary.
	names=$(awk '/^failures:$/ {n++; next} /^test result:/ {n = 0} n == 2 && /^    [^ ]+$/ {print $1}' "$logfile" | sort -u)
	# Tests that fail with NoSuitableDevice can't run on this GPU, so count them as skipped.
	local skipped reasons skipped_n=0
	skipped=$(awk '/^---- .* stdout ----$/ {n = $2; next} /^---- |^failures:$/ {n = ""} n != "" && /NoSuitableDevice/ {print n}' "$logfile" | sort -u)
	[ -z "$skipped" ] || skipped_n=$(wc -l <<< "$skipped")
	names=$(comm -23 <(printf '%s\n' "$names" | sed '/^$/d') <(printf '%s\n' "$skipped" | sed '/^$/d') | paste -sd, - | sed 's/,/, /g')
	failed_n=$((failed_n - skipped_n))
	reasons=$(grep -o 'NoSuitableDevice("[^"]*")' "$logfile" | sed 's/^NoSuitableDevice("//; s/")$//' | sort -u | paste -sd';' - | sed 's/;/; /g') || reasons=""
	local skip_note=""
	[ "$skipped_n" = 0 ] || skip_note=", $skipped_n skipped (can't run on this GPU: $reasons)"
	if [ $status = 0 ]; then
		row "$p GPU tests" ok "$passed passed"
	elif [ "$passed$failed_n$skipped_n" = 000 ]; then
		row "$p GPU tests" FAIL "didn't build or run; see logs/$p-gpu-tests.log"
	elif [ "$skipped_n" != 0 ] && [ "$failed_n" -le 0 ]; then
		row "$p GPU tests" ok "$passed passed$skip_note"
	else
		row "$p GPU tests" FAIL "$passed passed$skip_note, $failed_n failed${names:+: $names}"
	fi
	# Not a failure: the layer can lag behind the driver's extensions.
	local vuids
	vuids=$(grep -o 'VUID-[A-Za-z0-9_-]*' "$logfile" | sort | uniq -c | sort -rn | awk '{printf "%s%s ×%s", (NR > 1 ? ", " : ""), $2, $1}') || vuids=""
	if [ -n "$vuids" ]; then
		row "$p validation" messages "$vuids; from $(awk '/ Running /{b=$2} /VUID-/{print b}' "$logfile" | sort -u | paste -sd, - | sed 's/,/, /g'); see logs/$p-gpu-tests.log"
	elif [ ! -e /usr/share/vulkan/explicit_layer.d/VkLayer_khronos_validation.json ]; then
		row "$p validation" skipped "no validation layer in this image"
	elif [ "$passed" != 0 ]; then
		row "$p validation" ok "no validation layer messages"
	fi
}

if [ $serve = 0 ]; then
	[ -z "${dir[test/pixelforge]:-}" ] || gpu_tests pixelforge --no-fail-fast -- --ignored --test-threads=1
	[ -z "${dir[test/ferriscope]:-}" ] || gpu_tests ferriscope -p ferriscope --no-fail-fast -- --ignored --test-threads=1
fi
[ $stream = 1 ] || [ $serve = 1 ] || [ $baseline = 1 ] || exit $((failed & strict))

declare -A server
# Log file prefix and row name for a side.
prefix() { [ "$1" = base ] && echo "baseline-" || true; }
what() { [ "$1" = base ] && echo "baseline Moonshine" || echo "Moonshine"; }

# install_wsi SIDE: ferriscope's WSI layer. Its installer needs Cargo.lock as committed, so run it before dep_patches.
install_wsi() {
	local m=${dir[$1/moonshine]}
	[ -x "$m/dist/install-wsi.sh" ] || return 0
	(cd "$m" && { [ ! -e .git ] || git checkout -q -- Cargo.lock; } && CARGO_TARGET_DIR=/cache/target/$1-wsi \
		FERRISCOPE_SRC=${dir[$1/ferriscope]:-} dist/install-wsi.sh --prefix /usr/local) \
		> "$logs/$(prefix "$1")wsi-build.log" 2>&1
}

# dep_patches SIDE ROW: set `patches` to the cargo options for that side's pixelforge and ferriscope.
dep_patches() {
	local side=$1 m=${dir[$1/moonshine]} pre p src
	pre=$(prefix "$side")
	patches=()
	[ -n "${dir[$side/pixelforge]:-}${dir[$side/ferriscope]:-}" ] || return 0
	(cd "$m" && cargo metadata --format-version 1 > "/work/$side-metadata.json" 2> "$logs/${pre}moonshine-metadata.log") ||
		{ row "$2" FAIL "cargo metadata failed; see logs/${pre}moonshine-metadata.log"; return 1; }
	for p in pixelforge ferriscope; do
		[ -n "${dir[$side/$p]:-}" ] || continue
		src=$(jq -r --arg n "$p" '.packages[] | select(.name == $n) | .source // empty' "/work/$side-metadata.json" | head -1)
		[ -n "$src" ] || { row "$2" FAIL "Moonshine ${label[$side/moonshine]} doesn't depend on $p"; return 1; }
		if [[ $src == git+* ]]; then src=${src#git+}; src=${src%%[?#]*}; else src=crates-io; fi
		patches+=(--config "patch.\"$src\".$p.path=\"${dir[$side/$p]}\"")
	done
}

# build SIDE: that side's Moonshine. Sets server[SIDE].
build() {
	local side=$1 m=${dir[$1/moonshine]} pre what_ logfile
	pre=$(prefix "$side") what_=$(what "$side") logfile=$logs/$(prefix "$1")moonshine-build.log
	say "Building $what_"
	install_wsi "$side" || { row "Build $what_" FAIL "the WSI layer didn't build; see logs/${pre}wsi-build.log"; return 1; }
	dep_patches "$side" "Build $what_" || return 1
	if ! (cd "$m" && CARGO_TARGET_DIR=/cache/target/$side-moonshine cargo build --release --bin moonshine "${patches[@]}") \
		> "$logfile" 2>&1; then
		row "Build $what_" FAIL "see logs/${pre}moonshine-build.log"
		return 1
	fi
	if grep -q "was not used in the crate graph" "$logfile"; then
		row "Build $what_" FAIL "a pixelforge or ferriscope ref doesn't fit Moonshine ${label[$side/moonshine]} (logs/${pre}moonshine-build.log)"
		return 1
	fi
	server[$side]=/cache/target/$side-moonshine/release/moonshine
	row "Build $what_" ok ""
}

build test || exit 1
