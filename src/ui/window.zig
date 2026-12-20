const std = @import("std");
const types = @import("types.zig");

const sdl = @cImport({
    @cInclude("SDL2/SDL.h");
});

extern "c" var environ: [*:null]const ?[*:0]const u8;

pub const WindowConfig = struct {
    title: [:0]const u8 = "IZhyll Console",
    width: u32 = 1280,
    height: u32 = 760,
    vsync: bool = true,
};

pub const OwnedWindowEvent = struct {
    event: types.WindowEvent,

    pub fn deinit(self: *OwnedWindowEvent, allocator: std.mem.Allocator) void {
        switch (self.event) {
            .text_input => |text| allocator.free(text),
            .file_drop => |path| allocator.free(path),
            else => {},
        }
        self.* = undefined;
    }
};

pub const Window = struct {
    native: *sdl.SDL_Window,
    context: sdl.SDL_GLContext,

    pub fn init(cfg: WindowConfig) !Window {
        if (sdl.SDL_Init(sdl.SDL_INIT_VIDEO | sdl.SDL_INIT_EVENTS) != 0)
            return error.SdlInitFailed;

        _ = sdl.SDL_GL_SetAttribute(sdl.SDL_GL_CONTEXT_MAJOR_VERSION, 3);
        _ = sdl.SDL_GL_SetAttribute(sdl.SDL_GL_CONTEXT_MINOR_VERSION, 3);
        _ = sdl.SDL_GL_SetAttribute(sdl.SDL_GL_CONTEXT_PROFILE_MASK, sdl.SDL_GL_CONTEXT_PROFILE_CORE);
        _ = sdl.SDL_GL_SetAttribute(sdl.SDL_GL_DOUBLEBUFFER, 1);

        const native = sdl.SDL_CreateWindow(
            cfg.title.ptr,
            sdl.SDL_WINDOWPOS_CENTERED,
            sdl.SDL_WINDOWPOS_CENTERED,
            @intCast(cfg.width),
            @intCast(cfg.height),
            sdl.SDL_WINDOW_OPENGL | sdl.SDL_WINDOW_RESIZABLE | sdl.SDL_WINDOW_ALLOW_HIGHDPI,
        ) orelse {
            sdl.SDL_Quit();
            return error.WindowCreationFailed;
        };

        const context = sdl.SDL_GL_CreateContext(native) orelse {
            sdl.SDL_DestroyWindow(native);
            sdl.SDL_Quit();
            return error.GlContextCreationFailed;
        };

        if (cfg.vsync) _ = sdl.SDL_GL_SetSwapInterval(1);
        sdl.SDL_StartTextInput();
        _ = sdl.SDL_EventState(sdl.SDL_DROPFILE, sdl.SDL_ENABLE);
        _ = sdl.SDL_EventState(sdl.SDL_DROPTEXT, sdl.SDL_ENABLE);
        return .{ .native = native, .context = context };
    }

    pub fn deinit(self: *Window) void {
        sdl.SDL_StopTextInput();
        sdl.SDL_GL_DeleteContext(self.context);
        sdl.SDL_DestroyWindow(self.native);
        sdl.SDL_Quit();
        self.* = undefined;
    }

    pub fn glGetProcAddress(name: [*:0]const u8) callconv(.c) ?*const anyopaque {
        return @ptrCast(sdl.SDL_GL_GetProcAddress(name));
    }

    pub fn drawableSize(self: *const Window) struct { width_px: u32, height_px: u32, dpi_scale: f32 } {
        var width: c_int = 0;
        var height: c_int = 0;
        sdl.SDL_GL_GetDrawableSize(self.native, &width, &height);
        var logical_w: c_int = 0;
        var logical_h: c_int = 0;
        sdl.SDL_GetWindowSize(self.native, &logical_w, &logical_h);
        const scale: f32 = if (logical_w > 0)
            @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(logical_w))
        else
            1.0;
        return .{
            .width_px = if (width > 0) @intCast(width) else 0,
            .height_px = if (height > 0) @intCast(height) else 0,
            .dpi_scale = scale,
        };
    }

    pub fn setTitle(self: *Window, title: [:0]const u8) void {
        sdl.SDL_SetWindowTitle(self.native, title.ptr);
    }

    pub fn swapBuffers(self: *Window) void {
        sdl.SDL_GL_SwapWindow(self.native);
    }

    pub fn pollEvent(self: *Window, allocator: std.mem.Allocator) !?OwnedWindowEvent {
        var raw: sdl.SDL_Event = undefined;
        while (sdl.SDL_PollEvent(&raw) != 0) {
            switch (raw.type) {
                sdl.SDL_QUIT => return .{ .event = .quit },
                sdl.SDL_WINDOWEVENT => switch (raw.window.event) {
                    sdl.SDL_WINDOWEVENT_SIZE_CHANGED, sdl.SDL_WINDOWEVENT_RESIZED => {
                        const size = self.drawableSize();
                        return .{ .event = .{ .resized = .{
                            .width_px = size.width_px,
                            .height_px = size.height_px,
                            .dpi_scale = size.dpi_scale,
                        } } };
                    },
                    sdl.SDL_WINDOWEVENT_FOCUS_GAINED => return .{ .event = .{ .focus_changed = true } },
                    sdl.SDL_WINDOWEVENT_FOCUS_LOST => return .{ .event = .{ .focus_changed = false } },
                    sdl.SDL_WINDOWEVENT_EXPOSED => return .{ .event = .redraw },
                    sdl.SDL_WINDOWEVENT_CLOSE => return .{ .event = .quit },
                    else => continue,
                },
                sdl.SDL_KEYDOWN => {
                    const key = translateSdlKeysym(raw.key.keysym.sym, @intCast(raw.key.keysym.mod), raw.key.repeat != 0) orelse continue;
                    return .{ .event = .{ .key_down = key } };
                },
                sdl.SDL_TEXTINPUT => {
                    const text = std.mem.sliceTo(&raw.text.text, 0);
                    return .{ .event = .{ .text_input = try allocator.dupe(u8, text) } };
                },
                sdl.SDL_MOUSEBUTTONDOWN, sdl.SDL_MOUSEBUTTONUP => {
                    const button = translateMouseButton(raw.button.button) orelse continue;
                    const scale = self.drawableSize().dpi_scale;
                    return .{ .event = .{ .mouse = .{
                        .button = button,
                        .x_px = @intFromFloat(@as(f32, @floatFromInt(raw.button.x)) * scale),
                        .y_px = @intFromFloat(@as(f32, @floatFromInt(raw.button.y)) * scale),
                        .mods = translateSdlModifiers(@intCast(sdl.SDL_GetModState())),
                        .pressed = raw.type == sdl.SDL_MOUSEBUTTONDOWN,
                    } } };
                },
                sdl.SDL_MOUSEMOTION => {
                    const scale = self.drawableSize().dpi_scale;
                    return .{ .event = .{ .mouse = .{
                        .button = .release,
                        .x_px = @intFromFloat(@as(f32, @floatFromInt(raw.motion.x)) * scale),
                        .y_px = @intFromFloat(@as(f32, @floatFromInt(raw.motion.y)) * scale),
                        .mods = translateSdlModifiers(@intCast(sdl.SDL_GetModState())),
                        .pressed = false,
                        .motion = true,
                    } } };
                },
                sdl.SDL_MOUSEWHEEL => {
                    const direction: types.MouseButton = if (raw.wheel.y > 0) .wheel_up else if (raw.wheel.y < 0) .wheel_down else continue;
                    const scale = self.drawableSize().dpi_scale;
                    return .{ .event = .{ .mouse = .{
                        .button = direction,
                        .x_px = @intFromFloat(@as(f32, @floatFromInt(raw.wheel.mouseX)) * scale),
                        .y_px = @intFromFloat(@as(f32, @floatFromInt(raw.wheel.mouseY)) * scale),
                        .mods = translateSdlModifiers(@intCast(sdl.SDL_GetModState())),
                    } } };
                },
                sdl.SDL_DROPFILE, sdl.SDL_DROPTEXT => {
                    const path = raw.drop.file orelse continue;
                    defer sdl.SDL_free(path);
                    const bytes = std.mem.span(path);
                    const owned = if (raw.type == sdl.SDL_DROPFILE)
                        try shellQuotePath(allocator, bytes)
                    else
                        try allocator.dupe(u8, bytes);
                    return .{ .event = .{ .file_drop = owned } };
                },
                else => continue,
            }
        }
        return null;
    }
};

fn translateMouseButton(button: u8) ?types.MouseButton {
    return switch (button) {
        sdl.SDL_BUTTON_LEFT => .left,
        sdl.SDL_BUTTON_MIDDLE => .middle,
        sdl.SDL_BUTTON_RIGHT => .right,
        else => null,
    };
}

pub fn getClipboardText(allocator: std.mem.Allocator) !?[]u8 {
    const raw = sdl.SDL_GetClipboardText() orelse return null;
    defer sdl.SDL_free(raw);
    return try allocator.dupe(u8, std.mem.span(raw));
}

pub fn setClipboardText(allocator: std.mem.Allocator, text: []const u8) !void {
    const ztext = try allocator.dupeZ(u8, text);
    defer allocator.free(ztext);
    if (sdl.SDL_SetClipboardText(ztext.ptr) != 0) return error.ClipboardFailed;
}

pub fn getPrimarySelectionText(allocator: std.mem.Allocator) !?[]u8 {
    const raw = sdl.SDL_GetPrimarySelectionText() orelse return null;
    defer sdl.SDL_free(raw);
    return try allocator.dupe(u8, std.mem.span(raw));
}

pub fn setPrimarySelectionText(allocator: std.mem.Allocator, text: []const u8) !void {
    const ztext = try allocator.dupeZ(u8, text);
    defer allocator.free(ztext);
    if (sdl.SDL_SetPrimarySelectionText(ztext.ptr) != 0) return error.ClipboardFailed;
}

pub fn translateSdlModifiers(sdl_mod: u16) types.Modifiers {
    const shift: u16 = @intCast(sdl.KMOD_SHIFT);
    const alt: u16 = @intCast(sdl.KMOD_ALT);
    const ctrl: u16 = @intCast(sdl.KMOD_CTRL);
    const gui: u16 = @intCast(sdl.KMOD_GUI);
    return .{
        .shift = (sdl_mod & shift) != 0,
        .alt = (sdl_mod & alt) != 0,
        .ctrl = (sdl_mod & ctrl) != 0,
        .super = (sdl_mod & gui) != 0,
    };
}

pub fn translateSdlKeysym(sym: i32, sdl_mod: u16, repeat: bool) ?types.KeyInput {
    const mods = translateSdlModifiers(sdl_mod);
    const key: types.KeyCode = switch (sym) {
        sdl.SDLK_RETURN, sdl.SDLK_KP_ENTER => .enter,
        sdl.SDLK_TAB => .tab,
        sdl.SDLK_BACKSPACE => .backspace,
        sdl.SDLK_ESCAPE => .escape,
        sdl.SDLK_UP => .up,
        sdl.SDLK_DOWN => .down,
        sdl.SDLK_LEFT => .left,
        sdl.SDLK_RIGHT => .right,
        sdl.SDLK_HOME => .home,
        sdl.SDLK_END => .end,
        sdl.SDLK_INSERT => .insert,
        sdl.SDLK_DELETE => .delete,
        sdl.SDLK_PAGEUP => .page_up,
        sdl.SDLK_PAGEDOWN => .page_down,
        sdl.SDLK_F1...sdl.SDLK_F12 => |code| .{ .f = @intCast(code - sdl.SDLK_F1 + 1) },
        sdl.SDLK_LSHIFT,
        sdl.SDLK_RSHIFT,
        sdl.SDLK_LCTRL,
        sdl.SDLK_RCTRL,
        sdl.SDLK_LALT,
        sdl.SDLK_RALT,
        sdl.SDLK_LGUI,
        sdl.SDLK_RGUI,
        sdl.SDLK_CAPSLOCK,
        sdl.SDLK_NUMLOCKCLEAR,
        sdl.SDLK_SCROLLLOCK,
        sdl.SDLK_MODE,
        => return null,
        0x20...0x7e => |code| .{ .char = @intCast(code) },
        else => return null,
    };
    return .{ .key = key, .mods = mods, .repeat = repeat };
}

pub fn shellQuotePath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var clean = std.ArrayList(u8).empty;
    defer clean.deinit(allocator);
    for (path) |byte| {
        if (byte < 0x20 or byte == 0x7f) continue;
        try clean.append(allocator, byte);
    }

    var safe = clean.items.len > 0;
    for (clean.items) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '/' and byte != '.' and byte != '_' and byte != '-' and byte != ':') {
            safe = false;
            break;
        }
    }
    if (safe) return try allocator.dupe(u8, clean.items);

    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);
    try result.append(allocator, '\'');
    for (clean.items) |byte| {
        if (byte == '\'') {
            try result.appendSlice(allocator, "'\\''");
        } else {
            try result.append(allocator, byte);
        }
    }
    try result.append(allocator, '\'');
    return try result.toOwnedSlice(allocator);
}

pub fn decodeOsc52Payload(allocator: std.mem.Allocator, base64_data: []const u8) !?[]u8 {
    if (std.mem.eql(u8, base64_data, "?")) return null;
    const decoder = std.base64.standard.Decoder;
    const max_encoded_len: usize = ((1024 * 1024 + 2) / 3) * 4;
    if (base64_data.len > max_encoded_len) return error.PayloadTooLarge;
    const decoded_len = try decoder.calcSizeForSlice(base64_data);
    if (decoded_len > 1024 * 1024) return error.PayloadTooLarge;
    const decoded = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(decoded);
    try decoder.decode(decoded, base64_data);
    return decoded;
}

pub const UrlSpan = struct { start: usize, end: usize };

pub fn detectUrlAtColumn(line: []const u8, byte_col: usize) ?UrlSpan {
    if (byte_col >= line.len) return null;
    const prefixes = [_][]const u8{ "http://", "https://", "file://" };
    var search_from: usize = 0;
    while (search_from < line.len) {
        var next_start: ?usize = null;
        var next_prefix: []const u8 = undefined;
        for (prefixes) |prefix| {
            if (std.mem.indexOfPos(u8, line, search_from, prefix)) |start| {
                if (next_start == null or start < next_start.?) {
                    next_start = start;
                    next_prefix = prefix;
                }
            }
        }
        const start = next_start orelse return null;
        var end = start + next_prefix.len;
        while (end < line.len and line[end] > 0x20 and line[end] != 0x7f) : (end += 1) {}

        while (end > start) {
            const last = line[end - 1];
            if (last == '.' or last == ',' or last == ';' or last == ']' or last == '>' or last == '\'' or last == '"') {
                end -= 1;
                continue;
            }
            if (last == ')') {
                var opens: usize = 0;
                var closes: usize = 0;
                for (line[start..end]) |byte| {
                    if (byte == '(') opens += 1 else if (byte == ')') closes += 1;
                }
                if (closes > opens) {
                    end -= 1;
                    continue;
                }
            }
            break;
        }
        if (byte_col >= start and byte_col < end) return .{ .start = start, .end = end };
        search_from = start + next_prefix.len;
    }
    return null;
}

pub fn openUrlExternal(allocator: std.mem.Allocator, url: []const u8) !void {
    const allowed = std.mem.startsWith(u8, url, "http://") or
        std.mem.startsWith(u8, url, "https://") or
        std.mem.startsWith(u8, url, "file://");
    if (!allowed or url.len == 0) return error.InvalidUrl;
    for (url) |byte| {
        if (byte == 0 or byte < 0x20 or byte == 0x7f) return error.InvalidUrl;
    }

    const url_z = try allocator.dupeZ(u8, url);
    defer allocator.free(url_z);
    const child = std.os.linux.fork();
    if (child > std.math.maxInt(isize)) return error.ProcessSpawnFailed;
    if (child == 0) {
        const grandchild = std.os.linux.fork();
        if (grandchild > std.math.maxInt(isize)) std.os.linux.exit_group(0);
        if (grandchild == 0) {
            _ = std.os.linux.setsid();
            const path: [*:0]const u8 = "/usr/bin/xdg-open";
            const argv = [_:null]?[*:0]const u8{ path, url_z.ptr, null };
            _ = std.os.linux.execve(path, &argv, environ);
            std.os.linux.exit_group(127);
        }
        std.os.linux.exit_group(0);
    }
    var status: u32 = 0;
    _ = std.os.linux.waitpid(@intCast(child), &status, 0);
}

test "translateSdlKeysym preserves modifiers, special keys, and ignores modifier keys" {
    const shift_enter = translateSdlKeysym(sdl.SDLK_RETURN, @intCast(sdl.KMOD_SHIFT), false).?;
    try std.testing.expectEqual(types.KeyCode.enter, shift_enter.key);
    try std.testing.expect(shift_enter.mods.shift);

    const ctrl_c = translateSdlKeysym('c', @intCast(sdl.KMOD_CTRL), false).?;
    try std.testing.expectEqual(types.KeyCode{ .char = 'c' }, ctrl_c.key);
    try std.testing.expect(ctrl_c.mods.ctrl);

    const ctrl_shift_p = translateSdlKeysym('p', @intCast(sdl.KMOD_CTRL | sdl.KMOD_SHIFT), false).?;
    try std.testing.expectEqual(types.KeyCode{ .char = 'p' }, ctrl_shift_p.key);
    try std.testing.expect(ctrl_shift_p.mods.ctrl and ctrl_shift_p.mods.shift);
    try std.testing.expectEqual(types.KeyCode{ .f = 5 }, translateSdlKeysym(sdl.SDLK_F5, 0, true).?.key);
    try std.testing.expectEqual(types.KeyCode.left, translateSdlKeysym(sdl.SDLK_LEFT, 0, false).?.key);
    try std.testing.expectEqual(types.KeyCode.backspace, translateSdlKeysym(sdl.SDLK_BACKSPACE, 0, false).?.key);
    try std.testing.expect(translateSdlKeysym(sdl.SDLK_LSHIFT, 0, false) == null);
}

test "shellQuotePath safely quotes shell characters and removes controls" {
    const allocator = std.testing.allocator;
    const spaced = try shellQuotePath(allocator, "/home/user/ISyCo Git/file.txt");
    defer allocator.free(spaced);
    try std.testing.expectEqualStrings("'/home/user/ISyCo Git/file.txt'", spaced);

    const quoted = try shellQuotePath(allocator, "it's.txt");
    defer allocator.free(quoted);
    try std.testing.expectEqualStrings("'it'\\''s.txt'", quoted);

    const dollar = try shellQuotePath(allocator, "$HOME");
    defer allocator.free(dollar);
    try std.testing.expectEqualStrings("'$HOME'", dollar);

    const controls = try shellQuotePath(allocator, "a\nb\rc\x1bd");
    defer allocator.free(controls);
    try std.testing.expectEqualStrings("abcd", controls);
}

test "decodeOsc52Payload handles valid, query, malformed, and oversized payloads" {
    const allocator = std.testing.allocator;
    const decoded = (try decodeOsc52Payload(allocator, "SGVsbG8g4oKs")) orelse return error.TestUnexpectedResult;
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("Hello €", decoded);
    try std.testing.expect((try decodeOsc52Payload(allocator, "?")) == null);
    try std.testing.expectError(error.InvalidCharacter, decodeOsc52Payload(allocator, "%%%="));
    const oversized = try allocator.alloc(u8, 1_400_000);
    defer allocator.free(oversized);
    @memset(oversized, 'A');
    try std.testing.expectError(error.PayloadTooLarge, decodeOsc52Payload(allocator, oversized));
}

test "detectUrlAtColumn finds URL spans and trims terminal punctuation" {
    const line = "See (https://example.com/a(b)).";
    const inside = detectUrlAtColumn(line, std.mem.indexOf(u8, line, "example").? + 2).?;
    try std.testing.expectEqualStrings("https://example.com/a(b)", line[inside.start..inside.end]);
    try std.testing.expect(detectUrlAtColumn(line, 1) == null);
    try std.testing.expect(detectUrlAtColumn("file:///tmp/a.txt", 9) != null);
}

test "openUrlExternal rejects unsupported schemes and control bytes" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidUrl, openUrlExternal(allocator, "javascript:alert(1)"));
    try std.testing.expectError(error.InvalidUrl, openUrlExternal(allocator, "cmd://evil"));
    try std.testing.expectError(error.InvalidUrl, openUrlExternal(allocator, "https://example.com\nmalicious"));
    try std.testing.expectError(error.InvalidUrl, openUrlExternal(allocator, "https://exa\x00mple.com"));
}
