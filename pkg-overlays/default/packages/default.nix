# SPDX-License-Identifier: MIT
# The `pkgs.ch-ai-workbench.*` scope: the merge tool that converges
# declared settings into the config files the agents read, the sandbox CLI, its plugin, the
# Landlock shim, the trusted-executable stub and service, the
# FUSE mount broker for sandboxes, the claude-consent prompt tool, the claude-response-judge client the
# tic-check hooks ask a decision model through, the MCP server that
# leases microvm guests of the user to sessions, and the agent bus.
{ callPackage, ... }:
{
  agent-bus = callPackage ./agent-bus { };
  agent-config = callPackage ./agent-config { };
  agent-sandbox = callPackage ./agent-sandbox {
    agent-config = callPackage ./agent-config { };
  };
  agent-sandbox-plugin = callPackage ./agent-sandbox-plugin { };
  claude-consent = callPackage ./claude-consent { };
  claude-response-judge = callPackage ./claude-response-judge { };
  fuse-mount-broker = callPackage ./fuse-mount-broker { };
  landlock-shim = callPackage ./landlock-shim { };
  microvm-mcp = callPackage ./microvm-mcp { };
  udev-monitor-bridge = callPackage ./udev-monitor-bridge { };
  trusted-exec = callPackage ./trusted-exec { };
}
