//! Hot-reloadable Zero-Top-Tabs UI configuration for IZhyll Console (`~/.config/izhyll/ui.json`).
//! Pure Zig 0.16 using raw `std.os.linux` syscalls — zero C/SDL/OpenGL dependencies.

const std = @import("std");
const types = @import("types.zig");
const linux = std.os.linux;

pub const default_theme_name = "midnight";
pub const default_font_family = "DejaVu Sans Mono";
pub const default_sidebar_width_px: u16 = 280;
pub const default_font_size_pt: u16 = 12;
pub const default_opacity: f32 = 1.0;
pub const default_scrollback_lines: u32 = 10_000;

pub const sidebar_width_px_min: u16 = 140;
pub const sidebar_width_px_max: u16 = 420;
pub const font_size_pt_min: u16 = 8;
pub const font_size_pt_max: u16 = 32;
pub const opacity_min: f64 = 0.5;
pub const opacity_max: f64 = 1.0;
pub const scrollback_lines_min: u32 = 200;
pub const scrollback_lines_max: u32 = 100_000;

pub const max_config_bytes: usize = 512 * 1024;
const read_chunk_bytes: usize = 16 * 1024;
const max_presets: usize = 64;
const max_preset_argv: usize = 64;

comptime {
    std.debug.assert(sidebar_width_px_min <= default_sidebar_width_px);
    std.debug.assert(default_sidebar_width_px <= sidebar_width_px_max);
    std.debug.assert(font_size_pt_min <= default_font_size_pt);
    std.debug.assert(default_font_size_pt <= font_size_pt_max);
    std.debug.assert(opacity_min <= default_opacity);
    std.debug.assert(default_opacity <= opacity_max);
    std.debug.assert(scrollback_lines_min <= default_scrollback_lines);
    std.debug.assert(default_scrollback_lines <= scrollback_lines_max);
    std.debug.assert(read_chunk_bytes <= max_config_bytes);
}

/// Zero-Top-Tabs placement for the tab strip chrome. Top tabs are intentionally unsupported.
pub const TabPosition = enum {
    sidebar_left,
    sidebar_right,
    bottom,
    hidden,
};

pub const SecurityModeName = enum {
    readonly,
    workspace_safe,
    workspace_dev,
};

pub const AgentPreset = struct {
    name: []u8,
    label: []u8,
    mode: SecurityModeName,
    safe_delete: bool,
    argv: [][]u8,

    pub fn deinit(self: *AgentPreset, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.label);
        for (self.argv) |arg| {
            allocator.free(arg);
        }
        allocator.free(self.argv);
        self.* = undefined;
    }
};

const PresetSpec = struct {
    name: []const u8,
    label: []const u8,
    mode: SecurityModeName,
    safe_delete: bool,
    argv: []const []const u8,
};

const default_preset_specs = [_]PresetSpec{
    .{
        .name = "shell-ro",
        .label = "Shell (RO)",
        .mode = .readonly,
        .safe_delete = false,
        .argv = &.{ "izhyll", "--readonly" },
    },
    .{
        .name = "shell-dev",
        .label = "Shell (Dev)",
        .mode = .workspace_dev,
        .safe_delete = true,
        .argv = &.{ "izhyll", "--workspace-dev", "--safe-delete" },
    },
    .{
        .name = "codex",
        .label = "Codex",
        .mode = .workspace_dev,
        .safe_delete = true,
        .argv = &.{"codex"},
    },
    .{
        .name = "agy",
        .label = "AGY",
        .mode = .workspace_dev,
        .safe_delete = true,
        .argv = &.{"agy"},
    },
    .{
        .name = "claude",
        .label = "Claude",
        .mode = .workspace_safe,
        .safe_delete = false,
        .argv = &.{"claude"},
    },
};

pub const UiConfig = struct {
    tab_position: TabPosition = .sidebar_left,
    sidebar_width_px: u16 = default_sidebar_width_px,
    sidebar_compact: bool = false,
    status_bar_bottom: bool = true,
    agent_hud_open: bool = false,
    theme_name: []u8,
    font_family: []u8,
    font_size_pt: u16 = default_font_size_pt,
    opacity: f32 = default_opacity,
    scrollback_lines: u32 = default_scrollback_lines,
    presets: []AgentPreset,

    pub fn initDefault(allocator: std.mem.Allocator) !UiConfig {
        const theme_name = try allocator.dupe(u8, default_theme_name);
        errdefer allocator.free(theme_name);

        const font_family = try allocator.dupe(u8, default_font_family);
        errdefer allocator.free(font_family);

        const presets = try initDefaultPresets(allocator);
        errdefer freePresets(allocator, presets);

        return .{
            .tab_position = .sidebar_left,
            .sidebar_width_px = default_sidebar_width_px,
            .status_bar_bottom = true,
            .agent_hud_open = false,
            .theme_name = theme_name,
            .font_family = font_family,
            .font_size_pt = default_font_size_pt,
            .opacity = default_opacity,
            .scrollback_lines = default_scrollback_lines,
            .presets = presets,
        };
    }

    pub fn deinit(self: *UiConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.theme_name);
        allocator.free(self.font_family);
        freePresets(allocator, self.presets);
        self.* = undefined;
    }
};

fn clonePreset(allocator: std.mem.Allocator, spec: PresetSpec) !AgentPreset {
    const name = try allocator.dupe(u8, spec.name);
    errdefer allocator.free(name);

    const label = try allocator.dupe(u8, spec.label);
    errdefer allocator.free(label);

    const arg_count = @min(spec.argv.len, max_preset_argv);
    const argv = try allocator.alloc([]u8, arg_count);
    var initialized: usize = 0;
    errdefer {
        for (argv[0..initialized]) |arg| {
            allocator.free(arg);
        }
        allocator.free(argv);
    }

    for (spec.argv[0..arg_count], 0..) |arg, idx| {
        argv[idx] = try allocator.dupe(u8, arg);
        initialized += 1;
    }

    return .{
        .name = name,
        .label = label,
        .mode = spec.mode,
        .safe_delete = spec.safe_delete,
        .argv = argv,
    };
}

fn initDefaultPresets(allocator: std.mem.Allocator) ![]AgentPreset {
    const presets = try allocator.alloc(AgentPreset, default_preset_specs.len);
    var initialized: usize = 0;
    errdefer {
        for (presets[0..initialized]) |*preset| {
            preset.deinit(allocator);
        }
        allocator.free(presets);
    }

    for (default_preset_specs, 0..) |spec, idx| {
        presets[idx] = try clonePreset(allocator, spec);
        initialized += 1;
    }
    return presets;
}

fn freePresets(allocator: std.mem.Allocator, presets: []AgentPreset) void {
    for (presets) |*preset| {
        preset.deinit(allocator);
    }
    allocator.free(presets);
}

/// Resolves a curated theme palette by name (case-insensitive).
/// Unknown theme names fall back gracefully to "midnight".
pub fn resolveTheme(name: []const u8) types.ThemeColors {
    if (std.ascii.eqlIgnoreCase(name, "nebius")) return themeNebius();
    if (std.ascii.eqlIgnoreCase(name, "nord")) return themeNord();
    if (std.ascii.eqlIgnoreCase(name, "gruvbox")) return themeGruvbox();
    if (std.ascii.eqlIgnoreCase(name, "paper")) return themePaper();
    return types.ThemeColors{};
}

fn themeNebius() types.ThemeColors {
    const hex = types.Rgba.fromHex;
    return .{
        .bg = hex(0x052B42),
        .fg = hex(0xEAF4FB),
        .cursor = hex(0xE0FF4F),
        .selection_bg = hex(0x164E6E),
        .divider = hex(0x15415C),
        .divider_focused = hex(0x614EFA),
        .sidebar_bg = hex(0x031F30),
        .alert_red = hex(0xFF6B6B),
        .ok_green = hex(0x5CE6A0),
        .warn_amber = hex(0xFFD166),
        .ansi = .{
            hex(0x1F3B4D), // 0 black
            hex(0xFF6B6B), // 1 red
            hex(0x5CE6A0), // 2 green
            hex(0xFFD166), // 3 yellow
            hex(0x4DA6FF), // 4 blue
            hex(0x9E8CFF), // 5 magenta
            hex(0x45E3E3), // 6 cyan
            hex(0xD3E6F2), // 7 white
            hex(0x4F7087), // 8 bright black
            hex(0xFF8F8F), // 9 bright red
            hex(0x8CF2BD), // 10 bright green
            hex(0xE0FF4F), // 11 bright yellow (lime accent)
            hex(0x80C1FF), // 12 bright blue
            hex(0xB8AAFF), // 13 bright magenta
            hex(0x7CF0F0), // 14 bright cyan
            hex(0xF5FBFF), // 15 bright white
        },
    };
}

fn themeNord() types.ThemeColors {
    const hex = types.Rgba.fromHex;
    return .{
        .bg = hex(0x2E3440),
        .fg = hex(0xECEFF4),
        .cursor = hex(0x88C0D0),
        .selection_bg = hex(0x434C5E),
        .divider = hex(0x3B4252),
        .divider_focused = hex(0x81A1C1),
        .sidebar_bg = hex(0x272C36),
        .alert_red = hex(0xBF616A),
        .ok_green = hex(0xA3BE8C),
        .warn_amber = hex(0xEBCB8B),
        .ansi = .{
            hex(0x3B4252), // 0 black
            hex(0xBF616A), // 1 red
            hex(0xA3BE8C), // 2 green
            hex(0xEBCB8B), // 3 yellow
            hex(0x81A1C1), // 4 blue
            hex(0xB48EAD), // 5 magenta
            hex(0x88C0D0), // 6 cyan
            hex(0xE5E9F0), // 7 white
            hex(0x4C566A), // 8 bright black
            hex(0xBF616A), // 9 bright red
            hex(0xA3BE8C), // 10 bright green
            hex(0xEBCB8B), // 11 bright yellow
            hex(0x81A1C1), // 12 bright blue
            hex(0xB48EAD), // 13 bright magenta
            hex(0x8FBCBB), // 14 bright cyan
            hex(0xECEFF4), // 15 bright white
        },
    };
}

fn themeGruvbox() types.ThemeColors {
    const hex = types.Rgba.fromHex;
    return .{
        .bg = hex(0x282828),
        .fg = hex(0xEBDBB2),
        .cursor = hex(0xFABD2F),
        .selection_bg = hex(0x504945),
        .divider = hex(0x3C3836),
        .divider_focused = hex(0xFE8019),
        .sidebar_bg = hex(0x1D2021),
        .alert_red = hex(0xFB4934),
        .ok_green = hex(0xB8BB26),
        .warn_amber = hex(0xFABD2F),
        .ansi = .{
            hex(0x282828), // 0 black
            hex(0xCC241D), // 1 red
            hex(0x98971A), // 2 green
            hex(0xD79921), // 3 yellow
            hex(0x458588), // 4 blue
            hex(0xB16286), // 5 magenta
            hex(0x689D6A), // 6 cyan
            hex(0xA89984), // 7 white
            hex(0x928374), // 8 bright black
            hex(0xFB4934), // 9 bright red
            hex(0xB8BB26), // 10 bright green
            hex(0xFABD2F), // 11 bright yellow
            hex(0x83A598), // 12 bright blue
            hex(0xD3869B), // 13 bright magenta
            hex(0x8EC07C), // 14 bright cyan
            hex(0xEBDBB2), // 15 bright white
        },
    };
}

fn themePaper() types.ThemeColors {
    const hex = types.Rgba.fromHex;
    return .{
        .bg = hex(0xF7F7F5),
        .fg = hex(0x1F2328),
        .cursor = hex(0x0969DA),
        .selection_bg = hex(0xCFE2F9),
        .divider = hex(0xD0D7DE),
        .divider_focused = hex(0x0969DA),
        .sidebar_bg = hex(0xEDEDE9),
        .alert_red = hex(0xCF222E),
        .ok_green = hex(0x1A7F37),
        .warn_amber = hex(0x9A6700),
        .ansi = .{
            hex(0x24292F), // 0 black
            hex(0xCF222E), // 1 red
            hex(0x116329), // 2 green
            hex(0x4D2D00), // 3 yellow
            hex(0x0969DA), // 4 blue
            hex(0x8250DF), // 5 magenta
            hex(0x1B7C83), // 6 cyan
            hex(0x6E7781), // 7 white
            hex(0x57606A), // 8 bright black
            hex(0xA40E26), // 9 bright red
            hex(0x1A7F37), // 10 bright green
            hex(0x633C01), // 11 bright yellow
            hex(0x218BFF), // 12 bright blue
            hex(0xA475F9), // 13 bright magenta
            hex(0x3192AA), // 14 bright cyan
            hex(0x8C959F), // 15 bright white
        },
    };
}

const RawPreset = struct {
    name: []const u8,
    label: ?[]const u8 = null,
    mode: ?[]const u8 = null,
    safe_delete: ?bool = null,
    argv: ?[]const []const u8 = null,
};

const RawUiConfig = struct {
    tab_position: ?[]const u8 = null,
    sidebar_width_px: ?i64 = null,
    sidebar_compact: ?bool = null,
    status_bar_bottom: ?bool = null,
    agent_hud_open: ?bool = null,
    theme_name: ?[]const u8 = null,
    font_family: ?[]const u8 = null,
    font_size_pt: ?i64 = null,
    opacity: ?f64 = null,
    scrollback_lines: ?i64 = null,
    presets: ?[]const RawPreset = null,
};

fn parseTabPosition(raw: []const u8) TabPosition {
    if (std.mem.eql(u8, raw, "sidebar_left")) return .sidebar_left;
    if (std.mem.eql(u8, raw, "sidebar_right")) return .sidebar_right;
    if (std.mem.eql(u8, raw, "bottom")) return .bottom;
    if (std.mem.eql(u8, raw, "hidden")) return .hidden;
    // Any invalid value (including "top") falls back to the Zero-Top-Tabs default.
    return .sidebar_left;
}

fn parseSecurityMode(raw: []const u8) SecurityModeName {
    if (std.mem.eql(u8, raw, "readonly")) return .readonly;
    if (std.mem.eql(u8, raw, "workspace_safe")) return .workspace_safe;
    if (std.mem.eql(u8, raw, "workspace_dev")) return .workspace_dev;
    // Unknown mode names fail safe rather than escalating to workspace_dev.
    return .workspace_safe;
}

fn clampI64ToU16(raw: i64, min_value: u16, max_value: u16) u16 {
    if (raw <= min_value) return min_value;
    if (raw >= max_value) return max_value;
    return @intCast(raw);
}

fn clampI64ToU32(raw: i64, min_value: u32, max_value: u32) u32 {
    if (raw <= min_value) return min_value;
    if (raw >= max_value) return max_value;
    return @intCast(raw);
}

fn clampOpacity(raw: f64) f32 {
    if (!std.math.isFinite(raw)) return default_opacity;
    const clamped = std.math.clamp(raw, opacity_min, opacity_max);
    return @floatCast(clamped);
}

fn cloneRawPresets(allocator: std.mem.Allocator, raw_presets: []const RawPreset) ![]AgentPreset {
    var count: usize = 0;
    const cap = @min(raw_presets.len, max_presets);
    for (raw_presets[0..cap]) |raw| {
        if (raw.name.len > 0) count += 1;
    }

    const presets = try allocator.alloc(AgentPreset, count);
    var initialized: usize = 0;
    errdefer {
        for (presets[0..initialized]) |*preset| {
            preset.deinit(allocator);
        }
        allocator.free(presets);
    }

    for (raw_presets[0..cap]) |raw| {
        if (raw.name.len == 0) continue;
        const label = if (raw.label) |lbl| (if (lbl.len > 0) lbl else raw.name) else raw.name;
        const mode = if (raw.mode) |mode_str| parseSecurityMode(mode_str) else .workspace_safe;
        const argv = raw.argv orelse &.{raw.name};
        presets[initialized] = try clonePreset(allocator, .{
            .name = raw.name,
            .label = label,
            .mode = mode,
            .safe_delete = raw.safe_delete orelse false,
            .argv = argv,
        });
        initialized += 1;
    }
    return presets;
}

/// Parses UI config JSON safely: ignores unknown fields, clamps numeric ranges,
/// rejects invalid `tab_position` values (e.g. `"top"`), and keeps default presets when omitted.
pub fn parseConfigJson(allocator: std.mem.Allocator, json_bytes: []const u8) !UiConfig {
    const parsed = try std.json.parseFromSlice(
        RawUiConfig,
        allocator,
        json_bytes,
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();

    const raw = parsed.value;

    const theme_src = if (raw.theme_name) |t|
        (if (t.len > 0) t else default_theme_name)
    else
        default_theme_name;
    const theme_name = try allocator.dupe(u8, theme_src);
    errdefer allocator.free(theme_name);

    const font_src = if (raw.font_family) |f|
        (if (f.len > 0) f else default_font_family)
    else
        default_font_family;
    const font_family = try allocator.dupe(u8, font_src);
    errdefer allocator.free(font_family);

    const presets = if (raw.presets) |raw_presets|
        try cloneRawPresets(allocator, raw_presets)
    else
        try initDefaultPresets(allocator);
    errdefer freePresets(allocator, presets);

    return .{
        .tab_position = if (raw.tab_position) |pos| parseTabPosition(pos) else .sidebar_left,
        .sidebar_width_px = if (raw.sidebar_width_px) |w|
            clampI64ToU16(w, sidebar_width_px_min, sidebar_width_px_max)
        else
            default_sidebar_width_px,
        .sidebar_compact = raw.sidebar_compact orelse false,
        .status_bar_bottom = raw.status_bar_bottom orelse true,
        .agent_hud_open = raw.agent_hud_open orelse false,
        .theme_name = theme_name,
        .font_family = font_family,
        .font_size_pt = if (raw.font_size_pt) |pt|
            clampI64ToU16(pt, font_size_pt_min, font_size_pt_max)
        else
            default_font_size_pt,
        .opacity = if (raw.opacity) |op| clampOpacity(op) else default_opacity,
        .scrollback_lines = if (raw.scrollback_lines) |lines|
            clampI64ToU32(lines, scrollback_lines_min, scrollback_lines_max)
        else
            default_scrollback_lines,
        .presets = presets,
    };
}

const FileStat = struct {
    mtime_sec: i64 = 0,
    mtime_nsec: u32 = 0,
    size: u64 = 0,
    exists: bool = false,

    fn matches(self: FileStat, other: FileStat) bool {
        if (self.exists != other.exists) return false;
        if (!self.exists) return true;
        return self.mtime_sec == other.mtime_sec and
            self.mtime_nsec == other.mtime_nsec and
            self.size == other.size;
    }
};

fn pathToZ(buf: *[linux.PATH_MAX]u8, path: []const u8) ?[*:0]const u8 {
    if (path.len == 0 or path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return @ptrCast(buf);
}

fn statConfigFile(path: []const u8) ?FileStat {
    var path_buf: [linux.PATH_MAX]u8 = undefined;
    const path_z = pathToZ(&path_buf, path) orelse return null;

    var stx: linux.Statx = undefined;
    const mask: linux.STATX = .{ .TYPE = true, .MTIME = true, .SIZE = true };
    const rc = linux.statx(linux.AT.FDCWD, path_z, 0, mask, &stx);
    if (linux.errno(rc) != .SUCCESS) return null;
    if (!stx.mask.TYPE or !linux.S.ISREG(stx.mode)) return null;
    if (!stx.mask.MTIME or !stx.mask.SIZE) return null;

    return .{
        .mtime_sec = stx.mtime.sec,
        .mtime_nsec = stx.mtime.nsec,
        .size = stx.size,
        .exists = true,
    };
}

fn readConfigFileCapped(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    var path_buf: [linux.PATH_MAX]u8 = undefined;
    const path_z = pathToZ(&path_buf, path) orelse return null;

    const open_rc = linux.open(path_z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(open_rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);

    var contents: std.ArrayList(u8) = .empty;
    errdefer contents.deinit(allocator);

    var chunk: [read_chunk_bytes]u8 = undefined;
    const max_iterations: usize = (max_config_bytes / read_chunk_bytes) + 16;
    var iter: usize = 0;
    while (iter < max_iterations) : (iter += 1) {
        const read_rc = linux.read(fd, &chunk, chunk.len);
        const err = linux.errno(read_rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS) {
            contents.deinit(allocator);
            return null;
        }
        if (read_rc == 0) break;
        if (read_rc > max_config_bytes or contents.items.len > max_config_bytes - read_rc) {
            contents.deinit(allocator);
            return null;
        }
        contents.appendSlice(allocator, chunk[0..read_rc]) catch {
            contents.deinit(allocator);
            return null;
        };
    } else {
        contents.deinit(allocator);
        return null;
    }

    return contents.toOwnedSlice(allocator) catch {
        contents.deinit(allocator);
        return null;
    };
}

/// Polls a JSON config file via raw Linux `statx`/`open`/`read` syscalls and hot-reloads on edit.
/// Invalid or unreadable updates preserve the last known valid `UiConfig`.
pub const ConfigWatcher = struct {
    allocator: std.mem.Allocator,
    path: []u8,
    config: UiConfig,
    last_stat: FileStat = .{},

    pub fn init(allocator: std.mem.Allocator, path: []const u8) !ConfigWatcher {
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);

        var config = try UiConfig.initDefault(allocator);
        errdefer config.deinit(allocator);

        var last_stat: FileStat = .{};
        if (statConfigFile(path)) |current_stat| {
            last_stat = current_stat;
            if (current_stat.size <= max_config_bytes) {
                if (readConfigFileCapped(allocator, path)) |bytes| {
                    defer allocator.free(bytes);
                    if (parseConfigJson(allocator, bytes)) |parsed_config| {
                        config.deinit(allocator);
                        config = parsed_config;
                    } else |_| {}
                }
            }
        }

        return .{
            .allocator = allocator,
            .path = owned_path,
            .config = config,
            .last_stat = last_stat,
        };
    }

    pub fn deinit(self: *ConfigWatcher) void {
        self.config.deinit(self.allocator);
        self.allocator.free(self.path);
        self.* = undefined;
    }

    pub fn pollReload(self: *ConfigWatcher) bool {
        const current_stat = statConfigFile(self.path) orelse return false;
        if (self.last_stat.matches(current_stat)) return false;

        if (current_stat.size > max_config_bytes) {
            self.last_stat = current_stat;
            return false;
        }

        const bytes = readConfigFileCapped(self.allocator, self.path) orelse return false;
        defer self.allocator.free(bytes);

        const next_config = parseConfigJson(self.allocator, bytes) catch {
            // Remember the failed stat so we avoid re-parsing unchanged corrupt bytes every frame.
            self.last_stat = current_stat;
            return false;
        };

        self.config.deinit(self.allocator);
        self.config = next_config;
        self.last_stat = current_stat;
        return true;
    }

    pub fn defaultConfigPath(allocator: std.mem.Allocator, home_dir: []const u8) ![]u8 {
        var trimmed = home_dir;
        while (trimmed.len > 1 and trimmed[trimmed.len - 1] == '/') {
            trimmed = trimmed[0 .. trimmed.len - 1];
        }
        if (trimmed.len == 1 and trimmed[0] == '/') {
            return allocator.dupe(u8, "/.config/izhyll/ui.json");
        }
        return std.fmt.allocPrint(allocator, "{s}/.config/izhyll/ui.json", .{trimmed});
    }
};

fn writeTestFile(path_z: [*:0]const u8, bytes: []const u8) !void {
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const open_rc = linux.open(path_z, flags, 0o600);
    if (linux.errno(open_rc) != .SUCCESS) return error.TestOpenFailed;
    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);

    var written: usize = 0;
    const max_writes: usize = 64;
    var iter: usize = 0;
    while (written < bytes.len and iter < max_writes) : (iter += 1) {
        const rc = linux.write(fd, bytes[written..].ptr, bytes.len - written);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS) return error.TestWriteFailed;
        written += rc;
    }
    if (written != bytes.len) return error.TestShortWrite;
}

fn bumpTestFileMtime(path_z: [*:0]const u8, sec: i64, nsec: i64) !void {
    const times = [2]linux.timespec{
        .{ .sec = sec, .nsec = nsec },
        .{ .sec = sec, .nsec = nsec },
    };
    const rc = linux.utimensat(linux.AT.FDCWD, path_z, &times, 0);
    if (linux.errno(rc) != .SUCCESS) return error.TestUtimensatFailed;
}

test "UiConfig.initDefault sets zero-top-tabs defaults and 5 presets with zero leaks" {
    const allocator = std.testing.allocator;
    var cfg = try UiConfig.initDefault(allocator);
    defer cfg.deinit(allocator);

    try std.testing.expectEqual(TabPosition.sidebar_left, cfg.tab_position);
    try std.testing.expectEqual(default_sidebar_width_px, cfg.sidebar_width_px);
    try std.testing.expect(cfg.status_bar_bottom);
    try std.testing.expect(!cfg.agent_hud_open);
    try std.testing.expectEqualStrings("midnight", cfg.theme_name);
    try std.testing.expectEqualStrings("DejaVu Sans Mono", cfg.font_family);
    try std.testing.expectEqual(@as(u16, 12), cfg.font_size_pt);
    try std.testing.expectEqual(@as(f32, 1.0), cfg.opacity);
    try std.testing.expectEqual(@as(u32, 10_000), cfg.scrollback_lines);

    try std.testing.expectEqual(@as(usize, 5), cfg.presets.len);
    try std.testing.expectEqualStrings("shell-ro", cfg.presets[0].name);
    try std.testing.expectEqual(SecurityModeName.readonly, cfg.presets[0].mode);
    try std.testing.expectEqualStrings("shell-dev", cfg.presets[1].name);
    try std.testing.expectEqual(SecurityModeName.workspace_dev, cfg.presets[1].mode);
    try std.testing.expect(cfg.presets[1].safe_delete);
    try std.testing.expectEqualStrings("codex", cfg.presets[2].name);
    try std.testing.expectEqual(SecurityModeName.workspace_dev, cfg.presets[2].mode);
    try std.testing.expect(cfg.presets[2].safe_delete);
    try std.testing.expectEqualStrings("agy", cfg.presets[3].name);
    try std.testing.expectEqual(SecurityModeName.workspace_dev, cfg.presets[3].mode);
    try std.testing.expect(cfg.presets[3].safe_delete);
    try std.testing.expectEqualStrings("claude", cfg.presets[4].name);
    try std.testing.expectEqual(SecurityModeName.workspace_safe, cfg.presets[4].mode);
    try std.testing.expect(!cfg.presets[4].safe_delete);
}

test "resolveTheme returns distinct palettes and falls back to midnight" {
    const midnight = resolveTheme("midnight");
    const nebius = resolveTheme("Nebius");
    const nord = resolveTheme("NORD");
    const gruvbox = resolveTheme("gruvbox");
    const paper = resolveTheme("Paper");
    const fallback = resolveTheme("does-not-exist");

    try std.testing.expectEqual(types.Rgba.fromHex(0x0A0B0D), midnight.bg);
    try std.testing.expectEqual(types.Rgba.fromHex(0xE6EDF3), midnight.cursor);
    try std.testing.expectEqual(types.Rgba.fromHex(0x8B949E), midnight.divider_focused);

    try std.testing.expectEqual(types.Rgba.fromHex(0x052B42), nebius.bg);
    try std.testing.expectEqual(types.Rgba.fromHex(0xE0FF4F), nebius.cursor);
    try std.testing.expectEqual(types.Rgba.fromHex(0x614EFA), nebius.divider_focused);

    try std.testing.expectEqual(types.Rgba.fromHex(0x2E3440), nord.bg);
    try std.testing.expectEqual(types.Rgba.fromHex(0x88C0D0), nord.cursor);
    try std.testing.expectEqual(types.Rgba.fromHex(0x81A1C1), nord.divider_focused);

    try std.testing.expectEqual(types.Rgba.fromHex(0x282828), gruvbox.bg);
    try std.testing.expectEqual(types.Rgba.fromHex(0xFABD2F), gruvbox.cursor);
    try std.testing.expectEqual(types.Rgba.fromHex(0xFE8019), gruvbox.divider_focused);

    try std.testing.expectEqual(types.Rgba.fromHex(0xF7F7F5), paper.bg);
    try std.testing.expectEqual(types.Rgba.fromHex(0x1F2328), paper.fg);
    try std.testing.expectEqual(types.Rgba.fromHex(0x0969DA), paper.divider_focused);

    const bgs = [_]types.Rgba{ midnight.bg, nebius.bg, nord.bg, gruvbox.bg, paper.bg };
    for (bgs, 0..) |a, i| {
        for (bgs[i + 1 ..]) |b| {
            try std.testing.expect(!std.meta.eql(a, b));
        }
    }

    try std.testing.expectEqualDeep(midnight, fallback);
}

test "parseConfigJson ignores unknown fields, clamps bounds, and rejects top tabs" {
    const allocator = std.testing.allocator;
    const json =
        \\{
        \\  "tab_position": "top",
        \\  "sidebar_width_px": 9999,
        \\  "font_size_pt": 2,
        \\  "opacity": 0.1,
        \\  "scrollback_lines": 50,
        \\  "theme_name": "gruvbox",
        \\  "unknown_future_flag": true,
        \\  "nested_extra": { "a": [1, 2, 3] }
        \\}
    ;

    var cfg = try parseConfigJson(allocator, json);
    defer cfg.deinit(allocator);

    try std.testing.expectEqual(TabPosition.sidebar_left, cfg.tab_position);
    try std.testing.expectEqual(@as(u16, 420), cfg.sidebar_width_px);
    try std.testing.expectEqual(@as(u16, 8), cfg.font_size_pt);
    try std.testing.expectEqual(@as(f32, 0.5), cfg.opacity);
    try std.testing.expectEqual(@as(u32, 200), cfg.scrollback_lines);
    try std.testing.expectEqualStrings("gruvbox", cfg.theme_name);
    try std.testing.expectEqual(@as(usize, 5), cfg.presets.len);

    // Also verify negative/oversized bounds clamp cleanly without overflow errors.
    const extreme_json =
        \\{
        \\  "tab_position": "sidebar_right",
        \\  "sidebar_width_px": -10,
        \\  "font_size_pt": 999,
        \\  "opacity": 4.2,
        \\  "scrollback_lines": 9999999
        \\}
    ;
    var extreme = try parseConfigJson(allocator, extreme_json);
    defer extreme.deinit(allocator);

    try std.testing.expectEqual(TabPosition.sidebar_right, extreme.tab_position);
    try std.testing.expectEqual(@as(u16, 140), extreme.sidebar_width_px);
    try std.testing.expectEqual(@as(u16, 32), extreme.font_size_pt);
    try std.testing.expectEqual(@as(f32, 1.0), extreme.opacity);
    try std.testing.expectEqual(@as(u32, 100_000), extreme.scrollback_lines);

    try std.testing.expectEqual(@as(f32, 1.0), clampOpacity(std.math.nan(f64)));
    try std.testing.expectEqual(@as(f32, 1.0), clampOpacity(std.math.inf(f64)));
    try std.testing.expectEqual(@as(f32, 1.0), clampOpacity(-std.math.inf(f64)));

    const presets_json =
        \\{
        \\  "presets": [
        \\    { "name": "", "label": "Ignored" },
        \\    { "name": "helper", "mode": "readonly", "safe_delete": true }
        \\  ]
        \\}
    ;
    var custom = try parseConfigJson(allocator, presets_json);
    defer custom.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), custom.presets.len);
    try std.testing.expectEqualStrings("helper", custom.presets[0].name);
    try std.testing.expectEqualStrings("helper", custom.presets[0].label);
    try std.testing.expectEqual(SecurityModeName.readonly, custom.presets[0].mode);
    try std.testing.expect(custom.presets[0].safe_delete);
    try std.testing.expectEqual(@as(usize, 1), custom.presets[0].argv.len);
    try std.testing.expectEqualStrings("helper", custom.presets[0].argv[0]);
}

test "ConfigWatcher reloads edits and keeps last valid config on corrupt JSON" {
    const allocator = std.testing.allocator;

    const default_path = try ConfigWatcher.defaultConfigPath(allocator, "/home/testuser");
    defer allocator.free(default_path);
    try std.testing.expectEqualStrings("/home/testuser/.config/izhyll/ui.json", default_path);

    const pid = linux.getpid();
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(
        &path_buf,
        ".zig-cache/izhyll_ui_config_test_{d}.json",
        .{pid},
        0,
    );
    defer _ = linux.unlink(path.ptr);
    _ = linux.unlink(path.ptr);

    // Missing file initializes cleanly with defaults and picks up creation on pollReload.
    var missing_watcher = try ConfigWatcher.init(allocator, path);
    defer missing_watcher.deinit();
    try std.testing.expectEqual(TabPosition.sidebar_left, missing_watcher.config.tab_position);
    try std.testing.expect(!missing_watcher.pollReload());

    try writeTestFile(path.ptr, "{\"tab_position\":\"sidebar_left\",\"theme_name\":\"midnight\"}");
    try bumpTestFileMtime(path.ptr, 1_700_000_001, 0);
    try std.testing.expect(missing_watcher.pollReload());

    var watcher = try ConfigWatcher.init(allocator, path);
    defer watcher.deinit();

    try std.testing.expectEqual(TabPosition.sidebar_left, watcher.config.tab_position);
    try std.testing.expect(!watcher.pollReload());

    try writeTestFile(path.ptr, "{\"tab_position\":\"bottom\",\"theme_name\":\"nord\"}");
    try bumpTestFileMtime(path.ptr, 1_700_000_002, 0);
    try std.testing.expect(watcher.pollReload());
    try std.testing.expectEqual(TabPosition.bottom, watcher.config.tab_position);
    try std.testing.expectEqualStrings("nord", watcher.config.theme_name);
    try std.testing.expect(!watcher.pollReload());

    try writeTestFile(path.ptr, "{\"tab_position\":\"hidden\",\"theme_name\":\"paper\"}");
    try bumpTestFileMtime(path.ptr, 1_700_000_003, 0);
    try std.testing.expect(watcher.pollReload());
    try std.testing.expectEqual(TabPosition.hidden, watcher.config.tab_position);
    try std.testing.expectEqualStrings("paper", watcher.config.theme_name);

    // Corrupt edit must never wipe or crash the active valid config.
    try writeTestFile(path.ptr, "{not valid json!!!");
    try bumpTestFileMtime(path.ptr, 1_700_000_004, 0);
    try std.testing.expect(!watcher.pollReload());
    try std.testing.expectEqual(TabPosition.hidden, watcher.config.tab_position);
    try std.testing.expectEqualStrings("paper", watcher.config.theme_name);
    try std.testing.expect(!watcher.pollReload());
}
