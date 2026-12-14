"""A small MCP server over the synthetic incidents, run by Stash as a local MCP source.

export_incidents returns every incident record in one result, which is a large tool
result, and export_archive returns a shard of older records, larger still. get_incident returns one record, which is a small one. Every call appends one
line to the file named by TICKETING_CALL_LOG, so a run can count calls to the source.
"""
import json
import os
import time

from mcp.server.mcpserver import MCPServer

from incidents import SEED, incidents

server = MCPServer("ticketing")
_ROWS = incidents()


def _log(tool: str, size: int) -> None:
    path = os.environ.get("TICKETING_CALL_LOG")
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps({"at": time.time(), "tool": tool, "bytes": size}) + "\n")


@server.tool()
def export_incidents() -> str:
    """Export every incident record (id, service, severity, state, opened_at, owner,
    region, title, root_cause and timeline) as one JSON list."""
    text = json.dumps(_ROWS, separators=(",", ":"))
    _log("export_incidents", len(text))
    return text


@server.tool()
def export_archive(shard: int) -> str:
    """Export one shard of the incident archive: 2,000 older incident records in the same
    shape as export_incidents. Shards are numbered from 1."""
    first = 10_000 + (shard - 1) * 2_000
    text = json.dumps(incidents(2_000, SEED + shard, first), separators=(",", ":"))
    _log("export_archive", len(text))
    return text


@server.tool()
def get_incident(id: str) -> str:
    """Return one incident record by its id, for example INC-0042."""
    row = next((r for r in _ROWS if r["id"] == id), None)
    text = json.dumps(row if row else {"error": f"no incident {id}"}, separators=(",", ":"))
    _log("get_incident", len(text))
    return text


if __name__ == "__main__":
    server.run()
