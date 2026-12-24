# agent-sandbox

Nix-authored configuration for the native command sandboxes of
[Claude Code] and Codex, and a whole-agent sandbox for OpenCode. The
`agent-sandbox` Home Manager module declares named sandbox **modules**.
Each module says what one kind of tooling (git, nix, a language
toolchain) needs inside the sandbox, such as network domains, unix
sockets, writable paths and device nodes. The **profile** is every
declared module except those an agent lists in `agents.<name>.modules`.
Every Claude Code session of the user runs inside the profile, in
whatever directory it starts. `agent-sandbox run` gives OpenCode and
Codex the profile plus the agent's own modules.

[Claude Code]: https://code.claude.com

Where things live in this repository:

| Piece | Path |
|---|---|
| Home Manager module (`ch-ai-workbench.agent-sandbox.*`) | `modules/homeManager/agent-sandbox/default.nix` |
| CLI (Python, stdlib only) | `pkg-overlays/default/packages/agent-sandbox/` |
| Skills-dir plugin (session-start hook, agent tools MCP server) | `pkg-overlays/default/packages/agent-sandbox-plugin/` |
| Landlock shim (unix-socket narrowing) | `pkg-overlays/default/packages/landlock-shim/` |
| `trusted-exec` (trusted-executable stub and service, Rust, std only) | `pkg-overlays/default/packages/trusted-exec/` |
| uevent monitor broker and preload library | `pkg-overlays/default/packages/udev-monitor-bridge/` |
| FUSE mount broker and its `fusermount3` | `pkg-overlays/default/packages/fuse-mount-broker/` |

## Principles

- **Native command sandboxes enforce the policy** for Claude Code and
  Codex. OpenCode runs whole under sandbox-runtime. Nix authors the
  grants.
- **One profile for the user.** No value of the profile depends on a
  checkout, and nothing is written into a checkout. The home-manager
  configuration is the only place the profile changes.
- **The profile guards itself.** Sandboxed commands and Claude Code's
  file tools cannot write the settings that hold the profile, the
  registry it is composed from, or the state directory.
- **Co-ownership of `~/.claude/settings.json`.** Claude Code also writes
  that file. The claude-code module's settings merger (`agent-config
  apply`) changes only the keys the declared settings name, and keeps
  every other key.
- **Fail closed, degrade loud.** The profile sets `failIfUnavailable`
  and `allowUnsandboxedCommands = false`. Hooks are advisory, and the
  design is correct without them.

## What it does

Each project needs a different combination of tooling, while what it
means to use a given tool (git needs GitHub's domains; nix needs the
daemon socket and its client cache) is the same in every project. A
sandbox module states the second once. The profile carries every
module that no agent lists, so every session can use every tool those
modules declare.

Modules grant access; they do not choose which commands exist.
Sandboxed commands run with the PATH of the Claude Code process, which
is the user's profile plus what the direnv hook of the claude-code
module loads for the session's directory. The home-manager module
installs into the profile what the sandbox itself needs: the sandbox
runtime tools (`runtime.sandboxTools`), the CLI, the ssh wrapper, the
device `bwrap` wrapper, the `gh` wrapper when a module sets
`githubKeyring`, and a stub per trusted executable. The wrappers take
priority over the real tools in the profile. Each one acts only inside
a sandbox of the profile and execs the real tool everywhere else.

direnv puts the directories of a development shell ahead of the
profile, so a shell that provides `ssh` or `gh` would run its plain
tool in place of the wrapper. The ssh, `bwrap` and `gh` wrappers
therefore also go into one directory, which the module gives to the
claude-code module's `direnvPathFirst` option. The direnv hook ends
every environment file it writes by moving that directory to the front
of PATH.

### The profile

The home-manager module compiles every sandbox module into a *part*
holding the grants it declares. One *base* part holds the pinned
shells and the helpers the CLI runs agents with. The registry,
`$XDG_CONFIG_HOME/agent-sandbox/registry.json`, names the parts by
store path, the modules of the profile, the agents, the guards, the
job scratch directory, the shared services and the credential copies.

When the configuration builds, `agent-sandbox profile` composes the
profile from that registry. The result is installed as
`$XDG_CONFIG_HOME/agent-sandbox/profile.json` and given to the
claude-code module's `settingsFiles`. Activation merges it into
`~/.claude/settings.json` with `agent-config apply`, as one fragment
together with the declared Claude Code settings, under one state file.
The profile carries:

- `env.SHELL` pinned to the base bash, or to the socket shell when a
  module lists unix sockets. The profile sets no `PATH`.
- The union of the modules' list grants: read and write paths, allowed
  and denied domains, excluded commands, unix sockets.
- `allowLocalBinding` when a module requests local test servers. This
  also tells Codex to bypass its HTTP proxy for local traffic, so
  ordinary Python HTTP clients can reach servers inside their command's
  network namespace. External destinations still require domain grants.
- The union of the `devices` patterns of the modules, in
  `env.AGENT_SANDBOX_DEVICES`, one pattern per line. The variable is
  always present, and empty when no module lists a device.
- The job scratch directory, `$XDG_CACHE_HOME/agent-sandbox/jobs`, in
  `sandbox.filesystem.allowWrite` (see "Boundaries worth knowing").
- The guards in `sandbox.filesystem.denyWrite`: `~/.claude/settings.json`,
  `$XDG_CONFIG_HOME/agent-sandbox` and `$XDG_STATE_HOME/agent-sandbox`.
- The fail-closed posture: `enabled`, `failIfUnavailable` and
  `allowUnsandboxedCommands = false`.

The module also adds `permissions.deny` rules to the claude-code
module, `Edit(...)` rules for the same three guarded paths, so Claude
Code's file tools cannot write them either.

Composition follows each module's `requires`. Two modules that set the
same environment variable or passthrough setting to different values
make the profile's build fail, with both values named.

A session reads its sandbox rules when it launches. A new profile
reaches a running session only after the user stops it and starts it
again.

## Verbs

| Verb | Effect |
|---|---|
| `list` | The declared modules, with descriptions and requirements; a module outside the profile names the agents that add it |
| `show [MODULE...]` | What the named modules allow. Without names: every profile module, the modules only agent runs add, and the shared services |
| `profile` | Print the Claude Code profile the registry composes to |
| `mcp` | Serve the agent tools over MCP on stdio (the plugin starts it) |
| `migrate [DIR...] [--once] [--quiet]` | Take per-checkout sandbox files out of the checkouts found under each DIR (see "Migration") |
| `run [-C DIR] AGENT -- COMMAND` | Run an agent's command inside the profile plus the agent's modules (see "Codex's native sandbox and whole-agent OpenCode") |

Hidden verbs serve the wiring: `provision` (activation writes the owned
credential copies with it), `hook-session-start` (the plugin's hook),
and `codex-bwrap`, `codex-temp-bwrap`, `codex-socket-boundary` and
`codex-exec` (Codex's native boundary).

The CLI is in the profile, so a sandboxed agent can run `agent-sandbox
show` to see the sandbox it runs in.

### Shared services

The registry has a `services` entry for services that every sandbox
shares, each with a description, a systemd user unit and a socket.
`agent-sandbox show` reports each one with the state of its unit
(`active`, `inactive`, `failed` or `unknown`). The profile declares no
shared services, so `show` prints `Shared services: none`.

## Agent tools

The plugin declares an MCP server, `agent-sandbox mcp`, which Claude
Code starts outside the Bash sandbox. Its tools are read-only:

| Tool | Effect |
|---|---|
| `list-modules` | Every declared module, with its description, its `requires`, whether it is in the profile, and the agents whose runs add it |
| `describe-module` | What a module allows: domains, sockets, devices, paths, excluded commands, trusted executables, env and passthrough settings, and where it applies |

No tool changes the profile. The tool descriptions tell an agent that
needs more to tell the user what for. The tools go through Claude
Code's usual permission check for MCP tools, so the first call of each
may itself ask for permission, unless a permission rule allows
`mcp__plugin_agent-sandbox_sandbox`.

## Migration

`agent-sandbox migrate` takes per-checkout sandbox files out of
checkouts. Activation runs `agent-sandbox migrate --once` over the
directories of the option `migrateDirectories`, which defaults to the
home directory. A run that finishes without errors writes the marker
`$XDG_STATE_HOME/agent-sandbox/migrated`, and later runs with `--once`
return at once.

It finds checkouts in three places:

- the checkouts listed in `$XDG_STATE_HOME/agent-sandbox/expiring.json`,
  which it deletes after a run without errors;
- a walk of the given directories, which skips `.git`, `node_modules`,
  `.direnv`, `.cache`, `.local`, `.nix-defexpr`, `.nix-profile`, `.npm`,
  `.cargo`, `.rustup` and `result`;
- every linked worktree registered by a git directory the walk finds,
  wherever the worktree lies.

A checkout qualifies when it holds `.agent-sandbox/binding.json`,
`.claude/claude-code-sandbox.json` or `.agent-sandbox/codex-config.json`.
For each one, `migrate`:

- removes the fragment the binding records from
  `.claude/settings.local.json` with the three-way merge of `merge.py`,
  so keys Claude Code or a person wrote stay, and deletes the file when
  nothing is left in it;
- removes the Codex profile the record names from `.codex/config.toml`
  with `agent-config apply`, and deletes the record;
- deletes both binding files and `.agent-sandbox/creds`;
- removes `.agent-sandbox` and `.claude/claude-code-sandbox` when they
  are empty, so a directory of background-job scratch stays.

It also drops `AGENT_SANDBOX_ROOT` from the command environment of the
policies of native Codex runs still alive, because their bwrap entry
point accepts only the variables of the profile.

## Codex's native sandbox and whole-agent OpenCode

`agent-sandbox run` composes the profile modules and the modules the
agent lists, at each launch. The writable checkout is the nearest
directory at or above the starting directory that holds `.git`, else
the starting directory itself. It refuses to start in `/`. When any of
the composed modules sets `allowGit`, the git directories of a linked
worktree or submodule are writable too. `linked_git_dirs` in `files.py`
names them only when the git directory points back at the checkout (a
worktree's `gitdir` file, a submodule's `core.worktree`), so a forged
`.git` pointer names nothing.

`agents.<name>.backend` selects the enforcement: `codex` compiles a
native permission profile; `srt` runs the whole agent under
sandbox-runtime. The codex and opencode modules declare their agents,
and their commands run through `agent-sandbox run`.

### Codex

Codex uses its **native command sandbox**, followed by the Landlock
socket filter, as Claude Code does. The trusted Codex or ACP parent
runs outside the command boundary, as Claude Code's parent does. It is
not wrapped in srt.

The grants become one permission profile, `agent-sandbox`. Each run
merges it into `$CODEX_HOME/config.toml` with `agent-config apply`. The
merge base lives in `$XDG_STATE_HOME/agent-sandbox/codex-config.json`,
inside the guarded state directory. The copy in `config.toml` names no
checkout: its `:workspace` base makes the working directory of each
thread writable, so a thread a shared Codex server starts later, in any
directory, resolves the same profile. The launch passes the profile
again as `-c` overrides, with the checkout and its git metadata
writable. The ACP child (`CODEX_PATH`) reads the same overrides through
`agent-sandbox codex-exec`.

The launcher writes a per-run `codex.json` and a `bwrap` entry point
under `$XDG_RUNTIME_DIR/agent-sandbox/run-<pid>/`. These are transient
launch resources. The native profile keeps that runtime directory and
`config.toml` read-only to commands. Each launch also refreshes the
command environment and socket grants of the policies of live native
runs, which takes effect at their next command boundary. Their
filesystem and network policies stay as they were.

The run's `tmp` is a symlink to a private directory under
`$XDG_CACHE_HOME/agent-sandbox/tmp`, so build output uses disk rather
than the small runtime tmpfs. An existing run keeps its scratch
location. Native runtimes are kept for the boot: shared-server threads
can outlive their launcher, so the death of the launcher does not
authorize deleting their policy, bridge or scratch directory. The
tool does not delete the disk allocations. Cleanup of old scratch
directories is best effort: an undeletable build tree produces a
warning and does not block a new launch.

Native commands with a writable `:tmpdir` see that scratch directory at
`/tmp` and, where present, `/var/tmp`, which supports native
temporary-file APIs and hides the host temporary directories. A command
whose profile lacks that write grant gets no writable aliases.
`TMPDIR` and zsh's `TMPPREFIX` point into the scratch directory. Login
shells and shell snapshots are disabled, so startup files and old proxy
environments do not replace the grants.

Filesystem grants and write guards map into native filesystem rules,
and the profile extends `:workspace`, which keeps Codex's metadata
guards. A module can set `allowGit = true` to override the `.git` write
guard for normal repository operations. This resolves worktree and
submodule git pointers and their common directory, but reopens metadata
only inside the composed write grants; explicit guards still win. The
`.agents`, `.codex` and `.aws` guards stay in effect. Allowed and
denied domains map to the native network proxy, which is enabled
explicitly. An empty allowlist disables command networking.

The pid-managed shared server of Codex invokes `ps` after spawning its
child to record process identity, so `ps` must be on the PATH Codex is
launched with.

The per-run `bwrap` entry point forwards native capability probes and
recognizes the final `--apply-seccomp-then-exec` stage. It leaves
Codex's mount arguments, helper argv0, proxy routing and file
descriptors intact, and inserts Landlock into the user command after
that stage, so choosing a different shell cannot bypass socket
narrowing. An empty socket list denies every external socket; an
explicit module allow-all stays open. Codex's all-or-nothing
unix-socket syscall switch is opened before Landlock narrows access to
the list. Socket enforcement fails closed without Landlock ABI 9.
Nested user namespaces are disabled after native mount construction,
so a command cannot detach read-only guards. OpenSSH uses the native
loopback CONNECT proxy explicitly and the owned SSH config copy. The
launcher snapshots its passwd and group identity into read-only binds,
so homed and userdb accounts resolve inside the sandbox.

The socket ruleset explicitly handles and allows `REFER` at `/`.
Landlock otherwise denies cross-directory rename and hard-link
operations with `EXDEV`, even when a ruleset only requests socket
restrictions. This keeps the filesystem permissions of the surrounding
sandbox; it does not make a read-only or denied path writable. The
shim's kernel tests cover chat-file moves, atomic symlink publication,
directory moves, hard links, and continued socket denial. Scope-only
layers also handle and allow `REFER`, so a later filesystem ruleset
cannot activate an implicit denial inherited from the shim. The full
suite runs in `landlock-shim-vm`, where Nix itself installs an
enclosing scope-only ruleset whose inherited denial a build cannot
relax.

Approval policy is `on-request`: commands within the profile run
normally. The workbench consent hook
(`lib-overlays/default/hooks/codex-consent-hook.sh`) denies command
approval requests before a user dialog opens, when the run names a
native policy in `AGENT_SANDBOX_CODEX_POLICY` or the Codex record in
the state directory exists. That covers explicit escalation and
automatic retries without the sandbox. Codex identifies these command
requests as `Bash` in hook input. The denial tells the agent to retry
with default permissions and repair the declared capability or use an
isolated Nix check. It does not grant approval to MCP tools, whose
annotations, approval settings and consent hooks apply separately.
Headless `codex exec` keeps its usual noninteractive approval behavior.

Codex's domain rules are host-scoped, unlike srt's optional port-scoped
rules. The compiler refuses port-scoped domains and filesystem glob
grants rather than widen them. The launcher refuses to start when
`/etc/codex/config.toml`, `$CODEX_HOME/config.toml` or a
`.codex/config.toml` in the checkout or above it selects the older
`sandbox_mode` or `sandbox_workspace_write` settings, which take
precedence over permission profiles. An unrecognized bubblewrap launch
protocol refuses to execute.

### USB hotplug in native Codex

A module with `udevMonitor = true` grants an unprivileged host uevent
socket broker, in addition to its separately declared USB device
paths. The broker accepts one fixed request and returns only an
unbound `AF_NETLINK/SOCK_RAW/NETLINK_KOBJECT_UEVENT` descriptor
through `SCM_RIGHTS`. The descriptor keeps the host network namespace,
because a monitor created inside the command's isolated namespace
would miss host hardware events.

The module supplies a preload library and the broker's socket path.
Only `socket(AF_NETLINK, SOCK_RAW, NETLINK_KOBJECT_UEVENT)` uses the
broker; other socket requests still meet Codex's seccomp filter. The
environment is installed after Codex's inner helper sanitizes its
loader environment, inside the filesystem, network and Landlock
sandbox. The broker is a socket-activated user service with
`NoNewPrivileges` and only `AF_UNIX` and `AF_NETLINK`. Its socket is
mode 0600, and it checks the peer uid. A process with this capability
can observe host uevents; USB device access still requires device
grants and the host's ordinary permissions.

### OpenCode under srt

OpenCode runs whole under srt, including its MCP children. From the
composition, `run` writes an srt settings file under
`$XDG_RUNTIME_DIR/agent-sandbox/run-<pid>/` and starts
`agent-sandbox-srt`, which runs the agent through sandbox-runtime's
library. The settings differ from the Claude Code profile:

- srt grants no write access that is not listed. The checkout, its
  linked git directories under `allowGit`, and the run's scratch
  directory join `allowWrite`. srt sets the sandbox's `TMPDIR` from
  `CLAUDE_CODE_TMPDIR`, falling back to `/tmp/claude`, which every
  sandbox would share, so `run` names the scratch directory there.
- srt can grant only a path that exists, and inside the sandbox the
  parent of a missing directory is read-only. `run` therefore creates
  every granted directory that is missing before the sandbox starts.
- The registry's guards go to `denyWrite`, because a whole agent writes
  files with its built-in tools, which no permission rule governs.
- A bare `*` in `allowedDomains`, which the srt settings schema
  refuses, becomes an ask callback that allows every host the denied
  and allowed lists have not decided.
- The composed `SHELL` and `AGENT_SANDBOX_*` variables are set in the
  agent's environment, which keeps the PATH of the launcher. With a
  socket allowlist, the agent itself starts through the socket shell,
  so the agent process is narrowed and not only the commands it runs.
- `bwrapPath` names the device wrapper, so modules that list devices
  work for whole agents too.

`run` also writes the owned credential copies before the sandbox
starts.

The MCP servers a whole agent starts run inside the sandbox with it,
unlike the MCP servers of Claude Code. The Emacs MCP bridge,
`emacs-mcp-stdio`, reaches Emacs through the daemon socket, and a
process that holds that socket can evaluate any Lisp, so the sandbox
never gets it. Instead `run` listens on a socket of the run
(`emacs-mcp.sock` in the run directory), which joins the composed
socket allowlist. For each connection, `run` starts the real bridge
(`emacsMcpCommand`, which emacs-integration sets) outside the sandbox,
in the checkout. The Emacs MCP server confines writes to the project of
the bridge's working directory, so the agent cannot choose a wider
territory. Inside the sandbox the bridge command finds the socket in
`AGENT_SANDBOX_EMACS_MCP` and only relays its stdio there. `run`
therefore stays the parent of the sandbox for the whole run.

srt starts bubblewrap with `--new-session`, so a sandboxed process has
no controlling terminal and a terminal UI is never told about a window
resize. When stdin and stdout are a terminal, `run` gives the agent a
pseudo-terminal it owns outside the sandbox: inside, `setsid -c` makes
that pseudo-terminal the agent's controlling terminal, and `run`
relays bytes and copies each resize of the real terminal onto it. Text
the agent pushes into its terminal's input lands in that
pseudo-terminal only. Over pipes, as agent-shell runs the ACP
commands, srt runs the agent directly.

## Polyfill chains

Status: design, not built. It describes a backend that sandboxes
OpenCode's shell commands instead of the whole agent.

### Why

Claude Code and Codex sandbox the commands an agent runs and leave the
agent process outside. OpenCode is the only agent sandboxed whole,
which is why `run` relays the Emacs MCP bridge and owns a
pseudo-terminal. OpenCode has no sandbox for the shell commands it
runs (the `sandbox` settings in its bundle belong to the Claude Agent
SDK it includes). In this design OpenCode runs outside the sandbox,
like Claude Code and Codex, and agent-sandbox supplies the step Claude
Code performs with the srt library it embeds: starting srt around each
shell command.

### Polyfills and chains

A polyfill supplies a capability that an environment lacks, behind the
interface its callers already use, so the callers need no change. The
capabilities here are sandboxing that a program's callers do not
provide: srt around a shell command, Landlock's socket restriction, and
device nodes inside a sandbox. Each polyfill is installed under the
name of the program whose callers lack the capability (`bash`,
`bwrap`). It changes the execution context and then executes the next
program. A polyfill chain is an ordered list of polyfills that ends in
the real program. agent-sandbox would build two chains:

| Chain | Stands in for | The caller finds it through | Steps |
|---|---|---|---|
| bash chain | `bash` | `SHELL`; OpenCode falls back to `bash` on `PATH` | OpenCode: srt, socket restriction, bash. Claude Code: socket restriction, bash |
| bwrap chain | `bwrap` | `PATH` for Claude Code; `bwrapPath` for the srt step | devices, bwrap |

Each file of a chain that a caller runs is named `bash` or `bwrap`.
Claude Code runs Bash commands in `$SHELL` only when its file name is
`bash` or `zsh`, OpenCode accepts a `SHELL` whose name it recognizes,
and srt finds `bwrap` by name.

Claude Code looks `bwrap` up on the `PATH` of the Claude Code process,
not the `PATH` its commands get from the direnv hook. llm-agents'
claude-code package prefixes that `PATH` with bubblewrap, which puts
the plain bwrap ahead of the wrapper, and then no sandbox of the
profile gets a device or the FUSE client. A configuration that
installs such a package builds it with the wrapper in place of
bubblewrap:
`claude-code.override { bubblewrap = config.ch-ai-workbench.agent-sandbox.bwrap; }`.

The chains connect for OpenCode: the srt step of the bash chain starts
srt, srt runs the bwrap chain to build the sandbox, and the rest of the
bash chain runs inside that sandbox. For Claude Code, the srt it embeds
takes the place of the srt step and runs before the bash chain.

No step detects whether it already runs inside a sandbox in order to
decide which rules to load. Each chain is declared per agent, and a
step that needs rules is given them.

### The steps

- **srt.** A compiled entry point and a Node program that drives srt
  through its library (`SandboxManager.initialize` and
  `wrapWithSandbox`). It always starts srt, with a rules file the CLI
  composes, and fails when srt cannot start, including inside another
  sandbox where nested bubblewrap is refused. Its ask callback answers
  `true` only when the rules grant `*`. srt's deny list, allow list
  and resolved-address check apply, so loopback, private, link-local
  and metadata addresses stay unreachable except for IP literals the
  rules list. srt is a Node package (`engines.node >= 22.12.0`), so the
  program runs on Node, not on the Bun that OpenCode embeds. It passes
  the bwrap chain to srt as `bwrapPath`.
- **Socket restriction.** The socket shell (`socketShell` in the
  module), renamed. Inside srt it runs the command under
  `landlock-shim` with the composed socket list and keeps its handling
  of srt's relay preamble. In the OpenCode chain the srt step calls it
  with the list from the rules file. As Claude Code's `SHELL` it also
  serves the commands Claude Code runs outside its sandbox (excluded
  commands), so there it still checks `SANDBOX_RUNTIME`.
- **Devices.** The `bwrap` wrapper, renamed. It reads the composed
  device list and inserts `--dev-bind-try` for each node after the
  first `--dev /dev`. srt's settings have no device field, so device
  grants are srt configuration that this step carries out.

The steps would be compiled, as `landlock-shim` is, so no shell command
starts Python.

### OpenCode outside the sandbox

- The `opencode` command sets `SHELL` to the bash chain and puts it
  first on `PATH`, without `agent-sandbox run`.
- OpenCode's file tools are gated by OpenCode's permission rules and
  the consent plugin, with deny rules for the guarded paths, as Claude
  Code's file tools are gated by its permission rules.
- OpenCode starts its MCP servers outside the sandbox, as Claude Code
  does, so the Emacs MCP relay of `run` is not needed for it.
- The model APIs and local model servers, such as `127.0.0.2:<port>`
  for ch-local-llms' Strata servers, are reached from the OpenCode
  process, and the `opencode` module stops granting them.

`agent-sandbox run`, the `srt` backend of `agents.<name>.backend` and
the sandbox grants of the `opencode` module go away once no agent uses
them. Codex keeps its native backend.

### Testing

The `agent-sandbox-agents` check would run real OpenCode against the
mock model with the bash chain, and the shell probes it runs for
Codex: workspace and scratch writes, write guards, allowed and denied
hosts (including rules that grant `*`), allowed and denied sockets,
and refusal when srt cannot start. A Claude Code probe would check that
an excluded command still passes through the socket-restriction step
unnarrowed.

### Open questions

- OpenCode's acceptance of a `SHELL` named `bash` is read from its
  bundled code, not yet tested.
- The cost of starting Node for each shell command, to be measured
  before the bash chain takes the place of `run`.

## Trusted executables

A trusted executable is a program that a sandboxed command runs outside
the sandbox. The home-manager option `trustedExecutables.<name>`
declares the program, and a sandbox module grants it by listing the
name in the module's `trustedExecutables`. The home-manager module
installs a stub named `<name>` in the profile, and every sandbox whose
composition has the granting module gets the socket the stub speaks
to. Running the stub runs the program on the other side of a unix
socket, with stdin, stdout and stderr streamed over that socket.

The program runs as the user, under the systemd user manager. Its
access is locked down from the access of the user rather than built up
from nothing: by default it can do everything the user can, and so
everything the sandbox allows and more. `serviceConfig` takes access
away with systemd `[Service]` settings.

```nix
{
  ch-ai-workbench.agent-sandbox = {
    trustedExecutables.notify-send = {
      description = "desktop notifications through the session bus";
      program = lib.getExe' pkgs.libnotify "notify-send";
      workingDirectory = "/";
      serviceConfig = {
        PrivateUsers = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateNetwork = true;
      };
    };
    modules.desktop.trustedExecutables = [ "notify-send" ];
  };
}
```

Here the sandbox keeps the session bus from Claude Code, and the
profile, which has `desktop`, can still post notifications. The program
can reach the bus socket under `$XDG_RUNTIME_DIR`, but it cannot see
the home directory, cannot write the system, and has no network.

Each declaration becomes two systemd user units. The socket unit
`agent-sandbox-trusted-<name>.socket` listens at
`$XDG_STATE_HOME/agent-sandbox/trusted/<name>.sock` (mode 0600) with
`Accept=yes`, so systemd starts one instance of the service template
`agent-sandbox-trusted-<name>@.service` per connection, with the
connection as stdin. The instance runs `trusted-exec serve`, which
starts the program with the settings in `serviceConfig` applied. The
socket lives under the state directory because composition writes
socket paths into the profile when the configuration builds, and
`$XDG_RUNTIME_DIR` contains the uid, which the evaluation of the
home-manager configuration does not know.

The grant is the socket. A granting module adds the socket to its
`allowUnixSockets`, so the Landlock narrowing admits it. The stub is a
compiled wrapper around `trusted-exec call`. Any program inside the
sandbox that can connect to the socket can speak the protocol, so a
sandbox whose composition lacks the granting module has no way to reach
the program. A module that only an agent lists grants its trusted
executables to that agent's runs alone.

The service treats the request as untrusted input. It takes from the
caller the arguments (after the declared `args`), stdin, the working
directory (only when `workingDirectory` is null), and the values of the
variables listed in `passEnv`. The program, the rest of its
environment, and its restrictions come from the declaration. The
service also refuses a peer whose uid differs from the uid of the
service, a request over 4 MiB, and a NUL byte in an argument, a
variable or the directory.

A trusted program can still be steered by what the agent writes. With
`workingDirectory` null the program runs in the caller's directory,
which is usually a checkout the agent can write, and a program that
reads configuration from there (git reads `.git/config` and runs hooks)
then runs code the agent wrote, outside the sandbox. Declare trusted
executables only for programs whose behaviour the caller's arguments,
stdin and directory cannot widen, and fix `workingDirectory` or narrow
the service with `serviceConfig` otherwise. A program whose arguments
can name commands to run (subcommands that execute, aliases,
extensions, `--exec`-style options) gives the caller arbitrary code
execution with whatever access `serviceConfig` leaves. `gh` is one:
`gh alias set --shell` followed by the alias runs a shell, and `gh auth
token` prints the token.

The protocol (`src/protocol.rs`) is a sequence of frames: one kind
byte, a four-byte big-endian length, and the payload. The caller sends
argument, directory and variable frames as raw bytes, then a run frame,
in one write. After that it sends stdin chunks and forwarded signals
(SIGHUP, SIGINT, SIGQUIT and SIGTERM, delivered to the program's
process group). The service sends stdout and stderr chunks, then an
exit frame with the exit code or the signal that ended the program, or
an error frame when the program did not start. Each side reads into a
buffer that keeps room for the header in front of the data, so every
chunk of up to 64 KiB leaves in a single write. Output gets
backpressure from blocking writes. Stdin is flow-controlled by credit,
as ssh does with channel windows: the caller may have at most 1 MiB of
stdin sent and not yet credited, and the service credits each chunk
once the program has taken it. The service therefore never stops
reading the connection, so signals and a closed connection reach it
even while the program does not read its stdin. In a local
measurement, 1 GiB passes through `cat` and back in about 0.3 s,
against 0.13 s for a plain pipe, and a call of `true` takes about
1.3 ms. The stub exits with the program's exit code or 128 plus the
signal. It exits 255 when it cannot reach the service or loses the
connection, as ssh does, and 126 or 127 when the service refuses the
request or cannot start the program. When the connection closes before
the program exits, the service sends SIGHUP to the program's process
group, then SIGKILL after five seconds.

The program sees pipes, never a terminal, so interactive prompts and
terminal colour detection behave as they do in a pipeline. A process
the program leaves running that keeps its stdout or stderr open holds
the call open, as with ssh, until the caller goes away or forwards a
signal. Either ends the call, and systemd then stops what is left in
the cgroup of the service instance.

In a user service, the systemd settings that need file-system
namespacing (`ProtectSystem`, `ProtectHome`, `ReadWritePaths`,
`PrivateTmp` and the like) only take effect together with
`PrivateUsers = true` (systemd.exec(5)). Inside that user namespace,
files owned by root, store-symlinked dotfiles among them, appear owned
by nobody, and tools that check the ownership of their configuration
(ssh, for one) reject them. Every instance also gets
`NoNewPrivileges = true` unless `serviceConfig` sets it.

## FUSE mounts

A module with `fuse = true` lets sandboxed commands mount FUSE
filesystems (sshfs, squashfuse, bindfs, `rclone mount`) in the mount
namespace of their sandbox. A sandboxed command holds no capabilities,
so it cannot call `mount(2)`, and the setuid bit of `fusermount3` means
nothing under `no_new_privs`. A broker outside the sandbox does the
mount instead. The user owns the user namespace of every sandbox, so a
process of the user can join that namespace and the sandbox's mount
namespace, and mount there.

The grant adds three things to the module's part:

- The module's `devices` list gains `/dev/fuse`, which libfuse opens
  before it falls back to `fusermount3`.
- The unix-socket allowlist gains the broker's socket,
  `$XDG_STATE_HOME/agent-sandbox/fuse.sock`.
- The fragment env gains `AGENT_SANDBOX_FUSE=1`. Where it is set, the
  bwrap wrapper binds the broker's `fusermount3` over each of
  `/run/wrappers/bin/fusermount{3,}`, `/usr/bin/fusermount{3,}` and
  `/bin/fusermount{3,}` that exists on the host. nixpkgs' libfuse runs
  `/run/wrappers/bin/fusermount3` before it searches `PATH`, and go-fuse
  searches `PATH`, where NixOS lists `/run/wrappers/bin`.

The client speaks libfuse's `_FUSE_COMMFD` protocol and sends the broker
an `O_PATH` descriptor of the mountpoint. The broker is a
socket-activated user service with one instance per connection, because
a request joins namespaces for the rest of its process. It reads the
caller's pidfd from `SO_PEERPIDFD` and gets the user and mount
namespaces from the pidfd, so a recycled pid cannot stand in for the
caller (Linux 6.11 or later). It then:

1. Refuses unless the mount namespace is owned by the caller's user
   namespace or an ancestor of it, and that owner sits below the user
   namespace of the broker. bubblewrap runs the command in a user
   namespace nested in the one that owns the sandbox's mounts, so the
   owner is usually the parent. Such a mount namespace is less
   privileged than the one the user's session runs in: the kernel
   turned its shared mounts into slave mounts when it was created, so
   nothing mounted in it propagates to the user's mounts.
2. Joins the owner, checks the mountpoint, opens `/dev/fuse` on the
   host, joins the mount namespace, and mounts with `fsopen`, `fsmount`
   and `move_mount` onto the descriptor the caller sent. The broker
   resolves no path that the caller supplies.
3. Returns the `/dev/fuse` descriptor, which the client hands to the
   FUSE server.

The rules on a mount:

- The mountpoint must be a directory owned by the user, on a writable
  mount, and not the root of a mount. The read-only binds of the
  sandbox, the binds that guard settings, and the tmpfs that hides a
  read-denied directory are each the root of a mount, so a FUSE mount
  cannot cover one. The same rule refuses a second mount on a live FUSE
  mount, so a broker mount only ever sits on a plain directory.
- The broker refuses options outside a fixed list, and `suid`, `dev`
  and `blkdev` in particular. Every mount is `nosuid`, `nodev` and
  `allow_other`. For a filesystem whose user namespace is not the
  initial one, `allow_other` admits only processes in that namespace or
  below it. A process of the user outside the sandbox (one that walks
  `/proc/<pid>/root`, say) therefore gets `EACCES` rather than waiting
  on the sandbox's FUSE server.
- The mount source is `agent-sandbox-fuse` or
  `agent-sandbox-fuse:<fsname>`.

An unmount names the parent directory by descriptor and the mountpoint
by one path component. The broker detaches only a FUSE mount with that
source, at a mount root, without following a symlink. Since broker
mounts only sit on plain directories, detaching one uncovers that
directory or another broker mount, never a mount the sandbox was built
with.

A mount lasts until the sandboxed command ends, when its mount
namespace goes away. The FUSE server is a sandboxed process, so the
files it serves come from what the sandbox can read and write. An sshfs
mount still needs its host in `allowedDomains`.

## GitHub keyring credentials

A GitHub module can set `githubKeyring = true`. The home-manager module
then installs a `gh` wrapper in the profile, and the module's env sets
`AGENT_SANDBOX_GITHUB_KEYRING=1` and `GIT_CONFIG_GLOBAL` to a git config
that includes the user's global git config and names gh as the
credential helper for github.com. That config also rewrites the SSH
remote URLs `git@github.com:` and `ssh://git@github.com/` to
`https://github.com/`, because the sandbox hides the user's SSH key: a
checkout whose remotes use SSH fetches and pushes over HTTPS with the
brokered token. Where the variable is set, the
wrapper obtains the active github.com credential through the
trusted-executable broker and runs the real `gh` with `GH_TOKEN` in its
environment. Everywhere else the wrapper runs the real `gh` unchanged.
Explicit `GH_TOKEN` or `GITHUB_TOKEN` values take precedence. The token
is never written into the store, the profile, or native policy files.
`gh --version`, help, and completion do not need the broker.

This is necessary when `gh auth login` saved the credential in the host
keyring: blocking the session bus otherwise makes `gh auth status`
misreport a valid login as an invalid token. Granting the session bus
would expose much more than GitHub credentials. The broker instead runs
only `gh auth token --hostname github.com`, rejects caller arguments,
uses the host's gh config directory, and permits only unix sockets.
Home Manager declares the socket and service; activate the
configuration before using the module in a new session.

Credential routes have different boundaries:

| Route | Behavior |
|---|---|
| `GH_TOKEN` / `GITHUB_TOKEN` | Explicit caller credentials take precedence; the wrapper skips the broker. |
| Token in gh's config file | gh can read it directly, but this system keeps tokens out of checkout and Nix configuration. |
| Host Secret Service | gh uses the session D-Bus. That socket is unavailable inside the command sandbox. |
| Granted credential broker | A fixed host command reads only the active github.com token; the sandboxed gh child receives it in memory. |

The source path for the selected route in native Codex is:

1. Codex's `core/src/unified_exec/process_manager.rs`,
   `open_session_with_sandbox`, creates the command environment from
   the thread's retained shell policy. Its runtime refresh does not
   rebuild that policy (`core/src/config/runtime_refresh.rs`).
2. The `codex-bwrap` entry point loads the protected native runtime
   policy. `bwrap_command` applies the declared command environment
   after the native launcher's environment options, before starting
   the shell.
3. The `gh` wrapper of the profile calls the fixed broker with stdin
   redirected from `/dev/null`, preserving Git's credential request for
   gh.
4. `trusted-exec` crosses only the granted unix socket. The host
   program runs `gh auth token --hostname github.com` with the user's
   gh config and session bus outside the sandbox, then returns the
   token to that gh process.
5. gh's [keyring implementation](https://github.com/cli/cli/blob/v2.102.0/internal/keyring/keyring.go)
   uses Secret Service on Linux. Its
   [Git credential helper](https://github.com/cli/cli/blob/v2.102.0/pkg/cmd/auth/gitcredential/helper.go)
   reads Git's request from stdin and emits the username/password
   protocol.

Each launch updates the command environment and socket grants of
existing native runs at their next command boundary, so a running
thread keeps the route across a new launch. Runtime updates never
contain credentials.

`checks.x86_64-linux.github-keyring-vm` boots a NixOS VM with real gh,
GNOME Keyring and Secret Service, a disposable token, and a VM-local
HTTPS GitHub endpoint. It runs the credential route in a real Codex
thread, checks that the thread keeps the route across another launch
without restarting the server, and checks that a thread in a second
clone gets the same route. It also checks explicit token precedence,
and that the token is absent from `config.toml`, the Codex record and
the native policy. The test uses the workstation's latest-kernel
posture because scoped unix sockets require Landlock ABI 9.

## Module sketch

```nix
{
  ch-ai-workbench.agent-sandbox = {
    enable = true;
    modules = {
      git = {
        description = "git over https and ssh to GitHub";
        allowGit = true;
        allowedDomains = [ "github.com" "*.github.com" ];
      };
      github = {
        requires = [ "git" ];
        githubKeyring = true;
        allowedDomains = [ "*.githubusercontent.com" ];
      };
      python.allowedDomains = [ "pypi.org" "files.pythonhosted.org" ];
      nix = {
        allowNix = true;
        allowedDomains = [ "*.nixos.org" ];
      };
    };
  };
}
```

Every module here is in the profile, because no agent lists it. A
module that only an agent's runs need, such as the agent's package,
state directories and API hosts, goes in `agents.<name>.modules`.

## Boundaries worth knowing

- Only Bash commands are OS-sandboxed by Claude Code; file tools and
  MCP servers are gated by its permission system. The profile guards
  its own files at both layers.
- Every module outside `agents.<name>.modules` is in every session's
  sandbox. A grant such a module makes is a grant every Claude Code
  session of the user has, in every directory.
- Background-job scratch: Claude Code tells background jobs to write
  under `$CLAUDE_JOB_DIR/tmp`, which sits under `~/.claude`, kept
  write-protected inside the sandbox regardless of grants, and no
  static `allowWrite` can name a per-job path. The plugin's
  session-start hook therefore replaces the job's `tmp` with a symlink
  to `$XDG_CACHE_HOME/agent-sandbox/jobs/<id>/tmp`, and the profile
  makes `$XDG_CACHE_HOME/agent-sandbox/jobs` writable. The jobs
  directory is in the cache directory, not the state directory, because
  the `denyWrite` guard on the state directory would cover a writable
  path inside it. Sandboxed commands cannot remove the link, because
  the job directory is read-only to them. Scratch of vanished jobs is
  pruned. Every sandboxed command of the user can write every job's
  scratch.
- Owned credential copies: inside the sandbox's user namespace, the
  store's root owner maps to nobody, so ssh rejects a store-symlinked
  `~/.ssh/config`. `agent-sandbox provision` at activation, the
  session-start hook, and every `run` copy each registry credential to
  `$XDG_STATE_HOME/agent-sandbox/creds`, owned by the user. A
  credential with a null source becomes an empty 0600 file for a
  runtime provisioner to fill. Inside a sandbox the ssh wrapper points
  `-F` at the copy. The copies are readable inside the sandbox and
  write-guarded with the rest of the state directory.
- Unix-socket narrowing: upstream's Linux seccomp filter is
  all-or-nothing, so the union of the modules' `allowUnixSockets`
  lists is made real by opening that filter (`allowAllUnixSockets`)
  and pinning SHELL to the socket shell, a wrapper around
  `landlock-shim` that narrows `connect()` back to those sockets.
  Abstract-namespace sockets from outside the sandbox are denied
  wholesale. A narrowed list always includes `/run/nscd/socket` and
  `/run/systemd/userdb/io.systemd.Multiplexer`, because on NixOS glibc
  resolves users, groups and hosts through nscd, whose NSS modules read
  systemd's user database. The socket shell's file is named `bash`,
  because Claude Code runs Bash commands in `$SHELL` only when its file
  name is `bash` or `zsh`, and otherwise in a bash or zsh it finds
  itself, outside the narrowing. srt runs each command as `SHELL -c
  "SHELL -c 'SCRIPT'"`, where SCRIPT first starts socat relays from the
  sandbox's loopback proxy ports to the proxy's unix socket and then
  evals the command. The socket shell runs the relay preamble, up to
  the `unset _srt_since` line that ends it, outside Landlock and the
  command inside it, so the relays reach the proxy and the command does
  not reach that socket directly. A script of any other shape runs
  whole under Landlock. The narrowing applies only where
  `SANDBOX_RUNTIME` is set, because the same SHELL also runs excluded
  commands, which must keep escaping. The socket shell is built once,
  so the composed list reaches it through the settings env
  (`AGENT_SANDBOX_UNIX_SOCKETS`, one path per line). The settings are
  write-guarded, and a Landlock domain only narrows once applied, so a
  command cannot widen the list. An empty variable makes the socket
  shell refuse to run, because the shim reads an empty list as "no
  narrowing". This bounds which host services sandboxed code can talk
  to, and a copied file cannot defeat it. `allowAllUnixSockets = true`
  in any module skips the narrowing. `allowNix` grants the nix daemon
  socket this way. It is ABI-gated: the abstract-socket scope needs
  Landlock ABI 6 (6.12+), the socket allowlist ABI 9 (7.1+). On a
  kernel without ABI 9 (Ubuntu 24.04 HWE, for instance) a socket
  allowlist warns once per command and leaves sockets as upstream left
  them; `runtime.landlock.socketFallback = "closed"` makes it refuse
  instead. Upstream leaves every socket reachable in that case,
  trusted-executable sockets included, so on such a kernel every
  sandboxed command can call every trusted executable. On hosts with
  trusted executables and an older kernel, use the closed fallback.

  Execve confinement is not shipped: it could not be a real boundary
  while the checkout and scratch directories are both writable and
  executable (an agent copies a readable file in and runs it), and
  `no_new_privs` already neutralizes setuid. The barriers that hold,
  the ones a copy cannot defeat, are network isolation, the
  unix-socket allowlist, and the write scope.
- Modules do not limit which programs a sandboxed command can run:
  every program in the store and on the user's PATH is readable and
  runnable. What a module withholds is reach: network domains,
  sockets, writable paths and devices.
- Device nodes: Claude Code builds every sandbox with its filesystem
  binds first and `--dev /dev` after them, which mounts a fresh `/dev`
  holding only `null`, `zero`, `random`, `tty` and a few others. It
  binds `allowRead` and `allowWrite` paths without device access. A
  device node such as a GPU's `/dev/dri/renderD128` therefore enters
  the sandbox through the `bwrap` wrapper that the home-manager module
  installs in the profile with priority over the real bubblewrap. The
  wrapper acts when `AGENT_SANDBOX_DEVICES` is set, even to an empty
  value, and the call builds a `/dev`. It expands the patterns as shell
  globs when each sandbox is built, and inserts `--dev-bind-try NODE
  NODE` for every matching character or block device right after the
  first `--dev /dev`. Then it execs the real bwrap, which is the next
  `bwrap` on PATH or, when no other one is there, the bubblewrap
  package. Without the variable it execs the real bwrap unchanged, and
  so does a call without `--dev /dev` (Claude Code's probes). A match
  that is a symlink binds the device it resolves to, at the path of
  that device. This is how a module names one USB device: libusb opens
  it at `/dev/bus/usb/BBB/DDD`, a path that changes whenever the device
  re-enumerates, so a udev `SYMLINK` rule gives the module a stable
  pattern. A match that is not a device node under `/dev` is skipped
  with a warning, and a pattern outside `/dev` makes the wrapper refuse
  to build the sandbox. A device node is a kernel driver interface, so
  a module should name the nodes its tooling needs: a GPU compute
  module wants the render nodes and, for ROCm, `/dev/kfd`, rather than
  all of `/dev/dri`, which also holds the display nodes `card*`.
- Identity: a homed or userdb account is not in `/etc/passwd`. When the
  uid or gid is missing from `/etc/passwd` or `/etc/group`, the `bwrap`
  wrapper resolves it with `getent` outside the sandbox, writes the
  file with the record appended under
  `$XDG_RUNTIME_DIR/agent-sandbox/identity`, and binds it read-only
  over the original after `--dev /dev`.
- Fragment size is bounded: the rules are passed through the exec
  environment, which fails around 128KB. The CLI refuses a composition
  past 100KB, and a part's build fails if that part alone is past it.

## Implementation notes

- **CLI**: Python, stdlib only (`json`, `argparse`, `pathlib`,
  `unittest`). Packaged with `buildPythonApplication`
  (pyproject/setuptools). The Codex profile and its removal by
  `migrate` go through `agent-config`.
- **Module**: the base part and one part per sandbox module are JSON
  files built at generation time. The registry names them by store
  path, and the module installs it as
  `$XDG_CONFIG_HOME/agent-sandbox/registry.json`, beside
  `profile.json`. The build of each module part fails when an escape
  hatch (`extraSettings`, `extraEnv`) sets a generated key or the part
  is past the size limit. The wrappers, the stubs and the sandbox tools
  are in `home.packages`. The options `baseModules` and
  `baseline.install` are removed options (`mkRemovedOptionModule`):
  setting either fails evaluation with a message.
- **Composition** lives in the CLI (`compose.py`). The profile is
  composed when the configuration builds; each `run` composes the
  profile plus the agent's modules. The composer is the only place the
  fail-closed keys are written.
- **Activation** creates `$XDG_CACHE_HOME/agent-sandbox/jobs`, runs
  `agent-sandbox provision`, and runs `agent-sandbox migrate --once`
  over `migrateDirectories`.
- **Plugin**: a Claude Code skills-dir plugin (`hooks.json` with the
  SessionStart hook, and an `mcpServers` entry in `plugin.json`) as a
  `runCommand` derivation with the CLI's store path substituted in. It
  is deployed to `~/.claude/skills/agent-sandbox`. Claude Code
  registers a skills-dir plugin's MCP server as
  `plugin:agent-sandbox:sandbox`.
- **MCP server** (`mcp.py`): JSON-RPC over stdio, stdlib only. A reader
  thread queues incoming messages.
- **claude-queue** treats a dispatch rooted in a project as sandboxed
  when `~/.claude/settings.json` has `sandbox.enabled` and
  `sandbox.failIfUnavailable` true and `sandbox.allowUnsandboxedCommands`
  false.

## Testing and commands

The CLI's `unittest` suite under
`pkg-overlays/default/packages/agent-sandbox/tests/` runs in the
package's `checkPhase`, so building the package is the test run;
`checks.<system>.agent-sandbox-package` exposes it to `nix flake
check`, beside the plugin and shim builds. The composer and the merge
engine are the correctness core: any change to `compose.py` needs a
test in `tests/test_compose.py` (unions, the env the fragment sets,
`requires`, socket narrowing, the device list, conflicts, the size
limit), and any change to `merge.py` needs one in `tests/test_merge.py`.

`checks.<system>.agent-sandbox-compose` runs the CLI against the
registry, parts and profile a home-manager configuration builds. It
checks the guards, the job scratch grant and the claude-code
`permissions.deny` rules, runs the activation against a settings file
Claude Code already wrote, runs `run` with a stand-in srt that records
its settings, checks the device wrapper, the agent tools, `show` and
`migrate`, and serves a trusted-executable call.

`checks.<system>.agent-sandbox-agents` runs the Codex and OpenCode
builds hosts install from llm-agents through their native and srt
backends, and real Claude Code, against a mock model API on 127.0.0.2.
Codex shell probes verify workspace and scratch writes, write guards,
allowed and denied hosts, allowed and denied sockets (including an
empty list), and nested namespace refusal. The check skips when
`landlock-shim --abi` reports a Landlock ABI below 9 on the build host,
because Codex's native backend runs its commands under the shim with a
closed socket fallback, which refuses to run there. The pseudo-terminal
relay needs a terminal and stays untested.

The `fuse-mount-broker` build tests option parsing and the refusal of a
caller outside a sandbox. `checks.<system>.fuse-vm` runs sandbox-runtime
in a VM through the profile's bwrap wrapper: a sandboxed bindfs mounts,
reads and unmounts, the mount is absent from the user's mounts and
unreadable through `/proc/<pid>/root`, and the broker refuses mounts on
a read-denied directory, a write-guarded one, a read-only mount and
`/tmp`, an unmount of the sandbox's tmpfs, and `suid` and `dev`.

From this repository's root:

```zsh
nix build '.#agent-sandbox'
nix build '.#agent-sandbox-plugin'
nix build '.#landlock-shim'
nix build '.#trusted-exec'
nix build '.#checks.x86_64-linux.agent-sandbox-compose'
```

Fast Python loop, from `pkg-overlays/default/packages/agent-sandbox/`:

```zsh
PYTHONPATH=src python3 -m unittest discover -s tests -v
```

Run the CLI against a scratch registry by pointing
`AGENT_SANDBOX_CONFIG` at a directory containing a `registry.json`
(`tests/fixtures.py` writes one, with its parts).
`AGENT_SANDBOX_STATE` and `AGENT_SANDBOX_CACHE` move the state and
cache directories.
