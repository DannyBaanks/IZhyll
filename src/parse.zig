//! Parse the entire input before dispatch. Resolve variables only when their
//! pipeline runs, so cd, export and status changes have the right lifetime.
const std = @import("std");
const lex = @import("lex.zig");
const host = @import("linux.zig");
const Allocator = std.mem.Allocator;
const Piece = union(enum) { bytes: []const u8, parameter: [:0]const u8, status };
const Word = []const Piece;
pub const Command = []const Word;
pub const Pipeline = struct { when: lex.Kind, commands: []const Command };
pub const max_stages = 32;

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |ch| if (!isNameByte(ch)) return false;
    return true;
}

fn isNameByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn parseWord(a: Allocator, text: []const u8) !Word {
    var parts: std.ArrayList(Piece) = .empty;
    var quote: u8 = 0;
    var i: usize = 0;
    if (text[0] == '~' and (text.len == 1 or text[1] == '/')) {
        try parts.append(a, .{ .parameter = "HOME" });
        i = 1;
    }
    while (i < text.len) {
        const ch = text[i];
        i += 1;
        if (quote == ch) {
            quote = 0;
        } else if (quote == 0 and (ch == '\'' or ch == '"')) {
            quote = ch;
        } else if (quote != '\'' and ch == '\\') {
            if (i == text.len) return error.DanglingEscape;
            if (quote == '"' and std.mem.indexOfScalar(u8, "\\\"$\x60\n", text[i]) == null) {
                try parts.append(a, .{ .bytes = "\\" });
            } else {
                if (text[i] != '\n') try parts.append(a, .{ .bytes = text[i..][0..1] });
                i += 1;
            }
        } else if (quote != '\'' and ch == '$') {
            if (i == text.len) return error.ExpectedParameter;
            if (text[i] == '?') {
                try parts.append(a, .status);
                i += 1;
                continue;
            }
            const braced = text[i] == '{';
            if (braced) i += 1;
            const start = i;
            while (i < text.len and isNameByte(text[i])) i += 1;
            if (!validName(text[start..i])) return error.ExpectedParameter;
            try parts.append(a, .{ .parameter = try a.dupeZ(u8, text[start..i]) });
            if (braced) {
                if (i == text.len or text[i] != '}') return error.ExpectedClosingBrace;
                i += 1;
            }
        } else {
            if (quote != '\'' and ch == 96) return error.NoCommandSubstitution;
            if (quote == 0 and std.mem.indexOfScalar(u8, "()*?[", ch) != null) return error.QuoteSpecialCharacter;
            const start = i - 1;
            while (i < text.len and text[i] != quote and
                (quote == '\'' or std.mem.indexOfScalar(u8, "'\"\\$\x60()*?[", text[i]) == null)) i += 1;
            try parts.append(a, .{ .bytes = text[start..i] });
        }
    }
    if (quote != 0) return error.UnclosedQuote;
    return parts.items;
}

pub fn expand(a: Allocator, word: Word, status: u8) ![:0]const u8 {
    var bytes: std.ArrayList(u8) = .empty;
    for (word) |part| {
        const value = switch (part) {
            .bytes => |b| b,
            .parameter => |name| host.env(name.ptr) orelse return error.UnsetParameter,
            .status => try std.fmt.allocPrint(a, "{d}", .{status}),
        };
        if (value.len > 131071 - bytes.items.len) return error.ArgumentTooLong;
        try bytes.appendSlice(a, value);
    }
    return bytes.toOwnedSliceSentinel(a, 0);
}

pub fn parse(a: Allocator, input: []const u8) ![]const Pipeline {
    if (std.mem.indexOfScalar(u8, input, 0) != null) return error.EmbeddedNul;
    var lexer: lex.Lexer = .{ .input = input };
    var lines: std.ArrayList(Pipeline) = .empty;
    var commands: std.ArrayList(Command) = .empty;
    var words: std.ArrayList(Word) = .empty;
    var gate: lex.Kind = .newline;
    while (true) {
        while (lexer.pos < input.len and (input[lexer.pos] == ' ' or input[lexer.pos] == '\t')) lexer.pos += 1;
        if (lexer.pos < input.len and input[lexer.pos] == '#')
            lexer.pos = std.mem.indexOfScalarPos(u8, input, lexer.pos, '\n') orelse input.len;
        const token = try lexer.next();
        const kind = if (token) |t| t.kind else lex.Kind.newline;
        if (kind == .word) {
            try words.append(a, try parseWord(a, input[token.?.start..token.?.end]));
            continue;
        }
        if (words.items.len == 0) {
            if (kind != .newline) return error.ExpectedCommand;
            if (token != null) continue;
            if (commands.items.len != 0 or gate == .and_and or gate == .pipe_pipe) return error.ExpectedCommand;
            break;
        }
        if (commands.items.len == max_stages) return error.PipelineTooLong;
        try commands.append(a, words.items);
        words = .empty;
        if (kind == .pipe) continue;
        try lines.append(a, .{ .when = gate, .commands = commands.items });
        commands = .empty;
        gate = kind;
        if (token == null) break;
    }
    return lines.items;
}

test "preflight rejects truncated or unsupported lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "echo ok |", "echo ok &&", "a; ;b", "a | | b" }) |s|
        try std.testing.expectError(error.ExpectedCommand, parse(a, s));
    try std.testing.expectError(error.ExpectedParameter, parse(a, "echo ok; echo $(id)"));
    try std.testing.expectError(error.UnsupportedOperator, parse(a, "echo ok; echo bad > x"));
}

test "quotes preserve boundaries, dollar and empty arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try parse(a, "echo 'ISyCo Git' '$H' \"\" x\\ y\"$?\" | wc && pwd # test\ncd");
    try std.testing.expectEqual(3, lines.len);
    try std.testing.expectEqual(2, lines[0].commands.len);
    try std.testing.expectEqual(lex.Kind.and_and, lines[1].when);
    const words = lines[0].commands[0];
    try std.testing.expectEqual(5, words.len);
    for (words, [_][]const u8{ "echo", "ISyCo Git", "$H", "", "x y42" }) |word, want|
        try std.testing.expectEqualStrings(want, try expand(a, word, 42));
}
