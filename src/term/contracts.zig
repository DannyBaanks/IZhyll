//! Frozen contracts shared across IZhyll Console (M0–M7):
//! VT parser, terminal grid, Unicode width, Kitty/xterm keyboard, PTY host,
//! binary split mux, zero-top-tabs UI layout, and per-pane Landlock security.
//!
//! Pure Zig 0.16 — zero GUI or libc dependencies so `zig build test` stays fast
//! and headless in CI.

const std = @import("std");

pub const SecurityMode = enum {
    readonly,
    workspace_safe,
    workspace_dev,
    /// Runs outside izhyll. Only for the claude-dash panel, which the user opens by hand.
    unprotected,
};

pub const schema_version: u32 = 1;
pub const default_cols: u16 = 120;
pub const default_rows: u16 = 36;
pub const default_scrollback_lines: u32 = 10_000;
pub const max_csi_params: usize = 16;
pub const max_osc_bytes: usize = 8192;

pub const Color = union(enum) {
    default,
    indexed: u8,
    rgb: Rgb,

    pub const Rgb = struct {
        r: u8,
        g: u8,
        b: u8,
    };

    pub fn eql(a: Color, b: Color) bool {
        return switch (a) {
            .default => b == .default,
            .indexed => |ai| switch (b) {
                .indexed => |bi| ai == bi,
                else => false,
            },
            .rgb => |ar| switch (b) {
                .rgb => |br| ar.r == br.r and ar.g == br.g and ar.b == br.b,
                else => false,
            },
        };
    }
};

pub const UnderlineStyle = enum(u3) {
    none = 0,
    single = 1,
    double = 2,
    curly = 3,
    dotted = 4,
    dashed = 5,
};

pub const StyleFlags = packed struct(u16) {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    blink: bool = false,
    inverse: bool = false,
    hidden: bool = false,
    strikethrough: bool = false,
    wide_lead: bool = false,
    wide_trail: bool = false,
    underline: UnderlineStyle = .none,
    _pad: u4 = 0,
};

pub const Style = struct {
    fg: Color = .default,
    bg: Color = .default,
    underline_color: Color = .default,
    flags: StyleFlags = .{},
};

pub const Cell = struct {
    codepoint: u21 = ' ',
    /// Id of the full character in `Grid` when it has more than one codepoint; 0 otherwise.
    cluster: u16 = 0,
    style: Style = .{},
    hyperlink_id: u32 = 0,

    pub const blank: Cell = .{};
};

pub const CursorStyle = enum(u8) {
    block_blink,
    block_steady,
    underline_blink,
    underline_steady,
    bar_blink,
    bar_steady,
};

pub const CursorState = struct {
    row: u16 = 0,
    col: u16 = 0,
    visible: bool = true,
    style: CursorStyle = .block_steady,
    pending_wrap: bool = false,
};

pub const GridMetrics = struct {
    cols: u16 = default_cols,
    rows: u16 = default_rows,
    cell_width_px: u16 = 9,
    cell_height_px: u16 = 18,
};

pub const TerminalModes = struct {
    auto_wrap: bool = true, // DEC ?7
    cursor_visible: bool = true, // DEC ?25
    app_cursor_keys: bool = false, // DEC ?1
    alt_screen: bool = false, // DEC ?1049
    bracketed_paste: bool = false, // DEC ?2004
    sync_output: bool = false, // DEC ?2026 (critical for Codex/AGY/Claude Code)
    focus_events: bool = false, // DEC ?1004
    mouse_sgr: bool = false, // DEC ?1006
    mouse_tracking: MouseTracking = .none,
    kitty_kbd_flags: u8 = 0, // Kitty CSI > flags u
};

pub const MouseTracking = enum(u8) {
    none,
    x10, // ?9
    normal, // ?1000
    button, // ?1002
    any, // ?1003
};

pub const CsiSequence = struct {
    params: [max_csi_params]u16 = [_]u16{0} ** max_csi_params,
    param_count: u8 = 0,
    /// True for DEC private sequences like `CSI ? 2026 h`.
    private_prefix: u8 = 0,
    intermediate: u8 = 0,
    final: u8 = 0,
};

pub const OscEvent = union(enum) {
    set_title: []const u8, // OSC 0 / 2
    set_cwd: []const u8, // OSC 7
    hyperlink: struct { id: []const u8, uri: []const u8 }, // OSC 8
    notify: struct { title: []const u8, body: []const u8 }, // OSC 9 / 777
    clipboard_set: struct { selection: u8, base64_data: []const u8 }, // OSC 52
    unknown: struct { code: u16, payload: []const u8 },
};

pub const VtAction = union(enum) {
    print: u21,
    execute: u8, // C0 control byte (BEL, BS, HT, LF, CR, etc.)
    esc_dispatch: struct { intermediate: u8, final: u8 },
    csi_dispatch: CsiSequence,
    /// Raw SGR payload slice (supports colon subparams like `4:3` and `38:2::r:g:b`).
    sgr_raw: []const u8,
    osc_dispatch: OscEvent,
};

pub const Modifiers = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,
    _pad: u4 = 0,

    pub fn toKittyMask(self: Modifiers) u8 {
        var m: u8 = 0;
        if (self.shift) m |= 1;
        if (self.alt) m |= 2;
        if (self.ctrl) m |= 4;
        if (self.super) m |= 8;
        return m;
    }
};

pub const KeyCode = union(enum) {
    char: u21,
    enter,
    tab,
    backspace,
    escape,
    up,
    down,
    left,
    right,
    home,
    end,
    insert,
    delete,
    page_up,
    page_down,
    f: u8, // F1..F12
};

pub const KeyEvent = struct {
    key: KeyCode,
    mods: Modifiers = .{},
    repeat: bool = false,
};

pub const MouseButton = enum(u8) {
    left = 0,
    middle = 1,
    right = 2,
    release = 3,
    wheel_up = 64,
    wheel_down = 65,
};

pub const MouseEvent = struct {
    button: MouseButton,
    col: u16, // 1-based cell column
    row: u16, // 1-based cell row
    mods: Modifiers = .{},
    pressed: bool = true,
    motion: bool = false,
};

/// Customizable zero-top-tabs UI layout configuration (`~/.config/izhyll/ui.json`).
pub const TabPosition = enum {
    sidebar_left,
    sidebar_right,
    bottom,
    hidden,
};

pub const UiLayoutConfig = struct {
    tab_position: TabPosition = .sidebar_left,
    sidebar_width_px: u16 = 220,
    status_bar_bottom: bool = true,
    agent_hud_open: bool = false,
    font_family: []const u8 = "DejaVu Sans Mono",
    font_size_pt: u16 = 12,
    scrollback_lines: u32 = default_scrollback_lines,
};

pub const AgentKind = enum {
    shell,
    codex,
    agy,
    claude,
    isycode,
    custom,
};

pub const PaneSecurityProfile = struct {
    mode: SecurityMode = .readonly,
    safe_delete: bool = false,
    workspace_root: []const u8 = "",
    agent_kind: AgentKind = .shell,
    receipts_path: ?[]const u8 = null,
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "default UI layout avoids top tabs and uses vertical left sidebar" {
    const cfg = UiLayoutConfig{};
    try std.testing.expectEqual(TabPosition.sidebar_left, cfg.tab_position);
    try std.testing.expect(cfg.status_bar_bottom);
    try std.testing.expectEqual(@as(u32, 10_000), cfg.scrollback_lines);
}

test "Cell blank and Modifiers Kitty bitmask invariants" {
    const cell = Cell.blank;
    try std.testing.expectEqual(@as(u21, ' '), cell.codepoint);
    try std.testing.expect(Color.eql(cell.style.fg, .default));

    const m = Modifiers{ .shift = true, .ctrl = true };
    try std.testing.expectEqual(@as(u8, 5), m.toKittyMask());
}

test "PaneSecurityProfile defaults fail closed to readonly" {
    const prof = PaneSecurityProfile{};
    try std.testing.expectEqual(SecurityMode.readonly, prof.mode);
    try std.testing.expect(!prof.safe_delete);
}
