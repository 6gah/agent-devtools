#!/bin/bash
# tests/guard-test.sh: feeds hooks/agent-guard.sh a set of commands and checks block / pass for each.
# shellcheck disable=SC2088  # the literal ~ in the test commands is the point
# shellcheck disable=SC2016  # $HOME stays literal: the guard must catch that spelling
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
GUARD=$HERE/../hooks/agent-guard.sh
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/guard.conf" <<EOF
PROTECTED_BINS=("$HOME/apps/myapp/bin/myapp")
LAUNCH_VIA="myapp-swap"
PROTECTED_DIRS=("$HOME/.local/share/myapp")
EOF
export AGENT_GUARD_CONF=$tmp/guard.conf
pass=0; fail=0
check() { # check block|pass COMMAND
  local want=$1 cmd=$2 got
  jq -n --arg c "$cmd" '{tool_name:"Bash", tool_input:{command:$c}}' | "$GUARD" 2>/dev/null
  case $? in 2) got=block ;; *) got=pass ;; esac
  if [ "$got" = "$want" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "WRONG: wanted $want, got $got: $cmd"; fi
}
# 1. pattern kills
check block 'pkill cargo'
check block 'sudo killall rustc'
check block 'ls; pkill -f build'
check block 'pgrep -f myapp'
check block 'pgrep -af myapp'
check pass  'pgrep cargo'
check pass  'kill 12345'
check pass  'echo pkilling is a word'
# 2. protected binary
check block '~/apps/myapp/bin/myapp --flag'
check block '$HOME/apps/myapp/bin/myapp'
check block "nohup $HOME/apps/myapp/bin/myapp &"
check block 'FOO=1 ~/apps/myapp/bin/myapp'
check pass  'myapp-swap ~/apps/myapp/bin/myapp'
check pass  'ls ~/apps/myapp/bin/'
check pass  '~/apps/myapp/bin/myapp-test-build --data-dir /tmp/x'
# 3. rm on live data
check block 'rm -rf ~/.local/share/myapp'
check block 'rm -rf $HOME/.local/share/myapp/cache'
check pass  'rm -rf ~/.local/share/myapp-test'
check pass  'ls ~/.local/share/myapp'
# 4. publishing
check block 'git push origin main'
check block 'git -C /tmp/x push'
check block 'cd repo && git push'
check block 'gh pr create --fill'
check pass  'git status && git commit -m push'
check pass  'gh pr list'
echo "guard-test: $pass passed, $fail wrong"
[ $fail = 0 ]
