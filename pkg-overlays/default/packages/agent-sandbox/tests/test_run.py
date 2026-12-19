# SPDX-License-Identifier: MIT
"""`agent-sandbox run`: the srt settings and the command a whole agent
runs under, composed from the profile and the modules of the agent."""

import json
import io
import os
import socket
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest import mock

from agent_sandbox.codex import PROFILE
from agent_sandbox.files import ToolError
from agent_sandbox.run import grant_socket, prepare, sandboxed_command, srt_settings
from fixtures import BASE, WORK, write_registry

AGENT_PART = {
    "description": "the agent itself",
    # setUp names a directory of the test here, which does not exist yet.
    "allowWrite": [],
    "allowedDomains": ["api.example.com"],
}

SOCKETS_PART = {
    "description": "a socket",
    "allowUnixSockets": ["/run/thing.sock"],
}

RUN_BASE = {**BASE, "setsid": "/nix/store/util-linux/bin/setsid", "bwrap": "/nix/store/bwrap-wrapper/bin/bwrap",
            "configMerger": shutil.which("agent-config")}

EXTRA = {
    "srt": "/nix/store/srt/bin/srt",
    "guards": ["/home/u/.claude/settings.json", "/home/u/.config/agent-sandbox", "/home/u/.local/state/agent-sandbox"],
    "agents": {
        "coder": {
            "modules": ["agent"],
            "args": ["-c", 'sandbox_mode="danger-full-access"'],
            "env": {"CODER_PATH": "/nix/store/shim/bin/coder"},
        }
    },
}


class RunTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        tmp = Path(self._tmp.name)
        self.config = tmp / "config"
        self.root = tmp / "repo"
        (self.root / ".git").mkdir(parents=True)
        self.runtime = tmp / "runtime"
        self.agent_state = tmp / "home" / ".agent"
        self.agent_part = {**AGENT_PART, "allowWrite": [str(self.agent_state)]}
        self.write({"work": WORK, "agent": self.agent_part})
        self.codex_home = tmp / "codex-home"
        self.env = mock.patch.dict(
            os.environ,
            {
                "AGENT_SANDBOX_CONFIG": str(self.config),
                "AGENT_SANDBOX_STATE": str(tmp / "state"),
                "XDG_RUNTIME_DIR": str(self.runtime),
                "CODEX_HOME": str(self.codex_home),
            },
        )
        self.env.start()

    def tearDown(self):
        self.env.stop()
        self._tmp.cleanup()

    def write(self, modules, base=RUN_BASE, extra=EXTRA):
        write_registry(self.config, modules, base=base, extra=extra)

    def write_codex(self, modules=None, agent="codex", **agent_spec):
        base = {**RUN_BASE, "cli": "/bin/agent-sandbox", "landlock": "/bin/landlock"}
        self.write(modules or {"work": WORK, "agent": self.agent_part}, base=base,
                   extra={**EXTRA, "agents": {agent: {"backend": "codex", "modules": ["agent"], **agent_spec}}})

    def test_a_directory_outside_any_checkout_is_writable(self):
        plain = self.root.parent / "plain"
        plain.mkdir()
        argv, _, _ = prepare("coder", ["/bin/coder"], plain, False)
        self.assertEqual(json.loads(Path(argv[2]).read_text())["filesystem"]["allowWrite"][0], str(plain))

    def test_the_nearest_checkout_above_the_directory_is_writable(self):
        nested = self.root / "src" / "deep"
        nested.mkdir(parents=True)
        argv, _, _ = prepare("coder", ["/bin/coder"], nested, False)
        self.assertEqual(json.loads(Path(argv[2]).read_text())["filesystem"]["allowWrite"][0], str(self.root))

    def test_the_root_directory_is_never_writable(self):
        with self.assertRaisesRegex(ToolError, "writable"):
            prepare("coder", ["/bin/coder"], Path("/"), False)

    def test_runs_under_srt_with_the_profile_and_the_agent_modules(self):
        argv, env, server = prepare("coder", ["/bin/coder", "exec", "hi"], self.root, False)
        self.assertIsNone(server)
        self.assertNotIn("AGENT_SANDBOX_EMACS_MCP", env)
        self.assertEqual(argv[:2], ["/nix/store/srt/bin/srt", "--settings"])
        self.assertEqual(
            argv[3:],
            ["--", "/bin/coder", "-c", 'sandbox_mode="danger-full-access"', "exec", "hi"],
        )
        settings = json.loads(Path(argv[2]).read_text())
        fs = settings["filesystem"]
        self.assertEqual(fs["denyRead"], [])
        self.assertEqual(fs["allowRead"], ["/etc/work"])
        self.assertEqual(fs["allowWrite"][:2], [str(self.root), env["TMPDIR"]])
        self.assertIn(str(self.agent_state), fs["allowWrite"])
        # A granted directory that did not exist is created before the
        # sandbox starts, because srt can grant only a path that exists.
        self.assertTrue(self.agent_state.is_dir())
        self.assertEqual(fs["denyWrite"], EXTRA["guards"])
        self.assertEqual(settings["network"]["allowedDomains"], ["api.example.com"])
        self.assertEqual(settings["bwrapPath"], "/nix/store/bwrap-wrapper/bin/bwrap")
        # The agent runs with the launcher's PATH.
        self.assertEqual(env["PATH"], os.environ["PATH"])
        self.assertNotIn("AGENT_SANDBOX_ROOT", env)
        self.assertEqual(env["AGENT_SANDBOX_DEVICES"], "")
        self.assertEqual(env["CODER_PATH"], "/nix/store/shim/bin/coder")
        self.assertTrue(Path(env["TMPDIR"]).is_dir())
        self.assertEqual(env["CLAUDE_CODE_TMPDIR"], env["TMPDIR"])
        self.assertEqual(env["TMPPREFIX"], str(Path(env["TMPDIR"]) / "zsh"))
        self.assertNotIn(str(Path(argv[2]).parent), fs["allowWrite"])

    def test_no_network_unless_a_module_allows_it(self):
        settings = srt_settings({"sandbox": {}}, self.root, [], self.root / "tmp", None)
        self.assertEqual(settings["network"], {"allowedDomains": [], "deniedDomains": []})
        self.assertNotIn("bwrapPath", settings)

    def test_unknown_agent_is_an_error(self):
        with self.assertRaises(ToolError):
            prepare("nobody", ["/bin/x"], self.root, False)

    def test_local_binding_grant_survives_composition_adapter(self):
        fragment = {"sandbox": {"network": {"allowLocalBinding": True}}}
        settings = srt_settings(fragment, self.root, [], self.root / "tmp", None)
        self.assertTrue(settings["network"]["allowLocalBinding"])

    def test_codex_uses_native_profile_without_parent_landlock(self):
        self.write_codex()
        argv, env, server = prepare("codex", ["/bin/codex", "exec", "hi"], self.root, False)
        self.assertIsNone(server)
        self.assertEqual(argv[0], "/bin/codex")
        self.assertEqual(argv[-2:], ["exec", "hi"])
        self.assertNotIn(BASE["socketShell"], argv)
        self.assertNotIn('sandbox_mode="danger-full-access"', argv)
        self.assertIn(f'default_permissions="{PROFILE}"', argv)
        policy = json.loads(Path(env["AGENT_SANDBOX_CODEX_POLICY"]).read_text())
        self.assertEqual(policy["sockets"], [])
        self.assertEqual(policy["config"]["approval_policy"], "on-request")
        shell_env = policy["config"]["shell_environment_policy"]["set"]
        self.assertEqual(shell_env["TMPDIR"], env["TMPDIR"])
        self.assertEqual(shell_env["TMPPREFIX"], str(Path(env["TMPDIR"]) / "zsh"))
        self.assertNotIn("AGENT_SANDBOX_ROOT", shell_env)
        self.assertEqual(policy["command_env"], {"SANDBOX_RUNTIME": "1"})
        wrapper = Path(env["PATH"].split(":")[0]) / "bwrap"
        self.assertIn("codex-bwrap --policy", wrapper.read_text())
        self.assertNotIn(str(wrapper.parent), policy["path"])
        self.assertEqual(policy["path"], os.environ["PATH"])
        launch = policy["config"]["permissions"][PROFILE]["filesystem"]
        self.assertEqual(launch[str(self.root)], "write")
        self.assertEqual(launch[str(self.codex_home / "config.toml")], "read")
        self.assertEqual(launch["/home/u/.local/state/agent-sandbox"], "read")

    def test_codex_keeps_one_profile_without_a_checkout_in_its_user_config(self):
        self.write_codex()
        self.codex_home.mkdir()
        config = self.codex_home / "config.toml"
        config.write_text('# user preference\nmodel = "chosen-model"\n')
        _, env, _ = prepare("codex", ["/bin/codex"], self.root, False)
        persisted = tomllib.loads(config.read_text())
        self.assertEqual(persisted["model"], "chosen-model")
        self.assertIn("# user preference", config.read_text())
        self.assertEqual(persisted["default_permissions"], PROFILE)
        self.assertEqual(list(persisted["permissions"]), [PROFILE])
        self.assertEqual(persisted["shell_environment_policy"]["set"], {"SANDBOX_RUNTIME": "1"})
        self.assertNotIn(str(self.root), json.dumps(persisted))
        self.assertNotIn(str(Path(env["TMPDIR"]).parent), json.dumps(persisted))
        self.assertFalse((self.root / ".codex").exists())
        # A run in another checkout leaves the same profile.
        other = self.root.parent / "other"
        (other / ".git").mkdir(parents=True)
        prepare("codex", ["/bin/codex"], other, False)
        self.assertEqual(tomllib.loads(config.read_text()), persisted)
        # A changed module reaches the profile at the next run.
        self.write_codex({"work": WORK, "agent": {**self.agent_part, "allowedDomains": ["new.example.com"]}})
        prepare("codex", ["/bin/codex"], self.root, False)
        domains = tomllib.loads(config.read_text())["permissions"][PROFILE]["network"]["domains"]
        self.assertEqual(domains, {"new.example.com": "allow"})

    def test_codex_disk_scratch_keeps_runtime_control_path(self):
        disk = self.root.parent / "disk-scratch"
        base = {**RUN_BASE, "cli": "/bin/agent-sandbox", "landlock": "/bin/landlock",
                "nativeTmpRoot": str(disk)}
        self.write({"work": WORK, "agent": self.agent_part}, base=base,
                   extra={**EXTRA, "agents": {"codex": {"backend": "codex", "modules": ["agent"]}}})
        _, env, _ = prepare("codex", ["/bin/codex"], self.root, False)
        scratch = Path(env["TMPDIR"])
        self.assertTrue(scratch.is_symlink())
        self.assertEqual(scratch.resolve().parent, disk)
        self.assertEqual(Path(env["AGENT_SANDBOX_CODEX_POLICY"]).parent, scratch.parent)
        (scratch / "preserved").write_text("live")
        _, again, _ = prepare("codex", ["/bin/codex"], self.root, False)
        self.assertEqual(again["TMPDIR"], str(scratch))
        self.assertEqual((scratch / "preserved").read_text(), "live")

    def test_codex_acp_child_gets_the_same_native_profile(self):
        self.write_codex(agent="codex-acp", env={"CODEX_PATH": "/bin/native-child"})
        argv, env, _ = prepare("codex-acp", ["/bin/codex-acp"], self.root, False)
        self.assertEqual(argv, ["/bin/codex-acp"])
        self.assertEqual(env["CODEX_PATH"], "/bin/native-child")
        self.assertTrue(Path(env["AGENT_SANDBOX_CODEX_POLICY"]).is_file())

    def test_native_worktree_gets_its_own_git_metadata(self):
        linked = self.root.parent / "linked"
        linked.mkdir()
        metadata = self.root / ".git/worktrees/linked"
        metadata.mkdir(parents=True)
        (linked / ".git").write_text(f"gitdir: {metadata}\n")
        (metadata / "commondir").write_text("../..\n")
        (metadata / "gitdir").write_text(str(linked / ".git"))
        # Without a module that allows git writes, only the worktree is
        # writable.
        self.write_codex()
        _, env, _ = prepare("codex", ["/bin/codex"], linked, False)
        fs = json.loads(Path(env["AGENT_SANDBOX_CODEX_POLICY"]).read_text())["config"]["permissions"][PROFILE]["filesystem"]
        self.assertEqual(fs[str(linked)], "write")
        self.assertNotIn(str(self.root / ".git"), fs)
        # With one, its git directories outside it are writable too, for
        # this launch only.
        self.write_codex({"work": {**WORK, "allowGit": True}, "agent": self.agent_part})
        _, env, _ = prepare("codex", ["/bin/codex"], linked, False)
        policy = json.loads(Path(env["AGENT_SANDBOX_CODEX_POLICY"]).read_text())
        fs = policy["config"]["permissions"][PROFILE]["filesystem"]
        self.assertEqual(fs[str(linked)], "write")
        self.assertEqual(fs[str(metadata)], "write")
        self.assertEqual(fs[str(self.root / ".git")], "write")
        persisted = tomllib.loads((self.codex_home / "config.toml").read_text())
        self.assertNotIn(str(linked), json.dumps(persisted))
        self.assertNotIn(str(self.root / ".git"), json.dumps(persisted))
        # A pointer whose registration does not point back names nothing.
        (metadata / "gitdir").write_text(str(self.root / ".git"))
        _, env, _ = prepare("codex", ["/bin/codex"], linked, False)
        fs = json.loads(Path(env["AGENT_SANDBOX_CODEX_POLICY"]).read_text())["config"]["permissions"][PROFILE]["filesystem"]
        self.assertNotIn(str(metadata), fs)

    def test_a_submodule_gets_its_git_directory(self):
        self.write({"work": {**WORK, "allowGit": True}, "agent": self.agent_part})
        child = self.root / "child"
        child.mkdir()
        modules = self.root / ".git/modules/child"
        modules.mkdir(parents=True)
        (child / ".git").write_text("gitdir: ../.git/modules/child\n")
        (modules / "config").write_text("[core]\n\tworktree = ../../../child\n")
        argv, _, _ = prepare("coder", ["/bin/coder"], child, False)
        write = json.loads(Path(argv[2]).read_text())["filesystem"]["allowWrite"]
        self.assertEqual(write[:2], [str(child), str(modules)])

    def test_git_metadata_permission_follows_module_dependencies(self):
        work = {**WORK, "requires": ["git"]}
        self.write_codex({"work": work, "git": {**WORK, "allowGit": True}, "agent": self.agent_part})
        _, env, _ = prepare("codex", ["/bin/codex"], self.root, False)
        fs = json.loads(Path(env["AGENT_SANDBOX_CODEX_POLICY"]).read_text())["config"]["permissions"][PROFILE]["filesystem"]
        self.assertEqual(fs[str(self.root / ".git")], "write")

    def test_terminal_runs_through_setsid(self):
        cmd = sandboxed_command(["/bin/a", "x"], {}, {}, RUN_BASE, True)
        self.assertEqual(cmd, ["/nix/store/util-linux/bin/setsid", "-w", "-c", "/bin/a", "x"])

    def test_socket_allowlist_narrows_the_agent_itself(self):
        self.write({"work": WORK, "agent": self.agent_part, "sockets": SOCKETS_PART})
        argv, _, _ = prepare("coder", ["/bin/coder"], self.root, True)
        cmd = argv[4:]
        self.assertEqual(cmd[:3], ["/nix/store/util-linux/bin/setsid", "-w", "-c"])
        self.assertEqual(cmd[3:6], [BASE["socketShell"], "-c", 'exec "$0" "$@"'])
        self.assertEqual(cmd[6], "/bin/coder")
        settings = json.loads(Path(argv[2]).read_text())
        self.assertEqual(settings["network"]["allowUnixSockets"], ["/run/thing.sock", "/run/nscd/socket", "/run/systemd/userdb/io.systemd.Multiplexer"])
        self.assertTrue(settings["network"]["allowAllUnixSockets"])

    def test_emacs_mcp_is_served_on_a_socket_of_the_run(self):
        # A bridge that reports where it runs and echoes one line.
        bridge = [sys.executable, "-c", "import os, sys; print(os.getcwd()); print(sys.stdin.readline().strip())"]
        self.write({"work": WORK, "agent": self.agent_part}, extra={**EXTRA, "emacsMcp": bridge})
        argv, env, server = prepare("coder", ["/bin/coder"], self.root, False)
        self.addCleanup(server.close)
        sock_path = env["AGENT_SANDBOX_EMACS_MCP"]
        self.assertEqual(Path(sock_path).parent, Path(argv[2]).parent)
        settings = json.loads(Path(argv[2]).read_text())
        self.assertEqual(settings["network"]["allowUnixSockets"], [sock_path])
        self.assertTrue(settings["network"]["allowAllUnixSockets"])
        self.assertEqual(env["AGENT_SANDBOX_UNIX_SOCKETS"], sock_path)
        self.assertIn(BASE["socketShell"], argv)

        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.connect(sock_path)
            conn.sendall(b"hello\n")
            reply = b""
            while reply.count(b"\n") < 2:
                chunk = conn.recv(4096)
                if not chunk:
                    break
                reply += chunk
        self.assertEqual(reply.decode().splitlines(), [str(self.root), "hello"])

    def test_granting_a_socket_keeps_an_open_allowance_open(self):
        fragment = {"sandbox": {"network": {"allowAllUnixSockets": True}}, "env": {}}
        grant_socket(fragment, "/run/x.sock")
        self.assertEqual(fragment["sandbox"]["network"]["allowUnixSockets"], ["/run/x.sock"])
        self.assertNotIn("AGENT_SANDBOX_UNIX_SOCKETS", fragment["env"])

    def test_granting_a_socket_joins_the_allowlist(self):
        fragment = {
            "sandbox": {"network": {"allowUnixSockets": ["/run/a.sock"], "allowAllUnixSockets": True}},
            "env": {"AGENT_SANDBOX_UNIX_SOCKETS": "/run/a.sock"},
        }
        grant_socket(fragment, "/run/x.sock")
        self.assertEqual(fragment["env"]["AGENT_SANDBOX_UNIX_SOCKETS"], "/run/a.sock\n/run/x.sock")

    def test_dead_runs_are_pruned(self):
        stale = self.runtime / "agent-sandbox" / "run-999999999" / "tmp"
        stale.mkdir(parents=True)
        (stale / "f").write_text("x")
        prepare("coder", ["/bin/coder"], self.root, False)
        self.assertFalse(stale.parent.exists())


    def test_cleanup_failure_does_not_prevent_a_new_run(self):
        stale = self.runtime / "agent-sandbox/run-999999999/tmp"
        stale.mkdir(parents=True)
        with mock.patch("agent_sandbox.run.shutil.rmtree", side_effect=PermissionError("read-only build tree")), \
                mock.patch("sys.stderr", new_callable=io.StringIO) as errors:
            argv, env, _ = prepare("coder", ["/bin/coder"], self.root, False)
        self.assertEqual(argv[0], "/nix/store/srt/bin/srt")
        self.assertTrue(Path(env["TMPDIR"]).is_dir())
        self.assertIn("continuing launch", errors.getvalue())

    def test_cleanup_does_not_follow_a_run_symlink(self):
        outside = self.root.parent / "outside-scratch"
        outside.mkdir()
        marker = outside / "keep"
        marker.write_text("keep")
        runs = self.runtime / "agent-sandbox"
        runs.mkdir(parents=True)
        (runs / "run-999999999").symlink_to(outside, target_is_directory=True)
        prepare("coder", ["/bin/coder"], self.root, False)
        self.assertEqual(marker.read_text(), "keep")

    def test_native_helpers_survive_dashboard_launcher_exit(self):
        old = self.runtime / "agent-sandbox/run-2147483647"
        (old / "tmp").mkdir(parents=True)
        (old / "codex.json").write_text("{}")
        (old / "tmp/still-in-use").write_text("shared-server thread")
        with mock.patch("agent_sandbox.run.os.kill", side_effect=ProcessLookupError):
            prepare("coder", ["/bin/coder"], self.root, False)
        self.assertEqual((old / "tmp/still-in-use").read_text(), "shared-server thread")

    def test_read_only_build_directory_does_not_block_startup(self):
        locked = self.runtime / "agent-sandbox/run-999999999/tmp/build/src"
        locked.mkdir(parents=True)
        (locked / "purifier_native.cc").write_text("source")
        locked.chmod(0o555)
        try:
            with mock.patch("sys.stderr", new_callable=io.StringIO) as errors:
                argv, env, _ = prepare("coder", ["/bin/coder"], self.root, False)
            self.assertEqual(argv[0], "/nix/store/srt/bin/srt")
            self.assertTrue(Path(env["TMPDIR"]).is_dir())
            self.assertIn("continuing launch", errors.getvalue())
            self.assertEqual(locked.stat().st_mode & 0o777, 0o555)
        finally:
            locked.chmod(0o755)


if __name__ == "__main__":
    unittest.main()
