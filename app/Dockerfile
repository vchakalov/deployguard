# syntax=docker/dockerfile:1
# DeployGuard rebuild of the upstream Uptime Kuma image.
#
# The upstream project ships a docker-compose file and a prebuilt image. The
# pipeline rebuilds it FROM a digest-pinned base so that the image we deploy is
# one we built, scanned, SBOM'd and signed, for linux/amd64 and linux/arm64.
ARG BASE_IMAGE=docker.io/louislam/uptime-kuma:2.5.13-slim-rootless@sha256:fcd08ebd043fbd3ab05a5d58d908d64fe72d05afab67aa0616aa7e623c4bd227
FROM ${BASE_IMAGE}

ARG VERSION=2.5.13
ARG REVISION=unknown
ARG SOURCE=https://github.com/OWNER/deployguard

LABEL org.opencontainers.image.title="uptime-kuma (DeployGuard build)" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${REVISION}" \
      org.opencontainers.image.source="${SOURCE}" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.base.name="docker.io/louislam/uptime-kuma:2.5.13-slim-rootless"

# Skip the interactive first-run database wizard; SQLite in /app/data.
ENV UPTIME_KUMA_DB_TYPE=sqlite

# Upstream already runs as the unprivileged "node" user (uid 1000); make it explicit.
USER 1000:1000
EXPOSE 3001
