//! Toggleable Agent Telemetry & SHA-256 Receipt Audit HUD Drawer (M4).
//! Pure Zig 0.16 — zero C/SDL/GL/FreeType dependencies so standalone `zig test`
//! works cleanly in any headless environment.

const std = @import("std");
const types = @import("types.zig");
const sidebar = @import("sidebar.zig");
const Scene = sidebar.Scene;
const linux = std.os.linux;

pub const DecisionKind = enum {
    allow,
    deny,
};

pub const HudReceipt = struct {
    seq: u64,
    timestamp_ms: i64,
    decision: DecisionKind,
    reason: []u8,
    argv_preview: []u8,
    hash_short: [12]u8,

    pub fn deinit(self: *HudReceipt, allocator: std.mem.Allocator) void {
        allocator.free(self.reason);
        allocator.free(self.argv_preview);
        self.* = undefined;
    }
};

pub const PaneCard = struct {
    pane_id: u32,
    title: []const u8,
    provider: sidebar.Provider,
    turn: sidebar.Turn,
    mode: []const u8,
    read_only: bool,
    unprotected: bool = false,
    rss_mib: u64,
    ok_count: u64,
    denied_count: u64,
    trash_count: u32,
    focused: bool,
    has_alert: bool,
};

const max_argv_preview_len: usize = 64;

const RawReceipt = struct {
    seq: u64 = 0,
    timestamp_ms: i64 = 0,
    argv: []const []const u8 = &.{},
    decision: []const u8 = "allow",
    reason: []const u8 = "",
    hash: []const u8 = "",
};

/// Bounded live receipt feed of the focused pane.
pub const HudState = struct {
    pub const max_receipts: usize = 64;

    receipts: std.ArrayList(HudReceipt) = .empty,
    receipt_offset: u64 = 0,
    total_seen: u64 = 0,
    total_denied: u64 = 0,
    scroll_offset: usize = 0,

    pub fn init() HudState {
        return .{};
    }

    pub fn deinit(self: *HudState, allocator: std.mem.Allocator) void {
        for (self.receipts.items) |*receipt| {
            receipt.deinit(allocator);
        }
        self.receipts.deinit(allocator);
        self.* = .{};
    }

    /// Clears the receipt feed when switching the focused pane to a different log.
    pub fn resetFeed(self: *HudState, allocator: std.mem.Allocator) void {
        for (self.receipts.items) |*receipt| {
            receipt.deinit(allocator);
        }
        self.receipts.clearRetainingCapacity();
        self.receipt_offset = 0;
        self.total_seen = 0;
        self.total_denied = 0;
        self.scroll_offset = 0;
    }

    /// Incrementally reads complete, newline-terminated JSONL entries compatible
    /// with `src/receipt.zig`. Partial trailing lines are left unread so they are
    /// retried on the next call. Truncated files reset `receipt_offset` to 0.
    pub fn tailReceipts(self: *HudState, allocator: std.mem.Allocator, receipts_path: []const u8) !usize {
        const bytes = (try readFromPath(allocator, receipts_path, &self.receipt_offset)) orelse return 0;
        defer allocator.free(bytes);

        var processed: usize = 0;
        var line_start: usize = 0;
        for (bytes, 0..) |byte, index| {
            if (byte != '\n') continue;
            const line = std.mem.trim(u8, bytes[line_start..index], " \r\t");
            self.receipt_offset += @as(u64, @intCast(index - line_start + 1));
            line_start = index + 1;
            if (line.len == 0) continue;
            if (try self.ingestReceiptLine(allocator, line)) processed += 1;
        }
        return processed;
    }

    fn ingestReceiptLine(self: *HudState, allocator: std.mem.Allocator, line: []const u8) !bool {
        const parsed = std.json.parseFromSlice(RawReceipt, allocator, line, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        defer parsed.deinit();

        const entry = parsed.value;
        const decision: DecisionKind = if (std.mem.eql(u8, entry.decision, "deny"))
            .deny
        else if (std.mem.eql(u8, entry.decision, "allow"))
            .allow
        else
            return false;

        const reason = try allocator.dupe(u8, entry.reason);
        errdefer allocator.free(reason);

        const argv_preview = try makeArgvPreview(allocator, entry.argv);
        errdefer allocator.free(argv_preview);

        var hash_short: [12]u8 = .{'0'} ** 12;
        const copy_len = @min(entry.hash.len, hash_short.len);
        @memcpy(hash_short[0..copy_len], entry.hash[0..copy_len]);

        if (self.receipts.items.len < max_receipts) {
            try self.receipts.ensureUnusedCapacity(allocator, 1);
        }
        while (self.receipts.items.len >= max_receipts) {
            var oldest = self.receipts.orderedRemove(0);
            oldest.deinit(allocator);
        }

        self.receipts.appendAssumeCapacity(.{
            .seq = entry.seq,
            .timestamp_ms = entry.timestamp_ms,
            .decision = decision,
            .reason = reason,
            .argv_preview = argv_preview,
            .hash_short = hash_short,
        });
        self.total_seen +|= 1;
        if (decision == .deny) self.total_denied +|= 1;
        return true;
    }

    pub fn totalRssMib(cards: []const PaneCard) u64 {
        var total: u64 = 0;
        for (cards) |card| {
            total +|= card.rss_mib;
        }
        return total;
    }

    /// All panes write to the same log and each counts all of it, so adding them up
    /// would repeat every denial.
    pub fn deniedInLog(cards: []const PaneCard) u64 {
        var most: u64 = 0;
        for (cards) |card| most = @max(most, card.denied_count);
        return most;
    }

    pub fn scroll(self: *HudState, delta: i32) void {
        if (delta == 0) return;
        if (delta > 0) {
            const max_scroll = self.receipts.items.len -| 1;
            self.scroll_offset = @min(self.scroll_offset +| @as(usize, @intCast(delta)), max_scroll);
        } else {
            const mag: usize = @intCast(-@as(i64, delta));
            self.scroll_offset -|= mag;
        }
    }
};

/// Draws the panel: what each pane may do and uses, then the receipts of the focused one.
pub fn emitPanel(scene: *Scene, area: types.RectPx, cards: []const PaneCard, state: *const HudState, receipts_on: bool) !void {
    if (area.w <= 0 or area.h <= 0) return;
    const theme = scene.theme;
    const text = scene.text;
    const m = scene.metrics;
    const pad = m.px(8);
    const bottom = area.y + area.h;
    try scene.fill(area, theme.sidebar_bg, 0);
    try scene.fill(.{ .x = area.x, .y = area.y, .w = 1, .h = area.h }, theme.fg.withAlpha(16), 0);
    try scene.zones.append(scene.arena, .{ .rect = area, .target = .surface });

    const head_h = m.detailHeight();
    if (head_h > area.h) return;
    const left = area.x + pad + m.px(10);
    var right = area.x + area.w - pad;
    const size = m.px(36);
    const close = types.RectPx{ .x = right - size, .y = area.y + @divTrunc(head_h - size, 2), .w = size, .h = size };
    if (close.x < left) return;
    try scene.button(close, .toggle_hud, m.px(10));
    try scene.sprite(close, m.px(18), .close, theme.fg);
    right = close.x - m.px(6);
    const title = "Agent HUD";
    const title_w = scene.measure.width(.strong, title);
    try scene.label(left, area.y + @divTrunc(head_h - m.body_h, 2), right - left, .strong, theme.fg, title);
    const summary = try std.fmt.allocPrint(scene.arena, "{d} {s} · {d} MB", .{ cards.len, text.panes.of(cards.len), HudState.totalRssMib(cards) });
    const summary_w = scene.measure.width(.small, summary);
    if (right - summary_w > left + title_w + m.px(12)) {
        try scene.label(right - summary_w, area.y + @divTrunc(head_h - m.small_h, 2), summary_w, .small, scene.muted(), summary);
    }

    var y = area.y + head_h + m.px(2);
    const inner = types.RectPx{ .x = area.x + pad, .y = y, .w = area.w - 2 * pad, .h = 0 };
    if (hasUnseenAlert(cards)) {
        const banner = types.RectPx{ .x = inner.x, .y = y, .w = inner.w, .h = m.px(44) };
        if (banner.y + banner.h > bottom) return;
        try scene.fill(banner, theme.alert_red.withAlpha(40), m.px(12));
        const denied = HudState.deniedInLog(cards);
        const message = try std.fmt.allocPrint(scene.arena, "{d} {s}", .{ denied, text.denied.of(denied) });
        const end = try sidebar.emitPill(scene, banner, banner.x + banner.w - m.px(8), left, text.dismiss, theme.fg.withAlpha(30), theme.fg, .{ .target = .clear_alerts });
        try scene.label(left, y + @divTrunc(banner.h - m.body_h, 2), end - left, .strong, theme.alert_red, message);
        y += banner.h + m.px(8);
    }

    for (cards) |card| {
        const h = try emitCard(scene, .{ .x = inner.x, .y = y, .w = inner.w, .h = bottom - y }, card);
        if (h == 0) break;
        y += h + m.px(2);
    }

    // The heading of the receipts, like those of the session list.
    y += m.px(14);
    const list_end = area.x + area.w - pad - m.px(12);
    if (y + m.small_h > bottom) return;
    var number_w: i32 = 0;
    if (state.total_seen > 0) {
        const number = try std.fmt.allocPrint(scene.arena, "{d}", .{state.total_seen});
        number_w = scene.measure.width(.small, number);
        try scene.label(list_end - number_w, y, number_w, .small, scene.muted(), number);
    }
    try scene.label(left, y, list_end - number_w - m.px(8) - left, .small, scene.muted(), text.receipts);
    y += m.small_h + m.px(8);

    if (state.receipts.items.len == 0) {
        if (y + m.small_h > bottom) return;
        return scene.label(left, y, list_end - left, .small, theme.fg.withAlpha(130), if (receipts_on) text.no_receipts else text.receipts_off);
    }
    // Newest first.
    const row_h = m.body_h + m.small_h + m.px(12);
    var index = state.receipts.items.len - @min(state.scroll_offset, state.receipts.items.len - 1);
    while (index > 0 and y + row_h <= bottom) : (index -= 1) {
        try emitReceipt(scene, left, y, list_end, &state.receipts.items[index - 1]);
        y += row_h;
    }
}

/// Denials nobody has dismissed yet.
fn hasUnseenAlert(cards: []const PaneCard) bool {
    for (cards) |card| if (card.has_alert) return true;
    return false;
}

/// Height used, or 0 when the card does not fit in `space`.
fn emitCard(scene: *Scene, space: types.RectPx, card: PaneCard) !i32 {
    const theme = scene.theme;
    const m = scene.metrics;
    const counted = card.ok_count + card.denied_count > 0;
    const undo = card.focused and card.trash_count > 0;
    const lines_h = m.body_h + m.small_h * @as(i32, if (counted) 2 else 1);
    const pill_h = m.small_h + m.px(18);
    const h = lines_h + m.px(18) + @as(i32, if (undo) pill_h else 0);
    if (h > space.h) return 0;
    const row = types.RectPx{ .x = space.x, .y = space.y, .w = space.w, .h = h };
    const radius = m.px(12);
    if (card.has_alert) {
        try scene.fill(row, theme.alert_red.withAlpha(40), radius);
    }
    if (card.focused) try scene.fill(row, theme.fg.withAlpha(34), radius);
    try scene.button(row, .{ .pane = card.pane_id }, radius);

    const tile = types.RectPx{ .x = row.x + m.px(10), .y = row.y + m.px(9), .w = m.px(36), .h = m.px(36) };
    try sidebar.emitTile(scene, tile, card.provider, card.turn, card.has_alert);
    const x = tile.x + tile.w + m.px(12);
    const right = row.x + row.w - m.px(12);
    var y = row.y + m.px(9);
    try scene.label(x, y, right - x, .strong, if (card.has_alert) theme.alert_red else theme.fg, card.title);
    y += m.body_h;
    const memory = try std.fmt.allocPrint(scene.arena, "{d} MB", .{card.rss_mib});
    const memory_w = scene.measure.width(.small, memory);
    try scene.label(right - memory_w, y, memory_w, .small, scene.muted(), memory);
    const mark = m.px(13);
    const permission = sidebar.permissionLook(theme, card.read_only, card.unprotected);
    const ink = if (card.read_only) scene.muted() else permission.ink;
    try scene.sprite(.{ .x = x, .y = y, .w = mark, .h = m.small_h }, mark, permission.icon, ink);
    try scene.label(x + mark + m.px(6), y, right - memory_w - m.px(8) - x - mark - m.px(6), .small, ink, card.mode);
    y += m.small_h;
    if (counted) {
        const text = scene.text;
        const counts = try std.fmt.allocPrint(scene.arena, "{d} {s} · {d} {s}", .{
            card.ok_count, text.allowed.of(card.ok_count), card.denied_count, text.denied.of(card.denied_count),
        });
        try scene.label(x, y, right - x, .small, if (card.denied_count > 0) theme.alert_red else scene.muted(), counts);
        y += m.small_h;
    }
    if (undo) {
        const label = try std.fmt.allocPrint(scene.arena, "{s} ({d})", .{ scene.text.undo, card.trash_count });
        const line = types.RectPx{ .x = row.x, .y = y + m.px(4), .w = row.w, .h = pill_h };
        _ = try sidebar.emitPill(scene, line, right, row.x, label, theme.warn_amber.withAlpha(50), theme.warn_amber, .{ .target = .undo_trash });
    }
    return h;
}

/// The command, and under it why it was blocked and the start of its hash.
fn emitReceipt(scene: *Scene, left: i32, y: i32, right: i32, receipt: *const HudReceipt) !void {
    const theme = scene.theme;
    const m = scene.metrics;
    const denied = receipt.decision == .deny;
    const dot = m.px(8);
    try scene.fill(.{ .x = left, .y = y + @divTrunc(m.body_h - dot, 2), .w = dot, .h = dot }, if (denied) theme.alert_red else theme.ok_green, dot);
    const x = left + dot + m.px(10);
    const number = try std.fmt.allocPrint(scene.arena, "#{d}", .{receipt.seq});
    const number_w = scene.measure.width(.small, number);
    try scene.label(right - number_w, y + @divTrunc(m.body_h - m.small_h, 2), number_w, .small, scene.muted(), number);
    try scene.label(x, y, right - number_w - m.px(8) - x, .body, if (denied) theme.alert_red else theme.fg, receipt.argv_preview);
    const under = if (denied and receipt.reason.len > 0)
        try std.fmt.allocPrint(scene.arena, "{s} · {s}", .{ receipt.reason, receipt.hash_short })
    else
        &receipt.hash_short;
    try scene.label(x, y + m.body_h, right - x, .small, scene.muted(), under);
}

fn makeArgvPreview(allocator: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    var preview: std.ArrayList(u8) = .empty;
    errdefer preview.deinit(allocator);

    for (argv, 0..) |arg, idx| {
        if (idx != 0) {
            if (preview.items.len >= max_argv_preview_len) break;
            try preview.append(allocator, ' ');
        }
        const remaining = max_argv_preview_len - preview.items.len;
        if (remaining == 0) break;
        const take = @min(arg.len, remaining);
        try preview.appendSlice(allocator, arg[0..take]);
        if (arg.len > remaining) break;
    }

    while (preview.items.len > 0 and !std.unicode.utf8ValidateSlice(preview.items)) {
        _ = preview.pop();
    }
    return preview.toOwnedSlice(allocator);
}

fn readFromPath(allocator: std.mem.Allocator, path: []const u8, offset: *u64) !?[]u8 {
    const z_path = try allocator.dupeZ(u8, path);
    defer allocator.free(z_path);

    const opened = linux.open(z_path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    const open_err = linux.errno(opened);
    if (open_err == .NOENT) return null;
    if (open_err != .SUCCESS) return error.ReadFailed;
    const fd: i32 = @intCast(opened);
    defer _ = linux.close(fd);

    const end = linux.lseek(fd, 0, linux.SEEK.END);
    if (linux.errno(end) != .SUCCESS) return error.ReadFailed;
    const end_offset: u64 = @intCast(end);
    if (end_offset < offset.*) offset.* = 0;
    if (end_offset == offset.*) return null;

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
        const read_err = linux.errno(amount);
        if (read_err == .INTR) continue;
        if (read_err != .SUCCESS) return error.ReadFailed;
        if (amount == 0) break;
        used += amount;
    }
    if (used != remaining) bytes = try allocator.realloc(bytes, used);
    return bytes;
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

fn tempReceiptPath(suffix: []const u8) ![]u8 {
    var marker: u8 = 0;
    return std.fmt.allocPrint(std.testing.allocator, ".agent-hud-test-{d}-{x}-{s}.jsonl", .{
        linux.getpid(),
        @intFromPtr(&marker),
        suffix,
    });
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

fn removeTestFile(path: []const u8) void {
    const z_path = std.testing.allocator.dupeZ(u8, path) catch return;
    defer std.testing.allocator.free(z_path);
    _ = linux.unlink(z_path.ptr);
}

fn formatRealReceiptLine(
    allocator: std.mem.Allocator,
    seq: u64,
    mode: []const u8,
    argv_json: []const u8,
    decision: []const u8,
    reason: []const u8,
    hash: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"v\":1,\"seq\":{d},\"timestamp_ms\":{d},\"mode\":\"{s}\",\"cwd\":\"/work\",\"argv\":{s},\"decision\":\"{s}\",\"reason\":\"{s}\",\"exit_code\":{d},\"prev_hash\":\"{s}\",\"hash\":\"{s}\"}}",
        .{
            seq,
            @as(i64, @intCast(1_700_000_000_000 + seq * 100)),
            mode,
            argv_json,
            decision,
            reason,
            @as(u8, if (std.mem.eql(u8, decision, "deny")) 1 else 0),
            "0000000000000000000000000000000000000000000000000000000000000000",
            hash,
        },
    );
}

test "tailReceipts parses real receipt.zig JSONL incrementally with partial lines and truncation" {
    const path = try tempReceiptPath("tail");
    defer std.testing.allocator.free(path);
    defer removeTestFile(path);

    var state = HudState.init();
    defer state.deinit(std.testing.allocator);

    // Missing file is a clean no-op.
    try std.testing.expectEqual(@as(usize, 0), try state.tailReceipts(std.testing.allocator, path));

    const line0 = try formatRealReceiptLine(
        std.testing.allocator,
        0,
        "workspace_safe",
        "[\"git\",\"status\"]",
        "allow",
        "allowed",
        "abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890",
    );
    defer std.testing.allocator.free(line0);
    const line1 = try formatRealReceiptLine(
        std.testing.allocator,
        1,
        "readonly",
        "[\"rm\",\"-rf\",\"/\"]",
        "deny",
        "destructive_denied_in_readonly",
        "deadbeefcafebabe0123456789abcdef0123456789abcdef0123456789abcdef",
    );
    defer std.testing.allocator.free(line1);

    // Write line0 completely plus first half of line1 (unterminated).
    const split = line1.len / 2;
    const chunk1 = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}", .{ line0, line1[0..split] });
    defer std.testing.allocator.free(chunk1);
    try writeTestFile(path, chunk1, false);

    try std.testing.expectEqual(@as(usize, 1), try state.tailReceipts(std.testing.allocator, path));
    try std.testing.expectEqual(@as(u64, 1), state.total_seen);
    try std.testing.expectEqual(@as(u64, 0), state.total_denied);
    try std.testing.expectEqual(@as(usize, 1), state.receipts.items.len);
    try std.testing.expectEqual(DecisionKind.allow, state.receipts.items[0].decision);
    try std.testing.expectEqualStrings("abcdef123456", &state.receipts.items[0].hash_short);
    try std.testing.expectEqualStrings("git status", state.receipts.items[0].argv_preview);
    try std.testing.expectEqual(@as(u64, line0.len + 1), state.receipt_offset);

    // Append remainder of line1 + newline.
    const chunk2 = try std.fmt.allocPrint(std.testing.allocator, "{s}\n", .{line1[split..]});
    defer std.testing.allocator.free(chunk2);
    try writeTestFile(path, chunk2, true);

    try std.testing.expectEqual(@as(usize, 1), try state.tailReceipts(std.testing.allocator, path));
    try std.testing.expectEqual(@as(u64, 2), state.total_seen);
    try std.testing.expectEqual(@as(u64, 1), state.total_denied);
    try std.testing.expectEqual(@as(usize, 2), state.receipts.items.len);
    try std.testing.expectEqual(DecisionKind.deny, state.receipts.items[1].decision);
    try std.testing.expectEqualStrings("deadbeefcafe", &state.receipts.items[1].hash_short);
    try std.testing.expectEqualStrings("rm -rf /", state.receipts.items[1].argv_preview);
    try std.testing.expectEqualStrings("destructive_denied_in_readonly", state.receipts.items[1].reason);

    // No new data -> 0 processed.
    try std.testing.expectEqual(@as(usize, 0), try state.tailReceipts(std.testing.allocator, path));

    // Truncating file resets receipt_offset cleanly and re-reads from byte 0.
    const short_line = try formatRealReceiptLine(
        std.testing.allocator,
        0,
        "workspace_dev",
        "[\"echo\",\"ok\"]",
        "allow",
        "allowed",
        "1111222233334444555566667777888899990000aaaabbbbccccddddeeeeffff",
    );
    defer std.testing.allocator.free(short_line);
    const short_file = try std.fmt.allocPrint(std.testing.allocator, "{s}\n", .{short_line});
    defer std.testing.allocator.free(short_file);
    try writeTestFile(path, short_file, false);

    try std.testing.expectEqual(@as(usize, 1), try state.tailReceipts(std.testing.allocator, path));
    try std.testing.expectEqual(@as(u64, short_file.len), state.receipt_offset);
    try std.testing.expectEqualStrings("111122223333", &state.receipts.items[state.receipts.items.len - 1].hash_short);
}

test "bounded ring eviction caps receipts at 64 keeping newest seq 16..79" {
    const path = try tempReceiptPath("evict");
    defer std.testing.allocator.free(path);
    defer removeTestFile(path);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);

    var seq: u64 = 0;
    while (seq < 80) : (seq += 1) {
        const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        const decision = if (seq % 10 == 0) "deny" else "allow";
        const reason = if (seq % 10 == 0) "policy_denied" else "allowed";
        const argv_json = try std.fmt.allocPrint(std.testing.allocator, "[\"cmd-{d}\"]", .{seq});
        defer std.testing.allocator.free(argv_json);
        const line = try formatRealReceiptLine(std.testing.allocator, seq, "workspace_dev", argv_json, decision, reason, hash);
        defer std.testing.allocator.free(line);
        try buf.appendSlice(std.testing.allocator, line);
        try buf.append(std.testing.allocator, '\n');
    }
    try writeTestFile(path, buf.items, false);

    var state = HudState.init();
    defer state.deinit(std.testing.allocator);

    const processed = try state.tailReceipts(std.testing.allocator, path);
    try std.testing.expectEqual(@as(usize, 80), processed);
    try std.testing.expectEqual(@as(u64, 80), state.total_seen);
    try std.testing.expectEqual(@as(u64, 8), state.total_denied);
    try std.testing.expectEqual(HudState.max_receipts, state.receipts.items.len);
    try std.testing.expectEqual(@as(u64, 16), state.receipts.items[0].seq);
    try std.testing.expectEqual(@as(u64, 79), state.receipts.items[HudState.max_receipts - 1].seq);

    // resetFeed clears entries and offsets cleanly without leaking.
    state.resetFeed(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), state.receipts.items.len);
    try std.testing.expectEqual(@as(u64, 0), state.receipt_offset);
    try std.testing.expectEqual(@as(u64, 0), state.total_seen);
    try std.testing.expectEqual(@as(u64, 0), state.total_denied);
}

test "memory adds up across panes and denials of the shared log count once" {
    const cards = [_]PaneCard{
        .{ .pane_id = 1, .title = "codex", .provider = .codex, .turn = .working, .mode = "", .read_only = false, .rss_mib = 42, .ok_count = 10, .denied_count = 1, .trash_count = 2, .focused = true, .has_alert = true },
        .{ .pane_id = 2, .title = "shell", .provider = .codex, .turn = .idle, .mode = "", .read_only = false, .rss_mib = 100, .ok_count = 3, .denied_count = 0, .trash_count = 0, .focused = false, .has_alert = false },
        .{ .pane_id = 3, .title = "build", .provider = .codex, .turn = .idle, .mode = "", .read_only = false, .rss_mib = 256, .ok_count = 7, .denied_count = 4, .trash_count = 0, .focused = false, .has_alert = false },
    };
    try std.testing.expectEqual(@as(u64, 398), HudState.totalRssMib(&cards));
    try std.testing.expectEqual(@as(u64, 4), HudState.deniedInLog(&cards));
    try std.testing.expectEqual(@as(u64, 0), HudState.totalRssMib(&.{}));
    try std.testing.expectEqual(@as(u64, 0), HudState.deniedInLog(&.{}));
}

test "the panel shows panes, warning, undo and receipts, and its controls can be hit" {
    const path = try tempReceiptPath("render");
    defer std.testing.allocator.free(path);
    defer removeTestFile(path);

    const r0 = try formatRealReceiptLine(
        std.testing.allocator,
        10,
        "workspace_safe",
        "[\"ls\",\"-la\"]",
        "allow",
        "allowed",
        "aaaa1111bbbb2222cccc3333dddd4444eeee5555ffff66667777888899990000",
    );
    defer std.testing.allocator.free(r0);
    const r1 = try formatRealReceiptLine(
        std.testing.allocator,
        11,
        "readonly",
        "[\"rm\",\"secret.txt\"]",
        "deny",
        "destructive_denied_in_readonly",
        "ffff9999eeee8888dddd7777cccc6666bbbb5555aaaa44443333222211110000",
    );
    defer std.testing.allocator.free(r1);
    const content = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}\n", .{ r0, r1 });
    defer std.testing.allocator.free(content);
    try writeTestFile(path, content, false);

    var state = HudState.init();
    defer state.deinit(std.testing.allocator);
    _ = try state.tailReceipts(std.testing.allocator, path);

    var cards = [_]PaneCard{
        .{ .pane_id = 10, .title = "codex", .provider = .codex, .turn = .working, .mode = "Edita, no borra", .read_only = false, .rss_mib = 80, .ok_count = 5, .denied_count = 1, .trash_count = 3, .focused = true, .has_alert = true },
        .{ .pane_id = 20, .title = "tests", .provider = .terminal, .turn = .idle, .mode = "Solo lectura", .read_only = true, .rss_mib = 62, .ok_count = 0, .denied_count = 0, .trash_count = 0, .focused = false, .has_alert = false },
    };
    const area: types.RectPx = .{ .x = 600, .y = 0, .w = 320, .h = 700 };
    {
        var frame: sidebar.TestFrame = undefined;
        frame.start();
        defer frame.deinit();
        try emitPanel(&frame.scene, area, &cards, &state, true);

        for ([_][]const u8{ "2 paneles · 142 MB", "1 bloqueo", "5 permitidos · 1 bloqueo", "Solo lectura", "Deshacer (3)", "Entendido" }) |bytes| {
            if (frame.textY(bytes) == null) {
                std.debug.print("missing: {s}\n", .{bytes});
                return error.MissingText;
            }
        }
        // Newest first.
        try std.testing.expect(frame.textY("#11").? < frame.textY("#10").?);
        try std.testing.expect(frame.textY("aaaa1111bbbb") != null);

        // Every zone is inside the panel, and each control wins over the card it is on.
        const zones = frame.scene.zones.items;
        var seen: usize = 0;
        for (zones) |zone| {
            const r = zone.rect;
            try std.testing.expect(r.x >= area.x and r.x + r.w <= area.x + area.w and r.y + r.h <= area.h);
            const at = sidebar.hit(zones, r.x + 1, r.y + @divTrunc(r.h, 2)).?;
            switch (zone.target) {
                .toggle_hud, .undo_trash, .clear_alerts, .pane => {
                    try std.testing.expectEqual(zone.target, zones[at].target);
                    seen += 1;
                },
                else => {},
            }
        }
        try std.testing.expectEqual(@as(usize, 5), seen);
        try std.testing.expectEqual(@as(?usize, null), sidebar.hit(zones, 100, 100));
    }
    // Once dismissed the warning goes away; the counts stay.
    cards[0].has_alert = false;
    var calm: sidebar.TestFrame = undefined;
    calm.start();
    defer calm.deinit();
    try emitPanel(&calm.scene, area, &cards, &state, true);
    try std.testing.expect(calm.textY("Entendido") == null and calm.textY("5 permitidos · 1 bloqueo") != null);

    // Nothing is drawn past the edges of a small one.
    for ([_][2]i32{ .{ 0, 400 }, .{ 20, 400 }, .{ 320, 30 }, .{ 200, 130 }, .{ 320, 260 } }) |size| {
        var small: sidebar.TestFrame = undefined;
        small.start();
        defer small.deinit();
        try emitPanel(&small.scene, .{ .x = 0, .y = 0, .w = size[0], .h = size[1] }, &cards, &state, true);
        for (small.scene.marks.items) |mark| try std.testing.expect(mark.x >= 0 and mark.x <= size[0] and mark.y < size[1]);
    }
}

test "the panel says when receipts are off" {
    const state = HudState.init();
    var frame: sidebar.TestFrame = undefined;
    frame.start();
    defer frame.deinit();
    try emitPanel(&frame.scene, .{ .x = 0, .y = 0, .w = 320, .h = 700 }, &.{}, &state, false);
    try std.testing.expect(frame.textY("Apagados. Actívalos con --receipts") != null);
}

test "scroll clamps cleanly and makeArgvPreview preserves UTF-8 within 64 bytes" {
    var state = HudState.init();
    defer state.deinit(std.testing.allocator);

    state.scroll(10);
    try std.testing.expectEqual(@as(usize, 0), state.scroll_offset);
    state.scroll(std.math.minInt(i32));
    try std.testing.expectEqual(@as(usize, 0), state.scroll_offset);

    // 2-byte UTF-8 character 'é' repeated 40 times = 80 bytes -> truncated to 64 bytes (32 chars).
    const utf8_arg = "é" ** 40;
    const preview = try makeArgvPreview(std.testing.allocator, &.{ "echo", utf8_arg });
    defer std.testing.allocator.free(preview);
    try std.testing.expect(preview.len <= max_argv_preview_len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(preview));
}
