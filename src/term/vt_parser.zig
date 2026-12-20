//! Allocation-free streaming VT500/xterm parser and SGR decoder.
const contracts = @import("contracts.zig");

const max_csi_raw_bytes: usize = 4096;

pub const Parser = struct {
    const State = enum {
        ground,
        escape,
        escape_intermediate,
        csi,
        osc,
        osc_escape,
        string,
        string_escape,
    };

    state: State = .ground,
    utf_codepoint: u21 = 0,
    utf_minimum: u21 = 0,
    utf_remaining: u3 = 0,
    utf_seen: u3 = 0,

    csi_params: [contracts.max_csi_params]u16 = [_]u16{0} ** contracts.max_csi_params,
    csi_param_count: u8 = 0,
    csi_private_prefix: u8 = 0,
    csi_intermediate: u8 = 0,
    csi_raw: [max_csi_raw_bytes]u8 = undefined,
    csi_raw_len: usize = 0,

    osc_bytes: [contracts.max_osc_bytes]u8 = undefined,
    osc_len: usize = 0,

    pub fn init() Parser {
        return .{};
    }

    pub fn reset(self: *Parser) void {
        self.* = .{};
    }

    /// Feed an arbitrary chunk. Any event slices point into this parser and are
    /// only guaranteed to remain unchanged until the next corresponding parse.
    pub fn feed(self: *Parser, bytes: []const u8, handler: anytype) void {
        for (bytes) |byte| self.consume(byte, handler);
    }

    fn emit(handler: anytype, action: contracts.VtAction) void {
        handler.onAction(action);
    }

    fn emitReplacement(handler: anytype) void {
        emit(handler, .{ .print = 0xfffd });
    }

    fn consume(self: *Parser, byte: u8, handler: anytype) void {
        if (self.state == .ground and self.utf_remaining != 0) {
            if (byte >= 0x80 and byte <= 0xbf) {
                self.utf_codepoint = (self.utf_codepoint << 6) | @as(u21, byte & 0x3f);
                self.utf_remaining -= 1;
                if (self.utf_remaining == 0) {
                    const cp = self.utf_codepoint;
                    if (cp < self.utf_minimum or cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff)) {
                        emitReplacement(handler);
                    } else {
                        emit(handler, .{ .print = cp });
                    }
                }
                return;
            }
            self.utf_remaining = 0;
            emitReplacement(handler);
            // Reprocess the non-continuation byte as a new terminal input.
        }

        // Paul Williams VT500 "anywhere" transition: CAN (0x18) and SUB (0x1a)
        // abort any in-flight escape/CSI/OSC/DCS/APC state back to ground.
        if (byte == 0x18 or byte == 0x1a) {
            self.state = .ground;
            self.utf_remaining = 0;
            self.csi_raw_len = 0;
            self.osc_len = 0;
            emit(handler, .{ .execute = byte });
            return;
        }

        switch (self.state) {
            .ground => self.consumeGround(byte, handler),
            .escape => self.consumeEscape(byte, handler),
            .escape_intermediate => self.consumeEscapeIntermediate(byte, handler),
            .csi => self.consumeCsi(byte, handler),
            .osc => self.consumeOsc(byte, handler),
            .osc_escape => self.consumeOscEscape(byte, handler),
            .string => self.consumeString(byte),
            .string_escape => self.consumeStringEscape(byte),
        }
    }

    fn consumeGround(self: *Parser, byte: u8, handler: anytype) void {
        if (byte <= 0x1f) {
            if (byte == 0x1b) {
                self.state = .escape;
            } else {
                emit(handler, .{ .execute = byte });
            }
            return;
        }
        if (byte == 0x7f) return;
        if (byte < 0x80) {
            emit(handler, .{ .print = byte });
            return;
        }

        if (byte >= 0xc2 and byte <= 0xdf) {
            self.utf_codepoint = byte & 0x1f;
            self.utf_minimum = 0x80;
            self.utf_remaining = 1;
        } else if (byte >= 0xe0 and byte <= 0xef) {
            self.utf_codepoint = byte & 0x0f;
            self.utf_minimum = 0x800;
            self.utf_remaining = 2;
        } else if (byte >= 0xf0 and byte <= 0xf4) {
            self.utf_codepoint = byte & 0x07;
            self.utf_minimum = 0x10000;
            self.utf_remaining = 3;
        } else {
            emitReplacement(handler);
        }
    }

    fn control(self: *Parser, byte: u8, handler: anytype) bool {
        if (byte > 0x1f) return false;
        if (byte == 0x18 or byte == 0x1a) {
            self.state = .ground;
            self.utf_remaining = 0;
            self.utf_seen = 0;
        }
        emit(handler, .{ .execute = byte });
        return true;
    }

    fn consumeEscape(self: *Parser, byte: u8, handler: anytype) void {
        if (self.control(byte, handler)) return;
        if (byte == 0x1b) {
            self.state = .escape;
            return;
        }
        switch (byte) {
            '[' => self.beginCsi(),
            ']' => self.beginOsc(),
            'P', '_', '^', 'X' => self.state = .string,
            else => if (byte >= 0x20 and byte <= 0x2f) {
                self.csi_intermediate = byte;
                self.state = .escape_intermediate;
            } else if (byte >= 0x30 and byte <= 0x7e) {
                self.state = .ground;
                emit(handler, .{ .esc_dispatch = .{ .intermediate = 0, .final = byte } });
            } else {
                self.state = .ground;
            },
        }
    }

    fn consumeEscapeIntermediate(self: *Parser, byte: u8, handler: anytype) void {
        if (self.control(byte, handler)) return;
        if (byte == 0x1b) {
            self.state = .escape;
        } else if (byte >= 0x30 and byte <= 0x7e) {
            const intermediate = self.csi_intermediate;
            self.csi_intermediate = 0;
            self.state = .ground;
            emit(handler, .{ .esc_dispatch = .{ .intermediate = intermediate, .final = byte } });
        } else if (byte < 0x20 or byte > 0x2f) {
            self.state = .ground;
        }
    }

    fn beginCsi(self: *Parser) void {
        self.csi_params = [_]u16{0} ** contracts.max_csi_params;
        self.csi_param_count = 0;
        self.csi_private_prefix = 0;
        self.csi_intermediate = 0;
        self.csi_raw_len = 0;
        self.state = .csi;
    }

    fn appendCsi(self: *Parser, byte: u8) void {
        if (self.csi_raw_len < self.csi_raw.len) {
            self.csi_raw[self.csi_raw_len] = byte;
            self.csi_raw_len += 1;
        }
    }

    fn consumeCsi(self: *Parser, byte: u8, handler: anytype) void {
        if (self.control(byte, handler)) return;
        if (byte == 0x1b) {
            self.state = .escape;
        } else if (byte >= 0x30 and byte <= 0x3f) {
            if (self.csi_raw_len == 0 and self.csi_param_count == 0 and self.csi_private_prefix == 0 and
                (byte == '?' or byte == '>' or byte == '<' or byte == '='))
            {
                self.csi_private_prefix = byte;
            } else {
                self.appendCsi(byte);
            }
        } else if (byte >= 0x20 and byte <= 0x2f) {
            if (self.csi_intermediate == 0) self.csi_intermediate = byte;
        } else if (byte >= 0x40 and byte <= 0x7e) {
            self.parseCsiParams();
            self.state = .ground;
            if (byte == 'm' and self.csi_private_prefix == 0 and self.csi_intermediate == 0) {
                emit(handler, .{ .sgr_raw = self.csi_raw[0..self.csi_raw_len] });
            } else {
                emit(handler, .{ .csi_dispatch = .{
                    .params = self.csi_params,
                    .param_count = self.csi_param_count,
                    .private_prefix = self.csi_private_prefix,
                    .intermediate = self.csi_intermediate,
                    .final = byte,
                } });
            }
        } else {
            self.state = .ground;
        }
    }

    fn parseCsiParams(self: *Parser) void {
        if (self.csi_raw_len == 0) return;
        var value: u32 = 0;
        var has_digit = false;
        var i: usize = 0;
        while (i <= self.csi_raw_len) : (i += 1) {
            const at_end = i == self.csi_raw_len;
            const byte: u8 = if (at_end) ';' else self.csi_raw[i];
            if (byte >= '0' and byte <= '9') {
                has_digit = true;
                value = @min(65535, value * 10 + @as(u32, byte - '0'));
            } else if (byte == ';' or byte == ':') {
                if (self.csi_param_count < contracts.max_csi_params) {
                    self.csi_params[self.csi_param_count] = @intCast(if (has_digit) value else 0);
                    self.csi_param_count += 1;
                }
                value = 0;
                has_digit = false;
            }
        }
    }

    fn beginOsc(self: *Parser) void {
        self.osc_len = 0;
        self.state = .osc;
    }

    fn appendOsc(self: *Parser, byte: u8) void {
        if (self.osc_len < self.osc_bytes.len) {
            self.osc_bytes[self.osc_len] = byte;
            self.osc_len += 1;
        }
    }

    fn consumeOsc(self: *Parser, byte: u8, handler: anytype) void {
        if (byte == 0x07) {
            self.finishOsc(handler);
            return;
        }
        if (byte == 0x1b) {
            self.state = .osc_escape;
            return;
        }
        if (self.control(byte, handler)) return;
        if (byte != 0x7f) self.appendOsc(byte);
    }

    fn consumeOscEscape(self: *Parser, byte: u8, handler: anytype) void {
        if (byte == '\\') {
            self.finishOsc(handler);
        } else if (byte == 0x1b) {
            self.appendOsc(0x1b);
        } else if (byte == 0x07) {
            self.finishOsc(handler);
        } else if (byte <= 0x1f) {
            self.appendOsc(0x1b);
            _ = self.control(byte, handler);
            if (self.state != .ground) self.state = .osc;
        } else {
            self.appendOsc(0x1b);
            self.appendOsc(byte);
            self.state = .osc;
        }
    }

    fn consumeString(self: *Parser, byte: u8) void {
        if (byte == 0x1b) self.state = .string_escape;
        // C0 controls are handled before entering the string in full VT500,
        // but payload bytes themselves are intentionally swallowed here.
    }

    fn consumeStringEscape(self: *Parser, byte: u8) void {
        if (byte == '\\') {
            self.state = .ground;
        } else if (byte == 0x1b) {
            self.state = .string_escape;
        } else {
            self.state = .string;
        }
    }

    fn finishOsc(self: *Parser, handler: anytype) void {
        self.state = .ground;
        const raw = self.osc_bytes[0..self.osc_len];
        var separator: ?usize = null;
        for (raw, 0..) |byte, index| {
            if (byte == ';') {
                separator = index;
                break;
            }
        }
        const code_slice = raw[0 .. separator orelse raw.len];
        const payload: []const u8 = if (separator) |index| raw[index + 1 ..] else raw[raw.len..];
        const code = parseOscCode(code_slice);

        switch (code) {
            0, 2 => emit(handler, .{ .osc_dispatch = .{ .set_title = payload } }),
            7 => emit(handler, .{ .osc_dispatch = .{ .set_cwd = payload } }),
            8 => {
                var second: ?usize = null;
                for (payload, 0..) |byte, index| {
                    if (byte == ';') {
                        second = index;
                        break;
                    }
                }
                const params = payload[0 .. second orelse payload.len];
                const uri: []const u8 = if (second) |index| payload[index + 1 ..] else payload[payload.len..];
                emit(handler, .{ .osc_dispatch = .{ .hyperlink = .{ .id = hyperlinkId(params), .uri = uri } } });
            },
            9 => emit(handler, .{ .osc_dispatch = .{ .notify = .{ .title = "", .body = payload } } }),
            52 => {
                var second: ?usize = null;
                for (payload, 0..) |byte, index| {
                    if (byte == ';') {
                        second = index;
                        break;
                    }
                }
                const selection_text = payload[0 .. second orelse payload.len];
                const data: []const u8 = if (second) |index| payload[index + 1 ..] else payload[payload.len..];
                emit(handler, .{ .osc_dispatch = .{ .clipboard_set = .{
                    .selection = if (selection_text.len == 0) 0 else selection_text[0],
                    .base64_data = data,
                } } });
            },
            777 => emitNotify777(payload, handler),
            else => emit(handler, .{ .osc_dispatch = .{ .unknown = .{ .code = code, .payload = payload } } }),
        }
    }
};

fn parseOscCode(text: []const u8) u16 {
    if (text.len == 0) return 0;
    var value: u32 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return 0;
        value = @min(65535, value * 10 + @as(u32, byte - '0'));
    }
    return @intCast(value);
}

fn hyperlinkId(params: []const u8) []const u8 {
    var start: usize = 0;
    while (start <= params.len) {
        var end = start;
        while (end < params.len and params[end] != ':') : (end += 1) {}
        const part = params[start..end];
        if (std.mem.startsWith(u8, part, "id=")) return part[3..];
        if (end == params.len) break;
        start = end + 1;
    }
    return params[params.len..];
}

fn emitNotify777(payload: []const u8, handler: anytype) void {
    var pos: usize = 0;
    var more = true;
    const command = nextField(payload, &pos, &more);
    if (!std.mem.eql(u8, command, "notify")) {
        handler.onAction(.{ .osc_dispatch = .{ .unknown = .{ .code = 777, .payload = payload } } });
        return;
    }
    const title = if (more) nextField(payload, &pos, &more) else "";
    const body = if (more) nextField(payload, &pos, &more) else "";
    handler.onAction(.{ .osc_dispatch = .{ .notify = .{ .title = title, .body = body } } });
}

const std = @import("std");

fn nextField(raw: []const u8, position: *usize, more: *bool) []const u8 {
    if (position.* >= raw.len) {
        more.* = false;
        return raw[raw.len..];
    }
    const start = position.*;
    var end = start;
    while (end < raw.len and raw[end] != ';') : (end += 1) {}
    if (end < raw.len) {
        position.* = end + 1;
        more.* = true;
    } else {
        position.* = raw.len;
        more.* = false;
    }
    return raw[start..end];
}

/// Apply SGR parameters, supporting semicolon and colon extended color forms.
pub fn applySgr(style: *contracts.Style, raw_params: []const u8) void {
    var pos: usize = 0;
    var more = true;
    while (more) {
        const field = nextField(raw_params, &pos, &more);
        if (std.mem.indexOfScalar(u8, field, ':') != null) {
            applyColonSgr(style, field);
            continue;
        }
        const value = parseSgrNumber(field) orelse 0;
        switch (value) {
            0 => {
                const wide_lead = style.flags.wide_lead;
                const wide_trail = style.flags.wide_trail;
                style.* = .{};
                style.flags.wide_lead = wide_lead;
                style.flags.wide_trail = wide_trail;
            },
            1 => style.flags.bold = true,
            2 => style.flags.dim = true,
            3 => style.flags.italic = true,
            4 => style.flags.underline = .single,
            5, 6 => style.flags.blink = true,
            7 => style.flags.inverse = true,
            8 => style.flags.hidden = true,
            9 => style.flags.strikethrough = true,
            21 => style.flags.underline = .double,
            22 => {
                style.flags.bold = false;
                style.flags.dim = false;
            },
            23 => style.flags.italic = false,
            24 => style.flags.underline = .none,
            25 => style.flags.blink = false,
            27 => style.flags.inverse = false,
            28 => style.flags.hidden = false,
            29 => style.flags.strikethrough = false,
            30...37 => style.fg = .{ .indexed = @intCast(value - 30) },
            38 => applySemicolonColor(style, .fg, raw_params, &pos, &more),
            39 => style.fg = .default,
            40...47 => style.bg = .{ .indexed = @intCast(value - 40) },
            48 => applySemicolonColor(style, .bg, raw_params, &pos, &more),
            49 => style.bg = .default,
            53 => {},
            58 => applySemicolonColor(style, .underline_color, raw_params, &pos, &more),
            59 => style.underline_color = .default,
            90...97 => style.fg = .{ .indexed = @intCast(value - 90 + 8) },
            100...107 => style.bg = .{ .indexed = @intCast(value - 100 + 8) },
            else => {},
        }
    }
}

fn parseSgrNumber(field: []const u8) ?u32 {
    if (field.len == 0) return null;
    var value: u32 = 0;
    for (field) |byte| {
        if (byte < '0' or byte > '9') return null;
        value = @min(65535, value * 10 + @as(u32, byte - '0'));
    }
    return value;
}

fn clampColor(value: u32) u8 {
    return @intCast(@min(value, 255));
}

const ColorTarget = enum { fg, bg, underline_color };

fn assignColor(style: *contracts.Style, target: ColorTarget, color: contracts.Color) void {
    switch (target) {
        .fg => style.fg = color,
        .bg => style.bg = color,
        .underline_color => style.underline_color = color,
    }
}

fn applySemicolonColor(
    style: *contracts.Style,
    target: ColorTarget,
    raw: []const u8,
    position: *usize,
    more: *bool,
) void {
    if (!more.*) return;
    const mode_field = nextField(raw, position, more);
    const mode = parseSgrNumber(mode_field) orelse return;
    if (mode == 5) {
        if (!more.*) return;
        const index = parseSgrNumber(nextField(raw, position, more)) orelse return;
        assignColor(style, target, .{ .indexed = clampColor(index) });
    } else if (mode == 2) {
        if (!more.*) return;
        const r = parseSgrNumber(nextField(raw, position, more)) orelse return;
        if (!more.*) return;
        const g = parseSgrNumber(nextField(raw, position, more)) orelse return;
        if (!more.*) return;
        const b = parseSgrNumber(nextField(raw, position, more)) orelse return;
        assignColor(style, target, .{ .rgb = .{ .r = clampColor(r), .g = clampColor(g), .b = clampColor(b) } });
    }
}

fn applyColonSgr(style: *contracts.Style, field: []const u8) void {
    var pieces: [8]?u32 = [_]?u32{null} ** 8;
    var count: usize = 0;
    var start: usize = 0;
    while (start <= field.len and count < pieces.len) {
        var end = start;
        while (end < field.len and field[end] != ':') : (end += 1) {}
        pieces[count] = parseSgrNumber(field[start..end]);
        count += 1;
        if (end == field.len) break;
        start = end + 1;
    }
    const code = pieces[0] orelse return;
    if (code == 4) {
        const underline = pieces[1] orelse 0;
        style.flags.underline = switch (underline) {
            0 => .none,
            1 => .single,
            2 => .double,
            3 => .curly,
            4 => .dotted,
            5 => .dashed,
            else => style.flags.underline,
        };
        return;
    }
    if (code != 38 and code != 48 and code != 58) return;
    const target: ColorTarget = if (code == 38) .fg else if (code == 48) .bg else .underline_color;
    const mode = pieces[1] orelse return;
    if (mode == 5) {
        if (count < 3) return;
        const index = pieces[2] orelse return;
        assignColor(style, target, .{ .indexed = clampColor(index) });
    } else if (mode == 2) {
        const offset: usize = if (count >= 6) 3 else 2;
        if (count < offset + 3) return;
        const r = pieces[offset] orelse return;
        const g = pieces[offset + 1] orelse return;
        const b = pieces[offset + 2] orelse return;
        assignColor(style, target, .{ .rgb = .{ .r = clampColor(r), .g = clampColor(g), .b = clampColor(b) } });
    }
}

// -----------------------------------------------------------------------------
// Tests
// -----------------------------------------------------------------------------

const TestCollector = struct {
    codepoints: [128]u21 = undefined,
    print_count: usize = 0,
    executes: [64]u8 = undefined,
    execute_count: usize = 0,
    last_csi: ?contracts.CsiSequence = null,
    last_sgr: []const u8 = "",

    fn onAction(self: *@This(), action: contracts.VtAction) void {
        switch (action) {
            .print => |cp| {
                if (self.print_count < self.codepoints.len) self.codepoints[self.print_count] = cp;
                self.print_count += 1;
            },
            .execute => |byte| {
                if (self.execute_count < self.executes.len) self.executes[self.execute_count] = byte;
                self.execute_count += 1;
            },
            .csi_dispatch => |csi| self.last_csi = csi,
            .sgr_raw => |raw| self.last_sgr = raw,
            else => {},
        }
    }
};

test "printable ASCII and split UTF-8 decode one codepoint at a time" {
    var parser = Parser.init();
    var collector = TestCollector{};
    const text = "A😀界─Z";
    for (text) |byte| parser.feed(&.{byte}, &collector);
    try std.testing.expectEqual(@as(usize, 5), collector.print_count);
    try std.testing.expectEqual(@as(u21, 'A'), collector.codepoints[0]);
    try std.testing.expectEqual(@as(u21, 0x1f600), collector.codepoints[1]);
    try std.testing.expectEqual(@as(u21, 0x754c), collector.codepoints[2]);
    try std.testing.expectEqual(@as(u21, 0x2500), collector.codepoints[3]);
    try std.testing.expectEqual(@as(u21, 'Z'), collector.codepoints[4]);
}

test "malformed UTF-8, truncated escapes, CAN and SUB recover" {
    var parser = Parser.init();
    var collector = TestCollector{};
    parser.feed(&.{ 0xff, 0xc0, 0xe2, 'X' }, &collector);
    parser.feed("\x1b[12;\x18A\x1b[?2026;\x1aB", &collector);
    parser.feed("\x1b[", &collector); // deliberately incomplete at end of input
    try std.testing.expectEqual(@as(u21, 0xfffd), collector.codepoints[0]);
    try std.testing.expectEqual(@as(u21, 0xfffd), collector.codepoints[1]);
    try std.testing.expectEqual(@as(u21, 0xfffd), collector.codepoints[2]);
    try std.testing.expectEqual(@as(u21, 'X'), collector.codepoints[3]);
    try std.testing.expectEqual(@as(u21, 'A'), collector.codepoints[4]);
    try std.testing.expectEqual(@as(u21, 'B'), collector.codepoints[5]);
    try std.testing.expectEqual(@as(usize, 2), collector.execute_count);
    parser.reset();
    parser.feed("R", &collector);
    try std.testing.expectEqual(@as(u21, 'R'), collector.codepoints[6]);
}

test "DEC private modes and Kitty keyboard sequences dispatch" {
    var parser = Parser.init();
    var collector = TestCollector{};
    parser.feed("\x1b[?2026h\x1b[?2026l\x1b[?1049h\x1b[?2004h\x1b[?1006h\x1b[>1u\x1b[<u", &collector);
    try std.testing.expect(collector.last_csi != null);
    try std.testing.expectEqual(@as(u8, '<'), collector.last_csi.?.private_prefix);
    try std.testing.expectEqual(@as(u8, 'u'), collector.last_csi.?.final);

    // The first of the sequence stream is verified independently too.
    parser.reset();
    parser.feed("\x1b[?2026h", &collector);
    try std.testing.expectEqual(@as(u8, '?'), collector.last_csi.?.private_prefix);
    try std.testing.expectEqual(@as(u16, 2026), collector.last_csi.?.params[0]);
}

test "CSI SGR payload remains lossless and parameters clamp at u16" {
    var parser = Parser.init();
    var collector = TestCollector{};
    parser.feed("\x1b[1;38:2::34:227:164;4:3m", &collector);
    try std.testing.expectEqualStrings("1;38:2::34:227:164;4:3", collector.last_sgr);
    parser.feed("\x1b[999999;2A", &collector);
    try std.testing.expectEqual(@as(u16, 65535), collector.last_csi.?.params[0]);
}

test "SGR reset, attributes, ANSI colors, indexed and RGB forms" {
    var style = contracts.Style{};
    applySgr(&style, "1;2;3;9;4:3;31;48;5;208");
    try std.testing.expect(style.flags.bold and style.flags.dim and style.flags.italic and style.flags.strikethrough);
    try std.testing.expectEqual(contracts.UnderlineStyle.curly, style.flags.underline);
    try std.testing.expectEqual(contracts.Color{ .indexed = 1 }, style.fg);
    try std.testing.expectEqual(contracts.Color{ .indexed = 208 }, style.bg);
    // A following foreground RGB supersedes the earlier ANSI foreground.
    applySgr(&style, "38;2;34;227;164;58;2;255;92;114");
    try std.testing.expectEqual(contracts.Color{ .rgb = .{ .r = 34, .g = 227, .b = 164 } }, style.fg);
    try std.testing.expectEqual(contracts.Color{ .rgb = .{ .r = 255, .g = 92, .b = 114 } }, style.underline_color);
    applySgr(&style, "38:2::34:227:164");
    try std.testing.expectEqual(contracts.Color{ .rgb = .{ .r = 34, .g = 227, .b = 164 } }, style.fg);
    applySgr(&style, "38:2:34:227:164");
    try std.testing.expectEqual(contracts.Color{ .rgb = .{ .r = 34, .g = 227, .b = 164 } }, style.fg);
    applySgr(&style, "0");
    try std.testing.expectEqual(contracts.Style{}, style);
}

const OscExpect = struct {
    index: usize = 0,

    fn onAction(self: *@This(), action: contracts.VtAction) void {
        const osc = switch (action) {
            .osc_dispatch => |event| event,
            else => @panic("expected OSC event"),
        };
        switch (self.index) {
            0 => switch (osc) {
                .set_title => |value| if (!std.mem.eql(u8, value, "hello")) @panic("bad BEL title"),
                else => @panic("expected title"),
            },
            1 => switch (osc) {
                .set_title => |value| if (!std.mem.eql(u8, value, "world")) @panic("bad ST title"),
                else => @panic("expected title"),
            },
            2 => switch (osc) {
                .set_cwd => |value| if (!std.mem.eql(u8, value, "file:///tmp")) @panic("bad cwd"),
                else => @panic("expected cwd"),
            },
            3 => switch (osc) {
                .hyperlink => |value| {
                    if (!std.mem.eql(u8, value.id, "abc") or !std.mem.eql(u8, value.uri, "https://example.test")) @panic("bad hyperlink");
                },
                else => @panic("expected hyperlink"),
            },
            4 => switch (osc) {
                .notify => |value| if (value.title.len != 0 or !std.mem.eql(u8, value.body, "notice")) @panic("bad OSC 9 notify"),
                else => @panic("expected notification"),
            },
            5 => switch (osc) {
                .notify => |value| if (!std.mem.eql(u8, value.title, "Title") or !std.mem.eql(u8, value.body, "Body")) @panic("bad OSC 777 notify"),
                else => @panic("expected notification"),
            },
            6 => switch (osc) {
                .clipboard_set => |value| if (value.selection != 'c' or !std.mem.eql(u8, value.base64_data, "YWJj")) @panic("bad clipboard"),
                else => @panic("expected clipboard"),
            },
            else => @panic("too many OSC events"),
        }
        self.index += 1;
    }
};

test "OSC title, cwd, hyperlink, notification and clipboard events" {
    var parser = Parser.init();
    var expect = OscExpect{};
    parser.feed("\x1b]0;hello\x07\x1b]2;world\x1b\\\x1b]7;file:///tmp\x07\x1b]8;id=abc;https://example.test\x1b\\\x1b]9;notice\x07\x1b]777;notify;Title;Body\x07\x1b]52;c;YWJj\x07", &expect);
    try std.testing.expectEqual(@as(usize, 7), expect.index);
}

const StringRecovery = struct {
    printed_z: bool = false,
    fn onAction(self: *@This(), action: contracts.VtAction) void {
        if (action == .print and action.print == 'Z') self.printed_z = true;
    }
};

test "DCS and APC payloads are ignored through ST" {
    var parser = Parser.init();
    var recovery = StringRecovery{};
    parser.feed("\x1bPignored DCS\x1b\\\x1b_payload\x1b\\Z", &recovery);
    try std.testing.expect(recovery.printed_z);
}

test "deterministic random input never traps and CAN restores ground state" {
    var parser = Parser.init();
    var collector = TestCollector{};
    var random_bytes: [4096]u8 = undefined;
    var seed: u32 = 0x91e10da5;
    for (&random_bytes) |*byte| {
        seed = seed *% 1664525 +% 1013904223;
        byte.* = switch (seed & 15) {
            0 => 0x1b,
            1 => '[',
            2 => ']',
            3 => '?',
            4 => ';',
            5 => ':',
            6 => 0xff,
            else => @truncate(seed >> 8),
        };
    }
    parser.feed(&random_bytes, &collector);
    var recovery = StringRecovery{};
    parser.feed("\x18Z", &recovery);
    try std.testing.expect(collector.print_count > 0);
    try std.testing.expect(recovery.printed_z);
}
