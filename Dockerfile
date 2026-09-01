FROM oven/bun:alpine AS bun

# Build inventree-mcp (Go, stdio-native) from source.
# `go install` is not an option: go.mod declares the module as
# github.com/chrisbotelho/inventree-mcp while the repo lives under syntaxerr66,
# so the module path check fails. Clone + build is the only route.
# Pinned to a commit, not to tag v0.1.0: the commits after the tag include
# credential-safety fixes in the API client (unexported fields, error handling).
FROM golang:1.24-alpine AS inventree-mcp-build
ARG INVENTREE_MCP_REF=7f52ea19b49397aa1356c1c300ccd1ea051e9822
RUN apk add --no-cache git \
    && git clone https://github.com/syntaxerr66/inventree-mcp /src \
    && cd /src \
    && git checkout "$INVENTREE_MCP_REF" \
    && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" \
       -o /out/inventree-mcp ./cmd/inventree-mcp

FROM ghcr.io/sparfenyuk/mcp-proxy:latest

# Install Node.js runtime and Python deps for auth proxy
RUN apk add --no-cache nodejs
# Install into the venv's site-packages (base image uses uv, not pip)
RUN pip install --no-cache-dir --target /app/.venv/lib/python3.13/site-packages \
    fastapi scalekit-sdk-python

# Copy bun binary from official image (avoids install script issues on Alpine/musl)
COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun

# Static Go binary — no runtime deps, invoked as `inventree-mcp` in servers.json
COPY --from=inventree-mcp-build /out/inventree-mcp /usr/local/bin/inventree-mcp

# Install the MCP server packages to a fixed path
# entrypoint.sh writes parcel's config.json to /opt/mcp-packages/node_modules/parcel-mcp/
ENV MCP_PACKAGES_DIR=/opt/mcp-packages
RUN mkdir -p $MCP_PACKAGES_DIR && cd $MCP_PACKAGES_DIR \
    && bun add parcel-mcp @aimbitgmbh/trillium-mcp mcp-remote @discourse/mcp

COPY servers.json /app/servers.json
COPY auth_proxy.py /app/auth_proxy.py
COPY entrypoint.sh /app/entrypoint.sh
RUN chmod +x /app/entrypoint.sh

ENTRYPOINT ["/app/entrypoint.sh"]
