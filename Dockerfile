# syntax=docker/dockerfile:1

FROM oven/bun:alpine AS bun

# Build inventree-mcp (Go, stdio-native) from source.
#
# `go install` is not an option: go.mod declares the module path as
# github.com/chrisbotelho/inventree-mcp (inherited from the project's origin)
# while this fork lives under iu3qez, so the module path check rejects it.
# Clone + build is the only route.
#
# Pinned to a commit rather than the v0.1.0 tag: everything after the tag is
# missing from it, including the credential-safety work in the API client and
# the parameters/sourcing/intake tools. Point REF at a master merge commit
# (PRs there are merged, not squashed, so these stay reachable).
FROM golang:1.24-alpine AS inventree-mcp-build
ARG INVENTREE_MCP_REPO=https://github.com/iu3qez/inventree-mcp
ARG INVENTREE_MCP_REF=81624a262cc5f17faa7f401163a5b5a7aa28916b
RUN apk add --no-cache git \
    && mkdir -p /src && cd /src \
    && git init -q \
    && git remote add origin "$INVENTREE_MCP_REPO" \
    && git fetch -q --depth 1 origin "$INVENTREE_MCP_REF" \
    && git checkout -q FETCH_HEAD \
    && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" \
       -o /out/inventree-mcp ./cmd/inventree-mcp

# Build epo-ops-mcp (Python, stdio) into its own venv at /opt/epo-ops-mcp.
#
# Not in /app/.venv: epo-ops-mcp runs on fastmcp 4 / mcp 2, mcp-proxy on mcp
# 1.30, and the two would clash. The stage starts from the same base image as
# the final one, so the venv's interpreter (/usr/local/bin/python3.13) exists
# there too and the venv can simply be copied across. `uv sync --frozen`
# installs exactly the versions in the repo's uv.lock.
#
# Pinned to a commit of iu3qez/epo-ops-mcp: bump EPO_OPS_MCP_REF to upgrade.
FROM ghcr.io/sparfenyuk/mcp-proxy:latest AS epo-ops-mcp-build
COPY --from=ghcr.io/astral-sh/uv:0.11.2 /uv /usr/local/bin/uv
ARG EPO_OPS_MCP_REPO=https://github.com/iu3qez/epo-ops-mcp
ARG EPO_OPS_MCP_REF=35dbc6faa3fc7abf26386efd8dac576b2f81b30b
ENV UV_PROJECT_ENVIRONMENT=/opt/epo-ops-mcp \
    UV_PYTHON=/usr/local/bin/python3.13 \
    UV_PYTHON_DOWNLOADS=never \
    UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy
RUN apk add --no-cache git \
    && mkdir -p /src && cd /src \
    && git init -q \
    && git remote add origin "$EPO_OPS_MCP_REPO" \
    && git fetch -q --depth 1 origin "$EPO_OPS_MCP_REF" \
    && git checkout -q FETCH_HEAD \
    && uv sync --frozen --no-dev --no-editable \
    && /opt/epo-ops-mcp/bin/python -c "import epo_ops_mcp.server"

FROM ghcr.io/sparfenyuk/mcp-proxy:latest

# nodejs runs the npm-based MCP servers; ca-certificates is needed at runtime,
# not just at build time — inventree-mcp downloads part images itself over
# HTTPS and uploads the bytes, because InvenTree removed the server-side
# remote_image field in API v489. Without the CA bundle every image URL fails
# with x509: certificate signed by unknown authority.
RUN apk add --no-cache nodejs ca-certificates

# The base image manages its venv with uv and ships no pip inside it, hence
# --target. The site-packages path is asked of the interpreter rather than
# hardcoded, so a Python bump in the base image does not silently install into
# a directory nothing reads.
RUN SITE_PACKAGES="$(/app/.venv/bin/python -c 'import site; print(site.getsitepackages()[0])')" \
    && pip install --no-cache-dir --target "$SITE_PACKAGES" \
       fastapi scalekit-sdk-python

# bun comes from the official image: its install script does not cope with
# Alpine/musl.
COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun

# Static Go binary, no runtime deps — invoked as `inventree-mcp` in servers.json
COPY --from=inventree-mcp-build /out/inventree-mcp /usr/local/bin/inventree-mcp

# Self-contained venv, invoked as /opt/epo-ops-mcp/bin/epo-ops-mcp in servers.json
COPY --from=epo-ops-mcp-build /opt/epo-ops-mcp /opt/epo-ops-mcp

# MCP server packages at a fixed path: entrypoint.sh writes parcel's
# config.json into $MCP_PACKAGES_DIR/node_modules/parcel-mcp/
ENV MCP_PACKAGES_DIR=/opt/mcp-packages
RUN mkdir -p "$MCP_PACKAGES_DIR" && cd "$MCP_PACKAGES_DIR" \
    && bun add parcel-mcp @aimbitgmbh/trillium-mcp @discourse/mcp

COPY servers.json /app/servers.json
COPY auth_proxy.py /app/auth_proxy.py
COPY entrypoint.sh /app/entrypoint.sh
RUN chmod +x /app/entrypoint.sh

ENTRYPOINT ["/app/entrypoint.sh"]