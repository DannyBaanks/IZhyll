//! Shell-local and exported variable store plus provenance-aware word expander.
//! Supports parameter expansion, `$((...))` checked arithmetic, `$(...)` command
//! substitution, and glob-provenance atoms (never word-splitting).

const std = @import("std");
const contracts = @import("contracts.zig");
const arith = @import("arith.zig");
const cmdsub = @import("cmdsub.zig");
const glob = @import("glob.zig");

/// True when `name` is a valid shell identifier: ASCII alpha or `_` first,
/// then alphanumeric or `_`.
pub fn isValidName(name: []const u8) bool {
    if (name.len == 0) return false;
    const c0 = name[0];
    if (!std.ascii.isAlphabetic(c0) and c0 != '_') return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// Recognize an unquoted `NAME=VALUE` word. Returns null when a quote appears
/// before `=` or the name is invalid.
pub fn splitAssignment(raw_word: []const u8) ?struct { name: []const u8, value: []const u8 } {
    for (raw_word, 0..) |c, i| {
        switch (c) {
            '\'', '"', '`' => return null,
            '=' => {
                const name = raw_word[0..i];
                if (!isValidName(name)) return null;
                return .{ .name = name, .value = raw_word[i + 1 ..] };
            },
            else => {},
        }
    }
    return null;
}

pub const Entry = struct {
    value: []u8,
    exported: bool = false,
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMapUnmanaged(Entry) = .empty,

    pub fn init(allocator: std.mem.Allocator) Store {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Store) void {
        var it = self.map.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            self.allocator.free(kv.value_ptr.value);
        }
        self.map.deinit(self.allocator);
        self.* = undefined;
    }

    fn put(self: *Store, name: []const u8, value: []const u8, exported: bool) !void {
        const gop = try self.map.getOrPut(self.allocator, name);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.allocator.dupe(u8, name);
            gop.value_ptr.* = .{ .value = try self.allocator.dupe(u8, value), .exported = exported };
        } else {
            const nv = try self.allocator.dupe(u8, value);
            self.allocator.free(gop.value_ptr.value);
            gop.value_ptr.value = nv;
            if (exported) gop.value_ptr.exported = true;
        }
    }

    pub fn setLocal(self: *Store, name: []const u8, value: []const u8) !void {
        try self.put(name, value, false);
    }

    pub fn setExport(self: *Store, name: []const u8, value: []const u8) !void {
        try self.put(name, value, true);
    }

    pub fn markExport(self: *Store, name: []const u8) !void {
        if (self.map.getPtr(name)) |e| e.exported = true;
    }

    pub fn unset(self: *Store, name: []const u8) void {
        if (self.map.fetchRemove(name)) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value.value);
        }
    }

    pub fn get(self: *const Store, name: []const u8) ?[]const u8 {
        if (self.map.get(name)) |e| return e.value;
        return null;
    }

    pub fn isExported(self: *const Store, name: []const u8) bool {
        if (self.map.get(name)) |e| return e.exported;
        return false;
    }
};

pub const LookupContext = struct {
    store: *const Store,
    env_fallback: ?*const fn (name: []const u8) ?[]const u8 = null,
    last_status: u8 = 0,
    pid: i32 = 0,
    last_bg_pid: ?i32 = null,
    nounset: bool = true,
    positional: []const []const u8 = &.{},
    script_name: []const u8 = "izhyll",
    cmd_sub_ctx: ?*anyopaque = null,
    cmd_sub_runner: ?cmdsub.RunnerFn = null,
};

pub const ExpandedWord = struct {
    bytes: [:0]u8,
    provenance: contracts.FieldProvenance,
};

pub const ExpandedPattern = struct {
    bytes: [:0]u8,
    atoms: []glob.PatternAtom,
    provenance: contracts.FieldProvenance,
};

pub const ExpandError = error{
    UnsetParameter,
    UnclosedQuote,
    DanglingEscape,
    ExpectedParameter,
    ExpectedClosingBrace,
    ParameterErrorMessage,
    ArgumentTooLong,
    NoCommandSubstitution,
    QuoteSpecialCharacter,
    ArithmeticError,
    UnclosedCommandSub,
    CommandSubFailed,
    OutputTooLarge,
    EmbeddedNul,
    OutOfMemory,
};

const max_arg_len = 131071;

const Expander = struct {
    allocator: std.mem.Allocator,
    raw: []const u8,
    i: usize = 0,
    out: std.ArrayList(u8) = .empty,
    atoms: std.ArrayList(glob.PatternAtom) = .empty,
    prov: contracts.FieldProvenance = .{},
    ctx: LookupContext,
    track_atoms: bool = false,

    fn lookup(self: *const Expander, name: []const u8) ?[]const u8 {
        if (self.ctx.store.get(name)) |v| return v;
        if (self.ctx.env_fallback) |f| return f(name);
        return null;
    }

    fn arithLookup(raw_ctx: *const anyopaque, name: []const u8) ?[]const u8 {
        const self: *const Expander = @ptrCast(@alignCast(raw_ctx));
        return self.lookup(name);
    }

    fn pushByte(self: *Expander, b: u8, quoted: bool) !void {
        try self.out.append(self.allocator, b);
        if (self.track_atoms) try self.atoms.append(self.allocator, .{ .byte = b, .quoted = quoted });
    }

    fn pushSlice(self: *Expander, s: []const u8, quoted: bool) !void {
        try self.out.appendSlice(self.allocator, s);
        if (self.track_atoms) {
            try self.atoms.ensureUnusedCapacity(self.allocator, s.len);
            for (s) |b| self.atoms.appendAssumeCapacity(.{ .byte = b, .quoted = quoted });
        }
    }

    fn appendParam(self: *Expander, val: []const u8, unquoted: bool) !void {
        if (unquoted) self.prov.has_unquoted_param = true;
        if (val.len == 0) self.prov.has_empty_param = true;
        self.prov.origin = .parameter;
        // Expanded parameters NEVER become active glob metacharacters!
        try self.pushSlice(val, true);
    }

    fn findArithEnd(src: []const u8, start: usize) ExpandError!usize {
        var j = start;
        var depth: usize = 0;
        while (j < src.len) : (j += 1) {
            if (src[j] == '(') {
                depth += 1;
            } else if (src[j] == ')') {
                if (depth == 0 and j + 1 < src.len and src[j + 1] == ')') return j;
                if (depth > 0) depth -= 1;
            }
        }
        return ExpandError.ArithmeticError;
    }

    fn expandParam(self: *Expander, quoted: bool) ExpandError!void {
        if (self.i >= self.raw.len) return ExpandError.ExpectedParameter;
        const c = self.raw[self.i];
        switch (c) {
            '(' => {
                if (self.i + 1 < self.raw.len and self.raw[self.i + 1] == '(') {
                    // Checked integer arithmetic `$(( ... ))`.
                    const expr_start = self.i + 2;
                    const expr_end = try findArithEnd(self.raw, expr_start);
                    const expr_raw = self.raw[expr_start..expr_end];
                    self.i = expr_end + 2;
                    // Expand embedded parameter/cmdsub tokens inside arithmetic if `$` appears with `{` or `(`.
                    const expr_text = if (std.mem.indexOf(u8, expr_raw, "${") != null or std.mem.indexOf(u8, expr_raw, "$(") != null) blk: {
                        var sub = try self.expandSub(expr_raw, true);
                        defer sub.deinit(self.allocator);
                        break :blk try self.allocator.dupe(u8, sub.items);
                    } else null;
                    defer if (expr_text) |et| self.allocator.free(et);
                    const target_expr = expr_text orelse expr_raw;
                    const val = arith.eval(target_expr, .{
                        .ctx = @ptrCast(self),
                        .lookup = arithLookup,
                    }) catch |err| return switch (err) {
                        arith.Error.UnsetVariable => ExpandError.UnsetParameter,
                        else => ExpandError.ArithmeticError,
                    };
                    var num_buf: [32]u8 = undefined;
                    const rendered = std.fmt.bufPrint(&num_buf, "{d}", .{val}) catch unreachable;
                    try self.appendParam(rendered, !quoted);
                    return;
                }
                // Command substitution `$( ... )`.
                const open_idx = self.i;
                const close_idx = cmdsub.findClosingParen(self.raw, open_idx) catch return ExpandError.UnclosedCommandSub;
                const inner = self.raw[open_idx + 1 .. close_idx];
                self.i = close_idx + 1;
                const runner = self.ctx.cmd_sub_runner orelse return ExpandError.NoCommandSubstitution;
                const rctx = self.ctx.cmd_sub_ctx orelse return ExpandError.NoCommandSubstitution;
                const res = cmdsub.capture(self.allocator, inner, rctx, runner, max_arg_len) catch |err| return switch (err) {
                    cmdsub.Error.UnclosedCommandSub => ExpandError.UnclosedCommandSub,
                    cmdsub.Error.OutputTooLarge => ExpandError.OutputTooLarge,
                    cmdsub.Error.EmbeddedNul => ExpandError.EmbeddedNul,
                    cmdsub.Error.OutOfMemory => ExpandError.OutOfMemory,
                    else => ExpandError.CommandSubFailed,
                };
                defer self.allocator.free(res.output);
                self.prov.has_cmd_sub = true;
                try self.appendParam(res.output, !quoted);
                return;
            },
            '?', '#', '$', '!', '0'...'9' => {
                self.i += 1;
                var num_buf: [16]u8 = undefined;
                const val: []const u8 = switch (c) {
                    '?' => std.fmt.bufPrint(&num_buf, "{d}", .{self.ctx.last_status}) catch unreachable,
                    '$' => std.fmt.bufPrint(&num_buf, "{d}", .{self.ctx.pid}) catch unreachable,
                    '!' => if (self.ctx.last_bg_pid) |bp|
                        (std.fmt.bufPrint(&num_buf, "{d}", .{bp}) catch unreachable)
                    else if (self.ctx.nounset)
                        return ExpandError.UnsetParameter
                    else
                        "",
                    '#' => std.fmt.bufPrint(&num_buf, "{d}", .{self.ctx.positional.len}) catch unreachable,
                    '0' => self.ctx.script_name,
                    else => blk: {
                        const idx = c - '0';
                        if (idx == 0 or idx > self.ctx.positional.len) {
                            if (self.ctx.nounset) return ExpandError.UnsetParameter;
                            break :blk "";
                        }
                        break :blk self.ctx.positional[idx - 1];
                    },
                };
                try self.appendParam(val, !quoted);
                return;
            },
            '{' => {
                self.i += 1;
                if (self.i < self.raw.len and self.raw[self.i] == '#') {
                    self.i += 1;
                    const nstart = self.i;
                    while (self.i < self.raw.len and (std.ascii.isAlphanumeric(self.raw[self.i]) or self.raw[self.i] == '_')) self.i += 1;
                    const name = self.raw[nstart..self.i];
                    if (!isValidName(name) or self.i >= self.raw.len or self.raw[self.i] != '}') return ExpandError.ExpectedClosingBrace;
                    self.i += 1;
                    const v = self.lookup(name) orelse if (self.ctx.nounset) return ExpandError.UnsetParameter else "";
                    var len_buf: [24]u8 = undefined;
                    const s = std.fmt.bufPrint(&len_buf, "{d}", .{v.len}) catch unreachable;
                    try self.appendParam(s, !quoted);
                    return;
                }
                const start = self.i;
                while (self.i < self.raw.len and (std.ascii.isAlphanumeric(self.raw[self.i]) or self.raw[self.i] == '_')) self.i += 1;
                const name = self.raw[start..self.i];
                if (!isValidName(name)) return ExpandError.ExpectedParameter;
                if (self.i < self.raw.len and self.raw[self.i] == '}') {
                    self.i += 1;
                    const val = self.lookup(name) orelse if (self.ctx.nounset) return ExpandError.UnsetParameter else "";
                    try self.appendParam(val, !quoted);
                    return;
                }
                if (self.i >= self.raw.len) return ExpandError.ExpectedClosingBrace;
                var op = self.raw[self.i];
                self.i += 1;
                var colon = false;
                if (op == ':') {
                    if (self.i >= self.raw.len) return ExpandError.ExpectedClosingBrace;
                    colon = true;
                    op = self.raw[self.i];
                    self.i += 1;
                }
                const wstart = self.i;
                var depth: usize = 0;
                while (self.i < self.raw.len) {
                    const wc = self.raw[self.i];
                    if (wc == '{') depth += 1;
                    if (wc == '}') {
                        if (depth == 0) break;
                        depth -= 1;
                    }
                    self.i += 1;
                }
                if (self.i >= self.raw.len) return ExpandError.ExpectedClosingBrace;
                const word = self.raw[wstart..self.i];
                self.i += 1;
                return self.expandBraced(name, op, colon, word, quoted);
            },
            else => {
                if (std.ascii.isAlphabetic(c) or c == '_') {
                    const start = self.i;
                    while (self.i < self.raw.len and (std.ascii.isAlphanumeric(self.raw[self.i]) or self.raw[self.i] == '_')) self.i += 1;
                    const val = self.lookup(self.raw[start..self.i]) orelse if (self.ctx.nounset) return ExpandError.UnsetParameter else "";
                    try self.appendParam(val, !quoted);
                } else {
                    return ExpandError.ExpectedParameter;
                }
            },
        }
    }

    fn expandBraced(self: *Expander, name: []const u8, op: u8, colon: bool, word: []const u8, quoted: bool) ExpandError!void {
        const cur = self.lookup(name);
        switch (op) {
            '-' => {
                const is_set = cur != null;
                const is_nonempty = if (cur) |v| v.len > 0 else false;
                const use_default = if (colon) !is_nonempty else !is_set;
                if (use_default) {
                    var sub = try self.expandSub(word, quoted);
                    defer sub.deinit(self.allocator);
                    try self.appendParam(sub.items, !quoted);
                } else {
                    try self.appendParam(cur.?, !quoted);
                }
            },
            '+' => {
                const is_set = cur != null;
                const is_nonempty = if (cur) |v| v.len > 0 else false;
                const use_alt = if (colon) is_nonempty else is_set;
                if (use_alt) {
                    var sub = try self.expandSub(word, quoted);
                    defer sub.deinit(self.allocator);
                    try self.appendParam(sub.items, !quoted);
                } else {
                    try self.appendParam("", !quoted);
                }
            },
            '?' => {
                const missing = (cur == null) or (colon and cur.?.len == 0);
                if (missing) {
                    if (word.len == 0) return ExpandError.UnsetParameter;
                    return ExpandError.ParameterErrorMessage;
                }
                try self.appendParam(cur.?, !quoted);
            },
            '#' => {
                const v = cur orelse return ExpandError.UnsetParameter;
                if (v.len >= word.len and std.mem.startsWith(u8, v, word)) {
                    try self.appendParam(v[word.len..], !quoted);
                } else {
                    try self.appendParam(v, !quoted);
                }
            },
            '%' => {
                const v = cur orelse return ExpandError.UnsetParameter;
                if (v.len >= word.len and std.mem.endsWith(u8, v, word)) {
                    try self.appendParam(v[0 .. v.len - word.len], !quoted);
                } else {
                    try self.appendParam(v, !quoted);
                }
            },
            else => return ExpandError.ExpectedClosingBrace,
        }
    }

    fn expandSub(self: *Expander, word: []const u8, quoted: bool) ExpandError!std.ArrayList(u8) {
        var sub = Expander{
            .allocator = self.allocator,
            .raw = word,
            .ctx = self.ctx,
            .track_atoms = false,
        };
        errdefer sub.out.deinit(self.allocator);
        try sub.run();
        if (!quoted) sub.prov.has_unquoted_param = true;
        if (sub.prov.origin == .parameter) self.prov.origin = .parameter;
        if (sub.prov.has_cmd_sub) self.prov.has_cmd_sub = true;
        return sub.out;
    }

    fn run(self: *Expander) ExpandError!void {
        if (self.raw.len > 0 and self.raw[0] == '~') {
            if (self.raw.len == 1 or self.raw[1] == '/') {
                const home = self.lookup("HOME") orelse return ExpandError.UnsetParameter;
                try self.pushSlice(home, true);
                self.i = 1;
            }
        }
        while (self.i < self.raw.len) {
            const c = self.raw[self.i];
            switch (c) {
                '\'' => {
                    if (self.prov.origin == .literal) self.prov.origin = .quoted;
                    self.i += 1;
                    const start = self.i;
                    while (self.i < self.raw.len and self.raw[self.i] != '\'') self.i += 1;
                    if (self.i >= self.raw.len) return ExpandError.UnclosedQuote;
                    try self.pushSlice(self.raw[start..self.i], true);
                    self.i += 1;
                },
                '"' => {
                    if (self.prov.origin == .literal) self.prov.origin = .quoted;
                    self.i += 1;
                    try self.doubleQuoted();
                },
                '\\' => {
                    self.i += 1;
                    if (self.i >= self.raw.len) return ExpandError.DanglingEscape;
                    const e = self.raw[self.i];
                    if (e == '\n') {
                        self.i += 1;
                    } else {
                        try self.pushByte(e, true);
                        self.i += 1;
                    }
                },
                '`' => return ExpandError.NoCommandSubstitution,
                '(', ')' => return ExpandError.QuoteSpecialCharacter,
                '$' => {
                    self.i += 1;
                    try self.expandParam(false);
                },
                else => {
                    try self.pushByte(c, false);
                    self.i += 1;
                },
            }
        }
    }

    fn doubleQuoted(self: *Expander) ExpandError!void {
        while (self.i < self.raw.len) {
            const c = self.raw[self.i];
            switch (c) {
                '"' => {
                    self.i += 1;
                    return;
                },
                '\\' => {
                    self.i += 1;
                    if (self.i >= self.raw.len) return ExpandError.DanglingEscape;
                    const e = self.raw[self.i];
                    switch (e) {
                        '"', '\\', '$', '`' => try self.pushByte(e, true),
                        '\n' => {},
                        else => {
                            try self.pushByte('\\', true);
                            try self.pushByte(e, true);
                        },
                    }
                    self.i += 1;
                },
                '`' => return ExpandError.NoCommandSubstitution,
                '$' => {
                    self.i += 1;
                    try self.expandParam(true);
                },
                else => {
                    try self.pushByte(c, true);
                    self.i += 1;
                },
            }
        }
        return ExpandError.UnclosedQuote;
    }
};

pub fn expandWord(allocator: std.mem.Allocator, raw_word: []const u8, ctx: LookupContext) ExpandError!ExpandedWord {
    var ex = Expander{ .allocator = allocator, .raw = raw_word, .ctx = ctx, .track_atoms = false };
    defer ex.out.deinit(allocator);
    try ex.run();
    if (ex.out.items.len > max_arg_len) return ExpandError.ArgumentTooLong;
    const bytes = try ex.out.toOwnedSliceSentinel(allocator, 0);
    return .{ .bytes = bytes, .provenance = ex.prov };
}

pub fn expandPattern(allocator: std.mem.Allocator, raw_word: []const u8, ctx: LookupContext) ExpandError!ExpandedPattern {
    var ex = Expander{ .allocator = allocator, .raw = raw_word, .ctx = ctx, .track_atoms = true };
    defer ex.out.deinit(allocator);
    defer ex.atoms.deinit(allocator);
    try ex.run();
    if (ex.out.items.len > max_arg_len) return ExpandError.ArgumentTooLong;
    const bytes = try ex.out.toOwnedSliceSentinel(allocator, 0);
    errdefer allocator.free(bytes);
    const atoms = try ex.atoms.toOwnedSlice(allocator);
    return .{ .bytes = bytes, .atoms = atoms, .provenance = ex.prov };
}

/// Expand `$VAR`, `${...}`, `$((...))`, `$(...)`, and `\$`/`\\` inside an
/// unquoted heredoc body while preserving quotes (`'`, `"`) verbatim.
pub fn expandHeredocBody(allocator: std.mem.Allocator, body: []const u8, ctx: LookupContext) ExpandError![]u8 {
    var ex = Expander{ .allocator = allocator, .raw = body, .ctx = ctx, .track_atoms = false };
    defer ex.out.deinit(allocator);
    while (ex.i < ex.raw.len) {
        const c = ex.raw[ex.i];
        switch (c) {
            '\\' => {
                if (ex.i + 1 < ex.raw.len) {
                    const n = ex.raw[ex.i + 1];
                    switch (n) {
                        '$', '\\', '`' => {
                            try ex.pushByte(n, true);
                            ex.i += 2;
                            continue;
                        },
                        '\n' => {
                            ex.i += 2;
                            continue;
                        },
                        else => {},
                    }
                }
                try ex.pushByte(c, true);
                ex.i += 1;
            },
            '`' => return ExpandError.NoCommandSubstitution,
            '$' => {
                ex.i += 1;
                if (ex.i >= ex.raw.len or ex.raw[ex.i] == ' ' or ex.raw[ex.i] == '\t' or ex.raw[ex.i] == '\n') {
                    try ex.pushByte('$', true);
                } else {
                    try ex.expandParam(true);
                }
            },
            else => {
                try ex.pushByte(c, true);
                ex.i += 1;
            },
        }
    }
    return ex.out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "store set/get/export/unset without leaks" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.setLocal("FOO", "bar");
    try store.setExport("BAZ", "qux");
    try store.markExport("FOO");
    try store.setLocal("FOO", "bar2");
    try std.testing.expectEqualStrings("bar2", store.get("FOO").?);
    try std.testing.expect(store.isExported("FOO"));
    try std.testing.expect(store.isExported("BAZ"));
    try std.testing.expect(!store.isExported("NOPE"));
    store.unset("BAZ");
    try std.testing.expect(store.get("BAZ") == null);
    try std.testing.expect(!store.isExported("BAZ"));
}

test "isValidName and splitAssignment" {
    try std.testing.expect(isValidName("A_1"));
    try std.testing.expect(!isValidName("1A"));
    try std.testing.expect(!isValidName(""));
    const a = splitAssignment("FOO=bar").?;
    try std.testing.expectEqualStrings("FOO", a.name);
    try std.testing.expectEqualStrings("bar", a.value);
    try std.testing.expect(splitAssignment("\"FOO\"=x") == null);
    try std.testing.expect(splitAssignment("1FOO=x") == null);
    try std.testing.expect(splitAssignment("plain") == null);
}

fn testExpand(store: *const Store, raw: []const u8) ExpandError!ExpandedWord {
    return expandWord(std.testing.allocator, raw, .{ .store = store });
}

test "provenance: unquoted vs quoted vs empty param" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.setLocal("H", "hi");
    try store.setLocal("EMPTY", "");

    const u = try testExpand(&store, "$H");
    defer std.testing.allocator.free(u.bytes);
    try std.testing.expectEqualStrings("hi", u.bytes);
    try std.testing.expect(u.provenance.has_unquoted_param);
    try std.testing.expectEqual(contracts.Origin.parameter, u.provenance.origin);

    const q = try testExpand(&store, "\"$H\"");
    defer std.testing.allocator.free(q.bytes);
    try std.testing.expectEqualStrings("hi", q.bytes);
    try std.testing.expect(!q.provenance.has_unquoted_param);
    try std.testing.expectEqual(contracts.Origin.parameter, q.provenance.origin);

    const e = try testExpand(&store, "\"$EMPTY/x\"");
    defer std.testing.allocator.free(e.bytes);
    try std.testing.expectEqualStrings("/x", e.bytes);
    try std.testing.expect(e.provenance.has_empty_param);
    try std.testing.expect(!e.provenance.has_unquoted_param);

    const l = try testExpand(&store, "abc");
    defer std.testing.allocator.free(l.bytes);
    try std.testing.expectEqual(contracts.Origin.literal, l.provenance.origin);
}

test "braced parameter operators and arithmetic" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.setLocal("VAR", "hello");
    try store.setLocal("N", "6");

    const cases = [_]struct { raw: []const u8, want: []const u8 }{
        .{ .raw = "${VAR:-def}", .want = "hello" },
        .{ .raw = "${MISS:-def}", .want = "def" },
        .{ .raw = "${VAR-def}", .want = "hello" },
        .{ .raw = "${MISS-def}", .want = "def" },
        .{ .raw = "${VAR:+alt}", .want = "alt" },
        .{ .raw = "${MISS:+alt}", .want = "" },
        .{ .raw = "${#VAR}", .want = "5" },
        .{ .raw = "${VAR#hel}", .want = "lo" },
        .{ .raw = "${VAR%llo}", .want = "he" },
        .{ .raw = "$((N * 7))", .want = "42" },
        .{ .raw = "\"$((1 + 2 * 3))\"", .want = "7" },
    };
    for (cases) |c| {
        const r = try testExpand(&store, c.raw);
        defer std.testing.allocator.free(r.bytes);
        try std.testing.expectEqualStrings(c.want, r.bytes);
    }
    try std.testing.expectError(ExpandError.UnsetParameter, testExpand(&store, "${MISS:?}"));
    try std.testing.expectError(ExpandError.ParameterErrorMessage, testExpand(&store, "${MISS:?bad}"));
    try std.testing.expectError(ExpandError.ArithmeticError, testExpand(&store, "$((1 / 0))"));
}

test "glob provenance: quoted and parameter wildcards are inert" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.setLocal("STAR", "*.zig");

    const unq = try expandPattern(std.testing.allocator, "*.zig", .{ .store = &store });
    defer std.testing.allocator.free(unq.bytes);
    defer std.testing.allocator.free(unq.atoms);
    try std.testing.expect(glob.hasActiveGlob(unq.atoms));

    const q = try expandPattern(std.testing.allocator, "\"*.zig\"", .{ .store = &store });
    defer std.testing.allocator.free(q.bytes);
    defer std.testing.allocator.free(q.atoms);
    try std.testing.expect(!glob.hasActiveGlob(q.atoms));

    const from_var = try expandPattern(std.testing.allocator, "$STAR", .{ .store = &store });
    defer std.testing.allocator.free(from_var.bytes);
    defer std.testing.allocator.free(from_var.atoms);
    try std.testing.expectEqualStrings("*.zig", from_var.bytes);
    try std.testing.expect(!glob.hasActiveGlob(from_var.atoms));
}

test "special parameters and quotes" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const ctx: LookupContext = .{
        .store = &store,
        .last_status = 3,
        .pid = 42,
        .positional = &.{ "a", "b" },
        .script_name = "myscript",
    };
    const cases = [_]struct { raw: []const u8, want: []const u8 }{
        .{ .raw = "$?", .want = "3" },
        .{ .raw = "$$", .want = "42" },
        .{ .raw = "$#", .want = "2" },
        .{ .raw = "$0", .want = "myscript" },
        .{ .raw = "$1", .want = "a" },
        .{ .raw = "'$1'", .want = "$1" },
        .{ .raw = "a\\ b", .want = "a b" },
    };
    for (cases) |c| {
        const r = try expandWord(std.testing.allocator, c.raw, ctx);
        defer std.testing.allocator.free(r.bytes);
        try std.testing.expectEqualStrings(c.want, r.bytes);
    }
}

test "negative error cases" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try std.testing.expectError(ExpandError.UnsetParameter, testExpand(&store, "$UNSET"));
    try std.testing.expectError(ExpandError.UnsetParameter, testExpand(&store, "${UNSET}"));
    try std.testing.expectError(ExpandError.UnsetParameter, testExpand(&store, "${#UNSET}"));
    try std.testing.expectError(ExpandError.UnclosedQuote, testExpand(&store, "'abc"));
    try std.testing.expectError(ExpandError.UnclosedQuote, testExpand(&store, "\"abc"));
    try std.testing.expectError(ExpandError.DanglingEscape, testExpand(&store, "abc\\"));
    try std.testing.expectError(ExpandError.ExpectedParameter, testExpand(&store, "$"));
    try std.testing.expectError(ExpandError.ExpectedClosingBrace, testExpand(&store, "${FOO"));
    try std.testing.expectError(ExpandError.NoCommandSubstitution, testExpand(&store, "a`b`c"));
    try std.testing.expectError(ExpandError.QuoteSpecialCharacter, testExpand(&store, "a(b"));
    const big = try std.testing.allocator.alloc(u8, max_arg_len + 2);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    try std.testing.expectError(ExpandError.ArgumentTooLong, testExpand(&store, big));
}
