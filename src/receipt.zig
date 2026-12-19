const std = @import("std");
const contracts = @import("contracts.zig");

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
        const payload = HashPayload{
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
        };
        const payload_bytes = serialize(allocator, payload) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        defer allocator.free(payload_bytes);
        const digest = sha256Hex(payload_bytes);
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
