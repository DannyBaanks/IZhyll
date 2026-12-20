# Wave 5 (M1) Task: `src/term/grid.zig` — Terminal Screen Grid, Ring-Buffer Scrollback & Reflow

## Objective
Implement `src/term/grid.zig` in Zig 0.16.0: the terminal cell grid, bounded OOM-safe ring-buffer scrollback, primary/alternate screen switching (`?1049`), scroll regions (`DECSTBM`), selection extraction, and scrollback search for IZhyll Console.
Read `src/term/contracts.zig` and `docs/CONSOLE_SPEC.md` first to match exact types (`Cell`, `Style`, `CursorState`, `default_cols`, `default_rows`, `default_scrollback_lines`).

## Scope & Strict Ownership
- Create ONLY `src/term/grid.zig`. Do NOT modify any other file.
- Must compile and pass standalone with `zig test src/term/grid.zig -j1` (no `-lc`).

## Required Public API

```zig
pub const Line = struct {
    cells: []contracts.Cell,
    wrapped: bool = false, // true if line soft-wrapped into the next line (used for reflow)
};

pub const Point = struct {
    /// Absolute row index: 0 is oldest scrollback line; `scrollbackLen()` is top of viewport.
    abs_row: usize,
    col: u16,
};

pub const SearchMatch = struct {
    abs_row: usize,
    col_start: u16,
    col_end: u16,
};

pub const Grid = struct {
    allocator: std.mem.Allocator,
    cols: u16,
    rows: u16,
    cursor: contracts.CursorState = .{},
    saved_cursor: contracts.CursorState = .{},
    style: contracts.Style = .{},
    scroll_top: u16 = 0,
    scroll_bottom: u16, // inclusive, default rows - 1
    alt_active: bool = false,
    max_scrollback: u32,
    dirty: bool = true,
    ...

    pub fn init(allocator: std.mem.Allocator, cols: u16, rows: u16, max_scrollback: u32) !Grid
    pub fn deinit(self: *Grid) void

    // Viewport & scrollback access
    pub fn scrollbackLen(self: *const Grid) usize
    pub fn totalLines(self: *const Grid) usize
    pub fn cellAt(self: *const Grid, row: u16, col: u16) contracts.Cell
    pub fn lineAtAbs(self: *const Grid, abs_row: usize) ?[]const contracts.Cell

    // Writing & editing primitives
    pub fn putChar(self: *Grid, cp: u21, width: u8, auto_wrap: bool) !void
    pub fn carriageReturn(self: *Grid) void
    pub fn lineFeed(self: *Grid) !void
    pub fn reverseIndex(self: *Grid) void
    pub fn backspace(self: *Grid) void
    pub fn tab(self: *Grid) void
    pub fn setCursor(self: *Grid, row: u16, col: u16) void
    pub fn moveCursorRel(self: *Grid, drow: i32, dcol: i32) void
    pub fn saveCursor(self: *Grid) void
    pub fn restoreCursor(self: *Grid) void

    // Erase & scroll operations
    pub fn eraseInDisplay(self: *Grid, mode: u16) void // 0=to end, 1=to start, 2=all, 3=all+scrollback
    pub fn eraseInLine(self: *Grid, mode: u16) void    // 0=to end, 1=to start, 2=all
    pub fn insertLines(self: *Grid, count: u16) void
    pub fn deleteLines(self: *Grid, count: u16) void
    pub fn insertChars(self: *Grid, count: u16) void
    pub fn deleteChars(self: *Grid, count: u16) void
    pub fn setScrollRegion(self: *Grid, top_1based: u16, bottom_1based: u16) void
    pub fn scrollUp(self: *Grid, count: u16) !void
    pub fn scrollDown(self: *Grid, count: u16) void

    // Alternate screen (`?1049h` / `?1049l`)
    pub fn enterAltScreen(self: *Grid) !void
    pub fn leaveAltScreen(self: *Grid) void

    // Resize with soft-wrap reflow on primary screen
    pub fn resize(self: *Grid, new_cols: u16, new_rows: u16) !void

    // Selection text extraction & scrollback search
    pub fn extractSelectionUtf8(self: *const Grid, allocator: std.mem.Allocator, a: Point, b: Point) ![]u8
    pub fn searchUtf8(self: *const Grid, allocator: std.mem.Allocator, needle: []const u8, max_results: usize) ![]SearchMatch
    /// Dump visible viewport rows as UTF-8 lines (trimming trailing spaces per row) for oracle testing.
    pub fn dumpViewportUtf8(self: *const Grid, allocator: std.mem.Allocator) ![]u8
};
```

### Critical Correctness Details
1. **Wide characters (`width == 2`):** Mark lead cell `flags.wide_lead = true` and next cell `codepoint = 0, flags.wide_trail = true`. If writing a width-2 char at the last column (`cols - 1`) with `auto_wrap`: fill last column with blank, wrap to col 0 of next row, place wide char cleanly! Overwriting either half of a wide char clears the other half to blank.
2. **Pending wrap (`pending_wrap`):** Standard VT100 xenl behavior — writing into the last column sets `pending_wrap = true` WITHOUT immediately scrolling; only the *next* printable character triggers the wrap+scroll.
3. **Bounded scrollback:** Ring buffer caps strictly at `max_scrollback` (when full, oldest line is reused/overwritten with zero unbounded memory growth!). Alternate screen NEVER pushes into scrollback.
4. **Reflow on resize:** Soft-wrapped lines (`wrapped == true`) unwrap and re-wrap cleanly to `new_cols` on the primary screen while keeping hard newlines intact.

## Required Standalone Tests (`zig test src/term/grid.zig -j1`)
1. Basic writing, `CR`/`LF`, pending-wrap (`xenl`) at right margin, `dumpViewportUtf8`.
2. Wide character (width 2) placement at col 0, at right margin (wraps cleanly), and overwriting lead/trail half clears partner.
3. Ring-buffer scrollback cap (`max_scrollback = 5`, push 20 lines -> `scrollbackLen() == 5`, oldest evicted, zero leaks with `std.testing.allocator`).
4. Scroll region (`DECSTBM` top=2, bottom=4): scrolling only moves rows inside region, preserving header/footer rows (critical for `vim`/`htop`/`tmux`!).
5. `enterAltScreen` / `leaveAltScreen`: primary screen + cursor restored cleanly, alt screen writes never pollute scrollback.
6. `resize` with soft-wrap reflow (narrow 10 -> wide 20 unwraps wrapped line; wide 20 -> narrow 6 re-wraps cleanly).
7. `extractSelectionUtf8` (multi-line, normalized order when `b < a`, skips `wide_trail`) and `searchUtf8` across scrollback + viewport.

## Verification & Commit
Run:
```sh
zig fmt src/term/grid.zig
zig test src/term/grid.zig -j1
git add src/term/grid.zig
git commit -m "Add terminal grid, ring-buffer scrollback, and reflow (src/term/grid.zig)" -- src/term/grid.zig
```
Report commit SHA and test results, then stop.
