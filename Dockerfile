# syntax=docker/dockerfile:1

FROM --platform=$BUILDPLATFORM ubuntu:24.04 AS builder

ARG TARGETARCH
ARG ZIG_VERSION=0.16.0
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    binutils \
    ca-certificates \
    curl \
    file \
    xz-utils \
    && rm -rf /var/lib/apt/lists/*

RUN set -eu; \
    host_arch="$(uname -m)"; \
    case "$host_arch" in \
        x86_64|amd64) zig_arch="x86_64" ;; \
        aarch64|arm64) zig_arch="aarch64" ;; \
        *) echo "Unsupported build arch: $host_arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-${zig_arch}-linux-${ZIG_VERSION}.tar.xz" \
        | tar -xJ -C /usr/local; \
    ln -s "/usr/local/zig-${zig_arch}-linux-${ZIG_VERSION}/zig" /usr/local/bin/zig

WORKDIR /src
COPY . .

RUN set -eu; \
    mkdir -p "${ZIG_GLOBAL_CACHE_DIR:-/root/.cache/zig}/tmp"; \
    case "${TARGETARCH}" in \
        amd64) zig_target="x86_64-linux-gnu.2.28"; zig_cpu="x86_64_v2" ;; \
        arm64) zig_target="aarch64-linux-gnu.2.28"; zig_cpu="baseline" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    zig build \
        -Dtarget="$zig_target" \
        -Dcpu="$zig_cpu" \
        -Doptimize=ReleaseFast \
        --prefix /out \
        --summary all; \
    needed="$(readelf -d /out/bin/zyncbase | awk -F'[][]' '/\(NEEDED\)/ {print $2}')"; \
    if echo "$needed" | grep -Ev '^(libc\.so\.6|libm\.so\.6|libpthread\.so\.0|libdl\.so\.2|librt\.so\.1|ld-linux-[^[:space:]]+\.so\.[0-9]+)$' | grep -q .; then \
        echo "Unexpected dynamic library dependencies:" >&2; \
        echo "$needed" >&2; \
        exit 1; \
    fi; \
    mkdir -p /rootfs/data; \
    chmod 0750 /rootfs/data

FROM gcr.io/distroless/base-debian12:nonroot

LABEL org.opencontainers.image.title="ZyncBase" \
      org.opencontainers.image.source="https://github.com/mstdokumaci/zyncbase" \
      org.opencontainers.image.licenses="FSL-1.1-ALv2"

# distroless/base-debian12:nonroot provides glibc, /etc/ssl/certs/ca-certificates.crt, /tmp, and UID 65532.
COPY --from=builder --chown=65532:65532 /rootfs/data /data
COPY --from=builder /out/bin/zyncbase /usr/local/bin/zyncbase
COPY docker/zyncbase-config.json /etc/zyncbase/zyncbase-config.json
COPY LICENSE /LICENSE

USER 65532:65532
WORKDIR /data
VOLUME ["/data"]
EXPOSE 3000

HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
    CMD ["/usr/local/bin/zyncbase", "healthcheck", "--config", "/etc/zyncbase/zyncbase-config.json"]

ENTRYPOINT ["/usr/local/bin/zyncbase"]
CMD ["--config", "/etc/zyncbase/zyncbase-config.json"]
