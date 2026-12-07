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

# --- epo-ops (EPO Open Patent Services) ---
# Reads OPS_* / EPO_* from env, injected into its "env" block below. Unlike the
# servers above, missing credentials are NOT fatal here: epo-ops-mcp starts
# cleanly without them and its tools report `credentials_missing`, so an
# unconfigured epo-ops can never take the other servers down (no fault
# isolation in mcp-proxy). A half-configured key/secret pair is a typo, though.
if { [ -n "$OPS_CONSUMER_KEY" ] && [ -z "$OPS_CONSUMER_SECRET" ]; } || \
   { [ -z "$OPS_CONSUMER_KEY" ] && [ -n "$OPS_CONSUMER_SECRET" ]; }; then
  echo "ERROR: set both OPS_CONSUMER_KEY and OPS_CONSUMER_SECRET, or neither" >&2
  exit 1
fi
if [ -z "$OPS_CONSUMER_KEY" ]; then
  echo "WARNING: OPS_CONSUMER_KEY/SECRET not set: epo-ops tools will report credentials_missing" >&2
fi
if [ -z "$EPO_CURSOR_SECRET" ]; then
  echo "WARNING: EPO_CURSOR_SECRET not set: epo-ops pagination cursors will not survive a restart" >&2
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

# epo-ops: only the variables that are set (it has defaults for everything).
epo_vars = (
    "OPS_CONSUMER_KEY",
    "OPS_CONSUMER_SECRET",
    "EPO_CURSOR_SECRET",
    "OPS_CALL_BUDGET_S",
    "OPS_PAGE_MAX_CHARS",
    "LOG_LEVEL",
)
cfg["mcpServers"]["epo-ops"]["env"] = {k: os.environ[k] for k in epo_vars if os.environ.get(k)}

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

echo "Injected trillium/inventree/epo-ops env into servers.json"
echo "Wrote discourse profile to /app/discourse-profile.json"

# --- Start mcp-proxy on internal port ---
# If mcp-proxy dies (e.g. a backend like Trilium isn't up yet after a host
# reboot, which kills every named server), take the whole container down so
# `restart: unless-stopped` retries. Otherwise uvicorn keeps the container
# "Up" while every request 500s against a dead port 9090.
# `|| status=$?` is required: the subshell inherits `set -e` and would otherwise
# exit silently right here, never reaching the kill.
(
  status=0
  mcp-proxy --host 127.0.0.1 --port 9090 --named-server-config /app/servers.json || status=$?
  echo "FATAL: mcp-proxy exited with status $status, stopping container" >&2
  kill -TERM 1
) &

# --- Start auth proxy on external port ---
# --no-access-log: mcp-proxy's own uvicorn already logs every proxied request
# (with the real client IP from X-Forwarded-For); logging here too doubled
# every line. Auth failures and upstream errors are logged by auth_proxy.py.
exec uvicorn auth_proxy:app --host 0.0.0.0 --port 8080 --app-dir /app --no-access-log
