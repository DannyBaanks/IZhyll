//! POSIX job control table and process-group primitives (`&`, `jobs`, `fg`,
//! `bg`, `wait`, `kill`, Ctrl-Z / SIGTSTP).
//! Built directly on `std.os.linux` (no `@cImport`, no libc).
//!
//! Safety invariants:
//! - A signal is never sent to pid 0, pid -1, process group 1, or the shell's
//!   own process group; such jobs fall back to per-pid delivery.
//! - Polling waits only on the pids recorded in the table (never
//!   `waitpid(-1)`), so foreground children owned by the executor are never
//!   reaped from under it.

const std = @import("std");
const linux = std.os.linux;

pub const max_jobs: usize = 64;
pub const max_pids_per_job: usize = 32;
/// Highest signal number accepted (Linux real-time signals end at 64).
pub const max_signal: u8 = 64;

comptime {
    // `Job.exited_mask` tracks one bit per pid.
    std.debug.assert(max_pids_per_job <= 32);
}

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
    /// Exit code of the last process of the job; `128 + sig` when killed.
    exit_code: u8 = 0,
    stop_signal: u8 = 0,
    notified: bool = false,
    /// Signal that killed the last process of the job (0 = exited normally).
    term_signal: u8 = 0,
    /// Bit `i` set once `pids[i]` has been reaped.
    exited_mask: u32 = 0,

    fn isAlive(job: *const Job, index: usize) bool {
        return (job.exited_mask & pidBit(index)) == 0;
    }

    fn indexOf(job: *const Job, pid: i32) ?usize {
        for (job.pids[0..job.pid_count], 0..) |p, i| {
            if (p == pid) return i;
        }
        return null;
    }

    fn firstAlivePid(job: *const Job) ?i32 {
        for (job.pids[0..job.pid_count], 0..) |p, i| {
            if (job.isAlive(i)) return p;
        }
        return null;
    }
};

pub const WaitOutcome = union(enum) {
    exited: u8,
    stopped: u8,
};

pub const JobSpec = union(enum) {
    /// `%+`, `%%`, or bare `%`
    current,
    /// `%-`
    previous,
    /// `%1`, `%2`, ...
    job_id: u32,
    /// `12345`
    pid: i32,
};

pub const Error = error{
    JobTableFull,
    TooManyProcesses,
    EmptyJob,
    InvalidPgid,
    InvalidJobSpec,
    InvalidSignal,
    InvalidPid,
    NoSuchJob,
    NoSuchProcess,
    JobAlreadyDone,
    PermissionDenied,
    SignalFailed,
    WaitFailed,
};

fn pidBit(index: usize) u32 {
    return @as(u32, 1) << @as(u5, @intCast(index));
}

// ---- wait status decoding ----

fn wifContinued(s: u32) bool {
    return s == 0xffff;
}

fn wifStopped(s: u32) bool {
    return (s & 0xff) == 0x7f;
}

fn wifExited(s: u32) bool {
    return (s & 0x7f) == 0;
}

/// Decodes a raw `waitpid` status: normal exit -> `.exited = code`, killed by
/// a signal -> `.exited = 128 + sig`, stopped -> `.stopped = sig`.
pub fn decodeWaitStatus(wstatus: u32) WaitOutcome {
    if (wifStopped(wstatus)) return .{ .stopped = @intCast((wstatus >> 8) & 0xff) };
    if (wifExited(wstatus)) return .{ .exited = @intCast((wstatus >> 8) & 0xff) };
    return .{ .exited = 128 + @as(u8, @intCast(wstatus & 0x7f)) };
}

// ---- process-group & terminal helpers ----

/// `setpgid(pid, pgid)`; errors (e.g. EACCES after exec) are ignored because
/// both parent and child call it to close the classic race.
pub fn putInProcessGroup(pid: i32, pgid: i32) void {
    _ = linux.setpgid(pid, pgid);
}

/// Gives the terminal `tty_fd` to process group `pgid` (`tcsetpgrp`), with
/// SIGTTOU blocked so a background shell is not stopped by the request.
pub fn setForegroundPgrp(tty_fd: i32, pgid: i32) void {
    if (pgid <= 0) return;
    var set = linux.sigemptyset();
    linux.sigaddset(&set, .TTOU);
    var old: linux.sigset_t = undefined;
    const blocked = linux.errno(linux.sigprocmask(linux.SIG.BLOCK, &set, &old)) == .SUCCESS;
    const pg: linux.pid_t = pgid;
    while (true) {
        const e = linux.errno(linux.tcsetpgrp(tty_fd, &pg));
        if (e != .INTR) break;
    }
    if (blocked) _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
}

fn currentPgrp() i32 {
    const rc = linux.getpgid(0);
    if (linux.errno(rc) != .SUCCESS) return 0;
    return @intCast(rc);
}

fn killChecked(pid: i32, sig: u8) Error!void {
    const e = linux.errno(linux.kill(pid, @enumFromInt(sig)));
    return switch (e) {
        .SUCCESS => {},
        .SRCH => Error.NoSuchProcess,
        .PERM => Error.PermissionDenied,
        .INVAL => Error.InvalidSignal,
        else => Error.SignalFailed,
    };
}

// ---- parsing ----

/// Parses `%`, `%+`, `%%`, `%-`, `%N` (N >= 1) or a positive PID.
pub fn parseJobSpec(arg: []const u8) Error!JobSpec {
    if (arg.len == 0) return Error.InvalidJobSpec;
    if (arg[0] == '%') {
        const rest = arg[1..];
        if (rest.len == 0 or std.mem.eql(u8, rest, "+") or std.mem.eql(u8, rest, "%")) return .current;
        if (std.mem.eql(u8, rest, "-")) return .previous;
        for (rest) |ch| if (!std.ascii.isDigit(ch)) return Error.InvalidJobSpec;
        const id = std.fmt.parseInt(u32, rest, 10) catch return Error.InvalidJobSpec;
        if (id == 0) return Error.InvalidJobSpec;
        return .{ .job_id = id };
    }
    for (arg) |ch| if (!std.ascii.isDigit(ch)) return Error.InvalidJobSpec;
    const pid = std.fmt.parseInt(i32, arg, 10) catch return Error.InvalidJobSpec;
    if (pid <= 0) return Error.InvalidJobSpec;
    return .{ .pid = pid };
}

const SignalName = struct { name: []const u8, sig: linux.SIG };

const signal_names = [_]SignalName{
    .{ .name = "HUP", .sig = .HUP },
    .{ .name = "INT", .sig = .INT },
    .{ .name = "QUIT", .sig = .QUIT },
    .{ .name = "ILL", .sig = .ILL },
    .{ .name = "TRAP", .sig = .TRAP },
    .{ .name = "ABRT", .sig = .ABRT },
    .{ .name = "IOT", .sig = .ABRT },
    .{ .name = "BUS", .sig = .BUS },
    .{ .name = "FPE", .sig = .FPE },
    .{ .name = "KILL", .sig = .KILL },
    .{ .name = "USR1", .sig = .USR1 },
    .{ .name = "SEGV", .sig = .SEGV },
    .{ .name = "USR2", .sig = .USR2 },
    .{ .name = "PIPE", .sig = .PIPE },
    .{ .name = "ALRM", .sig = .ALRM },
    .{ .name = "TERM", .sig = .TERM },
    .{ .name = "CHLD", .sig = .CHLD },
    .{ .name = "CONT", .sig = .CONT },
    .{ .name = "STOP", .sig = .STOP },
    .{ .name = "TSTP", .sig = .TSTP },
    .{ .name = "TTIN", .sig = .TTIN },
    .{ .name = "TTOU", .sig = .TTOU },
    .{ .name = "URG", .sig = .URG },
    .{ .name = "XCPU", .sig = .XCPU },
    .{ .name = "XFSZ", .sig = .XFSZ },
    .{ .name = "VTALRM", .sig = .VTALRM },
    .{ .name = "PROF", .sig = .PROF },
    .{ .name = "WINCH", .sig = .WINCH },
    .{ .name = "IO", .sig = .IO },
    .{ .name = "SYS", .sig = .SYS },
};

/// Parses `-TERM`, `-SIGKILL`, `-9`, `term`, ... (case-insensitive, optional
/// leading `-`, optional `SIG` prefix). Accepts numbers 1..`max_signal`.
pub fn parseSignal(spec: []const u8) Error!u8 {
    var s = spec;
    if (s.len > 0 and s[0] == '-') s = s[1..];
    if (s.len == 0) return Error.InvalidSignal;
    if (std.ascii.isDigit(s[0])) {
        for (s) |ch| if (!std.ascii.isDigit(ch)) return Error.InvalidSignal;
        const n = std.fmt.parseInt(u8, s, 10) catch return Error.InvalidSignal;
        if (n == 0 or n > max_signal) return Error.InvalidSignal;
        return n;
    }
    if (s.len > 3 and std.ascii.eqlIgnoreCase(s[0..3], "SIG")) s = s[3..];
    for (signal_names) |entry| {
        if (std.ascii.eqlIgnoreCase(s, entry.name)) return @intCast(@intFromEnum(entry.sig));
    }
    return Error.InvalidSignal;
}

fn signalLabel(sig: u8, buf: []u8) []const u8 {
    const S = linux.SIG;
    if (sig == @intFromEnum(S.TERM)) return "Terminated";
    if (sig == @intFromEnum(S.KILL)) return "Killed";
    if (sig == @intFromEnum(S.INT)) return "Interrupt";
    if (sig == @intFromEnum(S.HUP)) return "Hangup";
    if (sig == @intFromEnum(S.QUIT)) return "Quit";
    if (sig == @intFromEnum(S.PIPE)) return "Broken pipe";
    if (sig == @intFromEnum(S.SEGV)) return "Segmentation fault";
    if (sig == @intFromEnum(S.ABRT)) return "Aborted";
    return std.fmt.bufPrint(buf, "Signal {d}", .{sig}) catch "Signal";
}

// ---- table ----

pub const Table = struct {
    allocator: std.mem.Allocator,
    /// Job with id `n` lives in `slots[n - 1]`.
    slots: [max_jobs]?Job = [_]?Job{null} ** max_jobs,
    current: ?u32 = null,
    previous: ?u32 = null,
    shell_pgid: i32,

    pub fn init(allocator: std.mem.Allocator) Table {
        return .{ .allocator = allocator, .shell_pgid = currentPgrp() };
    }

    pub fn deinit(self: *Table) void {
        for (&self.slots) |*slot| {
            if (slot.*) |*job| self.allocator.free(job.command);
            slot.* = null;
        }
        self.current = null;
        self.previous = null;
    }

    /// Registers a job and makes it the current (`+`) job. Returns its id.
    pub fn add(self: *Table, pgid: i32, pids: []const i32, command: []const u8, status: Status) !u32 {
        if (pids.len == 0) return Error.EmptyJob;
        if (pids.len > max_pids_per_job) return Error.TooManyProcesses;
        if (pgid < 0) return Error.InvalidPgid;
        for (pids) |p| if (p <= 0) return Error.InvalidPid;

        const index = for (self.slots, 0..) |slot, i| {
            if (slot == null) break i;
        } else return Error.JobTableFull;

        const owned = try self.allocator.dupe(u8, command);
        const id: u32 = @intCast(index + 1);
        var job = Job{ .id = id, .pgid = pgid, .command = owned, .status = status };
        @memcpy(job.pids[0..pids.len], pids);
        job.pid_count = pids.len;
        switch (status) {
            .done, .terminated => {
                job.alive_count = 0;
                job.exited_mask = if (pids.len == 32) std.math.maxInt(u32) else pidBit(pids.len) - 1;
            },
            .running, .stopped => job.alive_count = pids.len,
        }
        self.slots[index] = job;
        self.makeCurrent(id);
        return id;
    }

    pub fn findById(self: *Table, id: u32) ?*Job {
        if (id == 0 or id > max_jobs) return null;
        if (self.slots[id - 1]) |*job| return job;
        return null;
    }

    pub fn findByPid(self: *Table, pid: i32) ?*Job {
        if (pid <= 0) return null;
        for (&self.slots) |*slot| {
            if (slot.*) |*job| {
                if (job.indexOf(pid) != null) return job;
            }
        }
        return null;
    }

    pub fn findBySpec(self: *Table, spec: JobSpec) ?*Job {
        return switch (spec) {
            .current => if (self.current) |id| self.findById(id) else null,
            .previous => if (self.previous) |id| self.findById(id) else null,
            .job_id => |id| self.findById(id),
            .pid => |pid| self.findByPid(pid),
        };
    }

    pub const parseJobSpec = @import("jobs.zig").parseJobSpec;

    fn makeCurrent(self: *Table, id: u32) void {
        if (self.current == id) return;
        self.previous = self.current;
        self.current = id;
    }

    fn highestJobExcept(self: *Table, except: ?u32) ?u32 {
        var i: usize = max_jobs;
        while (i > 0) {
            i -= 1;
            if (self.slots[i]) |job| {
                if (except == null or job.id != except.?) return job.id;
            }
        }
        return null;
    }

    fn removeJob(self: *Table, id: u32) void {
        const job = self.findById(id) orelse return;
        self.allocator.free(job.command);
        self.slots[id - 1] = null;
        if (self.current == id) {
            self.current = self.previous;
            self.previous = null;
        }
        if (self.previous == id) self.previous = null;
        if (self.current == null) self.current = self.highestJobExcept(null);
        if (self.previous == null and self.current != null) self.previous = self.highestJobExcept(self.current);
    }

    /// Applies one `waitpid` report for `pid`. Unknown pids are ignored.
    fn applyStatus(self: *Table, pid: i32, wstatus: u32) void {
        for (&self.slots) |*slot| {
            const job = if (slot.*) |*j| j else continue;
            const index = job.indexOf(pid) orelse continue;
            if (!job.isAlive(index)) continue;
            if (wifContinued(wstatus)) {
                if (job.status != .running) {
                    job.status = .running;
                    job.stop_signal = 0;
                    job.notified = false;
                }
            } else if (wifStopped(wstatus)) {
                const sig: u8 = @intCast((wstatus >> 8) & 0xff);
                if (job.status != .stopped) {
                    job.status = .stopped;
                    job.notified = false;
                    self.makeCurrent(job.id);
                }
                job.stop_signal = sig;
            } else {
                const code = decodeWaitStatus(wstatus).exited;
                const signaled = !wifExited(wstatus);
                self.markGone(job, index, code, if (signaled) @intCast(wstatus & 0x7f) else 0, true);
            }
            return;
        }
    }

    fn markGone(self: *Table, job: *Job, index: usize, code: u8, term_signal: u8, known: bool) void {
        _ = self;
        if (!job.isAlive(index)) return;
        job.exited_mask |= pidBit(index);
        if (job.alive_count > 0) job.alive_count -= 1;
        if (known and index + 1 == job.pid_count) {
            job.exit_code = code;
            job.term_signal = term_signal;
        }
        if (job.alive_count == 0) {
            job.status = if (job.term_signal != 0) .terminated else .done;
            job.stop_signal = 0;
            job.notified = false;
        }
    }

    /// Non-blocking status collection for every live pid in the table
    /// (`WNOHANG | WUNTRACED | WCONTINUED`).
    pub fn poll(self: *Table) void {
        const flags: u32 = linux.W.NOHANG | linux.W.UNTRACED | linux.W.CONTINUED;
        for (&self.slots) |*slot| {
            const job = if (slot.*) |*j| j else continue;
            var i: usize = 0;
            while (i < job.pid_count) : (i += 1) {
                if (!job.isAlive(i)) continue;
                const pid = job.pids[i];
                var wstatus: u32 = 0;
                while (true) {
                    const rc = linux.waitpid(pid, &wstatus, flags);
                    switch (linux.errno(rc)) {
                        .SUCCESS => {
                            if (rc != 0) self.applyStatus(pid, wstatus);
                        },
                        .INTR => continue,
                        // Reaped elsewhere or never ours: stop tracking it.
                        .CHILD => self.markGone(job, i, 0, 0, false),
                        else => {},
                    }
                    break;
                }
            }
        }
    }

    /// Drops finished jobs whose completion has already been reported.
    pub fn reapCompleted(self: *Table) void {
        for (self.slots) |slot| {
            const job = slot orelse continue;
            if ((job.status == .done or job.status == .terminated) and job.notified) self.removeJob(job.id);
        }
    }

    fn appendJobLine(self: *Table, out: *std.ArrayList(u8), allocator: std.mem.Allocator, job: *const Job) !void {
        const mark: u8 = if (self.current == job.id) '+' else if (self.previous == job.id) '-' else ' ';
        var label_buf: [32]u8 = undefined;
        var sig_buf: [16]u8 = undefined;
        const label: []const u8 = switch (job.status) {
            .running => "Running",
            .stopped => "Stopped",
            .done => std.fmt.bufPrint(&label_buf, "Done({d})", .{job.exit_code}) catch "Done",
            .terminated => signalLabel(job.term_signal, &sig_buf),
        };
        var head_buf: [16]u8 = undefined;
        const head = std.fmt.bufPrint(&head_buf, "[{d}]{c}  ", .{ job.id, mark }) catch unreachable;
        try out.appendSlice(allocator, head);
        try out.appendSlice(allocator, label);
        const width: usize = 24;
        if (label.len < width) {
            try out.appendNTimes(allocator, ' ', width - label.len);
        } else {
            try out.append(allocator, ' ');
        }
        try out.appendSlice(allocator, job.command);
        if (job.status == .running) try out.appendSlice(allocator, " &");
        try out.append(allocator, '\n');
    }

    /// `jobs`-style listing of every job in id order. With `mark_notified`,
    /// finished/stopped jobs count as reported and finished ones are reaped.
    pub fn formatList(self: *Table, allocator: std.mem.Allocator, mark_notified: bool) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        for (&self.slots) |*slot| {
            const job = if (slot.*) |*j| j else continue;
            try self.appendJobLine(&out, allocator, job);
        }
        if (mark_notified) {
            for (&self.slots) |*slot| {
                const job = if (slot.*) |*j| j else continue;
                if (job.status != .running) job.notified = true;
            }
            self.reapCompleted();
        }
        return out.toOwnedSlice(allocator);
    }

    /// Lines for unreported done/terminated/stopped jobs; marks them reported
    /// and reaps the finished ones.
    pub fn formatNotifications(self: *Table, allocator: std.mem.Allocator) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        for (&self.slots) |*slot| {
            const job = if (slot.*) |*j| j else continue;
            if (job.notified or job.status == .running) continue;
            try self.appendJobLine(&out, allocator, job);
        }
        for (&self.slots) |*slot| {
            const job = if (slot.*) |*j| j else continue;
            if (job.status != .running) job.notified = true;
        }
        self.reapCompleted();
        return out.toOwnedSlice(allocator);
    }

    /// After a stop report, absorb the pending stop reports of the job's other
    /// members so they do not resurface later as stale notifications.
    fn drainStops(self: *Table, target: i32) void {
        var wstatus: u32 = 0;
        while (true) {
            const rc = linux.waitpid(target, &wstatus, linux.W.NOHANG | linux.W.UNTRACED);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return;
                    self.applyStatus(@intCast(rc), wstatus);
                },
                .INTR => continue,
                else => return,
            }
        }
    }

    /// Blocks until job `id` stops or all of its processes finish.
    pub fn waitJob(self: *Table, id: u32) !WaitOutcome {
        const job = self.findById(id) orelse return Error.NoSuchJob;
        while (true) {
            switch (job.status) {
                .done, .terminated => return .{ .exited = job.exit_code },
                .stopped => return .{ .stopped = job.stop_signal },
                .running => {},
            }
            const first = job.firstAlivePid() orelse {
                job.status = if (job.term_signal != 0) .terminated else .done;
                continue;
            };
            const group_target: ?i32 = if (job.pgid > 1 and job.pgid != self.shell_pgid) -job.pgid else null;
            const target: i32 = group_target orelse first;
            var wstatus: u32 = 0;
            const rc = linux.waitpid(target, &wstatus, linux.W.UNTRACED);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    self.applyStatus(@intCast(rc), wstatus);
                    if (job.status == .stopped) self.drainStops(target);
                },
                .INTR => continue,
                .CHILD => {
                    // Group wait found nothing: retry per pid; a pid that is
                    // not our child anymore is dropped from the job.
                    var ws2: u32 = 0;
                    while (true) {
                        const rc2 = linux.waitpid(first, &ws2, linux.W.UNTRACED);
                        switch (linux.errno(rc2)) {
                            .SUCCESS => self.applyStatus(first, ws2),
                            .INTR => continue,
                            else => self.markGone(job, job.indexOf(first).?, 0, 0, false),
                        }
                        break;
                    }
                },
                else => return Error.WaitFailed,
            }
        }
    }

    /// `wait` with no operands: waits for every running job, then drops all
    /// finished ones silently. Always returns 0.
    pub fn waitAll(self: *Table) u8 {
        for (self.slots) |slot| {
            const snapshot = slot orelse continue;
            if (snapshot.status == .running) {
                _ = self.waitJob(snapshot.id) catch continue;
            }
            if (self.findById(snapshot.id)) |job| {
                if (job.status == .done or job.status == .terminated) job.notified = true;
            }
        }
        self.reapCompleted();
        return 0;
    }

    /// Delivers `sig` to every process of `job`, by process group when that is
    /// provably safe, otherwise pid by pid.
    fn signalJob(self: *Table, job: *Job, sig: u8) Error!void {
        if (job.status == .done or job.status == .terminated) return Error.NoSuchProcess;
        if (job.pgid > 1 and job.pgid != self.shell_pgid) {
            return killChecked(-job.pgid, sig);
        }
        const self_pid = linux.getpid();
        var sent = false;
        var last_err: ?Error = null;
        for (job.pids[0..job.pid_count], 0..) |p, i| {
            if (!job.isAlive(i) or p <= 0 or p == self_pid) continue;
            killChecked(p, sig) catch |e| {
                last_err = e;
                continue;
            };
            sent = true;
        }
        if (!sent) return last_err orelse Error.NoSuchProcess;
    }

    /// `fg` / `bg`: resumes job `id` with SIGCONT. In the foreground it hands
    /// the terminal over (if `tty_fd` is given), waits, and reclaims it.
    pub fn continueJob(self: *Table, id: u32, foreground: bool, tty_fd: ?i32) !WaitOutcome {
        const job = self.findById(id) orelse return Error.NoSuchJob;
        if (job.status == .done or job.status == .terminated) return Error.JobAlreadyDone;
        if (foreground) {
            if (tty_fd) |fd| setForegroundPgrp(fd, job.pgid);
        }
        defer if (foreground) {
            if (tty_fd) |fd| setForegroundPgrp(fd, self.shell_pgid);
        };
        try self.signalJob(job, @intCast(@intFromEnum(linux.SIG.CONT)));
        job.status = .running;
        job.stop_signal = 0;
        job.notified = false;
        self.makeCurrent(id);
        if (!foreground) return .{ .exited = 0 };
        return self.waitJob(id);
    }

    /// `kill`: job specs signal the job's process group; raw pids must be > 0.
    pub fn sendSignal(self: *Table, sig: u8, target: JobSpec) !void {
        if (sig == 0 or sig > max_signal) return Error.InvalidSignal;
        switch (target) {
            .pid => |pid| {
                if (pid <= 0) return Error.InvalidPid;
                return killChecked(pid, sig);
            },
            else => {
                const job = self.findBySpec(target) orelse return Error.NoSuchJob;
                return self.signalJob(job, sig);
            },
        }
    }
};

// ---- tests ----

const testing = std.testing;

fn sigNum(s: linux.SIG) u8 {
    return @intCast(@intFromEnum(s));
}

fn forkOrFail() !i32 {
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    return @intCast(rc);
}

fn killAndReap(pid: i32) void {
    _ = linux.kill(pid, .KILL);
    var st: u32 = 0;
    while (true) {
        const e = linux.errno(linux.waitpid(pid, &st, 0));
        if (e != .INTR) return;
    }
}

test "parseJobSpec valid and invalid" {
    try testing.expectEqual(JobSpec.current, try parseJobSpec("%"));
    try testing.expectEqual(JobSpec.current, try parseJobSpec("%+"));
    try testing.expectEqual(JobSpec.current, try parseJobSpec("%%"));
    try testing.expectEqual(JobSpec.previous, try parseJobSpec("%-"));
    try testing.expectEqual(JobSpec{ .job_id = 1 }, try parseJobSpec("%1"));
    try testing.expectEqual(JobSpec{ .job_id = 42 }, try parseJobSpec("%42"));
    try testing.expectEqual(JobSpec{ .pid = 1234 }, try parseJobSpec("1234"));
    try testing.expectEqual(JobSpec{ .job_id = 3 }, try Table.parseJobSpec("%3"));

    const bad = [_][]const u8{ "", "%0", "%x", "%1a", "%+1", "0", "-1", "-5", "abc", "12a", "%-1", "99999999999" };
    for (bad) |b| try testing.expectError(Error.InvalidJobSpec, parseJobSpec(b));
}

test "parseSignal names, numbers, prefixes and rejection" {
    try testing.expectEqual(sigNum(.TERM), try parseSignal("-TERM"));
    try testing.expectEqual(sigNum(.KILL), try parseSignal("-KILL"));
    try testing.expectEqual(sigNum(.INT), try parseSignal("-INT"));
    try testing.expectEqual(sigNum(.STOP), try parseSignal("-STOP"));
    try testing.expectEqual(sigNum(.CONT), try parseSignal("-CONT"));
    try testing.expectEqual(sigNum(.HUP), try parseSignal("-HUP"));
    try testing.expectEqual(sigNum(.USR1), try parseSignal("-USR1"));
    try testing.expectEqual(sigNum(.USR2), try parseSignal("-USR2"));
    try testing.expectEqual(@as(u8, 9), try parseSignal("-9"));
    try testing.expectEqual(@as(u8, 15), try parseSignal("-15"));
    try testing.expectEqual(sigNum(.KILL), try parseSignal("-SIGKILL"));
    try testing.expectEqual(sigNum(.TERM), try parseSignal("-sigterm"));
    try testing.expectEqual(sigNum(.TSTP), try parseSignal("tstp"));
    try testing.expectEqual(@as(u8, 64), try parseSignal("-64"));

    const bad = [_][]const u8{ "", "-", "-0", "-65", "-256", "-999", "-FOO", "-SIG", "-SIGFOO", "-9x", "--9", "-+9" };
    for (bad) |b| try testing.expectError(Error.InvalidSignal, parseSignal(b));
}

test "sendSignal refuses pid <= 0 and invalid signals" {
    var table = Table.init(testing.allocator);
    defer table.deinit();
    try testing.expectError(Error.InvalidPid, table.sendSignal(sigNum(.TERM), .{ .pid = 0 }));
    try testing.expectError(Error.InvalidPid, table.sendSignal(sigNum(.KILL), .{ .pid = -1 }));
    try testing.expectError(Error.InvalidPid, table.sendSignal(sigNum(.KILL), .{ .pid = -12345 }));
    try testing.expectError(Error.InvalidSignal, table.sendSignal(0, .{ .pid = 1 }));
    try testing.expectError(Error.InvalidSignal, table.sendSignal(65, .current));
    try testing.expectError(Error.NoSuchJob, table.sendSignal(sigNum(.TERM), .current));
    try testing.expectError(Error.NoSuchJob, table.sendSignal(sigNum(.TERM), .{ .job_id = 7 }));
    try testing.expectError(Error.InvalidPgid, table.add(-1, &.{100}, "x", .running));
    try testing.expectError(Error.InvalidPid, table.add(5, &.{0}, "x", .running));
    try testing.expectError(Error.EmptyJob, table.add(5, &.{}, "x", .running));
}

test "decodeWaitStatus exit, signal and stop" {
    try testing.expectEqual(WaitOutcome{ .exited = 0 }, decodeWaitStatus(0));
    try testing.expectEqual(WaitOutcome{ .exited = 42 }, decodeWaitStatus(42 << 8));
    try testing.expectEqual(WaitOutcome{ .exited = 255 }, decodeWaitStatus(255 << 8));
    try testing.expectEqual(WaitOutcome{ .exited = 128 + 15 }, decodeWaitStatus(15));
    try testing.expectEqual(WaitOutcome{ .exited = 128 + 9 }, decodeWaitStatus(9 | 0x80)); // core dumped
    try testing.expectEqual(WaitOutcome{ .stopped = 19 }, decodeWaitStatus((19 << 8) | 0x7f));
    try testing.expectEqual(WaitOutcome{ .stopped = 20 }, decodeWaitStatus((20 << 8) | 0x7f));
}

test "real child exit: waitJob, Done(42) notification, reap" {
    const pid = try forkOrFail();
    if (pid == 0) linux.exit_group(42);
    putInProcessGroup(pid, pid);

    var table = Table.init(testing.allocator);
    defer table.deinit();
    const id = try table.add(pid, &.{pid}, "exit 42", .running);
    try testing.expectEqual(@as(u32, 1), id);
    try testing.expect(table.findByPid(pid) != null);

    try testing.expectEqual(WaitOutcome{ .exited = 42 }, try table.waitJob(id));
    const job = table.findById(id).?;
    try testing.expectEqual(Status.done, job.status);
    try testing.expectEqual(@as(usize, 0), job.alive_count);

    const note = try table.formatNotifications(testing.allocator);
    defer testing.allocator.free(note);
    try testing.expectEqualStrings("[1]+  Done(42)                exit 42\n", note);
    try testing.expect(table.findById(id) == null);
    try testing.expect(table.current == null);

    const again = try table.formatNotifications(testing.allocator);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings("", again);
}

test "real child SIGSTOP / SIGCONT / SIGTERM lifecycle" {
    const pid = try forkOrFail();
    if (pid == 0) {
        _ = linux.setpgid(0, 0);
        while (true) _ = linux.pause();
    }
    putInProcessGroup(pid, pid);
    var reaped = false;
    defer if (!reaped) killAndReap(pid);

    var table = Table.init(testing.allocator);
    defer table.deinit();
    const id = try table.add(pid, &.{pid}, "sleep 1000", .running);

    try table.sendSignal(sigNum(.STOP), .current);
    try testing.expectEqual(WaitOutcome{ .stopped = sigNum(.STOP) }, try table.waitJob(id));
    try testing.expectEqual(Status.stopped, table.findById(id).?.status);

    const stop_note = try table.formatNotifications(testing.allocator);
    defer testing.allocator.free(stop_note);
    try testing.expectEqualStrings("[1]+  Stopped                 sleep 1000\n", stop_note);
    try testing.expect(table.findById(id) != null);

    try testing.expectEqual(WaitOutcome{ .exited = 0 }, try table.continueJob(id, false, null));
    try testing.expectEqual(Status.running, table.findById(id).?.status);

    // A poll after SIGCONT keeps the job running.
    table.poll();
    try testing.expectEqual(Status.running, table.findById(id).?.status);

    try table.sendSignal(sigNum(.TERM), .current);
    try testing.expectEqual(WaitOutcome{ .exited = 128 + sigNum(.TERM) }, try table.waitJob(id));
    reaped = true;
    try testing.expectEqual(Status.terminated, table.findById(id).?.status);
    try testing.expectError(Error.JobAlreadyDone, table.continueJob(id, false, null));
    try testing.expectError(Error.NoSuchProcess, table.sendSignal(sigNum(.TERM), .{ .job_id = id }));

    const note = try table.formatNotifications(testing.allocator);
    defer testing.allocator.free(note);
    try testing.expectEqualStrings("[1]+  Terminated              sleep 1000\n", note);
    try testing.expect(table.findById(id) == null);
}

test "poll collects a background child exit" {
    const pid = try forkOrFail();
    if (pid == 0) linux.exit_group(3);
    putInProcessGroup(pid, pid);
    var table = Table.init(testing.allocator);
    defer table.deinit();
    const id = try table.add(pid, &.{pid}, "false", .running);
    var tries: usize = 0;
    while (table.findById(id).?.status == .running and tries < 2000) : (tries += 1) {
        table.poll();
        const ts = linux.timespec{ .sec = 0, .nsec = 1_000_000 };
        _ = linux.nanosleep(&ts, null);
    }
    try testing.expectEqual(Status.done, table.findById(id).?.status);
    try testing.expectEqual(@as(u8, 3), table.findById(id).?.exit_code);
    try testing.expectEqual(@as(u8, 0), table.waitAll());
    try testing.expect(table.findById(id) == null);
}

test "formatList markers, ids, reaping and table limits" {
    var table = Table.init(testing.allocator);
    defer table.deinit();
    // Fake pids; formatList never signals or waits on them.
    const a = try table.add(0, &.{ 900001, 900002 }, "sleep 10", .running);
    const b = try table.add(0, &.{900003}, "cat", .stopped);
    const c = try table.add(0, &.{900004}, "echo ok", .done);
    try testing.expectEqual(@as(u32, 1), a);
    try testing.expectEqual(@as(u32, 2), b);
    try testing.expectEqual(@as(u32, 3), c);

    const list = try table.formatList(testing.allocator, false);
    defer testing.allocator.free(list);
    try testing.expectEqualStrings(
        "[1]   Running                 sleep 10 &\n" ++
            "[2]-  Stopped                 cat\n" ++
            "[3]+  Done(0)                 echo ok\n",
        list,
    );

    try testing.expectEqual(@as(u32, 2), table.findBySpec(.previous).?.id);
    try testing.expectEqual(@as(u32, 3), table.findBySpec(.current).?.id);
    try testing.expectEqual(@as(u32, 1), table.findBySpec(.{ .pid = 900002 }).?.id);

    const marked = try table.formatList(testing.allocator, true);
    defer testing.allocator.free(marked);
    try testing.expect(table.findById(c) == null);
    try testing.expectEqual(@as(?u32, 2), table.current);
    try testing.expectEqual(@as(?u32, 1), table.previous);

    const list2 = try table.formatList(testing.allocator, false);
    defer testing.allocator.free(list2);
    try testing.expectEqualStrings(
        "[1]-  Running                 sleep 10 &\n" ++
            "[2]+  Stopped                 cat\n",
        list2,
    );

    // Smallest free id is reused.
    const d = try table.add(0, &.{900005}, "vi", .stopped);
    try testing.expectEqual(@as(u32, 3), d);
    try testing.expectEqual(@as(?u32, 3), table.current);
    try testing.expectEqual(@as(?u32, 2), table.previous);

    var i: usize = 3;
    while (i < max_jobs) : (i += 1) _ = try table.add(0, &.{900100}, "x", .running);
    try testing.expectError(Error.JobTableFull, table.add(0, &.{900101}, "y", .running));
    var too_many: [max_pids_per_job + 1]i32 = [_]i32{1} ** (max_pids_per_job + 1);
    try testing.expectError(Error.TooManyProcesses, table.add(0, &too_many, "z", .running));
}
