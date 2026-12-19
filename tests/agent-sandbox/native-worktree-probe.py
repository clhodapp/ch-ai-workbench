# SPDX-License-Identifier: MIT
"""A linked worktree gets the profile, with its own git metadata writable."""
import os
import subprocess
from pathlib import Path

root = Path.cwd()
assert "AGENT_SANDBOX_ROOT" not in os.environ
(root / "worktree-write").write_text("allowed")
for args in (["add", "worktree-write"],
             ["-c", "user.name=Sandbox test", "-c", "user.email=sandbox@example.invalid",
              "commit", "-qm", "worktree sandbox probe"]):
    result = subprocess.run(["git", *args], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
state = Path(os.environ["XDG_STATE_HOME"]) / "agent-sandbox"
for protected in (Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex") / "config.toml", state / "codex-config.json",
                  Path(os.environ["HOME"]) / ".claude/settings.json"):
    try:
        with protected.open("a") as target:
            target.write("UNEXPECTED")
    except OSError:
        pass
    else:
        raise AssertionError(f"worktree allowed policy edits: {protected}")
credential = subprocess.run(["gh", "auth", "token", "--hostname", "github.com"],
                            capture_output=True, text=True)
assert credential.returncode == 0, credential.stderr
assert credential.stdout.strip() == "sandbox-test-github-token"
(root / "native-worktree-passed").touch()
print("worktree writes, Git metadata, credentials and policy guards passed")
