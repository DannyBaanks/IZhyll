# IZhyll Engineering & Agent Build Ledger

Every wave of IZhyll was built by isolated parallel or serial coding workers, audited file-by-file by the coordinator, and verified against Zig unit tests, E2E/PTY suites, and the differential Fuzzer Deletista. Failures, retries, and quota cutoffs are recorded honestly below. Raw private transcripts stay in ignored `.runs/`.

## Batch 01 · Bootstrap (`52462b5` · 2026-12-17)

Serial isolated clones inside Bubblewrap (`--unshare-all`, `rm`/`rmdir`/`unlink` masked) with local relay (`deepseek-v4.1-flash-1017`).

| Module | Outcome | Notes |
|---|---|---|
| `tests/canary/argv.zig` | Integrated (`4df9248`) | Byte-exact cardinality fixtures for `CLAUDE-INCIDENT-20261217-001`. |
| `src/lex.zig` | Integrated (`872f47e`) | Coordinator fixed newline operator boundary handling and added regression tests. |
| `src/preview.zig` | Integrated (`3d056ca`) | Retried once after transient DNS failure before any edit. |

## Wave 1 · Bloque A: Security Core (`61b7438` · 2026-12-19)

Bubblewrap isolated workers (`deepseek-v4.1-flash-1017`, `qwen4-35b-a3b`, `spur-glm-5-3`).

| Module | Outcome | Notes |
|---|---|---|
| `src/policy.zig` | Integrated | Provenance-aware destructive command &amp; redirect policy (`CLAUDE-INCIDENT-20261217-001`). First attempt timed out/failed; second run passed cleanly. |
| `src/sandbox.zig` | Integrated | Pure `std.os.linux` Landlock ABI 3+ (`readonly`, `workspace_safe`, `workspace_dev`). |
| `src/receipt.zig` | Integrated | SHA-256 hash-chained JSONL receipts with automatic credential redaction &amp; offline verifier. |
| `src/vars.zig` | Integrated | Local/exported store + rich expansions without word-splitting. |

**Gate (`61b7438`, `ReleaseSafe`):** `52/52` Zig tests, `5/5` `cli.py`, `17/17` `shell.py`.

## Wave 2 · Bloque B: Scripting Engine (`bc4e999` + `b2d9210` · 2026-12-19)

Bubblewrap isolated workers (`qwen4-35b-a3b`, `spur-glm-5-3`); added SSE `reasoning_content` filtering to `ops/swarm_run.py`.

| Module | Outcome | Notes |
|---|---|---|
| `src/glob.zig` | Integrated | Fail-closed provenance globbing (never globs `$VAR`); coordinator fixed `[` builtin triggering `hasActiveGlob` without closing `]`. |
| `src/arith.zig` | Integrated | Checked `$((...))` integer arithmetic with overflow, div-by-zero, and short-circuiting. |
| `src/cmdsub.zig` | Integrated | Landlock-inheriting `$(...)` without word-splitting. |
| `src/test_expr.zig` | Integrated | `test` / `[ ... ]` file, string, and integer predicates. |
| `src/script.zig` | Integrated | Recursive-descent control-flow AST (`if`/`for`/`while`/`until`/`case`/`{}`/functions). |
| `tests/incident_20261219.json` | Added (`b2d9210`) | Added immediately after `CLAUDE-INCIDENT-20261219-002` (3 parallel Sonnet 5.5 workers repeating the exact unquoted `$PWD` wipe 48h after Opus 5.5). |

**Gate (`b2d9210`):** `81/81` Zig tests, `5/5` `cli.py`, `23/23` `shell.py`.

## Wave 3 · Bloque C: Agent Runtime, Jobs, Heredocs &amp; Fuzzer (`c6fbb96` · 2026-12-19)

**Dogfooding milestone:** all 4 workers ran **caged inside IZhyll's own Linux Landlock sandbox** (`ops/agy_swarm_run.py`, private clones, everything outside clone kernel read-only). Dogfooding uncovered a real Landlock ABI edge case (`/dev/ptmx` char-device root returning `EINVAL` with directory rights), fixed immediately in `src/sandbox.zig`.

| Module | Worker | Outcome | Notes |
|---|---|---|---|
| `src/heredoc.zig` | Opus 5.5 (caged) | Integrated (`30/30` tests) | Landlock-safe `memfd_create`/pipe heredocs (`<<EOF`, `<<-EOF`, `<<<`) + `set -euo pipefail`. Finished file right before 5h quota cutoff. |
| `tests/fuzz_deletist.py` | Opus 5.5 (caged) | Integrated (`200/200 PASS`) | Differential Bash vs IZhyll fuzzer across 8 adversarial families + SHA-256 oracle. Finished file right before 5h quota cutoff. |
| `src/jobs.zig` | Opus 5.5 (caged) | Integrated (`8/8` tests) | POSIX job control table (`&`, `jobs`, `fg`, `bg`, `wait`, `kill`). Coordinator fixed 2-line `waitAll` reaping of already-done jobs. |
| `src/agent.zig` | Gemini Neon | Integrated (`33/33` tests) | Structured JSONL v1 `--agent` server after Opus 5.5 worker hit 5h quota. Coordinator also detached `receipt_fd` in forked shell children to keep monotonic receipt sequence integrity. |

**Gate (`c6fbb96`, `ReleaseSafe` `5a2f366f6bf2`):** `121/121` Zig tests, `6/6` `cli.py`, `27/27` `shell.py`, Fuzzer Deletista `200/200 PASS` (`62/62` Bash catastrophes prevented, `0` escapes).

## Wave 4 · Bloque D (`1.0.0-rc1`): Safe-Trash, Dataflow, Profiles &amp; Client (`910811e` · 2026-12-19)

4 parallel Codex `gpt-6-luna` (`xhigh`) workers **caged inside IZhyll's own Landlock sandbox** (`ops/codex_swarm_run.py`) with ephemeral `CODEX_HOME` scrubbed on exit.

| Module | Outcome | Notes |
|---|---|---|
| `src/profile.zig` | Integrated (`11/11` tests) | `alias`/`unalias` with cycle detection, `trap`, and monotonic `.izhyll.json` profiles. Clean first-try commit (`7a56f05`). |
| `ops/izhyll_client.py` | Integrated (`3/3` tests) | Zero-dependency persistent Python client for `izhyll --agent` with thread safety and receipt verification. Clean first-try commit (`b9ff378`). |
| `src/dataflow.zig` | Integrated (`7/7` tests) | Pure-Zig `df` pipelines (`from-csv`/`to-csv`/`to-table`/`where`/`select`/`sort-by`/`group-count`/`stats`). Coordinator added numeric-string awareness to `sort-by` for CSV pipelines. |
| `src/trash.zig` | Integrated (`12/12` tests) | Bounded `.izhyll-trash/` safe-trash + `undo`/`restore` + `--safe-delete`. Timed out at 480s after writing complete implementation; coordinator cleaned 2 test-only assertions (hardcoded expected SHA-256 and purge count) and verified `12/12` pass. |

**Gate (`910811e`, `ReleaseSafe` `37fd0caab864`):** `135/135` Zig tests, `6/6` `cli.py`, `30/30` `shell.py`, `3/3` `izhyll_client.py`, Fuzzer Deletista `200/200 PASS` (`62/62` Bash catastrophes prevented, `0` escapes).

## Waves 5–7 · IZhyll Console Core &amp; GPU Engine (`M0`–`M3` · `f93acd8`..`1bc7511` · 2026-12-20)

10 parallel Codex `gpt-6-luna` (`xhigh`) workers across 3 waves, all **caged inside IZhyll's own Landlock sandbox** (`ops/codex_swarm_run.py`) — **10/10 first-try passes** after freezing self-contained contracts (`src/term/contracts.zig`, `src/ui/types.zig`):

| Wave / Milestone | Modules | Outcome &amp; Audit Notes |
|---|---|---|
| M0 (`f93acd8`) | `docs/CONSOLE_SPEC.md`, `src/term/contracts.zig` | Frozen VT, grid, Kitty keyboard, Zero-Top-Tabs layout, and per-pane security contracts. |
| Wave 5 / M1 (`b9b405b`) | `vt_parser.zig`, `grid.zig`, `unicode.zig`, `keyboard.zig`, `emulator.zig`, `tests/term_oracle.py` | Full VT500/xterm/DEC `?2026`/Kitty `CSI u` headless engine. Coordinator fixed empty-CSI `parseCsiParams`, CAN/SUB global abort, and `reflowPrimary` loop advancement (`165/165` Zig tests, `3/3` oracle). |
| Wave 6 / M2 (`91dc125`) | `pty.zig`, `mux.zig`, `agent_watcher.zig`, `session.zig` | Raw Linux PTY/`epoll` mux + binary splits + live receipt/trash telemetry + `SessionManager` with dual-pane real Landlock E2E. Coordinator switched `EpollMux.wait` to stack `[64]epoll_event` and added `.ignore_unknown_fields = true` + `"op":"add"` trash manifest support (`185/185` Zig tests). |
| Wave 7 / M3 (`1bc7511`) | `font_atlas.zig`, `gl_renderer.zig`, `window.zig`, `console_main.zig`, `tests/ui_smoke.py` | Separate `zig build console` target (SDL2 + OpenGL 3.3 Core + FreeType2 + Fontconfig + HarfBuzz). Coordinator fixed FreeType 26.6 underline scaling and SDL event drain loop; verified live OpenGL frames + Landlock receipt under `Xvfb` (`0.826s`). |

## Waves 8–10 · Zero-Top-Tabs UI, Shell 1:1 Parity &amp; Desktop Integration (`M4`–`M6` · `e175912`..`a6fffb8` · 2026-12-20)

10 parallel **AGY Gemini Helium High** workers across 3 waves, all **caged inside IZhyll's own Landlock sandbox** (`ops/agy_swarm_run.py`) — **10/10 first-try passes** in `43s`–`3m46s` each:

| Wave / Milestone | Modules | Outcome &amp; Audit Notes |
|---|---|---|
| Wave 8 / M4 (`e175912`) | `src/ui/config.zig`, `chrome.zig`, `palette.zig`, `agent_hud.zig`, `tests/ui_hud_test.py` | Hot-reload `ui.json`, 5 themes (`nebius`, `midnight`, `nord`, `gruvbox`, `paper`), clickable Zero-Top-Tabs chrome, 25-action fuzzy Command Palette, live Agent HUD (`43/43` standalone tests first try). |
| Wave 9 / M5 (`05c2259`) | `src/builtins_ext.zig`, `test_ext.zig`, `completion.zig` | `source`/`.`, `eval`, `exec`, `shift`, `read`, `printf`, `type`, `command`, `local`, `[[ ... ]]` with linear-time Thompson-NFA regex (`=~` + `BASH_REMATCH`), non-splitting `"$@"`, secret-redacting persistent history + auto-quoting completion (`56/56` standalone tests first try; `200/200` Fuzzer Deletista `0` escapes). |
| Wave 10 / M6 (`a6fffb8`) | `ops/desktop_integration.py`, `ops/agent_profiles.json`, `tests/tui_parity.py` + OSC 52/9/777 in `console_main.zig` | GNOME `.desktop` + SVG icon + `notify-send` bridge, 7 least-privilege profiles, and `6/6` real PTY/VT parity certification (`izhyll`, `tmux`, `htop`, `codex`/`agy`/`claude`, `izhyll-console`). |

## M7 · Release `v1.0.0` (2026-12-20)

- Added reproducible benchmarks (`tests/bench_console.py`, hashed evidence in `evidence/console-v1/`) and Debian `.deb` packager (`ops/package_deb.py`), updated CI to run full headless OpenGL/HUD/TUI/deb gates.
- **`v1.0.0` `ReleaseSafe -Dcpu=baseline` verified:** `izhyll` (`6.59 MiB`, `df9579a58a0e`), `izhyll-console` (`4.86 MiB`, `135a11aaca83`), `.deb` (`2.40 MiB`), `35.86 MiB/s` VT throughput, `0.259 ms` p50 PTY latency, `4.06 MiB` idle shell RSS, `226/226` Zig tests, `32/32` shell E2E, `9/9` console/HUD/TUI parity, `200/200` Fuzzer Deletista (`0` escapes).

## Audit fixes (2026-12-21)

Audit of `bafee97`. Regressions live in `tests/shell.py`, `tests/ui_smoke.py` and the Zig unit tests.

- `workspace_dev` and the agent presets refuse `$HOME` or a parent (a desktop launch starts there); console presets honor `-W DIR`.
- The workspace root itself can no longer be an `rm` target.
- `--safe-delete` covers wrappers, pipelines, assignments, redirects and agent `exec_argv`; unroutable `find`/`xargs` deletions are denied; trash ids are allocated under a lock.
- `set -e` stops `for`/`while` loops and keeps the failing status.
- `SessionManager.pump` drains a bounded amount per pane, so continuous output no longer freezes the console.
- The fuzzer used the workspace as `$HOME`; it now uses a separate one and treats a startup refusal as an error.

Second batch, same audit. Regressions in `tests/shell.py` (`AuditJournalAndProfile`, `Terminal`), `tests/ui_scrollback.py` and the Zig unit tests.

- Profiles can only name `allow_write`/`receipts` paths inside the workspace.
- Receipts cover subshells, `$()`, compound pipelines, `&` and `exec`; sessions and panes can share one journal (POSIX record lock, chain resumed from the last entry). Files that are not journals are refused.
- Agent timeouts kill the call's session, not only its first process group.
- Interactive history is opened before Landlock, so it persists in every mode.
- The console shows its scrollback. Copying from the alternate screen with history present no longer hits a null unwrap.
- README/SECURITY state that services outside the sandbox are not confined. Documentation only; no escape was executed.
- Zig 0.16 `std.os.linux.F.SETLK` has the wrong value on x86_64 (`@sizeOf(usize) == 64`); `src/receipt.zig` defines its own.
