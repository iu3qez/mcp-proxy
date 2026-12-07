"""
OAuth 2.1 auth proxy for mcp-proxy.

Sits in front of mcp-proxy and:
- Serves /.well-known/oauth-protected-resource for MCP client discovery
- Validates OAuth tokens via Scalekit SDK
- Returns 401 + WWW-Authenticate header to trigger OAuth flow
- Proxies valid requests to mcp-proxy on internal port
"""

import os
import logging
import httpx
from starlette.applications import Starlette
from starlette.responses import JSONResponse, Response, StreamingResponse
from starlette.requests import Request
from starlette.routing import Route
from scalekit import ScalekitClient
from scalekit.common.scalekit import TokenValidationOptions

logging.basicConfig(level=os.environ.get("LOG_LEVEL", "INFO").upper())
# httpx/httpcore log every connection attempt at DEBUG/INFO
logging.getLogger("httpx").setLevel(logging.WARNING)
logging.getLogger("httpcore").setLevel(logging.WARNING)
log = logging.getLogger("auth_proxy")

# --- Config from env ---
SCALEKIT_ENV_URL = os.environ["SCALEKIT_ENVIRONMENT_URL"]
SCALEKIT_CLIENT_ID = os.environ["SCALEKIT_CLIENT_ID"]
SCALEKIT_CLIENT_SECRET = os.environ["SCALEKIT_CLIENT_SECRET"]
MCP_PROXY_URL = os.environ.get("MCP_PROXY_INTERNAL_URL", "http://127.0.0.1:9090")
RESOURCE_ID = os.environ.get("SCALEKIT_RESOURCE_ID", "res_119202895324250132")
MCP_PUBLIC_URL = os.environ.get("MCP_PUBLIC_URL", "https://mcp.fabris.me")

METADATA_ENDPOINT = f"{MCP_PUBLIC_URL}/.well-known/oauth-protected-resource"
WWW_AUTHENTICATE = f'Bearer realm="OAuth", resource_metadata="{METADATA_ENDPOINT}"'

# --- Scalekit client ---
scalekit = ScalekitClient(
    env_url=SCALEKIT_ENV_URL,
    client_id=SCALEKIT_CLIENT_ID,
    client_secret=SCALEKIT_CLIENT_SECRET,
)

TOKEN_OPTIONS = TokenValidationOptions(
    audience=[RESOURCE_ID if RESOURCE_ID.startswith("res_") else f"res_{RESOURCE_ID}"],
)

# Shared httpx client (connection pooling)
http_client = httpx.AsyncClient(base_url=MCP_PROXY_URL, timeout=None)


# --- Discovery endpoint ---
async def oauth_protected_resource(request: Request):
    return JSONResponse({
        "authorization_servers": [
            f"{SCALEKIT_ENV_URL}/resources/{RESOURCE_ID}"
        ],
        "bearer_methods_supported": ["header"],
        "resource": MCP_PUBLIC_URL,
        "resource_documentation": f"{MCP_PUBLIC_URL}/docs",
        "scopes_supported": [],
    })


# --- Auth check ---
def check_auth(request: Request):
    """Returns None if auth is OK, or a 401 Response."""
    auth_header = request.headers.get("authorization", "")
    if not auth_header.startswith("Bearer "):
        return Response(status_code=401, headers={"WWW-Authenticate": WWW_AUTHENTICATE})

    token = auth_header[7:].strip()
    if not token:
        return Response(status_code=401, headers={"WWW-Authenticate": WWW_AUTHENTICATE})

    try:
        scalekit.validate_token(token, options=TOKEN_OPTIONS)
    except Exception as e:
        log.error("Token validation failed: %s", e)
        return Response(status_code=401, headers={"WWW-Authenticate": WWW_AUTHENTICATE})

    return None


# --- Proxy handler ---
async def proxy(request: Request):
    # Skip auth for well-known and health
    path = request.url.path
    if path.startswith("/.well-known") or path == "/status":
        pass  # no auth needed
    else:
        auth_err = check_auth(request)
        if auth_err:
            return auth_err

    # Build upstream URL
    url = path
    if request.url.query:
        url = f"{url}?{request.url.query}"

    # Forward headers (drop host)
    headers = dict(request.headers)
    headers.pop("host", None)

    body = await request.body()
    req = http_client.build_request(request.method, url, headers=headers, content=body)
    stream = "text/event-stream" in request.headers.get("accept", "")

    try:
        upstream = await http_client.send(req, stream=stream)
    except httpx.TransportError as e:
        log.warning("Upstream mcp-proxy unreachable for %s %s: %r", request.method, path, e)
        return Response("mcp-proxy upstream unavailable", status_code=502)

    # Stream SSE responses
    if stream:

        async def generate():
            try:
                async for chunk in upstream.aiter_bytes():
                    yield chunk
            finally:
                await upstream.aclose()

        # Filter hop-by-hop headers
        resp_headers = {
            k: v for k, v in upstream.headers.items()
            if k.lower() not in ("transfer-encoding", "connection")
        }
        return StreamingResponse(generate(), status_code=upstream.status_code, headers=resp_headers)

    # Regular request
    resp_headers = {
        k: v for k, v in upstream.headers.items()
        if k.lower() not in ("transfer-encoding", "connection")
    }
    return Response(content=upstream.content, status_code=upstream.status_code, headers=resp_headers)


# --- App ---
routes = [
    Route("/.well-known/oauth-protected-resource", oauth_protected_resource),
]

app = Starlette(routes=routes)


# Catch-all via ASGI middleware
from starlette.types import ASGIApp, Receive, Scope, Send


class ProxyMiddleware:
    """Raw ASGI middleware that proxies everything not matched by routes."""

    def __init__(self, app: ASGIApp):
        self.app = app

    async def __call__(self, scope: Scope, receive: Receive, send: Send):
        if scope["type"] == "http" and scope["path"] != "/.well-known/oauth-protected-resource":
            request = Request(scope, receive)
            response = await proxy(request)
            await response(scope, receive, send)
        else:
            await self.app(scope, receive, send)


app.add_middleware(ProxyMiddleware)
