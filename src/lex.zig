//! Zero-allocation lexer for a deliberately small subset of shell syntax.
//!
//! SUBSET NOTICE: this is *not* a POSIX shell parser. It recognises only:
//!   * words made of unquoted bytes, `\`-escaped bytes, `'...'` and `"..."`,
//!     including adjacent segments such as `a"b"'c'` forming one word;
//!   * the newline token and operators `|`, `||`, `&&` and `;` outside quotes;
//!   * horizontal whitespace (space, tab) as a separator that yields no token.
//!
//! Words are returned verbatim: quotes, backslashes and `$` are kept exactly as
//! written and are never expanded, removed or interpreted. `$H` is the two
//! bytes `$H`, not a variable reference.
//!
//! Everything else is rejected rather than guessed at: a solitary `&`, the
//! redirection characters `<` and `>`, an embedded NUL byte, a trailing
//! backslash, and an unterminated quote all produce an error. Command
//! substitution, globbing, comments, here-documents, `#`, `(`, `)` and `~` are
//! outside the subset; `#`, `(`, `)` and `~` are simply ordinary word bytes.
//!
//! The lexer performs no allocation, no IO and no command execution. It only
//! reads `input` and advances `pos`. After an error the lexer state is
//! unspecified; callers should stop lexing.

const std = @import("std");

/// Token families produced by the subset lexer.
pub const Kind = enum {
    /// A word, returned with its original quoting and escapes intact.
    word,
    /// `|`
    pipe,
    /// `||`
    pipe_pipe,
    /// `&&`
    and_and,
    /// `;`
    semicolon,
    newline,
};

/// A token as a half-open byte range `[start, end)` into `Lexer.input`.
pub const Token = struct {
    kind: Kind,
    start: usize,
    end: usize,
};

/// Rejections. Each one is a refusal to guess, not a recovery.
pub const Error = error{
    /// A NUL byte appears anywhere in the input, quoted or not.
    EmbeddedNul,
    /// A backslash is the last byte of the input, or escapes a NUL.
    DanglingEscape,
    /// A `'` or `"` segment reaches the end of the input.
    UnclosedQuote,
    /// A solitary `&`, or a `<` / `>` redirection character.
    UnsupportedOperator,
};

pub const Lexer = struct {
    input: []const u8,
    pos: usize = 0,

    /// Return the next token, `null` at end of input, or an `Error`.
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
                return Error.UnsupportedOperator;
            },
            '\n' => {
                self.pos += 1;
                return Token{ .kind = .newline, .start = start, .end = self.pos };
            },
            ';' => {
                self.pos += 1;
                return Token{ .kind = .semicolon, .start = start, .end = self.pos };
            },
            '<', '>' => return Error.UnsupportedOperator,
            0 => return Error.EmbeddedNul,
            else => {
                const tok = try self.scanWord();
                return tok;
            },
        }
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

    /// Scan one word: a non-empty run of unquoted, escaped and quoted segments.
    fn scanWord(self: *Lexer) Error!Token {
        const start = self.pos;
        while (self.pos < self.input.len) {
            const b = self.input[self.pos];
            switch (b) {
                0 => return Error.EmbeddedNul,
                ' ', '\t', '\n' => break,
                '|', '&', ';', '<', '>' => break,
                '\\' => {
                    if (self.pos + 1 >= self.input.len) return Error.DanglingEscape;
                    if (self.input[self.pos + 1] == 0) return Error.EmbeddedNul;
                    self.pos += 2;
                },
                '\'' => {
                    self.pos += 1;
                    while (true) {
                        if (self.pos >= self.input.len) return Error.UnclosedQuote;
                        const c = self.input[self.pos];
                        if (c == 0) return Error.EmbeddedNul;
                        self.pos += 1;
                        if (c == '\'') break;
                    }
                },
                '"' => {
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
                        self.pos += 1;
                        if (c == '"') break;
                    }
                },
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
            try testing.expect(false); // expected an error, got clean end of input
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
    try testing.expectEqual(Kind.word, toks[0].kind);
    try testing.expectEqual(@as(usize, 0), toks[0].start);
    try testing.expectEqual(@as(usize, 5), toks[0].end);
    try testing.expectEqualStrings("ISyCo", input[toks[0].start..toks[0].end]);
    try testing.expectEqual(Kind.word, toks[1].kind);
    try testing.expectEqual(@as(usize, 6), toks[1].start);
    try testing.expectEqual(@as(usize, 9), toks[1].end);
    try testing.expectEqualStrings("Git", input[toks[1].start..toks[1].end]);
}

test "words: dollar sign is literal, never expanded" {
    try expectWord("$H", 0, 2);
    try expectWord("${H:-x}", 0, 7);
    try expectWord("$1$2", 0, 4);

    var buf: [4]Token = undefined;
    const input = "echo $H";
    const toks = try lexAll(input, &buf);
    try testing.expectEqual(@as(usize, 2), toks.len);
    try testing.expectEqual(@as(usize, 5), toks[1].start);
    try testing.expectEqual(@as(usize, 7), toks[1].end);
    try testing.expectEqualStrings("$H", input[toks[1].start..toks[1].end]);
}

test "words: quotes are kept verbatim" {
    try expectWord("\"a b\"", 0, 5);
    try expectWord("'a b'", 0, 5);
    try expectWord("\"$H\"", 0, 4);
    try expectWord("'$H'", 0, 4);
}

test "words: adjacent quoted segments form one word" {
    try expectWord("a\"b\"'c'", 0, 7);
    try expectWord("\"a\"\"b\"", 0, 6);
    try expectWord("'a'\"b\"c", 0, 7);
    try expectWord("x\"y z\"w", 0, 7);
}

test "words: empty quotes are words" {
    try expectWord("\"\"", 0, 2);
    try expectWord("''", 0, 2);
    try expectWord("a''b", 0, 4);
    try expectWord("\"\"''", 0, 4);
}

test "words: escaped space and escaped quote stay in one word" {
    try expectWord("a\\ b", 0, 4);
    try expectWord("\\ ", 0, 2);
    try expectWord("a\\\"b", 0, 4);
    try expectWord("\"a\\\"b\"", 0, 6);
    try expectWord("'a\\'", 0, 4); // backslash is literal inside single quotes
}

test "words: UTF-8 bytes are opaque and offsets are byte offsets" {
    const input = "héllo \"wörld\"";
    var buf: [4]Token = undefined;
    const toks = try lexAll(input, &buf);
    try testing.expectEqual(@as(usize, 2), toks.len);
    try testing.expectEqual(@as(usize, 0), toks[0].start);
    try testing.expectEqual(@as(usize, 6), toks[0].end); // é is two bytes
    try testing.expectEqualStrings("héllo", input[toks[0].start..toks[0].end]);
    try testing.expectEqual(@as(usize, 7), toks[1].start);
    try testing.expectEqual(input.len, toks[1].end);
    try testing.expectEqualStrings("\"wörld\"", input[toks[1].start..toks[1].end]);
}

test "operators: pipe, or-or, and-and, semicolon" {
    var buf: [16]Token = undefined;
    const input = "a|b||c&&d;e";
    const toks = try lexAll(input, &buf);
    const kinds = [_]Kind{ .word, .pipe, .word, .pipe_pipe, .word, .and_and, .word, .semicolon, .word };
    try testing.expectEqual(kinds.len, toks.len);
    for (kinds, toks) |k, t| try testing.expectEqual(k, t.kind);
    try testing.expectEqual(@as(usize, 1), toks[1].start);
    try testing.expectEqual(@as(usize, 2), toks[1].end);
    try testing.expectEqual(@as(usize, 3), toks[3].start);
    try testing.expectEqual(@as(usize, 5), toks[3].end);
    try testing.expectEqual(@as(usize, 6), toks[5].start);
    try testing.expectEqual(@as(usize, 8), toks[5].end);
}

test "line breaks separate commands but quoted and escaped newlines stay in words" {
    const input = "a\nb\n\n'c\nd' \\\ne";
    var buf: [8]Token = undefined;
    const toks = try lexAll(input, &buf);
    const kinds = [_]Kind{ .word, .newline, .word, .newline, .newline, .word, .word };
    try testing.expectEqual(kinds.len, toks.len);
    for (toks, kinds) |token, kind| try testing.expectEqual(kind, token.kind);
    try testing.expectEqualStrings("'c\nd'", input[toks[5].start..toks[5].end]);
    try testing.expectEqualStrings("\\\ne", input[toks[6].start..toks[6].end]);
    try expectWord("a\rb", 0, 3);
}

test "operators: quoted operators are word bytes" {
    try expectWord("\"a|b\"", 0, 5);
    try expectWord("'a&&b'", 0, 6);
    try expectWord("a\\;b", 0, 4);
    try expectWord("\"a;b\"", 0, 5);
}

test "negatives: solitary ampersand and redirects are refused" {
    try expectError("a & b", Error.UnsupportedOperator);
    try expectError("&", Error.UnsupportedOperator);
    try expectError("a > b", Error.UnsupportedOperator);
    try expectError("a < b", Error.UnsupportedOperator);
    try expectError("a >> b", Error.UnsupportedOperator);
    try expectError("a 2>&1", Error.UnsupportedOperator);
}

test "negatives: embedded NUL is refused everywhere" {
    try expectError("a\x00b", Error.EmbeddedNul);
    try expectError("\x00", Error.EmbeddedNul);
    try expectError("'a\x00b'", Error.EmbeddedNul);
    try expectError("\"a\x00b\"", Error.EmbeddedNul);
    try expectError("a\\\x00", Error.EmbeddedNul);
}

test "negatives: dangling escape is refused" {
    try expectError("a\\", Error.DanglingEscape);
    try expectError("\\", Error.DanglingEscape);
    try expectError("\"a\\", Error.DanglingEscape);
}

test "negatives: unclosed quotes are refused" {
    try expectError("'a", Error.UnclosedQuote);
    try expectError("\"a", Error.UnclosedQuote);
    try expectError("a\"b", Error.UnclosedQuote);
    try expectError("'", Error.UnclosedQuote);
    try expectError("\"", Error.UnclosedQuote);
}

test "empty input yields no tokens" {
    var buf: [1]Token = undefined;
    try testing.expectEqual(@as(usize, 0), (try lexAll("", &buf)).len);
    try testing.expectEqual(@as(usize, 0), (try lexAll(" \t", &buf)).len);
}
