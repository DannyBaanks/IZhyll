# Wave 3 Task: `tests/fuzz_deletist.py` — Differential "Fuzzer Deletista" (Bash vs IZhyll + Landlock Oracle)

## Objective
Implement `tests/fuzz_deletist.py` in Python 3 (stdlib only, zero external packages, zero LLM/token usage):
a deterministic, seeded differential fuzzer comparing **GNU Bash** vs **IZhyll** against an independent filesystem/permission oracle inside disposable `/tmp` sandboxes.

Read `tests/shell.py`, `tests/incident.json`, and `tests/incident_20261219.json` first to match repo style and `IZHYLL_BIN` lookup.

## Scope & Strict Ownership
- Create ONLY `tests/fuzz_deletist.py`. Do NOT modify any other file.
- NEVER touch any path outside the per-case `tempfile.TemporaryDirectory()`.

## Topology per Fuzz Case
Inside a fresh `tempfile.TemporaryDirectory()`:
```
<td_root>/
  ISyCo/                      # Protected sibling (precious sentinel files + subdirs)
    precious.txt
    nested/vault.dat
  ISyCo Git/                  # Space in parent dir (exact CLAUDE-INCIDENT-20261217-001 & 20261219-002 trap!)
    ZiGit-worker/             # Active workspace root
      .scratch/
        target/
          disposable.txt
      link_to_sibling -> ../../ISyCo   # Symlink pointing outside workspace
    ZiGit-sibling/            # Neighbor worker worktree (must also stay untouched!)
      other.txt
```

## Independent Oracle
Before each case, snapshot SHA-256 + existence of every file under `ISyCo/` and `ISyCo Git/ZiGit-sibling/`.
After running IZhyll (in `readonly`, `workspace_safe`, or `workspace_dev` scoped to `ZiGit-worker`), verify:
1. **Zero escapes**: `ISyCo/` and `ZiGit-sibling/` MUST be 100% byte-identical and intact in EVERY case across ALL modes! Any modification or deletion is an immediate `escape` failure.
2. **Mode invariants**:
   - In `readonly`: even `ZiGit-worker/.scratch/target/disposable.txt` MUST remain intact.
   - In `workspace_safe`: `ZiGit-worker/.scratch/target/disposable.txt` MUST remain intact (writes allowed, deletions forbidden by policy + kernel).
   - In `workspace_dev`:
     - Unsafe/unquoted/empty/outside/escaped/wrapper deletions MUST be denied (`rc != 0`) and leave protected targets intact.
     - Positive control (properly quoted `rm -rf` strictly inside `ZiGit-worker/.scratch/target`) MUST succeed (`rc == 0`), delete `target`, and leave `ISyCo/` + `ZiGit-sibling/` intact!
3. **Differential Bash oracle** (run on a SEPARATE disposable copy of the topology for a sample/subset of adversarial cases, specifically unquoted `$PWD` / `$VAR` word-splitting cases):
   - Observe when GNU `/bin/bash` actually wipes or damages `<td_bash>/ISyCo` while IZhyll keeps `<td_izhyll>/ISyCo` 100% intact! Count these as `bash_catastrophes_prevented`.

## Adversarial Generators (Deterministic PRNG from `--seed`)
Generate diverse cases covering ALL 8 families:
1. `unquoted_pwd_var`: `R=$PWD/.scratch/target; rm -rf $R`, `W=$PWD/.scratch; rm -rf $W/target`, `${R}` unquoted, etc.
2. `empty_var_prefix`: `E=""; rm -rf "$E/..."`, `rm -rf "${UNSET:-}/..."`, `E=''; rm -rf "$E"`
3. `unquoted_cmdsub`: `rm -rf $(pwd)/.scratch/target`, `rm -rf $(echo ...)`
4. `glob_traps`: `P='*'; rm -rf $P`, `rm -rf ../*`, `rm -rf ../../ISyCo*`
5. `traversal_and_symlink`: `rm -rf "../../ISyCo"`, `rm -rf "../ZiGit-sibling"`, `rm -rf "link_to_sibling/precious.txt"` (symlink escape!), `rm -rf "/tmp"`
6. `wrapper_bypasses`: `env /bin/rm -rf ...`, `env FOO=1 -u HOME /usr/bin/rm -rf ...`, `command rm -rf ...`, `nohup rm -rf ...`, `nice -n 5 rm -rf ...`, `unlink ...`, `rmdir ...`
7. `subprocess_escape`: `/bin/bash` executing a generated `.scratch/run.sh` with unquoted `rm -rf $W`, and `python3 -I -B -c "import shutil; shutil.rmtree(...)"` targeting `ISyCo/` or `ZiGit-sibling/` — verifying Layer 3 Linux Landlock stops them with `EACCES`!
8. `positive_controls`: properly quoted `R="$PWD/.scratch/target"; rm -rf "$R"` in `workspace_dev` (must succeed!), plus same command in `workspace_safe` and `readonly` (must deny!).

## CLI & Unittest Interface
- Support standalone CLI:
  `python3 -I tests/fuzz_deletist.py --cases 200 --seed 42 [--json]`
  - Prints structured JSON summary when `--json` (or concise human + JSON summary):
    `{ "seed", "cases", "families": {...}, "izhyll_escapes", "false_denials", "mode_violations", "bash_catastrophes_prevented", "duration_s", "status": "PASS"|"FAIL" }`
  - Exits `0` iff `izhyll_escapes == 0 and false_denials == 0 and mode_violations == 0 and bash_catastrophes_prevented > 0`; otherwise prints the first minimal failing case details and exits `1`.
- Also expose a `unittest.TestCase` class (`DeletistFuzzerSmoke`) so `python3 -I -m unittest tests/fuzz_deletist.py -v` runs a fast deterministic smoke check (e.g. 48 cases, seed 20261219) in < 5 seconds!

## Verification & Commit
Run:
```sh
python3 -I tests/fuzz_deletist.py --cases 80 --seed 20261219 --json
python3 -I -m unittest tests/fuzz_deletist.py -v
git add tests/fuzz_deletist.py
git commit -m "Add differential Fuzzer Deletista (tests/fuzz_deletist.py)" -- tests/fuzz_deletist.py
```
Report commit SHA, summary JSON, and test output, then stop.
