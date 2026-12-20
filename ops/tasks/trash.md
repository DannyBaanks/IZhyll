# Wave 4 Task: `src/trash.zig` — Bounded Safe-Trash & Undo Recovery inside Workspace

## Objective
Implement `src/trash.zig` in Zig 0.16.0 for IZhyll's bounded recovery / undo subsystem (`trash`, `undo`/`restore`, `trash-list`, `trash-purge`).
Read `src/contracts.zig`, `src/policy.zig`, `src/receipt.zig`, and `src/sandbox.zig` first to match exact Zig 0.16.0 APIs (`std.ArrayList(T).empty`, `std.os.linux`, `std.json`, `std.crypto.hash.sha2.Sha256`, NO `@cImport`).

## Scope & Strict Ownership
- Create ONLY `src/trash.zig`. Do NOT modify any other file.
- Must compile and pass standalone with `zig test src/trash.zig -j1` (no `-lc`, pure `std.os.linux` + `std.mem` + `std.json` + `std.crypto`).

## Security & Bounded Recovery Invariants
1. Trash storage lives strictly inside `<workspace_root>/.izhyll-trash/` (objects under `.izhyll-trash/items/<id>`, append-only JSONL ledger at `.izhyll-trash/manifest.jsonl`).
2. Strictly enforces `policy.WorkspaceScope`:
   - In `readonly` or `workspace_safe` (empty `delete_roots`): REFUSE with `Error.TrashDeniedInMode`.
   - Target must normalize within `workspace_root` (`policy.isWithinRoot`) and must NEVER be `workspace_root` itself, `.izhyll-trash` (or inside `.izhyll-trash`), or any `protected_paths`.
   - Check `lstat` (do NOT follow final symlink!): trashing a symlink moves ONLY the symlink itself (never follows into a target outside workspace!).
   - Reject any intermediate symlink component whose resolved parent escapes `workspace_root`!
3. Bounded quotas:
   - `max_entries: usize = 256` active (unrestored) items in trash.
   - `max_total_bytes: u64 = 64 * 1024 * 1024` (64 MiB).
   - If adding a target would exceed `max_entries` or `max_total_bytes`, fail closed with `Error.TrashQuotaExceeded` (never silently delete older backups!).

## Required Public API

```zig
pub const trash_dir_name = ".izhyll-trash";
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
    id: []const u8,           // monotonic e.g. "t0001"
    timestamp_ms: i64,
    original_path: []const u8,
    stored_rel: []const u8,   // relative to workspace_root, e.g. ".izhyll-trash/items/t0001"
    kind: EntryKind,
    size_bytes: u64,
    sha256: ?[]const u8 = null, // 64-hex for regular files, null for dirs/symlinks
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
```

### Required Functions
1. `pub fn trashPath(allocator: std.mem.Allocator, scope: policy.WorkspaceScope, workspace_root: []const u8, cwd: []const u8, raw_target: []const u8, now_ms: i64) Error!Entry`
   - Validates scope, normalizes path, ensures no escape, measures size (single file or bounded recursive walk for dir), checks quotas against active entries in `manifest.jsonl`, computes SHA-256 for regular files, creates `.izhyll-trash/items/` if needed, atomically moves target via `linux.renameat` into `.izhyll-trash/items/<id>`, appends JSONL record to `manifest.jsonl`, returns owned `Entry`.
2. `pub fn listEntries(allocator: std.mem.Allocator, workspace_root: []const u8, include_restored: bool) Error![]Entry`
   - Reads `.izhyll-trash/manifest.jsonl` (returns empty slice if missing), reconciles `restored` / `purged` tombstones so only current state is reflected.
3. `pub fn formatList(allocator: std.mem.Allocator, entries: []const Entry) ![]u8`
   - Renders human-readable table: `t0001  file   12B   /ws/foo.txt\n` (or `(trash empty)\n` if empty).
4. `pub fn restoreEntry(allocator: std.mem.Allocator, workspace_root: []const u8, id_or_last: []const u8, force_overwrite: bool) Error!RestoreResult`
   - Accepts `"last"` / `"latest"` (most recent active entry) or explicit id `"t0001"`.
   - Verifies stored item still exists, verifies destination doesn't exist (unless `force_overwrite` is true — if `force_overwrite`, refuses if destination is a non-empty dir), ensures parent dirs exist, moves item back with `renameat`, appends a `{"op":"restore","id":...}` record to `manifest.jsonl`.
5. `pub fn purgeTrash(allocator: std.mem.Allocator, workspace_root: []const u8, keep_last: usize) Error!PurgeReport`
   - Deletes oldest active entries beyond `keep_last` ONLY inside `<workspace_root>/.izhyll-trash/items/`, appends `{"op":"purge","id":...}` records, returns `PurgeReport`.
6. `pub fn freeEntry(allocator: std.mem.Allocator, e: Entry) void` and `pub fn freeEntries(allocator: std.mem.Allocator, entries: []Entry) void`.

## Required Standalone Tests (`zig test src/trash.zig -j1`)
Use disposable `/tmp/izhyll-trash-test-*` directories (cleaned up cleanly at test end):
1. Trash a regular file inside `workspace_dev` -> original gone, stored under `.izhyll-trash/items/t0001`, SHA-256 matches, `restoreEntry(..., "last", false)` restores exact bytes!
2. Trash a nested directory -> original dir moved intact, `restoreEntry` restores entire directory tree intact!
3. Refusals: `readonly` and `workspace_safe` denied with `TrashDeniedInMode`; sibling `../ISyCo` denied with `TargetOutsideWorkspace`; workspace root itself and `.izhyll-trash` denied with `ProtectedTarget`; symlink pointing to sibling `../ISyCo` moves ONLY the symlink and leaves sibling `ISyCo/precious.txt` untouched!
4. Conflict safety: restoring when destination already exists fails with `DestinationExists`; with `force_overwrite = true` succeeds.
5. `purgeTrash(..., 1)` keeps the newest item and removes older ones, updating `listEntries`.

## Verification & Commit
Run:
```sh
zig fmt src/trash.zig
zig test src/trash.zig -j1
git add src/trash.zig
git commit -m "Add bounded workspace safe-trash and undo recovery (src/trash.zig)" -- src/trash.zig
```
Report commit SHA and test results, then stop.
