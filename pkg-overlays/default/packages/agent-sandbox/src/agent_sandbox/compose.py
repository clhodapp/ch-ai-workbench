# SPDX-License-Identifier: MIT
"""Composition: a set of sandbox modules turned into one settings
fragment.

The home-manager module compiles every declared sandbox module into a
*part* (the grants it declares) and the always-present runtime into the
*base* part (the shells and helpers). The registry names the modules of
the *profile*: every declared module except those only agents add. The
home-manager module composes the profile when it builds
(``agent-sandbox profile``), and ``agent-sandbox run`` composes the
profile plus the agent's modules for each run. Composition is a union:

- Modules are resolved from the given names, following each module's
  ``requires``.
- Every list grant (read and write paths, domains, excluded commands, unix
  sockets) is the union of the modules' lists. ``null`` in every module
  leaves the key out of the fragment; a list in any module puts it in.
- The fragment sets no ``PATH``: sandboxed commands run with the PATH of
  the Claude Code process, the user's profile.
- Environment variables and settings passthrough merge; two modules that
  set the same variable or settings scalar to different values are an
  error, reported when the profile builds.

A unix-socket allowlist is enforced by the base part's socket shell, a
Landlock wrapper that reads the allowlist from ``SOCKETS_ENV_VAR`` in the
settings env. That env is write-guarded at both the sandbox and
permission layers, and Landlock restrictions only narrow once applied, so
a command cannot widen the allowlist for itself or its children.

A device list reaches the sandbox the same way: the base part's bwrap
wrapper reads it from ``DEVICES_ENV_VAR`` and binds each listed device
node into every sandbox it builds. The variable is in every fragment,
empty when no module lists a device, and its presence is what tells the
wrapper that it builds a sandbox of this profile.
"""

from __future__ import annotations

import json
from typing import Any

from .files import ToolError
from .registry import load_part

SOCKETS_ENV_VAR = "AGENT_SANDBOX_UNIX_SOCKETS"
# Unix sockets every narrowed socket allowlist includes.
BASE_SOCKETS = [
    "/run/nscd/socket",
    "/run/systemd/userdb/io.systemd.Multiplexer",
]
DEVICES_ENV_VAR = "AGENT_SANDBOX_DEVICES"
FRAGMENT_LIMIT = 100_000

_LIST_GRANTS = (
    "extraAllowRead",
    "allowWrite",
    "allowedDomains",
    "deniedDomains",
    "excludedCommands",
    "allowUnixSockets",
    "devices",
)


def module_names(registry: dict[str, Any]) -> list[str]:
    return sorted((registry.get("modules") or {}).keys())


def check_known(registry: dict[str, Any], names: list[str]) -> None:
    known = registry.get("modules") or {}
    unknown = sorted(n for n in names if n not in known)
    if unknown:
        raise ToolError(
            f"unknown sandbox module(s) {', '.join(unknown)} "
            f"(declared: {', '.join(sorted(known)) or 'none at all'})"
        )


def profile_modules(registry: dict[str, Any]) -> list[str]:
    """The modules of the profile, as the registry names them."""
    return sorted(registry.get("profile") or [])


def resolve(registry: dict[str, Any], chosen: list[str]) -> dict[str, dict[str, Any]]:
    """The given modules closed over ``requires``. Returns the loaded
    parts keyed by module name."""
    pending = list(chosen)
    check_known(registry, pending)
    parts: dict[str, dict[str, Any]] = {}
    while pending:
        name = pending.pop()
        if name in parts:
            continue
        part = load_part(registry["modules"][name], f"module '{name}'")
        parts[name] = part
        requires = part.get("requires") or []
        check_known(registry, requires)
        pending.extend(requires)
    return parts


def _union(values: list[list[Any] | None]) -> list[Any] | None:
    """Concatenate the lists in order, dropping repeated entries. Entries
    are compared by their JSON text, so settings lists of objects merge
    like lists of strings."""
    present = [v for v in values if v is not None]
    if not present:
        return None
    out: list[Any] = []
    seen: set[str] = set()
    for value in present:
        for entry in value:
            key = json.dumps(entry, sort_keys=True)
            if key not in seen:
                seen.add(key)
                out.append(entry)
    return out


def _merge_settings(dst: dict[str, Any], src: dict[str, Any], owner: str, where: str = "") -> None:
    for key, value in src.items():
        path = f"{where}.{key}" if where else key
        if key not in dst:
            dst[key] = value
        elif isinstance(value, dict) and isinstance(dst[key], dict):
            _merge_settings(dst[key], value, owner, path)
        elif isinstance(value, list) and isinstance(dst[key], list):
            dst[key] = _union([dst[key], value])
        elif dst[key] != value:
            raise ToolError(
                f"module '{owner}' sets settings key {path} to {value!r}, "
                f"which another module sets to {dst[key]!r}"
            )


def compose(registry: dict[str, Any], chosen: list[str]) -> dict[str, Any]:
    """The settings fragment of the modules ``chosen``."""
    base = load_part(registry.get("base"), "the base part")
    parts = resolve(registry, chosen)
    names = sorted(parts)
    ordered = [parts[n] for n in names]

    grants = {key: _union([p.get(key) for p in ordered]) for key in _LIST_GRANTS}

    fs: dict[str, Any] = {}
    if grants["extraAllowRead"] is not None:
        fs["allowRead"] = grants["extraAllowRead"]
    if grants["allowWrite"] is not None:
        fs["allowWrite"] = grants["allowWrite"]

    # An explicit allow-all in any module wins and gets no narrowing; a
    # non-empty allowlist otherwise opens upstream's all-or-nothing Linux
    # filter and narrows it again through the socket shell.
    allow_all_values = [p.get("allowAllUnixSockets") for p in ordered]
    sockets = grants["allowUnixSockets"]
    narrows = True not in allow_all_values and bool(sockets)
    if narrows:
        # On NixOS, glibc resolves users, groups and hosts through nscd,
        # whose NSS modules include nss-systemd, which reads systemd's
        # user database. Without these sockets a user that /etc/passwd
        # lacks does not resolve, and programs that look up their own
        # user (ssh among them) fail.
        sockets = sockets + [s for s in BASE_SOCKETS if s not in sockets]
    if True in allow_all_values or narrows:
        allow_all: bool | None = True
    elif False in allow_all_values:
        allow_all = False
    else:
        allow_all = None

    env: dict[str, str] = {
        "SHELL": base["socketShell"] if narrows else base["shell"],
        DEVICES_ENV_VAR: "\n".join(grants["devices"] or []),
    }
    if narrows:
        env[SOCKETS_ENV_VAR] = "\n".join(sockets or [])
    for name, part in zip(names, ordered):
        for key, value in (part.get("env") or {}).items():
            if key in env and env[key] != value:
                raise ToolError(
                    f"module '{name}' sets env {key}={value!r}, which another "
                    f"module (or the runtime) sets to {env[key]!r}"
                )
            env[key] = value
    sandbox: dict[str, Any] = {
        "enabled": True,
        "failIfUnavailable": True,
        "allowUnsandboxedCommands": False,
    }
    if fs:
        sandbox["filesystem"] = fs
    net: dict[str, Any] = {}
    local_bindings = [p.get("allowLocalBinding") for p in ordered]
    if any(value is not None for value in local_bindings):
        net["allowLocalBinding"] = True in local_bindings
    for key in ("allowedDomains", "deniedDomains"):
        if grants[key] is not None:
            net[key] = grants[key]
    if sockets is not None:
        net["allowUnixSockets"] = sockets
    if allow_all is not None:
        net["allowAllUnixSockets"] = allow_all
    if net:
        sandbox["network"] = net
    if grants["excludedCommands"] is not None:
        sandbox["excludedCommands"] = grants["excludedCommands"]
    fragment: dict[str, Any] = {"sandbox": sandbox, "env": env}

    # The parts' passthrough settings cannot touch the keys generated
    # above: the home-manager module rejects such a part at build time.
    extra: dict[str, Any] = {}
    for name, part in zip(names, ordered):
        _merge_settings(extra, part.get("settings") or {}, name)
    _merge_settings(fragment, extra, "passthrough")

    size = len(json.dumps(fragment, indent=2))
    if size > FRAGMENT_LIMIT:
        raise ToolError(
            f"the fragment for modules {', '.join(names) or '(none)'} is "
            f"{size} bytes (> {FRAGMENT_LIMIT}): the sandbox rules are passed "
            "through the exec environment and hit E2BIG around 128KB; trim "
            "the modules' grants"
        )
    return fragment


def profile(registry: dict[str, Any]) -> dict[str, Any]:
    """The Claude Code profile: the fragment of the profile modules, plus
    the registry's ``jobScratch`` as a writable path (where the
    session-start hook points a background job's scratch) and its
    ``guards`` as paths no sandboxed command may write."""
    fragment = compose(registry, profile_modules(registry))
    fs = fragment["sandbox"].setdefault("filesystem", {})
    if registry.get("jobScratch"):
        fs["allowWrite"] = _union([fs.get("allowWrite") or [], [registry["jobScratch"]]])
    if registry.get("guards"):
        fs["denyWrite"] = _union([fs.get("denyWrite") or [], list(registry["guards"])])
    if not fs:
        del fragment["sandbox"]["filesystem"]
    return fragment
