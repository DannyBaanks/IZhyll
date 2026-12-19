IZhyll Linux shell in Zig 0.16.0. Your isolated clone is /work. Read ONLY src/contracts.zig, then immediately create ONLY src/glob.zig (~200-260 lines total; do NOT explore other files or /opt/zig).
Use `std.os.linux` directly (NO `@cImport`, so `zig test src/glob.zig -j1` needs no `-lc`).
Exact Zig 0.16.0 `std.os.linux` APIs:
- `std.ArrayList(T) = .empty` (pass allocator to `append`/`appendSlice`/`deinit`/`toOwnedSlice`/`toOwnedSliceSentinel`).
- `linux.open(path_z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0)` (check `linux.errno(rc) == .SUCCESS`).
- `linux.getdents64(fd, &buf, buf.len)` where `buf: [8192]u8 align(@alignOf(linux.dirent64))` and `linux.dirent64` has fields `reclen: u16`, `type: u8`, `name: [0]u8`; get entry name via `const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr); const np: [*:0]const u8 = @ptrCast(buf[off + @offsetOf(linux.dirent64, "name") ..].ptr); const name = std.mem.span(np);`.
- `linux.DT.DIR`, `linux.DT.UNKNOWN`, `linux.DT.LNK`.
- `linux.statx(linux.AT.FDCWD, path_z, 0, .{ .TYPE = true }, &stx)` where `stx: linux.Statx = undefined` and directory check is `(stx.mode & linux.S.IFMT) == linux.S.IFDIR`.
- `linux.mkdir(path_z, 0o755)`, `linux.unlink(path_z)`, `linux.rmdir(path_z)`, `linux.close(fd)`.

Export in src/glob.zig:
- `pub const max_matches: usize = 4096;`
- `pub const Error = error{ NoGlobMatch, TooManyMatches, InvalidPattern, InvalidPath, OutOfMemory };`
- `pub const PatternAtom = struct { byte: u8, quoted: bool };`
- `pub fn atomsFromRaw(allocator: std.mem.Allocator, raw: []const u8) ![]PatternAtom` (marks all bytes `quoted = false`).
- `pub fn hasActiveGlob(atoms: []const PatternAtom) bool` (true iff any atom has `!atom.quoted` and `atom.byte` is `*`, `?`, or `[`).
- `pub fn matchPattern(pattern: []const PatternAtom, text: []const u8) bool`: matches `text` against `pattern` supporting unquoted `*` (0+ bytes), `?` (1 byte), `[abc]`/`[a-z]`/`[!a-z]`/`[^a-z]` character classes (unclosed `[` returns `false`). Quoted `*`/`?`/`[` match literally! Suitable both for path components and `case` patterns.
- `pub fn expand(allocator: std.mem.Allocator, cwd: []const u8, atoms: []const PatternAtom) Error![][:0]u8`:
  - Validates no unclosed unquoted `[` (`InvalidPattern`) and non-empty pattern (`InvalidPath`).
  - Splits `atoms` by `/` into segments, preserving leading `/` (absolute) and trailing `/` (require directory match).
  - Walks directories starting from `/` (if absolute) or `cwd` (if relative, returning relative paths without prepending `cwd`).
  - Never matches `.` or `..` unless segment is literally `.` or `..` (no wildcards).
  - Dotfiles (leading `.`) are ONLY matched when the segment's first atom has `byte == '.'` (quoted or unquoted).
  - Sorts results lexicographically (`std.mem.order(u8, a, b) == .lt`).
  - Caps at `max_matches` (`TooManyMatches`). Zero matches -> fail closed (`NoGlobMatch`).
  - Caller owns each `[:0]u8` and the returned slice.
- `pub fn freeMatches(allocator: std.mem.Allocator, matches: [][:0]u8) void`.

Include concise unit tests using `/tmp/izhyll-glob-test` (create `a.zig`, `b.zig`, `.hidden`, `sub/c.zig`, `space dir/d.txt`):
- `*.zig` returns sorted `["a.zig", "b.zig"]` (excludes `.hidden`).
- `.*` matches `.hidden` (excludes `.` and `..`).
- `sub/*.zig` returns `["sub/c.zig"]`, `"space dir"/*.txt` (with quoted space dir + unquoted `*.txt`) returns `["space dir/d.txt"]`.
- `matchPattern` with `?`, `[a-b]`, `[!a]`, and quoted `*` (`quoted=true` matches literal `*` only).
- `hasActiveGlob` returns false when all wildcards are `quoted=true`.
- Zero match (`*.nope`) returns `Error.NoGlobMatch`, zero leaks with `std.testing.allocator`.
Run `zig fmt src/glob.zig` and `zig test src/glob.zig -j1`. Commit ONLY src/glob.zig via `git add src/glob.zig && git commit -m "Add provenance-aware fail-closed glob matcher" -- src/glob.zig`. Report SHA and test output.
