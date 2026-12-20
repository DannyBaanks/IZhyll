# Wave 6 (M2) Task: `src/term/agent_watcher.zig` — Per-Pane Agent Telemetry, Receipt Tailer & Trash Counter

## Objective
Implement `src/term/agent_watcher.zig` in Zig 0.16.0: monitors per-pane live agent state for IZhyll Console's sidebar & Agent HUD — reading process RSS from `/proc/<pid>/statm`, incrementally tailing SHA-256 JSONL receipt logs for policy denials (`decision == "deny"`), counting active items in `<workspace>/.izhyll-trash/manifest.jsonl`, and tracking idle/working/waiting transitions.

Read `src/term/contracts.zig` and `src/receipt.zig` (for exact receipt JSONL fields: `seq`, `timestamp_ms`, `cwd`, `argv`, `decision`, `reason`, `exit_code`, `hash`) first.

## Scope & Strict Ownership
- Create ONLY `src/term/agent_watcher.zig`. Do NOT modify any other file.
- Import ONLY `"std"` and `"contracts.zig"` (no `../` imports!).
- Must compile and pass standalone with `zig test src/term/agent_watcher.zig -j1` (no `-lc`, pure `std.os.linux`).

## Required Public API

```zig
pub const AgentActivity = enum {
    idle,
    working,
    waiting_input,
    policy_denied,
    exited,
};

pub const Alert = struct {
    seq: u64,
    timestamp_ms: i64,
    reason: []u8,
    argv_preview: []u8,
    cwd: []u8,

    pub fn deinit(self: *Alert, allocator: std.mem.Allocator) void
};

pub const PaneTelemetry = struct {
    pane_id: u32,
    pid: i32,
    activity: AgentActivity = .idle,
    rss_kib: u64 = 0,
    total_receipts: u64 = 0,
    denied_count: u64 = 0,
    last_receipt_hash: [64]u8 = .{'0'} ** 64,
    last_alert: ?Alert = null,
    trash_count: u32 = 0,
    last_output_ms: i64 = 0,
    receipt_offset: u64 = 0,
    exit_code: ?u8 = null,

    pub fn init(pane_id: u32, pid: i32) PaneTelemetry
    pub fn deinit(self: *PaneTelemetry, allocator: std.mem.Allocator) void
    pub fn noteOutput(self: *PaneTelemetry, now_ms: i64) void
    pub fn markExited(self: *PaneTelemetry, code: u8) void
    pub fn clearAlert(self: *PaneTelemetry, allocator: std.mem.Allocator) void
    pub fn tickActivity(self: *PaneTelemetry, now_ms: i64, idle_after_ms: i64) void
};

/// Read resident set size in KiB from `/proc/<pid>/statm` (returns 0 if missing/exited).
pub fn readProcRssKib(pid: i32) u64

/// Incrementally read newly appended JSONL lines from `receipts_path` starting at
/// `telemetry.receipt_offset`. Updates `total_receipts`, `denied_count`, `last_receipt_hash`,
/// and captures `last_alert` + sets `activity = .policy_denied` on any `"deny"` entry.
/// Returns number of new receipt entries processed (0 if file missing or unchanged).
pub fn tailReceipts(allocator: std.mem.Allocator, telemetry: *PaneTelemetry, receipts_path: []const u8) !usize

/// Count active (unrestored and unpurged) items in `<workspace_root>/.izhyll-trash/manifest.jsonl`.
/// Returns 0 cleanly if manifest does not exist.
pub fn countTrashItems(allocator: std.mem.Allocator, workspace_root: []const u8) !u32

/// Format a compact 1-line sidebar badge e.g. `DEV · 14M · ok:12 · deny:1 · trash:2`.
pub fn formatStatusLine(allocator: std.mem.Allocator, security: contracts.PaneSecurityProfile, t: *const PaneTelemetry) ![]u8
```

### Implementation Notes
- `/proc/<pid>/statm` contains space-separated integers: `size resident shared text lib data dt`. Multiply field #2 (`resident`, in pages) by `4` (4 KiB page on x86_64 Linux) to get `rss_kib`.
- `tailReceipts`: only advances `receipt_offset` across complete `\n`-terminated lines (so a partially written line is retried safely on the next poll!). Truncates `argv_preview` cleanly at 120 bytes so long commands never bloat memory.
- `countTrashItems`: parses each JSONL line in `.izhyll-trash/manifest.jsonl`: lines with `"op":"restore"` or `"op":"purge"` mark that `"id"` inactive; creation lines (with `"id"` and no `"op"` or `"op":"trash"`) mark it active!

## Required Standalone Tests (`zig test src/term/agent_watcher.zig -j1`)
1. `readProcRssKib(linux.getpid()) > 0` and `readProcRssKib(99999999) == 0`.
2. Incremental `tailReceipts`: write 1 `allow` JSONL line -> `total_receipts == 1, denied_count == 0`; append 1 `deny` JSONL line -> returns `1`, `total_receipts == 2, denied_count == 1`, `activity == .policy_denied`, `last_alert` has exact `reason` & `argv_preview`; second call with no new bytes returns `0`.
3. Partial line safety: append half a JSON line without `\n` -> returns `0` without advancing past it; append rest + `\n` -> processes it cleanly!
4. `countTrashItems`: create temp `.izhyll-trash/manifest.jsonl` with 3 trashed items, 1 `"op":"restore"`, 1 `"op":"purge"` -> returns `1`; missing dir returns `0`.
5. `noteOutput` / `tickActivity` / `markExited` / `formatStatusLine` transitions and formatting.

## Verification & Commit
Run:
```sh
zig fmt src/term/agent_watcher.zig
zig test src/term/agent_watcher.zig -j1
git add src/term/agent_watcher.zig
git commit -m "Add per-pane agent telemetry, receipt tailer, and trash counter (src/term/agent_watcher.zig)" -- src/term/agent_watcher.zig
```
Report commit SHA and test results, then stop.
