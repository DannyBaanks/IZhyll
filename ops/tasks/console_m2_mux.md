# Wave 6 (M2) Task: `src/term/mux.zig` — Zero-Top-Tabs Workspace & Binary Split Multiplexer

## Objective
Implement `src/term/mux.zig` in Zig 0.16.0: the workspace manager and binary split layout tree for IZhyll Console (designed for vertical sidebar / bottom-rail UI without top tabs, with independent `PaneSecurityProfile` per pane).
Read `src/term/contracts.zig` and `docs/CONSOLE_SPEC.md` first.

## Scope & Strict Ownership
- Create ONLY `src/term/mux.zig`. Do NOT modify any other file.
- Import ONLY `"std"` and `"contracts.zig"` (no `../` imports!).
- Must compile and pass standalone with `zig test src/term/mux.zig -j1` (no `-lc`).

## Required Public API

```zig
pub const Error = error{
    WorkspaceNotFound,
    PaneNotFound,
    CannotCloseLastWorkspace,
    InvalidSplitRatio,
    OutOfMemory,
};

pub const SplitAxis = enum {
    /// Left | Right (vertical divider)
    vertical,
    /// Top / Bottom (horizontal divider)
    horizontal,
};

pub const Direction = enum { left, right, up, down };

pub const Rect = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
};

pub const PaneLayout = struct {
    pane_id: u32,
    rect: Rect,
    focused: bool,
};

pub const PaneMeta = struct {
    id: u32,
    title: []u8,
    security: contracts.PaneSecurityProfile,
    alive: bool = true,
    exit_code: ?u8 = null,
    unread_alert: bool = false,
};

pub const WorkspaceSummary = struct {
    id: u32,
    name: []const u8,
    pane_count: usize,
    active: bool,
    has_alert: bool,
    focused_mode: contracts.SecurityMode,
    focused_agent: contracts.AgentKind,
};

pub const Mux = struct {
    allocator: std.mem.Allocator,
    ...

    pub fn init(allocator: std.mem.Allocator, initial_name: []const u8, initial_security: contracts.PaneSecurityProfile) !Mux
    pub fn deinit(self: *Mux) void

    // Workspaces (rendered in vertical sidebar / bottom bar — no top tabs)
    pub fn createWorkspace(self: *Mux, name: []const u8, security: contracts.PaneSecurityProfile) !struct { workspace_id: u32, pane_id: u32 }
    pub fn switchWorkspace(self: *Mux, workspace_id: u32) Error!void
    pub fn nextWorkspace(self: *Mux) void
    pub fn prevWorkspace(self: *Mux) void
    pub fn closeWorkspace(self: *Mux, workspace_id: u32) Error!void
    pub fn activeWorkspaceId(self: *const Mux) u32
    pub fn activePaneId(self: *const Mux) u32
    pub fn listWorkspaces(self: *const Mux, allocator: std.mem.Allocator) ![]WorkspaceSummary

    // Binary splits & pane navigation within active workspace
    pub fn splitFocused(self: *Mux, axis: SplitAxis, ratio: f32, security: contracts.PaneSecurityProfile) Error!u32
    pub fn closePane(self: *Mux, pane_id: u32) Error!bool // returns true if workspace became empty & was closed/replaced
    pub fn focusPane(self: *Mux, pane_id: u32) Error!void
    pub fn focusDirection(self: *Mux, viewport: Rect, gap: u16, dir: Direction) !bool
    pub fn resizeFocusedSplit(self: *Mux, delta_ratio: f32) Error!void // clamps ratio to [0.15, 0.85]
    pub fn toggleZoom(self: *Mux) void
    pub fn isZoomed(self: *const Mux) bool

    // Pane metadata & layout computation
    pub fn paneMeta(self: *Mux, pane_id: u32) ?*PaneMeta
    pub fn setPaneTitle(self: *Mux, pane_id: u32, title: []const u8) !void
    pub fn computeLayout(self: *const Mux, viewport: Rect, gap: u16, allocator: std.mem.Allocator) ![]PaneLayout
};
```

### Layout & Behavior Invariants
- `computeLayout`:
  - When `isZoomed()` is true, returns a single `PaneLayout` for `activePaneId()` covering the full `viewport`!
  - Otherwise recursively divides `viewport` along each split node's `axis` and `ratio`, leaving `gap` pixels/cells between sibling rects (never underflowing `u16` on tiny viewports!).
- `focusDirection`: computes current `PaneLayout`s and moves focus to the closest adjacent pane in `dir` (overlapping on the perpendicular axis, shortest distance in `dir`).
- `closePane`: when closing a leaf inside a split, promotes its sibling node to replace the parent split and focuses a valid pane inside the promoted sibling! If closing the last pane of a workspace when other workspaces exist, removes that workspace and activates a neighbor.
- Every pane owns its own duplicated `workspace_root` / `receipts_path` strings cleanly (or copies them) so `Mux.deinit` frees everything with ZERO leaks!

## Required Standalone Tests (`zig test src/term/mux.zig -j1`)
1. Init creates workspace 1 + pane 1 with fail-closed `.readonly` profile; `computeLayout` fills full viewport.
2. Split vertical + horizontal (3 panes): verify non-overlapping `Rect`s with `gap`, independent `PaneSecurityProfile` per pane (`readonly`, `workspace_safe`, `workspace_dev`).
3. Geometric `focusDirection` (`left`, `right`, `up`, `down`) navigates deterministically across a 3-pane layout.
4. `resizeFocusedSplit` clamps within `[0.15, 0.85]` and updates computed `Rect`s.
5. `toggleZoom` expands focused pane to full `viewport` and restores split on second toggle.
6. `closePane` promotes sibling cleanly without memory leaks; closing last pane of a multi-workspace mux removes that workspace and switches focus cleanly.
7. Multi-workspace `createWorkspace`, `nextWorkspace`, `prevWorkspace`, `listWorkspaces` summaries.

## Verification & Commit
Run:
```sh
zig fmt src/term/mux.zig
zig test src/term/mux.zig -j1
git add src/term/mux.zig
git commit -m "Add zero-top-tabs workspace and binary split mux (src/term/mux.zig)" -- src/term/mux.zig
```
Report commit SHA and test results, then stop.
