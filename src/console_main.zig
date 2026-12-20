//! IZhyll Console — native Linux GPU-accelerated terminal emulator (SDL2 + OpenGL 3.3 +
//! FreeType2 + Fontconfig + HarfBuzz) with Zero-Top-Tabs layout and per-pane Landlock.

const std = @import("std");
const linux = std.os.linux;
const term_contracts = @import("term/contracts.zig");
const term_keyboard = @import("term/keyboard.zig");
const term_mux = @import("term/mux.zig");
const term_pty = @import("term/pty.zig");
const term_session = @import("term/session.zig");
const term_watcher = @import("term/agent_watcher.zig");
const ui_types = @import("ui/types.zig");
const font_atlas = @import("ui/font_atlas.zig");
const gl_renderer = @import("ui/gl_renderer.zig");
const window_mod = @import("ui/window.zig");

const CliConfig = struct {
    security: term_contracts.PaneSecurityProfile = .{},
    shell_bin: ?[]const u8 = null,
    command: ?[]const u8 = null,
    font_family: []const u8 = "DejaVu Sans Mono",
    font_size_pt: u16 = 12,
    tab_position: term_contracts.TabPosition = .sidebar_left,
    sidebar_width_px: u16 = 210,
    status_bar_px: u16 = 26,
    smoke_frames: ?u32 = null,
};

fn monotonicMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn parseArgs(args: []const [:0]const u8) CliConfig {
    var cfg = CliConfig{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--readonly")) {
            cfg.security.mode = .readonly;
        } else if ((std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--workspace")) and i + 1 < args.len) {
            i += 1;
            cfg.security.mode = .workspace_safe;
            cfg.security.workspace_root = args[i];
        } else if ((std.mem.eql(u8, arg, "-W") or std.mem.eql(u8, arg, "--workspace-dev")) and i + 1 < args.len) {
            i += 1;
            cfg.security.mode = .workspace_dev;
            cfg.security.workspace_root = args[i];
        } else if (std.mem.eql(u8, arg, "--safe-delete")) {
            cfg.security.safe_delete = true;
        } else if (std.mem.eql(u8, arg, "--receipts") and i + 1 < args.len) {
            i += 1;
            cfg.security.receipts_path = args[i];
        } else if (std.mem.eql(u8, arg, "--shell") and i + 1 < args.len) {
            i += 1;
            cfg.shell_bin = args[i];
        } else if (std.mem.eql(u8, arg, "-c") and i + 1 < args.len) {
            i += 1;
            cfg.command = args[i];
        } else if (std.mem.eql(u8, arg, "--font") and i + 1 < args.len) {
            i += 1;
            cfg.font_family = args[i];
        } else if (std.mem.eql(u8, arg, "--font-size") and i + 1 < args.len) {
            i += 1;
            cfg.font_size_pt = std.fmt.parseInt(u16, args[i], 10) catch 12;
        } else if (std.mem.eql(u8, arg, "--sidebar") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "left")) cfg.tab_position = .sidebar_left else if (std.mem.eql(u8, args[i], "right")) cfg.tab_position = .sidebar_right else if (std.mem.eql(u8, args[i], "bottom")) cfg.tab_position = .bottom else if (std.mem.eql(u8, args[i], "hidden")) cfg.tab_position = .hidden;
        } else if (std.mem.eql(u8, arg, "--smoke-frames") and i + 1 < args.len) {
            i += 1;
            cfg.smoke_frames = std.fmt.parseInt(u32, args[i], 10) catch 5;
        }
    }
    return cfg;
}

fn resolveDefaultShell(allocator: std.mem.Allocator, exe_path: []const u8, override: ?[]const u8) ![]const u8 {
    if (override) |bin| return allocator.dupe(u8, bin);
    if (std.mem.lastIndexOfScalar(u8, exe_path, '/')) |slash| {
        const sibling = try std.fmt.allocPrintSentinel(allocator, "{s}/izhyll", .{exe_path[0..slash]}, 0);
        if (linux.errno(linux.access(sibling.ptr, linux.X_OK)) == .SUCCESS) {
            return sibling;
        }
        allocator.free(sibling);
    }
    return allocator.dupe(u8, "izhyll");
}

fn resolveTermColor(color: term_contracts.Color, default_rgba: ui_types.Rgba, theme: *const ui_types.ThemeColors) ui_types.Rgba {
    return switch (color) {
        .default => default_rgba,
        .indexed => |idx| theme.resolveIndexed(idx),
        .rgb => |rgb| .{ .r = rgb.r, .g = rgb.g, .b = rgb.b, .a = 255 },
    };
}

fn mapUiKeyToTermKey(key: ui_types.KeyInput) term_contracts.KeyEvent {
    return .{
        .key = switch (key.key) {
            .char => |cp| .{ .char = cp },
            .enter => .enter,
            .tab => .tab,
            .backspace => .backspace,
            .escape => .escape,
            .up => .up,
            .down => .down,
            .left => .left,
            .right => .right,
            .home => .home,
            .end => .end,
            .insert => .insert,
            .delete => .delete,
            .page_up => .page_up,
            .page_down => .page_down,
            .f => |n| .{ .f = n },
        },
        .mods = .{
            .shift = key.mods.shift,
            .alt = key.mods.alt,
            .ctrl = key.mods.ctrl,
            .super = key.mods.super,
        },
        .repeat = key.repeat,
    };
}

fn drawTextRun(
    allocator: std.mem.Allocator,
    batch: *gl_renderer.RenderBatch,
    atlas: *font_atlas.FontAtlas,
    metrics: ui_types.CellMetrics,
    start_x: i32,
    start_y: i32,
    max_width_px: i32,
    text: []const u8,
    color: ui_types.Rgba,
) !void {
    var x = start_x;
    var view = std.unicode.Utf8View.initUnchecked(text);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (x + @as(i32, metrics.width_px) > start_x + max_width_px) break;
        if (cp != ' ') {
            const glyph = atlas.getOrRasterizeCodepoint(cp, false) catch continue;
            try batch.pushGlyph(allocator, x, start_y, metrics, glyph, atlas.atlas_width, atlas.atlas_height, color);
        }
        x += @as(i32, metrics.width_px);
    }
}

fn computeContentRect(win_w: i32, win_h: i32, cfg: *const CliConfig) ui_types.RectPx {
    const sb_w: i32 = switch (cfg.tab_position) {
        .sidebar_left, .sidebar_right => @min(@as(i32, cfg.sidebar_width_px), @divTrunc(win_w, 3)),
        .bottom, .hidden => 0,
    };
    const bot_h: i32 = switch (cfg.tab_position) {
        .hidden => 0,
        .bottom => @as(i32, cfg.status_bar_px) * 2,
        .sidebar_left, .sidebar_right => @as(i32, cfg.status_bar_px),
    };
    const x: i32 = if (cfg.tab_position == .sidebar_left) sb_w else 0;
    return .{
        .x = x,
        .y = 0,
        .w = @max(64, win_w - sb_w),
        .h = @max(32, win_h - bot_h),
    };
}

fn buildFrameBatch(
    allocator: std.mem.Allocator,
    batch: *gl_renderer.RenderBatch,
    mgr: *term_session.SessionManager,
    atlas: *font_atlas.FontAtlas,
    metrics: ui_types.CellMetrics,
    theme: *const ui_types.ThemeColors,
    win_w: i32,
    win_h: i32,
    cfg: *const CliConfig,
) !void {
    batch.clear();
    const content = computeContentRect(win_w, win_h, cfg);
    const cell_w: i32 = @max(1, @as(i32, metrics.width_px));
    const cell_h: i32 = @max(1, @as(i32, metrics.height_px));

    // 1. Zero-Top-Tabs Chrome: Vertical Sidebar (left/right) + Bottom Status Rail
    if (cfg.tab_position == .sidebar_left or cfg.tab_position == .sidebar_right) {
        const sb_w: i32 = @min(@as(i32, cfg.sidebar_width_px), @divTrunc(win_w, 3));
        const sb_x: i32 = if (cfg.tab_position == .sidebar_left) 0 else win_w - sb_w;
        try batch.pushSolid(allocator, .{ .x = sb_x, .y = 0, .w = sb_w, .h = win_h }, theme.sidebar_bg);
        const sep_x = if (cfg.tab_position == .sidebar_left) sb_w - 1 else sb_x;
        try batch.pushSolid(allocator, .{ .x = sep_x, .y = 0, .w = 1, .h = win_h }, theme.divider);

        try drawTextRun(allocator, batch, atlas, metrics, sb_x + 10, 10, sb_w - 20, "IZHYLL CONSOLE", theme.cursor);

        const summaries = try mgr.mux.listWorkspaces(allocator);
        defer allocator.free(summaries);
        var item_y: i32 = 16 + cell_h + 10;
        for (summaries) |ws| {
            const row_h = cell_h + 10;
            if (ws.active) {
                try batch.pushSolid(allocator, .{ .x = sb_x + 6, .y = item_y, .w = sb_w - 12, .h = row_h }, theme.selection_bg);
                try batch.pushSolid(allocator, .{ .x = sb_x + 6, .y = item_y, .w = 3, .h = row_h }, theme.divider_focused);
            }
            const dot_color = if (ws.has_alert) theme.alert_red else switch (ws.focused_mode) {
                .readonly => theme.ok_green,
                .workspace_safe => theme.warn_amber,
                .workspace_dev => theme.divider_focused,
            };
            try batch.pushSolid(allocator, .{ .x = sb_x + 14, .y = item_y + @divTrunc(row_h - 8, 2), .w = 8, .h = 8 }, dot_color);
            try drawTextRun(allocator, batch, atlas, metrics, sb_x + 28, item_y + 5, sb_w - 36, ws.name, theme.fg);
            item_y += row_h + 4;
        }
    }

    // 2. Render visible split panes in content rect
    const viewport_cells = term_mux.Rect{
        .x = 0,
        .y = 0,
        .w = @intCast(@max(2, @divTrunc(content.w, cell_w))),
        .h = @intCast(@max(1, @divTrunc(content.h, cell_h))),
    };
    const layouts = try mgr.mux.computeLayout(viewport_cells, 1, allocator);
    defer allocator.free(layouts);

    for (layouts) |layout| {
        const pane = mgr.paneById(layout.pane_id) orelse continue;
        const px_rect = ui_types.RectPx{
            .x = content.x + @as(i32, layout.rect.x) * cell_w,
            .y = content.y + @as(i32, layout.rect.y) * cell_h,
            .w = @as(i32, layout.rect.w) * cell_w,
            .h = @as(i32, layout.rect.h) * cell_h,
        };

        const border_col = if (mgr.mux.paneMeta(layout.pane_id)) |meta|
            (if (meta.unread_alert) theme.alert_red else if (layout.focused) theme.divider_focused else theme.divider)
        else
            theme.divider;
        if (layouts.len > 1 or layout.focused) {
            try batch.pushSplitBorder(allocator, px_rect, if (layout.focused) 2 else 1, border_col);
        }

        const grid = &pane.emu.grid;
        const rows = @min(grid.rows, layout.rect.h);
        const cols = @min(grid.cols, layout.rect.w);

        for (0..rows) |r| {
            const cy = px_rect.y + @as(i32, @intCast(r)) * cell_h;
            for (0..cols) |c| {
                const cell = grid.cellAt(@intCast(r), @intCast(c));
                if (cell.style.flags.wide_trail) continue;
                const cx = px_rect.x + @as(i32, @intCast(c)) * cell_w;
                var fg = resolveTermColor(cell.style.fg, theme.fg, theme);
                var bg = resolveTermColor(cell.style.bg, theme.bg, theme);
                if (cell.style.flags.inverse) {
                    const tmp = fg;
                    fg = bg;
                    bg = tmp;
                }
                if (cell.style.flags.dim) {
                    fg = fg.withAlpha(165);
                }
                if (bg.r != theme.bg.r or bg.g != theme.bg.g or bg.b != theme.bg.b) {
                    const span: i32 = if (cell.style.flags.wide_lead) 2 else 1;
                    try batch.pushSolid(allocator, .{ .x = cx, .y = cy, .w = cell_w * span, .h = cell_h }, bg);
                }
                if (!cell.style.flags.hidden and cell.codepoint != ' ' and cell.codepoint != 0) {
                    const drew_box = try batch.pushBoxDrawing(allocator, cell.codepoint, cx, cy, metrics, fg);
                    if (!drew_box) {
                        const glyph = atlas.getOrRasterizeCodepoint(cell.codepoint, cell.style.flags.bold) catch continue;
                        try batch.pushGlyph(allocator, cx, cy, metrics, glyph, atlas.atlas_width, atlas.atlas_height, fg);
                    }
                }
                if (cell.style.flags.underline != .none) {
                    const ul_col = resolveTermColor(cell.style.underline_color, fg, theme);
                    const ul_kind: ui_types.UnderlineKind = @enumFromInt(@intFromEnum(cell.style.flags.underline));
                    try batch.pushUnderline(allocator, cx, cy, 1, metrics, ul_kind, ul_col);
                }
                if (cell.style.flags.strikethrough) {
                    try batch.pushStrikethrough(allocator, cx, cy, 1, metrics, fg);
                }
            }
        }

        if (grid.cursor.visible and grid.cursor.row < rows and grid.cursor.col < cols) {
            const cur_x = px_rect.x + @as(i32, grid.cursor.col) * cell_w;
            const cur_y = px_rect.y + @as(i32, grid.cursor.row) * cell_h;
            const shape: ui_types.CursorShape = switch (grid.cursor.style) {
                .block_blink, .block_steady => .block,
                .underline_blink, .underline_steady => .underline,
                .bar_blink, .bar_steady => .bar,
            };
            const cur_col = if (layout.focused) theme.cursor.withAlpha(190) else theme.divider.withAlpha(140);
            try batch.pushCursor(allocator, cur_x, cur_y, metrics, shape, cur_col);
        }
    }

    // 3. Bottom Status Rail (always bottom, never top tabs)
    if (cfg.tab_position != .hidden) {
        const bar_h: i32 = @as(i32, cfg.status_bar_px);
        const bar_y = win_h - bar_h;
        try batch.pushSolid(allocator, .{ .x = content.x, .y = bar_y, .w = content.w, .h = bar_h }, theme.sidebar_bg);
        try batch.pushSolid(allocator, .{ .x = content.x, .y = bar_y, .w = content.w, .h = 1 }, theme.divider);
        const focused_id = mgr.mux.activePaneId();
        if (mgr.paneById(focused_id)) |fpane| {
            if (mgr.mux.paneMeta(focused_id)) |meta| {
                const status = try term_watcher.formatStatusLine(allocator, meta.security, &fpane.telemetry);
                defer allocator.free(status);
                const status_col = if (meta.unread_alert) theme.alert_red else theme.fg;
                try drawTextRun(allocator, batch, atlas, metrics, content.x + 10, bar_y + 4, content.w - 20, status, status_col);
            }
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.page_allocator;
    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);

    var cfg = parseArgs(args);
    const shell_bin = try resolveDefaultShell(allocator, if (args.len > 0) args[0] else "izhyll-console", cfg.shell_bin);
    defer allocator.free(shell_bin);

    var win = try window_mod.Window.init(.{
        .title = "IZhyll Console",
        .width = 1280,
        .height = 760,
        .vsync = cfg.smoke_frames == null,
    });
    defer win.deinit();

    var renderer = try gl_renderer.GlRenderer.init(window_mod.Window.glGetProcAddress);
    defer renderer.deinit();

    var atlas = try font_atlas.FontAtlas.init(allocator, .{
        .family = cfg.font_family,
        .size_pt = cfg.font_size_pt,
    });
    defer atlas.deinit();
    const metrics = atlas.cellMetrics();
    const theme = ui_types.ThemeColors{};

    const initial_size = win.drawableSize();
    const init_content = computeContentRect(@intCast(initial_size.width_px), @intCast(initial_size.height_px), &cfg);
    const init_cols: u16 = @intCast(@max(20, @divTrunc(init_content.w, @max(1, @as(i32, metrics.width_px)))));
    const init_rows: u16 = @intCast(@max(6, @divTrunc(init_content.h, @max(1, @as(i32, metrics.height_px)))));

    const use_izhyll_flags = std.mem.endsWith(u8, shell_bin, "izhyll");
    const init_argv = if (use_izhyll_flags)
        try term_session.buildIzhyllArgv(allocator, shell_bin, cfg.security, cfg.command)
    else if (cfg.command) |cmd|
        try allocator.dupe([]const u8, &.{ shell_bin, "-c", cmd })
    else
        try allocator.dupe([]const u8, &.{shell_bin});
    defer allocator.free(init_argv);

    var mgr = try term_session.SessionManager.init(
        allocator,
        "Workspace 1",
        cfg.security,
        .{ .argv = init_argv, .cols = init_cols, .rows = init_rows },
        term_contracts.default_scrollback_lines,
    );
    defer mgr.deinit();

    var batch = gl_renderer.RenderBatch.init();
    defer batch.deinit(allocator);

    var running = true;
    var needs_redraw = true;
    var win_w: u32 = initial_size.width_px;
    var win_h: u32 = initial_size.height_px;
    var frames_rendered: u32 = 0;

    while (running) {
        const now_ms = monotonicMs();
        const bytes_read = try mgr.pump(if (needs_redraw) 1 else 16, now_ms);
        if (bytes_read > 0) needs_redraw = true;

        while (try win.pollEvent(allocator)) |owned_ev| {
            var ev = owned_ev;
            defer ev.deinit(allocator);
            switch (ev.event) {
                .quit => running = false,
                .redraw => needs_redraw = true,
                .resized => |sz| {
                    win_w = sz.width_px;
                    win_h = sz.height_px;
                    const content = computeContentRect(@intCast(win_w), @intCast(win_h), &cfg);
                    const cell_vp = term_mux.Rect{
                        .x = 0,
                        .y = 0,
                        .w = @intCast(@max(2, @divTrunc(content.w, @max(1, @as(i32, metrics.width_px))))),
                        .h = @intCast(@max(1, @divTrunc(content.h, @max(1, @as(i32, metrics.height_px))))),
                    };
                    try mgr.syncLayoutSizes(cell_vp, 1);
                    needs_redraw = true;
                },
                .focus_changed => |focused| {
                    if (mgr.paneById(mgr.mux.activePaneId())) |fpane| {
                        const seq = term_keyboard.encodeFocus(focused, fpane.emu.modes);
                        if (seq.len > 0) mgr.sendInput(fpane.id, seq) catch {};
                    }
                    needs_redraw = true;
                },
                .key_down => |key| {
                    if (key.mods.ctrl and key.mods.shift) {
                        switch (key.key) {
                            .char => |cp| switch (std.ascii.toLower(@intCast(cp & 0x7f))) {
                                'd' => {
                                    _ = mgr.spawnSplit(.vertical, 0.5, cfg.security, .{ .argv = init_argv, .cols = init_cols, .rows = init_rows }) catch {};
                                    needs_redraw = true;
                                    continue;
                                },
                                'e' => {
                                    _ = mgr.spawnSplit(.horizontal, 0.5, cfg.security, .{ .argv = init_argv, .cols = init_cols, .rows = init_rows }) catch {};
                                    needs_redraw = true;
                                    continue;
                                },
                                't' => {
                                    _ = mgr.spawnWorkspace("Workspace", cfg.security, .{ .argv = init_argv, .cols = init_cols, .rows = init_rows }) catch {};
                                    needs_redraw = true;
                                    continue;
                                },
                                'z' => {
                                    mgr.mux.toggleZoom();
                                    needs_redraw = true;
                                    continue;
                                },
                                'b' => {
                                    cfg.tab_position = switch (cfg.tab_position) {
                                        .sidebar_left => .sidebar_right,
                                        .sidebar_right => .bottom,
                                        .bottom => .hidden,
                                        .hidden => .sidebar_left,
                                    };
                                    needs_redraw = true;
                                    continue;
                                },
                                'v' => {
                                    if (window_mod.getClipboardText(allocator) catch null) |clip| {
                                        defer allocator.free(clip);
                                        if (mgr.paneById(mgr.mux.activePaneId())) |fpane| {
                                            const pasted = term_keyboard.encodePaste(allocator, clip, fpane.emu.modes) catch continue;
                                            defer allocator.free(pasted);
                                            mgr.sendInput(fpane.id, pasted) catch {};
                                        }
                                    }
                                    needs_redraw = true;
                                    continue;
                                },
                                else => {},
                            },
                            else => {},
                        }
                    }

                    // Send non-plain-text keys (Enter, Tab, Arrows, Ctrl+*, Alt+*, F1..F12)
                    const is_plain_char = (key.key == .char) and !key.mods.ctrl and !key.mods.alt and !key.mods.super;
                    if (!is_plain_char) {
                        if (mgr.paneById(mgr.mux.activePaneId())) |fpane| {
                            var seq_buf: [64]u8 = undefined;
                            const seq = term_keyboard.encodeKey(mapUiKeyToTermKey(key), fpane.emu.modes, &seq_buf) catch "";
                            if (seq.len > 0) mgr.sendInput(fpane.id, seq) catch {};
                        }
                        needs_redraw = true;
                    }
                },
                .text_input => |text| {
                    mgr.sendInput(mgr.mux.activePaneId(), text) catch {};
                    needs_redraw = true;
                },
                .file_drop => |quoted_path| {
                    mgr.sendInput(mgr.mux.activePaneId(), quoted_path) catch {};
                    needs_redraw = true;
                },
                .mouse => |m| {
                    if (m.button == .wheel_up or m.button == .wheel_down) {
                        if (mgr.paneById(mgr.mux.activePaneId())) |fpane| {
                            if (fpane.emu.modes.mouse_tracking != .none) {
                                var seq_buf: [64]u8 = undefined;
                                const col: u16 = @intCast(@max(1, @divTrunc(m.x_px, @max(1, @as(i32, metrics.width_px))) + 1));
                                const row: u16 = @intCast(@max(1, @divTrunc(m.y_px, @max(1, @as(i32, metrics.height_px))) + 1));
                                const seq = term_keyboard.encodeMouse(.{
                                    .button = if (m.button == .wheel_up) .wheel_up else .wheel_down,
                                    .col = col,
                                    .row = row,
                                    .pressed = true,
                                }, fpane.emu.modes, &seq_buf) catch "";
                                if (seq.len > 0) mgr.sendInput(fpane.id, seq) catch {};
                            }
                        }
                        needs_redraw = true;
                    }
                },
            }
        }

        // Respect DEC ?2026 synchronized output on the focused pane so TUI frames never tear.
        const focused_sync = if (mgr.paneById(mgr.mux.activePaneId())) |fp| fp.emu.modes.sync_output else false;
        if ((needs_redraw and !focused_sync) or cfg.smoke_frames != null) {
            try buildFrameBatch(allocator, &batch, &mgr, &atlas, metrics, &theme, @intCast(win_w), @intCast(win_h), &cfg);
            if (atlas.dirty) {
                renderer.uploadAtlasR8(atlas.atlas_width, atlas.atlas_height, atlas.pixels);
                atlas.clearDirty();
            }
            renderer.render(win_w, win_h, theme.bg, &batch);
            win.swapBuffers();
            needs_redraw = false;
            frames_rendered += 1;
            if (cfg.smoke_frames) |limit| {
                if (frames_rendered >= limit) running = false;
            }
        }
    }
}

test {
    _ = ui_types;
    _ = font_atlas;
    _ = gl_renderer;
    _ = window_mod;
}
