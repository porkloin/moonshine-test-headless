# Architecture

`moonshine-test-headless` is a bash script that runs inside the container. It parses the options, then sources the files in `lib/` in order. For each run it:

1. fetches the refs and runs the pixelforge and ferriscope GPU tests
2. builds Moonshine against them, using cargo patches
3. starts Moonshine and pairs [gamestream-test-client](https://github.com/porkloin/gamestream-test-client) with it
4. streams each workload in each codec while [moonshine-otel](https://github.com/porkloin/moonshine-otel) records both ends
5. writes `summary.md` and `results.tar.gz`

With `--baseline`, a second Moonshine built from the default branches streams the same workloads. Both builds then do a set of timed streams without decoding, and `moonshine-otel compare` decides whether the new one is slower.

With several `--mode`s, step 3 onwards repeats for each one, in its own results folder.

## Workloads and targets

`battery.json` defines the workloads, which tiers they're in and what gets measured on each. `targets.json` has the target for each metric on the report card. `--battery` and `--targets` swap in your own.

The Grafana board is generated from both. Don't edit the files in `grafana/` that end in `.json`; change the inputs or `generate.py` and run:

```sh
python3 grafana/generate.py
```

It uses the moonshine-otel release pinned in the Containerfile. Set `MOONSHINE_OTEL` to use a checkout.

## Pass and fail

A stream fails if the client sees decode errors or corrupt frames, gets no frames, or is frozen for half the stream or more. If the client machine caused the freezing, for example because it can't decode fast enough, the result is `client` instead.

The framestamp workloads go further. The client draws every frame itself and compares it with what it decoded, which catches corruption the decoder doesn't report.

If Moonshine has no statistics socket, there are no host timings and no speed comparison.

A finished run exits 0 even if checks failed. `--strict` makes it exit 1, which `runlabel` reports as 125.

## The container

The image is Arch because its Mesa has H.264 and H.265 encoding enabled. CI rebuilds it weekly to keep Mesa current.

Moonshine starts apps as systemd units inside a bubblewrap sandbox, so the container needs more access than usual:

- `--systemd=always` and `label=disable` let the systemd user manager handle its own cgroup
- `unmask=ALL` lets bubblewrap mount `/proc`
- `SYS_PTRACE` allows the `kcmp` call Moonshine makes
- `--pids-limit -1` is there because parallel builds go past podman's default of 2048

It's rootless. It can see the GPU, the current directory, the host's `/sys` and `os-release` (read-only, for the report) and a cache volume of about 10 GB.

## Pinned tools

Versions are pinned at the top of the Containerfile. A few of them depend on each other:

- framestamp and gamestream-test-client have to draw the same picture, so bump them together
- `view/Containerfile` pins moonshine-otel too, and should match
- `NIGHTJAR_COMMIT` needs the full hash, and Nightjar's CLI isn't stable, so try `--nightjar` after bumping it

Only pin commits that are on a tool's main branch. To try an unmerged client, build with `--build-arg GAMESTREAM_TEST_CLIENT_COMMIT=...` and pass the matching image to `--client-image`.

## Remote clients

`--client` runs the same version of the test client on the other machine over a single SSH connection. Moonshine moves to ports based on 57989 so it doesn't collide with one you already have running. The firewall needs to allow:

| | |
|---|---|
| TCP | 57984, 57989, 58010 |
| UDP | 57998-58000, 58011 |

UDP 58011 is a small NTP server. The client measures its clock offset against it before and after each stream, so latency across the two machines can be compared without changing either clock.

## The viewer

The `:view` image starts Prometheus, Tempo and Grafana, loads the bundles and prints a link. Everything listens on localhost and is deleted on exit. It has two other labels: `summary` prints `summary.md` again from a bundle, and `compact` makes a smaller copy.
