# SPDX-License-Identifier: MIT
"""Launch agents inside the profile plus the agent's own modules.

Codex receives a native permission profile and applies the socket filter
after constructing each command sandbox (see codex.py). The trusted
Codex/ACP parent runs outside that boundary, as Claude Code does. The
remaining description concerns the whole-agent srt backend (OpenCode).

Claude Code applies the profile itself, to each Bash command. For the
srt backend, ``agent-sandbox run AGENT -- COMMAND`` runs the whole agent
process under sandbox-runtime (``srt``), the sandbox that the sandbox
rules in Claude Code settings are written for. The rules come from the
same composition: the profile's modules and the modules the registry
lists for AGENT (its package, state directories and API hosts). The
checkout the agent starts in, the nearest directory above the working
directory that holds ``.git``, else the working directory, is writable,
as Claude Code makes its working directory writable. What differs from
the Claude Code profile:

- srt reads its rules from a settings file rather than from
  ``~/.claude/settings.json``. The file is written for each run under
  ``$XDG_RUNTIME_DIR/agent-sandbox``, where nothing in the sandbox can
  write. The registry's ``srt`` is ``agent-sandbox-srt``, which reads the
  file and runs the agent through sandbox-runtime's library, taking the
  CLI's arguments. It turns a bare ``*`` among the allowed domains, which
  the srt CLI refuses, into a rule that allows every host the denied
  domains do not name.
- srt grants no write access that is not listed, so the checkout and a
  per-run scratch directory (the agent's ``TMPDIR``) are added to
  ``allowWrite``. The registry's guards (``~/.claude/settings.json``,
  the registry and parts, the state directory) go to ``denyWrite``.
- A unix-socket allowlist is enforced by starting the agent itself through
  the socket shell, so the agent process is narrowed and not only the
  commands it runs.
- srt starts bubblewrap with ``--new-session``, which leaves the agent
  without a controlling terminal, so a terminal UI never hears of a
  window resize. When stdin is a terminal, the agent therefore runs on a
  pseudo-terminal this process owns outside the sandbox: inside,
  ``setsid -c`` makes it the agent's controlling terminal, and this
  process relays bytes and copies each resize of the real terminal onto
  it. Text the agent pushes into its terminal's input reaches only that
  pseudo-terminal.
- An MCP server the agent starts runs inside the sandbox with it, unlike
  the MCP servers of Claude Code. When the registry names the Emacs MCP
  bridge (``emacsMcp``), this process serves it from outside on a socket
  of the run, which the sandbox may reach (``EmacsMcpServer``). This
  process therefore stays the parent of the sandbox for the whole run.
"""

from __future__ import annotations

import fcntl
import json
import os
import select
import signal
import shutil
import socket
import subprocess
import sys
import termios
import threading
import tempfile
import tty
from pathlib import Path
from typing import Any

from .compose import SOCKETS_ENV_VAR, compose, profile_modules, resolve
from .files import ToolError, linked_git_dirs, write_text_atomic, writable_checkout
from .registry import load_part, load_registry

EMACS_MCP_ENV_VAR = "AGENT_SANDBOX_EMACS_MCP"


def runtime_dir() -> Path:
    base = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    return Path(base) / "agent-sandbox"


def srt_settings(
    fragment: dict[str, Any], root: Path | None, guards: list[str], scratch: Path, bwrap: str | None,
    *, git_dirs: list[Path] | None = None,
) -> dict[str, Any]:
    """The srt settings for a composed fragment, with the checkout
    ``root`` and its ``git_dirs`` outside it writable (none when ``root``
    is None). ``guards`` are absolute write-guarded paths."""
    sandbox = fragment.get("sandbox") or {}
    fs = sandbox.get("filesystem") or {}
    net = sandbox.get("network") or {}
    deny = list(fs.get("denyWrite") or [])
    filesystem: dict[str, Any] = {
        "denyRead": list(fs.get("denyRead") or []),
        "allowRead": list(fs.get("allowRead") or []),
        "allowWrite": [*([str(root)] if root is not None else []), *map(str, git_dirs or []), str(scratch),
                       *(fs.get("allowWrite") or [])],
        "denyWrite": [*deny, *(g for g in guards if g not in deny)],
    }
    # srt refuses a settings file whose network table lacks either domain
    # list.
    network: dict[str, Any] = {
        "allowedDomains": list(net.get("allowedDomains") or []),
        "deniedDomains": list(net.get("deniedDomains") or []),
    }
    for key in ("allowUnixSockets", "allowAllUnixSockets", "allowLocalBinding"):
        if key in net:
            network[key] = net[key]
    settings: dict[str, Any] = {"filesystem": filesystem, "network": network}
    if bwrap:
        settings["bwrapPath"] = bwrap
    return settings


def sandboxed_command(
    command: list[str],
    agent: dict[str, Any],
    env: dict[str, str],
    base: dict[str, Any],
    terminal: bool,
) -> list[str]:
    """The command srt runs: the agent's command with the agent's extra
    arguments after its program, started through the socket shell when the
    composition narrows unix sockets, and through ``setsid -c`` on a
    terminal."""
    cmd = [command[0], *(agent.get("args") or []), *command[1:]]
    if env.get(SOCKETS_ENV_VAR):
        cmd = [base["socketShell"], "-c", 'exec "$0" "$@"', *cmd]
    if terminal:
        cmd = [base["setsid"], "-w", "-c", *cmd]
    return cmd


def _copy_winsize(src: int, dst: int) -> None:
    try:
        size = fcntl.ioctl(src, termios.TIOCGWINSZ, b"\0" * 8)
        fcntl.ioctl(dst, termios.TIOCSWINSZ, size)
    except OSError:
        pass


def relay(argv: list[str], env: dict[str, str]) -> int:
    """Run ``argv`` on a new pseudo-terminal, relaying it to this process's
    terminal, and return its exit status the way a shell reports it."""
    master, slave = os.openpty()
    _copy_winsize(sys.stdin.fileno(), master)
    pid = os.fork()
    if pid == 0:
        os.close(master)
        for fd in (0, 1, 2):
            os.dup2(slave, fd)
        if slave > 2:
            os.close(slave)
        try:
            os.execve(argv[0], argv, env)
        finally:
            os._exit(127)
    os.close(slave)
    stdin = sys.stdin.fileno()
    saved = termios.tcgetattr(stdin)
    signal.signal(signal.SIGWINCH, lambda *_: _copy_winsize(stdin, master))
    tty.setraw(stdin)
    try:
        while True:
            try:
                ready, _, _ = select.select([stdin, master], [], [])
            except InterruptedError:
                continue
            if master in ready:
                try:
                    data = os.read(master, 65536)
                except OSError:
                    break
                if not data:
                    break
                os.write(sys.stdout.fileno(), data)
            if stdin in ready:
                data = os.read(stdin, 65536)
                if not data:
                    break
                os.write(master, data)
    finally:
        termios.tcsetattr(stdin, termios.TCSADRAIN, saved)
        signal.signal(signal.SIGWINCH, signal.SIG_DFL)
        os.close(master)
    _, status = os.waitpid(pid, 0)
    if os.WIFSIGNALED(status):
        return 128 + os.WTERMSIG(status)
    return os.WEXITSTATUS(status)


def _prune_scratch(directory: Path) -> None:
    """Best-effort housekeeping must never prevent an agent launch.

    Build trees can contain read-only directories. Do not change their
    permissions or follow symlinks to make cleanup succeed: leave a tree
    we cannot remove and let the new run proceed with a fresh scratch directory.
    """
    try:
        entries = list(directory.iterdir())
    except FileNotFoundError:
        return
    except OSError as error:
        print(f"agent-sandbox: could not inspect old scratch directories: {error}; continuing launch", file=sys.stderr)
        return
    for entry in entries:
        try:
            if not entry.name.startswith("run-") or not entry.name[4:].isdigit():
                continue
            if entry.is_symlink():
                continue
            # Shared-server threads can still use these helpers after the
            # dashboard's launcher exits. Its PID is not a lifetime lease.
            # Keep native runtimes for this boot instead of breaking chats.
            if (entry / "codex.json").is_file():
                continue
            try:
                os.kill(int(entry.name[4:]), 0)
                continue
            except ProcessLookupError:
                pass
            except PermissionError:
                continue
            # shutil's fd-based implementation rejects symlink swaps
            # rather than traversing outside the selected scratch tree.
            shutil.rmtree(entry)
        except FileNotFoundError:
            pass
        except OSError as error:
            print(f"agent-sandbox: could not remove old scratch {entry}: {error}; continuing launch", file=sys.stderr)


def prepare(
    agent_name: str, command: list[str], directory: Path, terminal: bool
) -> tuple[list[str], dict[str, str], "EmacsMcpServer | None"]:
    """The argv and environment that run ``command`` for ``agent_name``
    started in ``directory``, with the Emacs MCP server this run serves
    when the registry names one."""
    root = writable_checkout(directory)
    registry = load_registry()
    agents = registry.get("agents") or {}
    if agent_name not in agents:
        raise ToolError(
            f"the registry declares no agent '{agent_name}' "
            f"(declared: {', '.join(sorted(agents)) or 'none'})"
        )
    agent = agents[agent_name]
    srt = registry.get("srt")
    native = agent.get("backend") == "codex"
    if not srt and not native:
        raise ToolError("the registry names no srt: set runtime.sandboxRuntimePackage and switch")
    base = load_part(registry.get("base"), "the base part")

    modules = [*profile_modules(registry), *(agent.get("modules") or [])]
    fragment = compose(registry, modules)
    env = {**os.environ, **fragment.get("env", {}), **(agent.get("env") or {})}

    # The run's directory holds its srt settings and its scratch; only the
    # scratch is writable inside the sandbox.
    runs = runtime_dir()
    _prune_scratch(runs)
    run_dir = runs / f"run-{os.getpid()}"
    run_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(run_dir, 0o700)
    scratch = run_dir / "tmp"
    # Keep control sockets on the short runtime path, but put native
    # build/test scratch on disk: XDG_RUNTIME_DIR is a small shared tmpfs.
    # Preserve existing runs and never move files beneath live commands.
    if native and base.get("nativeTmpRoot") and not scratch.exists():
        scratch_root = Path(base["nativeTmpRoot"])
        if not scratch_root.is_absolute():
            raise ToolError("nativeTmpRoot must be absolute")
        scratch_root.mkdir(parents=True, exist_ok=True, mode=0o700)
        backing = tempfile.mkdtemp(prefix=f"{run_dir.name}-", dir=scratch_root)
        scratch.symlink_to(backing, target_is_directory=True)
    scratch.mkdir(parents=True, exist_ok=True)
    # srt sets the sandbox's TMPDIR from CLAUDE_CODE_TMPDIR, and to
    # /tmp/claude, shared by every sandbox, without it.
    env["TMPDIR"] = env["CLAUDE_CODE_TMPDIR"] = str(scratch)
    # zsh uses TMPPREFIX for heredocs rather than deriving it from TMPDIR.
    env["TMPPREFIX"] = str(scratch / "zsh")

    # The Emacs MCP server, served from outside the sandbox on a socket of
    # this run (see EmacsMcpServer).
    server = None
    emacs_mcp = registry.get("emacsMcp")
    if emacs_mcp:
        socket_path = run_dir / "emacs-mcp.sock"
        grant_socket(fragment, str(socket_path))
        env.update(fragment["env"])
        env[EMACS_MCP_ENV_VAR] = str(socket_path)
        server = EmacsMcpServer(socket_path, emacs_mcp, root, dict(os.environ))

    guards = list(registry.get("guards") or [])
    # A module that allows git writes makes the git directories of a
    # linked worktree or submodule writable too, which lie outside it.
    git_write = any(part.get("allowGit", False) for part in resolve(registry, modules).values())
    git_dirs = linked_git_dirs(root) if git_write else []
    settings = srt_settings(fragment, root, guards, scratch, base.get("bwrap"), git_dirs=git_dirs)
    # srt can grant only a path that exists, and inside the sandbox the
    # parent of a missing directory is read-only, so an agent could not
    # create its state directory on first use. A directory this process
    # cannot create stays missing, and srt reports it.
    for path in settings["filesystem"]["allowWrite"]:
        try:
            Path(path).mkdir(parents=True, exist_ok=True)
        except OSError:
            pass
    from .cli import provision_creds

    provision_creds()
    if native:
        from .codex import prepare_native

        try:
            args = prepare_native(settings, root, scratch, base, env, git_write=git_write,
                                  checkout_write=[str(root), *map(str, git_dirs)], module_env=fragment["env"])
        except Exception:
            if server is not None:
                server.close()
            raise
        if agent_name == "codex":
            command = [command[0], *args, *command[1:]]
        # The native command helper constructs the filesystem and
        # network boundary; it inserts Landlock immediately before the
        # workload. The trusted Codex/ACP parent stays outside both.
        if terminal:
            command = [base["setsid"], "-w", "-c", *command]
        return command, env, server
    settings_file = run_dir / "srt.json"
    write_text_atomic(settings_file, json.dumps(settings, indent=2) + "\n")
    argv = [srt, "--settings", str(settings_file), "--", *sandboxed_command(command, agent, env, base, terminal)]
    return argv, env, server


def grant_socket(fragment: dict[str, Any], path: str) -> None:
    """Let the sandbox reach the unix socket ``path`` and nothing more:
    the socket joins the composed allowlist, which the socket shell
    enforces, unless a module already allows every socket."""
    net = fragment.setdefault("sandbox", {}).setdefault("network", {})
    env = fragment.setdefault("env", {})
    open_already = net.get("allowAllUnixSockets") and not env.get(SOCKETS_ENV_VAR)
    net["allowUnixSockets"] = [*(net.get("allowUnixSockets") or []), path]
    if open_already:
        return
    net["allowAllUnixSockets"] = True
    listed = [entry for entry in env.get(SOCKETS_ENV_VAR, "").split("\n") if entry]
    env[SOCKETS_ENV_VAR] = "\n".join([*listed, path])


class EmacsMcpServer:
    """The Emacs MCP server for an agent inside the sandbox.

    The bridge `emacs-mcp-stdio` reaches Emacs through the daemon's
    socket, and a process holding that socket can evaluate any Lisp, so
    the sandbox never gets it. Instead this process, outside the sandbox,
    listens on a socket of the run and starts the bridge for each
    connection, with the writable checkout as its working directory: the
    MCP server confines writes to the project of that directory, so the
    agent cannot choose a wider one. Inside the sandbox the bridge
    command only relays its stdio to this socket (it finds the socket in
    ``AGENT_SANDBOX_EMACS_MCP``), so the agent can speak MCP and nothing
    else."""

    def __init__(self, path: Path, command: list[str], cwd: Path, env: dict[str, str]) -> None:
        self.path = path
        self.command = command
        self.cwd = cwd
        self.env = env
        self.children: list[subprocess.Popen[bytes]] = []
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        if path.exists():
            path.unlink()
        self.sock.bind(str(path))
        os.chmod(path, 0o600)
        self.sock.listen(8)
        threading.Thread(target=self._serve, daemon=True).start()

    def _serve(self) -> None:
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            with conn:
                self.children.append(
                    subprocess.Popen(
                        self.command,
                        cwd=self.cwd,
                        env=self.env,
                        stdin=conn.fileno(),
                        stdout=conn.fileno(),
                        stderr=subprocess.DEVNULL,
                        start_new_session=True,
                    )
                )

    def close(self) -> None:
        self.sock.close()
        try:
            self.path.unlink()
        except FileNotFoundError:
            pass
        for child in self.children:
            if child.poll() is None:
                child.terminate()


def supervise(argv: list[str], env: dict[str, str]) -> int:
    """Run ``argv`` as a child, forwarding the signals that end a session,
    and return its exit status the way a shell reports it."""
    child = subprocess.Popen(argv, env=env)
    forward = (signal.SIGHUP, signal.SIGINT, signal.SIGQUIT, signal.SIGTERM)
    previous = {sig: signal.signal(sig, lambda sig, _frame: child.send_signal(sig)) for sig in forward}
    try:
        status = child.wait()
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)
    return 128 - status if status < 0 else status


def run(agent_name: str, command: list[str], directory: Path) -> int:
    if not command:
        raise ToolError("run needs a command after --")
    terminal = sys.stdin.isatty() and sys.stdout.isatty()
    argv, env, server = prepare(agent_name, command, directory, terminal)
    # This process stays the parent of the sandbox, because it serves the
    # Emacs MCP server for the agent inside.
    try:
        if terminal:
            return relay(argv, env)
        return supervise(argv, env)
    finally:
        if server is not None:
            server.close()
