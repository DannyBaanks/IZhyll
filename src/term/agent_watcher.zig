const std = @import("std");
const contracts = @import("contracts.zig");
const proc_tree = @import("proc_tree.zig");
const linux = std.os.linux;

pub const AgentActivity = enum {
    idle,
    working,
    waiting_input,
    policy_denied,
    exited,
};

/// Who owns the pane's terminal right now.
pub const Foreground = enum {
    /// The shell is waiting at its prompt.
    prompt,
    /// A command runs with the terminal in line mode (build, sleep, loop).
    command,
    /// A program reads keys itself (agent, editor, password prompt): it works
    /// while it prints and waits for the user when it goes quiet.
    interactive,
};

pub const Provider = proc_tree.Provider;
pub const Turn = enum { idle, working, waiting };

/// Reading the process tree is too slow for every pump, and its memory slower still.
pub const sample_every_ms: i64 = 1000;
pub const memory_every_ms: i64 = 5000;

/// Output this soon after a key press is taken as its echo.
const echo_window_ms: i64 = 150;

pub const Alert = struct {
    seq: u64,
    timestamp_ms: i64,
    reason: []u8,
    argv_preview: []u8,
    cwd: []u8,

    pub fn deinit(self: *Alert, allocator: std.mem.Allocator) void {
        allocator.free(self.reason);
        allocator.free(self.argv_preview);
        allocator.free(self.cwd);
        self.* = undefined;
    }
};

pub const PaneTelemetry = struct {
    pane_id: u32,
    pid: i32,
    activity: AgentActivity = .idle,
    /// Whose turn it is. Unlike `activity`, a denial does not hide it.
    turn: Turn = .idle,
    /// When the current turn began.
    turn_since_ms: i64 = 0,
    /// The processes running in the pane, refreshed every `sample_every_ms`.
    processes: proc_tree.Sample = .{},
    last_sample_ms: ?i64 = null,
    last_memory_ms: ?i64 = null,
    rss_kib: u64 = 0,
    total_receipts: u64 = 0,
    denied_count: u64 = 0,
    last_receipt_hash: [64]u8 = .{'0'} ** 64,
    last_alert: ?Alert = null,
    trash_count: u32 = 0,
    last_output_ms: i64 = 0,
    last_input_ms: ?i64 = null,
    receipt_offset: u64 = 0,
    exit_code: ?u8 = null,

    pub fn init(pane_id: u32, pid: i32) PaneTelemetry {
        return .{ .pane_id = pane_id, .pid = pid };
    }

    pub fn deinit(self: *PaneTelemetry, allocator: std.mem.Allocator) void {
        self.clearAlert(allocator);
    }

    pub fn noteOutput(self: *PaneTelemetry, now_ms: i64) void {
        if (self.activity == .exited) return;
        if (self.last_input_ms) |typed| if (now_ms -| typed < echo_window_ms) return;
        self.last_output_ms = now_ms;
    }

    pub fn markExited(self: *PaneTelemetry, code: u8) void {
        self.exit_code = code;
        self.activity = .exited;
        self.turn = .idle;
    }

    pub fn clearAlert(self: *PaneTelemetry, allocator: std.mem.Allocator) void {
        if (self.last_alert) |*alert| alert.deinit(allocator);
        self.last_alert = null;
        if (self.activity == .policy_denied) self.activity = .idle;
    }

    /// The user typed: the echo that follows is not the program working.
    pub fn noteInput(self: *PaneTelemetry, now_ms: i64) void {
        self.last_input_ms = now_ms;
    }

    /// Exit and denial states remain visible until explicitly changed.
    pub fn tickActivity(self: *PaneTelemetry, now_ms: i64, quiet_after_ms: i64, foreground: Foreground) void {
        if (self.activity == .exited) return;
        const turn: Turn = switch (foreground) {
            .prompt => .idle,
            .command => .working,
            .interactive => if (self.last_output_ms != 0 and now_ms -| self.last_output_ms < quiet_after_ms)
                .working
            else
                .waiting,
        };
        if (turn != self.turn) {
            self.turn = turn;
            // The wait began with the last output, not when the silence was noticed.
            self.turn_since_ms = if (turn == .waiting and self.last_output_ms != 0) self.last_output_ms else now_ms;
        }
        if (self.activity == .policy_denied) return;
        self.activity = switch (turn) {
            .idle => .idle,
            .working => .working,
            .waiting => .waiting_input,
        };
    }

    /// Another shell took over the pane. The receipts already read stay counted.
    pub fn restarted(self: *PaneTelemetry, pid: i32) void {
        self.pid = pid;
        self.activity = .idle;
        self.turn = .idle;
        self.exit_code = null;
        self.processes = .{};
        self.last_sample_ms = null;
        self.last_memory_ms = null;
        self.trash_count = 0;
    }

    /// Returns whether what the UI shows about the processes changed.
    pub fn sampleProcesses(self: *PaneTelemetry, now_ms: i64) bool {
        if (self.last_sample_ms) |last| if (now_ms -| last < sample_every_ms) return false;
        self.last_sample_ms = now_ms;
        const measure = if (self.last_memory_ms) |last| now_ms -| last >= memory_every_ms else true;
        if (measure) self.last_memory_ms = now_ms;
        const before = self.processes;
        const rss_before = self.rss_kib;
        self.processes = proc_tree.sample(self.pid, measure);
        if (self.processes.memory_kib) |kib| self.rss_kib = kib;
        // An agent just started or ended: the last measure says nothing about it.
        if (before.provider != self.processes.provider) self.last_memory_ms = null;
        return before.provider != self.processes.provider or
            rss_before / 1024 != self.rss_kib / 1024 or
            !std.mem.eql(u8, before.program(), self.processes.program());
    }
};

/// Whether `pid` has a direct child in its own process group. izhyll keeps
/// foreground commands there; background jobs get a group of their own.
pub fn hasChildInOwnGroup(pid: i32) bool {
    var path_buf: [64]u8 = undefined;
    var list_buf: [4096]u8 = undefined;
    var it = std.mem.tokenizeScalar(u8, childList(pid, &list_buf), ' ');
    while (it.next()) |child| {
        var stat_buf: [512]u8 = undefined;
        const stat = readProc(std.fmt.bufPrintZ(&path_buf, "/proc/{s}/stat", .{child}) catch continue, &stat_buf);
        // "pid (comm) state ppid pgrp ...", and comm may contain anything.
        const comm_end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue;
        var fields = std.mem.tokenizeScalar(u8, stat[comm_end + 1 ..], ' ');
        _ = fields.next();
        _ = fields.next();
        const pgrp = std.fmt.parseInt(i32, fields.next() orelse continue, 10) catch continue;
        if (pgrp == pid) return true;
    }
    return false;
}

/// Whether anything runs under `pid`, background jobs included.
pub fn hasChildren(pid: i32) bool {
    var list_buf: [4096]u8 = undefined;
    return std.mem.trim(u8, childList(pid, &list_buf), " ").len > 0;
}

fn childList(pid: i32, buf: []u8) []const u8 {
    var path_buf: [64]u8 = undefined;
    return readProc(std.fmt.bufPrintZ(&path_buf, "/proc/{d}/task/{d}/children", .{ pid, pid }) catch return "", buf);
}

fn readProc(path: [:0]const u8, buf: []u8) []const u8 {
    const opened = linux.open(path.ptr, .{ .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return "";
    const fd: i32 = @intCast(opened);
    defer _ = linux.close(fd);
    const n = linux.read(fd, buf.ptr, buf.len);
    return if (linux.errno(n) == .SUCCESS) buf[0..n] else "";
}

const ReceiptLine = struct {
    seq: u64,
    timestamp_ms: i64,
    cwd: []const u8,
    argv: []const []const u8,
    decision: []const u8,
    reason: []const u8,
    exit_code: u8,
    hash: []const u8,
};

const TrashLine = struct {
    id: []const u8,
    op: ?[]const u8 = null,
    restored: bool = false,
};

fn makeArgvPreview(allocator: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    var preview: std.ArrayList(u8) = .empty;
    errdefer preview.deinit(allocator);

    for (argv, 0..) |arg, index| {
        if (index != 0) {
            if (preview.items.len == 120) break;
            try preview.append(allocator, ' ');
        }
        const remaining = 120 - preview.items.len;
        try preview.appendSlice(allocator, arg[0..@min(arg.len, remaining)]);
        if (arg.len > remaining) break;
    }

    while (preview.items.len > 0 and !std.unicode.utf8ValidateSlice(preview.items)) {
        _ = preview.pop();
    }
    return preview.toOwnedSlice(allocator);
}

fn processReceiptLine(allocator: std.mem.Allocator, telemetry: *PaneTelemetry, line: []const u8) !bool {
    const parsed = std.json.parseFromSlice(ReceiptLine, allocator, line, .{ .ignore_unknown_fields = true }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return false;
    };
    defer parsed.deinit();
    const entry = parsed.value;

    var new_alert: ?Alert = null;
    if (std.mem.eql(u8, entry.decision, "deny")) {
        const reason = try allocator.dupe(u8, entry.reason);
        errdefer allocator.free(reason);
        const cwd = try allocator.dupe(u8, entry.cwd);
        errdefer allocator.free(cwd);
        const argv_preview = try makeArgvPreview(allocator, entry.argv);
        errdefer allocator.free(argv_preview);
        new_alert = .{
            .seq = entry.seq,
            .timestamp_ms = entry.timestamp_ms,
            .reason = reason,
            .argv_preview = argv_preview,
            .cwd = cwd,
        };
    }

    telemetry.total_receipts += 1;
    if (entry.hash.len == telemetry.last_receipt_hash.len) {
        @memcpy(&telemetry.last_receipt_hash, entry.hash);
    }
    if (new_alert) |alert| {
        telemetry.denied_count += 1;
        if (telemetry.last_alert) |*previous| previous.deinit(allocator);
        telemetry.last_alert = alert;
        telemetry.activity = .policy_denied;
    }
    return true;
}

/// Incrementally process complete, newline-terminated receipt entries.
pub fn tailReceipts(allocator: std.mem.Allocator, telemetry: *PaneTelemetry, receipts_path: []const u8) !usize {
    const bytes = (try readFromPath(allocator, receipts_path, &telemetry.receipt_offset)) orelse return 0;
    defer allocator.free(bytes);

    var processed: usize = 0;
    var line_start: usize = 0;
    for (bytes, 0..) |byte, index| {
        if (byte != '\n') continue;
        const line = std.mem.trim(u8, bytes[line_start..index], "\r\t ");
        if (line.len != 0 and try processReceiptLine(allocator, telemetry, line)) processed += 1;
        telemetry.receipt_offset += @as(u64, @intCast(index - line_start + 1));
        line_start = index + 1;
    }
    return processed;
}

/// Count entries whose most recent manifest operation leaves them in trash.
pub fn countTrashItems(allocator: std.mem.Allocator, workspace_root: []const u8) !u32 {
    const path = try std.fmt.allocPrint(allocator, "{s}/.izhyll-trash/manifest.jsonl", .{workspace_root});
    defer allocator.free(path);
    var offset: u64 = 0;
    const bytes = (try readFromPath(allocator, path, &offset)) orelse return 0;
    defer allocator.free(bytes);

    const ItemState = struct { id: []u8, active: bool };
    var items: std.ArrayList(ItemState) = .empty;
    defer {
        for (items.items) |item| allocator.free(item.id);
        items.deinit(allocator);
    }

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, "\r\t ");
        if (line.len == 0) continue;
        const parsed = std.json.parseFromSlice(TrashLine, allocator, line, .{ .ignore_unknown_fields = true }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        defer parsed.deinit();

        const op = parsed.value.op;
        const active = if (op) |name|
            if (std.mem.eql(u8, name, "restore") or std.mem.eql(u8, name, "purge"))
                false
            else if (std.mem.eql(u8, name, "add") or std.mem.eql(u8, name, "trash"))
                !parsed.value.restored
            else
                continue
        else
            !parsed.value.restored;

        var found = false;
        for (items.items) |*item| {
            if (std.mem.eql(u8, item.id, parsed.value.id)) {
                item.active = active;
                found = true;
                break;
            }
        }
        if (!found) {
            try items.append(allocator, .{ .id = try allocator.dupe(u8, parsed.value.id), .active = active });
        }
    }

    var count: u32 = 0;
    for (items.items) |item| {
        if (item.active and count < std.math.maxInt(u32)) count += 1;
    }
    return count;
}

pub fn formatStatusLine(allocator: std.mem.Allocator, security: contracts.PaneSecurityProfile, telemetry: *const PaneTelemetry) ![]u8 {
    const mode = switch (security.mode) {
        .readonly => "RO",
        .workspace_safe => "SAFE",
        .workspace_dev => "DEV",
        .unprotected => "OPEN",
    };
    const allowed = telemetry.total_receipts -| telemetry.denied_count;
    return std.fmt.allocPrint(allocator, "{s} · {d}M · ok:{d} · deny:{d} · trash:{d}", .{
        mode,
        telemetry.rss_kib / 1024,
        allowed,
        telemetry.denied_count,
        telemetry.trash_count,
    });
}

fn readFromPath(allocator: std.mem.Allocator, path: []const u8, offset: *u64) !?[]u8 {
    const z_path = try allocator.dupeZ(u8, path);
    defer allocator.free(z_path);
    const opened = linux.open(z_path.ptr, .{ .CLOEXEC = true }, 0);
    if (linux.errno(opened) == .NOENT) return null;
    if (linux.errno(opened) != .SUCCESS) return error.ReadFailed;
    const fd: i32 = @intCast(opened);
    defer _ = linux.close(fd);

    const end = linux.lseek(fd, 0, linux.SEEK.END);
    if (linux.errno(end) != .SUCCESS) return error.ReadFailed;
    const end_offset: u64 = @intCast(end);
    if (end_offset < offset.*) offset.* = 0;
    const start = linux.lseek(fd, @intCast(offset.*), linux.SEEK.SET);
    if (linux.errno(start) != .SUCCESS) return error.ReadFailed;

    const remaining_u64 = end_offset - offset.*;
    if (remaining_u64 > std.math.maxInt(usize)) return error.FileTooLarge;
    const remaining: usize = @intCast(remaining_u64);
    var bytes = try allocator.alloc(u8, remaining);
    errdefer allocator.free(bytes);
    var used: usize = 0;
    while (used < remaining) {
        const amount = linux.read(fd, bytes[used..].ptr, remaining - used);
        if (linux.errno(amount) != .SUCCESS) return error.ReadFailed;
        if (amount == 0) break;
        used += amount;
    }
    if (used != remaining) bytes = try allocator.realloc(bytes, used);
    return bytes;
}

fn writeTestFile(path: []const u8, bytes: []const u8, append: bool) !void {
    const z_path = try std.testing.allocator.dupeZ(u8, path);
    defer std.testing.allocator.free(z_path);
    const opened = linux.open(z_path.ptr, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .CLOEXEC = true,
        .APPEND = append,
        .TRUNC = !append,
    }, 0o600);
    if (linux.errno(opened) != .SUCCESS) return error.TestFileOpenFailed;
    const fd: i32 = @intCast(opened);
    defer _ = linux.close(fd);
    var written: usize = 0;
    while (written < bytes.len) {
        const amount = linux.write(fd, bytes[written..].ptr, bytes.len - written);
        if (linux.errno(amount) != .SUCCESS or amount == 0) return error.TestFileWriteFailed;
        written += amount;
    }
}

fn mkdirTestPath(path: []const u8) !void {
    const z_path = try std.testing.allocator.dupeZ(u8, path);
    defer std.testing.allocator.free(z_path);
    const result = linux.mkdir(z_path.ptr, 0o700);
    if (linux.errno(result) != .SUCCESS) return error.TestMkdirFailed;
}

fn removeTestPath(path: []const u8, directory: bool) void {
    const z_path = std.testing.allocator.dupeZ(u8, path) catch return;
    defer std.testing.allocator.free(z_path);
    if (directory) {
        _ = linux.rmdir(z_path.ptr);
    } else {
        _ = linux.unlink(z_path.ptr);
    }
}

fn tempRoot(suffix: []const u8) ![]u8 {
    var marker: u8 = 0;
    return std.fmt.allocPrint(std.testing.allocator, ".agent-watcher-test-{d}-{x}-{s}", .{
        linux.getpid(),
        @intFromPtr(&marker),
        suffix,
    });
}

fn receiptJson(seq: u64, decision: []const u8, reason: []const u8, cwd: []const u8, argv_json: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"seq\":{d},\"timestamp_ms\":{d},\"cwd\":\"{s}\",\"argv\":{s},\"decision\":\"{s}\",\"reason\":\"{s}\",\"exit_code\":{d},\"hash\":\"{s}\"}}",
        .{ seq, @as(i64, @intCast(seq * 100)), cwd, argv_json, decision, reason, @as(u8, if (std.mem.eql(u8, decision, "deny")) 1 else 0), "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" },
    );
}

test "receipt tailer processes allow and deny entries incrementally" {
    const root = try tempRoot("tail");
    defer std.testing.allocator.free(root);
    try mkdirTestPath(root);
    defer removeTestPath(root, true);
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/receipts.jsonl", .{root});
    defer std.testing.allocator.free(path);
    defer removeTestPath(path, false);

    const allow = try receiptJson(1, "allow", "allowed", "/work", "[\"codex\",\"status\"]");
    defer std.testing.allocator.free(allow);
    const allow_line = try std.fmt.allocPrint(std.testing.allocator, "{s}\n", .{allow});
    defer std.testing.allocator.free(allow_line);
    try writeTestFile(path, allow_line, false);

    var telemetry = PaneTelemetry.init(7, 1234);
    defer telemetry.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), try tailReceipts(std.testing.allocator, &telemetry, path));
    try std.testing.expectEqual(@as(u64, 1), telemetry.total_receipts);
    try std.testing.expectEqual(@as(u64, 0), telemetry.denied_count);

    const deny = try receiptJson(2, "deny", "destructive_denied_in_readonly", "/work/project", "[\"codex\",\"rm\",\"-rf\",\"important\"]");
    defer std.testing.allocator.free(deny);
    const deny_line = try std.fmt.allocPrint(std.testing.allocator, "{s}\n", .{deny});
    defer std.testing.allocator.free(deny_line);
    try writeTestFile(path, deny_line, true);

    try std.testing.expectEqual(@as(usize, 1), try tailReceipts(std.testing.allocator, &telemetry, path));
    try std.testing.expectEqual(@as(u64, 2), telemetry.total_receipts);
    try std.testing.expectEqual(@as(u64, 1), telemetry.denied_count);
    try std.testing.expectEqual(AgentActivity.policy_denied, telemetry.activity);
    try std.testing.expect(telemetry.last_alert != null);
    try std.testing.expectEqualStrings("destructive_denied_in_readonly", telemetry.last_alert.?.reason);
    try std.testing.expectEqualStrings("codex rm -rf important", telemetry.last_alert.?.argv_preview);
    try std.testing.expectEqual(@as(usize, 0), try tailReceipts(std.testing.allocator, &telemetry, path));
}

test "receipt tailer retries an unterminated partial line" {
    const root = try tempRoot("partial");
    defer std.testing.allocator.free(root);
    try mkdirTestPath(root);
    defer removeTestPath(root, true);
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/receipts.jsonl", .{root});
    defer std.testing.allocator.free(path);
    defer removeTestPath(path, false);

    const line = try receiptJson(8, "allow", "allowed", "/work", "[\"echo\",\"hello\"]");
    defer std.testing.allocator.free(line);
    const split = line.len / 2;
    try writeTestFile(path, line[0..split], false);

    var telemetry = PaneTelemetry.init(2, 5678);
    defer telemetry.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), try tailReceipts(std.testing.allocator, &telemetry, path));
    try std.testing.expectEqual(@as(u64, 0), telemetry.receipt_offset);

    var remainder: std.ArrayList(u8) = .empty;
    defer remainder.deinit(std.testing.allocator);
    try remainder.appendSlice(std.testing.allocator, line[split..]);
    try remainder.append(std.testing.allocator, '\n');
    try writeTestFile(path, remainder.items, true);
    try std.testing.expectEqual(@as(usize, 1), try tailReceipts(std.testing.allocator, &telemetry, path));
    try std.testing.expectEqual(@as(u64, 1), telemetry.total_receipts);
}

test "trash counter tracks restore and purge operations" {
    const root = try tempRoot("trash");
    defer std.testing.allocator.free(root);
    try mkdirTestPath(root);
    defer removeTestPath(root, true);
    const trash_dir = try std.fmt.allocPrint(std.testing.allocator, "{s}/.izhyll-trash", .{root});
    defer std.testing.allocator.free(trash_dir);
    try mkdirTestPath(trash_dir);
    defer removeTestPath(trash_dir, true);
    const manifest = try std.fmt.allocPrint(std.testing.allocator, "{s}/manifest.jsonl", .{trash_dir});
    defer std.testing.allocator.free(manifest);
    defer removeTestPath(manifest, false);

    const contents =
        "{\"op\":\"add\",\"id\":\"t1\",\"timestamp_ms\":100,\"original_path\":\"/w/a\",\"stored_rel\":\".izhyll-trash/items/t1\",\"kind\":\"file\",\"size_bytes\":5,\"sha256\":null,\"restored\":false}\n" ++
        "{\"op\":\"add\",\"id\":\"t2\",\"timestamp_ms\":101,\"original_path\":\"/w/b\",\"stored_rel\":\".izhyll-trash/items/t2\",\"kind\":\"file\",\"size_bytes\":5,\"sha256\":null,\"restored\":false}\n" ++
        "{\"op\":\"add\",\"id\":\"t3\",\"timestamp_ms\":102,\"original_path\":\"/w/c\",\"stored_rel\":\".izhyll-trash/items/t3\",\"kind\":\"file\",\"size_bytes\":5,\"sha256\":null,\"restored\":false}\n" ++
        "{\"op\":\"restore\",\"id\":\"t1\"}\n" ++
        "{\"op\":\"purge\",\"id\":\"t2\"}\n";
    try writeTestFile(manifest, contents, false);
    try std.testing.expectEqual(@as(u32, 1), try countTrashItems(std.testing.allocator, root));
    try std.testing.expectEqual(@as(u32, 0), try countTrashItems(std.testing.allocator, ".agent-watcher-test-no-such-root"));
}

test "receipt tailer parses real izhyll receipt schema with extra fields" {
    const root = try tempRoot("real-receipt");
    defer std.testing.allocator.free(root);
    try mkdirTestPath(root);
    defer removeTestPath(root, true);
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/receipts.jsonl", .{root});
    defer std.testing.allocator.free(path);
    defer removeTestPath(path, false);

    const real_line =
        "{\"v\":1,\"seq\":0,\"timestamp_ms\":1700000000000,\"mode\":\"readonly\",\"cwd\":\"/work\",\"argv\":[\"rm\",\"-rf\",\"/work\"],\"decision\":\"deny\",\"reason\":\"destructive_denied_in_readonly\",\"exit_code\":126,\"prev_hash\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"hash\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}\n";
    try writeTestFile(path, real_line, false);

    var telemetry = PaneTelemetry.init(9, 4321);
    defer telemetry.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), try tailReceipts(std.testing.allocator, &telemetry, path));
    try std.testing.expectEqual(@as(u64, 1), telemetry.total_receipts);
    try std.testing.expectEqual(@as(u64, 1), telemetry.denied_count);
    try std.testing.expectEqual(AgentActivity.policy_denied, telemetry.activity);
    try std.testing.expectEqualStrings("destructive_denied_in_readonly", telemetry.last_alert.?.reason);
    try std.testing.expectEqualStrings("rm -rf /work", telemetry.last_alert.?.argv_preview);
}

test "telemetry activity transitions and compact status formatting" {
    var telemetry = PaneTelemetry.init(11, 3456);
    // Output at the prompt (echo, prompt redraw) is not work.
    telemetry.noteOutput(100);
    telemetry.tickActivity(100, 100, .prompt);
    try std.testing.expectEqual(AgentActivity.idle, telemetry.activity);
    // A silent command is.
    telemetry.tickActivity(90_000, 100, .command);
    try std.testing.expectEqual(AgentActivity.working, telemetry.activity);
    // An interactive program works while it prints, then waits.
    telemetry.noteOutput(90_000);
    telemetry.tickActivity(90_099, 100, .interactive);
    try std.testing.expectEqual(AgentActivity.working, telemetry.activity);
    telemetry.tickActivity(90_100, 100, .interactive);
    try std.testing.expectEqual(AgentActivity.waiting_input, telemetry.activity);
    // Typing into it does not count as output; what it prints later does.
    telemetry.noteInput(91_000);
    telemetry.noteOutput(91_010);
    telemetry.tickActivity(91_010, 100, .interactive);
    try std.testing.expectEqual(AgentActivity.waiting_input, telemetry.activity);
    telemetry.noteOutput(91_000 + echo_window_ms);
    telemetry.tickActivity(91_000 + echo_window_ms, 100, .interactive);
    try std.testing.expectEqual(AgentActivity.working, telemetry.activity);

    // A denial stays on screen, but the turn keeps moving underneath it.
    telemetry.activity = .policy_denied;
    telemetry.tickActivity(95_000, 100, .interactive);
    try std.testing.expectEqual(AgentActivity.policy_denied, telemetry.activity);
    try std.testing.expectEqual(Turn.waiting, telemetry.turn);
    try std.testing.expectEqual(@as(i64, 91_000 + echo_window_ms), telemetry.turn_since_ms);

    telemetry.total_receipts = 13;
    telemetry.denied_count = 1;
    telemetry.rss_kib = 14 * 1024;
    telemetry.trash_count = 2;
    const status = try formatStatusLine(std.testing.allocator, .{ .mode = .workspace_dev }, &telemetry);
    defer std.testing.allocator.free(status);
    try std.testing.expectEqualStrings("DEV · 14M · ok:12 · deny:1 · trash:2", status);

    telemetry.markExited(7);
    try std.testing.expectEqual(AgentActivity.exited, telemetry.activity);
    try std.testing.expectEqual(@as(?u8, 7), telemetry.exit_code);
    telemetry.deinit(std.testing.allocator);
}
