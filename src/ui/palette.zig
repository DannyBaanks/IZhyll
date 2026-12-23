//! Fuzzy-searchable Command Palette (`Ctrl+Shift+P`) overlay (M4).
//! Pure Zig 0.16 — zero C/SDL/OpenGL dependencies so standalone `zig test`
//! works cleanly in any headless environment.

const std = @import("std");
const types = @import("types.zig");
const gl_renderer = @import("gl_renderer.zig");

pub const max_query_bytes: usize = 128;
pub const max_visible_rows: usize = 10;

pub const PaletteAction = enum {
    new_workspace,
    pick_folder,
    toggle_compact,
    split_vertical,
    split_horizontal,
    close_pane,
    toggle_zoom,
    cycle_sidebar,
    set_sidebar_left,
    set_sidebar_right,
    set_sidebar_bottom,
    set_zen_mode,
    toggle_agent_hud,
    theme_midnight,
    theme_nebius,
    theme_nord,
    theme_gruvbox,
    theme_paper,
    spawn_codex_caged,
    spawn_agy_caged,
    spawn_claude_caged,
    spawn_shell_ro,
    spawn_shell_dev,
    toggle_write,
    undo_safe_trash,
    reload_config,
    copy_selection,
    paste_clipboard,
};

pub const CommandEntry = struct {
    action: PaletteAction,
    title: []const u8,
    category: []const u8,
    shortcut: []const u8,
    keywords: []const u8,
};

pub const builtin_commands: []const CommandEntry = &.{
    .{
        .action = .new_workspace,
        .title = "New Workspace",
        .category = "Layout",
        .shortcut = "Ctrl+Shift+T",
        .keywords = "tab workspace window create open",
    },
    .{
        .action = .pick_folder,
        .title = "Open Folder...",
        .category = "Layout",
        .shortcut = "Ctrl+Shift+O",
        .keywords = "folder directory path cd choose ruta carpeta",
    },
    .{
        .action = .toggle_compact,
        .title = "Shrink or Expand Sidebar",
        .category = "Layout",
        .shortcut = "",
        .keywords = "sidebar compact icons narrow wide",
    },
    .{
        .action = .split_vertical,
        .title = "Split Pane Vertically",
        .category = "Pane",
        .shortcut = "Ctrl+Shift+D",
        .keywords = "split right column vertical divider",
    },
    .{
        .action = .split_horizontal,
        .title = "Split Pane Horizontally",
        .category = "Pane",
        .shortcut = "Ctrl+Shift+E",
        .keywords = "split down row horizontal divider",
    },
    .{
        .action = .close_pane,
        .title = "Close Active Pane",
        .category = "Pane",
        .shortcut = "Ctrl+Shift+W",
        .keywords = "close kill exit remove pane",
    },
    .{
        .action = .toggle_zoom,
        .title = "Toggle Pane Zoom",
        .category = "Pane",
        .shortcut = "Ctrl+Shift+Z",
        .keywords = "zoom maximize fullscreen focus pane",
    },
    .{
        .action = .cycle_sidebar,
        .title = "Cycle Sidebar Position",
        .category = "Layout",
        .shortcut = "Ctrl+Shift+B",
        .keywords = "sidebar position cycle dock rail",
    },
    .{
        .action = .set_sidebar_left,
        .title = "Set Sidebar Left",
        .category = "Layout",
        .shortcut = "",
        .keywords = "sidebar left dock rail",
    },
    .{
        .action = .set_sidebar_right,
        .title = "Set Sidebar Right",
        .category = "Layout",
        .shortcut = "",
        .keywords = "sidebar right dock rail",
    },
    .{
        .action = .set_sidebar_bottom,
        .title = "Set Sidebar Bottom",
        .category = "Layout",
        .shortcut = "",
        .keywords = "sidebar bottom dock strip",
    },
    .{
        .action = .set_zen_mode,
        .title = "Toggle Zen Mode",
        .category = "Layout",
        .shortcut = "Ctrl+Shift+F",
        .keywords = "zen hide sidebar focus distraction free",
    },
    .{
        .action = .toggle_agent_hud,
        .title = "Toggle Agent HUD",
        .category = "Agent",
        .shortcut = "Ctrl+Shift+A",
        .keywords = "agent hud status monitor overlay panel",
    },
    .{
        .action = .theme_midnight,
        .title = "Theme: Midnight",
        .category = "Theme",
        .shortcut = "",
        .keywords = "theme dark color scheme midnight",
    },
    .{
        .action = .theme_nebius,
        .title = "Theme: Nebius",
        .category = "Theme",
        .shortcut = "",
        .keywords = "theme dark color scheme nebius purple",
    },
    .{
        .action = .theme_nord,
        .title = "Theme: Nord",
        .category = "Theme",
        .shortcut = "",
        .keywords = "theme dark color scheme nord arctic blue",
    },
    .{
        .action = .theme_gruvbox,
        .title = "Theme: Gruvbox",
        .category = "Theme",
        .shortcut = "",
        .keywords = "theme dark color scheme gruvbox warm retro",
    },
    .{
        .action = .theme_paper,
        .title = "Theme: Paper",
        .category = "Theme",
        .shortcut = "",
        .keywords = "theme light color scheme paper white",
    },
    .{
        .action = .spawn_codex_caged,
        .title = "Spawn Codex (Caged)",
        .category = "Agent",
        .shortcut = "",
        .keywords = "codex openai agent cage sandbox launch run",
    },
    .{
        .action = .spawn_agy_caged,
        .title = "Spawn AGY (Caged)",
        .category = "Agent",
        .shortcut = "",
        .keywords = "agy antigravity gemini agent cage sandbox launch run",
    },
    .{
        .action = .spawn_claude_caged,
        .title = "Spawn Claude (Caged)",
        .category = "Agent",
        .shortcut = "",
        .keywords = "claude anthropic agent cage sandbox launch run",
    },
    .{
        .action = .spawn_shell_ro,
        .title = "Spawn Shell (Read-Only Cage)",
        .category = "Safety",
        .shortcut = "",
        .keywords = "shell bash zsh terminal read only ro cage sandbox",
    },
    .{
        .action = .spawn_shell_dev,
        .title = "Spawn Shell (Dev Cage)",
        .category = "Safety",
        .shortcut = "",
        .keywords = "shell bash zsh terminal workspace dev rw cage sandbox",
    },
    .{
        .action = .toggle_write,
        .title = "Switch Read Only / Can Edit",
        .category = "Agent",
        .shortcut = "",
        .keywords = "permission write protect readonly permiso escribir lectura",
    },
    .{
        .action = .undo_safe_trash,
        .title = "Undo Safe Trash",
        .category = "Safety",
        .shortcut = "Ctrl+Shift+U",
        .keywords = "undo restore trash delete recover safe",
    },
    .{
        .action = .reload_config,
        .title = "Reload Configuration",
        .category = "Safety",
        .shortcut = "Ctrl+Shift+R",
        .keywords = "reload config settings theme refresh",
    },
    .{
        .action = .copy_selection,
        .title = "Copy Selection",
        .category = "Edit",
        .shortcut = "Ctrl+Shift+C",
        .keywords = "copy clipboard selection yank",
    },
    .{
        .action = .paste_clipboard,
        .title = "Paste Clipboard",
        .category = "Edit",
        .shortcut = "Ctrl+Shift+V",
        .keywords = "paste clipboard insert",
    },
};

fn isWordBoundary(c: u8) bool {
    return switch (c) {
        ' ', '-', '_', '/', ':' => true,
        else => false,
    };
}

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    const last = haystack.len - needle.len;
    var i: usize = 0;
    while (i <= last) : (i += 1) {
        var matched = true;
        for (needle, 0..) |nc, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(nc)) {
                matched = false;
                break;
            }
        }
        if (matched) return i;
    }
    return null;
}

fn scoreFromStart(query: []const u8, target: []const u8, start: usize) ?i32 {
    var score: i32 = 0;
    var ti: usize = start;
    var prev_ti: ?usize = null;
    var streak: i32 = 0;

    for (query, 0..) |raw_qc, qi| {
        const qc = std.ascii.toLower(raw_qc);
        var found: ?usize = null;
        while (ti < target.len) : (ti += 1) {
            if (std.ascii.toLower(target[ti]) == qc) {
                found = ti;
                break;
            }
        }
        const match_idx = found orelse return null;
        score += 10;

        if (qi == 0 and match_idx == 0) {
            score += 24;
        }
        if (match_idx == 0 or isWordBoundary(target[match_idx - 1])) {
            score += 14;
        }
        if (prev_ti) |prev| {
            if (match_idx == prev + 1) {
                streak += 1;
                score += 12 + @min(streak, 6) * 2;
            } else {
                streak = 0;
                const gap: i32 = @intCast(@min(match_idx - prev - 1, 20));
                score -= gap;
            }
        }

        prev_ti = match_idx;
        ti = match_idx + 1;
    }

    return score;
}

/// Deterministic case-insensitive fuzzy matcher.
/// Empty query matches everything with score `0`; returns `null` if any query
/// byte is missing in order. Rewards prefix, word-boundary, consecutive streak,
/// and exact substring matches, with a slight penalty for longer targets.
pub fn fuzzyScore(query: []const u8, target: []const u8) ?i32 {
    if (query.len == 0) return 0;
    if (target.len == 0 or query.len > target.len) return null;

    const first_q = std.ascii.toLower(query[0]);
    const exact_sub = indexOfIgnoreCase(target, query);

    var best: ?i32 = null;
    var evaluated: usize = 0;
    const max_starts: usize = 64;

    if (exact_sub) |sub_idx| {
        if (scoreFromStart(query, target, sub_idx)) |s| {
            best = s;
        }
        evaluated += 1;
    }

    var start: usize = 0;
    while (start <= target.len - query.len and evaluated < max_starts) : (start += 1) {
        if (exact_sub != null and start == exact_sub.?) continue;
        if (std.ascii.toLower(target[start]) != first_q) continue;
        evaluated += 1;
        if (scoreFromStart(query, target, start)) |s| {
            if (best == null or s > best.?) {
                best = s;
            }
        }
    }

    var final_score = best orelse return null;
    if (exact_sub != null) {
        final_score += 30;
        if (query.len == target.len) {
            final_score += 40;
        }
    }
    const len_penalty: i32 = @intCast(@min(target.len, 1024));
    final_score -= len_penalty;
    return final_score;
}

fn scoreEntry(query: []const u8, entry: *const CommandEntry) ?i32 {
    if (query.len == 0) return 0;
    var best: ?i32 = null;

    if (fuzzyScore(query, entry.title)) |s| {
        best = s + 20;
    }
    if (fuzzyScore(query, @tagName(entry.action))) |s| {
        const candidate = s + 5;
        if (best == null or candidate > best.?) best = candidate;
    }
    if (fuzzyScore(query, entry.category)) |s| {
        if (best == null or s > best.?) best = s;
    }
    if (fuzzyScore(query, entry.keywords)) |s| {
        const candidate = s - 10;
        if (best == null or candidate > best.?) best = candidate;
    }
    return best;
}

pub const Match = struct {
    entry_index: usize,
    score: i32,
};

fn compareMatch(_: void, a: Match, b: Match) bool {
    if (a.score != b.score) return a.score > b.score;
    return a.entry_index < b.entry_index;
}

pub const PaletteState = struct {
    open: bool = false,
    query: std.ArrayList(u8) = .empty,
    matches: std.ArrayList(Match) = .empty,
    selected: usize = 0,
    scroll_offset: usize = 0,

    pub fn init() PaletteState {
        return .{};
    }

    pub fn deinit(self: *PaletteState, allocator: std.mem.Allocator) void {
        self.query.deinit(allocator);
        self.matches.deinit(allocator);
        self.* = .{};
    }

    pub fn openPalette(self: *PaletteState, allocator: std.mem.Allocator) !void {
        self.open = true;
        self.query.clearRetainingCapacity();
        self.selected = 0;
        self.scroll_offset = 0;
        try self.refreshMatches(allocator);
    }

    pub fn close(self: *PaletteState) void {
        self.open = false;
    }

    pub fn toggle(self: *PaletteState, allocator: std.mem.Allocator) !void {
        if (self.open) {
            self.close();
        } else {
            try self.openPalette(allocator);
        }
    }

    pub fn pushChar(self: *PaletteState, allocator: std.mem.Allocator, cp: u21) !void {
        if (cp < 0x20 or cp == 0x7f) return;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(cp, &buf) catch return;
        if (self.query.items.len + len > max_query_bytes) return;
        try self.query.appendSlice(allocator, buf[0..len]);
        try self.refreshMatches(allocator);
    }

    pub fn backspace(self: *PaletteState, allocator: std.mem.Allocator) !void {
        if (self.query.items.len == 0) return;
        var new_len = self.query.items.len - 1;
        while (new_len > 0 and (self.query.items[new_len] & 0xC0) == 0x80) {
            new_len -= 1;
        }
        self.query.shrinkRetainingCapacity(new_len);
        try self.refreshMatches(allocator);
    }

    pub fn moveUp(self: *PaletteState) void {
        const count = self.matches.items.len;
        if (count == 0) return;
        if (self.selected == 0) {
            self.selected = count - 1;
        } else {
            self.selected -= 1;
        }
        self.ensureSelectedVisible();
    }

    pub fn moveDown(self: *PaletteState) void {
        const count = self.matches.items.len;
        if (count == 0) return;
        self.selected = (self.selected + 1) % count;
        self.ensureSelectedVisible();
    }

    pub fn confirm(self: *PaletteState) ?PaletteAction {
        const was_open = self.open;
        self.open = false;
        if (!was_open or self.matches.items.len == 0) return null;
        if (self.selected >= self.matches.items.len) return null;
        return builtin_commands[self.matches.items[self.selected].entry_index].action;
    }

    pub fn visibleCount(self: *const PaletteState) usize {
        if (self.matches.items.len <= self.scroll_offset) return 0;
        return @min(self.matches.items.len - self.scroll_offset, max_visible_rows);
    }

    pub fn hitTestRow(
        self: *const PaletteState,
        win_w: i32,
        win_h: i32,
        metrics: types.CellMetrics,
        x_px: i32,
        y_px: i32,
    ) ?usize {
        if (!self.open or self.matches.items.len == 0) return null;
        const layout = computeLayout(win_w, win_h, metrics, self.visibleCount());
        if (layout.visible_rows == 0) return null;
        if (x_px < layout.rows_x or x_px >= layout.rows_x + layout.rows_w) return null;
        if (y_px < layout.rows_y) return null;
        const rel_y = y_px - layout.rows_y;
        const row_idx: usize = @intCast(@divTrunc(rel_y, layout.row_h));
        if (row_idx >= layout.visible_rows) return null;
        const match_idx = self.scroll_offset + row_idx;
        if (match_idx >= self.matches.items.len) return null;
        return match_idx;
    }

    fn refreshMatches(self: *PaletteState, allocator: std.mem.Allocator) !void {
        self.matches.clearRetainingCapacity();
        for (builtin_commands, 0..) |*entry, idx| {
            if (scoreEntry(self.query.items, entry)) |s| {
                try self.matches.append(allocator, .{ .entry_index = idx, .score = s });
            }
        }
        std.mem.sort(Match, self.matches.items, {}, compareMatch);
        if (self.matches.items.len == 0) {
            self.selected = 0;
            self.scroll_offset = 0;
        } else if (self.selected >= self.matches.items.len) {
            self.selected = 0;
            self.scroll_offset = 0;
        } else {
            self.ensureSelectedVisible();
        }
    }

    fn ensureSelectedVisible(self: *PaletteState) void {
        const count = self.matches.items.len;
        if (count == 0) {
            self.selected = 0;
            self.scroll_offset = 0;
            return;
        }
        if (self.selected >= count) {
            self.selected = count - 1;
        }
        if (self.selected < self.scroll_offset) {
            self.scroll_offset = self.selected;
        } else if (self.selected >= self.scroll_offset + max_visible_rows) {
            self.scroll_offset = self.selected - max_visible_rows + 1;
        }
        const max_scroll = if (count > max_visible_rows) count - max_visible_rows else 0;
        if (self.scroll_offset > max_scroll) {
            self.scroll_offset = max_scroll;
        }
    }
};

pub const OverlayText = struct {
    x: i32,
    y: i32,
    max_w: i32,
    text: []u8,
    color: types.Rgba,
    bold: bool = false,
};

pub fn freeTexts(allocator: std.mem.Allocator, list: *std.ArrayList(OverlayText)) void {
    for (list.items) |item| {
        allocator.free(item.text);
    }
    list.deinit(allocator);
    list.* = .empty;
}

const Layout = struct {
    card: types.RectPx,
    input: types.RectPx,
    rows_x: i32,
    rows_y: i32,
    rows_w: i32,
    row_h: i32,
    visible_rows: usize,
    cell_w: i32,
    cell_h: i32,
};

fn computeLayout(win_w: i32, win_h: i32, metrics: types.CellMetrics, visible_rows: usize) Layout {
    const rows = @min(visible_rows, max_visible_rows);
    const cell_w: i32 = @max(1, @as(i32, metrics.width_px));
    const cell_h: i32 = @max(1, @as(i32, metrics.height_px));
    const pad_x = @max(8, cell_w);
    const pad_y = @max(6, @divTrunc(cell_h, 3));
    const input_h = @max(24, cell_h + @max(8, @divTrunc(cell_h, 2)));
    const row_h = @max(20, cell_h + @max(6, @divTrunc(cell_h, 3)));
    const gap = @max(4, @divTrunc(cell_h, 4));
    const rows_total_h = @as(i32, @intCast(rows)) * row_h;

    const desired_w = @min(680, @max(320, cell_w * 72));
    const max_w = if (win_w > 32) win_w - 32 else @max(0, win_w);
    const card_w = @min(desired_w, max_w);

    const desired_h = pad_y + input_h + (if (rows > 0) gap + rows_total_h else 0) + pad_y;
    const max_h = if (win_h > 16) win_h - 16 else @max(0, win_h);
    const card_h = @min(desired_h, max_h);

    const card_x = @divTrunc(@max(0, win_w - card_w), 2);
    const card_y = @divTrunc(@max(0, win_h - card_h), 2);

    const inner_w = @max(0, card_w - pad_x * 2);
    const inner_h = @max(0, card_h - pad_y * 2);
    const input = types.RectPx{
        .x = card_x + pad_x,
        .y = card_y + pad_y,
        .w = inner_w,
        .h = @min(input_h, inner_h),
    };

    const rows_y = input.y + input.h + gap;
    const avail_rows_h = @max(0, card_y + card_h - pad_y - rows_y);
    const fit_rows: usize = if (row_h > 0) @intCast(@divTrunc(avail_rows_h, row_h)) else 0;

    return .{
        .card = .{ .x = card_x, .y = card_y, .w = card_w, .h = card_h },
        .input = input,
        .rows_x = input.x,
        .rows_y = rows_y,
        .rows_w = input.w,
        .row_h = row_h,
        .visible_rows = @min(rows, fit_rows),
        .cell_w = cell_w,
        .cell_h = cell_h,
    };
}

pub fn overlayRect(win_w: i32, win_h: i32, metrics: types.CellMetrics, visible_rows: usize) types.RectPx {
    return computeLayout(win_w, win_h, metrics, visible_rows).card;
}

fn categoryColor(theme: *const types.ThemeColors, category: []const u8) types.Rgba {
    if (std.mem.eql(u8, category, "Agent")) return theme.ansi[5]; // magenta
    if (std.mem.eql(u8, category, "Layout")) return theme.ansi[4]; // blue
    if (std.mem.eql(u8, category, "Pane")) return theme.ansi[6]; // cyan
    if (std.mem.eql(u8, category, "Theme")) return theme.ansi[3]; // yellow
    if (std.mem.eql(u8, category, "Safety")) return theme.ok_green;
    return theme.fg.withAlpha(210);
}

fn appendText(
    allocator: std.mem.Allocator,
    texts: *std.ArrayList(OverlayText),
    x: i32,
    y: i32,
    max_w: i32,
    owned_text: []u8,
    color: types.Rgba,
    bold: bool,
) !void {
    errdefer allocator.free(owned_text);
    try texts.append(allocator, .{
        .x = x,
        .y = y,
        .max_w = max_w,
        .text = owned_text,
        .color = color,
        .bold = bold,
    });
}

pub fn emitOverlay(
    allocator: std.mem.Allocator,
    batch: *gl_renderer.RenderBatch,
    texts: *std.ArrayList(OverlayText),
    state: *const PaletteState,
    win_w: i32,
    win_h: i32,
    theme: *const types.ThemeColors,
    metrics: types.CellMetrics,
) !void {
    if (!state.open or win_w <= 0 or win_h <= 0) return;

    const layout = computeLayout(win_w, win_h, metrics, state.visibleCount());

    // 1. Subtle dimmed full-window scrim.
    try batch.pushSolid(
        allocator,
        .{ .x = 0, .y = 0, .w = win_w, .h = win_h },
        types.Rgba.fromHex(0x000000).withAlpha(140),
    );

    // 2. Centered card with 1px accent border.
    try batch.pushSolid(allocator, layout.card, theme.sidebar_bg);
    try batch.pushSplitBorder(allocator, layout.card, 1, theme.divider_focused);

    // 3. Query input box with `> <query>_`.
    try batch.pushSolid(allocator, layout.input, theme.bg);
    try batch.pushSplitBorder(allocator, layout.input, 1, theme.divider);

    const query_text = try std.fmt.allocPrint(allocator, "> {s}_", .{state.query.items});
    const input_text_y = layout.input.y + @divTrunc(@max(0, layout.input.h - layout.cell_h), 2);
    try appendText(
        allocator,
        texts,
        layout.input.x + 8,
        input_text_y,
        @max(0, layout.input.w - 16),
        query_text,
        theme.fg,
        true,
    );

    // 4. Up to 10 visible filtered rows: category badge + title + right-aligned shortcut.
    const badge_col_w = layout.cell_w * 8;
    const badge_pad_y = @max(2, @divTrunc(@max(0, layout.row_h - layout.cell_h), 2) - 1);

    for (0..layout.visible_rows) |i| {
        const match_idx = state.scroll_offset + i;
        if (match_idx >= state.matches.items.len) break;
        const entry = builtin_commands[state.matches.items[match_idx].entry_index];
        const is_selected = match_idx == state.selected;

        const ry = layout.rows_y + @as(i32, @intCast(i)) * layout.row_h;
        const row_rect = types.RectPx{
            .x = layout.rows_x,
            .y = ry,
            .w = layout.rows_w,
            .h = layout.row_h,
        };

        if (is_selected) {
            try batch.pushSolid(allocator, row_rect, theme.selection_bg);
            try batch.pushSolid(
                allocator,
                .{ .x = row_rect.x, .y = row_rect.y, .w = 2, .h = row_rect.h },
                theme.divider_focused,
            );
        }

        const text_y = ry + @divTrunc(@max(0, layout.row_h - layout.cell_h), 2);

        // Category badge.
        const badge_x = row_rect.x + 6;
        const badge_w = @min(badge_col_w, @max(0, row_rect.w - 12));
        const badge_rect = types.RectPx{
            .x = badge_x,
            .y = ry + badge_pad_y,
            .w = badge_w,
            .h = @max(1, layout.row_h - badge_pad_y * 2),
        };
        try batch.pushSolid(
            allocator,
            badge_rect,
            theme.divider.withAlpha(if (is_selected) 210 else 130),
        );
        try appendText(
            allocator,
            texts,
            badge_x + @divTrunc(layout.cell_w, 2),
            text_y,
            @max(0, badge_w - layout.cell_w),
            try allocator.dupe(u8, entry.category),
            if (is_selected) theme.fg else categoryColor(theme, entry.category),
            false,
        );

        // Right-aligned shortcut hint (if present).
        const title_x = badge_x + badge_w + layout.cell_w;
        var title_right = row_rect.x + row_rect.w - 6;
        if (entry.shortcut.len > 0) {
            const shortcut_w: i32 = @as(i32, @intCast(entry.shortcut.len)) * layout.cell_w;
            const shortcut_x = @max(title_x, row_rect.x + row_rect.w - shortcut_w - 6);
            title_right = shortcut_x - layout.cell_w;
            try appendText(
                allocator,
                texts,
                shortcut_x,
                text_y,
                @max(0, row_rect.x + row_rect.w - shortcut_x - 6),
                try allocator.dupe(u8, entry.shortcut),
                theme.fg.withAlpha(if (is_selected) 230 else 150),
                false,
            );
        }

        // Action title.
        try appendText(
            allocator,
            texts,
            title_x,
            text_y,
            @max(0, title_right - title_x),
            try allocator.dupe(u8, entry.title),
            theme.fg,
            is_selected,
        );
    }
}

test "every PaletteAction enum value has an entry in builtin_commands" {
    const fields = @typeInfo(PaletteAction).@"enum".fields;
    inline for (fields) |f| {
        const expected: PaletteAction = @enumFromInt(f.value);
        var count: usize = 0;
        for (builtin_commands) |entry| {
            if (entry.action == expected) count += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), count);
    }
    try std.testing.expectEqual(fields.len, builtin_commands.len);
}

test "fuzzyScore ranks exact, prefix, and word-boundary matches ahead of scattered matches" {
    try std.testing.expectEqual(@as(?i32, 0), fuzzyScore("", "anything"));
    try std.testing.expectEqual(@as(?i32, null), fuzzyScore("zzzzz", "Spawn Codex (Caged)"));
    try std.testing.expectEqual(@as(?i32, null), fuzzyScore("abc", "ab"));

    const exact = fuzzyScore("codex", "codex").?;
    const prefix = fuzzyScore("codex", "codex agent").?;
    const boundary = fuzzyScore("codex", "Spawn Codex (Caged)").?;
    const scattered = fuzzyScore("codex", "c_o_d_e_x_something_longer").?;
    try std.testing.expect(exact > prefix);
    try std.testing.expect(prefix > boundary);
    try std.testing.expect(boundary > scattered);

    var state = PaletteState.init();
    defer state.deinit(std.testing.allocator);

    const cases = [_]struct { query: []const u8, expected: PaletteAction }{
        .{ .query = "codex", .expected = .spawn_codex_caged },
        .{ .query = "nebius", .expected = .theme_nebius },
        .{ .query = "undo", .expected = .undo_safe_trash },
    };
    for (cases) |tc| {
        try state.openPalette(std.testing.allocator);
        for (tc.query) |ch| {
            try state.pushChar(std.testing.allocator, ch);
        }
        try std.testing.expect(state.matches.items.len > 0);
        try std.testing.expectEqual(tc.expected, builtin_commands[state.matches.items[0].entry_index].action);
    }

    try state.openPalette(std.testing.allocator);
    for ("zzzzz") |ch| {
        try state.pushChar(std.testing.allocator, ch);
    }
    try std.testing.expectEqual(@as(usize, 0), state.matches.items.len);
}

test "PaletteState typing, backspace, wrap-around navigation, and confirm work with zero leaks" {
    var state = PaletteState.init();
    defer state.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?PaletteAction, null), state.confirm());

    try state.toggle(std.testing.allocator);
    try std.testing.expect(state.open);
    try std.testing.expectEqual(builtin_commands.len, state.matches.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.selected);

    // Wrap up from 0 -> last.
    state.moveUp();
    try std.testing.expectEqual(builtin_commands.len - 1, state.selected);

    // Wrap down from last -> 0.
    state.moveDown();
    try std.testing.expectEqual(@as(usize, 0), state.selected);

    // Typing UTF-8 and backspacing removes the whole codepoint cleanly.
    try state.pushChar(std.testing.allocator, 'n');
    try state.pushChar(std.testing.allocator, 'e');
    try state.pushChar(std.testing.allocator, 'b');
    try state.pushChar(std.testing.allocator, 0x00E9); // 'é' (2 UTF-8 bytes)
    try std.testing.expectEqual(@as(usize, 5), state.query.items.len);
    try state.backspace(std.testing.allocator);
    try std.testing.expectEqualStrings("neb", state.query.items);
    try std.testing.expect(state.matches.items.len > 0);
    try std.testing.expectEqual(PaletteAction.theme_nebius, builtin_commands[state.matches.items[0].entry_index].action);

    // Confirm closes palette and returns the selected action.
    const chosen = state.confirm();
    try std.testing.expectEqual(@as(?PaletteAction, .theme_nebius), chosen);
    try std.testing.expect(!state.open);

    // Toggle re-opens with cleared query; cap at max_query_bytes.
    try state.toggle(std.testing.allocator);
    try std.testing.expectEqualStrings("", state.query.items);
    for (0..(max_query_bytes + 10)) |_| {
        try state.pushChar(std.testing.allocator, 'a');
    }
    try std.testing.expectEqual(max_query_bytes, state.query.items.len);

    // Confirm with no matches returns null and closes.
    try state.openPalette(std.testing.allocator);
    for ("zzzzz") |ch| {
        try state.pushChar(std.testing.allocator, ch);
    }
    try std.testing.expectEqual(@as(?PaletteAction, null), state.confirm());
    try std.testing.expect(!state.open);
}

test "emitOverlay emits nothing when closed and matches hitTestRow geometry when open" {
    const alloc = std.testing.allocator;
    const theme = types.ThemeColors{};
    const metrics = types.CellMetrics{
        .width_px = 8,
        .height_px = 16,
        .ascender_px = 12,
        .descender_px = -4,
        .underline_pos_px = 1,
        .underline_thickness_px = 1,
    };
    const win_w: i32 = 1280;
    const win_h: i32 = 720;

    var state = PaletteState.init();
    defer state.deinit(alloc);

    var batch = gl_renderer.RenderBatch.init();
    defer batch.deinit(alloc);

    var texts: std.ArrayList(OverlayText) = .empty;
    defer freeTexts(alloc, &texts);

    // Closed palette is a complete no-op.
    try emitOverlay(alloc, &batch, &texts, &state, win_w, win_h, &theme, metrics);
    try std.testing.expectEqual(@as(usize, 0), batch.solids.items.len);
    try std.testing.expectEqual(@as(usize, 0), batch.glyphs.items.len);
    try std.testing.expectEqual(@as(usize, 0), texts.items.len);
    try std.testing.expectEqual(@as(?usize, null), state.hitTestRow(win_w, win_h, metrics, win_w / 2, win_h / 2));

    // Open palette emits scrim + card + border + input + rows.
    try state.openPalette(alloc);
    try state.pushChar(alloc, 's');
    try state.pushChar(alloc, 'p');

    const visible = state.visibleCount();
    try std.testing.expect(visible > 0 and visible <= max_visible_rows);

    try emitOverlay(alloc, &batch, &texts, &state, win_w, win_h, &theme, metrics);

    // First solid quad is full-window scrim.
    try std.testing.expect(batch.solids.items.len >= 11 + visible);
    const scrim = batch.solids.items[0];
    try std.testing.expectEqual(@as(f32, 0), scrim.x);
    try std.testing.expectEqual(@as(f32, 0), scrim.y);
    try std.testing.expectEqual(@as(f32, @floatFromInt(win_w)), scrim.w);
    try std.testing.expectEqual(@as(f32, @floatFromInt(win_h)), scrim.h);

    // Card rect matches overlayRect.
    const card = overlayRect(win_w, win_h, metrics, visible);
    const card_quad = batch.solids.items[1];
    try std.testing.expectEqual(@as(f32, @floatFromInt(card.x)), card_quad.x);
    try std.testing.expectEqual(@as(f32, @floatFromInt(card.y)), card_quad.y);
    try std.testing.expectEqual(@as(f32, @floatFromInt(card.w)), card_quad.w);
    try std.testing.expectEqual(@as(f32, @floatFromInt(card.h)), card_quad.h);

    // Query prompt text is `> sp_`.
    try std.testing.expect(texts.items.len >= 1 + visible * 2);
    try std.testing.expectEqualStrings("> sp_", texts.items[0].text);

    // Hit testing matches every rendered row and rejects outside points.
    const layout = computeLayout(win_w, win_h, metrics, visible);
    for (0..visible) |r| {
        const px = layout.rows_x + @divTrunc(layout.rows_w, 2);
        const py = layout.rows_y + @as(i32, @intCast(r)) * layout.row_h + @divTrunc(layout.row_h, 2);
        try std.testing.expectEqual(@as(?usize, r), state.hitTestRow(win_w, win_h, metrics, px, py));
    }
    try std.testing.expectEqual(@as(?usize, null), state.hitTestRow(win_w, win_h, metrics, 0, 0));
    try std.testing.expectEqual(@as(?usize, null), state.hitTestRow(win_w, win_h, metrics, layout.input.x + 10, layout.input.y + 5));
    try std.testing.expectEqual(
        @as(?usize, null),
        state.hitTestRow(win_w, win_h, metrics, layout.rows_x + 10, layout.rows_y + @as(i32, @intCast(visible)) * layout.row_h + 1),
    );
}
