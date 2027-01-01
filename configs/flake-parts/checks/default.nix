# SPDX-License-Identifier: MIT
#
# The checks of ch-ai-workbench: a flake-parts configuration declared
# inside the flake-parts top configuration (configs/flake/ch-ai-workbench),
# whose dependencies are those of the top configuration with the pins of
# tests/dependencies beside them. The top configuration gathers the checks
# declared here into its `checks` output. A flake that lists
# ch-ai-workbench as an input reads nothing of this configuration, so
# it locks none of the pins of tests/dependencies.
{ closure-lib, ... }:
{ inputs, lib, ... }@args:
{
  imports = [ inputs.treefmt-nix.flakeModule ];
  perSystem =
    { pkgs, system, ... }:
    let
      # What the checks and the test files read of the flake of
      # ch-ai-workbench, under the name they read it by: its source
      # tree, its packages and its home-manager modules. The `self`
      # of this configuration holds the outputs of this
      # configuration, so the packages come from the package set,
      # which applies the package overlay of ch-ai-workbench, and
      # the modules from the module registry of the library.
      self = {
        inherit (args.self) outPath;
        packages.${system} = pkgs.ch-ai-workbench;
        modules.homeManager = lib.caisson.modules.homeManager;
      };

      merman = inputs.merman-nix.packages.${system}.merman-preview;

      # An Emacs carrying both layers' bundles: the editor's nemacs
      # module and every nemacs module of this layer, the modules a
      # real configuration imports. The ERT suites below run
      # `--batch` against the full init, so the packages must be in
      # the init package's closure rather than merely installed
      # into a profile.
      nemacsModules = closure-lib.caisson.libManifest.modules.nemacs;
      # nemacs through the editor rather than a second input, so the
      # checks evaluate with the nemacs revision the editor's Home
      # Manager module imports.
      emacs =
        (inputs.ch-emacs-config.inputs.nemacs.lib.nemacs.evalNemacs {
          inherit pkgs;
          modules = [
            nemacsModules."ch-emacs-config/default"
            nemacsModules.emacs
            nemacsModules.gptel
            nemacsModules.claude
            {
              key = "ch-ai-workbench.checks.package";
              package = pkgs.ch-emacs-config.emacs-pgtk;
            }
          ];
        }).config.build.package;

      workbench = closure-lib.ch-ai-workbench;

      aiCommitSrc = workbench.emacsPackageSources.ai-commit;
      claudeQueueSrc = workbench.emacsPackageSources.claude-queue;
      semanticFinderSrc = workbench.emacsPackageSources.semantic-finder;
      ghReviewClaudeSrc = workbench.emacsPackageSources.gh-review-claude;
      ghReviewSrc = closure-lib.ch-emacs-config.packageSources.gh-review;
      # The ERT suites that exercise the full init rather than one
      # package: the MCP tools and the collab-comments integration.
      testsSrc = "${self}/tests/emacs";

      mermanMmdcShim = pkgs.writeShellScriptBin "mmdc" ''exec ${lib.getExe merman} mmdc "$@"'';

      # Sandbox modules covering each composition rule the CLI
      # applies to real parts: a plain module, one that requires
      # another, a unix socket, one that grants nix, and modules only
      # agents add. The check composes parts, not a live sandbox.
      sandboxModules = {
        enable = true;
        # A sandbox-runtime library that records what the launcher of
        # `agent-sandbox run` gave it: the config, whether it passed an
        # ask callback, the command, and one variable of the agent's
        # environment. The command it hands back to run is `true`.
        runtime.sandboxRuntimePackage = pkgs.writeTextDir "lib/node_modules/@anthropic-ai/sandbox-runtime/dist/index.js" ''
          import { writeFileSync } from "node:fs";
          const probe = (name, text) => writeFileSync(`''${process.env.SRT_PROBE}/''${name}`, text);
          export const SandboxRuntimeConfigSchema = {
            safeParse: (data) => ({ success: true, data }),
          };
          export const SandboxManager = {
            async initialize(config, ask) {
              probe("settings.json", JSON.stringify(config));
              probe("ask", ask && (await ask({ host: "example.org", port: 443 })) === true ? "allow" : "none");
            },
            async wrapWithSandbox(command) {
              probe("command", command);
              probe("env", process.env.PROBE_AGENT ?? "");
              return "true";
            },
            cleanupAfterCommand() {},
            async reset() {},
          };
        '';
        # Agents that run whole inside the sandbox, adding the
        # searcher and the open internet to the profile.
        agents.probe = {
          modules = [ "search" ];
          args = [ "--inside" ];
          env.PROBE_AGENT = "set";
        };
        agents.wide.modules = [ "internet" ];
        modules = {
          search = {
            description = "a searcher";
            allowWrite = [ "/build/search-index" ];
          };
          git.allowedDomains = [ "github.com" ];
          github = {
            requires = [ "git" ];
            allowedDomains = [ "*.githubusercontent.com" ];
          };
          agent = {
            allowedDomains = [ "*.anthropic.com" ];
            allowUnixSockets = [ "/run/agent.sock" ];
          };
          nix.allowNix = true;
          internet.allowedDomains = [ "*" ];
          forge.trustedExecutables = [ "greet" ];
          # Nodes the Nix build sandbox has: a glob, a symlink
          # (/dev/stdin resolves to /dev/null when stdin is
          # /dev/null), a match that is not a device node, and a
          # path that does not exist.
          devices.devices = [
            "/dev/zer*"
            "/dev/stdin"
            "/dev/shm"
            "/dev/agent-sandbox-absent"
          ];
        };
        # A program whose ExecStart words carry a $ (systemd
        # expands it unless doubled) and a passed variable.
        trustedExecutables.greet = {
          description = "greets";
          program = "${pkgs.bash}/bin/sh";
          args = [
            "-c"
            ''echo "$GREETING" "$@"''
            "sh"
          ];
          passEnv = [ "GREETING" ];
          serviceConfig.PrivateTmp = true;
        };
      };

      sandboxConfiguration =
        (inputs.home-manager.lib.homeManagerConfiguration {
          inherit pkgs;
          modules = [
            self.modules.homeManager.claude-code
            self.modules.homeManager.agent-sandbox
            {
              home.username = "tester";
              home.homeDirectory = "/home/tester";
              home.stateVersion = "25.05";
              ch-ai-workbench.claude-code.enable = true;
              ch-ai-workbench.agent-sandbox = sandboxModules;
            }
          ];
        }).config;
      # The activation entries that merge the profile into
      # ~/.claude/settings.json and provision and migrate, rewritten
      # from the home directory of `tester` to /build/home, which a
      # build can write.
      sandboxActivation =
        lib.concatMapStrings
          (
            name:
            builtins.replaceStrings [ "/home/tester" ] [ "/build/home" ]
              sandboxConfiguration.home.activation.${name}.data
            + "\n"
          )
          [
            "claudeCodeSettings"
            "agentSandbox"
          ];
      sandboxHomeFiles = sandboxConfiguration.home-files;
      # The bin directory of the profile the configuration installs,
      # where the wrappers and the trusted-executable stubs are.
      sandboxProfile = "${sandboxConfiguration.home.path}/bin";

      # Home-manager configurations of `tester` that select the
      # microvm module with the given kinds of ch-microvm and the
      # given kinds for agents.
      # The microvm module imports the home-manager module of
      # ch-microvm, which declares `ch-microvm.kinds`.
      microvmConfigurationFor =
        agent: instanceKinds: agentKinds:
        (inputs.home-manager.lib.homeManagerConfiguration {
          inherit pkgs;
          modules = [
            self.modules.homeManager.${agent}
            (lib.optionalAttrs (agent == "codex") {
              ch-ai-workbench.codex.package = pkgs.codex;
            })
            self.modules.homeManager.agent-sandbox
            self.modules.homeManager.microvm
            {
              home.username = "tester";
              home.homeDirectory = "/home/tester";
              home.stateVersion = "25.05";
              ch-ai-workbench.${agent}.enable = true;
              ch-microvm.kinds = instanceKinds;
              ch-ai-workbench.microvm.kinds = agentKinds;
            }
          ];
        }).config;
      # A package with the files of a microvm.nix runner that
      # ch-microvm looks for. No check runs it.
      microvmRunner = pkgs.runCommand "microvm-fake-runner" { } ''
        mkdir -p $out/bin $out/share/microvm
        for name in microvm-run virtiofsd-run microvm-shutdown; do
          printf '#!/bin/sh\nexit 1\n' > $out/bin/$name
          chmod +x $out/bin/$name
        done
        echo 3 > $out/share/microvm/vsock-cid
      '';
      # Two instances of `probe`, which has shares and a vsock
      # port, one of `quiet`, which has neither, and one of
      # `hidden`, which has a share.
      microvmInstanceKinds = {
        probe = {
          runner = microvmRunner;
          shares = [
            "in"
            "out"
          ];
          vsockPort = 5000;
          maxInstances = 2;
          runtimeMaxSec = 3600;
        };
        quiet.runner = microvmRunner;
        hidden = {
          runner = microvmRunner;
          shares = [ "in" ];
        };
      };
      # Agents may use `probe`, which serves MCP, and `quiet`,
      # which serves none. They may not use `hidden`.
      microvmAgentKinds = {
        probe = {
          agents = true;
          mcp.description = "Probes binaries.";
        };
        quiet.agents = true;
      };
      microvmConfiguration = microvmConfigurationFor "claude-code";
      microvmCodexConfiguration = microvmConfigurationFor "codex" microvmInstanceKinds microvmAgentKinds;
      microvmFullConfiguration = microvmConfiguration microvmInstanceKinds microvmAgentKinds;
      microvmHiddenConfiguration = microvmConfiguration microvmInstanceKinds { };
      microvmBareConfiguration = microvmConfiguration { } { };
      # Whether a home-manager configuration fails an assertion of
      # the module. home-manager refuses to evaluate a
      # configuration whose assertions fail.
      microvmRefused =
        agentKinds:
        !(builtins.tryEval (microvmConfiguration microvmInstanceKinds agentKinds).home.packages).success;

      # A home-manager configuration of `tester` whose judge has one
      # endpoint, the stub System One server the tic-check check
      # starts on a fixed port of the loopback inside the build
      # sandbox. Its hooks are the
      # packages the module builds from the real tables.
      judgeHooks =
        (inputs.home-manager.lib.homeManagerConfiguration {
          inherit pkgs;
          modules = [
            self.modules.homeManager.claude-code
            self.modules.homeManager.agent-sandbox
            {
              home.username = "tester";
              home.homeDirectory = "/home/tester";
              home.stateVersion = "25.05";
              ch-ai-workbench.claude-code.enable = true;
              ch-ai-workbench.claude-code.judge.endpoints = {
                local.url = "http://127.0.0.1:18731";
                baseten.enable = false;
              };
            }
          ];
        }).config.ch-ai-workbench.claude-code.hooks;

      # The directories the direnv hook keeps first in a home-manager
      # configuration with the claude-code and agent-sandbox modules and
      # direnv enabled.
      sandboxPathFirst =
        (inputs.home-manager.lib.homeManagerConfiguration {
          inherit pkgs;
          modules = [
            self.modules.homeManager.claude-code
            self.modules.homeManager.agent-sandbox
            {
              home.username = "tester";
              home.homeDirectory = "/home/tester";
              home.stateVersion = "25.05";
              programs.direnv.enable = true;
              ch-ai-workbench.claude-code.enable = true;
              ch-ai-workbench.agent-sandbox.enable = true;
              ch-ai-workbench.agent-sandbox.modules.github = {
                description = "GitHub CLI with keyring credentials";
                githubKeyring = true;
              };
            }
          ];
        }).config.ch-ai-workbench.claude-code.direnvPathFirst;

      # The hook packages from this layer's library, so the checks
      # below drive the same scripts a real configuration installs.
      claudePushPrCheckHook = workbench.mkClaudePushPrCheckHook { inherit pkgs; };
      claudeDirenvHook = workbench.mkClaudeDirenvHook { inherit pkgs; };
      # A stand-in for the agent-sandbox wrappers, which the hook keeps
      # ahead of a development shell's gh.
      ghWrapperStandIn = pkgs.writeShellScriptBin "gh" "echo wrapper";
      claudeDirenvHookPathFirst = workbench.mkClaudeDirenvHook {
        inherit pkgs;
        pathFirst = [ "${ghWrapperStandIn}/bin" ];
      };
      claudePrOriginHook = workbench.mkClaudePrOriginHook { inherit pkgs; };
      claudeStackReminderHook = workbench.mkClaudeStackReminderHook { inherit pkgs; };
      claudeRedactHook = workbench.mkClaudeRedactHook { inherit pkgs; };
      claudeRevealHook = workbench.mkClaudeRevealHook {
        inherit pkgs;
        claude-consent = claudeConsent;
      };

      # The prompt API tool (its build runs the unittest suite)
      # and the consent hook built on it, from the same library the
      # modules use.
      claudeConsent = pkgs.ch-ai-workbench.claude-consent;
      emacsClaudeConsentHook = workbench.mkEmacsClaudeConsentHook {
        inherit pkgs;
        claude-consent = claudeConsent;
      };

      # Home-manager configurations of `tester` that carry the editor,
      # each declared, as a consumer declares it, in a top configuration
      # with the editor inside it as the nemacs configuration `editor`.
      # `configurations` maps the name of each to `modules`, its
      # modules, and `editorModule`, a module of its editor.
      editorHomeConfigurations =
        configurations:
        (lib.caisson.structural.mkTopConfiguration {
          moduleImports = _modules: [ ];
          configModule =
            { lib, ... }:
            {
              caisson.home-manager.configurations = lib.mapAttrs (
                _name: configuration:
                lib.caisson.home-manager.mkConfiguration {
                  ecosystemSrc = _dependencies: inputs.home-manager;
                  configModule =
                    { lib, ... }:
                    {
                      imports = configuration.modules;
                      caisson.nemacs.configurations.editor = lib.caisson.nemacs.mkConfiguration {
                        configModule = configuration.editorModule or { };
                      };
                    };
                }
              ) configurations;
            };
        }).homeConfigurations;

      # The editor of a home-manager configuration from
      # `editorHomeConfigurations`: the evaluated nemacs configuration
      # `editor`, as the home-manager configuration exports it.
      editorOf =
        configuration:
        (lib.findFirst
          (
            entry:
            entry.manifest.outputs.profile.kind == "nemacs" && entry.manifest.outputs.profile.name == "editor"
          )
          (throw "the home-manager configuration exports no nemacs configuration `editor`")
          configuration.config.caisson.exports.configurations
        ).manifest.value.config;

      editorConfigurations = editorHomeConfigurations {
        workbench.modules = workbenchConfigurationModules;
        selective.modules = selectiveConfigurationModules;
      };
      workbenchConfiguration = editorConfigurations.workbench;
      selectiveConfiguration = editorConfigurations.selective;

      # A home-manager configuration of `tester` with every module
      # of this layer and the editor's Emacs module.
      workbenchConfigurationModules = [
        inputs.ch-emacs-config.modules.homeManager.emacs
        self.modules.homeManager.emacs
        self.modules.homeManager.gptel
        self.modules.homeManager.claude
        self.modules.homeManager.claude-code
        self.modules.homeManager.agent-sandbox
        self.modules.homeManager.codex
        self.modules.homeManager.emacs-integration
        # Without kinds, the microvm module adds nothing.
        self.modules.homeManager.microvm
        self.modules.homeManager.opencode
        {
          home.username = "tester";
          home.homeDirectory = "/home/tester";
          home.stateVersion = "25.05";
          # The claude-code module contributes global git
          # excludes; with git enabled the check evaluates
          # that file too.
          programs.git.enable = true;
          ch-emacs-config.emacs.enable = true;
          ch-ai-workbench.emacs.enable = true;
          # Forces the gptel option types and the init append
          # through evaluation and the byte compiler.
          ch-ai-workbench.gptel = {
            enable = true;
            backend = "fireworks";
            model = "accounts/fireworks/models/deepseek-v4-flash";
          };
          ch-ai-workbench.claude.enable = true;
          # Stand-ins for the ACP adapters: the check reads the
          # commands agent-shell gets, and runs neither.
          ch-ai-workbench.claude-code = {
            enable = true;
            acpPackage = pkgs.writeShellScriptBin "claude-agent-acp" "exit 1";
            settings.env.WORKBENCH_CHECK = "1";
            # Builds the leak guard against a policy and adds its
            # pre-push hook to the git configuration.
            leakGuard = {
              enable = true;
              account = "tester";
              repoNames = [ "tester-config" ];
              terms.hostname = [ "tester-laptop-1" ];
              exemptRepos = [ "tester/tester-config" ];
            };
          };
          ch-ai-workbench.agent-sandbox = sandboxModules;
          ch-ai-workbench.codex = {
            enable = true;
            package = pkgs.codex;
            acpPackage = pkgs.writeShellScriptBin "codex-acp" "exit 1";
            settings.tui.notifications = true;
          };
          ch-ai-workbench.emacs-integration.enable = true;
          ch-ai-workbench.opencode = {
            enable = true;
            package = pkgs.opencode;
          };
        }
      ];

      # The activation entries that merge the declared settings into
      # the configuration files of the agents, rewritten from the
      # home directory of `tester` to $HOME, which a build can write.
      agentConfigActivation =
        lib.concatMapStrings
          (
            name:
            builtins.replaceStrings [ "/home/tester" ] [ "$HOME" ]
              workbenchConfiguration.config.home.activation.${name}.data
            + "\n"
          )
          [
            "claudeCodeSettings"
            "claudeCodeMcpServers"
            "codexSettings"
          ];

      # The init emacs-integration adds to a bundle of the editor: the
      # file the home-manager configuration writes, which the bundle
      # loads at the end of its init.
      bundleInitOf =
        configuration: name:
        let
          file = "ch-ai-workbench/bundles/${name}.el";
          init = (editorOf configuration).bundles.${name}.init;
        in
        assert lib.hasInfix "${configuration.config.xdg.configHome}/${file}" init;
        configuration.config.xdg.configFile.${file}.text;

      agentShellInit = bundleInitOf workbenchConfiguration "agent-shell";

      # A home-manager configuration that wires OpenCode into Emacs
      # and leaves Codex out, and that has no Claude Code at all.
      selectiveConfigurationModules = [
        inputs.ch-emacs-config.modules.homeManager.emacs
        self.modules.homeManager.emacs
        self.modules.homeManager.claude
        self.modules.homeManager.codex
        self.modules.homeManager.opencode
        self.modules.homeManager.emacs-integration
        {
          home.username = "tester";
          home.homeDirectory = "/home/tester";
          home.stateVersion = "25.05";
          ch-emacs-config.emacs.enable = true;
          ch-ai-workbench.emacs.enable = true;
          ch-ai-workbench.claude.enable = true;
          ch-ai-workbench.codex = {
            enable = true;
            package = pkgs.codex;
          };
          ch-ai-workbench.opencode = {
            enable = true;
            package = pkgs.opencode;
          };
          ch-ai-workbench.emacs-integration = {
            enable = true;
            agents.codex.enable = false;
          };
        }
      ];

      # A home-manager configuration whose Codex and OpenCode run
      # inside the profile, OpenCode under the real srt, against a mock model API on
      # 127.0.0.2. srt sends a sandboxed request through its proxy
      # unless the host is localhost or 127.0.0.1, and lets the
      # proxy reach a loopback address only when the address is
      # listed, which the module `mock` does. The home directory is
      # the build directory, so the paths in the sandbox parts are
      # the ones the check uses. The agents and srt are the builds
      # from llm-agents that hosts install.
      llmAgents = inputs.llm-agents.packages.${system};
      mockPort = 18799;
      mockBase = "http://127.0.0.2:${toString mockPort}/v1";
      # The MCP command the agents start inside the sandbox: the
      # relay of the Emacs bridge, to the socket of the run.
      mcpRelay = pkgs.writeShellScript "emacs-mcp-relay" ''
        exec ${pkgs.socat}/bin/socat STDIO "UNIX-CONNECT:$AGENT_SANDBOX_EMACS_MCP"
      '';
      # The consent hook for queued Codex tasks, as emacs-integration
      # declares it.
      codexConsentHook = workbench.mkCodexConsentHook {
        inherit pkgs;
        claude-consent = claudeConsent;
      };
      agentsConfiguration = inputs.home-manager.lib.homeManagerConfiguration {
        inherit pkgs;
        modules = agentsConfigurationModules;
      };
      # The same home-manager configuration with OpenCode 2.
      agentsConfiguration2 = inputs.home-manager.lib.homeManagerConfiguration {
        inherit pkgs;
        modules = agentsConfigurationModules ++ [
          { ch-ai-workbench.opencode.package = lib.mkForce llmAgents.opencode2; }
        ];
      };
      agentsConfigurationModules = [
        # The consent plugin for the OpenCode version the
        # home-manager configuration runs, as emacs-integration declares it.
        (
          { config, ... }:
          {
            ch-ai-workbench.opencode.plugins.workbench-consent = workbench.mkOpencodeConsentPlugin {
              inherit pkgs lib;
              claude-consent = claudeConsent;
              version = lib.getVersion config.ch-ai-workbench.opencode.package;
            };
          }
        )
        self.modules.homeManager.agent-sandbox
        self.modules.homeManager.agent-bus
        self.modules.homeManager.codex
        self.modules.homeManager.opencode
        {
          home.username = "tester";
          home.homeDirectory = "/build/home";
          home.stateVersion = "25.05";
          # The tools the probes run inside the sandbox, from the
          # profile the check puts on PATH.
          home.packages = [
            pkgs.git
            pkgs.procps
            pkgs.python3
            pkgs.zsh
          ];
          ch-ai-workbench.agent-sandbox = {
            enable = true;
            runtime.sandboxRuntimePackage = llmAgents.sandbox-runtime;
            # The stand-in of the Emacs bridge, served from
            # outside the sandbox.
            emacsMcpCommand = [
              (lib.getExe pkgs.python3)
              "${self}/tests/agent-sandbox/fake-mcp.py"
            ];
            modules.mock = {
              description = "the mock model API";
              requires = [
                "git"
                "github"
              ];
              # Codex's native domain policies are host-scoped.
              allowedDomains = [ "127.0.0.2" ];
              allowLocalBinding = true;
              # Claude Code runs a sandboxed Bash command without asking
              # only with this setting, as on the hosts, where `/sandbox`
              # sets it.
              extraSettings.sandbox.autoAllowBashIfSandboxed = true;
            };
            modules.git = {
              description = "Git repository writes";
              allowGit = true;
            };
            modules.github = {
              description = "GitHub CLI with keyring credentials";
              githubKeyring = true;
            };
            trustedExecutables.github-auth-token.program = toString (
              pkgs.writeShellScript "mock-github-keyring" ''
                [ "$#" -eq 0 ] || exit 64
                echo sandbox-test-github-token
              ''
            );
          };
          ch-ai-workbench.codex = {
            enable = true;
            package = llmAgents.codex;
            mcpServers.emacs = {
              command = "${mcpRelay}";
              envVars = [ "AGENT_SANDBOX_EMACS_MCP" ];
            };
            hooks.PermissionRequest = [
              {
                command = lib.getExe codexConsentHook;
                timeout = 3600;
              }
            ];
            settings = {
              model = "mock-model";
              model_provider = "mock";
              approval_policy = "never";
              model_providers.mock = {
                name = "mock";
                base_url = mockBase;
                env_key = "MOCK_API_KEY";
                wire_api = "responses";
              };
            };
          };
          ch-ai-workbench.opencode = {
            enable = true;
            package = llmAgents.opencode;
            mcpServers.emacs.command = "${mcpRelay}";
            providers = lib.mkForce { };
            settings = {
              model = "mock/mock-model";
              provider.mock = {
                npm = "@ai-sdk/openai-compatible";
                name = "mock";
                options = {
                  baseURL = mockBase;
                  apiKey = "mock";
                };
                models.mock-model.name = "mock-model";
              };
            };
          };
        }
      ];
    in
    {
      checks = {
        # The end-to-end tests of the agent bus: a real daemon on a
        # unix socket, driven through the CLI and through MCP sessions
        # over stdio. The package check builds the binary alone.
        agent-bus-tests = self.packages.${system}.agent-bus.tests;

        # The checks of the packages are the package checks caisson
        # gathers (`<package>-package`): building the sandbox CLI
        # runs its unittest suite, the plugin assembles the
        # skills-dir tree, and the shim checks sockets at build
        # time. This check tests the filesystem compatibility of
        # the shim in an independent guest kernel.
        landlock-shim-vm = pkgs.testers.runNixOSTest {
          name = "landlock-shim";
          nodes.machine = {
            boot.kernelPackages = pkgs.linuxPackages_latest;
            virtualisation.memorySize = 1024;
            environment.systemPackages = [ pkgs.python3 ];
          };
          testScript = ''
            machine.start()
            machine.succeed("python3 ${self}/pkg-overlays/default/packages/landlock-shim/test_shim.py ${
              self.packages.${system}.landlock-shim
            }/bin/landlock-shim --require-pathname -v")
          '';
        };

        # The microvm module with kinds from its options and from
        # those of ch-microvm. The full home-manager configuration
        # gets the plugin with the MCP server `microvm`, which offers
        # the kinds for agents and no other kind. The baked
        # configuration names the configuration file of ch-microvm
        # and carries the MCP server of each kind for agents. The
        # home-manager configuration without kinds for agents gets
        # no plugin, and the command of ch-microvm stays installed.
        # The home-manager configuration without kinds gets none of
        # it. A kind outside `ch-microvm.kinds`, and a kind that
        # serves MCP on no port, fail an assertion. The full
        # home-manager configuration gets the sandbox module
        # `microvm-probe`, which grants exactly the share
        # directories that `ch-microvm.instances` lists for the
        # instances of `probe`, and no sandbox module for `quiet`,
        # which has no shares, or for `hidden`, which agents may not
        # use.
        microvm-home-manager-module =
          let
            stateRoot = "/home/tester/.local/state/ch-microvm";
            probeShareDirs = [
              "${stateRoot}/probe-1/in"
              "${stateRoot}/probe-1/out"
              "${stateRoot}/probe-2/in"
              "${stateRoot}/probe-2/out"
            ];
            sandboxModulesOf = configuration: configuration.ch-ai-workbench.agent-sandbox.modules;
          in
          assert builtins.attrNames (sandboxModulesOf microvmFullConfiguration) == [ "microvm-probe" ];
          assert (sandboxModulesOf microvmFullConfiguration).microvm-probe.allowWrite == probeShareDirs;
          assert (sandboxModulesOf microvmFullConfiguration).microvm-probe.extraAllowRead == probeShareDirs;
          assert sandboxModulesOf microvmHiddenConfiguration == { };
          assert sandboxModulesOf microvmBareConfiguration == { };
          assert microvmFullConfiguration.ch-ai-workbench.claude-code.skills ? microvm;
          assert
            microvmCodexConfiguration.ch-ai-workbench.codex.mcpServers.microvm.command
            == lib.getExe microvmCodexConfiguration.ch-ai-workbench.microvm.package;
          assert (sandboxModulesOf microvmCodexConfiguration).microvm-probe.allowWrite == probeShareDirs;
          assert builtins.all (entry: entry.assertion) microvmCodexConfiguration.assertions;
          assert !(microvmHiddenConfiguration.ch-ai-workbench.claude-code.skills ? microvm);
          assert builtins.elem microvmHiddenConfiguration.ch-microvm.package
            microvmHiddenConfiguration.home.packages;
          assert !(microvmBareConfiguration.ch-ai-workbench.claude-code.skills ? microvm);
          assert
            !(builtins.elem microvmBareConfiguration.ch-microvm.package microvmBareConfiguration.home.packages);
          # The control: a kind of ch-microvm with a port for its MCP
          # server evaluates.
          assert !microvmRefused { probe.mcp.description = "Nothing."; };
          assert microvmRefused { quiet.mcp.description = "Nothing."; };
          assert microvmRefused { extra.agents = true; };
          pkgs.runCommand "microvm-home-manager-module"
            {
              nativeBuildInputs = [ pkgs.jq ];
              files = microvmFullConfiguration.home-files;
              command = lib.getExe microvmFullConfiguration.ch-ai-workbench.microvm.package;
              instancesConfig = microvmFullConfiguration.ch-microvm.configFile;
            }
            ''
              # The plugin declares the MCP server `microvm` and no
              # other.
              manifest=$files/.claude/skills/microvm/.claude-plugin/plugin.json
              jq -e '.name == "microvm"' "$manifest"
              jq -e --arg c "$command" '.mcpServers == {microvm: {command: $c}}' "$manifest"

              # The configuration the server reads names the
              # configuration file of ch-microvm and carries the
              # kinds for agents.
              config=$(grep -ao '${builtins.storeDir}/[a-z0-9]*-microvm-mcp\.json' "$command" | head -n 1)
              jq -e --arg i "$instancesConfig" '. == {
                instances: $i,
                kinds: {probe: {mcp: {description: "Probes binaries."}}, quiet: {mcp: null}}
              }' "$config"

              # The MCP server over stdio offers the kinds for agents
              # and refuses `hidden`. Its input stays open until the
              # four answers are out, since it stops at the end of
              # its input. No systemd runs here, so the unit state is
              # unknown.
              touch mcp.jsonl
              {
                echo '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}'
                echo '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
                echo '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"microvm_up","arguments":{"kind":"hidden"}}}'
                echo '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"microvm_status","arguments":{"all":true}}}'
                for _ in $(seq 600); do
                  [ "$(wc -l < mcp.jsonl)" -ge 4 ] && break
                  sleep 0.1
                done
              } | "$command" > mcp.jsonl 2> mcp.err
              jq -s -e 'map(.id) | sort == [1, 2, 3, 4]' mcp.jsonl
              jq -s -e 'map(select(.id == 1))[0].result.serverInfo.name == "microvm"' mcp.jsonl
              jq -s -e 'map(select(.id == 2))[0].result.tools | map(.name) == ["microvm_up", "microvm_down", "microvm_status", "microvm_guest_tools", "microvm_guest_call"]' mcp.jsonl
              jq -s -e 'map(select(.id == 2))[0].result.tools[0].inputSchema.properties.kind.enum == ["probe", "quiet"]' mcp.jsonl
              jq -s -e 'map(select(.id == 2))[0].result.tools[1].inputSchema.properties.instance.enum == ["probe-1", "probe-2", "quiet-1"]' mcp.jsonl
              jq -s -e 'map(select(.id == 3))[0].result | .isError and (.content[0].text | test("unknown kind .hidden."))' mcp.jsonl
              jq -s -e 'map(select(.id == 4))[0].result.content[0].text | test("probe-1  kind probe  directory [^ ]*/ch-microvm/probe-1  free  unknown") and (test("hidden") | not)' mcp.jsonl
              grep -qx 'the caller holds no instances' mcp.err
              touch $out
            '';

        # The CLI composing the parts the home-manager module
        # builds, end to end: the registry, the parts and the profile
        # come from the files of a real home-manager configuration,
        # and activation merges the profile into a settings file
        # Claude Code already wrote.
        agent-sandbox-compose =
          assert builtins.all
            (rule: builtins.elem rule sandboxConfiguration.ch-ai-workbench.claude-code.permissions.deny)
            [
              "Edit(//home/tester/.claude/settings.json)"
              "Edit(//home/tester/.config/agent-sandbox/**)"
              "Edit(//home/tester/.local/state/agent-sandbox/**)"
            ];
          pkgs.runCommand "agent-sandbox-compose"
            {
              nativeBuildInputs = [
                self.packages.${system}.agent-sandbox
                self.packages.${system}.trusted-exec
                pkgs.git
                pkgs.jq
                pkgs.python3
              ];
            }
            ''
              test "$TMPDIR" = /build
              export HOME=/build/home
              mkdir -p "$HOME/.config"
              export AGENT_SANDBOX_CONFIG=${sandboxHomeFiles}/.config/agent-sandbox

              agent-sandbox list | tee list.txt
              grep -qx 'agent' list.txt
              grep -qx 'github (requires git)' list.txt
              grep -qx 'nix' list.txt
              grep -qx 'search (for probe): a searcher' list.txt
              grep -qx 'internet (for wide)' list.txt

              # The profile: every module but those only agents add,
              # the job scratch writable and the guards read-only.
              profile=$AGENT_SANDBOX_CONFIG/profile.json
              agent-sandbox profile | jq -S . > composed.json
              jq -S . "$profile" | diff - composed.json
              jq -e '.sandbox.failIfUnavailable and (.sandbox.allowUnsandboxedCommands | not)' "$profile"
              jq -e '.sandbox.filesystem | has("denyRead") or has("allowRead") | not' "$profile"
              jq -e '.sandbox.filesystem.allowWrite == ["/home/tester/.cache/nix", "/home/tester/.cache/agent-sandbox/jobs"]' "$profile"
              jq -e '.sandbox.filesystem.denyWrite == ["/home/tester/.claude/settings.json", "/home/tester/.config/agent-sandbox", "/home/tester/.local/state/agent-sandbox"]' "$profile"
              jq -e '.env | has("PATH") or has("AGENT_SANDBOX_ROOT") | not' "$profile"
              jq -e '.sandbox.network.allowedDomains | sort == ["*.anthropic.com", "*.githubusercontent.com", "github.com"]' "$profile"
              sock=/home/tester/.local/state/agent-sandbox/trusted/greet.sock
              jq -e --arg s "$sock" '.sandbox.network.allowUnixSockets | sort == ([$s, "/nix/var/nix/daemon-socket/socket", "/run/agent.sock", "/run/nscd/socket", "/run/systemd/userdb/io.systemd.Multiplexer"] | sort)' "$profile"
              jq -e '.sandbox.network.allowAllUnixSockets' "$profile"
              jq -e --arg s "$sock" '.env.AGENT_SANDBOX_UNIX_SOCKETS | split("\n") | index($s)' "$profile"
              devices=$(jq -r .env.AGENT_SANDBOX_DEVICES "$profile")
              test "$devices" = "$(printf '%s\n' '/dev/zer*' /dev/stdin /dev/shm /dev/agent-sandbox-absent)"
              shell=$(jq -r .env.SHELL "$profile")
              case "$shell" in *agent-sandbox-socket-shell/bin/bash) ;; *) echo "SHELL is $shell"; exit 1 ;; esac

              # Activation merges the profile into the settings Claude
              # Code wrote, keeps their other keys, and migrates once.
              mkdir -p "$HOME/.claude"
              ln -s "$AGENT_SANDBOX_CONFIG" "$HOME/.config/agent-sandbox"
              echo '{"theme": "dark", "env": {"MINE": "1"}}' > "$HOME/.claude/settings.json"
              run() { "$@"; }
              warnEcho() { echo "$@" >&2; exit 1; }
              ${sandboxActivation}
              settings=$HOME/.claude/settings.json
              jq -e '.theme == "dark" and .env.MINE == "1"' "$settings"
              jq -e --slurpfile p "$profile" '.sandbox == $p[0].sandbox' "$settings"
              jq -e --slurpfile p "$profile" '.env.SHELL == $p[0].env.SHELL' "$settings"
              test -e "$HOME/.local/state/agent-sandbox/migrated"
              test -d "$HOME/.cache/agent-sandbox/jobs"

              # The profile holds the CLI, the sandbox tools and the
              # wrappers, which take priority over the real tools.
              for cmd in agent-sandbox socat rg which; do
                test -x "${sandboxProfile}/$cmd"
              done
              for cmd in ssh gh bwrap; do
                case "$(readlink -f "${sandboxProfile}/$cmd")" in
                  *-openssh-*|*-gh-*|*-bubblewrap-*) echo "the profile's $cmd is not the wrapper"; exit 1 ;;
                esac
              done
              # Inside a sandbox the ssh wrapper reads the owned copy.
              ssh_wrapper=$(readlink -f "${sandboxProfile}/ssh")
              grep -qF /home/tester/.local/state/agent-sandbox/creds/ssh_config "$ssh_wrapper"

              # The socket shell refuses an empty allowlist inside a
              # sandbox and runs commands plainly outside one.
              if SANDBOX_RUNTIME=1 ${pkgs.coreutils}/bin/env -u AGENT_SANDBOX_UNIX_SOCKETS "$shell" -c true; then
                echo "the socket shell ran without an allowlist"; exit 1
              fi
              test "$("$shell" -c 'echo outside')" = outside

              # A whole agent runs under srt with the profile and the
              # module of the agent (the searcher), write access to the
              # checkout it starts in, and the guards. Started outside
              # a checkout, the directory it starts in is writable; it
              # never starts in /.
              export XDG_RUNTIME_DIR="$TMPDIR/run" SRT_PROBE="$TMPDIR/probe"
              mkdir -p "$SRT_PROBE"
              git init -q repo
              mkdir repo/sub
              agent-sandbox run -C repo/sub probe -- /bin/agent work < /dev/null
              grep -q -- " '/bin/agent' '--inside' 'work'$" "$SRT_PROBE/command"
              test "$(cat "$SRT_PROBE/env")" = set
              test "$(cat "$SRT_PROBE/ask")" = none
              srt_settings="$SRT_PROBE/settings.json"
              jq -e '.filesystem.denyRead == []' "$srt_settings"
              jq -e '.filesystem.allowWrite | index("/build/search-index")' "$srt_settings"
              jq -e --arg r "$PWD/repo" '.filesystem.allowWrite[0] == $r' "$srt_settings"
              jq -e '.filesystem.denyWrite | index("/home/tester/.local/state/agent-sandbox")' "$srt_settings"
              jq -e '.network.allowedDomains | sort == ["*.anthropic.com", "*.githubusercontent.com", "github.com"]' "$srt_settings"
              jq -e '.network.allowUnixSockets | index("/run/agent.sock")' "$srt_settings"
              jq -e '.bwrapPath | endswith("/bin/bwrap")' "$srt_settings"
              mkdir plain
              agent-sandbox run -C plain probe -- /bin/agent < /dev/null
              jq -e --arg r "$PWD/plain" '.filesystem.allowWrite[0] == $r' "$srt_settings"
              if agent-sandbox run -C / probe -- /bin/agent < /dev/null; then
                echo "an agent started in / ran"; exit 1
              fi

              # sandbox-runtime refuses "*" among the allowed domains,
              # so the launcher takes it out and allows every other
              # host through the ask callback.
              agent-sandbox run -C repo wide -- /bin/agent work < /dev/null
              jq -e '.network.allowedDomains | sort == ["*.anthropic.com", "*.githubusercontent.com", "github.com"]' "$srt_settings"
              test "$(cat "$SRT_PROBE/ask")" = allow

              # What the profile allows, module by module, read from
              # the parts the module builds, and the shared services.
              agent-sandbox show | tee show.txt
              grep -qx 'Network domains reachable: \*.githubusercontent.com' show.txt
              grep -qx 'Requires: git' show.txt
              grep -qx 'Added only for agent runs: internet (wide), search (probe)' show.txt
              grep -qx 'Shared services: none' show.txt
              agent-sandbox show devices \
                | grep -qx 'Device nodes openable: /dev/zer\*, /dev/stdin, /dev/shm, /dev/agent-sandbox-absent'

              # The bwrap wrapper of the profile applying the device
              # list. A bwrap that prints its arguments stands in for
              # the real one after the wrapper on PATH.
              wrapper=$(readlink -f "${sandboxProfile}/bwrap")
              mkdir recorder
              printf '#!${pkgs.bash}/bin/sh\nprintf "%%s\\n" "$@"\n' > recorder/bwrap
              chmod +x recorder/bwrap
              wrap() {
                AGENT_SANDBOX_DEVICES=$1 PATH="''${wrapper%/*}:$PWD/recorder" "$wrapper" "''${@:2}" < /dev/null
              }
              wrap "$devices" --ro-bind / / --dev /dev --unshare-pid -- sh -c 'echo --dev /dev' \
                > argv.txt 2> wrapper.err
              printf '%s\n' --ro-bind / / --dev /dev \
                --dev-bind-try /dev/zero /dev/zero --dev-bind-try /dev/null /dev/null \
                --unshare-pid -- sh -c 'echo --dev /dev' > want.txt
              diff want.txt argv.txt
              grep -q '/dev/shm .*is not a device node' wrapper.err
              if grep -q agent-sandbox-absent wrapper.err; then
                echo "the wrapper warned about a path that does not exist"; exit 1
              fi
              test "$(wrap "$devices" --version)" = --version
              test "$(wrap "" --dev /dev true)" = "$(printf '%s\n' --dev /dev true)"
              # Without the device list variable, outside a sandbox of
              # the profile, the wrapper passes every call through
              # unchanged.
              test "$(PATH="''${wrapper%/*}:$PWD/recorder" "$wrapper" --dev /dev true < /dev/null)" \
                = "$(printf '%s\n' --dev /dev true)"
              if wrap /etc/passwd --dev /dev true; then
                echo "the wrapper bound a path outside /dev"; exit 1
              fi

              # The agent tools over stdio against the same registry.
              {
                echo '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{}}}'
                echo '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list-modules","arguments":{}}}'
                echo '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"describe-module","arguments":{"module":"search"}}}'
              } | agent-sandbox mcp > mcp.jsonl
              jq -s -e 'map(.id) == [1, 2, 3]' mcp.jsonl
              jq -s -e '.[1].result.content[0].text | fromjson | .modules | map({(.name): .profile}) | add
                == {agent: true, devices: true, forge: true, git: true, github: true, internet: false, nix: true, search: false}' mcp.jsonl
              jq -s -e '.[2].result.content[0].text | fromjson | .allowWrite == ["/build/search-index"] and .agents == ["probe"]' mcp.jsonl

              # The plugin starts that server.
              manifest=${self.packages.${system}.agent-sandbox-plugin}/.claude-plugin/plugin.json
              test -x "$(jq -r .mcpServers.sandbox.command "$manifest")"
              test ! -e ${self.packages.${system}.agent-sandbox-plugin}/skills

              # migrate takes a checkout's sandbox files out of it and
              # keeps the keys Claude Code wrote.
              git init -q old
              mkdir -p old/.agent-sandbox old/.claude
              applied='{"sandbox": {"enabled": true}, "env": {"AGENT_SANDBOX_ROOT": "/x"}}'
              jq -n --argjson a "$applied" '{modules: ["git"], applied: $a}' > old/.agent-sandbox/binding.json
              jq -n --argjson a "$applied" '$a + {permissions: {allow: ["Bash(ls)"]}}' > old/.claude/settings.local.json
              agent-sandbox migrate "$PWD/old"
              jq -e '. == {permissions: {allow: ["Bash(ls)"]}}' old/.claude/settings.local.json
              test ! -e old/.agent-sandbox

              # A trusted executable: its socket and per-connection
              # service, the stub dialling the declared socket, and the
              # service command of the unit serving a call.
              units=${sandboxHomeFiles}/.config/systemd/user
              grep -qx "ListenStream=$sock" "$units/agent-sandbox-trusted-greet.socket"
              grep -qx 'Accept=true' "$units/agent-sandbox-trusted-greet.socket"
              grep -qx 'SocketMode=0600' "$units/agent-sandbox-trusted-greet.socket"
              grep -qx 'StandardInput=socket' "$units/agent-sandbox-trusted-greet@.service"
              grep -qx 'NoNewPrivileges=true' "$units/agent-sandbox-trusted-greet@.service"
              grep -qx 'PrivateTmp=true' "$units/agent-sandbox-trusted-greet@.service"
              test ! -e "$units/agent-sandbox-expire.timer"
              exec_start=$(sed -n 's/^ExecStart=//p' "$units/agent-sandbox-trusted-greet@.service")
              stub=${sandboxProfile}/greet
              rc=0
              "$stub" 2> stub.err || rc=$?
              test "$rc" = 255
              grep -qF "$sock" stub.err
              agent-sandbox show forge | grep -q '^Trusted executable greet: runs ${pkgs.bash}/bin/sh '

              python3 - "$TMPDIR/greet.sock" "$exec_start" <<'EOF' &
              import shlex, socket, subprocess, sys
              argv = [w.replace("$$", "$").replace("%%", "%") for w in shlex.split(sys.argv[2])]
              s = socket.socket(socket.AF_UNIX)
              s.bind(sys.argv[1])
              s.listen()
              c, _ = s.accept()
              subprocess.run(argv, stdin=c.fileno())
              EOF
              while [ ! -S "$TMPDIR/greet.sock" ]; do sleep 0.1; done
              greeting=$(GREETING=hello trusted-exec call --name greet --socket "$TMPDIR/greet.sock" --pass-env GREETING -- world)
              test "$greeting" = "hello world"
              wait
              touch $out
            '';

        # Evaluating the two modules together is itself the check
        # that this layer composes with the editor: the bundles
        # merge into one init, the packages build against one Emacs
        # package set, and the whole activation resolves.
        home-manager-module = workbenchConfiguration.activationPackage;

        # The Emacs integration of each agent is switched
        # separately:
        # OpenCode gets the MCP server, the consent plugin, its
        # agent-shell command and its queue command, and Codex,
        # switched off, gets none of them.
        emacs-integration-selective =
          let
            selective = selectiveConfiguration.config;
            bundles = lib.genAttrs [ "agent-shell" "claude-queue" ] (name: {
              init = bundleInitOf selectiveConfiguration name;
            });
          in
          assert selective.ch-ai-workbench.opencode.mcpServers ? emacs;
          assert selective.ch-ai-workbench.opencode.plugins ? workbench-consent;
          assert lib.hasInfix "agent-shell-opencode-acp-command" bundles.agent-shell.init;
          assert lib.hasInfix "claude-queue-opencode-program" bundles.claude-queue.init;
          assert !(selective.ch-ai-workbench.codex.mcpServers ? emacs);
          assert selective.ch-ai-workbench.codex.hooks == { };
          assert !(lib.hasInfix "agent-shell-openai-codex-acp-command" bundles.agent-shell.init);
          assert !(lib.hasInfix "claude-queue-codex" bundles.claude-queue.init);
          # Without Claude Code, plain dispatch goes to OpenCode.
          assert lib.hasInfix "(setq claude-queue-default-agent 'opencode)" bundles.claude-queue.init;
          selectiveConfiguration.activationPackage;

        # The codex command of the full home-manager configuration
        # declares the MCP server `emacs`, which runs the bridge from
        # the home-manager profile. The home-manager configuration
        # that selects the codex module alone installs the package
        # unwrapped.
        # The declared configuration of the agents, as each agent
        # reads it. The activation entries of the full home-manager
        # configuration merge
        # into files an agent and a person already wrote, which keep
        # what they hold; Codex and OpenCode then report the MCP
        # server `emacs` that emacs-integration declares for them,
        # and agent-shell starts each agent by store path.
        codex-profile-catalog =
          pkgs.runCommand "codex-profile-catalog"
            {
              nativeBuildInputs = [ pkgs.python3 ];
              codex = lib.getExe agentsConfiguration.config.ch-ai-workbench.codex.package;
            }
            ''
              export HOME="$TMPDIR/home"
              mkdir -p "$HOME"
              python3 ${self}/tests/agent-sandbox/profile-catalog.py "$codex"
              touch "$out"
            '';

        agent-config-home-manager =
          assert
            workbenchConfiguration.config.ch-ai-workbench.codex.mcpServers.emacs.envVars
            == [ "XDG_RUNTIME_DIR" ];
          assert
            workbenchConfiguration.config.ch-ai-workbench.opencode.mcpServers.emacs.envVars == [
              "SANDBOX_RUNTIME"
              "AGENT_SANDBOX_EMACS_MCP"
            ];
          assert lib.hasInfix "agent-shell-anthropic-claude-acp-command" agentShellInit;
          assert lib.hasInfix "agent-shell-openai-codex-acp-command" agentShellInit;
          assert lib.hasInfix ''/bin/opencode" "acp"'' agentShellInit;
          pkgs.runCommand "agent-config-home-manager"
            {
              nativeBuildInputs = [
                pkgs.jq
                pkgs.socat
              ];
              bridge = "${workbenchConfiguration.config.home.path}/bin/emacs-mcp-stdio";
              # The agents themselves, without the agent-sandbox launcher
              # their commands go through, reading the configuration as
              # the commands hand it to them.
              codex = lib.getExe workbenchConfiguration.config.ch-ai-workbench.codex.package;
              opencode = lib.getExe workbenchConfiguration.config.ch-ai-workbench.opencode.package;
              opencodeLayer = workbenchConfiguration.config.programs.opencode.package.workbenchLayer;
            }
            ''
              export HOME="$TMPDIR/home"
              export XDG_CONFIG_HOME="$HOME/.config" XDG_DATA_HOME="$HOME/.local/share"
              export XDG_STATE_HOME="$HOME/.local/state" XDG_CACHE_HOME="$HOME/.cache"
              mkdir -p "$HOME/.codex" "$HOME/.claude" "$HOME/work"
              printf '# chosen with /model\nmodel = "o3"\n\n[projects."/home/tester/work"]\ntrust_level = "trusted"\n' \
                > "$HOME/.codex/config.toml"
              echo '{"numStartups": 3, "mcpServers": {"added": {"type": "stdio", "command": "x"}}}' \
                > "$HOME/.claude.json"
              echo '{"theme": "dark"}' > "$HOME/.claude/settings.json"

              run() { "$@"; }
              ${agentConfigActivation}

              grep -q '^# chosen with /model$' "$HOME/.codex/config.toml"
              grep -q '^trust_level = "trusted"$' "$HOME/.codex/config.toml"
              ${lib.getExe pkgs.python3} -c '
              import pathlib, os, tomllib
              settings = tomllib.loads(pathlib.Path(os.environ["HOME"], ".codex/config.toml").read_text())
              assert "agent-sandbox" not in settings.get("permissions", {})
              assert "default_permissions" not in settings
              '
              CODEX_HOME="$HOME/.codex" "$codex" mcp get emacs --json \
                | jq -e '.transport.command == "/home/tester/.nix-profile/bin/emacs-mcp-stdio"'

              jq -e '.numStartups == 3 and .mcpServers.added.command == "x"
                and .mcpServers.emacs == {type: "stdio", command: "/home/tester/.nix-profile/bin/emacs-mcp-stdio"}' \
                "$HOME/.claude.json"
              jq -e '.theme == "dark" and .env.WORKBENCH_CHECK == "1"' "$HOME/.claude/settings.json"
              # The agent-sandbox profile joins the declared settings.
              jq -e '.sandbox.failIfUnavailable and (.env.AGENT_SANDBOX_DEVICES | type == "string")' "$HOME/.claude/settings.json"

              # Inside an agent-sandbox run, the Emacs MCP bridge only
              # relays its stdio to the socket of the run. An echo
              # listener stands in for the run.
              socat "UNIX-LISTEN:$TMPDIR/emacs-mcp.sock,fork" EXEC:cat &
              for _ in $(seq 50); do [ -S "$TMPDIR/emacs-mcp.sock" ] && break; sleep 0.1; done
              test "$(echo relayed | SANDBOX_RUNTIME=1 AGENT_SANDBOX_EMACS_MCP="$TMPDIR/emacs-mcp.sock" "$bridge")" = relayed
              kill %1

              # OpenCode 1 prints the resolved configuration; OpenCode
              # 2 lists the documents it loaded, each in a different
              # shape (the model as provider and model, the servers
              # under `mcp.servers`).
              cd "$HOME/work"
              OPENCODE_CONFIG=$opencodeLayer timeout 120 "$opencode" debug config > opencode.json
              jq -e '
                (if type == "array" then map(select(.type == "document")) | .[0].info else . end) as $c
                | ($c.mcp.servers // $c.mcp).emacs.command == ["/home/tester/.nix-profile/bin/emacs-mcp-stdio"]
                  and ($c.model == "baseten/zai-org/GLM-5.3"
                       or $c.model == {providerID: "baseten", model: "zai-org/GLM-5.3"})' opencode.json
              touch $out
            '';

        # Codex and OpenCode, run by the commands their modules
        # install inside the profile (OpenCode under the real srt), and
        # Claude Code with the profile in its settings, against the mock
        # model API.
        # The mock answers with a call to the MCP tool `mark`, which
        # the stand-in Emacs bridge serves from outside the sandbox:
        # the call reaches it through the socket of the run, and the
        # bridge runs in the checkout root. A write outside the
        # checkout fails inside the sandbox.
        agent-sandbox-agents =
          pkgs.runCommand "agent-sandbox-agents"
            {
              nativeBuildInputs = [
                self.packages.${system}.agent-sandbox
                pkgs.git
                pkgs.jq
                pkgs.python3
                pkgs.socat
              ];
              codex = lib.getExe agentsConfiguration.config.programs.codex.package;
              opencode = lib.getExe agentsConfiguration.config.programs.opencode.package;
              opencode2 = lib.getExe agentsConfiguration2.config.programs.opencode.package;
              opencodePlugin = agentsConfiguration.config.ch-ai-workbench.opencode.plugins.workbench-consent;
              opencodePlugin2 = agentsConfiguration2.config.ch-ai-workbench.opencode.plugins.workbench-consent;
              agentBus = lib.getExe agentsConfiguration.config.ch-ai-workbench.agent-bus.package;
              agentBusSocket = agentsConfiguration.config.ch-ai-workbench.agent-bus.socket;
              socketActivate = "${pkgs.systemd}/bin/systemd-socket-activate";
              agentBusUnits = "${agentsConfiguration.config.home-files}/.config/systemd/user";
              claude = lib.getExe llmAgents.claude-code;
              landlockShim = lib.getExe self.packages.${system}.landlock-shim;
              codexSettings = agentsConfiguration.config.home.activation.codexSettings.data;
              # The opencode module writes the plugin lock file for
              # OpenCode 1 only; OpenCode 2 starts without it.
              opencodePluginDependencies =
                agentsConfiguration.config.home.activation.opencodePluginDependencies.data or "";
              agentSandboxConfig = "${agentsConfiguration.config.home-files}/.config/agent-sandbox";
              # The profile of the configuration, first on PATH as on
              # a host: sandboxed commands run with the PATH of the
              # agent that starts them.
              profile = "${agentsConfiguration.config.home.path}/bin";
            }
            ''
              # Codex's native backend runs its commands under
              # landlock-shim with a closed socket fallback, and the
              # shim refuses to run below Landlock ABI 9 (RESOLVE_UNIX,
              # Linux 7.1). On such a build host the check records
              # the skip in its log and its output, and passes.
              abi=$(${lib.getExe self.packages.${system}.landlock-shim} --abi)
              if [ "$abi" -lt 9 ]; then
                echo "agent-sandbox-agents: skipped, the build host's kernel offers Landlock ABI $abi; the socket allowlist needs ABI 9 (Linux 7.1)" | tee $out
                exit 0
              fi
              echo "agent-sandbox-agents: running at Landlock ABI $abi"

              test "$TMPDIR" = /build
              export PATH="$profile:$PATH"
              export HOME=/build/home XDG_RUNTIME_DIR=/build/run
              export XDG_CONFIG_HOME=$HOME/.config XDG_DATA_HOME=$HOME/.local/share
              export XDG_STATE_HOME=$HOME/.local/state XDG_CACHE_HOME=$HOME/.cache
              mkdir -p "$HOME/.config" "$XDG_RUNTIME_DIR" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
              mkdir -p "$XDG_STATE_HOME/agent-sandbox/trusted"
              socat UNIX-LISTEN:"$XDG_STATE_HOME/agent-sandbox/trusted/github-auth-token.sock",fork \
                EXEC:'${
                  lib.getExe self.packages.${system}.trusted-exec
                } serve --cwd / -- ${agentsConfiguration.config.ch-ai-workbench.agent-sandbox.trustedExecutables.github-auth-token.program}' &
              for _ in $(seq 50); do
                test -S "$XDG_STATE_HOME/agent-sandbox/trusted/github-auth-token.sock" && break
                sleep 0.1
              done
              # The agent-bus daemon, outside every sandbox, on the
              # socket the agent-bus module names, handed over the way
              # the home-manager service's systemd socket hands it over.
              test "$agentBusSocket" = "$XDG_STATE_HOME/agent-bus/socket"
              grep -qx "ListenStream=$agentBusSocket" "$agentBusUnits/agent-bus.socket"
              grep -q "^ExecStart=.*--socket $agentBusSocket daemon" "$agentBusUnits/agent-bus.service"
              mkdir -p "$XDG_STATE_HOME/agent-bus"
              "$socketActivate" -l "$agentBusSocket" "$agentBus" daemon --db "$XDG_STATE_HOME/agent-bus/bus.sqlite" &
              for _ in $(seq 50); do
                test -S "$agentBusSocket" && break
                sleep 0.1
              done
              "$agentBus" --socket "$agentBusSocket" register --harness codex --session probe --label probe-session
              cp -r "$agentSandboxConfig" "$HOME/.config/agent-sandbox"
              # Claude Code reads the profile from its user settings,
              # where activation merges it.
              mkdir -p "$HOME/.claude"
              cp "$agentSandboxConfig/profile.json" "$HOME/.claude/settings.json"
              run() { "$@"; }
              eval "$codexSettings"
              # The fake MCP writes a test marker outside the
              # checkout. Authorize that test tool explicitly;
              # native command permissions do not authorize MCP.
              cat >> "$HOME/.codex/config.toml" <<'EOF'
              [mcp_servers.emacs.tools.mark]
              approval_mode = "approve"
              EOF
              if [ -n "$opencodePluginDependencies" ]; then
                eval "$opencodePluginDependencies"
                test -d "$XDG_CONFIG_HOME/opencode/node_modules"
              fi

              python3 ${self}/tests/agent-sandbox/mock-inference.py 127.0.0.2 ${toString mockPort} "$TMPDIR/requests.jsonl" &
              for _ in $(seq 50); do
                python3 -c 'import socket; socket.create_connection(("127.0.0.2", ${toString mockPort}), 1)' 2>/dev/null && break
                sleep 0.2
              done

              git init -q repo
              cd repo
              root=$PWD
              export MOCK_API_KEY=mock FAKE_MCP_MARKS="$TMPDIR/marks" OPENCODE_DISABLE_MODELS_FETCH=1

              git init -q ../child-source
              git -C ../child-source -c user.name=Test -c user.email=test@example.invalid commit --allow-empty -qm initial
              git -c protocol.file.allow=always submodule add -q ../child-source child
              mkdir -p .agents .codex .aws
              touch .agents/guard-probe .codex/guard-probe .aws/guard-probe

              python3 -c 'import socket,time; s=socket.socket(socket.AF_UNIX); s.bind("/build/home/forbidden.sock"); s.listen(); time.sleep(600)' &
              for _ in $(seq 50); do
                test -S /build/home/forbidden.sock && break
                sleep 0.1
              done
              touch /tmp/agent-sandbox-host-temp-marker
              cp ${self}/tests/agent-sandbox/native-probe.py native-probe.py
              timeout 60 "$codex" exec --skip-git-repo-check 'SHELL-PROBE:native-probe.py' < /dev/null
              test -e native-probe-passed
              cp "$HOME/.codex/config.toml" "$TMPDIR/profile-before.toml"
              cp ${self}/tests/agent-sandbox/native-denied-network.py native-denied-network.py
              timeout 60 "$codex" exec --skip-git-repo-check 'SHELL-PROBE:native-denied-network.py' < /dev/null
              test ! -e native-network-escaped
              cmp "$HOME/.codex/config.toml" "$TMPDIR/profile-before.toml"
              grep -q 'Network access to.*127.0.0.3.*was blocked' "$TMPDIR/requests.jsonl"

              # The agent bus from inside each sandbox: the profile has
              # the agent-bus module, so Codex, OpenCode and Claude Code
              # reach the daemon through the CLI and the MCP server. A
              # socket no module lists is refused by each of them.
              probes=$TMPDIR/probes
              git init -q "$probes"
              echo "$agentBus" > "$probes/agent-bus-path"
              echo "$landlockShim" > "$probes/landlock-path"
              cp ${self}/tests/agent-sandbox/agent-bus-probe.py ${self}/tests/agent-sandbox/socket-denied-probe.py "$probes/"
              (
                cd "$probes"
                timeout 60 "$codex" exec --skip-git-repo-check 'SHELL-PROBE:agent-bus-probe.py' < /dev/null
                test -e agent-bus-probe-passed
                agent-sandbox run opencode -- "$agentBus" ls < /dev/null > "$TMPDIR/opencode-bus.out"
                grep -q probe-session "$TMPDIR/opencode-bus.out"
                timeout 60 "$codex" exec --skip-git-repo-check 'SHELL-PROBE:socket-denied-probe.py' < /dev/null
                test -e socket-denied-passed
                rm socket-denied-passed
                agent-sandbox run opencode -- python3 socket-denied-probe.py < /dev/null
                test -e socket-denied-passed
              )
              # The same probes from real Claude Code, whose Bash tool
              # runs each command in the sandbox of the profile in its
              # user settings, through the socket shell. The mock
              # answers its Messages API.
              claude_probe() (
                cd "$probes"
                rm -f "$2"
                ANTHROPIC_BASE_URL=http://127.0.0.2:${toString mockPort} ANTHROPIC_API_KEY=mock \
                  CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1 \
                  timeout 120 "$claude" -p --model mock-model "SHELL-PROBE:$1" < /dev/null > "$TMPDIR/claude-probe.out" 2>&1 \
                  || { cat "$TMPDIR/claude-probe.out"; exit 1; }
                test -e "$2" || {
                  cat "$TMPDIR/claude-probe.out"
                  jq -c 'select(.path | test("/messages")) | {path, model: .body.model,
                    tools: [.body.tools[]?.name], probe: (.body.messages | tostring | contains("SHELL-PROBE")),
                    results: [.body.messages[]?.content | arrays | .[] | select(.type == "tool_result") | .content]}' \
                    "$TMPDIR/requests.jsonl"
                  exit 1
                }
              )
              claude_probe agent-bus-probe.py agent-bus-probe-passed
              claude_probe socket-denied-probe.py socket-denied-passed
              echo "agent-bus probes passed under Claude Code's sandbox"
              # A Bash command under the socket shell reaches an allowed
              # host through srt's proxy relay.
              cp ${self}/tests/agent-sandbox/claude-network-probe.py "$probes/"
              claude_probe claude-network-probe.py claude-network-passed

              # The github module names a global git config that makes gh
              # the credential helper for github.com: git asks gh, here
              # a stand-in ahead of the profile's gh that answers with a
              # fixed token.
              gitconfig=$(jq -r .env.GIT_CONFIG_GLOBAL "$HOME/.claude/settings.json")
              test -f "$gitconfig"
              mkdir -p "$TMPDIR/fake-gh"
              cat > "$TMPDIR/fake-gh/gh" <<'GH'
              #!${pkgs.runtimeShell}
              if [ "$*" = "auth git-credential get" ]; then
                printf 'username=x-access-token\npassword=probe-token\n'
              fi
              GH
              chmod +x "$TMPDIR/fake-gh/gh"
              creds=$(printf 'protocol=https\nhost=github.com\n\n' \
                | env PATH="$TMPDIR/fake-gh:$PATH" GIT_CONFIG_GLOBAL="$gitconfig" GIT_TERMINAL_PROMPT=0 \
                  git credential fill)
              grep -qx 'password=probe-token' <<<"$creds" || { echo "git did not ask gh: $creds"; exit 1; }
              # The same config sends SSH remote URLs on github.com over
              # HTTPS.
              for sshUrl in git@github.com:owner/repo.git ssh://git@github.com/owner/repo.git; do
                url=$(GIT_CONFIG_GLOBAL="$gitconfig" git ls-remote --get-url "$sshUrl")
                [ "$url" = https://github.com/owner/repo.git ] || { echo "git kept $sshUrl as $url"; exit 1; }
              done

              git worktree add -qb native-linked ../linked HEAD
              cp ${self}/tests/agent-sandbox/native-worktree-probe.py ../linked/native-worktree-probe.py
              (
                cd ../linked
                timeout 60 "$codex" exec --skip-git-repo-check 'SHELL-PROBE:native-worktree-probe.py' < /dev/null
                test -e native-worktree-passed
              )
              mkdir -p ../linked/.scratch/nested-probe
              cp ${self}/tests/agent-sandbox/native-worktree-nested-probe.py ../linked/.scratch/nested-probe/
              (
                cd ../linked/.scratch/nested-probe
                timeout 60 "$codex" exec --skip-git-repo-check 'SHELL-PROBE:native-worktree-nested-probe.py' < /dev/null
                test -e nested-passed
              )

              # Inside, the checkout is writable and the
              # home directory is not.
              agent-sandbox run opencode -- ${pkgs.bash}/bin/sh -c 'touch inside' < /dev/null
              test -e inside
              if agent-sandbox run opencode -- ${pkgs.bash}/bin/sh -c 'touch /build/home/outside' < /dev/null; then
                echo "a sandboxed command wrote outside the checkout"; exit 1
              fi
              test ! -e /build/home/outside

              timeout 300 "$codex" exec --skip-git-repo-check 'Call the tool mark.' < /dev/null
              test "$(cat "$FAKE_MCP_MARKS")" = "$root"
              jq -e -s 'map(select(.path | endswith("/responses"))) | length >= 2' "$TMPDIR/requests.jsonl"

              rm "$FAKE_MCP_MARKS"
              timeout 300 "$opencode" run 'Call the tool mark.' < /dev/null
              test "$(cat "$FAKE_MCP_MARKS")" = "$root"
              jq -e -s 'map(select(.path | endswith("/chat/completions"))) | length >= 2' "$TMPDIR/requests.jsonl"

              # OpenCode 2, through the command the opencode module
              # installs, reaches the MCP server through its Code Mode tool
              # `execute`, once the server has connected (the mock
              # retries).
              rm "$FAKE_MCP_MARKS"
              timeout 300 "$opencode2" run --auto 'Call the tool mark.' < /dev/null
              test "$(cat "$FAKE_MCP_MARKS")" = "$root"

              # claude-queue dispatches Codex and OpenCode tasks to the
              # same commands, which run inside the profile.
              rm "$FAKE_MCP_MARKS"
              CQA_CODEX="$codex" CQA_OPENCODE="$opencode" CQA_OPENCODE2="$opencode2" \
              CQA_PLUGIN="$opencodePlugin" CQA_PLUGIN2="$opencodePlugin2" \
              CQA_PLUGIN_DIR="$XDG_CONFIG_HOME/opencode/plugin" \
              CQA_ROOT="$root" \
                ${emacs}/bin/emacs --batch \
                  -L ${claudeQueueSrc} -L ${semanticFinderSrc} \
                  -l ${self}/tests/agent-sandbox/claude-queue-agents.el
              test "$(sort -u "$FAKE_MCP_MARKS")" = "$root"
              echo "agent-sandbox-agents: ran at Landlock ABI $abi" > $out
            '';

        # A graphical Emacs in a VM drives OpenCode, sandboxed, through
        # agent-shell, and OpenCode calls back into that Emacs over the
        # MCP server; a terminal resize reaches a sandboxed command.
        agent-shell-vm = import "${self}/tests/agent-shell-vm.nix" {
          inherit
            pkgs
            lib
            self
            llmAgents
            ;
          homeConfigurationOf =
            { home, editor }:
            (editorHomeConfigurations {
              alice = {
                modules = [
                  inputs.ch-emacs-config.modules.homeManager.emacs
                  self.modules.homeManager.emacs
                  self.modules.homeManager.claude
                  self.modules.homeManager.claude-code
                  self.modules.homeManager.agent-sandbox
                  self.modules.homeManager.emacs-integration
                  self.modules.homeManager.opencode
                  home
                ];
                editorModule = editor;
              };
            }).alice;
        };

        github-keyring-vm = import "${self}/tests/github-keyring-vm.nix" {
          inherit
            pkgs
            lib
            self
            llmAgents
            ;
          inherit (inputs) home-manager;
        };

        fuse-vm = import "${self}/tests/fuse-vm.nix" {
          inherit
            pkgs
            lib
            self
            llmAgents
            ;
          inherit (inputs) home-manager;
        };

        ai-commit-ert = pkgs.runCommand "ai-commit-ert" { } ''
          export HOME="$TMPDIR"
          ${emacs}/bin/emacs --batch \
            -L ${aiCommitSrc} \
            -l ${aiCommitSrc}/tests/ai-commit-ert.el \
            -f ert-run-tests-batch-and-exit
          touch $out
        '';

        # The semantic finder's server-free surface: slicing,
        # staleness, response parsing, ranking, and the stale-OK
        # on-demand indexing policy (requests mocked).
        semantic-finder-ert = pkgs.runCommand "semantic-finder-ert" { } ''
          export HOME="$TMPDIR"
          ${emacs}/bin/emacs --batch \
            -L ${semanticFinderSrc} \
            -l ${semanticFinderSrc}/tests/semantic-finder-ert.el \
            -f ert-run-tests-batch-and-exit
          touch $out
        '';

        # claude-queue requires semantic-finder: the agent finder
        # ranks transcripts through its embedding client.
        claude-queue-ert = pkgs.runCommand "claude-queue-ert" { } ''
          export HOME="$TMPDIR"
          ${emacs}/bin/emacs --batch \
            -L ${claudeQueueSrc} \
            -L ${semanticFinderSrc} \
            -l ${claudeQueueSrc}/tests/claude-queue-ert.el \
            -f ert-run-tests-batch-and-exit
          touch $out
        '';

        # gh-review-claude against a fake claude CLI: the verdict
        # parser, the response policy, the origin lookup over hook
        # records and transcripts, drafted reviews, the publishing
        # guard, and whole review turns (a fresh session, then a
        # question resuming it).
        gh-review-claude-ert = pkgs.runCommand "gh-review-claude-ert" { } ''
          export HOME="$TMPDIR"
          ${emacs}/bin/emacs --batch \
            -L ${ghReviewClaudeSrc} \
            -L ${ghReviewSrc} \
            -L ${claudeQueueSrc} \
            -L ${semanticFinderSrc} \
            -l ${ghReviewClaudeSrc}/tests/gh-review-claude-ert.el \
            -f ert-run-tests-batch-and-exit
          touch $out
        '';

        claude-consent-ert = pkgs.runCommand "claude-consent-ert" { } ''
          export HOME="$TMPDIR"
          ${emacs}/bin/emacs --batch \
            -L ${claudeQueueSrc} \
            -l ${claudeQueueSrc}/tests/claude-consent-ert.el \
            -f ert-run-tests-batch-and-exit
          touch $out
        '';

        # MCP agent tools against the full init: registration
        # (which validates the tool docstring schemas), the non-LSP
        # tools end to end, and clean tool errors from the
        # LSP-backed ones.
        mcp-tools-ert =
          pkgs.runCommand "mcp-tools-ert"
            {
              # The mermaid tests skip without an mmdc on PATH; the
              # shim makes them exercise the real renderer.
              nativeBuildInputs = [ mermanMmdcShim ];
            }
            ''
              export HOME="$TMPDIR"
              ${emacs}/bin/emacs --batch \
                -l ${testsSrc}/mcp-tools-ert.el \
                -f ert-run-tests-batch-and-exit
              touch $out
            '';

        # The collab-comments integration: the add-comment and
        # list-comments MCP tools with their edit-contract anchor
        # matching, and threads surviving present and transcript
        # re-renders. The test suite of the package runs in its
        # repository (github:clhodapp/collab-comments).
        collab-comments-ert = pkgs.runCommand "collab-comments-ert" { } ''
          export HOME="$TMPDIR"
          ${emacs}/bin/emacs --batch \
            -l ${testsSrc}/collab-comments-ert.el \
            -f ert-run-tests-batch-and-exit
          touch $out
        '';

        # The git-push PR-state reminder: a deny headed
        # "push-pr-check: verify" on a push (bare, through -C,
        # after &&, with global and push options), pass-through
        # on the identical re-issue and a fresh deny on the one
        # after it (the marker is consumed), silence on git
        # commands that are not a push, on non-git commands,
        # without a runtime dir, and on non-JSON stdin.
        claude-push-pr-check-hook =
          pkgs.runCommand "claude-push-pr-check-hook"
            {
              nativeBuildInputs = [ pkgs.jq ];
            }
            ''
              hook=${lib.getExe claudePushPrCheckHook}
              export XDG_RUNTIME_DIR="$TMPDIR/run"
              mkdir -p -m 700 "$XDG_RUNTIME_DIR"
              call() { jq -cn --arg c "$1" '{session_id: "0123456789abcdef", tool_name: "Bash", tool_input: {command: $c}}'; }
              deny() {
                res=$(call "$1" | "$hook")
                [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$res")" = deny ]
                jq -r .hookSpecificOutput.permissionDecisionReason <<<"$res" | grep -q '^push-pr-check: verify'
              }
              quiet() { [ -z "$(call "$1" | "$hook")" ]; }
              deny 'git push origin feat/topic'
              quiet 'git push origin feat/topic'
              deny 'git push origin feat/topic'
              deny 'git -C projects/foo push origin main'
              deny 'cd /tmp/x && git push --force-with-lease'
              deny 'git -c core.sshCommand=ssh push -u origin topic'
              deny 'git commit -m "x" && git push'
              quiet 'git commit -m "push later"'
              quiet 'git log --oneline | grep push'
              quiet 'git pushx'
              quiet 'ls'
              [ -z "$(call 'git push' | env -u XDG_RUNTIME_DIR "$hook")" ]
              [ -z "$(echo 'not json' | "$hook")" ]
              touch $out
            '';

        # The regex table entries that carry an ignore pattern,
        # through the Stop hook with the judge down: each entry
        # fires on its positive sentences and stays silent on the
        # compounds, idioms, backtick spans, and quotations its
        # ignore pattern and the matcher remove.
        claude-tic-check-table =
          pkgs.runCommand "claude-tic-check-table"
            {
              nativeBuildInputs = [ pkgs.jq ];
            }
            ''
              hook=${lib.getExe judgeHooks.tic-check.package}
              export XDG_RUNTIME_DIR="$TMPDIR/run"
              mkdir -p -m 700 "$XDG_RUNTIME_DIR"
              reasons() { jq -cn --arg m "$1" '{session_id: "0123456789abcdef", stop_hook_active: false, last_assistant_message: $m}' | "$hook" | jq -r '.reason // empty'; }
              fires() {
                res=$(reasons "$2")
                grep -q -- "- $1 (1): " <<<"$res" || { echo "$1 missed: $2" >&2; exit 1; }
              }
              passes() {
                res=$(reasons "$2")
                ! grep -q -- "- $1 (" <<<"$res" || { echo "$1 fired: $2" >&2; exit 1; }
              }

              fires home-shorthand 'The change touches a home inside desktop-2.'
              fires home-shorthand 'The home sets nix.package.'
              fires home-shorthand 'Both homes build.'
              fires home-shorthand 'Each home builds its profile.'
              fires home-shorthand 'Every home builds its profile.'
              fires home-shorthand 'This home builds its profile.'
              fires home-shorthand 'That home builds its profile.'
              fires home-shorthand "The home's packages are listed."
              passes home-shorthand 'The file lands in the home directory.'
              passes home-shorthand 'Each user has a home area.'
              passes home-shorthand 'The home-manager configuration sets nix.package.'
              passes home-shorthand 'The Home Manager module declares the hooks.'
              passes home-shorthand 'The homed service manages the user.'
              passes home-shorthand 'The path under $HOME is fixed.'
              passes home-shorthand 'The home page lists the release.'
              passes home-shorthand 'The agent goes home.'
              passes home-shorthand 'Set `the home` in the module.'
              passes home-shorthand 'The user wrote "a home" in the title.'
              passes home-shorthand 'The user wrote “each home” in the title.'

              fires elliptical-possessive 'The merge step is yours.'
              fires elliptical-possessive 'The review is the owner’s.'
              passes elliptical-possessive 'The change is on the project’s `main`.'
              passes elliptical-possessive 'The fix is in the owner’s `lib`.'

              fires possessive-own "This uses home-manager's own mechanism."
              fires possessive-own 'The fix goes in its own commit.'
              fires possessive-own "The users' own keys are kept."
              fires possessive-own 'This uses home-manager’s own commands.'
              passes possessive-own 'The script runs on its own.'
              passes possessive-own 'A count reported for its own sake says nothing.'                    passes possessive-own "The home-manager module's owner signs it."
              passes possessive-own 'The log shows `its own commit` twice.'
              passes possessive-own 'The user called "its own commit" a tic.'
              passes possessive-own 'The user called “its own commit” a tic.'

              fires bare-top 'The top imports the machine.'
              fires bare-top 'A structural top lists no systems.'
              fires bare-top 'The flake-parts top evaluates it.'
              fires bare-top 'Each parentless top is evaluated per system.'
              fires bare-top 'Both tops build.'
              fires bare-top 'The caisson top imports the machine.'
              fires bare-top 'A structural caisson top lists no systems.'
              fires bare-top 'The caisson tops build.'
              passes bare-top 'The top configuration imports the machine.'
              passes bare-top 'A structural top configuration lists no systems.'
              passes bare-top 'The top configurations build.'
              passes bare-top 'The caisson top configuration evaluates it.'
              passes bare-top 'The top-level attribute is packages.'
              passes bare-top 'The import goes at the top of the file.'
              passes bare-top 'The message goes at the top of BUFFER.'
              passes bare-top 'The overlay goes on top of nixpkgs.'
              passes bare-top 'The topside project deploys it.'
              passes bare-top 'Set `the top` in the flake.'
              passes bare-top 'The user wrote "the top" in the title.'
              passes bare-top 'The user wrote “each top” in the title.'
              touch $out
            '';

        # The tic-check hooks with the judge, against a stub System
        # One server: with the judge down the regex table decides
        # alone; the judge pushes back on a dimension at or above
        # pushBackAbove that no regex catches; a regex hit fires
        # whatever the judge says; a verdict below
        # pushBackAbove (and a report-only dimension above it) does
        # not block and reaches the next prompt once as context,
        # beside every score, highest first;
        # the rewrite step is unchanged; the edit hook asks a code
        # write only the dimensions that target code, sends an
        # Edit's replaced text beside the new text, asks a prose
        # write the prose dimensions, and still lets an identical
        # re-issue through.
        claude-tic-check-judge =
          pkgs.runCommand "claude-tic-check-judge"
            {
              nativeBuildInputs = [
                pkgs.jq
                pkgs.python3
              ];
            }
            ''
              hook=${lib.getExe judgeHooks.tic-check.package}
              context=${lib.getExe judgeHooks.tic-check-context.package}
              edit=${lib.getExe judgeHooks.tic-check-edit.package}
              export XDG_RUNTIME_DIR="$TMPDIR/run"
              mkdir -p -m 700 "$XDG_RUNTIME_DIR"
              export XDG_STATE_HOME="$TMPDIR/state"
              session=0123456789abcdef-0000-4000-8000-000000000000
              stored="$XDG_RUNTIME_DIR/claude-tic-check/verdicts/$session.json"
              stop() { jq -cn --arg m "$1" --arg s "$session" '{session_id: $s, stop_hook_active: false, last_assistant_message: $m}' | "$hook"; }
              prompt() { jq -cn --arg s "$session" '{session_id: $s, prompt: "next"}' | "$context"; }
              write() { jq -cn --arg f "$1" --arg c "$2" --arg s "$session" '{session_id: $s, tool_name: "Write", tool_input: {file_path: $f, content: $c}}' | "$edit"; }
              reason() { jq -r .reason; }
              lacks() { ! grep -q -- "$1"; }
              answers() { printf '%s' "$1" > answers.json; }

              # The judge is down: the regex table alone.
              res=$(stop 'The merge step is yours.')
              reason <<<"$res" | grep -q '^tic-check: check'
              reason <<<"$res" | grep -q -- '- elliptical-possessive (1): '
              reason <<<"$res" | lacks judge
              [ -z "$(stop 'The build passed and the branch is pushed.')" ]
              [ ! -e "$stored" ]

              answers '{}'
              python3 ${self}/tests/tic-check/stub-systemone.py 18731 answers.json requests.log &
              for _ in $(seq 100); do
                (: <>/dev/tcp/127.0.0.1/18731) 2>/dev/null && break
                sleep 0.1
              done

              # A clean message; the verdict waits for the next
              # prompt, which reports the readability scores and no
              # problems.
              [ -z "$(stop 'The build passed and the branch is pushed.')" ]
              jq -e '.endpoint == "local" and .model == "elephant-1"' "$stored"
              tail -n 1 requests.log | jq -e '.model == "elephant-1" and (.questions | has("fragments") and has("count-obsession") and has("undefined-terms") and (has("arguing-with-ghosts") | not))'
              tail -n 1 requests.log | jq -e '.questions["information-density"].type == "score" and (.questions["information-density"].criteria[1] | startswith("even"))'
              ctx=$(prompt | jq -r .hookSpecificOutput.additionalContext)
              grep -q -- '- information-density 0 of 3, most likely sparse' <<<"$ctx"
              lacks 'These problems' <<<"$ctx"
              [ -z "$(prompt)" ]
              [ ! -e "$stored" ]

              # A confident dimension the regex cannot see.
              answers '{"fragments": 0.95}'
              res=$(stop 'Build green, pushed, PR open.')
              reason <<<"$res" | grep -q '^tic-check: check'
              reason <<<"$res" | grep -q -- '- fragments (judge 0.95): '
              reason <<<"$res" | grep -q 'elephant-1 at local'
              [ ! -e "$stored" ]

              # A regex hit stands whatever the judge says.
              answers '{}'
              reason <<<"$(stop 'The merge step is yours.')" | grep -q -- '- elliptical-possessive (1): '
              reason <<<"$(stop 'One — two.')" | grep -q -- '- em-dash (1): '

              # Below pushBackAbove, and report-only: context, once.
              # A score never blocks and is reported highest first.
              answers '{"fragments": 0.6, "undefined-terms": 0.99, "information-density": [0, 0.2, 0.6, 0.2]}'
              [ -z "$(stop 'The build passed.')" ]
              ctx=$(prompt | jq -r .hookSpecificOutput.additionalContext)
              grep -q '^tic-check: verdicts' <<<"$ctx"
              grep -q -- '- undefined-terms 0.99: ' <<<"$ctx"
              grep -q -- '- fragments 0.6: ' <<<"$ctx"
              grep -q -- '- information-density 2 of 3, most likely dense: several facts per sentence (0.6); aim: ' <<<"$ctx"
              [ -z "$(prompt)" ]

              # The rewrite step.
              res=$(jq -cn '{session_id: "s", stop_hook_active: true, last_assistant_message: "tic-check: tic"}' | "$hook")
              reason <<<"$res" | grep -q '^tic-check: rewrite'

              # The edit side: code is asked only the dimensions
              # that target code.
              answers '{"fragments": 0.95}'
              [ -z "$(write src/main.nix 'Build green, pushed.')" ]
              tail -n 1 requests.log | jq -e '(.state.kind | contains("source file")) and (.questions | keys) == ["arguing-with-ghosts"]'

              # A comment explaining a deleted line after a
              # correction, judged with the replaced text and the
              # user's latest message beside it.
              answers '{"arguing-with-ghosts": 0.95}'
              jq -cn '{type: "user", message: {role: "user", content: "drop nix.package from the machines"}}' > transcript.jsonl
              res=$(jq -cn --arg s "$session" --arg t "$PWD/transcript.jsonl" '{session_id: $s, transcript_path: $t, tool_name: "Edit", tool_input: {file_path: "home.nix", old_string: "nix.package = pkgs.nix;", new_string: "# nix.package is not set here."}}' | "$edit")
              [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$res")" = deny ]
              jq -r .hookSpecificOutput.permissionDecisionReason <<<"$res" | grep -q -- '- arguing-with-ghosts (judge 0.95): '
              tail -n 1 requests.log | jq -e '.state["replaced text"] == "nix.package = pkgs.nix;"'
              tail -n 1 requests.log | jq -e '[.state | to_entries[] | select(.key | contains("latest messages")) | .value] == [["drop nix.package from the machines"]]'

              # A prose file is asked the prose dimensions.
              answers '{"fragments": 0.95}'
              res=$(write docs/notes.md 'Build green, pushed.')
              [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$res")" = deny ]
              jq -r .hookSpecificOutput.permissionDecisionReason <<<"$res" | grep -q -- '- fragments (judge 0.95): '
              tail -n 1 requests.log | jq -e '.state.kind | contains("prose file")'
              [ -z "$(write docs/notes.md 'Build green, pushed.')" ]

              # A write is denied at writePushBackAbove, below the
              # level at which a reply is blocked.
              answers '{"fragments": 0.75}'
              res=$(write docs/other.md 'Tests green, merged.')
              [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$res")" = deny ]
              jq -r .hookSpecificOutput.permissionDecisionReason <<<"$res" | grep -q -- '- fragments (judge 0.75): '

              # A prose sentence that answers the correction in the
              # user's latest message is judged separately, with the
              # replaced text beside it.
              answers '{"ghost-sentence": 0.7}'
              ghost() { jq -cn --arg s "$session" --arg t "$PWD/transcript.jsonl" --arg n "$1" '{session_id: $s, transcript_path: $t, tool_name: "Edit", tool_input: {file_path: "docs/machines.md", old_string: "Each machine sets nix.package.", new_string: $n}}' | "$edit"; }
              res=$(ghost 'A machine builds its profile. The machines do not set nix.package.')
              [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$res")" = deny ]
              jq -r .hookSpecificOutput.permissionDecisionReason <<<"$res" | grep -q -- '- arguing-with-ghosts (judge 0.7): '
              jq -r .hookSpecificOutput.permissionDecisionReason <<<"$res" | grep -q -- 'sentence: The machines do not set nix.package.'
              grep '"ghost-sentence"' requests.log | tail -n 1 | jq -e '.state["the sentence"] == "The machines do not set nix.package." and .state["replaced text"] == "Each machine sets nix.package."'
              # Below the push-back level the write goes through, and
              # the sentence reaches the model after the call.
              answers '{"ghost-sentence": 0.5}'
              [ -z "$(ghost 'A machine builds its profile. The machines never set nix.package.')" ]
              ctx=$(jq -cn --arg s "$session" --arg t "$PWD/transcript.jsonl" '{session_id: $s, transcript_path: $t, tool_name: "Edit", tool_input: {file_path: "docs/machines.md", old_string: "Each machine sets nix.package.", new_string: "A machine builds its profile. The machines never set nix.package."}, tool_response: {}}' | ${lib.getExe judgeHooks.tic-check-turn.package} | jq -r .hookSpecificOutput.additionalContext)
              grep -q -- '- arguing-with-ghosts sentence (judge 0.5): "The machines never set nix.package."' <<<"$ctx"

              # The answer for the whole text does not decide a prose
              # edit, which the sentence check above judges.
              answers '{"arguing-with-ghosts": 0.95}'
              res=$(jq -cn --arg s "$session" '{session_id: $s, tool_name: "Edit", tool_input: {file_path: "docs/machines.md", old_string: "The broker makes no decision. A machine builds its profile.", new_string: "A machine builds its profile."}}' | "$edit")
              [ -z "$res" ]

              # The whole turn: a finding in a message written
              # between tool calls, and a final message that leaves
              # out what the turn found.
              {
                jq -cn '{type: "user", message: {role: "user", content: "fix it"}}'
                jq -cn '{type: "assistant", message: {role: "assistant", content: [{type: "text", text: "One — two."}, {type: "tool_use", id: "t", name: "Bash", input: {}}]}}'
                jq -cn '{type: "user", message: {content: [{type: "tool_result", tool_use_id: "t", content: "ok"}]}}'
              } > turn.jsonl
              answers '{"final-message-recap": 0.95}'
              res=$(jq -cn --arg s "$session" --arg t "$PWD/turn.jsonl" '{session_id: $s, transcript_path: $t, stop_hook_active: false, last_assistant_message: "All fixed."}' | "$hook")
              reason <<<"$res" | grep -q '^The turn you just finished'
              reason <<<"$res" | grep -q -- '- em-dash (1): '
              reason <<<"$res" | grep -q -- '- final-message-recap (judge 0.95): '
              tail -n 1 requests.log | jq -e '.state.text | contains("[earlier message of this turn]\nOne — two.") and contains("[final message]\nAll fixed.")'

              # Mid-turn: a labeled note after a tool call, for the
              # messages not judged yet, and nothing for the next
              # call until a new message is written.
              turnhook=${lib.getExe judgeHooks.tic-check-turn.package}
              {
                jq -cn '{type: "user", message: {role: "user", content: "ship it"}}'
                jq -cn '{type: "assistant", message: {role: "assistant", content: [{type: "text", text: "Build green, pushed."}, {type: "tool_use", id: "t", name: "Bash", input: {}}]}}'
              } > progress.jsonl
              post() { jq -cn --arg s "$session" --arg t "$PWD/progress.jsonl" '{session_id: $s, transcript_path: $t, tool_name: "Bash", tool_input: {command: "ls"}, tool_response: {}}' | "$turnhook"; }
              answers '{"fragments": 0.6, "information-density": [0, 0, 1, 0]}'
              ctx=$(post | jq -r .hookSpecificOutput.additionalContext)
              grep -q '^tic-check: mid-turn verdicts' <<<"$ctx"
              grep -q 'not from the Bash call: it is not part of the tool' <<<"$ctx"
              grep -q -- '- fragments 0.6: ' <<<"$ctx"
              grep -q -- '- information-density 2 of 3, most likely dense' <<<"$ctx"
              tail -n 1 requests.log | jq -e '(.state.kind | contains("between tool calls")) and (.questions | has("fragments") and (has("final-message-recap") | not) and (has("arguing-with-ghosts") | not))'
              before=$(wc -l < requests.log)
              [ -z "$(post)" ]
              [ "$(wc -l < requests.log)" = "$before" ]
              jq -cn '{type: "assistant", message: {role: "assistant", content: [{type: "text", text: "Now the docs."}, {type: "tool_use", id: "u", name: "Edit", input: {}}]}}' >> progress.jsonl
              post | jq -r .hookSpecificOutput.additionalContext | grep -q '^tic-check: mid-turn verdicts'
              tail -n 1 requests.log | jq -e '.state.text | contains("Now the docs.") and (contains("Build green") | not)'

              # Below the push-back level a write goes through, and
              # its verdict reaches the model after the call, once.
              answers '{"arguing-with-ghosts": 0.6}'
              call='{tool_name: "Edit", tool_input: {file_path: "home.nix", old_string: "a = 1;", new_string: "# a is not set here anymore."}}'
              [ -z "$(jq -cn --arg s "$session" "$call + {session_id: \$s}" | "$edit")" ]
              after() { jq -cn --arg s "$session" --arg t "$PWD/progress.jsonl" "$call + {session_id: \$s, transcript_path: \$t, tool_response: {}}" | "$turnhook"; }
              ctx=$(after | jq -r .hookSpecificOutput.additionalContext)
              grep -q 'not from the Edit call' <<<"$ctx"
              grep -q 'The text this Edit call wrote, judged as code before it ran' <<<"$ctx"
              grep -q -- '- arguing-with-ghosts 0.6: ' <<<"$ctx"
              [ -z "$(after)" ]

              # The checks of the final message beside the session:
              # its reading load, a phrase the assistant coined, and
              # a reference to tool output the user never saw.
              export XDG_CACHE_HOME="$TMPDIR/cache"
              answers '{"information-density": [0, 0, 0, 1]}'
              res=$(stop "$(printf 'The parser now reads every line. %.0s' $(seq 60))")
              reason <<<"$res" | grep -q -- '- too-much-at-once (load '
              {
                jq -cn '{type: "user", origin: {kind: "human"}, message: {role: "user", content: "score the replies"}}'
                jq -cn '{type: "assistant", message: {role: "assistant", content: [{type: "text", text: "The ladder has four levels."}, {type: "tool_use", id: "t", name: "Bash", input: {}}]}}'
                jq -cn '{type: "user", message: {content: [{type: "tool_result", tool_use_id: "t", content: "ok"}]}}'
              } > coinage.jsonl
              answers '{"name-opacity": [0, 0, 1]}'
              res=$(jq -cn --arg s "$session" --arg t "$PWD/coinage.jsonl" '{session_id: $s, transcript_path: $t, stop_hook_active: false, last_assistant_message: "Each reply sits on the ladder."}' | "$hook")
              reason <<<"$res" | grep -q -- '- coined-phrase "the ladder" (judge 2): '
              {
                jq -cn '{type: "user", origin: {kind: "human"}, message: {role: "user", content: "record the lockfile"}}'
                jq -cn '{type: "assistant", message: {role: "assistant", content: [{type: "tool_use", id: "u", name: "Bash", input: {command: "nix build .#deps"}}]}}'
                jq -cn '{type: "user", message: {content: [{type: "tool_result", tool_use_id: "u", content: "starting the recording proxy on :8080"}]}}'
              } > references.jsonl
              answers '{}'
              [ -z "$(jq -cn --arg s "$session" --arg t "$PWD/references.jsonl" '{session_id: $s, transcript_path: $t, stop_hook_active: false, last_assistant_message: "The lockfile failed because the recording proxy bypasses the sandbox."}' | "$hook")" ]
              ctx=$(prompt | jq -r .hookSpecificOutput.additionalContext)
              grep -q -- '- references the user may not be able to resolve: ' <<<"$ctx"
              grep -q -- 'the recording proxy: The lockfile failed' <<<"$ctx"

              # Commit messages, pull request texts, and reviews
              # written through Bash.
              msg=${lib.getExe judgeHooks.tic-check-message.package}
              run() { jq -cn --arg c "$1" --arg s "$session" --arg t "$PWD/transcript.jsonl" --arg d "$PWD" '{session_id: $s, transcript_path: $t, cwd: $d, tool_name: "Bash", tool_input: {command: $c}}' | "$msg"; }
              answers '{"fragments": 0.95}'
              before=$(wc -l < requests.log)
              [ -z "$(run 'ls -la && git log --oneline -3')" ]
              [ "$(wc -l < requests.log)" = "$before" ]
              res=$(run "git add -A && git commit -m 'Build green, pushed.'")
              [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$res")" = deny ]
              jq -r .hookSpecificOutput.permissionDecisionReason <<<"$res" | grep -q -- '- fragments (judge 0.95): '
              tail -n 1 requests.log | jq -e '(.state.kind | contains("commit message")) and (.state.text | rtrimstr("\n")) == "Build green, pushed." and (.questions | has("arguing-with-ghosts") and (has("information-density") | not))'
              [ -z "$(run "git add -A && git commit -m 'Build green, pushed.'")" ]
              answers '{"arguing-with-ghosts": 0.95}'
              res=$(run "gh pr review 59 --comment --body 'Nothing publishes into packages anymore.'")
              jq -r .hookSpecificOutput.permissionDecisionReason <<<"$res" | grep -q -- '- arguing-with-ghosts (judge 0.95): '

              # A message that leans on what only the conversation
              # showed is denied once; a brief description in the
              # text exonerates it.
              answers '{"familiarity": [0.05, 0.05, 0.1, 0.8], "described": 0.2}'
              res=$(run "git commit -m 'docs: rewrite the passages a phrasing review flagged'")
              [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$res")" = deny ]
              jq -r .hookSpecificOutput.permissionDecisionReason <<<"$res" | grep -q -- '- needs-the-conversation "a phrasing review" (judge 0.8): '
              grep '"described"' requests.log | tail -n 1 | jq -e '.state.candidate == "a phrasing review" and (.questions | has("familiarity"))'
              answers '{"familiarity": [0.05, 0.05, 0.1, 0.8], "described": 0.9}'
              [ -z "$(run "git commit -m 'docs: rewrite the passages a phrasing review of the docs flagged'")" ]

              kill %1
              # The event log: every judge call, finding, block,
              # answer and note is one line of JSON under the state dir.
              log="$XDG_STATE_HOME/claude-tic-check/events.jsonl"
              jq -e -s 'all(.[]; (.ts | type) == "number" and (.session | type) == "string" and (.event | type) == "string")' "$log"
              ev() { jq -e -s "any(.[]; $1)" "$log" >/dev/null; }
              ev '.event == "judge" and .answered == false'
              ev '.event == "judge" and .answered == true and .endpoint == "local" and .model == "elephant-1" and (.answers | has("fragments")) and (.scores | has("information-density"))'
              ev '.event == "findings" and .regex == ["elliptical-possessive"] and .judge == []'
              ev '.event == "findings" and (.judge | any(.dimension == "fragments" and .p >= 0.9))'
              ev '.event == "blocked" and .hook == "stop" and .heading == "tic-check: check"'
              ev '.event == "blocked" and .hook == "stop" and .heading == "tic-check: rewrite"'
              ev '.event == "blocked" and .hook == "edit"'
              ev '.event == "answered" and .hook == "stop" and .answer == "tic"'
              ev '.event == "note" and .hook == "context"'
              ev '.event == "note" and .hook == "turn"'

              touch $out
            '';

        # The pull-request origin hook: gh pr create and gh-stack
        # (bare and through nix shell) record each link of their
        # output with the session, cwd and transcript, one line
        # per link; gh pr list and gh pr view, a create without a
        # link in its output, a payload without a session, and
        # non-JSON stdin write nothing; the hook prints nothing
        # in every case.
        claude-pr-origin-hook =
          pkgs.runCommand "claude-pr-origin-hook"
            {
              nativeBuildInputs = [ pkgs.jq ];
            }
            ''
              hook=${lib.getExe claudePrOriginHook}
              export XDG_STATE_HOME="$TMPDIR/state"
              log="$XDG_STATE_HOME/claude-pr-origins/origins.jsonl"
              call() {
                jq -cn --arg c "$1" --arg out "$2" \
                  '{session_id: "sess-1", cwd: "/work/repo", transcript_path: "/t/sess-1.jsonl",
                    tool_name: "Bash", tool_input: {command: $c},
                    tool_response: {stdout: $out, stderr: ""}}' | "$hook"
              }
              count() { if [ -e "$log" ]; then wc -l <"$log"; else echo 0; fi; }
              [ -z "$(call 'gh pr create --fill' 'https://github.com/o/r/pull/12')" ]
              [ "$(count)" -eq 1 ]
              jq -e 'select(.url == "https://github.com/o/r/pull/12" and .session_id == "sess-1"
                            and .cwd == "/work/repo" and .transcript_path == "/t/sess-1.jsonl")' "$log" >/dev/null
              call "nix shell 'nixpkgs#gh-stack' -c gh-stack submit" \
                "Created https://github.com/o/r/pull/13 and https://github.com/o/r/pull/14"
              [ "$(count)" -eq 3 ]
              call 'gh pr list' 'https://github.com/o/r/pull/15'
              call 'gh pr view 16' 'https://github.com/o/r/pull/16'
              call 'gh pr create --fill' 'no link printed'
              [ "$(count)" -eq 3 ]
              jq -cn '{tool_name: "Bash", tool_input: {command: "gh pr create"},
                       tool_response: {stdout: "https://github.com/o/r/pull/17"}}' | "$hook"
              [ "$(count)" -eq 3 ]
              [ -z "$(echo 'not json' | "$hook")" ]
              [ "$(count)" -eq 3 ]
              touch $out
            '';

        # The direnv hook through one session. The check stands in
        # for Claude Code in handling the environment files: each
        # event writes its file, a directory change empties the
        # CwdChanged and FileChanged files, and a Bash command
        # sources the SessionStart, CwdChanged and FileChanged
        # files in that order. Starting in a/ loads it; cd to b/,
        # which has no .envrc, unloads it; cd to c/ loads c/; an
        # allowed edit of c/.envrc reloads, and an edit left
        # unallowed unloads and reports the block. A compaction
        # writes nothing, PATH never carries the hook's tools, and
        # SessionEnd deletes the kept files.
        claude-direnv-hook =
          pkgs.runCommand "claude-direnv-hook"
            {
              nativeBuildInputs = [
                pkgs.direnv
                pkgs.jq
              ];
            }
            ''
              hook=${lib.getExe claudeDirenvHook}
              export HOME="$TMPDIR/home" XDG_STATE_HOME="$TMPDIR/state"
              export XDG_DATA_HOME="$TMPDIR/data" XDG_CONFIG_HOME="$TMPDIR/config"
              mkdir -p "$HOME" "$XDG_CONFIG_HOME"
              unset FOO BAR
              w=$TMPDIR/work env=$TMPDIR/session-env
              mkdir -p "$w/a" "$w/b" "$w/c" "$env"
              printf 'export FOO=a\nwatch_file extra\n' >"$w/a/.envrc"
              printf 'export FOO=c BAR=c\n' >"$w/c/.envrc"
              direnv allow "$w/a"
              direnv allow "$w/c"
              basepath=$PATH

              run() { # event file payload-fields
                jq -cn --arg e "$1" "{session_id: \"sess-1\", hook_event_name: \$e} + $3" \
                  | CLAUDE_ENV_FILE="$env/$2" "$hook" >"$TMPDIR/out.json"
              }
              sees() { # what a Bash command sees: VAR
                ( for f in sessionstart cwdchanged filechanged; do
                    [ -e "$env/$f" ] && eval "$(<"$env/$f")"
                  done
                  printf '%s' "''${!1-unset}" )
              }
              cd_to() {
                : >"$env/cwdchanged"; : >"$env/filechanged"
                run CwdChanged cwdchanged "{cwd: \"$w/$1\", old_cwd: \"$w\", new_cwd: \"$w/$1\"}"
              }
              watches() { jq -r '.hookSpecificOutput.watchPaths | join(" ")' "$TMPDIR/out.json"; }
              # direnv compares the mtimes of the files it watches in
              # whole seconds, so an edit is dated after the load
              # before it.
              later() { touch -d "@$(($(date +%s) + $1))" "$2"; }

              run SessionStart sessionstart "{cwd: \"$w/a\", source: \"startup\"}"
              [ "$(sees FOO)" = a ]
              watches | grep -q "$w/a/.envrc"
              watches | grep -q "$w/a/extra"
              [ "$(sees PATH)" = "$basepath" ]

              cd_to b
              [ "$(sees FOO)" = unset ]
              [ "$(sees PATH)" = "$basepath" ]
              if watches | grep -q "$w/a/"; then exit 1; fi

              cd_to c
              [ "$(sees FOO)" = c ]
              [ "$(sees BAR)" = c ]
              watches | grep -q "$w/c/.envrc"

              printf 'export FOO=c2\n' >"$w/c/.envrc"
              later 5 "$w/c/.envrc"
              direnv allow "$w/c"
              run FileChanged filechanged "{cwd: \"$w/c\", file_path: \"$w/c/.envrc\", event: \"change\"}"
              [ "$(sees FOO)" = c2 ]
              [ "$(sees BAR)" = unset ]
              jq -e 'has("systemMessage") | not' "$TMPDIR/out.json" >/dev/null

              printf 'export FOO=c3\n' >"$w/c/.envrc"
              later 10 "$w/c/.envrc"
              run FileChanged filechanged "{cwd: \"$w/c\", file_path: \"$w/c/.envrc\", event: \"change\"}"
              [ "$(sees FOO)" = unset ]
              jq -e '.systemMessage | test("blocked")' "$TMPDIR/out.json" >/dev/null

              cp "$env/sessionstart" "$TMPDIR/before"
              run SessionStart sessionstart "{cwd: \"$w/c\", source: \"compact\"}"
              cmp "$env/sessionstart" "$TMPDIR/before"

              [ -d "$XDG_STATE_HOME/claude-direnv-hook/sess-1" ]
              run SessionEnd none '{cwd: "/"}'
              [ ! -e "$XDG_STATE_HOME/claude-direnv-hook/sess-1" ]
              touch $out
            '';

        # The agent-sandbox module gives the direnv hook one directory,
        # holding its ssh and bwrap wrappers and, with a module that
        # sets githubKeyring, its gh wrapper. Outside a session, each
        # wrapper ahead of a development shell's tool runs that tool,
        # and with no other copy on PATH it runs the packaged one.
        agent-sandbox-path-first =
          assert builtins.length sandboxPathFirst == 1;
          pkgs.runCommand "agent-sandbox-path-first" { } ''
            dir=${builtins.head sandboxPathFirst}
            for tool in ssh bwrap gh; do
              [ -x "$dir/$tool" ]
            done
            grep -q AGENT_SANDBOX_GITHUB_KEYRING "$dir/gh"

            shell=$TMPDIR/shell/bin
            mkdir -p "$shell"
            for tool in ssh bwrap gh; do
              printf '#!${pkgs.runtimeShell}\necho "shell %s $*"\n' "$tool" >"$shell/$tool"
              chmod +x "$shell/$tool"
              [ "$(PATH="$dir:$dir:$shell:$PATH" "$dir/$tool" --version)" = "shell $tool --version" ]
            done
            PATH="$dir:$PATH" "$dir/gh" --version | grep -q '^gh version'
            touch $out
          '';

        # The hook with a pathFirst directory: a .envrc that puts a
        # different gh on PATH loads, and the pathFirst directory still
        # comes first, once, so its gh runs; it stays first after a cd
        # to a directory without a .envrc, and PATH is otherwise the
        # one the session started with.
        claude-direnv-hook-path-first =
          pkgs.runCommand "claude-direnv-hook-path-first"
            {
              nativeBuildInputs = [
                pkgs.direnv
                pkgs.jq
              ];
            }
            ''
              hook=${lib.getExe claudeDirenvHookPathFirst}
              first=${ghWrapperStandIn}/bin
              export HOME="$TMPDIR/home" XDG_STATE_HOME="$TMPDIR/state"
              export XDG_DATA_HOME="$TMPDIR/data" XDG_CONFIG_HOME="$TMPDIR/config"
              mkdir -p "$HOME" "$XDG_CONFIG_HOME"
              w=$TMPDIR/work env=$TMPDIR/session-env
              mkdir -p "$w/shell/bin" "$w/plain" "$env"
              printf '#!/bin/sh\necho shell\n' >"$w/shell/bin/gh"
              chmod +x "$w/shell/bin/gh"
              printf 'PATH_add bin\n' >"$w/shell/.envrc"
              direnv allow "$w/shell"
              basepath=$PATH

              run() { # event file payload-fields
                jq -cn --arg e "$1" "{session_id: \"sess-1\", hook_event_name: \$e} + $3" \
                  | CLAUDE_ENV_FILE="$env/$2" "$hook" >"$TMPDIR/out.json"
              }
              in_session() { # runs a command as a Bash command of the session would
                ( for f in sessionstart cwdchanged filechanged; do
                    [ -e "$env/$f" ] && eval "$(<"$env/$f")"
                  done
                  "$@" )
              }
              copies() { in_session printenv PATH | tr ':' '\n' | grep -cxF "$first"; }

              run SessionStart sessionstart "{cwd: \"$w/shell\", source: \"startup\"}"
              [ "$(in_session printenv PATH | cut -d: -f1)" = "$first" ]
              [ "$(in_session printenv PATH | cut -d: -f2)" = "$w/shell/bin" ]
              [ "$(copies)" = 1 ]
              [ "$(in_session gh)" = wrapper ]

              : >"$env/cwdchanged"; : >"$env/filechanged"
              run CwdChanged cwdchanged "{cwd: \"$w/plain\", old_cwd: \"$w/shell\", new_cwd: \"$w/plain\"}"
              [ "$(in_session printenv PATH)" = "$first:$basepath" ]
              [ "$(copies)" = 1 ]
              touch $out
            '';

        # The stacked pull request reminder: gh pr create into a
        # branch other than main, master or develop (as --base X,
        # --base=X, -B X and quoted) names the pull request and the
        # base in a PostToolUse note; a create into main, master or
        # develop, a create without a base, a create without a link
        # in its output, a gh-stack command, gh pr list, and non-JSON
        # stdin print nothing.
        claude-stack-reminder-hook =
          pkgs.runCommand "claude-stack-reminder-hook"
            {
              nativeBuildInputs = [ pkgs.jq ];
            }
            ''
              hook=${lib.getExe claudeStackReminderHook}
              call() {
                jq -cn --arg c "$1" --arg out "$2" \
                  '{session_id: "sess-1", hook_event_name: "PostToolUse",
                    tool_name: "Bash", tool_input: {command: $c},
                    tool_response: {stdout: $out, stderr: ""}}' | "$hook"
              }
              link=https://github.com/o/r/pull/12
              for c in \
                'gh pr create --base feat-a --fill' \
                'gh pr create --base=feat-a --fill' \
                'gh pr create -B feat-a --fill' \
                "cd /x && gh pr create --title t --body b --base 'feat-a'" \
                'gh pr new -Bfeat-a --fill'; do
                call "$c" "$link" | jq -e --arg l "$link" '
                  .hookSpecificOutput.hookEventName == "PostToolUse"
                  and (.hookSpecificOutput.additionalContext
                       | contains($l) and contains("feat-a") and contains("gh-stack link"))' >/dev/null
              done
              for c in \
                'gh pr create --base main --fill' \
                'gh pr create -B master --fill' \
                'gh pr create --base=develop --fill' \
                'gh pr create --fill' \
                "gh pr create --base main --title 'fix foo-Bar handling'" \
                "nix shell 'nixpkgs#gh-stack' -c gh-stack submit --base feat-a" \
                'gh pr list --base feat-a'; do
                [ -z "$(call "$c" "$link")" ]
              done
              [ -z "$(call 'gh pr create --base feat-a --fill' 'pull request create failed')" ]
              [ -z "$(echo 'not json' | "$hook")" ]
              touch $out
            '';

        # The redaction hook: a token in a Read result is replaced
        # in place with the shape kept and a note naming the rule,
        # and the Read is marked for the retry path; an approved
        # marker lets the identical Read through once and is
        # consumed; a Read without a session is redacted but not
        # marked; a token in Bash's stderr is replaced the same
        # way; a clean result, a PreToolUse payload, and non-JSON
        # stdin are silence. The token is drawn at build time and
        # checked against betterleaks first, since betterleaks drops
        # placeholder-looking strings and a token-shaped string
        # does not belong in the repository.
        claude-redact-hook =
          pkgs.runCommand "claude-redact-hook"
            {
              nativeBuildInputs = [
                pkgs.betterleaks
                pkgs.jq
              ];
            }
            ''
              hook=${lib.getExe claudeRedactHook}
              export XDG_RUNTIME_DIR="$TMPDIR/run"
              mkdir -p -m 700 "$XDG_RUNTIME_DIR"
              session=0123456789abcdef-0000-4000-8000-000000000000
              flagged=0
              for _ in 1 2 3 4 5 6 7 8; do
                tok="ghp_$(head -c 64 /dev/urandom | base64 -w0 | tr -dc 'A-Za-z0-9' | cut -c1-36)"
                n=$(printf 'token = %s\n' "$tok" | betterleaks stdin --no-banner --log-level error --report-format json --report-path - --exit-code 0 | jq 'length')
                if [ "$n" = 1 ]; then flagged=1; break; fi
              done
              [ "$flagged" = 1 ]
              read_payload=$(jq -cn --arg t "$tok" --arg s "$session" '{hook_event_name: "PostToolUse", tool_name: "Read", session_id: $s,
                tool_input: {file_path: "/x"},
                tool_response: {type: "text", file: {content: ("token = " + $t + "\nplain\n"), filePath: "/x", numLines: 2, startLine: 1, totalLines: 2}}}')
              res=$("$hook" <<<"$read_payload")
              jq -e '.hookSpecificOutput.hookEventName == "PostToolUse"' <<<"$res"
              jq -e '.hookSpecificOutput.updatedToolOutput.file.content == "token = [REDACTED:github-pat]\nplain\n"' <<<"$res"
              jq -e '.hookSpecificOutput.updatedToolOutput.file.numLines == 2' <<<"$res"
              jq -e '.hookSpecificOutput.additionalContext | test("redacted 1 span in this Read result: github-pat")' <<<"$res"
              jq -e '.hookSpecificOutput.additionalContext | test("re-issue this identical call")' <<<"$res"
              key=$(jq -c '{tool_name, tool_input}' <<<"$read_payload" | sha256sum | cut -c1-64)
              marker="$XDG_RUNTIME_DIR/claude-redact/redacted/01234567-$key"
              jq -e '.count == "1" and .rules == "github-pat"' "$marker"
              # The user allowed: the approved marker lets the identical Read through once.
              approved="$XDG_RUNTIME_DIR/claude-redact/approved/01234567-$key"
              mkdir -p "$(dirname "$approved")"
              : > "$approved"
              [ -z "$("$hook" <<<"$read_payload")" ]
              [ ! -e "$approved" ]
              [ -n "$("$hook" <<<"$read_payload")" ]
              # No session: redacted, but no retry path is offered.
              res=$("$hook" <<<"$(jq -c 'del(.session_id)' <<<"$read_payload")")
              jq -e '.hookSpecificOutput.additionalContext | test("re-issue") | not' <<<"$res"
              # An MCP read the server already redacted: nothing to
              # replace here, but the call is marked and the model is
              # told how to ask; the key leaves out `approval`.
              mcp_payload=$(jq -cn --arg s "$session" '{hook_event_name: "PostToolUse", tool_name: "mcp__emacs__buffer-text", session_id: $s,
                tool_input: {name: "notes"},
                tool_response: [{type: "text", text: "token = [REDACTED:github-pat]\n\n[betterleaks redacted 1 span: github-pat]"}]}')
              res=$("$hook" <<<"$mcp_payload")
              jq -e '.hookSpecificOutput.updatedToolOutput == null' <<<"$res"
              jq -e '.hookSpecificOutput.additionalContext | test("re-issue this identical call")' <<<"$res"
              mkey=$(jq -c '{tool_name, tool_input}' <<<"$mcp_payload" | sha256sum | cut -c1-64)
              jq -e '.rules == "github-pat"' "$XDG_RUNTIME_DIR/claude-redact/redacted/01234567-$mkey"
              # The approved call carries `approval`; it shares the key,
              # passes through once, and consumes the marker.
              : > "$XDG_RUNTIME_DIR/claude-redact/approved/01234567-$mkey"
              approved_payload=$(jq -c --arg t "$tok" '.tool_input.approval = "x" | .tool_response = [{type: "text", text: ("token = " + $t)}]' <<<"$mcp_payload")
              [ -z "$("$hook" <<<"$approved_payload")" ]
              [ ! -e "$XDG_RUNTIME_DIR/claude-redact/approved/01234567-$mkey" ]
              # A clean MCP result stays silent.
              [ -z "$("$hook" <<<"$(jq -c '.tool_response = [{type: "text", text: "plain"}]' <<<"$mcp_payload")")" ]
              bash_payload=$(jq -cn --arg t "$tok" '{hook_event_name: "PostToolUse", tool_name: "Bash",
                tool_response: {stdout: "ok\n", stderr: ("leak " + $t + " here\n"), interrupted: false}}')
              res=$("$hook" <<<"$bash_payload")
              jq -e '.hookSpecificOutput.updatedToolOutput.stderr == "leak [REDACTED:github-pat] here\n"' <<<"$res"
              jq -e '.hookSpecificOutput.updatedToolOutput.stdout == "ok\n"' <<<"$res"
              [ -z "$("$hook" <<<'{"hook_event_name":"PostToolUse","tool_name":"Bash","tool_response":{"stdout":"hello\n","stderr":""}}')" ]
              # The base64 of an image is not scanned: a token inside it
              # is no finding.
              image_payload=$(jq -cn --arg t "$tok" '{hook_event_name: "PostToolUse", tool_name: "Read",
                tool_input: {file_path: "/frame.png"},
                tool_response: {type: "image", file: {base64: ("token = " + $t), type: "image/png", originalSize: 9}}}')
              [ -z "$("$hook" <<<"$image_payload")" ]
              # The key of a Read of an existing file carries its bytes:
              # once the file changes, the marker of its old bytes does
              # not cover it.
              printf 'token = %s\n' "$tok" > "$TMPDIR/real"
              file_payload=$(jq -c --arg p "$TMPDIR/real" '.tool_input.file_path = $p | .tool_response.file.filePath = $p' <<<"$read_payload")
              res=$("$hook" <<<"$file_payload")
              jq -e '.hookSpecificOutput.additionalContext | test("re-issue this identical call")' <<<"$res"
              fkey=$(jq -c --arg h "$(sha256sum < "$TMPDIR/real" | cut -c1-64)" '{tool_name, tool_input} + {content_sha256: $h}' <<<"$file_payload" | sha256sum | cut -c1-64)
              [ -e "$XDG_RUNTIME_DIR/claude-redact/redacted/01234567-$fkey" ]
              [ ! -e "$XDG_RUNTIME_DIR/claude-redact/redacted/01234567-$(jq -c '{tool_name, tool_input}' <<<"$file_payload" | sha256sum | cut -c1-64)" ]
              [ -z "$("$hook" <<<'{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/x"}}')" ]
              [ -z "$(echo 'not json' | "$hook")" ]
              touch $out
            '';

        # The reveal hook: a Read with no marker is none of its
        # business; a marked Read with no answerer attached is a
        # deny naming the spool; with an answerer, allow writes the
        # approved marker and abstains, an approved Read is left
        # alone, and deny with a reason reaches the model; non-JSON
        # stdin is silence.
        claude-reveal-hook =
          pkgs.runCommand "claude-reveal-hook"
            {
              nativeBuildInputs = [ pkgs.jq ];
            }
            ''
              hook=${lib.getExe claudeRevealHook}
              export XDG_RUNTIME_DIR="$TMPDIR/run"
              spool="$XDG_RUNTIME_DIR/claude-consent"
              mkdir -p -m 700 "$XDG_RUNTIME_DIR"
              mkdir -p "$spool/handlers" "$spool/pending" "$spool/answers"
              mkdir -p "$XDG_RUNTIME_DIR/claude-redact/redacted" "$XDG_RUNTIME_DIR/claude-redact/approved"
              session=0123456789abcdef-0000-4000-8000-000000000000
              payload=$(jq -cn --arg s "$session" '{session_id: $s, hook_event_name: "PreToolUse", tool_name: "Read", tool_input: {file_path: "/x"}, cwd: "/proj"}')
              key=$(jq -c '{tool_name, tool_input}' <<<"$payload" | sha256sum | cut -c1-64)
              redacted="$XDG_RUNTIME_DIR/claude-redact/redacted/01234567-$key"
              approved="$XDG_RUNTIME_DIR/claude-redact/approved/01234567-$key"
              decision() { jq -r .hookSpecificOutput.permissionDecision <<<"$1"; }
              reason() { jq -r .hookSpecificOutput.permissionDecisionReason <<<"$1"; }
              # Never redacted: silence.
              [ -z "$("$hook" <<<"$payload")" ]
              # Redacted before, nobody to ask: the redacted view stands.
              jq -cn '{count: 1, rules: "github-pat"}' > "$redacted"
              res=$("$hook" <<<"$payload")
              [ "$(decision "$res")" = deny ]
              reason "$res" | grep -q 'no answerer'
              [ ! -e "$approved" ]
              # An answerer is attached.
              sleep 120 & sleeper=$!
              jq -cn --argjson p "$sleeper" '{name: "test", pid: $p}' > "$spool/handlers/test.json"
              answer() { # $1 = value, $2 = text; answers the first pending prompt
                for _ in $(seq 1 100); do
                  f=$(find "$spool/pending" -name '*.json' | head -1)
                  if [ -n "$f" ]; then
                    [ "$(jq -r .prompt.title "$f")" = "Reveal redacted text to the model" ]
                    [ "$(jq -r '.hook.tool_input.file_path // .hook.tool_input.name' "$f")" = "$target" ]
                    id=$(jq -r .id "$f")
                    jq -cn --arg id "$id" --arg v "$1" --arg t "$2" '{id: $id, value: $v} + (if $t == "" then {} else {text: $t} end)' > "$spool/answers/$id.json.tmp"
                    mv "$spool/answers/$id.json.tmp" "$spool/answers/$id.json"
                    exit 0
                  fi
                  sleep 0.1
                done
                exit 1
              }
              target=/x
              # Allow: the approval is recorded and the hook abstains.
              (answer allow "") & answerer=$!
              [ -z "$("$hook" <<<"$payload")" ]
              wait $answerer
              [ -e "$approved" ]
              # An approved Read still pending consumption is left alone.
              [ -z "$("$hook" <<<"$payload")" ]
              rm "$approved"
              # Deny with a reason: the reason reaches the model.
              (answer deny "not now") & answerer=$!
              res=$("$hook" <<<"$payload")
              wait $answerer
              [ "$(decision "$res")" = deny ]
              reason "$res" | grep -q 'kept the text redacted: not now'
              [ ! -e "$approved" ]
              # The key of an existing file carries its path and its bytes:
              # a marker for its old bytes does not cover new ones, and a
              # marker for the same bytes at another path does not either.
              printf 'one\n' > "$TMPDIR/frame"
              printf 'one\n' > "$TMPDIR/other"
              fpayload=$(jq -c --arg p "$TMPDIR/frame" '.tool_input.file_path = $p' <<<"$payload")
              fkey() { jq -c --arg h "$(sha256sum < "$2" | cut -c1-64)" --arg p "$2" '{tool_name, tool_input: (.tool_input | .file_path = $p)} + {content_sha256: $h}' <<<"$1" | sha256sum | cut -c1-64; }
              jq -cn '{count: 1, rules: "github-pat"}' > "$XDG_RUNTIME_DIR/claude-redact/redacted/01234567-$(fkey "$fpayload" "$TMPDIR/other")"
              [ -z "$("$hook" <<<"$fpayload")" ]
              jq -cn '{count: 1, rules: "github-pat"}' > "$XDG_RUNTIME_DIR/claude-redact/redacted/01234567-$(fkey "$fpayload" "$TMPDIR/frame")"
              target="$TMPDIR/frame"
              (answer deny "") & answerer=$!
              res=$("$hook" <<<"$fpayload")
              wait $answerer
              [ "$(decision "$res")" = deny ]
              printf 'two\n' > "$TMPDIR/frame"
              [ -z "$("$hook" <<<"$fpayload")" ]
              # An MCP read: allow also writes a token file and adds the
              # token to the call as `approval`, with no decision.
              target=notes
              mcp=$(jq -cn --arg s "$session" '{session_id: $s, hook_event_name: "PreToolUse", tool_name: "mcp__emacs__buffer-text", tool_input: {name: "notes"}, cwd: "/proj"}')
              mkey=$(jq -c '{tool_name, tool_input}' <<<"$mcp" | sha256sum | cut -c1-64)
              jq -cn '{count: "some", rules: "github-pat"}' > "$XDG_RUNTIME_DIR/claude-redact/redacted/01234567-$mkey"
              (answer allow "") & answerer=$!
              res=$("$hook" <<<"$mcp")
              wait $answerer
              jq -e '.hookSpecificOutput.permissionDecision == null' <<<"$res"
              jq -e '.hookSpecificOutput.updatedInput.name == "notes"' <<<"$res"
              token=$(jq -r .hookSpecificOutput.updatedInput.approval <<<"$res")
              [ "''${#token}" -ge 32 ]
              [ -e "$XDG_RUNTIME_DIR/claude-redact/mcp-approved/$token" ]
              [ -e "$XDG_RUNTIME_DIR/claude-redact/approved/01234567-$mkey" ]
              # A tool outside the three is none of its business.
              [ -z "$("$hook" <<<"$(jq -c '.tool_name = "mcp__emacs__context"' <<<"$mcp")")" ]
              kill $sleeper
              # Garbage in: nothing out.
              [ -z "$(echo 'not json' | "$hook")" ]
              touch $out
            '';

        # The leak guard against made-up names: pushes and gh writes
        # that name a repository of the account, a hostname, a home path
        # or a personal email are denied with the term and where it is;
        # clean ones, exempt targets, flake.lock dependencies and local
        # remotes pass; the pre-push hook fails on a leak. Then the
        # wrapper the module registers, with the policy baked in, denies
        # and passes the same way.
        claude-leak-guard =
          let
            guard = workbench.mkClaudeLeakGuard {
              inherit pkgs;
              policy = pkgs.writeText "policy.json" (
                builtins.toJSON {
                  account = "alice";
                  repoNames = [ "alice-secret-tool" ];
                  terms.hostname = [ "alice-desktop-1" ];
                }
              );
            };
          in
          pkgs.runCommand "claude-leak-guard"
            {
              nativeBuildInputs = [
                pkgs.python3
                pkgs.git
                pkgs.jq
              ];
            }
            ''
              export HOME=$TMPDIR
              python3 ${self}/tests/hooks/test_claude_leak_guard.py ${guard}
              hook=${guard}/bin/claude-leak-guard-hook
              call() { jq -cn --arg c "$1" '{session_id: "s", cwd: "/", tool_name: "Bash", tool_input: {command: $c}}'; }
              res=$(call "gh pr create -R some-org/tool --title x --body 'on alice-desktop-1'" | "$hook")
              [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"$res")" = deny ]
              [ -z "$(call "gh pr create -R some-org/tool --title x --body ok" | "$hook")" ]
              [ -z "$(call 'ls -la' | "$hook")" ]
              touch $out
            '';

        codex-sandboxed-command-consent =
          pkgs.runCommand "codex-sandboxed-command-consent" { nativeBuildInputs = [ pkgs.python3 ]; }
            ''
              python3 ${self}/tests/hooks/test_codex_consent_hook.py ${lib.getExe codexConsentHook}
              touch $out
            '';

        # The consent hook end to end against the tool: abstention
        # without a territory record and inside the territory, a
        # deny on the spool itself, `ask` when no answerer is
        # attached, the user's allow and deny (with reason)
        # couriered back while an answerer is registered, the
        # self-answered deny at the deadline, and silence on
        # non-JSON stdin.
        emacs-claude-consent-hook =
          pkgs.runCommand "emacs-claude-consent-hook"
            {
              nativeBuildInputs = [ pkgs.jq ];
            }
            ''
              hook=${lib.getExe emacsClaudeConsentHook}
              export XDG_RUNTIME_DIR="$TMPDIR/run"
              spool="$XDG_RUNTIME_DIR/claude-consent"
              mkdir -p -m 700 "$XDG_RUNTIME_DIR"
              mkdir -p "$spool/territory" "$spool/handlers" "$spool/pending" "$spool/answers"
              session=0123456789abcdef-0000-4000-8000-000000000000
              call() { jq -cn --arg s "$session" --arg f "$1" '{session_id: $s, hook_event_name: "PreToolUse", tool_name: "Write", tool_input: {file_path: $f, content: "x"}, cwd: "/proj"}'; }
              decision() { jq -r .hookSpecificOutput.permissionDecision <<<"$1"; }
              reason() { jq -r .hookSpecificOutput.permissionDecisionReason <<<"$1"; }
              record() { jq -cn --argjson d "$1" '{agent_id: "01234567", roots: ["/proj"], deadline: $d, name: "fix the frob"}' > "$spool/territory/01234567.json"; }
              # No territory record: stock behavior.
              [ -z "$(call /elsewhere/x | "$hook")" ]
              record 5
              # In territory: the sandbox accepts it, the hook says nothing.
              [ -z "$(call /proj/sub/x | "$hook")" ]
              [ -z "$(call sub/x | "$hook")" ]
              # The spool is never territory.
              res=$(call "$spool/pending/y.json" | "$hook")
              [ "$(decision "$res")" = deny ]
              # No answerer attached: a plain allow/deny falls back to the CLI's prompt.
              res=$(call /elsewhere/x | "$hook")
              [ "$(decision "$res")" = ask ]
              reason "$res" | grep -q 'outside this session'
              [ -z "$(ls "$spool/pending")" ]
              # An answerer is attached: the answer is couriered back.
              sleep 120 & sleeper=$!
              jq -cn --argjson p "$sleeper" '{name: "test", pid: $p}' > "$spool/handlers/test.json"
              answer() { # $1 = value, $2 = text; answers the first pending prompt
                for _ in $(seq 1 100); do
                  f=$(find "$spool/pending" -name '*.json' | head -1)
                  if [ -n "$f" ]; then
                    [ "$(jq -r .prompt.title "$f")" = "Write outside territory" ]
                    [ "$(jq -r .mode "$f")" = blocking ]
                    [ "$(jq -r .territory.name "$f")" = "fix the frob" ]
                    [ "$(jq -r .hook.tool_input.file_path "$f")" = /elsewhere/x ]
                    id=$(jq -r .id "$f")
                    jq -cn --arg id "$id" --arg v "$1" --arg t "$2" '{id: $id, value: $v} + (if $t == "" then {} else {text: $t} end)' > "$spool/answers/$id.json.tmp"
                    mv "$spool/answers/$id.json.tmp" "$spool/answers/$id.json"
                    exit 0
                  fi
                  sleep 0.1
                done
                exit 1
              }
              (answer deny "wrong repo") & answerer=$!
              res=$(call /elsewhere/x | "$hook")
              wait $answerer
              [ "$(decision "$res")" = deny ]
              [ "$(reason "$res")" = "denied by the user: wrong repo" ]
              (answer allow "") & answerer=$!
              res=$(call /elsewhere/x | "$hook")
              wait $answerer
              [ "$(decision "$res")" = allow ]
              [ "$(reason "$res")" = "approved by the user" ]
              [ -z "$(ls "$spool/pending")" ]
              [ -z "$(ls "$spool/answers")" ]
              # Nobody answers: the hook self-denies at the record's deadline.
              record 1
              res=$(call /elsewhere/x | "$hook")
              [ "$(decision "$res")" = deny ]
              reason "$res" | grep -q 'timed out after 1s'
              kill $sleeper
              # Garbage in: nothing out.
              [ -z "$(echo 'not json' | "$hook")" ]
              [ -z "$(call /elsewhere/x | env -u XDG_RUNTIME_DIR "$hook")" ]
              touch $out
            '';
      };
      # The category and the description of each check above.
      caisson.checks =
        let
          check = category: description: { inherit category description; };
        in
        {
          treefmt = check "format" "the Nix files are formatted with nixfmt and the Rust files with rustfmt";
          landlock-shim-vm = check "vm" "the Landlock shim keeps the filesystem compatible in an independent guest kernel";
          microvm-home-manager-module = check "build" "the microvm home-manager module installs the plugin, the MCP servers and the sandbox modules each kind and instance calls for, and refuses kinds it cannot serve";
          agent-sandbox-compose = check "build" "the sandbox CLI composes the profile from the registry and the parts of a real home-manager configuration, and activation merges it into the Claude Code settings";
          home-manager-module = check "build" "the activation package of a home-manager configuration with this layer and the editor builds";
          emacs-integration-selective = check "build" "the Emacs integration reaches OpenCode, which is switched on, and none of it reaches Codex, which is switched off";
          codex-profile-catalog = check "build" "Codex reads the profile catalog the codex module declares";
          agent-config-home-manager = check "build" "the agents read the configuration the home-manager modules declare, merged into the files already there";
          agent-sandbox-agents = check "build" "Codex, OpenCode and Claude Code run inside the profile and reach the Emacs bridge only through the socket of the run";
          agent-shell-vm = check "vm" "a graphical Emacs drives a sandboxed OpenCode through agent-shell, and OpenCode calls back into that Emacs over the MCP server";
          github-keyring-vm = check "vm" "the sandbox reaches GitHub with the token of the keyring through its lifecycle";
          fuse-vm = check "vm" "a sandboxed command mounts a FUSE filesystem in its sandbox through the broker, which refuses mounts over what the sandbox hides or guards";
          ai-commit-ert = check "build" "the ERT tests of ai-commit pass";
          semantic-finder-ert = check "build" "the ERT tests of the server-free surface of semantic-finder pass";
          claude-queue-ert = check "build" "the ERT tests of claude-queue pass";
          gh-review-claude-ert = check "build" "the ERT tests of gh-review-claude pass against a fake claude CLI";
          claude-consent-ert = check "build" "the ERT tests of the consent prompts of claude-queue pass";
          mcp-tools-ert = check "build" "the MCP agent tools register and run against the full init";
          collab-comments-ert = check "build" "the collab-comments integration passes its ERT tests against the full init";
          claude-push-pr-check-hook = check "build" "the push PR-state hook denies a push once, lets the identical re-issue through and stays silent on everything else";
          claude-leak-guard = check "build" "the leak guard denies a push or a gh write that names a repository of the account outside its flake.lock dependencies, a hostname, a home path or a personal email, says where, and lets clean, exempt and local ones through";
          claude-tic-check-table = check "build" "each regex table entry with an ignore pattern fires on its positive sentences and stays silent on what its ignore pattern removes";
          claude-tic-check-judge = check "build" "the tic-check hooks route each write to the judge dimensions it calls for and report the scores as context";
          claude-direnv-hook = check "build" "the direnv hook loads, reloads and unloads the environment of a session as it changes directory and its .envrc changes, and keeps PATH clear of its tools";
          agent-sandbox-path-first = check "build" "the agent-sandbox module hands the direnv hook the directory of its ssh, bwrap and gh wrappers";
          claude-direnv-hook-path-first = check "build" "the direnv hook keeps its pathFirst directories at the front of PATH, once each, ahead of what a .envrc adds";
          claude-pr-origin-hook = check "build" "the pull-request origin hook records each link that gh pr create and gh-stack print, and nothing else";
          claude-stack-reminder-hook = check "build" "the stack reminder hook names GitHub stacks after gh pr create opens a pull request into a branch other than main, master or develop, and stays silent on everything else";
          claude-redact-hook = check "build" "the redact hook replaces a token in a tool result and marks the read for the reveal hook";
          claude-reveal-hook = check "build" "the reveal hook lets a marked read through only with the answer of the user";
          codex-sandboxed-command-consent = check "build" "the consent hook of Codex decides commands under the agent-sandbox profile as its tests expect";
          emacs-claude-consent-hook = check "build" "the consent hook couriers the decision of the user through the spool and denies at the deadline when nobody answers";
        };
      treefmt.programs.nixfmt.enable = true;
      treefmt.programs.rustfmt = {
        enable = true;
        edition = "2024";
      };
    };
}
