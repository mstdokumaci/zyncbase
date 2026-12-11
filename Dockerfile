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
    case "${TARGETARCH}" in \
        amd64) zig_target="x86_64-linux-musl"; zig_cpu="x86_64_v2" ;; \
        arm64) zig_target="aarch64-linux-musl"; zig_cpu="baseline" ;; \
        *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    zig build \
        -Dtarget="$zig_target" \
        -Dcpu="$zig_cpu" \
        -Doptimize=ReleaseFast \
        --prefix /out \
        --summary all; \
    file /out/bin/zyncbase | grep -Eq "statically linked|static-pie linked"; \
    if readelf -d /out/bin/zyncbase 2>/dev/null | grep -q NEEDED; then \
        echo "Expected zero dynamic library dependencies" >&2; \
        readelf -d /out/bin/zyncbase >&2; \
        exit 1; \
    fi; \
    mkdir -p /rootfs/data /rootfs/tmp; \
    chmod 0750 /rootfs/data; \
    chmod 1777 /rootfs/tmp

FROM scratch

# Zig's std.crypto.Certificate.Bundle scans this path directly for outbound HTTPS (JWKS, healthcheck --url).
COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=builder --chown=65532:65532 /rootfs/data /data
COPY --from=builder /rootfs/tmp /tmp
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
