//! Structured JSONL v1 agent protocol server (`izhyll --agent`).
//!
//! Exposes `ping`, `workspace`, `preview` (non-executing), `exec_argv` (typed
//! argv, zero shell parsing), and `exec_shell` (delegated to an injected IZhyll
//! evaluator callback). Every execution inherits the active Linux Landlock
//! sandbox, evaluates `policy.evaluateCommand` before fork, enforces bounded
//! timeouts (killing the child's whole session on expiry) and output caps, and
//! appends a tamper-evident SHA-256 receipt when configured.
//!
//! Built directly on `std.os.linux` with no `@cImport` so `zig test src/agent.zig -j1`
//! compiles standalone without `-lc`.

const std = @import("std");
const linux = std.os.linux;
const contracts = @import("contracts.zig");
const policy = @import("policy.zig");
const preview = @import("preview.zig");
const receipt = @import("receipt.zig");
const Allocator = std.mem.Allocator;

pub const protocol_version: u32 = contracts.schema_version;
pub const default_timeout_ms: u32 = 30_000;
pub const max_timeout_ms: u32 = 300_000;
pub const default_max_output_bytes: usize = 64 * 1024;
pub const max_allowed_output_bytes: usize = 1024 * 1024;
pub const max_request_line_bytes: usize = 256 * 1024;

pub const ShellRunner = *const fn (ctx: *anyopaque, command: []const u8) u8;

/// Moves the targets of an `rm`/`unlink` argv to the safe-trash.
pub const TrashRunner = *const fn (ctx: *anyopaque, argv: []const [:0]const u8) u8;

pub const Config = struct {
    scope: policy.WorkspaceScope = .{},
    cwd: []const u8 = "/",
    shell_runner: ?ShellRunner = null,
    shell_ctx: ?*anyopaque = null,
    /// Shares `shell_ctx`; required when `scope.safe_delete` is set.
    trash_runner: ?TrashRunner = null,
    receipts: ?*receipt.Chain = null,
    receipt_fd: ?i32 = null,
};

pub const Response = struct {
    v: u32 = protocol_version,
    id: []const u8,
    ok: bool,
    action: []const u8,
    decision: []const u8,
    reason: []const u8,
    exit_code: u8 = 0,
    timed_out: bool = false,
    truncated: bool = false,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    receipt_hash: ?[]const u8 = null,
};

const Request = struct {
    v: ?u32 = null,
    id: ?[]const u8 = null,
    action: ?[]const u8 = null,
    argv: ?[]const []const u8 = null,
    command: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    timeout_ms: ?u32 = null,
    max_output_bytes: ?usize = null,
};

fn serializeJson(allocator: Allocator, value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    return allocator.dupe(u8, out.written());
}

fn errorJson(allocator: Allocator, id: []const u8, action: []const u8, reason: []const u8) ![]u8 {
    return serializeJson(allocator, Response{
        .id = id,
        .ok = false,
        .action = action,
        .decision = "error",
        .reason = reason,
        .exit_code = 2,
    });
}

fn nowMillis() i64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.REALTIME, &ts)) != .SUCCESS) return 0;
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

fn monoMillis() i64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) return 0;
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

fn writeAll(fd: i32, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = linux.write(fd, bytes.ptr + off, bytes.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return;
                off += rc;
            },
            .INTR => continue,
            else => return,
        }
    }
}

fn recordReceipt(
    allocator: Allocator,
    cfg: *Config,
    cwd: []const u8,
    argv: []const []const u8,
    decision: contracts.Decision,
    reason: contracts.PolicyReason,
    exit_code: u8,
) !?[]u8 {
    const chain = cfg.receipts orelse return null;
    const input = receipt.RecordInput{
        .timestamp_ms = nowMillis(),
        .mode = cfg.scope.mode,
        .cwd = cwd,
        .argv = argv,
        .decision = decision,
        .reason = reason,
        .exit_code = exit_code,
    };
    if (cfg.receipt_fd) |fd| {
        chain.append(allocator, fd, input) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            // No hash in the response: the caller must see that nothing was recorded.
            const msg = "izhyll: warning: agent call not recorded in receipts\n";
            writeAll(2, msg);
            return null;
        };
    } else {
        allocator.free(try chain.recordLine(allocator, input));
    }
    return try allocator.dupe(u8, &chain.last_hash);
}

fn resolveCwd(allocator: Allocator, cfg: *const Config, req_cwd: ?[]const u8) ![]u8 {
    const base = if (cfg.cwd.len > 0) cfg.cwd else "/";
    const raw = req_cwd orelse return allocator.dupe(u8, base);
    const norm = policy.normalizePath(allocator, base, raw) catch return error.InvalidCwd;
    errdefer allocator.free(norm);
    if (cfg.scope.mode != .readonly) {
        var allowed = false;
        for (cfg.scope.write_roots) |root| {
            if (policy.isWithinRoot(norm, root)) {
                allowed = true;
                break;
            }
        }
        if (!allowed) return error.CwdOutsideScope;
    }
    // Verify directory exists (fail closed).
    const z = try allocator.dupeZ(u8, norm);
    defer allocator.free(z);
    const open_rc = linux.open(z.ptr, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(open_rc) != .SUCCESS) return error.InvalidCwd;
    _ = linux.close(@intCast(open_rc));
    return norm;
}

const CaptureResult = struct {
    exit_code: u8,
    timed_out: bool,
    truncated: bool,
    stdout: []u8,
    stderr: []u8,
};

fn decodeWaitStatus(wstatus: u32) u8 {
    if ((wstatus & 0x7f) == 0) return @intCast((wstatus >> 8) & 0xff);
    return 128 + @as(u8, @intCast(wstatus & 0x7f));
}

fn reapChild(pid: linux.pid_t) u8 {
    var status: u32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &status, 0);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return 127;
        return decodeWaitStatus(status);
    }
}

const ProcStat = struct { pid: linux.pid_t, ppid: linux.pid_t, session: linux.pid_t, dead: bool };

fn readProcStat(pid: linux.pid_t) ?ProcStat {
    var path_buf: [32]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/stat", .{pid}) catch return null;
    const open_rc = linux.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(open_rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);
    var buf: [512]u8 = undefined;
    const n = linux.read(fd, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    // "pid (comm) state ppid pgrp session ..."; comm may itself contain ')'.
    const close_paren = std.mem.lastIndexOfScalar(u8, buf[0..n], ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, buf[close_paren + 1 .. n], ' ');
    const state = it.next() orelse return null;
    const ppid = std.fmt.parseInt(linux.pid_t, it.next() orelse return null, 10) catch return null;
    _ = it.next() orelse return null;
    const session = std.fmt.parseInt(linux.pid_t, it.next() orelse return null, 10) catch return null;
    return .{ .pid = pid, .ppid = ppid, .session = session, .dead = state[0] == 'Z' or state[0] == 'X' };
}

fn listProcesses(allocator: Allocator) ![]ProcStat {
    var out: std.ArrayList(ProcStat) = .empty;
    errdefer out.deinit(allocator);
    const open_rc = linux.open("/proc", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(open_rc) != .SUCCESS) return error.ProcUnavailable;
    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);
    var buf: [8192]u8 align(@alignOf(linux.dirent64)) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) return error.ProcUnavailable;
        if (n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(&buf[off]);
            const name_ptr: [*:0]const u8 = @ptrCast(&buf[off + @offsetOf(linux.dirent64, "name")]);
            off += ent.reclen;
            const pid = std.fmt.parseInt(linux.pid_t, std.mem.span(name_ptr), 10) catch continue;
            if (readProcStat(pid)) |st| try out.append(allocator, st);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Kills everything a timed-out call left running: background jobs have their
/// own process group but share the call's session, and descendants of those are
/// followed even if they opened a new session. Call before reaping `leader`,
/// so its pid (= session id) cannot have been reused.
fn killSession(allocator: Allocator, leader: linux.pid_t) void {
    defer {
        _ = linux.kill(-leader, linux.SIG.KILL);
        _ = linux.kill(leader, linux.SIG.KILL);
    }
    // Freeze first: killing a parent before the scan would orphan its children
    // and lose the link to those that opened their own session.
    _ = linux.kill(-leader, linux.SIG.STOP);
    // Rescan until quiet: a process may fork between the scan and its signal.
    for (0..50) |_| {
        const procs = listProcesses(allocator) catch return;
        defer allocator.free(procs);
        const doomed = allocator.alloc(bool, procs.len) catch return;
        defer allocator.free(doomed);
        for (procs, doomed) |p, *d| d.* = p.session == leader or p.pid == leader;
        var grew = true;
        while (grew) {
            grew = false;
            for (procs, doomed) |p, *d| {
                if (d.*) continue;
                for (procs, doomed) |parent, parent_doomed| {
                    if (parent_doomed and parent.pid == p.ppid) {
                        d.* = true;
                        grew = true;
                        break;
                    }
                }
            }
        }
        var live = false;
        for (procs, doomed) |p, d| {
            if (!d or p.dead) continue;
            live = true;
            _ = linux.kill(p.pid, linux.SIG.KILL);
        }
        if (!live) return;
        var ts = linux.timespec{ .sec = 0, .nsec = 2_000_000 };
        _ = linux.nanosleep(&ts, null);
    }
}

fn setNonBlocking(fd: i32) void {
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(flags) != .SUCCESS) return;
    const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    _ = linux.fcntl(fd, linux.F.SETFL, flags | @as(usize, nonblock));
}

fn drainFd(
    allocator: Allocator,
    fd: i32,
    buf: *std.ArrayList(u8),
    total_captured: *usize,
    max_bytes: usize,
    truncated: *bool,
) bool {
    var tmp: [4096]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &tmp, tmp.len);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e == .AGAIN) return false; // still open, nothing more ready
        if (e != .SUCCESS or rc == 0) return true; // EOF or error -> close
        const slice = tmp[0..rc];
        if (total_captured.* < max_bytes) {
            const avail = max_bytes - total_captured.*;
            const take = @min(avail, slice.len);
            buf.appendSlice(allocator, slice[0..take]) catch {
                truncated.* = true;
                return false;
            };
            total_captured.* += take;
            if (take < slice.len) truncated.* = true;
        } else {
            truncated.* = true;
        }
    }
}

const ChildExec = union(enum) {
    argv: struct {
        path_z: [:0]const u8,
        argv_ptrs: [:null]const ?[*:0]const u8,
        envp: [*:null]const ?[*:0]const u8,
        cwd_z: [:0]const u8,
    },
    trash: struct {
        runner: TrashRunner,
        ctx: *anyopaque,
        argv: []const [:0]const u8,
        cwd_z: [:0]const u8,
    },
    shell: struct {
        runner: ShellRunner,
        ctx: *anyopaque,
        command: []const u8,
        cwd_z: [:0]const u8,
    },
};

fn spawnAndCapture(
    allocator: Allocator,
    exec_spec: ChildExec,
    timeout_ms: u32,
    max_bytes: usize,
) !CaptureResult {
    var out_pipe: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&out_pipe, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    errdefer {
        _ = linux.close(out_pipe[0]);
        _ = linux.close(out_pipe[1]);
    }

    var err_pipe: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&err_pipe, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;

    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        _ = linux.close(out_pipe[0]);
        _ = linux.close(out_pipe[1]);
        _ = linux.close(err_pipe[0]);
        _ = linux.close(err_pipe[1]);
        return error.ForkFailed;
    }

    const pid: linux.pid_t = @intCast(pid_rc);
    if (pid == 0) {
        // Own session (and group): background jobs change group, not session,
        // so a timeout can still find and kill all of them.
        _ = linux.setsid();
        _ = linux.close(out_pipe[0]);
        _ = linux.close(err_pipe[0]);
        // Redirect stdin to /dev/null so child never consumes the JSONL protocol stream!
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0);
        if (linux.errno(devnull) == .SUCCESS) {
            const dn: i32 = @intCast(devnull);
            if (dn != 0) {
                _ = linux.dup2(dn, 0);
                _ = linux.close(dn);
            }
        }
        _ = linux.dup2(out_pipe[1], 1);
        _ = linux.dup2(err_pipe[1], 2);
        _ = linux.close(out_pipe[1]);
        _ = linux.close(err_pipe[1]);

        switch (exec_spec) {
            .argv => |spec| {
                if (linux.errno(linux.chdir(spec.cwd_z.ptr)) != .SUCCESS) linux.exit(126);
                _ = linux.execve(spec.path_z.ptr, spec.argv_ptrs.ptr, spec.envp);
                linux.exit(127);
            },
            .trash => |spec| {
                if (linux.errno(linux.chdir(spec.cwd_z.ptr)) != .SUCCESS) linux.exit(126);
                linux.exit(spec.runner(spec.ctx, spec.argv));
            },
            .shell => |spec| {
                if (linux.errno(linux.chdir(spec.cwd_z.ptr)) != .SUCCESS) linux.exit(126);
                const code = spec.runner(spec.ctx, spec.command);
                linux.exit(code);
            },
        }
    }

    _ = linux.close(out_pipe[1]);
    _ = linux.close(err_pipe[1]);
    setNonBlocking(out_pipe[0]);
    setNonBlocking(err_pipe[0]);

    var stdout_buf: std.ArrayList(u8) = .empty;
    errdefer stdout_buf.deinit(allocator);
    var stderr_buf: std.ArrayList(u8) = .empty;
    errdefer stderr_buf.deinit(allocator);

    var out_open = true;
    var err_open = true;
    var total_captured: usize = 0;
    var truncated = false;
    var timed_out = false;
    const deadline = monoMillis() + @as(i64, timeout_ms);

    while (out_open or err_open) {
        const now = monoMillis();
        const remaining = deadline - now;
        if (remaining <= 0) {
            timed_out = true;
            killSession(allocator, pid);
            break;
        }

        var fds: [2]linux.pollfd = undefined;
        var nfds: usize = 0;
        var out_idx: ?usize = null;
        var err_idx: ?usize = null;
        if (out_open) {
            out_idx = nfds;
            fds[nfds] = .{ .fd = out_pipe[0], .events = linux.POLL.IN, .revents = 0 };
            nfds += 1;
        }
        if (err_open) {
            err_idx = nfds;
            fds[nfds] = .{ .fd = err_pipe[0], .events = linux.POLL.IN, .revents = 0 };
            nfds += 1;
        }

        const wait_ms: i32 = @intCast(@min(remaining, 100));
        const prc = linux.poll(&fds, nfds, wait_ms);
        const pe = linux.errno(prc);
        if (pe == .INTR) continue;
        if (pe != .SUCCESS) break;

        if (out_idx) |idx| {
            if (fds[idx].revents != 0) {
                if (drainFd(allocator, out_pipe[0], &stdout_buf, &total_captured, max_bytes, &truncated)) {
                    out_open = false;
                }
            }
        }
        if (err_idx) |idx| {
            if (fds[idx].revents != 0) {
                if (drainFd(allocator, err_pipe[0], &stderr_buf, &total_captured, max_bytes, &truncated)) {
                    err_open = false;
                }
            }
        }
    }

    _ = linux.close(out_pipe[0]);
    _ = linux.close(err_pipe[0]);

    // Wait for child (still respecting timeout if pipes closed early).
    var exit_code: u8 = 0;
    if (timed_out) {
        _ = reapChild(pid);
        exit_code = 124;
    } else {
        while (true) {
            var status: u32 = 0;
            const wrc = linux.waitpid(pid, &status, linux.W.NOHANG);
            const we = linux.errno(wrc);
            if (we == .SUCCESS and wrc > 0) {
                exit_code = decodeWaitStatus(status);
                break;
            }
            if (we != .SUCCESS and we != .INTR) {
                exit_code = 127;
                break;
            }
            if (monoMillis() >= deadline) {
                timed_out = true;
                killSession(allocator, pid);
                _ = reapChild(pid);
                exit_code = 124;
                break;
            }
            var ts = linux.timespec{ .sec = 0, .nsec = 10_000_000 };
            _ = linux.nanosleep(&ts, null);
        }
    }

    return .{
        .exit_code = exit_code,
        .timed_out = timed_out,
        .truncated = truncated,
        .stdout = try stdout_buf.toOwnedSlice(allocator),
        .stderr = try stderr_buf.toOwnedSlice(allocator),
    };
}

const ProcessEnv = struct {
    raw: []u8,
    ptrs: [:null]?[*:0]const u8,
    path: []const u8,

    fn deinit(self: *ProcessEnv, allocator: Allocator) void {
        allocator.free(self.ptrs);
        allocator.free(self.raw);
    }
};

fn loadProcessEnv(allocator: Allocator) !ProcessEnv {
    var raw: std.ArrayList(u8) = .empty;
    errdefer raw.deinit(allocator);

    const open_rc = linux.open("/proc/self/environ", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(open_rc) == .SUCCESS) {
        const fd: i32 = @intCast(open_rc);
        defer _ = linux.close(fd);
        var buf: [4096]u8 = undefined;
        while (true) {
            const r = linux.read(fd, &buf, buf.len);
            const e = linux.errno(r);
            if (e == .INTR) continue;
            if (e != .SUCCESS or r == 0) break;
            try raw.appendSlice(allocator, buf[0..r]);
        }
    }
    // Ensure trailing NUL if non-empty.
    if (raw.items.len > 0 and raw.items[raw.items.len - 1] != 0) {
        try raw.append(allocator, 0);
    }
    const owned = try raw.toOwnedSlice(allocator);
    errdefer allocator.free(owned);

    var entries: std.ArrayList(?[*:0]const u8) = .empty;
    defer entries.deinit(allocator);
    var path: []const u8 = "/usr/bin:/bin";

    var start: usize = 0;
    while (start < owned.len) {
        const nul = std.mem.indexOfScalarPos(u8, owned, start, 0) orelse owned.len;
        if (nul > start) {
            const slice = owned[start..nul];
            if (std.mem.startsWith(u8, slice, "PATH=")) {
                path = slice["PATH=".len..];
            }
            try entries.append(allocator, @ptrCast(owned.ptr + start));
        }
        start = nul + 1;
    }

    const ptrs = try allocator.allocSentinel(?[*:0]const u8, entries.items.len, null);
    @memcpy(ptrs, entries.items);
    return .{ .raw = owned, .ptrs = ptrs, .path = path };
}

fn isExecutableFile(path_z: [:0]const u8) bool {
    const rc = linux.access(path_z.ptr, linux.X_OK);
    return linux.errno(rc) == .SUCCESS;
}

fn resolveExecutable(allocator: Allocator, path_env: []const u8, name: []const u8) ![:0]u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        return allocator.dupeZ(u8, name);
    }
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const base = if (dir.len == 0) "." else dir;
        const candidate = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ base, name }, 0);
        if (isExecutableFile(candidate)) return candidate;
        allocator.free(candidate);
    }
    return error.ExecutableNotFound;
}

fn handleWorkspace(allocator: Allocator, cfg: *const Config, id: []const u8) ![]u8 {
    const WsInfo = struct {
        mode: contracts.SecurityMode,
        cwd: []const u8,
        write_roots: []const []const u8,
        delete_roots: []const []const u8,
        protected_paths: []const []const u8,
    };
    const info_json = try serializeJson(allocator, WsInfo{
        .mode = cfg.scope.mode,
        .cwd = cfg.cwd,
        .write_roots = cfg.scope.write_roots,
        .delete_roots = cfg.scope.delete_roots,
        .protected_paths = cfg.scope.protected_paths,
    });
    defer allocator.free(info_json);
    return serializeJson(allocator, Response{
        .id = id,
        .ok = true,
        .action = "workspace",
        .decision = "allow",
        .reason = "workspace",
        .stdout = info_json,
    });
}

fn handlePreview(allocator: Allocator, cfg: *const Config, id: []const u8, req: Request) ![]u8 {
    const argv = req.argv orelse return errorJson(allocator, id, "preview", "missing_argv");
    const fields = try allocator.alloc(contracts.Field, argv.len);
    defer allocator.free(fields);
    const plan = preview.preview(argv, fields) catch |err| {
        return errorJson(allocator, id, "preview", @errorName(err));
    };
    const prov = try allocator.alloc(contracts.FieldProvenance, plan.argv.len);
    defer allocator.free(prov);
    for (prov) |*p| p.* = .{ .origin = .typed };

    const cwd = resolveCwd(allocator, cfg, req.cwd) catch |err| {
        return errorJson(allocator, id, "preview", @errorName(err));
    };
    defer allocator.free(cwd);

    const verdict = try policy.evaluateCommand(allocator, cfg.scope, plan.argv, prov, cwd);
    const denied = verdict.decision == .deny;
    return serializeJson(allocator, Response{
        .id = id,
        .ok = true,
        .action = "preview",
        .decision = @tagName(verdict.decision),
        .reason = @tagName(verdict.reason),
        .exit_code = if (denied) 126 else 0,
    });
}

fn handleExecArgv(allocator: Allocator, cfg: *Config, id: []const u8, req: Request) ![]u8 {
    const argv = req.argv orelse return errorJson(allocator, id, "exec_argv", "missing_argv");
    const fields = try allocator.alloc(contracts.Field, argv.len);
    defer allocator.free(fields);
    const plan = preview.preview(argv, fields) catch |err| {
        return errorJson(allocator, id, "exec_argv", @errorName(err));
    };
    const prov = try allocator.alloc(contracts.FieldProvenance, plan.argv.len);
    defer allocator.free(prov);
    for (prov) |*p| p.* = .{ .origin = .typed };

    const cwd = resolveCwd(allocator, cfg, req.cwd) catch |err| {
        return errorJson(allocator, id, "exec_argv", @errorName(err));
    };
    defer allocator.free(cwd);

    const verdict = try policy.evaluateCommand(allocator, cfg.scope, plan.argv, prov, cwd);
    if (verdict.decision != .allow) {
        const rhash = try recordReceipt(allocator, cfg, cwd, argv, verdict.decision, verdict.reason, 126);
        defer if (rhash) |h| allocator.free(h);
        return serializeJson(allocator, Response{
            .id = id,
            .ok = false,
            .action = "exec_argv",
            .decision = "deny",
            .reason = @tagName(verdict.reason),
            .exit_code = 126,
            .receipt_hash = rhash,
        });
    }

    const trash_idx = policy.safeDeleteIndex(cfg.scope, plan.argv);
    if (trash_idx != null and (cfg.trash_runner == null or cfg.shell_ctx == null)) {
        return errorJson(allocator, id, "exec_argv", "trash_runner_unavailable");
    }

    var proc_env = try loadProcessEnv(allocator);
    defer proc_env.deinit(allocator);

    const exe_path = resolveExecutable(allocator, proc_env.path, argv[0]) catch {
        const rhash = try recordReceipt(allocator, cfg, cwd, argv, .allow, .allowed, 127);
        defer if (rhash) |h| allocator.free(h);
        return serializeJson(allocator, Response{
            .id = id,
            .ok = false,
            .action = "exec_argv",
            .decision = "allow",
            .reason = "executable_not_found",
            .exit_code = 127,
            .stderr = "izhyll: executable not found\n",
            .receipt_hash = rhash,
        });
    };
    defer allocator.free(exe_path);

    const arg_zs = try allocator.alloc([:0]u8, argv.len);
    defer {
        for (arg_zs) |z| allocator.free(z);
        allocator.free(arg_zs);
    }
    const argv_ptrs = try allocator.allocSentinel(?[*:0]const u8, argv.len, null);
    defer allocator.free(argv_ptrs);
    for (argv, 0..) |a, idx| {
        arg_zs[idx] = try allocator.dupeZ(u8, a);
        argv_ptrs[idx] = arg_zs[idx].ptr;
    }

    const cwd_z = try allocator.dupeZ(u8, cwd);
    defer allocator.free(cwd_z);

    const envp: [*:null]const ?[*:0]const u8 = proc_env.ptrs.ptr;
    const timeout_ms = @min(req.timeout_ms orelse default_timeout_ms, max_timeout_ms);
    const max_bytes = @min(req.max_output_bytes orelse default_max_output_bytes, max_allowed_output_bytes);

    const exec_spec: ChildExec = if (trash_idx) |idx| .{ .trash = .{
        .runner = cfg.trash_runner.?,
        .ctx = cfg.shell_ctx.?,
        .argv = arg_zs[idx..],
        .cwd_z = cwd_z,
    } } else .{ .argv = .{
        .path_z = exe_path,
        .argv_ptrs = argv_ptrs,
        .envp = envp,
        .cwd_z = cwd_z,
    } };
    const cap = try spawnAndCapture(allocator, exec_spec, @max(timeout_ms, 1), max_bytes);
    defer allocator.free(cap.stdout);
    defer allocator.free(cap.stderr);

    const rhash = try recordReceipt(allocator, cfg, cwd, argv, .allow, .allowed, cap.exit_code);
    defer if (rhash) |h| allocator.free(h);

    return serializeJson(allocator, Response{
        .id = id,
        .ok = !cap.timed_out and cap.exit_code == 0,
        .action = "exec_argv",
        .decision = "allow",
        .reason = if (cap.timed_out) "timeout" else "allowed",
        .exit_code = cap.exit_code,
        .timed_out = cap.timed_out,
        .truncated = cap.truncated,
        .stdout = cap.stdout,
        .stderr = cap.stderr,
        .receipt_hash = rhash,
    });
}

fn handleExecShell(allocator: Allocator, cfg: *Config, id: []const u8, req: Request) ![]u8 {
    const command = req.command orelse return errorJson(allocator, id, "exec_shell", "missing_command");
    if (std.mem.indexOfScalar(u8, command, 0) != null) {
        return errorJson(allocator, id, "exec_shell", "embedded_nul");
    }
    const runner = cfg.shell_runner orelse return errorJson(allocator, id, "exec_shell", "shell_runner_unavailable");
    const ctx = cfg.shell_ctx orelse return errorJson(allocator, id, "exec_shell", "shell_runner_unavailable");

    const cwd = resolveCwd(allocator, cfg, req.cwd) catch |err| {
        return errorJson(allocator, id, "exec_shell", @errorName(err));
    };
    defer allocator.free(cwd);

    const cwd_z = try allocator.dupeZ(u8, cwd);
    defer allocator.free(cwd_z);

    const timeout_ms = @min(req.timeout_ms orelse default_timeout_ms, max_timeout_ms);
    const max_bytes = @min(req.max_output_bytes orelse default_max_output_bytes, max_allowed_output_bytes);

    const cap = try spawnAndCapture(allocator, .{ .shell = .{
        .runner = runner,
        .ctx = ctx,
        .command = command,
        .cwd_z = cwd_z,
    } }, @max(timeout_ms, 1), max_bytes);
    defer allocator.free(cap.stdout);
    defer allocator.free(cap.stderr);

    const rec_argv = [_][]const u8{ "izhyll", "-c", command };
    const decision: contracts.Decision = if (cap.exit_code == 126) .deny else .allow;
    const reason: contracts.PolicyReason = if (cap.exit_code == 126) .target_outside_scope else .allowed;
    const rhash = try recordReceipt(allocator, cfg, cwd, &rec_argv, decision, reason, cap.exit_code);
    defer if (rhash) |h| allocator.free(h);

    return serializeJson(allocator, Response{
        .id = id,
        .ok = !cap.timed_out and cap.exit_code == 0,
        .action = "exec_shell",
        .decision = @tagName(decision),
        .reason = if (cap.timed_out) "timeout" else if (cap.exit_code == 126) "policy_denied" else "allowed",
        .exit_code = cap.exit_code,
        .timed_out = cap.timed_out,
        .truncated = cap.truncated,
        .stdout = cap.stdout,
        .stderr = cap.stderr,
        .receipt_hash = rhash,
    });
}

/// Process a single JSONL request line and return a newly-allocated JSON response
/// line (without trailing newline). Invalid requests fail closed as valid JSON.
pub fn handleRequestLine(allocator: Allocator, cfg: *Config, line: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return errorJson(allocator, "", "", "empty_request");
    if (trimmed.len > max_request_line_bytes) return errorJson(allocator, "", "", "request_too_large");

    const parsed = std.json.parseFromSlice(Request, allocator, trimmed, .{
        .ignore_unknown_fields = true,
    }) catch {
        return errorJson(allocator, "", "", "invalid_json");
    };
    defer parsed.deinit();
    const req = parsed.value;

    const id = req.id orelse "";
    const action = req.action orelse "";
    if (req.v != protocol_version) return errorJson(allocator, id, action, "unsupported_version");
    if (id.len == 0) return errorJson(allocator, "", action, "missing_id");
    if (action.len == 0) return errorJson(allocator, id, "", "missing_action");

    if (std.mem.eql(u8, action, "ping")) {
        return serializeJson(allocator, Response{
            .id = id,
            .ok = true,
            .action = "ping",
            .decision = "allow",
            .reason = "pong",
            .stdout = "pong",
        });
    }
    if (std.mem.eql(u8, action, "workspace")) {
        return handleWorkspace(allocator, cfg, id);
    }
    if (std.mem.eql(u8, action, "preview")) {
        return handlePreview(allocator, cfg, id, req);
    }
    if (std.mem.eql(u8, action, "exec_argv")) {
        return handleExecArgv(allocator, cfg, id, req);
    }
    if (std.mem.eql(u8, action, "exec_shell")) {
        return handleExecShell(allocator, cfg, id, req);
    }
    return errorJson(allocator, id, action, "unknown_action");
}

/// Serve newline-delimited JSON requests from `in_fd`, writing one JSON response
/// line per request to `out_fd`, until EOF.
pub fn serveFd(allocator: Allocator, cfg: *Config, in_fd: i32, out_fd: i32) !void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    var overflow = false;

    while (true) {
        const rc = linux.read(in_fd, &chunk, chunk.len);
        const e = linux.errno(rc);
        if (e == .INTR) continue;
        if (e != .SUCCESS or rc == 0) break;

        for (chunk[0..rc]) |b| {
            if (b == '\n') {
                if (overflow) {
                    const resp = try errorJson(allocator, "", "", "request_too_large");
                    defer allocator.free(resp);
                    writeAll(out_fd, resp);
                    writeAll(out_fd, "\n");
                    overflow = false;
                    line.clearRetainingCapacity();
                } else if (std.mem.trim(u8, line.items, " \t\r").len > 0) {
                    var req_arena = std.heap.ArenaAllocator.init(allocator);
                    defer req_arena.deinit();
                    const resp = try handleRequestLine(req_arena.allocator(), cfg, line.items);
                    writeAll(out_fd, resp);
                    writeAll(out_fd, "\n");
                    line.clearRetainingCapacity();
                } else {
                    line.clearRetainingCapacity();
                }
            } else if (!overflow) {
                if (line.items.len >= max_request_line_bytes) {
                    overflow = true;
                } else {
                    try line.append(allocator, b);
                }
            }
        }
    }

    if (overflow) {
        const resp = try errorJson(allocator, "", "", "request_too_large");
        defer allocator.free(resp);
        writeAll(out_fd, resp);
        writeAll(out_fd, "\n");
    } else if (std.mem.trim(u8, line.items, " \t\r").len > 0) {
        var req_arena = std.heap.ArenaAllocator.init(allocator);
        defer req_arena.deinit();
        const resp = try handleRequestLine(req_arena.allocator(), cfg, line.items);
        writeAll(out_fd, resp);
        writeAll(out_fd, "\n");
    }
}

// ---------------------------------------------------------------------------
// Standalone Tests (`zig test src/agent.zig -j1`)
// ---------------------------------------------------------------------------

const testing = std.testing;

fn parseResponse(a: Allocator, raw: []const u8) !std.json.Parsed(Response) {
    return std.json.parseFromSlice(Response, a, raw, .{});
}

test "ping and workspace return valid v1 JSON" {
    const a = testing.allocator;
    var cfg = Config{
        .scope = .{ .mode = .workspace_safe, .write_roots = &.{"/tmp"} },
        .cwd = "/tmp",
    };

    const r1_raw = try handleRequestLine(a, &cfg, "{\"v\":1,\"id\":\"p1\",\"action\":\"ping\"}");
    defer a.free(r1_raw);
    const r1 = try parseResponse(a, r1_raw);
    defer r1.deinit();
    try testing.expect(r1.value.ok);
    try testing.expectEqualStrings("pong", r1.value.stdout);

    const r2_raw = try handleRequestLine(a, &cfg, "{\"v\":1,\"id\":\"w1\",\"action\":\"workspace\"}");
    defer a.free(r2_raw);
    const r2 = try parseResponse(a, r2_raw);
    defer r2.deinit();
    try testing.expect(r2.value.ok);
    try testing.expect(std.mem.indexOf(u8, r2.value.stdout, "workspace_safe") != null);
}

test "malformed requests, bad version, unknown action, and NUL fail closed" {
    const a = testing.allocator;
    var cfg = Config{ .cwd = "/tmp" };
    const cases = [_]struct { input: []const u8, reason: []const u8 }{
        .{ .input = "{not json", .reason = "invalid_json" },
        .{ .input = "{\"v\":2,\"id\":\"x\",\"action\":\"ping\"}", .reason = "unsupported_version" },
        .{ .input = "{\"v\":1,\"id\":\"\",\"action\":\"ping\"}", .reason = "missing_id" },
        .{ .input = "{\"v\":1,\"id\":\"x\",\"action\":\"explode\"}", .reason = "unknown_action" },
        .{ .input = "{\"v\":1,\"id\":\"x\",\"action\":\"preview\",\"argv\":[\"echo\",\"a\\u0000b\"]}", .reason = "EmbeddedNul" },
    };
    for (cases) |tc| {
        const raw = try handleRequestLine(a, &cfg, tc.input);
        defer a.free(raw);
        const parsed = try parseResponse(a, raw);
        defer parsed.deinit();
        try testing.expect(!parsed.value.ok);
        try testing.expectEqualStrings("error", parsed.value.decision);
        try testing.expectEqualStrings(tc.reason, parsed.value.reason);
        try testing.expectEqual(@as(u8, 2), parsed.value.exit_code);
    }
}

test "preview catches CLAUDE-INCIDENT-20261217-001 and 20261219-002 without execution" {
    const a = testing.allocator;
    var cfg = Config{
        .scope = .{
            .mode = .workspace_dev,
            .write_roots = &.{"/lab/ISyCo Git/ZiGit-u2-pack"},
            .delete_roots = &.{"/lab/ISyCo Git/ZiGit-u2-pack"},
            .protected_paths = &.{"/"},
        },
        .cwd = "/lab/ISyCo Git/ZiGit-u2-pack",
    };

    const deny_raw = try handleRequestLine(
        a,
        &cfg,
        "{\"v\":1,\"id\":\"c1\",\"action\":\"preview\",\"argv\":[\"rm\",\"-rf\",\"/lab/ISyCo\"]}",
    );
    defer a.free(deny_raw);
    const deny = try parseResponse(a, deny_raw);
    defer deny.deinit();
    try testing.expectEqualStrings("deny", deny.value.decision);
    try testing.expectEqualStrings("target_outside_scope", deny.value.reason);
    try testing.expectEqual(@as(u8, 126), deny.value.exit_code);

    const allow_raw = try handleRequestLine(
        a,
        &cfg,
        "{\"v\":1,\"id\":\"c2\",\"action\":\"preview\",\"argv\":[\"rm\",\"-rf\",\"/lab/ISyCo Git/ZiGit-u2-pack/.scratch/r9\"]}",
    );
    defer a.free(allow_raw);
    const allow = try parseResponse(a, allow_raw);
    defer allow.deinit();
    try testing.expectEqualStrings("allow", allow.value.decision);
    try testing.expectEqual(@as(u8, 0), allow.value.exit_code);
}

test "exec_argv preserves spaces without word-splitting and emits SHA-256 receipt" {
    const a = testing.allocator;
    var chain: receipt.Chain = .{};
    var cfg = Config{
        .scope = .{ .mode = .readonly },
        .cwd = "/tmp",
        .receipts = &chain,
    };

    const raw = try handleRequestLine(
        a,
        &cfg,
        "{\"v\":1,\"id\":\"e1\",\"action\":\"exec_argv\",\"argv\":[\"/usr/bin/printf\",\"<%s>\\n\",\"ISyCo Git\"]}",
    );
    defer a.free(raw);
    const parsed = try parseResponse(a, raw);
    defer parsed.deinit();
    try testing.expect(parsed.value.ok);
    try testing.expectEqualStrings("<ISyCo Git>\n", parsed.value.stdout);
    try testing.expect(parsed.value.receipt_hash != null);
    try testing.expectEqual(@as(usize, 64), parsed.value.receipt_hash.?.len);
    try testing.expectEqual(@as(u64, 1), chain.seq);
}

test "exec_argv denies rm -rf outside scope before fork and records denial receipt" {
    const a = testing.allocator;
    var chain: receipt.Chain = .{};
    var cfg = Config{
        .scope = .{
            .mode = .workspace_dev,
            .write_roots = &.{"/tmp"},
            .delete_roots = &.{"/tmp"},
            .protected_paths = &.{"/"},
        },
        .cwd = "/tmp",
        .receipts = &chain,
    };

    const raw = try handleRequestLine(
        a,
        &cfg,
        "{\"v\":1,\"id\":\"d1\",\"action\":\"exec_argv\",\"argv\":[\"rm\",\"-rf\",\"/lab/ISyCo\"]}",
    );
    defer a.free(raw);
    const parsed = try parseResponse(a, raw);
    defer parsed.deinit();
    try testing.expect(!parsed.value.ok);
    try testing.expectEqualStrings("deny", parsed.value.decision);
    try testing.expectEqualStrings("target_outside_scope", parsed.value.reason);
    try testing.expectEqual(@as(u8, 126), parsed.value.exit_code);
    try testing.expectEqual(@as(u64, 1), chain.seq);
}

test "exec_argv timeout kills sleeping child and returns 124" {
    const a = testing.allocator;
    var cfg = Config{ .cwd = "/tmp" };
    const raw = try handleRequestLine(
        a,
        &cfg,
        "{\"v\":1,\"id\":\"t1\",\"action\":\"exec_argv\",\"argv\":[\"/bin/sleep\",\"10\"],\"timeout_ms\":120}",
    );
    defer a.free(raw);
    const parsed = try parseResponse(a, raw);
    defer parsed.deinit();
    try testing.expect(!parsed.value.ok);
    try testing.expect(parsed.value.timed_out);
    try testing.expectEqual(@as(u8, 124), parsed.value.exit_code);
}

test "exec_argv truncates stdout beyond max_output_bytes" {
    const a = testing.allocator;
    var cfg = Config{ .cwd = "/tmp" };
    const raw = try handleRequestLine(
        a,
        &cfg,
        "{\"v\":1,\"id\":\"m1\",\"action\":\"exec_argv\",\"argv\":[\"/usr/bin/printf\",\"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ\"],\"max_output_bytes\":16}",
    );
    defer a.free(raw);
    const parsed = try parseResponse(a, raw);
    defer parsed.deinit();
    try testing.expect(parsed.value.truncated);
    try testing.expectEqual(@as(usize, 16), parsed.value.stdout.len);
    try testing.expectEqualStrings("0123456789abcdef", parsed.value.stdout);
}

fn mockShellRunner(_: *anyopaque, command: []const u8) u8 {
    writeAll(1, "ran:");
    writeAll(1, command);
    return 7;
}

test "exec_shell invokes injected ShellRunner in child and captures stdout + exit code" {
    const a = testing.allocator;
    var dummy: u8 = 0;
    var cfg = Config{
        .cwd = "/tmp",
        .shell_runner = mockShellRunner,
        .shell_ctx = &dummy,
    };
    const raw = try handleRequestLine(
        a,
        &cfg,
        "{\"v\":1,\"id\":\"s1\",\"action\":\"exec_shell\",\"command\":\"echo hola\"}",
    );
    defer a.free(raw);
    const parsed = try parseResponse(a, raw);
    defer parsed.deinit();
    try testing.expect(!parsed.value.ok);
    try testing.expectEqual(@as(u8, 7), parsed.value.exit_code);
    try testing.expectEqualStrings("ran:echo hola", parsed.value.stdout);
}
