# SPDX-License-Identifier: MIT
# The direnv hook of Claude Code as a package (script and rationale in
# claude-direnv-hook.sh); built here rather than inline in the module
# so the flake check can drive it with synthetic payloads.
#
# The tools are bound to store paths in the script instead of being put
# on PATH: direnv records PATH in its export, and a PATH the hook
# changed would reach every Bash command of the session.  `direnv` is
# the direnv the shell uses, so the hook reads the same direnvrc and
# allow records.  `pathFirst` lists directories that every environment
# file puts at the front of PATH, after direnv's export, so the commands
# in them win over those of a development shell.
{
  pkgs,
  direnv ? pkgs.direnv,
  pathFirst ? [ ],
}:
pkgs.writeShellApplication {
  name = "claude-direnv-hook";
  text = ''
    path_first=(${pkgs.lib.escapeShellArgs pathFirst})
    jq=${pkgs.lib.getExe pkgs.jq}
    direnv=${pkgs.lib.getExe direnv}
    mkdir=${pkgs.coreutils}/bin/mkdir
    mktemp=${pkgs.coreutils}/bin/mktemp
    rm=${pkgs.coreutils}/bin/rm
    sed=${pkgs.lib.getExe pkgs.gnused}
  ''
  + builtins.readFile ./claude-direnv-hook.sh;
}
