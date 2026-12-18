const shell = @import("shell.zig");
const std = @import("std");
const contracts = @import("contracts.zig");
const lex = @import("lex.zig");
const typed = @import("preview.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2 or (!std.mem.eql(u8, args[1], "--lex") and !std.mem.eql(u8, args[1], "--preview-argv"))) {
        std.process.exit(shell.start(arena, args[1..]));
    }
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    inspect(args[1..], arena, &out.interface) catch |err| {
        std.debug.print("izhyll: {s}\nusage: izhyll --lex TEXT | --preview-argv COMMAND [ARG ...]\n", .{@errorName(err)});
        std.process.exit(2);
    };
    try out.interface.writeByte('\n');
    try out.interface.flush();
}

fn inspect(args: []const [:0]const u8, arena: std.mem.Allocator, out: *std.Io.Writer) !void {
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
    return error.UnsupportedMode;
}

test {
    _ = shell;
    _ = contracts;
    _ = lex;
    _ = typed;
}
