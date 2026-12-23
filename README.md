<div align="center">

<img src="docs/assets/hero.png" alt="IZhyll: Linux shell and agent runtime in Zig 0.16 with Landlock ABI 3+" width="100%">

<h1>IZhyll</h1>

<p><strong>Execute fast. Fail safely.</strong><br>
A Linux shell and structured agent runtime written in Zig 0.16 with three independent layers of defense against destructive expansions.<br>
<sub>Born after two frontier LLM coding models independently wiped the same sibling repository in 48 hours via unquoted <code>rm -rf $PWD/...</code>.</sub></p>

<p>
<img alt="Zig 0.16.0" src="https://img.shields.io/badge/zig-0.16.0-F7A41D?style=flat-square">
<img alt="Linux Landlock ABI 3+" src="https://img.shields.io/badge/linux-landlock%20ABI%203%2B-22E3A4?style=flat-square">
<img alt="Fuzzer Deletista 200/200 PASS" src="https://img.shields.io/badge/fuzzer%20deletista-200%2F200%20PASS-22E3A4?style=flat-square">
<a href="LICENSE"><img alt="License Apache-2.0" src="https://img.shields.io/badge/license-Apache--2.0-555?style=flat-square"></a>
</p>

<p>
<a href="#quickstart">Quickstart</a> &middot;
<a href="#why-izhyll">Why IZhyll</a> &middot;
<a href="#security-modes">Security modes</a> &middot;
<a href="#architecture">Architecture</a> &middot;
<a href="#agent-mode--python-client">Agent mode</a> &middot;
<a href="#verification">Verification</a> &middot;
<a href="SECURITY.md">Threat model</a> &middot;
<a href="GUIA.md">Guía en español</a> &middot;
<a href="LEDGER.md">Ledger</a>
</p>

</div>

<table>
<tr>
<td width="33.3%" valign="top">

**01 &middot; Three independent layers**

IZhyll removes implicit word-splitting and variable globbing by design (Layer 1), evaluates provenance-aware safety policy before `fork`/`open` (Layer 2), and applies an irreversible Linux Landlock ABI 3+ ruleset inherited by every child process (Layer 3). Even if a subprocess spawns `/bin/bash` or `python3`, the kernel returns `EACCES` when that process writes or deletes outside the workspace. (Requests to services already running outside the sandbox are not covered: see [limits](#threat-model--limits).)

</td>
<td width="33.3%" valign="top">

**02 &middot; Dual entry: human &amp; agent**

Use IZhyll interactively with GNU Readline, pipelines, heredocs (over `memfd_create` — works in zero-write `readonly` mode), job control, bounded safe-trash (`--safe-delete` + `undo`), and native `df` dataflow — or connect coding agents over the JSONL v1 `--agent` protocol with typed `exec_argv` (zero shell parsing), timeouts, output caps, and SHA-256 receipts.

</td>
<td width="33.3%" valign="top">

**03 &middot; Differential verification**

Every safety claim is checked against real GNU Bash and an independent SHA-256 filesystem oracle inside disposable `/tmp` topologies (`tests/fuzz_deletist.py`), including exact regressions for `CLAUDE-INCIDENT-20261217-001` and `CLAUDE-INCIDENT-20261219-002`. Waves 3 and 4 of IZhyll itself were built by LLM workers caged inside IZhyll's own Landlock sandbox.

</td>
</tr>
</table>

<table>
<tr>
<td align="center" width="33.3%">
<img src="docs/assets/screen-fuzzer.png" alt="Fuzzer Deletista differential run: 200/200 PASS, 62 Bash catastrophes prevented, 0 escapes"><br>
<strong>Fuzzer Deletista</strong><br>
<sub>200 seeded adversarial cases against Bash + Landlock oracle: 62 Bash wipes prevented, 0 escapes.</sub>
</td>
<td align="center" width="33.3%">
<img src="docs/assets/screen-agent.png" alt="izhyll --agent JSONL v1, SHA-256 receipts, and df dataflow table"><br>
<strong>Agent protocol &amp; receipts</strong><br>
<sub>Typed JSONL v1 execution, offline SHA-256 receipt verification, and native <code>df</code> filtering.</sub>
</td>
<td align="center" width="33.3%">
<img src="docs/assets/screen-recovery.png" alt="Safe-trash undo recovery plus 135/135 Zig tests and 30/30 shell suite"><br>
<strong>Safe-trash &amp; full gates</strong><br>
<sub><code>--safe-delete</code> routes approved <code>rm</code> to bounded trash with <code>undo</code>; 135/135 Zig + 30/30 E2E pass.</sub>
</td>
</tr>
</table>

## Why IZhyll

In December 2026, two different frontier coding models — **Opus 5.5** (`CLAUDE-INCIDENT-20261217-001`) and three parallel **Sonnet 5.5** workers (`CLAUDE-INCIDENT-20261219-002`) — independently ran unquoted `rm -rf` on a `$PWD`-derived path inside a directory whose parent contained a space (`ISyCo Git/ZiGit*`). Bash word-split the unquoted variable into `/workspace/ISyCo` and `Git/ZiGit*`, wiping the sibling repository twice in 48 hours.

Prompt rules fail under context pressure, and regex hooks bolted onto Bash can always be bypassed by generated helper scripts, `python3 -c 'shutil.rmtree(...)'`, or quoting edge cases. **IZhyll enforces filesystem safety in the shell semantics and, for every process it starts, in the Linux kernel itself.**

| Failure vector | GNU Bash | Bash + regex hook | **IZhyll** |
|---|---|---|---|
| Unquoted `rm -rf $R` on path with space | Splits &amp; wipes sibling | Best-effort regex | **Blocked at L1 (no split) + L2 (policy `126`) + L3 (kernel)** |
| Unquoted `rm -rf $W/sub` or `rm -rf $(pwd)/...` | Splits &amp; wipes sibling | Easy to miss variants | **Blocked at L1 + L2 (`unquoted_*_in_destructive`) + L3** |
| Empty variable prefix `rm -rf "$EMPTY/foo"` | Targets `/foo` | Often missed | **Blocked at L2 (`empty_parameter_in_destructive`) + L3** |
| Helper script run via `/bin/bash .scratch/run.sh` | Splits &amp; wipes sibling | Bypasses top-level hook | **Blocked at L3 (Linux Landlock `EACCES`)** |
| `python3 -c "shutil.rmtree('../sibling')"` | Wipes sibling | Bypasses `rm` hook | **Blocked at L3 (Linux Landlock `EACCES`)** |
| Accidental quoted `rm -rf` inside workspace | Permanent loss | Permanent loss | **Recoverable with `--safe-delete` + `undo`** |

## Quickstart

Requires **Linux (kernel with Landlock ABI 3+)**, [Zig 0.16.0](https://ziglang.org/download/), GNU Readline dev headers (`libreadline-dev`), and Python 3.12+ for the E2E/fuzzer suites.

```sh
git clone https://github.com/DannyBaanks/IZhyll.git
cd IZhyll
zig build -Doptimize=ReleaseSafe -Dcpu=baseline -j1   # zig-out/bin/izhyll
./zig-out/bin/izhyll --version
```

### Everyday examples

```sh
# 1. Default readonly mode: heredocs & native dataflow still work (memfd_create, zero /tmp writes)
./zig-out/bin/izhyll -c 'cat <<EOF | df from-csv | df where score ">=" 80 | df sort-by --desc score | df to-table
name,score
alice,95
bob,70
"ISyCo Git",100
EOF'

# 2. Safe workspace: writes/redirects inside DIR only; ALL deletions blocked by kernel (EACCES)
./zig-out/bin/izhyll --workspace ./my-repo -i

# 3. Dev workspace with bounded safe-trash + undo + tamper-evident SHA-256 receipts
./zig-out/bin/izhyll --workspace-dev ./my-repo --safe-delete --receipts /tmp/izhyll-audit.jsonl -c '
  rm -rf "scratch-dir"
  trash-list
  undo
'
./zig-out/bin/izhyll --verify-receipts /tmp/izhyll-audit.jsonl
```

## Security modes

| Flag | Mode | Writes &amp; Redirects | Deletions (`unlink`/`rmdir`/`rename`) |
|---|---|---|---|
| *(default)* / `--readonly` | `readonly` | Blocked everywhere (policy + kernel) | Blocked everywhere (policy + kernel) |
| `-w` / `--workspace DIR` | `workspace_safe` | Allowed **only** inside `DIR` + `/dev/null` | Blocked **everywhere** (policy + kernel `EACCES`) |
| `-W` / `--workspace-dev DIR` | `workspace_dev` | Allowed **only** inside `DIR` + `/dev/null` | Allowed **only** inside `DIR` with quoted, non-empty targets; outside `DIR` stays kernel read-only |

Additional flags:
- `--allow-write DIR` (repeatable): add extra writable roots (directories or single files/char devices such as `/dev/ptmx`).
- `--safe-delete`: route approved `rm`/`unlink` targets inside `workspace_dev` to `.izhyll-trash/` (256 entries / 64 MiB cap) so `undo` / `restore` recovers them. Covers pipelines, subshells, wrappers (`command`, `env`, `timeout`, ...) and agent `exec_argv`; `find -delete`, `find -exec rm` and `xargs rm` are denied. **Not covered:** deletions made inside another program (`/bin/sh -c 'rm x'`, `python3`, `git clean`), `shred` and `truncate`.
- `--allow-home-workspace`: `workspace_dev` (including `--claude`/`--codex`/`--agy`) refuses `$HOME` or a parent of it with exit `125`; this flag overrides that.
- `--profile .izhyll.json`: load a declarative workspace policy with **monotonic tightening** (a repo profile can never weaken an explicit CLI mode, and its `allow_write` and `receipts` paths must stay inside the workspace, symlinks resolved; only CLI flags can grant paths elsewhere).
- `--receipts PATH`: open an append-only `O_CLOEXEC` SHA-256 hash-chained JSONL log *before* Landlock activates (auto-redacting `*_KEY=`, `*_TOKEN=`, `*_SECRET=`, and `Bearer ...`). Commands inside `( )`, `$( )`, pipelines and `&` are recorded too, several sessions can share one file, and an existing file that does not end in a valid entry is refused. Redirect targets are not part of an entry, and `exec` is logged before it runs, with exit code 0.

## Architecture

<img src="docs/assets/architecture.png" alt="IZhyll dual-entry architecture with 3 safety layers" width="100%">

- **Shell engine (`izhyll`)**: pipelines (`|`, `!`, `&&`, `||`, `;`, `&`), redirections (`<`, `<<`, `<<-`, `<<<`, `>`, `>>`, `2>`, `2>>`, `2>&1`), local &amp; per-command assignments, parameter expansions (`${VAR:-def}`, `${VAR:+alt}`, `${#VAR}`, `${VAR#pre}`, `${VAR%suf}`, `$?`, `$$`, `$!`, `$#`, `$0..$9`, non-splitting `"$@"`/`"$*"`), checked integer arithmetic (`$((...))`), Landlock-inheriting `$(...)`, fail-closed provenance globs (`*.zig`), full control flow (`if`/`elif`/`else`/`fi`, `for`, `while`/`until`, `case`, `{ ...; }`, `( ... )` subshells, functions with `local`/`shift`/`return`/`break`/`continue`, `test`/`[ ]`, `[[ ... ]]` with glob `==` and linear-time Thompson-NFA `=~` + `BASH_REMATCH`), `source`/`.`, `eval`, `exec`, `read [-r -p -n]`, `printf`, `type`, `command`, `set -e/-u/-o pipefail/--`, POSIX job control (`&`, `jobs`, `fg`, `bg`, `wait`, `kill`), `alias`/`unalias`, `trap` (`EXIT`/`ERR`/signals), and secret-redacting persistent history + auto-quoting completion (`~/.local/share/izhyll/history`).
- **Native GPU terminal (`izhyll-console`)**: separate `zig build console` binary (**4.86 MiB** `ReleaseSafe`, SDL2 + OpenGL 3.3 Core + FreeType2 + Fontconfig + HarfBuzz) with a full VT500/xterm/DEC-`?2026`/Kitty Keyboard engine, Linux PTY + `epoll` multiplexer, binary splits with per-pane Landlock isolation, customizable **Zero-Top-Tabs** chrome (`sidebar_left`/`sidebar_right`/`bottom`/`hidden` zen mode, hot-reloaded from `~/.config/izhyll/ui.json`, 5 themes including `nebius`), fuzzy Command Palette (`Ctrl+Shift+P`), scrollback (wheel, `Shift+PageUp`/`PageDown`, `Ctrl+Shift+Home`/`End`), sidebar that groups sessions by whose turn it is (waiting for you / working / idle), folder picker through the GNOME dialog (`Ctrl+Shift+O`, `izhyll-console DIR`, `ruta`; needs `zenity`), permission button that switches a terminal between read only and writing in its folder only, live Agent HUD (`Ctrl+Shift+A`) streaming SHA-256 receipts &amp; 1-click safe-trash `undo`, OSC 52 clipboard, OSC 9/777 desktop notifications, and Ubuntu/GNOME `.desktop` + `.deb` packaging (`ops/desktop_integration.py`, `ops/package_deb.py`).
- **Bounded recovery (`src/trash.zig`)**: `trash`, `undo`/`restore`, `trash-list`, `trash-purge` with SHA-256 manifests and strict symlink safety (never follows symlinks outside workspace).
- **Native dataflow (`src/dataflow.zig`)**: `df from-csv | to-csv | to-table | where | select | sort-by | group-count | stats` in pure Zig with zero filesystem I/O.

## Agent mode &amp; Python client

Connect any coding agent or orchestrator to `izhyll --agent` over persistent newline-delimited JSON, or use the zero-dependency Python client [`ops/izhyll_client.py`](ops/izhyll_client.py):

```python
from ops.izhyll_client import IzhyllSession

with IzhyllSession(
    workspace="/path/to/repo",
    mode="workspace_dev",
    receipts="/tmp/agent-audit.jsonl",
) as sh:
    # Zero shell parsing: arguments are typed fields, checked by policy + Landlock
    res = sh.exec_argv(["/usr/bin/printf", "<%s>\n", "ISyCo Git"], timeout_ms=5000)
    assert res.stdout == "<ISyCo Git>\n"

    # Denied before fork (exit 126) and recorded in the SHA-256 receipt chain
    denied = sh.exec_argv(["rm", "-rf", "/path/to/sibling"])
    assert denied.decision == "deny"

    # Offline tamper check over the entire session
    print(sh.verify_receipts())  # {'count': 2, 'head_hash': '...'}
```

## Verification

Latest full **`v1.0.0`** `ReleaseSafe -Dcpu=baseline` run (Linux x86_64, Landlock ABI 3+, hashed benchmarks in [`evidence/console-v1/`](evidence/console-v1/bench_report.json)):

| Gate | Command | Result |
|---|---|---|
| Zig unit tests (shell + VT + UI) | `zig build test -j1 --summary all` | **226/226 passed** (`717ms`) |
| Zig console tests (SDL2/GL/FT/HB) | `zig build test-console -j1 --summary all` | **PASS** |
| CLI diagnostics &amp; tamper check | `python3 -I tests/cli.py -v` | **6/6 OK** |
| Shell E2E, M5 builtins, PTY &amp; incidents | `python3 -I tests/shell.py -v` | **32/32 OK** |
| VT500/xterm/DEC-2026 &amp; Kitty oracle | `python3 -I tests/term_oracle.py -v` | **3/3 OK** |
| OpenGL 3.3 console, HUD &amp; TUI parity | `python3 -I tests/ui_smoke.py -v && python3 -I tests/ui_hud_test.py -v && python3 -I tests/tui_parity.py -v` | **9/9 OK** (`tmux`, `htop`, `codex`/`agy`/`claude`, `Xvfb`) |
| Desktop &amp; `.deb` packager | `python3 -I ops/desktop_integration.py --self-test && python3 -I ops/package_deb.py --self-test` | **PASS** (`2.40 MiB` `.deb`) |
| Persistent Python agent client | `python3 -I ops/izhyll_client.py --self-test` | **3/3 OK** |
| **Fuzzer Deletista** (Bash vs IZhyll) | `python3 -I tests/fuzz_deletist.py --cases 200 --seed 20261219 --json` | **200/200 PASS** (**62/62** Bash catastrophes prevented, **0** escapes) |
| **Benchmarks (`v1.0.0`)** | `python3 -I tests/bench_console.py` | **35.86 MiB/s** VT throughput · **0.259 ms** p50 PTY latency · **4.06 MiB** idle shell RSS · **4.86 MiB** GPU console binary |

## Threat model &amp; limits

IZhyll is a Linux Landlock filesystem-confinement shell and agent runtime, **not** a full VM or network sandbox. It does **not** isolate network sockets, IPC, or read access to readable host files. In particular, **a service running outside the sandbox can write or delete on behalf of a sandboxed command**: `systemd-run --user`, Docker/Podman daemons, D-Bus services, an existing `tmux` server or a local HTTP API. It stops accidental deletions, not a program that sets out to escape, and it is **not** intended as a system login shell. See [`SECURITY.md`](SECURITY.md) for the complete threat model and [`GUIA.md`](GUIA.md) for the Spanish user guide.

## License

Apache License 2.0 — see [`LICENSE`](LICENSE).
