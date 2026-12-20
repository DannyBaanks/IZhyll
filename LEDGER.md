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
