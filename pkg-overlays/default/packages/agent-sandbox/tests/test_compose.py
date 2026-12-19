# SPDX-License-Identifier: MIT
"""Composition rules: how a set of sandbox module parts becomes one
settings fragment."""

import json
import tempfile
import unittest
from pathlib import Path

from fixtures import BASE, WORK, WORK_FRAGMENT, write_registry

from agent_sandbox.compose import DEVICES_ENV_VAR, SOCKETS_ENV_VAR, compose, profile
from agent_sandbox.files import ToolError, read_json


def part(name, **grants):
    return {"description": f"the {name} tools", **grants}


class ComposeTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.config = Path(self._tmp.name)

    def compose(self, modules, chosen):
        write_registry(self.config, modules)
        return compose(read_json(self.config / "registry.json"), chosen)

    def test_single_module(self):
        self.assertEqual(self.compose({"work": WORK}, ["work"]), WORK_FRAGMENT)

    def test_fragment_sets_no_path_and_no_read_mask(self):
        # Sandboxed commands keep the PATH of the Claude Code process,
        # and the store stays readable.
        fragment = self.compose({"work": WORK, "a": part("a")}, ["work", "a"])
        self.assertNotIn("PATH", fragment["env"])
        self.assertNotIn("denyRead", fragment["sandbox"]["filesystem"])

    def test_local_binding_is_an_opt_in_composed_grant(self):
        modules = {"plain": part("plain"), "no": part("no", allowLocalBinding=False),
                   "yes": part("yes", allowLocalBinding=True)}
        absent = self.compose(modules, ["plain"])
        self.assertNotIn("allowLocalBinding", absent["sandbox"].get("network", {}))
        denied = self.compose(modules, ["plain", "no"])
        self.assertFalse(denied["sandbox"]["network"]["allowLocalBinding"])
        allowed = self.compose(modules, ["no", "yes"])
        self.assertTrue(allowed["sandbox"]["network"]["allowLocalBinding"])

    def test_internet_is_opt_in_and_keeps_other_restrictions(self):
        modules = {"work": {**WORK, "allowWrite": ["/work"]}, "internet": part("internet", allowedDomains=["*"])}
        restricted = self.compose(modules, ["work"])
        opened = self.compose(modules, ["work", "internet"])
        self.assertNotIn("*", restricted["sandbox"].get("network", {}).get("allowedDomains", []))
        self.assertIn("*", opened["sandbox"]["network"]["allowedDomains"])
        self.assertEqual(opened["sandbox"]["filesystem"]["allowRead"], restricted["sandbox"]["filesystem"]["allowRead"])
        self.assertEqual(opened["sandbox"]["filesystem"]["allowWrite"], restricted["sandbox"]["filesystem"]["allowWrite"])
        self.assertFalse(opened["sandbox"]["allowUnsandboxedCommands"])

    def test_list_grants_union_and_null_stays_absent(self):
        fragment = self.compose(
            {
                "a": part("a", allowedDomains=["a.example", "shared.example"]),
                "b": part("b", allowedDomains=["shared.example", "b.example"]),
                "c": part("c"),
            },
            ["a", "b", "c"],
        )
        self.assertEqual(
            fragment["sandbox"]["network"]["allowedDomains"],
            ["a.example", "shared.example", "b.example"],
        )
        self.assertNotIn("deniedDomains", fragment["sandbox"]["network"])
        self.assertNotIn("excludedCommands", fragment["sandbox"])

    def test_extra_allow_read_unions_across_modules(self):
        fragment = self.compose(
            {"b": part("b", extraAllowRead=["/etc/b", "/etc/shared"]), "a": part("a", extraAllowRead=["/etc/shared"])},
            ["a", "b"],
        )
        self.assertEqual(fragment["sandbox"]["filesystem"]["allowRead"], ["/etc/shared", "/etc/b"])

    def test_no_read_grants_leave_the_filesystem_key_out(self):
        fragment = self.compose({"a": part("a")}, ["a"])
        self.assertNotIn("filesystem", fragment["sandbox"])

    def test_nix_grants_are_ordinary_write_and_socket_grants(self):
        fragment = self.compose(
            {
                "work": WORK,
                "nix": part(
                    "nix",
                    allowWrite=["/home/u/.cache/nix"],
                    allowUnixSockets=["/nix/var/nix/daemon-socket/socket"],
                ),
            },
            ["work", "nix"],
        )
        fs = fragment["sandbox"]["filesystem"]
        self.assertEqual(fs, {"allowRead": ["/etc/work"], "allowWrite": ["/home/u/.cache/nix"]})
        self.assertEqual(fragment["sandbox"]["network"]["allowUnixSockets"], ["/nix/var/nix/daemon-socket/socket", "/run/nscd/socket", "/run/systemd/userdb/io.systemd.Multiplexer"])

    def test_requires_are_resolved(self):
        fragment = self.compose(
            {
                "git": part("git", allowedDomains=["github.com"]),
                "gh": part("gh", requires=["git"]),
                "claude": part("claude", allowedDomains=["*.anthropic.com"]),
            },
            ["gh"],
        )
        self.assertEqual(fragment["sandbox"]["network"]["allowedDomains"], ["github.com"])

    def test_profile_composes_the_profile_modules_with_scratch_and_guards(self):
        write_registry(
            self.config,
            {"work": WORK, "agent": part("agent", allowedDomains=["api.example"])},
            extra={
                "agents": {"coder": {"modules": ["agent"]}},
                "jobScratch": "/home/u/.cache/agent-sandbox/jobs",
                "guards": ["/home/u/.claude/settings.json", "/home/u/.local/state/agent-sandbox"],
            },
        )
        fragment = profile(read_json(self.config / "registry.json"))
        self.assertNotIn("network", fragment["sandbox"])
        self.assertEqual(fragment["sandbox"]["filesystem"], {
            "allowRead": ["/etc/work"],
            "allowWrite": ["/home/u/.cache/agent-sandbox/jobs"],
            "denyWrite": ["/home/u/.claude/settings.json", "/home/u/.local/state/agent-sandbox"],
        })
        self.assertEqual(fragment["env"], WORK_FRAGMENT["env"])

    def test_requires_cycle_terminates(self):
        fragment = self.compose(
            {
                "a": part("a", requires=["b"], allowedDomains=["a.example"]),
                "b": part("b", requires=["a"], allowedDomains=["b.example"]),
            },
            ["a"],
        )
        self.assertEqual(
            sorted(fragment["sandbox"]["network"]["allowedDomains"]), ["a.example", "b.example"]
        )

    def test_unknown_required_module_is_an_error(self):
        with self.assertRaisesRegex(ToolError, "unknown sandbox module"):
            self.compose({"a": part("a", requires=["ghost"])}, ["a"])

    def test_socket_allowlist_narrows_through_the_socket_shell(self):
        fragment = self.compose(
            {
                "a": part("a", allowUnixSockets=["/run/a.sock"]),
                "b": part("b", allowUnixSockets=["/run/b.sock"]),
            },
            ["a", "b"],
        )
        net = fragment["sandbox"]["network"]
        self.assertEqual(net["allowUnixSockets"], ["/run/a.sock", "/run/b.sock", "/run/nscd/socket", "/run/systemd/userdb/io.systemd.Multiplexer"])
        self.assertIs(net["allowAllUnixSockets"], True)
        self.assertEqual(fragment["env"]["SHELL"], BASE["socketShell"])
        self.assertEqual(fragment["env"][SOCKETS_ENV_VAR], "/run/a.sock\n/run/b.sock\n/run/nscd/socket\n/run/systemd/userdb/io.systemd.Multiplexer")

    def test_explicit_allow_all_skips_narrowing(self):
        fragment = self.compose(
            {
                "a": part("a", allowUnixSockets=["/run/a.sock"]),
                "b": part("b", allowAllUnixSockets=True),
            },
            ["a", "b"],
        )
        self.assertIs(fragment["sandbox"]["network"]["allowAllUnixSockets"], True)
        self.assertEqual(fragment["env"]["SHELL"], BASE["shell"])
        self.assertNotIn(SOCKETS_ENV_VAR, fragment["env"])

    def test_devices_union_into_the_wrapper_variable(self):
        fragment = self.compose(
            {
                "a": part("a", devices=["/dev/dri/renderD*", "/dev/kfd"]),
                "b": part("b", devices=["/dev/kfd", "/dev/fuse"]),
            },
            ["a", "b"],
        )
        self.assertEqual(fragment["env"][DEVICES_ENV_VAR], "/dev/dri/renderD*\n/dev/kfd\n/dev/fuse")
        self.assertNotIn("devices", fragment["sandbox"])

    def test_no_devices_writes_an_empty_variable(self):
        # A running session applies a changed value and keeps a removed
        # variable, so the empty value is what unbinds the devices of a
        # dropped module.
        fragment = self.compose({"work": WORK, "a": part("a", devices=[])}, ["work", "a"])
        self.assertEqual(fragment["env"][DEVICES_ENV_VAR], "")

    def test_no_sockets_keeps_the_plain_shell(self):
        fragment = self.compose({"work": WORK}, ["work"])
        self.assertEqual(fragment["env"]["SHELL"], BASE["shell"])
        self.assertNotIn("network", fragment["sandbox"])

    def test_env_merges_and_conflicts_are_errors(self):
        fragment = self.compose(
            {"a": part("a", env={"A": "1", "SHARED": "x"}), "b": part("b", env={"SHARED": "x"})},
            ["a", "b"],
        )
        self.assertEqual(fragment["env"]["A"], "1")
        self.assertEqual(fragment["env"]["SHARED"], "x")
        with self.assertRaisesRegex(ToolError, "SHARED"):
            self.compose(
                {"a": part("a", env={"SHARED": "x"}), "b": part("b", env={"SHARED": "y"})},
                ["a", "b"],
            )

    def test_settings_passthrough_merges_and_conflicts_are_errors(self):
        fragment = self.compose(
            {
                "a": part("a", settings={"sandbox": {"autoAllowBashIfSandboxed": True}}),
                "b": part("b", settings={"permissions": {"allow": ["Bash(make:*)"]}}),
                "c": part("c", settings={"permissions": {"allow": ["Bash(just:*)"]}}),
            },
            ["a", "b", "c"],
        )
        self.assertIs(fragment["sandbox"]["autoAllowBashIfSandboxed"], True)
        self.assertIs(fragment["sandbox"]["failIfUnavailable"], True)
        self.assertEqual(
            fragment["permissions"]["allow"], ["Bash(make:*)", "Bash(just:*)"]
        )
        with self.assertRaisesRegex(ToolError, "autoAllowBashIfSandboxed"):
            self.compose(
                {
                    "a": part("a", settings={"sandbox": {"autoAllowBashIfSandboxed": True}}),
                    "b": part("b", settings={"sandbox": {"autoAllowBashIfSandboxed": False}}),
                },
                ["a", "b"],
            )

    def test_settings_lists_of_objects_union(self):
        hook = {"matcher": "Bash", "hooks": [{"type": "command", "command": "x"}]}
        other = {"matcher": "Edit", "hooks": []}
        fragment = self.compose(
            {
                "a": part("a", settings={"hooks": {"PreToolUse": [hook]}}),
                "b": part("b", settings={"hooks": {"PreToolUse": [hook, other]}}),
            },
            ["a", "b"],
        )
        self.assertEqual(fragment["hooks"]["PreToolUse"], [hook, other])

    def test_oversized_fragment_is_an_error(self):
        huge = part("huge", extraAllowRead=[f"/srv/{i:032d}" for i in range(3000)])
        with self.assertRaisesRegex(ToolError, "E2BIG"):
            self.compose({"huge": huge}, ["huge"])

    def test_parts_are_read_fresh(self):
        # A part changed on disk after a switch is what the next compose
        # sees: nothing is cached between calls.
        paths = write_registry(self.config, {"work": WORK})
        registry = read_json(self.config / "registry.json")
        paths["work"].write_text(json.dumps({**WORK, "allowedDomains": ["new.example"]}))
        fragment = compose(registry, ["work"])
        self.assertEqual(fragment["sandbox"]["network"]["allowedDomains"], ["new.example"])


if __name__ == "__main__":
    unittest.main()
