# Wave 3 Task: `src/agent.zig` — JSONL v1 Agent Protocol Server (`izhyll --agent`)

## Objective
Implement `src/agent.zig` in Zig 0.16.0 for IZhyll's structured agent mode (`izhyll --agent`).
Read `src/contracts.zig`, `src/policy.zig`, `src/receipt.zig`, `src/preview.zig`, and `src/cmdsub.zig` first to match exact Zig 0.16.0 APIs (`std.ArrayList(T).empty`, `std.os.linux`, `std.json`, no `@cImport`).

## Scope & Strict Ownership
- Create ONLY `src/agent.zig`. Do NOT modify any other file.
- Must compile and pass standalone with `zig test src/agent.zig -j1` (no `-lc`, no dependency on `execute.zig` or `linux.zig`).

## Required Public API

```zig
pub const protocol_version: u32 = 1;
pub const default_timeout_ms: u32 = 30_000;
pub const max_timeout_ms: u32 = 300_000;
pub const default_max_output_bytes: usize = 64 * 1024;
pub const max_allowed_output_bytes: usize = 1024 * 1024;

pub const ShellRunner = *const fn (ctx: *anyopaque, command: []const u8) u8;

pub const Config = struct {
    scope: policy.WorkspaceScope = .{},
    cwd: []const u8 = "/",
    shell_runner: ?ShellRunner = null,
    shell_ctx: ?*anyopaque = null,
    receipts: ?*receipt.Chain = null,
    receipt_fd: ?i32 = null,
};

pub const Response = struct {
    v: u32 = protocol_version,
    id: []const u8,
    ok: bool,
    action: []const u8,
    decision: []const u8, // "allow", "deny", "pending", "error"
    reason: []const u8,
    exit_code: u8 = 0,
    timed_out: bool = false,
    truncated: bool = false,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    receipt_hash: ?[]const u8 = null,
};
```

### Required Functions
1. `pub fn handleRequestLine(allocator: std.mem.Allocator, cfg: *Config, line: []const u8) ![]u8`
   - Parses one JSON line (rejects empty/invalid JSON or unsupported `v != 1` or missing/empty `id` or unknown `action` by returning a valid JSON error response with `ok: false`, `decision: "error"`, `exit_code: 2` — never crashes or panics!).
   - Supported `action` values:
     - `"ping"`: returns `ok: true`, `decision: "allow"`, `reason: "pong"`, `stdout: "pong"`.
     - `"workspace"`: returns `ok: true`, `decision: "allow"`, `reason: "workspace"`, `stdout` describing `mode`, `cwd`, `write_roots`, `delete_roots` (JSON or structured lines).
     - `"preview"`: accepts `argv: []const []const u8`. Uses `preview.preview(...)` + `policy.evaluateCommand(...)` (typed fields, `.origin = .typed`). NEVER executes anything. Returns `ok: true`, `decision` (`"allow"` or `"deny"`), `reason` (`@tagName(verdict.reason)`), `exit_code: 0` (or `126` if denied).
     - `"exec_argv"`: accepts `argv: []const []const u8`, optional `timeout_ms: u32`, optional `max_output_bytes: usize`, optional `cwd: []const u8`.
       - Zero shell parsing! Validates `argv` via `preview.preview` (rejects empty argv, empty cmd, NUL bytes).
       - Evaluates `policy.evaluateCommand` with `.origin = .typed` provenance BEFORE fork. If denied -> returns `ok: false`, `decision: "deny"`, `reason: @tagName(verdict.reason)`, `exit_code: 126`, records receipt if `cfg.receipts != null`.
       - If optional `cwd` is given, normalizes and verifies it is within `write_roots` (when mode != `.readonly`) or exists; fails closed on invalid path.
       - Forks child in its own process group (`setpgid(0, 0)`), redirects stdout & stderr to pipes, resolves executable via `PATH` (or direct path if contains `/`) and `execve`s directly via `std.os.linux`.
       - Parent polls both pipes with `std.os.linux.poll` respecting `timeout_ms` (clamped to `max_timeout_ms`) and `max_output_bytes` (clamped to `max_allowed_output_bytes`, setting `truncated = true` if exceeded). On timeout, sends `SIGKILL` to `-child_pgid`, reaps child, sets `timed_out = true`, `exit_code = 124`.
       - Records tamper-evident SHA-256 receipt via `cfg.receipts.recordLine(...)` (writing to `cfg.receipt_fd` if non-null) and includes `receipt_hash` (64-hex string) in the response!
     - `"exec_shell"`: accepts `command: []const u8`, optional `timeout_ms`, optional `max_output_bytes`.
       - If `cfg.shell_runner == null`, returns `ok: false`, `decision: "error"`, `reason: "shell_runner_unavailable"`, `exit_code: 2`.
       - Otherwise forks child in own process group with stdout/stderr pipes, calls `runner(ctx, command)` and `_exit(code)`, enforces timeout + output cap identically to `exec_argv`, records receipt (`argv = &.{ "izhyll", "-c", command }`), returns JSONL response.
2. `pub fn serveFd(allocator: std.mem.Allocator, cfg: *Config, in_fd: i32, out_fd: i32) !void`
   - Reads newline-delimited JSON requests (max 256 KiB per line) from `in_fd`, calls `handleRequestLine` with a per-request arena, writes response + `\n` to `out_fd`, stops cleanly on EOF.

## Required Standalone Tests (`zig test src/agent.zig -j1`)
1. `ping` and `workspace` actions return valid JSON with `v: 1`.
2. Malformed JSON, wrong version (`v: 2`), unknown action, and NUL in argv fail closed cleanly (no panic).
3. `preview` on `CLAUDE-INCIDENT-20261217-001` & `CLAUDE-INCIDENT-20261219-002` (`/lab/ISyCo` outside `/lab/ISyCo Git/ZiGit-u2-pack` -> `decision: "deny"`, `reason: "target_outside_scope"`; inside -> `"allow"`).
4. `exec_argv` runs `/bin/echo` or `printf` with `"ISyCo Git"` as a single opaque arg (no word-splitting), captures stdout + stderr, produces a 64-hex `receipt_hash`.
5. `exec_argv` denies `rm -rf /lab/ISyCo` BEFORE fork (`decision: "deny"`, `exit_code: 126`) and records a denial receipt.
6. `exec_argv` timeout kills a sleeping child (`sleep 10` with `timeout_ms: 150` -> `timed_out: true`, `exit_code: 124`).
7. `exec_argv` output truncation (`max_output_bytes: 32` -> `truncated: true`, `stdout.len <= 32`).
8. `exec_shell` invokes a mock `ShellRunner` callback in a child process and captures its stdout and exit code.

## Verification & Commit
Run:
```sh
zig fmt src/agent.zig
zig test src/agent.zig -j1
git add src/agent.zig
git commit -m "Add JSONL v1 agent protocol module (src/agent.zig)" -- src/agent.zig
```
Report commit SHA and test results, then stop.
