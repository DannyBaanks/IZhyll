//! What claude-dash and agy-dash know about their sessions: the title the user gave,
//! how full the context is, and which ones are hibernated. Only reads: the console runs
//! `<dash> status --json` in the background, outside the panes.

const std = @import("std");
const Capture = @import("../capture.zig").Capture;

const busy_period_ms = 15_000;
const quiet_period_ms = 60_000;
const timeout_ms = 10_000;
/// A new agent takes a moment to register its session.
const first_look_ms = 2_000;

pub const Info = struct {
    session_id: []const u8 = "",
    state: []const u8 = "",
    title: []const u8 = "",
    cwd: []const u8 = "",
    pid: ?i32 = null,
    ctx_pct: ?f64 = null,

    pub fn isAsleep(self: *const Info) bool {
        return std.mem.eql(u8, self.state, "HIBERNATED");
    }

    /// Null when the dash only knows the id.
    pub fn name(self: *const Info) ?[]const u8 {
        const title = std.mem.trim(u8, self.title, " ");
        return if (title.len == 0 or std.mem.startsWith(u8, self.session_id, title)) null else title;
    }

    /// Null before the first answer, when nothing has been measured.
    pub fn contextPercent(self: *const Info) ?u8 {
        const pct = self.ctx_pct orelse return null;
        return if (pct > 0) @intFromFloat(@round(@min(pct, 100))) else null;
    }
};

pub const Reader = struct {
    program: [*:0]const u8,
    capture: Capture = .{},
    buf: [256 * 1024]u8 = undefined,
    started_ms: i64 = 0,
    next_ms: i64 = 0,
    was_busy: bool = false,
    missing: bool = false,
    /// Owns `sessions`.
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    sessions: []const Info = &.{},

    /// `busy` when one of its agents is open. True when `sessions` was replaced.
    pub fn poll(self: *Reader, now_ms: i64, busy: bool) bool {
        if (self.capture.isRunning()) {
            switch (self.capture.poll(&self.buf)) {
                .pending => if (now_ms - self.started_ms > timeout_ms) self.capture.stop(),
                .done => |code| {
                    if (code == 127) self.missing = true;
                    if (code == 0) return self.load(self.buf[0..self.capture.len]);
                },
            }
            return false;
        }
        if (busy and !self.was_busy) self.next_ms = now_ms + first_look_ms;
        self.was_busy = busy;
        if (self.missing or now_ms < self.next_ms) return false;
        self.started_ms = now_ms;
        self.next_ms = now_ms + @as(i64, if (busy) busy_period_ms else quiet_period_ms);
        self.capture.start(&[_:null]?[*:0]const u8{ "/usr/bin/env", self.program, "status", "--json" }) catch {};
        return false;
    }

    /// Keeps the last good answer when this one cannot be read.
    fn load(self: *Reader, json: []const u8) bool {
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        const answer = std.json.parseFromSliceLeaky(struct { sessions: []const Info }, arena.allocator(), json, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch {
            arena.deinit();
            return false;
        };
        self.arena.deinit();
        self.arena = arena;
        self.sessions = answer.sessions;
        return true;
    }

    pub fn byPid(self: *const Reader, pid: i32) ?*const Info {
        if (pid <= 0) return null;
        for (self.sessions) |*info| if (info.pid == pid) return info;
        return null;
    }

    pub fn deinit(self: *Reader) void {
        self.capture.stop();
        self.arena.deinit();
    }
};

test "answers are matched by process and a broken one keeps the last" {
    const state = struct {
        var reader: Reader = .{ .program = "claude-dash" };
    };
    const reader = &state.reader;
    defer reader.deinit();
    try std.testing.expect(reader.load(
        \\{"sessions":[
        \\ {"session_id":"d0472c0e-23","state":"BUSY","title":"Pulir la barra","cwd":"/p","pid":41,"ctx_pct":16.3,"ram_mb":1.5},
        \\ {"session_id":"aaaa1111-23","state":"IDLE","title":"aaaa1111","cwd":"/p","pid":42,"ctx_pct":0},
        \\ {"session_id":"b","state":"HIBERNATED","title":"Zurl","cwd":"/z","pid":null}
        \\],"ksm":{"run":1}}
    ));
    try std.testing.expectEqualStrings("Pulir la barra", reader.byPid(41).?.name().?);
    try std.testing.expectEqual(@as(?u8, 16), reader.byPid(41).?.contextPercent());
    try std.testing.expectEqual(@as(?[]const u8, null), reader.byPid(42).?.name());
    try std.testing.expectEqual(@as(?u8, null), reader.byPid(42).?.contextPercent());
    try std.testing.expectEqual(@as(?*const Info, null), reader.byPid(0));
    try std.testing.expect(reader.sessions[2].isAsleep());
    for ([_][]const u8{ "", "[]", "{\"sessions\":[{\"pid\":\"x\"}]}" }) |bad| try std.testing.expect(!reader.load(bad));
    try std.testing.expectEqual(@as(usize, 3), reader.sessions.len);
}
