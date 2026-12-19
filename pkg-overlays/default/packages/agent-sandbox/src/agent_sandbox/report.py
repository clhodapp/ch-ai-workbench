# SPDX-License-Identifier: MIT
"""What the profile allows, module by module, and the state of the
services every sandbox shares.

The CLI's ``show`` and the agent tools (mcp.py) both describe sandbox
modules from here, so a person reading the terminal and an agent reading
a tool result see the same account of each grant.

A module is in the *profile* when the registry lists it there: every
declared module except those only agents add. An agent's modules join the
profile for the runs of that agent (``agent-sandbox run``).
"""

from __future__ import annotations

import subprocess
from typing import Any

from .compose import check_known, module_names, profile_modules
from .registry import load_part


_GRANTS = (
    "allowedDomains",
    "deniedDomains",
    "allowUnixSockets",
    "allowAllUnixSockets",
    "devices",
    "allowWrite",
    "extraAllowRead",
    "excludedCommands",
    "trustedExecutables",
    "env",
    "settings",
)


def agents_adding(registry: dict[str, Any], name: str) -> list[str]:
    """The agents whose runs add module ``name`` to the profile."""
    return sorted(
        agent for agent, spec in (registry.get("agents") or {}).items() if name in (spec.get("modules") or [])
    )


def describe(registry: dict[str, Any], name: str) -> dict[str, Any]:
    """What module ``name`` puts into the sandbox, and where it applies:
    ``profile`` (every session) and ``agents`` (the agents whose runs add
    it)."""
    check_known(registry, [name])
    part = load_part(registry["modules"][name], f"module '{name}'")
    out: dict[str, Any] = {
        "name": name,
        "description": part.get("description") or "",
        "requires": part.get("requires") or [],
        "profile": name in profile_modules(registry),
        "agents": agents_adding(registry, name),
    }
    for key in _GRANTS:
        if part.get(key) is not None:
            out[key] = part[key]
    return out


def overview(registry: dict[str, Any]) -> list[dict[str, Any]]:
    """One entry per declared module: name, description, requires, and
    where it applies."""
    rows = []
    for name in module_names(registry):
        part = load_part(registry["modules"][name], f"module '{name}'")
        row: dict[str, Any] = {
            "name": name,
            "description": part.get("description") or "",
            "requires": part.get("requires") or [],
            "profile": name in profile_modules(registry),
            "agents": agents_adding(registry, name),
        }
        rows.append(row)
    return rows


def describe_text(info: dict[str, Any]) -> str:
    """``describe`` as lines a person reads."""
    lines = [f"{info['name']}: {info['description']}" if info["description"] else info["name"]]
    if info.get("allowedDomains"):
        lines.append("Network domains reachable: " + ", ".join(info["allowedDomains"]))
    if info.get("deniedDomains"):
        lines.append("Network domains denied: " + ", ".join(info["deniedDomains"]))
    if info.get("allowAllUnixSockets"):
        lines.append("Unix sockets: every socket on the host is reachable.")
    elif info.get("allowUnixSockets"):
        lines.append("Unix sockets reachable: " + ", ".join(info["allowUnixSockets"]))
    if info.get("devices"):
        lines.append("Device nodes openable: " + ", ".join(info["devices"]))
    if info.get("allowWrite"):
        lines.append("Writable beyond the working directory: " + ", ".join(info["allowWrite"]))
    if info.get("extraAllowRead"):
        lines.append("Readable in addition: " + ", ".join(info["extraAllowRead"]))
    if info.get("excludedCommands"):
        lines.append("Runs OUTSIDE the sandbox: " + ", ".join(info["excludedCommands"]))
    for trusted in info.get("trustedExecutables") or []:
        where = trusted.get("workingDirectory") or "the working directory of the caller"
        line = (
            f"Trusted executable {trusted['name']}: runs "
            + " ".join([trusted["program"], *trusted.get("args", [])])
            + f" OUTSIDE the sandbox, in {where}, with the arguments and stdin of the caller"
        )
        if trusted.get("passEnv"):
            line += " and the variables " + ", ".join(trusted["passEnv"])
        if trusted.get("description"):
            line += f" ({trusted['description']})"
        lines.append(line)
    if info.get("env"):
        lines.append(
            "Environment: " + ", ".join(f"{key}={value}" for key, value in sorted(info["env"].items()))
        )
    if info.get("settings"):
        lines.append("Extra Claude Code settings: " + ", ".join(sorted(info["settings"])))
    if info["requires"]:
        lines.append("Requires: " + ", ".join(info["requires"]))
    if info.get("profile"):
        lines.append("In the profile of every sandboxed session.")
    if info.get("agents"):
        lines.append("Added for the runs of: " + ", ".join(info["agents"]))
    return "\n".join(lines)


def services(registry: dict[str, Any]) -> list[dict[str, Any]]:
    """The services every sandbox shares, as the registry declares them
    (``services``: name to ``description``, ``unit`` and ``socket``),
    each with the state of its systemd user unit: ``active``,
    ``inactive``, ``failed``, or ``unknown`` when systemd cannot tell."""
    out = []
    for name, spec in sorted((registry.get("services") or {}).items()):
        row = {"name": name, **spec, "state": "unknown"}
        if spec.get("unit"):
            try:
                result = subprocess.run(
                    ["systemctl", "--user", "is-active", spec["unit"]],
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                row["state"] = result.stdout.strip() or "unknown"
            except (OSError, subprocess.TimeoutExpired):
                pass
        out.append(row)
    return out


def services_text(rows: list[dict[str, Any]]) -> str:
    """``services`` as lines a person reads."""
    if not rows:
        return "Shared services: none"
    lines = ["Shared services:"]
    for row in rows:
        line = f"  {row['name']}: {row['state']}"
        if row.get("unit"):
            line += f" ({row['unit']})"
        if row.get("description"):
            line += f", {row['description']}"
        if row.get("socket"):
            line += f"; socket {row['socket']}"
        lines.append(line)
    return "\n".join(lines)
