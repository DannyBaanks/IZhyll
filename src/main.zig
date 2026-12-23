const shell = @import("shell.zig");
const std = @import("std");
const contracts = @import("contracts.zig");
const lex = @import("lex.zig");
const typed = @import("preview.zig");
const receipt = @import("receipt.zig");
const emulator = @import("term/emulator.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2 or
        (!std.mem.eql(u8, args[1], "--lex") and
            !std.mem.eql(u8, args[1], "--preview-argv") and
            !std.mem.eql(u8, args[1], "--verify-receipts") and
            !std.mem.eql(u8, args[1], "--vt-dump")))
    {
        std.process.exit(shell.start(arena, args[1..]));
    }
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    inspect(init.io, args[1..], arena, &out.interface) catch |err| {
        std.debug.print(
            "izhyll: {s}\nusage: izhyll --lex TEXT | --preview-argv COMMAND [ARG ...] | --verify-receipts PATH | --vt-dump COLS ROWS\n",
            .{@errorName(err)},
        );
        std.process.exit(2);
    };
    try out.interface.writeByte('\n');
    try out.interface.flush();
}

fn inspect(io: std.Io, args: []const [:0]const u8, arena: std.mem.Allocator, out: *std.Io.Writer) !void {
    if (args.len == 0) return error.MissingMode;
    if (std.mem.eql(u8, args[0], "--lex")) {
        if (args.len != 2) return error.ExpectedOneInput;
        var lexer: lex.Lexer = .{ .input = args[1] };
        var tokens: std.ArrayList(lex.Token) = .empty;
        while (try lexer.next()) |token| try tokens.append(arena, token);
        return std.json.Stringify.value(tokens.items, .{}, out);
    }
    if (std.mem.eql(u8, args[0], "--preview-argv")) {
        const argv = try arena.alloc([]const u8, args.len - 1);
        for (args[1..], argv) |arg, *slot| {
            // The diagnostic JSON surface cannot represent arbitrary binary argv.
            if (!std.unicode.utf8ValidateSlice(arg)) return error.NonUtf8Argument;
            slot.* = arg;
        }
        const storage = try arena.alloc(contracts.Field, argv.len);
        const plan = try typed.preview(argv, storage);
        return std.json.Stringify.value(plan, .{}, out);
    }
    if (std.mem.eql(u8, args[0], "--verify-receipts")) {
        if (args.len != 2) return error.ExpectedOneInput;
        const data = try std.Io.Dir.cwd().readFileAlloc(io, args[1], arena, .limited(16 * 1024 * 1024));
        const res = try receipt.verifyJournal(arena, data);
        const Report = struct { count: u64, head_hash: []const u8 };
        return std.json.Stringify.value(Report{
            .count = res.count,
            .head_hash = &res.head_hash,
        }, .{}, out);
    }
    if (std.mem.eql(u8, args[0], "--vt-dump")) {
        if (args.len != 3) return error.ExpectedColsAndRows;
        const cols = try std.fmt.parseInt(u16, args[1], 10);
        const rows = try std.fmt.parseInt(u16, args[2], 10);
        if (cols == 0 or rows == 0 or cols > 512 or rows > 256) return error.InvalidDimensions;
        var input_buf: std.ArrayList(u8) = .empty;
        var chunk: [4096]u8 = undefined;
        while (true) {
            const rc = std.os.linux.read(0, &chunk, chunk.len);
            const e = std.os.linux.errno(rc);
            if (e == .INTR) continue;
            if (e != .SUCCESS or rc == 0) break;
            if (input_buf.items.len + rc > 4 * 1024 * 1024) return error.InputTooLong;
            try input_buf.appendSlice(arena, chunk[0..rc]);
        }
        var emu = try emulator.Emulator.init(arena, cols, rows, 1000);
        defer emu.deinit();
        emu.feed(input_buf.items);
        const viewport = try emu.dumpViewportUtf8(arena);
        const replies = try emu.drainReplies(arena);
        const Report = struct {
            cols: u16,
            rows: u16,
            title: []const u8,
            cwd_uri: []const u8,
            alt_screen: bool,
            sync_output: bool,
            bracketed_paste: bool,
            mouse_sgr: bool,
            kitty_kbd_flags: u8,
            cursor_row: u16,
            cursor_col: u16,
            cursor_visible: bool,
            replies: []const u8,
            viewport: []const u8,
        };
        return std.json.Stringify.value(Report{
            .cols = emu.grid.cols,
            .rows = emu.grid.rows,
            .title = emu.title,
            .cwd_uri = emu.cwd_uri,
            .alt_screen = emu.modes.alt_screen,
            .sync_output = emu.modes.sync_output,
            .bracketed_paste = emu.modes.bracketed_paste,
            .mouse_sgr = emu.modes.mouse_sgr,
            .kitty_kbd_flags = emu.modes.kitty_kbd_flags,
            .cursor_row = emu.grid.cursor.row,
            .cursor_col = emu.grid.cursor.col,
            .cursor_visible = emu.grid.cursor.visible,
            .replies = replies,
            .viewport = viewport,
        }, .{}, out);
    }
    return error.UnsupportedMode;
}

test {
    _ = shell;
    _ = contracts;
    _ = lex;
    _ = typed;
    _ = @import("agent.zig");
    _ = @import("jobs.zig");
    _ = @import("heredoc.zig");
    _ = @import("trash.zig");
    _ = @import("dataflow.zig");
    _ = @import("profile.zig");
    _ = @import("builtins_ext.zig");
    _ = @import("test_ext.zig");
    _ = @import("completion.zig");
    _ = @import("term/contracts.zig");
    _ = @import("term/unicode.zig");
    _ = @import("term/vt_parser.zig");
    _ = @import("term/grid.zig");
    _ = @import("term/keyboard.zig");
    _ = @import("term/emulator.zig");
    _ = @import("term/pty.zig");
    _ = @import("term/mux.zig");
    _ = @import("term/agent_watcher.zig");
    _ = @import("term/git_head.zig");
    _ = @import("term/session.zig");
    _ = @import("term/proc_tree.zig");
    _ = @import("ui/types.zig");
    _ = @import("ui/gl_renderer.zig");
    _ = @import("ui/config.zig");
    _ = @import("ui/chrome.zig");
    _ = @import("ui/sidebar.zig");
    _ = @import("ui/strings.zig");
    _ = @import("ui/icons.zig");
    _ = @import("ui/folder_dialog.zig");
    _ = @import("capture.zig");
    _ = @import("ui/dash.zig");
    _ = @import("ui/palette.zig");
    _ = @import("ui/agent_hud.zig");
}
