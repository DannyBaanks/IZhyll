# Task: Console M4 — Hot-Reloadable Zero-Top-Tabs UI Config (`src/ui/config.zig`)

## Ownership & Scope
- You may ONLY create/edit `src/ui/config.zig`.
- Do NOT touch any other file.
- Import ONLY `std` and `@import("types.zig")` (do NOT `@import("../...")` so standalone `zig test` works cleanly).

## Environment & Build Command
Zig 0.16.0 on Ubuntu 24.04. Pure Zig, zero C/SDL/GL dependencies!
Test your file with:
```sh
zig test src/ui/config.zig -j1
```

## Requirements
Implement the hot-reloadable configuration system for IZhyll Console (`~/.config/izhyll/ui.json`) in `src/ui/config.zig`:

1. **Types & Defaults**:
   - `pub const TabPosition = enum { sidebar_left, sidebar_right, bottom, hidden };` (NO top tabs!)
   - `pub const SecurityModeName = enum { readonly, workspace_safe, workspace_dev };`
   - `pub const AgentPreset = struct { name: []u8, label: []u8, mode: SecurityModeName, safe_delete: bool, argv: [][]u8 };`
   - `pub const UiConfig = struct {`
     - `tab_position: TabPosition = .sidebar_left,`
     - `sidebar_width_px: u16 = 220,`
     - `status_bar_bottom: bool = true,`
     - `agent_hud_open: bool = false,`
     - `theme_name: []u8,` (default `"midnight"`)
     - `font_family: []u8,` (default `"DejaVu Sans Mono"`)
     - `font_size_pt: u16 = 12,`
     - `opacity: f32 = 1.0,`
     - `scrollback_lines: u32 = 10_000,`
     - `presets: []AgentPreset,`
     - `pub fn initDefault(allocator: std.mem.Allocator) !UiConfig`
     - `pub fn deinit(self: *UiConfig, allocator: std.mem.Allocator) void`
   - `};`
   - Default built-in `presets` in `initDefault` include: `shell-ro` (`readonly`), `shell-dev` (`workspace_dev`, `safe_delete=true`), `codex` (`workspace_dev`, `safe_delete=true`), `agy` (`workspace_dev`, `safe_delete=true`), `claude` (`workspace_safe`, `safe_delete=false`).
2. **Curated Theme Resolver (`resolveTheme`)**:
   - `pub fn resolveTheme(name: []const u8) types.ThemeColors`
   - Supports at least 5 distinct palettes (case-insensitive):
     - `"midnight"` (default dark GitHub-style `#0D1117` / `#E0FF4F` / `#614EFA`)
     - `"nebius"` (deep `#052B42` bg, `#E0FF4F` lime cursor, `#614EFA` periwinkle accent)
     - `"nord"` (`#2E3440` bg, `#88C0D0` cursor, `#81A1C1` accent)
     - `"gruvbox"` (`#282828` bg, `#FABD2F` cursor, `#FE8019` accent)
     - `"paper"` (high-contrast light theme: `#F7F7F5` bg, `#1F2328` fg, `#0969DA` accent)
   - Unknown theme names gracefully return `"midnight"`.
3. **Strict-Safe JSON Parser (`parseConfigJson`)**:
   - `pub fn parseConfigJson(allocator: std.mem.Allocator, json_bytes: []const u8) !UiConfig`
   - Uses `std.json.parseFromSlice(..., .{ .ignore_unknown_fields = true })`.
   - Clamps numeric fields to safe bounds: `sidebar_width_px` in `[140, 420]`, `font_size_pt` in `[8, 32]`, `opacity` in `[0.5, 1.0]` (NaN/Inf -> `1.0`), `scrollback_lines` in `[200, 100_000]`.
   - Parses `tab_position` strings `"sidebar_left"`, `"sidebar_right"`, `"bottom"`, `"hidden"` (any unknown/invalid string like `"top"` falls back to `.sidebar_left`).
   - Preserves default presets if `"presets"` is omitted in JSON.
4. **Hot-Reload File Watcher (`ConfigWatcher`)**:
   - Uses raw `std.os.linux.statx` / `open` / `read` (no libc needed!).
   - `pub fn init(allocator: std.mem.Allocator, path: []const u8) !ConfigWatcher` (loads file if present, otherwise `UiConfig.initDefault`).
   - `pub fn deinit(self: *ConfigWatcher) void`
   - `pub fn pollReload(self: *ConfigWatcher) bool`:
     - Stats `self.path`; if missing or unchanged (`mtime.sec`, `mtime.nsec`, `size`), returns `false`.
     - If changed, reads file (capped at 512 KiB) and parses via `parseConfigJson`.
     - On valid JSON: replaces `self.config` (freeing old), updates cached stat metadata, returns `true`.
     - On invalid JSON (e.g. user mid-edit): keeps previous valid `self.config` intact and returns `false` (NEVER crashes or wipes config!).
   - `pub fn defaultConfigPath(allocator: std.mem.Allocator, home_dir: []const u8) ![]u8` → `"{home_dir}/.config/izhyll/ui.json"`.

## Required Unit Tests (all must pass with `std.testing.allocator`, 0 memory leaks)
1. `UiConfig.initDefault` sets `.sidebar_left`, `status_bar_bottom = true`, 5 default presets, and cleans up with 0 leaks.
2. `resolveTheme` returns distinct colors for `"midnight"`, `"nebius"`, `"nord"`, `"gruvbox"`, `"paper"` and falls back cleanly on unknown names.
3. `parseConfigJson` parses partial JSON with unknown fields, clamps out-of-range values (`sidebar_width_px: 9999`, `font_size_pt: 2`, `opacity: 0.1`), and rejects `"tab_position": "top"` back to `.sidebar_left`.
4. `ConfigWatcher` detects real file edits on disk (switching `sidebar_left` → `bottom` → `hidden`), returns `false` when unchanged, and preserves the last valid config when corrupted JSON is written to disk.

## Definition of Done
- `zig fmt src/ui/config.zig`
- `zig test src/ui/config.zig -j1` passes 100% with 0 leaks.
- Commit ONLY `src/ui/config.zig` with a clear commit message.
