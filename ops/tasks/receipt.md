IZhyll Linux shell in Zig 0.16.0. Your isolated clone is /work. Read ONLY src/contracts.zig, then immediately create ONLY src/receipt.zig using your write file tool (keep it ~150-190 lines total; do NOT explore other files or /opt/zig).
Exact Zig 0.16 APIs to use:
- `var out: std.Io.Writer.Allocating = .init(allocator); defer out.deinit(); try std.json.Stringify.value(payload, .{}, &out.writer); const bytes = out.written();`
- `var hasher = std.crypto.hash.sha2.Sha256.init(.{}); hasher.update(bytes); var digest: [32]u8 = undefined; hasher.final(&digest); const hex = std.fmt.bytesToHex(digest, .lower);`
- `const parsed = try std.json.parseFromSlice(Entry, allocator, line, .{}); defer parsed.deinit();`
Export in src/receipt.zig:
- `pub const genesis_hash: [64]u8 = .{'0'} ** 64;`
- `pub const RecordInput = struct { timestamp_ms: i64, mode: contracts.SecurityMode, cwd: []const u8, argv: []const []const u8, decision: contracts.Decision, reason: contracts.PolicyReason, exit_code: u8 };`
- `pub const Entry = struct { v: u32 = contracts.schema_version, seq: u64, timestamp_ms: i64, mode: contracts.SecurityMode, cwd: []const u8, argv: []const []const u8, decision: contracts.Decision, reason: contracts.PolicyReason, exit_code: u8, prev_hash: []const u8, hash: []const u8 };`
- `pub fn redactArg(allocator: std.mem.Allocator, arg: []const u8) ![]u8` (if `KEY=VAL` where uppercase KEY contains TOKEN/SECRET/PASSWORD/PASSWD/API_KEY/APIKEY/AUTH/CREDENTIAL -> `KEY=[REDACTED]`; if starts with `Bearer ` case-insensitively -> `Bearer [REDACTED]`; else dupe).
- `pub const Chain = struct { seq: u64 = 0, last_hash: [64]u8 = genesis_hash, pub fn recordLine(self: *Chain, allocator: std.mem.Allocator, input: RecordInput) ![]u8 }` (redacts argv, computes SHA-256 over canonical JSON without `hash`, advances seq and last_hash, returns JSON line without trailing newline).
- `pub const VerifyResult = struct { count: u64, head_hash: [64]u8 };`
- `pub const VerifyError = error{ InvalidJson, BrokenSequence, BrokenChain, HashMismatch, OutOfMemory };`
- `pub fn verifyJournal(allocator: std.mem.Allocator, journal_jsonl: []const u8) VerifyError!VerifyResult` (verifies seq, prev_hash, and recomputed hash for each non-empty line).
Include unit tests for 3-line chain verification, secret redaction (`ADAPTION_API_KEY=sk-1`, `Bearer xyz`), tamper detection (1-byte flip -> HashMismatch, deleted line -> BrokenSequence/BrokenChain, bad JSON -> InvalidJson), with zero leaks under `std.testing.allocator`.
Run `zig fmt src/receipt.zig` and `zig test src/receipt.zig -j1`. Commit ONLY src/receipt.zig via `git add src/receipt.zig && git commit -m "Add SHA-256 hash-chained receipts" -- src/receipt.zig`. Report SHA and test output.
