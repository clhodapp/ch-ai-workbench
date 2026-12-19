# SPDX-License-Identifier: MIT
"""``agent-sandbox migrate``: take the per-checkout sandbox files out of
checkouts.

The profile lives in ``~/.claude/settings.json`` for every session, so a
checkout carries no sandbox state of its own. A checkout that was bound
to sandbox modules may still hold:

- ``.agent-sandbox/binding.json`` (or ``.claude/claude-code-sandbox.json``),
  which records the fragment applied to the checkout's settings;
- that fragment, merged into ``.claude/settings.local.json``;
- ``.agent-sandbox/codex-config.json``, which records the Codex
  permission profile applied to ``.codex/config.toml``;
- ``.agent-sandbox/creds``, owned credential copies.

For each such checkout, ``migrate`` removes the recorded fragment from
``.claude/settings.local.json`` with the three-way merge that applied it
(the keys Claude Code or a person wrote stay), removes the recorded Codex
profile from ``.codex/config.toml`` with ``agent-config apply`` (the
merger that applied it), and deletes the binding, the Codex record and
the credential copies. A checkout without those files is left alone, so
running it again changes nothing.

Checkouts are found in three places: the user's index of checkouts that
chose a module for a limited time (``expiring.json`` in the state
directory, deleted afterwards), every directory under the directories
given, and every linked worktree that the git directories found there
register, wherever it lies. The walk does not descend into git
directories, dependency trees, caches or the Nix profile links.

With ``--once``, a run that finished without errors leaves a marker in
the state directory, and later runs with ``--once`` return at once:
activation runs it that way, so the walk happens once per user.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

from .files import ToolError, read_json, state_dir, update_json, write_text_atomic
from .merge import merge

BINDING = Path(".agent-sandbox/binding.json")
OLD_BINDING = Path(".claude/claude-code-sandbox.json")
CODEX_RECORD = Path(".agent-sandbox/codex-config.json")
SETTINGS = Path(".claude/settings.local.json")
CODEX_CONFIG = Path(".codex/config.toml")
EXPIRING_INDEX = "expiring.json"
MARKER = "migrated"

_SKIP_DIRS = {
    ".git",
    "node_modules",
    ".direnv",
    ".cache",
    ".local",
    ".nix-defexpr",
    ".nix-profile",
    ".npm",
    ".cargo",
    ".rustup",
    "result",
}
# Inside a git directory, only the worktree registrations matter.
_GIT_SKIP_DIRS = {"objects", "refs", "logs", "lfs", "hooks", "info"}


def has_sandbox_files(root: Path) -> bool:
    return any((root / path).is_file() for path in (BINDING, OLD_BINDING, CODEX_RECORD))


def _linked_worktrees(git_dir: Path) -> list[Path]:
    """The checkouts the worktree registrations under ``git_dir`` (and
    the git directories of its submodules) point at."""
    found = []
    for dirpath, dirnames, _ in os.walk(git_dir):
        dirnames[:] = [d for d in dirnames if d not in _GIT_SKIP_DIRS]
        if Path(dirpath).name != "worktrees":
            continue
        for name in list(dirnames):
            try:
                gitfile = Path((Path(dirpath) / name / "gitdir").read_text(encoding="utf-8").strip())
            except OSError:
                continue
            found.append(gitfile.parent)
        dirnames[:] = []
    return found


def find_checkouts(directories: list[Path]) -> list[Path]:
    """Every checkout with sandbox files that the index, the walk of
    ``directories`` and the worktree registrations found there name."""
    candidates: list[Path] = [Path(p) for p in read_json(state_dir() / EXPIRING_INDEX).get("checkouts") or []]
    for top in directories:
        for dirpath, dirnames, filenames in os.walk(top):
            here = Path(dirpath)
            if has_sandbox_files(here):
                candidates.append(here)
            if ".git" in dirnames:
                candidates.extend(_linked_worktrees(here / ".git"))
            elif ".git" in filenames:
                # A submodule or linked worktree: its registrations live
                # in the git directory the file points at.
                try:
                    pointer = (here / ".git").read_text(encoding="utf-8").strip()
                except OSError:
                    pointer = ""
                if pointer.startswith("gitdir:"):
                    candidates.extend(_linked_worktrees((here / pointer[len("gitdir:"):].strip()).resolve()))
            dirnames[:] = [d for d in dirnames if d not in _SKIP_DIRS]
    seen: set[Path] = set()
    found = []
    for candidate in candidates:
        try:
            resolved = candidate.resolve()
        except OSError:
            continue
        if resolved not in seen and has_sandbox_files(resolved):
            seen.add(resolved)
            found.append(resolved)
    return sorted(found)


def _applied(root: Path) -> dict[str, Any]:
    """The fragment the checkout's binding records, or {} when there is
    none (an empty placeholder file included)."""
    for path in (BINDING, OLD_BINDING):
        binding = root / path
        if binding.is_symlink() or not binding.is_file():
            continue
        value = read_json(binding)
        applied = value.get("applied")
        if isinstance(applied, dict) and applied:
            return applied
    return {}


def _remove_fragment(root: Path, applied: dict[str, Any]) -> bool:
    """Take ``applied`` out of the checkout's ``.claude/settings.local.json``,
    deleting the file when nothing else is in it. Returns True when the
    file changed."""
    settings = root / SETTINGS
    if not applied or not settings.is_file():
        return False
    changed = update_json(settings, lambda current: merge(current, applied, {})[0])
    if changed and read_json(settings) == {}:
        settings.unlink()
    return changed


def _remove_codex_profile(root: Path, merger: str | None) -> bool:
    """Take the recorded Codex profile out of the checkout's
    ``.codex/config.toml`` and delete the record."""
    record = root / CODEX_RECORD
    if not record.is_file():
        return False
    if read_json(record).get("applied"):
        if not merger:
            raise ToolError(f"{record} records a Codex profile, but the registry names no configMerger to remove it")
        result = subprocess.run(
            [merger, "apply", "--format", "toml", "--target", str(root / CODEX_CONFIG),
             "--fragment", "/dev/stdin", "--state-file", str(record), "--name", "agent-sandbox-migrate"],
            input="{}", text=True, capture_output=True,
        )
        if result.returncode:
            raise ToolError(f"cannot remove the Codex profile from {root / CODEX_CONFIG}: {result.stderr.strip()}")
    record.unlink()
    config = root / CODEX_CONFIG
    try:
        if config.is_file() and not config.read_text(encoding="utf-8").strip():
            config.unlink()
        config.parent.rmdir()
    except OSError:
        pass
    return True


def migrate_checkout(root: Path, merger: str | None) -> list[str]:
    """Take the sandbox files out of one checkout. Returns what changed,
    as phrases for the report."""
    done = []
    if _remove_fragment(root, _applied(root)):
        done.append("removed the sandbox fragment from .claude/settings.local.json")
    if _remove_codex_profile(root, merger):
        done.append("removed the Codex permission profile")
    for path in (BINDING, OLD_BINDING):
        if (root / path).is_file() or (root / path).is_symlink():
            (root / path).unlink()
            done.append(f"deleted {path}")
    shutil.rmtree(root / ".agent-sandbox" / "creds", ignore_errors=True)
    for directory in (root / ".agent-sandbox", root / ".claude" / "claude-code-sandbox"):
        try:
            directory.rmdir()
        except OSError:
            pass
    return done


def _refresh_live_codex_policies() -> None:
    """Drop the checkout root from the command environment of the native
    Codex runs still alive, whose bwrap entry point accepts only the
    variables of the profile."""
    from .run import runtime_dir

    try:
        entries = list(runtime_dir().iterdir())
    except OSError:
        return
    for entry in entries:
        policy = entry / "codex.json"
        if not entry.name.startswith("run-") or entry.is_symlink() or policy.is_symlink() or not policy.is_file():
            continue

        def drop(value: dict[str, Any]) -> dict[str, Any] | None:
            env = value.get("command_env") or {}
            if "AGENT_SANDBOX_ROOT" not in env:
                return None
            return {**value, "command_env": {k: v for k, v in env.items() if k != "AGENT_SANDBOX_ROOT"}}

        try:
            update_json(policy, drop)
        except (OSError, ToolError):
            continue


def migrate(directories: list[Path], once: bool, merger: str | None, quiet: bool = False) -> int:
    marker = state_dir() / MARKER
    if once and marker.exists():
        return 0
    failed = False
    for root in find_checkouts(directories):
        try:
            done = migrate_checkout(root, merger)
        except (OSError, ToolError, json.JSONDecodeError) as e:
            print(f"agent-sandbox: {root}: migration failed: {e}", file=sys.stderr)
            failed = True
            continue
        if done and not quiet:
            print(f"agent-sandbox: {root}: {'; '.join(done)}")
    _refresh_live_codex_policies()
    if failed:
        return 1
    try:
        (state_dir() / EXPIRING_INDEX).unlink()
    except FileNotFoundError:
        pass
    if once:
        write_text_atomic(marker, "")
    return 0
