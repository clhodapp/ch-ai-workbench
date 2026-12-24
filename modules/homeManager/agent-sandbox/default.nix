# SPDX-License-Identifier: MIT
#
# Home-manager half of agent-sandbox: declares named sandbox
# *modules* (what one kind of tooling needs inside Claude Code's native
# sandbox), compiles each into a part, emits the parts plus a registry
# under $XDG_CONFIG_HOME/agent-sandbox/, and deploys the CLI and the
# skills-dir plugin. The *profile* is every declared module except those
# only agents add (`agents.<name>.modules`). The build composes it with
# the CLI (`agent-sandbox profile`), and activation merges it into
# ~/.claude/settings.json through the claude-code module's settings
# merger, so every Claude Code session of the user runs inside it, in
# whatever directory it starts. `agent-sandbox run` runs OpenCode and
# Codex inside the profile plus the agent's own modules. No value of the
# profile depends on a checkout.
#
# Upstream references; check these when a Claude Code update changes
# sandbox behavior or before emitting new keys:
#
#   https://code.claude.com/docs/en/settings-reference   (canonical key
#     names, nesting, and scopes; every key this module emits was
#     audited against it 2026-08-22, all exact)
#   https://code.claude.com/docs/en/sandboxing           (behavior,
#     platform setup, security notes)
#   https://code.claude.com/docs/en/env-vars             (env-in-settings
#     semantics the fragments lean on: launch-independent, live-applied
#     on save, removals only at next launch, no $VAR expansion)
#
# Design facts this module encodes (spike-verified 2026-08-22):
#
# - `failIfUnavailable = true` is mandatory: without it, sandbox *init*
#   failure silently disables sandboxing for the whole session
#   (fail-open); `allowUnsandboxedCommands = false` does not cover init
#   failure. The CLI's composer emits both in every profile.
# - Rules are passed through the exec environment: fragments have a hard
#   size ceiling (~128KB single-string). The composer refuses a
#   composition past a conservative 100KB, and each part's build fails
#   if the part alone is past it.
# - The Bash tool follows $SHELL (documented: tools-reference sources
#   rc files "depending on your shell", snapshot at session start), so
#   the profile pins env.SHELL, through the documented env
#   mechanism, to the base part's non-interactive bash or to the socket
#   shell that enforces the unix-socket allowlist. Claude Code takes
#   $SHELL only when its file name is bash or zsh, so every shell
#   pinned there is named one of those.
#
# The profile sets no PATH: sandboxed commands run with the PATH the
# Claude Code process has, the user's profile, plus what the direnv hook
# of the claude-code module loads. The sandbox runtime finds bubblewrap
# and socat there, so this module installs runtime.sandboxTools into the
# user's profile, together with the wrappers that act only inside a
# sandbox of the profile and exec the real tool everywhere else: ssh, gh (with
# githubKeyring), bwrap, and a stub per trusted executable. Where the
# claude-code module is imported, the ssh, gh and bwrap wrappers also go
# into one directory that its direnv hook keeps at the front of PATH, so
# a development shell's ssh or gh does not run in their place.
#
# Trusted executables run outside the sandbox as socket-activated
# systemd user services; a granting module puts the socket in the
# allowlist (docs/development/agent-sandbox.md, "Trusted executables").
#
# This layer's packages (the CLI, its plugin, the Landlock shim, the
# trusted-exec stub and service) reach
# the module through its package overlay, which puts them under
# `pkgs.ch-ai-workbench` in the evaluation: a caisson consumer that
# lists this flake in `projects` applies it by default
# (`ch-ai-workbench/default`), and any other applies `overlays.default`
# to the package set its home-manager configuration evaluates with.
{ ... }:
{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  cfg = config.ch-ai-workbench.agent-sandbox;

  # The wrappers of the profile, alone in one directory, which the
  # direnv hook of the claude-code module keeps at the front of PATH: a
  # development shell that provides ssh, gh or bwrap puts its directory
  # ahead of the profile, and its plain tool would run instead.
  wrapperDir = pkgs.symlinkJoin {
    name = "agent-sandbox-wrappers";
    paths = [
      sshWrapper
      devicesBwrap
    ]
    ++ lib.optional githubKeyringEnabled githubCli;
  };

  # One of this layer's packages, from the evaluation's package set.
  workbenchPackage =
    name:
    pkgs.ch-ai-workbench.${name} or (throw ''
      ch-ai-workbench.agent-sandbox needs pkgs.ch-ai-workbench.${name}:
      apply ch-ai-workbench's package overlay (`overlays.default`; a
      caisson consumer lists the flake in `projects`) to the package set
      this home-manager configuration evaluates with.
    '');

  githubTokenName = "github-auth-token";
  udevMonitorEnabled = lib.any (module: module.udevMonitor) (lib.attrValues cfg.modules);
  udevMonitorBridge = pkgs.ch-ai-workbench.udev-monitor-bridge;
  udevMonitorSocket = "${config.xdg.stateHome}/agent-sandbox/udev-monitor.sock";
  fuseEnabled = lib.any (module: module.fuse) (lib.attrValues cfg.modules);
  fuseBroker = workbenchPackage "fuse-mount-broker";
  fuseSocket = "${config.xdg.stateHome}/agent-sandbox/fuse.sock";
  # The variable a module with fuse sets in the fragment env; the bwrap
  # wrapper binds the broker's fusermount3 into a sandbox only where it
  # is set.
  fuseEnvVar = "AGENT_SANDBOX_FUSE";
  # The broker's fusermount3, with the socket it asks.
  fusermountStub =
    pkgs.runCommand "agent-sandbox-fusermount"
      {
        nativeBuildInputs = [ pkgs.makeBinaryWrapper ];
      }
      ''
        makeWrapper ${fuseBroker}/bin/fusermount3 "$out/bin/fusermount3" \
          --set AGENT_SANDBOX_FUSE_SOCKET ${lib.escapeShellArg fuseSocket}
      '';
  githubKeyringEnabled = lib.any (module: module.githubKeyring) (lib.attrValues cfg.modules);
  # The variable a module with githubKeyring sets in the fragment env;
  # the gh wrapper asks the broker for a token only where it is set.
  githubKeyringEnvVar = "AGENT_SANDBOX_GITHUB_KEYRING";
  ghPackage = if config.programs.gh.enable then config.programs.gh.package else pkgs.gh;
  githubTokenProgram = pkgs.writeShellScript "agent-sandbox-github-token" ''
    # The broker must not forward caller-controlled gh options or commands.
    if [ "$#" -ne 0 ]; then
      echo 'github-auth-token accepts no arguments' >&2
      exit 64
    fi
    if [ -z "''${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -n "''${XDG_RUNTIME_DIR:-}" ]; then
      export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
    fi
    exec ${lib.getExe ghPackage} auth token --hostname github.com
  '';
  # The global git config of a module with githubKeyring, which the
  # module names in GIT_CONFIG_GLOBAL. It includes the user's global git
  # config and makes gh the credential helper for github.com, so git over
  # HTTPS authenticates with the token the broker gives gh. The sandbox
  # hides the user's SSH key, so the url rewrites send fetches and pushes
  # for SSH remote URLs on github.com over HTTPS.
  githubGitConfig = pkgs.writeTextDir "share/agent-sandbox/github-gitconfig" ''
    [include]
    	path = ${config.home.homeDirectory}/.gitconfig
    	path = ${config.xdg.configHome}/git/config
    [url "https://github.com/"]
    	insteadOf = git@github.com:
    	insteadOf = ssh://git@github.com/
    [credential "https://github.com"]
    	helper =
    	helper = !gh auth git-credential
    [credential "https://gist.github.com"]
    	helper =
    	helper = !gh auth git-credential
  '';
  githubGitConfigFile = "${githubGitConfig}/share/agent-sandbox/github-gitconfig";
  # Bash that sets `real` to the first `name` on PATH that is not the
  # wrapper running it, or to `fallback` when PATH has none: a wrapper
  # hands off to the tool a development shell provides when there is
  # one, and to the profile's otherwise. The direnv hook puts the
  # wrappers ahead of both, and a copy of the same wrapper elsewhere on
  # PATH is the same file, so the search skips it.
  realOnPath = name: fallback: ''
    real=
    IFS=: read -ra dirs <<<"$PATH"
    for dir in "''${dirs[@]}"; do
      if [ -x "$dir/${name}" ] && ! [ "$dir/${name}" -ef "''${BASH_SOURCE[0]}" ]; then
        real=$dir/${name}
        break
      fi
    done
    if [ -z "$real" ]; then
      real=${fallback}
    fi
  '';
  # The gh in the profile. Where the session's fragment sets
  # githubKeyringEnvVar it takes the token from the broker; everywhere
  # else it runs gh unchanged. The variable selects the route, and the
  # socket grant decides whether the broker answers. The gh it runs is
  # the next one on PATH, so a development shell's gh gets the token.
  githubCli = pkgs.writeShellScriptBin "gh" ''
    if [ "''${${githubKeyringEnvVar}:-}" = 1 ] && [ -z "''${GH_TOKEN:-}''${GITHUB_TOKEN:-}" ]; then
      case "''${1:-}" in
        --version|version|help|--help|completion) ;;
        *)
          if ! token=$(${
            trustedStub githubTokenName cfg.trustedExecutables.${githubTokenName}
          }/bin/${githubTokenName} </dev/null); then
            echo 'gh: sandbox credential broker failed; check agent-sandbox-trusted-github-auth-token.socket' >&2
            exit 1
          fi
          if [ -z "$token" ]; then
            echo 'gh: sandbox credential broker returned an empty token' >&2
            exit 1
          fi
          export GH_TOKEN="$token"
          ;;
      esac
    fi
    ${realOnPath "gh" (lib.getExe ghPackage)}
    exec "$real" "$@"
  '';

  # An `ssh` that redirects config to the owned creds copy. Inside the
  # sandbox, ssh rejects the store-symlinked ~/.ssh/config ("Bad owner or
  # permissions": the userns maps its root owner to nobody). Activation,
  # the session-start hook and `agent-sandbox run` write an owned copy to
  # $XDG_STATE_HOME/agent-sandbox/creds/ssh_config. Inside a sandbox
  # (SANDBOX_RUNTIME set) this wrapper points ssh at it with -F, then
  # passes through every argument the sandbox's injected GIT_SSH_COMMAND
  # supplies (the CONNECT ProxyCommand included): git invokes `ssh` by
  # bare name, and the profile's ssh is this wrapper. Outside the
  # sandbox, or without the copy, it runs the real ssh unchanged.
  sshWrapper = pkgs.writeShellScriptBin "ssh" ''
    ${realOnPath "ssh" "${cfg.runtime.opensshPackage}/bin/ssh"}
    transport=()
    if [ -n "''${AGENT_SANDBOX_CODEX_POLICY:-}" ]; then
      # OpenSSH does not consume HTTP_PROXY. Codex's isolated network
      # namespace reaches approved hosts through this local CONNECT proxy.
      proxy=''${HTTPS_PROXY:-''${HTTP_PROXY:-}}
      authority=''${proxy#http://}
      host=''${authority%:*}
      port=''${authority##*:}
      case "$host" in
        localhost|127.0.0.1) ;;
        *) echo "agent-sandbox: native SSH requires its loopback HTTP proxy" >&2; exit 2 ;;
      esac
      case "$port" in
        ""|*[!0-9]*) echo "agent-sandbox: invalid native SSH proxy port" >&2; exit 2 ;;
      esac
      transport=(-o "ProxyCommand=${pkgs.socat}/bin/socat - PROXY:$host:%h:%p,proxyport=$port")
    fi
    cfgfile=${lib.escapeShellArg credsSshConfig}
    if [ -n "''${SANDBOX_RUNTIME:-}" ] && [ -f "$cfgfile" ]; then
      exec "$real" -F "$cfgfile" "''${transport[@]}" "$@"
    fi
    exec "$real" "''${transport[@]}" "$@"
  '';

  # The user's agent-sandbox state, which the profile write-guards: the
  # owned credential copies, the record of what was applied to Codex's
  # configuration, and the sockets of trusted executables.
  stateDir = "${config.xdg.stateHome}/agent-sandbox";
  credsSshConfig = "${stateDir}/creds/${cfg.credentials.ssh-config.target}";
  # Scratch that sandboxed commands write, outside the guarded state.
  cacheDir = "${config.xdg.cacheHome}/agent-sandbox";

  runtimeShell = "${cfg.runtime.shellPackage}${cfg.runtime.shellPackage.shellPath}";

  landlockShim = workbenchPackage "landlock-shim";
  nativeSocketBoundary = pkgs.writeShellScript "agent-sandbox-native-socket-boundary" ''
    exec ${cfg.package}/bin/agent-sandbox codex-socket-boundary \
      --landlock ${landlockShim}/bin/landlock-shim -- "$@"
  '';

  # Older native launchers read the bwrap path from their protected policy.
  # This adapter updates private temporary mounts at the next command boundary.
  nativeTmpBwrap = pkgs.writeShellScript "agent-sandbox-native-tmp-bwrap" ''
    export AGENT_SANDBOX_NATIVE_BWRAP_ACTIVE=1
    exec ${cfg.package}/bin/agent-sandbox codex-temp-bwrap \
      --bwrap ${devicesBwrap}/bin/bwrap \
      --policy "$AGENT_SANDBOX_CODEX_POLICY" -- "$@"
  '';

  # The env variable that carries a composed unix-socket allowlist to the
  # socket shell; the CLI's composer writes it (SOCKETS_ENV_VAR there).
  socketsEnvVar = "AGENT_SANDBOX_UNIX_SOCKETS";

  # The SHELL of a profile whose modules declare unix sockets. It narrows connect() back to the composed allowlist with
  # Landlock before exec'ing the base bash: upstream's Linux seccomp
  # filter is all-or-nothing, so the fragment opens it
  # (allowAllUnixSockets) and this layer re-narrows. That is a real reach
  # barrier (it bounds which host services sandboxed code can talk to).
  # Strictly narrowing, upstream enforcement untouched, ABI-gated so
  # older kernels degrade to upstream's enforcement instead of breaking.
  # Retirable if upstream adds path-scoped Linux support
  # (anthropics/claude-code#44180).
  #
  # The allowlist arrives one path per line in the settings env, because
  # the list is composed after this script is built (a whole agent's run
  # adds its own modules and the socket of its Emacs MCP server). The
  # settings files are write-guarded at the
  # sandbox and permission layers, and a Landlock domain only narrows
  # once applied, so a command cannot widen the list for itself or its
  # children. The shim treats an empty list as "no socket narrowing", so
  # an empty variable here refuses to run rather than opening every
  # socket.
  #
  # The narrowing applies only in sandbox context, detected by the
  # SANDBOX_RUNTIME marker the sandbox sets for every sandboxed command:
  # the same SHELL also reaches unsandboxed and excludedCommands runs,
  # which must keep escaping. Misdetection therefore fails open into
  # exactly the state the fragment already declares upstream, and never
  # into breaking an escape hatch.
  #
  # The script's file name is `bash`: Claude Code runs Bash commands in
  # $SHELL only when its file name is bash or zsh, and otherwise in a
  # bash or zsh it finds itself, which would skip the narrowing.
  #
  # srt runs each command as `SHELL -c "SHELL -c 'SCRIPT'"`. SCRIPT
  # starts socat relays from the sandbox's loopback proxy ports to the
  # proxy's unix socket, waits for them to listen, and then evals the
  # command. The relays connect to that socket for every request, and
  # its path is not in the allowlist, so Landlock applies to the command
  # only, after the relays have started. The outer layer is recognized
  # when its script is exactly `$0 -c '...'` with srt's '"'"' quoting,
  # and runs the inner script directly. The inner layer is split after
  # the first line that starts `unset _srt_since`, which ends srt's relay
  # preamble and names only variables. The preamble must start with the
  # relay, or with the `_srt_sock=` assignment that Claude Code 2.1.337
  # puts before it, and must not eval anything. Any other script runs
  # whole under Landlock, so an unrecognized srt keeps the narrowing and
  # loses only the proxy.
  socketShell = "${socketShellPackage}/bin/bash";
  socketShellPackage = pkgs.writeTextFile {
    name = "agent-sandbox-socket-shell";
    destination = "/bin/bash";
    executable = true;
    text = ''
      #!${pkgs.runtimeShell}
    ''
    + socketShellBody;
  };
  socketShellBody = ''
    if [ -n "''${SANDBOX_RUNTIME:-}" ]; then
      if [ -z "''${${socketsEnvVar}:-}" ]; then
        echo "agent-sandbox: ${socketsEnvVar} is empty, so the unix-socket allowlist cannot be enforced; refusing to run" >&2
        exit 2
      fi
      allow=()
      while IFS= read -r socket; do
        if [ -n "$socket" ]; then
          allow+=(--allow "$socket")
        fi
      done <<<"''$${socketsEnvVar}"
      narrow=(${landlockShim}/bin/landlock-shim "''${allow[@]}"
        --socket-fallback ${cfg.runtime.landlock.socketFallback} --)
      if [ "$#" -eq 2 ] && [ "$1" = -c ]; then
        script=$2
        prefix="$0 -c '"
        escape="'\"'\"'"
        if [[ $script == "$prefix"*"'" ]]; then
          inner=''${script#"$prefix"}
          inner=''${inner%"'"}
          if [[ ''${inner//"$escape"/} != *"'"* ]]; then
            exec "$0" -c "''${inner//"$escape"/"'"}"
          fi
        fi
        unset_start=$'\nunset _srt_since '
        if [[ ($script == "{ socat TCP"* || $script == "_srt_sock="*) && $script == *"$unset_start"* ]]; then
          rest=''${script#*"$unset_start"}
          if [[ $rest == *$'\n'* ]]; then
            unset_names=''${rest%%$'\n'*}
            relays=''${script%%"$unset_start"*}$unset_start$unset_names$'\n'
            command=''${rest#*$'\n'}
            if [[ $unset_names =~ ^[_a-z\ ]+$ && $relays != *eval* ]]; then
              exec ${runtimeShell} -c "$relays"'"$@"' agent-sandbox-relays \
                "''${narrow[@]}" ${runtimeShell} -c "$command"
            fi
          fi
        fi
      fi
      exec "''${narrow[@]}" ${runtimeShell} "$@"
    fi
    exec ${runtimeShell} "$@"
  '';

  # The env variable that carries a composed device list to the bwrap
  # wrapper; the CLI's composer writes it (DEVICES_ENV_VAR there).
  devicesEnvVar = "AGENT_SANDBOX_DEVICES";

  # The `bwrap` of the profile, which takes priority over the one in
  # runtime.sandboxTools. Without the device list variable in the
  # environment, which every composition sets (empty when no module
  # lists a device), it execs the real bwrap unchanged. Claude Code builds each sandbox with its
  # filesystem binds first and `--dev /dev` after them. That mounts a
  # fresh /dev holding only null, zero, random, tty and a few others over
  # anything bound there. Claude Code binds allowRead and allowWrite
  # paths without device access, too. A device node therefore enters the
  # sandbox through this wrapper. It inserts `--dev-bind-try NODE NODE`
  # for every node of the composed device list right after the first
  # `--dev /dev`, then execs the real bwrap: the next one on PATH, or
  # the bubblewrap package when the wrapper shadows the profile's copy.
  # A call without
  # `--dev /dev` (Claude Code's version and feature probes) reaches that
  # bwrap unchanged.
  #
  # The list arrives one pattern per line in the settings env, like the
  # socket allowlist. The settings files are write-guarded, so a
  # sandboxed command cannot add a device. Each pattern is a shell glob
  # expanded every time a sandbox is built, so renumbered and hot-plugged
  # devices are found. A match that is a symlink binds the node it
  # resolves to, at the path of that node: libusb, for one, opens a USB
  # device at /dev/bus/usb/BBB/DDD, a path that changes whenever the
  # device re-enumerates, so a udev symlink is how a module names one
  # USB device. A pattern that matches nothing binds nothing, so a module
  # can name nodes that exist only while a driver is loaded. A match
  # that does not resolve to a character or block device under /dev is
  # skipped with a warning. A pattern outside /dev
  # makes the wrapper refuse to build the sandbox.
  #
  # The wrapper also carries the user's identity into the sandbox. A
  # homed or userdb account is not in /etc/passwd, so getpwuid inside
  # the sandbox depends on reaching nscd or systemd's userdb, and where
  # it cannot (a sandbox without those sockets) OpenSSH, for one, exits. When the uid or gid
  # is missing from /etc/passwd or /etc/group, the wrapper resolves it
  # with getent outside the sandbox, writes the file with the record
  # appended under $XDG_RUNTIME_DIR/agent-sandbox/identity, and binds it
  # read-only over the original after `--dev /dev`, which comes after
  # the binds of / that Claude Code makes.
  devicesBwrap = pkgs.writeShellScriptBin "bwrap" ''
    # Resumed chats may have the stable store PATH rather than a launch's
    # runtime-bin prefix. Keep the native post-seccomp boundary reachable
    # through this immutable launcher too.
    if [ -n "''${AGENT_SANDBOX_CODEX_POLICY:-}" ] && [ "''${AGENT_SANDBOX_NATIVE_BWRAP_ACTIVE:-}" != 1 ]; then
      for argument in "$@"; do
        if [ "$argument" = --apply-seccomp-then-exec ]; then
          exec ${cfg.package}/bin/agent-sandbox codex-bwrap --policy "$AGENT_SANDBOX_CODEX_POLICY" -- "$@"
        fi
      done
    fi
    unset AGENT_SANDBOX_NATIVE_BWRAP_ACTIVE
    ${realOnPath "bwrap" (lib.getExe' pkgs.bubblewrap "bwrap")}
    if [ -z "''${${devicesEnvVar}+set}" ]; then
      exec "$real" "$@"
    fi
    builds=false
    for argument in "$@"; do
      if [ "$argument" = /dev ]; then
        builds=true
        break
      fi
    done
    if ! $builds; then
      exec "$real" "$@"
    fi

    binds=()
    identity() {
      local database=$1 id=$2 source=/etc/$1 dir target record tmp
      if ${pkgs.gnugrep}/bin/grep -q "^[^:]*:[^:]*:$id:" "$source"; then
        return
      fi
      record=$(${pkgs.getent}/bin/getent "$database" "$id") || return
      dir=''${XDG_RUNTIME_DIR:-/run/user/$(${pkgs.coreutils}/bin/id -u)}/agent-sandbox/identity
      ${pkgs.coreutils}/bin/mkdir -p "$dir" || return
      target=$dir/$database
      tmp=$(${pkgs.coreutils}/bin/mktemp "$target.XXXXXX") || return
      { ${pkgs.coreutils}/bin/cat "$source"; printf '%s\n' "$record"; } >"$tmp" \
        && ${pkgs.coreutils}/bin/mv -f "$tmp" "$target" || { ${pkgs.coreutils}/bin/rm -f "$tmp"; return; }
      binds+=(--ro-bind "$target" "$source")
    }
    identity passwd "$(${pkgs.coreutils}/bin/id -u)"
    identity group "$(${pkgs.coreutils}/bin/id -g)"
    ${lib.optionalString fuseEnabled ''
      # A module with fuse: the broker's fusermount3 replaces every
      # fusermount the host has. nixpkgs' libfuse runs the one in
      # /run/wrappers/bin before searching PATH, and its setuid bit means
      # nothing under no_new_privs.
      if [ "''${${fuseEnvVar}-}" = 1 ]; then
        for target in /run/wrappers/bin/fusermount3 /run/wrappers/bin/fusermount \
          /usr/bin/fusermount3 /usr/bin/fusermount /bin/fusermount3 /bin/fusermount; do
          if [ -e "$target" ]; then
            binds+=(--ro-bind ${fusermountStub}/bin/fusermount3 "$target")
          fi
        done
      fi
    ''}

    shopt -s nullglob
    # The patterns arrive on fd 3, so the loop body keeps the stdin bwrap
    # was given.
    while IFS= read -r -u 3 pattern; do
      case "$pattern" in
        "") continue ;;
        /dev/*) ;;
        *)
          echo "agent-sandbox: device pattern $pattern is outside /dev; refusing to build the sandbox" >&2
          exit 2
          ;;
      esac
      IFS=
      nodes=($pattern)
      unset IFS
      for match in "''${nodes[@]}"; do
        # A literal pattern survives globbing even when nothing is there.
        if ! [ -e "$match" ]; then
          continue
        fi
        node=$(${pkgs.coreutils}/bin/readlink -f -- "$match")
        if [[ "$node" == /dev/* ]] && { [ -c "$node" ] || [ -b "$node" ]; }; then
          binds+=(--dev-bind-try "$node" "$node")
        else
          echo "agent-sandbox: $match (from device pattern $pattern) is not a device node under /dev; skipping it" >&2
        fi
      done
    done 3<<<"''$${devicesEnvVar}"

    args=()
    while [ "$#" -gt 0 ]; do
      if [ "$1" = --dev ] && [ "''${2-}" = /dev ]; then
        shift 2
        exec "$real" "''${args[@]}" --dev /dev "''${binds[@]}" "$@"
      fi
      args+=("$1")
      shift
    done
    exec "$real" "''${args[@]}"
  '';

  # What every composition gets whatever its modules: the shells and the
  # helpers the CLI runs agents with.
  basePart = pkgs.writeText "agent-sandbox-part-base.json" (
    builtins.toJSON {
      shell = runtimeShell;
      socketShell = "${socketShell}";
      # For agents that run whole inside the sandbox: the setsid that
      # gives the agent its pseudo-terminal as controlling terminal,
      # and the bwrap sandbox-runtime builds sandboxes with, which
      # binds the composed devices.
      setsid = "${pkgs.util-linux}/bin/setsid";
      bwrap = "${devicesBwrap}/bin/bwrap";
      nativeBwrap = "${nativeTmpBwrap}";
      nativeTmpRoot = "${cacheDir}/tmp";
      cli = lib.getExe cfg.package;
      configMerger = lib.getExe (workbenchPackage "agent-config");
      landlock = "${nativeSocketBoundary}";
    }
  );

  modulePart =
    name: module:
    let
      # A granted trusted executable puts its socket in the allowlist.
      # The socket is what the grant consists of: any program inside the
      # sandbox that can connect to it can speak the protocol, with or
      # without the stub in the profile.
      trustedNames = module.trustedExecutables ++ lib.optional module.githubKeyring githubTokenName;
      trusted = lib.genAttrs trustedNames (te: cfg.trustedExecutables.${te});
      # allowNix grants the daemon socket and the client-side fetcher
      # cache: nix (the client, inside the sandbox) writes
      # $XDG_CACHE_HOME/nix even though the daemon builds outside it, and
      # without the cache a sandboxed `nix build` or flake fetch fails
      # opening fetcher-cache-v*.sqlite. These promotions are the one
      # place a null option can become non-null in the part.
      withAuto =
        value: auto:
        if value == null && auto == [ ] then null else (if value == null then [ ] else value) ++ auto;
      spec = builtins.toJSON {
        inherit name;
        inherit (module)
          description
          requires
          extraAllowRead
          allowedDomains
          deniedDomains
          excludedCommands
          allowAllUnixSockets
          allowLocalBinding
          allowGit
          ;
        devices = withAuto module.devices (lib.optional module.fuse "/dev/fuse");
        allowWrite = withAuto module.allowWrite (
          lib.optional module.allowNix "${config.xdg.cacheHome}/nix"
        );
        allowUnixSockets = withAuto module.allowUnixSockets (
          lib.optional module.allowNix "/nix/var/nix/daemon-socket/socket"
          ++ map trustedSocket trustedNames
          ++ lib.optional module.udevMonitor udevMonitorSocket
          ++ lib.optional module.fuse fuseSocket
        );
        trustedExecutables =
          if trusted == { } then
            null
          else
            lib.mapAttrsToList (te: executable: {
              name = te;
              inherit (executable)
                description
                program
                args
                workingDirectory
                passEnv
                ;
              socket = trustedSocket te;
            }) trusted;
        env =
          (if module.extraEnv == null then { } else module.extraEnv)
          // lib.optionalAttrs module.udevMonitor {
            LD_PRELOAD = "${udevMonitorBridge}/lib/libudev-monitor-bridge.so";
            AGENT_SANDBOX_UDEV_SOCKET = udevMonitorSocket;
          }
          // lib.optionalAttrs module.fuse {
            ${fuseEnvVar} = "1";
          }
          // lib.optionalAttrs module.githubKeyring {
            GIT_CONFIG_GLOBAL = githubGitConfigFile;
            ${githubKeyringEnvVar} = "1";
          };
        settings = module.extraSettings;
      };
    in
    pkgs.runCommand "agent-sandbox-part-${name}.json"
      {
        nativeBuildInputs = [ pkgs.python3 ];
        passAsFile = [ "spec" ];
        inherit spec;
      }
      ''
        python3 - "$specPath" > "$out" <<'EOF'
        import json, sys

        part = json.load(open(sys.argv[1]))

        # extraSettings and extraEnv transport keys the composer does NOT
        # generate. The generated keys carry the module's guarantees (the
        # fail-closed posture, SHELL, the socket allowlist, the device
        # list) and may not be overridden through
        # the escape hatch. PATH stays as the Claude Code process has it:
        # a fragment PATH would replace the profile and the direnv layer
        # for the whole session. Wanting a different value for one of
        # these is a module-option request, not a passthrough.
        OWNED = [
            ("settings", ["sandbox", "enabled"]),
            ("settings", ["sandbox", "failIfUnavailable"]),
            ("settings", ["sandbox", "allowUnsandboxedCommands"]),
            ("settings", ["sandbox", "excludedCommands"]),
            ("settings", ["sandbox", "filesystem"]),
            ("settings", ["sandbox", "network"]),
            ("settings", ["env"]),
            ("env", ["PATH"]),
            ("env", ["SHELL"]),
            ("env", ["${socketsEnvVar}"]),
            ("env", ["${devicesEnvVar}"]),
        ]
        def present(tree, path):
            for key in path:
                if not isinstance(tree, dict) or key not in tree:
                    return False
                tree = tree[key]
            return True
        collisions = [
            f"{src}.{'.'.join(path)}"
            for src, path in OWNED
            if present(part[src], path)
        ]
        if collisions:
            sys.exit(
                f"agent-sandbox: module {part['name']} may not override "
                "generated keys through its escape hatches: " + ", ".join(collisions)
            )

        out = json.dumps(part, indent=2)
        limit = 100_000
        if len(out) > limit:
            sys.exit(
                f"module {part['name']} is {len(out)} bytes (> {limit}) on its "
                "own: the sandbox rules are passed through the exec environment "
                "and hit E2BIG around 128KB; trim its grants"
            )
        print(out)
        EOF
      '';

  trustedExec = workbenchPackage "trusted-exec";

  # The socket of each trusted executable. Composition writes socket
  # paths into the profile, so the path must be known at evaluation. $XDG_RUNTIME_DIR holds the uid, which the
  # evaluation of a home-manager configuration does not know, so the sockets live under the state
  # directory instead.
  trustedSocketDir = "${stateDir}/trusted";
  trustedSocket = name: "${trustedSocketDir}/${name}.sock";
  trustedUnit = name: "agent-sandbox-trusted-${name}";

  # The stub a sandboxed command runs as `name`: a compiled wrapper, so
  # a call starts no shell, that runs `trusted-exec call` against the
  # socket with the caller's arguments.
  trustedStub =
    name: executable:
    pkgs.runCommand "agent-sandbox-trusted-stub-${name}"
      {
        nativeBuildInputs = [ pkgs.makeBinaryWrapper ];
      }
      ''
        makeWrapper ${lib.getExe trustedExec} "$out/bin/${name}" ${
          lib.escapeShellArgs (
            lib.concatMap
              (flag: [
                "--add-flag"
                flag
              ])
              (
                [
                  "call"
                  "--name"
                  name
                  "--socket"
                  (trustedSocket name)
                ]
                ++ lib.concatMap (var: [
                  "--pass-env"
                  var
                ]) executable.passEnv
                ++ [ "--" ]
              )
          )
        }
      '';

  # One word of a systemd ExecStart line. Single quotes keep the word
  # whole. systemd expands % specifiers and $ variables even inside
  # quotes, so both are doubled. An assertion below rejects words that
  # carry quotes, backslashes or newlines.
  systemdWord = word: "'${lib.replaceStrings [ "%" "$" ] [ "%%" "$$" ] word}'";
  systemdUnsafe =
    word:
    lib.any (c: lib.hasInfix c word) [
      "'"
      "\\"
      "\n"
    ];

  trustedServeCommand =
    executable:
    [
      (lib.getExe trustedExec)
      "serve"
    ]
    ++ lib.optionals (executable.workingDirectory != null) [
      "--cwd"
      executable.workingDirectory
    ]
    ++ lib.concatMap (var: [
      "--pass-env"
      var
    ]) executable.passEnv
    ++ [
      "--"
      executable.program
    ]
    ++ executable.args;

  # The service keys that connect the service to its socket and its
  # program. serviceConfig may not set them.
  trustedOwnedServiceKeys = [
    "ExecStart"
    "StandardInput"
    "StandardOutput"
    "StandardError"
  ];

  modulePartFiles = lib.mapAttrs modulePart cfg.modules;

  # The modules of the profile: every declared module except those only
  # agents add.
  agentModules = lib.unique (lib.concatMap (agent: agent.modules) (lib.attrValues cfg.agents));
  profileModules = lib.filter (name: !(lib.elem name agentModules)) (lib.attrNames cfg.modules);

  # What no sandboxed command may write: the settings that hold the
  # profile, the registry and parts it is composed from, and the state
  # directory (credential copies, the Codex record, trusted sockets).
  # Writing any of them would widen the profile, forge a credential copy
  # or answer for a trusted executable.
  guards = [
    "${config.home.homeDirectory}/.claude/settings.json"
    "${config.xdg.configHome}/agent-sandbox"
    stateDir
  ];

  # What `agent-sandbox run` starts in place of the srt CLI: the same
  # sandbox through sandbox-runtime's library, which can also honor a
  # bare "*" among the allowed domains (see srt-launch.mjs). bubblewrap,
  # socat and ripgrep are the programs the library runs from PATH, as
  # the srt CLI's wrapper provides them.
  srtLauncher =
    pkgs.runCommand "agent-sandbox-srt"
      {
        nativeBuildInputs = [ pkgs.makeBinaryWrapper ];
        meta.mainProgram = "agent-sandbox-srt";
      }
      ''
        makeWrapper ${lib.getExe pkgs.nodejs} "$out/bin/agent-sandbox-srt" \
          --add-flag ${
            pkgs.replaceVars ./srt-launch.mjs {
              sandboxRuntime = "${cfg.runtime.sandboxRuntimePackage}/lib/node_modules/@anthropic-ai/sandbox-runtime";
            }
          } \
          --prefix PATH : ${
            lib.makeBinPath [
              pkgs.bubblewrap
              pkgs.socat
              pkgs.ripgrep
            ]
          }
      '';

  registry = pkgs.writeText "agent-sandbox-registry.json" (
    builtins.toJSON {
      base = "${basePart}";
      modules = lib.mapAttrs (_: part: "${part}") modulePartFiles;
      profile = profileModules;
      # source and target for activation and the session-start hook to
      # materialize as owned copies under the state directory's creds
      # dir. A null source makes an empty 0600 drop point for a runtime
      # provisioner.
      credentials = lib.mapAttrs (_: c: {
        inherit (c) source target;
      }) cfg.credentials;
      # What `agent-sandbox run` needs for an agent that runs whole
      # inside the sandbox: the agents and the srt that enforces the
      # rules.
      inherit (cfg) agents;
      srt = if cfg.runtime.sandboxRuntimePackage == null then null else lib.getExe srtLauncher;
      inherit guards;
      # Where the session-start hook points a background job's scratch;
      # the profile makes it writable.
      jobScratch = "${cacheDir}/jobs";
      # The services every sandbox shares, which `agent-sandbox show`
      # reports: name to description, systemd user unit and socket.
      services = { };
      # The Emacs MCP bridge `agent-sandbox run` serves to an agent inside
      # the sandbox, from outside it.
      emacsMcp = cfg.emacsMcpCommand;
    }
  );

  # The Claude Code profile, composed by the CLI from the registry above.
  profile =
    pkgs.runCommand "agent-sandbox-profile.json"
      {
        nativeBuildInputs = [ cfg.package ];
      }
      ''
        mkdir config
        ln -s ${registry} config/registry.json
        AGENT_SANDBOX_CONFIG=$PWD/config agent-sandbox profile > "$out"
      '';

  # The rules that keep Claude Code's file tools off the guarded paths,
  # as the sandbox's denyWrite keeps sandboxed commands off them.
  guardRules = [
    "Edit(/${config.home.homeDirectory}/.claude/settings.json)"
    "Edit(/${config.xdg.configHome}/agent-sandbox/**)"
    "Edit(/${stateDir}/**)"
  ];

  trustedExecutable = lib.types.submodule {
    options = {
      description = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "What the executable does; `agent-sandbox show` shows it.";
      };
      program = lib.mkOption {
        type = lib.types.str;
        example = lib.literalExpression ''lib.getExe' pkgs.libnotify "notify-send"'';
        description = "Absolute path of the program the service runs.";
      };
      args = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = ''
          Arguments every run starts with. The caller's arguments follow
          them, so `args = [ "status" ]` on git still lets a caller add
          options to `git status`.
        '';
      };
      workingDirectory = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          The directory every run starts in. null runs the program in the
          caller's working directory, which is almost always inside a
          checkout the sandboxed agent can write. A program that reads
          configuration from its working directory (git reads
          `.git/config` and runs hooks) then runs code the agent wrote,
          outside Claude Code's sandbox.
        '';
      };
      passEnv = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = ''
          Variables the caller may set for the program. The service drops
          every other variable the caller sends, and the stub sends no
          others. A name in both `passEnv` and `environment` takes the
          caller's value when the caller sets it.
        '';
      };
      environment = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        description = ''
          Variables the service sets for every run (systemd
          `Environment=`). Every other variable comes from the
          environment of the systemd user manager.
        '';
      };
      serviceConfig = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
        example = lib.literalExpression ''
          {
            PrivateUsers = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            PrivateNetwork = true;
          }
        '';
        description = ''
          What the program may not do. The service runs as the user
          under the systemd user manager, so by default the program has
          everything the user has, which includes everything Claude Code's
          sandbox allows. These systemd `[Service]` settings of the
          per-connection service take access away, merged over
          `NoNewPrivileges = true`. In a user service the settings that
          need file-system namespacing (ProtectSystem, ProtectHome,
          ReadWritePaths, PrivateTmp and the like) only take effect with
          `PrivateUsers = true`. Inside that user namespace, files owned
          by root (store-symlinked dotfiles included) appear owned by
          nobody, and tools that check config ownership, ssh for one,
          reject them. The keys that connect the service to its socket
          (ExecStart and the Standard* streams) may not be set here.
        '';
      };
    };
  };

  # Every list grant below is unioned across the modules of a
  # composition, so a module states only what the tooling it adds needs.
  # The uniform missing-ness convention: null (the default) contributes
  # nothing; any non-null value, including [] or {}, puts the key in the
  # composed fragment.
  sandboxModule = lib.types.submodule {
    options = {
      udevMonitor = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Grant host uevent monitor sockets through a narrow broker, so
          libudev/libusb can initialize and receive host hotplug events
          inside an isolated network namespace. Other netlink protocols
          and socket families retain the native seccomp restrictions.
          Device opens still require separate device/filesystem grants.
        '';
      };
      fuse = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Let sandboxed commands mount FUSE filesystems (sshfs,
          squashfuse, bindfs, rclone mount and the like) in the mount
          namespace of their sandbox. The sandbox gets /dev/fuse, the
          socket of a broker that runs outside it, and that broker's
          fusermount3 at the paths libfuse and go-fuse run it from. A
          sandboxed command holds no capabilities, so the broker does
          the mount: it joins the user and mount namespaces of the
          sandbox that asks, and only those.

          A mount ends when the sandboxed command does, and it does not
          appear among the user's mounts. The broker mounts only on a directory
          owned by the user, on a writable mount, that is not the root
          of a mount, so a FUSE mount cannot cover one of the sandbox's
          read-only binds or the empty mounts that hide denied paths.
          Every mount is nosuid, nodev and allow_other; for a
          filesystem in a sandbox's user namespace, allow_other admits
          only processes in that sandbox, so a process of the user
          outside it gets EACCES rather than waiting on the sandbox's
          FUSE server. The broker unmounts only FUSE mounts it made.
          The FUSE server is a sandboxed process, so the files it
          serves come from what the sandbox can read and write.
        '';
      };
      allowLocalBinding = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          Allow local test servers inside the command sandbox. A true
          grant from any selected module wins. Codex also bypasses its
          HTTP proxy for local traffic; external domains remain governed
          by allowedDomains.
        '';
      };
      description = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "What using this kind of tooling means; `agent-sandbox list` shows it.";
      };
      requires = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = ''
          Other sandbox modules a composition gets whenever it has this
          one. For example, a `github` module can require `git`.
        '';
      };
      allowNix = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Let `nix` work inside the sandbox: grant the nix daemon socket
          and the client-side cache, $XDG_CACHE_HOME/nix, which nix
          writes even though the daemon builds outside the sandbox.
        '';
      };
      extraAllowRead = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        description = "Additional allowRead paths.";
      };
      allowWrite = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        description = ''
          Paths writable beyond the sandbox default (cwd + session tmp).
          Writes into PATH-bearing or shell-config directories are code
          execution in other contexts, so scope narrowly.
        '';
      };
      allowGit = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Allow Git metadata writes within already-writable paths. For
          Codex this overrides the inherited workspace .git write guard;
          explicit filesystem guards still apply. This does not grant
          access to Git directories outside the composed write grants.
        '';
      };
      githubKeyring = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Provide gh with the user's github.com credential through a fixed
          trusted-executable broker. The broker reads the host keyring;
          gh itself runs inside the sandbox with GH_TOKEN set only for
          that process. Explicit GH_TOKEN/GITHUB_TOKEN values take priority.
          The module also sets GIT_CONFIG_GLOBAL to a git config that
          includes the user's global git config and names gh as the
          credential helper for github.com, so git over HTTPS uses the
          same token. That config rewrites SSH remote URLs on github.com
          (git@github.com: and ssh://git@github.com/) to HTTPS, because
          the sandbox hides the SSH key. No token is written to the profile or native policy
          JSON, and the module does not grant the session D-Bus socket.
        '';
      };
      allowedDomains = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        description = ''
          Network domains sandboxed commands may reach. Domains union
          across the modules, so an empty list does not deny the domains
          another module allows; it only puts an (empty) allowlist in the
          fragment when no module lists any.
        '';
      };
      deniedDomains = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        description = "Network domain denylist for sandboxed commands.";
      };
      excludedCommands = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        description = ''
          Commands that run OUTSIDE the sandbox entirely. Each entry is
          a hole in every sandbox this module is part of, so grant what
          the command needs inside the sandbox where that works.
        '';
      };
      allowUnixSockets = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        description = ''
          Unix socket paths reachable from sandboxed commands. A socket
          is often a capability grant (docker.sock is host access), so
          scope carefully. allowNix adds the nix daemon socket
          automatically.

          Upstream enforces this list on macOS only; on Linux its
          seccomp filter is all-or-nothing. A non-empty composed list
          therefore makes the composer open the upstream filter
          (allowAllUnixSockets) and pin SHELL to a Landlock wrapper that
          narrows connect() back to exactly the composed paths (kernel
          Landlock ABI 9+, i.e. 7.1+; runtime.landlock.socketFallback
          decides what older kernels do). Sockets a sandboxed command
          creates itself are always reachable.
        '';
      };
      devices = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf (lib.types.strMatching "/dev/.+"));
        default = null;
        example = [
          "/dev/dri/renderD*"
          "/dev/kfd"
        ];
        description = ''
          Device nodes sandboxed commands may open, as absolute paths or
          shell globs under /dev. A GPU used for compute, for example,
          needs its render nodes (/dev/dri/renderD*), and ROCm also needs
          /dev/kfd. Each matching character or block device is bound with
          device access at the same path inside the sandbox, by the bwrap
          wrapper this module installs in the profile. A match that is a
          symlink binds the device it resolves to, at the path of that
          device. A udev `SYMLINK` rule therefore selects one USB device,
          which libusb opens at its /dev/bus/usb path. The globs are
          expanded each time a sandbox is built, so a device that
          re-enumerates during a command appears in the sandbox of the
          command after it. A pattern that matches nothing binds nothing.

          Opening a device node hands sandboxed code that driver's whole
          ioctl interface, so name the nodes the tooling needs. The
          display nodes /dev/dri/card* sit next to the render nodes and
          drive modesetting; a compute workload needs only the render
          nodes.
        '';
      };
      trustedExecutables = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = ''
          Names from `trustedExecutables` that a sandbox with this module
          may run. Each puts the executable's socket in the
          unix-socket allowlist; the stub of that name is in the
          profile. The program
          runs outside Claude Code's sandbox with the access of the user,
          less what its `serviceConfig` takes away.
        '';
      };
      allowAllUnixSockets = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          Plainly allow every unix socket on the host (upstream's
          boolean; no Landlock narrowing). This is a large capability
          grant; prefer allowUnixSockets. `true` in any module wins over
          every module's list. `false` holds only while no module lists
          sockets: a non-empty composed list opens
          the upstream filter and narrows it back with Landlock.
        '';
      };
      extraEnv = lib.mkOption {
        type = lib.types.nullOr (lib.types.attrsOf lib.types.str);
        default = null;
        description = ''
          Extra env vars carried by the fragment. Two modules that set
          one variable to different values make the profile's build
          fail.
        '';
      };
      extraSettings = lib.mkOption {
        type = lib.types.nullOr lib.types.attrs;
        default = null;
        description = ''
          Deep-merged into the composed fragment: freeform passthrough
          (RFC-42 style) for settings keys this module does not
          generate, e.g. autoAllowBashIfSandboxed. The settings
          loader of Claude Code validates the keys. Lists union across
          modules; two modules that set one scalar to different values
          make the profile's build fail. Generated keys (the fail-closed posture, the
          filesystem and network rules, env) may not be overridden here:
          the part's build fails on collision.
        '';
      };
    };
  };
in
{
  imports = [
    (lib.mkRemovedOptionModule [ "ch-ai-workbench" "agent-sandbox" "baseModules" ] ''
      Every declared sandbox module that no agent lists in
      `agents.<name>.modules` is in the profile; delete this option.
    '')
    (lib.mkRemovedOptionModule [ "ch-ai-workbench" "agent-sandbox" "baseline" "install" ] ''
      The profile, its write guards included, is merged into
      ~/.claude/settings.json through the claude-code module's settings.
    '')
  ];

  options.ch-ai-workbench.agent-sandbox = {
    enable = lib.mkEnableOption "nix-declared agent-sandbox modules";

    package = lib.mkOption {
      type = lib.types.package;
      default = workbenchPackage "agent-sandbox";
      defaultText = lib.literalExpression "pkgs.ch-ai-workbench.agent-sandbox";
      description = "The agent-sandbox CLI.";
    };

    pluginPackage = lib.mkOption {
      type = lib.types.package;
      default = workbenchPackage "agent-sandbox-plugin";
      defaultText = lib.literalExpression "pkgs.ch-ai-workbench.agent-sandbox-plugin";
      description = "The skills-dir plugin (advisory session-start hook and the agent tools).";
    };

    # Everything a sandbox needs beyond its modules lives here, in one
    # visible surface. These are not optional conveniences:
    # the spike showed each one's absence breaks sandboxed sessions
    # outright.
    runtime = {
      sandboxRuntimePackage = lib.mkOption {
        type = lib.types.nullOr lib.types.package;
        default = null;
        example = lib.literalExpression "llm-agents.packages.\${system}.sandbox-runtime";
        description = ''
          Anthropic's sandbox-runtime, whose library runs a whole agent
          under the composed rules (`agent-sandbox run`). Needed when
          `agents` declares an agent with backend `srt`.
        '';
      };
      sandboxTools = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = [
          pkgs.bubblewrap
          pkgs.socat
          pkgs.ripgrep
          pkgs.which
        ];
        defaultText = lib.literalExpression "[ pkgs.bubblewrap pkgs.socat pkgs.ripgrep pkgs.which ]";
        description = ''
          Installed into the profile: Claude Code's sandbox runtime finds
          bwrap and socat on PATH and cannot construct sandboxes without
          them. sandbox-runtime (`srt`, which runs Codex and OpenCode)
          uses ripgrep and finds each of its tools with `which`.
        '';
      };
      shellPackage = lib.mkOption {
        type = lib.types.shellPackage;
        default = pkgs.bashNonInteractive;
        defaultText = lib.literalExpression "pkgs.bashNonInteractive";
        description = ''
          Pinned as env.SHELL in every composition without a unix-socket
          allowlist (the socket shell execs it in the others): the Bash
          tool follows $SHELL, and non-interactive bash keeps the
          session-start rc snapshot free of login-shell config.
        '';
      };
      opensshPackage = lib.mkOption {
        type = lib.types.package;
        default = pkgs.openssh;
        defaultText = lib.literalExpression "pkgs.openssh";
        description = ''
          The real ssh the ssh wrapper execs (with -F pointing at the
          owned config copy inside the sandbox). Pinned so
          the wrapper never resolves itself.
        '';
      };
      landlock = {
        socketFallback = lib.mkOption {
          type = lib.types.enum [
            "open"
            "closed"
          ];
          default = "open";
          description = ''
            What a sandbox with a unix-socket allowlist does on a
            kernel whose Landlock cannot enforce it (ABI < 9, i.e. before
            7.1; Ubuntu 24.04 HWE kernels, for instance). "open" warns
            once per command and leaves sockets as the upstream sandbox
            left them (allow-all, which the fragment already declares);
            "closed" refuses to run sandboxed commands there.
          '';
        };
      };
    };

    modules = lib.mkOption {
      type = lib.types.attrsOf sandboxModule;
      default = { };
      example = lib.literalExpression ''
        {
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
          nix = {
            allowNix = true;
            allowedDomains = [ "*.nixos.org" ];
          };
        }
      '';
      description = ''
        Named sandbox modules, each saying what one kind of tooling needs
        inside the sandbox. Every module that no agent lists in its
        `modules` is in the profile, which every Claude Code session runs
        inside, and which `agent-sandbox run` gives OpenCode and Codex
        together with their own modules. `agent-sandbox show` describes
        what the profile allows.
      '';
    };

    trustedExecutables = lib.mkOption {
      type = lib.types.attrsOf trustedExecutable;
      default = { };
      example = lib.literalExpression ''
        {
          notify-send = {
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
        }
      '';
      description = ''
        Programs a sandboxed command can run outside Claude Code's
        sandbox. Each becomes a socket-activated systemd user service:
        a socket at
        `$XDG_STATE_HOME/agent-sandbox/trusted/<name>.sock`
        (mode 0600) and one service instance per connection, which runs
        the program and streams its stdin, stdout and stderr, forwarded
        signals and exit status over the connection. The program starts
        with the access of the user, a superset of what Claude Code's
        sandbox allows, and `serviceConfig` locks it down. A sandbox module grants the executable by
        listing its name in the module's `trustedExecutables`. Every
        sandbox with that module then gets the socket in its unix-socket
        allowlist. The stub named `<name>` that speaks to the socket is
        installed in the profile.

        The caller supplies the arguments after `args`, stdin, the
        working directory when `workingDirectory` is null, and the
        variables in `passEnv`. Everything else comes from the service.
        A trusted program must treat all of those as untrusted input. A
        program whose arguments can name commands to run (subcommands
        that execute, aliases, extensions, `--exec`-style options) gives
        the caller arbitrary code execution with the access the service
        has left.
      '';
    };

    bwrap = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = devicesBwrap;
      defaultText = lib.literalMD "the bwrap wrapper of the profile";
      description = ''
        The bwrap wrapper of the profile, which binds the composed
        devices and the FUSE client into each sandbox it builds, as a
        package with `bin/bwrap`. Claude Code builds its sandboxes with
        the first bwrap on the PATH of the Claude Code process, and a
        Claude Code package that prefixes that PATH with bubblewrap
        (llm-agents' does) puts the plain bwrap first. Build such a
        package with this one in its place:
        `claude-code.override { bubblewrap = config.ch-ai-workbench.agent-sandbox.bwrap; }`.
        Calls outside a sandbox of the profile reach the real bwrap
        unchanged.
      '';
    };

    emacsMcpCommand = lib.mkOption {
      type = lib.types.nullOr (lib.types.listOf lib.types.str);
      default = null;
      description = ''
        The Emacs MCP bridge, which `agent-sandbox run` starts outside
        the sandbox for an agent inside it, one per connection, in the
        checkout the agent started in. The agent reaches it through a socket of the run;
        the Emacs daemon socket itself stays out of the sandbox, because
        a process that holds it can evaluate any Lisp. The
        emacs-integration module sets it. Null serves no Emacs MCP
        server, so an agent inside the sandbox has none.
      '';
    };

    agents = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            backend = lib.mkOption {
              type = lib.types.enum [
                "srt"
                "codex"
              ];
              default = "srt";
              description = "Use sandbox-runtime for the whole agent, or compile grants for Codex's native command sandbox.";
            };
            modules = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = ''
                Sandbox modules this agent adds to the profile: what
                running the agent itself needs, such as its package, its
                state directories and its API hosts. A module an agent
                lists is not in the profile of Claude Code.
              '';
            };
            args = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = ''
                Arguments inserted after the agent's program when it
                runs inside the sandbox, such as one that turns off the
                sandbox built into the agent.
              '';
            };
            env = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              default = { };
              description = "Environment variables set when the agent runs inside the sandbox.";
            };
          };
        }
      );
      default = { };
      description = ''
        Agents launched through `agent-sandbox run AGENT -- COMMAND`.
        The codex backend compiles native command permissions; srt runs
        the whole agent under sandbox-runtime. Both compose the profile
        and the agent's modules, with the checkout the agent starts in
        writable. The codex and opencode modules declare their agents.
      '';
    };

    credentials = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { name, ... }:
          {
            options = {
              source = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = ''
                  Absolute path whose *content* activation and the
                  session-start hook copy into the credentials dir, owned by
                  the invoking user (so it survives the sandbox userns
                  mapping of root to nobody that makes store-symlinked
                  dotfiles unreadable to tools that strict-check config
                  ownership, e.g. ssh on ~/.ssh/config). null = the hook
                  creates an empty 0600 target instead, a drop point for
                  a runtime provisioner to fill with a delegated
                  credential.
                '';
              };
              target = lib.mkOption {
                type = lib.types.str;
                default = name;
                description = "Filename under the credentials dir.";
              };
            };
          }
        )
      );
      default = { };
      description = ''
        Config/credential files that activation and the session-start
        hook materialize as user-owned copies under
        $XDG_STATE_HOME/agent-sandbox/creds/, so sandboxed tools can read
        them. Point tools at a copy with a module `extraEnv` entry or a
        wrapper like the ssh one; the credentials dir path is known when
        the configuration evaluates. Built-ins wire ssh below.
      '';
    };

    migrateDirectories = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ config.home.homeDirectory ];
      defaultText = lib.literalExpression "[ config.home.homeDirectory ]";
      description = ''
        The directories `agent-sandbox migrate` walks, once, at the first
        activation of this module: every checkout under them that still
        holds per-checkout sandbox files (`.agent-sandbox/binding.json`
        and the fragment it applied to `.claude/settings.local.json`, or
        a Codex profile in `.codex/config.toml`) loses them, and so does
        every linked worktree their git directories register. The walk
        skips git directories, dependency trees, caches and the Nix
        profile links.
      '';
    };

    plugin.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Deploy the skills-dir plugin to ~/.claude/skills/agent-sandbox.";
    };

  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        ch-ai-workbench.agent-sandbox.trustedExecutables = lib.mkIf githubKeyringEnabled {
          ${githubTokenName} = {
            description = "Read only the active github.com credential from the host keyring";
            program = lib.mkDefault (toString githubTokenProgram);
            workingDirectory = "/";
            environment.GH_CONFIG_DIR = "${config.xdg.configHome}/gh";
            serviceConfig.RestrictAddressFamilies = [ "AF_UNIX" ];
          };
        };
        assertions =
          let
            known = lib.attrNames cfg.modules;
            unknownIn = names: lib.filter (n: !(lib.elem n known)) names;
          in
          [
            {
              assertion =
                !(lib.any (a: a.backend == "srt") (lib.attrValues cfg.agents))
                || cfg.runtime.sandboxRuntimePackage != null;
              message = ''
                agent-sandbox: agents (${lib.concatStringsSep ", " (lib.attrNames cfg.agents)}) run under
                sandbox-runtime; set runtime.sandboxRuntimePackage.
              '';
            }
          ]
          ++ lib.mapAttrsToList (name: agent: {
            assertion = unknownIn agent.modules == [ ];
            message = ''
              agent-sandbox: agent ${name} adds undeclared modules:
              ${lib.concatStringsSep ", " (unknownIn agent.modules)}
            '';
          }) cfg.agents
          ++ lib.mapAttrsToList (name: module: {
            assertion = unknownIn module.requires == [ ];
            message = ''
              agent-sandbox: module ${name} requires undeclared modules:
              ${lib.concatStringsSep ", " (unknownIn module.requires)}
            '';
          }) cfg.modules
          ++ lib.mapAttrsToList (
            name: module:
            let
              unknown = lib.filter (te: !(cfg.trustedExecutables ? ${te})) module.trustedExecutables;
            in
            {
              assertion = unknown == [ ];
              message = ''
                agent-sandbox: module ${name} grants undeclared trusted executables:
                ${lib.concatStringsSep ", " unknown}
              '';
            }
          ) cfg.modules
          ++ lib.concatLists (
            lib.mapAttrsToList (name: executable: [
              {
                # The name becomes a unit name, a command name and a file name.
                assertion = builtins.match "[A-Za-z0-9][A-Za-z0-9._-]*" name != null;
                message = ''
                  agent-sandbox: trusted executable name ${builtins.toJSON name}
                  must be letters, digits, dots, underscores and dashes.
                '';
              }
              {
                # sun_path holds 108 bytes, terminator included.
                assertion = lib.stringLength (trustedSocket name) < 108;
                message = ''
                  agent-sandbox: the socket path ${trustedSocket name} of trusted
                  executable ${name} is too long for a unix socket (107 bytes at most).
                '';
              }
              {
                assertion = lib.hasPrefix "/" executable.program;
                message = ''
                  agent-sandbox: trusted executable ${name} needs an absolute
                  program path, not ${builtins.toJSON executable.program}.
                '';
              }
              {
                assertion = !(lib.any systemdUnsafe (trustedServeCommand executable));
                message = ''
                  agent-sandbox: trusted executable ${name} has a program, argument,
                  directory or variable name containing a quote, a backslash or a
                  newline, which its systemd ExecStart line cannot carry.
                '';
              }
              {
                assertion =
                  lib.intersectLists trustedOwnedServiceKeys (lib.attrNames executable.serviceConfig) == [ ];
                message = ''
                  agent-sandbox: trusted executable ${name} sets
                  ${lib.concatStringsSep ", " (
                    lib.intersectLists trustedOwnedServiceKeys (lib.attrNames executable.serviceConfig)
                  )}
                  in serviceConfig; those keys connect the service to its socket.
                '';
              }
            ]) cfg.trustedExecutables
          );

        # One socket per trusted executable, and a service template whose
        # instances each serve one connection (Accept=yes), with the
        # connection as stdin.
        systemd.user.sockets =
          lib.mapAttrs' (
            name: executable:
            lib.nameValuePair (trustedUnit name) {
              Unit.Description = "agent-sandbox trusted executable ${name}";
              Socket = {
                ListenStream = trustedSocket name;
                Accept = true;
                SocketMode = "0600";
                DirectoryMode = "0700";
              };
              Install.WantedBy = [ "sockets.target" ];
            }
          ) cfg.trustedExecutables
          // lib.optionalAttrs udevMonitorEnabled {
            agent-sandbox-udev-monitor = {
              Unit.Description = "Host uevent monitor sockets for agent sandboxes";
              Socket = {
                ListenStream = udevMonitorSocket;
                SocketMode = "0600";
                DirectoryMode = "0700";
              };
              Install.WantedBy = [ "sockets.target" ];
            };
          }
          // lib.optionalAttrs fuseEnabled {
            agent-sandbox-fuse = {
              Unit.Description = "FUSE mounts for agent sandboxes";
              Socket = {
                ListenStream = fuseSocket;
                # One broker per request: a request joins the namespaces
                # of its sandbox for the rest of the process.
                Accept = true;
                SocketMode = "0600";
                DirectoryMode = "0700";
              };
              Install.WantedBy = [ "sockets.target" ];
            };
          };

        systemd.user.services =
          lib.optionalAttrs fuseEnabled {
            # No namespace sandboxing (PrivateUsers, ProtectSystem and
            # the like): the broker must stay in the user namespace that
            # every sandbox's user namespace descends from, or it cannot
            # join them.
            "agent-sandbox-fuse@" = {
              Unit = {
                Description = "Mount one FUSE filesystem into an agent sandbox";
                CollectMode = "inactive-or-failed";
              };
              Service = {
                ExecStart = lib.getExe fuseBroker;
                StandardInput = "socket";
                StandardOutput = "journal";
                StandardError = "journal";
                NoNewPrivileges = true;
                RestrictAddressFamilies = [ "AF_UNIX" ];
                RuntimeMaxSec = 30;
                UMask = "0077";
              };
            };
          }
          // lib.optionalAttrs udevMonitorEnabled {
            agent-sandbox-udev-monitor = {
              Unit.Description = "Issue only host NETLINK_KOBJECT_UEVENT sockets";
              Service = {
                ExecStart = "${udevMonitorBridge}/bin/udev-monitor-broker";
                NoNewPrivileges = true;
                RestrictAddressFamilies = [
                  "AF_UNIX"
                  "AF_NETLINK"
                ];
                UMask = "0077";
              };
            };
          }
          // lib.mapAttrs' (
            name: executable:
            lib.nameValuePair "${trustedUnit name}@" {
              Unit = {
                Description = "agent-sandbox trusted executable ${name} (one call)";
                CollectMode = "inactive-or-failed";
              };
              Service = {
                NoNewPrivileges = true;
              }
              // executable.serviceConfig
              // {
                ExecStart = lib.concatMapStringsSep " " systemdWord (trustedServeCommand executable);
                StandardInput = "socket";
                StandardOutput = "journal";
                StandardError = "journal";
              }
              // lib.optionalAttrs (executable.environment != { }) {
                Environment = lib.mapAttrsToList (
                  var: value: "\"${lib.replaceStrings [ "\\" "\"" "%" ] [ "\\\\" "\\\"" "%%" ] "${var}=${value}"}\""
                ) executable.environment;
              };
            }
          ) cfg.trustedExecutables;

        # Built-in: an owned copy of ~/.ssh/config, so sandboxed git-over-ssh
        # works (the store-symlinked original is rejected by ssh's config
        # ownership check under the sandbox userns). The ssh wrapper points
        # -F at the copy. git config is not wired: the home directories this
        # module serves have no ~/.gitconfig, and the mechanism is here to extend when one appears.
        ch-ai-workbench.agent-sandbox.credentials.ssh-config = {
          source = lib.mkDefault "${config.home.homeDirectory}/.ssh/config";
          target = lib.mkDefault "ssh_config";
        };

        # The wrappers take priority over the ssh, gh and bwrap of other
        # packages in the profile; each execs the real tool outside a
        # sandbox of the profile.
        home.packages = [
          cfg.package
          (lib.hiPrio sshWrapper)
          (lib.hiPrio devicesBwrap)
        ]
        ++ cfg.runtime.sandboxTools
        ++ lib.optional githubKeyringEnabled (lib.hiPrio githubCli)
        ++ lib.mapAttrsToList trustedStub cfg.trustedExecutables;

        xdg.configFile."agent-sandbox/registry.json".source = registry;
        xdg.configFile."agent-sandbox/profile.json".source = profile;

        home.file = lib.optionalAttrs cfg.plugin.enable {
          ".claude/skills/agent-sandbox".source = cfg.pluginPackage;
        };

        # The owned credential copies, before any session starts, and the
        # one walk that takes per-checkout sandbox files out of checkouts.
        home.activation.agentSandbox =
          let
            cli = lib.escapeShellArgs [
              (lib.getExe' pkgs.coreutils "env")
              "XDG_CONFIG_HOME=${config.xdg.configHome}"
              "XDG_STATE_HOME=${config.xdg.stateHome}"
              "XDG_CACHE_HOME=${config.xdg.cacheHome}"
              (lib.getExe cfg.package)
            ];
          in
          lib.hm.dag.entryAfter [ "linkGeneration" ] ''
            run mkdir -p ${lib.escapeShellArg "${cacheDir}/jobs"}
            # A failure here leaves the next activation to try again and
            # does not stop this one.
            run ${cli} provision || warnEcho "agent-sandbox: could not provision the owned credential copies"
            run ${cli} migrate --once ${lib.escapeShellArgs cfg.migrateDirectories} \
              || warnEcho "agent-sandbox: migrate failed for some checkouts; the next activation tries again"
          '';
      }
      # Set only where the claude-code module is imported: its direnv hook
      # reads the wrapper directory, its settings merge applies the
      # profile to ~/.claude/settings.json, and its permission rules keep
      # its file tools off the guarded paths.
      (lib.optionalAttrs (options.ch-ai-workbench ? claude-code) {
        ch-ai-workbench.claude-code = {
          direnvPathFirst = [ "${wrapperDir}/bin" ];
          settingsFiles = [ profile ];
          permissions.deny = guardRules;
        };
      })
    ]
  );
}
