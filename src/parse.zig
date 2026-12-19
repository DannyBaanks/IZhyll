//! Parse the entire input before dispatch (preflight validation).
//! Words are kept raw and expanded via `vars.expandWord` when their pipeline
//! runs, so assignments, cd, export and status changes have the right lifetime.
const std = @import("std");
const lex = @import("lex.zig");
const contracts = @import("contracts.zig");
const vars = @import("vars.zig");
const Allocator = std.mem.Allocator;

pub const max_stages = 32;

pub const Assignment = struct {
    name: []const u8,
    value_word: []const u8,
};

pub const Redirect = struct {
    kind: contracts.RedirectKind,
    target_word: ?[]const u8,
};

pub const Command = struct {
    assignments: []const Assignment,
    words: []const []const u8,
    redirects: []const Redirect,
};

pub const Pipeline = struct {
    when: lex.Kind,
    commands: []const Command,
};

pub fn validName(name: []const u8) bool {
    return vars.isValidName(name);
}

fn tokenToRedirectKind(kind: lex.Kind) ?contracts.RedirectKind {
    return switch (kind) {
        .redir_in => .in,
        .redir_out => .out_trunc,
        .redir_append => .out_append,
        .redir_err => .err_trunc,
        .redir_err_append => .err_append,
        .redir_err_to_out => .err_to_out,
        else => null,
    };
}

/// Preflight syntax validation for one raw word (without evaluating variables).
/// Catches unclosed quotes, dangling escapes, malformed `$...`, backticks, and
/// unquoted special characters before ANY command in the script executes.
fn validateWordSyntax(text: []const u8) !void {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        i += 1;
        if (quote == ch) {
            quote = 0;
        } else if (quote == 0 and (ch == '\'' or ch == '"')) {
            quote = ch;
        } else if (quote != '\'' and ch == '\\') {
            if (i == text.len) return error.DanglingEscape;
            if (quote == '"' and std.mem.indexOfScalar(u8, "\\\"$`\n", text[i]) == null) {
                continue;
            }
            i += 1;
        } else if (quote != '\'' and ch == '$') {
            if (i == text.len) return error.ExpectedParameter;
            const next_ch = text[i];
            switch (next_ch) {
                '?', '$', '#', '0'...'9' => {
                    i += 1;
                },
                '{' => {
                    i += 1;
                    if (i < text.len and text[i] == '#') i += 1;
                    const start = i;
                    while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
                    if (!vars.isValidName(text[start..i])) return error.ExpectedParameter;
                    if (i >= text.len) return error.ExpectedClosingBrace;
                    if (text[i] == '}') {
                        i += 1;
                        continue;
                    }
                    // Skip operator & nested braces up to matching `}`.
                    if (text[i] == ':') i += 1;
                    if (i >= text.len or std.mem.indexOfScalar(u8, "-+?%#", text[i]) == null) {
                        return error.ExpectedClosingBrace;
                    }
                    i += 1;
                    var depth: usize = 0;
                    while (i < text.len) : (i += 1) {
                        if (text[i] == '{') {
                            depth += 1;
                        } else if (text[i] == '}') {
                            if (depth == 0) break;
                            depth -= 1;
                        }
                    }
                    if (i >= text.len) return error.ExpectedClosingBrace;
                    i += 1;
                },
                else => {
                    const start = i;
                    while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
                    if (!vars.isValidName(text[start..i])) return error.ExpectedParameter;
                },
            }
        } else {
            if (quote != '\'' and ch == '`') return error.NoCommandSubstitution;
            if (quote == 0 and std.mem.indexOfScalar(u8, "()*?[", ch) != null) {
                return error.QuoteSpecialCharacter;
            }
        }
    }
    if (quote != 0) return error.UnclosedQuote;
}

pub fn parse(a: Allocator, input: []const u8) ![]const Pipeline {
    if (std.mem.indexOfScalar(u8, input, 0) != null) return error.EmbeddedNul;
    var lexer: lex.Lexer = .{ .input = input };
    var lines: std.ArrayList(Pipeline) = .empty;
    var commands: std.ArrayList(Command) = .empty;
    var assignments: std.ArrayList(Assignment) = .empty;
    var words: std.ArrayList([]const u8) = .empty;
    var redirects: std.ArrayList(Redirect) = .empty;
    var gate: lex.Kind = .newline;

    while (true) {
        while (lexer.pos < input.len and (input[lexer.pos] == ' ' or input[lexer.pos] == '\t')) {
            lexer.pos += 1;
        }
        if (lexer.pos < input.len and input[lexer.pos] == '#') {
            lexer.pos = std.mem.indexOfScalarPos(u8, input, lexer.pos, '\n') orelse input.len;
        }
        const token = try lexer.next();
        const kind = if (token) |t| t.kind else lex.Kind.newline;

        if (kind == .word) {
            const raw = input[token.?.start..token.?.end];
            if (words.items.len == 0) {
                if (vars.splitAssignment(raw)) |asgn| {
                    try validateWordSyntax(asgn.value);
                    try assignments.append(a, .{ .name = asgn.name, .value_word = asgn.value });
                    continue;
                }
            }
            try validateWordSyntax(raw);
            try words.append(a, raw);
            continue;
        }

        if (tokenToRedirectKind(kind)) |rkind| {
            if (rkind == .err_to_out) {
                try redirects.append(a, .{ .kind = rkind, .target_word = null });
                continue;
            }
            const next_tok = try lexer.next() orelse return error.ExpectedRedirectTarget;
            if (next_tok.kind != .word) return error.ExpectedRedirectTarget;
            const target_raw = input[next_tok.start..next_tok.end];
            try validateWordSyntax(target_raw);
            try redirects.append(a, .{ .kind = rkind, .target_word = target_raw });
            continue;
        }

        const has_cmd = words.items.len > 0 or assignments.items.len > 0 or redirects.items.len > 0;
        if (!has_cmd) {
            if (kind != .newline) return error.ExpectedCommand;
            if (token != null) continue;
            if (commands.items.len != 0 or gate == .and_and or gate == .pipe_pipe) {
                return error.ExpectedCommand;
            }
            break;
        }

        if (commands.items.len == max_stages) return error.PipelineTooLong;
        try commands.append(a, .{
            .assignments = assignments.items,
            .words = words.items,
            .redirects = redirects.items,
        });
        assignments = .empty;
        words = .empty;
        redirects = .empty;

        if (kind == .pipe) continue;
        try lines.append(a, .{ .when = gate, .commands = commands.items });
        commands = .empty;
        gate = kind;
        if (token == null) break;
    }
    return lines.items;
}

test "preflight rejects truncated, missing redirect target, or unsupported lists" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "echo ok |", "echo ok &&", "a; ;b", "a | | b" }) |s| {
        try std.testing.expectError(error.ExpectedCommand, parse(a, s));
    }
    for ([_][]const u8{ "echo >", "echo >> | cat", "cat <" }) |s| {
        try std.testing.expectError(error.ExpectedRedirectTarget, parse(a, s));
    }
    try std.testing.expectError(error.ExpectedParameter, parse(a, "echo ok; echo $(id)"));
    try std.testing.expectError(error.QuoteSpecialCharacter, parse(a, "echo ok; echo *"));
    try std.testing.expectError(error.UnsupportedOperator, parse(a, "echo ok; echo a & b"));
}

test "parses assignments, redirections, pipelines, and comments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try parse(a, "X='ISyCo Git'; FOO=1 echo \"$X\" > out.txt 2>&1 | wc # note\ncd");
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    // Line 0: standalone assignment
    try std.testing.expectEqual(@as(usize, 1), lines[0].commands[0].assignments.len);
    try std.testing.expectEqual(@as(usize, 0), lines[0].commands[0].words.len);
    try std.testing.expectEqualStrings("X", lines[0].commands[0].assignments[0].name);
    // Line 1: FOO=1 echo "$X" > out.txt 2>&1 | wc
    const cmd1 = lines[1].commands[0];
    try std.testing.expectEqual(@as(usize, 1), cmd1.assignments.len);
    try std.testing.expectEqual(@as(usize, 2), cmd1.words.len);
    try std.testing.expectEqual(@as(usize, 2), cmd1.redirects.len);
    try std.testing.expectEqual(contracts.RedirectKind.out_trunc, cmd1.redirects[0].kind);
    try std.testing.expectEqualStrings("out.txt", cmd1.redirects[0].target_word.?);
    try std.testing.expectEqual(contracts.RedirectKind.err_to_out, cmd1.redirects[1].kind);
    try std.testing.expect(cmd1.redirects[1].target_word == null);
}
