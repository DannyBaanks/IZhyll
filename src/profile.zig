//! Aliases, signal traps, and declarative workspace profiles.

const std = @import("std");
const contracts = @import("contracts.zig");
const policy = @import("policy.zig");

pub const max_alias_depth: usize = 16;
pub const max_profile_output_bytes: usize = 16 * 1024 * 1024;

pub const Error = error{
    OutOfMemory,
    InvalidAliasName,
    AliasCycle,
    InvalidTrap,
    InvalidProfile,
    UnsafeWriteRoot,
};

fn validAliasName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c < 0x21 or c > 0x7e) return false;
        switch (c) {
            '=', '\'', '"', '/', '$', ';', '|', '&', '<', '>', '(', ')' => return false,
            else => {},
        }
    }
    return true;
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn appendQuoted(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try out.append(allocator, '\'');
    for (value) |c| {
        if (c == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, c);
        }
    }
    try out.append(allocator, '\'');
}

pub const AliasTable = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) AliasTable {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *AliasTable) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.map.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn set(self: *AliasTable, name: []const u8, value: []const u8) Error!void {
        if (!validAliasName(name)) return error.InvalidAliasName;
        if (self.map.getPtr(name)) |stored| {
            const replacement = try self.allocator.dupe(u8, value);
            self.allocator.free(stored.*);
            stored.* = replacement;
            return;
        }

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const owned_value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_value);
        try self.map.put(self.allocator, owned_name, owned_value);
    }

    pub fn unset(self: *AliasTable, name: []const u8) bool {
        const removed = self.map.fetchRemove(name) orelse return false;
        self.allocator.free(removed.key);
        self.allocator.free(removed.value);
        return true;
    }

    pub fn get(self: *const AliasTable, name: []const u8) ?[]const u8 {
        return self.map.get(name);
    }

    pub fn formatList(self: *const AliasTable, allocator: std.mem.Allocator) ![]u8 {
        var names = try allocator.alloc([]const u8, self.map.count());
        defer allocator.free(names);
        var count: usize = 0;
        var it = self.map.iterator();
        while (it.next()) |entry| : (count += 1) names[count] = entry.key_ptr.*;
        std.mem.sort([]const u8, names, {}, lessThanString);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        for (names) |name| {
            try out.appendSlice(allocator, "alias ");
            try out.appendSlice(allocator, name);
            try out.append(allocator, '=');
            try appendQuoted(allocator, &out, self.map.get(name).?);
            try out.append(allocator, '\n');
        }
        return out.toOwnedSlice(allocator);
    }

    /// Resolve the command word through aliases, preserving any suffix words
    /// introduced by an alias value. A repeated first word ends a self-wrap.
    pub fn resolveFirstWord(self: *const AliasTable, allocator: std.mem.Allocator, cmd_word: []const u8) Error!?[]u8 {
        const initial = self.map.get(cmd_word) orelse return null;
        var current = try allocator.dupe(u8, initial);
        errdefer allocator.free(current);

        var seen: [max_alias_depth][]u8 = undefined;
        var seen_count: usize = 0;
        seen[seen_count] = try allocator.dupe(u8, cmd_word);
        seen_count += 1;
        defer for (seen[0..seen_count]) |name| allocator.free(name);

        var expansions: usize = 1;
        while (true) {
            const word_start = std.mem.indexOfNone(u8, current, " \t\r\n") orelse return current;
            var word_end = word_start;
            while (word_end < current.len and !std.ascii.isWhitespace(current[word_end])) : (word_end += 1) {}
            const first = current[word_start..word_end];
            const next_value = self.map.get(first) orelse return current;

            // Conventional self-wrapping aliases such as ls='ls --color=auto'
            // are one expansion, not a cycle.
            if (std.mem.eql(u8, first, seen[seen_count - 1])) return current;
            for (seen[0..seen_count]) |prior| {
                if (std.mem.eql(u8, prior, first)) return error.AliasCycle;
            }
            if (expansions >= max_alias_depth) return error.AliasCycle;

            const remembered = try allocator.dupe(u8, first);
            errdefer allocator.free(remembered);

            const prefix = current[0..word_start];
            const suffix = current[word_end..];
            var next = std.ArrayList(u8).empty;
            errdefer next.deinit(allocator);
            try next.appendSlice(allocator, prefix);
            try next.appendSlice(allocator, next_value);
            try next.appendSlice(allocator, suffix);

            const replacement = try next.toOwnedSlice(allocator);
            allocator.free(current);
            current = replacement;
            seen[seen_count] = remembered;
            seen_count += 1;
            expansions += 1;
        }
    }
};

pub const TrapKind = enum { exit, int, term, hup, err };

fn trapIndex(kind: TrapKind) usize {
    return @intFromEnum(kind);
}

fn trapName(kind: TrapKind) []const u8 {
    return switch (kind) {
        .exit => "EXIT",
        .int => "INT",
        .term => "TERM",
        .hup => "HUP",
        .err => "ERR",
    };
}

pub const TrapTable = struct {
    allocator: std.mem.Allocator,
    slots: [5]?[]u8 = [_]?[]u8{null} ** 5,

    pub fn init(allocator: std.mem.Allocator) TrapTable {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *TrapTable) void {
        for (&self.slots) |*slot| {
            if (slot.*) |command| self.allocator.free(command);
            slot.* = null;
        }
        self.* = undefined;
    }

    pub fn parseKind(spec: []const u8) Error!TrapKind {
        if (std.ascii.eqlIgnoreCase(spec, "EXIT") or std.mem.eql(u8, spec, "0")) return .exit;
        if (std.ascii.eqlIgnoreCase(spec, "INT") or std.ascii.eqlIgnoreCase(spec, "SIGINT") or std.mem.eql(u8, spec, "2")) return .int;
        if (std.ascii.eqlIgnoreCase(spec, "TERM") or std.ascii.eqlIgnoreCase(spec, "SIGTERM") or std.mem.eql(u8, spec, "15")) return .term;
        if (std.ascii.eqlIgnoreCase(spec, "HUP") or std.ascii.eqlIgnoreCase(spec, "SIGHUP") or std.mem.eql(u8, spec, "1")) return .hup;
        if (std.ascii.eqlIgnoreCase(spec, "ERR")) return .err;
        return error.InvalidTrap;
    }

    pub fn set(self: *TrapTable, kind: TrapKind, command: []const u8) Error!void {
        const replacement = try self.allocator.dupe(u8, command);
        const slot = &self.slots[trapIndex(kind)];
        if (slot.*) |old| self.allocator.free(old);
        slot.* = replacement;
    }

    pub fn clear(self: *TrapTable, kind: TrapKind) void {
        const slot = &self.slots[trapIndex(kind)];
        if (slot.*) |old| self.allocator.free(old);
        slot.* = null;
    }

    pub fn get(self: *const TrapTable, kind: TrapKind) ?[]const u8 {
        return self.slots[trapIndex(kind)];
    }

    pub fn formatList(self: *const TrapTable, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        inline for (.{ TrapKind.exit, TrapKind.int, TrapKind.term, TrapKind.hup, TrapKind.err }) |kind| {
            if (self.get(kind)) |command| {
                try out.appendSlice(allocator, "trap ");
                try appendQuoted(allocator, &out, command);
                try out.append(allocator, ' ');
                try out.appendSlice(allocator, trapName(kind));
                try out.append(allocator, '\n');
            }
        }
        return out.toOwnedSlice(allocator);
    }
};

pub const Profile = struct {
    mode: ?contracts.SecurityMode = null,
    safe_delete: bool = false,
    allow_write: []const []const u8 = &.{},
    protected_paths: []const []const u8 = &.{},
    max_output_bytes: ?usize = null,
    receipts: ?[]const u8 = null,

    pub fn deinit(self: *Profile, allocator: std.mem.Allocator) void {
        for (self.allow_write) |path| allocator.free(path);
        if (self.allow_write.len > 0) allocator.free(self.allow_write);
        for (self.protected_paths) |path| allocator.free(path);
        if (self.protected_paths.len > 0) allocator.free(self.protected_paths);
        if (self.receipts) |path| allocator.free(path);
        self.* = undefined;
    }
};

const RawProfile = struct {
    mode: ?[]const u8 = null,
    safe_delete: bool = false,
    allow_write: []const []const u8 = &.{},
    protected_paths: []const []const u8 = &.{},
    max_output_bytes: ?usize = null,
    receipts: ?[]const u8 = null,
};

fn parseMode(value: []const u8) Error!contracts.SecurityMode {
    if (std.mem.eql(u8, value, "readonly")) return .readonly;
    if (std.mem.eql(u8, value, "workspace_safe")) return .workspace_safe;
    if (std.mem.eql(u8, value, "workspace_dev")) return .workspace_dev;
    return error.InvalidProfile;
}

fn normalizeProfilePaths(
    allocator: std.mem.Allocator,
    workspace_root: []const u8,
    paths: []const []const u8,
    reject_root: bool,
) Error![]const []const u8 {
    if (paths.len == 0) return &.{};
    const normalized = try allocator.alloc([]const u8, paths.len);
    var initialized: usize = 0;
    errdefer {
        for (normalized[0..initialized]) |path| allocator.free(path);
        allocator.free(normalized);
    }
    for (paths) |raw| {
        if (raw.len == 0 or std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidProfile;
        if (reject_root and std.mem.eql(u8, raw, "/")) return error.UnsafeWriteRoot;
        const path = policy.normalizePath(allocator, workspace_root, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidProfile,
        };
        if (reject_root and std.mem.eql(u8, path, "/")) {
            allocator.free(path);
            return error.UnsafeWriteRoot;
        }
        normalized[initialized] = path;
        initialized += 1;
    }
    return normalized;
}

pub fn parseProfile(allocator: std.mem.Allocator, json_bytes: []const u8, workspace_root: []const u8) Error!Profile {
    const parsed = std.json.parseFromSlice(RawProfile, allocator, json_bytes, .{
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProfile,
    };
    defer parsed.deinit();

    const raw = parsed.value;
    var result: Profile = .{
        .safe_delete = raw.safe_delete,
        .max_output_bytes = raw.max_output_bytes,
    };
    errdefer result.deinit(allocator);

    if (raw.mode) |mode| result.mode = try parseMode(mode);
    if (raw.max_output_bytes) |limit| {
        if (limit == 0 or limit > max_profile_output_bytes) return error.InvalidProfile;
    }
    result.allow_write = try normalizeProfilePaths(allocator, workspace_root, raw.allow_write, true);
    result.protected_paths = try normalizeProfilePaths(allocator, workspace_root, raw.protected_paths, false);
    if (raw.receipts) |receipts| result.receipts = try allocator.dupe(u8, receipts);
    return result;
}

fn strictness(mode: contracts.SecurityMode) u2 {
    return switch (mode) {
        .readonly => 2,
        .workspace_safe => 1,
        .workspace_dev => 0,
    };
}

pub fn effectiveMode(cli_mode: contracts.SecurityMode, cli_explicit: bool, profile_mode: ?contracts.SecurityMode) contracts.SecurityMode {
    const requested = profile_mode orelse return cli_mode;
    if (!cli_explicit) return requested;
    return if (strictness(cli_mode) >= strictness(requested)) cli_mode else requested;
}

test "AliasTable set get unset format and resolve" {
    const allocator = std.testing.allocator;
    var aliases = AliasTable.init(allocator);
    defer aliases.deinit();

    try aliases.set("ls", "ls -la");
    try std.testing.expectEqualStrings("ls -la", aliases.get("ls").?);
    const self_wrapped = (try aliases.resolveFirstWord(allocator, "ls")).?;
    defer allocator.free(self_wrapped);
    try std.testing.expectEqualStrings("ls -la", self_wrapped);

    try aliases.set("a", "b");
    try aliases.set("b", "echo hi");
    const chain = (try aliases.resolveFirstWord(allocator, "a")).?;
    defer allocator.free(chain);
    try std.testing.expectEqualStrings("echo hi", chain);

    try aliases.set("cycle_a", "cycle_b");
    try aliases.set("cycle_b", "cycle_a");
    try std.testing.expectError(error.AliasCycle, aliases.resolveFirstWord(allocator, "cycle_a"));
    try std.testing.expectError(error.InvalidAliasName, aliases.set("bad/name", "value"));

    const listing = try aliases.formatList(allocator);
    defer allocator.free(listing);
    try std.testing.expect(std.mem.indexOf(u8, listing, "alias ls='ls -la'\n") != null);
    try std.testing.expect(aliases.unset("ls"));
    try std.testing.expect(!aliases.unset("missing"));
    try std.testing.expect(aliases.get("ls") == null);
}

test "TrapTable parses, sets, clears, and formats traps" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(TrapKind.exit, try TrapTable.parseKind("EXIT"));
    try std.testing.expectEqual(TrapKind.exit, try TrapTable.parseKind("0"));
    try std.testing.expectEqual(TrapKind.int, try TrapTable.parseKind("SIGINT"));
    try std.testing.expectEqual(TrapKind.int, try TrapTable.parseKind("int"));
    try std.testing.expectEqual(TrapKind.term, try TrapTable.parseKind("15"));
    try std.testing.expectEqual(TrapKind.err, try TrapTable.parseKind("ERR"));
    try std.testing.expectError(error.InvalidTrap, TrapTable.parseKind("KILL"));

    var traps = TrapTable.init(allocator);
    defer traps.deinit();
    try traps.set(.exit, "echo done");
    try traps.set(.int, "echo interrupted");
    try std.testing.expectEqualStrings("echo done", traps.get(.exit).?);
    const listing = try traps.formatList(allocator);
    defer allocator.free(listing);
    try std.testing.expect(std.mem.indexOf(u8, listing, "trap 'echo done' EXIT\n") != null);
    traps.clear(.exit);
    try std.testing.expect(traps.get(.exit) == null);
}

test "Profile parses strictly, normalizes paths, and keeps CLI mode strict" {
    const allocator = std.testing.allocator;
    var profile = try parseProfile(allocator,
        \\{"mode":"workspace_safe","safe_delete":true,"allow_write":["out","/work/cache"],"protected_paths":["secrets"],"max_output_bytes":4096,"receipts":".izhyll/receipts.jsonl"}
    , "/work");
    defer profile.deinit(allocator);
    try std.testing.expectEqual(contracts.SecurityMode.workspace_safe, profile.mode.?);
    try std.testing.expect(profile.safe_delete);
    try std.testing.expectEqualStrings("/work/out", profile.allow_write[0]);
    try std.testing.expectEqualStrings("/work/cache", profile.allow_write[1]);
    try std.testing.expectEqualStrings("/work/secrets", profile.protected_paths[0]);
    try std.testing.expectEqual(@as(?usize, 4096), profile.max_output_bytes);
    try std.testing.expectEqualStrings(".izhyll/receipts.jsonl", profile.receipts.?);

    try std.testing.expectError(error.InvalidProfile, parseProfile(allocator, "{\"oops\":true}", "/work"));
    try std.testing.expectError(error.UnsafeWriteRoot, parseProfile(allocator, "{\"allow_write\":[\"/\"]}", "/work"));
    try std.testing.expectError(error.InvalidProfile, parseProfile(allocator, "{\"mode\":\"unsafe\"}", "/work"));

    try std.testing.expectEqual(contracts.SecurityMode.readonly, effectiveMode(.readonly, true, .workspace_dev));
    try std.testing.expectEqual(contracts.SecurityMode.workspace_safe, effectiveMode(.workspace_safe, true, .workspace_dev));
    try std.testing.expectEqual(contracts.SecurityMode.workspace_dev, effectiveMode(.readonly, false, .workspace_dev));
    try std.testing.expectEqual(contracts.SecurityMode.readonly, effectiveMode(.readonly, true, null));
}
