IZhyll Linux shell in Zig 0.16.0. Your isolated clone is /work. Read ONLY src/contracts.zig, then immediately create ONLY src/cmdsub.zig (~150-210 lines total; do NOT explore other files or /opt/zig).
Use `std.os.linux` directly (NO `@cImport`, so `zig test src/cmdsub.zig -j1` needs no `-lc`).
Exact Zig 0.16.0 `std.os.linux` APIs:
- `std.ArrayList(u8) = .empty` (pass allocator to `appendSlice`/`deinit`/`toOwnedSliceSentinel`).
- `var fds: [2]i32 = undefined; const rc = linux.pipe2(&fds, .{ .CLOEXEC = true });` (check `linux.errno(rc) == .SUCCESS`).
- `const pid_rc = linux.fork();` (`const pid: linux.pid_t = @intCast(pid_rc);`).
- `linux.dup2(fds[1], 1)`, `linux.close(fd)`, `linux.exit_group(code)` (takes `i32`).
- `linux.read(fds[0], &buf, buf.len)` (returns `usize`; check `linux.errno(rc) == .INTR` to retry, `!= .SUCCESS` for error, `== 0` for EOF).
- `linux.kill(pid, .KILL)` (note `linux.SIG` is an enum, so `.KILL`).
- `var status: u32 = 0; linux.waitpid(pid, &status, 0)` (retry on `.INTR`; exit code: if `(status & 0x7f) == 0` -> `(status >> 8) & 0xff` else `128 + (status & 0x7f)`).

Export in src/cmdsub.zig:
- `pub const max_output_bytes: usize = 131071;`
- `pub const Error = error{ UnclosedCommandSub, PipeFailed, ForkFailed, ReadFailed, WaitFailed, OutputTooLarge, EmbeddedNul, OutOfMemory };`
- `pub const RunnerFn = *const fn (ctx: *anyopaque, command: []const u8) u8;`
- `pub const Result = struct { output: [:0]u8, status: u8 };`
- `pub fn findClosingParen(src: []const u8, open_paren_index: usize) Error!usize`:
  - Requires `open_paren_index < src.len and src[open_paren_index] == '('`.
  - Scans forward for the matching `)` while respecting single quotes `'...'`, double quotes `"..."` (with `\"`, `\\`, and nested `$(...)` inside double quotes), backslash escapes `\x`, nested `$(...)`, `$((...))`, and balanced `(...)`.
  - Returns the index of the matching `)` or `Error.UnclosedCommandSub`.
- `pub fn capture(allocator: std.mem.Allocator, command: []const u8, ctx: *anyopaque, runner: RunnerFn, max_bytes: usize) Error!Result`:
  - Opens a `CLOEXEC` pipe, forks a child, redirects child's fd 1 to pipe write end, closes pipe fds, calls `const code = runner(ctx, command); linux.exit_group(@intCast(code));`.
  - In parent: closes write end, reads all bytes from read end in chunks (retrying `EINTR`).
  - If bytes read exceed `max_bytes`: closes read end, kills child with `linux.kill(pid, .KILL)`, reaps child with `waitpid`, returns `Error.OutputTooLarge`.
  - Closes read end, reaps child with `waitpid` (retrying `EINTR`), decodes exit status.
  - Rejects embedded NUL bytes (`std.mem.indexOfScalar(u8, buf.items, 0) != null` -> `Error.EmbeddedNul`).
  - Trims all trailing `'\n'` bytes ONLY (preserving internal newlines and trailing spaces!).
  - Returns `Result{ .output = try buf.toOwnedSliceSentinel(allocator, 0), .status = status }`.

Include concise unit tests:
- `findClosingParen` on `$(echo hi)`, nested `$(echo $(printf ok))`, quotes `$(echo "a)b" ')')`, arithmetic `$(echo $((1+2)))`, and unclosed `$(echo hi`.
- `capture` with test runners using `linux.write(1, ...)`: `"hello world\n\n"` -> `"hello world"` (status 0); `"a\nb\n\n"` -> `"a\nb"`; `"space \n"` -> `"space "`; non-zero exit code 7 propagated; output > max_bytes returns `Error.OutputTooLarge`; embedded NUL returns `Error.EmbeddedNul`; zero leaks with `std.testing.allocator`.
Run `zig fmt src/cmdsub.zig` and `zig test src/cmdsub.zig -j1`. Commit ONLY src/cmdsub.zig via `git add src/cmdsub.zig && git commit -m "Add Landlock-preserving command substitution runner" -- src/cmdsub.zig`. Report SHA and test output.
