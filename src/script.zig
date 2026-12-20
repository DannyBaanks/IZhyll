//! Bloque B: control-flow AST and recursive-descent parser for IZhyll.
//!
//! Parses compound statements (if/while/until/for/case/brace groups/function
//! definitions), pipelines (`!`, `|`), conditional chains (`&&`, `||`) and
//! lists (`;`, newlines) into an arena-allocated AST. Words are kept raw;
//! expansion happens at runtime. Comments (`#...`) are skipped at token
//! boundaries.

const std = @import("std");
const lex = @import("lex.zig");
const contracts = @import("contracts.zig");
const vars = @import("vars.zig");
const Allocator = std.mem.Allocator;

pub const max_stages: usize = 32;
pub const max_nesting: usize = 64;

pub const Error = lex.Error || error{
    ExpectedCommand,
    ExpectedRedirectTarget,
    ExpectedThen,
    ExpectedFi,
    ExpectedDo,
    ExpectedDone,
    ExpectedIn,
    ExpectedEsac,
    ExpectedBraceClose,
    ExpectedRparen,
    ExpectedFuncBody,
    ExpectedPattern,
    InvalidForName,
    InvalidFuncName,
    UnexpectedToken,
    PipelineTooLong,
    NestingTooDeep,
    OutOfMemory,
};

pub const Assignment = struct { name: []const u8, value_word: []const u8 };
pub const Redirect = struct { kind: contracts.RedirectKind, target_word: ?[]const u8 };
pub const SimpleCommand = struct {
    assignments: []const Assignment,
    words: []const []const u8,
    redirects: []const Redirect,
};
pub const IfBranch = struct { cond: List, body: List };
pub const IfStmt = struct {
    branches: []const IfBranch,
    else_body: ?List,
    redirects: []const Redirect,
};
pub const LoopStmt = struct {
    until: bool,
    cond: List,
    body: List,
    redirects: []const Redirect,
};
pub const ForStmt = struct {
    var_name: []const u8,
    words: ?[]const []const u8,
    body: List,
    redirects: []const Redirect,
};
pub const CaseArm = struct { patterns: []const []const u8, body: List };
pub const CaseStmt = struct {
    word: []const u8,
    arms: []const CaseArm,
    redirects: []const Redirect,
};
pub const BraceGroup = struct { body: List, redirects: []const Redirect };
pub const SubshellGroup = struct { body: List, redirects: []const Redirect };
pub const FuncDef = struct { name: []const u8, body: *const Node };
pub const Node = union(enum) {
    simple: SimpleCommand,
    if_stmt: IfStmt,
    while_stmt: LoopStmt,
    for_stmt: ForStmt,
    case_stmt: CaseStmt,
    brace_group: BraceGroup,
    subshell: SubshellGroup,
    func_def: FuncDef,
};
pub const Pipeline = struct {
    negated: bool = false,
    stages: []const Node,
};
pub const CondOp = enum { and_if, or_if };
pub const CondPipeline = struct { op: CondOp, pipeline: Pipeline };
pub const AndOr = struct {
    first: Pipeline,
    rest: []const CondPipeline,
    background: bool = false,
};
pub const List = []const AndOr;

fn tokenToRedirectKind(kind: lex.Kind) ?contracts.RedirectKind {
    return switch (kind) {
        .redir_in => .in,
        .redir_heredoc => .heredoc,
        .redir_heredoc_strip => .heredoc_strip,
        .redir_herestring => .herestring,
        .redir_out => .out_trunc,
        .redir_append => .out_append,
        .redir_err => .err_trunc,
        .redir_err_append => .err_append,
        .redir_err_to_out => .err_to_out,
        else => null,
    };
}

fn isCloserWord(w: []const u8) bool {
    const closers = [_][]const u8{ "fi", "done", "esac", "}", "then", "do", "else", "elif" };
    for (closers) |c| if (std.mem.eql(u8, w, c)) return true;
    return false;
}

const Parser = struct {
    a: Allocator,
    input: []const u8,
    lx: lex.Lexer,
    buf: [2]?lex.Token,
    buflen: usize,
    depth: usize,

    fn textOf(self: *const Parser, t: lex.Token) []const u8 {
        return self.input[t.start..t.end];
    }

    fn checkWord(word: []const u8) Error!void {
        var quote: u8 = 0;
        var i: usize = 0;
        while (i < word.len) {
            const c = word[i];
            i += 1;
            if (quote == c) {
                quote = 0;
            } else if (quote == 0 and (c == '\'' or c == '"')) {
                quote = c;
            } else if (quote != '\'' and c == '\\') {
                if (i < word.len) i += 1;
            } else if (quote != '\'' and c == '`') {
                return error.UnsupportedOperator;
            }
        }
    }

    fn rawNext(self: *Parser) Error!?lex.Token {
        while (self.lx.pos < self.input.len and
            (self.input[self.lx.pos] == ' ' or self.input[self.lx.pos] == '\t')) self.lx.pos += 1;
        if (self.lx.pos < self.input.len and self.input[self.lx.pos] == '#') {
            self.lx.pos = std.mem.indexOfScalarPos(u8, self.input, self.lx.pos, '\n') orelse self.input.len;
        }
        const tok = try self.lx.next();
        if (tok) |t| {
            if (t.kind == .word) try checkWord(self.textOf(t));
        }
        return tok;
    }

    fn peekN(self: *Parser, i: usize) Error!?lex.Token {
        while (self.buflen <= i) {
            const t = try self.rawNext();
            self.buf[self.buflen] = t;
            self.buflen += 1;
        }
        return self.buf[i];
    }

    fn peek(self: *Parser) Error!?lex.Token {
        return self.peekN(0);
    }

    fn next(self: *Parser) Error!?lex.Token {
        const t = try self.peekN(0);
        self.buf[0] = self.buf[1];
        self.buf[1] = null;
        if (self.buflen > 0) self.buflen -= 1;
        return t;
    }

    fn peekWordIs(self: *Parser, kw: []const u8) Error!bool {
        const t = (try self.peek()) orelse return false;
        return t.kind == .word and std.mem.eql(u8, self.textOf(t), kw);
    }

    fn expectKw(self: *Parser, kw: []const u8, err: Error) Error!void {
        const t = (try self.peek()) orelse return err;
        if (t.kind != .word or !std.mem.eql(u8, self.textOf(t), kw)) return err;
        _ = try self.next();
    }

    fn skipNewlines(self: *Parser) Error!void {
        while (true) {
            const t = (try self.peek()) orelse return;
            if (t.kind != .newline) return;
            _ = try self.next();
        }
    }

    fn skipSeps(self: *Parser) Error!void {
        while (true) {
            const t = (try self.peek()) orelse return;
            if (t.kind != .semicolon and t.kind != .newline) return;
            _ = try self.next();
        }
    }

    fn enterNesting(self: *Parser) Error!void {
        self.depth += 1;
        if (self.depth > max_nesting) return error.NestingTooDeep;
    }

    fn trailingRedirects(self: *Parser) Error![]const Redirect {
        var rs: std.ArrayList(Redirect) = .empty;
        while (true) {
            const t = (try self.peek()) orelse break;
            const rk = tokenToRedirectKind(t.kind) orelse break;
            _ = try self.next();
            if (rk == .err_to_out) {
                try rs.append(self.a, .{ .kind = rk, .target_word = null });
                continue;
            }
            const nt = (try self.next()) orelse return error.ExpectedRedirectTarget;
            if (nt.kind != .word) return error.ExpectedRedirectTarget;
            try rs.append(self.a, .{ .kind = rk, .target_word = self.textOf(nt) });
        }
        return rs.items;
    }

    // ------------------------------------------------------------------ lists

    fn list(self: *Parser) Error!List {
        var items: std.ArrayList(AndOr) = .empty;
        var pending_semi = false;
        while (true) {
            const t = (try self.peek()) orelse break;
            switch (t.kind) {
                .semicolon => {
                    if (items.items.len == 0 or pending_semi) return error.ExpectedCommand;
                    _ = try self.next();
                    pending_semi = true;
                },
                .amp => {
                    if (items.items.len == 0 or pending_semi) return error.ExpectedCommand;
                    _ = try self.next();
                    items.items[items.items.len - 1].background = true;
                    pending_semi = true;
                },
                .newline => {
                    _ = try self.next();
                    pending_semi = false;
                },
                .double_semicolon, .rparen => break,
                .lparen => {
                    try items.append(self.a, try self.andOr());
                    pending_semi = false;
                },
                .word => {
                    if (isCloserWord(self.textOf(t))) break;
                    try items.append(self.a, try self.andOr());
                    pending_semi = false;
                },
                .redir_in, .redir_heredoc, .redir_heredoc_strip, .redir_herestring, .redir_out, .redir_append, .redir_err, .redir_err_append, .redir_err_to_out => {
                    try items.append(self.a, try self.andOr());
                    pending_semi = false;
                },
                else => return error.UnexpectedToken,
            }
        }
        return items.items;
    }

    fn caseBody(self: *Parser) Error!List {
        var items: std.ArrayList(AndOr) = .empty;
        var pending_semi = false;
        while (true) {
            const t = (try self.peek()) orelse return error.ExpectedEsac;
            switch (t.kind) {
                .double_semicolon => return items.items,
                .semicolon => {
                    if (items.items.len == 0 or pending_semi) return error.ExpectedCommand;
                    _ = try self.next();
                    pending_semi = true;
                },
                .amp => {
                    if (items.items.len == 0 or pending_semi) return error.ExpectedCommand;
                    _ = try self.next();
                    items.items[items.items.len - 1].background = true;
                    pending_semi = true;
                },
                .newline => {
                    _ = try self.next();
                    try self.skipNewlines();
                    const t2 = (try self.peek()) orelse return error.ExpectedEsac;
                    if (t2.kind == .lparen) return items.items;
                    if (t2.kind == .word and std.mem.eql(u8, self.textOf(t2), "esac")) return items.items;
                    if (t2.kind == .word) {
                        const t3 = try self.peekN(1);
                        if (t3 != null and (t3.?.kind == .rparen or t3.?.kind == .pipe)) return items.items;
                    }
                    pending_semi = false;
                },
                .word => {
                    if (std.mem.eql(u8, self.textOf(t), "esac")) return items.items;
                    if (isCloserWord(self.textOf(t))) return error.UnexpectedToken;
                    try items.append(self.a, try self.andOr());
                    pending_semi = false;
                },
                .redir_in, .redir_heredoc, .redir_heredoc_strip, .redir_herestring, .redir_out, .redir_append, .redir_err, .redir_err_append, .redir_err_to_out => {
                    try items.append(self.a, try self.andOr());
                    pending_semi = false;
                },
                else => return error.UnexpectedToken,
            }
        }
    }

    fn andOr(self: *Parser) Error!AndOr {
        const first = try self.pipeline();
        var rest: std.ArrayList(CondPipeline) = .empty;
        while (true) {
            const t = (try self.peek()) orelse break;
            const op: CondOp = switch (t.kind) {
                .and_and => .and_if,
                .pipe_pipe => .or_if,
                else => break,
            };
            _ = try self.next();
            try self.skipNewlines();
            try rest.append(self.a, .{ .op = op, .pipeline = try self.pipeline() });
        }
        return .{ .first = first, .rest = rest.items };
    }

    fn pipeline(self: *Parser) Error!Pipeline {
        var negated = false;
        if (try self.peekWordIs("!")) {
            _ = try self.next();
            negated = true;
        }
        var stages: std.ArrayList(Node) = .empty;
        try stages.append(self.a, try self.node());
        while (true) {
            const t = (try self.peek()) orelse break;
            if (t.kind != .pipe) break;
            _ = try self.next();
            try self.skipNewlines();
            if (stages.items.len == max_stages) return error.PipelineTooLong;
            try stages.append(self.a, try self.node());
        }
        return .{ .negated = negated, .stages = stages.items };
    }

    // ------------------------------------------------------------------ nodes

    fn node(self: *Parser) Error!Node {
        const t = (try self.peek()) orelse return error.ExpectedCommand;
        if (tokenToRedirectKind(t.kind) != null) return self.simple(null);
        if (t.kind == .lparen) {
            _ = try self.next();
            return self.subshellGroup();
        }
        if (t.kind != .word) return error.UnexpectedToken;
        const w = self.textOf(t);
        if (isCloserWord(w)) return error.UnexpectedToken;
        if (std.mem.eql(u8, w, "if")) {
            _ = try self.next();
            return self.ifStmt();
        }
        if (std.mem.eql(u8, w, "while") or std.mem.eql(u8, w, "until")) {
            _ = try self.next();
            return self.loopStmt(std.mem.eql(u8, w, "until"));
        }
        if (std.mem.eql(u8, w, "for")) {
            _ = try self.next();
            return self.forStmt();
        }
        if (std.mem.eql(u8, w, "case")) {
            _ = try self.next();
            return self.caseStmt();
        }
        if (std.mem.eql(u8, w, "{")) {
            _ = try self.next();
            return self.braceGroup();
        }
        if (std.mem.eql(u8, w, "function")) {
            _ = try self.next();
            const nt = (try self.peek()) orelse return error.UnexpectedToken;
            if (nt.kind != .word) return error.UnexpectedToken;
            _ = try self.next();
            return self.funcDef(self.textOf(nt), false);
        }
        const nt = try self.peekN(1);
        if (!std.mem.eql(u8, w, "[[") and nt != null and nt.?.kind == .lparen) {
            _ = try self.next();
            return self.funcDef(w, true);
        }
        _ = try self.next();
        return self.simple(w);
    }

    fn funcDef(self: *Parser, name: []const u8, parens_required: bool) Error!Node {
        if (!vars.isValidName(name)) return error.InvalidFuncName;
        if (parens_required) {
            const t = (try self.peek()) orelse return error.UnexpectedToken;
            if (t.kind != .lparen) return error.UnexpectedToken;
            _ = try self.next();
            const rt = (try self.peek()) orelse return error.UnexpectedToken;
            if (rt.kind != .rparen) return error.UnexpectedToken;
            _ = try self.next();
        } else if ((try self.peek()) != null and (try self.peek()).?.kind == .lparen) {
            _ = try self.next();
            const rt = (try self.peek()) orelse return error.UnexpectedToken;
            if (rt.kind != .rparen) return error.UnexpectedToken;
            _ = try self.next();
        }
        try self.skipNewlines();
        return self.funcBody(name);
    }

    fn funcBody(self: *Parser, name: []const u8) Error!Node {
        try self.enterNesting();
        defer self.depth -= 1;
        const body = try self.a.create(Node);
        body.* = try self.node();
        return switch (body.*) {
            .simple => error.ExpectedFuncBody,
            else => .{ .func_def = .{ .name = name, .body = body } },
        };
    }

    fn simple(self: *Parser, first_word: ?[]const u8) Error!Node {
        var assignments: std.ArrayList(Assignment) = .empty;
        var words: std.ArrayList([]const u8) = .empty;
        var redirects: std.ArrayList(Redirect) = .empty;
        if (first_word) |w| {
            if (vars.splitAssignment(w)) |asgn| {
                try assignments.append(self.a, .{ .name = asgn.name, .value_word = asgn.value });
            } else {
                try words.append(self.a, w);
            }
        }
        var in_double_bracket = assignments.items.len == 0 and words.items.len == 1 and std.mem.eql(u8, words.items[0], "[[");
        while (true) {
            const t = (try self.peek()) orelse break;
            if (in_double_bracket) {
                switch (t.kind) {
                    .word, .and_and, .pipe_pipe, .lparen, .rparen, .redir_in, .redir_out => {
                        _ = try self.next();
                        const raw = self.textOf(t);
                        try words.append(self.a, raw);
                        if (t.kind == .word and std.mem.eql(u8, raw, "]]")) {
                            in_double_bracket = false;
                        }
                        continue;
                    },
                    else => break,
                }
            }
            if (tokenToRedirectKind(t.kind)) |rk| {
                _ = try self.next();
                if (rk == .err_to_out) {
                    try redirects.append(self.a, .{ .kind = rk, .target_word = null });
                    continue;
                }
                const nt = (try self.next()) orelse return error.ExpectedRedirectTarget;
                if (nt.kind != .word) return error.ExpectedRedirectTarget;
                try redirects.append(self.a, .{ .kind = rk, .target_word = self.textOf(nt) });
                continue;
            }
            if (t.kind != .word) break;
            _ = try self.next();
            const raw = self.textOf(t);
            if (words.items.len == 0) {
                if (vars.splitAssignment(raw)) |asgn| {
                    try assignments.append(self.a, .{ .name = asgn.name, .value_word = asgn.value });
                    continue;
                }
                if (assignments.items.len == 0 and std.mem.eql(u8, raw, "[[")) {
                    in_double_bracket = true;
                }
            }
            try words.append(self.a, raw);
        }
        return .{ .simple = .{
            .assignments = assignments.items,
            .words = words.items,
            .redirects = redirects.items,
        } };
    }

    // -------------------------------------------------------------- compounds

    fn ifStmt(self: *Parser) Error!Node {
        try self.enterNesting();
        defer self.depth -= 1;
        var branches: std.ArrayList(IfBranch) = .empty;
        const cond = try self.list();
        if (cond.len == 0) return error.ExpectedCommand;
        try self.expectKw("then", error.ExpectedThen);
        try branches.append(self.a, .{ .cond = cond, .body = try self.list() });
        while (try self.peekWordIs("elif")) {
            _ = try self.next();
            const c = try self.list();
            if (c.len == 0) return error.ExpectedCommand;
            try self.expectKw("then", error.ExpectedThen);
            try branches.append(self.a, .{ .cond = c, .body = try self.list() });
        }
        var else_body: ?List = null;
        if (try self.peekWordIs("else")) {
            _ = try self.next();
            else_body = try self.list();
        }
        try self.expectKw("fi", error.ExpectedFi);
        return .{ .if_stmt = .{
            .branches = branches.items,
            .else_body = else_body,
            .redirects = try self.trailingRedirects(),
        } };
    }

    fn loopStmt(self: *Parser, until: bool) Error!Node {
        try self.enterNesting();
        defer self.depth -= 1;
        const cond = try self.list();
        if (cond.len == 0) return error.ExpectedCommand;
        try self.expectKw("do", error.ExpectedDo);
        const body = try self.list();
        try self.expectKw("done", error.ExpectedDone);
        return .{ .while_stmt = .{
            .until = until,
            .cond = cond,
            .body = body,
            .redirects = try self.trailingRedirects(),
        } };
    }

    fn forStmt(self: *Parser) Error!Node {
        try self.enterNesting();
        defer self.depth -= 1;
        const nt = (try self.peek()) orelse return error.UnexpectedToken;
        if (nt.kind != .word) return error.UnexpectedToken;
        const name = self.textOf(nt);
        if (!vars.isValidName(name)) return error.InvalidForName;
        _ = try self.next();
        try self.skipNewlines();
        var for_words: ?[]const []const u8 = null;
        if (try self.peekWordIs("in")) {
            _ = try self.next();
            var ws: std.ArrayList([]const u8) = .empty;
            while (true) {
                const t = (try self.peek()) orelse break;
                if (t.kind != .word) break;
                _ = try self.next();
                try ws.append(self.a, self.textOf(t));
            }
            for_words = ws.items;
            try self.skipSeps();
        } else {
            try self.skipSeps();
        }
        try self.expectKw("do", error.ExpectedDo);
        const body = try self.list();
        try self.expectKw("done", error.ExpectedDone);
        return .{ .for_stmt = .{
            .var_name = name,
            .words = for_words,
            .body = body,
            .redirects = try self.trailingRedirects(),
        } };
    }

    fn caseStmt(self: *Parser) Error!Node {
        try self.enterNesting();
        defer self.depth -= 1;
        const wt = (try self.peek()) orelse return error.UnexpectedToken;
        if (wt.kind != .word) return error.UnexpectedToken;
        const word = self.textOf(wt);
        _ = try self.next();
        try self.skipNewlines();
        try self.expectKw("in", error.ExpectedIn);
        var arms: std.ArrayList(CaseArm) = .empty;
        while (true) {
            try self.skipNewlines();
            if (try self.peekWordIs("esac")) {
                _ = try self.next();
                break;
            }
            const t = (try self.peek()) orelse return error.ExpectedEsac;
            if (t.kind == .lparen) _ = try self.next();
            var patterns: std.ArrayList([]const u8) = .empty;
            const pt = (try self.peek()) orelse return error.ExpectedPattern;
            if (pt.kind != .word) return error.ExpectedPattern;
            _ = try self.next();
            try patterns.append(self.a, self.textOf(pt));
            while (true) {
                const s = (try self.peek()) orelse return error.UnexpectedToken;
                if (s.kind != .pipe) break;
                _ = try self.next();
                const p2 = (try self.peek()) orelse return error.ExpectedPattern;
                if (p2.kind != .word) return error.ExpectedPattern;
                _ = try self.next();
                try patterns.append(self.a, self.textOf(p2));
            }
            const rt = (try self.peek()) orelse return error.UnexpectedToken;
            if (rt.kind != .rparen) return error.UnexpectedToken;
            _ = try self.next();
            const body = try self.caseBody();
            try arms.append(self.a, .{ .patterns = patterns.items, .body = body });
            const st = (try self.peek()) orelse return error.ExpectedEsac;
            if (st.kind == .double_semicolon) {
                _ = try self.next();
                continue;
            }
            if (st.kind == .word and std.mem.eql(u8, self.textOf(st), "esac")) {
                _ = try self.next();
                break;
            }
            continue;
        }
        return .{ .case_stmt = .{
            .word = word,
            .arms = arms.items,
            .redirects = try self.trailingRedirects(),
        } };
    }

    fn braceGroup(self: *Parser) Error!Node {
        try self.enterNesting();
        defer self.depth -= 1;
        const body = try self.list();
        try self.expectKw("}", error.ExpectedBraceClose);
        return .{ .brace_group = .{
            .body = body,
            .redirects = try self.trailingRedirects(),
        } };
    }

    fn subshellGroup(self: *Parser) Error!Node {
        try self.enterNesting();
        defer self.depth -= 1;
        const body = try self.list();
        if (body.len == 0) return error.ExpectedCommand;
        const rt = (try self.peek()) orelse return error.ExpectedRparen;
        if (rt.kind != .rparen) return error.ExpectedRparen;
        _ = try self.next();
        return .{ .subshell = .{
            .body = body,
            .redirects = try self.trailingRedirects(),
        } };
    }
};

pub fn parse(allocator: Allocator, input: []const u8) Error!List {
    if (std.mem.indexOfScalar(u8, input, 0) != null) return error.EmbeddedNul;
    var p: Parser = .{
        .a = allocator,
        .input = input,
        .lx = .{ .input = input },
        .buf = .{ null, null },
        .buflen = 0,
        .depth = 0,
    };
    const result = try p.list();
    if ((try p.peek()) != null) return error.UnexpectedToken;
    return result;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectErr(input: []const u8, expected: anyerror) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(expected, parse(arena.allocator(), input));
}

test "if / elif / else / fi" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const l = try parse(arena.allocator(), "if true; then echo a; elif false; then echo b; else echo c; fi");
    try testing.expectEqual(@as(usize, 1), l.len);
    const s = l[0].first.stages[0].if_stmt;
    try testing.expectEqual(@as(usize, 2), s.branches.len);
    try testing.expect(s.else_body != null);
    try testing.expectEqualStrings("true", s.branches[0].cond[0].first.stages[0].simple.words[0]);
}

test "while and until loops" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l1 = try parse(a, "while true; do echo x; done");
    try testing.expect(!l1[0].first.stages[0].while_stmt.until);
    const l2 = try parse(a, "until false; do echo y; done");
    try testing.expect(l2[0].first.stages[0].while_stmt.until);
}

test "for with and without word list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l1 = try parse(a, "for x in a b *.zig; do echo \"$x\"; done");
    const f1 = l1[0].first.stages[0].for_stmt;
    try testing.expectEqualStrings("x", f1.var_name);
    try testing.expectEqual(@as(usize, 3), f1.words.?.len);
    try testing.expectEqualStrings("*.zig", f1.words.?[2]);
    const l2 = try parse(a, "for x; do echo \"$x\"; done");
    try testing.expect(l2[0].first.stages[0].for_stmt.words == null);
    const l3 = try parse(a, "for x\ndo echo \"$x\"; done");
    try testing.expect(l3[0].first.stages[0].for_stmt.words == null);
}

test "case arms, optional paren, optional last ;;" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l1 = try parse(a, "case \"$x\" in a|b) echo 1;; *) echo 2;; esac");
    const c1 = l1[0].first.stages[0].case_stmt;
    try testing.expectEqual(@as(usize, 2), c1.arms.len);
    try testing.expectEqual(@as(usize, 2), c1.arms[0].patterns.len);
    try testing.expectEqual(@as(usize, 1), c1.arms[1].body.len);
    const l2 = try parse(a, "case $x in\n (a) echo 1\n (b) echo 2\nesac");
    const c2 = l2[0].first.stages[0].case_stmt;
    try testing.expectEqual(@as(usize, 2), c2.arms.len);
    try testing.expectEqual(@as(usize, 1), c2.arms[1].body.len);
}

test "function definitions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l1 = try parse(a, "greet() { echo \"$1\"; }");
    const f1 = l1[0].first.stages[0].func_def;
    try testing.expectEqualStrings("greet", f1.name);
    try testing.expect(f1.body.* == .brace_group);
    const l2 = try parse(a, "function helper() {\n return 0\n}");
    try testing.expectEqualStrings("helper", l2[0].first.stages[0].func_def.name);
    const l3 = try parse(a, "function helper2 { return 0; }");
    try testing.expectEqualStrings("helper2", l3[0].first.stages[0].func_def.name);
}

test "negated pipeline, redirect-only command, and compound redirect" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l1 = try parse(a, "! cmd1 |\ncmd2 &&\necho ok");
    try testing.expect(l1[0].first.negated);
    try testing.expectEqual(@as(usize, 2), l1[0].first.stages.len);
    try testing.expectEqual(@as(usize, 1), l1[0].rest.len);
    try testing.expectEqual(CondOp.and_if, l1[0].rest[0].op);
    const l2 = try parse(a, "if true; then echo hi; fi > out.txt");
    const r = l2[0].first.stages[0].if_stmt.redirects;
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqual(contracts.RedirectKind.out_trunc, r[0].kind);
    try testing.expectEqualStrings("out.txt", r[0].target_word.?);
    const l3 = try parse(a, "> empty.txt");
    try testing.expectEqual(@as(usize, 1), l3[0].first.stages[0].simple.redirects.len);
}

test "nested if inside for" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const l = try parse(arena.allocator(), "for x in a; do if true; then echo $x; fi; done");
    const f = l[0].first.stages[0].for_stmt;
    try testing.expect(f.body[0].first.stages[0] == .if_stmt);
}

test "negative syntax errors" {
    try expectErr("if true; then echo", error.ExpectedFi);
    try expectErr("if ; then echo hi; fi", error.ExpectedCommand);
    try expectErr("if true echo hi; fi", error.ExpectedThen);
    try expectErr("while true; do echo", error.ExpectedDone);
    try expectErr("case x in a) echo 1", error.ExpectedEsac);
    try expectErr("fi", error.UnexpectedToken);
    try expectErr("done", error.UnexpectedToken);
    try expectErr("echo hi; }", error.UnexpectedToken);
    try expectErr("for 1bad in a; do echo x; done", error.InvalidForName);
    try expectErr("1bad() { echo; }", error.InvalidFuncName);
    try expectErr("a; ;b", error.ExpectedCommand);
    try expectErr("echo ok |", error.ExpectedCommand);
    try expectErr("echo ok &&", error.ExpectedCommand);
    try expectErr("echo ok ||", error.ExpectedCommand);
    try expectErr("echo >", error.ExpectedRedirectTarget);
    try expectErr("foo() echo hi", error.ExpectedFuncBody);
    try expectErr("{ echo hi", error.ExpectedBraceClose);
    try expectErr("case x a) echo;; esac", error.ExpectedIn);
}
