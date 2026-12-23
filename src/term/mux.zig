const std = @import("std");
const contracts = @import("contracts.zig");

pub const Error = error{
    WorkspaceNotFound,
    PaneNotFound,
    CannotCloseLastWorkspace,
    InvalidSplitRatio,
    OutOfMemory,
};

pub const SplitAxis = enum { vertical, horizontal };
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

const Node = union(enum) {
    leaf: u32,
    split: struct {
        axis: SplitAxis,
        ratio: f32,
        first: *Node,
        second: *Node,
    },
};

const Workspace = struct {
    id: u32,
    name: []u8,
    root: *Node,
    panes: std.ArrayList(PaneMeta) = .empty,
    active_pane_id: u32,

    fn deinit(self: *Workspace, allocator: std.mem.Allocator) void {
        destroyNode(allocator, self.root);
        for (self.panes.items) |*pane| deinitPane(allocator, pane);
        self.panes.deinit(allocator);
        allocator.free(self.name);
    }
};

pub const Mux = struct {
    allocator: std.mem.Allocator,
    workspaces: std.ArrayList(Workspace) = .empty,
    active_workspace_id: u32,
    next_workspace_id: u32 = 2,
    next_pane_id: u32 = 2,
    zoomed: bool = false,

    pub fn init(allocator: std.mem.Allocator, initial_name: []const u8, initial_security: contracts.PaneSecurityProfile) !Mux {
        const name = try allocator.dupe(u8, initial_name);
        errdefer allocator.free(name);
        const security = try duplicateSecurity(allocator, initial_security);
        errdefer deinitSecurity(allocator, security);
        const title = try allocator.dupe(u8, "Terminal");
        errdefer allocator.free(title);
        const root = try allocator.create(Node);
        errdefer allocator.destroy(root);
        root.* = .{ .leaf = 1 };
        const pane = PaneMeta{ .id = 1, .title = title, .security = security };
        var workspace = Workspace{ .id = 1, .name = name, .root = root, .active_pane_id = 1 };
        errdefer workspace.panes.deinit(allocator);
        try workspace.panes.append(allocator, pane);
        var mux = Mux{ .allocator = allocator, .active_workspace_id = 1 };
        errdefer mux.workspaces.deinit(allocator);
        try mux.workspaces.append(allocator, workspace);
        return mux;
    }

    pub fn deinit(self: *Mux) void {
        for (self.workspaces.items) |*workspace| workspace.deinit(self.allocator);
        self.workspaces.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn createWorkspace(self: *Mux, name: []const u8, security: contracts.PaneSecurityProfile) !struct { workspace_id: u32, pane_id: u32 } {
        const workspace_id = self.takeWorkspaceId();
        const pane_id = self.takePaneId();
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const owned_security = try duplicateSecurity(self.allocator, security);
        errdefer deinitSecurity(self.allocator, owned_security);
        const title = try self.allocator.dupe(u8, "Terminal");
        errdefer self.allocator.free(title);
        const root = try self.allocator.create(Node);
        errdefer self.allocator.destroy(root);
        root.* = .{ .leaf = pane_id };
        var workspace = Workspace{ .id = workspace_id, .name = owned_name, .root = root, .active_pane_id = pane_id };
        errdefer workspace.panes.deinit(self.allocator);
        try workspace.panes.append(self.allocator, .{ .id = pane_id, .title = title, .security = owned_security });
        try self.workspaces.append(self.allocator, workspace);
        self.active_workspace_id = workspace_id;
        self.zoomed = false;
        return .{ .workspace_id = workspace_id, .pane_id = pane_id };
    }

    pub fn switchWorkspace(self: *Mux, workspace_id: u32) Error!void {
        if (self.workspaceIndex(workspace_id) == null) return error.WorkspaceNotFound;
        self.active_workspace_id = workspace_id;
        self.zoomed = false;
    }

    pub fn nextWorkspace(self: *Mux) void {
        if (self.workspaces.items.len < 2) return;
        const index = self.workspaceIndex(self.active_workspace_id) orelse 0;
        self.active_workspace_id = self.workspaces.items[(index + 1) % self.workspaces.items.len].id;
        self.zoomed = false;
    }

    pub fn prevWorkspace(self: *Mux) void {
        if (self.workspaces.items.len < 2) return;
        const index = self.workspaceIndex(self.active_workspace_id) orelse 0;
        self.active_workspace_id = self.workspaces.items[(index + self.workspaces.items.len - 1) % self.workspaces.items.len].id;
        self.zoomed = false;
    }

    pub fn closeWorkspace(self: *Mux, workspace_id: u32) Error!void {
        const index = self.workspaceIndex(workspace_id) orelse return error.WorkspaceNotFound;
        if (self.workspaces.items.len <= 1) return error.CannotCloseLastWorkspace;
        const was_active = self.active_workspace_id == workspace_id;
        self.workspaces.items[index].deinit(self.allocator);
        _ = self.workspaces.orderedRemove(index);
        if (was_active) {
            const replacement_index = @min(index, self.workspaces.items.len - 1);
            self.active_workspace_id = self.workspaces.items[replacement_index].id;
        }
        self.zoomed = false;
    }

    pub fn activeWorkspaceId(self: *const Mux) u32 {
        return self.active_workspace_id;
    }

    pub fn activePaneId(self: *const Mux) u32 {
        const workspace = self.activeWorkspace() orelse unreachable;
        return workspace.active_pane_id;
    }

    pub fn listWorkspaces(self: *const Mux, allocator: std.mem.Allocator) ![]WorkspaceSummary {
        const result = try allocator.alloc(WorkspaceSummary, self.workspaces.items.len);
        errdefer allocator.free(result);
        for (self.workspaces.items, 0..) |workspace, i| {
            const focused = findPaneConst(&workspace, workspace.active_pane_id) orelse unreachable;
            var has_alert = false;
            for (workspace.panes.items) |pane| has_alert = has_alert or pane.unread_alert;
            result[i] = .{
                .id = workspace.id,
                .name = workspace.name,
                .pane_count = workspace.panes.items.len,
                .active = workspace.id == self.active_workspace_id,
                .has_alert = has_alert,
                .focused_mode = focused.security.mode,
                .focused_agent = focused.security.agent_kind,
            };
        }
        return result;
    }

    pub fn splitFocused(self: *Mux, axis: SplitAxis, ratio: f32, security: contracts.PaneSecurityProfile) Error!u32 {
        if (!std.math.isFinite(ratio) or ratio <= 0 or ratio >= 1) return error.InvalidSplitRatio;
        const workspace = self.activeWorkspaceMut() orelse unreachable;
        const old_id = workspace.active_pane_id;
        const location = findNodeLocation(&workspace.root, old_id) orelse return error.PaneNotFound;
        const pane_id = self.takePaneId();
        const owned_security = duplicateSecurity(self.allocator, security) catch return error.OutOfMemory;
        errdefer deinitSecurity(self.allocator, owned_security);
        const title = self.allocator.dupe(u8, "Terminal") catch return error.OutOfMemory;
        errdefer self.allocator.free(title);
        const new_leaf = self.allocator.create(Node) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(new_leaf);
        new_leaf.* = .{ .leaf = pane_id };
        const parent = self.allocator.create(Node) catch return error.OutOfMemory;
        errdefer self.allocator.destroy(parent);
        parent.* = .{ .split = .{ .axis = axis, .ratio = ratio, .first = location.node, .second = new_leaf } };
        workspace.panes.append(self.allocator, .{ .id = pane_id, .title = title, .security = owned_security }) catch return error.OutOfMemory;
        location.ptr.* = parent;
        workspace.active_pane_id = pane_id;
        return pane_id;
    }

    pub fn closePane(self: *Mux, pane_id: u32) Error!bool {
        var workspace_index: ?usize = null;
        var pane_index_opt: ?usize = null;
        for (self.workspaces.items, 0..) |*ws, wi| {
            if (paneIndex(ws, pane_id)) |pi| {
                workspace_index = wi;
                pane_index_opt = pi;
                break;
            }
        }
        const wi = workspace_index orelse return error.PaneNotFound;
        var workspace = &self.workspaces.items[wi];
        const pane_index = pane_index_opt.?;
        if (workspace.panes.items.len == 1) {
            if (self.workspaces.items.len > 1) {
                try self.closeWorkspace(workspace.id);
                return true;
            }
            const old = workspace.panes.items[pane_index];
            const new_id = self.takePaneId();
            const new_security = duplicateSecurity(self.allocator, old.security) catch return error.OutOfMemory;
            errdefer deinitSecurity(self.allocator, new_security);
            const title = self.allocator.dupe(u8, "Terminal") catch return error.OutOfMemory;
            errdefer self.allocator.free(title);
            const new_root = self.allocator.create(Node) catch return error.OutOfMemory;
            errdefer self.allocator.destroy(new_root);
            new_root.* = .{ .leaf = new_id };
            destroyNode(self.allocator, workspace.root);
            workspace.root = new_root;
            deinitPane(self.allocator, &workspace.panes.items[pane_index]);
            workspace.panes.items[pane_index] = .{ .id = new_id, .title = title, .security = new_security };
            workspace.active_pane_id = new_id;
            self.zoomed = false;
            return true;
        }
        const result = removeNode(self.allocator, workspace.root, pane_id);
        if (!result.removed) return error.PaneNotFound;
        workspace.root = result.node orelse unreachable;
        deinitPane(self.allocator, &workspace.panes.items[pane_index]);
        _ = workspace.panes.orderedRemove(pane_index);
        if (workspace.active_pane_id == pane_id) workspace.active_pane_id = firstPaneId(workspace.root);
        self.zoomed = false;
        return false;
    }

    pub fn focusPane(self: *Mux, pane_id: u32) Error!void {
        const workspace = self.activeWorkspaceMut() orelse unreachable;
        if (paneIndex(workspace, pane_id) == null) return error.PaneNotFound;
        workspace.active_pane_id = pane_id;
    }

    /// Focuses a pane wherever it is, bringing its workspace to the front.
    pub fn showPane(self: *Mux, pane_id: u32) Error!void {
        for (self.workspaces.items) |*workspace| {
            if (paneIndex(workspace, pane_id) == null) continue;
            if (workspace.id != self.active_workspace_id) try self.switchWorkspace(workspace.id);
            workspace.active_pane_id = pane_id;
            return;
        }
        return error.PaneNotFound;
    }

    pub fn focusDirection(self: *Mux, viewport: Rect, gap: u16, dir: Direction) !bool {
        const allocator = self.allocator;
        const layouts = try self.computeLayout(viewport, gap, allocator);
        defer allocator.free(layouts);
        const current_id = self.activePaneId();
        var current: ?Rect = null;
        for (layouts) |layout| if (layout.pane_id == current_id) {
            current = layout.rect;
            break;
        };
        const from = current orelse return false;
        var best_id: ?u32 = null;
        var best_distance: u32 = std.math.maxInt(u32);
        for (layouts) |candidate| {
            if (candidate.pane_id == current_id or !overlapsPerpendicular(from, candidate.rect, dir)) continue;
            const distance = switch (dir) {
                .left => if (rectRight(candidate.rect) <= from.x) @as(u32, from.x) - rectRight(candidate.rect) else continue,
                .right => if (rectRight(from) <= candidate.rect.x) @as(u32, candidate.rect.x) - rectRight(from) else continue,
                .up => if (rectBottom(candidate.rect) <= from.y) @as(u32, from.y) - rectBottom(candidate.rect) else continue,
                .down => if (rectBottom(from) <= candidate.rect.y) @as(u32, candidate.rect.y) - rectBottom(from) else continue,
            };
            if (distance < best_distance) {
                best_distance = distance;
                best_id = candidate.pane_id;
            }
        }
        if (best_id) |id| {
            try self.focusPane(id);
            return true;
        }
        return false;
    }

    pub fn resizeFocusedSplit(self: *Mux, delta_ratio: f32) Error!void {
        if (!std.math.isFinite(delta_ratio)) return error.InvalidSplitRatio;
        const workspace = self.activeWorkspace() orelse unreachable;
        const found = findFocusedSplit(workspace.root, workspace.active_pane_id) orelse return error.PaneNotFound;
        const split = &found.node.split;
        const signed_delta = if (found.in_first) delta_ratio else -delta_ratio;
        split.ratio = @max(0.15, @min(0.85, split.ratio + signed_delta));
    }

    pub fn toggleZoom(self: *Mux) void {
        self.zoomed = !self.zoomed;
    }

    pub fn isZoomed(self: *const Mux) bool {
        return self.zoomed;
    }

    pub fn paneMeta(self: *Mux, pane_id: u32) ?*PaneMeta {
        for (self.workspaces.items) |*workspace| {
            if (paneIndex(workspace, pane_id)) |index| return &workspace.panes.items[index];
        }
        return null;
    }

    pub fn setPaneSecurity(self: *Mux, pane_id: u32, security: contracts.PaneSecurityProfile) !void {
        const pane = self.paneMeta(pane_id) orelse return error.PaneNotFound;
        const owned = try duplicateSecurity(self.allocator, security);
        deinitSecurity(self.allocator, pane.security);
        pane.security = owned;
    }

    pub fn setPaneTitle(self: *Mux, pane_id: u32, title: []const u8) !void {
        const pane = self.paneMeta(pane_id) orelse return error.PaneNotFound;
        const owned = try self.allocator.dupe(u8, title);
        self.allocator.free(pane.title);
        pane.title = owned;
    }

    pub fn computeLayout(self: *const Mux, viewport: Rect, gap: u16, allocator: std.mem.Allocator) ![]PaneLayout {
        const workspace = self.activeWorkspace() orelse unreachable;
        const count: usize = if (self.zoomed) 1 else workspace.panes.items.len;
        const layouts = try allocator.alloc(PaneLayout, count);
        var index: usize = 0;
        if (self.zoomed) {
            layouts[0] = .{ .pane_id = workspace.active_pane_id, .rect = viewport, .focused = true };
            return layouts;
        }
        fillLayouts(workspace.root, viewport, gap, workspace.active_pane_id, layouts, &index);
        return layouts;
    }

    fn activeWorkspace(self: *const Mux) ?*const Workspace {
        const index = self.workspaceIndex(self.active_workspace_id) orelse return null;
        return &self.workspaces.items[index];
    }

    fn activeWorkspaceMut(self: *Mux) ?*Workspace {
        const index = self.workspaceIndex(self.active_workspace_id) orelse return null;
        return &self.workspaces.items[index];
    }

    fn workspaceIndex(self: *const Mux, id: u32) ?usize {
        for (self.workspaces.items, 0..) |workspace, i| if (workspace.id == id) return i;
        return null;
    }

    fn takeWorkspaceId(self: *Mux) u32 {
        const id = self.next_workspace_id;
        self.next_workspace_id +%= 1;
        if (self.next_workspace_id == 0) self.next_workspace_id = 1;
        return id;
    }

    fn takePaneId(self: *Mux) u32 {
        const id = self.next_pane_id;
        self.next_pane_id +%= 1;
        if (self.next_pane_id == 0) self.next_pane_id = 1;
        return id;
    }
};

const NodeLocation = struct { ptr: **Node, node: *Node };
const FocusedSplit = struct { node: *Node, in_first: bool };
const RemoveResult = struct { node: ?*Node, removed: bool };

fn duplicateSecurity(allocator: std.mem.Allocator, security: contracts.PaneSecurityProfile) !contracts.PaneSecurityProfile {
    const root = try allocator.dupe(u8, security.workspace_root);
    errdefer allocator.free(root);
    const receipts = if (security.receipts_path) |path| try allocator.dupe(u8, path) else null;
    return .{
        .mode = security.mode,
        .safe_delete = security.safe_delete,
        .workspace_root = root,
        .agent_kind = security.agent_kind,
        .receipts_path = receipts,
    };
}

fn deinitSecurity(allocator: std.mem.Allocator, security: contracts.PaneSecurityProfile) void {
    allocator.free(security.workspace_root);
    if (security.receipts_path) |path| allocator.free(path);
}

fn deinitPane(allocator: std.mem.Allocator, pane: *PaneMeta) void {
    allocator.free(pane.title);
    deinitSecurity(allocator, pane.security);
}

fn destroyNode(allocator: std.mem.Allocator, node: *Node) void {
    switch (node.*) {
        .leaf => {},
        .split => |split| {
            destroyNode(allocator, split.first);
            destroyNode(allocator, split.second);
        },
    }
    allocator.destroy(node);
}

fn paneIndex(workspace: *const Workspace, id: u32) ?usize {
    for (workspace.panes.items, 0..) |pane, i| if (pane.id == id) return i;
    return null;
}

fn findPaneConst(workspace: *const Workspace, id: u32) ?*const PaneMeta {
    const index = paneIndex(workspace, id) orelse return null;
    return &workspace.panes.items[index];
}

fn findNodeLocation(ptr: **Node, pane_id: u32) ?NodeLocation {
    const node = ptr.*;
    switch (node.*) {
        .leaf => |id| return if (id == pane_id) .{ .ptr = ptr, .node = node } else null,
        .split => {
            return findNodeLocation(&node.split.first, pane_id) orelse findNodeLocation(&node.split.second, pane_id);
        },
    }
}

fn removeNode(allocator: std.mem.Allocator, node: *Node, pane_id: u32) RemoveResult {
    switch (node.*) {
        .leaf => |id| {
            if (id != pane_id) return .{ .node = node, .removed = false };
            allocator.destroy(node);
            return .{ .node = null, .removed = true };
        },
        .split => |*split| {
            const first_result = removeNode(allocator, split.first, pane_id);
            if (first_result.removed) {
                if (first_result.node) |replacement| {
                    split.first = replacement;
                    return .{ .node = node, .removed = true };
                }
                const sibling = split.second;
                allocator.destroy(node);
                return .{ .node = sibling, .removed = true };
            }
            const second_result = removeNode(allocator, split.second, pane_id);
            if (!second_result.removed) return .{ .node = node, .removed = false };
            if (second_result.node) |replacement| {
                split.second = replacement;
                return .{ .node = node, .removed = true };
            }
            const sibling = split.first;
            allocator.destroy(node);
            return .{ .node = sibling, .removed = true };
        },
    }
}

fn firstPaneId(node: *const Node) u32 {
    return switch (node.*) {
        .leaf => |id| id,
        .split => |split| firstPaneId(split.first),
    };
}

fn findFocusedSplit(node: *Node, pane_id: u32) ?FocusedSplit {
    return switch (node.*) {
        .leaf => null,
        .split => |split_value| blk: {
            var split_node = node;
            const split = &split_node.split;
            if (containsPane(split.first, pane_id)) {
                break :blk findFocusedSplit(split.first, pane_id) orelse FocusedSplit{ .node = split_node, .in_first = true };
            }
            if (containsPane(split.second, pane_id)) {
                break :blk findFocusedSplit(split.second, pane_id) orelse FocusedSplit{ .node = split_node, .in_first = false };
            }
            _ = split_value;
            break :blk null;
        },
    };
}

fn containsPane(node: *const Node, pane_id: u32) bool {
    return switch (node.*) {
        .leaf => |id| id == pane_id,
        .split => |split| containsPane(split.first, pane_id) or containsPane(split.second, pane_id),
    };
}

fn fillLayouts(node: *const Node, rect: Rect, gap: u16, focused_id: u32, layouts: []PaneLayout, index: *usize) void {
    switch (node.*) {
        .leaf => |pane_id| {
            layouts[index.*] = .{ .pane_id = pane_id, .rect = rect, .focused = pane_id == focused_id };
            index.* += 1;
        },
        .split => |split| {
            if (split.axis == .vertical) {
                const actual_gap = @min(gap, rect.w);
                const available = rect.w - actual_gap;
                const first_width = ratioExtent(available, split.ratio);
                const second_width = available - first_width;
                const second_x = addU16(rect.x, addU16(first_width, actual_gap));
                fillLayouts(split.first, .{ .x = rect.x, .y = rect.y, .w = first_width, .h = rect.h }, gap, focused_id, layouts, index);
                fillLayouts(split.second, .{ .x = second_x, .y = rect.y, .w = second_width, .h = rect.h }, gap, focused_id, layouts, index);
            } else {
                const actual_gap = @min(gap, rect.h);
                const available = rect.h - actual_gap;
                const first_height = ratioExtent(available, split.ratio);
                const second_height = available - first_height;
                const second_y = addU16(rect.y, addU16(first_height, actual_gap));
                fillLayouts(split.first, .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = first_height }, gap, focused_id, layouts, index);
                fillLayouts(split.second, .{ .x = rect.x, .y = second_y, .w = rect.w, .h = second_height }, gap, focused_id, layouts, index);
            }
        },
    }
}

fn ratioExtent(extent: u16, ratio: f32) u16 {
    const value = @as(f32, @floatFromInt(extent)) * ratio;
    return @min(extent, @as(u16, @intFromFloat(@floor(value))));
}

fn addU16(a: u16, b: u16) u16 {
    return @intCast(@min(@as(u32, a) + b, std.math.maxInt(u16)));
}

fn rectRight(rect: Rect) u32 {
    return @as(u32, rect.x) + rect.w;
}

fn rectBottom(rect: Rect) u32 {
    return @as(u32, rect.y) + rect.h;
}

fn overlapsPerpendicular(a: Rect, b: Rect, dir: Direction) bool {
    return switch (dir) {
        .left, .right => @as(u32, a.y) < rectBottom(b) and @as(u32, b.y) < rectBottom(a),
        .up, .down => @as(u32, a.x) < rectRight(b) and @as(u32, b.x) < rectRight(a),
    };
}

test "initial workspace and readonly pane fill viewport" {
    var mux = try Mux.init(std.testing.allocator, "Main", .{});
    defer mux.deinit();
    try std.testing.expectEqual(@as(u32, 1), mux.activeWorkspaceId());
    try std.testing.expectEqual(@as(u32, 1), mux.activePaneId());
    try std.testing.expectEqual(contracts.SecurityMode.readonly, mux.paneMeta(1).?.security.mode);
    const layouts = try mux.computeLayout(.{ .x = 5, .y = 8, .w = 90, .h = 40 }, 1, std.testing.allocator);
    defer std.testing.allocator.free(layouts);
    try std.testing.expectEqual(@as(usize, 1), layouts.len);
    try std.testing.expectEqual(Rect{ .x = 5, .y = 8, .w = 90, .h = 40 }, layouts[0].rect);
    try std.testing.expect(layouts[0].focused);
}

test "binary splits keep gaps and independent security profiles" {
    var mux = try Mux.init(std.testing.allocator, "Main", .{ .workspace_root = "/ro" });
    defer mux.deinit();
    const second = try mux.splitFocused(.vertical, 0.5, .{ .mode = .workspace_safe, .workspace_root = "/safe" });
    const third = try mux.splitFocused(.horizontal, 0.5, .{ .mode = .workspace_dev, .workspace_root = "/dev" });
    try std.testing.expectEqual(contracts.SecurityMode.readonly, mux.paneMeta(1).?.security.mode);
    try std.testing.expectEqual(contracts.SecurityMode.workspace_safe, mux.paneMeta(second).?.security.mode);
    try std.testing.expectEqual(contracts.SecurityMode.workspace_dev, mux.paneMeta(third).?.security.mode);
    const layouts = try mux.computeLayout(.{ .x = 0, .y = 0, .w = 101, .h = 81 }, 3, std.testing.allocator);
    defer std.testing.allocator.free(layouts);
    try std.testing.expectEqual(@as(usize, 3), layouts.len);
    for (layouts, 0..) |a, i| for (layouts[i + 1 ..]) |b| {
        try std.testing.expect(!rectanglesOverlap(a.rect, b.rect));
    };
    try std.testing.expectEqual(@as(u16, 3), layouts[1].rect.x - layouts[0].rect.w);
}

fn rectanglesOverlap(a: Rect, b: Rect) bool {
    return @as(u32, a.x) < rectRight(b) and @as(u32, b.x) < rectRight(a) and @as(u32, a.y) < rectBottom(b) and @as(u32, b.y) < rectBottom(a);
}

test "directional focus follows adjacent split geometry" {
    var mux = try Mux.init(std.testing.allocator, "Main", .{});
    defer mux.deinit();
    const right = try mux.splitFocused(.vertical, 0.5, .{});
    const bottom = try mux.splitFocused(.horizontal, 0.5, .{});
    try std.testing.expect(try mux.focusDirection(.{ .x = 0, .y = 0, .w = 120, .h = 80 }, 2, .left));
    try std.testing.expectEqual(@as(u32, 1), mux.activePaneId());
    try std.testing.expect(try mux.focusDirection(.{ .x = 0, .y = 0, .w = 120, .h = 80 }, 2, .right));
    try std.testing.expectEqual(right, mux.activePaneId());
    try std.testing.expect(try mux.focusDirection(.{ .x = 0, .y = 0, .w = 120, .h = 80 }, 2, .down));
    try std.testing.expectEqual(bottom, mux.activePaneId());
    try std.testing.expect(try mux.focusDirection(.{ .x = 0, .y = 0, .w = 120, .h = 80 }, 2, .up));
    try std.testing.expectEqual(right, mux.activePaneId());
}

test "resize clamps and changes the focused pane rectangle" {
    var mux = try Mux.init(std.testing.allocator, "Main", .{});
    defer mux.deinit();
    _ = try mux.splitFocused(.vertical, 0.5, .{});
    const before = try mux.computeLayout(.{ .x = 0, .y = 0, .w = 100, .h = 20 }, 0, std.testing.allocator);
    defer std.testing.allocator.free(before);
    try mux.resizeFocusedSplit(10);
    const after = try mux.computeLayout(.{ .x = 0, .y = 0, .w = 100, .h = 20 }, 0, std.testing.allocator);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqual(@as(u16, 85), after[1].rect.w);
    try std.testing.expect(after[1].rect.w > before[1].rect.w);
    try mux.resizeFocusedSplit(-10);
    const clamped = try mux.computeLayout(.{ .x = 0, .y = 0, .w = 100, .h = 20 }, 0, std.testing.allocator);
    defer std.testing.allocator.free(clamped);
    try std.testing.expectEqual(@as(u16, 15), clamped[1].rect.w);
}

test "zoom covers full viewport and restores split layout" {
    var mux = try Mux.init(std.testing.allocator, "Main", .{});
    defer mux.deinit();
    _ = try mux.splitFocused(.vertical, 0.4, .{});
    mux.toggleZoom();
    const zoomed = try mux.computeLayout(.{ .x = 3, .y = 4, .w = 50, .h = 30 }, 2, std.testing.allocator);
    defer std.testing.allocator.free(zoomed);
    try std.testing.expect(mux.isZoomed());
    try std.testing.expectEqual(@as(usize, 1), zoomed.len);
    try std.testing.expectEqual(Rect{ .x = 3, .y = 4, .w = 50, .h = 30 }, zoomed[0].rect);
    mux.toggleZoom();
    const restored = try mux.computeLayout(.{ .x = 3, .y = 4, .w = 50, .h = 30 }, 2, std.testing.allocator);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqual(@as(usize, 2), restored.len);
}

test "closing panes promotes siblings and last pane removes workspace" {
    var mux = try Mux.init(std.testing.allocator, "Main", .{ .workspace_root = "/owned" });
    defer mux.deinit();
    const second = try mux.splitFocused(.vertical, 0.5, .{});
    const third = try mux.splitFocused(.horizontal, 0.5, .{});
    try std.testing.expect(!(try mux.closePane(third)));
    const promoted = try mux.computeLayout(.{ .x = 0, .y = 0, .w = 90, .h = 30 }, 2, std.testing.allocator);
    defer std.testing.allocator.free(promoted);
    try std.testing.expectEqual(@as(usize, 2), promoted.len);
    const other = try mux.createWorkspace("Other", .{ .mode = .workspace_safe, .receipts_path = "/receipt" });
    try std.testing.expect(try mux.closePane(other.pane_id));
    try std.testing.expectEqual(@as(usize, 1), mux.workspaces.items.len);
    try std.testing.expectEqual(@as(u32, 1), mux.activeWorkspaceId());
    try std.testing.expectEqual(@as(u32, 1), mux.activePaneId());
    try std.testing.expect(mux.paneMeta(second) != null);
}

test "workspace cycling and summaries" {
    var mux = try Mux.init(std.testing.allocator, "One", .{});
    defer mux.deinit();
    const two = try mux.createWorkspace("Two", .{ .mode = .workspace_safe, .agent_kind = .codex });
    const three = try mux.createWorkspace("Three", .{ .mode = .workspace_dev, .agent_kind = .agy });
    try std.testing.expectEqual(three.workspace_id, mux.activeWorkspaceId());
    mux.prevWorkspace();
    try std.testing.expectEqual(two.workspace_id, mux.activeWorkspaceId());
    mux.nextWorkspace();
    try std.testing.expectEqual(three.workspace_id, mux.activeWorkspaceId());
    mux.paneMeta(three.pane_id).?.unread_alert = true;
    const summaries = try mux.listWorkspaces(std.testing.allocator);
    defer std.testing.allocator.free(summaries);
    try std.testing.expectEqual(@as(usize, 3), summaries.len);
    try std.testing.expect(summaries[2].active);
    try std.testing.expect(summaries[2].has_alert);
    try std.testing.expectEqual(contracts.SecurityMode.workspace_dev, summaries[2].focused_mode);
    try std.testing.expectError(error.CannotCloseLastWorkspace, blk: {
        var one = try Mux.init(std.testing.allocator, "Only", .{});
        defer one.deinit();
        break :blk one.closeWorkspace(1);
    });
}

test "showPane reaches a pane of another workspace" {
    var mux = try Mux.init(std.testing.allocator, "Main", .{});
    defer mux.deinit();
    const other = try mux.createWorkspace("Other", .{});
    try mux.showPane(1);
    try std.testing.expectEqual(@as(u32, 1), mux.activePaneId());
    try mux.showPane(other.pane_id);
    try std.testing.expectEqual(other.workspace_id, mux.activeWorkspaceId());
    try std.testing.expectError(error.PaneNotFound, mux.showPane(99));
}
