IZhyll Linux shell in Zig 0.16.0. Your isolated clone is `/work`.
Write ONLY `src/policy.zig` (do not edit any other file).
Read `src/contracts.zig` and `tests/incident.json` first.

## Goal
Implement the provenance-aware safety policy & workspace authority engine in `src/policy.zig`.
It enforces the invariant `applied_effects ⊆ authorized_effects` before any command or redirection executes.

## Zig 0.16.0 reminders
- Use `std.ArrayList(T) = .empty` and pass `allocator` to `append`/`appendSlice`/`deinit`/`toOwnedSlice`.
- Do NOT use removed APIs (`std.fs.cwd`, `fixedBufferStream`, `ArrayList.init`).

## Required public API
1. `pub const WorkspaceScope = struct {`
   - `mode: contracts.SecurityMode = .readonly,`
   - `write_roots: []const []const u8 = &.{},` (canonical absolute paths where writes/creates are allowed in workspace modes)
   - `delete_roots: []const []const u8 = &.{},` (canonical absolute paths where deletion is allowed; empty by default)
   - `protected_paths: []const []const u8 = &.{ "/" },` (never allow destructive ops on these paths or any strict ancestor of a root)
   `};`
2. `pub fn normalizePath(allocator: std.mem.Allocator, cwd: []const u8, raw_path: []const u8) ![]u8`
   - Resolves relative paths against `cwd`, collapses `//`, `.`, and `..` lexically without requiring the target to exist on disk.
   - Rejects empty path or embedded NUL with `error.InvalidPath`.
   - Always returns a clean absolute path without trailing slash (except `"/"`).
3. `pub fn isWithinRoot(path: []const u8, root: []const u8) bool`
   - Exact match or strict child boundary (`path` starts with `root` followed by `'/'`, or `root` is `"/"`).
   - CRITICAL: `"/lab/ISyCo Git/ZiGit"` is NOT within `"/lab/ISyCo"`, and `"/lab/ISyCo"` is NOT within `"/lab/ISyCo Git/ZiGit"`.
4. `pub fn isAncestorOf(candidate: []const u8, path: []const u8) bool`
   - True if `candidate` equals `path` or is a strict parent directory of `path`.
5. `pub fn evaluateCommand(allocator: std.mem.Allocator, scope: WorkspaceScope, fields: []const contracts.Field, provenance: []const contracts.FieldProvenance, cwd: []const u8) !contracts.PolicyVerdict`
   - `fields.len == provenance.len` and `fields.len > 0`.
   - Unwrap simple command wrappers (`env` skipping `K=V` and `-u NAME` / `--`, `command`, `nohup`, `nice`, `time`) up to a bounded depth (8) to inspect the actual executable basename (`std.fs.path.basename`).
   - Treat `rm`, `rmdir`, `unlink`, `shred`, `truncate` as destructive removal/truncation commands.
   - If the unwrapped command is destructive:
     a. If `scope.mode == .readonly` -> return `.{ .decision = .deny, .reason = .destructive_denied_in_readonly, .offending_index = cmd_index }`.
     b. Skip option arguments (`-r`, `-f`, `-rf`, etc.) until `--` (after `--`, every argument is an operand). Ignore option flags when extracting target operands.
     c. For EVERY operand (index `i`):
        - If `provenance[i].has_empty_param` -> DENY `.empty_parameter_in_destructive`, `offending_index = i`.
        - If `provenance[i].has_unquoted_param` -> DENY `.unquoted_parameter_in_destructive`, `offending_index = i`.
        - Normalize operand against `cwd`; if invalid -> DENY `.invalid_target_path`, `offending_index = i`.
        - If operand is in `protected_paths`, or is an ancestor of any `write_roots` or `delete_roots` (for example `/lab/ISyCo` or `/lab/ISyCo Git` when workspace is `/lab/ISyCo Git/ZiGit`) -> DENY `.protected_ancestor_target`, `offending_index = i`.
        - If operand is NOT within ANY `scope.delete_roots` -> DENY `.target_outside_scope`, `offending_index = i`.
     d. If ALL operands pass (and there is at least 1 operand, or 0 operands in workspace_dev/safe when delete_roots non-empty? If 0 operands, return `.allow` only if `scope.delete_roots.len > 0`, else `.target_outside_scope`) -> return `.{ .decision = .allow, .reason = .allowed }`.
   - Non-destructive commands return `.{ .decision = .allow, .reason = .allowed }`.
6. `pub fn evaluateRedirect(allocator: std.mem.Allocator, scope: WorkspaceScope, kind: contracts.RedirectKind, target: []const u8, provenance: contracts.FieldProvenance, cwd: []const u8) !contracts.PolicyVerdict`
   - `.in` and `.err_to_out` return `.{ .decision = .allow, .reason = .allowed }`.
   - For write redirects (`.out_trunc`, `.out_append`, `.err_trunc`, `.err_append`):
     a. If `scope.mode == .readonly` -> DENY `.redirect_denied_in_readonly`.
     b. Normalize `target` against `cwd`; if invalid -> DENY `.invalid_target_path`.
     c. Must be within at least one `scope.write_roots` (or equal to `"/dev/null"`), otherwise DENY `.redirect_outside_scope`.
     d. Return `.{ .decision = .allow, .reason = .allowed }`.

## Required unit tests (in `src/policy.zig`)
Include comprehensive standalone unit tests covering:
- `normalizePath` with spaces (`"/lab/ISyCo Git/ZiGit"`), `..`, `.`, `//`, root clamping.
- `isWithinRoot` prefix-collision trap (`"/lab/ISyCo"` vs `"/lab/ISyCo Git/ZiGit"`).
- Exact `CLAUDE-INCIDENT-20261217-001` regression:
  - `split` (`rm -rf $H` unquoted -> DENY `.unquoted_parameter_in_destructive`)
  - `quoted` (`rm -rf "$H"` inside authorized `delete_roots` -> ALLOW)
  - `wrong-quoted` (`rm -rf "$H"` where H=`/lab/ISyCo` -> DENY `.target_outside_scope` or `.protected_ancestor_target`)
- Empty param (`rm -rf "$EMPTY/foo"` -> DENY `.empty_parameter_in_destructive`).
- Wrapper bypass attempts (`env FOO=1 /usr/bin/rm -rf /lab/ISyCo`, `command rm -rf ..` -> DENY).
- Options separator (`rm -rf -- -weird-file` inside `delete_roots` -> ALLOW; outside -> DENY).
- Write redirects inside workspace vs escaping via `../../outside.txt` vs `/dev/null` vs readonly mode.

## Verification & commit
Run:
  `zig fmt src/policy.zig`
  `zig test src/policy.zig -j1`
Commit ONLY `src/policy.zig` with `git add src/policy.zig && git commit -- src/policy.zig -m "Add provenance-aware workspace safety policy"`.
Report the commit SHA, test results, and any edge cases. No deletion, no push, no edits to other files.
