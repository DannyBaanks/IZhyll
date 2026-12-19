const std = @import("std");
const contracts = @import("contracts.zig");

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
    positional: []const []const u8 = &.{},
    script_name: []const u8 = "izhyll",
};

pub const ExpandedWord = struct {
    bytes: [:0]u8,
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
    OutOfMemory,
};

const max_arg_len = 131071;

const Expander = struct {
    allocator: std.mem.Allocator,
    raw: []const u8,
    i: usize = 0,
    out: std.ArrayList(u8) = .empty,
    prov: contracts.FieldProvenance = .{},
    ctx: LookupContext,

    fn lookup(self: *Expander, name: []const u8) ?[]const u8 {
        if (self.ctx.store.get(name)) |v| return v;
        if (self.ctx.env_fallback) |f| return f(name);
        return null;
    }

    fn appendParam(self: *Expander, val: []const u8, unquoted: bool) !void {
        if (unquoted) self.prov.has_unquoted_param = true;
        if (val.len == 0) self.prov.has_empty_param = true;
        self.prov.origin = .parameter;
        try self.out.appendSlice(self.allocator, val);
    }

    fn expandParam(self: *Expander, quoted: bool) ExpandError!void {
        if (self.i >= self.raw.len) return ExpandError.ExpectedParameter;
        const c = self.raw[self.i];
        switch (c) {
            '?', '#', '$', '0'...'9' => {
                self.i += 1;
                var num_buf: [16]u8 = undefined;
                const val: []const u8 = switch (c) {
                    '?' => std.fmt.bufPrint(&num_buf, "{d}", .{self.ctx.last_status}) catch unreachable,
                    '$' => std.fmt.bufPrint(&num_buf, "{d}", .{self.ctx.pid}) catch unreachable,
                    '#' => std.fmt.bufPrint(&num_buf, "{d}", .{self.ctx.positional.len}) catch unreachable,
                    '0' => self.ctx.script_name,
                    else => blk: {
                        const idx = c - '0';
                        if (idx == 0 or idx > self.ctx.positional.len) return ExpandError.UnsetParameter;
                        break :blk self.ctx.positional[idx - 1];
                    },
                };
                try self.appendParam(val, !quoted);
                return;
            },
            '{' => {
                self.i += 1;
                if (self.i < self.raw.len and self.raw[self.i] == '#') {
                    // ${#NAME} -> length of NAME's value
                    self.i += 1;
                    const nstart = self.i;
                    while (self.i < self.raw.len and (std.ascii.isAlphanumeric(self.raw[self.i]) or self.raw[self.i] == '_')) self.i += 1;
                    const name = self.raw[nstart..self.i];
                    if (!isValidName(name) or self.i >= self.raw.len or self.raw[self.i] != '}') return ExpandError.ExpectedClosingBrace;
                    self.i += 1;
                    const v = self.lookup(name) orelse return ExpandError.UnsetParameter;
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
                    const val = self.lookup(name) orelse return ExpandError.UnsetParameter;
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
                    const val = self.lookup(self.raw[start..self.i]) orelse return ExpandError.UnsetParameter;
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
        };
        errdefer sub.out.deinit(self.allocator);
        try sub.run();
        if (!quoted) sub.prov.has_unquoted_param = true;
        if (sub.prov.origin == .parameter) self.prov.origin = .parameter;
        return sub.out;
    }

    fn run(self: *Expander) ExpandError!void {
        if (self.raw.len > 0 and self.raw[0] == '~') {
            if (self.raw.len == 1 or self.raw[1] == '/') {
                const home = self.lookup("HOME") orelse return ExpandError.UnsetParameter;
                try self.out.appendSlice(self.allocator, home);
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
                    try self.out.appendSlice(self.allocator, self.raw[start..self.i]);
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
                        try self.out.append(self.allocator, e);
                        self.i += 1;
                    }
                },
                '`' => return ExpandError.NoCommandSubstitution,
                '(', ')', '*', '?', '[' => return ExpandError.QuoteSpecialCharacter,
                '$' => {
                    self.i += 1;
                    try self.expandParam(false);
                },
                else => {
                    try self.out.append(self.allocator, c);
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
                        '"', '\\', '$', '`' => try self.out.append(self.allocator, e),
                        '\n' => {},
                        else => {
                            try self.out.append(self.allocator, '\\');
                            try self.out.append(self.allocator, e);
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
                    try self.out.append(self.allocator, c);
                    self.i += 1;
                },
            }
        }
        return ExpandError.UnclosedQuote;
    }
};

pub fn expandWord(allocator: std.mem.Allocator, raw_word: []const u8, ctx: LookupContext) ExpandError!ExpandedWord {
    var ex = Expander{ .allocator = allocator, .raw = raw_word, .ctx = ctx };
    defer ex.out.deinit(allocator);
    try ex.run();
    if (ex.out.items.len > max_arg_len) return ExpandError.ArgumentTooLong;
    const bytes = try ex.out.toOwnedSliceSentinel(allocator, 0);
    return .{ .bytes = bytes, .provenance = ex.prov };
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

test "braced parameter operators" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try store.setLocal("VAR", "hello");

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
    };
    for (cases) |c| {
        const r = try testExpand(&store, c.raw);
        defer std.testing.allocator.free(r.bytes);
        try std.testing.expectEqualStrings(c.want, r.bytes);
    }
    try std.testing.expectError(ExpandError.UnsetParameter, testExpand(&store, "${MISS:?}"));
    try std.testing.expectError(ExpandError.ParameterErrorMessage, testExpand(&store, "${MISS:?bad}"));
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
    try std.testing.expectError(ExpandError.QuoteSpecialCharacter, testExpand(&store, "a*b"));
    try std.testing.expectError(ExpandError.QuoteSpecialCharacter, testExpand(&store, "a(b"));
    const big = try std.testing.allocator.alloc(u8, max_arg_len + 2);
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    try std.testing.expectError(ExpandError.ArgumentTooLong, testExpand(&store, big));
}
