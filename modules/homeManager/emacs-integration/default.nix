# SPDX-License-Identifier: MIT
#
# Optional Emacs integration: registers the MCP server, the hooks and
# the agent-tools skills that let a coding agent's session talk to a
# live Emacs, and points Emacs's agent-shell at the agents this
# home-manager configuration installs. Enabling this alongside the agent modules is the whole
# setup; the Emacs side needs no knowledge of any agent, which is why
# this module lives here rather than there.
#
# For every enabled agent module (claude-code, codex, opencode) whose
# switch under `agents` is on (it is by default):
#   - the MCP server `emacs`, through the emacs-mcp-stdio bridge of the
#     claude module, and the emacs-tools and ghostel-terminals skills;
#   - the agent-shell command that starts the agent over the Agent
#     Client Protocol, by store path, so a session in Emacs runs the
#     build and the declared configuration the agent's command does.
#
# For Claude Code, which has hooks, it also wires up:
#   - a cwd hook, so a session's working directory follows into Emacs
#     (claude-queue follow-mode), on CwdChanged and on the worktree
#     tools, which chdir without emitting CwdChanged;
#   - a consent hook classifying edit territory for Emacs-dispatched
#     headless sessions, asking the user through the claude-code
#     module's claude-consent tool (Emacs answers while
#     claude-consent-mode is on; without an answerer the hook falls
#     back to the permission prompt of the CLI), plus the deny rule that keeps
#     sessions out of the spool it reads;
#   - the mermaid hook, which renders diagrams as Claude displays them.
#
# Every hook fails open: a dead or hung Emacs, an unparseable payload,
# or a missing emacsclient all leave the session running. That is
# deliberate (a session must never block on the editor) and it is also
# why `emacsclientPath` is asserted rather than discovered: without it
# the integration would install cleanly and quietly do nothing.
{ closure-lib, ... }:
{
  config,
  options,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.ch-ai-workbench.emacs-integration;

  # The nemacs configuration declared inside this home-manager
  # configuration that is the editor, null in the childless evaluation
  # and when this configuration declares none.
  editorEntry =
    if options.ch-ai-workbench ? emacs then
      closure-lib.ch-ai-workbench.editorOf {
        inherit lib config;
        name = config.ch-ai-workbench.emacs.configuration;
      }
    else
      null;

  # The directory of the Nix profile of the editor, with `$HOME` written
  # out, which holds its `emacsclient`.
  editorProfile =
    lib.replaceStrings [ "$HOME" ] [ config.home.homeDirectory ]
      editorEntry.manifest.outputs.profile.path;

  # Resolved at run time from the profile, not baked to a store path: a
  # generation switch swaps a symlink without changing any mtime, so a
  # hook that captured a store path at build time would keep driving a
  # daemon that no longer exists.
  emacsclient =
    if cfg.emacsclientPath != null then
      cfg.emacsclientPath
    else if editorEntry != null then
      "${editorProfile}/bin/emacsclient"
    else
      "${config.home.profileDirectory}/bin/emacsclient";

  cwdHook = pkgs.writeShellApplication {
    name = "emacs-claude-cwd-hook";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
    ];
    text = ''
      emacsclient() { ${lib.escapeShellArg emacsclient} "$@"; }
      ${builtins.readFile ./emacs-claude-cwd-hook.sh}
    '';
  };

  # The prompt API every consent hook and plugin asks through: the
  # package the claude-code module names, or the package of this layer
  # when the home-manager configuration leaves that module out.
  claudeConsent =
    config.ch-ai-workbench.claude-code.consentPackage or pkgs.ch-ai-workbench.claude-consent;

  # The consent hook comes from this layer's library, so the checks
  # drive the same package this module installs.
  consentHook = closure-lib.ch-ai-workbench.mkEmacsClaudeConsentHook {
    inherit pkgs;
    claude-consent = claudeConsent;
  };

  # Renders mermaid blocks as Claude displays them. merman supplies the
  # mmdc-compatible renderer on the PATH of the hook, so this works with
  # no browser and nothing installed globally.
  mermaidDisplayHook = pkgs.writeShellApplication {
    name = "claude-mermaid-display-hook";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.jq
      closure-lib.caisson.dependencies.merman-nix.packages.${pkgs.stdenv.hostPlatform.system}.merman-preview
    ];
    text = builtins.readFile ./claude-mermaid-display-hook.sh;
  };

  # The MCP server the skills document, through the stdio bridge the
  # claude module installs in the profile, and the two skills, as every
  # agent module of this layer takes them.
  # Inside an agent-sandbox run the bridge relays to the socket the run
  # names; Codex passes only the variables a server lists.
  emacsServer.emacs = {
    command = "${config.home.profileDirectory}/bin/emacs-mcp-stdio";
    envVars = [
      "SANDBOX_RUNTIME"
      "AGENT_SANDBOX_EMACS_MCP"
    ];
  };
  emacsSkills = {
    emacs-tools = ./skills/emacs-tools;
    # Terminals are sensitive by default (the MCP server withholds them
    # until the user exposes one); this skill tells the agent what it
    # can read and how the user grants access, so it is gated with the
    # rest of the MCP-server documentation.
    ghostel-terminals = ./skills/ghostel-terminals;
  };

  # The agent modules of this layer that the home-manager configuration
  # imports beside this one, other than claude-code: each gets the server
  # and the skills when it is enabled. A home-manager configuration that
  # leaves one out has no option to set.
  otherAgents = lib.filter (name: options.ch-ai-workbench ? ${name}) [
    "codex"
    "opencode"
  ];

  agentEnabled = name: options.ch-ai-workbench ? ${name} && config.ch-ai-workbench.${name}.enable;

  # Whether this module wires the agent NAME into Emacs: the agent is
  # enabled and its integration switch is on.
  integrated = name: agentEnabled name && cfg.agents.${name}.enable;

  # The ACP command agent-shell starts each enabled agent with, as the
  # agent's module builds it: by exact store path, so a session in Emacs
  # runs the build this home-manager configuration installs, reads the
  # same declared configuration as the agent's command, and runs inside
  # the sandbox profile the same way.
  acpCommandAgents = [
    {
      agent = "claude-code";
      variable = "agent-shell-anthropic-claude-acp-command";
    }
    {
      agent = "codex";
      variable = "agent-shell-openai-codex-acp-command";
    }
    {
      agent = "opencode";
      variable = "agent-shell-opencode-acp-command";
    }
  ];
  acpCommands =
    lib.filter (entry: integrated entry.agent && entry.command != null && entry.command != [ ])
      (
        map (
          entry: entry // { command = config.ch-ai-workbench.${entry.agent}.acpCommand or null; }
        ) acpCommandAgents
      );

  # Appended to the init of the agent-shell bundle. The `defvar`s declare
  # the variables to the byte compiler, which compiles the init before
  # agent-shell's per-agent files load; `setq` before that load wins over
  # the `defcustom` defaults.
  acpInit = lib.concatMapStrings (entry: ''
    (defvar ${entry.variable})
    (setq ${entry.variable} '(${lib.concatMapStringsSep " " builtins.toJSON entry.command}))
  '') acpCommands;

  # The consent hook for queued Codex tasks, from this layer's library
  # like the Claude one, asking through the same claude-consent.
  codexConsentHook = closure-lib.ch-ai-workbench.mkCodexConsentHook {
    inherit pkgs;
    claude-consent = claudeConsent;
  };
  codexConsent = cfg.sessionHooks.enable && integrated "codex";

  # The OpenCode counterpart, a plugin for the major version this
  # home-manager configuration runs. OpenCode 2 runs a queued task as a
  # separate server
  # (--standalone): a run on the shared background server would have
  # its plugins run in that server's environment, which does not name
  # the task.
  opencodeVersion = lib.getVersion config.ch-ai-workbench.opencode.package;
  opencodeConsent = cfg.sessionHooks.enable && integrated "opencode";
  opencodeConsentPlugin = closure-lib.ch-ai-workbench.mkOpencodeConsentPlugin {
    inherit pkgs lib;
    claude-consent = claudeConsent;
    version = opencodeVersion;
  };

  # The agent claude-queue dispatches to when the home-manager
  # configuration has no Claude Code: Codex, else OpenCode, else none.
  queueDefault = lib.findFirst integrated null [
    "codex"
    "opencode"
  ];

  # Appended to the claude-queue bundle's init: queued Codex and
  # OpenCode tasks run the commands this home-manager configuration installs, by store path,
  # and Codex tasks may ask to leave their sandbox where the consent
  # hook is installed to answer.
  queueInit = lib.concatStrings (
    lib.optional (integrated "codex") ''
      (defvar claude-queue-codex-program)
      (setq claude-queue-codex-program ${builtins.toJSON (lib.getExe config.programs.codex.package)})
    ''
    ++ lib.optional (integrated "opencode") ''
      (defvar claude-queue-opencode-program)
      (setq claude-queue-opencode-program ${builtins.toJSON (lib.getExe config.programs.opencode.package)})
    ''
    ++ lib.optional codexConsent ''
      (defvar claude-queue-codex-consent)
      (setq claude-queue-codex-consent t)
    ''
    ++ lib.optional opencodeConsent ''
      (defvar claude-queue-opencode-consent)
      (setq claude-queue-opencode-consent t)
    ''
    ++ lib.optional (integrated "opencode" && lib.versionAtLeast opencodeVersion "2") ''
      (defvar claude-queue-opencode-standalone)
      (setq claude-queue-opencode-standalone t)
    ''
    # Without Claude Code, plain dispatch goes to an agent the
    # home-manager configuration installs.
    ++ lib.optional (!(integrated "claude-code") && queueDefault != null) ''
      (defvar claude-queue-default-agent)
      (setq claude-queue-default-agent '${queueDefault})
    ''
  );
in
{
  # The core module of the class declares `caisson.forChildren`,
  # which this module defines.
  imports = [ closure-lib.caisson.modules.homeManager."caisson/core" ];

  options.ch-ai-workbench.emacs-integration = {
    enable = lib.mkEnableOption "the Emacs integration for the coding agents of this layer";

    emacsclientPath = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/usr/bin/emacsclient";
      description = ''
        Where the cwd hook finds `emacsclient`. `null` means the Nix
        profile of the editor, the nemacs configuration named by
        `ch-ai-workbench.emacs.configuration`, or the home-manager
        profile when this home-manager configuration declares no such
        configuration and installs Emacs with `programs.emacs` or
        `home.packages`. Set it when emacsclient comes from somewhere
        else.
      '';
    };

    bundleInits = lib.mkOption {
      type = lib.types.attrsOf lib.types.lines;
      default = { };
      internal = true;
      description = ''
        The init this module adds to bundles of the editor, by bundle
        name. This home-manager configuration writes each to
        `ch-ai-workbench/bundles/<name>.el` in its XDG configuration
        directory, and the nemacs module `emacs-integration` loads that
        file at the end of the init of the bundle. The names depend only
        on which agents and modules are switched on, so the editor reads
        them from the childless evaluation of this home-manager
        configuration without evaluating the agents' packages, which can
        depend on the configurations declared inside it.
      '';
    };

    # Each piece needs the matching Emacs feature to be enabled on the
    # other side: the skill documents the MCP server's tools, the
    # session hooks drive claude-queue, and the mermaid hook renders
    # through render-dwim's toolchain. This module cannot read that
    # flake's bundle state, so it asks instead of guessing. Registering
    # a hook whose Emacs half is absent is harmless (every hook fails
    # open) but pointless.
    skill.enable = lib.mkEnableOption "the emacs-tools skill (needs the mcp-server bundle)" // {
      default = true;
    };

    sessionHooks.enable =
      lib.mkEnableOption "the cwd and consent hooks (needs the claude-queue bundle)"
      // {
        default = true;
      };

    mermaidHook.enable =
      lib.mkEnableOption "rendering mermaid in message display (needs the render-dwim bundle)"
      // {
        default = true;
      };

    # One switch per agent module of this layer. An agent whose module is
    # absent or disabled is never wired, whatever its switch says.
    agents = lib.genAttrs [ "claude-code" "codex" "opencode" ] (
      name:
      lib.mkOption {
        type = lib.types.submodule {
          options.enable = lib.mkOption {
            type = lib.types.bool;
            default = agentEnabled name;
            defaultText = lib.literalExpression "config.ch-ai-workbench.${name}.enable";
            description = ''
              Whether to wire ${name} into Emacs: the MCP server `emacs`,
              the skills, the agent-shell command, and the hooks and
              consent prompts of the queued tasks.
            '';
          };
        };
        default = { };
        description = "The Emacs integration of ${name}.";
      }
    );
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      # Codex and OpenCode run inside the sandbox profile, and the MCP
      # servers they start run there too; agent-sandbox serves them this
      # bridge from outside.
      (lib.optionalAttrs (options.ch-ai-workbench ? agent-sandbox) {
        ch-ai-workbench.agent-sandbox.emacsMcpCommand = lib.mkIf cfg.skill.enable [
          emacsServer.emacs.command
        ];
      })
      (lib.optionalAttrs (options.ch-ai-workbench ? emacs) {
        ch-ai-workbench.emacs-integration.bundleInits =
          lib.optionalAttrs config.ch-ai-workbench.emacs.enable
            (
              lib.optionalAttrs (lib.any (entry: integrated entry.agent) acpCommandAgents) {
                agent-shell = acpInit;
              }
              // lib.optionalAttrs (config.ch-ai-workbench.claude.enable or false) {
                claude-queue = queueInit;
              }
            );
        xdg.configFile = lib.mapAttrs' (
          name: text:
          lib.nameValuePair "ch-ai-workbench/bundles/${name}.el" {
            text = ''
              ;;; ${name}.el --- init of the ${name} bundle  -*- lexical-binding: t -*-
              ${text}'';
          }
        ) cfg.bundleInits;
        caisson.forChildren.extraDefaultModuleImports.nemacs = _lib: [
          closure-lib.caisson.modules.nemacs.emacs-integration
        ];
      })
      (lib.optionalAttrs (options.ch-ai-workbench ? codex) {
        # Codex asks this hook when a queued task's call would leave its
        # sandbox; the timeout stays above the longest deadline the hook
        # waits for an answer (3500s).
        ch-ai-workbench.codex.hooks.PermissionRequest = lib.mkIf codexConsent [
          {
            command = lib.getExe codexConsentHook;
            timeout = 3600;
          }
        ];
      })
      (lib.optionalAttrs (options.ch-ai-workbench ? opencode) {
        ch-ai-workbench.opencode.plugins = lib.mkIf opencodeConsent {
          workbench-consent = opencodeConsentPlugin;
        };
      })
      {
        ch-ai-workbench = lib.genAttrs otherAgents (
          name:
          lib.mkIf (cfg.skill.enable && integrated name) {
            # Native Codex starts MCP in its trusted parent. Its shared
            # manager must not capture a launch-specific sandbox socket.
            mcpServers =
              if name == "codex" then
                {
                  emacs = {
                    command = emacsServer.emacs.command;
                    # emacsclient discovers the user's server under this
                    # stable login directory; Codex does not inherit it by default.
                    envVars = [ "XDG_RUNTIME_DIR" ];
                  };
                }
              else
                emacsServer;
            skills = emacsSkills;
          }
        );
      }
      {
        assertions = [
          {
            assertion =
              cfg.emacsclientPath != null
              || config.programs.emacs.enable
              || editorEntry != null
              || lib.caisson.evalManifest.childless;
            message = ''
              ch-ai-workbench.emacs-integration needs emacsclient, and
              the hooks fail open, so without it the integration installs
              and silently does nothing. Either enable programs.emacs,
              declare the editor as a nemacs configuration inside this
              home-manager configuration, or set emacsclientPath to where
              emacsclient lives.
            '';
          }
          # The skill documents the MCP server's tools and the session hooks
          # drive claude-queue; both live in this flake's claude module, so
          # unlike the render-dwim bundle above this can be checked rather
          # than asked.
          {
            assertion =
              (!cfg.skill.enable && !cfg.sessionHooks.enable) || (config.ch-ai-workbench.claude.enable or false);
            message = ''
              ch-ai-workbench.emacs-integration's skill and session hooks
              need ch-ai-workbench.claude (the MCP server and claude-queue);
              enable it, or switch skill.enable and sessionHooks.enable off.
            '';
          }
        ];
      }
      (lib.optionalAttrs (options.ch-ai-workbench ? claude-code) {
        # The MCP server the skills document, through the stdio bridge the
        # claude module installs in the profile. It is a user-scope server,
        # merged into ~/.claude.json at activation.
        ch-ai-workbench.claude-code.mcpServers = lib.mkIf (
          cfg.skill.enable && integrated "claude-code"
        ) emacsServer;

        ch-ai-workbench.claude-code.skills = lib.mkIf (cfg.skill.enable && integrated "claude-code") (
          lib.mapAttrs (_name: source: { inherit source; }) emacsSkills
        );

        ch-ai-workbench.claude-code.hooks = lib.mkIf (integrated "claude-code") (
          # The consent hook's timeout is a liveness backstop only, kept
          # above the longest deadline the hook manages internally (it
          # self-denies before 3500s); a framework-cancelled hook yields no
          # decision, which is fail-open wherever native rules allow the
          # call.
          lib.optionalAttrs cfg.sessionHooks.enable {
            emacs-cwd = {
              event = "CwdChanged";
              command = "emacs-claude-cwd-hook";
              package = cwdHook;
            };
            emacs-cwd-worktree = {
              event = "PostToolUse";
              matcher = "EnterWorktree|ExitWorktree";
              command = "emacs-claude-cwd-hook";
              package = cwdHook;
            };
            emacs-consent = {
              event = "PreToolUse";
              matcher = "Edit|Write";
              command = "emacs-claude-consent-hook";
              package = consentHook;
              timeout = 3600;
            };
          }
          // lib.optionalAttrs cfg.mermaidHook.enable {
            emacs-mermaid-display = {
              event = "MessageDisplay";
              command = "claude-mermaid-display-hook";
              package = mermaidDisplayHook;
            };
          }
        );

        # One Edit rule only: the CLI's file permission checks match
        # Edit(path) rules against every file-editing tool (Write included)
        # and warn at startup that a Write(path) rule is never consulted
        # (2.1.241). The spool path is rendered concretely from the
        # activation environment's runtime dir by the register, not left as
        # a wildcard pattern.
        ch-ai-workbench.claude-code.permissions.deny =
          lib.mkIf (cfg.sessionHooks.enable && integrated "claude-code")
            [
              "Edit(/\${XDG_RUNTIME_DIR}/claude-consent/**)"
            ];
      })
    ]
  );
}
