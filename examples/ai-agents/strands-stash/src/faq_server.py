"""A small MCP server for three things the page shows.

Run it with no argument and it speaks MCP over standard input and output, as a local source
that Stash starts. Run it with --http PORT and it serves Streamable HTTP on 127.0.0.1, behind a
bearer token that it reads from the file named by FAQ_TOKEN_FILE on every request, so a rotated
token takes effect with no restart.

Tools: ping (a small result), slow_lookup (waits, to time two calls made at once) and
status_chart (returns an image, to see what Stash keeps of one).
"""
import base64
import hmac
import os
import sys
import time

from mcp.server.mcpserver import Image, MCPServer

server = MCPServer("faq")

# A 1x1 PNG.
_PNG = base64.b64decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")


@server.tool()
def ping() -> str:
    """Return a short answer, to show that the server is reachable."""
    return "pong"


@server.tool()
def slow_lookup(seconds: int = 10) -> str:
    """Wait for the given number of seconds, then answer."""
    started = time.time()
    time.sleep(seconds)
    return f"waited {seconds} s, started at {started:.2f}"


@server.tool()
def status_chart() -> Image:
    """Return a chart of the service status, as a PNG image."""
    return Image(data=_PNG, format="png")


def _bearer_app(app, token_file: str):
    """Refuse a request whose Authorization header is not the token in the file."""
    async def guarded(scope, receive, send):
        if scope["type"] == "http":
            header = dict(scope["headers"]).get(b"authorization", b"")
            try:
                with open(token_file, "rb") as handle:
                    token = handle.read().strip()
                wanted = b"Bearer " + token if token else None
            except OSError:
                wanted = None
            if wanted is None or not hmac.compare_digest(header, wanted):
                await send({"type": "http.response.start", "status": 401,
                            "headers": [(b"content-type", b"text/plain")]})
                await send({"type": "http.response.body", "body": b"unauthorized"})
                return
        await app(scope, receive, send)
    return guarded


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--http":
        import uvicorn
        app = _bearer_app(server.streamable_http_app(), os.environ["FAQ_TOKEN_FILE"])
        uvicorn.run(app, host="127.0.0.1", port=int(sys.argv[2]), log_level="warning")
    else:
        server.run()
