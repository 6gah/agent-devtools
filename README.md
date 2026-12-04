# agent-devtools

How I run many coding agents on one codebase, on one machine, without them breaking each other.

These are small bash and Python tools plus a Claude Code hook and agent presets. They grew out of running 5 to 15
Claude Code sub-agents at once on one large Rust workspace (see `examples/yapfast/`), on a 12-thread, 15 GB
Linux PC. Every tool here exists because something went wrong without it.

## The problem

One agent on one checkout is easy. Ten agents on one codebase on one machine fail in predictable ways:

- **Builds collide.** Two agents build in the same output dir and corrupt each other's artifacts, or ten agents
  start a 12-thread compile at the same moment.
- **RAM blowups freeze the machine.** Parallel Rust builds on top of the agents themselves ran a 15 GB PC out of
  memory. It did not slow down, it hard-froze and needed a reset (one boot's log had 139 OOM-kill lines), taking
  every agent's unsaved work with it.
- **Tests fight over shared things.** A 35 to 40 minute test run held the build lock while up to 15 agents
  queued on it.
  UI tests opened windows on the real screen and moved the real pointer.
- **Agents do the wrong level of work.** A top model on a one-line docs fix wastes usage; a small model on a
  concurrency change wastes it twice (it gets redone).
- **Agents waste their own context.** Reading a 4,000-line build log to learn "2 tests failed", reading a full-size
  screenshot sheet, or blocking in one tool call for 10 minutes so the prompt cache expires and the whole context
  is re-sent. In one measured week, 98.7% of usage was context being re-sent, and waits longer than the cache's
  lifetime alone were 27.7% of all usage.
- **Agents do things only a human should.** `pkill` that matches the human's running app, `rm` on live data,
  `git push` of half-finished work.

## The design

1. **One build lock + a memory-capped slice.** Every compile goes through `ad-build`, which takes a slot of one
   machine-wide `flock` (`ad-lock`) and runs inside a systemd user slice capped at about two thirds of RAM
   (`systemd/agent-build.slice`). A second slot opens only while there is enough free memory, at half the jobs.
   Past the cap the kernel slows and then kills a compiler inside the slice; the desktop and the agents' own
   shells keep running.
2. **Compile in the lock, test outside it.** `ad-build test` compiles the tests while holding the lock and runs
   them after letting it go, so a long test run never blocks anyone else's build.
3. **One worktree per task, each with its own build output.** `ad-kit new NAME` makes a git worktree and branch, a
   private build dir (for Rust: its own `CARGO_TARGET_DIR`), an env file, and applies local-only dev patches with a
   pre-commit hook that refuses to commit them. `ad-reap` cleans up what agents leave behind.
4. **Headless, private UI sessions.** UI checks run in a private compositor per worktree, with fake data and audio
   off, never on the human's screen (`examples/yapfast/bin/yui` shows one).
5. **A PreToolUse guard hook.** `hooks/agent-guard.sh` blocks the few shell commands that hurt everyone: pattern
   kills, starting the human's protected app, `rm` on live data, `git push` and `gh pr create`.
6. **Rated agent presets.** Rate every task 0 to 3 before spawning; the preset you pick IS the rating, and it sets
   model, effort and the standard brief (`agents/`).
7. **Gate scripts with one-line output.** `ad-gate` runs fmt, lint and tests and prints one line per step;
   `ad-build` leaves a short `failure.txt`; `ad-wait` returns before the prompt cache expires; `ad-peek` shrinks
   pictures before an agent looks at them.

## Quick start

```sh
git clone <this repo> ~/agent-devtools
export PATH=~/agent-devtools/bin:$PATH

# 1. the memory cap (once per machine)
cp ~/agent-devtools/systemd/agent-build.slice ~/.config/systemd/user/
systemctl --user daemon-reload
sudo systemctl enable --now systemd-oomd        # optional: the pressure kill

# 2. a config in your project's main checkout (every worktree finds it there)
cp ~/agent-devtools/agentdev.conf.example ~/src/myproject/agentdev.conf   # edit BUILD_CMD, TEST_CMD, GATE_STEPS

# 3. the guard hook, in ~/.claude/settings.json under "hooks"
#    "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "~/agent-devtools/hooks/agent-guard.sh"}]}]
mkdir -p ~/.config/agentdev && cp ~/agent-devtools/hooks/guard.conf.example ~/.config/agentdev/guard.conf

# 4. the agent presets
cp ~/agent-devtools/agents/*.md ~/.claude/agents/

# then, per task (or let the agent do it, the presets tell it to):
cd ~/src/myproject
ad-kit new fix-login          # worktree ../myproject-worktrees/fix-login, own build dir
ad-build -C ../myproject-worktrees/fix-login            # build under the lock, in the slice
ad-gate ../myproject-worktrees/fix-login --quick        # one line per step
ad-kit rm fix-login           # worktree + build dir gone; the branch stays if it has unmerged commits
ad-reap                       # what else can go (dry run)
```

Requirements: bash 4.4+, git 2.38+ (`merge-tree --write-tree`), util-linux `flock`, python3. Optional: systemd
user session (the slice), jq (the hook), ImageMagick 7 (`ad-peek`), gh (`ad-conflicts`), sccache.

## The tools

| tool | what it does | general or Rust |
|---|---|---|
| `ad-lock CMD...` | runs CMD holding a slot of the machine's build lock. Slot 2 only while `MemAvailable` is above a floor, and with fewer jobs. Re-entrant (`AD_LOCK_HELD`), `flock -o` so a daemon a build spawns never inherits the lock | general |
| `ad-build [-C WT] [build\|test\|run CMD\|free CMD\|cargo-test]` | the one way agents build: lock, memory-capped slice, the worktree's env, full log in `.local/agentdev/build.log`, a short `failure.txt` on failure, time measured from when the lock was taken plus how long it waited | general (`cargo-test` mode is Cargo) |
| `ad-kit new\|clean\|rm\|list\|path` | a worktree per task with its own build dir and env, local-only patches guarded by a pre-commit hook, a disk floor check | general |
| `ad-reap [--days N] [--apply]` | **new**, see below. Finds merged, idle and orphaned worktrees and build dirs; dry run by default | general |
| `ad-gate [WT] [--quick]` | runs the configured fmt/lint/test steps, one summary line each; tolerates a list of failures already on the base branch | general |
| `ad-wait CMD...` / `ad-wait --wait ID` | runs a long command in the background, returns within about 4 minutes with `ok`, the failure tail, or `running id=...` | general |
| `ad-peek FILE [--crop]` / `ad-peek --diff A B` | a small preview of a big picture, or only the changed region of two pictures side by side | general |
| `ad-conflicts` | every local task branch against main AND every open PR (`git merge-tree`, no checkout); only the rows that conflict | general (GitHub) |
| `ad-integrate LIST` | rebuilds an integration branch from a list of merges and picks in a scratch worktree, with git rerere replaying old resolutions; `--train` learns them from the real history | general |
| `ad-brief [TOPIC]` | prints the standard brief block plus a topic block, so every agent gets the same current rules | general |
| `ad-watch` | live terminal view: the most recently saved diff across all worktrees | general |
| `ad-rust-affected` | runs only the tests a diff touches: file to crate to `--test NAME` or a `--lib` module filter; `--rdeps` adds dependent crates | Rust |
| `ad-rust-snap LOG` | turns a cargo log into a short failure file: each error once at file:line, failing tests with their panic line, sha and diff stat | Rust |
| `rustc-sccache-wrapper` | sccache as cargo's rustc wrapper, minus the `CARGO_*` variables that made every crate miss across worktrees | Rust |
| `hooks/agent-guard.sh` | Claude Code PreToolUse hook: blocks pattern kills, launching protected binaries, `rm` on protected folders, publishing. `tests/guard-test.sh` has 25 cases | general |
| `systemd/agent-build.slice` | MemoryHigh 9G, MemoryMax 10G, MemorySwapMax 3G, CPU/IO weight 50, oomd kill at 70% memory pressure (values for 15 GB) | general (systemd) |
| `agents/dev-*.md` | five rated Claude Code agent presets (below) | general |

Every tool takes `--help`.

## Rating tasks: the agent presets

Before spawning an agent, rate the task by the highest signal it hits:

| level | looks like | who |
|---|---|---|
| 0 trivial | one command, a rename, run checks, a short doc edit | no agent: do it yourself |
| 1 routine | clear spec, one file, an existing pattern to copy | `dev-routine` (smaller model, medium effort) |
| 2 moderate | a feature in one subsystem, unfamiliar code, or needs taste | `dev-fix` (smaller model, high effort); `dev-review` for batch reviews |
| 3 hard | shared core, public APIs, security, concurrency, conflict-heavy merges | `dev-core`, `dev-merge` (largest model, high effort) |

Bump a task up a level when a mistake breaks everything, the spec is vague, it spans many files, or a cheaper
attempt already failed. If an agent comes back wrong, re-rate up and start a fresh one with notes instead of
resuming the old one. Each preset carries the same standard brief (`briefs/standard.md`): which tools to use,
safety rules, and a fixed three-part report (done with shas, checks run, not checked).

Two more rules that came from measuring usage: one deliverable per agent (long-lived agents past about 200 turns
were 58% of usage), and reviews in one batch pass, never one review per item.

## Numbers

From the setup in `examples/yapfast/` (12 threads, 15 GB RAM, other agents building at the same time):

- **RAM:** a full build at -j 12 peaks near 11 GB for the whole machine. Builds are capped at 10 GB (9 GB soft);
  the second lock slot needs 6 GB free and runs at -j 6.
- **Build lock:** up to 15 agents queued on it at once. Compiling tests in the lock and running them outside it
  removed the 35 to 40 minute holds.
- **sccache across worktrees:** 0 of 746 cache hits before the wrapper, 80 to 85 percent after. A fresh
  worktree's first `cargo check` went from 156 s to 135 s.
- **New task to first build:** 317 to 336 s for a new worktree with an empty build dir; about 1 s plus a 6 to 13 s
  rebuild from a prebuilt slot (`examples/yapfast/bin/ypool`).
- **Affected tests:** 1.8 s instead of 13 s for a one-file change in an 875-test crate.
- **Integration rebuilds:** a 14-step list with 92 conflicting files replays fully in 8 s once rerere is trained
  (training took 10 s).
- **Usage:** 27.7% of one week's usage came from waits longer than the prompt cache; `ad-wait` returns before that.

## ad-reap (the new tool)

Agents make worktrees and 5 GB build dirs and do not always clean them up; the disk fills and every agent fails
at once. `ad-reap` sorts every task worktree and build dir. A real dry run on a toy repo set up with one of
each case (the sizes are small because the toy build dirs are):

```
VERDICT WORKTREE                   BRANCH                   IDLE_D     SIZE  WHY
KEEP    docs-pass                  docs-pass                     0     872K  uncommitted changes
REAP    fix-login                  fix-login                     0     652K  all commits in origin/main
KEEP    host-api                   host-api                      0       1M  a process is running in it
IDLE    theme-picker               theme-picker                 21     196K  2 unmerged commit(s), branch kept
ORPHAN  old-spike-target           -                             -     744K  no worktree
ad-reap: dry run, would free about 2M (--apply to do it)
```

It never removes a worktree with uncommitted changes or one a process is running in (it reads every process's
working directory from `/proc`), and never deletes a branch with unmerged commits: for an idle unmerged branch it
removes only the worktree and build dir, and `git worktree add` brings the work back.

## Ideas not built yet

- **Per-agent usage report.** Read the agent transcripts (Claude Code keeps them as JSONL) and print tokens,
  turns, cache misses and long waits per agent and per preset, so the rating table can be tuned with data.
- **Cross-machine job runner.** Send a build or a Windows-only test to another machine on the LAN through a git
  branch (`wip/JOB`), get the log and a result line back. Lets one weak laptop orchestrate a strong desktop.
- **Fair lock queue.** `flock` is not first-come-first-served; a ticket file in front of it would stop one
  agent from waiting 20 minutes while newer ones win.
- **Pause switch.** One command that freezes every agent build (`systemctl --user freeze agent-build.slice`)
  while the human plays a game or joins a call, and thaws it after.
- **Context budget alarm.** A PostToolUse hook that warns an agent when a single tool result is huge and suggests
  the smaller tool (`ad-peek`, the failure file, `ad-gate`).

## Related tools

Parts of this exist elsewhere, some more polished. If you only need one piece, look at these first:

- [fgate](https://docs.rs/crate/fgate) - a build gate for agents sharing one machine and one Cargo target dir: per-profile locks, a queue, memory and CPU guards. Its author also found that memory runs out before CPU.
- [Claude Code worktrees](https://docs.claude.com/en/docs/claude-code) - Claude Code can put each agent session in its own git worktree by itself.
- [Claude Squad](https://github.com/smtg-ai/claude-squad) - runs several coding agents side by side, each in its own worktree and terminal.
- cgroup v2 `memory.high` / `memory.max` (systemd slices) - the standard way to cap a group of processes; the [AgentCgroup](https://arxiv.org/abs/2602.09345) paper measures it for AI agents.

What this repo adds is the combination, tuned on one real project: the lock and the memory-capped slice together, a guard hook, rated agent presets, headless UI sessions, affected-tests-only runs and rerere replays, with the numbers above.

## Tests

```sh
tests/smoke.sh          # 30 checks on a throwaway toy repo: kit, lock, build, gate, wait, reap, integrate
SMOKE_SLICE=1 tests/smoke.sh   # also checks a build really runs in agent-build.slice
tests/guard-test.sh     # 25 commands through the hook, block or pass
```

## License

MIT, see `LICENSE`. Nothing in this repo is copied from Yapfast's code (which is GPL-3.0); the Yapfast-specific
scripts in `examples/yapfast/` are my own tooling around it.
