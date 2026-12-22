//! Branch name for the status bar, read straight from `.git` (no `git` process).
//! Repository files are untrusted input: reads are bounded, never block, and a
//! name that is not clean UTF-8 text is not shown.

const std = @import("std");
const linux = std.os.linux;

pub const max_name_bytes: usize = 64;

/// Branch of the repository containing the absolute directory `cwd`, or a short
/// commit id when HEAD is detached. Null outside a repository.
pub fn branch(cwd: []const u8, out: *[max_name_bytes]u8) ?[]const u8 {
    if (cwd.len == 0 or cwd[0] != '/') return null;
    var dir = std.mem.trimEnd(u8, cwd, "/");
    while (true) {
        var head_buf: [1024]u8 = undefined;
        if (readHead(dir, &head_buf)) |head| return parseHead(head, out);
        if (dir.len == 0) return null;
        dir = dir[0 .. std.mem.lastIndexOfScalar(u8, dir, '/') orelse return null];
    }
}

fn readHead(dir: []const u8, buf: *[1024]u8) ?[]const u8 {
    if (readSmall(&.{ dir, "/.git/HEAD" }, buf)) |head| return head;
    // Worktrees and submodules: `.git` is a file that says where the real one is.
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    const link = readSmall(&.{ dir, "/.git" }, &link_buf) orelse return null;
    const prefix = "gitdir: ";
    if (!std.mem.startsWith(u8, link, prefix)) return null;
    const target = std.mem.trimEnd(u8, link[prefix.len..], "\r\n");
    if (target.len == 0) return null;
    if (target[0] == '/') return readSmall(&.{ target, "/HEAD" }, buf);
    return readSmall(&.{ dir, "/", target, "/HEAD" }, buf);
}

/// Reads the start of a regular file. NONBLOCK keeps a planted FIFO from
/// freezing the console; NOCTTY keeps a planted terminal from becoming ours.
fn readSmall(parts: []const []const u8, buf: []u8) ?[]const u8 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var len: usize = 0;
    for (parts) |part| {
        if (std.mem.indexOfScalar(u8, part, 0) != null) return null;
        if (len + part.len >= path_buf.len) return null;
        @memcpy(path_buf[len..][0..part.len], part);
        len += part.len;
    }
    path_buf[len] = 0;
    const opened = linux.open(@ptrCast(&path_buf), .{ .CLOEXEC = true, .NONBLOCK = true, .NOCTTY = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return null;
    const fd: i32 = @intCast(opened);
    defer _ = linux.close(fd);
    const n = linux.read(fd, buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS or n == 0) return null;
    return buf[0..n];
}

fn parseHead(head: []const u8, out: *[max_name_bytes]u8) ?[]const u8 {
    const line = std.mem.trimEnd(u8, head[0 .. std.mem.indexOfScalar(u8, head, '\n') orelse head.len], " \r");
    if (std.mem.startsWith(u8, line, "ref: ")) {
        var name = std.mem.trimStart(u8, line["ref: ".len..], " ");
        if (std.mem.startsWith(u8, name, "refs/heads/")) name = name["refs/heads/".len..];
        // `.invalid` is the placeholder git leaves in reftable repositories.
        if (name.len == 0 or std.mem.eql(u8, name, ".invalid")) return null;
        return copyName(name, out);
    }
    if (line.len != 40 and line.len != 64) return null;
    for (line) |ch| if (!std.ascii.isHex(ch)) return null;
    @memcpy(out[0..7], line[0..7]);
    return out[0..7];
}

/// Copies printable UTF-8, ending in `…` when the name does not fit.
fn copyName(name: []const u8, out: *[max_name_bytes]u8) ?[]const u8 {
    const ellipsis = "…";
    const view = std.unicode.Utf8View.init(name) catch return null;
    var it = view.iterator();
    var fit: usize = 0;
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch return null;
        switch (cp) {
            0...0x20, 0x7f...0xa0, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff => return null,
            else => {},
        }
        if (it.i <= out.len - ellipsis.len) fit = it.i;
    }
    if (name.len <= out.len) {
        @memcpy(out[0..name.len], name);
        return out[0..name.len];
    }
    @memcpy(out[0..fit], name[0..fit]);
    @memcpy(out[fit..][0..ellipsis.len], ellipsis);
    return out[0 .. fit + ellipsis.len];
}

test "HEAD parsing: branch, detached, hostile and oversized names" {
    var out: [max_name_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("main", parseHead("ref: refs/heads/main\n", &out).?);
    try std.testing.expectEqualStrings("ui/año-1", parseHead("ref: refs/heads/ui/año-1\n", &out).?);
    try std.testing.expectEqualStrings("64c6917", parseHead("64c6917" ++ "a" ** 33 ++ "\n", &out).?);
    try std.testing.expect(parseHead("ref: refs/heads/.invalid\n", &out) == null);
    try std.testing.expect(parseHead("ref: refs/heads/a\x1b[31m\n", &out) == null);
    try std.testing.expect(parseHead("ref: refs/heads/a\u{202e}b\n", &out) == null);
    try std.testing.expect(parseHead("ref: refs/heads/\xff\n", &out) == null);
    try std.testing.expect(parseHead("garbage\n", &out) == null);
    try std.testing.expect(parseHead("", &out) == null);
    const long = parseHead("ref: refs/heads/" ++ "ñ" ** 60, &out).?;
    try std.testing.expect(long.len <= max_name_bytes and std.mem.endsWith(u8, long, "ñ…"));
}

test "branch walks up, follows worktree links, and does not block on a FIFO" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git/worktrees/wt");
    try tmp.dir.createDirPath(io, "repo/src/deep");
    try tmp.dir.createDirPath(io, "wt/sub");
    try tmp.dir.createDirPath(io, "fifo/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/worktrees/wt/HEAD", .data = "ref: refs/heads/feature\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "wt/.git", .data = "gitdir: ../repo/.git/worktrees/wt\n" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var out: [max_name_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("main", branch(try std.fmt.bufPrint(&path_buf, "{s}/repo/src/deep", .{root}), &out).?);
    try std.testing.expectEqualStrings("feature", branch(try std.fmt.bufPrint(&path_buf, "{s}/wt/sub", .{root}), &out).?);

    const fifo = try std.fmt.bufPrintZ(&path_buf, "{s}/fifo/.git/HEAD", .{root});
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknod(fifo.ptr, linux.S.IFIFO | 0o600, 0)));
    var small: [16]u8 = undefined;
    try std.testing.expect(readSmall(&.{fifo}, &small) == null);
    try std.testing.expect(branch("/", &out) == null);
    try std.testing.expect(branch("relative", &out) == null);
}
