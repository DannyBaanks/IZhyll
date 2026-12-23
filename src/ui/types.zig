//! Frozen UI/graphics contracts shared by `src/ui/*.zig` (M3–M4).
//! Pure Zig 0.16 — zero C/SDL/OpenGL dependencies so standalone `zig test`
//! works cleanly in any headless environment.

const std = @import("std");

pub const Rgba = extern struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    pub fn fromHex(hex: u24) Rgba {
        return .{
            .r = @truncate(hex >> 16),
            .g = @truncate(hex >> 8),
            .b = @truncate(hex),
            .a = 255,
        };
    }

    pub fn withAlpha(self: Rgba, alpha: u8) Rgba {
        return .{ .r = self.r, .g = self.g, .b = self.b, .a = alpha };
    }

    pub fn toNorm(self: Rgba) [4]f32 {
        return .{
            @as(f32, @floatFromInt(self.r)) / 255.0,
            @as(f32, @floatFromInt(self.g)) / 255.0,
            @as(f32, @floatFromInt(self.b)) / 255.0,
            @as(f32, @floatFromInt(self.a)) / 255.0,
        };
    }
};

pub const RectPx = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn contains(self: RectPx, px: i32, py: i32) bool {
        return px >= self.x and py >= self.y and px < self.x + self.w and py < self.y + self.h;
    }
};

pub const CellMetrics = struct {
    width_px: u16,
    height_px: u16,
    ascender_px: i16,
    descender_px: i16,
    underline_pos_px: i16,
    underline_thickness_px: u16,
};

/// Single rasterized glyph packed inside the RGBA atlas texture.
pub const AtlasGlyph = struct {
    /// Atlas UV coordinates in pixels.
    atlas_x: u16,
    atlas_y: u16,
    width: u16,
    height: u16,
    /// Bearing relative to the cell origin / baseline.
    bearing_x: i16,
    bearing_y: i16,
    advance_px: u16,
    /// True if bitmap is RGBA color (e.g. color emoji); false for a coverage mask.
    is_color: bool = false,
};

/// Instanced solid rectangle (cell background, cursor, underline, split divider, HUD chrome).
pub const SolidQuad = extern struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    r: f32,
    g: f32,
    b: f32,
    a: f32,
    /// Corner radius in pixels; 0 keeps square corners.
    radius: f32 = 0,
    /// Width of the outline in pixels; 0 fills the rectangle.
    stroke: f32 = 0,
};

/// Instanced textured glyph quad referencing the font atlas texture.
pub const GlyphQuad = extern struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    u0: f32,
    v0: f32,
    u1: f32,
    v1: f32,
    r: f32,
    g: f32,
    b: f32,
    a: f32,
    /// 0.0 = coverage mask tinted by rgba, 1.0 = RGBA color glyph (emoji).
    kind: f32 = 0.0,
};

/// Proportional text of the interface. The terminal itself stays monospaced.
pub const UiFont = enum { body, strong, small };

pub const CursorShape = enum(u8) {
    block,
    underline,
    bar,
};

pub const UnderlineKind = enum(u3) {
    none = 0,
    single = 1,
    double = 2,
    curly = 3,
    dotted = 4,
    dashed = 5,
};

/// Theme palette used to resolve ANSI 0..15, 256-color cube/grayscale, and defaults.
pub const ThemeColors = struct {
    bg: Rgba = Rgba.fromHex(0x0A0B0D),
    fg: Rgba = Rgba.fromHex(0xE6EDF3),
    cursor: Rgba = Rgba.fromHex(0xE6EDF3),
    selection_bg: Rgba = Rgba.fromHex(0x22262E),
    divider: Rgba = Rgba.fromHex(0x22262E),
    divider_focused: Rgba = Rgba.fromHex(0x8B949E),
    sidebar_bg: Rgba = Rgba.fromHex(0x111317),
    alert_red: Rgba = Rgba.fromHex(0xF85149),
    ok_green: Rgba = Rgba.fromHex(0x3FB950),
    warn_amber: Rgba = Rgba.fromHex(0xD29922),
    ansi: [16]Rgba = .{
        Rgba.fromHex(0x484F58), // 0 black
        Rgba.fromHex(0xFF7B72), // 1 red
        Rgba.fromHex(0x3FB950), // 2 green
        Rgba.fromHex(0xD29922), // 3 yellow
        Rgba.fromHex(0x58A6FF), // 4 blue
        Rgba.fromHex(0xBC8CFF), // 5 magenta
        Rgba.fromHex(0x39C5CF), // 6 cyan
        Rgba.fromHex(0xB1BAC4), // 7 white
        Rgba.fromHex(0x6E7681), // 8 bright black
        Rgba.fromHex(0xFFA198), // 9 bright red
        Rgba.fromHex(0x56D364), // 10 bright green
        Rgba.fromHex(0xE3B341), // 11 bright yellow
        Rgba.fromHex(0x79C0FF), // 12 bright blue
        Rgba.fromHex(0xD2A8FF), // 13 bright magenta
        Rgba.fromHex(0x56D4DD), // 14 bright cyan
        Rgba.fromHex(0xF0F6FC), // 15 bright white
    },

    pub fn resolveIndexed(self: *const ThemeColors, idx: u8) Rgba {
        if (idx < 16) return self.ansi[idx];
        if (idx < 232) {
            const c = idx - 16;
            const r_i = c / 36;
            const g_i = (c % 36) / 6;
            const b_i = c % 6;
            const levels = [6]u8{ 0, 95, 135, 175, 215, 255 };
            return .{ .r = levels[r_i], .g = levels[g_i], .b = levels[b_i], .a = 255 };
        }
        const gray: u8 = 8 + (idx - 232) * 10;
        return .{ .r = gray, .g = gray, .b = gray, .a = 255 };
    }
};

pub const Modifiers = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,
    _pad: u4 = 0,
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
    f: u8,
};

pub const KeyInput = struct {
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

pub const MouseInput = struct {
    button: MouseButton,
    x_px: i32,
    y_px: i32,
    mods: Modifiers = .{},
    pressed: bool = true,
    motion: bool = false,
};

pub const WindowEvent = union(enum) {
    quit,
    resized: struct { width_px: u32, height_px: u32, dpi_scale: f32 },
    focus_changed: bool,
    key_down: KeyInput,
    text_input: []const u8,
    mouse: MouseInput,
    file_drop: []const u8,
    redraw,
};

test "ThemeColors resolves ANSI, 6x6x6 cube, and grayscale cleanly" {
    const theme = ThemeColors{};
    try std.testing.expectEqual(theme.ansi[1], theme.resolveIndexed(1));
    try std.testing.expectEqual(Rgba{ .r = 0, .g = 0, .b = 0, .a = 255 }, theme.resolveIndexed(16));
    try std.testing.expectEqual(Rgba{ .r = 255, .g = 255, .b = 255, .a = 255 }, theme.resolveIndexed(231));
    try std.testing.expectEqual(Rgba{ .r = 8, .g = 8, .b = 8, .a = 255 }, theme.resolveIndexed(232));
    try std.testing.expectEqual(Rgba{ .r = 238, .g = 238, .b = 238, .a = 255 }, theme.resolveIndexed(255));
}

test "SolidQuad and GlyphQuad have tight extern layout for OpenGL VBOs" {
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(SolidQuad));
    try std.testing.expectEqual(@as(usize, 52), @sizeOf(GlyphQuad));
}
