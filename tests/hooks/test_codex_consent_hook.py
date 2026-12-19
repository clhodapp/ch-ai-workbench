"""Command approvals cannot escape the agent-sandbox profile or open another prompt."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

HOOK = sys.argv.pop(1)


class ConsentTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.env = {k: v for k, v in os.environ.items()
                    if k not in ("AGENT_SANDBOX_CODEX_POLICY", "CLAUDE_QUEUE_TASK")}
        self.env["XDG_STATE_HOME"] = str(self.root / "state")

    def call(self, tool="Bash", cwd=None, env=None):
        payload = {"tool_name": tool, "cwd": str(cwd or self.root),
                   "tool_input": {"command": "python3 test.py"}}
        result = subprocess.run([HOOK], input=json.dumps(payload), text=True,
                                capture_output=True, env=env or self.env, check=True)
        return json.loads(result.stdout) if result.stdout.strip() else None

    def apply_profile(self):
        record = self.root / "state/agent-sandbox/codex-config.json"
        record.parent.mkdir(parents=True)
        record.write_text("{}")

    def test_profile_commands_are_denied_including_automatic_retry(self):
        self.apply_profile()
        for tool in ("Bash", "exec_command", "shell_command", "shell", "write_stdin"):
            with self.subTest(tool=tool):
                decision = self.call(tool)["hookSpecificOutput"]["decision"]
                self.assertEqual(decision["behavior"], "deny")
                self.assertIn("default sandbox", decision["message"])

    def test_any_working_directory(self):
        self.apply_profile()
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir()
        for cwd in (elsewhere, elsewhere.as_uri(), "/"):
            self.assertEqual(self.call(cwd=cwd)["hookSpecificOutput"]["decision"]["behavior"], "deny")

    def test_native_runtime_is_sandboxed_without_the_record(self):
        policy = self.root / "codex.json"
        policy.write_text("{}")
        env = {**self.env, "AGENT_SANDBOX_CODEX_POLICY": str(policy)}
        self.assertEqual(self.call(env=env)["hookSpecificOutput"]["decision"]["behavior"], "deny")

    def test_without_the_profile_and_other_tools_preserve_existing_policy(self):
        self.assertIsNone(self.call())
        self.apply_profile()
        for tool in ("apply_patch", "request_permissions", "mcp__example__exec_command"):
            self.assertIsNone(self.call(tool))

    def test_interchat_communication_still_allowed(self):
        self.apply_profile()
        self.assertEqual(self.call("mcp__codex_tui__send_message_to_thread")
                         ["hookSpecificOutput"]["decision"]["behavior"], "allow")


unittest.main()
