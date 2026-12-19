# SPDX-License-Identifier: MIT
"""The module descriptions: ``show`` in the CLI and the agent tools in
the MCP server."""

import contextlib
import io
import json
import os
import queue
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from fixtures import WORK, write_registry

from agent_sandbox import cli
from agent_sandbox.mcp import TOOLS, Server

GIT = {
    "description": "git over ssh",
    "allowedDomains": ["github.com"],
}
GITHUB = {
    "description": "the GitHub CLI",
    "requires": ["git"],
    "allowedDomains": ["api.github.com"],
}
NIX = {
    "description": "nix builds",
    "allowUnixSockets": ["/nix/var/nix/daemon-socket/socket"],
}
AGENT = {
    "description": "the agent itself",
    "allowWrite": ["/home/u/.agent"],
}


class ToolsTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        tmp = Path(self._tmp.name)
        self.config = tmp / "config"
        write_registry(
            self.config,
            {"work": WORK, "git": GIT, "github": GITHUB, "nix": NIX, "agent": AGENT},
            extra={"agents": {"coder": {"modules": ["agent"]}}},
        )
        patcher = mock.patch.dict(
            os.environ,
            {"AGENT_SANDBOX_CONFIG": str(self.config), "AGENT_SANDBOX_STATE": str(tmp / "state")},
        )
        patcher.start()
        self.addCleanup(patcher.stop)

    def cli(self, *argv):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = cli.main(list(argv))
        return rc, out.getvalue()

    def server(self):
        sent = []
        server = Server(queue.Queue(), sent.append)
        server.handle({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"capabilities": {}}})
        server.sent = sent
        return server

    def call(self, server, tool, **arguments):
        server.handle(
            {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": tool, "arguments": arguments}}
        )
        result = server.sent[-1]["result"]
        text = result["content"][0]["text"]
        try:
            value = json.loads(text)
        except ValueError:
            value = text
        return value, result.get("isError", False)

    # --- CLI ---------------------------------------------------------------

    def test_show_names_the_grants(self):
        _, out = self.cli("show", "github", "nix", "agent")
        self.assertIn("Network domains reachable: api.github.com", out)
        self.assertIn("Requires: git", out)
        self.assertIn("Unix sockets reachable: /nix/var/nix/daemon-socket/socket", out)
        self.assertIn("Writable beyond the working directory: /home/u/.agent", out)
        self.assertIn("Added for the runs of: coder", out)

    def test_show_and_describe_name_trusted_executables(self):
        socket = "/home/u/.local/state/agent-sandbox/trusted/gh.sock"
        forge = {
            "description": "gh with the user's token",
            "allowUnixSockets": [socket],
            "trustedExecutables": [
                {
                    "name": "gh",
                    "description": "the GitHub CLI",
                    "program": "/nix/store/hhh-gh/bin/gh",
                    "args": ["--"],
                    "workingDirectory": None,
                    "passEnv": ["GH_REPO"],
                    "socket": socket,
                }
            ],
        }
        write_registry(self.config, {"work": WORK, "forge": forge})
        _, out = self.cli("show", "forge")
        self.assertIn(
            "Trusted executable gh: runs /nix/store/hhh-gh/bin/gh -- OUTSIDE the sandbox, "
            "in the working directory of the caller, with the arguments and stdin of the "
            "caller and the variables GH_REPO (the GitHub CLI)",
            out,
        )
        self.assertIn(f"Unix sockets reachable: {socket}", out)
        value, _ = self.call(self.server(), "describe-module", module="forge")
        self.assertEqual(value["trustedExecutables"][0]["program"], "/nix/store/hhh-gh/bin/gh")

    # --- MCP -----------------------------------------------------------------

    def test_tools_list(self):
        server = self.server()
        server.handle({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        names = [t["name"] for t in server.sent[-1]["result"]["tools"]]
        self.assertEqual(names, [t["name"] for t in TOOLS])
        self.assertEqual(names, ["list-modules", "describe-module"])

    def test_unknown_method_is_an_error(self):
        server = self.server()
        server.handle({"jsonrpc": "2.0", "id": 1, "method": "resources/list"})
        self.assertEqual(server.sent[-1]["error"]["code"], -32601)

    def test_unknown_tool_is_an_error(self):
        value, error = self.call(self.server(), "request-module", module="nix")
        self.assertTrue(error)
        self.assertIn("no tool named request-module", value)

    def test_list_modules_reports_where_each_applies(self):
        value, error = self.call(self.server(), "list-modules")
        self.assertFalse(error)
        rows = {row["name"]: (row["profile"], row["agents"]) for row in value["modules"]}
        self.assertEqual(
            rows,
            {
                "agent": (False, ["coder"]),
                "git": (True, []),
                "github": (True, []),
                "nix": (True, []),
                "work": (True, []),
            },
        )

    def test_describe_module(self):
        value, _ = self.call(self.server(), "describe-module", module="github")
        self.assertEqual(value["allowedDomains"], ["api.github.com"])
        self.assertEqual(value["requires"], ["git"])
        self.assertTrue(value["profile"])
        value, error = self.call(self.server(), "describe-module", module="nope")
        self.assertTrue(error)
        self.assertIn("unknown sandbox module", value)

    def test_end_of_input_stops_the_server(self):
        incoming = queue.Queue()
        incoming.put({"jsonrpc": "2.0", "id": 1, "method": "ping"})
        incoming.put(None)
        sent = []
        self.assertEqual(Server(incoming, sent.append).run(), 0)
        self.assertEqual(sent, [{"jsonrpc": "2.0", "id": 1, "result": {}}])


if __name__ == "__main__":
    unittest.main()
