# syntax=docker/dockerfile:1

# ---- Stage 1: build --------------------------------------------------------
# The builder always runs on the machine's native architecture
# ($BUILDPLATFORM) and cross-compiles for the requested target. Go can do that
# natively, so multi-arch builds need no slow QEMU emulation.
# The image is pinned by tag AND digest: the tag is for humans, the digest
# guarantees the exact same bytes on every build.
FROM --platform=$BUILDPLATFORM golang:1.27.5-alpine3.25@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build

# Provided automatically by BuildKit for each target platform.
ARG TARGETOS
ARG TARGETARCH

WORKDIR /src

# Dependencies first: this layer is only rebuilt when go.mod/go.sum change,
# not on every source edit.
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download && go mod verify

COPY . ./

ARG VERSION=dev
ARG COMMIT=unknown

# CGO_ENABLED=0  -> fully static binary, no libc needed in the final image
# -trimpath      -> no local filesystem paths in the binary (reproducibility)
# -s -w          -> strip symbol and debug tables (smaller binary)
# -X ...         -> stamp the version and commit into the binary
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath \
      -ldflags="-s -w \
        -X github.com/jp-sunny1/devops/apps/go/internal/version.Version=${VERSION} \
        -X github.com/jp-sunny1/devops/apps/go/internal/version.Commit=${COMMIT}" \
      -o /out/server ./cmd/server

# ---- Stage 2: runtime ------------------------------------------------------
# distroless/static contains only CA certificates, tzdata and a passwd file:
# no shell, no package manager, no libc. Nothing to exploit, nothing to patch.
FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5

ARG VERSION=dev
ARG COMMIT=unknown
ARG BUILD_DATE=unknown

# Standard OCI annotations so registries and scanners can show what this is.
LABEL org.opencontainers.image.title="devops-task-go" \
      org.opencontainers.image.description="Small Go web service used for a DevOps take-home assessment" \
      org.opencontainers.image.source="https://github.com/JP-SUNNY1/devops" \
      org.opencontainers.image.url="https://github.com/JP-SUNNY1/devops" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${COMMIT}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.base.name="gcr.io/distroless/static-debian13:nonroot"

COPY --from=build /out/server /server

# Defaults only; every value can be overridden at run time.
ENV PORT=8080 \
    LOG_LEVEL=info \
    APP_ENV=production

EXPOSE 8080

# 65532 is the unprivileged "nonroot" user that ships with distroless.
# Using the numeric id lets Kubernetes verify runAsNonRoot without a lookup.
USER 65532:65532

# The image has no curl or wget, so the binary probes itself.
# During the start period the check runs every second, so a healthy
# container is reported healthy almost immediately instead of after the
# first full interval.
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --start-interval=1s --retries=3 \
    CMD ["/server", "healthcheck"]

# Exec form: the server is PID 1 and receives SIGTERM directly.
ENTRYPOINT ["/server"]
