# SPDX-License-Identifier: MIT
"""A registry on disk, in the shape the home-manager module emits: a base
part, one part per sandbox module, and the modules of the profile."""

import json
from pathlib import Path

BASE = {
    "shell": "/nix/store/bash/bin/bash",
    "socketShell": "/nix/store/agent-sandbox-socket-shell",
}

WORK = {
    "description": "the work tools",
    "extraAllowRead": ["/etc/work"],
}

# What composing just WORK yields.
WORK_FRAGMENT = {
    "sandbox": {
        "enabled": True,
        "failIfUnavailable": True,
        "allowUnsandboxedCommands": False,
        "filesystem": {"allowRead": ["/etc/work"]},
    },
    "env": {
        "SHELL": "/nix/store/bash/bin/bash",
        "AGENT_SANDBOX_DEVICES": "",
    },
}


def write_registry(
    config: Path, modules: dict, profile=None, base=BASE, credentials=None, extra=None
):
    """Write each part and the registry under ``config``; returns the
    part paths by module name, for tests that change a part later.
    ``profile`` names the modules of the profile, by default every
    module that no agent of ``extra`` adds. ``extra`` adds top-level
    registry keys (agents, srt, guards)."""
    parts = config / "parts"
    parts.mkdir(parents=True, exist_ok=True)
    base_path = parts / "base.json"
    base_path.write_text(json.dumps(base))
    paths = {}
    for name, part in modules.items():
        paths[name] = parts / f"module-{name}.json"
        paths[name].write_text(json.dumps(part))
    registry = {
        "base": str(base_path),
        "modules": {name: str(path) for name, path in paths.items()},
    }
    if profile is None:
        agent_modules = {m for agent in ((extra or {}).get("agents") or {}).values() for m in agent.get("modules") or []}
        profile = [name for name in modules if name not in agent_modules]
    registry["profile"] = sorted(profile)
    if credentials is not None:
        registry["credentials"] = credentials
    registry.update(extra or {})
    (config / "registry.json").write_text(json.dumps(registry))
    paths["base"] = base_path
    return paths
