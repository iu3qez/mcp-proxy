# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Purpose

Docker Compose setup that exposes stdio-only MCP servers as authenticated SSE/Streamable HTTP endpoints from a VPS. Uses mcp-proxy (Python) to bridge stdio→SSE, with OAuth 2.1 auth via Scalekit (for Claude Desktop compatibility), fronted for TLS by a **pre-existing external Traefik** (this compose only declares the `mcp-proxy` service and joins the external `traefik` network).

## Commands

```bash
# Build and start
docker compose up -d --build

# View logs
docker compose logs -f mcp-proxy

# Restart after config change
docker compose up -d --build

# Test health
curl https://$DOMAIN/status

# Test discovery endpoint
curl https://$DOMAIN/.well-known/oauth-protected-resource

# Test auth (should return 401 with WWW-Authenticate header)
curl -si https://$DOMAIN/servers/parcel/sse | head -5
```

## Key Files

- `docker-compose.yml` — single `mcp-proxy` service on the external `traefik` network; routing via labels
- `auth_proxy.py` — OAuth 2.1 proxy: discovery endpoint, Scalekit token validation, reverse proxy to mcp-proxy
- `Dockerfile` — extends mcp-proxy with nodejs + bun, `bun add`s the MCP packages into `/opt/mcp-packages` (not global), pip-installs fastapi + scalekit-sdk-python into the venv
- `entrypoint.sh` — generates config files from env vars, starts mcp-proxy + auth proxy
- `servers.json` — named server definitions for mcp-proxy
- `.env` — secrets and domain config (never committed)

## Adding a New MCP Server

1. Add entry to `servers.json`
2. Install its runtime/package in `Dockerfile` (if needed)
3. If it reads config from **env vars**: add them to the container in `docker-compose.yml`, then have `entrypoint.sh` inject them into that server's `env` block in `servers.json` at runtime (see trillium — child processes don't inherit container env, see Infrastructure Notes). If it reads a **config file**: generate it in `entrypoint.sh` (see parcel `config.json`).
4. Add secret env vars to `.env` and `.env.example`
5. `docker compose up -d --build`

Four servers are configured today: `parcel` (17track, config.json), `trillium` (TriliumNext Notes, env vars injected into servers.json), `brightdata` (remote MCP at mcp.brightdata.com, bridged via `mcp-remote`), and `inventree` (Go binary built from source in the Dockerfile, env vars injected into servers.json).

### Go-based servers (inventree pattern)

`inventree` is [`syntaxerr66/inventree-mcp`](https://github.com/syntaxerr66/inventree-mcp), a stdio-native Go server. It is built in a `golang:1.24-alpine` stage and the static binary is `COPY --from`'d into the final image as `/usr/local/bin/inventree-mcp`, so `servers.json` just calls `inventree-mcp` with no args. Two gotchas: `go install <repo>@<version>` fails because go.mod declares the module as `github.com/chrisbotelho/inventree-mcp` while the repo lives under `syntaxerr66` — clone + `go build` instead; and the build is pinned to a commit SHA (`INVENTREE_MCP_REF` build arg) rather than tag `v0.1.0`, because the commits after that tag contain credential-safety fixes in the API client.

It reaches InvenTree at `http://inventree-proxy` over the shared external `traefik` network — no public roundtrip, no TLS, no Authentik in the path. **The write surface is bounded by InvenTree, not by the proxy**: the tools include `delete_part` / `delete_stock_item` / `delete_stock_location`, and anyone past the Scalekit OAuth gate inherits the token's permissions. Scope the token to a dedicated InvenTree user whose roles grant `add`/`change` but not `delete`.

### Remote MCP servers (mcp-remote pattern)

`brightdata` is not a stdio-native package — it's a **remote** HTTP MCP endpoint bridged to stdio by the `mcp-remote` npm package (installed via `bun add mcp-remote` in the Dockerfile, run as `bun .../mcp-remote/dist/proxy.js <url> --header "Authorization: Bearer <token>"`). The Bearer token is injected into the `Authorization` arg by `entrypoint.sh` (not stored in the checked-in `servers.json`, which holds a `PLACEHOLDER`). Because mcp-proxy passes `args` as an array to the child process (no shell splitting), the `"Authorization: Bearer <token>"` string with spaces stays a single arg. Use this same pattern for any remote MCP you want to expose through the proxy.

## Infrastructure Notes

- Base image `ghcr.io/sparfenyuk/mcp-proxy` is Alpine — use `apk`, not `apt`
- **mcp-proxy has no fault isolation between named servers.** It initializes every server in `servers.json` at startup, and if one fails to initialize the whole mcp-proxy process dies — taking down the servers that were healthy. The failure is silent until someone recreates the container: a running container keeps its already-attached children alive, so a dependency that went down days ago only surfaces on the next `up -d --build`. Before rebuilding, check that every backing service is reachable (`docker exec mcp-proxy nc -z -w3 <host> <port>`). If one is down and you need the others, temporarily drop the failing entry from `servers.json` rather than debugging under an outage.
- Auth is handled by `auth_proxy.py` (not Traefik middleware) — Claude Desktop only supports OAuth 2.1
- `auth_proxy.py` runs on port 8080 (external), mcp-proxy on 9090 (internal/localhost only)
- Base image uses a Python venv at `/app/.venv` — install packages with `pip install --target /app/.venv/lib/python3.13/site-packages`
- Scalekit token audience must match the resource ID (`res_...`), not the public URL
- `BaseHTTPMiddleware` (Starlette) breaks SSE streaming — use raw ASGI middleware instead
- Every Traefik router needs an explicit `service` label even with a single service
- `servers.json` top-level key must be `mcpServers` (not `servers`)
- mcp-proxy runs **without `--pass-environment`**, so its `base_env` is empty and stdio child servers do **not** inherit the container's env vars. A server that reads config from env vars (e.g. `TRILLIUM_*`) gets `undefined` unless you give it a per-server `env` block in `servers.json`. The MCP SDK still merges `get_default_environment()` (PATH, HOME, …) on top, so `bun`/`node` stay resolvable. Prefer per-server `env` over `--pass-environment` so secrets (Scalekit, API tokens) aren't leaked to every child.

## config.json Path Gotcha

`parcel-mcp` reads `config.json` from `__dirname` (next to `index.mjs`),
not from the working directory. The entrypoint writes it to `/opt/mcp-packages/node_modules/parcel-mcp/`.
Any MCP server with similar behavior needs the same treatment in `entrypoint.sh`.
