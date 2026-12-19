//! Checked integer arithmetic evaluator (`$((...))`, POSIX precedence).
//! Pure Zig, zero allocations.

const std = @import("std");

pub const Error = error{
    InvalidSyntax,
    UnexpectedToken,
    UnclosedParen,
    DivisionByZero,
    Overflow,
    InvalidShift,
    UnsetVariable,
    InvalidNumber,
    NestingTooDeep,
};

pub const LookupFn = *const fn (ctx: *const anyopaque, name: []const u8) ?[]const u8;

pub const Context = struct {
    ctx: *const anyopaque = @ptrFromInt(1),
    lookup: ?LookupFn = null,
};

const max_depth: u32 = 64;

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    depth: u32 = 0,
    no_eval: u32 = 0,
    context: Context,

    fn guard(self: *Parser, e: Error) Error!i64 {
        if (self.no_eval > 0) return 0;
        return e;
    }

    fn skipEval(self: *Parser, comptime f: fn (*Parser) Error!i64) Error!i64 {
        self.no_eval += 1;
        defer self.no_eval -= 1;
        return f(self);
    }

    fn skipWs(self: *Parser) void {
        while (self.pos < self.src.len) switch (self.src[self.pos]) {
            ' ', '\t', '\n', '\r' => self.pos += 1,
            else => return,
        };
    }

    fn peek(self: *Parser) ?u8 {
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn eat(self: *Parser, c: u8) bool {
        if (self.peek() == c) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn eatTwo(self: *Parser, a: u8, b: u8) bool {
        if (self.pos + 1 < self.src.len and self.src[self.pos] == a and self.src[self.pos + 1] == b) {
            self.pos += 2;
            return true;
        }
        return false;
    }

    fn isIdentStart(c: u8) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
    }

    fn isIdentChar(c: u8) bool {
        return isIdentStart(c) or (c >= '0' and c <= '9');
    }

    fn parseNumber(self: *Parser) Error!i64 {
        var value: i64 = 0;
        var overflow = false;
        if (self.pos + 1 < self.src.len and self.src[self.pos] == '0' and
            (self.src[self.pos + 1] == 'x' or self.src[self.pos + 1] == 'X'))
        {
            self.pos += 2;
            var digits: usize = 0;
            while (self.pos < self.src.len) : (self.pos += 1) {
                const d = std.fmt.charToDigit(self.src[self.pos], 16) catch break;
                digits += 1;
                if (!overflow) {
                    const r = std.math.mul(i64, value, 16) catch {
                        overflow = true;
                        continue;
                    };
                    value = std.math.add(i64, r, d) catch {
                        overflow = true;
                        continue;
                    };
                }
            }
            if (digits == 0) return Error.InvalidSyntax;
        } else if (self.pos + 1 < self.src.len and self.src[self.pos] == '0' and
            self.src[self.pos + 1] >= '0' and self.src[self.pos + 1] <= '7')
        {
            self.pos += 1;
            while (self.pos < self.src.len) : (self.pos += 1) {
                const c = self.src[self.pos];
                if (c < '0' or c > '7') break;
                if (!overflow) {
                    const r = std.math.mul(i64, value, 8) catch {
                        overflow = true;
                        continue;
                    };
                    value = std.math.add(i64, r, c - '0') catch {
                        overflow = true;
                        continue;
                    };
                }
            }
        } else {
            var digits: usize = 0;
            while (self.pos < self.src.len) : (self.pos += 1) {
                const c = self.src[self.pos];
                if (c < '0' or c > '9') break;
                digits += 1;
                if (!overflow) {
                    const r = std.math.mul(i64, value, 10) catch {
                        overflow = true;
                        continue;
                    };
                    value = std.math.add(i64, r, c - '0') catch {
                        overflow = true;
                        continue;
                    };
                }
            }
            if (digits == 0) return Error.InvalidSyntax;
        }
        if (overflow) return self.guard(Error.Overflow);
        return value;
    }

    fn parseVariable(self: *Parser) Error!i64 {
        _ = self.eat('$');
        if (self.pos >= self.src.len or !isIdentStart(self.src[self.pos])) return Error.InvalidSyntax;
        const start = self.pos;
        while (self.pos < self.src.len and isIdentChar(self.src[self.pos])) self.pos += 1;
        const name = self.src[start..self.pos];
        const lookup = self.context.lookup orelse return self.guard(Error.UnsetVariable);
        const raw = lookup(self.context.ctx, name) orelse return self.guard(Error.UnsetVariable);
        const trimmed = std.mem.trim(u8, raw, " \t\n\r");
        if (trimmed.len == 0) return self.guard(Error.InvalidNumber);
        var i: usize = 0;
        var negative = false;
        if (trimmed[0] == '+' or trimmed[0] == '-') {
            negative = trimmed[0] == '-';
            i = 1;
        }
        if (i >= trimmed.len) return self.guard(Error.InvalidNumber);
        var value: u64 = 0;
        var overflow = false;
        if (i + 1 < trimmed.len and trimmed[i] == '0' and
            (trimmed[i + 1] == 'x' or trimmed[i + 1] == 'X'))
        {
            i += 2;
            var digits: usize = 0;
            while (i < trimmed.len) : (i += 1) {
                const d = std.fmt.charToDigit(trimmed[i], 16) catch return self.guard(Error.InvalidNumber);
                digits += 1;
                if (!overflow) {
                    const r = std.math.mul(u64, value, 16) catch {
                        overflow = true;
                        continue;
                    };
                    value = std.math.add(u64, r, d) catch {
                        overflow = true;
                        continue;
                    };
                }
            }
            if (digits == 0) return self.guard(Error.InvalidNumber);
        } else if (i + 1 < trimmed.len and trimmed[i] == '0' and
            trimmed[i + 1] >= '0' and trimmed[i + 1] <= '7')
        {
            i += 1;
            while (i < trimmed.len) : (i += 1) {
                const c = trimmed[i];
                if (c < '0' or c > '7') return self.guard(Error.InvalidNumber);
                if (!overflow) {
                    const r = std.math.mul(u64, value, 8) catch {
                        overflow = true;
                        continue;
                    };
                    value = std.math.add(u64, r, c - '0') catch {
                        overflow = true;
                        continue;
                    };
                }
            }
        } else {
            var digits: usize = 0;
            while (i < trimmed.len) : (i += 1) {
                const c = trimmed[i];
                if (c < '0' or c > '9') return self.guard(Error.InvalidNumber);
                digits += 1;
                if (!overflow) {
                    const r = std.math.mul(u64, value, 10) catch {
                        overflow = true;
                        continue;
                    };
                    value = std.math.add(u64, r, c - '0') catch {
                        overflow = true;
                        continue;
                    };
                }
            }
            if (digits == 0) return self.guard(Error.InvalidNumber);
        }
        if (overflow) return self.guard(Error.Overflow);
        const limit: u64 = if (negative) 1 << 63 else (1 << 63) - 1;
        if (value > limit) return self.guard(Error.Overflow);
        if (negative) {
            if (value == (1 << 63)) return @as(i64, @bitCast(value));
            return -@as(i64, @intCast(value));
        }
        return @intCast(value);
    }

    fn primary(self: *Parser) Error!i64 {
        self.skipWs();
        const c = self.peek() orelse return Error.InvalidSyntax;
        if (c == '(') {
            self.pos += 1;
            self.depth += 1;
            defer self.depth -= 1;
            if (self.depth > max_depth) return Error.NestingTooDeep;
            const v = try self.ternary();
            self.skipWs();
            if (!self.eat(')')) return Error.UnclosedParen;
            return v;
        }
        if (c >= '0' and c <= '9') return self.parseNumber();
        if (isIdentStart(c) or c == '$') return self.parseVariable();
        return Error.InvalidSyntax;
    }

    fn unary(self: *Parser) Error!i64 {
        self.skipWs();
        const c = self.peek() orelse return Error.InvalidSyntax;
        if (c == '+' or c == '-' or c == '!' or c == '~') {
            self.pos += 1;
            self.depth += 1;
            defer self.depth -= 1;
            if (self.depth > max_depth) return Error.NestingTooDeep;
            const v = try self.unary();
            return switch (c) {
                '+' => v,
                '-' => if (v == std.math.minInt(i64)) self.guard(Error.Overflow) else -v,
                '!' => @intFromBool(v == 0),
                else => ~v,
            };
        }
        return self.primary();
    }

    fn mul(self: *Parser) Error!i64 {
        var lhs = try self.unary();
        while (true) {
            self.skipWs();
            const c = self.peek() orelse return lhs;
            if (c != '*' and c != '/' and c != '%') return lhs;
            self.pos += 1;
            const rhs = try self.unary();
            switch (c) {
                '*' => lhs = std.math.mul(i64, lhs, rhs) catch |e| return self.guard(e),
                '/' => {
                    if (rhs == 0) return self.guard(Error.DivisionByZero);
                    if (lhs == std.math.minInt(i64) and rhs == -1) return self.guard(Error.Overflow);
                    lhs = @divTrunc(lhs, rhs);
                },
                else => {
                    if (rhs == 0) return self.guard(Error.DivisionByZero);
                    if (lhs == std.math.minInt(i64) and rhs == -1) return self.guard(Error.Overflow);
                    lhs = @rem(lhs, rhs);
                },
            }
        }
    }

    fn add(self: *Parser) Error!i64 {
        var lhs = try self.mul();
        while (true) {
            self.skipWs();
            const c = self.peek() orelse return lhs;
            if (c != '+' and c != '-') return lhs;
            self.pos += 1;
            const rhs = try self.mul();
            lhs = if (c == '+')
                std.math.add(i64, lhs, rhs) catch |e| return self.guard(e)
            else
                std.math.sub(i64, lhs, rhs) catch |e| return self.guard(e);
        }
    }

    fn shift(self: *Parser) Error!i64 {
        var lhs = try self.add();
        while (true) {
            self.skipWs();
            if (self.eatTwo('<', '<')) {
                const rhs = try self.add();
                if (rhs < 0 or rhs >= 64) return self.guard(Error.InvalidShift);
                lhs = lhs << @intCast(rhs);
            } else if (self.eatTwo('>', '>')) {
                const rhs = try self.add();
                if (rhs < 0 or rhs >= 64) return self.guard(Error.InvalidShift);
                lhs = lhs >> @intCast(rhs);
            } else return lhs;
        }
    }

    fn relational(self: *Parser) Error!i64 {
        var lhs = try self.shift();
        while (true) {
            self.skipWs();
            var op: u8 = 0;
            if (self.eatTwo('<', '=')) op = 1 else if (self.eatTwo('>', '=')) op = 2 else if (self.eat('<')) op = 3 else if (self.eat('>')) op = 4 else return lhs;
            const rhs = try self.shift();
            lhs = switch (op) {
                1 => @intFromBool(lhs <= rhs),
                2 => @intFromBool(lhs >= rhs),
                3 => @intFromBool(lhs < rhs),
                else => @intFromBool(lhs > rhs),
            };
        }
    }

    fn equality(self: *Parser) Error!i64 {
        var lhs = try self.relational();
        while (true) {
            self.skipWs();
            var op: u8 = 0;
            if (self.eatTwo('=', '=')) op = 1 else if (self.eatTwo('!', '=')) op = 2 else return lhs;
            const rhs = try self.relational();
            lhs = if (op == 1) @intFromBool(lhs == rhs) else @intFromBool(lhs != rhs);
        }
    }

    fn bitAnd(self: *Parser) Error!i64 {
        var lhs = try self.equality();
        while (true) {
            self.skipWs();
            if (self.peek() != '&' or (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '&')) return lhs;
            self.pos += 1;
            const rhs = try self.equality();
            lhs = lhs & rhs;
        }
    }

    fn bitXor(self: *Parser) Error!i64 {
        var lhs = try self.bitAnd();
        while (true) {
            self.skipWs();
            if (!self.eat('^')) return lhs;
            const rhs = try self.bitAnd();
            lhs = lhs ^ rhs;
        }
    }

    fn bitOr(self: *Parser) Error!i64 {
        var lhs = try self.bitXor();
        while (true) {
            self.skipWs();
            if (self.peek() != '|' or (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '|')) return lhs;
            self.pos += 1;
            const rhs = try self.bitXor();
            lhs = lhs | rhs;
        }
    }

    fn logicalAnd(self: *Parser) Error!i64 {
        var lhs = try self.bitOr();
        while (true) {
            self.skipWs();
            if (!self.eatTwo('&', '&')) return lhs;
            if (lhs == 0) {
                _ = try self.skipEval(bitOr);
                lhs = 0;
            } else {
                const rhs = try self.bitOr();
                lhs = @intFromBool(rhs != 0);
            }
        }
    }

    fn logicalOr(self: *Parser) Error!i64 {
        var lhs = try self.logicalAnd();
        while (true) {
            self.skipWs();
            if (!self.eatTwo('|', '|')) return lhs;
            if (lhs != 0) {
                _ = try self.skipEval(logicalAnd);
                lhs = 1;
            } else {
                const rhs = try self.logicalAnd();
                lhs = @intFromBool(rhs != 0);
            }
        }
    }

    fn ternary(self: *Parser) Error!i64 {
        const cond = try self.logicalOr();
        self.skipWs();
        if (!self.eat('?')) return cond;
        if (cond != 0) {
            const then_v = try self.ternary();
            self.skipWs();
            if (!self.eat(':')) return Error.InvalidSyntax;
            _ = try self.skipEval(ternary);
            return then_v;
        } else {
            _ = try self.skipEval(ternary);
            self.skipWs();
            if (!self.eat(':')) return Error.InvalidSyntax;
            return self.ternary();
        }
    }
};

pub fn eval(expr: []const u8, context: Context) Error!i64 {
    var p = Parser{ .src = expr, .context = context };
    p.skipWs();
    if (p.pos >= expr.len) return Error.InvalidSyntax;
    const v = try p.ternary();
    p.skipWs();
    if (p.pos < expr.len) return Error.UnexpectedToken;
    return v;
}

// ---------- Tests ----------

const testing = std.testing;

fn testLookup(c: *const anyopaque, name: []const u8) ?[]const u8 {
    const names = [_][]const u8{ "x", "y", "z", "bad", "empty" };
    const vals = [_][]const u8{ "10", " 5 ", "0x10", "abc", "  " };
    for (names, vals) |n, v| {
        if (std.mem.eql(u8, name, n)) {
            _ = c;
            return v;
        }
    }
    return null;
}

const ctx = Context{ .ctx = @ptrFromInt(1), .lookup = testLookup };

fn expectVal(expr: []const u8, want: i64) !void {
    try testing.expectEqual(want, try eval(expr, ctx));
}

fn expectErr(expr: []const u8, want: Error) !void {
    try testing.expectError(want, eval(expr, ctx));
}

test "precedence" {
    try expectVal("1 + 2 * 3", 7);
    try expectVal("(1 + 2) * 3", 9);
    try expectVal("1 << 4", 16);
    try expectVal("256 >> 4", 16);
    try expectVal("12 & 10", 8);
    try expectVal("12 ^ 10", 6);
    try expectVal("12 | 10", 14);
    try expectVal("3 < 5", 1);
    try expectVal("5 <= 5", 1);
    try expectVal("5 > 5", 0);
    try expectVal("5 >= 6", 0);
    try expectVal("3 == 3", 1);
    try expectVal("3 != 3", 0);
    try expectVal("-5", -5);
    try expectVal("!0", 1);
    try expectVal("!7", 0);
    try expectVal("~0", -1);
    try expectVal("+7", 7);
    try expectVal("1 | 2 ^ 3 & 5", 3);
    try expectVal("1 + 2 << 3", 24);
}

test "hex and octal literals" {
    try expectVal("0x10 + 0X0a", 26);
    try expectVal("010", 8);
    try expectVal("0755", 493);
    try expectVal("0", 0);
    try expectVal("42", 42);
}

test "variables" {
    try expectVal("x + $y * 2", 20);
    try expectVal("$x", 10);
    try expectVal("z", 16);
    try expectErr("nope", Error.UnsetVariable);
    try testing.expectError(Error.UnsetVariable, eval("x", .{}));
    try expectErr("bad", Error.InvalidNumber);
    try expectErr("empty", Error.InvalidNumber);
    try expectErr("$", Error.InvalidSyntax);
}

test "short circuit" {
    try expectVal("0 && (1 / 0)", 0);
    try expectVal("1 || (1 / 0)", 1);
    try expectVal("5 || 0", 1);
    try expectVal("1 ? 42 : (1 / 0)", 42);
    try expectVal("0 ? (1 / 0) : 7", 7);
    try expectVal("1 ? 0 : 1 ? 2 : 3", 0);
    try expectVal("0 ? 1 : 0 ? 2 : 3", 3);
    try expectVal("1 ? 1 : 0 ? 2 : 3", 1);
    try expectVal("2 && 3", 1);
    try expectVal("0 || 0", 0);
}

test "safety errors" {
    try expectErr("1 / 0", Error.DivisionByZero);
    try expectErr("1 % 0", Error.DivisionByZero);
    try expectErr("9223372036854775807 + 1", Error.Overflow);
    try expectErr("(-9223372036854775807 - 1) / -1", Error.Overflow);
    try expectErr("(-9223372036854775807 - 1) % -1", Error.Overflow);
    try expectErr("-9223372036854775808", Error.Overflow);
    try expectErr("1 << 64", Error.InvalidShift);
    try expectErr("1 << -1", Error.InvalidShift);
    try expectErr("1 >> 64", Error.InvalidShift);
    try expectErr("9223372036854775808", Error.Overflow);
    try expectErr("", Error.InvalidSyntax);
    try expectErr("   ", Error.InvalidSyntax);
    try expectErr("1 2", Error.UnexpectedToken);
    try expectErr("(1 + 2", Error.UnclosedParen);
    try expectErr("0x", Error.InvalidSyntax);
    try expectErr("1 ? 2", Error.InvalidSyntax);
    const deep = "(" ** 70 ++ "1" ++ ")" ** 70;
    try expectErr(deep, Error.NestingTooDeep);
    const ok = "(" ** 64 ++ "1" ++ ")" ** 64;
    try expectVal(ok, 1);
}
