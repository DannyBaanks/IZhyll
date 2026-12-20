# Task: Console M5 — Extended Shell Builtins (`src/builtins_ext.zig`)

## Ownership & Scope
- You may ONLY create/edit `src/builtins_ext.zig`.
- Do NOT touch any other file.
- Import ONLY `std` and `@import("vars.zig")`. Uses raw `std.os.linux` syscalls — zero libc dependency.

## Environment & Build Command
Zig 0.16.0 on Ubuntu 24.04. Test your file with:
```sh
zig test src/builtins_ext.zig -j1
```

## Requirements
Implement production-grade daily-shell builtins helpers in `src/builtins_ext.zig`:

1. **`printf` Formatter (`formatPrintf`)**:
   - `pub const PrintfError = error{ MissingFormat, InvalidFormat, InvalidNumber, OutOfMemory };`
   - `pub fn formatPrintf(allocator: std.mem.Allocator, fmt_str: []const u8, args: []const []const u8) PrintfError![]u8`
   - Supports:
     - Specifiers: `%s`, `%b` (expands backslash escapes inside the argument, stopping on `\c`), `%d`, `%i`, `%u`, `%x`, `%X`, `%o`, `%c`, `%f`, `%%`.
     - Flags & width/precision: `-` (left align), `0` (zero pad), `+`, `' '`, width (digits or `*`), `.precision` (digits or `*`).
     - Backslash escapes in `fmt_str`: `\n`, `\r`, `\t`, `\\`, `\"`, `\'`, `\a`, `\b`, `\e`, `\f`, `\v`, `\0NNN` (octal), `\xHH` (hex).
     - POSIX format-string reuse: if `fmt_str` consumed at least 1 argument and extra `args` remain, repeats `fmt_str` until all `args` are consumed (bounded safely to prevent infinite loops).
     - Missing arguments default to `""` for `%s`/`%b`/`%c` and `0` for numeric specifiers.
2. **`read` Helper (`ReadOptions`, `parseReadArgs`, `readLineFromFd`, `splitReadFields`)**:
   - `pub const ReadOptions = struct { raw: bool = false, prompt: ?[]const u8 = null, max_chars: ?usize = null, var_names: []const []const u8 };`
   - `pub fn parseReadArgs(args: []const []const u8) !ReadOptions` supporting `-r`, `-p PROMPT`, `-n N`, `--`, and variable names (validating with `vars.isValidName`; defaulting to `&.{"REPLY"}` if none given).
   - `pub fn readLineFromFd(allocator: std.mem.Allocator, fd: i32, raw: bool, max_chars: ?usize) !struct { line: []u8, eof: bool }`:
     - Reads byte-by-byte via `std.os.linux.read` (capped at 64 KiB) until `\n` or EOF (or `max_chars`), handling backslash line-continuation and escape stripping when `raw == false`.
   - `pub fn splitReadFields(allocator: std.mem.Allocator, line: []const u8, ifs: []const u8, var_count: usize) ![][]u8`:
     - POSIX IFS field splitting: leading/trailing IFS whitespace trimmed, up to `var_count - 1` fields split, and the last variable receives the remaining tail of the line (with trailing IFS whitespace trimmed).
3. **`type` & `command` Lookup (`CommandKind`, `LookupTables`, `lookupCommand`, `resolveInPath`)**:
   - `pub const CommandKind = union(enum) { alias: []const u8, function, builtin, external: []u8, not_found };`
   - `pub const LookupTables = struct { builtins: []const []const u8, functions: []const []const u8, aliases: []const struct { name: []const u8, value: []const u8 }, path_env: []const u8 };`
   - `pub fn resolveInPath(allocator: std.mem.Allocator, path_env: []const u8, name: []const u8) !?[]u8`:
     - Searches `:`-separated `PATH` entries (or checks directly if `name` contains `/`), verifying BOTH `linux.access(path, linux.X_OK) == SUCCESS` AND `statx` regular file (`S_ISREG`, never matching directories!).
   - `pub fn lookupCommand(allocator: std.mem.Allocator, name: []const u8, tables: LookupTables, bypass_functions_and_aliases: bool) !CommandKind`:
     - Precedence: alias → function → builtin → external in `PATH` → `.not_found` (when `bypass_functions_and_aliases` is true, as for `command`, skips aliases and functions).
   - `pub fn formatTypeLine(allocator: std.mem.Allocator, name: []const u8, kind: CommandKind, short_mode: bool) ![]u8`:
     - `short_mode = true` (`type -t`) emits `"alias"`, `"function"`, `"builtin"`, `"file"`, or `""`.
     - `short_mode = false` emits human descriptions (`"echo is a shell builtin"`, `"ls is /usr/bin/ls"`, etc.).
4. **`source` / `.` Loader (`readSourceFile`)**:
   - `pub fn readSourceFile(allocator: std.mem.Allocator, cwd: []const u8, path_env: []const u8, target: []const u8) !struct { resolved_path: []u8, contents: []u8 }`
   - If `target` contains `/`, resolves against `cwd`; otherwise tries `cwd/target` first, then `PATH`. Rejects directories (`error.IsDirectory`) and files > 2 MiB (`error.FileTooLarge`).
5. **`local` Variable Scope Stack (`LocalScopeStack`)**:
   - `pub const LocalScopeStack = struct { ... };`
   - `init()`, `deinit(allocator)`
   - `pushScope(allocator) !void` (called on entering a shell function; max depth 64)
   - `declareLocal(allocator, store: *vars.Store, name: []const u8, value: ?[]const u8) !void`:
     - Saves the variable's pre-scope state `(existed, prev_value, prev_exported)` ONCE per variable per scope frame, then sets the local value (or keeps existing/empty if `value == null`).
     - Returns `error.NotInFunction` if scope depth is 0!
   - `popScope(allocator, store: *vars.Store) void`:
     - Restores every saved variable in the top frame back to its exact pre-scope value/exported flag, or unsets it if it didn't exist before entering the function!
6. **`shift` Helper (`computeShift`)**:
   - `pub fn computeShift(positional: []const []const u8, count_arg: ?[]const u8) ![]const []const u8`
   - Default count `1`, parses non-negative integer, returns `error.ShiftOutOfRange` if `n > positional.len`.

## Required Unit Tests (all must pass with `std.testing.allocator`, 0 memory leaks)
1. `formatPrintf`: `%s`, `%04d`, `%-6s`, `%x`, `%X`, `%o`, `%.2f`, `%b` with `\n`/`\c`, escapes `\x41`/`\0101`, and POSIX format-string repetition across multiple args.
2. `parseReadArgs` + `readLineFromFd` (via `linux.pipe2`) + `splitReadFields`: `-r` vs non-raw escapes, `-n 4`, multi-variable tail preservation (`"  one   two   three four  "` into 3 vars → `["one", "two", "three four"]`).
3. `lookupCommand` & `resolveInPath`: precedence alias > function > builtin > external (`/bin/sh`), `bypass_functions_and_aliases`, and rejects directories on `PATH`.
4. `LocalScopeStack`: nested function calls shadow outer variables, mutate them inside the function, and cleanly restore outer values + unset newly created locals on `popScope`; refuses `declareLocal` outside a function.
5. `computeShift`: default shift 1, shift N, shift 0, and rejects out-of-range / invalid counts.
6. `readSourceFile`: loads a real temp script file and rejects a directory.

## Definition of Done
- `zig fmt src/builtins_ext.zig`
- `zig test src/builtins_ext.zig -j1` passes 100% with 0 leaks.
- Commit ONLY `src/builtins_ext.zig` with a clear commit message.
