# syntax=docker/dockerfile:1.7
#
# IceTools: eight self-hosted tools behind one login, in one container.
#
#   8443  dashboard + login, and the tools that work under a path:
#         /it-tools/ /x-tools/ /cyberchef/ /bentopdf/ /convertx/ /stirling-pdf/
#   8444  OmniTools (only works at /)
#   8445  VERT (only works at /), with its video server vertd on /vertd/
#
# All three are HTTPS from Caddy with IceTools' own local certificate
# authority (no domain needed; plain http is redirected), in front of nginx
# on 127.0.0.1:8080-8082. ICETOOLS_HTTPS=false makes them plain http.
#
# Static tools are copied out of their images or rebuilt from pinned releases
# with a sub-path; ConvertX, Stirling-PDF and vertd run inside their own
# image's filesystem (chroot) under supervisord. See README.md.
#
# Before building: bash scripts/capture-meta.sh (records each img- image's
# entrypoint, env and user into ./meta for run-svc).

ARG IT_TOOLS_REF=v2024.10.22-7ca5933
ARG X_TOOLS_REF=v1.0.3
ARG BENTOPDF_REF=v2.8.12
ARG VERT_REF=5f014fb6fc9fadf17ac226741dd25058a6092c96

# ---- upstream images (servers run from these, static files are copied) ----
FROM ghcr.io/c4illin/convertx:v0.20.0 AS img-convertx
FROM stirlingtools/stirling-pdf:3.5.0 AS img-stirling
FROM ghcr.io/vert-sh/vertd:sha-9bf1ea2 AS img-vertd
FROM ghcr.io/gchq/cyberchef:11.6.0 AS img-cyberchef
FROM iib0011/omni-tools:0.7.0 AS img-omnitools

# ---- build tools ----
FROM node:22.23.5-alpine AS img-node22
FROM node:26.14.0-alpine AS img-node26
FROM oven/bun:1.4.5 AS img-bun
FROM golang:1.27.4-alpine AS img-go
FROM caddy:2.11.9 AS img-caddy

# ---- IT-Tools, rebuilt for /it-tools/ ----
FROM img-node22 AS build-it-tools
ARG IT_TOOLS_REF
ADD https://github.com/CorentinTh/it-tools/archive/refs/tags/${IT_TOOLS_REF}.tar.gz /tmp/src.tar.gz
WORKDIR /src
ENV CI=true NPM_CONFIG_LOGLEVEL=warn COREPACK_ENABLE_DOWNLOAD_PROMPT=0
RUN tar -xzf /tmp/src.tar.gz --strip-components=1 && rm /tmp/src.tar.gz \
 && corepack enable && pnpm i --frozen-lockfile \
 && BASE_URL=/it-tools/ pnpm build && test -f dist/index.html

# ---- xtools, rebuilt for /x-tools/ ----
FROM img-node22 AS build-x-tools
ARG X_TOOLS_REF
ADD https://github.com/chenguangming/x-tools/archive/refs/tags/${X_TOOLS_REF}.tar.gz /tmp/src.tar.gz
WORKDIR /src
ENV CI=true NPM_CONFIG_LOGLEVEL=warn COREPACK_ENABLE_DOWNLOAD_PROMPT=0
RUN tar -xzf /tmp/src.tar.gz --strip-components=1 && rm /tmp/src.tar.gz \
 && corepack enable && pnpm i --frozen-lockfile \
 && GIT_COMMIT_SHA=${X_TOOLS_REF} BASE_URL=/x-tools/ pnpm build && test -f dist/index.html

# ---- BentoPDF, rebuilt for /bentopdf/ (as upstream's Dockerfile, BASE_URL) ----
FROM img-node26 AS build-bentopdf
ARG BENTOPDF_REF
ADD https://github.com/alam00000/bentopdf/archive/refs/tags/${BENTOPDF_REF}.tar.gz /tmp/src.tar.gz
WORKDIR /app
ENV HUSKY=0 SIMPLE_MODE=false DISABLE_GITHUB_STARS=true COMPRESSION_MODE=o BASE_URL=/bentopdf/
RUN tar -xzf /tmp/src.tar.gz --strip-components=1 && rm /tmp/src.tar.gz \
 && npm config set fetch-retries 5 && npm ci \
 && npm run build \
 && test -f dist/index.html && test -f security-headers.conf

# ---- VERT web app, from a pinned commit; vertd address = <its own address>/vertd ----
FROM img-bun AS build-vert
ARG VERT_REF
ADD https://github.com/VERT-sh/VERT/archive/${VERT_REF}.tar.gz /tmp/vert.tar.gz
WORKDIR /app
RUN set -eux; \
    tar -xzf /tmp/vert.tar.gz -C /app --strip-components=1; \
    rm /tmp/vert.tar.gz; \
    f=src/lib/sections/settings/index.svelte.ts; \
    grep -q 'vertdURL: PUB_VERTD_URL,' "$f"; \
    sed -i 's|vertdURL: PUB_VERTD_URL,|vertdURL: typeof location !== "undefined" ? location.origin + "/vertd" : PUB_VERTD_URL,|' "$f"; \
    grep -q 'location.origin + "/vertd"' "$f"
ENV PUB_ENV=production \
    PUB_HOSTNAME= \
    PUB_PLAUSIBLE_URL= \
    PUB_VERTD_URL=http://localhost/vertd \
    PUB_DISABLE_ALL_EXTERNAL_REQUESTS=false \
    PUB_DISABLE_FAILURE_BLOCKS=true \
    PUB_DONATION_URL=https://donations.vert.sh \
    PUB_STRIPE_KEY=pk_live_51TlrPaFTPjkhEGBSu5Kwy5jJQYxcX5yUUHXiH5g7Xzvb0NKzDqbooc126HjlW35uUkfAgQN2ruEoCuyQynoxpKaA00ojFgQ116 \
    SOURCE_COMMIT=${VERT_REF}
RUN bun install && bun run build && test -f build/index.html

# ---- the login gateway ----
FROM img-go AS build-gateway
WORKDIR /src
COPY gateway/go.mod gateway/go.sum ./
RUN go mod download
COPY gateway/ ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /icetools-gateway . && go vet ./...

# ---- the final image ----
FROM debian:trixie-20261123-slim

ENV DEBIAN_FRONTEND=noninteractive
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        ca-certificates curl nginx supervisor jq util-linux procps openssl tzdata; \
    rm -rf /var/lib/apt/lists/* /etc/nginx/sites-enabled/*

# Servers, each in its own image's filesystem.
COPY --from=img-convertx / /opt/rootfs/convertx/
COPY --from=img-stirling / /opt/rootfs/stirling/
COPY --from=img-vertd / /opt/rootfs/vertd/

# Static tools.
COPY --from=img-cyberchef /usr/share/nginx/html/ /srv/web/cyberchef/
COPY --from=build-it-tools /src/dist/ /srv/web/it-tools/
COPY --from=build-x-tools /src/dist/ /srv/web/x-tools/
COPY --from=build-bentopdf /app/dist/ /srv/web/bentopdf/
COPY --from=build-bentopdf /app/security-headers.conf /etc/icetools/bentopdf-headers.conf
COPY --from=img-omnitools /usr/share/nginx/html/ /srv/omnitools/
COPY --from=build-vert /app/build/ /srv/vert/

COPY --from=build-gateway /icetools-gateway /usr/local/bin/icetools-gateway
COPY --from=img-caddy /usr/bin/caddy /usr/local/bin/caddy
COPY meta/ /opt/meta/
COPY rootfs/ /
RUN chmod +x /usr/local/bin/icetools-init /usr/local/bin/run-svc /usr/local/bin/icetools-gateway /usr/local/bin/caddy \
        /usr/local/lib/icestore/credentials.sh \
 && test -f /srv/web/cyberchef/index.html && test -f /srv/omnitools/index.html

LABEL org.opencontainers.image.title="IceTools" \
      org.opencontainers.image.description="IT-Tools, xtools, CyberChef, OmniTools, VERT, ConvertX, BentoPDF and Stirling-PDF behind one login" \
      org.opencontainers.image.licenses="MIT AND GPL-3.0 AND AGPL-3.0 AND Apache-2.0" \
      org.opencontainers.image.source="https://github.com/HSinghHira/IceTools"

EXPOSE 8443 8444 8445
STOPSIGNAL SIGTERM
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=5 \
  CMD curl -fsSLk -o /dev/null http://127.0.0.1:8443/healthz || exit 1

ENTRYPOINT ["/usr/local/bin/icetools-init"]
