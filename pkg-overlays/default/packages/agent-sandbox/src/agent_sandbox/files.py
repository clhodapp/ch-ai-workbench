# SPDX-License-Identifier: MIT
"""File plumbing: checkout discovery, the user's state and cache
directories, and atomic JSON IO.

A JSON file is written the way Claude Code writes its settings (temp file
in the same directory, mode 0600, atomic rename) with optimistic
concurrency: a live session may save a permission rule mid-update, so the
file's identity is re-checked before the rename and the update retried on
change.
"""

from __future__ import annotations

import json
import os
import tempfile
from collections.abc import Callable
from pathlib import Path
from typing import Any


class ToolError(Exception):
    """Operator-facing error; the CLI prints it without a traceback."""


def find_repo_root(start: Path) -> Path | None:
    """Walk up from ``start`` to the nearest directory containing a
    ``.git`` entry (directory or worktree file)."""
    current = start.resolve()
    for candidate in [current, *current.parents]:
        if (candidate / ".git").exists():
            return candidate
    return None


def writable_checkout(directory: Path) -> Path:
    """The directory a whole agent started in ``directory`` may write:
    the nearest checkout above it, else ``directory`` itself. The root
    directory is never one, because writing it would leave nothing
    read-only."""
    root = find_repo_root(directory) or directory.resolve()
    if root == Path("/"):
        raise ToolError("an agent started in / would get / writable; start it in a checkout or a project directory")
    return root


def linked_git_dirs(root: Path) -> list[Path]:
    """The git directories a checkout at ``root`` whose ``.git`` is a
    pointer file writes outside itself: for a linked worktree its private
    git directory and the common one of the repository, for a submodule
    its git directory. Empty unless the git directory points back at
    ``root`` (a worktree's ``gitdir`` file, a submodule's
    ``core.worktree``), so a forged pointer names nothing."""
    gitfile = root / ".git"
    try:
        if not gitfile.is_file() or gitfile.is_symlink():
            return []
        pointer = gitfile.read_text(encoding="utf-8").strip()
        if not pointer.startswith("gitdir:"):
            return []
        metadata = (root / pointer[len("gitdir:"):].strip()).resolve()
        if (metadata / "gitdir").is_file():
            backlink = (metadata / (metadata / "gitdir").read_text(encoding="utf-8").strip()).resolve()
            common = (metadata / (metadata / "commondir").read_text(encoding="utf-8").strip()).resolve()
            if backlink == gitfile.resolve() and metadata.parent == common / "worktrees":
                return [metadata, common]
            return []
        for line in (metadata / "config").read_text(encoding="utf-8").splitlines():
            key, _, value = line.strip().partition("=")
            if key.strip() == "worktree" and (metadata / value.strip()).resolve() == root.resolve():
                return [metadata]
    except (OSError, ValueError):
        pass
    return []


def _xdg(variable: str, fallback: str) -> Path:
    value = os.environ.get(variable)
    return Path(value) if value else Path.home() / fallback


def state_dir() -> Path:
    """The user's agent-sandbox state: owned credential copies, the
    record of what this tool applied to Codex's configuration, and the
    sockets of the trusted executables. The profile write-guards it."""
    override = os.environ.get("AGENT_SANDBOX_STATE")
    if override:
        return Path(override)
    return _xdg("XDG_STATE_HOME", ".local/state") / "agent-sandbox"


def cache_dir() -> Path:
    """The user's agent-sandbox scratch, which sandboxed commands write:
    the job scratch of Claude Code background jobs and the disk-backed
    scratch of native Codex commands. It lies outside ``state_dir``,
    whose guard would otherwise cover it."""
    override = os.environ.get("AGENT_SANDBOX_CACHE")
    if override:
        return Path(override)
    return _xdg("XDG_CACHE_HOME", ".cache") / "agent-sandbox"


def read_json(path: Path) -> dict[str, Any]:
    try:
        raw = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return {}
    except (IsADirectoryError, PermissionError, OSError):
        # A settings path can be substituted by the worktree/bg-isolation
        # harness, e.g. bound to a character device, not a regular file,
        # which may deny reads. There is no JSON content to merge in that
        # case; treat it as absent rather than crash. A genuine regular
        # file with a real read error still raises.
        if path.is_file():
            raise
        return {}
    if not raw.strip():
        # Empty content (e.g. reading through /dev/null) is not valid
        # JSON but carries nothing to merge; treat it as absent.
        return {}
    try:
        value = json.loads(raw)
    except json.JSONDecodeError as e:
        raise ToolError(f"{path} is not valid JSON: {e}") from e
    if not isinstance(value, dict):
        raise ToolError(f"{path} does not contain a JSON object")
    return value


def _stat_identity(path: Path) -> tuple[int, int] | None:
    try:
        st = path.stat()
    except FileNotFoundError:
        return None
    return (st.st_mtime_ns, st.st_size)


def write_json_atomic(path: Path, value: dict[str, Any]) -> None:
    write_text_atomic(path, json.dumps(value, indent=2) + "\n")


def write_text_atomic(path: Path, text: str, mode: int = 0o600) -> None:
    """Write ``text`` to ``path`` via same-dir temp + rename, mode 0600 by
    default."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        raise


def update_json(
    path: Path,
    fn: Callable[[dict[str, Any]], dict[str, Any] | None],
    retries: int = 3,
) -> bool:
    """Read-modify-write with optimistic concurrency.

    ``fn`` maps the current content to the next content, or returns None to
    signal no change. Returns True when a write happened.
    """
    for _ in range(retries):
        before = _stat_identity(path)
        current = read_json(path)
        result = fn(current)
        if result is None or result == current:
            return False
        if _stat_identity(path) != before:
            continue  # concurrent writer; re-read and retry
        write_json_atomic(path, result)
        return True
    raise ToolError(
        f"{path} kept changing underneath the update (a live session writing?); giving up"
    )
