const std = @import("std");
const contracts = @import("contracts.zig");
const linux = std.os.linux;

/// All-zero genesis link for the first journal entry.
pub const genesis_hash: [64]u8 = .{'0'} ** 64;

pub const RecordInput = struct {
    timestamp_ms: i64,
    mode: contracts.SecurityMode,
    cwd: []const u8,
    argv: []const []const u8,
    decision: contracts.Decision,
    reason: contracts.PolicyReason,
    exit_code: u8,
};

pub const Entry = struct {
    v: u32 = contracts.schema_version,
    seq: u64,
    timestamp_ms: i64,
    mode: contracts.SecurityMode,
    cwd: []const u8,
    argv: []const []const u8,
    decision: contracts.Decision,
    reason: contracts.PolicyReason,
    exit_code: u8,
    prev_hash: []const u8,
    hash: []const u8,
};

/// Canonical payload hashed for each entry: identical to Entry minus `hash`.
const HashPayload = struct {
    v: u32,
    seq: u64,
    timestamp_ms: i64,
    mode: contracts.SecurityMode,
    cwd: []const u8,
    argv: []const []const u8,
    decision: contracts.Decision,
    reason: contracts.PolicyReason,
    exit_code: u8,
    prev_hash: []const u8,
};

const sensitive_keys = [_][]const u8{
    "TOKEN", "SECRET", "PASSWORD", "PASSWD", "API_KEY", "APIKEY", "AUTH", "CREDENTIAL",
};

fn sha256Hex(bytes: []const u8) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(bytes);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn serialize(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    return allocator.dupe(u8, out.written());
}

/// Masks `KEY=VAL` secrets (uppercase KEY containing a sensitive marker) and
/// `Bearer <token>` credentials; duplicates anything else.
pub fn redactArg(allocator: std.mem.Allocator, arg: []const u8) ![]u8 {
    if (std.ascii.startsWithIgnoreCase(arg, "Bearer ")) {
        return allocator.dupe(u8, "Bearer [REDACTED]");
    }
    if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
        const key = arg[0..eq];
        if (key.len > 0 and key.len <= 128) {
            var upper_buf: [128]u8 = undefined;
            for (key, 0..) |c, idx| upper_buf[idx] = std.ascii.toUpper(c);
            const upper = upper_buf[0..key.len];
            for (sensitive_keys) |needle| {
                if (std.mem.indexOf(u8, upper, needle) != null) {
                    return std.fmt.allocPrint(allocator, "{s}=[REDACTED]", .{key});
                }
            }
        }
    }
    return allocator.dupe(u8, arg);
}

/// Append-only SHA-256 hash chain over journal entries.
pub const Chain = struct {
    seq: u64 = 0,
    last_hash: [64]u8 = genesis_hash,
    /// Journal length that `seq`/`last_hash` describe; a mismatch means another process appended.
    journal_size: u64 = 0,

    /// Resume the chain from an already open journal. Fails when the file has
    /// content that does not end in a valid entry, so it never appends to an unrelated file.
    pub fn attach(self: *Chain, allocator: std.mem.Allocator, fd: i32) !void {
        if (!isSeekable(fd)) return;
        try lockJournal(fd);
        defer unlockJournal(fd);
        try self.sync(allocator, fd);
    }

    /// Append one entry to a journal that other processes (subshells, jobs,
    /// other sessions) may be appending to. `fd` must be `O_RDWR | O_APPEND`.
    pub fn append(self: *Chain, allocator: std.mem.Allocator, fd: i32, input: RecordInput) !void {
        const shared = isSeekable(fd);
        if (shared) try lockJournal(fd);
        defer if (shared) unlockJournal(fd);
        if (shared) try self.sync(allocator, fd);

        const line = try self.recordLine(allocator, input);
        defer allocator.free(line);
        const bytes = try std.mem.concat(allocator, u8, &.{ line, "\n" });
        defer allocator.free(bytes);
        writeAll(fd, bytes) catch |err| {
            // Never leave a torn line behind: it would block every later append.
            if (shared) _ = linux.ftruncate(fd, @intCast(self.journal_size));
            self.journal_size = std.math.maxInt(u64);
            return err;
        };
        self.journal_size += bytes.len;
    }

    fn sync(self: *Chain, allocator: std.mem.Allocator, fd: i32) !void {
        const size = try journalSize(fd);
        if (size == self.journal_size) return;
        if (size == 0) {
            self.* = .{};
            return;
        }
        const line = try readLastLine(allocator, fd, size);
        defer allocator.free(line);
        const parsed = std.json.parseFromSlice(Entry, allocator, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJournalTail,
        };
        defer parsed.deinit();
        const digest = try entryDigest(allocator, parsed.value);
        if (!std.mem.eql(u8, &digest, parsed.value.hash)) return error.InvalidJournalTail;
        self.* = .{
            .seq = std.math.add(u64, parsed.value.seq, 1) catch return error.InvalidJournalTail,
            .last_hash = digest,
            .journal_size = size,
        };
    }

    /// Redacts argv, hashes the canonical JSON (without `hash`), advances the
    /// chain and returns the serialized entry as a JSON line (no newline).
    pub fn recordLine(self: *Chain, allocator: std.mem.Allocator, input: RecordInput) ![]u8 {
        var redacted = try allocator.alloc([]const u8, input.argv.len);
        defer {
            for (redacted) |arg| allocator.free(arg);
            allocator.free(redacted);
        }
        for (input.argv, 0..) |arg, i| {
            redacted[i] = try redactArg(allocator, arg);
        }
        const payload = HashPayload{
            .v = contracts.schema_version,
            .seq = self.seq,
            .timestamp_ms = input.timestamp_ms,
            .mode = input.mode,
            .cwd = input.cwd,
            .argv = redacted,
            .decision = input.decision,
            .reason = input.reason,
            .exit_code = input.exit_code,
            .prev_hash = &self.last_hash,
        };
        const payload_bytes = try serialize(allocator, payload);
        defer allocator.free(payload_bytes);
        const hash_hex = sha256Hex(payload_bytes);
        const entry = Entry{
            .seq = self.seq,
            .timestamp_ms = input.timestamp_ms,
            .mode = input.mode,
            .cwd = input.cwd,
            .argv = redacted,
            .decision = input.decision,
            .reason = input.reason,
            .exit_code = input.exit_code,
            .prev_hash = &self.last_hash,
            .hash = &hash_hex,
        };
        const line = try serialize(allocator, entry);
        self.seq += 1;
        self.last_hash = hash_hex;
        return line;
    }
};

const max_tail_bytes: u64 = 16 * 1024 * 1024;
const lock_attempts: usize = 1000;
/// `linux.F.SETLK` is wrong on 64-bit targets in Zig 0.16 (it tests `@sizeOf(usize) == 64`).
const f_setlk: i32 = if (@sizeOf(usize) == 8) 6 else 13;

fn isSeekable(fd: i32) bool {
    return linux.errno(linux.lseek(fd, 0, linux.SEEK.CUR)) == .SUCCESS;
}

fn journalSize(fd: i32) !u64 {
    const rc = linux.lseek(fd, 0, linux.SEEK.END);
    if (linux.errno(rc) != .SUCCESS) return error.JournalReadFailed;
    return rc;
}

fn setLock(fd: i32, kind: i16) linux.E {
    var lock = std.mem.zeroes(linux.Flock);
    lock.type = kind;
    return linux.errno(linux.fcntl(fd, f_setlk, @intFromPtr(&lock)));
}

/// POSIX record locks belong to a process, so they also exclude forked children
/// that share this descriptor (flock/OFD locks would not). Bounded: about 2 s.
fn lockJournal(fd: i32) !void {
    for (0..lock_attempts) |_| {
        switch (setLock(fd, linux.F.WRLCK)) {
            .SUCCESS => return,
            .AGAIN, .ACCES, .INTR => {},
            else => return error.JournalLockFailed,
        }
        var ts = linux.timespec{ .sec = 0, .nsec = 2_000_000 };
        _ = linux.nanosleep(&ts, null);
    }
    return error.JournalLockFailed;
}

fn unlockJournal(fd: i32) void {
    _ = setLock(fd, linux.F.UNLCK);
}

fn writeAll(fd: i32, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = linux.write(fd, bytes.ptr + off, bytes.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) return error.JournalWriteFailed else {
                off += rc;
            },
            .INTR => {},
            else => return error.JournalWriteFailed,
        }
    }
}

/// Last newline-terminated line of a non-empty journal, without the newline.
fn readLastLine(allocator: std.mem.Allocator, fd: i32, size: u64) ![]u8 {
    var want: u64 = 4096;
    while (true) : (want *= 4) {
        const len: usize = @intCast(@min(want, size));
        const buf = try allocator.alloc(u8, len);
        defer allocator.free(buf);
        var got: usize = 0;
        while (got < len) {
            const rc = linux.pread(fd, buf.ptr + got, len - got, @intCast(size - len + got));
            switch (linux.errno(rc)) {
                .SUCCESS => if (rc == 0) return error.JournalReadFailed else {
                    got += rc;
                },
                .INTR => {},
                else => return error.JournalReadFailed,
            }
        }
        if (buf[len - 1] != '\n') return error.InvalidJournalTail;
        const body = buf[0 .. len - 1];
        if (std.mem.lastIndexOfScalar(u8, body, '\n')) |nl| return allocator.dupe(u8, body[nl + 1 ..]);
        if (len == size) return allocator.dupe(u8, body);
        if (want >= max_tail_bytes) return error.InvalidJournalTail;
    }
}

fn entryDigest(allocator: std.mem.Allocator, e: Entry) error{OutOfMemory}![64]u8 {
    const payload_bytes = serialize(allocator, HashPayload{
        .v = e.v,
        .seq = e.seq,
        .timestamp_ms = e.timestamp_ms,
        .mode = e.mode,
        .cwd = e.cwd,
        .argv = e.argv,
        .decision = e.decision,
        .reason = e.reason,
        .exit_code = e.exit_code,
        .prev_hash = e.prev_hash,
    }) catch return error.OutOfMemory;
    defer allocator.free(payload_bytes);
    return sha256Hex(payload_bytes);
}

pub const VerifyResult = struct { count: u64, head_hash: [64]u8 };

pub const VerifyError = error{
    InvalidJson,
    BrokenSequence,
    BrokenChain,
    HashMismatch,
    OutOfMemory,
};

/// Verifies seq ordering, prev_hash linkage and recomputed SHA-256 for every
/// non-empty JSONL line.
pub fn verifyJournal(allocator: std.mem.Allocator, journal_jsonl: []const u8) VerifyError!VerifyResult {
    var count: u64 = 0;
    var last_hash: [64]u8 = genesis_hash;
    var it = std.mem.splitScalar(u8, journal_jsonl, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0) continue;
        const parsed = std.json.parseFromSlice(Entry, allocator, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
        defer parsed.deinit();
        const e = parsed.value;
        if (e.seq != count) return error.BrokenSequence;
        if (!std.mem.eql(u8, e.prev_hash, &last_hash)) return error.BrokenChain;
        const digest = try entryDigest(allocator, e);
        if (!std.mem.eql(u8, &digest, e.hash)) return error.HashMismatch;
        last_hash = digest;
        count += 1;
    }
    return .{ .count = count, .head_hash = last_hash };
}

fn sampleJournal(allocator: std.mem.Allocator) ![]u8 {
    var chain: Chain = .{};
    var journal: std.ArrayList(u8) = .empty;
    errdefer journal.deinit(allocator);
    const inputs = [_]RecordInput{
        .{ .timestamp_ms = 1, .mode = .readonly, .cwd = "/tmp", .argv = &.{"echo"}, .decision = .allow, .reason = .allowed, .exit_code = 0 },
        .{ .timestamp_ms = 2, .mode = .workspace_safe, .cwd = "/work", .argv = &.{ "curl", "ADAPTION_API_KEY=sk-1" }, .decision = .allow, .reason = .allowed, .exit_code = 0 },
        .{ .timestamp_ms = 3, .mode = .workspace_dev, .cwd = "/work", .argv = &.{ "git", "Bearer xyz" }, .decision = .deny, .reason = .destructive_denied_in_readonly, .exit_code = 1 },
    };
    for (inputs) |input| {
        const line = try chain.recordLine(allocator, input);
        defer allocator.free(line);
        try journal.appendSlice(allocator, line);
        try journal.append(allocator, '\n');
    }
    return journal.toOwnedSlice(allocator);
}

test "three-line chain verifies with redaction" {
    const journal = try sampleJournal(std.testing.allocator);
    defer std.testing.allocator.free(journal);
    const result = try verifyJournal(std.testing.allocator, journal);
    try std.testing.expectEqual(@as(u64, 3), result.count);
    try std.testing.expect(!std.mem.eql(u8, &genesis_hash, &result.head_hash));
    try std.testing.expect(std.mem.indexOf(u8, journal, "sk-1") == null);
    try std.testing.expect(std.mem.indexOf(u8, journal, "xyz") == null);
    try std.testing.expect(std.mem.indexOf(u8, journal, "[REDACTED]") != null);
}

fn testJournalFd() !i32 {
    const rc = linux.memfd_create("izhyll-journal", 0);
    if (linux.errno(rc) != .SUCCESS) return error.SkipZigTest;
    const fd: i32 = @intCast(rc);
    _ = linux.fcntl(fd, linux.F.SETFL, @as(u32, @bitCast(linux.O{ .APPEND = true })));
    return fd;
}

test "independent chains sharing one journal keep it verifiable" {
    const a = std.testing.allocator;
    const fd = try testJournalFd();
    defer _ = linux.close(fd);
    const input = RecordInput{ .timestamp_ms = 1, .mode = .readonly, .cwd = "/", .argv = &.{"x" ** 9000}, .decision = .allow, .reason = .allowed, .exit_code = 0 };
    var one: Chain = .{};
    var two: Chain = .{};
    try one.append(a, fd, input);
    try two.append(a, fd, input);
    try one.append(a, fd, input);
    var three: Chain = .{};
    try three.attach(a, fd);
    try std.testing.expectEqual(@as(u64, 3), three.seq);

    const bytes = try a.alloc(u8, @intCast(try journalSize(fd)));
    defer a.free(bytes);
    try std.testing.expectEqual(bytes.len, linux.pread(fd, bytes.ptr, bytes.len, 0));
    try std.testing.expectEqual(@as(u64, 3), (try verifyJournal(a, bytes)).count);
}

test "attach refuses a file that is not a journal" {
    const fd = try testJournalFd();
    defer _ = linux.close(fd);
    try writeAll(fd, "export PATH=/usr/bin\n");
    var chain: Chain = .{};
    try std.testing.expectError(error.InvalidJournalTail, chain.attach(std.testing.allocator, fd));
}

test "redactArg masks secrets and passes plain args through" {
    const masked_key = try redactArg(std.testing.allocator, "ADAPTION_API_KEY=sk-1");
    defer std.testing.allocator.free(masked_key);
    try std.testing.expectEqualStrings("ADAPTION_API_KEY=[REDACTED]", masked_key);

    const masked_bearer = try redactArg(std.testing.allocator, "Bearer xyz");
    defer std.testing.allocator.free(masked_bearer);
    try std.testing.expectEqualStrings("Bearer [REDACTED]", masked_bearer);

    const plain = try redactArg(std.testing.allocator, "hello");
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqualStrings("hello", plain);
}

test "tamper detection: flip, deletion, bad json" {
    const journal = try sampleJournal(std.testing.allocator);
    defer std.testing.allocator.free(journal);

    // 1-byte flip inside the stored hash hex of the middle line -> HashMismatch.
    var bad = try std.testing.allocator.dupe(u8, journal);
    defer std.testing.allocator.free(bad);
    var it = std.mem.splitScalar(u8, journal, '\n');
    var off: usize = 0;
    var idx: usize = 0;
    while (it.next()) |l| : (idx += 1) {
        if (idx == 1) {
            bad[off + l.len - 35] ^= 0x01;
            break;
        }
        off += l.len + 1;
    }
    try std.testing.expectError(error.HashMismatch, verifyJournal(std.testing.allocator, bad));

    // Deleted middle line -> sequence gap detected.
    var no_mid: std.ArrayList(u8) = .empty;
    defer no_mid.deinit(std.testing.allocator);
    it = std.mem.splitScalar(u8, journal, '\n');
    idx = 0;
    while (it.next()) |l| : (idx += 1) {
        if (idx == 1) continue;
        try no_mid.appendSlice(std.testing.allocator, l);
        try no_mid.append(std.testing.allocator, '\n');
    }
    try std.testing.expectError(error.BrokenSequence, verifyJournal(std.testing.allocator, no_mid.items));

    // Garbage input -> InvalidJson.
    try std.testing.expectError(error.InvalidJson, verifyJournal(std.testing.allocator, "{not json"));
}
