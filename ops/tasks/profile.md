# Wave 4 Task: `src/profile.zig` — Aliases, Signal Traps, and Declarative `.izhyll.json` Profiles

## Objective
Implement `src/profile.zig` in Zig 0.16.0 providing three cohesive daily-driver subsystems for IZhyll:
1. `AliasTable` (`alias name=value`, `unalias name`, cycle-safe lookup/expansion).
2. `TrapTable` (`trap 'cmd' EXIT INT TERM HUP ERR`, clear with `trap - SIG`).
3. `PolicyProfile` (`.izhyll.json` workspace config loader with strict fail-closed validation and monotonic tightening — a profile can NEVER widen a stricter CLI security mode!).

Read `src/contracts.zig`, `src/policy.zig`, and `src/vars.zig` first to match exact Zig 0.16.0 APIs (`std.ArrayList(T).empty`, `std.StringHashMapUnmanaged`, `std.json`, NO `@cImport`).

## Scope & Strict Ownership
- Create ONLY `src/profile.zig`. Do NOT modify any other file.
- Must compile and pass standalone with `zig test src/profile.zig -j1` (no `-lc`).

## Required Public API

### 1. Aliases
```zig
pub const max_alias_depth: usize = 16;

pub const AliasTable = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMapUnmanaged([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) AliasTable
    pub fn deinit(self: *AliasTable) void
    pub fn set(self: *AliasTable, name: []const u8, value: []const u8) Error!void
    pub fn unset(self: *AliasTable, name: []const u8) bool
    pub fn get(self: *const AliasTable, name: []const u8) ?[]const u8
    pub fn formatList(self: *const AliasTable, allocator: std.mem.Allocator) ![]u8
    /// Resolve `cmd_word` through chained aliases (detecting cycles up to `max_alias_depth`).
    /// Returns null if `cmd_word` is not an alias.
    pub fn resolveFirstWord(self: *const AliasTable, allocator: std.mem.Allocator, cmd_word: []const u8) Error!?[]u8
};
```
- Valid alias name: non-empty, ASCII printable, no whitespace, no `=`, `'`, `"`, `/`, `$`, `;`, `|`, `&`, `<`, `>`, `(`, `)`.
- Rejects circular aliases (`a -> b -> a`) with `Error.AliasCycle` (note: self-wrapping `ll='ls -la'` where first word `ls != ll` terminates cleanly; `ls='ls --color=auto'` stops cleanly after 1 expansion when first word repeats!).

### 2. Signal Traps
```zig
pub const TrapKind = enum { exit, int, term, hup, err };

pub const TrapTable = struct {
    allocator: std.mem.Allocator,
    slots: [5]?[]u8 = [_]?[]u8{null} ** 5,

    pub fn init(allocator: std.mem.Allocator) TrapTable
    pub fn deinit(self: *TrapTable) void
    pub fn parseKind(spec: []const u8) Error!TrapKind // accepts EXIT/0, INT/SIGINT/2, TERM/SIGTERM/15, HUP/SIGHUP/1, ERR (case-insensitive)
    pub fn set(self: *TrapTable, kind: TrapKind, command: []const u8) Error!void
    pub fn clear(self: *TrapTable, kind: TrapKind) void
    pub fn get(self: *const TrapTable, kind: TrapKind) ?[]const u8
    pub fn formatList(self: *const TrapTable, allocator: std.mem.Allocator) ![]u8
};
```

### 3. Declarative `.izhyll.json` Workspace Policy Profile
```zig
pub const Profile = struct {
    mode: ?contracts.SecurityMode = null,
    safe_delete: bool = false,
    allow_write: []const []const u8 = &.{},
    protected_paths: []const []const u8 = &.{},
    max_output_bytes: ?usize = null,
    receipts: ?[]const u8 = null,

    pub fn deinit(self: *Profile, allocator: std.mem.Allocator) void
};

pub fn parseProfile(allocator: std.mem.Allocator, json_bytes: []const u8, workspace_root: []const u8) Error!Profile
pub fn effectiveMode(cli_mode: contracts.SecurityMode, cli_explicit: bool, profile_mode: ?contracts.SecurityMode) contracts.SecurityMode
```
- `parseProfile`:
  - Strict JSON parsing (`ignore_unknown_fields = false` -> fails closed on typos/unknown fields with `Error.InvalidProfile`).
  - Validates `mode` (`"readonly"`, `"workspace_safe"`, `"workspace_dev"`).
  - Validates `allow_write`: normalizes against `workspace_root`; rejects `"/"`, rejects empty path, rejects NUL.
  - Validates `max_output_bytes`: rejects 0 or > `16 * 1024 * 1024`.
- `effectiveMode`:
  - If `cli_explicit` is true, picks the **stricter** of `cli_mode` and `profile_mode` (severity order: `readonly` > `workspace_safe` > `workspace_dev`) so a repo `.izhyll.json` can NEVER silently escalate `--readonly` or `--workspace` into `workspace_dev`!
  - If `cli_explicit` is false and `profile_mode` is set, returns `profile_mode.?` (Wait: even safer — if user didn't pass an explicit CLI flag, default is `readonly`; a repo profile should NEVER escalate default `readonly` to `workspace_dev` unless `cli_explicit` allows it, OR wait: document clearly that `effectiveMode` ALWAYS returns the strictest mode when `cli_explicit == true`, and when `cli_explicit == false`, allows tightening or `workspace_safe`? Even cleaner and 100% fail-closed: `effectiveMode` ALWAYS picks the stricter mode when `cli_mode` is already set, AND expose `applyProfileMode(cli_mode, profile_mode, allow_profile_mode)`! Let's keep `effectiveMode(cli_mode, cli_explicit, profile_mode)`:
    - `strictness(readonly) = 2, strictness(workspace_safe) = 1, strictness(workspace_dev) = 0`.
    - When `cli_explicit == true`: return whichever has higher strictness (never weaken CLI!).
    - When `cli_explicit == false`: return `profile_mode orelse cli_mode` (when caller explicitly opts in with `--profile .izhyll.json`).)

## Required Standalone Tests (`zig test src/profile.zig -j1`)
1. `AliasTable`: set/get/unset/formatList, valid self-wrapping `ls='ls -la'` (stops cleanly after 1 step), 2-step chain `a -> b -> echo hi`, 2-node cycle `a -> b -> a` returns `AliasCycle`, invalid name rejected.
2. `TrapTable`: parseKind (`EXIT`, `0`, `SIGINT`, `int`, `15`, `ERR`, invalid -> error), set/get/clear/formatList.
3. `Profile`: valid `.izhyll.json` parses all fields cleanly; unknown JSON field fails with `InvalidProfile`; `allow_write: ["/"]` fails with `UnsafeWriteRoot`; `effectiveMode` never weakens an explicit `--readonly` or `--workspace` CLI flag even if `.izhyll.json` asks for `workspace_dev`!

## Verification & Commit
Run:
```sh
zig fmt src/profile.zig
zig test src/profile.zig -j1
git add src/profile.zig
git commit -m "Add aliases, signal traps, and declarative .izhyll.json profiles (src/profile.zig)" -- src/profile.zig
```
Report commit SHA and test results, then stop.
