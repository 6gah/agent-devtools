# shellcheck shell=bash
# Shared by every tool in bin/: finds and loads agentdev.conf, fills in defaults, small helpers.
#
# Where the config is looked for (first hit wins):
#   1. $AGENTDEV_CONF
#   2. agentdev.conf or .agentdev.conf in the current directory or any parent
#   3. the same two names in the MAIN checkout of the current git repo (so every linked worktree finds the
#      config that lives in the main checkout, even though worktrees sit in a sibling folder)
#   4. ${XDG_CONFIG_HOME:-~/.config}/agentdev/agentdev.conf
# The config is plain bash (it is sourced), so arrays work. See agentdev.conf.example for every key.

AD_BIN=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[1]:-$0}")")" && pwd)
# shellcheck disable=SC2034  # used by the tools that source this
AD_HOME=$(cd "$AD_BIN/.." && pwd)

ad_die() { echo "${AD_TOOL:-agentdev}: $*" >&2; exit 2; }
ad_say() { echo "${AD_TOOL:-agentdev}: $*" >&2; }

ad_find_conf() {
  if [ -n "${AGENTDEV_CONF:-}" ]; then echo "$AGENTDEV_CONF"; return 0; fi
  local d n common
  d=$(pwd -P)
  while :; do
    for n in agentdev.conf .agentdev.conf; do
      if [ -f "$d/$n" ]; then echo "$d/$n"; return 0; fi
    done
    [ "$d" = / ] && break
    d=$(dirname "$d")
  done
  if common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
    d=$(dirname "$common")
    for n in agentdev.conf .agentdev.conf; do
      if [ -f "$d/$n" ]; then echo "$d/$n"; return 0; fi
    done
  fi
  n=${XDG_CONFIG_HOME:-$HOME/.config}/agentdev/agentdev.conf
  if [ -f "$n" ]; then echo "$n"; return 0; fi
  return 1
}

ad_load() {
  AD_CONF=$(ad_find_conf) || AD_CONF=""
  if [ -n "$AD_CONF" ]; then
    # shellcheck disable=SC1090
    . "$AD_CONF"
  fi
  # main checkout: the config's folder if it is a git repo, else the current repo's main checkout
  if [ -z "${PROJECT_ROOT:-}" ]; then
    local common=""
    if [ -n "$AD_CONF" ]; then common=$(git -C "$(dirname "$AD_CONF")" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true); fi
    [ -n "$common" ] || common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
    [ -n "$common" ] && PROJECT_ROOT=$(dirname "$common")
  fi
  PROJECT_NAME=${PROJECT_NAME:-$(basename "${PROJECT_ROOT:-project}")}
  WORKTREES_DIR=${WORKTREES_DIR:-$(dirname "${PROJECT_ROOT:-.}")/$PROJECT_NAME-worktrees}
  TARGETS_DIR=${TARGETS_DIR:-$WORKTREES_DIR}
  TARGET_ENV=${TARGET_ENV-CARGO_TARGET_DIR}
  BASE_REF=${BASE_REF:-origin/main}
  FETCH=${FETCH:-1}
  AD_STATE=${AD_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/agentdev}
  RUN_DIR=${RUN_DIR:-${XDG_RUNTIME_DIR:-/tmp}/agentdev-$(id -u)}
  LOCK_PATH=${LOCK_PATH:-$AD_STATE/build.lock}
  LOCK2_PATH=${LOCK2_PATH-}
  LOCK2_MIN_FREE_MB=${LOCK2_MIN_FREE_MB:-6000}
  SLICE=${SLICE:-agent-build.slice}
  USE_SLICE=${USE_SLICE:-auto}
  DISK_FLOOR_GB=${DISK_FLOOR_GB:-20}
  KIT_NEED_GB=${KIT_NEED_GB:-8}
  KNOWN_FAILURES=${KNOWN_FAILURES:-${PROJECT_ROOT:-.}/.agentdev/known-failures.txt}
  BRIEF_DIR=${BRIEF_DIR:-${PROJECT_ROOT:-.}/.agentdev/briefs}
  REAP_DAYS=${REAP_DAYS:-14}
  SNAPSHOT_CMD=${SNAPSHOT_CMD-}
  [ "$(declare -p BUILD_CMD 2>/dev/null | cut -c1-10)" = "declare -a" ] || BUILD_CMD=(cargo build)
  [ "$(declare -p TEST_CMD 2>/dev/null | cut -c1-10)" = "declare -a" ] || TEST_CMD=(cargo test)
  [ "$(declare -p TEST_COMPILE_CMD 2>/dev/null | cut -c1-10)" = "declare -a" ] || TEST_COMPILE_CMD=()
  [ "$(declare -p BUILD_ENV 2>/dev/null | cut -c1-10)" = "declare -a" ] || BUILD_ENV=()
  [ "$(declare -p LOCK2_ENV 2>/dev/null | cut -c1-10)" = "declare -a" ] || LOCK2_ENV=(CARGO_BUILD_JOBS=6)
  [ "$(declare -p WT_ENV 2>/dev/null | cut -c1-10)" = "declare -a" ] || WT_ENV=()
  [ "$(declare -p KIT_PATCHES 2>/dev/null | cut -c1-10)" = "declare -a" ] || KIT_PATCHES=()
  [ "$(declare -p GATE_STEPS 2>/dev/null | cut -c1-10)" = "declare -a" ] || GATE_STEPS=()
  [ "$(declare -p GATE_QUICK_STEPS 2>/dev/null | cut -c1-10)" = "declare -a" ] || GATE_QUICK_STEPS=()
  mkdir -p "$AD_STATE" "$RUN_DIR" 2>/dev/null || true
  export PATH="$AD_BIN:$PATH"
}

# ad_worktree [DIR]: absolute top of the worktree that holds DIR (default .)
ad_worktree() { (cd "${1:-.}" && git rev-parse --show-toplevel) || ad_die "${1:-.} is not inside a git worktree"; }

# ad_wt_state WT: the per-worktree folder for logs and env (.local/agentdev), git-excluded
ad_wt_state() {
  local wt=$1 ex
  mkdir -p "$wt/.local/agentdev"
  ex=$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir)/info/exclude
  mkdir -p "$(dirname "$ex")"
  grep -qx '/.local/' "$ex" 2>/dev/null || echo '/.local/' >> "$ex"
  echo "$wt/.local/agentdev"
}

# ad_free_gb PATH: free space in GB on PATH's filesystem
ad_free_gb() { df -BG --output=avail "${1:-$HOME}" | tail -1 | tr -dc 0-9; }

# ad_help FILE: print the leading comment block of a script as its --help
ad_help() { awk 'NR>1 && /^#/{sub(/^# ?/,""); print; next} NR>1{exit}' "$1"; }
