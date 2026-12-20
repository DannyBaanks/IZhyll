# Wave 4 Task: `ops/izhyll_client.py` — Production Zero-Dependency Python Client for `izhyll --agent`

## Objective
Implement `ops/izhyll_client.py` in Python 3 (stdlib only, zero external packages):
a production-ready, persistent JSONL v1 client + CLI wrapper around `izhyll --agent`, ready to plug directly into `swarm-ext`, `ISyCode`, or any Python agent harness so agents execute inside IZhyll's Linux Landlock + Provenance Policy cage instead of raw `bash`.

Read `src/agent.zig`, `tests/shell.py` (`BloqueC.test_agent_jsonl_mode_landlock_and_receipts`), and `tests/incident_20261219.json` first to match the exact JSONL v1 protocol!

## Scope & Strict Ownership
- Create ONLY `ops/izhyll_client.py`. Do NOT modify any other file.
- NEVER touch any path outside `tempfile.TemporaryDirectory()` during tests.

## Required Public API

1. **Dataclass `AgentResponse`**:
   - Fields: `v`, `id`, `ok`, `action`, `decision`, `reason`, `exit_code`, `timed_out`, `truncated`, `stdout`, `stderr`, `receipt_hash`.
   - `AgentResponse.from_dict(d: dict) -> AgentResponse`.
2. **Exceptions**:
   - `IzhyllError(Exception)`
   - `IzhyllProtocolError(IzhyllError)`
   - `IzhyllPolicyDenied(IzhyllError)` (holds `.response: AgentResponse`)
3. **Class `IzhyllSession`** (context manager `with IzhyllSession(...) as sh:`):
   - `__init__(self, workspace=None, *, mode="readonly", allow_write=(), receipts=None, binary=None, cwd=None, env=None)`
     - `mode` in `("readonly", "workspace_safe", "workspace_dev")`.
     - Maps `mode` + `workspace` to exact CLI flags (`--readonly`, `--workspace DIR`, `--workspace-dev DIR`), repeatable `--allow-write DIR`, optional `--receipts PATH`, and `--agent`.
     - Resolves `binary` from explicit arg -> `IZHYLL_BIN` env -> repo `zig-out/bin/izhyll` -> `shutil.which("izhyll")`.
   - `start()`, `close()` (graceful EOF on stdin, wait, escalate to terminate/kill on hang).
   - Auto-incrementing request IDs (`req-1`, `req-2`, ...).
   - Thread-safe request/response lock so concurrent callers on one session don't interleave JSONL lines!
   - Methods:
     - `ping() -> AgentResponse`
     - `workspace_info() -> dict` (parses JSON inside `response.stdout`)
     - `preview(argv: Sequence[str], *, cwd: str | None = None) -> AgentResponse`
     - `exec_argv(argv: Sequence[str], *, cwd: str | None = None, timeout_ms: int | None = None, max_output_bytes: int | None = None, check: bool = False) -> AgentResponse`
     - `exec_shell(command: str, *, cwd: str | None = None, timeout_ms: int | None = None, max_output_bytes: int | None = None, check: bool = False) -> AgentResponse`
     - `verify_receipts() -> dict` (runs `izhyll --verify-receipts <receipts>` and returns parsed `{count, head_hash}`!)
   - When `check=True`: raises `IzhyllPolicyDenied` if `decision == "deny"`, or `IzhyllError` if not `ok`.
4. **CLI entrypoint (`main`)**:
   - `python3 -I ops/izhyll_client.py --mode workspace_dev --workspace DIR --exec-argv -- /usr/bin/printf '<%s>\n' 'ISyCo Git'`
   - `python3 -I ops/izhyll_client.py --mode workspace_safe --workspace DIR --exec-shell 'echo ok'`
   - `python3 -I ops/izhyll_client.py --self-test` (runs embedded `unittest` suite cleanly!)
5. **Embedded `unittest.TestCase` (`IzhyllClientTests`)**:
   - Multi-turn persistent session (`ping`, `workspace_info`, `preview`, `exec_argv`, `exec_shell`) with 20+ sequential requests verifying zero desync and valid offline `--verify-receipts` chain!
   - `CLAUDE-INCIDENT-20261217-001` & `CLAUDE-INCIDENT-20261219-002` defense test: in disposable `/tmp` with `ISyCo` + `ISyCo Git/ZiGit-u2-pack`, verifies `exec_argv` blocks `rm -rf <ISyCo>` (`IzhyllPolicyDenied`), `exec_shell` blocks `R=$PWD/.scratch/r9; rm -rf $R`, and `python3` `os.unlink` against `ISyCo/precious.txt` fails with kernel `EACCES`!
   - Timeout enforcement (`sleep 10`, `timeout_ms=120` -> `timed_out=True, exit_code=124`) AND verifies the SAME session stays healthy for subsequent requests right after a timeout!
   - Secret redaction check: `exec_argv(["/usr/bin/printf", "%s", "OPENAI_API_KEY=sk-secret-123"])` verifies `sk-secret-123` does NOT appear in the receipts JSONL file!
   - Output truncation check (`max_output_bytes=16` -> `truncated=True`).

## Verification & Commit
Run:
```sh
python3 -I ops/izhyll_client.py --self-test
git add ops/izhyll_client.py
git commit -m "Add zero-dependency Python client for izhyll --agent (ops/izhyll_client.py)" -- ops/izhyll_client.py
```
Report commit SHA and test results, then stop.
