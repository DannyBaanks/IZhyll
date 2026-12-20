# Task: Console M5 — Secret-Redacting Persistent History & Safe Tab Completion (`src/completion.zig`)

## Ownership & Scope
- You may ONLY create/edit `src/completion.zig`.
- Do NOT touch any other file.
- Import ONLY `std` and `@import("receipt.zig")`. Uses raw `std.os.linux` syscalls — zero libc dependency.

## Environment & Build Command
Zig 0.16.0 on Ubuntu 24.04. Test your file with:
```sh
zig test src/completion.zig -j1
```

## Requirements
Implement persistent secret-redacting shell history and safe auto-quoting tab completion in `src/completion.zig`:

1. **Secret Redaction for History (`sanitizeHistoryLine`)**:
   - `pub fn sanitizeHistoryLine(allocator: std.mem.Allocator, raw_line: []const u8) ![]u8`
   - Tokenizes whitespace-separated segments while preserving spacing, redacting:
     - `KEY=VALUE` where uppercase `KEY` contains `TOKEN`, `SECRET`, `PASSWORD`, `PASSWD`, `API_KEY`, `APIKEY`, `AUTH`, `CREDENTIAL`, `PRIVATE_KEY` → `KEY=[REDACTED]` (reusing `receipt.redactArg` where applicable).
     - `Bearer <token>` / `Authorization: Bearer <token>` → `Bearer [REDACTED]`.
     - Known token prefixes (`ghp_`, `gho_`, `github_pat_`, `sk-`, `AIza`, `xoxb-`, `xoxp-`, `AKIA`) → `[REDACTED]`.
     - Strips raw `\r`/`\n` control characters so one command is strictly one line in the history file.
2. **Persistent Bounded History Store (`HistoryStore`)**:
   - `pub const default_max_entries: usize = 2000;`
   - `pub fn defaultHistoryPath(allocator: std.mem.Allocator, home_dir: []const u8) ![]u8` → `"{home_dir}/.local/share/izhyll/history"`.
   - `pub const HistoryStore = struct { entries: std.ArrayList([]u8), max_entries: usize = default_max_entries, ... };`
   - `init(max_entries: usize)`, `deinit(allocator)`
   - `loadFromFile(allocator, path: []const u8) !usize`: loads existing lines via raw `std.os.linux` (missing file returns `0` cleanly, caps total file read at 4 MiB, keeps newest `max_entries`).
   - `record(allocator, raw_line: []const u8, persist_path: ?[]const u8) !bool`:
     - Skips empty/whitespace-only lines and lines starting with `' '` (`ignorespace`).
     - Sanitizes via `sanitizeHistoryLine`.
     - Skips consecutive duplicate (`ignoredups`).
     - Appends to bounded ring (evicting oldest if > `max_entries`).
     - If `persist_path` is provided, ensures parent directories exist (`0o700`) and appends the sanitized line (`O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC`, mode `0o600`).
   - `searchPrefix(allocator, prefix: []const u8, limit: usize) ![][]const u8` (newest-first matching entries).
   - `searchSubstring(allocator, needle: []const u8, limit: usize) ![][]const u8` (newest-first, case-insensitive).
3. **Safe Auto-Quoting Tab Completion (`completeInput`)**:
   - `pub const CandidateKind = enum { builtin, alias, function, command, file, directory, git_branch };`
   - `pub const Candidate = struct { text: []u8, display: []u8, kind: CandidateKind, pub fn deinit(self: *Candidate, allocator: std.mem.Allocator) void };`
   - `pub const CompletionContext = struct { cwd: []const u8, home_dir: []const u8 = "", path_env: []const u8 = "/usr/bin:/bin", builtins: []const []const u8 = &.{}, aliases: []const []const u8 = &.{}, functions: []const []const u8 = &.{} };`
   - `pub const CompletionResult = struct { replace_start: usize, replace_end: usize, common_prefix: []u8, candidates: []Candidate, pub fn deinit(self: *CompletionResult, allocator: std.mem.Allocator) void };`
   - `pub fn shellQuoteIfNeeded(allocator: std.mem.Allocator, raw: []const u8) ![]u8`:
     - Leaves safe filenames (`[A-Za-z0-9_./:-]`) unquoted.
     - Safely single-quotes any path containing spaces or shell metacharacters (`ISyCo Git/` → `'ISyCo Git/'`, `a'b.txt` → `'a'\''b.txt'`).
   - `pub fn completeInput(allocator: std.mem.Allocator, line: []const u8, cursor_pos: usize, ctx: CompletionContext) !CompletionResult`:
     - **Command position** (first word, or immediately after `|`, `&&`, `||`, `;`): completes matching `builtins`, `aliases`, `functions`, and executable files on `ctx.path_env` (deduplicated, sorted lexicographically, capped at 256 candidates).
     - **Git branch position** (when command is `git` and subcommand is `checkout`, `switch`, `merge`, `rebase`, or `branch`): scans `{cwd}/.git/refs/heads/` recursively via `std.os.linux.getdents64` (no subprocess fork!) and returns matching branch names!
     - **Path position** (all other arguments, or first word containing `/`): lists matching directory entries in `cwd` (or specified prefix dir, expanding leading `~/` via `ctx.home_dir`), hides dotfiles unless prefix starts with `.`, appends `/` to directories, and auto-quotes names with spaces via `shellQuoteIfNeeded`!
     - Computes exact `common_prefix` across all candidates.

## Required Unit Tests (all must pass with `std.testing.allocator`, 0 memory leaks)
1. `sanitizeHistoryLine`: redacts `OPENAI_API_KEY=sk-123456`, `PASSWORD=hunter2`, `Bearer eyJhbGciOi...`, `ghp_abc123def456`, preserves normal flags/paths untouched.
2. `HistoryStore`: skips leading-space lines and consecutive duplicates, respects `max_entries` eviction, persists sanitized lines to a temp file, reloads cleanly, and `searchPrefix`/`searchSubstring` return newest-first matches.
3. `completeInput` command position: matches builtins + aliases + real executables from `PATH` (e.g. `sh` in `/bin`), computes `common_prefix`, and deduplicates cleanly.
4. `completeInput` path position: completes files and directories inside a temp dir, hides dotfiles unless `.` typed, and **auto-quotes directory/file names containing spaces** (`ISyCo Git` → `'ISyCo Git/'`).
5. `completeInput` git branch completion: creates a temp `.git/refs/heads/main` + `.git/refs/heads/feat/console` tree and verifies `git switch fe` completes `feat/console` without spawning any subprocess!

## Definition of Done
- `zig fmt src/completion.zig`
- `zig test src/completion.zig -j1` passes 100% with 0 leaks.
- Commit ONLY `src/completion.zig` with a clear commit message.
