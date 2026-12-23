//! IZhyll Console — native Linux GPU-accelerated terminal emulator (SDL2 + OpenGL 3.3 +
//! FreeType2 + Fontconfig + HarfBuzz) with customizable Zero-Top-Tabs UI (`M4`),
//! Fuzzy Command Palette (`Ctrl+Shift+P`), live Agent HUD (`Ctrl+Shift+A`), and
//! per-pane Linux Landlock isolation.

const std = @import("std");
const linux = std.os.linux;
const term_contracts = @import("term/contracts.zig");
const term_grid = @import("term/grid.zig");
const term_keyboard = @import("term/keyboard.zig");
const term_mux = @import("term/mux.zig");
const term_pty = @import("term/pty.zig");
const term_session = @import("term/session.zig");
const term_watcher = @import("term/agent_watcher.zig");
const term_git = @import("term/git_head.zig");
const ui_types = @import("ui/types.zig");
const font_atlas = @import("ui/font_atlas.zig");
const term_unicode = @import("term/unicode.zig");
const gl_renderer = @import("ui/gl_renderer.zig");
const window_mod = @import("ui/window.zig");
const ui_config = @import("ui/config.zig");
const ui_chrome = @import("ui/chrome.zig");
const ui_palette = @import("ui/palette.zig");
const ui_hud = @import("ui/agent_hud.zig");
const ui_sidebar = @import("ui/sidebar.zig");
const ui_strings = @import("ui/strings.zig");
const ui_icons = @import("ui/icons.zig");
const folder_dialog = @import("ui/folder_dialog.zig");
const ui_dash = @import("ui/dash.zig");

const usage_folder = "izhyll-console: not a folder: ";

const CliOverrides = struct {
    /// Where the first terminal starts.
    folder: ?[:0]const u8 = null,
    security: term_contracts.PaneSecurityProfile = .{},
    shell_bin: ?[]const u8 = null,
    command: ?[]const u8 = null,
    config_path: ?[]const u8 = null,
    font_family: ?[]const u8 = null,
    font_size_pt: ?u16 = null,
    theme_name: ?[]const u8 = null,
    tab_position: ?ui_config.TabPosition = null,
    hud_open: ?bool = null,
    palette_open: bool = false,
    agent_preset: ?[]const u8 = null,
    smoke_frames: ?u32 = null,
};

const wheel_lines: isize = 3;

const SelectionState = struct {
    active: bool = false,
    dragging: bool = false,
    pane_id: u32 = 0,
    anchor: term_grid.Point = .{ .abs_row = 0, .col = 0 },
    focus: term_grid.Point = .{ .abs_row = 0, .col = 0 },

    fn isPointSelected(self: SelectionState, pane_id: u32, abs_row: usize, col: u16) bool {
        if (!self.active or self.pane_id != pane_id) return false;
        const a_less = self.anchor.abs_row < self.focus.abs_row or
            (self.anchor.abs_row == self.focus.abs_row and self.anchor.col <= self.focus.col);
        const start = if (a_less) self.anchor else self.focus;
        const end = if (a_less) self.focus else self.anchor;
        if (abs_row < start.abs_row or abs_row > end.abs_row) return false;
        if (abs_row == start.abs_row and col < start.col) return false;
        if (abs_row == end.abs_row and col > end.col) return false;
        return true;
    }

    fn hasRange(self: SelectionState) bool {
        return self.active and (self.anchor.abs_row != self.focus.abs_row or self.anchor.col != self.focus.col);
    }
};

const SessionKind = enum { terminal, read_only, dev, claude, codex, agy };

/// What to do with the folder once the user picks it.
const FolderUse = union(enum) {
    launch: SessionKind,
    menu,
    /// Move this pane there, or offer a session there if it is busy.
    pane: u32,
    /// Let this terminal write there.
    protect: u32,
};

const spinner_step_ms = 90;
const wait_refresh_ms = 10_000;

const RuntimeUi = struct {
    text: *const ui_strings.Strings = ui_strings.forLocale(""),
    /// Sizes of the interface font; set once the fonts are open.
    metrics: ui_sidebar.Metrics = .{ .em = 15, .body_h = 20, .small_h = 17 },
    sidebar_compact: bool = false,
    sidebar_scroll: i32 = 0,
    /// What is clickable in the last frame. Lives in `frame_arena`.
    zones: []const ui_sidebar.Scene.Zone = &.{},
    frame_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    pointer: ?[2]i32 = null,
    /// The shell is izhyll, so permissions are real and can be switched.
    can_switch: bool = false,
    hovered_zone: ?usize = null,
    now_ms: i64 = 0,
    menu_open: bool = false,
    menu_folder_buf: [std.fs.max_path_bytes]u8 = undefined,
    menu_folder_len: usize = 0,
    dialog: folder_dialog.FolderDialog = .{},
    folder_use: FolderUse = .menu,
    claude_dash: ui_dash.Reader = .{ .program = "claude-dash" },
    agy_dash: ui_dash.Reader = .{ .program = "agy-dash" },

    tab_position: ui_chrome.TabPosition = .sidebar_left,
    sidebar_width_px: u16 = ui_config.default_sidebar_width_px,
    status_bar_bottom: bool = true,
    hud_open: bool = false,
    hud_width_px: u16 = 320,
    theme: ui_types.ThemeColors = .{},
    last_hud_pane_id: u32 = 0,
    last_config_poll_ms: i64 = 0,
    selection: SelectionState = .{},

    fn hasSidebar(self: *const RuntimeUi) bool {
        return self.tab_position == .sidebar_left or self.tab_position == .sidebar_right;
    }

    fn openMenu(self: *RuntimeUi, folder: []const u8) void {
        self.menu_folder_len = @min(folder.len, self.menu_folder_buf.len);
        std.mem.copyForwards(u8, self.menu_folder_buf[0..self.menu_folder_len], folder[0..self.menu_folder_len]);
        self.menu_open = true;
    }

    fn menuFolder(self: *const RuntimeUi) []const u8 {
        return self.menu_folder_buf[0..self.menu_folder_len];
    }

    /// What its dash knows about the agent of a pane.
    fn dashInfo(self: *const RuntimeUi, running: *const term_watcher.PaneTelemetry) ?*const ui_dash.Info {
        const pid = running.processes.agent_pid;
        return switch (running.processes.provider) {
            .claude => self.claude_dash.byPid(pid),
            .agy => self.agy_dash.byPid(pid),
            .codex, .terminal => null,
        };
    }

    fn askFolder(self: *RuntimeUi, from: []const u8, use: FolderUse) void {
        if (self.dialog.isOpen()) return;
        self.folder_use = use;
        self.dialog.start(self.text.pick_folder, from) catch {};
    }
};

fn monotonicMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

extern "c" var environ: [*:null]const ?[*:0]const u8;

fn sendDesktopNotificationDetached(allocator: std.mem.Allocator, raw_title: []const u8, raw_body: []const u8) void {
    const title_src = if (raw_title.len > 0) raw_title else "IZhyll Console";
    const title_cap = @min(title_src.len, 120);
    const body_cap = @min(raw_body.len, 400);
    const title_z = allocator.dupeZ(u8, title_src[0..title_cap]) catch return;
    defer allocator.free(title_z);
    const body_z = allocator.dupeZ(u8, raw_body[0..body_cap]) catch return;
    defer allocator.free(body_z);
    for (title_z) |*ch| if (ch.* < 0x20 or ch.* == 0x7f) {
        ch.* = ' ';
    };
    for (body_z) |*ch| if (ch.* < 0x20 or ch.* == 0x7f) {
        ch.* = ' ';
    };
    const path: [*:0]const u8 = "/usr/bin/notify-send";
    if (linux.errno(linux.access(path, linux.X_OK)) != .SUCCESS) return;
    const child = linux.fork();
    if (child > std.math.maxInt(isize)) return;
    if (child == 0) {
        const grandchild = linux.fork();
        if (grandchild == 0) {
            _ = linux.setsid();
            const argv = [_:null]?[*:0]const u8{
                path,
                "--app-name=IZhyll Console",
                "--",
                title_z.ptr,
                body_z.ptr,
                null,
            };
            _ = linux.execve(path, &argv, environ);
            linux.exit_group(127);
        }
        linux.exit_group(0);
    }
    var st: u32 = 0;
    _ = linux.waitpid(@intCast(child), &st, 0);
}

fn mapTabPos(pos: ui_config.TabPosition) ui_chrome.TabPosition {
    return switch (pos) {
        .sidebar_left => .sidebar_left,
        .sidebar_right => .sidebar_right,
        .bottom => .bottom,
        .hidden => .hidden,
    };
}

fn layoutName(pos: ui_chrome.TabPosition) []const u8 {
    return switch (pos) {
        .sidebar_left => "Bar left",
        .sidebar_right => "Bar right",
        .bottom => "Bar bottom",
        .hidden => "ZEN",
    };
}

fn modeTag(mode: term_contracts.SecurityMode) []const u8 {
    return switch (mode) {
        .readonly => "RO",
        .workspace_safe => "SAFE",
        .workspace_dev => "DEV",
        .unprotected => "OPEN",
    };
}

fn activityTag(act: term_watcher.AgentActivity) []const u8 {
    return switch (act) {
        .idle => "idle",
        .working => "working",
        .waiting_input => "waiting",
        .policy_denied => "denied",
        .exited => "exited",
    };
}

fn parseArgs(args: []const [:0]const u8) CliOverrides {
    var cfg = CliOverrides{};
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
        } else if (std.mem.eql(u8, arg, "--config") and i + 1 < args.len) {
            i += 1;
            cfg.config_path = args[i];
        } else if (std.mem.eql(u8, arg, "--font") and i + 1 < args.len) {
            i += 1;
            cfg.font_family = args[i];
        } else if (std.mem.eql(u8, arg, "--font-size") and i + 1 < args.len) {
            i += 1;
            cfg.font_size_pt = std.fmt.parseInt(u16, args[i], 10) catch 12;
        } else if (std.mem.eql(u8, arg, "--theme") and i + 1 < args.len) {
            i += 1;
            cfg.theme_name = args[i];
        } else if (std.mem.eql(u8, arg, "--sidebar") and i + 1 < args.len) {
            i += 1;
            if (std.mem.eql(u8, args[i], "left")) cfg.tab_position = .sidebar_left else if (std.mem.eql(u8, args[i], "right")) cfg.tab_position = .sidebar_right else if (std.mem.eql(u8, args[i], "bottom")) cfg.tab_position = .bottom else if (std.mem.eql(u8, args[i], "hidden")) cfg.tab_position = .hidden;
        } else if (std.mem.eql(u8, arg, "--codex") or std.mem.eql(u8, arg, "--agy") or std.mem.eql(u8, arg, "--claude")) {
            cfg.agent_preset = arg;
            cfg.security.mode = .workspace_dev;
            cfg.security.safe_delete = true;
            if (cfg.security.workspace_root.len == 0) cfg.security.workspace_root = ".";
            cfg.security.agent_kind = if (std.mem.eql(u8, arg, "--codex")) .codex else if (std.mem.eql(u8, arg, "--agy")) .agy else .claude;
        } else if (std.mem.eql(u8, arg, "--hud")) {
            cfg.hud_open = true;
        } else if (std.mem.eql(u8, arg, "--palette")) {
            cfg.palette_open = true;
        } else if (std.mem.eql(u8, arg, "--smoke-frames") and i + 1 < args.len) {
            i += 1;
            cfg.smoke_frames = std.fmt.parseInt(u32, args[i], 10) catch 5;
        } else if (std.mem.eql(u8, arg, "--cwd") and i + 1 < args.len) {
            i += 1;
            cfg.folder = args[i];
        } else if (arg.len > 0 and arg[0] != '-') {
            cfg.folder = arg;
        }
    }
    return cfg;
}

fn readEnvHome(allocator: std.mem.Allocator) ?[]u8 {
    const open_rc = linux.open("/proc/self/environ", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(open_rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);
    var buf: [16384]u8 = undefined;
    var total: usize = 0;
    while (total < buf.len) {
        const rc = linux.read(fd, buf[total..].ptr, buf.len - total);
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        total += rc;
    }
    var it = std.mem.splitScalar(u8, buf[0..total], 0);
    while (it.next()) |entry| {
        if (std.mem.startsWith(u8, entry, "HOME=")) {
            return allocator.dupe(u8, entry["HOME=".len..]) catch null;
        }
    }
    return null;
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

fn applyConfigToRuntime(ui: *RuntimeUi, cfg: *const ui_config.UiConfig) void {
    ui.tab_position = mapTabPos(cfg.tab_position);
    ui.sidebar_width_px = cfg.sidebar_width_px;
    ui.sidebar_compact = cfg.sidebar_compact;
    ui.status_bar_bottom = cfg.status_bar_bottom;
    ui.hud_open = cfg.agent_hud_open;
    ui.theme = ui_config.resolveTheme(cfg.theme_name);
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
    bold: bool,
) !void {
    if (max_width_px <= 0 or text.len == 0) return;
    var x = start_x;
    var it = term_unicode.ClusterIterator{ .bytes = text };
    while (it.next()) |cluster| {
        const cells = cluster.width;
        const advance = @as(i32, metrics.width_px) * cells;
        if (x + advance > start_x + max_width_px) break;
        try drawCluster(allocator, batch, atlas, metrics, x, start_y, cluster.codepoints, cells, color, bold);
        x += advance;
    }
}

/// Draws one character; a glyph no font can provide leaves its cells empty.
fn drawCluster(
    allocator: std.mem.Allocator,
    batch: *gl_renderer.RenderBatch,
    atlas: *font_atlas.FontAtlas,
    metrics: ui_types.CellMetrics,
    x: i32,
    y: i32,
    codepoints: []const u21,
    cells: u8,
    color: ui_types.Rgba,
    bold: bool,
) !void {
    if (codepoints.len == 1) {
        if (codepoints[0] == ' ') return;
        const glyph = atlas.getOrRasterizeCell(codepoints[0], bold, cells) catch return;
        return batch.pushGlyph(allocator, x, y, metrics, glyph, atlas.atlas_width, atlas.atlas_height, color);
    }
    const placed = atlas.getOrRasterizeCluster(codepoints, bold, cells) catch return;
    for (placed) |item| {
        try batch.pushGlyph(allocator, x + item.dx, y + item.dy, metrics, item.glyph, atlas.atlas_width, atlas.atlas_height, color);
    }
}

/// The pane that speaks for a workspace: one waiting for the user, else one at work,
/// else the active one.
fn shownPane(mgr: *term_session.SessionManager, workspace_id: u32) ?*term_session.PaneRuntime {
    for (mgr.mux.workspaces.items) |*workspace| {
        if (workspace.id != workspace_id) continue;
        var best = mgr.paneById(workspace.active_pane_id) orelse return null;
        for (workspace.panes.items) |meta| {
            const pane = mgr.paneById(meta.id) orelse continue;
            const rank = @intFromEnum(pane.telemetry.turn);
            const best_rank = @intFromEnum(best.telemetry.turn);
            const longer_wait = rank == best_rank and pane.telemetry.turn == .waiting and pane.telemetry.turn_since_ms < best.telemetry.turn_since_ms;
            if (rank > best_rank or longer_wait) best = pane;
        }
        return best;
    }
    return null;
}

fn uiProvider(provider: term_watcher.Provider) ui_sidebar.Provider {
    return switch (provider) {
        inline else => |known| @field(ui_sidebar.Provider, @tagName(known)),
    };
}

fn uiTurn(turn: term_watcher.Turn) ui_sidebar.Turn {
    return switch (turn) {
        inline else => |known| @field(ui_sidebar.Turn, @tagName(known)),
    };
}

fn modeText(mode: term_contracts.SecurityMode, text: *const ui_strings.Strings) []const u8 {
    return switch (mode) {
        .readonly => text.read_only,
        .workspace_safe => text.no_delete,
        .workspace_dev => text.can_edit,
        .unprotected => text.unprotected,
    };
}

/// Last part of a folder, or its everyday name.
fn placeName(folder: []const u8, text: *const ui_strings.Strings) []const u8 {
    if (std.mem.eql(u8, folder, homeFolder())) return text.home;
    const name = std.fs.path.basename(folder);
    return if (name.len > 0) name else "/";
}

fn paneTitle(pane: *const term_session.PaneRuntime, meta: *const term_mux.PaneMeta, ui: *const RuntimeUi) []const u8 {
    const text = ui.text;
    if (meta.security.mode == .unprotected) return text.dash_panel;
    const running = &pane.telemetry.processes;
    if (running.provider == .terminal) {
        // Whatever title an agent left behind no longer applies.
        return if (pane.telemetry.turn != .idle and running.program().len > 0) running.program() else text.terminal;
    }
    if (ui.dashInfo(&pane.telemetry)) |info| if (info.name()) |name| return name;
    const title = ui_sidebar.cleanTitle(meta.title);
    for ([_][]const u8{ "", "Terminal", "IZhyll", "Claude Code", @tagName(running.provider) }) |generic| {
        if (std.ascii.eqlIgnoreCase(title, generic)) return text.new_session;
    }
    return title;
}

fn collectSessions(arena: std.mem.Allocator, mgr: *term_session.SessionManager, ui: *const RuntimeUi) ![]ui_sidebar.Session {
    const summaries = try mgr.mux.listWorkspaces(arena);
    var sessions: std.ArrayList(ui_sidebar.Session) = .empty;
    for (summaries) |ws| {
        const pane = shownPane(mgr, ws.id) orelse continue;
        const meta = mgr.mux.paneMeta(pane.id) orelse continue;
        const seen = &pane.telemetry;
        const provider = uiProvider(seen.processes.provider);
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const place = if (seen.exit_code != null)
            ui.text.ended
        else if (paneCwd(seen.pid, &cwd_buf)) |cwd| try arena.dupe(u8, placeName(cwd, ui.text)) else "";
        try sessions.append(arena, .{
            .id = ws.id,
            .provider = provider,
            .turn = uiTurn(seen.turn),
            .title = paneTitle(pane, meta, ui),
            .context_pct = if (ui.dashInfo(seen)) |info| info.contextPercent() else null,
            .subtitle = try ui_sidebar.subtitle(arena, provider, place, ws.pane_count, ui.text),
            .waiting_ms = if (seen.turn == .waiting) ui.now_ms - seen.turn_since_ms else null,
            .read_only = meta.security.mode == .readonly,
            .unprotected = meta.security.mode == .unprotected,
            .active = ws.active,
            .has_alert = ws.has_alert,
        });
    }
    for ([_]struct { ui_sidebar.Provider, *const ui_dash.Reader }{ .{ .claude, &ui.claude_dash }, .{ .agy, &ui.agy_dash } }) |entry| {
        for (entry[1].sessions) |*info| if (info.isAsleep()) try sessions.append(arena, .{
            .id = 0,
            .provider = entry[0],
            .turn = .asleep,
            .title = info.name() orelse info.session_id,
            .subtitle = try ui_sidebar.subtitle(arena, entry[0], placeName(info.cwd, ui.text), 1, ui.text),
            .context_pct = info.contextPercent(),
            .read_only = false,
            .active = false,
            .has_alert = false,
            .wake_id = if (info.canWake() and (entry[0] != .claude or entry[1].runs_izhyll)) info.session_id else null,
        });
    }
    return sessions.items;
}

const Measurer = struct {
    allocator: std.mem.Allocator,
    atlas: *font_atlas.FontAtlas,

    fn width(context: *anyopaque, font: ui_types.UiFont, text: []const u8) i32 {
        const self: *Measurer = @ptrCast(@alignCast(context));
        const run = self.atlas.uiRun(self.allocator, font, text, std.math.maxInt(i32)) catch return 0;
        defer run.deinit(self.allocator);
        return run.width;
    }
};

fn drawMarks(allocator: std.mem.Allocator, batch: *gl_renderer.RenderBatch, atlas: *font_atlas.FontAtlas, marks: []const ui_sidebar.Mark) !void {
    // Glyphs are placed from their baseline, icons from their top.
    const from_baseline = std.mem.zeroes(ui_types.CellMetrics);
    for (marks) |mark| switch (mark.what) {
        .icon => |item| {
            const glyph = try atlas.icon(item.kind, item.phase, item.size);
            try batch.pushGlyph(allocator, mark.x, mark.y, from_baseline, glyph, atlas.atlas_width, atlas.atlas_height, mark.color);
        },
        .text => |item| {
            const run = try atlas.uiRun(allocator, item.font, item.bytes, item.max_w);
            defer run.deinit(allocator);
            const baseline = mark.y + atlas.uiLine(item.font).ascent;
            for (run.glyphs) |placed| {
                try batch.pushGlyph(allocator, mark.x + placed.dx, baseline + placed.dy, from_baseline, placed.glyph, atlas.atlas_width, atlas.atlas_height, mark.color);
            }
        },
    };
}

fn collectWorkspaceItems(allocator: std.mem.Allocator, mgr: *term_session.SessionManager) ![]ui_chrome.WorkspaceItem {
    const summaries = try mgr.mux.listWorkspaces(allocator);
    defer allocator.free(summaries);

    const items = try allocator.alloc(ui_chrome.WorkspaceItem, summaries.len);
    for (summaries, 0..) |ws, idx| {
        const shown = if (shownPane(mgr, ws.id)) |pane| pane.telemetry else term_watcher.PaneTelemetry.init(0, 0);
        items[idx] = .{
            .id = ws.id,
            .name = ws.name,
            .pane_count = ws.pane_count,
            .active = ws.active,
            .has_alert = ws.has_alert,
            .mode_tag = modeTag(ws.focused_mode),
            .activity_tag = activityTag(shown.activity),
            .rss_mib = shown.rss_kib / 1024,
            .denied_count = shown.denied_count,
            .trash_count = shown.trash_count,
        };
    }
    return items;
}

fn collectPaneCards(allocator: std.mem.Allocator, mgr: *term_session.SessionManager, ui: *const RuntimeUi) ![]ui_hud.PaneCard {
    const focused_id = mgr.mux.activePaneId();
    const cards = try allocator.alloc(ui_hud.PaneCard, mgr.panes.items.len);
    for (mgr.panes.items, 0..) |*pane, idx| {
        const meta = mgr.mux.paneMeta(pane.id);
        cards[idx] = .{
            .pane_id = pane.id,
            .title = if (meta) |m| paneTitle(pane, m, ui) else "",
            .provider = uiProvider(pane.telemetry.processes.provider),
            .turn = uiTurn(pane.telemetry.turn),
            .mode = modeText(if (meta) |m| m.security.mode else .readonly, ui.text),
            .read_only = if (meta) |m| m.security.mode == .readonly else true,
            .unprotected = if (meta) |m| m.security.mode == .unprotected else false,
            .rss_mib = pane.telemetry.rss_kib / 1024,
            .ok_count = pane.telemetry.total_receipts -| pane.telemetry.denied_count,
            .denied_count = pane.telemetry.denied_count,
            .trash_count = pane.telemetry.trash_count,
            .focused = pane.id == focused_id,
            .has_alert = if (meta) |m| m.unread_alert else false,
        };
    }
    return cards;
}

fn windowLayout(ui: *const RuntimeUi, win_w: i32, win_h: i32, metrics: ui_types.CellMetrics) ui_chrome.ChromeLayout {
    return ui_chrome.computeLayout(
        win_w,
        win_h,
        ui.tab_position,
        if (ui.sidebar_compact) @intCast(ui.metrics.compactWidth()) else ui.sidebar_width_px,
        ui.status_bar_bottom,
        ui.metrics.detailHeight(),
        ui.hud_open,
        ui.hud_width_px,
        metrics,
    );
}

/// Where terminal cells go: the content area minus a margin, so text never touches the edges.
fn terminalArea(content: ui_types.RectPx) ui_types.RectPx {
    const pad_x: i32 = if (content.w >= 160) 8 else 0;
    const pad_y: i32 = if (content.h >= 100) 6 else 0;
    return .{ .x = content.x + pad_x, .y = content.y + pad_y, .w = content.w - 2 * pad_x, .h = content.h - 2 * pad_y };
}

/// Pane frame, drawn in the margin around the cells instead of over them.
fn paneFrame(cells: ui_types.RectPx, cell_w: i32) ui_types.RectPx {
    const grow_x = std.math.clamp(@divTrunc(cell_w, 2), 0, 6);
    const grow_y: i32 = 4;
    return .{ .x = cells.x - grow_x, .y = cells.y - grow_y, .w = cells.w + 2 * grow_x, .h = cells.h + 2 * grow_y };
}

fn syncPaneSizesForLayout(
    mgr: *term_session.SessionManager,
    layout: *const ui_chrome.ChromeLayout,
    metrics: ui_types.CellMetrics,
) !void {
    const cell_w: i32 = @max(1, @as(i32, metrics.width_px));
    const cell_h: i32 = @max(1, @as(i32, metrics.height_px));
    const cell_vp = term_mux.Rect{
        .x = 0,
        .y = 0,
        .w = @intCast(@max(2, @divTrunc(terminalArea(layout.content_rect).w, cell_w))),
        .h = @intCast(@max(1, @divTrunc(terminalArea(layout.content_rect).h, cell_h))),
    };
    try mgr.syncLayoutSizes(cell_vp, 1);
}

fn spawnCommandArgv(
    allocator: std.mem.Allocator,
    shell_bin: []const u8,
    security: term_contracts.PaneSecurityProfile,
    command: ?[]const u8,
) ![]const []const u8 {
    if (std.mem.endsWith(u8, shell_bin, "izhyll")) {
        return term_session.buildIzhyllArgv(allocator, shell_bin, security, command);
    }
    if (command) |cmd| {
        return allocator.dupe([]const u8, &.{ shell_bin, "-c", cmd });
    }
    return allocator.dupe([]const u8, &.{shell_bin});
}

/// User input: jump back to the live screen, then send.
fn sendUserInput(mgr: *term_session.SessionManager, pane_id: u32, bytes: []const u8) void {
    if (mgr.paneById(pane_id)) |pane| pane.emu.grid.view_offset = 0;
    mgr.sendInput(pane_id, bytes) catch {};
}

/// Shift+PageUp/PageDown and Ctrl+Shift+Home/End move through the history.
/// Full-screen programs have none, so there the keys go to the program.
fn scrollKeyDelta(key: ui_types.KeyInput, grid: *const term_grid.Grid) ?isize {
    if (grid.alt_active or !key.mods.shift or key.mods.alt or key.mods.super) return null;
    const page: isize = @max(1, @as(isize, grid.rows) - 1);
    const all: isize = @intCast(grid.scrollbackLen());
    return switch (key.key) {
        .page_up => if (key.mods.ctrl) null else page,
        .page_down => if (key.mods.ctrl) null else -page,
        .home => if (key.mods.ctrl) all else null,
        .end => if (key.mods.ctrl) -all else null,
        else => null,
    };
}

fn copyPaneSelectionToSystem(allocator: std.mem.Allocator, mgr: *term_session.SessionManager, sel: SelectionState) bool {
    if (!sel.active) return false;
    const pane = mgr.paneById(sel.pane_id) orelse return false;
    const raw = pane.emu.grid.extractSelectionUtf8(allocator, sel.anchor, sel.focus) catch return false;
    defer allocator.free(raw);
    const trimmed = std.mem.trimEnd(u8, raw, " ");
    if (trimmed.len == 0) return false;
    window_mod.setClipboardText(allocator, trimmed) catch {};
    window_mod.setPrimarySelectionText(allocator, trimmed) catch {};
    return true;
}

const PaneCellHit = struct {
    pane_id: u32,
    row: u16,
    col: u16,
    abs_row: usize,
};

fn hitTestPaneCell(
    allocator: std.mem.Allocator,
    mgr: *term_session.SessionManager,
    layout: *const ui_chrome.ChromeLayout,
    metrics: ui_types.CellMetrics,
    x_px: i32,
    y_px: i32,
) ?PaneCellHit {
    if (!layout.content_rect.contains(x_px, y_px)) return null;
    const content = terminalArea(layout.content_rect);
    const cell_w: i32 = @max(1, @as(i32, metrics.width_px));
    const cell_h: i32 = @max(1, @as(i32, metrics.height_px));
    const viewport_cells = term_mux.Rect{
        .x = 0,
        .y = 0,
        .w = @intCast(@max(2, @divTrunc(content.w, cell_w))),
        .h = @intCast(@max(1, @divTrunc(content.h, cell_h))),
    };
    const layouts = mgr.mux.computeLayout(viewport_cells, 1, allocator) catch return null;
    defer allocator.free(layouts);

    for (layouts) |pane_layout| {
        const px_rect = ui_types.RectPx{
            .x = content.x + @as(i32, pane_layout.rect.x) * cell_w,
            .y = content.y + @as(i32, pane_layout.rect.y) * cell_h,
            .w = @as(i32, pane_layout.rect.w) * cell_w,
            .h = @as(i32, pane_layout.rect.h) * cell_h,
        };
        // The outer margin belongs to the nearest cell; gaps between panes to none.
        const near_x = std.math.clamp(x_px, content.x, content.x + viewport_cells.w * cell_w - 1);
        const near_y = std.math.clamp(y_px, content.y, content.y + viewport_cells.h * cell_h - 1);
        if (!px_rect.contains(near_x, near_y)) continue;
        const pane = mgr.paneById(pane_layout.pane_id) orelse continue;
        const max_col: i32 = @max(0, @as(i32, pane.emu.grid.cols) - 1);
        const max_row: i32 = @max(0, @as(i32, pane.emu.grid.rows) - 1);
        const col: u16 = @intCast(std.math.clamp(@divTrunc(x_px - px_rect.x, cell_w), 0, max_col));
        const row: u16 = @intCast(std.math.clamp(@divTrunc(y_px - px_rect.y, cell_h), 0, max_row));
        return .{
            .pane_id = pane.id,
            .row = row,
            .col = col,
            .abs_row = pane.emu.grid.viewTopAbs() + row,
        };
    }
    return null;
}

fn isAbove(folder: []const u8, path: []const u8) bool {
    const base = std.mem.trimEnd(u8, folder, "/");
    return std.mem.startsWith(u8, path, base) and (path.len == base.len or path[base.len] == '/');
}

fn homeFolder() []const u8 {
    return std.mem.span(std.c.getenv("HOME") orelse return "");
}

/// Folder a new session starts in: where the active one is allowed to write, or where it is.
fn sessionFolder(mgr: *term_session.SessionManager, buf: *[std.fs.max_path_bytes]u8) []const u8 {
    const id = mgr.mux.activePaneId();
    if (mgr.mux.paneMeta(id)) |meta| if (std.mem.startsWith(u8, meta.security.workspace_root, "/")) return meta.security.workspace_root;
    if (mgr.paneById(id)) |pane| if (paneCwd(pane.telemetry.pid, buf)) |cwd| return cwd;
    const own = std.c.getcwd(buf, buf.len) orelse return "/";
    return std.mem.span(@as([*:0]const u8, @ptrCast(own)));
}

/// `base` for a session of `kind` whose writable area, if it has one, is `folder`.
fn sessionSecurity(base: term_contracts.PaneSecurityProfile, kind: SessionKind, folder: []const u8) term_contracts.PaneSecurityProfile {
    var sec = base;
    switch (kind) {
        .terminal => {},
        .read_only => {
            sec.mode = .readonly;
            sec.safe_delete = false;
        },
        .dev, .claude, .codex, .agy => {
            sec.mode = .workspace_dev;
            sec.safe_delete = true;
        },
    }
    sec.agent_kind = switch (kind) {
        .terminal, .read_only, .dev => base.agent_kind,
        .claude => .claude,
        .codex => .codex,
        .agy => .agy,
    };
    sec.workspace_root = if (sec.mode == .readonly) "" else folder;
    return sec;
}

fn openSession(
    allocator: std.mem.Allocator,
    mgr: *term_session.SessionManager,
    ui: *RuntimeUi,
    shell_bin: []const u8,
    base: term_contracts.PaneSecurityProfile,
    kind: SessionKind,
    folder: []const u8,
    cols: u16,
    rows: u16,
) void {
    const sec = sessionSecurity(base, kind, folder);
    // izhyll refuses to make all of $HOME writable, so ask for a project first.
    if (sec.mode == .workspace_dev and isAbove(folder, homeFolder())) return ui.askFolder(folder, .{ .launch = kind });
    const argv = switch (kind) {
        .terminal, .read_only, .dev => spawnCommandArgv(allocator, shell_bin, sec, null),
        .claude => if (ui.claude_dash.runs_izhyll)
            ui_dash.claudeArgv(allocator, shell_bin, folder, null)
        else
            allocator.dupe([]const u8, &.{ shell_bin, "--claude", "-c", "claude" }),
        .codex => allocator.dupe([]const u8, &.{ shell_bin, "--codex", "-c", "codex" }),
        .agy => allocator.dupe([]const u8, &.{ shell_bin, "--agy", "-c", "agy" }),
    } catch return;
    defer allocator.free(argv);
    var name_buf: [32]u8 = undefined;
    const name = switch (kind) {
        .terminal => nextWorkspaceName(allocator, mgr, &name_buf),
        .read_only => "Shell RO",
        .dev => "Shell Dev",
        .claude => "Claude",
        .codex => "Codex",
        .agy => "AGY",
    };
    _ = mgr.spawnWorkspace(name, sec, .{ .argv = argv, .cwd = folder, .cols = cols, .rows = rows }) catch {};
}

/// Shows the claude-dash panel, the only thing that runs unprotected. Reached only from a
/// click on the menu: nothing a pane prints or runs leads here.
fn openPanel(mgr: *term_session.SessionManager, ui: *RuntimeUi, folder: []const u8, cols: u16, rows: u16) void {
    const sec = term_contracts.PaneSecurityProfile{ .mode = .unprotected };
    for (mgr.panes.items) |*pane| {
        const meta = mgr.mux.paneMeta(pane.id) orelse continue;
        if (meta.security.mode != .unprotected) continue;
        if (pane.telemetry.exit_code != null) {
            const grid = &pane.emu.grid;
            mgr.restartPane(pane.id, sec, .{ .argv = &ui_dash.panel_argv, .cwd = folder, .cols = grid.cols, .rows = grid.rows }) catch return;
        }
        return mgr.mux.showPane(pane.id) catch {};
    }
    _ = mgr.spawnWorkspace(ui.text.dash_panel, sec, .{ .argv = &ui_dash.panel_argv, .cwd = folder, .cols = cols, .rows = rows }) catch {};
}

fn isPanel(mgr: *term_session.SessionManager, pane_id: u32) bool {
    const meta = mgr.mux.paneMeta(pane_id) orelse return false;
    return meta.security.mode == .unprotected;
}

/// Resumes a hibernated session in its own folder.
fn wakeSession(
    allocator: std.mem.Allocator,
    mgr: *term_session.SessionManager,
    ui: *RuntimeUi,
    shell_bin: []const u8,
    base: term_contracts.PaneSecurityProfile,
    provider: ui_sidebar.Provider,
    session_id: []const u8,
    cols: u16,
    rows: u16,
) void {
    const dash = if (provider == .claude) &ui.claude_dash else &ui.agy_dash;
    const info = dash.asleep(session_id) orelse return;
    // An agent finds its sessions by folder, so another one would not do.
    if (isAbove(info.cwd, homeFolder())) return sendDesktopNotificationDetached(allocator, "IZhyll Console", ui.text.wake_in_home);
    if (!isFolder(allocator, info.cwd)) return sendDesktopNotificationDetached(allocator, "IZhyll Console", ui.text.wake_no_folder);
    const argv = (if (provider == .claude)
        ui_dash.claudeArgv(allocator, shell_bin, info.cwd, info.session_id)
    else
        ui_dash.agyWakeArgv(allocator, shell_bin, info.cwd, info.session_id)) catch return;
    defer allocator.free(argv);
    const sec = sessionSecurity(base, if (provider == .claude) .claude else .agy, info.cwd);
    _ = mgr.spawnWorkspace(if (provider == .claude) "Claude" else "AGY", sec, .{ .argv = argv, .cwd = info.cwd, .cols = cols, .rows = rows }) catch return;
    dash.markAwake(info, ui.now_ms);
}

fn isFolder(allocator: std.mem.Allocator, path: []const u8) bool {
    const path_z = allocator.dupeZ(u8, path) catch return false;
    defer allocator.free(path_z);
    const opened = linux.open(path_z.ptr, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return false;
    _ = linux.close(@intCast(opened));
    return true;
}

fn openSplit(
    allocator: std.mem.Allocator,
    mgr: *term_session.SessionManager,
    axis: term_mux.SplitAxis,
    shell_bin: []const u8,
    base: term_contracts.PaneSecurityProfile,
    cols: u16,
    rows: u16,
) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const folder = sessionFolder(mgr, &buf);
    const sec = sessionSecurity(base, .terminal, folder);
    const argv = spawnCommandArgv(allocator, shell_bin, sec, null) catch return;
    defer allocator.free(argv);
    _ = mgr.spawnSplit(axis, 0.5, sec, .{ .argv = argv, .cwd = folder, .cols = cols, .rows = rows }) catch {};
}

/// Changes the folder of a terminal waiting at its prompt. False if it is busy or
/// could not write there, and then a new session is the way to go.
fn moveTerminal(allocator: std.mem.Allocator, mgr: *term_session.SessionManager, pane_id: u32, folder: []const u8) bool {
    const pane = mgr.paneById(pane_id) orelse return false;
    const meta = mgr.mux.paneMeta(pane_id) orelse return false;
    if (pane.telemetry.exit_code != null or pane.telemetry.turn != .idle) return false;
    // Its keys are commands of the panel, not a prompt.
    if (meta.security.mode == .unprotected) return false;
    if (meta.security.mode != .readonly and !isAbove(meta.security.workspace_root, folder)) return false;
    const quoted = window_mod.shellQuotePath(allocator, folder) catch return false;
    defer allocator.free(quoted);
    // Ctrl+U first: something may be half written at the prompt.
    const line = std.fmt.allocPrint(allocator, "\x15cd {s}\r", .{quoted}) catch return false;
    defer allocator.free(line);
    sendUserInput(mgr, pane_id, line);
    return true;
}

/// Switches a terminal between read only and writing in its folder, `chosen` or the one
/// it is in. A running shell can never gain permissions, so another one takes its
/// place; that is why it must be waiting at its prompt with nothing behind.
fn switchPermission(
    allocator: std.mem.Allocator,
    mgr: *term_session.SessionManager,
    ui: *RuntimeUi,
    shell_bin: []const u8,
    pane_id: u32,
    chosen: ?[]const u8,
) void {
    if (!ui.can_switch) return;
    const pane = mgr.paneById(pane_id) orelse return;
    const meta = mgr.mux.paneMeta(pane_id) orelse return;
    const seen = &pane.telemetry;
    if (meta.security.mode == .unprotected) return sendDesktopNotificationDetached(allocator, "IZhyll Console", ui.text.fixed_panel);
    if (seen.exit_code != null) return;
    if (pane.runs_command) return sendDesktopNotificationDetached(allocator, "IZhyll Console", ui.text.fixed_agent);
    if (seen.turn != .idle or term_watcher.hasChildren(seen.pid)) return sendDesktopNotificationDetached(allocator, "IZhyll Console", ui.text.busy_terminal);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const folder = chosen orelse paneCwd(seen.pid, &buf) orelse return;
    const kind: SessionKind = if (meta.security.mode == .readonly) .dev else .read_only;
    if (kind == .dev and isAbove(folder, homeFolder())) {
        // izhyll refuses to make all of $HOME writable.
        if (chosen == null) return ui.askFolder(folder, .{ .protect = pane_id });
        return sendDesktopNotificationDetached(allocator, "IZhyll Console", ui.text.protect_home);
    }
    if (!isFolder(allocator, folder)) return;
    const sec = sessionSecurity(meta.security, kind, folder);
    const argv = spawnCommandArgv(allocator, shell_bin, sec, null) catch return;
    defer allocator.free(argv);
    const grid = &pane.emu.grid;
    mgr.restartPane(pane_id, sec, .{ .argv = argv, .cwd = folder, .cols = grid.cols, .rows = grid.rows }) catch {};
}

fn absolutePath(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, path, "/")) return path;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = std.c.getcwd(&buf, buf.len) orelse return error.WorkingDirectory;
    return std.fs.path.resolve(allocator, &.{ std.mem.span(@as([*:0]const u8, @ptrCast(cwd))), path });
}

/// "Workspace N" with the lowest number not in use.
fn nextWorkspaceName(allocator: std.mem.Allocator, mgr: *term_session.SessionManager, buf: *[32]u8) []const u8 {
    const open = mgr.mux.listWorkspaces(allocator) catch return "Workspace";
    defer allocator.free(open);
    var n: usize = 1;
    search: while (true) : (n += 1) {
        const name = std.fmt.bufPrint(buf, "Workspace {d}", .{n}) catch return "Workspace";
        for (open) |ws| if (std.mem.eql(u8, ws.name, name)) continue :search;
        return name;
    }
}

/// The directory the pane's shell is in now.
fn paneCwd(pid: i32, buf: *[std.fs.max_path_bytes]u8) ?[]u8 {
    var link_buf: [64]u8 = undefined;
    const link = std.fmt.bufPrintZ(&link_buf, "/proc/{d}/cwd", .{pid}) catch return null;
    const rc = std.os.linux.readlink(link.ptr, buf, buf.len);
    if (std.os.linux.errno(rc) != .SUCCESS or rc == 0) return null;
    return buf[0..rc];
}

/// `cwd` with $HOME shortened to `~`, in place.
fn shortenHome(cwd: []u8) []const u8 {
    const home = std.mem.span(std.c.getenv("HOME") orelse return cwd);
    if (home.len < 2 or !std.mem.startsWith(u8, cwd, home)) return cwd;
    if (cwd.len > home.len and cwd[home.len] != '/') return cwd;
    cwd[home.len - 1] = '~';
    return cwd[home.len - 1 ..];
}

fn executePaletteAction(
    allocator: std.mem.Allocator,
    action: ui_palette.PaletteAction,
    mgr: *term_session.SessionManager,
    ui: *RuntimeUi,
    watcher: *ui_config.ConfigWatcher,
    shell_bin: []const u8,
    base_security: term_contracts.PaneSecurityProfile,
    init_cols: u16,
    init_rows: u16,
    win_w: i32,
    win_h: i32,
    metrics: ui_types.CellMetrics,
) void {
    var folder_buf: [std.fs.max_path_bytes]u8 = undefined;
    const folder = sessionFolder(mgr, &folder_buf);
    switch (action) {
        .new_workspace => openSession(allocator, mgr, ui, shell_bin, base_security, .terminal, folder, init_cols, init_rows),
        .pick_folder => {
            const id = mgr.mux.activePaneId();
            var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
            const cwd = if (mgr.paneById(id)) |pane| paneCwd(pane.telemetry.pid, &cwd_buf) else null;
            ui.askFolder(cwd orelse folder, .{ .pane = id });
        },
        .toggle_compact => ui.sidebar_compact = !ui.sidebar_compact,
        .split_vertical => openSplit(allocator, mgr, .vertical, shell_bin, base_security, init_cols, init_rows),
        .split_horizontal => openSplit(allocator, mgr, .horizontal, shell_bin, base_security, init_cols, init_rows),
        .close_pane => {
            _ = mgr.closePane(mgr.mux.activePaneId()) catch {};
        },
        .toggle_zoom => mgr.mux.toggleZoom(),
        .cycle_sidebar => {
            ui.tab_position = switch (ui.tab_position) {
                .sidebar_left => .sidebar_right,
                .sidebar_right => .bottom,
                .bottom => .hidden,
                .hidden => .sidebar_left,
            };
        },
        .set_sidebar_left => ui.tab_position = .sidebar_left,
        .set_sidebar_right => ui.tab_position = .sidebar_right,
        .set_sidebar_bottom => ui.tab_position = .bottom,
        .set_zen_mode => ui.tab_position = if (ui.tab_position == .hidden) .sidebar_left else .hidden,
        .toggle_agent_hud => ui.hud_open = !ui.hud_open,
        .theme_midnight => ui.theme = ui_config.resolveTheme("midnight"),
        .theme_nebius => ui.theme = ui_config.resolveTheme("nebius"),
        .theme_nord => ui.theme = ui_config.resolveTheme("nord"),
        .theme_gruvbox => ui.theme = ui_config.resolveTheme("gruvbox"),
        .theme_paper => ui.theme = ui_config.resolveTheme("paper"),
        .spawn_codex_caged => openSession(allocator, mgr, ui, shell_bin, base_security, .codex, folder, init_cols, init_rows),
        .spawn_agy_caged => openSession(allocator, mgr, ui, shell_bin, base_security, .agy, folder, init_cols, init_rows),
        .spawn_claude_caged => openSession(allocator, mgr, ui, shell_bin, base_security, .claude, folder, init_cols, init_rows),
        .spawn_shell_ro => openSession(allocator, mgr, ui, shell_bin, base_security, .read_only, folder, init_cols, init_rows),
        .spawn_shell_dev => openSession(allocator, mgr, ui, shell_bin, base_security, .dev, folder, init_cols, init_rows),
        .toggle_write => switchPermission(allocator, mgr, ui, shell_bin, mgr.mux.activePaneId(), null),
        .undo_safe_trash => {
            const id = mgr.mux.activePaneId();
            if (!isPanel(mgr, id)) mgr.sendInput(id, "undo\n") catch {};
        },
        .reload_config => {
            _ = watcher.pollReload();
            applyConfigToRuntime(ui, &watcher.config);
        },
        .copy_selection => {
            if (!copyPaneSelectionToSystem(allocator, mgr, ui.selection)) {
                if (mgr.paneById(mgr.mux.activePaneId())) |fpane| {
                    const grid = &fpane.emu.grid;
                    const top = grid.viewTopAbs();
                    const vp = (if (grid.viewOffset() == 0) fpane.emu.dumpViewportUtf8(allocator) else grid.extractSelectionUtf8(
                        allocator,
                        .{ .abs_row = top, .col = 0 },
                        .{ .abs_row = top + grid.rows - 1, .col = grid.cols - 1 },
                    )) catch return;
                    defer allocator.free(vp);
                    window_mod.setClipboardText(allocator, vp) catch {};
                    window_mod.setPrimarySelectionText(allocator, vp) catch {};
                }
            }
        },
        .paste_clipboard => {
            if (window_mod.getClipboardText(allocator) catch null) |clip| {
                defer allocator.free(clip);
                if (mgr.paneById(mgr.mux.activePaneId())) |fpane| {
                    const pasted = term_keyboard.encodePaste(allocator, clip, fpane.emu.modes) catch return;
                    defer allocator.free(pasted);
                    sendUserInput(mgr, fpane.id, pasted);
                }
            }
        },
    }

    const layout = windowLayout(ui, win_w, win_h, metrics);
    syncPaneSizesForLayout(mgr, &layout, metrics) catch {};
}

fn buildFrameBatch(
    allocator: std.mem.Allocator,
    batch: *gl_renderer.RenderBatch,
    mgr: *term_session.SessionManager,
    atlas: *font_atlas.FontAtlas,
    metrics: ui_types.CellMetrics,
    ui: *RuntimeUi,
    base_security: term_contracts.PaneSecurityProfile,
    palette_state: *const ui_palette.PaletteState,
    hud_state: *const ui_hud.HudState,
    win_w: i32,
    win_h: i32,
) !void {
    batch.clear();
    const layout = windowLayout(ui, win_w, win_h, metrics);
    const cell_w: i32 = @max(1, @as(i32, metrics.width_px));
    const cell_h: i32 = @max(1, @as(i32, metrics.height_px));
    const content = terminalArea(layout.content_rect);

    // 1. Render visible split panes in content_rect
    const viewport_cells = term_mux.Rect{
        .x = 0,
        .y = 0,
        .w = @intCast(@max(2, @divTrunc(content.w, cell_w))),
        .h = @intCast(@max(1, @divTrunc(content.h, cell_h))),
    };
    const layouts = try mgr.mux.computeLayout(viewport_cells, 1, allocator);
    defer allocator.free(layouts);

    for (layouts) |pane_layout| {
        const pane = mgr.paneById(pane_layout.pane_id) orelse continue;
        const px_rect = ui_types.RectPx{
            .x = content.x + @as(i32, pane_layout.rect.x) * cell_w,
            .y = content.y + @as(i32, pane_layout.rect.y) * cell_h,
            .w = @as(i32, pane_layout.rect.w) * cell_w,
            .h = @as(i32, pane_layout.rect.h) * cell_h,
        };

        const border_col = if (mgr.mux.paneMeta(pane_layout.pane_id)) |meta|
            (if (meta.unread_alert) ui.theme.alert_red else if (pane_layout.focused) ui.theme.divider_focused else ui.theme.divider)
        else
            ui.theme.divider;
        const alert = if (mgr.mux.paneMeta(pane_layout.pane_id)) |meta| meta.unread_alert else false;
        if (layouts.len > 1 or alert) {
            try batch.pushSplitBorder(allocator, paneFrame(px_rect, cell_w), if (pane_layout.focused) 2 else 1, border_col);
        }

        const grid = &pane.emu.grid;
        const rows = @min(grid.rows, pane_layout.rect.h);
        const cols = @min(grid.cols, pane_layout.rect.w);

        const view_offset = grid.viewOffset();
        const view_top = grid.viewTopAbs();
        for (0..rows) |r| {
            const cy = px_rect.y + @as(i32, @intCast(r)) * cell_h;
            const abs_row = view_top + r;
            const line = grid.lineAtAbs(abs_row) orelse continue;
            for (line[0..@min(cols, line.len)], 0..) |*cell, c| {
                if (cell.style.flags.wide_trail) continue;
                const cx = px_rect.x + @as(i32, @intCast(c)) * cell_w;
                var fg = resolveTermColor(cell.style.fg, ui.theme.fg, &ui.theme);
                var bg = resolveTermColor(cell.style.bg, ui.theme.bg, &ui.theme);
                if (cell.style.flags.inverse) {
                    const tmp = fg;
                    fg = bg;
                    bg = tmp;
                }
                if (ui.selection.isPointSelected(pane.id, abs_row, @intCast(c))) {
                    bg = ui.theme.selection_bg;
                    fg = ui.theme.fg;
                }
                if (cell.style.flags.dim) fg = fg.withAlpha(165);
                if (bg.r != ui.theme.bg.r or bg.g != ui.theme.bg.g or bg.b != ui.theme.bg.b) {
                    const span: i32 = if (cell.style.flags.wide_lead) 2 else 1;
                    try batch.pushSolid(allocator, .{ .x = cx, .y = cy, .w = cell_w * span, .h = cell_h }, bg);
                }
                if (!cell.style.flags.hidden and cell.codepoint != ' ' and cell.codepoint != 0) {
                    const drew_box = try batch.pushBoxDrawing(allocator, cell.codepoint, cx, cy, metrics, fg);
                    if (!drew_box) {
                        const span: u8 = if (cell.style.flags.wide_lead) 2 else 1;
                        try drawCluster(allocator, batch, atlas, metrics, cx, cy, grid.cellCodepoints(cell), span, fg, cell.style.flags.bold);
                    }
                }
                if (cell.style.flags.underline != .none) {
                    const ul_col = resolveTermColor(cell.style.underline_color, fg, &ui.theme);
                    const ul_kind: ui_types.UnderlineKind = @enumFromInt(@intFromEnum(cell.style.flags.underline));
                    try batch.pushUnderline(allocator, cx, cy, 1, metrics, ul_kind, ul_col);
                }
                if (cell.style.flags.strikethrough) {
                    try batch.pushStrikethrough(allocator, cx, cy, 1, metrics, fg);
                }
            }
        }

        if (view_offset > 0) {
            // Thumb on the right edge: where this view sits inside the history.
            const total: i64 = @intCast(grid.totalLines());
            const thumb_h: i32 = @intCast(@max(@as(i64, cell_h), @divTrunc(@as(i64, px_rect.h) * @as(i64, @intCast(rows)), total)));
            const travel: i64 = @max(0, px_rect.h - thumb_h);
            const thumb_y: i32 = @intCast(@divTrunc(travel * @as(i64, @intCast(view_top)), @as(i64, @intCast(grid.scrollbackLen()))));
            const thumb_w: i32 = @max(4, @divTrunc(cell_w, 2));
            try batch.pushSolid(allocator, .{ .x = px_rect.x + px_rect.w - thumb_w, .y = px_rect.y + thumb_y, .w = thumb_w, .h = thumb_h }, ui.theme.divider_focused);
        }

        const cursor_row = @as(usize, grid.cursor.row) + view_offset;
        if (grid.cursor.visible and cursor_row < rows and grid.cursor.col < cols) {
            const cur_x = px_rect.x + @as(i32, grid.cursor.col) * cell_w;
            const cur_y = px_rect.y + @as(i32, @intCast(cursor_row)) * cell_h;
            const shape: ui_types.CursorShape = switch (grid.cursor.style) {
                .block_blink, .block_steady => .block,
                .underline_blink, .underline_steady => .underline,
                .bar_blink, .bar_steady => .bar,
            };
            const cur_col = if (pane_layout.focused) ui.theme.cursor.withAlpha(190) else ui.theme.divider.withAlpha(140);
            try batch.pushCursor(allocator, cur_x, cur_y, metrics, shape, cur_col);
        }
    }

    // 2. Zero-Top-Tabs Chrome (vertical sidebar / bottom rail / bottom status bar)
    const ws_items = try collectWorkspaceItems(allocator, mgr);
    defer allocator.free(ws_items);
    const focused_id = mgr.mux.activePaneId();
    const fpane = mgr.paneById(focused_id);
    const fmeta = mgr.mux.paneMeta(focused_id);
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = if (fpane) |p| paneCwd(p.telemetry.pid, &cwd_buf) else null;
    var branch_buf: [term_git.max_name_bytes]u8 = undefined;
    const branch = if (cwd) |dir| term_git.branch(dir, &branch_buf) else null; // before shortenHome edits it
    const path = if (cwd) |dir| shortenHome(dir) else ".";
    const status = ui_chrome.StatusBarInfo{
        .mode_tag = if (fmeta) |m| modeTag(m.security.mode) else "RO",
        .cwd_short = path,
        .git_branch = branch orelse "",
        .rss_mib = if (fpane) |p| p.telemetry.rss_kib / 1024 else 0,
        .ok_count = if (fpane) |p| p.telemetry.total_receipts -| p.telemetry.denied_count else 0,
        .denied_count = if (fpane) |p| p.telemetry.denied_count else 0,
        .trash_count = if (fpane) |p| p.telemetry.trash_count else 0,
        .has_alert = if (fmeta) |m| m.unread_alert else false,
        .hud_open = ui.hud_open,
        .layout_name = layoutName(ui.tab_position),
    };
    var chrome_texts: std.ArrayList(ui_chrome.ChromeText) = .empty;
    defer ui_chrome.freeTexts(allocator, &chrome_texts);
    try ui_chrome.emitChrome(allocator, batch, &chrome_texts, &layout, ws_items, status, &ui.theme, metrics);
    for (chrome_texts.items) |t| {
        try drawTextRun(allocator, batch, atlas, metrics, t.x, t.y, t.max_w, t.text, t.color, t.bold);
    }

    _ = ui.frame_arena.reset(.retain_capacity);
    var measurer = Measurer{ .allocator = allocator, .atlas = atlas };
    var scene = ui_sidebar.Scene{
        .arena = ui.frame_arena.allocator(),
        .batch_allocator = allocator,
        .batch = batch,
        .theme = &ui.theme,
        .text = ui.text,
        .metrics = ui.metrics,
        .measure = .{ .context = &measurer, .call = Measurer.width },
        .pointer = if (palette_state.open) null else ui.pointer,
        .spinner_phase = @intCast(@mod(@divTrunc(ui.now_ms, spinner_step_ms), ui_icons.spinner_phases)),
    };
    if (ui.hasSidebar()) {
        const sessions = try collectSessions(scene.arena, mgr, ui);
        ui.sidebar_scroll = try ui_sidebar.emitSidebar(&scene, layout.sidebar_rect, sessions, .{
            .compact = ui.sidebar_compact,
            .scroll = ui.sidebar_scroll,
            .separator_on_right = ui.tab_position == .sidebar_left,
            .menu_open = ui.menu_open,
        });
        if (fpane) |pane| if (fmeta) |meta| {
            try ui_sidebar.emitDetail(&scene, layout.detail_rect, .{
                .title = paneTitle(pane, meta, ui),
                .path = path,
                .git_branch = status.git_branch,
                .memory_mib = status.rss_mib,
                .mode = modeText(meta.security.mode, ui.text),
                .read_only = meta.security.mode == .readonly,
                .unprotected = meta.security.mode == .unprotected,
                .can_switch = ui.can_switch and meta.security.mode != .unprotected,
                .denied_count = status.denied_count,
                .trash_count = status.trash_count,
                .has_alert = status.has_alert,
                .hud_open = status.hud_open,
            });
        };
    }

    // 3. Agent Telemetry & SHA-256 Receipt HUD Drawer
    if (ui.hud_open and layout.hud_rect.w > 0 and layout.hud_rect.h > 0) {
        const cards = try collectPaneCards(scene.arena, mgr, ui);
        const receipts_path = if (fmeta) |meta| meta.security.receipts_path else null;
        const receipts_on = if (receipts_path) |log| log.len > 0 else false;
        try ui_hud.emitPanel(&scene, layout.hud_rect, cards, hud_state, receipts_on);
    }
    try drawMarks(allocator, batch, atlas, scene.marks.items);

    if (ui.menu_open and !palette_state.open) {
        batch.beginOverlay();
        const below_mark = scene.marks.items.len;
        const m = ui.metrics;
        const right = ui.tab_position == .sidebar_right;
        var folder_buf: [std.fs.max_path_bytes]u8 = undefined;
        @memcpy(folder_buf[0..ui.menu_folder_len], ui.menuFolder());
        try ui_sidebar.emitMenu(&scene, .{
            // Next to the + button; the menu itself makes sure it fits.
            .x = if (right) layout.sidebar_rect.x - m.px(270) else if (ui.sidebar_compact) layout.sidebar_rect.w - m.px(4) else @max(m.px(8), layout.sidebar_rect.w - m.px(52)),
            .y = if (ui.hasSidebar()) m.px(if (ui.sidebar_compact) 92 else 54) else m.px(12),
            .window_w = win_w,
            .window_h = win_h,
            .folder = shortenHome(folder_buf[0..ui.menu_folder_len]),
            .terminal_mode = modeText(base_security.mode, ui.text),
            .agent_mode = ui.text.can_edit,
            .panel = !ui.claude_dash.missing,
        });
        try drawMarks(allocator, batch, atlas, scene.marks.items[below_mark..]);
    }
    ui.zones = scene.zones.items;

    // 4. Fuzzy Command Palette Overlay (`Ctrl+Shift+P`)
    if (palette_state.open) {
        batch.beginOverlay();
        var pal_texts: std.ArrayList(ui_palette.OverlayText) = .empty;
        defer ui_palette.freeTexts(allocator, &pal_texts);
        try ui_palette.emitOverlay(allocator, batch, &pal_texts, palette_state, win_w, win_h, &ui.theme, metrics);
        for (pal_texts.items) |t| {
            try drawTextRun(allocator, batch, atlas, metrics, t.x, t.y, t.max_w, t.text, t.color, t.bold);
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.page_allocator;
    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);

    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            const msg = "IZhyll Console 1.0.0 (Linux, SDL2 + OpenGL 3.3 + FreeType2 + HarfBuzz, Zero-Top-Tabs)\n";
            _ = linux.write(1, msg.ptr, msg.len);
            return;
        }
    }

    const cli = parseArgs(args);
    // Sessions start in their own folders, so nothing may depend on this one.
    const found_shell = try resolveDefaultShell(allocator, if (args.len > 0) args[0] else "izhyll-console", cli.shell_bin);
    const shell_bin = if (std.mem.indexOfScalar(u8, found_shell, '/') != null) try absolutePath(allocator, found_shell) else found_shell;
    var base_security = cli.security;
    if (cli.security.receipts_path) |receipts| base_security.receipts_path = try absolutePath(allocator, receipts);
    if (cli.folder) |folder| if (std.c.chdir(folder.ptr) != 0) {
        for ([_][]const u8{ usage_folder, folder, "\n" }) |part| _ = linux.write(2, part.ptr, part.len);
        std.process.exit(2);
    };
    if (cli.security.workspace_root.len > 0) base_security.workspace_root = try absolutePath(allocator, cli.security.workspace_root);

    const cfg_path = if (cli.config_path) |p|
        try allocator.dupe(u8, p)
    else if (readEnvHome(allocator)) |home| blk: {
        defer allocator.free(home);
        break :blk try ui_config.ConfigWatcher.defaultConfigPath(allocator, home);
    } else try allocator.dupe(u8, ".izhyll-ui.json");
    defer allocator.free(cfg_path);

    var cfg_watcher = try ui_config.ConfigWatcher.init(allocator, cfg_path);
    defer cfg_watcher.deinit();

    var ui = RuntimeUi{};
    ui.can_switch = std.mem.endsWith(u8, shell_bin, "izhyll");
    defer ui.dialog.deinit();
    defer ui.claude_dash.deinit();
    defer ui.agy_dash.deinit();
    ui.text = ui_strings.forLocale(for ([_][*:0]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |name| {
        const value = std.mem.span(std.c.getenv(name) orelse continue);
        if (value.len > 0) break value;
    } else "");
    applyConfigToRuntime(&ui, &cfg_watcher.config);
    if (cli.tab_position) |pos| ui.tab_position = mapTabPos(pos);
    if (cli.theme_name) |tname| ui.theme = ui_config.resolveTheme(tname);
    if (cli.hud_open) |open| ui.hud_open = open;

    var win = try window_mod.Window.init(.{
        .title = "IZhyll Console",
        .width = 1280,
        .height = 760,
        .vsync = cli.smoke_frames == null,
    });
    defer win.deinit();

    var renderer = try gl_renderer.GlRenderer.init(window_mod.Window.glGetProcAddress);
    defer renderer.deinit();

    var atlas = try font_atlas.FontAtlas.init(allocator, .{
        .family = cli.font_family orelse cfg_watcher.config.font_family,
        .size_pt = cli.font_size_pt orelse cfg_watcher.config.font_size_pt,
    });
    defer atlas.deinit();
    const metrics = atlas.cellMetrics();
    var atlas_generation = atlas.generation;
    ui.metrics = .{ .em = atlas.uiLine(.body).em, .body_h = atlas.uiLine(.body).height, .small_h = atlas.uiLine(.small).height };

    const initial_size = win.drawableSize();
    const init_layout = windowLayout(&ui, @intCast(initial_size.width_px), @intCast(initial_size.height_px), metrics);
    const init_cols: u16 = @intCast(@max(20, @divTrunc(terminalArea(init_layout.content_rect).w, @max(1, @as(i32, metrics.width_px)))));
    const init_rows: u16 = @intCast(@max(6, @divTrunc(terminalArea(init_layout.content_rect).h, @max(1, @as(i32, metrics.height_px)))));

    const init_argv = if (cli.agent_preset) |preset| blk: {
        if (cli.command) |cmd| {
            break :blk try allocator.dupe([]const u8, &.{ shell_bin, preset, "-c", cmd });
        }
        break :blk try allocator.dupe([]const u8, &.{ shell_bin, preset });
    } else try spawnCommandArgv(allocator, shell_bin, base_security, cli.command);
    defer allocator.free(init_argv);

    var mgr = try term_session.SessionManager.init(
        allocator,
        "Workspace 1",
        base_security,
        .{ .argv = init_argv, .cwd = if (cli.agent_preset != null) base_security.workspace_root else null, .cols = init_cols, .rows = init_rows },
        cfg_watcher.config.scrollback_lines,
    );
    defer mgr.deinit();

    var palette_state = ui_palette.PaletteState.init();
    defer palette_state.deinit(allocator);
    if (cli.palette_open) try palette_state.openPalette(allocator);

    var hud_state = ui_hud.HudState.init();
    defer hud_state.deinit(allocator);

    var batch = gl_renderer.RenderBatch.init();
    defer batch.deinit(allocator);

    var running = true;
    var needs_redraw = true;
    var win_w: u32 = initial_size.width_px;
    var win_h: u32 = initial_size.height_px;
    var frames_rendered: u32 = 0;
    var last_frame_ms: i64 = 0;

    while (running) {
        const now_ms = monotonicMs();
        ui.now_ms = now_ms;

        // Hot-reload `~/.config/izhyll/ui.json` every ~250ms (or every frame in smoke mode)
        if (cli.smoke_frames != null or now_ms - ui.last_config_poll_ms >= 250) {
            ui.last_config_poll_ms = now_ms;
            if (cfg_watcher.pollReload()) {
                applyConfigToRuntime(&ui, &cfg_watcher.config);
                const new_layout = windowLayout(&ui, @intCast(win_w), @intCast(win_h), metrics);
                syncPaneSizesForLayout(&mgr, &new_layout, metrics) catch {};
                needs_redraw = true;
            }
        }

        const bytes_read = try mgr.pump(if (needs_redraw) 1 else 16, now_ms);
        if (bytes_read > 0 or mgr.activity_changed) needs_redraw = true;
        mgr.activity_changed = false;
        if (ui.hasSidebar() or ui.hud_open) for (mgr.panes.items) |*pane| {
            // Turn the spinner and keep the waiting times current.
            const period: i64 = switch (pane.telemetry.turn) {
                .idle => continue,
                .working => spinner_step_ms,
                .waiting => wait_refresh_ms,
            };
            if (now_ms - last_frame_ms >= period) needs_redraw = true;
        };

        if (ui.hasSidebar() and cli.smoke_frames == null) {
            var claude_open = false;
            var agy_open = false;
            for (mgr.panes.items) |*pane| switch (pane.telemetry.processes.provider) {
                .claude => claude_open = true,
                .agy => agy_open = true,
                .codex, .terminal => {},
            };
            if (ui.claude_dash.poll(now_ms, claude_open)) needs_redraw = true;
            if (ui.agy_dash.poll(now_ms, agy_open)) needs_redraw = true;
        }

        switch (ui.dialog.poll()) {
            .pending => {},
            .cancelled => needs_redraw = true,
            .unavailable => sendDesktopNotificationDetached(allocator, "IZhyll Console", ui.text.no_dialog),
            .folder => |folder| {
                switch (ui.folder_use) {
                    .menu => ui.openMenu(folder),
                    // A project inside $HOME is fine; $HOME itself would only ask again.
                    .launch => |kind| if (isAbove(folder, homeFolder())) ui.openMenu(folder) else {
                        openSession(allocator, &mgr, &ui, shell_bin, base_security, kind, folder, init_cols, init_rows);
                        syncPaneSizesForLayout(&mgr, &windowLayout(&ui, @intCast(win_w), @intCast(win_h), metrics), metrics) catch {};
                    },
                    .pane => |id| if (!moveTerminal(allocator, &mgr, id, folder)) ui.openMenu(folder),
                    .protect => |id| switchPermission(allocator, &mgr, &ui, shell_bin, id, folder),
                }
                needs_redraw = true;
            },
        }

        // Dispatch OSC 52 clipboard writes and OSC 9/777 desktop notifications once per event
        for (mgr.panes.items) |*pane| {
            if (pane.emu.last_clipboard_b64) |b64| {
                if (window_mod.decodeOsc52Payload(allocator, b64) catch null) |decoded| {
                    defer allocator.free(decoded);
                    window_mod.setClipboardText(allocator, decoded) catch {};
                    window_mod.setPrimarySelectionText(allocator, decoded) catch {};
                }
                pane.emu.allocator.free(b64);
                pane.emu.last_clipboard_b64 = null;
            }
            if (pane.emu.last_notification) |notif| {
                if (cli.smoke_frames == null) {
                    sendDesktopNotificationDetached(allocator, notif.title, notif.body);
                }
                pane.emu.allocator.free(notif.title);
                pane.emu.allocator.free(notif.body);
                pane.emu.last_notification = null;
            }
        }

        // Keep Agent HUD SHA-256 receipt feed synced to active pane
        const active_pane_id = mgr.mux.activePaneId();
        if (ui.last_hud_pane_id != active_pane_id) {
            hud_state.resetFeed(allocator);
            ui.last_hud_pane_id = active_pane_id;
        }
        if (mgr.mux.paneMeta(active_pane_id)) |meta| {
            if (meta.security.receipts_path) |rpath| {
                const new_receipts = hud_state.tailReceipts(allocator, rpath) catch 0;
                if (new_receipts > 0) needs_redraw = true;
            }
        }

        while (try win.pollEvent(allocator)) |owned_ev| {
            var ev = owned_ev;
            defer ev.deinit(allocator);
            switch (ev.event) {
                .quit => running = false,
                .redraw => needs_redraw = true,
                .resized => |sz| {
                    win_w = sz.width_px;
                    win_h = sz.height_px;
                    const layout = windowLayout(&ui, @intCast(win_w), @intCast(win_h), metrics);
                    try syncPaneSizesForLayout(&mgr, &layout, metrics);
                    needs_redraw = true;
                },
                .focus_changed => |focused| {
                    if (!focused) ui.pointer = null;
                    if (mgr.paneById(mgr.mux.activePaneId())) |fpane| {
                        const seq = term_keyboard.encodeFocus(focused, fpane.emu.modes);
                        if (seq.len > 0) mgr.sendInput(fpane.id, seq) catch {};
                    }
                    needs_redraw = true;
                },
                .key_down => |key| {
                    if (ui.menu_open) {
                        ui.menu_open = false;
                        needs_redraw = true;
                        if (key.key == .escape) continue;
                    }
                    // Global Palette toggle: Ctrl+Shift+P
                    if (key.mods.ctrl and key.mods.shift and key.key == .char and std.ascii.toLower(@intCast(key.key.char & 0x7f)) == 'p') {
                        palette_state.toggle(allocator) catch {};
                        needs_redraw = true;
                        continue;
                    }
                    if (palette_state.open) {
                        switch (key.key) {
                            .escape => palette_state.close(),
                            .up => palette_state.moveUp(),
                            .down => palette_state.moveDown(),
                            .backspace => palette_state.backspace(allocator) catch {},
                            .enter => {
                                if (palette_state.confirm()) |act| {
                                    executePaletteAction(allocator, act, &mgr, &ui, &cfg_watcher, shell_bin, base_security, init_cols, init_rows, @intCast(win_w), @intCast(win_h), metrics);
                                }
                            },
                            else => {},
                        }
                        needs_redraw = true;
                        continue;
                    }

                    if (key.mods.ctrl and key.mods.shift and key.key == .char) {
                        const maybe_act: ?ui_palette.PaletteAction = switch (std.ascii.toLower(@intCast(key.key.char & 0x7f))) {
                            'd' => .split_vertical,
                            'e' => .split_horizontal,
                            't' => .new_workspace,
                            'o' => .pick_folder,
                            'w' => .close_pane,
                            'z' => .toggle_zoom,
                            'b' => .cycle_sidebar,
                            'f' => .set_zen_mode,
                            'a' => .toggle_agent_hud,
                            'u' => .undo_safe_trash,
                            'r' => .reload_config,
                            'c' => .copy_selection,
                            'v' => .paste_clipboard,
                            else => null,
                        };
                        if (maybe_act) |act| {
                            executePaletteAction(allocator, act, &mgr, &ui, &cfg_watcher, shell_bin, base_security, init_cols, init_rows, @intCast(win_w), @intCast(win_h), metrics);
                            needs_redraw = true;
                            continue;
                        }
                    }

                    const is_plain_char = (key.key == .char) and !key.mods.ctrl and !key.mods.alt and !key.mods.super;
                    if (!is_plain_char) {
                        if (mgr.paneById(mgr.mux.activePaneId())) |fpane| {
                            if (scrollKeyDelta(key, &fpane.emu.grid)) |delta| {
                                fpane.emu.grid.scrollView(delta);
                            } else {
                                var seq_buf: [64]u8 = undefined;
                                const seq = term_keyboard.encodeKey(mapUiKeyToTermKey(key), fpane.emu.modes, &seq_buf) catch "";
                                if (seq.len > 0) sendUserInput(&mgr, fpane.id, seq);
                            }
                        }
                        needs_redraw = true;
                    }
                },
                .text_input => |text| {
                    if (palette_state.open) {
                        var view = std.unicode.Utf8View.initUnchecked(text);
                        var it = view.iterator();
                        while (it.nextCodepoint()) |cp| {
                            palette_state.pushChar(allocator, cp) catch {};
                        }
                    } else {
                        sendUserInput(&mgr, mgr.mux.activePaneId(), text);
                    }
                    needs_redraw = true;
                },
                .file_drop => |quoted_path| {
                    sendUserInput(&mgr, mgr.mux.activePaneId(), quoted_path);
                    needs_redraw = true;
                },
                .mouse => |m| {
                    const cur_layout = windowLayout(&ui, @intCast(win_w), @intCast(win_h), metrics);
                    if (m.motion) {
                        ui.pointer = .{ m.x_px, m.y_px };
                        const over = ui_sidebar.hit(ui.zones, m.x_px, m.y_px);
                        if (over != ui.hovered_zone) needs_redraw = true;
                        ui.hovered_zone = over;
                        if (ui.selection.dragging) {
                            if (hitTestPaneCell(allocator, &mgr, &cur_layout, metrics, m.x_px, m.y_px)) |hit| {
                                if (hit.pane_id == ui.selection.pane_id) {
                                    ui.selection.focus = .{ .abs_row = hit.abs_row, .col = hit.col };
                                    needs_redraw = true;
                                }
                            }
                        }
                    } else if (!m.pressed and m.button == .left) {
                        if (ui.selection.dragging) {
                            ui.selection.dragging = false;
                            if (ui.selection.hasRange()) {
                                _ = copyPaneSelectionToSystem(allocator, &mgr, ui.selection);
                            } else {
                                ui.selection.active = false;
                            }
                            needs_redraw = true;
                        } else if (hitTestPaneCell(allocator, &mgr, &cur_layout, metrics, m.x_px, m.y_px)) |hit| {
                            if (mgr.paneById(hit.pane_id)) |hpane| {
                                if (!m.mods.shift and hpane.emu.modes.mouse_tracking != .none) {
                                    var seq_buf: [64]u8 = undefined;
                                    const seq = term_keyboard.encodeMouse(.{
                                        .button = .left,
                                        .col = hit.col + 1,
                                        .row = hit.row + 1,
                                        .pressed = false,
                                    }, hpane.emu.modes, &seq_buf) catch "";
                                    if (seq.len > 0) mgr.sendInput(hpane.id, seq) catch {};
                                }
                            }
                        }
                    } else if (m.pressed and m.button == .middle) {
                        const maybe_text = (window_mod.getPrimarySelectionText(allocator) catch null) orelse
                            (window_mod.getClipboardText(allocator) catch null);
                        if (maybe_text) |clip| {
                            defer allocator.free(clip);
                            if (mgr.paneById(mgr.mux.activePaneId())) |fpane| {
                                const pasted = term_keyboard.encodePaste(allocator, clip, fpane.emu.modes) catch continue;
                                defer allocator.free(pasted);
                                sendUserInput(&mgr, fpane.id, pasted);
                            }
                        }
                        needs_redraw = true;
                    } else if (m.pressed and m.button == .right) {
                        if (ui.selection.hasRange()) {
                            _ = copyPaneSelectionToSystem(allocator, &mgr, ui.selection);
                            ui.selection.active = false;
                            needs_redraw = true;
                        }
                    } else if (m.pressed and m.button == .left) {
                        if (palette_state.open) {
                            if (palette_state.hitTestRow(@intCast(win_w), @intCast(win_h), metrics, m.x_px, m.y_px)) |row_idx| {
                                palette_state.selected = row_idx;
                                if (palette_state.confirm()) |act| {
                                    executePaletteAction(allocator, act, &mgr, &ui, &cfg_watcher, shell_bin, base_security, init_cols, init_rows, @intCast(win_w), @intCast(win_h), metrics);
                                }
                            } else {
                                palette_state.close();
                            }
                            needs_redraw = true;
                            continue;
                        }
                        const zone = ui_sidebar.hit(ui.zones, m.x_px, m.y_px);
                        const menu_was_open = ui.menu_open;
                        if (zone) |index| {
                            needs_redraw = true;
                            const target = ui.zones[index].target;
                            if (target != .surface) ui.menu_open = false;
                            switch (target) {
                                .surface => {},
                                .toggle_compact => executePaletteAction(allocator, .toggle_compact, &mgr, &ui, &cfg_watcher, shell_bin, base_security, init_cols, init_rows, @intCast(win_w), @intCast(win_h), metrics),
                                .new_menu => if (!menu_was_open) {
                                    var folder_buf: [std.fs.max_path_bytes]u8 = undefined;
                                    ui.openMenu(sessionFolder(&mgr, &folder_buf));
                                },
                                .session => |id| {
                                    ui.selection.active = false;
                                    ui.selection.dragging = false;
                                    mgr.mux.switchWorkspace(id) catch {};
                                    // It may have been hidden while the window changed size.
                                    syncPaneSizesForLayout(&mgr, &cur_layout, metrics) catch {};
                                },
                                .wake => |sleeper| {
                                    wakeSession(allocator, &mgr, &ui, shell_bin, base_security, sleeper.provider, sleeper.id, init_cols, init_rows);
                                    syncPaneSizesForLayout(&mgr, &cur_layout, metrics) catch {};
                                },
                                .pick_folder => executePaletteAction(allocator, .pick_folder, &mgr, &ui, &cfg_watcher, shell_bin, base_security, init_cols, init_rows, @intCast(win_w), @intCast(win_h), metrics),
                                .undo_trash => executePaletteAction(allocator, .undo_safe_trash, &mgr, &ui, &cfg_watcher, shell_bin, base_security, init_cols, init_rows, @intCast(win_w), @intCast(win_h), metrics),
                                .open_palette => palette_state.toggle(allocator) catch {},
                                .toggle_hud => executePaletteAction(allocator, .toggle_agent_hud, &mgr, &ui, &cfg_watcher, shell_bin, base_security, init_cols, init_rows, @intCast(win_w), @intCast(win_h), metrics),
                                .toggle_write => executePaletteAction(allocator, .toggle_write, &mgr, &ui, &cfg_watcher, shell_bin, base_security, init_cols, init_rows, @intCast(win_w), @intCast(win_h), metrics),
                                .clear_alerts => for (mgr.panes.items) |*p| {
                                    p.telemetry.clearAlert(allocator);
                                    if (mgr.mux.paneMeta(p.id)) |meta| meta.unread_alert = false;
                                },
                                .pane => |id| {
                                    ui.selection = .{};
                                    mgr.mux.showPane(id) catch {};
                                    syncPaneSizesForLayout(&mgr, &cur_layout, metrics) catch {};
                                },
                                .open_panel => {
                                    openPanel(&mgr, &ui, ui.menuFolder(), init_cols, init_rows);
                                    syncPaneSizesForLayout(&mgr, &cur_layout, metrics) catch {};
                                },
                                .menu_folder => {
                                    ui.menu_open = true;
                                    ui.askFolder(ui.menuFolder(), .menu);
                                },
                                .launch => |provider| {
                                    const kind: SessionKind = switch (provider) {
                                        inline else => |known| @field(SessionKind, @tagName(known)),
                                    };
                                    openSession(allocator, &mgr, &ui, shell_bin, base_security, kind, ui.menuFolder(), init_cols, init_rows);
                                    syncPaneSizesForLayout(&mgr, &cur_layout, metrics) catch {};
                                },
                            }
                            continue;
                        }
                        if (menu_was_open) {
                            ui.menu_open = false;
                            needs_redraw = true;
                            continue;
                        }
                        const ws_items = collectWorkspaceItems(allocator, &mgr) catch continue;
                        defer allocator.free(ws_items);
                        switch (ui_chrome.hitTest(&cur_layout, ws_items, metrics, m.x_px, m.y_px)) {
                            .workspace => |ws_id| {
                                ui.selection.active = false;
                                ui.selection.dragging = false;
                                mgr.mux.switchWorkspace(ws_id) catch {};
                            },
                            .new_workspace => executePaletteAction(allocator, .new_workspace, &mgr, &ui, &cfg_watcher, shell_bin, base_security, init_cols, init_rows, @intCast(win_w), @intCast(win_h), metrics),
                            .open_palette => palette_state.toggle(allocator) catch {},
                            .toggle_hud => executePaletteAction(allocator, .toggle_agent_hud, &mgr, &ui, &cfg_watcher, shell_bin, base_security, init_cols, init_rows, @intCast(win_w), @intCast(win_h), metrics),
                            // The button is hidden while the trash is empty; its area must do nothing.
                            .undo_trash => if (mgr.paneById(mgr.mux.activePaneId())) |fpane| if (fpane.telemetry.trash_count > 0) executePaletteAction(allocator, .undo_safe_trash, &mgr, &ui, &cfg_watcher, shell_bin, base_security, init_cols, init_rows, @intCast(win_w), @intCast(win_h), metrics),
                            .cycle_layout => executePaletteAction(allocator, .cycle_sidebar, &mgr, &ui, &cfg_watcher, shell_bin, base_security, init_cols, init_rows, @intCast(win_w), @intCast(win_h), metrics),
                            .content => {
                                if (hitTestPaneCell(allocator, &mgr, &cur_layout, metrics, m.x_px, m.y_px)) |hit| {
                                    mgr.mux.focusPane(hit.pane_id) catch {};
                                    if (mgr.paneById(hit.pane_id)) |hpane| {
                                        if (m.mods.ctrl) {
                                            const line = hpane.emu.grid.extractSelectionUtf8(
                                                allocator,
                                                .{ .abs_row = hit.abs_row, .col = 0 },
                                                .{ .abs_row = hit.abs_row, .col = hpane.emu.grid.cols -| 1 },
                                            ) catch null;
                                            if (line) |line_bytes| {
                                                defer allocator.free(line_bytes);
                                                const col_idx = @min(@as(usize, hit.col), line_bytes.len -| 1);
                                                if (window_mod.detectUrlAtColumn(line_bytes, col_idx)) |span| {
                                                    window_mod.openUrlExternal(allocator, line_bytes[span.start..span.end]) catch {};
                                                    needs_redraw = true;
                                                    continue;
                                                }
                                            }
                                        }
                                        if (!m.mods.shift and hpane.emu.modes.mouse_tracking != .none) {
                                            ui.selection.active = false;
                                            ui.selection.dragging = false;
                                            var seq_buf: [64]u8 = undefined;
                                            const seq = term_keyboard.encodeMouse(.{
                                                .button = .left,
                                                .col = hit.col + 1,
                                                .row = hit.row + 1,
                                                .pressed = true,
                                            }, hpane.emu.modes, &seq_buf) catch "";
                                            if (seq.len > 0) mgr.sendInput(hpane.id, seq) catch {};
                                        } else {
                                            ui.selection = .{
                                                .active = true,
                                                .dragging = true,
                                                .pane_id = hit.pane_id,
                                                .anchor = .{ .abs_row = hit.abs_row, .col = hit.col },
                                                .focus = .{ .abs_row = hit.abs_row, .col = hit.col },
                                            };
                                        }
                                    }
                                }
                            },
                            .none => {},
                        }
                        needs_redraw = true;
                    } else if (m.button == .wheel_up or m.button == .wheel_down) {
                        if (cur_layout.sidebar_rect.contains(m.x_px, m.y_px)) {
                            const step = ui.metrics.px(56);
                            ui.sidebar_scroll = @max(0, ui.sidebar_scroll + if (m.button == .wheel_up) -step else step);
                        } else if (ui.hud_open and cur_layout.hud_rect.contains(m.x_px, m.y_px)) {
                            hud_state.scroll(if (m.button == .wheel_up) -2 else 2);
                        } else if (mgr.paneById(mgr.mux.activePaneId())) |fpane| {
                            if (m.mods.shift or fpane.emu.modes.mouse_tracking == .none) {
                                // Scroll the pane under the pointer, focused or not.
                                const hit = hitTestPaneCell(allocator, &mgr, &cur_layout, metrics, m.x_px, m.y_px);
                                const target = if (hit) |h| mgr.paneById(h.pane_id) orelse fpane else fpane;
                                target.emu.grid.scrollView(if (m.button == .wheel_up) wheel_lines else -wheel_lines);
                            } else {
                                var seq_buf: [64]u8 = undefined;
                                // Cell inside the pane that asked for the mouse, not inside the window.
                                const hit = hitTestPaneCell(allocator, &mgr, &cur_layout, metrics, m.x_px, m.y_px) orelse continue;
                                if (hit.pane_id != fpane.id) continue;
                                const col = hit.col + 1;
                                const row = hit.row + 1;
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

        const focused_sync = if (mgr.paneById(mgr.mux.activePaneId())) |fp| fp.emu.modes.sync_output else false;
        if ((needs_redraw and !focused_sync) or cli.smoke_frames != null) {
            try buildFrameBatch(allocator, &batch, &mgr, &atlas, metrics, &ui, base_security, &palette_state, &hud_state, @intCast(win_w), @intCast(win_h));
            // Growing the atlas moves the texture coordinates of quads already in the batch.
            while (atlas.generation != atlas_generation) {
                atlas_generation = atlas.generation;
                try buildFrameBatch(allocator, &batch, &mgr, &atlas, metrics, &ui, base_security, &palette_state, &hud_state, @intCast(win_w), @intCast(win_h));
            }
            if (atlas.dirty) {
                renderer.uploadAtlas(atlas.atlas_width, atlas.atlas_height, atlas.pixels);
                atlas.clearDirty();
            }
            renderer.render(win_w, win_h, ui.theme.bg, &batch);
            win.swapBuffers();
            needs_redraw = false;
            last_frame_ms = now_ms;
            frames_rendered += 1;
            if (cli.smoke_frames) |limit| {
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
    _ = ui_config;
    _ = ui_chrome;
    _ = ui_palette;
    _ = ui_hud;
    _ = ui_sidebar;
    _ = ui_dash;
    _ = @import("capture.zig");
}
