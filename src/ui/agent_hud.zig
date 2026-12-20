//! Toggleable Agent Telemetry & SHA-256 Receipt Audit HUD Drawer (M4).
//! Pure Zig 0.16 — zero C/SDL/GL/FreeType dependencies so standalone `zig test`
//! works cleanly in any headless environment.

const std = @import("std");
const types = @import("types.zig");
const gl_renderer = @import("gl_renderer.zig");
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
    mode_tag: []const u8,
    activity_tag: []const u8,
    rss_mib: u64,
    ok_count: u64,
    denied_count: u64,
    trash_count: u32,
    focused: bool,
    has_alert: bool,
};

pub const HudText = struct {
    x: i32,
    y: i32,
    max_w: i32,
    text: []u8,
    color: types.Rgba,
    bold: bool = false,

    pub fn freeTexts(allocator: std.mem.Allocator, list: *std.ArrayList(HudText)) void {
        for (list.items) |item| {
            allocator.free(item.text);
        }
        list.deinit(allocator);
        list.* = .empty;
    }
};

pub const HudHitTarget = union(enum) {
    none,
    close_btn,
    undo_trash_btn,
    clear_alert_btn,
    pane_card: u32,
};

const empty_rect: types.RectPx = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
const max_argv_preview_len: usize = 64;

const RawReceipt = struct {
    seq: u64 = 0,
    timestamp_ms: i64 = 0,
    argv: []const []const u8 = &.{},
    decision: []const u8 = "allow",
    reason: []const u8 = "",
    hash: []const u8 = "",
};

/// Bounded live receipt feed and computed action button geometry for the drawer.
pub const HudState = struct {
    pub const max_receipts: usize = 64;

    receipts: std.ArrayList(HudReceipt) = .empty,
    receipt_offset: u64 = 0,
    total_seen: u64 = 0,
    total_denied: u64 = 0,
    scroll_offset: usize = 0,
    close_btn: types.RectPx = empty_rect,
    undo_btn: types.RectPx = empty_rect,
    clear_btn: types.RectPx = empty_rect,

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
        self.close_btn = empty_rect;
        self.undo_btn = empty_rect;
        self.clear_btn = empty_rect;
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

    pub fn totalDenied(cards: []const PaneCard) u64 {
        var total: u64 = 0;
        for (cards) |card| {
            total +|= card.denied_count;
        }
        return total;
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

const DrawerLayout = struct {
    char_w: i32,
    line_h: i32,
    pad: i32,
    inner_x: i32,
    inner_w: i32,
    btn_h: i32,
    header_y: i32,
    summary_y: i32,
    header_divider_y: i32,
    alert_banner: types.RectPx,
    panes_label_y: i32,
    cards_start_y: i32,
    close_btn: types.RectPx,
    clear_btn: types.RectPx,
};

fn hasAnyAlert(cards: []const PaneCard, state: *const HudState) bool {
    if (state.total_denied > 0) return true;
    for (cards) |card| {
        if (card.has_alert or card.denied_count > 0) return true;
    }
    return false;
}

fn rectValid(rect: types.RectPx) bool {
    return rect.w > 0 and rect.h > 0;
}

fn countDigitsU32(value: u32) i32 {
    var v = value;
    var digits: i32 = 1;
    while (v >= 10) : (digits += 1) {
        v /= 10;
    }
    return digits;
}

fn computeCardHeight(card: PaneCard, line_h: i32, btn_h: i32) i32 {
    if (card.focused and card.trash_count > 0) {
        return line_h * 2 + btn_h + 16;
    }
    return line_h * 2 + 12;
}

fn computeUndoRect(card_rect: types.RectPx, trash_count: u32, char_w: i32, line_h: i32, btn_h: i32) types.RectPx {
    // "[Undo " (6) + digits + "]" (1) = 7 + digits
    const label_chars = 7 + countDigitsU32(trash_count);
    const max_w = @max(0, card_rect.w - 12);
    const w = @min(max_w, label_chars * char_w + 10);
    return .{
        .x = card_rect.x + 6,
        .y = card_rect.y + line_h * 2 + 10,
        .w = w,
        .h = btn_h,
    };
}

fn computeLayout(drawer_rect: types.RectPx, show_alert: bool, metrics: types.CellMetrics) DrawerLayout {
    const char_w: i32 = @max(1, @as(i32, metrics.width_px));
    const line_h: i32 = @max(1, @as(i32, metrics.height_px));
    const pad: i32 = @max(4, @divTrunc(char_w, 2));
    const inner_x = drawer_rect.x + pad;
    const inner_w = @max(0, drawer_rect.w - pad * 2);
    const btn_h = line_h + 4;

    var y = drawer_rect.y + pad;
    const header_y = y;
    const close_w = @min(inner_w, char_w * 3 + 8);
    const close_btn: types.RectPx = .{
        .x = drawer_rect.x + drawer_rect.w - pad - close_w,
        .y = header_y,
        .w = close_w,
        .h = btn_h,
    };

    y += btn_h + 2;
    const summary_y = y;
    y += line_h + pad;
    const header_divider_y = y;
    y += 1 + pad;

    var alert_banner = empty_rect;
    var clear_btn = empty_rect;
    if (show_alert and inner_w > 0) {
        const banner_h = btn_h + 8;
        alert_banner = .{
            .x = inner_x,
            .y = y,
            .w = inner_w,
            .h = banner_h,
        };
        const clear_w = @min(@max(0, inner_w - 8), char_w * 7 + 8);
        clear_btn = .{
            .x = alert_banner.x + alert_banner.w - 4 - clear_w,
            .y = alert_banner.y + 4,
            .w = clear_w,
            .h = btn_h,
        };
        y += banner_h + pad;
    }

    const panes_label_y = y;
    y += line_h + 4;

    return .{
        .char_w = char_w,
        .line_h = line_h,
        .pad = pad,
        .inner_x = inner_x,
        .inner_w = inner_w,
        .btn_h = btn_h,
        .header_y = header_y,
        .summary_y = summary_y,
        .header_divider_y = header_divider_y,
        .alert_banner = alert_banner,
        .panes_label_y = panes_label_y,
        .cards_start_y = y,
        .close_btn = close_btn,
        .clear_btn = clear_btn,
    };
}

fn pushText(
    allocator: std.mem.Allocator,
    texts: *std.ArrayList(HudText),
    x: i32,
    y: i32,
    max_w: i32,
    text: []u8,
    color: types.Rgba,
    bold: bool,
) !void {
    if (max_w <= 0) {
        allocator.free(text);
        return;
    }
    errdefer allocator.free(text);
    try texts.append(allocator, .{
        .x = x,
        .y = y,
        .max_w = max_w,
        .text = text,
        .color = color,
        .bold = bold,
    });
}

fn modeBadgeColor(mode_tag: []const u8, theme: *const types.ThemeColors) types.Rgba {
    if (std.mem.eql(u8, mode_tag, "RO")) return theme.ansi[4];
    if (std.mem.eql(u8, mode_tag, "SAFE")) return theme.warn_amber;
    if (std.mem.eql(u8, mode_tag, "DEV")) return theme.ansi[5];
    return theme.divider_focused;
}

/// Emits solid quads and text overlays for the Agent HUD side drawer and updates
/// the clickable action button rects stored in `state`.
pub fn emitDrawer(
    allocator: std.mem.Allocator,
    batch: *gl_renderer.RenderBatch,
    texts: *std.ArrayList(HudText),
    drawer_rect: types.RectPx,
    cards: []const PaneCard,
    state: *HudState,
    theme: *const types.ThemeColors,
    metrics: types.CellMetrics,
) !void {
    state.close_btn = empty_rect;
    state.undo_btn = empty_rect;
    state.clear_btn = empty_rect;

    if (drawer_rect.w <= 0 or drawer_rect.h <= 0) return;

    const show_alert = hasAnyAlert(cards, state);
    const layout = computeLayout(drawer_rect, show_alert, metrics);
    const drawer_bottom = drawer_rect.y + drawer_rect.h;
    const muted_fg = theme.ansi[7];

    // Background and 1px left border.
    try batch.pushSolid(allocator, drawer_rect, theme.sidebar_bg);
    try batch.pushSolid(allocator, .{
        .x = drawer_rect.x,
        .y = drawer_rect.y,
        .w = 1,
        .h = drawer_rect.h,
    }, theme.divider);

    // Header title + [X] close button.
    state.close_btn = layout.close_btn;
    const title_max_w = @max(0, layout.close_btn.x - layout.inner_x - layout.pad);
    try pushText(
        allocator,
        texts,
        layout.inner_x,
        layout.header_y + 2,
        title_max_w,
        try allocator.dupe(u8, "AGENT HUD"),
        theme.fg,
        true,
    );

    if (rectValid(layout.close_btn)) {
        try batch.pushSolid(allocator, layout.close_btn, types.Rgba.fromHex(0x21262D));
        try batch.pushSplitBorder(allocator, layout.close_btn, 1, theme.divider);
        try pushText(
            allocator,
            texts,
            layout.close_btn.x + 4,
            layout.close_btn.y + 2,
            @max(0, layout.close_btn.w - 8),
            try allocator.dupe(u8, "[X]"),
            theme.fg,
            true,
        );
    }

    // Aggregate pane count & RSS summary.
    const rss_total = HudState.totalRssMib(cards);
    const plural = if (cards.len == 1) "" else "s";
    const summary_text = try std.fmt.allocPrint(allocator, "{d} pane{s} · {d}M", .{
        cards.len,
        plural,
        rss_total,
    });
    try pushText(
        allocator,
        texts,
        layout.inner_x,
        layout.summary_y,
        layout.inner_w,
        summary_text,
        muted_fg,
        false,
    );

    if (layout.header_divider_y < drawer_bottom) {
        try batch.pushSolid(allocator, .{
            .x = drawer_rect.x,
            .y = layout.header_divider_y,
            .w = drawer_rect.w,
            .h = 1,
        }, theme.divider);
    }

    // Prominent red alert banner when any pane has an alert or policy denials exist.
    if (show_alert and rectValid(layout.alert_banner) and layout.alert_banner.y < drawer_bottom) {
        state.clear_btn = layout.clear_btn;
        try batch.pushSolid(allocator, layout.alert_banner, theme.alert_red.withAlpha(48));
        try batch.pushSplitBorder(allocator, layout.alert_banner, 1, theme.alert_red);
        try batch.pushSolid(allocator, .{
            .x = layout.alert_banner.x,
            .y = layout.alert_banner.y,
            .w = @min(3, layout.alert_banner.w),
            .h = layout.alert_banner.h,
        }, theme.alert_red);

        const card_denied = HudState.totalDenied(cards);
        const denied_total = if (card_denied > 0) card_denied else state.total_denied;
        const alert_msg = if (denied_total > 0)
            try std.fmt.allocPrint(allocator, "ALERT: {d} denied", .{denied_total})
        else
            try allocator.dupe(u8, "ALERT: policy deny");
        const alert_text_w = @max(0, layout.clear_btn.x - (layout.alert_banner.x + 8) - 4);
        try pushText(
            allocator,
            texts,
            layout.alert_banner.x + 8,
            layout.alert_banner.y + 6,
            alert_text_w,
            alert_msg,
            theme.alert_red,
            true,
        );

        if (rectValid(layout.clear_btn)) {
            try batch.pushSolid(allocator, layout.clear_btn, theme.alert_red);
            try pushText(
                allocator,
                texts,
                layout.clear_btn.x + 4,
                layout.clear_btn.y + 2,
                @max(0, layout.clear_btn.w - 8),
                try allocator.dupe(u8, "[Clear]"),
                theme.ansi[15],
                true,
            );
        }
    }

    // Per-pane cards.
    if (layout.panes_label_y < drawer_bottom) {
        try pushText(
            allocator,
            texts,
            layout.inner_x,
            layout.panes_label_y,
            layout.inner_w,
            try allocator.dupe(u8, "PANES"),
            muted_fg,
            true,
        );
    }

    var y = layout.cards_start_y;
    const card_gap: i32 = @max(4, @divTrunc(layout.pad, 2));
    for (cards) |card| {
        if (y >= drawer_bottom) break;
        const card_h = computeCardHeight(card, layout.line_h, layout.btn_h);
        const card_rect: types.RectPx = .{
            .x = layout.inner_x,
            .y = y,
            .w = layout.inner_w,
            .h = card_h,
        };
        const card_bg = if (card.focused) types.Rgba.fromHex(0x161B22) else types.Rgba.fromHex(0x10151C);
        const border_color = if (card.has_alert)
            theme.alert_red
        else if (card.focused)
            theme.divider_focused
        else
            theme.divider;

        if (rectValid(card_rect)) {
            try batch.pushSolid(allocator, card_rect, card_bg);
            try batch.pushSplitBorder(allocator, card_rect, 1, border_color);

            // Shield badge (RO / SAFE / DEV).
            const badge_color = modeBadgeColor(card.mode_tag, theme);
            const badge_w = @min(@max(0, card_rect.w - 12), @as(i32, @intCast(card.mode_tag.len)) * layout.char_w + 8);
            const badge_rect: types.RectPx = .{
                .x = card_rect.x + 6,
                .y = card_rect.y + 4,
                .w = badge_w,
                .h = layout.line_h + 2,
            };
            if (rectValid(badge_rect)) {
                try batch.pushSolid(allocator, badge_rect, badge_color.withAlpha(56));
                try pushText(
                    allocator,
                    texts,
                    badge_rect.x + 4,
                    badge_rect.y + 1,
                    @max(0, badge_rect.w - 8),
                    try allocator.dupe(u8, card.mode_tag),
                    badge_color,
                    true,
                );
            }

            // Pane title.
            const title_x = badge_rect.x + badge_rect.w + 6;
            const title_w = @max(0, card_rect.x + card_rect.w - 6 - title_x);
            try pushText(
                allocator,
                texts,
                title_x,
                card_rect.y + 5,
                title_w,
                try allocator.dupe(u8, card.title),
                theme.fg,
                card.focused,
            );

            // Telemetry line.
            const stats_text = try std.fmt.allocPrint(allocator, "{s} · {d}M · ok:{d} · deny:{d}", .{
                card.activity_tag,
                card.rss_mib,
                card.ok_count,
                card.denied_count,
            });
            const stats_color = if (card.has_alert or card.denied_count > 0) theme.alert_red else muted_fg;
            try pushText(
                allocator,
                texts,
                card_rect.x + 6,
                card_rect.y + layout.line_h + 8,
                @max(0, card_rect.w - 12),
                stats_text,
                stats_color,
                false,
            );

            // Highlighted [Undo N] button when focused pane has recoverable trash items.
            if (card.focused and card.trash_count > 0) {
                const undo_rect = computeUndoRect(card_rect, card.trash_count, layout.char_w, layout.line_h, layout.btn_h);
                if (rectValid(undo_rect)) {
                    state.undo_btn = undo_rect;
                    try batch.pushSolid(allocator, undo_rect, theme.warn_amber.withAlpha(64));
                    try batch.pushSplitBorder(allocator, undo_rect, 1, theme.warn_amber);
                    const undo_label = try std.fmt.allocPrint(allocator, "[Undo {d}]", .{card.trash_count});
                    try pushText(
                        allocator,
                        texts,
                        undo_rect.x + 4,
                        undo_rect.y + 2,
                        @max(0, undo_rect.w - 8),
                        undo_label,
                        theme.warn_amber,
                        true,
                    );
                }
            }
        }

        y += card_h + card_gap;
    }

    // Section divider & header for live SHA-256 receipt feed.
    if (y + layout.line_h >= drawer_bottom) return;
    y += @max(2, @divTrunc(card_gap, 2));
    try batch.pushSolid(allocator, .{
        .x = drawer_rect.x,
        .y = y,
        .w = drawer_rect.w,
        .h = 1,
    }, theme.divider);
    y += 1 + layout.pad;

    if (y < drawer_bottom) {
        try pushText(
            allocator,
            texts,
            layout.inner_x,
            y,
            layout.inner_w,
            try std.fmt.allocPrint(allocator, "RECEIPTS ({d})", .{state.total_seen}),
            muted_fg,
            true,
        );
        y += layout.line_h + 4;
    }

    if (state.receipts.items.len == 0) {
        if (y < drawer_bottom) {
            try pushText(
                allocator,
                texts,
                layout.inner_x,
                y,
                layout.inner_w,
                try allocator.dupe(u8, "No receipts yet"),
                muted_fg,
                false,
            );
        }
        return;
    }

    // Reverse-chronological (newest first) receipt entries.
    const start_skip = @min(state.scroll_offset, state.receipts.items.len - 1);
    const entry_h = layout.line_h * 2 + 6;
    var rev_idx: usize = state.receipts.items.len - start_skip;
    while (rev_idx > 0) : (rev_idx -= 1) {
        if (y + layout.line_h > drawer_bottom) break;
        const receipt = &state.receipts.items[rev_idx - 1];
        const is_deny = receipt.decision == .deny;
        const tag = if (is_deny) "[DENY]" else "[OK]";
        const tag_color = if (is_deny) theme.alert_red else theme.ok_green;
        const tag_w = @min(layout.inner_w, @as(i32, @intCast(tag.len)) * layout.char_w + 4);

        try pushText(
            allocator,
            texts,
            layout.inner_x,
            y + 1,
            tag_w,
            try allocator.dupe(u8, tag),
            tag_color,
            true,
        );

        const meta_x = layout.inner_x + tag_w + 4;
        const meta_w = @max(0, layout.inner_x + layout.inner_w - meta_x);
        const meta_text = try std.fmt.allocPrint(allocator, "#{d} {s}", .{
            receipt.seq,
            receipt.hash_short,
        });
        try pushText(
            allocator,
            texts,
            meta_x,
            y + 1,
            meta_w,
            meta_text,
            muted_fg,
            false,
        );

        const detail_text = if (is_deny and receipt.reason.len > 0 and receipt.argv_preview.len > 0)
            try std.fmt.allocPrint(allocator, "{s} ({s})", .{ receipt.argv_preview, receipt.reason })
        else if (is_deny and receipt.reason.len > 0)
            try allocator.dupe(u8, receipt.reason)
        else
            try allocator.dupe(u8, receipt.argv_preview);
        const detail_color = if (is_deny) theme.alert_red else theme.fg;
        try pushText(
            allocator,
            texts,
            layout.inner_x,
            y + layout.line_h + 2,
            layout.inner_w,
            detail_text,
            detail_color,
            false,
        );

        const sep_y = y + entry_h - 1;
        if (sep_y < drawer_bottom) {
            try batch.pushSolid(allocator, .{
                .x = layout.inner_x,
                .y = sep_y,
                .w = layout.inner_w,
                .h = 1,
            }, theme.divider.withAlpha(120));
        }

        y += entry_h + 2;
    }
}

/// Returns which interactive element inside the drawer contains `(x_px, y_px)`.
pub fn hitTest(
    state: *const HudState,
    drawer_rect: types.RectPx,
    cards: []const PaneCard,
    metrics: types.CellMetrics,
    x_px: i32,
    y_px: i32,
) HudHitTarget {
    if (!rectValid(drawer_rect) or !drawer_rect.contains(x_px, y_px)) return .none;
    if (rectValid(state.close_btn) and state.close_btn.contains(x_px, y_px)) return .close_btn;
    if (rectValid(state.clear_btn) and state.clear_btn.contains(x_px, y_px)) return .clear_alert_btn;
    if (rectValid(state.undo_btn) and state.undo_btn.contains(x_px, y_px)) return .undo_trash_btn;

    const show_alert = hasAnyAlert(cards, state);
    const layout = computeLayout(drawer_rect, show_alert, metrics);
    const drawer_bottom = drawer_rect.y + drawer_rect.h;
    const card_gap: i32 = @max(4, @divTrunc(layout.pad, 2));

    var y = layout.cards_start_y;
    for (cards) |card| {
        if (y >= drawer_bottom) break;
        const card_h = computeCardHeight(card, layout.line_h, layout.btn_h);
        const card_rect: types.RectPx = .{
            .x = layout.inner_x,
            .y = y,
            .w = layout.inner_w,
            .h = card_h,
        };
        if (rectValid(card_rect) and card_rect.contains(x_px, y_px)) {
            return .{ .pane_card = card.pane_id };
        }
        y += card_h + card_gap;
    }
    return .none;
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

fn testMetrics() types.CellMetrics {
    return .{
        .width_px = 8,
        .height_px = 16,
        .ascender_px = 12,
        .descender_px = -4,
        .underline_pos_px = 1,
        .underline_thickness_px = 1,
    };
}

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

fn findText(texts: []const HudText, needle: []const u8) ?usize {
    for (texts, 0..) |item, idx| {
        if (std.mem.indexOf(u8, item.text, needle) != null) return idx;
    }
    return null;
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

test "totalRssMib and totalDenied aggregate across multiple PaneCards" {
    const cards = [_]PaneCard{
        .{ .pane_id = 1, .title = "codex", .mode_tag = "SAFE", .activity_tag = "working", .rss_mib = 42, .ok_count = 10, .denied_count = 1, .trash_count = 2, .focused = true, .has_alert = true },
        .{ .pane_id = 2, .title = "shell", .mode_tag = "RO", .activity_tag = "idle", .rss_mib = 100, .ok_count = 3, .denied_count = 0, .trash_count = 0, .focused = false, .has_alert = false },
        .{ .pane_id = 3, .title = "build", .mode_tag = "DEV", .activity_tag = "waiting", .rss_mib = 256, .ok_count = 7, .denied_count = 4, .trash_count = 0, .focused = false, .has_alert = false },
    };
    try std.testing.expectEqual(@as(u64, 398), HudState.totalRssMib(&cards));
    try std.testing.expectEqual(@as(u64, 5), HudState.totalDenied(&cards));
    try std.testing.expectEqual(@as(u64, 0), HudState.totalRssMib(&.{}));
    try std.testing.expectEqual(@as(u64, 0), HudState.totalDenied(&.{}));
}

test "emitDrawer renders chrome, alert banner, cards, undo button, newest-first receipts and hitTest matches" {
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

    const cards = [_]PaneCard{
        .{ .pane_id = 10, .title = "codex", .mode_tag = "SAFE", .activity_tag = "working", .rss_mib = 80, .ok_count = 5, .denied_count = 1, .trash_count = 3, .focused = true, .has_alert = true },
        .{ .pane_id = 20, .title = "tests", .mode_tag = "DEV", .activity_tag = "idle", .rss_mib = 62, .ok_count = 9, .denied_count = 0, .trash_count = 0, .focused = false, .has_alert = false },
    };

    const theme = types.ThemeColors{};
    const metrics = testMetrics();
    var batch = gl_renderer.RenderBatch.init();
    defer batch.deinit(std.testing.allocator);
    var texts: std.ArrayList(HudText) = .empty;
    defer HudText.freeTexts(std.testing.allocator, &texts);

    // Zero-size drawer is a no-op.
    try emitDrawer(std.testing.allocator, &batch, &texts, .{ .x = 0, .y = 0, .w = 0, .h = 400 }, &cards, &state, &theme, metrics);
    try std.testing.expectEqual(@as(usize, 0), batch.solids.items.len);
    try std.testing.expectEqual(@as(usize, 0), texts.items.len);

    // Full drawer render.
    const drawer_rect: types.RectPx = .{ .x = 600, .y = 0, .w = 320, .h = 700 };
    try emitDrawer(std.testing.allocator, &batch, &texts, drawer_rect, &cards, &state, &theme, metrics);

    try std.testing.expect(batch.solids.items.len > 0);
    try std.testing.expect(findText(texts.items, "AGENT HUD") != null);
    try std.testing.expect(findText(texts.items, "2 panes · 142M") != null);
    try std.testing.expect(findText(texts.items, "[X]") != null);
    try std.testing.expect(findText(texts.items, "ALERT: 1 denied") != null);
    try std.testing.expect(findText(texts.items, "[Clear]") != null);
    try std.testing.expect(findText(texts.items, "SAFE") != null);
    try std.testing.expect(findText(texts.items, "DEV") != null);
    try std.testing.expect(findText(texts.items, "[Undo 3]") != null);

    // Verify newest-first ordering in the receipt feed.
    const idx_deny = findText(texts.items, "[DENY]") orelse return error.MissingDenyTag;
    const idx_ok = findText(texts.items, "[OK]") orelse return error.MissingOkTag;
    try std.testing.expect(idx_deny < idx_ok);
    try std.testing.expectEqual(theme.alert_red, texts.items[idx_deny].color);
    try std.testing.expectEqual(theme.ok_green, texts.items[idx_ok].color);
    try std.testing.expect(findText(texts.items, "ffff9999eeee") != null);
    try std.testing.expect(findText(texts.items, "aaaa1111bbbb") != null);

    // Hit-test action buttons and pane cards.
    try std.testing.expectEqual(
        HudHitTarget.close_btn,
        hitTest(&state, drawer_rect, &cards, metrics, state.close_btn.x + 2, state.close_btn.y + 2),
    );
    try std.testing.expectEqual(
        HudHitTarget.clear_alert_btn,
        hitTest(&state, drawer_rect, &cards, metrics, state.clear_btn.x + 2, state.clear_btn.y + 2),
    );
    try std.testing.expectEqual(
        HudHitTarget.undo_trash_btn,
        hitTest(&state, drawer_rect, &cards, metrics, state.undo_btn.x + 2, state.undo_btn.y + 2),
    );
    try std.testing.expectEqual(
        HudHitTarget{ .pane_card = 10 },
        hitTest(&state, drawer_rect, &cards, metrics, state.undo_btn.x + 2, state.undo_btn.y - 10),
    );
    try std.testing.expectEqual(
        HudHitTarget{ .pane_card = 20 },
        hitTest(&state, drawer_rect, &cards, metrics, drawer_rect.x + 20, state.undo_btn.y + state.undo_btn.h + 24),
    );
    // Outside drawer returns .none.
    try std.testing.expectEqual(
        HudHitTarget.none,
        hitTest(&state, drawer_rect, &cards, metrics, 100, 100),
    );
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
