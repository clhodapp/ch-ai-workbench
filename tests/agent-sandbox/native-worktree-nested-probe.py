# SPDX-License-Identifier: MIT
"""Read-only commands under a nested directory of a linked worktree."""
import subprocess
from pathlib import Path

cwd = Path.cwd()
assert cwd.parts[-2:] == (".scratch", "nested-probe")
assert subprocess.run(["git", "status", "--short"], capture_output=True).returncode == 0
(cwd / "nested-passed").touch()
print("nested worktree default execution passed")
