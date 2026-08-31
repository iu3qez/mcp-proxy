FROM oven/bun:alpine AS bun

FROM ghcr.io/sparfenyuk/mcp-proxy:latest

# Install Node.js runtime and Python deps for auth proxy
RUN apk add --no-cache nodejs
# Install into the venv's site-packages (base image uses uv, not pip)
RUN pip install --no-cache-dir --target /app/.venv/lib/python3.13/site-packages \
    fastapi scalekit-sdk-python

# Copy bun binary from official image (avoids install script issues on Alpine/musl)
COPY --from=bun /usr/local/bin/bun /usr/local/bin/bun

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
