# SPDX-License-Identifier: MIT
"""Compile the profile into Codex's native sandbox.

Codex, like Claude Code, constructs the command sandbox itself. Its
bubblewrap wrapper inserts Landlock into the *final* command, after the
native helper has finished mounting filesystems and routing its proxy.

The grants become one permission profile, ``agent-sandbox``. Each
``agent-sandbox run`` merges it into ``$CODEX_HOME/config.toml`` with
``agent-config apply`` (the record of what was applied lives in the state
directory), so a thread a shared Codex server starts later, in any
directory, resolves the same profile. That copy names no checkout: its
``:workspace`` base makes the working directory of each thread writable.
The launch itself passes the profile again as ``-c`` overrides, with the
checkout it started in writable, and its git metadata when a module allows git.
"""

from __future__ import annotations

import copy
import json
import os
import grp
import pwd
import shlex
import subprocess
import tomllib
from pathlib import Path
from typing import Any

from .files import ToolError, state_dir, update_json, write_text_atomic

POLICY_ENV = "AGENT_SANDBOX_CODEX_POLICY"
PROFILE = "agent-sandbox"
# The command environment the bwrap entry point accepts from a policy.
COMMAND_ENV_KEYS = ("PATH", "SANDBOX_RUNTIME", "LD_PRELOAD", "AGENT_SANDBOX_UDEV_SOCKET")


def config_record() -> Path:
    """The record of the profile this tool applied to Codex's user
    configuration: the merge base of the next run."""
    return state_dir() / "codex-config.json"


def codex_home(env: dict[str, str]) -> Path:
    return Path(env.get("CODEX_HOME") or str(Path(env.get("HOME", str(Path.home()))) / ".codex"))


def _selected_profile(config: dict[str, Any]) -> dict[str, Any]:
    return config["permissions"][config["default_permissions"]]


def _write_native_wrapper(wrapper: Path, policy_file: Path, base: dict[str, Any]) -> None:
    write_text_atomic(wrapper, f"#!{base['shell']}\nexec {shlex.quote(base['cli'])} codex-bwrap --policy "
                      f"{shlex.quote(str(policy_file))} -- \"$@\"\n")
    wrapper.chmod(0o500)


def refresh_runtime_command_environment(config: dict[str, Any], base: dict[str, Any]) -> None:
    """Refresh the command routing of every live native run at the
    trusted sandbox boundary.

    Codex may retain a turn's old shell environment. The bwrap entry point
    is invoked for each new command, so it can apply the declared command
    environment and socket grants even for those sessions. This does not
    replace filesystem/network grants.
    """
    from .run import runtime_dir

    command_env = config["shell_environment_policy"]["set"]
    directory = runtime_dir()
    if not directory.exists():
        return
    for entry in directory.iterdir():
        policy_file = entry / "codex.json"
        if (not entry.name.startswith("run-") or entry.is_symlink()
                or not policy_file.is_file() or policy_file.is_symlink()):
            continue
        if entry.stat().st_uid != os.getuid() or entry.stat().st_mode & 0o077:
            continue

        def refresh(value: dict[str, Any]) -> dict[str, Any] | None:
            old_config = value.get("config") or {}
            updated = {**value, "command_env": dict(command_env),
                       "bwrap": base.get("nativeBwrap", value.get("bwrap")),
                       "landlock": base.get("landlock", value.get("landlock"))}
            # Native seccomp opens Unix sockets as a class; Landlock is
            # the per-path enforcement boundary. Sync the profile's IPC
            # grants, preserving transient launch sockets. Track the last
            # synced set so removing a module also revokes its socket.
            if updated.get("sockets") is not None:
                old_static = (old_config.get("permissions") or {}).get(
                    old_config.get("default_permissions"), {}).get("network", {}).get("unix_sockets", {})
                previous = value.get("synced_socket_grants", list(old_static))
                granted = _selected_profile(config).get("network", {}).get("unix_sockets", {})
                selected = sorted(p for p, access in granted.items() if access == "allow")
                updated["sockets"] = sorted((set(updated["sockets"]) - set(previous)) | set(selected))
                updated["synced_socket_grants"] = selected
            return updated

        update_json(policy_file, refresh)
        wrapper = entry / "bin/bwrap"
        if wrapper.parent.is_dir() and not wrapper.parent.is_symlink() and not wrapper.is_symlink():
            _write_native_wrapper(wrapper, policy_file, base)


def apply_user_config(config: dict[str, Any], base: dict[str, Any], env: dict[str, str]) -> None:
    """Merge the profile into ``$CODEX_HOME/config.toml``. Only the
    profile goes there, never a launch's environment or helper paths."""
    merger = base.get("configMerger")
    if not merger:
        raise ToolError("the sandbox registry needs configMerger; activate the updated home-manager configuration")
    result = subprocess.run(
        [merger, "apply", "--format", "toml", "--target", str(codex_home(env) / "config.toml"),
         "--fragment", "/dev/stdin", "--state-file", str(config_record()),
         "--name", "agent-sandbox-codex"],
        input=json.dumps(config), text=True, capture_output=True,
    )
    if result.returncode:
        raise ToolError(f"cannot apply the Codex permission profile: {result.stderr.strip()}")


def check_native_config(root: Path, env: dict[str, str]) -> None:
    """Legacy sandbox settings override named profiles, even at lower
    precedence. Never launch with a silently inactive profile."""
    paths = [Path("/etc/codex/config.toml"), codex_home(env) / "config.toml"]
    paths.extend(p / ".codex/config.toml" for p in [root, *root.parents])

    def legacy(value: Any) -> bool:
        return isinstance(value, dict) and (
            any(k in value for k in ("sandbox_mode", "sandbox_workspace_write"))
            or any(legacy(v) for v in value.values())
        )

    for path in paths:
        if path.is_file() and legacy(tomllib.loads(path.read_text())):
            raise ToolError(f"{path} selects legacy sandbox settings, which override Codex's native "
                            "permission profile; remove sandbox_mode/sandbox_workspace_write before launching")


def git_write_paths(root: Path, filesystem: dict[str, Any]) -> list[str]:
    """Reopen Git metadata only within the launch's existing grants.

    Worktrees and submodules use a .git pointer and may share a common
    directory. A pointer must never become an external filesystem grant.
    Explicit read/write guards remain authoritative.
    """
    entry = root / ".git"
    guarded = [Path(p).resolve() for key in ("denyWrite", "denyRead")
               for p in filesystem.get(key) or []]
    if any(entry.resolve().is_relative_to(base) for base in guarded):
        return []
    targets = [entry]
    metadata = entry
    if entry.is_file():
        pointer = entry.read_text().strip()
        if pointer.startswith("gitdir:"):
            metadata = (root / pointer[len("gitdir:"):].strip()).resolve()
            targets.append(metadata)
            common = metadata / "commondir"
            if common.is_file():
                targets.append((metadata / common.read_text().strip()).resolve())
    writable = [Path(p).resolve() for p in filesystem.get("allowWrite") or []]
    return [str(p) for p in targets
            if any(p.resolve().is_relative_to(base) for base in writable)
            and not any(p.resolve().is_relative_to(base) for base in guarded)]


def configuration(settings: dict[str, Any], root: Path | None, scratch: Path,
                  *, git_write: bool = False, module_env: dict[str, str] | None = None,
                  env: dict[str, str] | None = None) -> dict[str, Any]:
    """Map srt-shaped grants to a native permission profile, refusing
    grants whose meaning Codex cannot preserve. ``root`` is the checkout
    whose git metadata ``git_write`` reopens; None for the copy in the
    user configuration."""
    fs = settings["filesystem"]
    paths: dict[str, Any] = {":root": "read", ":slash_tmp": "read", ":tmpdir": "write"}
    for key, access in (("denyRead", "deny"), ("allowRead", "read"),
                        ("allowWrite", "write"), ("denyWrite", "read")):
        for path in fs.get(key) or []:
            if key == "allowWrite" and path == str(scratch):
                continue  # :tmpdir grants scratch without making the profile launch-specific.
            if any(c in path for c in "*?["):
                raise ToolError(f"Codex native sandbox cannot preserve this {key} glob: {path}")
            paths[path] = access
    if git_write and root is not None:
        paths.update(dict.fromkeys(git_write_paths(root, fs), "write"))
    # Runtime policy and wrappers must stay immutable even if a module
    # grants a broader directory, such as /run/user/UID, and so must the
    # configuration that selects this profile, which the codex module
    # grants with the rest of CODEX_HOME.
    paths[str(scratch.parent.parent)] = "read"
    paths[str(codex_home(env if env is not None else dict(os.environ)) / "config.toml")] = "read"
    net = settings["network"]
    domains = {}
    for key, access in (("allowedDomains", "allow"), ("deniedDomains", "deny")):
        for host in net.get(key) or []:
            if ":" in host:
                raise ToolError(f"Codex native domain rules cannot preserve port-scoped hosts: {host}")
            domains[host] = access
    network: dict[str, Any] = {
        "enabled": bool(net.get("allowedDomains")) or bool(net.get("allowLocalBinding")),
        "domains": domains,
        # The per-launch Emacs bridge belongs in Landlock's runtime policy,
        # not the named profile. Native Unix sockets are already open below;
        # Landlock enforces the full composed pathname list after mounts.
        "unix_sockets": {p: "allow" for p in net.get("allowUnixSockets") or []
                         if not Path(p).is_relative_to(scratch.parent)},
        # Native seccomp's socket switch is all-or-nothing. Landlock,
        # inserted after that stage, enforces the actual pathname list.
        "dangerously_allow_all_unix_sockets": True,
    }
    if "allowLocalBinding" in net:
        # Codex also uses this to exempt local test traffic from its HTTP
        # proxy. Without it, Python sends localhost requests to the host
        # proxy, which correctly rejects private-network destinations.
        network["allow_local_binding"] = net["allowLocalBinding"]
    # The three-way TOML merger drops empty tables. Use the same canonical
    # representation for CLI overrides and the persisted profile.
    for key in ("domains", "unix_sockets"):
        if not network[key]:
            del network[key]
    stable_env = {"SANDBOX_RUNTIME": "1"}
    for key in ("LD_PRELOAD", "AGENT_SANDBOX_UDEV_SOCKET"):
        if key in (module_env or {}):
            stable_env[key] = module_env[key]
    return {
        "default_permissions": PROFILE,
        "approval_policy": "on-request",
        "features": {"network_proxy": True, "shell_snapshot": False},
        "allow_login_shell": False,
        "shell_environment_policy": {"set": stable_env},
        "permissions": {PROFILE: {
            "extends": ":workspace", "filesystem": paths, "network": network,
        }},
    }


def _toml(value: Any) -> str:
    if isinstance(value, dict):
        return "{" + ",".join(f"{json.dumps(k)}={_toml(v)}" for k, v in value.items()) + "}"
    return json.dumps(value)


def config_args(config: dict[str, Any]) -> list[str]:
    args = []
    for key, value in config.items():
        args += ["-c", f"{key}={_toml(value)}"]
    return args


def prepare_native(settings: dict[str, Any], root: Path, scratch: Path,
                   base: dict[str, Any], env: dict[str, str],
                   *, git_write: bool = False, checkout_write: list[str] | None = None,
                   module_env: dict[str, str] | None = None) -> list[str]:
    """Write this launch's policy and bwrap entry point, and return its
    native config overrides. The same file configures codex-acp's child.
    ``settings`` are the srt settings of the launch, with the checkout
    ``root`` writable; ``checkout_write`` names the writable paths that
    belong to the checkout (``root`` by default), which the copy in the
    user configuration leaves out."""
    check_native_config(root, env)
    config = configuration(settings, root, scratch, git_write=git_write, module_env=module_env, env=env)
    # Resume and new-chat configuration must resolve the same profile as
    # launch, less the checkout. Persist before adding transient
    # command-environment overrides.
    user_settings = copy.deepcopy(settings)
    launch_only = set(checkout_write or [str(root)])
    user_settings["filesystem"]["allowWrite"] = [
        path for path in settings["filesystem"]["allowWrite"] if path not in launch_only
    ]
    user_config = configuration(user_settings, None, scratch, module_env=module_env, env=env)
    apply_user_config(user_config, base, env)
    refresh_runtime_command_environment(user_config, base)
    command_env = dict(config["shell_environment_policy"]["set"])
    config["shell_environment_policy"] = {"set": {
        **{k: v for k, v in env.items() if k.startswith("AGENT_SANDBOX_")},
        "PATH": env["PATH"], "SHELL": base["shell"], "SANDBOX_RUNTIME": "1",
        "TMPDIR": str(scratch), "TMPPREFIX": str(scratch / "zsh"),
    }}
    # Unlike a whole-agent sandbox, the native boundary begins at each
    # tool command. Do not apply the socket shell to the trusted parent.
    env["SHELL"] = base["shell"]
    policy = {
        "config": config, "bwrap": base.get("nativeBwrap", base["bwrap"]), "landlock": base["landlock"],
        "path": env["PATH"],
        "command_env": command_env,
        # An explicit open grant stays open. Otherwise even the empty
        # list means no external sockets, not unrestricted access.
        "sockets": None if settings["network"].get("allowAllUnixSockets")
            and not env.get("AGENT_SANDBOX_UNIX_SOCKETS")
            else (settings["network"].get("allowUnixSockets") or []),
    }
    policy_file = scratch.parent / "codex.json"
    # Homed/userdb identities may not occur in /etc/passwd. Resolve the
    # launching identity outside the socket boundary, rather than grant
    # commands access to the host's user-management daemon.
    user = pwd.getpwuid(os.getuid())
    group = grp.getgrgid(os.getgid())
    identity_files = []
    for name, record in (
        ("passwd", f"{user.pw_name}:x:{user.pw_uid}:{user.pw_gid}:{user.pw_gecos}:{user.pw_dir}:{user.pw_shell}"),
        ("group", f"{group.gr_name}:x:{group.gr_gid}:"),
    ):
        source = Path("/etc") / name
        lines = source.read_text().splitlines()
        if not any(line.split(":")[2:3] == record.split(":")[2:3] for line in lines):
            lines.append(record)
        target = scratch.parent / name
        write_text_atomic(target, "\n".join(lines) + "\n")
        identity_files += ["--ro-bind", str(target), str(source)]
    policy["identity_binds"] = identity_files
    env[POLICY_ENV] = str(policy_file)
    config["shell_environment_policy"]["set"][POLICY_ENV] = str(policy_file)
    bin_dir = scratch.parent / "bin"
    bin_dir.mkdir(exist_ok=True)
    bwrap = bin_dir / "bwrap"
    _write_native_wrapper(bwrap, policy_file, base)
    # Both the sandbox helper's launcher and the command environment
    # must find this wrapper ahead of any bundled or system bubblewrap.
    env["PATH"] = str(bin_dir) + ":" + env["PATH"]
    config["shell_environment_policy"]["set"]["PATH"] = env["PATH"]
    write_text_atomic(policy_file, json.dumps(policy, indent=2) + "\n")
    return config_args(config)


def private_tmp_bindings(args: list[str], policy: dict[str, Any]) -> list[str]:
    # Alias the already granted scratch directory at conventional temporary
    # paths. Native builds often ignore TMPDIR and use /tmp or /var/tmp.
    # Consult this command's actual profile so selecting read-only cannot
    # regain writes through a launcher's older, broader configuration.
    temporary_binds = []
    try:
        native = json.loads(args[args.index("--permission-profile") + 1])
        entries = native.get("file_system", {}).get("entries", [])
        temporary = policy.get("config", {}).get("shell_environment_policy", {}).get("set", {}).get("TMPDIR")
        # Codex names the scratch grant either as the special tmpdir
        # entry or, from 0.174, as a write grant on the TMPDIR path.
        scratch_writable = any(
            entry.get("access") == "write"
            and (
                (entry.get("path", {}).get("type") == "special"
                 and entry["path"].get("value", {}).get("kind") == "tmpdir")
                or (entry.get("path", {}).get("type") == "path"
                    and temporary is not None and entry["path"].get("path") == temporary)
            )
            for entry in entries
        )
        if scratch_writable and temporary and Path(temporary).is_absolute():
            temporary_binds = ["--bind", temporary, "/tmp"]
            if Path("/var/tmp").is_dir():
                temporary_binds += ["--bind", temporary, "/var/tmp"]
    except (ValueError, IndexError, TypeError):
        pass
    if temporary_binds and any(args[i:i + 3] == temporary_binds[:3] for i in range(len(args) - 2)):
        return []
    return temporary_binds


def bwrap_command(args: list[str], policy: dict[str, Any]) -> list[str]:
    """Insert socket confinement after native mounts and seccomp setup.
    Preserve the helper's argv0, fd arguments, and chosen user shell."""
    if args in (["--help"], ["--version"]):
        return [policy["bwrap"], *args]
    try:
        outer = args.index("--")
        stage = args.index("--apply-seccomp-then-exec", outer + 1)
        inner = args.index("--", stage + 1)
    except ValueError as e:
        raise ToolError("unrecognized Codex native bubblewrap launch; refusing to omit confinement") from e
    sockets = policy.get("sockets")
    prefix = []
    environment = []
    for key, value in sorted((policy.get("command_env") or {}).items()):
        if key not in COMMAND_ENV_KEYS or not isinstance(value, str):
            raise ToolError("unsupported command environment in native policy")
        if key not in ("LD_PRELOAD", "AGENT_SANDBOX_UDEV_SOCKET"):
            environment += ["--setenv", key, value]
    if sockets is not None:
        prefix = [policy["landlock"], "--restrict-sockets", "--socket-fallback", "closed"]
        for path in sockets:
            prefix += ["--allow", path]
        prefix += ["--"]
    bridge_env = policy.get("command_env") or {}
    preload = bridge_env.get("LD_PRELOAD")
    udev_socket = bridge_env.get("AGENT_SANDBOX_UDEV_SOCKET")
    if preload or udev_socket:
        if not preload or not udev_socket or not Path(preload).is_absolute():
            raise ToolError("incomplete udev monitor environment")
        if sockets is not None and udev_socket not in sockets:
            raise ToolError("udev monitor broker is not in the socket allowlist")
        bridge_exec = str(Path(preload).parent.parent / "bin/udev-monitor-exec")
        prefix += [bridge_exec, preload, udev_socket, "--"]
    temporary_binds = private_tmp_bindings(args, policy)
    # A command must not create another namespace and detach native
    # read-only guards. Landlock also blocks mount operations when used.
    return [policy["bwrap"], "--disable-userns", *args[:outer],
            *(policy.get("identity_binds") or []), *temporary_binds, *environment,
            *args[outer:inner + 1], *prefix, *args[inner + 1:]]


def exec_native(command: list[str]) -> None:
    if not command:
        raise ToolError("codex-exec needs a command")
    path = os.environ.get(POLICY_ENV)
    if not path:
        raise ToolError("codex-exec needs the native policy from agent-sandbox run")
    policy = json.loads(Path(path).read_text())
    os.execvpe(command[0], [command[0], *config_args(policy["config"]), *command[1:]], os.environ)
