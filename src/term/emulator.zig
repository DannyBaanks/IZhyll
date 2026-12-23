//! Headless 1:1 VT500/xterm/DEC-2026/Kitty-keyboard terminal emulator wiring
//! `vt_parser.zig`, `grid.zig`, `unicode.zig`, and `keyboard.zig` together.
//!
//! Pure Zig 0.16 — zero GUI dependencies, runnable in CI and by differential oracles.

const std = @import("std");
const contracts = @import("contracts.zig");
const vt_parser = @import("vt_parser.zig");
const grid_mod = @import("grid.zig");
const unicode = @import("unicode.zig");
const keyboard = @import("keyboard.zig");

pub const Notification = struct {
    title: []u8,
    body: []u8,
};

pub const Emulator = struct {
    allocator: std.mem.Allocator,
    parser: vt_parser.Parser,
    grid: grid_mod.Grid,
    modes: contracts.TerminalModes = .{},
    title: []u8,
    cwd_uri: []u8,
    last_notification: ?Notification = null,
    last_clipboard_b64: ?[]u8 = null,
    kitty_kbd_stack: [8]u8 = [_]u8{0} ** 8,
    kitty_kbd_depth: u8 = 0,
    sync_updates_pending: bool = false,
    reply_buf: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, cols: u16, rows: u16, max_scrollback: u32) !Emulator {
        var grid = try grid_mod.Grid.init(allocator, cols, rows, max_scrollback);
        errdefer grid.deinit();
        const title = try allocator.dupe(u8, "IZhyll");
        errdefer allocator.free(title);
        const cwd_uri = try allocator.dupe(u8, "");
        return .{
            .allocator = allocator,
            .parser = vt_parser.Parser.init(),
            .grid = grid,
            .title = title,
            .cwd_uri = cwd_uri,
        };
    }

    pub fn deinit(self: *Emulator) void {
        self.grid.deinit();
        self.allocator.free(self.title);
        self.allocator.free(self.cwd_uri);
        if (self.last_notification) |n| {
            self.allocator.free(n.title);
            self.allocator.free(n.body);
        }
        if (self.last_clipboard_b64) |c| self.allocator.free(c);
        self.reply_buf.deinit(self.allocator);
    }

    pub fn feed(self: *Emulator, bytes: []const u8) void {
        self.parser.feed(bytes, self);
    }

    pub fn resize(self: *Emulator, cols: u16, rows: u16) !void {
        try self.grid.resize(cols, rows);
    }

    pub fn drainReplies(self: *Emulator, allocator: std.mem.Allocator) ![]u8 {
        const out = try allocator.dupe(u8, self.reply_buf.items);
        self.reply_buf.clearRetainingCapacity();
        return out;
    }

    pub fn encodeKey(self: *const Emulator, ev: contracts.KeyEvent, buf: []u8) keyboard.EncodeError![]const u8 {
        return keyboard.encodeKey(ev, self.modes, buf);
    }

    pub fn encodeMouse(self: *const Emulator, ev: contracts.MouseEvent, buf: []u8) keyboard.EncodeError![]const u8 {
        return keyboard.encodeMouse(ev, self.modes, buf);
    }

    pub fn encodePaste(self: *const Emulator, allocator: std.mem.Allocator, text: []const u8) keyboard.EncodeError![]u8 {
        return keyboard.encodePaste(allocator, text, self.modes);
    }

    pub fn dumpViewportUtf8(self: *const Emulator, allocator: std.mem.Allocator) ![]u8 {
        return self.grid.dumpViewportUtf8(allocator);
    }

    /// Callback invoked by `vt_parser.Parser.feed`.
    pub fn onAction(self: *Emulator, action: contracts.VtAction) void {
        switch (action) {
            .print => |cp| {
                const joined = self.grid.joinPrevious(cp, self.modes.auto_wrap) catch false;
                const w = unicode.charWidth(cp);
                if (!joined and w > 0) {
                    self.grid.putChar(cp, w, self.modes.auto_wrap) catch {};
                }
            },
            .execute => |b| self.handleControl(b),
            .esc_dispatch => |esc| self.handleEsc(esc.intermediate, esc.final),
            .sgr_raw => |raw| vt_parser.applySgr(&self.grid.style, raw),
            .csi_dispatch => |csi| self.handleCsi(csi),
            .osc_dispatch => |osc| self.handleOsc(osc),
        }
        if (self.modes.sync_output) {
            self.sync_updates_pending = true;
        }
    }

    fn handleControl(self: *Emulator, b: u8) void {
        switch (b) {
            0x08 => self.grid.backspace(),
            0x09 => self.grid.tab(),
            0x0A, 0x0B, 0x0C => self.grid.lineFeed() catch {},
            0x0D => self.grid.carriageReturn(),
            else => {},
        }
    }

    fn handleEsc(self: *Emulator, intermediate: u8, final: u8) void {
        if (intermediate != 0) return;
        switch (final) {
            '7' => self.grid.saveCursor(),
            '8' => self.grid.restoreCursor(),
            'D' => self.grid.lineFeed() catch {},
            'E' => {
                self.grid.carriageReturn();
                self.grid.lineFeed() catch {};
            },
            'M' => self.grid.reverseIndex(),
            'c' => {
                // RIS — full terminal reset
                self.grid.leaveAltScreen();
                self.grid.style = .{};
                self.grid.eraseInDisplay(2);
                self.grid.setCursor(0, 0);
                self.modes = .{};
                self.kitty_kbd_depth = 0;
            },
            else => {},
        }
    }

    fn paramOr(csi: contracts.CsiSequence, idx: usize, default: u16) u16 {
        if (idx >= csi.param_count) return default;
        const v = csi.params[idx];
        return if (v == 0) default else v;
    }

    fn handleCsi(self: *Emulator, csi: contracts.CsiSequence) void {
        if (csi.private_prefix == '?') {
            self.handleDecPrivate(csi);
            return;
        }
        if (csi.private_prefix == '>') {
            // Kitty keyboard protocol push: `CSI > flags u`
            if (csi.final == 'u') {
                const flags: u8 = @intCast(@min(if (csi.param_count > 0) csi.params[0] else 0, 255));
                if (self.kitty_kbd_depth < self.kitty_kbd_stack.len) {
                    self.kitty_kbd_stack[self.kitty_kbd_depth] = self.modes.kitty_kbd_flags;
                    self.kitty_kbd_depth += 1;
                }
                self.modes.kitty_kbd_flags = flags;
            }
            return;
        }
        if (csi.private_prefix == '<') {
            // Kitty keyboard protocol pop: `CSI < count u`
            if (csi.final == 'u') {
                const pop_n = paramOr(csi, 0, 1);
                var k: u16 = 0;
                while (k < pop_n and self.kitty_kbd_depth > 0) : (k += 1) {
                    self.kitty_kbd_depth -= 1;
                    self.modes.kitty_kbd_flags = self.kitty_kbd_stack[self.kitty_kbd_depth];
                }
            }
            return;
        }
        if (csi.intermediate == ' ' and csi.final == 'q') {
            const p = if (csi.param_count > 0) csi.params[0] else 0;
            self.grid.cursor.style = switch (p) {
                0, 1 => .block_blink,
                2 => .block_steady,
                3 => .underline_blink,
                4 => .underline_steady,
                5 => .bar_blink,
                6 => .bar_steady,
                else => self.grid.cursor.style,
            };
            return;
        }
        if (csi.private_prefix != 0 or csi.intermediate != 0) return;

        switch (csi.final) {
            'A' => self.grid.moveCursorRel(-@as(i32, paramOr(csi, 0, 1)), 0),
            'B' => self.grid.moveCursorRel(@as(i32, paramOr(csi, 0, 1)), 0),
            'C' => self.grid.moveCursorRel(0, @as(i32, paramOr(csi, 0, 1))),
            'D' => self.grid.moveCursorRel(0, -@as(i32, paramOr(csi, 0, 1))),
            'E' => {
                self.grid.moveCursorRel(@as(i32, paramOr(csi, 0, 1)), 0);
                self.grid.carriageReturn();
            },
            'F' => {
                self.grid.moveCursorRel(-@as(i32, paramOr(csi, 0, 1)), 0);
                self.grid.carriageReturn();
            },
            'G' => self.grid.setCursor(self.grid.cursor.row, paramOr(csi, 0, 1) - 1),
            'd' => self.grid.setCursor(paramOr(csi, 0, 1) - 1, self.grid.cursor.col),
            'H', 'f' => self.grid.setCursor(paramOr(csi, 0, 1) - 1, paramOr(csi, 1, 1) - 1),
            'J' => self.grid.eraseInDisplay(if (csi.param_count > 0) csi.params[0] else 0),
            'K' => self.grid.eraseInLine(if (csi.param_count > 0) csi.params[0] else 0),
            'L' => self.grid.insertLines(paramOr(csi, 0, 1)),
            'M' => self.grid.deleteLines(paramOr(csi, 0, 1)),
            '@' => self.grid.insertChars(paramOr(csi, 0, 1)),
            'P' => self.grid.deleteChars(paramOr(csi, 0, 1)),
            'S' => self.grid.scrollUp(paramOr(csi, 0, 1)) catch {},
            'T' => self.grid.scrollDown(paramOr(csi, 0, 1)),
            'r' => {
                const top = paramOr(csi, 0, 1);
                const bottom = paramOr(csi, 1, self.grid.rows);
                self.grid.setScrollRegion(top, bottom);
            },
            's' => self.grid.saveCursor(),
            'u' => self.grid.restoreCursor(),
            'n' => {
                // DSR: CSI 6 n -> report cursor position (1-based)
                if (csi.param_count > 0 and csi.params[0] == 6) {
                    var buf: [32]u8 = undefined;
                    const rep = std.fmt.bufPrint(&buf, "\x1b[{d};{d}R", .{
                        self.grid.cursor.row + 1,
                        self.grid.cursor.col + 1,
                    }) catch return;
                    self.reply_buf.appendSlice(self.allocator, rep) catch {};
                }
            },
            'c' => {
                // Primary Device Attributes (VT220 + ANSI color)
                self.reply_buf.appendSlice(self.allocator, "\x1b[?62;22c") catch {};
            },
            else => {},
        }
    }

    fn handleDecPrivate(self: *Emulator, csi: contracts.CsiSequence) void {
        if (csi.final == 'u' and csi.param_count == 0) {
            // Kitty keyboard query `CSI ? u` -> report current flags
            var buf: [24]u8 = undefined;
            const rep = std.fmt.bufPrint(&buf, "\x1b[?{d}u", .{self.modes.kitty_kbd_flags}) catch return;
            self.reply_buf.appendSlice(self.allocator, rep) catch {};
            return;
        }
        if (csi.final != 'h' and csi.final != 'l') return;
        const set = csi.final == 'h';
        var i: usize = 0;
        while (i < csi.param_count) : (i += 1) {
            switch (csi.params[i]) {
                1 => self.modes.app_cursor_keys = set,
                7 => self.modes.auto_wrap = set,
                25 => {
                    self.modes.cursor_visible = set;
                    self.grid.cursor.visible = set;
                },
                9 => self.modes.mouse_tracking = if (set) .x10 else .none,
                1000 => self.modes.mouse_tracking = if (set) .normal else .none,
                1002 => self.modes.mouse_tracking = if (set) .button else .none,
                1003 => self.modes.mouse_tracking = if (set) .any else .none,
                1004 => self.modes.focus_events = set,
                1006 => self.modes.mouse_sgr = set,
                1049 => {
                    self.modes.alt_screen = set;
                    if (set) {
                        self.grid.enterAltScreen() catch {};
                    } else {
                        self.grid.leaveAltScreen();
                    }
                },
                2004 => self.modes.bracketed_paste = set,
                2026 => {
                    self.modes.sync_output = set;
                    if (!set) self.sync_updates_pending = false;
                },
                else => {},
            }
        }
    }

    fn handleOsc(self: *Emulator, osc: contracts.OscEvent) void {
        switch (osc) {
            .set_title => |t| {
                const dup = self.allocator.dupe(u8, t) catch return;
                self.allocator.free(self.title);
                self.title = dup;
            },
            .set_cwd => |u| {
                const dup = self.allocator.dupe(u8, u) catch return;
                self.allocator.free(self.cwd_uri);
                self.cwd_uri = dup;
            },
            .notify => |n| {
                const nt = self.allocator.dupe(u8, n.title) catch return;
                const nb = self.allocator.dupe(u8, n.body) catch {
                    self.allocator.free(nt);
                    return;
                };
                if (self.last_notification) |old| {
                    self.allocator.free(old.title);
                    self.allocator.free(old.body);
                }
                self.last_notification = .{ .title = nt, .body = nb };
            },
            .clipboard_set => |cb| {
                if (std.mem.eql(u8, cb.base64_data, "?")) return;
                const dup = self.allocator.dupe(u8, cb.base64_data) catch return;
                if (self.last_clipboard_b64) |old| self.allocator.free(old);
                self.last_clipboard_b64 = dup;
            },
            .hyperlink, .unknown => {},
        }
    }
};

// ---------------------------------------------------------------------------
// Integration Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "end-to-end TUI frame: DEC 2026 sync, truecolor, alt-screen, box-drawing, Kitty kbd" {
    var emu = try Emulator.init(testing.allocator, 30, 5, 100);
    defer emu.deinit();

    // Primary output before entering TUI.
    emu.feed("shell$ codex\r\n");

    // Enter alt screen + synchronized output + Kitty keyboard + draw box with truecolor.
    emu.feed(
        "\x1b[?1049h\x1b[?2026h\x1b[>1u\x1b]2;Codex · IZhyll\x07" ++
            "\x1b[1;1H\x1b[38;2;34;227;164m╭────────────╮\x1b[0m" ++
            "\x1b[2;1H│ ● Codex 🚀 │" ++
            "\x1b[3;1H╰────────────╯" ++
            "\x1b[?2026l",
    );

    try testing.expect(emu.modes.alt_screen);
    try testing.expect(!emu.modes.sync_output);
    try testing.expectEqual(@as(u8, 1), emu.modes.kitty_kbd_flags);
    try testing.expectEqualStrings("Codex · IZhyll", emu.title);
    try testing.expectEqual(
        contracts.Color{ .rgb = .{ .r = 34, .g = 227, .b = 164 } },
        emu.grid.cellAt(0, 0).style.fg,
    );

    // Shift+Enter in Kitty keyboard mode encodes as CSI 13;2u.
    var kbuf: [32]u8 = undefined;
    const shift_enter = try emu.encodeKey(.{ .key = .enter, .mods = .{ .shift = true } }, &kbuf);
    try testing.expectEqualStrings("\x1b[13;2u", shift_enter);

    const tui_dump = try emu.dumpViewportUtf8(testing.allocator);
    defer testing.allocator.free(tui_dump);
    try testing.expect(std.mem.indexOf(u8, tui_dump, "╭────────────╮") != null);
    try testing.expect(std.mem.indexOf(u8, tui_dump, "│ ● Codex 🚀 │") != null);

    // Query DSR cursor position & Kitty flags.
    emu.feed("\x1b[6n\x1b[?u");
    const replies = try emu.drainReplies(testing.allocator);
    defer testing.allocator.free(replies);
    try testing.expectEqualStrings("\x1b[3;15R\x1b[?1u", replies);

    // Leave alt screen & pop Kitty flags -> primary restored cleanly.
    emu.feed("\x1b[<u\x1b[?1049l");
    try testing.expect(!emu.modes.alt_screen);
    try testing.expectEqual(@as(u8, 0), emu.modes.kitty_kbd_flags);
    const prim_dump = try emu.dumpViewportUtf8(testing.allocator);
    defer testing.allocator.free(prim_dump);
    try testing.expect(std.mem.startsWith(u8, prim_dump, "shell$ codex"));
}
