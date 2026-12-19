# SPDX-License-Identifier: MIT
"""``agent-sandbox migrate``: the per-checkout sandbox files leave the
checkouts it finds, and the keys Claude Code and people wrote stay."""

import contextlib
import io
import json
import os
import shutil
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest import mock

from fixtures import WORK, WORK_FRAGMENT, write_registry

from agent_sandbox import cli

# The fragment an enrollment applied: the composed fragment plus the
# variable that named the checkout.
APPLIED = {**WORK_FRAGMENT, "env": {**WORK_FRAGMENT["env"], "AGENT_SANDBOX_ROOT": "/old/root"}}


class MigrateTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.projects = self.tmp / "projects"
        self.repo = self.projects / "demo"
        (self.repo / ".git").mkdir(parents=True)
        self.config = self.tmp / "config"
        self.state = self.tmp / "state"
        write_registry(self.config, {"work": WORK}, base={"configMerger": shutil.which("agent-config")})
        patcher = mock.patch.dict(
            os.environ,
            {
                "AGENT_SANDBOX_CONFIG": str(self.config),
                "AGENT_SANDBOX_STATE": str(self.state),
                "XDG_RUNTIME_DIR": str(self.tmp / "runtime"),
            },
        )
        patcher.start()
        self.addCleanup(patcher.stop)

    def enrolled(self, root, settings=None, applied=APPLIED):
        """Leave ``root`` as an enrollment left it."""
        (root / ".agent-sandbox" / "creds").mkdir(parents=True, exist_ok=True)
        (root / ".agent-sandbox" / "creds" / "ssh_config").write_text("Host x\n")
        (root / ".agent-sandbox" / "binding.json").write_text(json.dumps({"modules": ["work"], "applied": applied}))
        (root / ".claude").mkdir(exist_ok=True)
        merged = {**(settings or {}), **applied}
        if settings and "env" in settings:
            merged["env"] = {**settings["env"], **applied["env"]}
        (root / ".claude" / "settings.local.json").write_text(json.dumps(merged))

    def migrate(self, *argv):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            rc = cli.main(["migrate", *argv])
        return rc, out.getvalue()

    def test_fragment_binding_and_creds_go_and_other_keys_stay(self):
        self.enrolled(self.repo, {"permissions": {"allow": ["Bash(ls)"]}, "env": {"MINE": "1"}})
        rc, out = self.migrate(str(self.projects))
        self.assertEqual(rc, 0, out)
        settings = json.loads((self.repo / ".claude/settings.local.json").read_text())
        self.assertEqual(settings, {"permissions": {"allow": ["Bash(ls)"]}, "env": {"MINE": "1"}})
        self.assertFalse((self.repo / ".agent-sandbox").exists())
        self.assertIn(str(self.repo), out)

    def test_a_settings_file_holding_only_the_fragment_is_deleted(self):
        self.enrolled(self.repo)
        self.assertEqual(self.migrate(str(self.projects))[0], 0)
        self.assertFalse((self.repo / ".claude/settings.local.json").exists())

    def test_a_hand_added_list_entry_stays(self):
        self.enrolled(self.repo)
        path = self.repo / ".claude/settings.local.json"
        settings = json.loads(path.read_text())
        settings["sandbox"]["filesystem"]["allowRead"].append("/by/hand")
        path.write_text(json.dumps(settings))
        self.assertEqual(self.migrate(str(self.projects))[0], 0)
        self.assertEqual(json.loads(path.read_text()), {"sandbox": {"filesystem": {"allowRead": ["/by/hand"]}}})

    def test_job_scratch_stays(self):
        self.enrolled(self.repo)
        (self.repo / ".agent-sandbox/jobs/abc/tmp").mkdir(parents=True)
        self.assertEqual(self.migrate(str(self.projects))[0], 0)
        self.assertTrue((self.repo / ".agent-sandbox/jobs/abc/tmp").is_dir())
        self.assertFalse((self.repo / ".agent-sandbox/binding.json").exists())

    def test_old_binding_name_and_empty_placeholder_go(self):
        (self.repo / ".claude").mkdir()
        (self.repo / ".claude/claude-code-sandbox.json").write_text(json.dumps({"profile": "x", "applied": APPLIED}))
        (self.repo / ".claude/settings.local.json").write_text(json.dumps({**APPLIED, "model": "opus"}))
        other = self.projects / "placeholder"
        (other / ".agent-sandbox").mkdir(parents=True)
        (other / ".agent-sandbox/binding.json").write_text("")
        self.assertEqual(self.migrate(str(self.projects))[0], 0)
        self.assertEqual(json.loads((self.repo / ".claude/settings.local.json").read_text()), {"model": "opus"})
        self.assertFalse((self.repo / ".claude/claude-code-sandbox.json").exists())
        self.assertFalse((other / ".agent-sandbox").exists())

    @unittest.skipUnless(shutil.which("agent-config"), "needs agent-config on PATH")
    def test_codex_profile_leaves_the_checkout_config(self):
        self.enrolled(self.repo)
        (self.repo / ".codex").mkdir()
        config = self.repo / ".codex/config.toml"
        config.write_text('# mine\nmodel = "chosen"\n')
        applied = {"default_permissions": "agent-sandbox-0123", "permissions": {"agent-sandbox-0123": {"extends": ":workspace"}}}
        cmd = [shutil.which("agent-config"), "apply", "--format", "toml", "--target", str(config), "--fragment",
               "/dev/stdin", "--state-file", str(self.repo / ".agent-sandbox/codex-config.json")]
        import subprocess

        subprocess.run(cmd, input=json.dumps(applied), text=True, check=True, capture_output=True)
        self.assertIn("default_permissions", config.read_text())
        self.assertEqual(self.migrate(str(self.projects))[0], 0)
        self.assertEqual(tomllib.loads(config.read_text()), {"model": "chosen"})
        self.assertIn("# mine", config.read_text())
        self.assertFalse((self.repo / ".agent-sandbox").exists())

    def test_an_inheriting_worktree_without_a_binding_loses_its_codex_record(self):
        (self.repo / ".agent-sandbox").mkdir()
        (self.repo / ".agent-sandbox/codex-config.json").write_text(json.dumps({"target": "x", "applied": {}}))
        self.assertEqual(self.migrate(str(self.projects))[0], 0)
        self.assertFalse((self.repo / ".agent-sandbox").exists())

    def test_linked_worktrees_and_indexed_checkouts_outside_the_walk_are_found(self):
        linked = self.tmp / "elsewhere" / "linked"
        linked.mkdir(parents=True)
        metadata = self.repo / ".git/worktrees/linked"
        metadata.mkdir(parents=True)
        (metadata / "gitdir").write_text(str(linked / ".git") + "\n")
        (linked / ".git").write_text(f"gitdir: {metadata}\n")
        self.enrolled(linked)
        indexed = self.tmp / "indexed"
        indexed.mkdir()
        self.enrolled(indexed)
        self.state.mkdir()
        (self.state / "expiring.json").write_text(json.dumps({"checkouts": [str(indexed)]}))
        self.assertEqual(self.migrate(str(self.projects))[0], 0)
        self.assertFalse((linked / ".agent-sandbox").exists())
        self.assertFalse((indexed / ".agent-sandbox").exists())
        self.assertFalse((self.state / "expiring.json").exists())

    def test_idempotent_and_once(self):
        self.enrolled(self.repo, {"model": "opus"})
        self.assertEqual(self.migrate("--once", str(self.projects))[0], 0)
        self.assertTrue((self.state / "migrated").exists())
        after = (self.repo / ".claude/settings.local.json").read_text()
        self.assertEqual(self.migrate(str(self.projects)), (0, ""))
        self.assertEqual((self.repo / ".claude/settings.local.json").read_text(), after)
        # With the marker, --once does not look.
        self.enrolled(self.repo, {"model": "opus"})
        self.assertEqual(self.migrate("--once", str(self.projects))[0], 0)
        self.assertTrue((self.repo / ".agent-sandbox/binding.json").exists())

    def test_a_failure_leaves_no_marker(self):
        (self.repo / ".agent-sandbox").mkdir()
        (self.repo / ".agent-sandbox/binding.json").write_text("{not json")
        rc, out = self.migrate("--once", str(self.projects))
        self.assertEqual(rc, 1)
        self.assertIn("migration failed", out)
        self.assertFalse((self.state / "migrated").exists())

    def test_live_codex_runs_lose_the_checkout_root(self):
        run = self.tmp / "runtime/agent-sandbox/run-123"
        run.mkdir(parents=True)
        policy = run / "codex.json"
        policy.write_text(json.dumps({"command_env": {"SANDBOX_RUNTIME": "1", "AGENT_SANDBOX_ROOT": "/repo"}}))
        self.assertEqual(self.migrate(str(self.projects))[0], 0)
        self.assertEqual(json.loads(policy.read_text())["command_env"], {"SANDBOX_RUNTIME": "1"})


if __name__ == "__main__":
    unittest.main()
