#!/bin/bash
# agent-guard.sh: a Claude Code PreToolUse hook for the Bash tool. It blocks the few shell commands that let one
# agent break the machine for everyone else (or break the human's own running app). Exit 2 + a reason on stderr
# blocks the call and shows the agent the reason; anything else lets it through.
#
# Register it in ~/.claude/settings.json (or a project's .claude/settings.json):
#   "hooks": { "PreToolUse": [ { "matcher": "Bash",
#       "hooks": [ { "type": "command", "command": "/path/to/agent-devtools/hooks/agent-guard.sh" } ] } ] }
#
# Rules (each can be switched in guard.conf, see guard.conf.example):
#   1. pkill / killall / pgrep -f: pattern kills match the agent's own shell, other agents' builds and the
#      human's apps. Kill by PID.
#   2. Launching a PROTECTED_BINS binary directly, unless the command also names LAUNCH_VIA (the one safe wrapper).
#   3. rm on a PROTECTED_DIRS path (the human's live data).
#   4. git push / gh pr create / gh release create / gh repo create (BLOCK_PUBLISH=1): agents prepare, humans publish.
# It matches command TEXT, so a heredoc or echo that only mentions a banned command right after a quote or
# separator is blocked too. Write such text with the editor tool, or rephrase. Needs jq (fails open without it).
command -v jq >/dev/null 2>&1 || exit 0
CONF=${AGENT_GUARD_CONF:-${XDG_CONFIG_HOME:-$HOME/.config}/agentdev/guard.conf}
PROTECTED_BINS=(); PROTECTED_DIRS=(); LAUNCH_VIA=""; BLOCK_KILL_PATTERNS=1; BLOCK_PUBLISH=1
# shellcheck disable=SC1090
[ -f "$CONF" ] && . "$CONF"
cmd=$(jq -r '.tool_input.command // empty' 2>/dev/null) || exit 0
[ -z "$cmd" ] && exit 0
deny() { echo "agent-guard: $1" >&2; exit 2; }
sep='(^|[;&|(`"'"'"']|\$\()[[:space:]]*'
pre='((nohup|setsid|exec|time|sudo|env|command|[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*)[[:space:]]+)*'

# a path as a regex that also matches its ~ / $HOME / ${HOME} spellings
path_re() {
  local p=$1 rest esc
  if [[ $p == "$HOME"/* ]]; then rest=${p#"$HOME"}; else rest=$p; fi
  esc=$(printf '%s' "$rest" | sed 's/[][\.*^$+?(){}|]/\\&/g')
  if [[ $p == "$HOME"/* ]]; then
# shellcheck disable=SC2016  # a regex, not an expansion
    printf '(~|\\$HOME|\\$\\{HOME\\}|%s)%s' "$(printf '%s' "$HOME" | sed 's/[][\.*^$+?(){}|]/\\&/g')" "$esc"
  else printf '%s' "$esc"; fi
}

# 1. kill by pattern
if [ "$BLOCK_KILL_PATTERNS" = 1 ]; then
  re="${sep}(sudo[[:space:]]+)?(pkill|killall)([[:space:]]|\$)"
  [[ $cmd =~ $re ]] && deny "pkill/killall is blocked (a pattern matches your own shell, other agents and the human's apps). Kill by PID."
  re="${sep}(sudo[[:space:]]+)?pgrep[[:space:]]+(-[A-Za-z]*f|--full)"
  [[ $cmd =~ $re ]] && deny "pgrep -f is blocked (the pattern matches your own shell). Use PIDs or pid files."
fi
# 2. launching a protected binary outside its wrapper
for b in "${PROTECTED_BINS[@]}"; do
  [ -n "$LAUNCH_VIA" ] && [[ $cmd == *"$LAUNCH_VIA"* ]] && break
  re="${sep}${pre}$(path_re "$b")([[:space:]]|[\"'\`;&|)]|\$)"
  [[ $cmd =~ $re ]] && deny "launching $b directly is blocked.${LAUNCH_VIA:+ Use $LAUNCH_VIA.}"
done
# 3. rm on protected data
re='(^|[^A-Za-z0-9_-])rm[[:space:]]'
if [[ $cmd =~ $re ]]; then
  for d in "${PROTECTED_DIRS[@]}"; do
    dre="$(path_re "${d%/}")(/|[[:space:]\"';&|)]|\$)"
    [[ $cmd =~ $dre ]] && deny "rm on $d is blocked (live data)."
  done
fi
# 4. publishing
if [ "$BLOCK_PUBLISH" = 1 ]; then
  re="${sep}${pre}git([[:space:]]+-[Cc][[:space:]]+[^[:space:]]+)*[[:space:]]+push([[:space:]]|\$)"
  [[ $cmd =~ $re ]] && deny "git push is blocked for agents: commit locally and report; a human pushes."
  re="${sep}${pre}gh[[:space:]]+(pr|release|repo)[[:space:]]+create([[:space:]]|\$)"
  [[ $cmd =~ $re ]] && deny "creating a PR/release/repo is blocked for agents: prepare it and report; a human posts."
fi
exit 0
