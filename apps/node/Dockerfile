# syntax=docker/dockerfile:1

# ---- Stage 1: install production dependencies -------------------------------
# The app is pure JavaScript (no native addons), so node_modules is identical
# on every CPU architecture. The stage therefore runs on the build machine's
# native platform and multi-arch builds need no emulation.
# Pinned by tag AND digest: the tag is for humans, the digest guarantees the
# exact same bytes on every build.
FROM --platform=$BUILDPLATFORM node:26.15.0-alpine3.25@sha256:86e5f875d14818ce8131f24a3e8936c20694140045b8f03b645e60534852424e AS deps

WORKDIR /app

# Manifests first: this layer is only rebuilt when dependencies change.
COPY package.json package-lock.json ./

# npm ci installs exactly what the lockfile says and fails if it is out of
# sync. --omit=dev leaves out eslint and other tooling; --ignore-scripts stops
# dependencies from running arbitrary install scripts.
RUN --mount=type=cache,target=/root/.npm \
    npm ci --omit=dev --ignore-scripts

# ---- Stage 2: runtime --------------------------------------------------------
# distroless/nodejs contains the Node.js runtime and its libraries only: no
# shell, no npm, no package manager.
FROM gcr.io/distroless/nodejs26-debian13:nonroot@sha256:98f3e55809fbef854a14bbcfc7a83e70906ff818643b60ff1c997a1c9ff49ac9

ARG VERSION=dev
ARG COMMIT=unknown
ARG BUILD_DATE=unknown

# Standard OCI annotations so registries and scanners can show what this is.
LABEL org.opencontainers.image.title="devops-task-node" \
      org.opencontainers.image.description="Express implementation of the DevOps take-home assessment web service" \
      org.opencontainers.image.source="https://github.com/JP-SUNNY1/devops" \
      org.opencontainers.image.url="https://github.com/JP-SUNNY1/devops" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${COMMIT}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.base.name="gcr.io/distroless/nodejs26-debian13:nonroot"

WORKDIR /app

COPY --from=deps /app/node_modules ./node_modules
COPY package.json ./
COPY src ./src

# NODE_ENV=production switches Express to its production behaviour (cached
# views, terse errors). APP_VERSION/APP_COMMIT stamp the build into the image
# because JavaScript has no link-time flags like Go.
ENV NODE_ENV=production \
    PORT=8080 \
    LOG_LEVEL=info \
    APP_ENV=production \
    APP_VERSION=${VERSION} \
    APP_COMMIT=${COMMIT}

EXPOSE 8080

# 65532 is the unprivileged "nonroot" user that ships with distroless.
USER 65532:65532

# The image has no curl or wget, so a small script probes the service.
# During the start period the check runs every second, so a healthy
# container is reported healthy almost immediately instead of after the
# first full interval.
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --start-interval=1s --retries=3 \
    CMD ["/nodejs/bin/node", "src/healthcheck.js"]

# The distroless image's entrypoint is already the node binary, so node is
# PID 1 and receives SIGTERM directly.
CMD ["src/server.js"]
