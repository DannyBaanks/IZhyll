//! Integrated M2 console session runtime: binds Mux (workspaces + binary splits),
//! EpollMux + PtySession (Linux PTYs), Emulator (VT/xterm grid), and PaneTelemetry
//! (live receipts, trash count, RSS, activity state).

const std = @import("std");
const linux = std.os.linux;
const contracts = @import("contracts.zig");
const emulator = @import("emulator.zig");
const pty = @import("pty.zig");
const mux_mod = @import("mux.zig");
const watcher = @import("agent_watcher.zig");
const proc_tree = @import("proc_tree.zig");

pub const Error = error{
    PaneNotFound,
    OutOfMemory,
} || pty.Error || mux_mod.Error;

/// Output drained per pane in one `pump`; the rest stays queued (epoll is
/// level-triggered) so a flooding pane cannot starve input and rendering.
pub const max_pump_bytes_per_pane: usize = 256 * 1024;

pub const PaneRuntime = struct {
    id: u32,
    pty_session: pty.PtySession,
    emu: emulator.Emulator,
    telemetry: watcher.PaneTelemetry,
    eof: bool = false,
    /// Started with `-c`: the pane runs a program and never shows a prompt.
    runs_command: bool = false,

    fn foreground(self: *const PaneRuntime) watcher.Foreground {
        const term = self.pty_session.terminal() orelse return .prompt;
        if (term.line_mode) return .command;
        const shell = self.pty_session.child_pid;
        if (self.runs_command or term.pgrp != shell or watcher.hasChildInOwnGroup(shell)) return .interactive;
        return .prompt;
    }

    pub fn deinit(self: *PaneRuntime, allocator: std.mem.Allocator) void {
        self.pty_session.close();
        self.emu.deinit();
        self.telemetry.deinit(allocator);
    }
};

/// Builds the exact `izhyll` CLI argv corresponding to a pane's security profile.
/// Caller frees the returned slice (strings inside are borrowed from inputs/literals).
pub fn buildIzhyllArgv(
    allocator: std.mem.Allocator,
    izhyll_bin: []const u8,
    security: contracts.PaneSecurityProfile,
    command: ?[]const u8,
) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(allocator);

    try argv.append(allocator, izhyll_bin);
    switch (security.mode) {
        .readonly => try argv.append(allocator, "--readonly"),
        .workspace_safe => {
            try argv.append(allocator, "--workspace");
            try argv.append(allocator, security.workspace_root);
        },
        .workspace_dev => {
            try argv.append(allocator, "--workspace-dev");
            try argv.append(allocator, security.workspace_root);
        },
        // izhyll always protects; what runs without it is not started through here.
        .unprotected => try argv.append(allocator, "--readonly"),
    }
    if (security.safe_delete and security.mode == .workspace_dev) {
        try argv.append(allocator, "--safe-delete");
    }
    if (security.receipts_path) |rpath| {
        if (rpath.len > 0) {
            try argv.append(allocator, "--receipts");
            try argv.append(allocator, rpath);
        }
    }
    if (command) |cmd| {
        try argv.append(allocator, "-c");
        try argv.append(allocator, cmd);
    }
    return argv.toOwnedSlice(allocator);
}

pub const SessionManager = struct {
    allocator: std.mem.Allocator,
    mux: mux_mod.Mux,
    epoll: pty.EpollMux,
    panes: std.ArrayList(PaneRuntime) = .empty,
    scrollback_lines: u32,
    /// Silence after which an interactive program counts as waiting.
    quiet_after_ms: i64 = 1500,
    /// Time of the last `pump`, for events that arrive between pumps.
    clock_ms: i64 = 0,
    /// Set when a pane changes activity without printing; the UI clears it.
    activity_changed: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        initial_name: []const u8,
        initial_security: contracts.PaneSecurityProfile,
        spawn_opts: pty.SpawnOptions,
        scrollback_lines: u32,
    ) !SessionManager {
        var mux = try mux_mod.Mux.init(allocator, initial_name, initial_security);
        errdefer mux.deinit();
        var epoll = try pty.EpollMux.init();
        errdefer epoll.deinit();

        var mgr = SessionManager{
            .allocator = allocator,
            .mux = mux,
            .epoll = epoll,
            .scrollback_lines = scrollback_lines,
        };
        errdefer mgr.deinit();

        try mgr.attachPane(mux.activePaneId(), spawn_opts);
        return mgr;
    }

    pub fn deinit(self: *SessionManager) void {
        for (self.panes.items) |*pane| {
            self.epoll.remove(pane.pty_session.master_fd);
            pane.deinit(self.allocator);
        }
        self.panes.deinit(self.allocator);
        self.epoll.deinit();
        self.mux.deinit();
        self.* = undefined;
    }

    fn attachPane(self: *SessionManager, pane_id: u32, spawn_opts: pty.SpawnOptions) !void {
        var session = try pty.PtySession.spawn(self.allocator, spawn_opts);
        errdefer session.close();

        var emu = try emulator.Emulator.init(
            self.allocator,
            spawn_opts.cols,
            spawn_opts.rows,
            self.scrollback_lines,
        );
        errdefer emu.deinit();

        try self.epoll.add(session.master_fd, pane_id);
        errdefer self.epoll.remove(session.master_fd);

        try self.panes.append(self.allocator, .{
            .id = pane_id,
            .pty_session = session,
            .emu = emu,
            .telemetry = watcher.PaneTelemetry.init(pane_id, session.child_pid),
            .runs_command = for (spawn_opts.argv) |arg| {
                if (std.mem.eql(u8, arg, "-c")) break true;
            } else false,
        });
    }

    pub fn spawnSplit(
        self: *SessionManager,
        axis: mux_mod.SplitAxis,
        ratio: f32,
        security: contracts.PaneSecurityProfile,
        spawn_opts: pty.SpawnOptions,
    ) !u32 {
        const pane_id = try self.mux.splitFocused(axis, ratio, security);
        errdefer _ = self.mux.closePane(pane_id) catch {};
        try self.attachPane(pane_id, spawn_opts);
        return pane_id;
    }

    pub fn spawnWorkspace(
        self: *SessionManager,
        name: []const u8,
        security: contracts.PaneSecurityProfile,
        spawn_opts: pty.SpawnOptions,
    ) !struct { workspace_id: u32, pane_id: u32 } {
        const ids = try self.mux.createWorkspace(name, security);
        errdefer self.mux.closeWorkspace(ids.workspace_id) catch {};
        try self.attachPane(ids.pane_id, spawn_opts);
        return .{ .workspace_id = ids.workspace_id, .pane_id = ids.pane_id };
    }

    /// Replaces the shell of a pane, since what a running one may touch cannot be widened.
    /// The pane keeps its place, its screen and its history.
    pub fn restartPane(self: *SessionManager, pane_id: u32, security: contracts.PaneSecurityProfile, spawn_opts: pty.SpawnOptions) !void {
        const pane = self.paneById(pane_id) orelse return error.PaneNotFound;
        var fresh = try pty.PtySession.spawn(self.allocator, spawn_opts);
        errdefer fresh.close();
        try self.epoll.add(fresh.master_fd, pane_id);
        errdefer self.epoll.remove(fresh.master_fd);
        try self.mux.setPaneSecurity(pane_id, security);

        self.epoll.remove(pane.pty_session.master_fd);
        pane.pty_session.close();
        pane.pty_session = fresh;
        pane.eof = false;
        pane.runs_command = false;
        pane.telemetry.restarted(fresh.child_pid);
        if (self.mux.paneMeta(pane_id)) |meta| {
            meta.alive = true;
            meta.exit_code = null;
        }
        pane.emu.grid.view_offset = 0;
        // The new shell greets where the old prompt was.
        pane.emu.feed("\x1b[0m\r\x1b[J");
    }

    pub fn paneById(self: *SessionManager, pane_id: u32) ?*PaneRuntime {
        for (self.panes.items) |*pane| {
            if (pane.id == pane_id) return pane;
        }
        return null;
    }

    pub fn sendInput(self: *SessionManager, pane_id: u32, bytes: []const u8) !void {
        const pane = self.paneById(pane_id) orelse return error.PaneNotFound;
        pane.telemetry.noteInput(self.clock_ms);
        try pane.pty_session.writeAll(bytes);
    }

    /// Recomputes pane layout in cell coordinates and propagates size changes
    /// (`TIOCSWINSZ` + `SIGWINCH` + grid reflow) to every visible pane.
    pub fn syncLayoutSizes(self: *SessionManager, viewport_cells: mux_mod.Rect, gap_cells: u16) !void {
        const layouts = try self.mux.computeLayout(viewport_cells, gap_cells, self.allocator);
        defer self.allocator.free(layouts);

        for (layouts) |layout| {
            const pane = self.paneById(layout.pane_id) orelse continue;
            const cols: u16 = @max(@as(u16, 2), layout.rect.w);
            const rows: u16 = @max(@as(u16, 1), layout.rect.h);
            if (pane.emu.grid.cols != cols or pane.emu.grid.rows != rows) {
                try pane.emu.resize(cols, rows);
                if (!pane.eof and !pane.pty_session.closed) {
                    pane.pty_session.resize(cols, rows) catch {};
                }
            }
        }
    }

    /// Drains ready PTY output via epoll, feeds the VT emulator, returns any
    /// emulator queries (DSR/DA1) back to the PTY, and updates telemetry.
    pub fn pump(self: *SessionManager, timeout_ms: i32, now_ms: i64) !usize {
        self.clock_ms = now_ms;
        var events: [32]pty.EpollEvent = undefined;
        const ready = try self.epoll.wait(&events, timeout_ms);
        var total_bytes: usize = 0;
        var read_buf: [8192]u8 = undefined;

        for (events[0..ready]) |ev| {
            const pane = self.paneById(ev.pane_id) orelse continue;
            if (pane.eof) continue;
            var pane_bytes: usize = 0;
            while (pane_bytes < max_pump_bytes_per_pane) {
                const got = pane.pty_session.readNonBlocking(&read_buf) catch {
                    self.epoll.remove(pane.pty_session.master_fd);
                    pane.eof = true;
                    break;
                };
                if (got) |n| {
                    if (n == 0) break;
                    total_bytes += n;
                    pane_bytes += n;
                    pane.emu.feed(read_buf[0..n]);
                    pane.telemetry.noteOutput(now_ms);
                    const replies = try pane.emu.drainReplies(self.allocator);
                    defer self.allocator.free(replies);
                    if (replies.len > 0) {
                        pane.pty_session.writeAll(replies) catch {};
                    }
                    if (pane.emu.title.len > 0) {
                        if (self.mux.paneMeta(pane.id)) |meta| {
                            if (!std.mem.eql(u8, meta.title, pane.emu.title)) {
                                self.mux.setPaneTitle(pane.id, pane.emu.title) catch {};
                            }
                        }
                    }
                } else {
                    self.epoll.remove(pane.pty_session.master_fd);
                    pane.eof = true;
                    break;
                }
            }
        }

        try self.refreshTelemetry(now_ms);
        return total_bytes;
    }

    /// Polls child exit status, receipts, trash counts, RSS, and idle state.
    pub fn refreshTelemetry(self: *SessionManager, now_ms: i64) !void {
        for (self.panes.items) |*pane| {
            if (pane.telemetry.exit_code == null) {
                if (pane.pty_session.pollExit()) |st| {
                    pane.telemetry.markExited(st.code);
                    if (self.mux.paneMeta(pane.id)) |meta| {
                        meta.alive = false;
                        meta.exit_code = st.code;
                    }
                } else if (pane.telemetry.sampleProcesses(now_ms)) {
                    self.activity_changed = true;
                }
            }

            if (self.mux.paneMeta(pane.id)) |meta| {
                if (meta.security.receipts_path) |rpath| {
                    if (rpath.len > 0) {
                        const prev_denied = pane.telemetry.denied_count;
                        _ = watcher.tailReceipts(self.allocator, &pane.telemetry, rpath) catch 0;
                        if (pane.telemetry.denied_count > prev_denied) {
                            meta.unread_alert = true;
                        }
                    }
                }
                if (meta.security.workspace_root.len > 0 and !std.mem.eql(u8, meta.security.workspace_root, ".")) {
                    pane.telemetry.trash_count = watcher.countTrashItems(self.allocator, meta.security.workspace_root) catch 0;
                }
            }
            const before = pane.telemetry.activity;
            const turn_before = pane.telemetry.turn;
            pane.telemetry.tickActivity(now_ms, self.quiet_after_ms, pane.foreground());
            if (pane.telemetry.activity != before or pane.telemetry.turn != turn_before) self.activity_changed = true;
        }
    }

    pub fn closePane(self: *SessionManager, pane_id: u32) !bool {
        for (self.panes.items, 0..) |*pane, idx| {
            if (pane.id == pane_id) {
                self.epoll.remove(pane.pty_session.master_fd);
                pane.deinit(self.allocator);
                _ = self.panes.orderedRemove(idx);
                break;
            }
        }
        return self.mux.closePane(pane_id);
    }
};

fn mkdirSimple(allocator: std.mem.Allocator, path: []const u8) !void {
    const z = try allocator.dupeZ(u8, path);
    defer allocator.free(z);
    const rc = linux.mkdir(z.ptr, 0o700);
    const err = linux.errno(rc);
    if (err != .SUCCESS and err != .EXIST) return error.MkdirFailed;
}

fn writeSimpleFile(allocator: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    const z = try allocator.dupeZ(u8, path);
    defer allocator.free(z);
    const rc = linux.open(z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var off: usize = 0;
    while (off < data.len) {
        const w = linux.write(fd, data[off..].ptr, data.len - off);
        if (linux.errno(w) != .SUCCESS or w == 0) return error.WriteFailed;
        off += w;
    }
}

fn pathExists(allocator: std.mem.Allocator, path: []const u8) bool {
    const z = allocator.dupeZ(u8, path) catch return false;
    defer allocator.free(z);
    return linux.errno(linux.access(z.ptr, linux.F_OK)) == .SUCCESS;
}

fn removeTreeBestEffort(allocator: std.mem.Allocator, path: []const u8) void {
    const z = allocator.dupeZ(u8, path) catch return;
    defer allocator.free(z);
    if (linux.errno(linux.unlink(z.ptr)) == .SUCCESS) return;
    const rc = linux.open(z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: i32 = @intCast(rc);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var pos: usize = 0;
        while (pos < n) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(&buf[pos]);
            const name_ptr: [*:0]const u8 = @ptrCast(&buf[pos + @offsetOf(linux.dirent64, "name")]);
            const name = std.mem.span(name_ptr);
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) {
                if (std.fmt.allocPrint(allocator, "{s}/{s}", .{ path, name })) |child| {
                    defer allocator.free(child);
                    removeTreeBestEffort(allocator, child);
                } else |_| {}
            }
            pos += ent.reclen;
        }
    }
    _ = linux.close(fd);
    _ = linux.rmdir(z.ptr);
}

test "buildIzhyllArgv maps security profiles cleanly" {
    const alloc = std.testing.allocator;
    const ro = try buildIzhyllArgv(alloc, "/usr/bin/izhyll", .{ .mode = .readonly }, "echo hi");
    defer alloc.free(ro);
    try std.testing.expectEqual(@as(usize, 4), ro.len);
    try std.testing.expectEqualStrings("--readonly", ro[1]);
    try std.testing.expectEqualStrings("-c", ro[2]);

    const dev = try buildIzhyllArgv(alloc, "/usr/bin/izhyll", .{
        .mode = .workspace_dev,
        .workspace_root = "/tmp/ws",
        .safe_delete = true,
        .receipts_path = "/tmp/r.jsonl",
    }, null);
    defer alloc.free(dev);
    try std.testing.expectEqual(@as(usize, 6), dev.len);
    try std.testing.expectEqualStrings("--workspace-dev", dev[1]);
    try std.testing.expectEqualStrings("/tmp/ws", dev[2]);
    try std.testing.expectEqualStrings("--safe-delete", dev[3]);
    try std.testing.expectEqualStrings("--receipts", dev[4]);
    try std.testing.expectEqualStrings("/tmp/r.jsonl", dev[5]);
}

test "SessionManager multiplexes two live panes, propagates SIGWINCH, and syncs OSC title" {
    const alloc = std.testing.allocator;
    var mgr = try SessionManager.init(
        alloc,
        "Main",
        .{ .mode = .readonly },
        .{
            .argv = &.{ "/bin/sh", "-c", "printf '\\033]2;AgentOne\\007'; trap 'stty size' WINCH; echo PANE1_READY; while :; do sleep 0.05; done" },
            .cols = 80,
            .rows = 24,
        },
        200,
    );
    defer mgr.deinit();

    const p2 = try mgr.spawnSplit(
        .vertical,
        0.5,
        .{ .mode = .workspace_dev, .workspace_root = "." },
        .{
            .argv = &.{ "/bin/sh", "-c", "printf '\\033]2;AgentTwo\\007'; echo PANE2_HELLO" },
            .cols = 80,
            .rows = 24,
        },
    );

    var now_ms: i64 = 1000;
    var ready = false;
    for (0..100) |_| {
        _ = try mgr.pump(30, now_ms);
        now_ms += 30;
        const vp1 = try mgr.paneById(1).?.emu.dumpViewportUtf8(alloc);
        defer alloc.free(vp1);
        const vp2 = try mgr.paneById(p2).?.emu.dumpViewportUtf8(alloc);
        defer alloc.free(vp2);
        if (std.mem.indexOf(u8, vp1, "PANE1_READY") != null and
            std.mem.indexOf(u8, vp2, "PANE2_HELLO") != null)
        {
            ready = true;
            break;
        }
    }
    try std.testing.expect(ready);
    try std.testing.expectEqualStrings("AgentOne", mgr.mux.paneMeta(1).?.title);
    try std.testing.expectEqualStrings("AgentTwo", mgr.mux.paneMeta(p2).?.title);

    // Resize viewport -> splits 120 cols with gap 2 into 59 + 59 cols, 30 rows
    try mgr.syncLayoutSizes(.{ .x = 0, .y = 0, .w = 120, .h = 30 }, 2);
    var resized_seen = false;
    for (0..100) |_| {
        _ = try mgr.pump(30, now_ms);
        now_ms += 30;
        const vp1 = try mgr.paneById(1).?.emu.dumpViewportUtf8(alloc);
        defer alloc.free(vp1);
        if (std.mem.indexOf(u8, vp1, "30 59") != null) {
            resized_seen = true;
            break;
        }
    }
    try std.testing.expect(resized_seen);
}

test "SessionManager runs two real Landlock-isolated izhyll panes with live receipts and safe-trash" {
    const alloc = std.testing.allocator;
    const izhyll_bin = "zig-out/bin/izhyll";
    if (!pathExists(alloc, izhyll_bin)) return;

    var marker: u8 = 0;
    const base = try std.fmt.allocPrint(alloc, ".session-e2e-{d}-{x}", .{ linux.getpid(), @intFromPtr(&marker) });
    defer alloc.free(base);
    try mkdirSimple(alloc, base);
    defer removeTreeBestEffort(alloc, base);

    const cwd_buf = try alloc.alloc(u8, 4096);
    defer alloc.free(cwd_buf);
    const cwd_rc = linux.getcwd(cwd_buf.ptr, cwd_buf.len);
    if (linux.errno(cwd_rc) != .SUCCESS) return error.GetCwdFailed;
    const cwd = std.mem.sliceTo(cwd_buf, 0);

    const abs_bin = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ cwd, izhyll_bin });
    defer alloc.free(abs_bin);
    const ws1 = try std.fmt.allocPrint(alloc, "{s}/{s}/ro", .{ cwd, base });
    defer alloc.free(ws1);
    const ws2 = try std.fmt.allocPrint(alloc, "{s}/{s}/dev", .{ cwd, base });
    defer alloc.free(ws2);
    try mkdirSimple(alloc, ws1);
    try mkdirSimple(alloc, ws2);

    const victim1 = try std.fmt.allocPrint(alloc, "{s}/precious.txt", .{ws1});
    defer alloc.free(victim1);
    try writeSimpleFile(alloc, victim1, "must survive\n");

    const victim2 = try std.fmt.allocPrint(alloc, "{s}/trashme.txt", .{ws2});
    defer alloc.free(victim2);
    try writeSimpleFile(alloc, victim2, "trash me safely\n");

    const r1 = try std.fmt.allocPrint(alloc, "{s}/{s}/r1.jsonl", .{ cwd, base });
    defer alloc.free(r1);
    const r2 = try std.fmt.allocPrint(alloc, "{s}/{s}/r2.jsonl", .{ cwd, base });
    defer alloc.free(r2);

    const sec1 = contracts.PaneSecurityProfile{
        .mode = .readonly,
        .workspace_root = ws1,
        .receipts_path = r1,
    };
    const sec2 = contracts.PaneSecurityProfile{
        .mode = .workspace_dev,
        .workspace_root = ws2,
        .safe_delete = true,
        .receipts_path = r2,
    };

    const argv1 = try buildIzhyllArgv(alloc, abs_bin, sec1, "rm -rf precious.txt");
    defer alloc.free(argv1);
    const argv2 = try buildIzhyllArgv(alloc, abs_bin, sec2, "rm trashme.txt");
    defer alloc.free(argv2);

    var mgr = try SessionManager.init(alloc, "Swarm", sec1, .{
        .argv = argv1,
        .cwd = ws1,
        .cols = 80,
        .rows = 24,
    }, 200);
    defer mgr.deinit();

    const p2 = try mgr.spawnSplit(.vertical, 0.5, sec2, .{
        .argv = argv2,
        .cwd = ws2,
        .cols = 80,
        .rows = 24,
    });

    var now_ms: i64 = 1000;
    for (0..120) |_| {
        _ = try mgr.pump(25, now_ms);
        now_ms += 25;
        const done1 = mgr.paneById(1).?.eof and mgr.paneById(1).?.telemetry.exit_code != null;
        const done2 = mgr.paneById(p2).?.eof and mgr.paneById(p2).?.telemetry.exit_code != null;
        if (done1 and done2) break;
    }

    // Pane 1 (readonly): deletion denied, file untouched, receipt alert raised!
    try std.testing.expect(pathExists(alloc, victim1));
    try std.testing.expect(mgr.paneById(1).?.telemetry.denied_count >= 1);
    try std.testing.expect(mgr.mux.paneMeta(1).?.unread_alert);
    try std.testing.expect(mgr.paneById(1).?.telemetry.last_alert != null);

    // Pane 2 (workspace_dev + --safe-delete): file moved into .izhyll-trash, trash_count == 1!
    try std.testing.expect(!pathExists(alloc, victim2));
    try std.testing.expectEqual(@as(u32, 1), mgr.paneById(p2).?.telemetry.trash_count);
    try std.testing.expectEqual(@as(u64, 0), mgr.paneById(p2).?.telemetry.denied_count);
}

test "pump returns under continuous output" {
    const alloc = std.testing.allocator;
    var mgr = try SessionManager.init(alloc, "Flood", .{ .mode = .readonly }, .{ .argv = &.{"yes"}, .cols = 80, .rows = 24 }, 100);
    defer mgr.deinit();
    var total: usize = 0;
    for (0..20) |i| {
        const got = try mgr.pump(50, @intCast(i));
        try std.testing.expect(got <= max_pump_bytes_per_pane + 8192);
        total += got;
    }
    try std.testing.expect(total > 0);
}

fn expectActivity(mgr: *SessionManager, now_ms: *i64, want: watcher.AgentActivity) !void {
    for (0..200) |_| {
        _ = try mgr.pump(20, now_ms.*);
        now_ms.* += 20;
        if (mgr.panes.items[0].telemetry.activity == want) return;
    }
    try std.testing.expectEqual(want, mgr.panes.items[0].telemetry.activity);
}

test "activity follows what holds the terminal, not what gets printed" {
    // `bash -i` stands in for izhyll: readline prompt plus job control.
    var mgr = try SessionManager.init(std.testing.allocator, "Act", .{ .mode = .readonly }, .{
        .argv = &.{ "/bin/bash", "--norc", "--noprofile", "-i" },
        .cols = 80,
        .rows = 24,
    }, 100);
    defer mgr.deinit();
    mgr.quiet_after_ms = 200;
    var now_ms: i64 = 1000;
    try expectActivity(&mgr, &now_ms, .idle);

    try mgr.sendInput(1, "echo typing");
    for (0..15) |_| {
        _ = try mgr.pump(20, now_ms);
        now_ms += 20;
        try std.testing.expectEqual(watcher.AgentActivity.idle, mgr.panes.items[0].telemetry.activity);
    }
    try mgr.sendInput(1, "\x15sleep 30\n");
    mgr.activity_changed = false;
    try expectActivity(&mgr, &now_ms, .working);
    try std.testing.expect(mgr.activity_changed);
    try mgr.sendInput(1, "\x03");
    try expectActivity(&mgr, &now_ms, .idle);

    // Password-style prompt: line mode without echo is waiting for the user.
    try mgr.sendInput(1, "stty -echo; sleep 30\n");
    try expectActivity(&mgr, &now_ms, .waiting_input);
    try mgr.sendInput(1, "\x03");
    try expectActivity(&mgr, &now_ms, .idle);

    // izhyll runs foreground commands in its own process group, like `set +m`.
    // A background job (own group) does not count.
    try mgr.sendInput(1, "sleep 30 & set +m\n");
    for (0..20) |_| {
        _ = try mgr.pump(20, now_ms);
        now_ms += 20;
    }
    try expectActivity(&mgr, &now_ms, .idle);
    try mgr.sendInput(1, "stty -icanon -echo; sleep 30\n");
    try expectActivity(&mgr, &now_ms, .waiting_input);
}

test "a pane counts the memory of every process and names its agent" {
    const script = "(echo claude > /proc/$BASHPID/comm; sleep 30; :) & wait";
    var mgr = try SessionManager.init(std.testing.allocator, "Mem", .{ .mode = .readonly }, .{
        .argv = &.{ "/bin/bash", "-c", script },
        .cols = 80,
        .rows = 24,
    }, 100);
    defer mgr.deinit();
    const telemetry = &mgr.panes.items[0].telemetry;
    var now_ms: i64 = 1000;
    for (0..200) |_| {
        _ = try mgr.pump(20, now_ms);
        now_ms += watcher.memory_every_ms;
        if (telemetry.processes.provider == .claude) break;
    }
    try std.testing.expectEqual(proc_tree.Provider.claude, telemetry.processes.provider);
    const whole = telemetry.rss_kib;
    var children_only: u64 = 0;
    var buf: [4096]u8 = undefined;
    var path: [64]u8 = undefined;
    const kids = proc_tree.readFile(try std.fmt.bufPrintZ(&path, "/proc/{d}/task/{d}/children", .{ telemetry.pid, telemetry.pid }), &buf);
    var it = std.mem.tokenizeScalar(u8, kids, ' ');
    while (it.next()) |kid| children_only += proc_tree.sample(try std.fmt.parseInt(i32, kid, 10), true).memory_kib.?;
    try std.testing.expect(children_only > 0);
    try std.testing.expect(whole > children_only);
}

test "a restarted pane keeps its place and screen and gets a new shell" {
    const allocator = std.testing.allocator;
    var mgr = try SessionManager.init(allocator, "Main", .{}, .{ .argv = &.{ "/bin/sh", "-c", "printf 'before\\nold prompt'; exec cat" }, .cols = 40, .rows = 6 }, 100);
    defer mgr.deinit();
    var now_ms: i64 = 0;
    while (now_ms < 200) : (now_ms += 1) {
        _ = try mgr.pump(10, now_ms);
        const seen = try mgr.panes.items[0].emu.dumpViewportUtf8(allocator);
        defer allocator.free(seen);
        if (std.mem.indexOf(u8, seen, "old prompt") != null) break;
    }
    const id = mgr.mux.activePaneId();
    const old_pid = mgr.paneById(id).?.telemetry.pid;
    try mgr.restartPane(id, .{ .mode = .workspace_dev, .workspace_root = "/tmp" }, .{ .argv = &.{ "/bin/sh", "-c", "echo after; exec cat" }, .cols = 40, .rows = 6 });
    try std.testing.expect(mgr.paneById(id).?.telemetry.pid != old_pid);
    try std.testing.expectEqualStrings("/tmp", mgr.mux.paneMeta(id).?.security.workspace_root);
    while (now_ms < 400) : (now_ms += 1) {
        _ = try mgr.pump(10, now_ms);
        const seen = try mgr.panes.items[0].emu.dumpViewportUtf8(allocator);
        defer allocator.free(seen);
        if (std.mem.indexOf(u8, seen, "after") == null) continue;
        try std.testing.expect(std.mem.indexOf(u8, seen, "before") != null);
        try std.testing.expect(std.mem.indexOf(u8, seen, "old prompt") == null);
        return;
    }
    return error.NewShellNeverSpoke;
}

test "izhyll is never started without protection" {
    const argv = try buildIzhyllArgv(std.testing.allocator, "izhyll", .{ .mode = .unprotected, .safe_delete = true }, null);
    defer std.testing.allocator.free(argv);
    try std.testing.expectEqual(@as(usize, 2), argv.len);
    try std.testing.expectEqualStrings("--readonly", argv[1]);
}
