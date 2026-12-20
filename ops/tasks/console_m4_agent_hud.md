# Task: Console M4 — Agent Telemetry & SHA-256 Receipt Audit HUD Drawer (`src/ui/agent_hud.zig`)

## Ownership & Scope
- You may ONLY create/edit `src/ui/agent_hud.zig`.
- Do NOT touch any other file.
- Import ONLY `std`, `@import("types.zig")`, and `@import("gl_renderer.zig")` (do NOT `@import("../...")` so standalone `zig test` works cleanly).

## Environment & Build Command
Zig 0.16.0 on Ubuntu 24.04. Pure Zig, zero C/SDL/GL/FreeType dependencies!
Test your file with:
```sh
zig test src/ui/agent_hud.zig -j1
```

## Requirements
Implement the toggleable Agent HUD side drawer (`src/ui/agent_hud.zig`) that gives operators real-time visibility into per-pane Landlock security, live SHA-256 execution receipts, policy denials, safe-trash recovery, and total agent RAM usage:

1. **Types**:
   - `pub const DecisionKind = enum { allow, deny };`
   - `pub const HudReceipt = struct {`
     - `seq: u64,`
     - `timestamp_ms: i64,`
     - `decision: DecisionKind,`
     - `reason: []u8,`
     - `argv_preview: []u8,`
     - `hash_short: [12]u8,`
     - `pub fn deinit(self: *HudReceipt, allocator: std.mem.Allocator) void`
   - `};`
   - `pub const PaneCard = struct {`
     - `pane_id: u32,`
     - `title: []const u8,`
     - `mode_tag: []const u8,` (e.g. `"RO"`, `"SAFE"`, `"DEV"`)
     - `activity_tag: []const u8,`
     - `rss_mib: u64,`
     - `ok_count: u64,`
     - `denied_count: u64,`
     - `trash_count: u32,`
     - `focused: bool,`
     - `has_alert: bool,`
   - `};`
   - `pub const HudText = struct { x: i32, y: i32, max_w: i32, text: []u8, color: types.Rgba, bold: bool = false };`
     - `pub fn freeTexts(allocator: std.mem.Allocator, list: *std.ArrayList(HudText)) void`
   - `pub const HudHitTarget = union(enum) { none, close_btn, undo_trash_btn, clear_alert_btn, pane_card: u32 };`
2. **Bounded Live Receipt Ring (`HudState`)**:
   - Stores up to `max_receipts: usize = 64` most recent `HudReceipt` entries (evicting oldest cleanly when > 64 so memory stays strictly bounded during long agent runs!).
   - Tracks `receipt_offset: u64`, `total_seen: u64`, `total_denied: u64`, `scroll_offset: usize`, and computed action button rects (`close_btn`, `undo_btn`, `clear_btn`).
   - `pub fn init() HudState`
   - `pub fn deinit(self: *HudState, allocator: std.mem.Allocator) void`
   - `pub fn resetFeed(self: *HudState, allocator: std.mem.Allocator) void` (called when switching focused pane to a different receipts file)
   - `pub fn tailReceipts(self: *HudState, allocator: std.mem.Allocator, receipts_path: []const u8) !usize`:
     - Uses raw `std.os.linux.open`/`lseek`/`read`/`close` (no libc needed!).
     - Parses complete newline-terminated JSONL lines using `std.json.parseFromSlice(..., .{ .ignore_unknown_fields = true })` so it is 100% compatible with real `src/receipt.zig` output (including `v`, `mode`, `prev_hash`, `hash`, `argv`, `decision`, `reason`, `seq`, `timestamp_ms`, `cwd`, `exit_code`)!
     - Retries partial unterminated lines without losing bytes.
     - Handles file truncation cleanly (resets `receipt_offset = 0`).
     - Formats `argv_preview` cleanly (max 64 UTF-8 bytes) and stores first 12 hex chars of `hash` in `hash_short`.
   - `pub fn totalRssMib(cards: []const PaneCard) u64`
   - `pub fn totalDenied(cards: []const PaneCard) u64`
   - `pub fn scroll(self: *HudState, delta: i32) void`
3. **Drawer Emission & Hit-Testing**:
   - `pub fn emitDrawer(allocator: std.mem.Allocator, batch: *gl_renderer.RenderBatch, texts: *std.ArrayList(HudText), drawer_rect: types.RectPx, cards: []const PaneCard, state: *HudState, theme: *const types.ThemeColors, metrics: types.CellMetrics) !void`
   - No-op if `drawer_rect.w <= 0 or drawer_rect.h <= 0`.
   - Renders:
     - Drawer background + 1px left border + header `"AGENT HUD"` with `[X]` close button and aggregate RAM summary (`"3 panes · 142M"`).
     - Prominent red alert banner when any pane has `has_alert` or `total_denied > 0`, with `[Clear]` button.
     - Per-pane cards (clickable to focus that pane!) showing shield badge (`RO`/`SAFE`/`DEV`), title, activity, RSS, ok/deny counts, and a highlighted `[Undo N]` button whenever the focused pane has `trash_count > 0`.
     - Reverse-chronological (newest first) live SHA-256 receipt feed showing `[OK]` (green) or `[DENY]` (red), short hash, and `argv_preview` / `reason`.
   - `pub fn hitTest(state: *const HudState, drawer_rect: types.RectPx, cards: []const PaneCard, metrics: types.CellMetrics, x_px: i32, y_px: i32) HudHitTarget`

## Required Unit Tests (all must pass with `std.testing.allocator`, 0 memory leaks)
1. `tailReceipts` parses real `src/receipt.zig` JSONL schema (with `v`, `mode`, `prev_hash`, `hash`) incrementally, handles partial lines, and counts `allow` + `deny` accurately.
2. Bounded ring eviction: feeding 80 receipts caps `state.receipts.items.len` at `64`, keeping the newest 64 (`seq 16..79`) with 0 leaks.
3. `totalRssMib` and `totalDenied` aggregate across multiple `PaneCard`s cleanly.
4. `emitDrawer` renders header, red alert banner, pane cards, undo button, and newest-first receipts, and `hitTest` hits `close_btn`, `undo_trash_btn`, `clear_alert_btn`, and `pane_card` accurately with 0 leaks.

## Definition of Done
- `zig fmt src/ui/agent_hud.zig`
- `zig test src/ui/agent_hud.zig -j1` passes 100% with 0 leaks.
- Commit ONLY `src/ui/agent_hud.zig` with a clear commit message.
