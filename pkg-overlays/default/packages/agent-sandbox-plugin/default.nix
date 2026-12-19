# SPDX-License-Identifier: MIT
# The skills-dir plugin: the advisory SessionStart hook (owned credential
# copies, job scratch redirection) and the agent tools (the CLI's MCP
# server, which describes the profile). Deployed by the home-manager
# module into ~/.claude/skills/agent-sandbox, where it auto-loads as
# agent-sandbox@skills-dir.
#
# The hook is advisory only: the sandbox stays correct without it (it
# always exits 0), and managed policies like allowManagedHooksOnly may
# suppress it entirely.
{
  agent-sandbox,
  lib,
  runCommand,
}:
runCommand "agent-sandbox-plugin"
  {
    agentSandboxTool = agent-sandbox;
    meta = {
      description = "Claude Code skills-dir plugin for agent-sandbox";
      license = lib.licenses.mit;
    };
  }
  ''
    mkdir -p "$out/.claude-plugin" "$out/hooks"
    substitute ${./plugin.json} "$out/.claude-plugin/plugin.json" \
      --subst-var agentSandboxTool
    substitute ${./hooks/hooks.json.in} "$out/hooks/hooks.json" \
      --subst-var agentSandboxTool
  ''
