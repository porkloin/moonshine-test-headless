# Arch because its Mesa has H.264 and H.265 encoding enabled.
#
# Tool versions. Only pin commits that are on a tool's main branch. framestamp and gamestream-test-client have to draw
# the same picture, so bump them together. NIGHTJAR_COMMIT needs the full hash for the shallow fetch.
ARG GAMESTREAM_TEST_CLIENT_COMMIT=e0a987a
ARG MOONSHINE_OTEL_VERSION=v1.4.1
ARG FRAMESTAMP_VERSION=v0.1.0
ARG NIGHTJAR_COMMIT=cef67848961f63567f0002092df4b992d2511d9d

FROM docker.io/library/archlinux:latest
LABEL org.opencontainers.image.source=https://github.com/porkloin/moonshine-test-headless
RUN pacman -Syu --noconfirm --needed \
      systemd dbus-broker-units pipewire pipewire-pulse wireplumber xorg-xwayland \
      mesa mesa-utils vulkan-radeon vulkan-intel vulkan-icd-loader vulkan-tools vulkan-validation-layers xorg-xev xorg-xprop xdotool xcursor-themes procps-ng \
      base-devel rust clang cmake libc++ pkgconf git jq catatonit \
      opus libevdev libxkbcommon wayland \
      openssl curl expat util-linux-libs ffmpeg \
      libva-utils intel-media-driver openssh libnl hwdata \
    && pacman -Scc --noconfirm
# gamestream-test-client, built here so it links against these packages.
ARG GAMESTREAM_TEST_CLIENT_COMMIT
RUN git clone --quiet https://github.com/porkloin/gamestream-test-client /tmp/gtc \
    && git -C /tmp/gtc -c advice.detachedHead=false checkout --quiet "$GAMESTREAM_TEST_CLIENT_COMMIT" \
    && git -C /tmp/gtc submodule update --quiet --init --recursive --depth 1 \
    && cmake -S /tmp/gtc/client -B /tmp/gtc-build -DCMAKE_BUILD_TYPE=RelWithDebInfo \
      -DGTC_COMMIT="$GAMESTREAM_TEST_CLIENT_COMMIT" > /dev/null \
    && cmake --build /tmp/gtc-build -j"$(nproc)" > /dev/null \
    && install -m755 /tmp/gtc-build/gamestream-test-client /usr/local/bin/ \
    && rm -rf /tmp/gtc /tmp/gtc-build \
    && gamestream-test-client --help > /dev/null
# nightjar-cli, with FFmpeg's decoders.
ARG NIGHTJAR_COMMIT
RUN git init --quiet /tmp/nightjar && cd /tmp/nightjar \
    && git fetch --quiet --depth 1 https://github.com/RamazanKara/nightjar "$NIGHTJAR_COMMIT" \
    && git -c advice.detachedHead=false checkout --quiet FETCH_HEAD && cd protocol \
    && CARGO_HOME=/tmp/nightjar-cargo CARGO_TARGET_DIR=/tmp/nightjar-build \
      cargo build --quiet --release --locked -p nightjar-cli --features ffmpeg \
    && install -m755 /tmp/nightjar-build/release/nightjar-cli /usr/local/bin/ \
    && rm -rf /tmp/nightjar*
COPY moonshine-test-headless /usr/local/bin/moonshine-test-headless
COPY lib /usr/share/moonshine-test-headless/lib
COPY battery.json targets.json grafana/test-runs-queries.json /usr/share/moonshine-test-headless/
# The matching client image, for --client.
RUN echo "ghcr.io/porkloin/gamestream-test-client:sha-$GAMESTREAM_TEST_CLIENT_COMMIT" \
      > /usr/share/moonshine-test-headless/client-image
# Recorded with every run. CI passes MTH_COMMIT.
ARG MTH_COMMIT=dev
ARG MOONSHINE_OTEL_VERSION
ARG FRAMESTAMP_VERSION
ARG NIGHTJAR_COMMIT
RUN jq -n --arg h "$MTH_COMMIT" --arg c "$GAMESTREAM_TEST_CLIENT_COMMIT" --arg o "$MOONSHINE_OTEL_VERSION" \
      --arg f "$FRAMESTAMP_VERSION" --arg n "${NIGHTJAR_COMMIT::7}" \
      '{harness: $h, client: $c, otel: $o, framestamp: $f, nightjar: $n}' \
      > /usr/share/moonshine-test-headless/versions.json
RUN cd /tmp && name=hdrneon-linux-x86_64 \
    && curl -fsSLO "https://github.com/porkloin/hdrneon/releases/latest/download/$name.tar.gz" \
    && curl -fsSLO https://github.com/porkloin/hdrneon/releases/latest/download/SHA256SUMS \
    && sha256sum -c --ignore-missing SHA256SUMS \
    && tar xzf "$name.tar.gz" && install -Dm755 "$name/hdrneon" /usr/local/bin/hdrneon \
    && rm -rf /tmp/hdrneon* /tmp/SHA256SUMS
RUN cd /tmp && name=clickflash-linux-x86_64 \
    && curl -fsSLO "https://github.com/porkloin/clickflash/releases/latest/download/$name.tar.gz" \
    && curl -fsSLO https://github.com/porkloin/clickflash/releases/latest/download/SHA256SUMS \
    && sha256sum -c --ignore-missing SHA256SUMS \
    && tar xzf "$name.tar.gz" && install -Dm755 "$name/clickflash" /usr/local/bin/clickflash \
    && rm -rf /tmp/clickflash* /tmp/SHA256SUMS
ARG FRAMESTAMP_VERSION
RUN cd /tmp && name=framestamp-linux-x86_64 \
    && curl -fsSLO "https://github.com/porkloin/framestamp/releases/download/$FRAMESTAMP_VERSION/$name.tar.gz" \
    && curl -fsSLO "https://github.com/porkloin/framestamp/releases/download/$FRAMESTAMP_VERSION/SHA256SUMS" \
    && sha256sum -c --ignore-missing SHA256SUMS \
    && tar xzf "$name.tar.gz" && install -Dm755 "$name/framestamp" /usr/local/bin/framestamp \
    && rm -rf /tmp/framestamp* /tmp/SHA256SUMS
# For moonshine-otel summary.
COPY --from=docker.io/prom/prometheus:v3.15.1 /bin/prometheus /usr/local/bin/prometheus
# Built at run time.
ARG MOONSHINE_OTEL_VERSION
RUN git clone --depth 1 --branch "$MOONSHINE_OTEL_VERSION" https://github.com/porkloin/moonshine-otel \
      /usr/share/moonshine-test-headless/moonshine-otel
RUN systemctl --global enable pipewire.socket pipewire-pulse.socket wireplumber.service

ENV NVIDIA_DRIVER_CAPABILITIES=all
# Intel's Vulkan driver keeps video encode behind this flag.
ENV ANV_DEBUG=video-encode

# ARCHITECTURE.md explains these flags. unmask=ALL rather than a /proc/* glob, which fish and zsh would expand if the
# printed command is pasted.
LABEL run="podman run --rm -it --tz=local --systemd=always --security-opt label=disable --security-opt unmask=ALL --uts=host --cap-add SYS_PTRACE --shm-size 1g --pids-limit -1 --device /dev/dri --group-add keep-groups -v moonshine-test-headless-cache:/cache -v \$PWD:/results -v /sys:/run/host-sys:ro -v /etc/os-release:/run/host-os-release:ro IMAGE"
LABEL run-nvidia="podman run --rm -it --tz=local --systemd=always --security-opt label=disable --security-opt unmask=ALL --uts=host --cap-add SYS_PTRACE --shm-size 1g --pids-limit -1 --device nvidia.com/gpu=all -v moonshine-test-headless-cache:/cache -v \$PWD:/results -v /sys:/run/host-sys:ro -v /etc/os-release:/run/host-os-release:ro IMAGE"
# Other ports than the defaults, so a Moonshine on this machine can keep running.
LABEL run-remote="podman run --rm -it --tz=local --systemd=always --security-opt label=disable --security-opt unmask=ALL --uts=host --cap-add SYS_PTRACE --shm-size 1g --pids-limit -1 --device /dev/dri --group-add keep-groups -v moonshine-test-headless-cache:/cache -v \$PWD:/results -v /sys:/run/host-sys:ro -v /etc/os-release:/run/host-os-release:ro -p 57984:57984/tcp -p 57989:57989/tcp -p 58010:58010/tcp -p 57998-58000:57998-58000/udp -p 58011:58011/udp IMAGE"
LABEL serve="podman run --rm -it --tz=local --systemd=always --security-opt label=disable --security-opt unmask=ALL --uts=host --cap-add SYS_PTRACE --shm-size 1g --pids-limit -1 --device /dev/dri --group-add keep-groups -v moonshine-test-headless-cache:/cache -v \$PWD:/results -v /sys:/run/host-sys:ro -v /etc/os-release:/run/host-os-release:ro -p 47984:47984/tcp -p 47989:47989/tcp -p 48010:48010/tcp -p 47998-48000:47998-48000/udp IMAGE --serve"

# catatonit as PID 1 reaps the session's processes and forwards signals.
ENTRYPOINT ["/usr/bin/catatonit", "--", "/usr/local/bin/moonshine-test-headless"]
