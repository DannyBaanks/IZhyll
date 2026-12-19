IZhyll Linux shell in Zig 0.16.0. Your isolated clone is `/work`.
Write ONLY `src/receipt.zig` (do not edit any other file).
Read `src/contracts.zig` first.

## Goal
Implement verifiable SHA-256 hash-chained execution receipts with secret redaction in `src/receipt.zig`.
Every allowed or denied command/plan can emit one tamper-evident JSONL receipt line linked to the previous receipt hash.

## Zig 0.16.0 reminders
- Use `std.ArrayList(T) = .empty` and pass `allocator` to `append`/`appendSlice`/`deinit`/`toOwnedSlice`.
- For JSON serialization to an in-memory buffer, use `var out: std.Io.Writer.Allocating = .init(allocator); defer out.deinit();` and `try std.json.Stringify.value(val, .{}, &out.writer);` then `out.written()`.
- For SHA-256, use `std.crypto.hash.sha2.Sha256` and `std.fmt.bytesToHex(digest, .lower)`.
- Do NOT use removed APIs (`std.fs.cwd`, `fixedBufferStream`, `ArrayList.init`).

## Required public API
1. `pub const genesis_hash: [64]u8 = .{'0'} ** 64;`
2. `pub const Entry = struct {`
   - `v: u32 = contracts.schema_version,`
   - `seq: u64,`
   - `timestamp_ms: i64,`
   - `mode: contracts.SecurityMode,`
   - `cwd: []const u8,`
   - `argv: []const []const u8,`
   - `decision: contracts.Decision,`
   - `reason: contracts.PolicyReason,`
   - `exit_code: u8,`
   - `prev_hash: []const u8,` (64 lowercase hex chars)
   - `hash: []const u8,` (64 lowercase hex chars — SHA-256 of canonical JSON payload WITHOUT `hash`, chained via `prev_hash`)
   `};`
3. `pub fn redactArg(allocator: std.mem.Allocator, arg: []const u8) ![]u8`
   - If `arg` looks like `KEY=VALUE` where `KEY` (case-insensitive) contains any of `"TOKEN"`, `"SECRET"`, `"PASSWORD"`, `"PASSWD"`, `"API_KEY"`, `"APIKEY"`, `"AUTH"`, `"CREDENTIAL"`, returns `"<KEY>=[REDACTED]"`.
   - Also if `arg` starts with `"Bearer "` (case-insensitive), returns `"Bearer [REDACTED]"`.
   - Otherwise returns a dupe of `arg` unchanged.
4. `pub const Chain = struct {`
   - `seq: u64 = 0,`
   - `last_hash: [64]u8 = genesis_hash,`
   - `pub fn recordLine(self: *Chain, allocator: std.mem.Allocator, input: RecordInput) ![]u8`
     where `pub const RecordInput = struct { timestamp_ms: i64, mode: contracts.SecurityMode, cwd: []const u8, argv: []const []const u8, decision: contracts.Decision, reason: contracts.PolicyReason, exit_code: u8 };`
     - Redacts every arg via `redactArg` before hashing and emitting!
     - Computes deterministic SHA-256 hex over the canonical JSON of the entry fields (excluding `hash`, including `prev_hash`).
     - Advances `self.seq += 1` and updates `self.last_hash`.
     - Returns a single JSONL line (no trailing newline, valid UTF-8 JSON with `"hash":"..."`).
   `};`
5. `pub const VerifyResult = struct { count: u64, head_hash: [64]u8 };`
6. `pub const VerifyError = error{ InvalidJson, BrokenSequence, BrokenChain, HashMismatch, OutOfMemory };`
7. `pub fn verifyJournal(allocator: std.mem.Allocator, journal_jsonl: []const u8) VerifyError!VerifyResult`
   - Splits `journal_jsonl` on `'\n'`, skips empty lines.
   - For each line: parses `Entry`, verifies `seq == expected_seq`, verifies `prev_hash == expected_prev_hash`, recomputes the canonical payload SHA-256 and verifies it matches `entry.hash`.
   - Returns `{ .count, .head_hash }`.
   - Fails immediately on any tampered field, reordered line, deleted line, or modified exit code/decision!

## Required unit tests (in `src/receipt.zig`)
- Record 3 entries (including a `.deny` for `CLAUDE-INCIDENT-20261217-001` and an `.allow`), join as JSONL, verify `verifyJournal` succeeds with `count == 3` and matching `head_hash`.
- Secret redaction test: `ADAPTION_API_KEY=sk-12345`, `MY_TOKEN=abc`, `Authorization` / `Bearer xyz` -> verified redacted in output JSON, while normal args (`HOME=/home/user`, `ISyCo Git`) remain intact.
- Tamper tests:
  - Flipping 1 byte in `decision` or `exit_code` or `cwd` -> `error.HashMismatch`.
  - Deleting line 2 of 3 -> `error.BrokenSequence` or `error.BrokenChain`.
  - Swapping line 1 and line 2 -> fails verification.
  - Malformed JSON -> `error.InvalidJson`.
- Zero memory leaks with `std.testing.allocator`!

## Verification & commit
Run:
  `zig fmt src/receipt.zig`
  `zig test src/receipt.zig -j1`
Commit ONLY `src/receipt.zig` with `git add src/receipt.zig && git commit -- src/receipt.zig -m "Add SHA-256 hash-chained execution receipts with secret redaction"`.
Report the commit SHA, test results, and any edge cases. No deletion, no push, no edits to other files.
