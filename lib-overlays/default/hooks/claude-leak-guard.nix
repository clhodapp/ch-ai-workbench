# SPDX-License-Identifier: MIT
# The leak guard as a package (rules and matching in
# claude-leak-guard.py): `claude-leak-guard` is the program, and
# `claude-leak-guard-hook` (the PreToolUse hook on Bash) and
# `claude-leak-guard-pre-push` (the git pre-push hook) run it against
# `policy`, the JSON file the claude-code module renders from
# `leakGuard`. A null policy leaves the wrappers reading the file named
# by CLAUDE_LEAK_GUARD_POLICY. gh comes from the caller's PATH, so the
# profile's gh, with its credentials, is the one that runs.
{
  pkgs,
  policy ? null,
}:
let
  program = pkgs.writeTextFile {
    name = "claude-leak-guard";
    executable = true;
    destination = "/bin/claude-leak-guard";
    text = ''
      #!${pkgs.python3}/bin/python3 -I
    ''
    + lib.optionalString (policy != null) ''
      import os
      os.environ.setdefault("CLAUDE_LEAK_GUARD_POLICY", "${policy}")
    ''
    + builtins.readFile ./claude-leak-guard.py;
  };
  inherit (pkgs) lib;
  policyArgs = if policy == null then "" else "--policy ${policy} ";

  # The hook runs on every Bash call; the guard program starts only for a
  # command that mentions a push, gh, or a shell script.
  hook = pkgs.writeShellApplication {
    name = "claude-leak-guard-hook";
    runtimeInputs = [
      pkgs.git
      pkgs.gnugrep
    ];
    text = ''
      payload=$(cat) || exit 0
      grep -Eq 'push|gh|\.sh|bash|sh |source|zsh' <<<"$payload" || exit 0
      exec ${program}/bin/claude-leak-guard ${policyArgs}hook <<<"$payload"
    '';
  };

  prePush = pkgs.writeShellApplication {
    name = "claude-leak-guard-pre-push";
    runtimeInputs = [ pkgs.git ];
    text = ''
      exec ${program}/bin/claude-leak-guard ${policyArgs}pre-push "$@"
    '';
  };
in
pkgs.symlinkJoin {
  name = "claude-leak-guard";
  paths = [
    program
    hook
    prePush
  ];
  meta.mainProgram = "claude-leak-guard-hook";
}
