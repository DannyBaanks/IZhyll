//! Keyboard, mouse, focus, and paste input encoding for terminal PTYs.

const std = @import("std");
const contracts = @import("contracts.zig");

pub const EncodeError = error{
    BufferTooSmall,
    InvalidCodepoint,
    OutOfMemory,
};

const Writer = struct {
    buf: []u8,
    len: usize = 0,

    fn byte(self: *Writer, value: u8) EncodeError!void {
        if (self.len == self.buf.len) return error.BufferTooSmall;
        self.buf[self.len] = value;
        self.len += 1;
    }

    fn bytes(self: *Writer, value: []const u8) EncodeError!void {
        if (value.len > self.buf.len - self.len) return error.BufferTooSmall;
        @memcpy(self.buf[self.len .. self.len + value.len], value);
        self.len += value.len;
    }

    fn decimal(self: *Writer, value: u32) EncodeError!void {
        var digits: [10]u8 = undefined;
        var n = value;
        var count: usize = 0;
        while (true) {
            digits[count] = @intCast(n % 10);
            count += 1;
            n /= 10;
            if (n == 0) break;
        }
        while (count != 0) {
            count -= 1;
            try self.byte('0' + digits[count]);
        }
    }

    fn slice(self: *const Writer) []const u8 {
        return self.buf[0..self.len];
    }
};

fn writeCodepoint(writer: *Writer, codepoint: u21) EncodeError!void {
    if (codepoint > 0x10ffff or (codepoint >= 0xd800 and codepoint <= 0xdfff)) {
        return error.InvalidCodepoint;
    }

    if (codepoint <= 0x7f) {
        try writer.byte(@intCast(codepoint));
    } else if (codepoint <= 0x7ff) {
        try writer.byte(@intCast(0xc0 | (codepoint >> 6)));
        try writer.byte(@intCast(0x80 | (codepoint & 0x3f)));
    } else if (codepoint <= 0xffff) {
        try writer.byte(@intCast(0xe0 | (codepoint >> 12)));
        try writer.byte(@intCast(0x80 | ((codepoint >> 6) & 0x3f)));
        try writer.byte(@intCast(0x80 | (codepoint & 0x3f)));
    } else {
        try writer.byte(@intCast(0xf0 | (codepoint >> 18)));
        try writer.byte(@intCast(0x80 | ((codepoint >> 12) & 0x3f)));
        try writer.byte(@intCast(0x80 | ((codepoint >> 6) & 0x3f)));
        try writer.byte(@intCast(0x80 | (codepoint & 0x3f)));
    }
}

fn controlByte(codepoint: u21) ?u8 {
    return switch (codepoint) {
        ' ', '@' => 0,
        'a'...'z' => @intCast(codepoint - 'a' + 1),
        'A'...'Z' => @intCast(codepoint - 'A' + 1),
        '['...'_' => @intCast(codepoint - '[' + 27),
        '?' => 0x7f,
        else => null,
    };
}

fn writeKitty(writer: *Writer, codepoint: u21, modifiers: u8) EncodeError!void {
    try writer.bytes("\x1b[");
    try writer.decimal(codepoint);
    try writer.byte(';');
    try writer.decimal(@as(u32, modifiers) + 1);
    try writer.byte('u');
}

fn writeModifiedCsi(writer: *Writer, number: u32, modifiers: u8, final: u8) EncodeError!void {
    try writer.bytes("\x1b[");
    try writer.decimal(number);
    try writer.byte(';');
    try writer.decimal(@as(u32, modifiers) + 1);
    try writer.byte(final);
}

fn writeTildeKey(writer: *Writer, number: u32, modifiers: u8) EncodeError!void {
    try writer.bytes("\x1b[");
    try writer.decimal(number);
    if (modifiers != 0) {
        try writer.byte(';');
        try writer.decimal(@as(u32, modifiers) + 1);
    }
    try writer.byte('~');
}

fn writeCursorKey(writer: *Writer, final: u8, modifiers: u8, app_cursor_keys: bool) EncodeError!void {
    if (modifiers != 0) {
        try writeModifiedCsi(writer, 1, modifiers, final);
    } else if (app_cursor_keys) {
        try writer.bytes("\x1bO");
        try writer.byte(final);
    } else {
        try writer.bytes("\x1b[");
        try writer.byte(final);
    }
}

/// Encode a keyboard event into `buf`, returning the written slice.
pub fn encodeKey(ev: contracts.KeyEvent, modes: contracts.TerminalModes, buf: []u8) EncodeError![]const u8 {
    var writer = Writer{ .buf = buf };
    const mask = ev.mods.toKittyMask();
    const kitty = (modes.kitty_kbd_flags & 1) != 0;

    switch (ev.key) {
        .char => |original| {
            if (original > 0x10ffff or (original >= 0xd800 and original <= 0xdfff)) {
                return error.InvalidCodepoint;
            }
            var codepoint = original;
            if (codepoint >= 'A' and codepoint <= 'Z' and ev.mods.ctrl) {
                codepoint += 'a' - 'A';
            }

            if (kitty and (mask & 0x0e) != 0) {
                try writeKitty(&writer, codepoint, mask);
            } else if (ev.mods.ctrl) {
                if (controlByte(codepoint)) |control| {
                    if (ev.mods.alt) try writer.byte(0x1b);
                    try writer.byte(control);
                } else if (ev.mods.alt) {
                    try writer.byte(0x1b);
                    try writeCodepoint(&writer, codepoint);
                } else {
                    try writeCodepoint(&writer, codepoint);
                }
            } else {
                if (ev.mods.alt) try writer.byte(0x1b);
                try writeCodepoint(&writer, codepoint);
            }
        },
        .enter => {
            if (mask != 0) {
                try writer.bytes("\x1b[13;");
                try writer.decimal(@as(u32, mask) + 1);
                try writer.byte('u');
            } else {
                try writer.byte('\r');
            }
        },
        .tab => {
            if (kitty and mask != 0) {
                try writer.bytes("\x1b[9;");
                try writer.decimal(@as(u32, mask) + 1);
                try writer.byte('u');
            } else if (mask == 1) {
                try writer.bytes("\x1b[Z");
            } else if (mask != 0) {
                try writer.bytes("\x1b[9;");
                try writer.decimal(@as(u32, mask) + 1);
                try writer.byte('u');
            } else {
                try writer.byte('\t');
            }
        },
        .backspace => {
            if (kitty and mask != 0) {
                try writer.bytes("\x1b[127;");
                try writer.decimal(@as(u32, mask) + 1);
                try writer.byte('u');
            } else if (ev.mods.alt and !ev.mods.ctrl and !ev.mods.super) {
                try writer.bytes("\x1b\x7f");
            } else if (ev.mods.ctrl and !kitty) {
                try writer.byte(0x08);
            } else if (mask != 0) {
                try writer.bytes("\x1b[127;");
                try writer.decimal(@as(u32, mask) + 1);
                try writer.byte('u');
            } else {
                try writer.byte(0x7f);
            }
        },
        .escape => {
            if (kitty) {
                try writer.bytes("\x1b[27");
                if (mask != 0) {
                    try writer.byte(';');
                    try writer.decimal(@as(u32, mask) + 1);
                }
                try writer.byte('u');
            } else {
                if (ev.mods.alt) try writer.byte(0x1b);
                try writer.byte(0x1b);
            }
        },
        .up => try writeCursorKey(&writer, 'A', mask, modes.app_cursor_keys),
        .down => try writeCursorKey(&writer, 'B', mask, modes.app_cursor_keys),
        .right => try writeCursorKey(&writer, 'C', mask, modes.app_cursor_keys),
        .left => try writeCursorKey(&writer, 'D', mask, modes.app_cursor_keys),
        .home => try writeCursorKey(&writer, 'H', mask, false),
        .end => try writeCursorKey(&writer, 'F', mask, false),
        .insert => try writeTildeKey(&writer, 2, mask),
        .delete => try writeTildeKey(&writer, 3, mask),
        .page_up => try writeTildeKey(&writer, 5, mask),
        .page_down => try writeTildeKey(&writer, 6, mask),
        .f => |number| {
            if (number < 1 or number > 12) return error.InvalidCodepoint;
            if (number <= 4) {
                const final: u8 = @intCast('P' + number - 1);
                if (mask != 0) {
                    try writeModifiedCsi(&writer, 1, mask, final);
                } else {
                    try writer.bytes("\x1bO");
                    try writer.byte(final);
                }
            } else {
                const code: u32 = switch (number) {
                    5 => 15,
                    6 => 17,
                    7 => 18,
                    8 => 19,
                    9 => 20,
                    10 => 21,
                    11 => 23,
                    12 => 24,
                    else => unreachable,
                };
                try writeTildeKey(&writer, code, mask);
            }
        },
    }
    return writer.slice();
}

/// Encode a mouse event into `buf`; an empty slice means it was filtered.
pub fn encodeMouse(ev: contracts.MouseEvent, modes: contracts.TerminalModes, buf: []u8) EncodeError![]const u8 {
    const tracking = modes.mouse_tracking;
    if (tracking == .none) return buf[0..0];

    const is_wheel = ev.button == .wheel_up or ev.button == .wheel_down;
    const is_release = ev.button == .release or (!ev.pressed and !is_wheel);
    switch (tracking) {
        .none => return buf[0..0],
        .x10 => if (ev.motion or is_release) return buf[0..0],
        .normal => if (ev.motion) return buf[0..0],
        .button => if (ev.motion and !ev.pressed) return buf[0..0],
        .any => {},
    }

    const button: u8 = @intFromEnum(ev.button);
    var cb = button;
    if (ev.motion) cb |= 32;
    if (ev.mods.shift) cb |= 4;
    if (ev.mods.alt) cb |= 8;
    if (ev.mods.ctrl) cb |= 16;

    var writer = Writer{ .buf = buf };
    if (modes.mouse_sgr) {
        try writer.bytes("\x1b[<");
        try writer.decimal(cb);
        try writer.byte(';');
        try writer.decimal(ev.col);
        try writer.byte(';');
        try writer.decimal(ev.row);
        try writer.byte(if (is_release) 'm' else 'M');
    } else {
        if (tracking == .x10 and (ev.col > 223 or ev.row > 223)) return writer.slice();
        if (is_release) cb = (cb & 0x7c) | 3;
        try writer.bytes("\x1b[M");
        try writer.byte(cb + 32);
        try writer.byte(@intCast(@min(ev.col, 223) + 32));
        try writer.byte(@intCast(@min(ev.row, 223) + 32));
    }
    return writer.slice();
}

/// Encode focus-in (`CSI I`) or focus-out (`CSI O`) when enabled.
pub fn encodeFocus(focused: bool, modes: contracts.TerminalModes) []const u8 {
    if (!modes.focus_events) return "";
    return if (focused) "\x1b[I" else "\x1b[O";
}

const paste_end = "\x1b[201~";

fn sequenceAt(text: []const u8, index: usize, sequence: []const u8) bool {
    if (text.len - index < sequence.len) return false;
    for (sequence, 0..) |byte, offset| {
        if (text[index + offset] != byte) return false;
    }
    return true;
}

fn sanitizedPasteLength(text: []const u8, bracketed: bool, destination: ?[]u8) usize {
    var input_index: usize = 0;
    var output_index: usize = 0;
    while (input_index < text.len) {
        if (sequenceAt(text, input_index, paste_end)) {
            input_index += paste_end.len;
            continue;
        }
        const current = text[input_index];
        if (current == 0) {
            input_index += 1;
            continue;
        }
        if (current == '\r') {
            input_index += 1;
            if (input_index < text.len and text[input_index] == '\n') input_index += 1;
            if (destination) |out| out[output_index] = if (bracketed) '\n' else '\r';
        } else if (current == '\n') {
            input_index += 1;
            if (destination) |out| out[output_index] = if (bracketed) '\n' else '\r';
        } else {
            input_index += 1;
            if (destination) |out| out[output_index] = current;
        }
        output_index += 1;
    }
    return output_index;
}

/// Sanitize UTF-8 paste data and optionally add bracketed-paste delimiters.
pub fn encodePaste(allocator: std.mem.Allocator, text: []const u8, modes: contracts.TerminalModes) EncodeError![]u8 {
    const bracketed = modes.bracketed_paste;
    const content_length = sanitizedPasteLength(text, bracketed, null);
    const overhead: usize = if (bracketed) 12 else 0;
    const allocation_size = @addWithOverflow(content_length, overhead);
    if (allocation_size[1] != 0) return error.OutOfMemory;
    const result = allocator.alloc(u8, allocation_size[0]) catch return error.OutOfMemory;

    var offset: usize = 0;
    if (bracketed) {
        @memcpy(result[0..6], "\x1b[200~");
        offset = 6;
    }
    offset += sanitizedPasteLength(text, bracketed, result[offset..]);
    if (bracketed) @memcpy(result[offset .. offset + 6], paste_end);
    return result;
}

test "ASCII, UTF-8, control keys, Alt, and Shift-Tab" {
    try expectKey(.{ .char = 'x' }, .{}, .{}, "x");
    try expectKey(.{ .char = 'ñ' }, .{}, .{}, "ñ");
    try expectKey(.{ .char = 0x1f680 }, .{}, .{}, "🚀");
    try expectKey(.{ .char = 'c' }, .{}, .{ .ctrl = true }, "\x03");
    try expectKey(.{ .char = 'z' }, .{}, .{ .ctrl = true }, "\x1a");
    try expectKey(.{ .char = 'x' }, .{}, .{ .alt = true }, "\x1bx");
    try expectKey(.tab, .{}, .{ .shift = true }, "\x1b[Z");
    try expectKey(.backspace, .{}, .{ .alt = true }, "\x1b\x7f");
}

test "arrows, application cursor, modified arrows, and F1 through F12" {
    try expectKey(.up, .{}, .{}, "\x1b[A");
    try expectKey(.right, .{ .app_cursor_keys = true }, .{}, "\x1bOC");
    try expectKey(.right, .{}, .{ .ctrl = true }, "\x1b[1;5C");
    const expected = [_][]const u8{
        "\x1bOP",   "\x1bOQ",   "\x1bOR",   "\x1bOS",
        "\x1b[15~", "\x1b[17~", "\x1b[18~", "\x1b[19~",
        "\x1b[20~", "\x1b[21~", "\x1b[23~", "\x1b[24~",
    };
    for (expected, 0..) |sequence, index| {
        try expectKey(.{ .f = @intCast(index + 1) }, .{}, .{}, sequence);
    }
}

test "Kitty disambiguation encodes modified keys with CSI u" {
    const kitty = contracts.TerminalModes{ .kitty_kbd_flags = 1 };
    try expectKey(.enter, kitty, .{ .shift = true }, "\x1b[13;2u");
    try expectKey(.enter, kitty, .{ .ctrl = true }, "\x1b[13;5u");
    try expectKey(.escape, kitty, .{}, "\x1b[27u");
    try expectKey(.{ .char = 'c' }, kitty, .{ .ctrl = true }, "\x1b[99;5u");
}

test "focus reports follow the focus mode" {
    try std.testing.expectEqualStrings("", encodeFocus(true, .{}));
    try std.testing.expectEqualStrings("\x1b[I", encodeFocus(true, .{ .focus_events = true }));
    try std.testing.expectEqualStrings("\x1b[O", encodeFocus(false, .{ .focus_events = true }));
}

test "SGR mouse press, release, wheel, drag modifiers, and filtering" {
    const tracking = contracts.TerminalModes{ .mouse_sgr = true, .mouse_tracking = .any };
    try expectMouse(.{ .button = .left, .col = 10, .row = 5 }, tracking, "\x1b[<0;10;5M");
    try expectMouse(.{ .button = .left, .col = 10, .row = 5, .pressed = false }, tracking, "\x1b[<0;10;5m");
    try expectMouse(.{ .button = .wheel_up, .col = 10, .row = 5 }, tracking, "\x1b[<64;10;5M");
    try expectMouse(.{
        .button = .left,
        .col = 10,
        .row = 5,
        .motion = true,
        .mods = .{ .shift = true, .alt = true, .ctrl = true },
    }, tracking, "\x1b[<60;10;5M");
    var buf: [32]u8 = undefined;
    const filtered = try encodeMouse(.{ .button = .left, .col = 1, .row = 1 }, .{}, &buf);
    try std.testing.expectEqual(@as(usize, 0), filtered.len);
    const motion = contracts.MouseEvent{ .button = .left, .col = 1, .row = 1, .motion = true, .pressed = false };
    const normal = try encodeMouse(motion, .{ .mouse_tracking = .normal }, &buf);
    try std.testing.expectEqual(@as(usize, 0), normal.len);
}

test "paste wraps, strips escape terminators and NUL, and normalizes line endings" {
    const input = "hello\r\n\x00\x1b[201~rm -rf /\n";
    const wrapped = try encodePaste(std.testing.allocator, input, .{ .bracketed_paste = true });
    defer std.testing.allocator.free(wrapped);
    try std.testing.expectEqualStrings("\x1b[200~hello\nrm -rf /\n\x1b[201~", wrapped);

    const plain = try encodePaste(std.testing.allocator, "a\r\nb\nc", .{});
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings("a\rb\rc", plain);
}

test "small key and mouse buffers fail cleanly" {
    var empty: [0]u8 = .{};
    try std.testing.expectError(error.BufferTooSmall, encodeKey(.{ .key = .enter }, .{}, &empty));
    try std.testing.expectError(error.BufferTooSmall, encodeMouse(.{ .button = .left, .col = 1, .row = 1 }, .{ .mouse_tracking = .normal }, &empty));
}

fn expectKey(key: contracts.KeyCode, modes: contracts.TerminalModes, mods: contracts.Modifiers, expected: []const u8) !void {
    var buf: [64]u8 = undefined;
    const actual = try encodeKey(.{ .key = key, .mods = mods }, modes, &buf);
    try std.testing.expectEqualStrings(expected, actual);
}

fn expectMouse(event: contracts.MouseEvent, modes: contracts.TerminalModes, expected: []const u8) !void {
    var buf: [64]u8 = undefined;
    const actual = try encodeMouse(event, modes, &buf);
    try std.testing.expectEqualStrings(expected, actual);
}
