IZhyll Linux shell in Zig 0.16.0. Your isolated clone is `/work`.
Write ONLY `src/sandbox.zig` (do not edit any other file).
Read `src/contracts.zig` and `src/linux.zig` first.

## Goal
Implement Linux Landlock ABI 3+ scoped kernel enforcement in `src/sandbox.zig` supporting all three `contracts.SecurityMode` profiles:
1. `.readonly` — denies all new writable opens, creations, removals, referrals, and truncations everywhere (identical to existing `linux.protect()`).
2. `.workspace_safe` — allows write/create/truncate ONLY beneath `write_roots` (and `/dev/null` when present), while STILL DENYING `REMOVE_FILE`, `REMOVE_DIR`, and `REFER` everywhere at kernel level!
3. `.workspace_dev` — allows full dev operations (write/create/truncate/remove/refer) STRICTLY confined beneath `write_roots` (and `/dev/null` for write/truncate), while EVERYTHING outside `write_roots` stays 100% read-only at kernel level!

## Zig 0.16.0 & Linux syscall reminders
- Use `std.os.linux` directly (no `@cImport` needed so `zig test src/sandbox.zig -j1` works without `-lc` or C headers!).
- Specifically: `std.os.linux.syscall3`, `std.os.linux.syscall4`, `std.os.linux.syscall5`, `std.os.linux.SYS`, `std.os.linux.open`, `std.os.linux.close`, `std.os.linux.fork`, `std.os.linux.waitpid`, `std.os.linux.exit_group`, `std.os.linux.errno`, `std.os.linux.PR`.
- Define the exact Linux x86-64 Landlock constants directly (verified against `<linux/landlock.h>`):
  - `LANDLOCK_CREATE_RULESET_VERSION = 1 << 0`
  - `LANDLOCK_RULE_PATH_BENEATH = 1`
  - `LANDLOCK_ACCESS_FS_WRITE_FILE = 1 << 1`
  - `LANDLOCK_ACCESS_FS_REMOVE_DIR = 1 << 4`
  - `LANDLOCK_ACCESS_FS_REMOVE_FILE = 1 << 5`
  - `LANDLOCK_ACCESS_FS_MAKE_CHAR = 1 << 6`
  - `LANDLOCK_ACCESS_FS_MAKE_DIR = 1 << 7`
  - `LANDLOCK_ACCESS_FS_MAKE_REG = 1 << 8`
  - `LANDLOCK_ACCESS_FS_MAKE_SOCK = 1 << 9`
  - `LANDLOCK_ACCESS_FS_MAKE_FIFO = 1 << 10`
  - `LANDLOCK_ACCESS_FS_MAKE_BLOCK = 1 << 11`
  - `LANDLOCK_ACCESS_FS_MAKE_SYM = 1 << 12`
  - `LANDLOCK_ACCESS_FS_REFER = 1 << 13`
  - `LANDLOCK_ACCESS_FS_TRUNCATE = 1 << 14`
  - `RulesetAttr = extern struct { handled_access_fs: u64 }`
  - `PathBeneathAttr = packed struct` or `extern struct` — CAREFUL! In `<linux/landlock.h>`, `struct landlock_path_beneath_attr` is `__attribute__((packed))` with `u64 allowed_access` (8 bytes) followed by `i32 parent_fd` (4 bytes), total size 12 bytes! Use `extern struct { allowed_access: u64 align(1), parent_fd: i32 align(1) }` and `comptime std.debug.assert(@sizeOf(PathBeneathAttr) == 12);`!
  - Double-check `std.os.linux.SYS.landlock_create_ruleset`, `landlock_add_rule`, `landlock_restrict_self` exist in Zig 0.16 std (or verify via `zig test`).
  - For opening a directory or file for `parent_fd`: use `std.os.linux.open(path.ptr, .{ .PATH = true, .CLOEXEC = true }, 0)`.

## Required public API
1. `pub const Error = error{ LandlockAbi3Required, LandlockCreate, LandlockAddRule, LandlockRestrict, InvalidRootPath, EmptyWriteRoots };`
2. `pub const Config = struct {`
   - `mode: contracts.SecurityMode = .readonly,`
   - `write_roots: []const [:0]const u8 = &.{},`
   - `allow_dev_null: bool = true,`
   `};`
3. `pub fn queryAbiVersion() !u32`
   - Queries kernel Landlock ABI version via `landlock_create_ruleset(0, 0, LANDLOCK_CREATE_RULESET_VERSION)`.
4. `pub fn apply(config: Config) Error!void`
   - Checks ABI >= 3 (`error.LandlockAbi3Required`).
   - If `config.mode != .readonly` and `config.write_roots.len == 0` -> `error.EmptyWriteRoots`.
   - Creates ruleset handling all 12 write/create/remove/refer/truncate bits (`HANDLED_WRITE_ALL`).
   - In `.workspace_safe`: for each `root` in `config.write_roots`, opens `O_PATH|O_CLOEXEC` and adds `PATH_BENEATH` allowing `WRITE_FILE | TRUNCATE | MAKE_REG | MAKE_DIR | MAKE_SYM | MAKE_FIFO | MAKE_SOCK` (NO `REMOVE_FILE`, NO `REMOVE_DIR`, NO `REFER`!).
   - In `.workspace_dev`: for each `root` in `config.write_roots`, adds `PATH_BENEATH` allowing `WRITE_FILE | TRUNCATE | MAKE_REG | MAKE_DIR | MAKE_SYM | MAKE_FIFO | MAKE_SOCK | REMOVE_FILE | REMOVE_DIR | REFER`.
   - When `config.allow_dev_null` and `config.mode != .readonly`: if `"/dev/null"` opens with `O_PATH|O_CLOEXEC`, adds a `PATH_BENEATH` rule allowing `WRITE_FILE | TRUNCATE` on `/dev/null` (so `> /dev/null` works!).
   - Sets `PR_SET_NO_NEW_PRIVS` and calls `landlock_restrict_self`.

## Required unit tests (in `src/sandbox.zig`)
Run real forked-child Landlock enforcement tests (fork so the test runner process itself stays unrestricted!):
- Use temp subdirectories under `/tmp` (note `/tmp` is a writable tmpfs inside your sandbox!) — create `/tmp/izhyll-sb-test-<pid>/ws` and `/tmp/izhyll-sb-test-<pid>/outside` using `std.os.linux.mkdir`! Do NOT touch any repo files.
- Test 1 (`.readonly`): forked child applies `.readonly`, tries creating file in `ws` -> must fail with `EACCES`.
- Test 2 (`.workspace_safe`): forked child applies `.workspace_safe` with `write_roots = &.{ws}`:
  - Creating/writing a file inside `ws` SUCCEEDS.
  - Opening `/dev/null` for write SUCCEEDS.
  - Unlinking that file inside `ws` FAILS with `EACCES` (kernel blocks deletion even inside workspace!).
  - Creating/writing a file inside `outside` FAILS with `EACCES`.
- Test 3 (`.workspace_dev`): forked child applies `.workspace_dev` with `write_roots = &.{ws}`:
  - Creating, writing, AND unlinking a file inside `ws` SUCCEEDS.
  - Creating/writing/unlinking a file inside `outside` FAILS with `EACCES`!
- Test 4 (config validation): `.workspace_safe` with empty `write_roots` returns `error.EmptyWriteRoots`.

## Verification & commit
Run:
  `zig fmt src/sandbox.zig`
  `zig test src/sandbox.zig -j1`
Commit ONLY `src/sandbox.zig` with `git add src/sandbox.zig && git commit -- src/sandbox.zig -m "Add scoped Landlock workspace sandbox profiles"`.
Report the commit SHA, test results, and observed Landlock ABI version. No deletion, no push, no edits to other files.
