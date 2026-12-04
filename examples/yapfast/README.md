# Real-world use: Yapfast

These tools started as a set of `y*` scripts for working on [Yapfast](https://github.com/yapfast/yapfast), a Rust
desktop chat client created and maintained by wiredtenshi. I am a contributor, not its author: I use these scripts
to run many coding agents at once on my Yapfast branches (bug fixes, PRs, work on the plugin system, plugin ports). Yapfast is a
big Cargo workspace (about 670 crates in a full build) built inside a Nix dev shell, on one 12-thread, 15 GB machine.

This folder shows what the generic tools looked like in that setup.

| file | what it is |
|---|---|
| `agentdev.conf` | the generic tools configured for Yapfast (Nix dev shell, `fast` profile, a second lock slot at -j 6) |
| `agents/yap-fix.md` | one of the six real agent presets (paths generalized), to compare with `agents/dev-fix.md` |
| `bin/yui` | headless UI sessions: each worktree gets its own private Weston compositor + a fake Discord server, so an agent can "look" at the app (a text dump of the window first, a screenshot only when pixels matter) without touching the real screen. Wraps Yapfast's own `scripts/ui-session` |
| `bin/ypool` | prebuilt worktree slots: an always-built `origin/main` with a warm build dir, handed to a new task in about 1 s. A systemd timer refreshes it at night when the machine is idle |
| `bin/ywincheck` | "does it still compile for Windows?" from Linux: `cargo xwin check --target x86_64-pc-windows-msvc` under the build lock, errors only |

They call things that are not in this repo (a private devtools patch applied with `ydt`, Yapfast's
`scripts/ui-session`), so read them for the pattern; they do not run as-is.

## Numbers from that setup

All on the machine above, with other agents' builds running (load average often 7 to 25).

| what | before | after |
|---|---|---|
| machine freezes from builds | hard freezes needing a reset; one boot log had 139 OOM-kill lines | builds capped at 10 GB in `agent-build.slice` (9 GB soft); a runaway build is killed inside the slice instead of freezing the machine |
| sccache hits in a second worktree | 0 of 746 (per-worktree `CARGO_TARGET_DIR` was in every cache key) | 592 to 636 of 746 (80 to 85 percent) with `rustc-sccache-wrapper` |
| cold `cargo check` of a fresh worktree | 156 s | 135 s (cache filled by another worktree) |
| first runnable build for a new task | 317 to 336 s (new worktree, empty target) | about 1 s hand-out + 6 to 13 s edit rebuild (`ypool` slot) |
| tests for a one-file change | 13.0 s (whole crate lib, 875 tests) | 1.8 s (`ytest` -> `ad-rust-affected`) |
| look at a screen of the app | a real window on the human's desktop | `yui start` 8.3 s once, then goto + text dump + screenshot in 1.5 s |
| lock queue | up to 15 agents waiting; one 35 to 40 minute test run held the lock | tests compile in the lock and run outside it |
| rebuild a 14-step integration branch (92 conflicting files) | by hand | 8 s with rerere after a 10 s `--train`, 92 of 92 files replayed |
| agent waits | 27.7% of all usage in one measured week came from tool calls that blocked longer than the prompt cache lives | `ad-wait` returns within about 4 minutes and is called again |

## The y* tools and where they went

| original | in this repo | notes |
|---|---|---|
| `ylock` | `bin/ad-lock` | generalized: paths from config, second slot gated on free memory |
| `ycargo` | `bin/ad-build` | generalized: any build/test command; the Nix shell and the plugin-ports repo detection are config now |
| `kit`, `kit-clean` | `bin/ad-kit` | generalized; the devtools and fixture patches became `KIT_PATCHES` |
| `ytest` | `bin/ad-rust-affected` | still Cargo-only; the private-patch filter was dropped |
| `ysnap` | `bin/ad-rust-snap` | Cargo/rustc log parser, unchanged logic |
| `ygate` | `bin/ad-gate` | steps come from config instead of Yapfast's crate names |
| `ywaitfor` | `bin/ad-wait` | unchanged logic |
| `ypeek` | `bin/ad-peek` | unchanged logic |
| `yconflicts` | `bin/ad-conflicts` | repo, remote, author and skip list from config |
| `yintegrate` | `bin/ad-integrate` | the build step is `ad-build`; list file is an argument |
| `ybrief` | `bin/ad-brief` | reads brief files instead of Yapfast's notes |
| `ywatch` | `bin/ad-watch` | worktrees found with `git worktree list` |
| `rustc-wrapper` | `bin/rustc-sccache-wrapper` | unchanged logic |
| `yapfast-guard.sh` | `hooks/agent-guard.sh` | protected binaries and folders from a config file; publish blocking added |
| `ybuild.slice` | `systemd/agent-build.slice` | unchanged values |
| `yap-*` presets | `agents/dev-*.md` | rated presets without the Yapfast-specific rules |
| `yui`, `ypool`, `ywincheck` | `examples/yapfast/bin/` | Yapfast-specific, kept as examples |
| `ydt`, `ylive`, `yplug`, `yport-lint`, `yport-parity`, `yport-check`, `port-kit`, `yapi`, `ytheme-lint` | not included | tied to Yapfast's code and its plugin system (some are patches of Yapfast's GPL code, or tests that live inside it) |
| `yswap`, `ysend`, `ypr` | not included | personal: swapping my own running build, sending pictures to my own chat, posting PRs from my account |
