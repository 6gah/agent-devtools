#!/bin/bash
# tests/smoke.sh: runs the lock, build, kit, gate, wait, reap and integrate tools on a throwaway toy repo.
# Needs git 2.38+, flock, python3. Uses its own temp dir, lock and state; touches nothing else.
# shellcheck disable=SC2016,SC2034  # expect() evals its single-quoted checks later
# SMOKE_SLICE=1 also runs one build inside the systemd user slice.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
BIN=$HERE/../bin
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export PATH=$BIN:$PATH XDG_STATE_HOME=$T/state RUN_DIR=$T/run
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
ok=0; bad=0
pass() { ok=$((ok + 1)); echo "ok   $*"; }
fail() { bad=$((bad + 1)); echo "FAIL $*"; }
expect() { if eval "$1"; then pass "$2"; else fail "$2"; fi; }

# a toy project with an "upstream" remote
git init -q --bare "$T/upstream.git"
git init -q -b main "$T/proj"; cd "$T/proj" || exit 1
printf 'hello\n' > app.txt; mkdir -p .agentdev
git add app.txt; git commit -qm init; git remote add origin "$T/upstream.git"; git push -q origin main
cat > agentdev.conf <<'EOF'
USE_SLICE=0
BUILD_CMD=(bash -c 'echo "build start $(date +%s.%N)" >> "$AD_TEST_LOG"; sleep 1; echo "build end $(date +%s.%N)" >> "$AD_TEST_LOG"; mkdir -p "$CARGO_TARGET_DIR"; cp app.txt "$CARGO_TARGET_DIR/out"')
TEST_COMPILE_CMD=(bash -c 'echo "compile slot=${AD_LOCK_SLOT:-none}" >> "$AD_TEST_LOG"')
TEST_CMD=(bash -c 'echo "test slot=${AD_LOCK_SLOT:-none}" >> "$AD_TEST_LOG"; echo "test ok_one ... ok"')
GATE_STEPS=("fmt|plain|true" "lint|lint|printf 'src/a.rs:3:1: error: bad\n'; exit 1" "test|test|printf 'test a::b ... FAILED\ntest c::flaky ... FAILED\n'; exit 101")
KIT_PATCHES=("$PWD/.agentdev/debug.patch")
REAP_DAYS=0
DISK_FLOOR_GB=0
KIT_NEED_GB=0
EOF
echo '/agentdev.conf' >> .git/info/exclude; echo '/.agentdev/' >> .git/info/exclude
printf 'c::flaky\nlint: 1 base error\n' > .agentdev/known-failures.txt
export AD_TEST_LOG=$T/events.log

# --- ad-kit new: worktree, own target, env, local patch
printf 'hello\nDEBUG PANEL\n' > app.txt
git diff > .agentdev/debug.patch; git checkout -q app.txt
out=$(ad-kit new task-a 2>&1); expect '[ -d "$T/proj-worktrees/task-a" ]' "ad-kit new makes the worktree"
WA=$T/proj-worktrees/task-a
expect 'grep -q "CARGO_TARGET_DIR=.*task-a-target" "$WA/.local/agentdev/env"' "worktree env names its own target dir"
expect 'grep -q "DEBUG PANEL" "$WA/app.txt"' "local patch applied"
expect '[ -z "$(git -C "$WA" status --porcelain -- .local)" ]' ".local is git-excluded"
git -C "$WA" add app.txt
expect '! git -C "$WA" commit -qm "should be refused" 2>/dev/null' "pre-commit hook refuses while the patch is in"
git -C "$WA" reset -q app.txt
ad-kit clean "$WA" >/dev/null
expect '! grep -q "DEBUG PANEL" "$WA/app.txt"' "ad-kit clean takes the patch out"
ad-kit new task-b --no-patches >/dev/null 2>&1; WB=$T/proj-worktrees/task-b

# --- ad-build: per-worktree output, lock serializes two builds
: > "$AD_TEST_LOG"
ad-build -C "$WA" >/dev/null 2>&1 & p1=$!
ad-build -C "$WB" >/dev/null 2>&1 & p2=$!
wait $p1; r1=$?; wait $p2; r2=$?
expect '[ $r1 = 0 ] && [ $r2 = 0 ]' "two parallel builds both succeed"
expect '[ -f "$T/proj-worktrees/task-a-target/out" ] && [ -f "$T/proj-worktrees/task-b-target/out" ]' "each build wrote to its own target dir"
if python3 - "$AD_TEST_LOG" <<'PY'

import sys
ev = [l.split() for l in open(sys.argv[1]) if l.startswith("build")]
spans, cur = [], None
for kind, what, t in ev:
    if what == "start": cur = float(t)
    else: spans.append((cur, float(t)))
spans.sort()
sys.exit(0 if len(spans) == 2 and spans[0][1] <= spans[1][0] else 1)
PY
then pass "the lock serialized them (no overlap)"; else fail "builds overlapped under the lock"; fi
expect 'ad-lock ad-lock true' "ad-lock is re-entrant (nested call does not deadlock)"
# --- test: compile under the lock, run outside it
: > "$AD_TEST_LOG"; ad-build -C "$WA" test >/dev/null 2>&1
expect 'grep -q "compile slot=1" "$AD_TEST_LOG" && grep -q "test slot=none" "$AD_TEST_LOG"' "test compiles in the lock, runs outside it"
# --- failure file
ad-build -C "$WA" run bash -c 'echo "error: something broke"; exit 3' >/dev/null 2>&1; rc=$?
expect '[ $rc = 3 ] && grep -q "something broke" "$WA/.local/agentdev/failure.txt"' "failed build exits with its code and leaves failure.txt"
# --- second slot only with free memory
cat >> agentdev.conf <<EOF
LOCK2_PATH=$T/state/lock2
LOCK2_MIN_FREE_MB=1
EOF
exec 9>"$T/state/agentdev/build.lock"; flock 9
out=$(AD_LOCK_HELD='' timeout 10 ad-lock bash -c 'echo "slot=$AD_LOCK_SLOT jobs=$CARGO_BUILD_JOBS"')
expect '[ "$out" = "slot=2 jobs=6" ]' "slot 1 busy -> slot 2 with fewer jobs ($out)"
sed -i 's/^LOCK2_MIN_FREE_MB=1$/LOCK2_MIN_FREE_MB=99999999/' agentdev.conf
timeout 5 ad-lock true; rc=$?
expect '[ $rc = 124 ]' "slot 2 refused while memory is short (waits)"
flock -u 9; exec 9>&-
if [ "${SMOKE_SLICE:-0}" = 1 ]; then
  sed -i 's/^USE_SLICE=0$/USE_SLICE=1/' agentdev.conf
  out=$(ad-build -C "$WA" run bash -c 'cat /proc/self/cgroup' 2>/dev/null)
  expect '[[ $out == *agent-build.slice* ]]' "build ran inside agent-build.slice"
  sed -i 's/^USE_SLICE=1$/USE_SLICE=0/' agentdev.conf
fi

# --- ad-gate: one line per step, known failures tolerated
out=$(ad-gate "$WA" 2>&1); rc=$?
expect '[[ $out == *"fmt: ok"* ]]' "gate: plain step ok"
expect '[[ $out == *"lint: ok (1 known"* ]]' "gate: 1 known lint error tolerated"
expect '[[ $out == *"test: FAIL (1 failed: a::b)"* ]] && [ $rc = 1 ]' "gate: new test failure reported, known one ignored"

# --- ad-wait: slices
out=$(ad-wait --slice 1 bash -c 'sleep 3'); rc=$?
id=$(sed -n 's/.*id=\([^:]*\):.*/\1/p' <<< "$out")
expect '[ $rc = 75 ] && [ -n "$id" ]' "ad-wait returns 'running' after its slice"
out=$(ad-wait --wait "$id"); expect '[[ $out == ok* ]]' "ad-wait --wait picks the job up again"
out=$(ad-wait bash -c 'echo boom; exit 4'); rc=$?
expect '[ $rc = 4 ] && [[ $out == *boom* ]]' "ad-wait shows the tail and exit code of a failure"

# --- ad-kit rm
ad-kit rm task-a >/dev/null 2>&1
expect '[ ! -d "$WA" ] && [ ! -d "$T/proj-worktrees/task-a-target" ]' "ad-kit rm deletes the worktree and its target"

# --- ad-reap: merged clean worktree reaped, unmerged work kept, dirty kept
printf 'x\n' > "$WB/b.txt"; git -C "$WB" add b.txt; git -C "$WB" commit -qm "unmerged work"
ad-kit new task-c --no-patches >/dev/null 2>&1; WC=$T/proj-worktrees/task-c; mkdir -p "$T/proj-worktrees/task-c-target"
ad-kit new task-d --no-patches >/dev/null 2>&1; echo dirty >> "$T/proj-worktrees/task-d/app.txt"
mkdir -p "$T/proj-worktrees/gone-target"
out=$(ad-reap 2>&1)
expect '[[ $out == *"REAP    task-c"* ]] && [[ $out == *"IDLE    task-b"* ]] && [[ $out == *"KEEP    task-d"* ]] && [[ $out == *"ORPHAN  gone-target"* ]]' "ad-reap sorts REAP / IDLE / KEEP / ORPHAN"
expect '[ -d "$WC" ]' "ad-reap is a dry run by default"
ad-reap --apply >/dev/null 2>&1
expect '[ ! -d "$WC" ] && ! git show-ref -q refs/heads/task-c' "REAP: worktree and merged branch removed"
expect '[ ! -d "$WB" ] && git show-ref -q refs/heads/task-b' "IDLE: worktree removed, unmerged branch kept"
expect '[ -d "$T/proj-worktrees/task-d" ]' "KEEP: dirty worktree left alone"
expect '[ ! -d "$T/proj-worktrees/gone-target" ]' "ORPHAN: build dir removed"

# --- ad-integrate: replay a merge with a conflict once rerere has seen it
git checkout -q -b f1; printf 'one\n' > app.txt; git commit -qam f1
git checkout -q -b f2 main; printf 'two\n' > app.txt; git commit -qam f2
git checkout -q main
printf 'name smoke\nbase main\nmerge f1\nmerge f2\n' > "$T/list.txt"
ad-integrate "$T/list.txt" --no-build >/dev/null 2>&1; rc=$?
expect '[ $rc = 3 ]' "ad-integrate stops on a conflict rerere has not seen"
printf 'one\ntwo\n' > "$T/proj-worktrees/int-smoke/app.txt"; git -C "$T/proj-worktrees/int-smoke" add app.txt
ad-integrate "$T/list.txt" --continue --no-build >/dev/null 2>&1; rc=$?
expect '[ $rc = 0 ]' "ad-integrate --continue finishes after a manual fix"
out=$(ad-integrate "$T/list.txt" --restart --no-build 2>&1); rc=$?
expect '[ $rc = 0 ] && [[ $out == *"all replayed"* ]]' "second run: rerere replays the fix by itself"

echo "smoke: $ok ok, $bad failed"
[ $bad = 0 ]
