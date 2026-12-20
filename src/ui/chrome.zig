//! Customizable Zero-Top-Tabs chrome layout, click hit-testing, and GPU quad/text emitter (M4).
//! Pure Zig 0.16 — zero C/SDL/OpenGL/FreeType dependencies.

const std = @import("std");
const types = @import("types.zig");
const gl_renderer = @import("gl_renderer.zig");

pub const TabPosition = enum {
    sidebar_left,
    sidebar_right,
    bottom,
    hidden,
};

pub const WorkspaceItem = struct {
    id: u32,
    name: []const u8,
    pane_count: usize,
    active: bool,
    has_alert: bool,
    mode_tag: []const u8,
    activity_tag: []const u8,
    rss_mib: u64,
    denied_count: u64,
    trash_count: u32,
};

pub const StatusBarInfo = struct {
    mode_tag: []const u8,
    cwd_short: []const u8,
    git_branch: []const u8,
    rss_mib: u64,
    ok_count: u64,
    denied_count: u64,
    trash_count: u32,
    has_alert: bool,
    hud_open: bool,
    layout_name: []const u8,
};

pub const ChromeText = struct {
    x: i32,
    y: i32,
    max_w: i32,
    text: []u8,
    color: types.Rgba,
    bold: bool = false,
};

pub fn freeTexts(allocator: std.mem.Allocator, list: *std.ArrayList(ChromeText)) void {
    for (list.items) |entry| {
        allocator.free(entry.text);
    }
    list.deinit(allocator);
    list.* = .empty;
}

pub const ChromeLayout = struct {
    tab_position: TabPosition,
    sidebar_rect: types.RectPx,
    bottom_tabs_rect: types.RectPx,
    status_bar_rect: types.RectPx,
    hud_rect: types.RectPx,
    content_rect: types.RectPx,
    new_ws_btn: types.RectPx,
    palette_btn: types.RectPx,
    hud_btn: types.RectPx,
    undo_btn: types.RectPx,
    layout_btn: types.RectPx,
};

pub const HitTarget = union(enum) {
    none,
    content,
    workspace: u32,
    new_workspace,
    open_palette,
    toggle_hud,
    undo_trash,
    cycle_layout,
};

const empty_rect = types.RectPx{ .x = 0, .y = 0, .w = 0, .h = 0 };
const min_content_w: i32 = 64;
const min_content_h: i32 = 32;
const btn_gap: i32 = 4;
const pad_x: i32 = 6;
const row_gap: i32 = 2;
const chip_gap: i32 = 4;

fn cellW(metrics: types.CellMetrics) i32 {
    return @max(1, @as(i32, metrics.width_px));
}

fn cellH(metrics: types.CellMetrics) i32 {
    return @max(1, @as(i32, metrics.height_px));
}

fn sidebarHeaderHeight(metrics: types.CellMetrics) i32 {
    return cellH(metrics) + 10;
}

fn sidebarFooterHeight(metrics: types.CellMetrics) i32 {
    return cellH(metrics) + 10;
}

fn sidebarRowHeight(metrics: types.CellMetrics) i32 {
    return cellH(metrics) * 2 + 6;
}

fn statusBarHeight(metrics: types.CellMetrics) i32 {
    return cellH(metrics) + 8;
}

fn bottomTabsHeight(metrics: types.CellMetrics) i32 {
    return cellH(metrics) + 10;
}

fn hasArea(r: types.RectPx) bool {
    return r.w > 0 and r.h > 0;
}

fn placeRightBtn(cursor_x: *i32, min_x: i32, y: i32, h: i32, desired_w: i32, gap: i32) types.RectPx {
    if (h <= 0 or cursor_x.* <= min_x) return empty_rect;
    const avail = cursor_x.* - min_x;
    if (avail < 16) return empty_rect;
    const w = @min(desired_w, avail);
    const x = cursor_x.* - w;
    cursor_x.* = x - gap;
    return .{ .x = x, .y = y, .w = w, .h = h };
}

fn placeRightStatusButtons(
    layout: *ChromeLayout,
    bar: types.RectPx,
    cw: i32,
    include_tab_actions: bool,
) void {
    if (!hasArea(bar)) return;
    const btn_v_pad: i32 = if (bar.h >= 20) 3 else 1;
    const btn_h = @max(1, bar.h - btn_v_pad * 2);
    const btn_y = bar.y + btn_v_pad;
    const min_x = bar.x + pad_x;
    var cursor_x = bar.x + bar.w - pad_x;

    const layout_w = @max(48, cw * 6 + 12);
    const undo_w = @max(66, cw * 8 + 12);
    const hud_w = @max(38, cw * 3 + 12);

    layout.layout_btn = placeRightBtn(&cursor_x, min_x, btn_y, btn_h, layout_w, btn_gap);
    layout.undo_btn = placeRightBtn(&cursor_x, min_x, btn_y, btn_h, undo_w, btn_gap);
    layout.hud_btn = placeRightBtn(&cursor_x, min_x, btn_y, btn_h, hud_w, btn_gap);

    if (include_tab_actions) {
        const cmd_w = @max(38, cw * 3 + 12);
        const new_w = @max(28, cw * 2 + 10);
        layout.palette_btn = placeRightBtn(&cursor_x, min_x, btn_y, btn_h, cmd_w, btn_gap);
        layout.new_ws_btn = placeRightBtn(&cursor_x, min_x, btn_y, btn_h, new_w, btn_gap);
    }
}

/// Computes the exact non-overlapping chrome layout with ZERO top tabs (`content_rect.y == 0` in all modes).
pub fn computeLayout(
    win_w: i32,
    win_h: i32,
    tab_pos: TabPosition,
    sidebar_width_px: u16,
    status_bar_bottom: bool,
    hud_open: bool,
    hud_width_px: u16,
    metrics: types.CellMetrics,
) ChromeLayout {
    const safe_w = @max(0, win_w);
    const safe_h = @max(0, win_h);
    const cw = cellW(metrics);

    var layout = ChromeLayout{
        .tab_position = tab_pos,
        .sidebar_rect = empty_rect,
        .bottom_tabs_rect = empty_rect,
        .status_bar_rect = empty_rect,
        .hud_rect = empty_rect,
        .content_rect = .{ .x = 0, .y = 0, .w = safe_w, .h = safe_h },
        .new_ws_btn = empty_rect,
        .palette_btn = empty_rect,
        .hud_btn = empty_rect,
        .undo_btn = empty_rect,
        .layout_btn = empty_rect,
    };

    if (tab_pos == .hidden) {
        return layout;
    }

    const avail_w_chrome = if (safe_w >= min_content_w) safe_w - min_content_w else 0;
    const avail_h_chrome = if (safe_h >= min_content_h) safe_h - min_content_h else 0;

    // Optional bottom status bar.
    const sb_bar_h: i32 = if (status_bar_bottom)
        @min(statusBarHeight(metrics), avail_h_chrome)
    else
        0;
    if (sb_bar_h > 0) {
        layout.status_bar_rect = .{
            .x = 0,
            .y = safe_h - sb_bar_h,
            .w = safe_w,
            .h = sb_bar_h,
        };
    }

    const body_h = safe_h - sb_bar_h;
    const rem_h_chrome = @max(0, avail_h_chrome - sb_bar_h);

    switch (tab_pos) {
        .hidden => unreachable,
        .sidebar_left, .sidebar_right => {
            const side_w = @min(@as(i32, sidebar_width_px), avail_w_chrome);
            const hud_w = if (hud_open)
                @min(@as(i32, hud_width_px), @max(0, avail_w_chrome - side_w))
            else
                0;
            const content_w = @max(0, safe_w - side_w - hud_w);

            if (tab_pos == .sidebar_left) {
                if (side_w > 0 and body_h > 0) {
                    layout.sidebar_rect = .{ .x = 0, .y = 0, .w = side_w, .h = body_h };
                }
                layout.content_rect = .{ .x = side_w, .y = 0, .w = content_w, .h = body_h };
                if (hud_w > 0 and body_h > 0) {
                    layout.hud_rect = .{ .x = side_w + content_w, .y = 0, .w = hud_w, .h = body_h };
                }
            } else {
                layout.content_rect = .{ .x = 0, .y = 0, .w = content_w, .h = body_h };
                if (hud_w > 0 and body_h > 0) {
                    layout.hud_rect = .{ .x = content_w, .y = 0, .w = hud_w, .h = body_h };
                }
                if (side_w > 0 and body_h > 0) {
                    layout.sidebar_rect = .{ .x = content_w + hud_w, .y = 0, .w = side_w, .h = body_h };
                }
            }

            // Place sidebar header (+ New) and footer (Cmd) buttons inside sidebar_rect.
            if (hasArea(layout.sidebar_rect)) {
                const header_h = @min(sidebarHeaderHeight(metrics), layout.sidebar_rect.h);
                const btn_v_pad: i32 = if (header_h >= 20) 3 else 1;
                const btn_h = @max(1, header_h - btn_v_pad * 2);
                const new_w = @max(58, cw * 6 + 16);
                var hdr_cursor = layout.sidebar_rect.x + layout.sidebar_rect.w - pad_x;
                layout.new_ws_btn = placeRightBtn(
                    &hdr_cursor,
                    layout.sidebar_rect.x + pad_x,
                    layout.sidebar_rect.y + btn_v_pad,
                    btn_h,
                    new_w,
                    btn_gap,
                );

                const footer_h = sidebarFooterHeight(metrics);
                if (layout.sidebar_rect.h >= header_h + footer_h) {
                    const fy = layout.sidebar_rect.y + layout.sidebar_rect.h - footer_h;
                    const f_pad: i32 = if (footer_h >= 20) 3 else 1;
                    const fh = @max(1, footer_h - f_pad * 2);
                    const fw = @max(0, layout.sidebar_rect.w - pad_x * 2);
                    if (fw >= 24) {
                        layout.palette_btn = .{
                            .x = layout.sidebar_rect.x + pad_x,
                            .y = fy + f_pad,
                            .w = fw,
                            .h = fh,
                        };
                    }
                }
            }

            // Place status bar right-aligned buttons (HUD, Undo, Layout).
            placeRightStatusButtons(&layout, layout.status_bar_rect, cw, false);
        },
        .bottom => {
            const bt_h = @min(bottomTabsHeight(metrics), rem_h_chrome);
            const content_h = @max(0, body_h - bt_h);
            const hud_w = if (hud_open) @min(@as(i32, hud_width_px), avail_w_chrome) else 0;
            const content_w = @max(0, safe_w - hud_w);

            layout.content_rect = .{ .x = 0, .y = 0, .w = content_w, .h = content_h };
            if (hud_w > 0 and content_h > 0) {
                layout.hud_rect = .{ .x = content_w, .y = 0, .w = hud_w, .h = content_h };
            }
            if (bt_h > 0) {
                layout.bottom_tabs_rect = .{
                    .x = 0,
                    .y = content_h,
                    .w = safe_w,
                    .h = bt_h,
                };
            }

            if (hasArea(layout.status_bar_rect)) {
                // Status bar carries HUD / Undo / Layout; bottom rail carries + / Cmd.
                placeRightStatusButtons(&layout, layout.status_bar_rect, cw, false);
                if (hasArea(layout.bottom_tabs_rect)) {
                    const bar = layout.bottom_tabs_rect;
                    const btn_v_pad: i32 = if (bar.h >= 20) 3 else 1;
                    const btn_h = @max(1, bar.h - btn_v_pad * 2);
                    const btn_y = bar.y + btn_v_pad;
                    const min_x = bar.x + pad_x;
                    var cursor_x = bar.x + bar.w - pad_x;
                    const cmd_w = @max(38, cw * 3 + 12);
                    const new_w = @max(28, cw * 2 + 10);
                    layout.palette_btn = placeRightBtn(&cursor_x, min_x, btn_y, btn_h, cmd_w, btn_gap);
                    layout.new_ws_btn = placeRightBtn(&cursor_x, min_x, btn_y, btn_h, new_w, btn_gap);
                }
            } else if (hasArea(layout.bottom_tabs_rect)) {
                placeRightStatusButtons(&layout, layout.bottom_tabs_rect, cw, true);
            }
        },
    }

    return layout;
}

/// Returns the scrollable/clippable rect reserved exclusively for workspace items.
fn workspaceListRect(layout: *const ChromeLayout, metrics: types.CellMetrics) types.RectPx {
    switch (layout.tab_position) {
        .hidden => return empty_rect,
        .sidebar_left, .sidebar_right => {
            if (!hasArea(layout.sidebar_rect)) return empty_rect;
            const header_h = @min(sidebarHeaderHeight(metrics), layout.sidebar_rect.h);
            const top = layout.sidebar_rect.y + header_h + 2;
            const footer_top = if (hasArea(layout.palette_btn))
                layout.palette_btn.y - 4
            else
                layout.sidebar_rect.y + layout.sidebar_rect.h - 2;
            if (footer_top <= top) return empty_rect;
            return .{
                .x = layout.sidebar_rect.x,
                .y = top,
                .w = layout.sidebar_rect.w,
                .h = footer_top - top,
            };
        },
        .bottom => {
            if (!hasArea(layout.bottom_tabs_rect)) return empty_rect;
            var right_limit = layout.bottom_tabs_rect.x + layout.bottom_tabs_rect.w - pad_x;
            inline for (.{ layout.new_ws_btn, layout.palette_btn, layout.hud_btn, layout.undo_btn, layout.layout_btn }) |btn| {
                if (hasArea(btn) and btn.y >= layout.bottom_tabs_rect.y and btn.y < layout.bottom_tabs_rect.y + layout.bottom_tabs_rect.h) {
                    right_limit = @min(right_limit, btn.x - btn_gap);
                }
            }
            const left = layout.bottom_tabs_rect.x + pad_x;
            if (right_limit <= left) return empty_rect;
            return .{
                .x = left,
                .y = layout.bottom_tabs_rect.y,
                .w = right_limit - left,
                .h = layout.bottom_tabs_rect.h,
            };
        },
    }
}

fn chipWidthForItem(item: WorkspaceItem, metrics: types.CellMetrics) i32 {
    const cw = cellW(metrics);
    const name_len: i32 = @intCast(@min(item.name.len, 18));
    const count_chars: i32 = if (item.pane_count >= 100) 4 else if (item.pane_count >= 10) 3 else 2;
    // dot (8) + gap (5) + name + " N" + horizontal padding (14)
    return @max(64, 8 + 5 + (name_len + count_chars) * cw + 14);
}

/// Computes the exact clickable & drawable rectangle for workspace `items[index]`.
/// Shared between `hitTest` and `emitChrome` so coordinates are guaranteed identical.
pub fn workspaceItemRect(
    layout: *const ChromeLayout,
    items: []const WorkspaceItem,
    index: usize,
    metrics: types.CellMetrics,
) types.RectPx {
    if (index >= items.len) return empty_rect;
    const list_rect = workspaceListRect(layout, metrics);
    if (!hasArea(list_rect)) return empty_rect;

    switch (layout.tab_position) {
        .hidden => return empty_rect,
        .sidebar_left, .sidebar_right => {
            const row_h = sidebarRowHeight(metrics);
            const y = list_rect.y + @as(i32, @intCast(index)) * (row_h + row_gap);
            const list_bottom = list_rect.y + list_rect.h;
            if (y >= list_bottom) return empty_rect;
            const h = @min(row_h, list_bottom - y);
            const w = list_rect.w - pad_x * 2;
            if (w <= 0 or h <= 0) return empty_rect;
            return .{
                .x = list_rect.x + pad_x,
                .y = y,
                .w = w,
                .h = h,
            };
        },
        .bottom => {
            const v_pad: i32 = if (list_rect.h >= 20) 3 else 1;
            const h = @max(1, list_rect.h - v_pad * 2);
            const y = list_rect.y + v_pad;
            const max_x = list_rect.x + list_rect.w;
            var x = list_rect.x;
            for (items[0..index]) |prev| {
                x += chipWidthForItem(prev, metrics) + chip_gap;
                if (x >= max_x) return empty_rect;
            }
            const remaining = max_x - x;
            if (remaining < 24) return empty_rect;
            const w = @min(chipWidthForItem(items[index], metrics), remaining);
            return .{ .x = x, .y = y, .w = w, .h = h };
        },
    }
}

/// Resolves a pixel click coordinate to a chrome action button, workspace item, or terminal content.
pub fn hitTest(
    layout: *const ChromeLayout,
    items: []const WorkspaceItem,
    metrics: types.CellMetrics,
    x_px: i32,
    y_px: i32,
) HitTarget {
    if (layout.tab_position == .hidden) {
        if (hasArea(layout.content_rect) and layout.content_rect.contains(x_px, y_px)) return .content;
        return .none;
    }

    if (hasArea(layout.new_ws_btn) and layout.new_ws_btn.contains(x_px, y_px)) return .new_workspace;
    if (hasArea(layout.palette_btn) and layout.palette_btn.contains(x_px, y_px)) return .open_palette;
    if (hasArea(layout.hud_btn) and layout.hud_btn.contains(x_px, y_px)) return .toggle_hud;
    if (hasArea(layout.undo_btn) and layout.undo_btn.contains(x_px, y_px)) return .undo_trash;
    if (hasArea(layout.layout_btn) and layout.layout_btn.contains(x_px, y_px)) return .cycle_layout;

    for (items, 0..) |item, i| {
        const r = workspaceItemRect(layout, items, i, metrics);
        if (hasArea(r) and r.contains(x_px, y_px)) {
            return .{ .workspace = item.id };
        }
    }

    if (hasArea(layout.content_rect) and layout.content_rect.contains(x_px, y_px)) return .content;
    return .none;
}

fn modeColor(mode_tag: []const u8, has_alert: bool, theme: *const types.ThemeColors) types.Rgba {
    if (has_alert) return theme.alert_red;
    if (std.mem.eql(u8, mode_tag, "RO")) return theme.ok_green;
    if (std.mem.eql(u8, mode_tag, "SAFE")) return theme.warn_amber;
    if (std.mem.eql(u8, mode_tag, "DEV")) return theme.divider_focused;
    return theme.ansi[4];
}

fn activityColor(activity_tag: []const u8, has_alert: bool, theme: *const types.ThemeColors) types.Rgba {
    if (has_alert or std.mem.eql(u8, activity_tag, "denied")) return theme.alert_red;
    if (std.mem.eql(u8, activity_tag, "working")) return theme.ok_green;
    if (std.mem.eql(u8, activity_tag, "waiting")) return theme.warn_amber;
    if (std.mem.eql(u8, activity_tag, "exited")) return theme.fg.withAlpha(115);
    return theme.fg.withAlpha(175);
}

fn appendText(
    allocator: std.mem.Allocator,
    texts: *std.ArrayList(ChromeText),
    x: i32,
    y: i32,
    max_w: i32,
    text: []const u8,
    color: types.Rgba,
    bold: bool,
) !void {
    if (max_w <= 0 or text.len == 0) return;
    const owned = try allocator.dupe(u8, text);
    errdefer allocator.free(owned);
    try texts.append(allocator, .{
        .x = x,
        .y = y,
        .max_w = max_w,
        .text = owned,
        .color = color,
        .bold = bold,
    });
}

fn appendFmtText(
    allocator: std.mem.Allocator,
    texts: *std.ArrayList(ChromeText),
    x: i32,
    y: i32,
    max_w: i32,
    comptime fmt: []const u8,
    args: anytype,
    color: types.Rgba,
    bold: bool,
) !void {
    if (max_w <= 0) return;
    const owned = try std.fmt.allocPrint(allocator, fmt, args);
    errdefer allocator.free(owned);
    try texts.append(allocator, .{
        .x = x,
        .y = y,
        .max_w = max_w,
        .text = owned,
        .color = color,
        .bold = bold,
    });
}

fn emitStatusDot(
    allocator: std.mem.Allocator,
    batch: *gl_renderer.RenderBatch,
    cx: i32,
    cy: i32,
    color: types.Rgba,
    alert_halo: bool,
    theme: *const types.ThemeColors,
) !void {
    if (alert_halo) {
        try batch.pushSolid(allocator, .{ .x = cx - 5, .y = cy - 5, .w = 10, .h = 10 }, theme.alert_red.withAlpha(85));
    }
    try batch.pushSolid(allocator, .{ .x = cx - 3, .y = cy - 3, .w = 6, .h = 6 }, color);
}

fn emitButton(
    allocator: std.mem.Allocator,
    batch: *gl_renderer.RenderBatch,
    texts: *std.ArrayList(ChromeText),
    rect: types.RectPx,
    label: []const u8,
    bg: types.Rgba,
    border: types.Rgba,
    fg: types.Rgba,
    metrics: types.CellMetrics,
    bold: bool,
) !void {
    if (!hasArea(rect)) return;
    try batch.pushSolid(allocator, rect, bg);
    try batch.pushSplitBorder(allocator, rect, 1, border);
    const ch = cellH(metrics);
    const text_y = rect.y + @divTrunc(@max(0, rect.h - ch), 2);
    try appendText(allocator, texts, rect.x + 6, text_y, rect.w - 12, label, fg, bold);
}

/// Emits crisp background rects, 1px separators, active accent bars, Landlock/activity dots,
/// action buttons, workspace rows/chips, and bottom status rail quads + owned text runs.
/// Emits ZERO quads and ZERO texts in `.hidden` zen mode when `hud_rect.w <= 0`.
pub fn emitChrome(
    allocator: std.mem.Allocator,
    batch: *gl_renderer.RenderBatch,
    texts: *std.ArrayList(ChromeText),
    layout: *const ChromeLayout,
    items: []const WorkspaceItem,
    status: StatusBarInfo,
    theme: *const types.ThemeColors,
    metrics: types.CellMetrics,
) !void {
    if (layout.tab_position == .hidden and !hasArea(layout.hud_rect)) return;

    const ch = cellH(metrics);
    const cw = cellW(metrics);
    const muted_fg = theme.fg.withAlpha(170);
    const subtle_bg = theme.fg.withAlpha(18);
    const active_bg = theme.fg.withAlpha(30);

    // 1. Vertical Sidebar (.sidebar_left / .sidebar_right)
    if (hasArea(layout.sidebar_rect)) {
        const sb = layout.sidebar_rect;
        try batch.pushSolid(allocator, sb, theme.sidebar_bg);

        // 1px hairline separator facing content_rect.
        const sep_x = if (layout.tab_position == .sidebar_left)
            sb.x + sb.w - 1
        else
            sb.x;
        try batch.pushSolid(allocator, .{ .x = sep_x, .y = sb.y, .w = 1, .h = sb.h }, theme.divider);

        // Header title + bottom divider.
        const hdr_h = @min(sidebarHeaderHeight(metrics), sb.h);
        const hdr_text_y = sb.y + @divTrunc(@max(0, hdr_h - ch), 2);
        const title_max_w = if (hasArea(layout.new_ws_btn))
            @max(0, layout.new_ws_btn.x - (sb.x + pad_x) - 4)
        else
            @max(0, sb.w - pad_x * 2);
        if (title_max_w >= cw * 3) {
            try appendText(allocator, texts, sb.x + pad_x, hdr_text_y, title_max_w, "WORKSPACES", muted_fg, true);
        }
        if (hdr_h < sb.h) {
            try batch.pushSolid(allocator, .{ .x = sb.x, .y = sb.y + hdr_h - 1, .w = sb.w, .h = 1 }, theme.divider);
        }

        // Workspace rows.
        for (items, 0..) |item, i| {
            const r = workspaceItemRect(layout, items, i, metrics);
            if (!hasArea(r)) break;

            if (item.has_alert) {
                try batch.pushSolid(allocator, r, theme.alert_red.withAlpha(34));
            } else if (item.active) {
                try batch.pushSolid(allocator, r, active_bg);
            } else {
                try batch.pushSolid(allocator, r, theme.fg.withAlpha(8));
            }

            if (item.active or item.has_alert) {
                const accent = if (item.has_alert) theme.alert_red else theme.divider_focused;
                try batch.pushSolid(allocator, .{ .x = r.x, .y = r.y, .w = 3, .h = r.h }, accent);
            }

            const dot_color = modeColor(item.mode_tag, item.has_alert, theme);
            const line1_y = if (r.h >= ch * 2) r.y + 3 else r.y + @divTrunc(@max(0, r.h - ch), 2);
            const dot_cx = r.x + 10;
            const dot_cy = line1_y + @divTrunc(ch, 2);
            try emitStatusDot(allocator, batch, dot_cx, dot_cy, dot_color, item.has_alert, theme);

            const count_w = cw * 3 + 4;
            const name_x = r.x + 20;
            const name_max_w = @max(0, (r.x + r.w - count_w - 6) - name_x);
            const name_color = if (item.has_alert) theme.alert_red else if (item.active) theme.fg else theme.fg.withAlpha(220);
            try appendText(allocator, texts, name_x, line1_y, name_max_w, item.name, name_color, item.active);

            if (r.w >= count_w + 24) {
                try appendFmtText(allocator, texts, r.x + r.w - count_w - 4, line1_y, count_w, "[{d}]", .{item.pane_count}, muted_fg, false);
            }

            if (r.h >= ch * 2) {
                const line2_y = r.y + ch + 4;
                const line2_w = @max(0, (r.x + r.w - 6) - name_x);
                const meta_color = if (item.has_alert or item.denied_count > 0)
                    theme.alert_red
                else
                    activityColor(item.activity_tag, false, theme);
                if (item.denied_count > 0) {
                    try appendFmtText(
                        allocator,
                        texts,
                        name_x,
                        line2_y,
                        line2_w,
                        "{s} {s} {d}M !{d}",
                        .{ item.mode_tag, item.activity_tag, item.rss_mib, item.denied_count },
                        meta_color,
                        false,
                    );
                } else {
                    try appendFmtText(
                        allocator,
                        texts,
                        name_x,
                        line2_y,
                        line2_w,
                        "{s} {s} {d}M",
                        .{ item.mode_tag, item.activity_tag, item.rss_mib },
                        meta_color,
                        false,
                    );
                }
            }
        }

        // Sidebar footer separator if palette button lives in sidebar.
        if (hasArea(layout.palette_btn) and layout.palette_btn.y > sb.y) {
            try batch.pushSolid(allocator, .{ .x = sb.x, .y = layout.palette_btn.y - 4, .w = sb.w, .h = 1 }, theme.divider);
        }
    }

    // 2. Bottom Horizontal Workspace Rail (.bottom)
    if (hasArea(layout.bottom_tabs_rect)) {
        const bt = layout.bottom_tabs_rect;
        try batch.pushSolid(allocator, bt, theme.sidebar_bg);
        try batch.pushSolid(allocator, .{ .x = bt.x, .y = bt.y, .w = bt.w, .h = 1 }, theme.divider);
        if (hasArea(layout.status_bar_rect)) {
            try batch.pushSolid(allocator, .{ .x = bt.x, .y = bt.y + bt.h - 1, .w = bt.w, .h = 1 }, theme.divider);
        }

        for (items, 0..) |item, i| {
            const r = workspaceItemRect(layout, items, i, metrics);
            if (!hasArea(r)) break;

            const chip_bg = if (item.has_alert)
                theme.alert_red.withAlpha(34)
            else if (item.active)
                active_bg
            else
                subtle_bg;
            try batch.pushSolid(allocator, r, chip_bg);

            const chip_border = if (item.has_alert)
                theme.alert_red
            else if (item.active)
                theme.divider_focused
            else
                theme.divider;
            try batch.pushSplitBorder(allocator, r, 1, chip_border);

            if (item.active or item.has_alert) {
                const accent = if (item.has_alert) theme.alert_red else theme.divider_focused;
                try batch.pushSolid(allocator, .{ .x = r.x, .y = r.y + r.h - 2, .w = r.w, .h = 2 }, accent);
            }

            const dot_color = modeColor(item.mode_tag, item.has_alert, theme);
            try emitStatusDot(allocator, batch, r.x + 9, r.y + @divTrunc(r.h, 2), dot_color, item.has_alert, theme);

            const text_x = r.x + 17;
            const text_y = r.y + @divTrunc(@max(0, r.h - ch), 2);
            const text_max_w = @max(0, r.w - 22);
            const fg = if (item.has_alert) theme.alert_red else if (item.active) theme.fg else muted_fg;
            try appendFmtText(allocator, texts, text_x, text_y, text_max_w, "{s} {d}", .{ item.name, item.pane_count }, fg, item.active);
        }
    }

    // 3. HUD Drawer
    if (hasArea(layout.hud_rect)) {
        const hud = layout.hud_rect;
        try batch.pushSolid(allocator, hud, theme.sidebar_bg);
        const hud_sep_x = if (hud.x <= layout.content_rect.x) hud.x + hud.w - 1 else hud.x;
        try batch.pushSolid(allocator, .{ .x = hud_sep_x, .y = hud.y, .w = 1, .h = hud.h }, theme.divider);
        const hdr_h = @min(sidebarHeaderHeight(metrics), hud.h);
        if (hdr_h >= ch) {
            try appendText(allocator, texts, hud.x + pad_x, hud.y + @divTrunc(hdr_h - ch, 2), hud.w - pad_x * 2, "HUD", theme.fg, true);
        }
        if (hdr_h < hud.h) {
            try batch.pushSolid(allocator, .{ .x = hud.x, .y = hud.y + hdr_h - 1, .w = hud.w, .h = 1 }, theme.divider);
        }
    }

    // 4. Bottom Status Rail
    if (hasArea(layout.status_bar_rect)) {
        const bar = layout.status_bar_rect;
        try batch.pushSolid(allocator, bar, theme.sidebar_bg);
        try batch.pushSolid(allocator, .{ .x = bar.x, .y = bar.y, .w = bar.w, .h = 1 }, theme.divider);

        // Compute left-side available width (stops before right-aligned status buttons).
        var right_limit = bar.x + bar.w - pad_x;
        inline for (.{ layout.hud_btn, layout.undo_btn, layout.layout_btn }) |btn| {
            if (hasArea(btn) and btn.y >= bar.y and btn.y < bar.y + bar.h) {
                right_limit = @min(right_limit, btn.x - btn_gap);
            }
        }

        const text_y = bar.y + @divTrunc(@max(0, bar.h - ch), 2);
        var cursor_x = bar.x + pad_x;

        // Mode indicator dot + label pill.
        const st_color = modeColor(status.mode_tag, status.has_alert, theme);
        const mode_pill_w = @max(36, @as(i32, @intCast(status.mode_tag.len)) * cw + 20);
        if (cursor_x + mode_pill_w <= right_limit) {
            const pill_h = @max(1, bar.h - 6);
            const pill_y = bar.y + @divTrunc(bar.h - pill_h, 2);
            const pill = types.RectPx{ .x = cursor_x, .y = pill_y, .w = mode_pill_w, .h = pill_h };
            try batch.pushSolid(allocator, pill, st_color.withAlpha(36));
            try batch.pushSplitBorder(allocator, pill, 1, st_color);
            try emitStatusDot(allocator, batch, pill.x + 8, pill.y + @divTrunc(pill.h, 2), st_color, status.has_alert, theme);
            try appendText(allocator, texts, pill.x + 15, text_y, pill.w - 18, status.mode_tag, st_color, true);
            cursor_x += mode_pill_w + 8;
        }

        // Status info text: cwd, optional branch, RAM, ok/deny counters.
        const info_max_w = right_limit - cursor_x;
        if (info_max_w >= cw * 4) {
            const info_color = if (status.has_alert or status.denied_count > 0) theme.alert_red else muted_fg;
            if (status.git_branch.len > 0) {
                try appendFmtText(
                    allocator,
                    texts,
                    cursor_x,
                    text_y,
                    info_max_w,
                    "{s} ({s}) {d} MiB ok:{d} deny:{d}",
                    .{ status.cwd_short, status.git_branch, status.rss_mib, status.ok_count, status.denied_count },
                    info_color,
                    false,
                );
            } else {
                try appendFmtText(
                    allocator,
                    texts,
                    cursor_x,
                    text_y,
                    info_max_w,
                    "{s} {d} MiB ok:{d} deny:{d}",
                    .{ status.cwd_short, status.rss_mib, status.ok_count, status.denied_count },
                    info_color,
                    false,
                );
            }
        }
    }

    // 5. Action Buttons
    const new_label = if (layout.new_ws_btn.w >= cw * 5 + 8) "+ New" else "+";
    try emitButton(allocator, batch, texts, layout.new_ws_btn, new_label, subtle_bg, theme.divider, theme.fg, metrics, true);
    try emitButton(allocator, batch, texts, layout.palette_btn, "Cmd", subtle_bg, theme.divider, theme.fg, metrics, false);

    const hud_bg = if (status.hud_open) theme.divider_focused.withAlpha(55) else subtle_bg;
    const hud_border = if (status.hud_open) theme.divider_focused else theme.divider;
    try emitButton(allocator, batch, texts, layout.hud_btn, "HUD", hud_bg, hud_border, theme.fg, metrics, status.hud_open);

    if (hasArea(layout.undo_btn)) {
        const undo_active = status.trash_count > 0;
        const undo_bg = if (undo_active) theme.warn_amber.withAlpha(55) else subtle_bg;
        const undo_border = if (undo_active) theme.warn_amber else theme.divider;
        const undo_fg = if (undo_active) theme.warn_amber else muted_fg;
        if (undo_active and layout.undo_btn.w >= cw * 8 + 8) {
            try batch.pushSolid(allocator, layout.undo_btn, undo_bg);
            try batch.pushSplitBorder(allocator, layout.undo_btn, 1, undo_border);
            try appendFmtText(
                allocator,
                texts,
                layout.undo_btn.x + 6,
                layout.undo_btn.y + @divTrunc(@max(0, layout.undo_btn.h - ch), 2),
                layout.undo_btn.w - 12,
                "Undo ({d})",
                .{status.trash_count},
                undo_fg,
                true,
            );
        } else {
            try emitButton(allocator, batch, texts, layout.undo_btn, "Undo", undo_bg, undo_border, undo_fg, metrics, undo_active);
        }
    }

    const layout_label = if (status.layout_name.len > 0) status.layout_name else "auto";
    try emitButton(allocator, batch, texts, layout.layout_btn, layout_label, subtle_bg, theme.divider, theme.fg, metrics, false);
}

// ============================================================================
// Unit Tests
// ============================================================================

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

fn rectsOverlap(a: types.RectPx, b: types.RectPx) bool {
    if (!hasArea(a) or !hasArea(b)) return false;
    return a.x < b.x + b.w and a.x + a.w > b.x and a.y < b.y + b.h and a.y + a.h > b.y;
}

fn sampleItems() [3]WorkspaceItem {
    return .{
        .{
            .id = 10,
            .name = "alpha",
            .pane_count = 2,
            .active = true,
            .has_alert = false,
            .mode_tag = "RO",
            .activity_tag = "working",
            .rss_mib = 128,
            .denied_count = 0,
            .trash_count = 0,
        },
        .{
            .id = 20,
            .name = "beta",
            .pane_count = 1,
            .active = false,
            .has_alert = true,
            .mode_tag = "SAFE",
            .activity_tag = "denied",
            .rss_mib = 256,
            .denied_count = 3,
            .trash_count = 1,
        },
        .{
            .id = 30,
            .name = "gamma",
            .pane_count = 4,
            .active = false,
            .has_alert = false,
            .mode_tag = "DEV",
            .activity_tag = "idle",
            .rss_mib = 64,
            .denied_count = 0,
            .trash_count = 0,
        },
    };
}

fn sampleStatus(has_alert: bool, hud_open: bool, trash_count: u32) StatusBarInfo {
    return .{
        .mode_tag = "SAFE",
        .cwd_short = "~/IZhyll",
        .git_branch = "main",
        .rss_mib = 448,
        .ok_count = 42,
        .denied_count = if (has_alert) 3 else 0,
        .trash_count = trash_count,
        .has_alert = has_alert,
        .hud_open = hud_open,
        .layout_name = "split",
    };
}

test "computeLayout keeps content_rect.y == 0 and avoids overlaps in all modes" {
    const metrics = testMetrics();
    const positions = [_]TabPosition{ .sidebar_left, .sidebar_right, .bottom, .hidden };
    const win_sizes = [_][2]i32{ .{ 1280, 800 }, .{ 240, 140 }, .{ 64, 32 } };

    for (positions) |pos| {
        for (win_sizes) |sz| {
            const win_w = sz[0];
            const win_h = sz[1];
            const layout = computeLayout(win_w, win_h, pos, 220, true, true, 260, metrics);

            // Zero top tabs guarantee in ALL modes.
            try std.testing.expectEqual(@as(i32, 0), layout.content_rect.y);

            // Minimum content size guarantee whenever window >= 64x32.
            try std.testing.expect(layout.content_rect.w >= min_content_w);
            try std.testing.expect(layout.content_rect.h >= min_content_h);

            // No chrome region overlaps content_rect.
            try std.testing.expect(!rectsOverlap(layout.content_rect, layout.sidebar_rect));
            try std.testing.expect(!rectsOverlap(layout.content_rect, layout.bottom_tabs_rect));
            try std.testing.expect(!rectsOverlap(layout.content_rect, layout.status_bar_rect));
            try std.testing.expect(!rectsOverlap(layout.content_rect, layout.hud_rect));

            // Chrome regions do not overlap each other.
            try std.testing.expect(!rectsOverlap(layout.sidebar_rect, layout.status_bar_rect));
            try std.testing.expect(!rectsOverlap(layout.sidebar_rect, layout.hud_rect));
            try std.testing.expect(!rectsOverlap(layout.bottom_tabs_rect, layout.status_bar_rect));
            try std.testing.expect(!rectsOverlap(layout.bottom_tabs_rect, layout.hud_rect));
            try std.testing.expect(!rectsOverlap(layout.hud_rect, layout.status_bar_rect));

            // Position-specific expectations on full-size window.
            if (win_w == 1280 and win_h == 800) {
                switch (pos) {
                    .sidebar_left => {
                        try std.testing.expectEqual(@as(i32, 0), layout.sidebar_rect.x);
                        try std.testing.expectEqual(@as(i32, 220), layout.sidebar_rect.w);
                        try std.testing.expectEqual(@as(i32, 220), layout.content_rect.x);
                        try std.testing.expectEqual(@as(i32, 0), layout.bottom_tabs_rect.h);
                        try std.testing.expectEqual(@as(i32, 260), layout.hud_rect.w);
                        try std.testing.expectEqual(layout.content_rect.x + layout.content_rect.w, layout.hud_rect.x);
                    },
                    .sidebar_right => {
                        try std.testing.expectEqual(@as(i32, 0), layout.content_rect.x);
                        try std.testing.expectEqual(@as(i32, 220), layout.sidebar_rect.w);
                        try std.testing.expectEqual(@as(i32, 260), layout.hud_rect.w);
                        try std.testing.expectEqual(layout.content_rect.w, layout.hud_rect.x);
                        try std.testing.expectEqual(layout.hud_rect.x + layout.hud_rect.w, layout.sidebar_rect.x);
                        try std.testing.expectEqual(@as(i32, 0), layout.bottom_tabs_rect.h);
                    },
                    .bottom => {
                        try std.testing.expectEqual(@as(i32, 0), layout.sidebar_rect.w);
                        try std.testing.expect(layout.bottom_tabs_rect.h > 0);
                        try std.testing.expectEqual(layout.status_bar_rect.y, layout.bottom_tabs_rect.y + layout.bottom_tabs_rect.h);
                        try std.testing.expectEqual(@as(i32, 260), layout.hud_rect.w);
                    },
                    .hidden => {
                        try std.testing.expectEqual(@as(i32, 0), layout.sidebar_rect.w);
                        try std.testing.expectEqual(@as(i32, 0), layout.bottom_tabs_rect.h);
                        try std.testing.expectEqual(@as(i32, 0), layout.status_bar_rect.h);
                        try std.testing.expectEqual(@as(i32, 0), layout.hud_rect.w);
                    },
                }
            }
        }
    }
}

test "hidden zen mode uses full window and emitChrome emits 0 solids and 0 texts" {
    const metrics = testMetrics();
    const theme = types.ThemeColors{};
    const items = sampleItems();
    const status = sampleStatus(true, false, 2);

    const layout = computeLayout(1024, 640, .hidden, 200, true, false, 240, metrics);
    try std.testing.expectEqual(types.RectPx{ .x = 0, .y = 0, .w = 1024, .h = 640 }, layout.content_rect);
    try std.testing.expectEqual(@as(i32, 0), layout.sidebar_rect.w);
    try std.testing.expectEqual(@as(i32, 0), layout.bottom_tabs_rect.h);
    try std.testing.expectEqual(@as(i32, 0), layout.status_bar_rect.h);
    try std.testing.expectEqual(@as(i32, 0), layout.hud_rect.w);

    var batch = gl_renderer.RenderBatch.init();
    defer batch.deinit(std.testing.allocator);
    var texts: std.ArrayList(ChromeText) = .empty;
    defer freeTexts(std.testing.allocator, &texts);

    try emitChrome(std.testing.allocator, &batch, &texts, &layout, &items, status, &theme, metrics);
    try std.testing.expectEqual(@as(usize, 0), batch.solids.items.len);
    try std.testing.expectEqual(@as(usize, 0), batch.glyphs.items.len);
    try std.testing.expectEqual(@as(usize, 0), texts.items.len);
}

test "hitTest identifies workspaces, action buttons, and content in sidebar and bottom modes" {
    const metrics = testMetrics();
    const items = sampleItems();

    // 1. Vertical sidebar (.sidebar_left)
    const sb_layout = computeLayout(1200, 720, .sidebar_left, 220, true, true, 240, metrics);
    for (items, 0..) |item, i| {
        const r = workspaceItemRect(&sb_layout, &items, i, metrics);
        try std.testing.expect(hasArea(r));
        const hit = hitTest(&sb_layout, &items, metrics, r.x + @divTrunc(r.w, 2), r.y + @divTrunc(r.h, 2));
        try std.testing.expectEqual(HitTarget{ .workspace = item.id }, hit);
    }

    // Action buttons in sidebar mode.
    try std.testing.expectEqual(HitTarget.new_workspace, hitTest(&sb_layout, &items, metrics, sb_layout.new_ws_btn.x + 2, sb_layout.new_ws_btn.y + 2));
    try std.testing.expectEqual(HitTarget.open_palette, hitTest(&sb_layout, &items, metrics, sb_layout.palette_btn.x + 2, sb_layout.palette_btn.y + 2));
    try std.testing.expectEqual(HitTarget.toggle_hud, hitTest(&sb_layout, &items, metrics, sb_layout.hud_btn.x + 2, sb_layout.hud_btn.y + 2));
    try std.testing.expectEqual(HitTarget.undo_trash, hitTest(&sb_layout, &items, metrics, sb_layout.undo_btn.x + 2, sb_layout.undo_btn.y + 2));
    try std.testing.expectEqual(HitTarget.cycle_layout, hitTest(&sb_layout, &items, metrics, sb_layout.layout_btn.x + 2, sb_layout.layout_btn.y + 2));

    // Terminal content area.
    try std.testing.expectEqual(
        HitTarget.content,
        hitTest(&sb_layout, &items, metrics, sb_layout.content_rect.x + 20, sb_layout.content_rect.y + 20),
    );

    // 2. Bottom rail (.bottom)
    const bt_layout = computeLayout(1200, 720, .bottom, 220, true, false, 240, metrics);
    for (items, 0..) |item, i| {
        const r = workspaceItemRect(&bt_layout, &items, i, metrics);
        try std.testing.expect(hasArea(r));
        const hit = hitTest(&bt_layout, &items, metrics, r.x + @divTrunc(r.w, 2), r.y + @divTrunc(r.h, 2));
        try std.testing.expectEqual(HitTarget{ .workspace = item.id }, hit);
    }

    try std.testing.expectEqual(HitTarget.new_workspace, hitTest(&bt_layout, &items, metrics, bt_layout.new_ws_btn.x + 2, bt_layout.new_ws_btn.y + 2));
    try std.testing.expectEqual(HitTarget.open_palette, hitTest(&bt_layout, &items, metrics, bt_layout.palette_btn.x + 2, bt_layout.palette_btn.y + 2));
    try std.testing.expectEqual(HitTarget.toggle_hud, hitTest(&bt_layout, &items, metrics, bt_layout.hud_btn.x + 2, bt_layout.hud_btn.y + 2));
    try std.testing.expectEqual(HitTarget.undo_trash, hitTest(&bt_layout, &items, metrics, bt_layout.undo_btn.x + 2, bt_layout.undo_btn.y + 2));
    try std.testing.expectEqual(HitTarget.cycle_layout, hitTest(&bt_layout, &items, metrics, bt_layout.layout_btn.x + 2, bt_layout.layout_btn.y + 2));
    try std.testing.expectEqual(
        HitTarget.content,
        hitTest(&bt_layout, &items, metrics, bt_layout.content_rect.x + 50, bt_layout.content_rect.y + 50),
    );

    // Out-of-bounds returns .none.
    try std.testing.expectEqual(HitTarget.none, hitTest(&bt_layout, &items, metrics, -5, -5));
}

test "emitChrome emits solids, alert red indicator, and owned text runs cleanly with zero leaks" {
    const metrics = testMetrics();
    const theme = types.ThemeColors{};
    const items = sampleItems();
    const alert_norm = theme.alert_red.toNorm();

    for ([_]TabPosition{ .sidebar_left, .bottom }) |pos| {
        const layout = computeLayout(1280, 800, pos, 220, true, pos == .sidebar_left, 240, metrics);
        const status = sampleStatus(true, pos == .sidebar_left, 2);

        var batch = gl_renderer.RenderBatch.init();
        defer batch.deinit(std.testing.allocator);
        var texts: std.ArrayList(ChromeText) = .empty;
        defer freeTexts(std.testing.allocator, &texts);

        try emitChrome(std.testing.allocator, &batch, &texts, &layout, &items, status, &theme, metrics);

        try std.testing.expect(batch.solids.items.len > 0);
        try std.testing.expect(texts.items.len > 0);

        // Verify red alert indicator quad is emitted when has_alert == true.
        var found_alert_red = false;
        for (batch.solids.items) |q| {
            if (@abs(q.r - alert_norm[0]) < 0.01 and
                @abs(q.g - alert_norm[1]) < 0.01 and
                @abs(q.b - alert_norm[2]) < 0.01 and
                q.a > 0.9)
            {
                found_alert_red = true;
                break;
            }
        }
        try std.testing.expect(found_alert_red);

        // Verify workspace names, Undo count, and status metadata appear in emitted text runs.
        var saw_alpha = false;
        var saw_beta = false;
        var saw_undo = false;
        var saw_cwd = false;
        for (texts.items) |t| {
            if (std.mem.indexOf(u8, t.text, "alpha") != null) saw_alpha = true;
            if (std.mem.indexOf(u8, t.text, "beta") != null) saw_beta = true;
            if (std.mem.indexOf(u8, t.text, "Undo (2)") != null) saw_undo = true;
            if (std.mem.indexOf(u8, t.text, "~/IZhyll") != null) saw_cwd = true;
        }
        try std.testing.expect(saw_alpha);
        try std.testing.expect(saw_beta);
        try std.testing.expect(saw_undo);
        try std.testing.expect(saw_cwd);
    }
}
