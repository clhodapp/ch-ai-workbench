# The agent sandbox as one user-level profile

The agent sandbox applies one profile to every Claude Code session, every
OpenCode run and every Codex run of the user, in whatever directory they
start. The profile is every module the home-manager configuration
declares. Nothing is chosen per checkout, so nothing is enrolled, synced,
expired or declined.

## The profile

The home-manager module composes the profile when it builds: the
`compose` function of the agent-sandbox package runs over the registry of
all modules and writes one fragment. Activation merges that fragment into
`~/.claude/settings.json` through the claude-code module's settings merger
(`agent-config apply`), which keeps the user's other keys:

- `sandbox`: `enabled`, `failIfUnavailable`, `allowUnsandboxedCommands =
  false`, the filesystem and network grants of all modules, and the
  narrowed socket allowlist;
- `env`: `SHELL` (the socket shell), `AGENT_SANDBOX_UNIX_SOCKETS`,
  `AGENT_SANDBOX_DEVICES` and the env of the modules.

No value of the profile depends on a checkout. `AGENT_SANDBOX_ROOT` goes;
the three jobs it had move as follows:

| Job | Before | After |
| --- | --- | --- |
| Turn the `bwrap` wrapper on | `AGENT_SANDBOX_ROOT` or `AGENT_SANDBOX_DEVICES` set | `AGENT_SANDBOX_DEVICES` set (always present in the profile) |
| Owned credential copies (`ssh_config`) | `<checkout>/.agent-sandbox/creds` | `$XDG_STATE_HOME/agent-sandbox/creds`, written by activation and by the session-start hook |
| Job scratch (`$CLAUDE_JOB_DIR/tmp`) | `<checkout>/.agent-sandbox/jobs/<id>/tmp` | `$XDG_STATE_HOME/agent-sandbox/jobs/<id>/tmp` |

The profile's guards deny writes to `~/.claude/settings.json`, the
registry and parts under `~/.config/agent-sandbox`, and the state
directory `$XDG_STATE_HOME/agent-sandbox`, so a sandboxed command cannot
widen the profile, forge a credential copy or answer for a trusted
executable.

## Whole agents

`agent-sandbox run AGENT -- COMMAND` runs OpenCode and Codex inside the
profile, plus the agent's own module. The checkout the agent starts in
(the nearest `.git` above the working directory, else the working
directory) is writable, as Claude Code makes its working directory
writable; it chooses no grants.

- OpenCode runs under sandbox-runtime with the profile's settings.
- Codex gets one permission profile, `agent-sandbox`, in
  `$CODEX_HOME/config.toml`, instead of one per project in
  `<checkout>/.codex/config.toml`. Worktree inheritance goes, since every
  checkout has the same grants.

## Services every sandbox shares

Each sandboxed process has its own network and PID namespaces, so a
service that agents share runs outside them, as a systemd user service,
and sandboxes reach it through a unix socket in the profile's allowlist.

- **nscd filter** (`agent-sandbox nscd-filter`, socket
  `$XDG_STATE_HOME/agent-sandbox/nscd.sock`). The `bwrap` wrapper binds
  the socket at `/run/nscd/socket` inside the sandbox, the path glibc
  asks. It forwards to nsncd the lookups of users, groups, group
  memberships and services, and of hosts whose names match the profile's
  `allowedDomains`; other host lookups get "not found", and every other
  request is refused. It replaces `/run/nscd/socket` and the systemd user
  database socket in the allowlist.
- **OpenCode service** (one per user). `opencode serve --service` runs as
  a user service inside the profile, listening on a unix socket under
  `$XDG_STATE_HOME/agent-sandbox`. In each OpenCode run, a relay forwards
  the loopback address the service registration names to that socket, so
  every client reaches the same live service.

## What goes

- The verbs `enroll`, `add`, `drop`, `abandon`, `sync`, `decline`,
  `undecline`, `expire` and `scan`, the expiry timer and
  `$XDG_STATE_HOME/agent-sandbox/expiring.json`.
- `<checkout>/.agent-sandbox/binding.json`, the composed fragment in
  `<checkout>/.claude/settings.local.json`, and
  `<checkout>/.codex/config.toml` with its state file.
- The MCP server's `request-module` and `declined-modules` tools; listing
  and describing the modules stays.
- The enroll skill of the plugin.

## Migration

`agent-sandbox migrate` runs once from activation: for every checkout
with a binding it finds (the primary checkouts under the workspace and
their worktrees), it removes the applied fragment from
`.claude/settings.local.json` with the same three-way merge that wrote it,
removes the Codex project config it wrote, and deletes
`.agent-sandbox/binding.json`. A checkout's Claude Code keys stay.
