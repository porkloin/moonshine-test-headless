# The host, the client machine and what decodes the streams.

say "GPU"
if ! vulkaninfo --summary > "$logs/vulkaninfo.txt" 2>&1; then
	row "Vulkan" FAIL "vulkaninfo failed; see logs/vulkaninfo.txt"
	die "no Vulkan device: is the GPU passed in (--device /dev/dri, or the run-nvidia label)?"
fi
# The first GPU that isn't a software renderer.
gpu=$(awk '/deviceName/ {sub(/.*= /, ""); print}' "$logs/vulkaninfo.txt" | grep -v -m1 llvmpipe || true)
driver=$(awk -v gpu="$gpu" '/deviceName/ {sub(/.*= /, ""); cur=$0} /driverName|driverInfo/ && cur==gpu {sub(/.*= /, ""); d=d (d?" ":"") $0} END {print d}' "$logs/vulkaninfo.txt")
echo "    $gpu ($driver)"
# vendorID and deviceID come before deviceName.
gpu_pci=$(awk -v gpu="$gpu" '/vendorID/ {v=$NF} /deviceID/ {d=$NF} /deviceName/ {sub(/.*= /, ""); if ($0 == gpu) {printf "%04x:%04x", strtonum(v), strtonum(d); exit}}' "$logs/vulkaninfo.txt")

# The run labels mount the host's /sys and os-release. Without them, describe the container.
host_sysfs=/run/host-sys host_os_release=/run/host-os-release
[ -d "$host_sysfs/class" ] || host_sysfs=/sys
[ -f "$host_os_release" ] || host_os_release=/etc/os-release
host_machine=$(gamestream-test-client probe --sysfs "$host_sysfs" --os-release "$host_os_release" 2> "$logs/host-probe.log") ||
	host_machine="{}"

host_addr=127.0.0.1 client_where=loopback client_rtt=""
# Same port layout as Sunshine. Remote runs use another base so they don't clash with a Moonshine on this machine;
# the run-remote label publishes them.
base_port=47989
[ -z "$remote" ] || base_port=57989

# Share one SSH connection, so only the first command asks for a password.
ssh_opts=(-o ControlMaster=auto -o ControlPath=/tmp/mth-ssh-%C -o ControlPersist=yes -o ConnectTimeout=10
	-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/cache/ssh/known_hosts)
# rsh COMMAND: run COMMAND on the remote in sh, whatever its login shell is.
rsh() { ssh "${ssh_opts[@]}" -o BatchMode=yes "$remote" sh -s 2>> "$logs/remote.log" <<< "$1"; }
remote_out='~/.cache/mth-client/out'

# ssh_failed STDERR: explain why the first connection failed.
ssh_failed() {
	local why hint host=${remote#*@}
	why=$(grep -v -i -e '^warning: permanently added' -e '^[[:space:]]*$' <<< "$1" | tail -n 1)
	case $1 in
	*'REMOTE HOST IDENTIFICATION HAS CHANGED'* | *'Host key verification failed'*)
		hint="$host's host key isn't the one this tool saw last time (reinstalled or rekeyed?). The container keeps its own
known_hosts in the cache volume; forget the old key with:
  podman run --rm -v moonshine-test-headless-cache:/cache --entrypoint ssh-keygen ghcr.io/porkloin/moonshine-test-headless -R $host -f /cache/ssh/known_hosts" ;;
	*'Permission denied'*)
		hint="$host refused the login. Either the password was wrong, or $host only takes keys: SSH runs inside the
container, which can't use your SSH keys or agent, so $host needs password login (PasswordAuthentication yes in
its sshd_config)." ;;
	*'Connection closed by'* | *'Connection reset'*)
		hint="$host hung up during the login: its sshd (or Tailscale SSH) may not take password logins for $remote, or
the password was wrong too many times. Its log says which (journalctl -u sshd on $host)." ;;
	*'Could not resolve'*)
		hint="This container can't resolve $host; give its address instead (--client ${remote%@*}@ADDRESS)." ;;
	*'timed out'* | *'No route to host'* | *'Connection refused'* | *'Network is unreachable'*)
		hint="Nothing answered SSH at $host:22 from this machine; check that sshd runs there and the address is right." ;;
	*)
		hint="ssh's whole output is in logs/remote.log." ;;
	esac
	echo "moonshine-test-headless: can't ssh to $remote${why:+: $why}" >&2
	sed 's/^/  /' <<< "$hint" >&2
	exit 2
}

if [ -n "$remote" ]; then
	say "Remote client $remote"
	mkdir -p /cache/ssh
	[ -t 0 ] || die "--client asks for $remote's SSH password on the terminal, so run it interactively"
	# The password prompt goes to the terminal, so stderr is only messages.
	ssh_ok=1
	ssh_err=$(ssh "${ssh_opts[@]}" "$remote" true 2>&1 > /dev/null) || ssh_ok=0
	[ -z "$ssh_err" ] || printf '%s\n' "$ssh_err" >> "$logs/remote.log"
	[ $ssh_ok = 1 ] || ssh_failed "$ssh_err"
	# Stream from the address the remote reached this machine at.
	host_addr=$(rsh 'echo $SSH_CONNECTION' | awk '{print $1}')
	rsh 'command -v podman' > /dev/null || die "$remote has no podman; install it there (it runs the client's container)"
	rsh 'for n in /dev/dri/renderD*; do [ -r "$n" ] && [ -w "$n" ] && exit 0; done; exit 1' ||
		echo "    $remote can't use its GPU (add the user to the render group: sudo usermod -aG render \$USER, then log in again); decoding in software"
	# Pull it, or use one loaded with podman load.
	rsh "podman pull -q $client_image || podman image exists $client_image" >> "$logs/remote.log" 2>&1 ||
		die "$remote couldn't pull $client_image (logs/remote.log)"
	client_machine=$(rsh "podman run --rm --network host --uts=host --device /dev/dri --group-add keep-groups \
-v /etc/os-release:/run/host-os-release:ro $client_image probe --os-release /run/host-os-release") ||
		die "$remote couldn't run the client's probe (logs/remote.log)"
	client_rtt=$(rsh "ping -c 10 -i 0.2 -q $host_addr 2>/dev/null" | sed -n 's:.*= [0-9.]*/\([0-9.]*\)/.*:\1:p')
	client_where=remote
	echo "    $(jq -r '[.hostname, .model, .cpu] | map(select(. != "")) | join(", ")' <<< "$client_machine"), streaming from $host_addr, RTT ${client_rtt:-unknown} ms"
fi

# Over loopback the client is this container.
[ -n "$remote" ] || client_machine=$(gamestream-test-client probe 2> "$logs/client-probe.log") || client_machine="{}"
jq -r '.gpus[] | "    \(.device): \(.name)" + (if .va_driver == "" then ", no VAAPI" else ", VAAPI \(.va_driver), decodes \(.decodes | join(" "))" end)' \
	<<< "$client_machine" 2>/dev/null || true

# Pick the GPU to decode on: Moonshine's own over loopback, otherwise the VAAPI one with the most memory.
# dec_gpu is {} when decoding in software.
dec_gpu="{}"
case $decode in
hw)
	same_pci=$gpu_pci
	[ -z "$remote" ] || same_pci=""
	dec_gpu=$(jq -c --arg pci "$same_pci" '[.gpus[]? | select(.va_driver != "")] |
		(map(select($pci != "" and .pci == $pci)) + [max_by(.vram_mb)])[0] // {}' <<< "$client_machine")
	;;
sw) ;;
/dev/*)
	dec_gpu=$(jq -c --arg dev "$decode" '[.gpus[]? | select(.device == $dev and .va_driver != "")][0] // {}' <<< "$client_machine")
	[ "$dec_gpu" != "{}" ] || die "--decode $decode: the client's probe found no VAAPI driver on it (the GPUs above)"
	;;
*) die "--decode $decode: hw, sw or a render node" ;;
esac
dec_dev=$(jq -r '.device // ""' <<< "$dec_gpu")
if [ -n "$dec_dev" ]; then
	dec_args=(--decode hw --decode-device "$dec_dev")
	echo "    decoding on $dec_dev, $(jq -r .name <<< "$dec_gpu")"
else
	dec_args=(--decode full)
	echo "    decoding in software"
fi

# client_decodes CODEC HDR: can the client decode it?
client_decodes() {
	local need=$1
	[ "$1" != hevc ] || [ "$2" = 0 ] || need=hevc10
	[ -z "$dec_dev" ] || jq -e --arg c "$need" '.decodes | index($c) != null' <<< "$dec_gpu" > /dev/null
}
