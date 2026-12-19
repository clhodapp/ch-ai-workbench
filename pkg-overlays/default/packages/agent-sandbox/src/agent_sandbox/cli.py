# SPDX-License-Identifier: MIT
"""agent-sandbox: one sandbox profile, composed from nix-declared sandbox
modules, for every coding agent of the user.

A sandbox module says what one kind of tooling needs inside the sandbox:
its executables, domains, sockets and writable paths. The profile is
every module the home-manager configuration declares, except those only
agents add. The home-manager module composes it when it builds
(``agent-sandbox profile``) and merges it into ``~/.claude/settings.json``
at activation, so every Claude Code session runs inside it, in whatever
directory it starts. ``agent-sandbox run`` runs OpenCode and Codex inside
the profile plus the agent's own modules. A session reads its sandbox
rules at launch, so a new profile reaches a running session only after it
is stopped and started again.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import sys
from pathlib import Path
from typing import Any

from .compose import module_names, profile, profile_modules
from .files import ToolError, cache_dir, state_dir, write_text_atomic
from .registry import load_part, load_registry
from .report import agents_adding, describe, describe_text, services, services_text


def cmd_list(args: argparse.Namespace) -> int:
    registry = load_registry()
    in_profile = set(profile_modules(registry))
    for name in module_names(registry):
        part = load_part(registry["modules"][name], f"module '{name}'")
        notes = []
        if name not in in_profile:
            agents = agents_adding(registry, name)
            notes.append(f"for {', '.join(agents)}" if agents else "in no profile")
        if part.get("requires"):
            notes.append(f"requires {', '.join(part['requires'])}")
        line = name + (f" ({'; '.join(notes)})" if notes else "")
        if part.get("description"):
            line += f": {part['description']}"
        print(line)
    return 0


def cmd_show(args: argparse.Namespace) -> int:
    """What the profile allows, module by module, and the state of the
    shared services; with module names, what those modules allow."""
    registry = load_registry()
    names = args.modules or profile_modules(registry)
    for i, name in enumerate(names):
        if i:
            print()
        print(describe_text(describe(registry, name)))
    if args.modules:
        return 0
    agent_only = [name for name in module_names(registry) if name not in profile_modules(registry)]
    if agent_only:
        print()
        print("Added only for agent runs: " + ", ".join(
            f"{name} ({', '.join(agents_adding(registry, name)) or 'no agent'})" for name in agent_only
        ))
    print()
    print(services_text(services(registry)))
    return 0


def cmd_profile(args: argparse.Namespace) -> int:
    """Print the Claude Code profile the registry composes to."""
    print(json.dumps(profile(load_registry()), indent=2))
    return 0


def cmd_mcp(args: argparse.Namespace) -> int:
    from .mcp import serve

    return serve()


def cmd_migrate(args: argparse.Namespace) -> int:
    from .migrate import migrate

    merger = None
    try:
        merger = load_part(load_registry().get("base"), "the base part").get("configMerger")
    except ToolError:
        pass
    return migrate([Path(d).expanduser() for d in args.directories], args.once, merger, args.quiet)


def creds_dir() -> Path:
    """The owned credential copies: written outside the sandbox, readable
    inside it, write-guarded with the rest of the state directory. Its
    path is known when the home-manager configuration evaluates, so
    wrappers name it literally."""
    return state_dir() / "creds"


def provision_creds() -> list[str]:
    """Materialize the registry's credential files as user-owned copies
    under the creds dir, so sandboxed tools whose config ownership
    checks reject the store-symlinked originals can read them.

    Runs outside the sandbox (activation, the session-start hook, and
    ``agent-sandbox run`` before it starts the sandbox), so the invoking
    user owns the copies (inside the sandbox's user namespace, the
    store's root owner maps to nobody). A registry entry with a null
    source is created as an empty 0600 file, a drop point for a runtime
    provisioner to fill with a delegated credential. Returns the target
    filenames written. Best-effort per entry; a missing source is
    skipped (nothing to copy)."""
    registry = load_registry()
    creds = registry.get("credentials") or {}
    if not creds:
        return []
    out = creds_dir()
    written: list[str] = []
    for entry in creds.values():
        target = entry.get("target")
        if not target:
            continue
        dest = out / target
        source = entry.get("source")
        if source is None:
            # Drop point for a provisioner: ensure an empty owned file
            # exists, but never clobber content a provisioner has placed.
            if not dest.exists():
                write_text_atomic(dest, "")
                written.append(target)
            continue
        try:
            content = Path(source).expanduser().read_text(encoding="utf-8")
        except (FileNotFoundError, IsADirectoryError, PermissionError, OSError):
            continue  # an absent or unreadable source has nothing to materialize
        try:
            if dest.read_text(encoding="utf-8") == content:
                continue
        except OSError:
            pass
        write_text_atomic(dest, content)
        written.append(target)
    return written


def cmd_provision(args: argparse.Namespace) -> int:
    provision_creds()
    return 0


def redirect_job_tmp() -> str | None:
    """Make $CLAUDE_JOB_DIR/tmp writable from sandboxed commands.

    Background jobs are told to use $CLAUDE_JOB_DIR/tmp for scratch, but
    it lives under ~/.claude, which the sandbox keeps write-protected
    regardless of grants, and no static allowWrite can name a per-job
    path. The job's tmp becomes a symlink to ``jobs/<id>/tmp`` under the
    user's agent-sandbox cache directory, which the profile makes
    writable (the registry's ``jobScratch``). Sandboxed commands cannot
    remove the link (the job dir is read-only to them); job cleanup
    removes the link, not the target, so targets whose job is gone are
    pruned here. Returns the target when a redirect was made, else None.
    """
    job_dir = os.environ.get("CLAUDE_JOB_DIR")
    if not job_dir:
        return None
    jobs_root = Path(job_dir).parent
    scratch_root = cache_dir() / "jobs"
    if scratch_root.is_dir():
        for orphan in scratch_root.iterdir():
            if orphan.is_dir() and not (jobs_root / orphan.name).exists():
                shutil.rmtree(orphan, ignore_errors=True)
    tmp = Path(job_dir) / "tmp"
    if tmp.is_symlink() or not tmp.is_dir():
        return None
    target = scratch_root / Path(job_dir).name / "tmp"
    target.mkdir(parents=True, exist_ok=True)
    for child in tmp.iterdir():
        shutil.move(str(child), str(target / child.name))
    tmp.rmdir()
    tmp.symlink_to(target)
    return str(target)


def cmd_hook_session_start(args: argparse.Namespace) -> int:
    """Advisory SessionStart hook: refresh the owned credential copies and
    redirect the job scratch dir. Always exits 0, because the sandbox
    must stay correct without hooks."""
    try:
        target = redirect_job_tmp()
        if target:
            print(
                f"agent-sandbox: $CLAUDE_JOB_DIR/tmp now points at {target} "
                "so sandboxed commands can write there"
            )
        creds = provision_creds()
        if creds:
            print(
                "agent-sandbox: refreshed owned credential copies "
                f"({', '.join(sorted(creds))}) so sandboxed tools can read them"
            )
    except Exception as e:  # noqa: BLE001 (advisory surface: never block a session)
        print(f"agent-sandbox: hook error (advisory): {e}")
    return 0


def cmd_run(args: argparse.Namespace) -> int:
    from .run import run

    command = args.agent_command
    if command and command[0] == "--":
        command = command[1:]
    return run(args.agent, command, Path(args.directory))


def cmd_codex_bwrap(args: argparse.Namespace) -> int:
    from .codex import bwrap_command

    command = args.agent_command
    if command and command[0] == "--":
        command = command[1:]
    policy = json.loads(Path(args.policy).read_text())
    argv = bwrap_command(command, policy)
    # The device wrapper finds the real bwrap on PATH. Do not let it
    # rediscover this native wrapper and recurse back into itself.
    env = {**os.environ, "AGENT_SANDBOX_NATIVE_BWRAP_ACTIVE": "1"}
    if policy.get("path"):
        env["PATH"] = policy["path"]
    os.execve(argv[0], argv, env)


def cmd_codex_temp_bwrap(args: argparse.Namespace) -> int:
    from .codex import private_tmp_bindings

    command = args.agent_command
    if command and command[0] == "--":
        command = command[1:]
    policy = json.loads(Path(args.policy).read_text())
    bindings = private_tmp_bindings(command, policy)
    if bindings:
        boundary = command.index("--")
        command = [*command[:boundary], *bindings, *command[boundary:]]
    env = {**os.environ, "AGENT_SANDBOX_NATIVE_BWRAP_ACTIVE": "1"}
    command_path = policy.get("command_env", {}).get("PATH") or policy.get("path")
    if command_path:
        env["PATH"] = command_path
    os.execve(args.bwrap, [args.bwrap, *command], env)


def cmd_codex_socket_boundary(args: argparse.Namespace) -> int:
    command = args.agent_command
    if command and command[0] == "--":
        command = command[1:]
    argv = [args.landlock, *command]
    os.execvp(argv[0], argv)


def cmd_codex_exec(args: argparse.Namespace) -> int:
    from .codex import exec_native

    command = args.agent_command
    exec_native(command[1:] if command and command[0] == "--" else command)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="agent-sandbox",
        description="One sandbox profile, composed from nix-declared sandbox modules, for every coding agent",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    def add(name: str, fn: Any, **kwargs: Any) -> argparse.ArgumentParser:
        p = sub.add_parser(name, **kwargs)
        p.set_defaults(fn=fn)
        return p

    add("list", cmd_list, help="list the declared sandbox modules")

    p = add("show", cmd_show, help="show what the profile allows, module by module, and the shared services")
    p.add_argument("modules", nargs="*", metavar="MODULE", help="show these modules only")

    add("profile", cmd_profile, help="print the Claude Code profile the registry composes to")

    add("mcp", cmd_mcp, help="serve the agent tools over MCP on stdio")

    p = add(
        "migrate",
        cmd_migrate,
        help="remove the per-checkout sandbox files from the checkouts found under DIR",
    )
    p.add_argument("directories", nargs="*", metavar="DIR")
    p.add_argument("--once", action="store_true", help="do nothing after one run that finished without errors")
    p.add_argument("--quiet", action="store_true")

    p = add(
        "run",
        cmd_run,
        help="run an agent's command inside the profile plus the agent's modules",
    )
    p.add_argument(
        "-C",
        dest="directory",
        default=".",
        metavar="DIR",
        help="start in DIR (default: the current directory); its checkout is writable",
    )
    p.add_argument("agent", metavar="AGENT")
    p.add_argument("agent_command", nargs=argparse.REMAINDER, metavar="-- COMMAND")

    add("provision", cmd_provision, help=argparse.SUPPRESS)

    p = add("codex-bwrap", cmd_codex_bwrap, help=argparse.SUPPRESS)
    p.add_argument("--policy", required=True)
    p.add_argument("agent_command", nargs=argparse.REMAINDER)
    p = add("codex-temp-bwrap", cmd_codex_temp_bwrap, help=argparse.SUPPRESS)
    p.add_argument("--policy", required=True)
    p.add_argument("--bwrap", required=True)
    p.add_argument("agent_command", nargs=argparse.REMAINDER)
    p = add("codex-socket-boundary", cmd_codex_socket_boundary, help=argparse.SUPPRESS)
    p.add_argument("--landlock", required=True)
    p.add_argument("agent_command", nargs=argparse.REMAINDER)
    p = add("codex-exec", cmd_codex_exec, help=argparse.SUPPRESS)
    p.add_argument("agent_command", nargs=argparse.REMAINDER)

    add("hook-session-start", cmd_hook_session_start, help=argparse.SUPPRESS)

    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        return args.fn(args)
    except ToolError as e:
        print(f"agent-sandbox: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
