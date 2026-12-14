# SessionStart, CwdChanged, FileChanged and SessionEnd hook: give the
# shell commands of a Claude Code session the environment direnv would
# give a shell in the same directory.
#
# Claude Code runs a hook of the first three events with
# CLAUDE_ENV_FILE naming a file for that hook, and sources the files of
# all of them before every Bash command, in the order SessionStart,
# CwdChanged, FileChanged.  A directory change empties the CwdChanged
# and FileChanged files; the SessionStart file stays.  (Observed in
# Claude Code 2.1.330; the hooks reference documents the clearing.)
#
# `direnv export bash` prints the difference between the environment it
# runs in and the one the .envrc in its directory calls for.  The hook
# runs in the environment of the Claude Code process, which is not what
# a Bash command sees once the SessionStart file has loaded a
# directory: a CwdChanged export computed from the process environment
# alone would not unload what SessionStart loaded.  The file of an
# event is therefore computed in the environment that the files sourced
# before it produce, and every file written is kept, per session, in
# ${XDG_STATE_HOME:-~/.local/state}/claude-direnv-hook/<session id>/,
# where the later events read it back:
#
#   SessionStart  exports from the process environment, and drops the
#                 kept CwdChanged and FileChanged files (a new process
#                 starts without them).  After a compaction the process
#                 and its files are unchanged, so nothing is written.
#   CwdChanged    exports from the SessionStart file, in new_cwd, and
#                 drops the kept FileChanged file, as Claude Code does.
#   FileChanged   exports from the SessionStart and CwdChanged files;
#                 the file written replaces the previous FileChanged
#                 file.
#   SessionEnd    deletes the kept files of the session.
#
# Every event but SessionEnd returns the files direnv watches for the
# loaded .envrc (the .envrc itself, its allow and deny records, and
# whatever it names with watch_file or watch_dir) as watchPaths, so an
# edit to one of them, or a `direnv allow`, reruns the hook through
# FileChanged.
#
# The tools are called by store path ($jq, $direnv and the rest are set
# by the package): PATH stays what Claude Code passed, because direnv
# records it in the export and every Bash command would inherit a PATH
# changed here.
#
# direnv puts the directories of a development shell ahead of the PATH
# it inherits.  The package's path_first directories (the agent-sandbox
# wrappers of gh and ssh, which must run in place of a development
# shell's gh or ssh) therefore go back to the front at the end of every
# file written, after the export, with any other copy of them removed.
#
# A blocked or failing .envrc still produces the export direnv prints
# (it unloads the previous directory, as in a shell); its error lines
# are shown to the user and, at session start, to the model.  Anything
# else unexpected (no session id, no CLAUDE_ENV_FILE, a missing
# directory) leaves the environment files as they are.

payload=$(cat) || exit 0

field() { "$jq" -r "$1 // empty" <<<"$payload" 2>/dev/null || true; }

event=$(field .hook_event_name)
session=$(field .session_id)
case $session in
  '' | *[!A-Za-z0-9_-]*) exit 0 ;;
esac
state=${XDG_STATE_HOME:-$HOME/.local/state}/claude-direnv-hook/$session

if [ "$event" = SessionEnd ]; then
  "$rm" -rf -- "$state"
  exit 0
fi

[ -n "${CLAUDE_ENV_FILE:-}" ] || exit 0

dir=$(field .cwd)
write=1
case $event in
  SessionStart)
    layer=sessionstart
    below=()
    if [ "$(field .source)" = compact ]; then
      write=0
    else
      "$rm" -f -- "$state/cwdchanged.sh" "$state/filechanged.sh"
    fi
    ;;
  CwdChanged)
    layer=cwdchanged
    below=(sessionstart)
    new=$(field .new_cwd)
    [ -z "$new" ] || dir=$new
    "$rm" -f -- "$state/filechanged.sh"
    ;;
  FileChanged)
    layer=filechanged
    below=(sessionstart cwdchanged)
    ;;
  *) exit 0 ;;
esac
[ -n "$dir" ] && [ -d "$dir" ] || exit 0

# Evaluates the kept files of the named events, in the current shell;
# called only in subshells.
load() {
  local name
  for name in "$@"; do
    if [ -r "$state/$name.sh" ]; then
      eval "$(<"$state/$name.sh")"
    fi
  done
}

errors=""
if [ "$write" = 1 ]; then
  errfile=$("$mktemp")
  script=$(
    set +eu
    load "${below[@]}"
    cd "$dir" && "$direnv" export bash 2>"$errfile"
    true
  )
  errors=$("$sed" -e 's/\x1b\[[0-9;]*m//g' -n -e '/direnv: error/p' "$errfile")
  "$rm" -f -- "$errfile"
  if [ "${#path_first[@]}" -gt 0 ]; then
    first=$(
      IFS=:
      printf '%s' "${path_first[*]}"
    )
    # shellcheck disable=SC2016 # expanded when the file is sourced
    script+=$'\n'$(printf '__claude_path=":$PATH:"; for __claude_dir in %s; do while [[ $__claude_path == *":$__claude_dir:"* ]]; do __claude_path=${__claude_path/":$__claude_dir:"/:}; done; done; __claude_path=${__claude_path#:}; __claude_path=${__claude_path%%:}; export PATH=%q${__claude_path:+:$__claude_path}; unset __claude_path __claude_dir' \
      "$(printf '%q ' "${path_first[@]}")" "$first")
  fi
  "$mkdir" -p -- "$state"
  printf '%s\n' "$script" >"$state/$layer.sh"
  printf '%s\n' "$script" >"$CLAUDE_ENV_FILE"
fi

paths=$(
  (
    set +eu
    load sessionstart cwdchanged filechanged
    cd "$dir" && "$direnv" watch-print --null 2>/dev/null
    true
  ) | "$jq" -Rsc 'split("\u0000") | map(select(. != ""))'
) || paths='[]'

# shellcheck disable=SC2016 # $event and the rest are jq variables
"$jq" -nc \
  --arg event "$event" \
  --argjson paths "$paths" \
  --arg errors "$errors" \
  '{hookSpecificOutput: ({hookEventName: $event, watchPaths: $paths}
      + if $errors != "" and $event == "SessionStart"
        then {additionalContext: ("direnv could not load the environment of this directory:\n" + $errors)}
        else {} end)}
   + if $errors != "" then {systemMessage: $errors} else {} end'
