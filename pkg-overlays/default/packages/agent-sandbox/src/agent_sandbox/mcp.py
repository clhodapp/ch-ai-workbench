# SPDX-License-Identifier: MIT
"""The agent tools: an MCP server on stdio, started by Claude Code from
the skills-dir plugin.

The tools tell an agent what its sandbox allows: ``list-modules`` lists
the declared sandbox modules and where each applies, and
``describe-module`` gives one module's grants. The profile is declared in
the user's home-manager configuration, so no tool changes it; an agent
that needs more tells the user what for.
"""

from __future__ import annotations

import json
import queue
import sys
import threading
from collections.abc import Callable
from typing import Any

from .files import ToolError
from .registry import load_registry
from .report import describe, overview

SERVER_INFO = {"name": "agent-sandbox", "version": "0.2.0"}
PROTOCOL_VERSION = "2025-06-18"

_MODULE_ARG = {"type": "string", "description": "The sandbox module's name, as list-modules reports it."}

TOOLS: list[dict[str, Any]] = [
    {
        "name": "list-modules",
        "description": (
            "List the sandbox modules declared in the home-manager configuration of this user, each with its "
            "description, the modules it requires, whether it is in the profile every sandboxed session runs "
            "in, and the agents whose runs add it. The profile is the user's to change; tell the user what a "
            "task needs that it lacks."
        ),
        "inputSchema": {"type": "object", "properties": {}},
        "annotations": {"readOnlyHint": True},
    },
    {
        "name": "describe-module",
        "description": (
            "Show what a sandbox module allows: network domains, unix sockets, device nodes, writable and "
            "readable paths, commands it runs outside the sandbox, trusted executables and environment, and "
            "whether it is in the profile."
        ),
        "inputSchema": {"type": "object", "properties": {"module": _MODULE_ARG}, "required": ["module"]},
        "annotations": {"readOnlyHint": True},
    },
]


def _text(value: Any) -> str:
    return value if isinstance(value, str) else json.dumps(value, indent=2, ensure_ascii=False)


class Server:
    """One MCP session. ``incoming`` yields parsed client messages (None
    at end of input); ``send`` writes one message to the client."""

    def __init__(
        self,
        incoming: queue.Queue[dict[str, Any] | None],
        send: Callable[[dict[str, Any]], None],
    ) -> None:
        self.incoming = incoming
        self.send = send

    def run(self) -> int:
        while True:
            msg = self.incoming.get()
            if msg is None:
                return 0
            self.handle(msg)

    def handle(self, msg: dict[str, Any]) -> None:
        method = msg.get("method")
        if method is None or "id" not in msg:
            return  # a notification, or a response nobody waits for
        try:
            if method == "initialize":
                params = msg.get("params") or {}
                result: Any = {
                    "protocolVersion": params.get("protocolVersion") or PROTOCOL_VERSION,
                    "capabilities": {"tools": {}},
                    "serverInfo": SERVER_INFO,
                }
            elif method == "ping":
                result = {}
            elif method == "tools/list":
                result = {"tools": TOOLS}
            elif method == "tools/call":
                result = self.call(msg.get("params") or {})
            else:
                self.send(
                    {"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32601, "message": f"no method {method}"}}
                )
                return
        except Exception as e:  # noqa: BLE001 (report to the client, keep serving)
            self.send({"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32603, "message": str(e)}})
            return
        self.send({"jsonrpc": "2.0", "id": msg["id"], "result": result})

    def call(self, params: dict[str, Any]) -> dict[str, Any]:
        name = params.get("name")
        args = params.get("arguments") or {}
        tools: dict[str, Callable[[dict[str, Any]], Any]] = {
            "list-modules": self.list_modules,
            "describe-module": self.describe_module,
        }
        if name not in tools:
            return {"content": [{"type": "text", "text": f"no tool named {name}"}], "isError": True}
        try:
            value = tools[name](args)
        except ToolError as e:
            return {"content": [{"type": "text", "text": str(e)}], "isError": True}
        return {"content": [{"type": "text", "text": _text(value)}]}

    def list_modules(self, args: dict[str, Any]) -> Any:
        return {"modules": overview(load_registry())}

    def describe_module(self, args: dict[str, Any]) -> Any:
        return describe(load_registry(), str(args.get("module") or ""))


def _reader(stream: Any, incoming: queue.Queue[dict[str, Any] | None]) -> None:
    for line in stream:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        if isinstance(msg, dict):
            incoming.put(msg)
    incoming.put(None)


def serve() -> int:
    incoming: queue.Queue[dict[str, Any] | None] = queue.Queue()
    threading.Thread(target=_reader, args=(sys.stdin, incoming), daemon=True).start()
    lock = threading.Lock()

    def send(msg: dict[str, Any]) -> None:
        with lock:
            sys.stdout.write(json.dumps(msg, ensure_ascii=False) + "\n")
            sys.stdout.flush()

    return Server(incoming, send).run()
