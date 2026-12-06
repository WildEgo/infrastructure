# syntax=docker/dockerfile:1

# Caddy with the caddy-security module, which hosts the login portal the
# catalogue domains are protected with.
#
# The builder always runs on the host architecture and cross-compiles Caddy,
# the same way the two APIs are built: arm64 builds natively on an arm64
# runner, and 32-bit ARM — which only has amd64 runners — is compiled here
# rather than built under QEMU. The runtime stage only copies the binary, so
# nothing is emulated at all.
FROM --platform=$BUILDPLATFORM caddy:2-builder AS builder

ARG TARGETARCH
ARG TARGETVARIANT

RUN set -eux; \
    case "$TARGETARCH" in \
        amd64) goarch=amd64 ;; \
        arm64) goarch=arm64 ;; \
        arm) goarch=arm ;; \
        *) echo "unsupported architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    case "$TARGETVARIANT" in \
        "")   export GOARM=7 ;; \
        v5)   export GOARM=5 ;; \
        v6)   export GOARM=6 ;; \
        v7)   export GOARM=7 ;; \
        *)    echo "unsupported ARM variant: $TARGETVARIANT" >&2; exit 1 ;; \
    esac; \
    CGO_ENABLED=0 GOOS=linux GOARCH="$goarch" \
        xcaddy build \
            --output /usr/bin/caddy \
            --with github.com/greenpau/caddy-security

FROM caddy:2

COPY --from=builder /usr/bin/caddy /usr/bin/caddy
