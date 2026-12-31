# moonshine-test-headless

Test [Moonshine](https://github.com/hgaiser/moonshine), [pixelforge](https://github.com/hgaiser/pixelforge) and [ferriscope](https://github.com/hgaiser/ferriscope) pull requests on your own GPU. It builds the code you name, streams from it to a headless Moonlight client, and writes a report you can paste into the PR or browse in Grafana.

![The test runs board in Grafana, showing a run's report card and its vkcube section](docs/board.png)

## Requirements

- Linux with an AMD, Intel or NVIDIA GPU
- [podman](https://podman.io/docs/installation)
- NVIDIA only: the [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/cdi-support.html)

## Run a test

```sh
podman container runlabel run ghcr.io/porkloin/moonshine-test-headless \
  -- --pixelforge 123
```

On NVIDIA, use `run-nvidia` instead of `run`. Add `--tier quick` for a shorter run.

`--moonshine`, `--pixelforge` and `--ferriscope` each take a pull request number, a GitHub link, someone's branch (`someone@my-branch`) or a checkout in the current folder (`./pixelforge`).

Some other useful options:

- `--baseline` also tests hgaiser's default branches and compares the two
- `--mode 4k120` sets the resolution and frame rate (default `1080p60`)
- `--tier full` adds more workloads, including [GravityMark](https://gravitymark.tellusim.com), which asks you to accept its license
- `--app NAME` runs a single workload from [battery.json](battery.json)
- `--help` lists the rest

## Results

Each run writes a `moonshine-test-<time>-<refs>/` folder to the current directory. `summary.md` is the report, formatted for GitHub. `results.tar.gz` has all the metrics and traces, and you can open it in a throwaway Grafana:

```sh
podman container runlabel run ghcr.io/porkloin/moonshine-test-headless:view \
  moonshine-test-<time>-<refs>/results.tar.gz
```

Pass two bundles to compare them.

GitHub attachments are limited to 25 MB. If the bundle is bigger than that, the run makes a smaller copy too and tells you which one to attach.

## Bad networks and other clients

The default client runs on the same machine, so its network is close to perfect. To drop packets, use `--loss`, or `--chaos` with any of [gamestream-test-client's options](https://github.com/porkloin/gamestream-test-client#stream-behavior-flags):

```sh
podman container runlabel run ghcr.io/porkloin/moonshine-test-headless \
  -- --pixelforge 123 --chaos --loss-bursty 2:8 --delay 30:10
```

To stream over your real network, run the client on another machine that has podman and SSH:

```sh
podman container runlabel run-remote ghcr.io/porkloin/moonshine-test-headless \
  -- --pixelforge 123 --client you@other-machine
```

To try a build with a normal Moonlight client, use `serve`. Stop any Moonshine you already have running first, since it uses the same ports. Type the PIN Moonlight shows into the terminal to pair.

```sh
podman container runlabel serve ghcr.io/porkloin/moonshine-test-headless \
  -- --pixelforge 123
```

`--nightjar` also streams to [Nightjar](https://github.com/RamazanKara/nightjar)'s headless client.

## Development

```sh
podman build -t moonshine-test-headless .
podman container runlabel run localhost/moonshine-test-headless -- --moonshine hgaiser/moonshine
```

See [ARCHITECTURE.md](ARCHITECTURE.md) for how it works.

## License

GPL-3.0
