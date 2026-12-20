# Wave 3 Task: `src/jobs.zig` — POSIX Job Control Table & Process-Group Primitives

## Objective
Implement `src/jobs.zig` in Zig 0.16.0 for IZhyll's job control (`&`, `jobs`, `fg`, `bg`, `wait`, `kill`, `Ctrl-Z`/`SIGTSTP`).
Read `src/contracts.zig`, `src/sandbox.zig`, and `src/cmdsub.zig` first to match exact Zig 0.16.0 APIs (`std.os.linux`, `std.ArrayList(T).empty`, NO `@cImport`).

## Scope & Strict Ownership
- Create ONLY `src/jobs.zig`. Do NOT modify any other file.
- Must compile and pass standalone with `zig test src/jobs.zig -j1` (no `-lc`, pure `std.os.linux`).

## Required Public API

```zig
pub const max_jobs: usize = 64;
pub const max_pids_per_job: usize = 32;

pub const Status = enum {
    running,
    stopped,
    done,
    terminated,
};

pub const Job = struct {
    id: u32,
    pgid: i32,
    pids: [max_pids_per_job]i32 = [_]i32{0} ** max_pids_per_job,
    pid_count: usize = 0,
    alive_count: usize = 0,
    command: []u8,
    status: Status = .running,
    exit_code: u8 = 0,
    stop_signal: u8 = 0,
    notified: bool = false,
};

pub const WaitOutcome = union(enum) {
    exited: u8,
    stopped: u8,
};

pub const JobSpec = union(enum) {
    current,   // %+, %%, or bare %
    previous,  // %-
    job_id: u32, // %1, %2
    pid: i32,  // 12345
};
```

### Required Struct & Functions
`pub const Table = struct { ... }` with:
1. `pub fn init(allocator: std.mem.Allocator) Table` and `pub fn deinit(self: *Table) void`
2. `pub fn add(self: *Table, pgid: i32, pids: []const i32, command: []const u8, status: Status) !u32`
   - Assigns smallest unused positive job id (1..), stores copy of `command`, updates current (`+`) and previous (`-`) job markers. Returns `error.JobTableFull` if `max_jobs` reached.
3. `pub fn findById(self: *Table, id: u32) ?*Job`
4. `pub fn findByPid(self: *Table, pid: i32) ?*Job`
5. `pub fn findBySpec(self: *Table, spec: JobSpec) ?*Job`
6. `pub fn parseJobSpec(arg: []const u8) !JobSpec`
   - Supports `"%"`, `"%+"`, `"%%"`, `"%-"`, `"%N"` (N >= 1), or positive integer PID `"1234"`. Rejects invalid specs with `error.InvalidJobSpec`.
7. `pub fn poll(self: *Table) void`
   - Loops non-blocking `waitpid(-1, &wstatus, WNOHANG | WUNTRACED | WCONTINUED)` via `std.os.linux.waitpid`.
   - Updates matching job's `alive_count`, `status` (`running` on continued, `stopped` on `WIFSTOPPED`, `done`/`terminated` when `alive_count == 0`), `exit_code`, and resets `notified = false` on state transitions.
8. `pub fn reapCompleted(self: *Table) void`
   - Removes jobs with `status == .done or status == .terminated` that have `notified == true`, freeing their `command` buffers and keeping `current`/`previous` valid.
9. `pub fn formatList(self: *Table, allocator: std.mem.Allocator, mark_notified: bool) ![]u8`
   - Formats active jobs in POSIX style: `[1]+  Running                 sleep 10 &\n` / `[2]-  Stopped                 cat\n` / `[1]+  Done(0)                 echo ok\n`.
10. `pub fn formatNotifications(self: *Table, allocator: std.mem.Allocator) ![]u8`
    - Formats only unnotified `done`/`terminated`/`stopped` jobs and marks them `notified = true`, then reaps completed ones.
11. `pub fn waitJob(self: *Table, id: u32) !WaitOutcome`
    - Blocks on `waitpid` for processes belonging to job `id` (with `WUNTRACED`), updating job state. Returns `.{ .stopped = sig }` if stopped, or `.{ .exited = code }` when all PIDs in the job finish.
12. `pub fn waitAll(self: *Table) u8`
    - Waits for all running background jobs to finish; returns 0.
13. `pub fn continueJob(self: *Table, id: u32, foreground: bool, tty_fd: ?i32) !WaitOutcome`
    - Sends `SIGCONT` to `-job.pgid`, sets status `.running`. If `foreground` is true, optionally gives terminal (`tcsetpgrp` via `ioctl(TIOCSPGRP)` if `tty_fd != null`), waits via `waitJob`, and reclaims terminal (`tcsetpgrp` back to shell pgid) before returning. If `foreground` is false (`bg`), returns `.{ .exited = 0 }` immediately.
14. `pub fn parseSignal(spec: []const u8) !u8`
    - Supports `"-TERM"`, `"-KILL"`, `"-INT"`, `"-STOP"`, `"-CONT"`, `"-HUP"`, `"-USR1"`, `"-USR2"`, `"-9"`, `"-15"`, `"-SIGKILL"`, etc. (case-insensitive names, optional `SIG` prefix). Rejects unknown/out-of-range signals.
15. `pub fn sendSignal(self: *Table, sig: u8, target: JobSpec) !void`
    - For job specs (`%1`, `%+`, etc.), sends signal to process group `-job.pgid`. For direct PIDs, validates pid > 0 (NEVER allows pid 0 or -1 to kill the whole system/session!) and sends `kill(pid, sig)`.
16. Process-group & terminal helpers:
    - `pub fn putInProcessGroup(pid: i32, pgid: i32) void` (`setpgid`)
    - `pub fn setForegroundPgrp(tty_fd: i32, pgid: i32) void` (`ioctl(TIOCSPGRP)`, ignoring `SIGTTOU` safely)
    - `pub fn decodeWaitStatus(wstatus: u32) WaitOutcome`

## Required Standalone Tests (`zig test src/jobs.zig -j1`)
1. `parseJobSpec` and `parseSignal` unit tests (valid + invalid + safety refusal of pid <= 0).
2. `decodeWaitStatus` tests (normal exit, signal termination -> `128 + sig`, stopped).
3. Real Linux child lifecycle: fork a short-lived child (`_exit(42)`), add to `Table`, `waitJob` returns `.{ .exited = 42 }`, `formatNotifications` emits `Done(42)` and reaps it.
4. Real Linux `SIGSTOP` / `SIGCONT` / `SIGTERM` lifecycle: fork a child in its own process group (`setpgid(0, 0)`) that pauses/sleeps, `sendSignal(SIGSTOP, .current)`, `waitJob` returns `.{ .stopped = SIGSTOP }`, `continueJob(id, false, null)` resumes it, `sendSignal(SIGTERM, .current)` terminates it cleanly, `waitJob` returns `.{ .exited = 128 + SIGTERM }`.
5. `formatList` shows `+` / `-` markers accurately for multiple jobs.

## Verification & Commit
Run:
```sh
zig fmt src/jobs.zig
zig test src/jobs.zig -j1
git add src/jobs.zig
git commit -m "Add POSIX job control table and process-group module (src/jobs.zig)" -- src/jobs.zig
```
Report commit SHA and test results, then stop.
