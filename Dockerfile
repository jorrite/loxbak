# The loxbak image, built from source in three stages: a bun stage that builds
# the Next.js static export, a Go stage that embeds it and cross-compiles on the
# build platform (no QEMU for linux/arm64 or linux/arm/v7), and a distroless
# static image holding only the binary. The build arg VERSION becomes
# main.version (logged at startup); the release builds pass the tag without its
# leading v. Built by `mise run docker` (local), by the docker job in ci.yml (no
# push) and by the image job in release.yml (push and sign); a plain
# `docker build .` works too.
#
# Keep the tags in step with the pins in mise.toml: the golang tag with `go`
# (and go.mod; `mise run check:go-version` fails otherwise) and the oven/bun tag
# with `bun`. The FROM lines stay literal, with no ARG in them, so Dependabot can
# refresh them.
#
# UNPINNED: the three FROM lines carry plain tags, no @sha256 digests yet (the
# owner supplies the digests). Add them in the form
# `image:tag@sha256:<digest>` before relying on this image for releases.
FROM --platform=$BUILDPLATFORM oven/bun:1.3.14 AS web
WORKDIR /src/web
COPY web/package.json web/bun.lock ./
RUN bun install --frozen-lockfile
COPY web/ ./
RUN bun run build

FROM --platform=$BUILDPLATFORM golang:1.27-trixie AS build

ARG TARGETOS
ARG TARGETARCH
ARG TARGETVARIANT
ARG VERSION=dev

# The Go version comes from this image, never from a downloaded toolchain.
ENV CGO_ENABLED=0 GOTOOLCHAIN=local

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY cmd ./cmd
COPY internal ./internal
# The export replaces the committed placeholder; go:embed all:static picks it up.
COPY --from=web /src/web/out/ ./internal/web/static/

# TARGETVARIANT is v7 for linux/arm/v7 and empty for amd64 and arm64; GOARM is
# only meaningful (and only set) for arm.
RUN set -eu; \
    export GOOS="$TARGETOS" GOARCH="$TARGETARCH"; \
    if [ "$TARGETARCH" = arm ]; then export GOARM="${TARGETVARIANT#v}"; fi; \
    go build -trimpath -buildvcs=false -ldflags "-s -w -X main.version=${VERSION}" -o /out/loxbak ./cmd/loxbak

# Deliberately NOT the :nonroot variant (the reference repo uses it). Existing
# installs have a root-owned /data volume, and a nonroot user could not write to
# it, which would break upgrades. Do not switch to :nonroot without a data
# migration.
FROM gcr.io/distroless/static-debian13

COPY --from=build /out/loxbak /loxbak

ENV PORT=8080
ENV DATA_DIR=/data
VOLUME ["/data"]
EXPOSE 8080
LABEL org.opencontainers.image.source="https://github.com/jorrite/loxbak"
ENTRYPOINT ["/loxbak"]
