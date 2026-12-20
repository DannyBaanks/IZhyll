//! Extended `[[ ... ]]` conditional evaluator, bounded linear-time Thompson NFA
//! regex engine, and safe non-word-splitting `$@`/`$*` vector expansion.
//! Uses raw `std.os.linux` syscalls directly — zero libc dependency.

const std = @import("std");
const linux = std.os.linux;
const glob = @import("glob.zig");
const test_expr = @import("test_expr.zig");

pub const Error = error{
    MissingClosingDoubleBracket,
    UnexpectedToken,
    ExpectedExpression,
    InvalidInteger,
    UnclosedParen,
    NestingTooDeep,
    InvalidRegex,
    RegexTooComplex,
    StepLimitExceeded,
    OutOfMemory,
};

const max_eval_depth: u32 = 32;
const max_regex_captures: usize = 16;
const max_regex_slots: usize = 2 * (1 + max_regex_captures); // group 0 + up to 16 captures
const max_regex_depth: u32 = 64;
const max_regex_insts: usize = 2048;
const max_regex_steps: usize = 2_000_000;
const unset_pc: u32 = std.math.maxInt(u32);
const unset_pos: u32 = std.math.maxInt(u32);

// ---------------------------------------------------------------------------
// Safe Bounded Regex Engine (Thompson NFA / Pike VM)
// ---------------------------------------------------------------------------

pub const RegexResult = struct {
    matched: bool,
    groups: [][]u8,

    pub fn deinit(self: *RegexResult, allocator: std.mem.Allocator) void {
        for (self.groups) |g| allocator.free(g);
        allocator.free(self.groups);
        self.groups = &.{};
        self.matched = false;
    }
};

const InstTag = enum {
    char,
    any,
    class,
    split,
    jmp,
    save,
    bol,
    eol,
    match,
};

const Inst = struct {
    tag: InstTag,
    byte: u8 = 0,
    class_idx: u32 = 0,
    slot: u32 = 0,
    out1: u32 = unset_pc,
    out2: u32 = unset_pc,
};

const PatchField = enum { out1, out2 };

const Patch = struct {
    pc: u32,
    field: PatchField,
};

const Frag = struct {
    start: u32,
    outs: std.ArrayList(Patch),

    fn deinit(self: *Frag, allocator: std.mem.Allocator) void {
        self.outs.deinit(allocator);
    }
};

const CharClass = struct {
    bits: [4]u64 = .{ 0, 0, 0, 0 },
    negated: bool = false,

    fn set(self: *CharClass, b: u8) void {
        self.bits[b >> 6] |= @as(u64, 1) << @as(u6, @intCast(b & 63));
    }

    fn setRange(self: *CharClass, lo: u8, hi: u8) void {
        var c: u16 = lo;
        while (c <= hi) : (c += 1) {
            self.set(@intCast(c));
        }
    }

    fn setDigit(self: *CharClass) void {
        self.setRange('0', '9');
    }

    fn setWord(self: *CharClass) void {
        self.setRange('a', 'z');
        self.setRange('A', 'Z');
        self.setRange('0', '9');
        self.set('_');
    }

    fn setSpace(self: *CharClass) void {
        self.set(' ');
        self.set('\t');
        self.set('\n');
        self.set('\r');
        self.set(0x0b);
        self.set(0x0c);
    }

    fn addClass(self: *CharClass, other: CharClass) void {
        for (&self.bits, other.bits) |*dst, src| {
            dst.* |= if (other.negated) ~src else src;
        }
    }

    fn matches(self: CharClass, b: u8) bool {
        const hit = (self.bits[b >> 6] & (@as(u64, 1) << @as(u6, @intCast(b & 63)))) != 0;
        return hit != self.negated;
    }
};

const Compiler = struct {
    allocator: std.mem.Allocator,
    pattern: []const u8,
    pos: usize = 0,
    depth: u32 = 0,
    num_captures: usize = 0,
    insts: std.ArrayList(Inst) = .empty,
    classes: std.ArrayList(CharClass) = .empty,

    fn deinit(self: *Compiler) void {
        self.insts.deinit(self.allocator);
        self.classes.deinit(self.allocator);
    }

    fn peek(self: *const Compiler) ?u8 {
        if (self.pos < self.pattern.len) return self.pattern[self.pos];
        return null;
    }

    fn emit(self: *Compiler, inst: Inst) Error!u32 {
        if (self.insts.items.len >= max_regex_insts) return Error.RegexTooComplex;
        const pc: u32 = @intCast(self.insts.items.len);
        try self.insts.append(self.allocator, inst);
        return pc;
    }

    fn emitClass(self: *Compiler, cls: CharClass) Error!u32 {
        const idx: u32 = @intCast(self.classes.items.len);
        try self.classes.append(self.allocator, cls);
        return self.emit(.{ .tag = .class, .class_idx = idx });
    }

    fn singleOutFrag(self: *Compiler, pc: u32, field: PatchField) Error!Frag {
        var outs: std.ArrayList(Patch) = .empty;
        errdefer outs.deinit(self.allocator);
        try outs.append(self.allocator, .{ .pc = pc, .field = field });
        return .{ .start = pc, .outs = outs };
    }

    fn emptyFrag(self: *Compiler) Error!Frag {
        const pc = try self.emit(.{ .tag = .jmp });
        return self.singleOutFrag(pc, .out1);
    }

    fn patch(self: *Compiler, outs: []const Patch, target: u32) void {
        for (outs) |p| {
            switch (p.field) {
                .out1 => self.insts.items[p.pc].out1 = target,
                .out2 => self.insts.items[p.pc].out2 = target,
            }
        }
    }

    fn parseAlternation(self: *Compiler) Error!Frag {
        var lhs = try self.parseConcat();
        errdefer lhs.deinit(self.allocator);

        while (self.peek()) |c| {
            if (c != '|') break;
            self.pos += 1;
            var rhs = try self.parseConcat();
            errdefer rhs.deinit(self.allocator);

            const split_pc = try self.emit(.{
                .tag = .split,
                .out1 = lhs.start,
                .out2 = rhs.start,
            });
            try lhs.outs.appendSlice(self.allocator, rhs.outs.items);
            rhs.deinit(self.allocator);
            lhs.start = split_pc;
        }
        return lhs;
    }

    fn parseConcat(self: *Compiler) Error!Frag {
        var has_any = false;
        var acc: Frag = undefined;
        errdefer if (has_any) acc.deinit(self.allocator);

        while (self.peek()) |c| {
            if (c == '|' or c == ')') break;
            var next = try self.parseQuantified();
            if (!has_any) {
                acc = next;
                has_any = true;
            } else {
                errdefer next.deinit(self.allocator);
                self.patch(acc.outs.items, next.start);
                acc.outs.deinit(self.allocator);
                acc.outs = next.outs;
            }
        }
        if (!has_any) return self.emptyFrag();
        return acc;
    }

    fn parseQuantified(self: *Compiler) Error!Frag {
        var atom = try self.parseAtom();
        errdefer atom.deinit(self.allocator);

        if (self.peek()) |q| {
            switch (q) {
                '*' => {
                    self.pos += 1;
                    try self.rejectDoubleQuantifier();
                    const split_pc = try self.emit(.{ .tag = .split, .out1 = atom.start });
                    self.patch(atom.outs.items, split_pc);
                    atom.deinit(self.allocator);
                    return self.singleOutFrag(split_pc, .out2);
                },
                '+' => {
                    self.pos += 1;
                    try self.rejectDoubleQuantifier();
                    const split_pc = try self.emit(.{ .tag = .split, .out1 = atom.start });
                    self.patch(atom.outs.items, split_pc);
                    const start = atom.start;
                    atom.deinit(self.allocator);
                    var frag = try self.singleOutFrag(split_pc, .out2);
                    frag.start = start;
                    return frag;
                },
                '?' => {
                    self.pos += 1;
                    try self.rejectDoubleQuantifier();
                    const split_pc = try self.emit(.{ .tag = .split, .out1 = atom.start });
                    try atom.outs.append(self.allocator, .{ .pc = split_pc, .field = .out2 });
                    atom.start = split_pc;
                    return atom;
                },
                else => {},
            }
        }
        return atom;
    }

    fn rejectDoubleQuantifier(self: *const Compiler) Error!void {
        if (self.peek()) |next| {
            if (next == '*' or next == '+' or next == '?') return Error.InvalidRegex;
        }
    }

    fn parseAtom(self: *Compiler) Error!Frag {
        const c = self.peek() orelse return Error.InvalidRegex;
        switch (c) {
            '^' => {
                self.pos += 1;
                const pc = try self.emit(.{ .tag = .bol });
                return self.singleOutFrag(pc, .out1);
            },
            '$' => {
                self.pos += 1;
                const pc = try self.emit(.{ .tag = .eol });
                return self.singleOutFrag(pc, .out1);
            },
            '.' => {
                self.pos += 1;
                const pc = try self.emit(.{ .tag = .any });
                return self.singleOutFrag(pc, .out1);
            },
            '(' => {
                self.pos += 1;
                self.depth += 1;
                defer self.depth -= 1;
                if (self.depth > max_regex_depth) return Error.NestingTooDeep;

                var cap_idx: ?usize = null;
                if (self.num_captures < max_regex_captures) {
                    self.num_captures += 1;
                    cap_idx = self.num_captures;
                }

                var inner = try self.parseAlternation();
                errdefer inner.deinit(self.allocator);
                const close = self.peek() orelse return Error.UnclosedParen;
                if (close != ')') return Error.UnclosedParen;
                self.pos += 1;

                if (cap_idx) |g| {
                    const save_start = try self.emit(.{
                        .tag = .save,
                        .slot = @intCast(g * 2),
                        .out1 = inner.start,
                    });
                    const save_end = try self.emit(.{
                        .tag = .save,
                        .slot = @intCast(g * 2 + 1),
                    });
                    self.patch(inner.outs.items, save_end);
                    inner.deinit(self.allocator);
                    var wrapped = try self.singleOutFrag(save_end, .out1);
                    wrapped.start = save_start;
                    return wrapped;
                }
                return inner;
            },
            '[' => return self.parseCharClass(),
            '\\' => return self.parseEscapeAtom(),
            '*', '+', '?', ')' => return Error.InvalidRegex,
            else => {
                self.pos += 1;
                const pc = try self.emit(.{ .tag = .char, .byte = c });
                return self.singleOutFrag(pc, .out1);
            },
        }
    }

    fn parseEscapeClass(c: u8) ?CharClass {
        var cls: CharClass = .{};
        switch (c) {
            'd' => cls.setDigit(),
            'D' => {
                cls.setDigit();
                cls.negated = true;
            },
            'w' => cls.setWord(),
            'W' => {
                cls.setWord();
                cls.negated = true;
            },
            's' => cls.setSpace(),
            'S' => {
                cls.setSpace();
                cls.negated = true;
            },
            else => return null,
        }
        return cls;
    }

    fn parseEscapeLiteral(c: u8) u8 {
        return switch (c) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            else => c,
        };
    }

    fn parseEscapeAtom(self: *Compiler) Error!Frag {
        self.pos += 1; // skip '\\'
        const esc = self.peek() orelse return Error.InvalidRegex;
        self.pos += 1;
        if (parseEscapeClass(esc)) |cls| {
            const pc = try self.emitClass(cls);
            return self.singleOutFrag(pc, .out1);
        }
        const pc = try self.emit(.{ .tag = .char, .byte = parseEscapeLiteral(esc) });
        return self.singleOutFrag(pc, .out1);
    }

    fn parseClassItem(self: *Compiler) Error!union(enum) { byte: u8, class: CharClass } {
        const c = self.peek() orelse return Error.InvalidRegex;
        self.pos += 1;
        if (c == '\\') {
            const esc = self.peek() orelse return Error.InvalidRegex;
            self.pos += 1;
            if (parseEscapeClass(esc)) |cls| return .{ .class = cls };
            return .{ .byte = parseEscapeLiteral(esc) };
        }
        return .{ .byte = c };
    }

    fn parseCharClass(self: *Compiler) Error!Frag {
        self.pos += 1; // skip '['
        var cls: CharClass = .{};
        if (self.peek()) |c| {
            if (c == '^') {
                cls.negated = true;
                self.pos += 1;
            }
        }
        var first = true;
        while (true) {
            const c = self.peek() orelse return Error.InvalidRegex;
            if (c == ']' and !first) {
                self.pos += 1;
                break;
            }
            first = false;
            const item = try self.parseClassItem();
            switch (item) {
                .class => |sub| cls.addClass(sub),
                .byte => |lo| {
                    if (self.pos + 1 < self.pattern.len and
                        self.pattern[self.pos] == '-' and
                        self.pattern[self.pos + 1] != ']')
                    {
                        self.pos += 1; // skip '-'
                        const hi_item = try self.parseClassItem();
                        switch (hi_item) {
                            .byte => |hi| {
                                if (lo > hi) return Error.InvalidRegex;
                                cls.setRange(lo, hi);
                            },
                            .class => |sub| {
                                cls.set(lo);
                                cls.set('-');
                                cls.addClass(sub);
                            },
                        }
                    } else {
                        cls.set(lo);
                    }
                },
            }
        }
        const pc = try self.emitClass(cls);
        return self.singleOutFrag(pc, .out1);
    }

    /// Compiles an unanchored substring regex: non-greedy prefix `.*?` followed
    /// by capture group 0 around `pattern`.
    fn compile(self: *Compiler) Error!u32 {
        const prefix_split = try self.emit(.{ .tag = .split });
        const save_start = try self.emit(.{ .tag = .save, .slot = 0 });
        var body = try self.parseAlternation();
        defer body.deinit(self.allocator);
        if (self.pos != self.pattern.len) return Error.UnexpectedToken;

        const save_end = try self.emit(.{ .tag = .save, .slot = 1 });
        const match_pc = try self.emit(.{ .tag = .match });
        const prefix_any = try self.emit(.{ .tag = .any });
        const prefix_jmp = try self.emit(.{ .tag = .jmp, .out1 = prefix_split });

        self.insts.items[prefix_split].out1 = save_start;
        self.insts.items[prefix_split].out2 = prefix_any;
        self.insts.items[save_start].out1 = body.start;
        self.patch(body.outs.items, save_end);
        self.insts.items[save_end].out1 = match_pc;
        self.insts.items[prefix_any].out1 = prefix_jmp;

        return prefix_split;
    }
};

const Thread = struct {
    pc: u32,
    saved: [max_regex_slots]u32,
};

fn initSaved() [max_regex_slots]u32 {
    return [_]u32{unset_pos} ** max_regex_slots;
}

fn addThread(
    allocator: std.mem.Allocator,
    insts: []const Inst,
    list: *std.ArrayList(Thread),
    stack: *std.ArrayList(Thread),
    last_list: []u64,
    gen: u64,
    start_pc: u32,
    start_saved: [max_regex_slots]u32,
    pos: u32,
    text_len: usize,
    steps: *usize,
) Error!void {
    stack.clearRetainingCapacity();
    try stack.append(allocator, .{ .pc = start_pc, .saved = start_saved });

    while (stack.pop()) |frame| {
        steps.* += 1;
        if (steps.* > max_regex_steps) return Error.StepLimitExceeded;

        const pc = frame.pc;
        if (pc == unset_pc) continue;
        if (last_list[pc] == gen) continue;
        last_list[pc] = gen;

        const inst = insts[pc];
        switch (inst.tag) {
            .jmp => {
                try stack.append(allocator, .{ .pc = inst.out1, .saved = frame.saved });
            },
            .split => {
                // Push out2 first so LIFO pops out1 first (leftmost-first priority).
                try stack.append(allocator, .{ .pc = inst.out2, .saved = frame.saved });
                try stack.append(allocator, .{ .pc = inst.out1, .saved = frame.saved });
            },
            .save => {
                var updated = frame.saved;
                if (inst.slot < max_regex_slots) updated[inst.slot] = pos;
                try stack.append(allocator, .{ .pc = inst.out1, .saved = updated });
            },
            .bol => {
                if (pos == 0) {
                    try stack.append(allocator, .{ .pc = inst.out1, .saved = frame.saved });
                }
            },
            .eol => {
                if (@as(usize, pos) == text_len) {
                    try stack.append(allocator, .{ .pc = inst.out1, .saved = frame.saved });
                }
            },
            .char, .any, .class, .match => {
                try list.append(allocator, .{ .pc = pc, .saved = frame.saved });
            },
        }
    }
}

/// Linear-time bounded-step Thompson NFA (Pike VM) regex matcher.
/// Performs unanchored substring search by default (matching `[[ $s =~ pat ]]`).
pub fn regexMatch(allocator: std.mem.Allocator, pattern: []const u8, text: []const u8) Error!RegexResult {
    if (text.len >= unset_pos) return Error.RegexTooComplex;

    var comp = Compiler{ .allocator = allocator, .pattern = pattern };
    defer comp.deinit();
    const start_pc = try comp.compile();

    const insts = comp.insts.items;
    const classes = comp.classes.items;

    const last_list = try allocator.alloc(u64, insts.len);
    defer allocator.free(last_list);
    @memset(last_list, 0);

    var curr: std.ArrayList(Thread) = .empty;
    defer curr.deinit(allocator);
    var next: std.ArrayList(Thread) = .empty;
    defer next.deinit(allocator);
    var stack: std.ArrayList(Thread) = .empty;
    defer stack.deinit(allocator);

    var gen: u64 = 1;
    var steps: usize = 0;

    try addThread(allocator, insts, &curr, &stack, last_list, gen, start_pc, initSaved(), 0, text.len, &steps);

    var has_match = false;
    var best_saved = initSaved();

    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        gen += 1;
        next.clearRetainingCapacity();

        for (curr.items) |t| {
            steps += 1;
            if (steps > max_regex_steps) return Error.StepLimitExceeded;

            const inst = insts[t.pc];
            switch (inst.tag) {
                .match => {
                    has_match = true;
                    best_saved = t.saved;
                    // Discard lower-priority threads (including later unanchored starts).
                    break;
                },
                .char => {
                    if (i < text.len and text[i] == inst.byte) {
                        try addThread(allocator, insts, &next, &stack, last_list, gen, inst.out1, t.saved, @intCast(i + 1), text.len, &steps);
                    }
                },
                .any => {
                    if (i < text.len) {
                        try addThread(allocator, insts, &next, &stack, last_list, gen, inst.out1, t.saved, @intCast(i + 1), text.len, &steps);
                    }
                },
                .class => {
                    if (i < text.len and classes[inst.class_idx].matches(text[i])) {
                        try addThread(allocator, insts, &next, &stack, last_list, gen, inst.out1, t.saved, @intCast(i + 1), text.len, &steps);
                    }
                },
                else => unreachable,
            }
        }

        const tmp = curr;
        curr = next;
        next = tmp;
        if (curr.items.len == 0) break;
    }

    if (!has_match) {
        return .{ .matched = false, .groups = &.{} };
    }

    const total_groups = 1 + comp.num_captures;
    const groups = try allocator.alloc([]u8, total_groups);
    var filled: usize = 0;
    errdefer {
        for (groups[0..filled]) |g| allocator.free(g);
        allocator.free(groups);
    }

    for (0..total_groups) |g| {
        const s = best_saved[g * 2];
        const e = best_saved[g * 2 + 1];
        if (s != unset_pos and e != unset_pos and s <= e and e <= text.len) {
            groups[g] = try allocator.dupe(u8, text[s..e]);
        } else {
            groups[g] = try allocator.dupe(u8, "");
        }
        filled += 1;
    }

    return .{ .matched = true, .groups = groups };
}

// ---------------------------------------------------------------------------
// Extended `[[ ... ]]` Conditional Evaluator
// ---------------------------------------------------------------------------

pub const EvalContext = struct {
    var_exists: ?*const fn (ctx: ?*anyopaque, name: []const u8) bool = null,
    ctx: ?*anyopaque = null,
};

pub const EvalResult = struct {
    matched: bool,
    rematch: [][]u8,

    pub fn deinit(self: *EvalResult, allocator: std.mem.Allocator) void {
        for (self.rematch) |g| allocator.free(g);
        allocator.free(self.rematch);
        self.rematch = &.{};
        self.matched = false;
    }
};

pub const Token = struct {
    value: [:0]const u8,
    quoted: bool = false,
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isUnquoted(tok: Token, lit: []const u8) bool {
    return !tok.quoted and eql(tok.value, lit);
}

fn isUnaryOp(tok: Token) bool {
    if (tok.quoted) return false;
    const ops = [_][]const u8{ "-z", "-n", "-e", "-f", "-d", "-L", "-h", "-s", "-r", "-w", "-x", "-v" };
    for (ops) |o| {
        if (eql(tok.value, o)) return true;
    }
    return false;
}

fn isBinaryOp(tok: Token) bool {
    if (tok.quoted) return false;
    const ops = [_][]const u8{
        "==",  "=",   "!=",  "=~",  "<",   ">",
        "-eq", "-ne", "-lt", "-le", "-gt", "-ge",
        "-nt", "-ot", "-ef",
    };
    for (ops) |o| {
        if (eql(tok.value, o)) return true;
    }
    return false;
}

fn isTestExprBinaryStr(op: []const u8) bool {
    const ops = [_][]const u8{ "=", "==", "!=", "-eq", "-ne", "-lt", "-le", "-gt", "-ge" };
    for (ops) |o| {
        if (eql(op, o)) return true;
    }
    return false;
}

fn statxPath(path: [:0]const u8, flags: u32) ?linux.Statx {
    var stx: linux.Statx = undefined;
    const mask: linux.STATX = .{
        .TYPE = true,
        .MODE = true,
        .SIZE = true,
        .MTIME = true,
        .INO = true,
    };
    const rc = linux.statx(linux.AT.FDCWD, path, flags, mask, &stx);
    if (linux.errno(rc) != .SUCCESS) return null;
    return stx;
}

fn mapTestExprError(err: test_expr.Error) Error {
    return switch (err) {
        test_expr.Error.MissingClosingBracket => Error.MissingClosingDoubleBracket,
        test_expr.Error.UnexpectedToken => Error.UnexpectedToken,
        test_expr.Error.ExpectedExpression => Error.ExpectedExpression,
        test_expr.Error.InvalidInteger => Error.InvalidInteger,
        test_expr.Error.UnclosedParen => Error.UnclosedParen,
        test_expr.Error.NestingTooDeep => Error.NestingTooDeep,
    };
}

fn evalUnary(op: [:0]const u8, arg: [:0]const u8, eval_ctx: EvalContext) Error!bool {
    if (eql(op, "-v")) {
        if (eval_ctx.var_exists) |f| return f(eval_ctx.ctx, arg);
        return false;
    }
    if (!isTestExprBinaryStr(arg)) {
        return test_expr.evaluate(&.{ op, arg }, false) catch |e| mapTestExprError(e);
    }
    if (eql(op, "-z")) return arg.len == 0;
    if (eql(op, "-n")) return arg.len > 0;
    if (eql(op, "-e")) return statxPath(arg, 0) != null;
    if (eql(op, "-f")) {
        const stx = statxPath(arg, 0) orelse return false;
        return (stx.mode & linux.S.IFMT) == linux.S.IFREG;
    }
    if (eql(op, "-d")) {
        const stx = statxPath(arg, 0) orelse return false;
        return (stx.mode & linux.S.IFMT) == linux.S.IFDIR;
    }
    if (eql(op, "-L") or eql(op, "-h")) {
        const stx = statxPath(arg, linux.AT.SYMLINK_NOFOLLOW) orelse return false;
        return (stx.mode & linux.S.IFMT) == linux.S.IFLNK;
    }
    if (eql(op, "-s")) {
        const stx = statxPath(arg, 0) orelse return false;
        return stx.size > 0;
    }
    if (eql(op, "-r")) return linux.errno(linux.access(arg, linux.R_OK)) == .SUCCESS;
    if (eql(op, "-w")) return linux.errno(linux.access(arg, linux.W_OK)) == .SUCCESS;
    if (eql(op, "-x")) return linux.errno(linux.access(arg, linux.X_OK)) == .SUCCESS;
    return Error.ExpectedExpression;
}

fn matchGlobOrLiteral(allocator: std.mem.Allocator, lhs: []const u8, rhs: Token) Error!bool {
    if (rhs.quoted) return eql(lhs, rhs.value);
    const atoms = try glob.atomsFromRaw(allocator, rhs.value);
    defer allocator.free(atoms);
    return glob.matchPattern(atoms, lhs);
}

fn compareMtime(a: linux.statx_timestamp, b: linux.statx_timestamp) std.math.Order {
    if (a.sec < b.sec) return .lt;
    if (a.sec > b.sec) return .gt;
    if (a.nsec < b.nsec) return .lt;
    if (a.nsec > b.nsec) return .gt;
    return .eq;
}

const ExtParser = struct {
    allocator: std.mem.Allocator,
    tokens: []const Token,
    eval_ctx: EvalContext,
    pos: usize = 0,
    depth: u32 = 0,
    rematch: [][]u8 = &.{},

    fn clearRematch(self: *ExtParser) void {
        if (self.rematch.len > 0) {
            for (self.rematch) |g| self.allocator.free(g);
            self.allocator.free(self.rematch);
            self.rematch = &.{};
        }
    }

    fn peek(self: *const ExtParser) ?Token {
        if (self.pos < self.tokens.len) return self.tokens[self.pos];
        return null;
    }

    fn parseOr(self: *ExtParser, should_eval: bool) Error!bool {
        var result = try self.parseAnd(should_eval);
        while (self.peek()) |t| {
            if (!isUnquoted(t, "||")) break;
            self.pos += 1;
            const rhs = try self.parseAnd(should_eval and !result);
            result = result or rhs;
        }
        return result;
    }

    fn parseAnd(self: *ExtParser, should_eval: bool) Error!bool {
        var result = try self.parseNot(should_eval);
        while (self.peek()) |t| {
            if (!isUnquoted(t, "&&")) break;
            self.pos += 1;
            const rhs = try self.parseNot(should_eval and result);
            result = result and rhs;
        }
        return result;
    }

    fn parseNot(self: *ExtParser, should_eval: bool) Error!bool {
        if (self.peek()) |t| {
            if (isUnquoted(t, "!") and self.pos + 1 < self.tokens.len) {
                self.pos += 1;
                self.depth += 1;
                defer self.depth -= 1;
                if (self.depth > max_eval_depth) return Error.NestingTooDeep;
                const val = try self.parseNot(should_eval);
                return if (should_eval) !val else false;
            }
        }
        return self.parsePrimary(should_eval);
    }

    fn parsePrimary(self: *ExtParser, should_eval: bool) Error!bool {
        const tok = self.peek() orelse return Error.ExpectedExpression;
        self.pos += 1;

        // Binary operator takes priority over unary when next token is an unquoted binary op.
        if (self.peek()) |next| {
            if (isBinaryOp(next)) {
                self.pos += 1;
                const rhs = self.peek() orelse return Error.ExpectedExpression;
                self.pos += 1;
                if (!should_eval) return false;
                return self.evalBinary(tok, next.value, rhs);
            }
        }

        if (isUnquoted(tok, "(")) {
            self.depth += 1;
            defer self.depth -= 1;
            if (self.depth > max_eval_depth) return Error.NestingTooDeep;
            const inner = try self.parseOr(should_eval);
            const close = self.peek() orelse return Error.UnclosedParen;
            if (!isUnquoted(close, ")")) return Error.UnclosedParen;
            self.pos += 1;
            return inner;
        }

        if (isUnaryOp(tok)) {
            if (self.peek()) |arg| {
                self.pos += 1;
                if (!should_eval) return false;
                return evalUnary(tok.value, arg.value, self.eval_ctx);
            }
            return if (should_eval) tok.value.len > 0 else false;
        }

        if (isBinaryOp(tok)) return Error.ExpectedExpression;
        return if (should_eval) tok.value.len > 0 else false;
    }

    fn evalBinary(self: *ExtParser, lhs: Token, op: [:0]const u8, rhs: Token) Error!bool {
        if (eql(op, "==") or eql(op, "=")) {
            return matchGlobOrLiteral(self.allocator, lhs.value, rhs);
        }
        if (eql(op, "!=")) {
            return !(try matchGlobOrLiteral(self.allocator, lhs.value, rhs));
        }
        if (eql(op, "=~")) {
            var res = try regexMatch(self.allocator, rhs.value, lhs.value);
            self.clearRematch();
            if (res.matched) {
                self.rematch = res.groups;
                res.groups = &.{};
                return true;
            }
            res.deinit(self.allocator);
            return false;
        }
        if (eql(op, "<")) return std.mem.order(u8, lhs.value, rhs.value) == .lt;
        if (eql(op, ">")) return std.mem.order(u8, lhs.value, rhs.value) == .gt;

        if (eql(op, "-nt")) {
            const sa = statxPath(lhs.value, 0) orelse return false;
            const sb = statxPath(rhs.value, 0) orelse return true;
            return compareMtime(sa.mtime, sb.mtime) == .gt;
        }
        if (eql(op, "-ot")) {
            const sb = statxPath(rhs.value, 0) orelse return false;
            const sa = statxPath(lhs.value, 0) orelse return true;
            return compareMtime(sa.mtime, sb.mtime) == .lt;
        }
        if (eql(op, "-ef")) {
            const sa = statxPath(lhs.value, 0) orelse return false;
            const sb = statxPath(rhs.value, 0) orelse return false;
            return sa.dev_major == sb.dev_major and sa.dev_minor == sb.dev_minor and sa.ino == sb.ino;
        }

        // Integer comparisons: delegate to test_expr when lhs cannot be misparsed as `!`.
        if (eql(lhs.value, "!")) return Error.InvalidInteger;
        return test_expr.evaluate(&.{ lhs.value, op, rhs.value }, false) catch |e| mapTestExprError(e);
    }
};

/// Evaluates tokens inside `[[ ... ]]`. Caller must have already stripped the
/// opening `[[`; the trailing unquoted `]]` MUST be present and is stripped,
/// returning `error.MissingClosingDoubleBracket` if absent.
pub fn evaluateExtended(allocator: std.mem.Allocator, tokens: []const Token, eval_ctx: EvalContext) Error!EvalResult {
    if (tokens.len == 0 or !isUnquoted(tokens[tokens.len - 1], "]]")) {
        return Error.MissingClosingDoubleBracket;
    }
    const inner = tokens[0 .. tokens.len - 1];
    if (inner.len == 0) {
        return .{ .matched = false, .rematch = &.{} };
    }
    if (inner.len == 1) {
        if (isBinaryOp(inner[0]) or isUnquoted(inner[0], "(") or isUnquoted(inner[0], ")")) {
            return Error.ExpectedExpression;
        }
        return .{ .matched = inner[0].value.len > 0, .rematch = &.{} };
    }

    var p = ExtParser{
        .allocator = allocator,
        .tokens = inner,
        .eval_ctx = eval_ctx,
    };
    errdefer p.clearRematch();

    const matched = try p.parseOr(true);
    if (p.pos != inner.len) return Error.UnexpectedToken;

    const rematch = p.rematch;
    p.rematch = &.{};
    return .{ .matched = matched, .rematch = rematch };
}

// ---------------------------------------------------------------------------
// Safe Non-Word-Splitting `$@` / `$*` Vector Expansion
// ---------------------------------------------------------------------------

pub const ExpandedArg = struct {
    value: []u8,
    quoted: bool,
};

pub fn freeExpandedArgs(allocator: std.mem.Allocator, args: []ExpandedArg) void {
    for (args) |a| allocator.free(a.value);
    allocator.free(args);
}

const VectorKind = enum { at, star };

const VectorSplit = struct {
    prefix: []u8,
    suffix: []u8,
    kind: VectorKind,
    quoted: bool,

    fn deinit(self: *VectorSplit, allocator: std.mem.Allocator) void {
        allocator.free(self.prefix);
        allocator.free(self.suffix);
    }
};

fn parseVectorWord(allocator: std.mem.Allocator, raw_word: []const u8) Error!?VectorSplit {
    var prefix: std.ArrayList(u8) = .empty;
    errdefer prefix.deinit(allocator);
    var suffix: std.ArrayList(u8) = .empty;
    errdefer suffix.deinit(allocator);

    var found: ?struct { kind: VectorKind, quoted: bool } = null;
    var in_single = false;
    var in_double = false;
    var i: usize = 0;

    while (i < raw_word.len) : (i += 1) {
        const c = raw_word[i];
        const target = if (found == null) &prefix else &suffix;

        if (in_single) {
            if (c == '\'') {
                in_single = false;
            } else {
                try target.append(allocator, c);
            }
            continue;
        }

        if (c == '\\' and i + 1 < raw_word.len) {
            const next = raw_word[i + 1];
            if (!in_double or next == '"' or next == '\\' or next == '$' or next == '`') {
                i += 1;
                try target.append(allocator, next);
                continue;
            }
        }

        if (c == '\'' and !in_double) {
            in_single = true;
            continue;
        }
        if (c == '"') {
            in_double = !in_double;
            continue;
        }

        if (found == null and c == '$' and i + 1 < raw_word.len) {
            const next = raw_word[i + 1];
            if (next == '@' or next == '*') {
                found = .{
                    .kind = if (next == '@') .at else .star,
                    .quoted = in_double,
                };
                i += 1;
                continue;
            }
        }

        try target.append(allocator, c);
    }

    const info = found orelse {
        prefix.deinit(allocator);
        suffix.deinit(allocator);
        return null;
    };

    const p = try prefix.toOwnedSlice(allocator);
    errdefer allocator.free(p);
    const s = try suffix.toOwnedSlice(allocator);
    return .{
        .prefix = p,
        .suffix = s,
        .kind = info.kind,
        .quoted = info.quoted,
    };
}

/// Expands `$@`, `"$@"`, `$*`, `"$*"` (with optional prefix/suffix) without
/// unsafe word-splitting. Returns `null` when `raw_word` is not a vector form.
pub fn expandPositionalVector(
    allocator: std.mem.Allocator,
    raw_word: []const u8,
    positional: []const []const u8,
    ifs: []const u8,
) Error!?[]ExpandedArg {
    var split = (try parseVectorWord(allocator, raw_word)) orelse return null;
    defer split.deinit(allocator);

    // Quoted `"$*"` joins all positional parameters into a single quoted arg.
    if (split.kind == .star and split.quoted) {
        const sep: u8 = if (ifs.len > 0) ifs[0] else ' ';
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        try buf.appendSlice(allocator, split.prefix);
        for (positional, 0..) |arg, idx| {
            if (idx > 0) try buf.append(allocator, sep);
            try buf.appendSlice(allocator, arg);
        }
        try buf.appendSlice(allocator, split.suffix);

        const out = try allocator.alloc(ExpandedArg, 1);
        out[0] = .{
            .value = try buf.toOwnedSlice(allocator),
            .quoted = true,
        };
        return out;
    }

    // `"$@"`, `$@`, and unquoted `$*` preserve exact element boundaries (zero word-splitting).
    if (positional.len == 0) {
        if (split.prefix.len == 0 and split.suffix.len == 0) {
            return try allocator.alloc(ExpandedArg, 0);
        }
        const out = try allocator.alloc(ExpandedArg, 1);
        errdefer allocator.free(out);
        out[0] = .{
            .value = try std.mem.concat(allocator, u8, &.{ split.prefix, split.suffix }),
            .quoted = split.quoted,
        };
        return out;
    }

    const out = try allocator.alloc(ExpandedArg, positional.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |a| allocator.free(a.value);
        allocator.free(out);
    }

    for (positional, 0..) |arg, idx| {
        const is_first = idx == 0;
        const is_last = idx == positional.len - 1;
        const p: []const u8 = if (is_first) split.prefix else "";
        const s: []const u8 = if (is_last) split.suffix else "";
        out[idx] = .{
            .value = try std.mem.concat(allocator, u8, &.{ p, arg, s }),
            .quoted = split.quoted,
        };
        filled += 1;
    }

    return out;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn mkTok(value: [:0]const u8) Token {
    return .{ .value = value, .quoted = false };
}

fn mkQTok(value: [:0]const u8) Token {
    return .{ .value = value, .quoted = true };
}

const TestVarTable = struct {
    vars: []const []const u8,
    calls: usize = 0,

    fn exists(ctx: ?*anyopaque, name: []const u8) bool {
        const self: *TestVarTable = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        for (self.vars) |v| {
            if (eql(v, name)) return true;
        }
        return false;
    }
};

test "evaluateExtended precedence and short-circuiting" {
    const a = testing.allocator;

    // Missing closing ]]
    try testing.expectError(Error.MissingClosingDoubleBracket, evaluateExtended(a, &.{ mkTok("a"), mkTok("=="), mkTok("a") }, .{}));
    try testing.expectError(Error.MissingClosingDoubleBracket, evaluateExtended(a, &.{}, .{}));
    try testing.expectError(Error.MissingClosingDoubleBracket, evaluateExtended(a, &.{mkQTok("]]")}, .{}));

    // Empty [[ ]]
    var empty_res = try evaluateExtended(a, &.{mkTok("]]")}, .{});
    defer empty_res.deinit(a);
    try testing.expect(!empty_res.matched);

    // Precedence: ! > && > || and ( ... )
    var r1 = try evaluateExtended(a, &.{
        mkTok("a"),  mkTok("=="), mkTok("b"),  mkTok("||"),
        mkTok("c"),  mkTok("=="), mkTok("c"),  mkTok("&&"),
        mkTok("!"),  mkTok("d"),  mkTok("=="), mkTok("e"),
        mkTok("]]"),
    }, .{});
    defer r1.deinit(a);
    try testing.expect(r1.matched);

    var r2 = try evaluateExtended(a, &.{
        mkTok("("),  mkTok("a"), mkTok("=="), mkTok("b"), mkTok("||"), mkTok("c"), mkTok("=="), mkTok("c"), mkTok(")"),
        mkTok("&&"), mkTok("d"), mkTok("=="), mkTok("e"), mkTok("]]"),
    }, .{});
    defer r2.deinit(a);
    try testing.expect(!r2.matched);

    // Short-circuit: && skips RHS when LHS is false
    var vars = TestVarTable{ .vars = &.{"FOO"} };
    const ctx = EvalContext{ .var_exists = TestVarTable.exists, .ctx = &vars };
    var sc_and = try evaluateExtended(a, &.{
        mkTok("x"), mkTok("=="), mkTok("y"), mkTok("&&"), mkTok("-v"), mkTok("FOO"), mkTok("]]"),
    }, ctx);
    defer sc_and.deinit(a);
    try testing.expect(!sc_and.matched);
    try testing.expectEqual(@as(usize, 0), vars.calls);

    // Short-circuit: || skips RHS when LHS is true
    var sc_or = try evaluateExtended(a, &.{
        mkTok("x"), mkTok("=="), mkTok("x"), mkTok("||"), mkTok("-v"), mkTok("FOO"), mkTok("]]"),
    }, ctx);
    defer sc_or.deinit(a);
    try testing.expect(sc_or.matched);
    try testing.expectEqual(@as(usize, 0), vars.calls);

    // Single token semantics
    var s1 = try evaluateExtended(a, &.{ mkTok("hello"), mkTok("]]") }, .{});
    defer s1.deinit(a);
    try testing.expect(s1.matched);
    var s2 = try evaluateExtended(a, &.{ mkTok(""), mkTok("]]") }, .{});
    defer s2.deinit(a);
    try testing.expect(!s2.matched);
}

test "evaluateExtended glob matching respects RHS quoting" {
    const a = testing.allocator;

    var g1 = try evaluateExtended(a, &.{ mkTok("foo.zig"), mkTok("=="), mkTok("*.zig"), mkTok("]]") }, .{});
    defer g1.deinit(a);
    try testing.expect(g1.matched);

    var g2 = try evaluateExtended(a, &.{ mkTok("foo.zig"), mkTok("=="), mkQTok("*.zig"), mkTok("]]") }, .{});
    defer g2.deinit(a);
    try testing.expect(!g2.matched);

    var g3 = try evaluateExtended(a, &.{ mkTok("*.zig"), mkTok("="), mkQTok("*.zig"), mkTok("]]") }, .{});
    defer g3.deinit(a);
    try testing.expect(g3.matched);

    var g4 = try evaluateExtended(a, &.{ mkTok("bar.txt"), mkTok("!="), mkTok("*.zig"), mkTok("]]") }, .{});
    defer g4.deinit(a);
    try testing.expect(g4.matched);

    var g5 = try evaluateExtended(a, &.{ mkTok("bar.txt"), mkTok("!="), mkQTok("*.zig"), mkTok("]]") }, .{});
    defer g5.deinit(a);
    try testing.expect(g5.matched);
}

test "regexMatch and evaluateExtended =~ captures, classes, alternation, ReDoS guard" {
    const a = testing.allocator;

    // Version capture via [[ ... =~ ... ]]
    var v = try evaluateExtended(a, &.{
        mkQTok("v2.14.0"),
        mkTok("=~"),
        mkTok("^v([0-9]+)\\.([0-9]+)\\.([0-9]+)$"),
        mkTok("]]"),
    }, .{});
    defer v.deinit(a);
    try testing.expect(v.matched);
    try testing.expectEqual(@as(usize, 4), v.rematch.len);
    try testing.expectEqualStrings("v2.14.0", v.rematch[0]);
    try testing.expectEqualStrings("2", v.rematch[1]);
    try testing.expectEqualStrings("14", v.rematch[2]);
    try testing.expectEqualStrings("0", v.rematch[3]);

    // Unanchored substring match + alternation
    var alt = try regexMatch(a, "(foo|bar)", "prefix bar suffix");
    defer alt.deinit(a);
    try testing.expect(alt.matched);
    try testing.expectEqual(@as(usize, 2), alt.groups.len);
    try testing.expectEqualStrings("bar", alt.groups[0]);
    try testing.expectEqualStrings("bar", alt.groups[1]);

    // Escapes and character classes
    var esc = try regexMatch(a, "\\w+-\\d+\\s+[^0-9]+", "item_9-42  ok!");
    defer esc.deinit(a);
    try testing.expect(esc.matched);
    try testing.expectEqualStrings("item_9-42  ok!", esc.groups[0]);

    // ReDoS guard: (a+)+b against 30 'a's must finish instantaneously (< 10ms, typically < 0.1ms)
    var t0: linux.timespec = undefined;
    var t1: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &t0);
    var redos = try regexMatch(a, "(a+)+b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    defer redos.deinit(a);
    _ = linux.clock_gettime(.MONOTONIC, &t1);
    try testing.expect(!redos.matched);
    const elapsed_ns = (@as(i64, t1.sec) - @as(i64, t0.sec)) * 1_000_000_000 +
        (@as(i64, t1.nsec) - @as(i64, t0.nsec));
    try testing.expect(elapsed_ns < 50_000_000); // generous 50ms ceiling for busy CI

    // Nullable nested quantifier (a*)*b also finishes cleanly
    var redos2 = try regexMatch(a, "(a*)*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    defer redos2.deinit(a);
    try testing.expect(!redos2.matched);

    // Optional group, empty pattern anchors, and invalid regex errors (0 leaks)
    var opt = try regexMatch(a, "(x)?(y+)", "zzzyyy");
    defer opt.deinit(a);
    try testing.expect(opt.matched);
    try testing.expectEqual(@as(usize, 3), opt.groups.len);
    try testing.expectEqualStrings("yyy", opt.groups[0]);
    try testing.expectEqualStrings("", opt.groups[1]);
    try testing.expectEqualStrings("yyy", opt.groups[2]);

    var empty_anchor = try regexMatch(a, "^$", "");
    defer empty_anchor.deinit(a);
    try testing.expect(empty_anchor.matched);
    try testing.expectEqualStrings("", empty_anchor.groups[0]);

    try testing.expectError(Error.InvalidRegex, regexMatch(a, "[abc", "a"));
    try testing.expectError(Error.InvalidRegex, regexMatch(a, "a**", "aa"));
    try testing.expectError(Error.UnclosedParen, regexMatch(a, "(abc", "abc"));
    try testing.expectError(Error.InvalidRegex, regexMatch(a, "abc\\", "abc"));
}

fn writeTmpFile(path: [:0]const u8, content: []const u8) !void {
    const fd_rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(fd_rc) != .SUCCESS) return error.OpenFailed;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    _ = linux.write(fd, content.ptr, content.len);
}

test "evaluateExtended -v, integers, lexicographic, and file tests (-f, -d, -ef, -nt, -ot)" {
    const a = testing.allocator;

    // -v VAR
    var vars = TestVarTable{ .vars = &.{"IS_SET"} };
    const ctx = EvalContext{ .var_exists = TestVarTable.exists, .ctx = &vars };
    var v1 = try evaluateExtended(a, &.{ mkTok("-v"), mkTok("IS_SET"), mkTok("]]") }, ctx);
    defer v1.deinit(a);
    try testing.expect(v1.matched);
    var v2 = try evaluateExtended(a, &.{ mkTok("-v"), mkTok("NOPE"), mkTok("]]") }, ctx);
    defer v2.deinit(a);
    try testing.expect(!v2.matched);

    // -lt / -ge and invalid integer checks
    var int1 = try evaluateExtended(a, &.{ mkTok("-5"), mkTok("-lt"), mkTok("3"), mkTok("]]") }, .{});
    defer int1.deinit(a);
    try testing.expect(int1.matched);
    var int2 = try evaluateExtended(a, &.{ mkTok("10"), mkTok("-ge"), mkTok("10"), mkTok("]]") }, .{});
    defer int2.deinit(a);
    try testing.expect(int2.matched);
    try testing.expectError(Error.ExpectedExpression, evaluateExtended(a, &.{ mkTok("!"), mkTok("-eq"), mkTok("1"), mkTok("]]") }, .{}));
    try testing.expectError(Error.InvalidInteger, evaluateExtended(a, &.{ mkQTok("!"), mkTok("-eq"), mkTok("1"), mkTok("]]") }, .{}));
    try testing.expectError(Error.InvalidInteger, evaluateExtended(a, &.{ mkTok("abc"), mkTok("-eq"), mkTok("1"), mkTok("]]") }, .{}));

    // < / >
    var c1 = try evaluateExtended(a, &.{ mkTok("alpha"), mkTok("<"), mkTok("beta"), mkTok("]]") }, .{});
    defer c1.deinit(a);
    try testing.expect(c1.matched);
    var c2 = try evaluateExtended(a, &.{ mkTok("z"), mkTok(">"), mkTok("a"), mkTok("]]") }, .{});
    defer c2.deinit(a);
    try testing.expect(c2.matched);

    // File tests using std.testing.tmpDir (works inside Landlock where /tmp is read-only)
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}, 0);
    defer a.free(dir);
    const old_f = try std.fmt.allocPrintSentinel(a, "{s}/old.txt", .{dir}, 0);
    defer a.free(old_f);
    const new_f = try std.fmt.allocPrintSentinel(a, "{s}/new.txt", .{dir}, 0);
    defer a.free(new_f);
    const hard_f = try std.fmt.allocPrintSentinel(a, "{s}/hard.txt", .{dir}, 0);
    defer a.free(hard_f);

    try writeTmpFile(old_f, "old");
    try writeTmpFile(new_f, "new");
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.linkat(linux.AT.FDCWD, old_f, linux.AT.FDCWD, hard_f, 0)));

    const old_times = [2]linux.timespec{ .{ .sec = 1_700_000_000, .nsec = 0 }, .{ .sec = 1_700_000_000, .nsec = 0 } };
    const new_times = [2]linux.timespec{ .{ .sec = 1_700_000_100, .nsec = 0 }, .{ .sec = 1_700_000_100, .nsec = 0 } };
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.utimensat(linux.AT.FDCWD, old_f, &old_times, 0)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.utimensat(linux.AT.FDCWD, new_f, &new_times, 0)));

    var f1 = try evaluateExtended(a, &.{ mkTok("-f"), mkTok(old_f), mkTok("]]") }, .{});
    defer f1.deinit(a);
    try testing.expect(f1.matched);

    var d1 = try evaluateExtended(a, &.{ mkTok("-d"), mkTok(dir), mkTok("]]") }, .{});
    defer d1.deinit(a);
    try testing.expect(d1.matched);

    var ef1 = try evaluateExtended(a, &.{ mkTok(old_f), mkTok("-ef"), mkTok(hard_f), mkTok("]]") }, .{});
    defer ef1.deinit(a);
    try testing.expect(ef1.matched);

    var ef2 = try evaluateExtended(a, &.{ mkTok(old_f), mkTok("-ef"), mkTok(new_f), mkTok("]]") }, .{});
    defer ef2.deinit(a);
    try testing.expect(!ef2.matched);

    var nt = try evaluateExtended(a, &.{ mkTok(new_f), mkTok("-nt"), mkTok(old_f), mkTok("]]") }, .{});
    defer nt.deinit(a);
    try testing.expect(nt.matched);

    var ot = try evaluateExtended(a, &.{ mkTok(old_f), mkTok("-ot"), mkTok(new_f), mkTok("]]") }, .{});
    defer ot.deinit(a);
    try testing.expect(ot.matched);
}

test "expandPositionalVector preserves boundaries and handles $@ / $* / prefix-suffix" {
    const a = testing.allocator;
    const pos = [_][]const u8{ "ISyCo Git", "my file.txt" };

    // Non-vector words return null
    try testing.expectEqual(@as(?[]ExpandedArg, null), try expandPositionalVector(a, "hello", &pos, " "));
    try testing.expectEqual(@as(?[]ExpandedArg, null), try expandPositionalVector(a, "'$@'", &pos, " "));
    try testing.expectEqual(@as(?[]ExpandedArg, null), try expandPositionalVector(a, "\\$@", &pos, " "));

    // "$@" keeps 2 intact args (never split into 4)
    const qat = (try expandPositionalVector(a, "\"$@\"", &pos, " ")).?;
    defer freeExpandedArgs(a, qat);
    try testing.expectEqual(@as(usize, 2), qat.len);
    try testing.expectEqualStrings("ISyCo Git", qat[0].value);
    try testing.expect(qat[0].quoted);
    try testing.expectEqualStrings("my file.txt", qat[1].value);
    try testing.expect(qat[1].quoted);

    // Unquoted $@ also never splits on spaces
    const uat = (try expandPositionalVector(a, "$@", &pos, " ")).?;
    defer freeExpandedArgs(a, uat);
    try testing.expectEqual(@as(usize, 2), uat.len);
    try testing.expectEqualStrings("ISyCo Git", uat[0].value);
    try testing.expect(!uat[0].quoted);
    try testing.expectEqualStrings("my file.txt", uat[1].value);

    // Empty positional yields 0 args for bare "$@" and $@
    const empty_qat = (try expandPositionalVector(a, "\"$@\"", &.{}, " ")).?;
    defer freeExpandedArgs(a, empty_qat);
    try testing.expectEqual(@as(usize, 0), empty_qat.len);

    // "$*" with IFS=":" joins into 1 quoted arg
    const qstar = (try expandPositionalVector(a, "\"$*\"", &pos, ":")).?;
    defer freeExpandedArgs(a, qstar);
    try testing.expectEqual(@as(usize, 1), qstar.len);
    try testing.expectEqualStrings("ISyCo Git:my file.txt", qstar[0].value);
    try testing.expect(qstar[0].quoted);

    // Bare $* preserves elements without word-splitting inside elements
    const ustar = (try expandPositionalVector(a, "$*", &pos, " ")).?;
    defer freeExpandedArgs(a, ustar);
    try testing.expectEqual(@as(usize, 2), ustar.len);
    try testing.expectEqualStrings("ISyCo Git", ustar[0].value);
    try testing.expectEqualStrings("my file.txt", ustar[1].value);

    // "$*" with empty IFS falls back to space
    const qstar_empty_ifs = (try expandPositionalVector(a, "\"$*\"", &pos, "")).?;
    defer freeExpandedArgs(a, qstar_empty_ifs);
    try testing.expectEqual(@as(usize, 1), qstar_empty_ifs.len);
    try testing.expectEqualStrings("ISyCo Git my file.txt", qstar_empty_ifs[0].value);
    try testing.expect(qstar_empty_ifs[0].quoted);

    // "prefix-$@-suffix" attaches prefix to first and suffix to last
    const aff = (try expandPositionalVector(a, "\"prefix-$@-suffix\"", &pos, " ")).?;
    defer freeExpandedArgs(a, aff);
    try testing.expectEqual(@as(usize, 2), aff.len);
    try testing.expectEqualStrings("prefix-ISyCo Git", aff[0].value);
    try testing.expect(aff[0].quoted);
    try testing.expectEqualStrings("my file.txt-suffix", aff[1].value);
    try testing.expect(aff[1].quoted);

    // "prefix-$@-suffix" with single positional attaches both to the single element
    const single_pos = [_][]const u8{"only"};
    const aff1 = (try expandPositionalVector(a, "\"prefix-$@-suffix\"", &single_pos, " ")).?;
    defer freeExpandedArgs(a, aff1);
    try testing.expectEqual(@as(usize, 1), aff1.len);
    try testing.expectEqualStrings("prefix-only-suffix", aff1[0].value);
    try testing.expect(aff1[0].quoted);

    // "prefix-$@-suffix" with empty positional preserves prefix+suffix
    const aff0 = (try expandPositionalVector(a, "\"prefix-$@-suffix\"", &.{}, " ")).?;
    defer freeExpandedArgs(a, aff0);
    try testing.expectEqual(@as(usize, 1), aff0.len);
    try testing.expectEqualStrings("prefix--suffix", aff0[0].value);
    try testing.expect(aff0[0].quoted);
}
