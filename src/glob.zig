//! Provenance-aware, fail-closed glob matcher for IZhyll.
//! Uses `std.os.linux` directly (no libc) for directory walking and `statx`.

const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;

pub const max_matches: usize = 4096;

pub const Error = error{
    NoGlobMatch,
    TooManyMatches,
    InvalidPattern,
    InvalidPath,
    OutOfMemory,
};

/// One byte of a pattern together with its quoting provenance.
pub const PatternAtom = struct { byte: u8, quoted: bool };

/// Convert a raw pattern string into atoms, all unquoted.
pub fn atomsFromRaw(allocator: std.mem.Allocator, raw: []const u8) ![]PatternAtom {
    const atoms = try allocator.alloc(PatternAtom, raw.len);
    for (atoms, raw) |*a, c| a.* = .{ .byte = c, .quoted = false };
    return atoms;
}

/// True iff any unquoted atom is an active glob metacharacter (`*`, `?`, or a closed `[...]`).
/// A bare `[` without a closing `]` (such as the POSIX `[` command) is literal, not a glob.
pub fn hasActiveGlob(atoms: []const PatternAtom) bool {
    for (atoms, 0..) |a, i| {
        if (a.quoted) continue;
        if (a.byte == '*' or a.byte == '?') return true;
        if (a.byte == '[' and matchClass(atoms, i, 0) != null) return true;
    }
    return false;
}

/// Match `text` against `pattern` supporting unquoted `*`, `?` and `[...]`
/// classes. Quoted metacharacters match literally. Unclosed `[` fails closed.
pub fn matchPattern(pattern: []const PatternAtom, text: []const u8) bool {
    return matchFrom(pattern, 0, text, 0);
}

fn matchFrom(p: []const PatternAtom, pi: usize, t: []const u8, ti: usize) bool {
    var i = pi;
    var j = ti;
    while (i < p.len) {
        const a = p[i];
        if (a.quoted) {
            if (j >= t.len or t[j] != a.byte) return false;
            i += 1;
            j += 1;
            continue;
        }
        switch (a.byte) {
            '*' => {
                var k = i;
                while (k < p.len and !p[k].quoted and p[k].byte == '*') k += 1;
                var n = j;
                while (true) {
                    if (matchFrom(p, k, t, n)) return true;
                    if (n >= t.len) return false;
                    n += 1;
                }
            },
            '?' => {
                if (j >= t.len) return false;
                i += 1;
                j += 1;
            },
            '[' => {
                if (j >= t.len) return false;
                const res = matchClass(p, i, t[j]) orelse return false;
                if (!res.matched) return false;
                i = res.end;
                j += 1;
            },
            else => {
                if (j >= t.len or t[j] != a.byte) return false;
                i += 1;
                j += 1;
            },
        }
    }
    return j == t.len;
}

const ClassResult = struct { matched: bool, end: usize };

fn matchClass(p: []const PatternAtom, bi: usize, c: u8) ?ClassResult {
    var i = bi + 1;
    var negate = false;
    if (i < p.len and !p[i].quoted and (p[i].byte == '!' or p[i].byte == '^')) {
        negate = true;
        i += 1;
    }
    var matched = false;
    var first = true;
    while (i < p.len) {
        const a = p[i];
        if (!a.quoted and a.byte == ']' and !first) {
            return .{ .matched = matched != negate, .end = i + 1 };
        }
        first = false;
        if (i + 2 < p.len and !p[i + 1].quoted and p[i + 1].byte == '-' and
            !(!p[i + 2].quoted and p[i + 2].byte == ']'))
        {
            const lo = a.byte;
            const hi = p[i + 2].byte;
            if (lo <= c and c <= hi) matched = true;
            i += 3;
        } else {
            if (a.byte == c) matched = true;
            i += 1;
        }
    }
    return null;
}

const Segment = struct {
    atoms: []const PatternAtom,
    dir_only: bool,
};

fn isDir(path_z: [:0]const u8) bool {
    var stx: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path_z, 0, .{ .TYPE = true }, &stx);
    if (linux.errno(rc) != .SUCCESS) return false;
    return (stx.mode & linux.S.IFMT) == linux.S.IFDIR;
}

fn exists(path_z: [:0]const u8) bool {
    var stx: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path_z, 0, .{ .TYPE = true }, &stx);
    return linux.errno(rc) == .SUCCESS;
}

fn hasUnclosedClass(atoms: []const PatternAtom) bool {
    var i: usize = 0;
    while (i < atoms.len) : (i += 1) {
        const a = atoms[i];
        if (a.quoted or a.byte != '[') continue;
        const res = matchClass(atoms, i, 0) orelse return true;
        i = res.end - 1;
    }
    return false;
}

fn resolveFsPath(allocator: std.mem.Allocator, cwd: []const u8, rel_or_abs: []const u8, absolute: bool) ![:0]u8 {
    if (absolute) {
        return allocator.dupeZ(u8, if (rel_or_abs.len == 0) "/" else rel_or_abs);
    }
    const base = if (cwd.len == 0) "." else cwd;
    if (rel_or_abs.len == 0) return allocator.dupeZ(u8, base);
    if (base[base.len - 1] == '/') {
        return std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ base, rel_or_abs }, 0);
    }
    return std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ base, rel_or_abs }, 0);
}

/// Expand a glob pattern relative to `cwd` (or absolutely). Caller owns results.
pub fn expand(allocator: std.mem.Allocator, cwd: []const u8, atoms: []const PatternAtom) Error![][:0]u8 {
    if (atoms.len == 0) return Error.InvalidPath;
    if (hasUnclosedClass(atoms)) return Error.InvalidPattern;

    var segs: std.ArrayList(Segment) = .empty;
    defer segs.deinit(allocator);

    var absolute = false;
    var start: usize = 0;
    if (atoms[0].byte == '/') {
        absolute = true;
        start = 1;
    }
    var i = start;
    while (i <= atoms.len) {
        if (i == atoms.len or atoms[i].byte == '/') {
            const seg = atoms[start..i];
            const dir_only = i < atoms.len;
            if (seg.len > 0) try segs.append(allocator, .{ .atoms = seg, .dir_only = dir_only });
            start = i + 1;
        }
        if (i == atoms.len) break;
        i += 1;
    }
    if (segs.items.len == 0) return Error.InvalidPath;
    const trailing_slash = atoms[atoms.len - 1].byte == '/';

    var level: std.ArrayList([:0]u8) = .empty;
    defer {
        for (level.items) |p| allocator.free(p);
        level.deinit(allocator);
    }
    try level.append(allocator, try allocator.dupeZ(u8, if (absolute) "/" else ""));

    for (segs.items, 0..) |seg, si| {
        const last = si == segs.items.len - 1;
        var next: std.ArrayList([:0]u8) = .empty;
        errdefer {
            for (next.items) |p| allocator.free(p);
            next.deinit(allocator);
        }

        const seg_atoms = seg.atoms;
        const literal_dot = seg_atoms.len == 1 and seg_atoms[0].byte == '.';
        const literal_dotdot = seg_atoms.len == 2 and seg_atoms[0].byte == '.' and seg_atoms[1].byte == '.';
        const allow_dot = seg_atoms.len > 0 and seg_atoms[0].byte == '.';
        const has_wild = hasActiveGlob(seg_atoms);
        const need_dir = seg.dir_only or !last;

        for (level.items) |prefix| {
            if (!has_wild) {
                const candidate = try joinPath(allocator, prefix, seg_atoms, last and trailing_slash);
                errdefer allocator.free(candidate);
                const fs_path = try resolveFsPath(allocator, cwd, candidate, absolute);
                defer allocator.free(fs_path);
                if (need_dir) {
                    if (!isDir(fs_path)) {
                        allocator.free(candidate);
                        continue;
                    }
                } else if (!exists(fs_path)) {
                    allocator.free(candidate);
                    continue;
                }
                if (next.items.len >= max_matches) {
                    allocator.free(candidate);
                    return Error.TooManyMatches;
                }
                try next.append(allocator, candidate);
                continue;
            }

            const dir_fs = try resolveFsPath(allocator, cwd, prefix, absolute);
            defer allocator.free(dir_fs);
            const fd_rc = linux.open(dir_fs, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
            if (linux.errno(fd_rc) != .SUCCESS) continue;
            const fd: i32 = @intCast(fd_rc);
            defer _ = linux.close(fd);

            var buf: [8192]u8 align(@alignOf(linux.dirent64)) = undefined;
            while (true) {
                const n = linux.getdents64(fd, &buf, buf.len);
                if (linux.errno(n) != .SUCCESS or n == 0) break;
                var off: usize = 0;
                while (off < n) {
                    const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
                    const reclen = ent.reclen;
                    if (reclen == 0) break;
                    const np: [*:0]const u8 = @ptrCast(buf[off + @offsetOf(linux.dirent64, "name") ..].ptr);
                    const name = std.mem.span(np);
                    off += reclen;

                    const is_dot = std.mem.eql(u8, name, ".");
                    const is_dotdot = std.mem.eql(u8, name, "..");
                    if ((is_dot or is_dotdot) and !(literal_dot or literal_dotdot)) continue;
                    if (name.len > 0 and name[0] == '.' and !allow_dot) continue;
                    if (!matchPattern(seg_atoms, name)) continue;

                    const maybe_dir: ?bool = if (ent.type == linux.DT.DIR)
                        true
                    else if (ent.type == linux.DT.UNKNOWN or ent.type == linux.DT.LNK)
                        null
                    else
                        false;

                    const child = try joinName(allocator, prefix, name, last and trailing_slash);
                    errdefer allocator.free(child);
                    if (need_dir) {
                        const ok_dir = maybe_dir orelse blk: {
                            const fs_child = try resolveFsPath(allocator, cwd, child, absolute);
                            defer allocator.free(fs_child);
                            break :blk isDir(fs_child);
                        };
                        if (!ok_dir) {
                            allocator.free(child);
                            continue;
                        }
                    }

                    if (next.items.len >= max_matches) {
                        allocator.free(child);
                        return Error.TooManyMatches;
                    }
                    try next.append(allocator, child);
                }
            }
        }

        for (level.items) |p| allocator.free(p);
        level.deinit(allocator);
        level = next;
        if (level.items.len == 0) return Error.NoGlobMatch;
    }

    if (level.items.len == 0) return Error.NoGlobMatch;
    std.mem.sort([:0]u8, level.items, {}, struct {
        fn lt(_: void, a: [:0]u8, b: [:0]u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return level.toOwnedSlice(allocator);
}

fn joinPath(allocator: std.mem.Allocator, prefix: []const u8, seg: []const PatternAtom, add_slash: bool) ![:0]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, prefix);
    if (prefix.len > 0 and prefix[prefix.len - 1] != '/') try buf.append(allocator, '/');
    for (seg) |a| try buf.append(allocator, a.byte);
    if (add_slash) try buf.append(allocator, '/');
    return buf.toOwnedSliceSentinel(allocator, 0);
}

fn joinName(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8, add_slash: bool) ![:0]u8 {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try buf.appendSlice(allocator, prefix);
    if (prefix.len > 0 and prefix[prefix.len - 1] != '/') try buf.append(allocator, '/');
    try buf.appendSlice(allocator, name);
    if (add_slash) try buf.append(allocator, '/');
    return buf.toOwnedSliceSentinel(allocator, 0);
}

/// Free a slice of matches previously returned by `expand`.
pub fn freeMatches(allocator: std.mem.Allocator, matches: [][:0]u8) void {
    for (matches) |m| allocator.free(m);
    allocator.free(matches);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const test_dir = "/tmp/izhyll-glob-test";

fn setupTestDir() !void {
    try rmTree(test_dir);
    _ = linux.mkdir(test_dir, 0o755);
    _ = linux.mkdir(test_dir ++ "/sub", 0o755);
    _ = linux.mkdir(test_dir ++ "/space dir", 0o755);
    try writeFile(test_dir ++ "/a.zig", "a");
    try writeFile(test_dir ++ "/b.zig", "b");
    try writeFile(test_dir ++ "/.hidden", "h");
    try writeFile(test_dir ++ "/sub/c.zig", "c");
    try writeFile(test_dir ++ "/space dir/d.txt", "d");
}

fn rmTree(path: []const u8) !void {
    const z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(z);
    if (!isDir(z)) {
        _ = linux.unlink(z);
        return;
    }
    const fd_rc = linux.open(z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    var buf: [8192]u8 align(@alignOf(linux.dirent64)) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
            const reclen = ent.reclen;
            if (reclen == 0) break;
            const np: [*:0]const u8 = @ptrCast(buf[off + @offsetOf(linux.dirent64, "name") ..].ptr);
            const name = std.mem.span(np);
            off += reclen;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            const child = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/{s}", .{ path, name }, 0);
            defer testing.allocator.free(child);
            try rmTree(child);
        }
    }
    _ = linux.rmdir(z);
}

fn writeFile(path_z: [:0]const u8, contents: []const u8) !void {
    const fd_rc = linux.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(fd_rc) != .SUCCESS) return error.OpenFailed;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    _ = linux.write(fd, contents.ptr, contents.len);
}

test "expand *.zig excludes dotfiles and sorts" {
    try setupTestDir();
    const atoms = try atomsFromRaw(testing.allocator, "*.zig");
    defer testing.allocator.free(atoms);
    const m = try expand(testing.allocator, test_dir, atoms);
    defer freeMatches(testing.allocator, m);
    try testing.expectEqual(@as(usize, 2), m.len);
    try testing.expectEqualStrings("a.zig", m[0]);
    try testing.expectEqualStrings("b.zig", m[1]);
}

test "expand .* matches hidden but not . or .." {
    try setupTestDir();
    const atoms = try atomsFromRaw(testing.allocator, ".*");
    defer testing.allocator.free(atoms);
    const m = try expand(testing.allocator, test_dir, atoms);
    defer freeMatches(testing.allocator, m);
    try testing.expectEqual(@as(usize, 1), m.len);
    try testing.expectEqualStrings(".hidden", m[0]);
}

test "expand subdirectory, spaced dir, and trailing slash dirs" {
    try setupTestDir();
    {
        const atoms = try atomsFromRaw(testing.allocator, "sub/*.zig");
        defer testing.allocator.free(atoms);
        const m = try expand(testing.allocator, test_dir, atoms);
        defer freeMatches(testing.allocator, m);
        try testing.expectEqual(@as(usize, 1), m.len);
        try testing.expectEqualStrings("sub/c.zig", m[0]);
    }
    {
        const pat = try testing.allocator.alloc(PatternAtom, "space dir".len + 1 + "*.txt".len);
        defer testing.allocator.free(pat);
        for ("space dir", 0..) |c, idx| pat[idx] = .{ .byte = c, .quoted = true };
        pat["space dir".len] = .{ .byte = '/', .quoted = false };
        for ("*.txt", 0..) |c, idx| pat["space dir".len + 1 + idx] = .{ .byte = c, .quoted = false };
        const m = try expand(testing.allocator, test_dir, pat);
        defer freeMatches(testing.allocator, m);
        try testing.expectEqual(@as(usize, 1), m.len);
        try testing.expectEqualStrings("space dir/d.txt", m[0]);
    }
    {
        const atoms = try atomsFromRaw(testing.allocator, "*/");
        defer testing.allocator.free(atoms);
        const m = try expand(testing.allocator, test_dir, atoms);
        defer freeMatches(testing.allocator, m);
        try testing.expectEqual(@as(usize, 2), m.len);
        try testing.expectEqualStrings("space dir/", m[0]);
        try testing.expectEqualStrings("sub/", m[1]);
    }
}

test "matchPattern classes, question mark, quoted star" {
    const a = testing.allocator;
    {
        const p = try atomsFromRaw(a, "a?c");
        defer a.free(p);
        try testing.expect(matchPattern(p, "abc"));
        try testing.expect(!matchPattern(p, "ac"));
        try testing.expect(!matchPattern(p, "abbc"));
    }
    {
        const p = try atomsFromRaw(a, "[a-b]x");
        defer a.free(p);
        try testing.expect(matchPattern(p, "ax"));
        try testing.expect(matchPattern(p, "bx"));
        try testing.expect(!matchPattern(p, "cx"));
    }
    {
        const p = try atomsFromRaw(a, "[!a]z");
        defer a.free(p);
        try testing.expect(matchPattern(p, "bz"));
        try testing.expect(!matchPattern(p, "az"));
    }
    {
        const p = try atomsFromRaw(a, "[^a]z");
        defer a.free(p);
        try testing.expect(matchPattern(p, "bz"));
        try testing.expect(!matchPattern(p, "az"));
    }
    {
        const p = try a.alloc(PatternAtom, 1);
        defer a.free(p);
        p[0] = .{ .byte = '*', .quoted = true };
        try testing.expect(matchPattern(p, "*"));
        try testing.expect(!matchPattern(p, "x"));
        try testing.expect(!matchPattern(p, ""));
    }
    {
        const p = try atomsFromRaw(a, "[ab");
        defer a.free(p);
        try testing.expect(!matchPattern(p, "a"));
    }
}

test "hasActiveGlob false when wildcards quoted" {
    const a = testing.allocator;
    const p = try a.alloc(PatternAtom, 3);
    defer a.free(p);
    p[0] = .{ .byte = '*', .quoted = true };
    p[1] = .{ .byte = '?', .quoted = true };
    p[2] = .{ .byte = '[', .quoted = true };
    try testing.expect(!hasActiveGlob(p));
    p[1].quoted = false;
    try testing.expect(hasActiveGlob(p));

    // Bare `[` (POSIX test builtin) has no closing `]` and is NOT an active glob.
    const bare_bracket = try atomsFromRaw(a, "[");
    defer a.free(bare_bracket);
    try testing.expect(!hasActiveGlob(bare_bracket));

    const closed_class = try atomsFromRaw(a, "[a-z]");
    defer a.free(closed_class);
    try testing.expect(hasActiveGlob(closed_class));
}

test "zero match fails closed with NoGlobMatch, no leaks" {
    try setupTestDir();
    const atoms = try atomsFromRaw(testing.allocator, "*.nope");
    defer testing.allocator.free(atoms);
    try testing.expectError(Error.NoGlobMatch, expand(testing.allocator, test_dir, atoms));
}
