IZhyll Linux shell in Zig 0.16.0. Your isolated clone is /work. Read ONLY src/contracts.zig and src/linux.zig, then immediately create ONLY src/sandbox.zig (keep it ~160-200 lines total; do NOT explore /opt/zig).
Use `std.os.linux` directly (NO `@cImport`, so `zig test src/sandbox.zig -j1` needs no `-lc`).
Exact Linux x86-64 Landlock constants:
- `SYS.landlock_create_ruleset`, `SYS.landlock_add_rule`, `SYS.landlock_restrict_self` (or raw syscall numbers 444, 445, 446 via `@enumFromInt` if needed — check with `zig test` once).
- `LANDLOCK_CREATE_RULESET_VERSION: usize = 1 << 0; LANDLOCK_RULE_PATH_BENEATH: usize = 1;`
- Access bits: `WRITE_FILE = 1<<1, REMOVE_DIR = 1<<4, REMOVE_FILE = 1<<5, MAKE_CHAR = 1<<6, MAKE_DIR = 1<<7, MAKE_REG = 1<<8, MAKE_SOCK = 1<<9, MAKE_FIFO = 1<<10, MAKE_BLOCK = 1<<11, MAKE_SYM = 1<<12, REFER = 1<<13, TRUNCATE = 1<<14`.
- `RulesetAttr = extern struct { handled_access_fs: u64 };`
- `PathBeneathAttr = extern struct { allowed_access: u64 align(1), parent_fd: i32 align(1) };` with `comptime { std.debug.assert(@sizeOf(PathBeneathAttr) == 12); }`.
- `std.os.linux.open(path.ptr, .{ .PATH = true, .CLOEXEC = true }, 0)` and `std.os.linux.prctl(38, 1, 0, 0, 0)` (`PR_SET_NO_NEW_PRIVS = 38`).
Export in src/sandbox.zig:
- `pub const Error = error{ LandlockAbi3Required, LandlockCreate, LandlockAddRule, LandlockRestrict, InvalidRootPath, EmptyWriteRoots };`
- `pub const Config = struct { mode: contracts.SecurityMode = .readonly, write_roots: []const [:0]const u8 = &.{}, allow_dev_null: bool = true };`
- `pub fn queryAbiVersion() Error!u32`
- `pub fn apply(config: Config) Error!void`: require ABI >= 3; require non-empty `write_roots` when `mode != .readonly`; handle all 12 write/create/remove/refer/truncate bits; in `.workspace_safe` allow write/truncate/make_* under `write_roots` (NO remove/refer!); in `.workspace_dev` allow all 12 under `write_roots`; in both workspace modes allow WRITE_FILE|TRUNCATE on `/dev/null` when `allow_dev_null` is true; then PR_SET_NO_NEW_PRIVS + landlock_restrict_self.
Include forked-child unit tests using `/tmp/izhyll-sb-test` (`ws` and `outside` dirs): `.readonly` blocks write in `ws` (EACCES); `.workspace_safe` allows write in `ws` and `/dev/null`, blocks unlink in `ws` (EACCES) and blocks write in `outside` (EACCES); `.workspace_dev` allows write+unlink in `ws` and blocks write in `outside` (EACCES); empty write_roots returns `EmptyWriteRoots`.
Run `zig fmt src/sandbox.zig` and `zig test src/sandbox.zig -j1`. Commit ONLY src/sandbox.zig via `git add src/sandbox.zig && git commit -m "Add scoped Landlock workspace sandbox" -- src/sandbox.zig`. Report SHA and test output.
