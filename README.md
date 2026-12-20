# IZhyll

**Execute fast. Fail safely.**

Interactive Linux shell in Zig 0.16.0 with triple defense-in-depth against accidental destructive expansions (no word-splitting, provenance-aware workspace policy, and scoped Linux Landlock ABI 3+ kernel confinement), plus tamper-evident SHA-256 execution receipts. [Guía en español](GUIA.md) · [Batch ledger](LEDGER.md) · [Contract](SPEC.md).

## Security modes

| Flag | Mode | Writes / Redirects | Deletions (`unlink`/`rmdir`) |
|---|---|---|---|
| *(default)* / `--readonly` | `readonly` | Blocked everywhere (policy + kernel) | Blocked everywhere (policy + kernel) |
| `-w` / `--workspace DIR` | `workspace_safe` | Allowed **only** inside `DIR` + `/dev/null` | Blocked **everywhere** (policy + kernel `EACCES`) |
| `-W` / `--workspace-dev DIR` | `workspace_dev` | Allowed **only** inside `DIR` + `/dev/null` | Allowed **only** inside `DIR` with quoted, non-empty targets; outside `DIR` stays kernel read-only |

Add `--allow-write DIR` (repeatable) for additional writable roots and `--receipts PATH` to append SHA-256 hash-chained JSONL receipts (verify offline with `izhyll --verify-receipts PATH`).

## Build and test

Requires Zig 0.16.0, glibc, Linux headers (Landlock ABI 3+), GNU Readline dev files, and Python 3.12.

```sh
zig build -j1
zig build test -j1 --summary all
python3 -I tests/cli.py -v
python3 -I tests/shell.py -v
```

## Release build & Fuzzer Deletista

```sh
zig build -Doptimize=ReleaseSafe -j1 --prefix .runs/bloque-d-release
IZHYLL_BIN="$PWD/.runs/bloque-d-release/bin/izhyll" python3 -I tests/cli.py -v
IZHYLL_BIN="$PWD/.runs/bloque-d-release/bin/izhyll" python3 -I tests/shell.py -v
IZHYLL_BIN="$PWD/.runs/bloque-d-release/bin/izhyll" python3 -I tests/fuzz_deletist.py --cases 200 --seed 20261219 --json
IZHYLL_BIN="$PWD/.runs/bloque-d-release/bin/izhyll" python3 -I ops/izhyll_client.py --self-test
```

## Scope

Complete Bloques A–D (`1.0.0-rc1`): pipelines (`|`, `!`, `&&`, `||`, `;`, `&`), redirections (`<`, `<<`, `<<-`, `<<<` via zero-filesystem `memfd_create`/pipe, `>`, `>>`, `2>`, `2>>`, `2>&1`), local and per-command assignments (`K=V`), rich parameter expansions without word-splitting (`${VAR:-def}`, `${VAR:+alt}`, `${#VAR}`, `${VAR#pre}`, `${VAR%suf}`, `$?`, `$$`, `$!`, `$#`, `$0..$9`), checked integer arithmetic (`$((...))`), Landlock-preserving command substitution (`$(...)`), provenance-aware fail-closed globbing (`*.zig`, never expanding `$VAR`), full control flow (`if/elif/else/fi`, `for`, `while/until`, `case`, `{ ...; }`, `( ... )` subshells, functions with `return`/`break`/`continue`, `test`/`[ ]`), `set -e/-u/-o pipefail/--`, POSIX job control (`&`, `jobs`, `fg`, `bg`, `wait`, `kill`), `alias`/`unalias`, `trap` (`EXIT`/`ERR`/signals), declarative `.izhyll.json` profiles (`--profile`, monotonic tightening), bounded workspace safe-trash & undo (`trash`, `undo`/`restore`, `trash-list`, `trash-purge`, `--safe-delete`), native typed dataflow pipelines (`df from-csv|to-csv|to-table|where|select|sort-by|group-count|stats`), structured JSONL v1 agent protocol (`izhyll --agent` + `ops/izhyll_client.py`), SHA-256 hash-chained receipts, GNU Readline interactive sessions, and the differential Fuzzer Deletista (`tests/fuzz_deletist.py`). Keep your usual login shell.
