//! Zero-allocation lexer for IZhyll shell syntax.
//!
//! Recognises:
//!   * words made of unquoted bytes, `\`-escaped bytes, `'...'` and `"..."`,
//!     including adjacent segments such as `a"b"'c'` forming one word;
//!   * operators: newline, `|`, `||`, `&&`, `;`;
//!   * redirections: `<`, `>`, `>>`, `2>`, `2>>`, `2>&1`;
//!   * horizontal whitespace (space, tab) as a separator that yields no token.
//!
//! Words are returned verbatim: quotes, backslashes and `$` are kept exactly as
//! written and are never expanded, removed or interpreted.
//!
//! Unsupported operators (solitary `&`, `<<<`, `>&2`, etc.), embedded NUL bytes,
//! dangling escapes, and unclosed quotes are explicitly rejected rather than guessed.

const std = @import("std");

pub const Kind = enum {
    /// A word, returned with its original quoting and escapes intact.
    word,
    /// `|`
    pipe,
    /// `||`
    pipe_pipe,
    /// `&&`
    and_and,
    /// `&` (background job terminator)
    amp,
    /// `;`
    semicolon,
    /// `;;`
    double_semicolon,
    /// `(`
    lparen,
    /// `)`
    rparen,
    /// `\n`
    newline,
    /// `<`
    redir_in,
    /// `<<`
    redir_heredoc,
    /// `<<-`
    redir_heredoc_strip,
    /// `<<<`
    redir_herestring,
    /// `>`
    redir_out,
    /// `>>`
    redir_append,
    /// `2>`
    redir_err,
    /// `2>>`
    redir_err_append,
    /// `2>&1`
    redir_err_to_out,
};

/// A token as a half-open byte range `[start, end)` into `Lexer.input`.
pub const Token = struct {
    kind: Kind,
    start: usize,
    end: usize,
};

/// Rejections. Each one is a refusal to guess, not a recovery.
pub const Error = error{
    EmbeddedNul,
    DanglingEscape,
    UnclosedQuote,
    UnclosedExpansion,
    UnsupportedOperator,
};

pub const Lexer = struct {
    input: []const u8,
    pos: usize = 0,

    pub fn next(self: *Lexer) Error!?Token {
        self.skipSeparators();
        if (self.pos >= self.input.len) return null;

        const start = self.pos;
        switch (self.input[self.pos]) {
            '|' => {
                if (self.peek(1) == '|') {
                    self.pos += 2;
                    return Token{ .kind = .pipe_pipe, .start = start, .end = self.pos };
                }
                self.pos += 1;
                return Token{ .kind = .pipe, .start = start, .end = self.pos };
            },
            '&' => {
                if (self.peek(1) == '&') {
                    self.pos += 2;
                    return Token{ .kind = .and_and, .start = start, .end = self.pos };
                }
                if (self.peek(1) == '>') return Error.UnsupportedOperator;
                self.pos += 1;
                return Token{ .kind = .amp, .start = start, .end = self.pos };
            },
            '\n' => {
                self.pos += 1;
                return Token{ .kind = .newline, .start = start, .end = self.pos };
            },
            ';' => {
                if (self.peek(1) == ';') {
                    self.pos += 2;
                    return Token{ .kind = .double_semicolon, .start = start, .end = self.pos };
                }
                self.pos += 1;
                return Token{ .kind = .semicolon, .start = start, .end = self.pos };
            },
            '(' => {
                self.pos += 1;
                return Token{ .kind = .lparen, .start = start, .end = self.pos };
            },
            ')' => {
                self.pos += 1;
                return Token{ .kind = .rparen, .start = start, .end = self.pos };
            },
            '<' => {
                if (self.peek(1) == '&' or self.peek(1) == '>') {
                    return Error.UnsupportedOperator;
                }
                if (self.peek(1) == '<') {
                    if (self.peek(2) == '<') {
                        self.pos += 3;
                        return Token{ .kind = .redir_herestring, .start = start, .end = self.pos };
                    }
                    if (self.peek(2) == '-') {
                        self.pos += 3;
                        return Token{ .kind = .redir_heredoc_strip, .start = start, .end = self.pos };
                    }
                    self.pos += 2;
                    return Token{ .kind = .redir_heredoc, .start = start, .end = self.pos };
                }
                self.pos += 1;
                return Token{ .kind = .redir_in, .start = start, .end = self.pos };
            },
            '>' => {
                if (self.peek(1) == '>') {
                    if (self.peek(2) == '>' or self.peek(2) == '&') return Error.UnsupportedOperator;
                    self.pos += 2;
                    return Token{ .kind = .redir_append, .start = start, .end = self.pos };
                }
                if (self.peek(1) == '&' or self.peek(1) == '|') return Error.UnsupportedOperator;
                self.pos += 1;
                return Token{ .kind = .redir_out, .start = start, .end = self.pos };
            },
            '2' => {
                if (self.peek(1) == '>') {
                    if (self.peek(2) == '&') {
                        if (self.peek(3) == '1' and isDelimiter(self.peek(4))) {
                            self.pos += 4;
                            return Token{ .kind = .redir_err_to_out, .start = start, .end = self.pos };
                        }
                        return Error.UnsupportedOperator;
                    }
                    if (self.peek(2) == '>') {
                        if (self.peek(3) == '>' or self.peek(3) == '&') return Error.UnsupportedOperator;
                        self.pos += 3;
                        return Token{ .kind = .redir_err_append, .start = start, .end = self.pos };
                    }
                    self.pos += 2;
                    return Token{ .kind = .redir_err, .start = start, .end = self.pos };
                }
                return try self.scanWord();
            },
            0 => return Error.EmbeddedNul,
            else => return try self.scanWord(),
        }
    }

    fn isDelimiter(b: u8) bool {
        return switch (b) {
            0, ' ', '\t', '\n', '|', '&', ';', '<', '>', '(', ')' => true,
            else => false,
        };
    }

    fn peek(self: *const Lexer, offset: usize) u8 {
        const i = self.pos + offset;
        return if (i < self.input.len) self.input[i] else 0;
    }

    fn skipSeparators(self: *Lexer) void {
        while (self.pos < self.input.len) : (self.pos += 1) {
            switch (self.input[self.pos]) {
                ' ', '\t' => {},
                else => return,
            }
        }
    }

    fn scanSingleQuoted(self: *Lexer) Error!void {
        self.pos += 1;
        while (true) {
            if (self.pos >= self.input.len) return Error.UnclosedQuote;
            const c = self.input[self.pos];
            if (c == 0) return Error.EmbeddedNul;
            self.pos += 1;
            if (c == '\'') return;
        }
    }

    fn scanDoubleQuoted(self: *Lexer) Error!void {
        self.pos += 1;
        while (true) {
            if (self.pos >= self.input.len) return Error.UnclosedQuote;
            const c = self.input[self.pos];
            if (c == 0) return Error.EmbeddedNul;
            if (c == '\\') {
                if (self.pos + 1 >= self.input.len) return Error.DanglingEscape;
                if (self.input[self.pos + 1] == 0) return Error.EmbeddedNul;
                self.pos += 2;
                continue;
            }
            if (c == '$') {
                try self.scanDollar();
                continue;
            }
            self.pos += 1;
            if (c == '"') return;
        }
    }

    fn scanDollar(self: *Lexer) Error!void {
        self.pos += 1;
        if (self.pos >= self.input.len) return;
        const next_ch = self.input[self.pos];
        if (next_ch == '{') {
            self.pos += 1;
            var depth: usize = 1;
            while (depth > 0 and self.pos < self.input.len) {
                const c = self.input[self.pos];
                if (c == 0) return Error.EmbeddedNul;
                if (c == '\\') {
                    if (self.pos + 1 >= self.input.len) return Error.DanglingEscape;
                    if (self.input[self.pos + 1] == 0) return Error.EmbeddedNul;
                    self.pos += 2;
                    continue;
                }
                if (c == '{') depth += 1 else if (c == '}') depth -= 1;
                self.pos += 1;
            }
            if (depth > 0) return Error.UnclosedExpansion;
            return;
        }
        if (next_ch == '(') {
            if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '(') {
                // Arithmetic expansion `$(( ... ))`
                self.pos += 2;
                var paren_depth: usize = 0;
                while (self.pos < self.input.len) {
                    const c = self.input[self.pos];
                    if (c == 0) return Error.EmbeddedNul;
                    if (c == '(') {
                        paren_depth += 1;
                        self.pos += 1;
                    } else if (c == ')') {
                        if (paren_depth == 0 and self.pos + 1 < self.input.len and self.input[self.pos + 1] == ')') {
                            self.pos += 2;
                            return;
                        }
                        if (paren_depth > 0) paren_depth -= 1;
                        self.pos += 1;
                    } else {
                        self.pos += 1;
                    }
                }
                return Error.UnclosedExpansion;
            }
            // Command substitution `$( ... )`
            self.pos += 1;
            var depth: usize = 1;
            while (depth > 0) {
                if (self.pos >= self.input.len) return Error.UnclosedExpansion;
                const c = self.input[self.pos];
                switch (c) {
                    0 => return Error.EmbeddedNul,
                    '\\' => {
                        if (self.pos + 1 >= self.input.len) return Error.DanglingEscape;
                        if (self.input[self.pos + 1] == 0) return Error.EmbeddedNul;
                        self.pos += 2;
                    },
                    '\'' => try self.scanSingleQuoted(),
                    '"' => try self.scanDoubleQuoted(),
                    '$' => try self.scanDollar(),
                    '(' => {
                        depth += 1;
                        self.pos += 1;
                    },
                    ')' => {
                        depth -= 1;
                        self.pos += 1;
                    },
                    else => self.pos += 1,
                }
            }
        }
    }

    fn scanWord(self: *Lexer) Error!Token {
        const start = self.pos;
        while (self.pos < self.input.len) {
            const b = self.input[self.pos];
            switch (b) {
                0 => return Error.EmbeddedNul,
                ' ', '\t', '\n' => break,
                '|', '&', ';', '<', '>', '(', ')' => break,
                '\\' => {
                    if (self.pos + 1 >= self.input.len) return Error.DanglingEscape;
                    if (self.input[self.pos + 1] == 0) return Error.EmbeddedNul;
                    self.pos += 2;
                },
                '\'' => try self.scanSingleQuoted(),
                '"' => try self.scanDoubleQuoted(),
                '$' => try self.scanDollar(),
                else => self.pos += 1,
            }
        }
        return Token{ .kind = .word, .start = start, .end = self.pos };
    }
};

// ---------------------------------------------------------------------------
// Tests. Fixed buffers only; the lexer itself never allocates.
// ---------------------------------------------------------------------------

const testing = std.testing;

fn lexAll(input: []const u8, buf: []Token) ![]const Token {
    var lx: Lexer = .{ .input = input };
    var n: usize = 0;
    while (try lx.next()) |tok| {
        try testing.expect(n < buf.len);
        buf[n] = tok;
        n += 1;
    }
    return buf[0..n];
}

fn expectError(input: []const u8, expected: Error) !void {
    var lx: Lexer = .{ .input = input };
    while (true) {
        const tok = lx.next() catch |err| {
            try testing.expectEqual(expected, err);
            return;
        };
        if (tok == null) {
            try testing.expect(false);
            return;
        }
    }
}

fn expectWord(input: []const u8, start: usize, end: usize) !void {
    var buf: [4]Token = undefined;
    const toks = try lexAll(input, &buf);
    try testing.expectEqual(@as(usize, 1), toks.len);
    try testing.expectEqual(Kind.word, toks[0].kind);
    try testing.expectEqual(start, toks[0].start);
    try testing.expectEqual(end, toks[0].end);
    try testing.expectEqualStrings(input[start..end], input[toks[0].start..toks[0].end]);
}

test "words: ISyCo Git splits on whitespace with exact offsets" {
    var buf: [4]Token = undefined;
    const input = "ISyCo Git";
    const toks = try lexAll(input, &buf);
    try testing.expectEqual(@as(usize, 2), toks.len);
    try testing.expectEqualStrings("ISyCo", input[toks[0].start..toks[0].end]);
    try testing.expectEqualStrings("Git", input[toks[1].start..toks[1].end]);
}

test "words: dollar sign is literal, never expanded" {
    try expectWord("$H", 0, 2);
    try expectWord("${H:-x}", 0, 7);
    try expectWord("${X#ISyCo }", 0, 11);
    try expectWord("${MISS:-hello world}", 0, 20);
    try expectWord("$1$2", 0, 4);
}

test "words: quotes, adjacent segments, empty quotes, escapes, UTF-8" {
    try expectWord("\"a b\"", 0, 5);
    try expectWord("'a b'", 0, 5);
    try expectWord("a\"b\"'c'", 0, 7);
    try expectWord("\"\"", 0, 2);
    try expectWord("''", 0, 2);
    try expectWord("a\\ b", 0, 4);
    try expectWord("20", 0, 2);
    const input = "héllo \"wörld\"";
    var buf: [4]Token = undefined;
    const toks = try lexAll(input, &buf);
    try testing.expectEqual(@as(usize, 2), toks.len);
    try testing.expectEqual(@as(usize, 6), toks[0].end);
}

test "operators: pipe, or-or, and-and, semicolon, newline" {
    var buf: [16]Token = undefined;
    const input = "a|b||c&&d;e\nf";
    const toks = try lexAll(input, &buf);
    const kinds = [_]Kind{ .word, .pipe, .word, .pipe_pipe, .word, .and_and, .word, .semicolon, .word, .newline, .word };
    try testing.expectEqual(kinds.len, toks.len);
    for (kinds, toks) |k, t| try testing.expectEqual(k, t.kind);
}

test "redirections: <, >, >>, 2>, 2>>, 2>&1 and quoted redirects" {
    var buf: [16]Token = undefined;
    const input = "cat <in >out >>app 2>err 2>>err2 2>&1 | wc";
    const toks = try lexAll(input, &buf);
    const kinds = [_]Kind{
        .word,
        .redir_in,
        .word,
        .redir_out,
        .word,
        .redir_append,
        .word,
        .redir_err,
        .word,
        .redir_err_append,
        .word,
        .redir_err_to_out,
        .pipe,
        .word,
    };
    try testing.expectEqual(kinds.len, toks.len);
    for (kinds, toks) |k, t| try testing.expectEqual(k, t.kind);

    // Adjacent word ending in 2 before > keeps word separate from >.
    const toks2 = try lexAll("foo2>bar", &buf);
    try testing.expectEqual(@as(usize, 3), toks2.len);
    try testing.expectEqualStrings("foo2", "foo2>bar"[toks2[0].start..toks2[0].end]);
    try testing.expectEqual(Kind.redir_out, toks2[1].kind);
    try testing.expectEqualStrings("bar", "foo2>bar"[toks2[2].start..toks2[2].end]);

    // Quoted redirects remain words.
    try expectWord("\">\"", 0, 3);
    try expectWord("'2>&1'", 0, 6);
}

test "negatives: unsupported operators, NUL, dangling escape, unclosed quotes" {
    try expectError("a <&2", Error.UnsupportedOperator);
    try expectError("a <>f", Error.UnsupportedOperator);
    try expectError("a &>f", Error.UnsupportedOperator);
    try expectError("a 2>&2", Error.UnsupportedOperator);
    try expectError("a >&1", Error.UnsupportedOperator);
    try expectError("a\x00b", Error.EmbeddedNul);
    try expectError("a\\", Error.DanglingEscape);
    try expectError("'a", Error.UnclosedQuote);
    try expectError("\"a", Error.UnclosedQuote);
}

test "bloque c tokens: &, <<, <<-, <<<" {
    var buf: [16]Token = undefined;
    const input = "sleep 1 & cat <<EOF <<-END <<<hi";
    const toks = try lexAll(input, &buf);
    const kinds = [_]Kind{
        .word,
        .word,
        .amp,
        .word,
        .redir_heredoc,
        .word,
        .redir_heredoc_strip,
        .word,
        .redir_herestring,
        .word,
    };
    try testing.expectEqual(kinds.len, toks.len);
    for (kinds, toks) |k, t| try testing.expectEqual(k, t.kind);
}

test "empty input yields no tokens" {
    var buf: [1]Token = undefined;
    try testing.expectEqual(@as(usize, 0), (try lexAll("", &buf)).len);
    try testing.expectEqual(@as(usize, 0), (try lexAll(" \t", &buf)).len);
}

test "bloque b tokens: cmdsub, arith, parens, double semicolon" {
    try expectWord("$(echo \"a b\")", 0, 13);
    try expectWord("\"$(echo \"hi)\")\"", 0, 15);
    try expectWord("$((1 + (2 * 3)))", 0, 16);
    var buf: [24]Token = undefined;
    const input = "f() { case $x in a|b) echo ok;; esac; }";
    const toks = try lexAll(input, &buf);
    try testing.expectEqual(@as(usize, 17), toks.len);
    try testing.expectEqual(Kind.word, toks[0].kind);
    try testing.expectEqual(Kind.lparen, toks[1].kind);
    try testing.expectEqual(Kind.rparen, toks[2].kind);
    try testing.expectEqual(Kind.rparen, toks[10].kind);
    try testing.expectEqual(Kind.double_semicolon, toks[13].kind);
    try expectError("$(echo unclosed", Error.UnclosedExpansion);
    try expectError("$((1 + 2)", Error.UnclosedExpansion);
}
