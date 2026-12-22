//! Linux PTY sessions and an epoll multiplexer. This module uses raw Linux
//! syscalls through std.os.linux and does not require libc.

const std = @import("std");
const linux = std.os.linux;
const contracts = @import("contracts.zig");

pub const Error = error{
    OpenPtmxFailed,
    UnlockPtsFailed,
    GetPtsIndexFailed,
    OpenSlaveFailed,
    SetWinsizeFailed,
    ForkFailed,
    EpollFailed,
    WriteFailed,
    ReadFailed,
    InvalidArgv,
    OutOfMemory,
};

pub const SpawnOptions = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    cols: u16 = contracts.default_cols,
    rows: u16 = contracts.default_rows,
    extra_env: []const []const u8 = &.{},
};

pub const ExitStatus = struct {
    exited: bool,
    code: u8,
};

const Winsize = extern struct {
    ws_row: u16,
    ws_col: u16,
    ws_xpixel: u16 = 0,
    ws_ypixel: u16 = 0,
};

const tiocspTlck: u32 = 0x40045431;
const tiocgptn: u32 = 0x80045430;
const tiocswinsz: u32 = 0x5414;
const tiocsctty: u32 = 0x540E;

pub const PtySession = struct {
    master_fd: i32,
    child_pid: i32,
    cols: u16,
    rows: u16,
    closed: bool = false,

    pub fn spawn(allocator: std.mem.Allocator, opts: SpawnOptions) Error!PtySession {
        if (opts.argv.len == 0 or opts.argv[0].len == 0) return Error.InvalidArgv;
        for (opts.argv) |arg| if (std.mem.indexOfScalar(u8, arg, 0) != null) return Error.InvalidArgv;
        if (opts.cwd) |cwd| if (std.mem.indexOfScalar(u8, cwd, 0) != null) return Error.InvalidArgv;

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const env = loadEnvironment(arena) catch return Error.OutOfMemory;
        var entries: std.ArrayList([]const u8) = .empty;
        for (env) |entry| entries.append(arena, entry) catch return Error.OutOfMemory;
        setEnvironment(arena, &entries, "TERM=xterm-256color") catch return Error.OutOfMemory;
        setEnvironment(arena, &entries, "COLORTERM=truecolor") catch return Error.OutOfMemory;
        setEnvironment(arena, &entries, "IZHYLL_CONSOLE=1") catch return Error.OutOfMemory;
        for (opts.extra_env) |entry| {
            const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return Error.InvalidArgv;
            if (eq == 0 or std.mem.indexOfScalar(u8, entry, 0) != null) return Error.InvalidArgv;
            setEnvironment(arena, &entries, entry) catch return Error.OutOfMemory;
        }

        const path_env = findEnvironment(entries.items, "PATH") orelse "/usr/bin:/bin";
        const executable = resolveExecutable(arena, path_env, opts.argv[0]) catch return Error.OutOfMemory;
        var argv_ptrs = arena.allocSentinel(?[*:0]const u8, opts.argv.len, null) catch return Error.OutOfMemory;
        for (opts.argv, 0..) |arg, i| {
            const zarg = arena.dupeZ(u8, arg) catch return Error.OutOfMemory;
            argv_ptrs[i] = zarg.ptr;
        }
        const env_ptrs = arena.allocSentinel(?[*:0]const u8, entries.items.len, null) catch return Error.OutOfMemory;
        for (entries.items, 0..) |entry, i| {
            const zentry = arena.dupeZ(u8, entry) catch return Error.OutOfMemory;
            env_ptrs[i] = zentry.ptr;
        }
        const cwd_z = if (opts.cwd) |cwd| arena.dupeZ(u8, cwd) catch return Error.OutOfMemory else null;

        const master_rc = linux.open("/dev/ptmx", .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
            .NONBLOCK = true,
        }, 0);
        if (linux.errno(master_rc) != .SUCCESS) return Error.OpenPtmxFailed;
        const master: i32 = @intCast(master_rc);
        errdefer _ = linux.close(master);

        var unlock: i32 = 0;
        if (linux.errno(linux.ioctl(master, tiocspTlck, @intFromPtr(&unlock))) != .SUCCESS) return Error.UnlockPtsFailed;
        var pts_num: u32 = 0;
        if (linux.errno(linux.ioctl(master, tiocgptn, @intFromPtr(&pts_num))) != .SUCCESS) return Error.GetPtsIndexFailed;
        const slave_path = std.fmt.allocPrintSentinel(arena, "/dev/pts/{d}", .{pts_num}, 0) catch return Error.OutOfMemory;

        var winsize = Winsize{ .ws_row = opts.rows, .ws_col = opts.cols };
        if (linux.errno(linux.ioctl(master, tiocswinsz, @intFromPtr(&winsize))) != .SUCCESS) return Error.SetWinsizeFailed;

        const pid_rc = linux.fork();
        if (linux.errno(pid_rc) != .SUCCESS) return Error.ForkFailed;
        const pid: i32 = @intCast(pid_rc);
        if (pid == 0) {
            if (linux.errno(linux.setsid()) != .SUCCESS) linux.exit(127);
            _ = linux.close(master);
            const slave_rc = linux.open(slave_path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
            if (linux.errno(slave_rc) != .SUCCESS) linux.exit(127);
            const slave: i32 = @intCast(slave_rc);
            if (linux.errno(linux.ioctl(slave, tiocsctty, 0)) != .SUCCESS) linux.exit(127);
            if (linux.errno(linux.dup2(slave, 0)) != .SUCCESS or
                linux.errno(linux.dup2(slave, 1)) != .SUCCESS or
                linux.errno(linux.dup2(slave, 2)) != .SUCCESS)
            {
                linux.exit(127);
            }
            if (slave > 2) _ = linux.close(slave);
            if (cwd_z) |path| {
                if (linux.errno(linux.chdir(path.ptr)) != .SUCCESS) linux.exit(126);
            }
            _ = linux.execve(executable.ptr, argv_ptrs.ptr, env_ptrs.ptr);
            linux.exit(127);
        }

        return .{ .master_fd = master, .child_pid = pid, .cols = opts.cols, .rows = opts.rows };
    }

    /// Non-blocking read; EAGAIN is reported as zero and slave closure as null.
    pub fn readNonBlocking(self: *PtySession, buf: []u8) Error!?usize {
        if (self.closed) return null;
        if (buf.len == 0) return 0;
        while (true) {
            const rc = linux.read(self.master_fd, buf.ptr, buf.len);
            const err = linux.errno(rc);
            if (err == .SUCCESS) {
                if (rc == 0) return null;
                return rc;
            }
            if (err == .INTR) continue;
            if (err == .AGAIN) return 0;
            if (err == .IO) return null;
            return Error.ReadFailed;
        }
    }

    /// Writes all bytes, waiting for writable readiness when the master is full.
    pub fn writeAll(self: *PtySession, bytes: []const u8) Error!void {
        if (self.closed) return Error.WriteFailed;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const rc = linux.write(self.master_fd, bytes.ptr + offset, bytes.len - offset);
            const err = linux.errno(rc);
            if (err == .SUCCESS) {
                if (rc == 0) return Error.WriteFailed;
                offset += rc;
                continue;
            }
            if (err == .INTR) continue;
            if (err == .AGAIN) {
                var pfd = linux.pollfd{ .fd = self.master_fd, .events = linux.POLL.OUT, .revents = 0 };
                while (true) {
                    const poll_rc = linux.poll(@ptrCast(&pfd), 1, -1);
                    const poll_err = linux.errno(poll_rc);
                    if (poll_err == .INTR) continue;
                    if (poll_err != .SUCCESS) return Error.WriteFailed;
                    break;
                }
                continue;
            }
            return Error.WriteFailed;
        }
    }

    pub fn resize(self: *PtySession, cols: u16, rows: u16) Error!void {
        if (self.closed) return Error.SetWinsizeFailed;
        var winsize = Winsize{ .ws_row = rows, .ws_col = cols };
        if (linux.errno(linux.ioctl(self.master_fd, tiocswinsz, @intFromPtr(&winsize))) != .SUCCESS) return Error.SetWinsizeFailed;
        self.cols = cols;
        self.rows = rows;
        _ = linux.kill(-self.child_pid, .WINCH);
    }

    pub const Terminal = struct {
        /// Process group in the foreground.
        pgrp: i32,
        /// Kernel line editing with echo: nobody is reading single keys.
        line_mode: bool,
    };

    /// State of the slave side, as seen through the master.
    pub fn terminal(self: *const PtySession) ?Terminal {
        if (self.closed) return null;
        var pgrp: linux.pid_t = 0;
        if (linux.errno(linux.tcgetpgrp(self.master_fd, &pgrp)) != .SUCCESS) return null;
        var tio: linux.termios = undefined;
        if (linux.errno(linux.tcgetattr(self.master_fd, &tio)) != .SUCCESS) return null;
        return .{ .pgrp = pgrp, .line_mode = tio.lflag.ICANON and tio.lflag.ECHO };
    }

    pub fn pollExit(self: *PtySession) ?ExitStatus {
        if (self.closed or self.child_pid <= 0) return null;
        var status: u32 = 0;
        while (true) {
            const rc = linux.waitpid(self.child_pid, &status, linux.W.NOHANG);
            const err = linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS or rc == 0) return null;
            if (linux.W.IFEXITED(status)) return .{ .exited = true, .code = linux.W.EXITSTATUS(status) };
            return .{ .exited = false, .code = 128 + @as(u8, @intCast(status & 0x7f)) };
        }
    }

    pub fn close(self: *PtySession) void {
        if (self.closed) return;
        self.closed = true;
        _ = linux.close(self.master_fd);
        if (self.child_pid <= 0) return;

        var status: u32 = 0;
        const first = linux.waitpid(self.child_pid, &status, linux.W.NOHANG);
        if (linux.errno(first) == .SUCCESS and first == 0) {
            _ = linux.kill(-self.child_pid, .HUP);
            var timer = linux.pollfd{ .fd = -1, .events = 0, .revents = 0 };
            _ = linux.poll(@ptrCast(&timer), 0, 100);
            const after_hup = linux.waitpid(self.child_pid, &status, linux.W.NOHANG);
            if (linux.errno(after_hup) == .SUCCESS and after_hup == 0) _ = linux.kill(-self.child_pid, .KILL);
        }
        while (true) {
            const rc = linux.waitpid(self.child_pid, &status, 0);
            const err = linux.errno(rc);
            if (err == .INTR) continue;
            break;
        }
        self.child_pid = 0;
    }
};

pub const EpollEvent = struct {
    pane_id: u32,
    readable: bool,
    hangup: bool,
};

pub const EpollMux = struct {
    epfd: i32,

    pub fn init() Error!EpollMux {
        const rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return Error.EpollFailed;
        return .{ .epfd = @intCast(rc) };
    }

    pub fn deinit(self: *EpollMux) void {
        _ = linux.close(self.epfd);
        self.epfd = -1;
    }

    pub fn add(self: *EpollMux, fd: i32, pane_id: u32) Error!void {
        var event = linux.epoll_event{ .events = linux.EPOLL.IN | linux.EPOLL.PRI | linux.EPOLL.RDHUP, .data = .{ .u64 = pane_id } };
        if (linux.errno(linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_ADD, fd, &event)) != .SUCCESS) return Error.EpollFailed;
    }

    pub fn remove(self: *EpollMux, fd: i32) void {
        _ = linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_DEL, fd, null);
    }

    /// Waits for up to timeout_ms milliseconds; -1 waits indefinitely.
    pub fn wait(self: *EpollMux, out: []EpollEvent, timeout_ms: i32) Error!usize {
        if (out.len == 0) return 0;
        var events: [64]linux.epoll_event = undefined;
        const count: u32 = @intCast(@min(out.len, events.len));
        while (true) {
            const rc = linux.epoll_wait(self.epfd, &events, count, timeout_ms);
            const err = linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return Error.EpollFailed;
            const n: usize = @intCast(rc);
            for (events[0..n], 0..) |event, i| {
                out[i] = .{
                    .pane_id = @truncate(event.data.u64),
                    .readable = (event.events & (linux.EPOLL.IN | linux.EPOLL.PRI)) != 0,
                    .hangup = (event.events & (linux.EPOLL.HUP | linux.EPOLL.ERR | linux.EPOLL.RDHUP)) != 0,
                };
            }
            return n;
        }
    }
};

fn loadEnvironment(allocator: std.mem.Allocator) Error![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    const open_rc = linux.open("/proc/self/environ", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(open_rc) != .SUCCESS) return list.toOwnedSlice(allocator) catch Error.OutOfMemory;
    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);
    var raw: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &buf, buf.len);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS or rc == 0) break;
        raw.appendSlice(allocator, buf[0..rc]) catch return Error.OutOfMemory;
    }
    var start: usize = 0;
    while (start < raw.items.len) {
        const end = std.mem.indexOfScalarPos(u8, raw.items, start, 0) orelse raw.items.len;
        if (end > start) list.append(allocator, allocator.dupe(u8, raw.items[start..end]) catch return Error.OutOfMemory) catch return Error.OutOfMemory;
        start = end + 1;
    }
    return list.toOwnedSlice(allocator) catch Error.OutOfMemory;
}

fn envKey(entry: []const u8) []const u8 {
    return entry[0 .. std.mem.indexOfScalar(u8, entry, '=') orelse entry.len];
}

fn setEnvironment(allocator: std.mem.Allocator, entries: *std.ArrayList([]const u8), entry: []const u8) !void {
    const key = envKey(entry);
    for (entries.items) |*current| {
        if (std.mem.eql(u8, envKey(current.*), key)) {
            current.* = try allocator.dupe(u8, entry);
            return;
        }
    }
    try entries.append(allocator, try allocator.dupe(u8, entry));
}

fn findEnvironment(entries: []const []const u8, key: []const u8) ?[]const u8 {
    for (entries) |entry| {
        if (std.mem.eql(u8, envKey(entry), key) and entry.len > key.len) return entry[key.len + 1 ..];
    }
    return null;
}

fn resolveExecutable(allocator: std.mem.Allocator, path_env: []const u8, name: []const u8) ![:0]u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return allocator.dupeZ(u8, name);
    var paths = std.mem.splitScalar(u8, path_env, ':');
    while (paths.next()) |directory| {
        const dir = if (directory.len == 0) "." else directory;
        const candidate = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir, name }, 0);
        if (linux.errno(linux.access(candidate.ptr, linux.X_OK)) == .SUCCESS) return candidate;
    }
    return allocator.dupeZ(u8, name);
}

test "PTY spawn reports initial size and output through epoll" {
    var session = try PtySession.spawn(std.testing.allocator, .{ .argv = &.{ "/bin/sh", "-c", "stty size; echo hello-pty" }, .cols = 90, .rows = 30 });
    defer session.close();
    var mux = try EpollMux.init();
    defer mux.deinit();
    try mux.add(session.master_fd, 7);

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    var buffer: [256]u8 = undefined;
    var exit_status: ?ExitStatus = null;
    var eof = false;
    for (0..100) |_| {
        var events: [4]EpollEvent = undefined;
        const count = try mux.wait(&events, 50);
        for (events[0..count]) |event| {
            try std.testing.expectEqual(@as(u32, 7), event.pane_id);
            if (try session.readNonBlocking(&buffer)) |n| {
                if (n > 0) try output.appendSlice(std.testing.allocator, buffer[0..n]);
            } else {
                mux.remove(session.master_fd);
                eof = true;
            }
        }
        if (session.pollExit()) |status| exit_status = status;
        if (eof and exit_status != null) break;
    }
    try std.testing.expect(std.mem.indexOf(u8, output.items, "30 90") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.items, "hello-pty") != null);
    try std.testing.expect(exit_status != null);
    try std.testing.expect(exit_status.?.exited);
    try std.testing.expectEqual(@as(u8, 0), exit_status.?.code);
}

test "PTY writeAll sends input to cat" {
    var session = try PtySession.spawn(std.testing.allocator, .{ .argv = &.{"/bin/cat"} });
    try session.writeAll("ISyCo Git\n");
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    var buffer: [256]u8 = undefined;
    for (0..100) |_| {
        if (try session.readNonBlocking(&buffer)) |n| {
            if (n > 0) try output.appendSlice(std.testing.allocator, buffer[0..n]);
        }
        if (std.mem.indexOf(u8, output.items, "ISyCo Git") != null) break;
        var pfd = linux.pollfd{ .fd = session.master_fd, .events = linux.POLL.IN, .revents = 0 };
        _ = linux.poll(@ptrCast(&pfd), 1, 20);
    }
    try std.testing.expect(std.mem.indexOf(u8, output.items, "ISyCo Git") != null);
    session.close();
    try std.testing.expect(session.closed);
}

test "resize updates a live child's terminal size" {
    var session = try PtySession.spawn(std.testing.allocator, .{
        .argv = &.{ "/bin/sh", "-c", "trap 'stty size' WINCH; echo ready; while :; do sleep 0.05; done" },
    });
    defer session.close();
    var buffer: [256]u8 = undefined;
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);
    for (0..100) |_| {
        if (try session.readNonBlocking(&buffer)) |n| if (n > 0) {
            try output.appendSlice(std.testing.allocator, buffer[0..n]);
        };
        if (std.mem.indexOf(u8, output.items, "ready") != null) break;
        var pfd = linux.pollfd{ .fd = session.master_fd, .events = linux.POLL.IN, .revents = 0 };
        _ = linux.poll(@ptrCast(&pfd), 1, 20);
    }
    try std.testing.expect(std.mem.indexOf(u8, output.items, "ready") != null);
    try session.resize(111, 44);
    for (0..100) |_| {
        if (try session.readNonBlocking(&buffer)) |n| if (n > 0) {
            try output.appendSlice(std.testing.allocator, buffer[0..n]);
        };
        if (std.mem.indexOf(u8, output.items, "44 111") != null) break;
        var pfd = linux.pollfd{ .fd = session.master_fd, .events = linux.POLL.IN, .revents = 0 };
        _ = linux.poll(@ptrCast(&pfd), 1, 20);
    }
    try std.testing.expect(std.mem.indexOf(u8, output.items, "44 111") != null);
}

test "epoll multiplexes two PTY sessions" {
    var first = try PtySession.spawn(std.testing.allocator, .{ .argv = &.{ "/bin/sh", "-c", "echo first-pane" } });
    defer first.close();
    var second = try PtySession.spawn(std.testing.allocator, .{ .argv = &.{ "/bin/sh", "-c", "echo second-pane" } });
    defer second.close();
    var mux = try EpollMux.init();
    defer mux.deinit();
    try mux.add(first.master_fd, 11);
    try mux.add(second.master_fd, 22);
    var first_out: std.ArrayList(u8) = .empty;
    defer first_out.deinit(std.testing.allocator);
    var second_out: std.ArrayList(u8) = .empty;
    defer second_out.deinit(std.testing.allocator);
    var first_done = false;
    var second_done = false;
    var buf: [128]u8 = undefined;
    for (0..200) |_| {
        var events: [4]EpollEvent = undefined;
        const count = try mux.wait(&events, 50);
        for (events[0..count]) |event| {
            if (event.pane_id == 11) {
                if (try first.readNonBlocking(&buf)) |n| {
                    if (n > 0) try first_out.appendSlice(std.testing.allocator, buf[0..n]);
                } else {
                    mux.remove(first.master_fd);
                    first_done = true;
                }
            } else if (event.pane_id == 22) {
                if (try second.readNonBlocking(&buf)) |n| {
                    if (n > 0) try second_out.appendSlice(std.testing.allocator, buf[0..n]);
                } else {
                    mux.remove(second.master_fd);
                    second_done = true;
                }
            }
        }
        if (first_done and second_done) break;
    }
    try std.testing.expect(std.mem.indexOf(u8, first_out.items, "first-pane") != null);
    try std.testing.expect(std.mem.indexOf(u8, second_out.items, "second-pane") != null);
}
