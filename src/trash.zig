//! Bounded workspace trash and restore operations.
//! Filesystem access uses Linux syscalls directly so this module has no libc dependency.

const std = @import("std");
const linux = std.os.linux;
const policy = @import("policy.zig");

pub const trash_dir_name = ".izhyll-trash";
/// `LOCK_EX` from the Linux flock(2) ABI (absent from std.os.linux in Zig 0.16).
const lock_exclusive: i32 = 2;
pub const max_entries: usize = 256;
pub const max_total_bytes: u64 = 64 * 1024 * 1024;

pub const Error = error{
    TrashDeniedInMode,
    TargetOutsideWorkspace,
    ProtectedTarget,
    TargetNotFound,
    TrashQuotaExceeded,
    EntryNotFound,
    AlreadyRestored,
    DestinationExists,
    IoFailed,
    InvalidManifest,
    OutOfMemory,
};

pub const EntryKind = enum { file, dir, symlink };

pub const Entry = struct {
    id: []const u8,
    timestamp_ms: i64,
    original_path: []const u8,
    stored_rel: []const u8,
    kind: EntryKind,
    size_bytes: u64,
    sha256: ?[]const u8 = null,
    restored: bool = false,
};

pub const RestoreResult = struct {
    id: []const u8,
    restored_path: []const u8,
    kind: EntryKind,
};

pub const PurgeReport = struct {
    removed_count: usize,
    freed_bytes: u64,
    kept_count: usize,
};

const AddRecord = struct {
    op: []const u8 = "add",
    id: []const u8,
    timestamp_ms: i64,
    original_path: []const u8,
    stored_rel: []const u8,
    kind: EntryKind,
    size_bytes: u64,
    sha256: ?[]const u8 = null,
    restored: bool = false,
};

const Tombstone = struct { op: []const u8, id: []const u8 };
const Loaded = struct { entries: []Entry, max_id: u64 };
const WalkSize = struct { total: u64 = 0, nodes: usize = 0 };

const max_manifest_bytes: usize = 32 * 1024 * 1024;
const max_walk_nodes: usize = 100_000;
const max_walk_depth: usize = 128;

fn mapAlloc(err: anyerror) Error {
    return if (err == error.OutOfMemory) Error.OutOfMemory else Error.IoFailed;
}

fn allocPrint(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) Error![]u8 {
    return std.fmt.allocPrint(allocator, fmt, args) catch |err| return mapAlloc(err);
}

fn serialize(allocator: std.mem.Allocator, value: anytype) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    std.json.Stringify.value(value, .{}, &out.writer) catch |err| return mapAlloc(err);
    return allocator.dupe(u8, out.written()) catch return Error.OutOfMemory;
}

fn normalize(allocator: std.mem.Allocator, cwd: []const u8, path: []const u8) Error![]u8 {
    return policy.normalizePath(allocator, cwd, path) catch |err| switch (err) {
        error.OutOfMemory => Error.OutOfMemory,
        else => Error.TargetOutsideWorkspace,
    };
}

fn rootPath(allocator: std.mem.Allocator, root: []const u8) Error![]u8 {
    return normalize(allocator, "/", root);
}

fn join(allocator: std.mem.Allocator, a: []const u8, b: []const u8) Error![]u8 {
    if (a.len > 0 and a[a.len - 1] == '/') return allocPrint(allocator, "{s}{s}", .{ a, b });
    return allocPrint(allocator, "{s}/{s}", .{ a, b });
}

fn parentPath(allocator: std.mem.Allocator, path: []const u8) Error![]u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return Error.TargetOutsideWorkspace;
    if (slash == 0) return allocator.dupe(u8, "/") catch return Error.OutOfMemory;
    return allocator.dupe(u8, path[0..slash]) catch return Error.OutOfMemory;
}

fn dupZ(allocator: std.mem.Allocator, path: []const u8) Error![:0]u8 {
    return allocator.dupeZ(u8, path) catch return Error.OutOfMemory;
}

fn statPath(allocator: std.mem.Allocator, path: []const u8, no_follow: bool) Error!?linux.Statx {
    const zpath = try dupZ(allocator, path);
    defer allocator.free(zpath);
    var stx: linux.Statx = undefined;
    const flags: u32 = if (no_follow) linux.AT.SYMLINK_NOFOLLOW else 0;
    const rc = linux.statx(linux.AT.FDCWD, zpath, flags, .{ .TYPE = true, .SIZE = true }, &stx);
    if (linux.errno(rc) == .NOENT) return null;
    if (linux.errno(rc) != .SUCCESS) return Error.IoFailed;
    return stx;
}

fn kindFromMode(mode: u16) ?EntryKind {
    return switch (mode & linux.S.IFMT) {
        linux.S.IFREG => .file,
        linux.S.IFDIR => .dir,
        linux.S.IFLNK => .symlink,
        else => null,
    };
}

fn openDir(allocator: std.mem.Allocator, path: []const u8) Error!i32 {
    const zpath = try dupZ(allocator, path);
    defer allocator.free(zpath);
    const rc = linux.open(zpath, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return Error.IoFailed;
    return @intCast(rc);
}

fn canonicalFdPath(allocator: std.mem.Allocator, fd: i32) Error![]u8 {
    const proc_path = try allocPrint(allocator, "/proc/self/fd/{d}", .{fd});
    defer allocator.free(proc_path);
    const zpath = try dupZ(allocator, proc_path);
    defer allocator.free(zpath);
    var buf: [4096]u8 = undefined;
    const n = linux.readlinkat(linux.AT.FDCWD, zpath, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS or n == buf.len) return Error.IoFailed;
    return allocator.dupe(u8, buf[0..n]) catch return Error.OutOfMemory;
}

/// Confirms that the resolved target parent remains under the resolved workspace root.
fn checkPhysicalParent(allocator: std.mem.Allocator, root: []const u8, target: []const u8) Error!void {
    const parent = try parentPath(allocator, target);
    defer allocator.free(parent);
    if (!policy.isWithinRoot(parent, root)) return Error.TargetOutsideWorkspace;

    const root_fd = try openDir(allocator, root);
    defer _ = linux.close(root_fd);
    const parent_fd = try openDir(allocator, parent);
    defer _ = linux.close(parent_fd);
    const canonical_root = try canonicalFdPath(allocator, root_fd);
    defer allocator.free(canonical_root);
    const canonical_parent = try canonicalFdPath(allocator, parent_fd);
    defer allocator.free(canonical_parent);
    if (!policy.isWithinRoot(canonical_parent, canonical_root)) return Error.TargetOutsideWorkspace;
}

fn trashBase(allocator: std.mem.Allocator, root: []const u8) Error![]u8 {
    return join(allocator, root, trash_dir_name);
}

fn itemsPath(allocator: std.mem.Allocator, root: []const u8) Error![]u8 {
    const base = try trashBase(allocator, root);
    defer allocator.free(base);
    return join(allocator, base, "items");
}

fn manifestPath(allocator: std.mem.Allocator, root: []const u8) Error![]u8 {
    const base = try trashBase(allocator, root);
    defer allocator.free(base);
    return join(allocator, base, "manifest.jsonl");
}

fn itemPath(allocator: std.mem.Allocator, root: []const u8, id: []const u8) Error![]u8 {
    const items = try itemsPath(allocator, root);
    defer allocator.free(items);
    return join(allocator, items, id);
}

fn mkdirOne(allocator: std.mem.Allocator, path: []const u8) Error!void {
    const zpath = try dupZ(allocator, path);
    defer allocator.free(zpath);
    const rc = linux.mkdir(zpath, 0o700);
    if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .EXIST) return Error.IoFailed;
    const stx = (try statPath(allocator, path, true)) orelse return Error.IoFailed;
    if ((stx.mode & linux.S.IFMT) != linux.S.IFDIR) return Error.IoFailed;
}

fn ensureStoreDirs(allocator: std.mem.Allocator, root: []const u8) Error!void {
    const base = try trashBase(allocator, root);
    defer allocator.free(base);
    const items = try itemsPath(allocator, root);
    defer allocator.free(items);
    try mkdirOne(allocator, base);
    try mkdirOne(allocator, items);
}

fn readFile(allocator: std.mem.Allocator, path: []const u8, missing_ok: bool) Error!?[]u8 {
    const zpath = try dupZ(allocator, path);
    defer allocator.free(zpath);
    const rc = linux.open(zpath, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) == .NOENT and missing_ok) return null;
    if (linux.errno(rc) != .SUCCESS) return Error.IoFailed;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = linux.read(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) return Error.IoFailed;
        if (n == 0) break;
        if (bytes.items.len > max_manifest_bytes -| n) return Error.InvalidManifest;
        bytes.appendSlice(allocator, buf[0..n]) catch return Error.OutOfMemory;
    }
    return bytes.toOwnedSlice(allocator) catch return Error.OutOfMemory;
}

fn validId(id: []const u8) ?u64 {
    if (id.len < 2 or id[0] != 't') return null;
    const number = std.fmt.parseInt(u64, id[1..], 10) catch return null;
    if (number == 0) return null;
    for (id[1..]) |c| if (!std.ascii.isDigit(c)) return null;
    return number;
}

fn findEntry(entries: []Entry, id: []const u8) ?usize {
    for (entries, 0..) |entry, i| if (std.mem.eql(u8, entry.id, id)) return i;
    return null;
}

fn freeEntryFields(allocator: std.mem.Allocator, entry: Entry) void {
    allocator.free(entry.id);
    allocator.free(entry.original_path);
    allocator.free(entry.stored_rel);
    if (entry.sha256) |hash| allocator.free(hash);
}

fn loadManifest(allocator: std.mem.Allocator, root: []const u8) Error!Loaded {
    const path = try manifestPath(allocator, root);
    defer allocator.free(path);
    const maybe_bytes = try readFile(allocator, path, true);
    if (maybe_bytes == null) return .{ .entries = allocator.alloc(Entry, 0) catch return Error.OutOfMemory, .max_id = 0 };
    const bytes = maybe_bytes.?;
    defer allocator.free(bytes);

    var entries: std.ArrayList(Entry) = .empty;
    errdefer {
        for (entries.items) |entry| freeEntryFields(allocator, entry);
        entries.deinit(allocator);
    }
    var max_id: u64 = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (line.len == 0) continue;
        const parsed_value = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch |err| {
            return if (err == error.OutOfMemory) Error.OutOfMemory else Error.InvalidManifest;
        };
        defer parsed_value.deinit();
        if (parsed_value.value != .object) return Error.InvalidManifest;
        const op_value = parsed_value.value.object.get("op") orelse return Error.InvalidManifest;
        if (op_value != .string) return Error.InvalidManifest;

        if (std.mem.eql(u8, op_value.string, "add")) {
            const parsed = std.json.parseFromSlice(AddRecord, allocator, line, .{}) catch |err| {
                return if (err == error.OutOfMemory) Error.OutOfMemory else Error.InvalidManifest;
            };
            defer parsed.deinit();
            const rec = parsed.value;
            const seq = validId(rec.id) orelse return Error.InvalidManifest;
            max_id = @max(max_id, seq);
            if (findEntry(entries.items, rec.id) != null) return Error.InvalidManifest;
            const item = try itemPath(allocator, root, rec.id);
            defer allocator.free(item);
            const expected_rel = item[root.len + 1 ..];
            if (!std.mem.eql(u8, rec.stored_rel, expected_rel)) return Error.InvalidManifest;
            const entry = Entry{
                .id = allocator.dupe(u8, rec.id) catch return Error.OutOfMemory,
                .timestamp_ms = rec.timestamp_ms,
                .original_path = allocator.dupe(u8, rec.original_path) catch return Error.OutOfMemory,
                .stored_rel = allocator.dupe(u8, rec.stored_rel) catch return Error.OutOfMemory,
                .kind = rec.kind,
                .size_bytes = rec.size_bytes,
                .sha256 = if (rec.sha256) |hash| allocator.dupe(u8, hash) catch return Error.OutOfMemory else null,
                .restored = rec.restored,
            };
            if (entry.sha256) |hash| {
                if (hash.len != 64 or std.mem.indexOfNone(u8, hash, "0123456789abcdef") != null) {
                    freeEntryFields(allocator, entry);
                    return Error.InvalidManifest;
                }
            }
            entries.append(allocator, entry) catch {
                freeEntryFields(allocator, entry);
                return Error.OutOfMemory;
            };
        } else if (std.mem.eql(u8, op_value.string, "restore") or std.mem.eql(u8, op_value.string, "purge")) {
            const parsed = std.json.parseFromSlice(Tombstone, allocator, line, .{}) catch |err| {
                return if (err == error.OutOfMemory) Error.OutOfMemory else Error.InvalidManifest;
            };
            defer parsed.deinit();
            const rec = parsed.value;
            if (validId(rec.id) == null) return Error.InvalidManifest;
            const index = findEntry(entries.items, rec.id) orelse return Error.InvalidManifest;
            if (std.mem.eql(u8, rec.op, "restore")) {
                if (entries.items[index].restored) return Error.InvalidManifest;
                entries.items[index].restored = true;
            } else {
                if (entries.items[index].restored) return Error.InvalidManifest;
                freeEntryFields(allocator, entries.items[index]);
                _ = entries.orderedRemove(index);
            }
        } else return Error.InvalidManifest;
    }
    return .{ .entries = entries.toOwnedSlice(allocator) catch return Error.OutOfMemory, .max_id = max_id };
}

fn appendBytes(fd: i32, bytes: []const u8) Error!void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = linux.write(fd, bytes[off..].ptr, bytes.len - off);
        if (linux.errno(n) != .SUCCESS or n == 0) return Error.IoFailed;
        off += n;
    }
}

fn appendRecord(allocator: std.mem.Allocator, root: []const u8, value: anytype) Error!void {
    const path = try manifestPath(allocator, root);
    defer allocator.free(path);
    const line = try serialize(allocator, value);
    defer allocator.free(line);
    const zpath = try dupZ(allocator, path);
    defer allocator.free(zpath);
    const rc = linux.open(zpath, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return Error.IoFailed;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    try appendBytes(fd, line);
    try appendBytes(fd, "\n");
}

fn sha256File(allocator: std.mem.Allocator, path: []const u8) Error![64]u8 {
    const zpath = try dupZ(allocator, path);
    defer allocator.free(zpath);
    const rc = linux.open(zpath, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return Error.IoFailed;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = linux.read(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) return Error.IoFailed;
        if (n == 0) break;
        hasher.update(buf[0..n]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn addSize(total: *u64, amount: u64) Error!void {
    total.* = std.math.add(u64, total.*, amount) catch return Error.TrashQuotaExceeded;
    if (total.* > max_total_bytes) return Error.TrashQuotaExceeded;
}

fn walkSize(allocator: std.mem.Allocator, path: []const u8, depth: usize, result: *WalkSize) Error!void {
    if (depth > max_walk_depth or result.nodes >= max_walk_nodes) return Error.TrashQuotaExceeded;
    result.nodes += 1;
    const stx = (try statPath(allocator, path, true)) orelse return Error.TargetNotFound;
    const kind = kindFromMode(stx.mode) orelse return Error.IoFailed;
    switch (kind) {
        .file => try addSize(&result.total, stx.size),
        .symlink => {},
        .dir => {
            const fd = try openDir(allocator, path);
            defer _ = linux.close(fd);
            var buf: [8192]u8 align(@alignOf(linux.dirent64)) = undefined;
            while (true) {
                const n = linux.getdents64(fd, &buf, buf.len);
                if (linux.errno(n) != .SUCCESS) return Error.IoFailed;
                if (n == 0) break;
                var off: usize = 0;
                while (off < n) {
                    const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
                    const rec_len: usize = ent.reclen;
                    if (rec_len == 0 or off + rec_len > n) return Error.IoFailed;
                    const name_ptr: [*:0]const u8 = @ptrCast(buf[off + @offsetOf(linux.dirent64, "name") ..].ptr);
                    const name = std.mem.span(name_ptr);
                    off += rec_len;
                    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                    const child = try join(allocator, path, name);
                    defer allocator.free(child);
                    try walkSize(allocator, child, depth + 1, result);
                }
            }
        },
    }
}

fn isTrashPath(path: []const u8, root: []const u8) bool {
    const prefix = std.mem.concat(std.heap.page_allocator, u8, &.{ root, "/", trash_dir_name }) catch return true;
    defer std.heap.page_allocator.free(prefix);
    return policy.isWithinRoot(path, prefix);
}

fn isProtected(allocator: std.mem.Allocator, target: []const u8, root: []const u8, protected_paths: []const []const u8) Error!bool {
    if (std.mem.eql(u8, target, root) or isTrashPath(target, root)) return true;
    for (protected_paths) |raw| {
        const protected = try normalize(allocator, "/", raw);
        defer allocator.free(protected);
        if (std.mem.eql(u8, target, protected)) return true;
        // A protected root path is an exact sentinel; other protected descendants also
        // prevent moving a directory that contains them.
        if (!std.mem.eql(u8, protected, "/") and policy.isWithinRoot(protected, target)) return true;
    }
    return false;
}

fn verifyTargetScope(allocator: std.mem.Allocator, scope: policy.WorkspaceScope, root: []const u8, target: []const u8) Error!void {
    if (scope.mode != .workspace_dev or scope.delete_roots.len == 0) return Error.TrashDeniedInMode;
    if (!policy.isWithinRoot(target, root)) return Error.TargetOutsideWorkspace;
    if (try isProtected(allocator, target, root, scope.protected_paths)) return Error.ProtectedTarget;
    var allowed = false;
    for (scope.delete_roots) |delete_root_raw| {
        const delete_root = try normalize(allocator, "/", delete_root_raw);
        defer allocator.free(delete_root);
        if (policy.isWithinRoot(target, delete_root)) allowed = true;
    }
    if (!allowed) return Error.TargetOutsideWorkspace;
    try checkPhysicalParent(allocator, root, target);
}

/// Moves a workspace target into the bounded trash store and appends an add record.
pub fn trashPath(
    allocator: std.mem.Allocator,
    scope: policy.WorkspaceScope,
    workspace_root: []const u8,
    cwd: []const u8,
    raw_target: []const u8,
    now_ms: i64,
) Error!Entry {
    if (scope.mode != .workspace_dev or scope.delete_roots.len == 0) return Error.TrashDeniedInMode;
    const root = try rootPath(allocator, workspace_root);
    defer allocator.free(root);
    const target = try normalize(allocator, cwd, raw_target);
    defer allocator.free(target);
    try verifyTargetScope(allocator, scope, root, target);
    const stx = (try statPath(allocator, target, true)) orelse return Error.TargetNotFound;
    const kind = kindFromMode(stx.mode) orelse return Error.IoFailed;

    var size: u64 = 0;
    if (kind == .file) {
        size = stx.size;
        if (size > max_total_bytes) return Error.TrashQuotaExceeded;
    } else if (kind == .dir) {
        var walk: WalkSize = .{};
        try walkSize(allocator, target, 0, &walk);
        size = walk.total;
    }

    // Pipeline stages and background jobs can trash concurrently: serialize id allocation.
    try ensureStoreDirs(allocator, root);
    const base = try trashBase(allocator, root);
    defer allocator.free(base);
    const lock_fd = try openDir(allocator, base);
    defer _ = linux.close(lock_fd);
    while (true) {
        const lock_rc = linux.flock(lock_fd, lock_exclusive);
        if (linux.errno(lock_rc) == .INTR) continue;
        if (linux.errno(lock_rc) != .SUCCESS) return Error.IoFailed;
        break;
    }

    const loaded = try loadManifest(allocator, root);
    defer freeEntries(allocator, loaded.entries);
    var active_count: usize = 0;
    var active_bytes: u64 = 0;
    for (loaded.entries) |entry| {
        if (entry.restored) continue;
        active_count += 1;
        active_bytes = std.math.add(u64, active_bytes, entry.size_bytes) catch return Error.TrashQuotaExceeded;
    }
    if (active_count >= max_entries or active_bytes > max_total_bytes or size > max_total_bytes - active_bytes) return Error.TrashQuotaExceeded;

    const seq = std.math.add(u64, loaded.max_id, 1) catch return Error.TrashQuotaExceeded;
    const id = try allocPrint(allocator, "t{d:0>4}", .{seq});
    errdefer allocator.free(id);
    const stored = try itemPath(allocator, root, id);
    defer allocator.free(stored);
    const stored_rel = try allocator.dupe(u8, stored[root.len + 1 ..]);
    errdefer allocator.free(stored_rel);
    const sha = if (kind == .file) try sha256File(allocator, target) else null;
    const sha_owned: ?[]const u8 = if (sha) |hash| try allocator.dupe(u8, &hash) else null;
    errdefer if (sha_owned) |hash| allocator.free(hash);

    const ztarget = try dupZ(allocator, target);
    defer allocator.free(ztarget);
    const zstored = try dupZ(allocator, stored);
    defer allocator.free(zstored);
    const moved = linux.renameat(linux.AT.FDCWD, ztarget, linux.AT.FDCWD, zstored);
    if (linux.errno(moved) != .SUCCESS) return Error.IoFailed;

    const record = AddRecord{
        .id = id,
        .timestamp_ms = now_ms,
        .original_path = target,
        .stored_rel = stored_rel,
        .kind = kind,
        .size_bytes = size,
        .sha256 = sha_owned,
    };
    appendRecord(allocator, root, record) catch |err| {
        _ = linux.renameat(linux.AT.FDCWD, zstored, linux.AT.FDCWD, ztarget);
        return err;
    };

    return .{
        .id = id,
        .timestamp_ms = now_ms,
        .original_path = try allocator.dupe(u8, target),
        .stored_rel = stored_rel,
        .kind = kind,
        .size_bytes = size,
        .sha256 = sha_owned,
    };
}

/// Loads current entries from the append-only manifest.
pub fn listEntries(allocator: std.mem.Allocator, workspace_root: []const u8, include_restored: bool) Error![]Entry {
    const root = try rootPath(allocator, workspace_root);
    defer allocator.free(root);
    const loaded = try loadManifest(allocator, root);
    if (include_restored) return loaded.entries;
    var active: std.ArrayList(Entry) = .empty;
    errdefer {
        for (active.items) |entry| freeEntryFields(allocator, entry);
        active.deinit(allocator);
    }
    for (loaded.entries) |entry| {
        if (entry.restored) {
            freeEntryFields(allocator, entry);
            continue;
        }
        active.append(allocator, entry) catch return Error.OutOfMemory;
    }
    allocator.free(loaded.entries);
    return active.toOwnedSlice(allocator) catch return Error.OutOfMemory;
}

/// Formats active or historical entries as a compact path list.
pub fn formatList(allocator: std.mem.Allocator, entries: []const Entry) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (entries.len == 0) {
        try out.appendSlice(allocator, "(trash empty)\n");
        return out.toOwnedSlice(allocator);
    }
    for (entries) |entry| {
        const kind_name = @tagName(entry.kind);
        const row = try std.fmt.allocPrint(allocator, "{s}  {s:<6} {d}B   {s}\n", .{ entry.id, kind_name, entry.size_bytes, entry.original_path });
        defer allocator.free(row);
        try out.appendSlice(allocator, row);
    }
    return out.toOwnedSlice(allocator);
}

fn ensureRestoreParents(allocator: std.mem.Allocator, root: []const u8, target: []const u8) Error!void {
    const parent = try parentPath(allocator, target);
    defer allocator.free(parent);
    if (!policy.isWithinRoot(parent, root)) return Error.TargetOutsideWorkspace;
    var cursor = try allocator.dupe(u8, root);
    defer allocator.free(cursor);
    var rel = parent[root.len..];
    if (rel.len > 0 and rel[0] == '/') rel = rel[1..];
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |part| {
        if (part.len == 0) continue;
        const next = try join(allocator, cursor, part);
        allocator.free(cursor);
        cursor = next;
        const maybe = try statPath(allocator, cursor, true);
        if (maybe) |stx| {
            if ((stx.mode & linux.S.IFMT) != linux.S.IFDIR) return Error.TargetOutsideWorkspace;
        } else try mkdirOne(allocator, cursor);
    }
    try checkPhysicalParent(allocator, root, target);
}

fn directoryEmpty(allocator: std.mem.Allocator, path: []const u8) Error!bool {
    const fd = try openDir(allocator, path);
    defer _ = linux.close(fd);
    var buf: [4096]u8 align(@alignOf(linux.dirent64)) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) return Error.IoFailed;
        if (n == 0) return true;
        var off: usize = 0;
        while (off < n) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
            const rec_len: usize = ent.reclen;
            if (rec_len == 0 or off + rec_len > n) return Error.IoFailed;
            const name_ptr: [*:0]const u8 = @ptrCast(buf[off + @offsetOf(linux.dirent64, "name") ..].ptr);
            const name = std.mem.span(name_ptr);
            off += rec_len;
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) return false;
        }
    }
}

fn removeOne(allocator: std.mem.Allocator, path: []const u8, directory: bool) Error!void {
    const zpath = try dupZ(allocator, path);
    defer allocator.free(zpath);
    const flags: u32 = if (directory) linux.AT.REMOVEDIR else 0;
    const rc = linux.unlinkat(linux.AT.FDCWD, zpath, flags);
    if (linux.errno(rc) != .SUCCESS) return Error.IoFailed;
}

fn removeTree(allocator: std.mem.Allocator, path: []const u8, depth: usize) Error!void {
    if (depth > max_walk_depth) return Error.IoFailed;
    const stx = (try statPath(allocator, path, true)) orelse return;
    const kind = kindFromMode(stx.mode) orelse return Error.IoFailed;
    if (kind != .dir) return removeOne(allocator, path, false);
    const fd = try openDir(allocator, path);
    defer _ = linux.close(fd);
    var buf: [8192]u8 align(@alignOf(linux.dirent64)) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) return Error.IoFailed;
        if (n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
            const rec_len: usize = ent.reclen;
            if (rec_len == 0 or off + rec_len > n) return Error.IoFailed;
            const name_ptr: [*:0]const u8 = @ptrCast(buf[off + @offsetOf(linux.dirent64, "name") ..].ptr);
            const name = std.mem.span(name_ptr);
            off += rec_len;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            const child = try join(allocator, path, name);
            defer allocator.free(child);
            try removeTree(allocator, child, depth + 1);
        }
    }
    try removeOne(allocator, path, true);
}

fn validateOriginal(allocator: std.mem.Allocator, root: []const u8, entry: Entry) Error!void {
    if (!policy.isWithinRoot(entry.original_path, root) or std.mem.eql(u8, entry.original_path, root) or isTrashPath(entry.original_path, root)) return Error.InvalidManifest;
    const expected = try itemPath(allocator, root, entry.id);
    defer allocator.free(expected);
    if (!std.mem.eql(u8, entry.stored_rel, expected[root.len + 1 ..])) return Error.InvalidManifest;
}

/// Restores an active item by id, or the newest active item with "last"/"latest".
pub fn restoreEntry(allocator: std.mem.Allocator, workspace_root: []const u8, id_or_last: []const u8, force_overwrite: bool) Error!RestoreResult {
    const root = try rootPath(allocator, workspace_root);
    defer allocator.free(root);
    const loaded = try loadManifest(allocator, root);
    defer freeEntries(allocator, loaded.entries);
    var selected: ?usize = null;
    if (std.mem.eql(u8, id_or_last, "last") or std.mem.eql(u8, id_or_last, "latest")) {
        var i = loaded.entries.len;
        while (i > 0) {
            i -= 1;
            if (!loaded.entries[i].restored) {
                selected = i;
                break;
            }
        }
    } else {
        const index = findEntry(loaded.entries, id_or_last) orelse return Error.EntryNotFound;
        if (loaded.entries[index].restored) return Error.AlreadyRestored;
        selected = index;
    }
    const index = selected orelse return Error.EntryNotFound;
    const entry = loaded.entries[index];
    try validateOriginal(allocator, root, entry);
    const stored = try itemPath(allocator, root, entry.id);
    defer allocator.free(stored);
    if ((try statPath(allocator, stored, true)) == null) return Error.EntryNotFound;
    const destination = entry.original_path;
    try ensureRestoreParents(allocator, root, destination);
    if (try statPath(allocator, destination, true)) |dest_stat| {
        if (!force_overwrite) return Error.DestinationExists;
        const dest_kind = kindFromMode(dest_stat.mode) orelse return Error.DestinationExists;
        if (dest_kind == .dir and !(try directoryEmpty(allocator, destination))) return Error.DestinationExists;
        try removeOne(allocator, destination, dest_kind == .dir);
    }

    const zstored = try dupZ(allocator, stored);
    defer allocator.free(zstored);
    const zdest = try dupZ(allocator, destination);
    defer allocator.free(zdest);
    const moved = linux.renameat(linux.AT.FDCWD, zstored, linux.AT.FDCWD, zdest);
    if (linux.errno(moved) != .SUCCESS) return Error.IoFailed;
    appendRecord(allocator, root, Tombstone{ .op = "restore", .id = entry.id }) catch |err| {
        _ = linux.renameat(linux.AT.FDCWD, zdest, linux.AT.FDCWD, zstored);
        return err;
    };
    return .{
        .id = allocator.dupe(u8, entry.id) catch return Error.OutOfMemory,
        .restored_path = allocator.dupe(u8, destination) catch return Error.OutOfMemory,
        .kind = entry.kind,
    };
}

/// Removes oldest active items outside the newest `keep_last` entries.
pub fn purgeTrash(allocator: std.mem.Allocator, workspace_root: []const u8, keep_last: usize) Error!PurgeReport {
    const root = try rootPath(allocator, workspace_root);
    defer allocator.free(root);
    const loaded = try loadManifest(allocator, root);
    defer freeEntries(allocator, loaded.entries);
    var active_count: usize = 0;
    for (loaded.entries) |entry| if (!entry.restored) {
        active_count += 1;
    };
    const remove_count = if (active_count > keep_last) active_count - keep_last else 0;
    var removed: usize = 0;
    var freed: u64 = 0;
    for (loaded.entries) |entry| {
        if (entry.restored or removed >= remove_count) continue;
        const stored = try itemPath(allocator, root, entry.id);
        defer allocator.free(stored);
        try removeTree(allocator, stored, 0);
        try appendRecord(allocator, root, Tombstone{ .op = "purge", .id = entry.id });
        removed += 1;
        freed = std.math.add(u64, freed, entry.size_bytes) catch return Error.IoFailed;
    }
    return .{ .removed_count = removed, .freed_bytes = freed, .kept_count = active_count - removed };
}

pub fn freeEntry(allocator: std.mem.Allocator, entry: Entry) void {
    freeEntryFields(allocator, entry);
}

pub fn freeEntries(allocator: std.mem.Allocator, entries: []Entry) void {
    for (entries) |entry| freeEntryFields(allocator, entry);
    allocator.free(entries);
}

// -----------------------------------------------------------------------------
// Standalone tests
// -----------------------------------------------------------------------------

fn testWriteFile(allocator: std.mem.Allocator, path: []const u8, content: []const u8) !void {
    const zpath = try allocator.dupeZ(u8, path);
    defer allocator.free(zpath);
    const rc = linux.open(zpath, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return error.TestIo;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var off: usize = 0;
    while (off < content.len) {
        const n = linux.write(fd, content[off..].ptr, content.len - off);
        if (linux.errno(n) != .SUCCESS or n == 0) return error.TestIo;
        off += n;
    }
}

fn testReadFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const maybe = try readFile(allocator, path, false);
    return maybe.?;
}

fn testRemoveAll(allocator: std.mem.Allocator, path: []const u8) void {
    removeTree(allocator, path, 0) catch {};
}

fn testRoot(allocator: std.mem.Allocator, suffix: []const u8) ![]u8 {
    const base = try std.fmt.allocPrint(allocator, "/tmp/izhyll-trash-test-{d}-{s}", .{ linux.getpid(), suffix });
    defer allocator.free(base);
    const root = try std.fmt.allocPrint(allocator, "{s}/workspace_dev", .{base});
    const zbase = try allocator.dupeZ(u8, base);
    defer allocator.free(zbase);
    _ = linux.mkdir(zbase, 0o700);
    const zroot = try allocator.dupeZ(u8, root);
    defer allocator.free(zroot);
    _ = linux.mkdir(zroot, 0o700);
    return root;
}

fn testScope(root: []const u8) policy.WorkspaceScope {
    return .{ .mode = .workspace_dev, .delete_roots = &.{root}, .protected_paths = &.{} };
}

fn expectPathExists(allocator: std.mem.Allocator, path: []const u8) !bool {
    return (try statPath(allocator, path, true)) != null;
}

test "trash a file and restore exact bytes with sha256" {
    const a = std.testing.allocator;
    const root = try testRoot(a, "file");
    defer {
        testRemoveAll(a, root);
        a.free(root);
    }
    const source = try join(a, root, "hello.txt");
    defer a.free(source);
    try testWriteFile(a, source, "exact bytes\n");
    const entry = try trashPath(a, testScope(root), root, root, "hello.txt", 100);
    defer freeEntry(a, entry);
    try std.testing.expectEqualStrings("t0001", entry.id);
    try std.testing.expectEqualStrings(".izhyll-trash/items/t0001", entry.stored_rel);
    try std.testing.expectEqualStrings("file", @tagName(entry.kind));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("exact bytes\n", &digest, .{});
    const expected_hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expect(entry.sha256 != null);
    try std.testing.expectEqualStrings(&expected_hex, entry.sha256.?);
    try std.testing.expect(!(try expectPathExists(a, source)));
    const restored = try restoreEntry(a, root, "last", false);
    defer a.free(restored.id);
    defer a.free(restored.restored_path);
    const bytes = try testReadFile(a, source);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("exact bytes\n", bytes);
}

test "trash nested directory and restore complete tree" {
    const a = std.testing.allocator;
    const root = try testRoot(a, "directory");
    defer {
        testRemoveAll(a, root);
        a.free(root);
    }
    const nested = try join(a, root, "folder");
    defer a.free(nested);
    try mkdirOne(a, nested);
    const child = try join(a, nested, "child.txt");
    defer a.free(child);
    try testWriteFile(a, child, "nested content");
    const entry = try trashPath(a, testScope(root), root, root, "folder", 200);
    defer freeEntry(a, entry);
    try std.testing.expectEqual(EntryKind.dir, entry.kind);
    try std.testing.expect(!(try expectPathExists(a, nested)));
    const restored = try restoreEntry(a, root, entry.id, false);
    defer a.free(restored.id);
    defer a.free(restored.restored_path);
    const bytes = try testReadFile(a, child);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("nested content", bytes);
}

test "scope refusals and symlink target is moved without following" {
    const a = std.testing.allocator;
    const root = try testRoot(a, "scope");
    defer {
        testRemoveAll(a, root);
        a.free(root);
    }
    const base = try parentPath(a, root);
    defer a.free(base);
    const sibling = try join(a, base, "ISyCo");
    defer a.free(sibling);
    try mkdirOne(a, sibling);
    const precious = try join(a, sibling, "precious.txt");
    defer a.free(precious);
    try testWriteFile(a, precious, "untouched");
    const source_link = try join(a, root, "outside-link");
    defer a.free(source_link);
    const zprecious = try allocatorZ(a, precious);
    defer a.free(zprecious);
    const zlink = try allocatorZ(a, source_link);
    defer a.free(zlink);
    if (linux.errno(linux.symlinkat(zprecious, linux.AT.FDCWD, zlink)) != .SUCCESS) return error.TestIo;

    const scope = testScope(root);
    try std.testing.expectError(Error.TrashDeniedInMode, trashPath(a, .{ .mode = .readonly, .delete_roots = &.{root} }, root, root, "outside-link", 0));
    try std.testing.expectError(Error.TrashDeniedInMode, trashPath(a, .{ .mode = .workspace_safe, .delete_roots = &.{root} }, root, root, "outside-link", 0));
    try std.testing.expectError(Error.TargetOutsideWorkspace, trashPath(a, scope, root, root, "../ISyCo/precious.txt", 0));
    try std.testing.expectError(Error.ProtectedTarget, trashPath(a, scope, root, root, ".", 0));
    try std.testing.expectError(Error.ProtectedTarget, trashPath(a, scope, root, root, ".izhyll-trash", 0));
    const entry = try trashPath(a, scope, root, root, "outside-link", 0);
    defer freeEntry(a, entry);
    try std.testing.expectEqual(EntryKind.symlink, entry.kind);
    try std.testing.expect(try expectPathExists(a, precious));
}

fn allocatorZ(allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    return allocator.dupeZ(u8, path);
}

test "restore conflict handling and purge keeps newest" {
    const a = std.testing.allocator;
    const root = try testRoot(a, "purge");
    defer {
        testRemoveAll(a, root);
        a.free(root);
    }
    const first = try join(a, root, "first.txt");
    defer a.free(first);
    const second = try join(a, root, "second.txt");
    defer a.free(second);
    try testWriteFile(a, first, "older");
    const e1 = try trashPath(a, testScope(root), root, root, "first.txt", 1);
    defer freeEntry(a, e1);
    try testWriteFile(a, second, "newest");
    const e2 = try trashPath(a, testScope(root), root, root, "second.txt", 2);
    defer freeEntry(a, e2);

    try testWriteFile(a, first, "conflict");
    try std.testing.expectError(Error.DestinationExists, restoreEntry(a, root, e1.id, false));
    const over = try restoreEntry(a, root, e1.id, true);
    defer a.free(over.id);
    defer a.free(over.restored_path);
    const first_bytes = try testReadFile(a, first);
    defer a.free(first_bytes);
    try std.testing.expectEqualStrings("older", first_bytes);

    // Add a third item so 2 active items (e2, e3) exist, then purge keeping newest 1.
    const third = try join(a, root, "third.txt");
    defer a.free(third);
    try testWriteFile(a, third, "brand-new");
    const e3 = try trashPath(a, testScope(root), root, root, "third.txt", 3);
    defer freeEntry(a, e3);

    const report = try purgeTrash(a, root, 1);
    try std.testing.expectEqual(@as(usize, 1), report.removed_count);
    try std.testing.expectEqual(@as(usize, 1), report.kept_count);
    const listed = try listEntries(a, root, false);
    defer freeEntries(a, listed);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings(e3.id, listed[0].id);
}
