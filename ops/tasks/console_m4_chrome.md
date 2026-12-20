# Task: Console M4 — Zero-Top-Tabs Chrome Layout, Sidebar, Bottom Rail & Hit-Testing (`src/ui/chrome.zig`)

## Ownership & Scope
- You may ONLY create/edit `src/ui/chrome.zig`.
- Do NOT touch any other file.
- Import ONLY `std`, `@import("types.zig")`, and `@import("gl_renderer.zig")` (do NOT `@import("../...")` so standalone `zig test` works cleanly).

## Environment & Build Command
Zig 0.16.0 on Ubuntu 24.04. Pure Zig, zero C/SDL/GL/FreeType dependencies!
Test your file with:
```sh
zig test src/ui/chrome.zig -j1
```

## Requirements
Implement the customizable Zero-Top-Tabs chrome layout, click hit-testing, and GPU quad/text emitter in `src/ui/chrome.zig`:

1. **Types**:
   - `pub const TabPosition = enum { sidebar_left, sidebar_right, bottom, hidden };`
   - `pub const WorkspaceItem = struct {`
     - `id: u32,`
     - `name: []const u8,`
     - `pane_count: usize,`
     - `active: bool,`
     - `has_alert: bool,`
     - `mode_tag: []const u8,` (e.g. `"RO"`, `"SAFE"`, `"DEV"`)
     - `activity_tag: []const u8,` (e.g. `"working"`, `"waiting"`, `"denied"`, `"idle"`, `"exited"`)
     - `rss_mib: u64,`
     - `denied_count: u64,`
     - `trash_count: u32,`
   - `};`
   - `pub const StatusBarInfo = struct {`
     - `mode_tag: []const u8,`
     - `cwd_short: []const u8,`
     - `git_branch: []const u8,`
     - `rss_mib: u64,`
     - `ok_count: u64,`
     - `denied_count: u64,`
     - `trash_count: u32,`
     - `has_alert: bool,`
     - `hud_open: bool,`
     - `layout_name: []const u8,`
   - `};`
   - `pub const ChromeText = struct { x: i32, y: i32, max_w: i32, text: []u8, color: types.Rgba, bold: bool = false };`
     - Provide `pub fn freeTexts(allocator: std.mem.Allocator, list: *std.ArrayList(ChromeText)) void`.
   - `pub const ChromeLayout = struct {`
     - `tab_position: TabPosition,`
     - `sidebar_rect: types.RectPx,` (w=0 when bottom/hidden)
     - `bottom_tabs_rect: types.RectPx,` (h=0 unless bottom)
     - `status_bar_rect: types.RectPx,` (h=0 when hidden)
     - `hud_rect: types.RectPx,` (w=0 when hud closed)
     - `content_rect: types.RectPx,` (exact remaining rectangle for terminal panes; never overlaps sidebar/hud/status bar!)
     - `new_ws_btn: types.RectPx,`
     - `palette_btn: types.RectPx,`
     - `hud_btn: types.RectPx,`
     - `undo_btn: types.RectPx,`
     - `layout_btn: types.RectPx,`
   - `};`
   - `pub const HitTarget = union(enum) { none, content, workspace: u32, new_workspace, open_palette, toggle_hud, undo_trash, cycle_layout };`
2. **Layout Computation (`computeLayout`)**:
   - `pub fn computeLayout(win_w: i32, win_h: i32, tab_pos: TabPosition, sidebar_width_px: u16, status_bar_bottom: bool, hud_open: bool, hud_width_px: u16, metrics: types.CellMetrics) ChromeLayout`
   - Guarantees:
     - ZERO top bar (`content_rect.y == 0` in ALL modes!).
     - `.sidebar_left`: vertical sidebar on left (`x=0`), optional HUD drawer on right, optional bottom status bar at bottom, `content_rect` cleanly in between.
     - `.sidebar_right`: vertical sidebar on right, HUD drawer to its left if open, `content_rect` on left.
     - `.bottom`: no vertical sidebar; horizontal workspace rail directly above the bottom status bar!
     - `.hidden` (zen mode): `content_rect` fills the ENTIRE `(0, 0, win_w, win_h)` window!
     - Clamps sidebar and HUD widths cleanly on narrow windows so `content_rect.w >= 64` and `content_rect.h >= 32` whenever `win_w >= 64` and `win_h >= 32`.
3. **Click Hit-Testing (`hitTest`)**:
   - `pub fn hitTest(layout: *const ChromeLayout, items: []const WorkspaceItem, metrics: types.CellMetrics, x_px: i32, y_px: i32) HitTarget`
   - Accurately detects clicks on:
     - Each workspace row in vertical sidebar (`.sidebar_left`/`.sidebar_right`) OR each workspace chip in bottom rail (`.bottom`).
     - `+ New`, `Cmd`, `HUD`, `Undo`, `Layout` action buttons.
     - Terminal pane area (`content_rect`).
4. **GPU Quad + Text Emission (`emitChrome`)**:
   - `pub fn emitChrome(allocator: std.mem.Allocator, batch: *gl_renderer.RenderBatch, texts: *std.ArrayList(ChromeText), layout: *const ChromeLayout, items: []const WorkspaceItem, status: StatusBarInfo, theme: *const types.ThemeColors, metrics: types.CellMetrics) !void`
   - Emits crisp background rects, 1px hairline separators, active accent bars, colored Landlock/activity status dots (green `RO` / amber `SAFE` / purple `DEV` / red pulsing alert on `has_alert`), workspace labels + pane count, action buttons (`+`, `HUD`, `Undo` highlighted when `trash_count > 0`), and bottom status rail with CWD, git branch, RAM, ok/deny counts, and layout pill.
   - Emits ZERO quads/texts in `.hidden` zen mode when `hud_open == false`!

## Required Unit Tests (all must pass with `std.testing.allocator`, 0 memory leaks)
1. `computeLayout` has `content_rect.y == 0` (zero top tabs!) across `.sidebar_left`, `.sidebar_right`, `.bottom`, and `.hidden`, and no two non-empty chrome regions overlap `content_rect`.
2. `.hidden` zen mode gives `content_rect` the full `(0, 0, win_w, win_h)` and `emitChrome` emits 0 solids and 0 texts.
3. `hitTest` accurately identifies workspace items (both vertical sidebar and bottom rail), action buttons (`new_workspace`, `toggle_hud`, `open_palette`, `undo_trash`), and `content`.
4. `emitChrome` populates solids and owned text runs cleanly for both `.sidebar_left` and `.bottom` modes (with red alert indicator when `has_alert = true`) and frees all `ChromeText` items with 0 leaks.

## Definition of Done
- `zig fmt src/ui/chrome.zig`
- `zig test src/ui/chrome.zig -j1` passes 100% with 0 leaks.
- Commit ONLY `src/ui/chrome.zig` with a clear commit message.
