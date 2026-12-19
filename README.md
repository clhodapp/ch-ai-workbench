# ch-ai-workbench

An AI workbench in Emacs: the agent tooling, the Claude Code
configuration, and the wiring that joins them, as Home Manager modules
layered on
[ch-emacs-config](https://github.com/clhodapp/ch-emacs-config).

It is one repo rather than one per tool because a workbench is one
thing. Splitting it by which program each piece configures would put the
hook, the skill it documents, the shell function that calls it, and the
Emacs command it drives in four places, with an interface between every
pair.

## What it adds to the editor

**Agent sessions in Emacs.** `claude-queue` runs and tracks sessions,
following a session's working directory as it moves. It queues tasks
for Claude Code, Codex and OpenCode alike: a Codex or OpenCode task runs
the agent's headless command from Emacs, with its event stream as the
transcript and its session resumable in a terminal. `agent-shell` and
`acp` speak to agents over the Agent Client Protocol. `parenting` spawns and
supervises child Emacs instances.

**A bus between sessions.** The `agent-bus` package is a per-user daemon
that keeps typed relationships between sessions (supervision, informed
peers with a scope, interfaces), a mailbox and a published status for
each, in an SQLite event log. Sessions of any harness reach it through
the MCP server `agent-bus mcp`, whose tools enforce the relationships
on every send; the user links sessions and sends to them with the
`agent-bus` CLI. This is the first step of the design in
ch-nix-workspace's `docs/development/agent-bus.md`: hooks, the Emacs
views and the home-manager service follow.

**An MCP server.** Emacs exposes editor tools (diagnostics, references,
buffer text, edits) to an agent over MCP, with a stable `emacs-mcp-stdio`
command that clients register once and keeps working across updates.

**Retrieval by description.** `semantic-finder` ranks buffers, windows,
and frames by an embedding of what they contain, bound to the `?` key in
each leader namespace as the semantic sibling of the `/` literal layer.

**Claude in pull request reviews.** `gh-review-claude` joins
`gh-review` from the editor: opening a pull request starts a read-only
Claude review of it, in a worktree at its head, that answers whether it
is safe to merge. The blockers and follow-ups of the verdict are drawn
under the lines they name, questions asked from a line continue the
same review, and `!` turns the verdict into an action: merge or approve
what is safe, send fixes or follow-ups back to the conversation that
opened the pull request, or start a new one. The `pr-origin` hook
records which session created which pull request, on this computer
only, so that conversation can be found.

**Review threads.** `collab-comments` holds comment threads on shared
text, so a person and an agent can leave each other notes in place.

**A declarative Claude Code.** Hooks, skills, output styles, permission
rules, and an LSP plugin, built from Nix rather than edited into
`~/.claude/settings.json` by hand. The CLI writes that file at runtime,
so the module converges instead of overwriting: it renders what you
declared into a manifest, merges that into the live settings, and leaves
anything you added by hand alone.

**Codex and OpenCode, declared the same way.** The `claude-code`,
`codex` and `opencode` modules each take `settings`, `mcpServers`,
`instructions` and `skills`. Settings for Claude Code and Codex are
merged at activation into the files each agent rewrites at runtime
(`~/.claude/settings.json` and `~/.claude.json`, Codex's
`config.toml`) by `agent-config`, which changes only what was declared
and keeps comments and hand edits. OpenCode reads them as an extra
configuration layer named by `OPENCODE_CONFIG`, so the
`opencode.json` file stays untouched.

**agent-sandbox configures Claude Code's sandbox.** It declares named
sandbox modules, each saying what one kind of tooling needs: its
domains, sockets, writable paths and devices. Sandboxed commands run
with the user's PATH. The modules compose into one profile, which
activation merges into the user's Claude Code settings, so every
session runs inside it in whatever directory it starts. Claude Code
enforces the rules and Nix authors the configuration. Codex receives a
native permission profile from the same modules and applies Landlock
after constructing each command sandbox. OpenCode runs whole under
sandbox-runtime, with the same modules plus a module for OpenCode
itself. The design and boundaries are in
[`docs/development/agent-sandbox.md`](docs/development/agent-sandbox.md).

**Guests for sessions.** A home-manager configuration declares kinds of microvm guests with
[ch-microvm](https://github.com/clhodapp/ch-microvm), which runs
on-demand instances of microvm.nix guests as units of the user's
systemd manager. A session leases an instance of a kind through the MCP
server `microvm`, which starts it in a directory of the instance and
stops it when the session ends. The server also offers the tools of a
guest that serves MCP. Agents get only the kinds marked for them. For
each such kind with share directories, the home-manager configuration
declares the sandbox
module `microvm-<kind>`, and the Bash commands of a checkout that
chooses it can write and read the share directories of the instances in
their default directories. The user controls every kind with the
`ch-microvm` command. Design in
[`docs/development/microvm-guests.md`](docs/development/microvm-guests.md).

**The two halves talking.** A session's working directory follows into
Emacs; hooks ask the user questions through the `claude-consent` spool,
where Emacs answers from a menu, a terminal can answer instead
(`claude-consent watch`, or `claude-consent answer TOKEN` later), and a
plain allow/deny with nobody attached falls back to the CLI's permission
prompt; mermaid blocks render in message display; and the
`emacs-tools` skill documents the MCP tools for the agent reading them.
Codex and OpenCode get the same MCP server and skills, and agent-shell
starts all three agents over the Agent Client Protocol by store path and
shows the mermaid diagrams of their replies as images. A queued Codex or
OpenCode task asks through the same spool before it writes outside its
checkout: Codex through a `PermissionRequest` hook, OpenCode through a
plugin. Each agent's part is switched on separately with
`emacs-integration.agents.<agent>.enable`.

## Use it

```nix
{
  inputs.ch-ai-workbench.url = "github:clhodapp/ch-ai-workbench";

  # in a Home Manager configuration, alongside the editor:
  #   ch-emacs-config.emacs.enable = true;
  #   ch-ai-workbench.emacs.enable = true;     # vendor-neutral bundles
  #   ch-ai-workbench.gptel.enable = true;     # gptel, plus .backend/.model
  #   ch-ai-workbench.claude.enable = true;    # Claude Code in Emacs; needs .emacs
  #   ch-ai-workbench.claude-code.enable = true;  # plus .settings, .mcpServers, .acpPackage
  #   ch-ai-workbench.agent-sandbox.enable = true;  # plus .modules
  #   ch-ai-workbench.emacs-integration.enable = true;  # the Emacs MCP server, skills and agent-shell for every agent
  #   ch-ai-workbench.opencode.enable = true;  # OpenCode on Baseten and Fireworks; plus .package, .settings and .providers
  #   ch-ai-workbench.codex.enable = true;  # set .package, and .acpPackage for agent-shell
}
```

The Emacs half contributes to the editor's options, so both layers
produce one Emacs with one init rather than two configurations
competing.

Every hook fails open: a dead Emacs, an unparseable payload, or a
missing `emacsclient` leaves the session running, since a session must
never block on the editor. That is also why the integration asserts on
`emacsclient` rather than discovering it. Without the assertion it would
install cleanly and quietly do nothing.

## Development

`nix flake check` evaluates both layers into one Home Manager
configuration and builds the Emacs it produces, which is the check that
this layer composes with the editor rather than merely parsing. It then
runs the ERT suites for the packages defined here against that Emacs,
drives each Claude Code hook with synthetic payloads, and builds the
sandbox CLI (its unittest suite runs in the build), plugin, and shim.

`nix fmt` formats.

Design notes live under [`docs/development/`](docs/development/):
[`claude-cli.md`](docs/development/claude-cli.md) records what the
`claude` CLI offers to tooling, and
[`agent-elisp-isolation.md`](docs/development/agent-elisp-isolation.md)
is the design for running agent elisp in a sandboxed child Emacs that
holds only copies of buffer text, instead of gating it in the live
session. [`bot-identities.md`](docs/development/bot-identities.md) proposes
a second dimension of the sandbox system, which is the bot identity that a
checkout assumes. A proxy that holds the credentials of the person mints
short-lived credentials for the accounts of the bot.

## Binary cache

The check builds the editor, whose compiled package set
`ch-emacs-config`'s `main` pushes to the `clhodapp` cachix cache. The
flake's `nixConfig` declares that cache and its two upstreams (the cache
skips uploading paths they already hold). It also declares the cache
that llm-agents publishes its builds to, which holds the Codex,
OpenCode, sandbox-runtime and ACP adapter builds the checks run. A
direct `nix flake check` at the same pins, run with
`--accept-flake-config` or after answering Nix's prompt, substitutes
all of these instead of building them:

| Substituter | Public key |
|---|---|
| `https://clhodapp.cachix.org` | `clhodapp.cachix.org-1:EW/0conxH0OQyo0o4ub/grdkFspholmQMSnQyj0vrZI=` |
| `https://nix-community.cachix.org` | `nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs=` |
| `https://numtide.cachix.org` | `numtide.cachix.org-1:2ps1kLBUWjxIneOy1Ik6cQjb41X0iXVXeHigGmycPPE=` |
| `https://cache.numtide.com` | `niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=` |

A flake that consumes this one as an input must add them to its
`extra-substituters` and `extra-trusted-public-keys`; Nix does not carry
an input's settings into the consumer.

## License

MIT, see [`LICENSE`](LICENSE).
