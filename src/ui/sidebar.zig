//! Session list grouped by whose turn it is, detail bar above the terminal and
//! "new session" menu. Each frame draws itself and records what every area does,
//! so a click always hits what is on screen.

const std = @import("std");
const types = @import("types.zig");
const gl_renderer = @import("gl_renderer.zig");
const icons = @import("icons.zig");
const strings = @import("strings.zig");

pub const Provider = enum { terminal, claude, codex, agy };
/// `asleep`: hibernated by its dash, with no process and no workspace.
pub const Turn = enum { idle, working, waiting, asleep };
const group_order = [_]Turn{ .waiting, .working, .idle, .asleep };
pub const Font = types.UiFont;

pub const Session = struct {
    id: u32,
    provider: Provider,
    turn: Turn,
    title: []const u8,
    subtitle: []const u8,
    /// How long it has been waiting; null when it is not.
    waiting_ms: ?i64 = null,
    /// How full the agent's context is; null when unknown.
    context_pct: ?u8 = null,
    read_only: bool,
    unprotected: bool = false,
    active: bool,
    has_alert: bool,
    /// Set when a click can wake it.
    wake_id: ?[]const u8 = null,
};

pub const Detail = struct {
    title: []const u8,
    path: []const u8,
    git_branch: []const u8,
    memory_mib: u64,
    mode: []const u8,
    read_only: bool,
    unprotected: bool = false,
    /// Whether the permission is a button.
    can_switch: bool,
    denied_count: u64,
    trash_count: u32,
    has_alert: bool,
    hud_open: bool,
};

pub const Target = union(enum) {
    toggle_compact,
    new_menu,
    session: u32,
    wake: struct { provider: Provider, id: []const u8 },
    pick_folder,
    undo_trash,
    open_palette,
    toggle_hud,
    toggle_write,
    clear_alerts,
    pane: u32,
    menu_folder,
    launch: Provider,
    open_panel,
    /// Part of a panel that does nothing, but does not let the click through either.
    surface,
};

pub const Mark = struct {
    x: i32,
    /// Top of the line for text, top of the box for icons.
    y: i32,
    color: types.Rgba,
    what: union(enum) {
        text: struct { font: Font, max_w: i32, bytes: []const u8 },
        icon: struct { kind: icons.Kind, phase: u8 = 0, size: u16 },
    },
};

/// Sizes scale with the interface font; 15 px is the size the design was drawn at.
pub const Metrics = struct {
    em: i32,
    body_h: i32,
    small_h: i32,

    pub fn px(self: Metrics, design: i32) i32 {
        return @divTrunc(design * self.em + 7, 15);
    }

    pub fn compactWidth(self: Metrics) i32 {
        return self.px(64);
    }

    pub fn detailHeight(self: Metrics) i32 {
        return self.px(52);
    }
};

/// Width in pixels of a text in a font.
pub const Measure = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Font, []const u8) i32,

    pub fn width(self: Measure, font: Font, text: []const u8) i32 {
        return self.call(self.context, font, text);
    }
};

/// One frame of the interface. Everything it allocates lives in `arena`.
pub const Scene = struct {
    arena: std.mem.Allocator,
    batch_allocator: std.mem.Allocator,
    batch: *gl_renderer.RenderBatch,
    theme: *const types.ThemeColors,
    text: *const strings.Strings,
    metrics: Metrics,
    measure: Measure,
    pointer: ?[2]i32 = null,
    spinner_phase: u8 = 0,
    marks: std.ArrayList(Mark) = .empty,
    zones: std.ArrayList(Zone) = .empty,

    pub const Zone = struct { rect: types.RectPx, target: Target };

    pub fn fill(self: *Scene, rect: types.RectPx, color: types.Rgba, radius: i32) !void {
        if (rect.w > 0 and rect.h > 0) try self.batch.pushRounded(self.batch_allocator, rect, color, radius, 0);
    }

    pub fn label(self: *Scene, x: i32, y: i32, max_w: i32, font: Font, color: types.Rgba, bytes: []const u8) !void {
        if (max_w <= 0 or bytes.len == 0) return;
        try self.marks.append(self.arena, .{ .x = x, .y = y, .color = color, .what = .{ .text = .{
            .font = font,
            .max_w = max_w,
            .bytes = try self.arena.dupe(u8, bytes),
        } } });
    }

    pub fn sprite(self: *Scene, rect: types.RectPx, size: i32, kind: icons.Kind, color: types.Rgba) !void {
        try self.marks.append(self.arena, .{
            .x = rect.x + @divTrunc(rect.w - size, 2),
            .y = rect.y + @divTrunc(rect.h - size, 2),
            .color = color,
            .what = .{ .icon = .{ .kind = kind, .size = @intCast(size), .phase = if (kind == .spinner) self.spinner_phase else 0 } },
        });
    }

    fn hovered(self: *const Scene, rect: types.RectPx) bool {
        const at = self.pointer orelse return false;
        return rect.contains(at[0], at[1]);
    }

    /// Makes `rect` clickable and lights it up under the pointer.
    pub fn button(self: *Scene, rect: types.RectPx, target: Target, radius: i32) !void {
        if (self.hovered(rect)) try self.fill(rect, self.theme.fg.withAlpha(20), radius);
        try self.zones.append(self.arena, .{ .rect = rect, .target = target });
    }

    pub fn muted(self: *const Scene) types.Rgba {
        return self.theme.fg.withAlpha(175);
    }
};

/// Later zones are drawn on top, so they win.
pub fn hit(zones: []const Scene.Zone, x: i32, y: i32) ?usize {
    var n = zones.len;
    while (n > 0) {
        n -= 1;
        if (zones[n].rect.contains(x, y)) return n;
    }
    return null;
}

fn providerIcon(provider: Provider) icons.Kind {
    return switch (provider) {
        .terminal => .terminal,
        .claude => .claude,
        .codex => .codex,
        .agy => .agy,
    };
}

/// Drops leading folders until the path fits, since its end says where you are.
fn fitPath(scene: *Scene, font: Font, path: []const u8, max_w: i32) ![]const u8 {
    if (scene.measure.width(font, path) <= max_w) return path;
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, at + 1, '/')) |slash| {
        at = slash;
        const shorter = try std.fmt.allocPrint(scene.arena, "…{s}", .{path[at..]});
        if (scene.measure.width(font, shorter) <= max_w) return shorter;
    }
    return if (at == 0) path else path[at + 1 ..];
}

const Permission = struct { icon: icons.Kind, ink: types.Rgba, back_alpha: u8 };

pub fn permissionLook(theme: *const types.ThemeColors, read_only: bool, unprotected: bool) Permission {
    if (unprotected) return .{ .icon = .unlock, .ink = theme.warn_amber, .back_alpha = 50 };
    if (read_only) return .{ .icon = .lock, .ink = theme.fg.withAlpha(220), .back_alpha = 26 };
    return .{ .icon = .pencil, .ink = theme.ok_green, .back_alpha = 40 };
}

const Tile = struct { back: types.Rgba, ink: types.Rgba };

fn providerTile(provider: Provider, theme: *const types.ThemeColors) Tile {
    return switch (provider) {
        .terminal => .{ .back = theme.fg.withAlpha(48), .ink = theme.fg },
        .claude => .{ .back = .fromHex(0xE58B6B), .ink = .fromHex(0x2A120A) },
        .codex => .{ .back = .fromHex(0xE9EAEE), .ink = .fromHex(0x17181C) },
        .agy => .{ .back = .fromHex(0x7FA8F5), .ink = .fromHex(0x0B1730) },
    };
}

fn brand(provider: Provider, text: *const strings.Strings) []const u8 {
    return switch (provider) {
        .terminal => text.terminal,
        .claude => "Claude",
        .codex => "Codex",
        .agy => "AGY",
    };
}

fn turnColor(turn: Turn, theme: *const types.ThemeColors) types.Rgba {
    return switch (turn) {
        .waiting => theme.warn_amber,
        .working => theme.ansi[4],
        .idle, .asleep => theme.fg.withAlpha(175),
    };
}

/// "now", "5 min", "3 h", "2 d".
pub fn waitText(buf: []u8, elapsed_ms: i64, text: *const strings.Strings) []const u8 {
    const minutes = @divTrunc(@max(0, elapsed_ms), std.time.ms_per_min);
    if (minutes == 0) return text.now;
    if (minutes < 60) return std.fmt.bufPrint(buf, "{d} min", .{minutes}) catch "";
    if (minutes < 60 * 24) return std.fmt.bufPrint(buf, "{d} h", .{@divTrunc(minutes, 60)}) catch "";
    return std.fmt.bufPrint(buf, "{d} d", .{@divTrunc(minutes, 60 * 24)}) catch "";
}

/// Programs put a spinner or a logo before the title; the list has its own.
pub fn cleanTitle(raw: []const u8) []const u8 {
    var at: usize = 0;
    while (at < raw.len) {
        const len = std.unicode.utf8ByteSequenceLength(raw[at]) catch return "";
        if (at + len > raw.len) return "";
        const cp = std.unicode.utf8Decode(raw[at..][0..len]) catch return "";
        const starts_title = switch (cp) {
            0...0x7F => std.ascii.isAlphanumeric(@intCast(cp)) or std.mem.indexOfScalar(u8, "/~\"'([#$", @intCast(cp)) != null,
            0xA1, 0xBF, 0xC0...0x1FFF, 0x2E80...0xD7FF, 0xF900...0xFAFF, 0x1F000...0x3FFFF => true,
            else => false,
        };
        if (starts_title) return std.mem.trimEnd(u8, raw[at..], " ");
        at += len;
    }
    return "";
}

pub const SidebarOptions = struct {
    compact: bool,
    /// Pixels scrolled; the result is limited to what the list allows.
    scroll: i32,
    separator_on_right: bool,
    menu_open: bool,
};

/// Returns the scroll actually used.
pub fn emitSidebar(scene: *Scene, area: types.RectPx, sessions: []const Session, options: SidebarOptions) !i32 {
    if (area.w <= 0 or area.h <= 0) return 0;
    const theme = scene.theme;
    const m = scene.metrics;
    try scene.fill(area, theme.sidebar_bg, 0);
    try scene.zones.append(scene.arena, .{ .rect = area, .target = .surface });

    const pad = m.px(8);
    const row_h = m.px(if (options.compact) 48 else 56);
    const heading_h = if (options.compact) m.px(17) else m.small_h + m.px(12);
    const group_gap = m.px(if (options.compact) 0 else 12);
    const button_size = m.px(40);
    const head_h = pad + button_size * @as(i32, if (options.compact) 2 else 1) + m.px(6);
    const list = types.RectPx{ .x = area.x, .y = area.y + head_h, .w = area.w, .h = area.h - head_h };

    // Total height first, to know how far the list can scroll.
    var total: i32 = pad;
    for (group_order) |turn| {
        const count = countTurn(sessions, turn);
        if (count > 0) total += heading_h + row_h * count + group_gap;
    }
    const scroll = std.math.clamp(options.scroll, 0, @max(0, total - list.h));

    var y = list.y - scroll;
    for (group_order) |turn| {
        const count = countTurn(sessions, turn);
        if (count == 0) continue;
        const color = turnColor(turn, theme);
        if (options.compact) {
            if (y > list.y) try scene.fill(.{ .x = area.x + m.px(18), .y = y + @divTrunc(heading_h, 2), .w = area.w - m.px(36), .h = 1 }, theme.fg.withAlpha(45), 0);
        } else if (visible(list, y, heading_h)) {
            const name = switch (turn) {
                .waiting => scene.text.waiting,
                .working => scene.text.working,
                .idle => scene.text.terminals,
                .asleep => scene.text.asleep,
            };
            var number_buf: [12]u8 = undefined;
            const number = std.fmt.bufPrint(&number_buf, "{d}", .{count}) catch "";
            const number_w = scene.measure.width(.small, number);
            const text_y = y + m.px(6);
            const right = area.x + area.w - pad - m.px(12);
            try scene.label(area.x + pad + m.px(10), text_y, right - number_w - area.x - pad - m.px(14), .small, color, name);
            try scene.label(right - number_w, text_y, number_w, .small, color, number);
        }
        y += heading_h;
        for (sessions) |session| {
            if (session.turn != turn) continue;
            // Rows cut by the edge are left out: there is no clipping to draw half of one.
            if (visible(list, y, row_h)) {
                try emitRow(scene, .{ .x = area.x + pad, .y = y, .w = area.w - 2 * pad, .h = row_h - m.px(2) }, session, options.compact);
            }
            y += row_h;
        }
        y += group_gap;
    }

    try emitSidebarHead(scene, area, button_size, options);
    const line_x = if (options.separator_on_right) area.x + area.w - 1 else area.x;
    try scene.fill(.{ .x = line_x, .y = area.y, .w = 1, .h = area.h }, theme.fg.withAlpha(16), 0);
    return scroll;
}

fn countTurn(sessions: []const Session, turn: Turn) i32 {
    var count: i32 = 0;
    for (sessions) |session| count += @intFromBool(session.turn == turn);
    return count;
}

fn visible(list: types.RectPx, y: i32, h: i32) bool {
    return y >= list.y and y + h <= list.y + list.h;
}

fn emitSidebarHead(scene: *Scene, area: types.RectPx, size: i32, options: SidebarOptions) !void {
    const m = scene.metrics;
    const pad = m.px(8);
    const icon_size = m.px(20);
    const center = area.x + @divTrunc(area.w - size, 2);
    const toggle = types.RectPx{ .x = if (options.compact) center else area.x + pad, .y = area.y + pad, .w = size, .h = size };
    const plus: types.RectPx = if (options.compact)
        .{ .x = center, .y = toggle.y + size, .w = size, .h = size }
    else
        .{ .x = area.x + area.w - pad - size, .y = toggle.y, .w = size, .h = size };
    try scene.button(toggle, .toggle_compact, m.px(10));
    try scene.sprite(toggle, icon_size, .sidebar, scene.theme.fg);
    if (options.menu_open) try scene.fill(plus, scene.theme.fg.withAlpha(30), m.px(10));
    try scene.button(plus, .new_menu, m.px(10));
    try scene.sprite(plus, icon_size, .plus, scene.theme.fg);
    if (!options.compact) {
        const x = toggle.x + size + m.px(8);
        try scene.label(x, toggle.y + @divTrunc(size - m.body_h, 2), plus.x - x, .strong, scene.theme.fg, "IZhyll");
    }
}

/// From here on the agent is close to compacting.
const context_warn_pct = 80;

fn emitRow(scene: *Scene, row: types.RectPx, session: Session, compact: bool) !void {
    const m = scene.metrics;
    const theme = scene.theme;
    const radius = m.px(12);
    if (session.has_alert) {
        try scene.fill(row, theme.alert_red.withAlpha(40), radius);
    }
    if (session.active) try scene.fill(row, theme.fg.withAlpha(34), radius);
    const asleep = session.turn == .asleep;
    if (!asleep) {
        try scene.button(row, .{ .session = session.id }, radius);
    } else if (session.wake_id) |id| {
        try scene.button(row, .{ .wake = .{ .provider = session.provider, .id = try scene.arena.dupe(u8, id) } }, radius);
    }

    const tile_size = m.px(36);
    const tile = types.RectPx{
        .x = if (compact) row.x + @divTrunc(row.w - tile_size, 2) else row.x + m.px(10),
        .y = row.y + @divTrunc(row.h - tile_size, 2),
        .w = tile_size,
        .h = tile_size,
    };
    try emitTile(scene, tile, session.provider, session.turn, session.has_alert);
    if (compact) return;

    // Each line ends where its own marks begin.
    var right = row.x + row.w - m.px(12);
    var low_right = right;
    const text_top = row.y + @divTrunc(row.h - m.body_h - m.small_h, 2);
    const x = tile.x + tile.w + m.px(12);
    var wait_buf: [24]u8 = undefined;
    if (session.waiting_ms) |elapsed| {
        const wait = waitText(&wait_buf, elapsed, scene.text);
        const w = scene.measure.width(.small, wait);
        try scene.label(right - w, text_top + @divTrunc(m.body_h - m.small_h, 2), w, .small, theme.warn_amber, wait);
        right -= w + m.px(8);
    }
    if (session.context_pct) |pct| {
        const context = try std.fmt.allocPrint(scene.arena, "{d} %", .{pct});
        const w = scene.measure.width(.small, context);
        const color = if (pct >= context_warn_pct) theme.warn_amber else scene.muted();
        try scene.label(low_right - w, text_top + m.body_h, w, .small, color, context);
        low_right -= w + m.px(8);
    }
    if (session.read_only or session.unprotected) {
        const alone = session.waiting_ms == null and session.context_pct == null;
        const size = m.px(13);
        const top = if (alone) row.y + @divTrunc(row.h - m.small_h, 2) else text_top + m.body_h;
        const color = if (session.unprotected) theme.warn_amber else scene.muted();
        try scene.sprite(.{ .x = low_right - size, .y = top, .w = size, .h = m.small_h }, size, if (session.unprotected) .unlock else .lock, color);
        low_right -= m.px(13 + 8);
        if (alone) right = low_right;
    }
    const title_color = if (session.has_alert) theme.alert_red else if (asleep) scene.muted() else theme.fg;
    try scene.label(x, text_top, right - x, .strong, title_color, session.title);
    try scene.label(x, text_top + m.body_h, low_right - x, .small, scene.muted(), session.subtitle);
}

/// Icon of who runs in a session, with a dot or spinner on its corner for whose turn
/// it is. A ring separates the two.
pub fn emitTile(scene: *Scene, tile: types.RectPx, provider: Provider, turn: Turn, has_alert: bool) !void {
    const m = scene.metrics;
    const look = providerTile(provider, scene.theme);
    try scene.fill(tile, if (turn == .asleep) look.back.withAlpha(90) else look.back, m.px(10));
    try scene.sprite(tile, m.px(20), providerIcon(provider), look.ink);
    const outer = m.px(15);
    const box = types.RectPx{ .x = tile.x + tile.w - outer + m.px(5), .y = tile.y - m.px(5), .w = outer, .h = outer };
    const inner = m.px(9);
    const dot = types.RectPx{ .x = box.x + @divTrunc(outer - inner, 2), .y = box.y + @divTrunc(outer - inner, 2), .w = inner, .h = inner };
    if (has_alert or turn == .waiting) {
        try scene.fill(box, scene.theme.sidebar_bg, outer);
        try scene.fill(dot, if (has_alert) scene.theme.alert_red else scene.theme.warn_amber, inner);
    } else if (turn == .working) {
        try scene.fill(box, scene.theme.sidebar_bg, outer);
        try scene.sprite(box, m.px(12), .spinner, turnColor(.working, scene.theme));
    }
}

pub fn emitDetail(scene: *Scene, area: types.RectPx, detail: Detail) !void {
    const m = scene.metrics;
    if (area.h < m.detailHeight()) return;
    const theme = scene.theme;
    try scene.fill(area, theme.sidebar_bg, 0);
    try scene.zones.append(scene.arena, .{ .rect = area, .target = .surface });

    const gap = m.px(12);
    const left = area.x + m.px(16);
    var right = area.x + area.w - m.px(8);
    const small_y = area.y + @divTrunc(area.h - m.small_h, 2);
    const size = m.px(36);
    const min_text = m.px(120);
    for ([_]struct { icons.Kind, Target, bool }{
        .{ .panel, .toggle_hud, detail.hud_open },
        .{ .search, .open_palette, false },
    }) |entry| {
        if (right - size < left + min_text) break;
        const rect = types.RectPx{ .x = right - size, .y = area.y + @divTrunc(area.h - size, 2), .w = size, .h = size };
        if (entry[2]) try scene.fill(rect, theme.fg.withAlpha(34), m.px(10));
        try scene.button(rect, entry[1], m.px(10));
        try scene.sprite(rect, m.px(18), entry[0], theme.fg);
        right -= size;
    }
    right -= m.px(6);

    const permission = permissionLook(theme, detail.read_only, detail.unprotected);
    right = try emitPill(scene, area, right, left + min_text, detail.mode, permission.ink.withAlpha(permission.back_alpha), permission.ink, .{
        .icon = permission.icon,
        .target = if (detail.can_switch) .toggle_write else null,
    });
    if (detail.trash_count > 0) {
        const undo = try std.fmt.allocPrint(scene.arena, "{s} ({d})", .{ scene.text.undo, detail.trash_count });
        right = try emitPill(scene, area, right, left + min_text, undo, theme.warn_amber.withAlpha(50), theme.warn_amber, .{ .target = .undo_trash });
    }
    if (detail.denied_count > 0) {
        const denied = try std.fmt.allocPrint(scene.arena, "{d} {s}", .{ detail.denied_count, scene.text.denied.of(detail.denied_count) });
        right = try emitPill(scene, area, right, left + min_text, denied, theme.alert_red.withAlpha(50), theme.alert_red, .{});
    }
    const memory = try std.fmt.allocPrint(scene.arena, "{d} MB", .{detail.memory_mib});
    const memory_w = scene.measure.width(.small, memory);
    if (detail.memory_mib > 0 and right - memory_w > left + 2 * min_text) {
        try scene.label(right - memory_w, small_y, memory_w, .small, scene.muted(), memory);
        right -= memory_w + gap;
    }

    // The title gives way to the path, which is also the button to change folder.
    const path = if (detail.git_branch.len > 0)
        try std.fmt.allocPrint(scene.arena, "{s} · {s}", .{ detail.path, detail.git_branch })
    else
        detail.path;
    const chip_extra = m.px(18 + 6 + 20);
    const path_w = scene.measure.width(.small, path);
    const title_w = @min(scene.measure.width(.strong, detail.title), @max(min_text, right - left - gap - path_w - chip_extra));
    const title_color = if (detail.has_alert) theme.alert_red else theme.fg;
    try scene.label(left, area.y + @divTrunc(area.h - m.body_h, 2), @min(title_w, right - left), .strong, title_color, detail.title);
    const chip_x = left + title_w + gap;
    const chip_w = @min(path_w + chip_extra, right - chip_x);
    if (chip_w < chip_extra + @min(path_w, m.px(40))) return;
    const chip = types.RectPx{ .x = chip_x, .y = area.y + @divTrunc(area.h - m.px(32), 2), .w = chip_w, .h = m.px(32) };
    try scene.button(chip, .pick_folder, m.px(10));
    try scene.sprite(.{ .x = chip.x + m.px(10), .y = chip.y, .w = m.px(18), .h = chip.h }, m.px(18), .folder, scene.muted());
    try scene.label(chip.x + m.px(34), small_y, chip.w - chip_extra, .small, scene.muted(), try fitPath(scene, .small, path, chip.w - chip_extra));
}

const PillExtra = struct { icon: ?icons.Kind = null, target: ?Target = null };

/// Pill ending at `right`; returns where the next one may end.
pub fn emitPill(scene: *Scene, area: types.RectPx, right: i32, min_x: i32, text: []const u8, back: types.Rgba, ink: types.Rgba, extra: PillExtra) !i32 {
    const m = scene.metrics;
    const text_w = scene.measure.width(.small, text);
    const icon_w = if (extra.icon != null) m.px(13 + 6) else 0;
    const w = text_w + icon_w + m.px(24);
    if (right - w < min_x) return right;
    const h = m.small_h + m.px(10);
    const rect = types.RectPx{ .x = right - w, .y = area.y + @divTrunc(area.h - h, 2), .w = w, .h = h };
    try scene.fill(rect, back, h);
    if (extra.target) |action| try scene.button(rect, action, h);
    if (extra.icon) |kind| try scene.sprite(.{ .x = rect.x + m.px(12), .y = rect.y, .w = m.px(13), .h = h }, m.px(13), kind, ink);
    try scene.label(rect.x + m.px(12) + icon_w, rect.y + m.px(5), text_w, .small, ink, text);
    return rect.x - m.px(10);
}

pub const Menu = struct {
    /// Preferred top-left corner; the menu is moved inside the window.
    x: i32,
    y: i32,
    window_w: i32,
    window_h: i32,
    folder: []const u8,
    terminal_mode: []const u8,
    agent_mode: []const u8,
    /// Offer the claude-dash panel.
    panel: bool = false,
};

const menu_order = [_]Provider{ .claude, .codex, .agy, .terminal };

/// Call after `beginOverlay`: it covers the terminal.
pub fn emitMenu(scene: *Scene, menu: Menu) !void {
    const m = scene.metrics;
    const theme = scene.theme;
    const pad = m.px(6);
    const row_h = m.px(44);
    const heading_h = m.small_h + m.px(14);
    const w = @min(m.px(340), menu.window_w);
    // The folder row, then one per provider.
    const h = pad * 2 + heading_h + row_h * @as(i32, 1 + menu_order.len) + m.px(9) + if (menu.panel) row_h + m.px(9) else 0;
    const box = types.RectPx{
        .x = std.math.clamp(menu.x, 0, @max(0, menu.window_w - w - pad)),
        .y = std.math.clamp(menu.y, 0, @max(0, menu.window_h - h - pad)),
        .w = w,
        .h = h,
    };
    const shadow = m.px(3);
    try scene.fill(.{ .x = box.x - shadow, .y = box.y - shadow + m.px(4), .w = w + 2 * shadow, .h = h + 2 * shadow }, .{ .r = 0, .g = 0, .b = 0, .a = 70 }, m.px(17));
    // The sidebar color, lifted a little: an opaque base with a light veil on top.
    try scene.fill(box, theme.sidebar_bg.withAlpha(255), m.px(14));
    try scene.fill(box, theme.fg.withAlpha(24), m.px(14));
    try scene.zones.append(scene.arena, .{ .rect = box, .target = .surface });

    const x = box.x + pad;
    const inner_w = w - 2 * pad;
    var y = box.y + pad;
    try scene.label(x + m.px(12), y + m.px(8), inner_w - m.px(24), .small, scene.muted(), scene.text.new_session_in);
    y += heading_h;

    const folder = types.RectPx{ .x = x, .y = y, .w = inner_w, .h = row_h };
    try scene.button(folder, .menu_folder, m.px(9));
    try scene.sprite(.{ .x = x + m.px(12), .y = y, .w = m.px(20), .h = row_h }, m.px(20), .folder, theme.fg);
    const change_w = scene.measure.width(.small, scene.text.change);
    const small_y = y + @divTrunc(row_h - m.small_h, 2);
    try scene.label(x + inner_w - m.px(12) - change_w, small_y, change_w, .small, theme.ansi[4], scene.text.change);
    const folder_w = inner_w - m.px(44 + 24) - change_w;
    try scene.label(x + m.px(44), y + @divTrunc(row_h - m.body_h, 2), folder_w, .body, theme.fg, try fitPath(scene, .body, menu.folder, folder_w));
    y += row_h + m.px(4);
    try scene.fill(.{ .x = x + m.px(8), .y = y, .w = inner_w - m.px(16), .h = 1 }, theme.fg.withAlpha(35), 0);
    y += m.px(5);

    for (menu_order) |provider| {
        const mode = if (provider == .terminal) menu.terminal_mode else menu.agent_mode;
        try emitMenuRow(scene, .{ .x = x, .y = y, .w = inner_w, .h = row_h }, .{ .launch = provider }, providerTile(provider, theme), providerIcon(provider), brand(provider, scene.text), mode, scene.muted());
        y += row_h;
    }
    if (menu.panel) {
        // Apart from the rest, because it is the only one without protection.
        try scene.fill(.{ .x = x + m.px(8), .y = y + m.px(4), .w = inner_w - m.px(16), .h = 1 }, theme.fg.withAlpha(35), 0);
        y += m.px(9);
        try emitMenuRow(scene, .{ .x = x, .y = y, .w = inner_w, .h = row_h }, .open_panel, providerTile(.terminal, theme), .panel, scene.text.dash_panel, scene.text.unprotected, theme.warn_amber);
    }
}

fn emitMenuRow(scene: *Scene, row: types.RectPx, target: Target, look: Tile, kind: icons.Kind, name: []const u8, mode: []const u8, mode_color: types.Rgba) !void {
    const m = scene.metrics;
    try scene.button(row, target, m.px(9));
    const tile = types.RectPx{ .x = row.x + m.px(9), .y = row.y + @divTrunc(row.h - m.px(26), 2), .w = m.px(26), .h = m.px(26) };
    try scene.fill(tile, look.back, m.px(8));
    try scene.sprite(tile, m.px(15), kind, look.ink);
    const mode_w = scene.measure.width(.small, mode);
    const mode_x = row.x + row.w - m.px(12) - mode_w;
    try scene.label(mode_x, row.y + @divTrunc(row.h - m.small_h, 2), mode_w, .small, mode_color, mode);
    try scene.label(row.x + m.px(44), row.y + @divTrunc(row.h - m.body_h, 2), mode_x - row.x - m.px(52), .body, scene.theme.fg, name);
}

/// "Claude · folder" for agents; the folder alone for terminals.
pub fn subtitle(arena: std.mem.Allocator, provider: Provider, place: []const u8, pane_count: usize, text: *const strings.Strings) ![]const u8 {
    const base = if (provider == .terminal) place else try std.fmt.allocPrint(arena, "{s} · {s}", .{ brand(provider, text), place });
    if (pane_count < 2) return base;
    return std.fmt.allocPrint(arena, "{s} · {d} {s}", .{ base, pane_count, text.panes.of(pane_count) });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

pub const TestFrame = struct {
    arena: std.heap.ArenaAllocator,
    batch: gl_renderer.RenderBatch,
    theme: types.ThemeColors = .{},
    scene: Scene = undefined,

    fn eightPerByte(_: *anyopaque, _: Font, bytes: []const u8) i32 {
        return @intCast(bytes.len * 8);
    }

    pub fn start(self: *TestFrame) void {
        self.* = .{ .arena = .init(std.testing.allocator), .batch = .init() };
        self.scene = .{
            .arena = self.arena.allocator(),
            .batch_allocator = std.testing.allocator,
            .batch = &self.batch,
            .theme = &self.theme,
            .text = strings.forLocale("es"),
            .metrics = .{ .em = 15, .body_h = 20, .small_h = 17 },
            .measure = .{ .context = self, .call = eightPerByte },
        };
    }

    pub fn deinit(self: *TestFrame) void {
        self.batch.deinit(std.testing.allocator);
        self.arena.deinit();
    }

    pub fn textY(self: *const TestFrame, bytes: []const u8) ?i32 {
        for (self.scene.marks.items) |mark| switch (mark.what) {
            .text => |t| if (std.mem.eql(u8, t.bytes, bytes)) return mark.y,
            .icon => {},
        };
        return null;
    }

    fn sessionAt(self: *const TestFrame, id: u32) ?types.RectPx {
        for (self.scene.zones.items) |zone| switch (zone.target) {
            .session => |found| if (found == id) return zone.rect,
            else => {},
        };
        return null;
    }
};

fn testSession(id: u32, turn: Turn, title: []const u8) Session {
    return .{
        .id = id,
        .provider = if (turn == .idle) .terminal else .claude,
        .turn = turn,
        .title = title,
        .subtitle = "lugar",
        .waiting_ms = if (turn == .waiting) 120_000 else null,
        .read_only = id == 1,
        .active = id == 1,
        .has_alert = false,
    };
}

const test_area = types.RectPx{ .x = 0, .y = 0, .w = 296, .h = 700 };
const test_options = SidebarOptions{ .compact = false, .scroll = 0, .separator_on_right = true, .menu_open = false };

test "sessions are grouped by turn, empty groups are hidden and clicks land on their row" {
    var frame: TestFrame = undefined;
    frame.start();
    defer frame.deinit();
    const sessions = [_]Session{ testSession(1, .idle, "uno"), testSession(2, .waiting, "dos"), testSession(3, .idle, "tres") };
    _ = try emitSidebar(&frame.scene, test_area, &sessions, test_options);

    try std.testing.expect(frame.textY("Trabajando") == null);
    try std.testing.expect(frame.textY("Te esperan").? < frame.textY("dos").?);
    try std.testing.expect(frame.textY("dos").? < frame.textY("Terminales").?);
    try std.testing.expect(frame.textY("Terminales").? < frame.textY("uno").?);
    try std.testing.expect(frame.textY("2 min") != null);
    for ([_]u32{ 1, 2, 3 }) |id| {
        const row = frame.sessionAt(id).?;
        const zone = hit(frame.scene.zones.items, row.x + 5, row.y + 5).?;
        try std.testing.expectEqual(Target{ .session = id }, frame.scene.zones.items[zone].target);
    }
    // Free space belongs to the sidebar, not to the terminal below.
    const empty = hit(frame.scene.zones.items, 100, 690).?;
    try std.testing.expectEqual(Target.surface, frame.scene.zones.items[empty].target);
    try std.testing.expectEqual(@as(?usize, null), hit(frame.scene.zones.items, 400, 100));
}

test "context is shown, and a sleeping session is listed last and wakes only with an id" {
    var frame: TestFrame = undefined;
    frame.start();
    defer frame.deinit();
    var busy = testSession(1, .waiting, "despierta");
    busy.context_pct = 16;
    var sleeper = testSession(0, .asleep, "con id");
    sleeper.wake_id = "d0472c0e";
    const sessions = [_]Session{ testSession(0, .asleep, "zurl"), sleeper, busy, testSession(2, .idle, "shell") };
    _ = try emitSidebar(&frame.scene, test_area, &sessions, test_options);
    try std.testing.expectEqual(frame.textY("lugar"), frame.textY("16 %"));
    try std.testing.expect(frame.textY("shell").? < frame.textY("Dormidas").?);
    try std.testing.expect(frame.textY("Dormidas").? < frame.textY("zurl").?);
    try std.testing.expectEqual(@as(?types.RectPx, null), frame.sessionAt(0));
    const zones = frame.scene.zones.items;
    const still = zones[hit(zones, 100, frame.textY("zurl").?).?].target;
    try std.testing.expectEqual(Target.surface, still);
    const wakes = zones[hit(zones, 100, frame.textY("con id").?).?].target;
    try std.testing.expectEqualStrings("d0472c0e", wakes.wake.id);
}

test "a long list scrolls to its end and never draws over the head" {
    var sessions: [30]Session = undefined;
    for (&sessions, 0..) |*session, n| session.* = testSession(@intCast(n + 1), .idle, "sesión");
    for ([_]bool{ false, true }) |compact| {
        var options = test_options;
        options.compact = compact;
        var top: TestFrame = undefined;
        top.start();
        defer top.deinit();
        try std.testing.expectEqual(@as(i32, 0), try emitSidebar(&top.scene, test_area, &sessions, options));
        try std.testing.expect(top.sessionAt(1) != null and top.sessionAt(30) == null);

        options.scroll = 1_000_000;
        var bottom: TestFrame = undefined;
        bottom.start();
        defer bottom.deinit();
        try std.testing.expect(try emitSidebar(&bottom.scene, test_area, &sessions, options) < 1_000_000);
        try std.testing.expect(bottom.sessionAt(1) == null and bottom.sessionAt(30) != null);
        for (bottom.scene.zones.items) |zone| switch (zone.target) {
            .session => try std.testing.expect(zone.rect.y >= 50 and zone.rect.y + zone.rect.h <= test_area.h),
            else => {},
        };
    }
}

test "the panel is offered only with claude-dash, marked as unprotected" {
    for ([_]bool{ false, true }) |panel| {
        var frame: TestFrame = undefined;
        frame.start();
        defer frame.deinit();
        try emitMenu(&frame.scene, .{ .x = 0, .y = 0, .window_w = 1200, .window_h = 800, .folder = "/p", .terminal_mode = "Solo lectura", .agent_mode = "Puede editar", .panel = panel });
        var found = false;
        for (frame.scene.zones.items) |zone| found = found or zone.target == .open_panel;
        try std.testing.expectEqual(panel, found);
        try std.testing.expectEqual(panel, frame.textY("Sin protección") != null);
    }
}

test "the detail bar keeps its parts apart at any width" {
    const detail = Detail{
        .title = "Pulir la barra",
        .path = "~/Development/ISyCo_Git/IZhyll",
        .git_branch = "main",
        .memory_mib = 532,
        .mode = "Solo lectura",
        .read_only = true,
        .can_switch = true,
        .denied_count = 2,
        .trash_count = 1,
        .has_alert = false,
        .hud_open = true,
    };
    var width: i32 = 64;
    while (width <= 1600) : (width += 48) {
        var frame: TestFrame = undefined;
        frame.start();
        defer frame.deinit();
        try emitDetail(&frame.scene, .{ .x = 0, .y = 0, .w = width, .h = frame.scene.metrics.detailHeight() }, detail);
        const marks = frame.scene.marks.items;
        for (marks, 0..) |a, n| {
            const a_end = a.x + markWidth(a);
            try std.testing.expect(a.x >= 0 and a_end <= width);
            for (marks[n + 1 ..]) |b| try std.testing.expect(a_end <= b.x or b.x + markWidth(b) <= a.x);
        }
    }
}

test "the folder button is there even in the home folder" {
    var frame: TestFrame = undefined;
    frame.start();
    defer frame.deinit();
    try emitDetail(&frame.scene, .{ .x = 0, .y = 0, .w = 1000, .h = 52 }, .{
        .title = "Terminal",
        .path = "~",
        .git_branch = "",
        .memory_mib = 1,
        .mode = "Solo lectura",
        .read_only = true,
        .can_switch = true,
        .denied_count = 0,
        .trash_count = 0,
        .has_alert = false,
        .hud_open = false,
    });
    for (frame.scene.zones.items) |zone| {
        if (zone.target == .pick_folder) break;
    } else return error.NoFolderButton;
}

fn markWidth(mark: Mark) i32 {
    return switch (mark.what) {
        .text => |t| @min(t.max_w, @as(i32, @intCast(t.bytes.len * 8))),
        .icon => |i| i.size,
    };
}

test "the menu stays in the window and offers the folder and every kind" {
    for ([_][2]i32{ .{ 1280, 760 }, .{ 400, 300 }, .{ 120, 90 } }) |size| {
        var frame: TestFrame = undefined;
        frame.start();
        defer frame.deinit();
        try emitMenu(&frame.scene, .{ .x = 5000, .y = 5000, .window_w = size[0], .window_h = size[1], .folder = "~/x", .terminal_mode = "Solo lectura", .agent_mode = "Puede editar" });
        const box = frame.scene.zones.items[0].rect;
        try std.testing.expect(box.x >= 0 and box.y >= 0 and box.x + box.w <= size[0]);
        try std.testing.expectEqual(2 + menu_order.len, frame.scene.zones.items.len);
    }
}

test "titles lose the program's own spinner and waits stay short" {
    try std.testing.expectEqualStrings("Pulir la barra", cleanTitle("✳ Pulir la barra "));
    try std.testing.expectEqualStrings("¿Seguimos?", cleanTitle("⠐ ¿Seguimos?"));
    try std.testing.expectEqualStrings("~/x", cleanTitle("~/x"));
    try std.testing.expectEqualStrings("漢字", cleanTitle("● 漢字"));
    try std.testing.expectEqualStrings("", cleanTitle("✳ "));
    try std.testing.expectEqualStrings("", cleanTitle("\xff"));
    var buf: [24]u8 = undefined;
    const es = strings.forLocale("es");
    try std.testing.expectEqualStrings("ahora", waitText(&buf, 59_999, es));
    try std.testing.expectEqualStrings("59 min", waitText(&buf, 3_599_999, es));
    try std.testing.expectEqualStrings("2 h", waitText(&buf, 7_200_000, es));
}
