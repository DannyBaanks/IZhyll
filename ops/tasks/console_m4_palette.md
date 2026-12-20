# Task: Console M4 — Fuzzy Command Palette (`Ctrl+Shift+P`) (`src/ui/palette.zig`)

## Ownership & Scope
- You may ONLY create/edit `src/ui/palette.zig`.
- Do NOT touch any other file.
- Import ONLY `std`, `@import("types.zig")`, and `@import("gl_renderer.zig")` (do NOT `@import("../...")` so standalone `zig test` works cleanly).

## Environment & Build Command
Zig 0.16.0 on Ubuntu 24.04. Pure Zig, zero C/SDL/GL/FreeType dependencies!
Test your file with:
```sh
zig test src/ui/palette.zig -j1
```

## Requirements
Implement the fuzzy-searchable Command Palette (`Ctrl+Shift+P`) in `src/ui/palette.zig`:

1. **Built-in Action Catalog**:
   - `pub const PaletteAction = enum {`
     - `new_workspace,`
     - `split_vertical,`
     - `split_horizontal,`
     - `close_pane,`
     - `toggle_zoom,`
     - `cycle_sidebar,`
     - `set_sidebar_left,`
     - `set_sidebar_right,`
     - `set_sidebar_bottom,`
     - `set_zen_mode,`
     - `toggle_agent_hud,`
     - `theme_midnight,`
     - `theme_nebius,`
     - `theme_nord,`
     - `theme_gruvbox,`
     - `theme_paper,`
     - `spawn_codex_caged,`
     - `spawn_agy_caged,`
     - `spawn_claude_caged,`
     - `spawn_shell_ro,`
     - `spawn_shell_dev,`
     - `undo_safe_trash,`
     - `reload_config,`
     - `copy_selection,`
     - `paste_clipboard,`
   - `};`
   - `pub const CommandEntry = struct { action: PaletteAction, title: []const u8, category: []const u8, shortcut: []const u8, keywords: []const u8 };`
   - `pub const builtin_commands: []const CommandEntry = &.{ ... };` covering every `PaletteAction` with clear human titles, categories (`"Agent"`, `"Layout"`, `"Pane"`, `"Theme"`, `"Safety"`, `"Edit"`), and shortcut hints.
2. **Deterministic Fuzzy Matcher (`fuzzyScore`)**:
   - `pub fn fuzzyScore(query: []const u8, target: []const u8) ?i32`
   - Empty query matches everything with score `0`.
   - Case-insensitive subsequence match: returns `null` if any query char is missing in order.
   - Rewards:
     - Prefix match (matching at index 0)
     - Word boundary match (after `' '`, `'-'`, `'_'`, `'/'`, `':'`)
     - Consecutive character streak
     - Exact substring bonus
     - Slight penalty for longer target strings so tighter matches rank first.
3. **Palette State Machine (`PaletteState`)**:
   - `pub const Match = struct { entry_index: usize, score: i32 };`
   - `pub const PaletteState = struct { open: bool = false, query: std.ArrayList(u8) = .empty, matches: std.ArrayList(Match) = .empty, selected: usize = 0, ... };`
   - `init()`, `deinit(allocator)`
   - `openPalette(allocator)` (clears query, populates all commands, resets `selected = 0`)
   - `close()` (`open = false`)
   - `toggle(allocator)`
   - `pushChar(allocator, cp: u21) !void` (appends UTF-8 bytes, capped at 128 bytes, refreshes sorted matches, clamps `selected`)
   - `backspace(allocator) !void` (removes last UTF-8 codepoint cleanly, refreshes matches)
   - `moveUp()` / `moveDown()` (wraps cleanly across `matches.items.len`)
   - `confirm() ?PaletteAction` (closes palette and returns selected action, or `null` if no matches)
   - `hitTestRow(win_w: i32, win_h: i32, metrics: types.CellMetrics, x_px: i32, y_px: i32) ?usize` (maps mouse click to visible match index).
4. **Overlay Geometry & GPU Batch Emitter (`emitOverlay`)**:
   - `pub const OverlayText = struct { x: i32, y: i32, max_w: i32, text: []u8, color: types.Rgba, bold: bool = false };`
   - `pub fn freeTexts(allocator: std.mem.Allocator, list: *std.ArrayList(OverlayText)) void`
   - `pub fn overlayRect(win_w: i32, win_h: i32, metrics: types.CellMetrics, visible_rows: usize) types.RectPx`
   - `pub fn emitOverlay(allocator: std.mem.Allocator, batch: *gl_renderer.RenderBatch, texts: *std.ArrayList(OverlayText), state: *const PaletteState, win_w: i32, win_h: i32, theme: *const types.ThemeColors, metrics: types.CellMetrics) !void`
   - When `state.open == false`: no-op (0 quads, 0 texts).
   - When open: draws subtle dimmed full-window scrim, centered card with 1px accent border, query input box with `> <query>_`, up to 10 visible filtered rows with category badge + title + right-aligned shortcut hint, and highlighted selected row!

## Required Unit Tests (all must pass with `std.testing.allocator`, 0 memory leaks)
1. Every `PaletteAction` enum value has an entry in `builtin_commands`.
2. `fuzzyScore` ranks exact/prefix/word-boundary matches higher than scattered matches and returns `null` when non-matching (`"codex"` ranks `spawn_codex_caged` #1; `"nebius"` ranks `theme_nebius` #1; `"undo"` ranks `undo_safe_trash` #1; `"zzzzz"` returns 0 matches).
3. `PaletteState` typing (`pushChar`), `backspace`, `moveDown`/`moveUp` wrap-around, and `confirm()` work cleanly with 0 leaks.
4. `emitOverlay` emits 0 quads when closed, and emits scrim + card + input + rows when open, matching `hitTestRow` geometry with 0 leaks.

## Definition of Done
- `zig fmt src/ui/palette.zig`
- `zig test src/ui/palette.zig -j1` passes 100% with 0 leaks.
- Commit ONLY `src/ui/palette.zig` with a clear commit message.
