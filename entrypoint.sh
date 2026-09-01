#!/bin/sh
set -e

# --- parcel-mcp config ---
# The package reads config.json from __dirname (next to index.mjs),
# NOT from the working directory. Package is installed to a fixed path
# in the Dockerfile: $MCP_PACKAGES_DIR/node_modules/parcel-mcp/

PARCEL_PKG_DIR="/opt/mcp-packages/node_modules/parcel-mcp"

if [ -z "$TRACKING_API_TOKEN" ]; then
  echo "ERROR: TRACKING_API_TOKEN is not set" >&2
  exit 1
fi

# --- trillium-mcp ---
# The package reads its config purely from env vars. But mcp-proxy runs without
# --pass-environment, so its base_env is empty and stdio children do NOT inherit
# the container env. Rather than pass ALL env (which would leak the Scalekit
# secrets to every child), we inject only trillium's vars into its per-server
# "env" block in servers.json below.
if [ -z "$TRILLIUM_API_TOKEN" ]; then
  echo "ERROR: TRILLIUM_API_TOKEN is not set" >&2
  exit 1
fi

# --- brightdata (mcp-remote bridge to https://mcp.brightdata.com/mcp) ---
# Not a stdio-native package: mcp-remote bridges stdio to the remote HTTP MCP
# endpoint, authenticating with a static Bearer token passed as an HTTP header.
# The token is injected into the "Authorization" arg below so it never lives in
# the checked-in servers.json.
if [ -z "$BRIGHTDATA_TOKEN" ]; then
  echo "ERROR: BRIGHTDATA_TOKEN is not set" >&2
  exit 1
fi

# --- inventree-mcp ---
# Go binary built in the Dockerfile, reads INVENTREE_URL/INVENTREE_TOKEN from
# env. Same per-server "env" treatment as trillium (see below): the container
# env does not reach stdio children. INVENTREE_URL points at the InvenTree
# nginx container over the shared `traefik` network — no public roundtrip.
if [ -z "$INVENTREE_TOKEN" ]; then
  echo "ERROR: INVENTREE_TOKEN is not set" >&2
  exit 1
fi

# --- discourse (MQC forum) ---
# @discourse/mcp reads everything from a JSON profile file (--profile), so the
# API key never appears in servers.json or on the command line. The profile is
# generated below.
if [ -z "$DISCOURSE_API_KEY" ]; then
  echo "ERROR: DISCOURSE_API_KEY is not set" >&2
  exit 1
fi

if [ ! -d "$PARCEL_PKG_DIR" ]; then
  echo "ERROR: parcel-mcp not found at $PARCEL_PKG_DIR" >&2
  echo "       Was it installed in the Dockerfile?" >&2
  exit 1
fi

cat > "$PARCEL_PKG_DIR/config.json" <<EOF
{
  "apiToken": "$TRACKING_API_TOKEN"
}
EOF

echo "Wrote config.json to $PARCEL_PKG_DIR/config.json"

# Inject trillium's env into its per-server "env" block in servers.json.
# get_default_environment() still supplies PATH etc., so `bun` stays resolvable.
python3 - <<'PY'
import json, os

path = "/app/servers.json"
with open(path) as f:
    cfg = json.load(f)

cfg["mcpServers"]["trillium"]["env"] = {
    "TRILLIUM_API_URL": os.environ["TRILLIUM_API_URL"],
    "TRILLIUM_API_TOKEN": os.environ["TRILLIUM_API_TOKEN"],
    "TRILLIUM_PERMISSIONS": os.environ.get("TRILLIUM_PERMISSIONS", "READ"),
    "VERIFY_SSL": os.environ.get("VERIFY_SSL", "false"),
}

cfg["mcpServers"]["inventree"]["env"] = {
    "INVENTREE_URL": os.environ.get("INVENTREE_URL", "http://inventree-proxy"),
    "INVENTREE_TOKEN": os.environ["INVENTREE_TOKEN"],
}

# Inject the real Bearer token into brightdata's Authorization header arg,
# replacing the PLACEHOLDER kept in the checked-in servers.json.
cfg["mcpServers"]["brightdata"]["args"] = [
    "/opt/mcp-packages/node_modules/mcp-remote/dist/proxy.js",
    "https://mcp.brightdata.com/mcp",
    "--header",
    "Authorization: Bearer " + os.environ["BRIGHTDATA_TOKEN"],
]

with open(path, "w") as f:
    json.dump(cfg, f, indent=2)

# Generate the discourse profile (see --profile in servers.json). json.dump
# handles escaping, so the API key can contain any character.
site = os.environ.get("DISCOURSE_SITE", "https://forum.mountainqrp.it")
profile = {
    "site": site,
    "auth_pairs": [
        {
            "site": site,
            "api_key": os.environ["DISCOURSE_API_KEY"],
            "api_username": os.environ.get("DISCOURSE_API_USERNAME", "bot-claude"),
        }
    ],
    "allow_writes": True,
    "read_only": False,
}
with open("/app/discourse-profile.json", "w") as f:
    json.dump(profile, f, indent=2)
PY

echo "Injected trillium/inventree env and brightdata token into servers.json"
echo "Wrote discourse profile to /app/discourse-profile.json"

# --- Start mcp-proxy on internal port ---
mcp-proxy --host 127.0.0.1 --port 9090 --named-server-config /app/servers.json &

# --- Start auth proxy on external port ---
exec uvicorn auth_proxy:app --host 0.0.0.0 --port 8080 --app-dir /app
