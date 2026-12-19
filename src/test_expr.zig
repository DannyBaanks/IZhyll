//! POSIX `test` and `[ ... ]` expression evaluator built directly on `std.os.linux`.

const std = @import("std");
const linux = std.os.linux;

pub const Error = error{
    MissingClosingBracket,
    UnexpectedToken,
    ExpectedExpression,
    InvalidInteger,
    UnclosedParen,
    NestingTooDeep,
};

const max_depth: u32 = 32;

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn statPath(path: [:0]const u8, flags: u32) ?linux.Statx {
    var stx: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path, flags, .{ .TYPE = true, .MODE = true, .SIZE = true }, &stx);
    if (linux.errno(rc) != .SUCCESS) return null;
    return stx;
}

fn isUnary(op: []const u8) bool {
    const ops = [_][]const u8{ "-z", "-n", "-e", "-f", "-d", "-L", "-h", "-s", "-r", "-w", "-x" };
    for (ops) |o| {
        if (eql(op, o)) return true;
    }
    return false;
}

fn isBinary(op: []const u8) bool {
    const ops = [_][]const u8{ "=", "==", "!=", "-eq", "-ne", "-lt", "-le", "-gt", "-ge" };
    for (ops) |o| {
        if (eql(op, o)) return true;
    }
    return false;
}

fn unaryOp(op: []const u8, arg: [:0]const u8) Error!bool {
    if (eql(op, "-z")) return arg.len == 0;
    if (eql(op, "-n")) return arg.len > 0;
    if (eql(op, "-e")) return statPath(arg, 0) != null;
    if (eql(op, "-f")) {
        const stx = statPath(arg, 0) orelse return false;
        return (stx.mode & linux.S.IFMT) == linux.S.IFREG;
    }
    if (eql(op, "-d")) {
        const stx = statPath(arg, 0) orelse return false;
        return (stx.mode & linux.S.IFMT) == linux.S.IFDIR;
    }
    if (eql(op, "-L") or eql(op, "-h")) {
        const stx = statPath(arg, linux.AT.SYMLINK_NOFOLLOW) orelse return false;
        return (stx.mode & linux.S.IFMT) == linux.S.IFLNK;
    }
    if (eql(op, "-s")) {
        const stx = statPath(arg, 0) orelse return false;
        return stx.size > 0;
    }
    if (eql(op, "-r")) return linux.errno(linux.access(arg, linux.R_OK)) == .SUCCESS;
    if (eql(op, "-w")) return linux.errno(linux.access(arg, linux.W_OK)) == .SUCCESS;
    if (eql(op, "-x")) return linux.errno(linux.access(arg, linux.X_OK)) == .SUCCESS;
    return Error.ExpectedExpression;
}

fn compare(op: []const u8, a: []const u8, b: []const u8) Error!bool {
    if (eql(op, "=") or eql(op, "==")) return eql(a, b);
    if (eql(op, "!=")) return !eql(a, b);
    const ai = std.fmt.parseInt(i64, a, 10) catch return Error.InvalidInteger;
    const bi = std.fmt.parseInt(i64, b, 10) catch return Error.InvalidInteger;
    if (eql(op, "-eq")) return ai == bi;
    if (eql(op, "-ne")) return ai != bi;
    if (eql(op, "-lt")) return ai < bi;
    if (eql(op, "-le")) return ai <= bi;
    if (eql(op, "-gt")) return ai > bi;
    if (eql(op, "-ge")) return ai >= bi;
    return Error.ExpectedExpression;
}

const Parser = struct {
    args: []const [:0]const u8,
    pos: usize = 0,
    depth: u32 = 0,

    fn peek(self: *Parser) ?[:0]const u8 {
        if (self.pos < self.args.len) return self.args[self.pos];
        return null;
    }

    fn parseOr(self: *Parser) Error!bool {
        var result = try self.parseAnd();
        while (self.peek()) |t| {
            if (!eql(t, "-o")) break;
            self.pos += 1;
            const rhs = try self.parseAnd();
            result = result or rhs;
        }
        return result;
    }

    fn parseAnd(self: *Parser) Error!bool {
        var result = try self.parseNot();
        while (self.peek()) |t| {
            if (!eql(t, "-a")) break;
            self.pos += 1;
            const rhs = try self.parseNot();
            result = result and rhs;
        }
        return result;
    }

    fn parseNot(self: *Parser) Error!bool {
        if (self.peek()) |t| {
            if (eql(t, "!") and self.pos + 1 < self.args.len) {
                self.pos += 1;
                self.depth += 1;
                defer self.depth -= 1;
                if (self.depth > max_depth) return Error.NestingTooDeep;
                return !try self.parseNot();
            }
        }
        return self.parsePrimary();
    }

    fn parsePrimary(self: *Parser) Error!bool {
        const tok = self.peek() orelse return Error.ExpectedExpression;
        self.pos += 1;
        // Binary operator takes priority over unary when next token is binary (e.g. `-f = -f`).
        if (self.peek()) |next| {
            if (isBinary(next)) {
                self.pos += 1;
                const rhs = self.peek() orelse return Error.ExpectedExpression;
                self.pos += 1;
                return compare(next, tok, rhs);
            }
        }
        if (eql(tok, "(")) {
            self.depth += 1;
            defer self.depth -= 1;
            if (self.depth > max_depth) return Error.NestingTooDeep;
            const inner = try self.parseOr();
            const close = self.peek() orelse return Error.UnclosedParen;
            if (!eql(close, ")")) return Error.UnclosedParen;
            self.pos += 1;
            return inner;
        }
        if (isUnary(tok)) {
            if (self.peek()) |arg| {
                self.pos += 1;
                return unaryOp(tok, arg);
            }
            return tok.len > 0;
        }
        if (isBinary(tok)) return Error.ExpectedExpression;
        return tok.len > 0;
    }
};

pub fn evaluate(args: []const [:0]const u8, bracket_mode: bool) Error!bool {
    var list = args;
    if (bracket_mode) {
        if (args.len == 0) return Error.MissingClosingBracket;
        if (!eql(args[args.len - 1], "]")) return Error.MissingClosingBracket;
        list = args[0 .. args.len - 1];
    }
    if (list.len == 0) return false;
    if (list.len == 1) return list[0].len > 0;
    var p = Parser{ .args = list };
    const result = try p.parseOr();
    if (p.pos != list.len) return Error.UnexpectedToken;
    return result;
}

// ---- tests ----

const test_dir = "/tmp/izhyll-testexpr";
const ne_path = "/tmp/izhyll-testexpr/ne.txt";
const empty_path = "/tmp/izhyll-testexpr/empty.txt";

fn setup() void {
    _ = linux.mkdir(test_dir, 0o755);
    const flags = std.os.linux.O{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const fd = linux.open(ne_path, flags, 0o755);
    if (linux.errno(fd) == .SUCCESS) {
        _ = linux.write(@intCast(fd), "hello", 5);
        _ = linux.close(@intCast(fd));
    }
    const fd2 = linux.open(empty_path, flags, 0o755);
    if (linux.errno(fd2) == .SUCCESS) _ = linux.close(@intCast(fd2));
}

test "bracket mode" {
    try std.testing.expect(try evaluate(&.{ "a", "=", "a", "]" }, true));
    try std.testing.expectError(Error.MissingClosingBracket, evaluate(&.{ "a", "=", "a" }, true));
    try std.testing.expect(!try evaluate(&[_][:0]const u8{"]"}, true));
}

test "string tests" {
    try std.testing.expect(try evaluate(&.{ "-z", "" }, false));
    try std.testing.expect(try evaluate(&.{ "-n", "x" }, false));
    try std.testing.expect(try evaluate(&.{ "a", "!=", "b" }, false));
    try std.testing.expect(try evaluate(&.{ "-f", "=", "-f" }, false));
    try std.testing.expect(try evaluate(&.{"nonempty"}, false));
    try std.testing.expect(try evaluate(&.{"-z"}, false));
    try std.testing.expect(!try evaluate(&.{""}, false));
}

test "integer comparisons" {
    try std.testing.expect(try evaluate(&.{ "5", "-eq", "5" }, false));
    try std.testing.expect(try evaluate(&.{ "5", "-ne", "6" }, false));
    try std.testing.expect(try evaluate(&.{ "-3", "-lt", "0" }, false));
    try std.testing.expect(try evaluate(&.{ "2", "-le", "2" }, false));
    try std.testing.expect(try evaluate(&.{ "7", "-gt", "3" }, false));
    try std.testing.expect(try evaluate(&.{ "7", "-ge", "7" }, false));
    try std.testing.expectError(Error.InvalidInteger, evaluate(&.{ "x", "-eq", "1" }, false));
}

test "file tests" {
    setup();
    try std.testing.expect(try evaluate(&.{ "-e", ne_path }, false));
    try std.testing.expect(try evaluate(&.{ "-d", test_dir }, false));
    try std.testing.expect(try evaluate(&.{ "-f", ne_path }, false));
    try std.testing.expect(try evaluate(&.{ "-s", ne_path }, false));
    try std.testing.expect(!try evaluate(&.{ "-s", empty_path }, false));
    try std.testing.expect(try evaluate(&.{ "-r", ne_path }, false));
    try std.testing.expect(!try evaluate(&.{ "-e", "/tmp/izhyll-testexpr/nope" }, false));
}

test "combinators" {
    try std.testing.expect(!try evaluate(&.{ "!", "x" }, false));
    try std.testing.expect(try evaluate(&.{ "a", "=", "a", "-a", "b", "=", "b" }, false));
    try std.testing.expect(try evaluate(&.{ "a", "=", "b", "-o", "c", "=", "c" }, false));
    try std.testing.expect(try evaluate(&.{ "a", "=", "b", "-o", "c", "=", "c", "-a", "d", "=", "d" }, false));
    try std.testing.expect(try evaluate(&.{ "(", "a", "=", "a", ")" }, false));
}

test "errors" {
    try std.testing.expectError(Error.UnclosedParen, evaluate(&.{ "(", "a", "=", "a" }, false));
    try std.testing.expectError(Error.UnexpectedToken, evaluate(&.{ "a", "b", "c" }, false));
    var deep: [81][:0]const u8 = undefined;
    var i: usize = 0;
    while (i < 40) : (i += 1) deep[i] = "(";
    deep[40] = "x";
    i = 41;
    while (i < 81) : (i += 1) deep[i] = ")";
    try std.testing.expectError(Error.NestingTooDeep, evaluate(&deep, false));
}
