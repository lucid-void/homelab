"""lan-approval: a tool call that names a 172.16.20.x address waits for the owner.

Owner decision (2026-12-03): the sandbox may reach the LAN, but any command,
script or file write whose text contains a raw 172.16.20.x address needs the
owner's approval. Hermes runs everything else without asking (approvals stay
`manual` only so this rule can prompt: `mode: off` would bypass plugin rules
too, see design/decisions/hermes.md).

Every string in the tool's arguments is scanned, so terminal commands,
execute_code scripts, file contents and MCP arguments are all covered. In a
cron job nobody can answer, and `cron_mode: approve` would wave the request
through, so there the call is blocked instead. A hostname that resolves to the
LAN does not match: accepted by the owner.

Cluster MCP tools are not this plugin's business: every channel, cron
included, has them (owner decision, 2026-12-03, revised the same day).
"""
from __future__ import annotations

import re
from typing import Any, Iterator

# 172.16.20.0-255, not 172.16.200.x or 172.16.2.x.
_LAN = re.compile(r"(?<![\d.])172\.16\.20\.\d{1,3}(?!\d)")
_MAX_SCAN = 256 * 1024


def _strings(value: Any, depth: int = 0) -> Iterator[str]:
    if depth > 8:
        return
    if isinstance(value, str):
        yield value[:_MAX_SCAN]
    elif isinstance(value, dict):
        for v in value.values():
            yield from _strings(v, depth + 1)
    elif isinstance(value, (list, tuple)):
        for v in value:
            yield from _strings(v, depth + 1)


def _in_cron() -> bool:
    try:
        from tools.approval_context import _is_cron_approval_context
        return bool(_is_cron_approval_context())
    except Exception:
        return False


def on_pre_tool_call(tool_name: str = "", args: Any = None, **_: Any) -> dict | None:
    hit = next((m.group(0) for s in _strings(args) for m in [_LAN.search(s)] if m), None)
    if hit is None:
        return None
    if _in_cron():
        return {"action": "block",
                "message": f"BLOCKED: {tool_name} touches LAN address {hit}; a cron job cannot ask the "
                           "owner for approval. Run it from a chat instead."}
    # Per-address grain: "always" for the NAS does not pre-approve the router.
    return {"action": "approve", "rule_key": f"lan-approval:{hit}",
            "message": f"touches LAN address {hit} (172.16.20.x needs the owner's approval)"}


def register(ctx) -> None:
    ctx.register_hook("pre_tool_call", on_pre_tool_call)
