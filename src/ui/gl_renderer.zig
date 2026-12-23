//! Headless-testable OpenGL 3.3 core renderer and terminal frame batcher.

const std = @import("std");
pub const types = @import("types.zig");

pub const LoaderFn = *const fn ([*:0]const u8) callconv(.c) ?*const anyopaque;

pub const solid_vertex_shader =
    \\#version 330 core
    \\layout (location = 0) in vec4 i_rect;
    \\layout (location = 1) in vec4 i_color;
    \\layout (location = 2) in vec2 i_shape;
    \\uniform vec2 u_viewport;
    \\out vec4 v_color;
    \\out vec2 v_from_center;
    \\flat out vec2 v_half_size;
    \\flat out vec2 v_shape;
    \\const vec2 corners[6] = vec2[6](
    \\    vec2(0.0, 0.0), vec2(1.0, 0.0), vec2(1.0, 1.0),
    \\    vec2(0.0, 0.0), vec2(1.0, 1.0), vec2(0.0, 1.0));
    \\void main() {
    \\    vec2 pixel = i_rect.xy + corners[gl_VertexID] * i_rect.zw;
    \\    vec2 ndc = vec2(pixel.x / u_viewport.x * 2.0 - 1.0,
    \\                    1.0 - pixel.y / u_viewport.y * 2.0);
    \\    gl_Position = vec4(ndc, 0.0, 1.0);
    \\    v_color = i_color;
    \\    v_half_size = i_rect.zw * 0.5;
    \\    v_from_center = pixel - i_rect.xy - v_half_size;
    \\    v_shape = i_shape;
    \\}
;

pub const solid_fragment_shader =
    \\#version 330 core
    \\in vec4 v_color;
    \\in vec2 v_from_center;
    \\flat in vec2 v_half_size;
    \\flat in vec2 v_shape;
    \\out vec4 out_color;
    \\void main() {
    \\    float radius = v_shape.x;
    \\    float stroke = v_shape.y;
    \\    float alpha = 1.0;
    \\    if (radius > 0.0 || stroke > 0.0) {
    \\        vec2 q = abs(v_from_center) - v_half_size + radius;
    \\        float edge = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
    \\        alpha = clamp(0.5 - edge, 0.0, 1.0);
    \\        if (stroke > 0.0) alpha *= clamp(0.5 + edge + stroke, 0.0, 1.0);
    \\    }
    \\    out_color = vec4(v_color.rgb, v_color.a * alpha);
    \\}
;

pub const glyph_vertex_shader =
    \\#version 330 core
    \\layout (location = 0) in vec4 i_rect;
    \\layout (location = 1) in vec4 i_uv;
    \\layout (location = 2) in vec4 i_color;
    \\layout (location = 3) in float i_kind;
    \\uniform vec2 u_viewport;
    \\out vec2 v_uv;
    \\out vec4 v_color;
    \\out float v_kind;
    \\const vec2 corners[6] = vec2[6](
    \\    vec2(0.0, 0.0), vec2(1.0, 0.0), vec2(1.0, 1.0),
    \\    vec2(0.0, 0.0), vec2(1.0, 1.0), vec2(0.0, 1.0));
    \\void main() {
    \\    vec2 corner = corners[gl_VertexID];
    \\    vec2 pixel = i_rect.xy + corner * i_rect.zw;
    \\    vec2 ndc = vec2(pixel.x / u_viewport.x * 2.0 - 1.0,
    \\                    1.0 - pixel.y / u_viewport.y * 2.0);
    \\    gl_Position = vec4(ndc, 0.0, 1.0);
    \\    v_uv = mix(i_uv.xy, i_uv.zw, corner);
    \\    v_color = i_color;
    \\    v_kind = i_kind;
    \\}
;

pub const glyph_fragment_shader =
    \\#version 330 core
    \\in vec2 v_uv;
    \\in vec4 v_color;
    \\in float v_kind;
    \\uniform sampler2D u_atlas;
    \\out vec4 out_color;
    \\void main() {
    \\    vec4 texel = texture(u_atlas, v_uv);
    \\    if (v_kind > 0.5) {
    \\        out_color = vec4(texel.rgb * v_color.rgb, texel.a * v_color.a);
    \\    } else {
    \\        out_color = vec4(v_color.rgb, texel.r * v_color.a);
    \\    }
    \\}
;

pub const GlApi = struct {
    viewport: *const fn (i32, i32, i32, i32) callconv(.c) void,
    clear_color: *const fn (f32, f32, f32, f32) callconv(.c) void,
    clear: *const fn (u32) callconv(.c) void,
    enable: *const fn (u32) callconv(.c) void,
    blend_func: *const fn (u32, u32) callconv(.c) void,
    create_shader: *const fn (u32) callconv(.c) u32,
    shader_source: *const fn (u32, i32, [*]const [*:0]const u8, ?[*]const i32) callconv(.c) void,
    compile_shader: *const fn (u32) callconv(.c) void,
    get_shader_iv: *const fn (u32, u32, *i32) callconv(.c) void,
    get_shader_info_log: *const fn (u32, i32, ?*i32, [*]u8) callconv(.c) void,
    create_program: *const fn () callconv(.c) u32,
    attach_shader: *const fn (u32, u32) callconv(.c) void,
    link_program: *const fn (u32) callconv(.c) void,
    get_program_iv: *const fn (u32, u32, *i32) callconv(.c) void,
    get_program_info_log: *const fn (u32, i32, ?*i32, [*]u8) callconv(.c) void,
    delete_shader: *const fn (u32) callconv(.c) void,
    delete_program: *const fn (u32) callconv(.c) void,
    use_program: *const fn (u32) callconv(.c) void,
    get_uniform_location: *const fn (u32, [*:0]const u8) callconv(.c) i32,
    uniform_2f: *const fn (i32, f32, f32) callconv(.c) void,
    uniform_1i: *const fn (i32, i32) callconv(.c) void,
    gen_vertex_arrays: *const fn (i32, [*]u32) callconv(.c) void,
    delete_vertex_arrays: *const fn (i32, [*]const u32) callconv(.c) void,
    bind_vertex_array: *const fn (u32) callconv(.c) void,
    gen_buffers: *const fn (i32, [*]u32) callconv(.c) void,
    delete_buffers: *const fn (i32, [*]const u32) callconv(.c) void,
    bind_buffer: *const fn (u32, u32) callconv(.c) void,
    buffer_data: *const fn (u32, isize, ?*const anyopaque, u32) callconv(.c) void,
    enable_vertex_attrib_array: *const fn (u32) callconv(.c) void,
    vertex_attrib_pointer: *const fn (u32, i32, u32, u8, i32, ?*const anyopaque) callconv(.c) void,
    vertex_attrib_divisor: *const fn (u32, u32) callconv(.c) void,
    draw_arrays_instanced: *const fn (u32, i32, i32, i32) callconv(.c) void,
    gen_textures: *const fn (i32, [*]u32) callconv(.c) void,
    delete_textures: *const fn (i32, [*]const u32) callconv(.c) void,
    bind_texture: *const fn (u32, u32) callconv(.c) void,
    active_texture: *const fn (u32) callconv(.c) void,
    tex_parameter_i: *const fn (u32, u32, i32) callconv(.c) void,
    pixel_store_i: *const fn (u32, i32) callconv(.c) void,
    tex_image_2d: *const fn (u32, i32, i32, i32, i32, i32, u32, u32, ?*const anyopaque) callconv(.c) void,
    get_error: *const fn () callconv(.c) u32,

    pub fn load(loader: LoaderFn) !GlApi {
        return .{
            .viewport = try loadFn(@TypeOf(@as(GlApi, undefined).viewport), loader, "glViewport"),
            .clear_color = try loadFn(@TypeOf(@as(GlApi, undefined).clear_color), loader, "glClearColor"),
            .clear = try loadFn(@TypeOf(@as(GlApi, undefined).clear), loader, "glClear"),
            .enable = try loadFn(@TypeOf(@as(GlApi, undefined).enable), loader, "glEnable"),
            .blend_func = try loadFn(@TypeOf(@as(GlApi, undefined).blend_func), loader, "glBlendFunc"),
            .create_shader = try loadFn(@TypeOf(@as(GlApi, undefined).create_shader), loader, "glCreateShader"),
            .shader_source = try loadFn(@TypeOf(@as(GlApi, undefined).shader_source), loader, "glShaderSource"),
            .compile_shader = try loadFn(@TypeOf(@as(GlApi, undefined).compile_shader), loader, "glCompileShader"),
            .get_shader_iv = try loadFn(@TypeOf(@as(GlApi, undefined).get_shader_iv), loader, "glGetShaderiv"),
            .get_shader_info_log = try loadFn(@TypeOf(@as(GlApi, undefined).get_shader_info_log), loader, "glGetShaderInfoLog"),
            .create_program = try loadFn(@TypeOf(@as(GlApi, undefined).create_program), loader, "glCreateProgram"),
            .attach_shader = try loadFn(@TypeOf(@as(GlApi, undefined).attach_shader), loader, "glAttachShader"),
            .link_program = try loadFn(@TypeOf(@as(GlApi, undefined).link_program), loader, "glLinkProgram"),
            .get_program_iv = try loadFn(@TypeOf(@as(GlApi, undefined).get_program_iv), loader, "glGetProgramiv"),
            .get_program_info_log = try loadFn(@TypeOf(@as(GlApi, undefined).get_program_info_log), loader, "glGetProgramInfoLog"),
            .delete_shader = try loadFn(@TypeOf(@as(GlApi, undefined).delete_shader), loader, "glDeleteShader"),
            .delete_program = try loadFn(@TypeOf(@as(GlApi, undefined).delete_program), loader, "glDeleteProgram"),
            .use_program = try loadFn(@TypeOf(@as(GlApi, undefined).use_program), loader, "glUseProgram"),
            .get_uniform_location = try loadFn(@TypeOf(@as(GlApi, undefined).get_uniform_location), loader, "glGetUniformLocation"),
            .uniform_2f = try loadFn(@TypeOf(@as(GlApi, undefined).uniform_2f), loader, "glUniform2f"),
            .uniform_1i = try loadFn(@TypeOf(@as(GlApi, undefined).uniform_1i), loader, "glUniform1i"),
            .gen_vertex_arrays = try loadFn(@TypeOf(@as(GlApi, undefined).gen_vertex_arrays), loader, "glGenVertexArrays"),
            .delete_vertex_arrays = try loadFn(@TypeOf(@as(GlApi, undefined).delete_vertex_arrays), loader, "glDeleteVertexArrays"),
            .bind_vertex_array = try loadFn(@TypeOf(@as(GlApi, undefined).bind_vertex_array), loader, "glBindVertexArray"),
            .gen_buffers = try loadFn(@TypeOf(@as(GlApi, undefined).gen_buffers), loader, "glGenBuffers"),
            .delete_buffers = try loadFn(@TypeOf(@as(GlApi, undefined).delete_buffers), loader, "glDeleteBuffers"),
            .bind_buffer = try loadFn(@TypeOf(@as(GlApi, undefined).bind_buffer), loader, "glBindBuffer"),
            .buffer_data = try loadFn(@TypeOf(@as(GlApi, undefined).buffer_data), loader, "glBufferData"),
            .enable_vertex_attrib_array = try loadFn(@TypeOf(@as(GlApi, undefined).enable_vertex_attrib_array), loader, "glEnableVertexAttribArray"),
            .vertex_attrib_pointer = try loadFn(@TypeOf(@as(GlApi, undefined).vertex_attrib_pointer), loader, "glVertexAttribPointer"),
            .vertex_attrib_divisor = try loadFn(@TypeOf(@as(GlApi, undefined).vertex_attrib_divisor), loader, "glVertexAttribDivisor"),
            .draw_arrays_instanced = try loadFn(@TypeOf(@as(GlApi, undefined).draw_arrays_instanced), loader, "glDrawArraysInstanced"),
            .gen_textures = try loadFn(@TypeOf(@as(GlApi, undefined).gen_textures), loader, "glGenTextures"),
            .delete_textures = try loadFn(@TypeOf(@as(GlApi, undefined).delete_textures), loader, "glDeleteTextures"),
            .bind_texture = try loadFn(@TypeOf(@as(GlApi, undefined).bind_texture), loader, "glBindTexture"),
            .active_texture = try loadFn(@TypeOf(@as(GlApi, undefined).active_texture), loader, "glActiveTexture"),
            .tex_parameter_i = try loadFn(@TypeOf(@as(GlApi, undefined).tex_parameter_i), loader, "glTexParameteri"),
            .pixel_store_i = try loadFn(@TypeOf(@as(GlApi, undefined).pixel_store_i), loader, "glPixelStorei"),
            .tex_image_2d = try loadFn(@TypeOf(@as(GlApi, undefined).tex_image_2d), loader, "glTexImage2D"),
            .get_error = try loadFn(@TypeOf(@as(GlApi, undefined).get_error), loader, "glGetError"),
        };
    }
};

fn loadFn(comptime T: type, loader: LoaderFn, name: [:0]const u8) !T {
    const pointer = loader(name.ptr) orelse return error.MissingGlSymbol;
    return @ptrCast(pointer);
}

pub const RenderBatch = struct {
    solids: std.ArrayList(types.SolidQuad) = .empty,
    glyphs: std.ArrayList(types.GlyphQuad) = .empty,
    /// Quads from these indices on are drawn above every earlier glyph.
    overlay_solids: ?usize = null,
    overlay_glyphs: ?usize = null,

    pub fn init() RenderBatch {
        return .{};
    }

    pub fn deinit(self: *RenderBatch, allocator: std.mem.Allocator) void {
        self.solids.deinit(allocator);
        self.glyphs.deinit(allocator);
        self.* = .{};
    }

    pub fn clear(self: *RenderBatch) void {
        self.solids.clearRetainingCapacity();
        self.glyphs.clearRetainingCapacity();
        self.overlay_solids = null;
        self.overlay_glyphs = null;
    }

    /// Everything pushed after this call covers what was pushed before, text included.
    pub fn beginOverlay(self: *RenderBatch) void {
        self.overlay_solids = self.solids.items.len;
        self.overlay_glyphs = self.glyphs.items.len;
    }

    pub fn pushSolid(self: *RenderBatch, allocator: std.mem.Allocator, rect: types.RectPx, color: types.Rgba) !void {
        return self.pushRounded(allocator, rect, color, 0, 0);
    }

    /// Rectangle with round corners; `stroke` > 0 draws only an outline that wide.
    pub fn pushRounded(self: *RenderBatch, allocator: std.mem.Allocator, rect: types.RectPx, color: types.Rgba, radius: i32, stroke: i32) !void {
        const rgba = color.toNorm();
        try self.solids.append(allocator, .{
            .x = @floatFromInt(rect.x),
            .y = @floatFromInt(rect.y),
            .w = @floatFromInt(rect.w),
            .h = @floatFromInt(rect.h),
            .r = rgba[0],
            .g = rgba[1],
            .b = rgba[2],
            .a = rgba[3],
            .radius = @floatFromInt(@min(radius, @divTrunc(@min(rect.w, rect.h) + 1, 2))),
            .stroke = @floatFromInt(stroke),
        });
    }

    pub fn pushGlyph(
        self: *RenderBatch,
        allocator: std.mem.Allocator,
        cell_x: i32,
        cell_y: i32,
        metrics: types.CellMetrics,
        glyph: types.AtlasGlyph,
        atlas_w: u16,
        atlas_h: u16,
        fg: types.Rgba,
    ) !void {
        if (glyph.width == 0 or glyph.height == 0 or atlas_w == 0 or atlas_h == 0) return;
        // Color glyphs keep their own colors; only the alpha (dim text) applies.
        const rgba = (if (glyph.is_color) types.Rgba{ .r = 255, .g = 255, .b = 255, .a = fg.a } else fg).toNorm();
        const top = cell_y + @as(i32, metrics.ascender_px) - @as(i32, glyph.bearing_y);
        try self.glyphs.append(allocator, .{
            .x = @floatFromInt(cell_x + @as(i32, glyph.bearing_x)),
            .y = @floatFromInt(top),
            .w = @floatFromInt(glyph.width),
            .h = @floatFromInt(glyph.height),
            .u0 = @as(f32, @floatFromInt(glyph.atlas_x)) / @as(f32, @floatFromInt(atlas_w)),
            .v0 = @as(f32, @floatFromInt(glyph.atlas_y)) / @as(f32, @floatFromInt(atlas_h)),
            .u1 = @as(f32, @floatFromInt(glyph.atlas_x + glyph.width)) / @as(f32, @floatFromInt(atlas_w)),
            .v1 = @as(f32, @floatFromInt(glyph.atlas_y + glyph.height)) / @as(f32, @floatFromInt(atlas_h)),
            .r = rgba[0],
            .g = rgba[1],
            .b = rgba[2],
            .a = rgba[3],
            .kind = if (glyph.is_color) 1.0 else 0.0,
        });
    }

    pub fn pushCursor(
        self: *RenderBatch,
        allocator: std.mem.Allocator,
        cell_x: i32,
        cell_y: i32,
        metrics: types.CellMetrics,
        shape: types.CursorShape,
        color: types.Rgba,
    ) !void {
        const w: i32 = metrics.width_px;
        const h: i32 = metrics.height_px;
        const rect = switch (shape) {
            .block => types.RectPx{ .x = cell_x, .y = cell_y, .w = w, .h = h },
            .underline => types.RectPx{ .x = cell_x, .y = cell_y + h - 2, .w = w, .h = 2 },
            .bar => types.RectPx{ .x = cell_x, .y = cell_y, .w = 2, .h = h },
        };
        try self.pushSolid(allocator, rect, color);
    }

    pub fn pushUnderline(
        self: *RenderBatch,
        allocator: std.mem.Allocator,
        cell_x: i32,
        cell_y: i32,
        cell_span: u16,
        metrics: types.CellMetrics,
        kind: types.UnderlineKind,
        color: types.Rgba,
    ) !void {
        if (kind == .none or cell_span == 0) return;
        const width = @as(i32, metrics.width_px) * @as(i32, cell_span);
        const thickness: i32 = @max(1, @as(i32, metrics.underline_thickness_px));
        const base_y = cell_y + @as(i32, metrics.ascender_px) + @as(i32, metrics.underline_pos_px);
        switch (kind) {
            .none => {},
            .single => try self.pushSolid(allocator, .{ .x = cell_x, .y = base_y, .w = width, .h = thickness }, color),
            .double => {
                try self.pushSolid(allocator, .{ .x = cell_x, .y = base_y, .w = width, .h = thickness }, color);
                try self.pushSolid(allocator, .{ .x = cell_x, .y = base_y + thickness + 1, .w = width, .h = thickness }, color);
            },
            .dotted => {
                var x = cell_x;
                while (x < cell_x + width) : (x += 2) {
                    try self.pushSolid(allocator, .{ .x = x, .y = base_y, .w = @min(1, cell_x + width - x), .h = thickness }, color);
                }
            },
            .dashed => {
                var x = cell_x;
                while (x < cell_x + width) : (x += 6) {
                    try self.pushSolid(allocator, .{ .x = x, .y = base_y, .w = @min(4, cell_x + width - x), .h = thickness }, color);
                }
            },
            .curly => {
                var x = cell_x;
                var step: usize = 0;
                while (x < cell_x + width) : (step += 1) {
                    const segment_w = @min(2, cell_x + width - x);
                    const y = base_y + if (step % 2 == 0) @as(i32, 0) else @as(i32, 1);
                    try self.pushSolid(allocator, .{ .x = x, .y = y, .w = segment_w, .h = 1 }, color);
                    x += segment_w;
                }
            },
        }
    }

    pub fn pushStrikethrough(
        self: *RenderBatch,
        allocator: std.mem.Allocator,
        cell_x: i32,
        cell_y: i32,
        cell_span: u16,
        metrics: types.CellMetrics,
        color: types.Rgba,
    ) !void {
        if (cell_span == 0) return;
        const width = @as(i32, metrics.width_px) * @as(i32, cell_span);
        const height: i32 = @max(1, @as(i32, metrics.underline_thickness_px));
        try self.pushSolid(allocator, .{
            .x = cell_x,
            .y = cell_y + @divTrunc(@as(i32, metrics.height_px) - height, 2),
            .w = width,
            .h = height,
        }, color);
    }

    pub fn pushSplitBorder(
        self: *RenderBatch,
        allocator: std.mem.Allocator,
        pane_rect: types.RectPx,
        thickness: i32,
        color: types.Rgba,
    ) !void {
        if (thickness <= 0 or pane_rect.w <= 0 or pane_rect.h <= 0) return;
        const edge_w = @min(thickness, pane_rect.w);
        const edge_h = @min(thickness, pane_rect.h);
        try self.pushSolid(allocator, .{ .x = pane_rect.x, .y = pane_rect.y, .w = pane_rect.w, .h = edge_h }, color);
        try self.pushSolid(allocator, .{ .x = pane_rect.x, .y = pane_rect.y + pane_rect.h - edge_h, .w = pane_rect.w, .h = edge_h }, color);
        try self.pushSolid(allocator, .{ .x = pane_rect.x, .y = pane_rect.y, .w = edge_w, .h = pane_rect.h }, color);
        try self.pushSolid(allocator, .{ .x = pane_rect.x + pane_rect.w - edge_w, .y = pane_rect.y, .w = edge_w, .h = pane_rect.h }, color);
    }

    pub fn pushBoxDrawing(
        self: *RenderBatch,
        allocator: std.mem.Allocator,
        cp: u21,
        cell_x: i32,
        cell_y: i32,
        metrics: types.CellMetrics,
        fg: types.Rgba,
    ) !bool {
        const cell_w: i32 = metrics.width_px;
        const cell_h: i32 = metrics.height_px;
        if (cell_w <= 0 or cell_h <= 0) return false;
        switch (cp) {
            0x2588 => try self.pushSolid(allocator, .{ .x = cell_x, .y = cell_y, .w = cell_w, .h = cell_h }, fg),
            0x2580 => try self.pushSolid(allocator, .{ .x = cell_x, .y = cell_y, .w = cell_w, .h = @divTrunc(cell_h + 1, 2) }, fg),
            0x2584 => try self.pushSolid(allocator, .{ .x = cell_x, .y = cell_y + @divTrunc(cell_h, 2), .w = cell_w, .h = cell_h - @divTrunc(cell_h, 2) }, fg),
            0x258c => try self.pushSolid(allocator, .{ .x = cell_x, .y = cell_y, .w = @divTrunc(cell_w + 1, 2), .h = cell_h }, fg),
            0x2590 => try self.pushSolid(allocator, .{ .x = cell_x + @divTrunc(cell_w, 2), .y = cell_y, .w = cell_w - @divTrunc(cell_w, 2), .h = cell_h }, fg),
            0x2500,
            0x2501,
            0x2502,
            0x2503,
            0x250c,
            0x2510,
            0x2514,
            0x2518,
            0x251c,
            0x2524,
            0x252c,
            0x2534,
            0x253c,
            0x256d,
            0x256e,
            0x256f,
            0x2570,
            => {
                const heavy = cp == 0x2501 or cp == 0x2503;
                const stroke: i32 = @min(if (heavy) @max(2, @as(i32, metrics.underline_thickness_px)) else @max(1, @as(i32, metrics.underline_thickness_px)), @min(cell_w, cell_h));
                const cx = cell_x + @divTrunc(cell_w - stroke, 2);
                const cy = cell_y + @divTrunc(cell_h - stroke, 2);
                const left = switch (cp) {
                    0x2510, 0x2518, 0x2524, 0x252c, 0x2534, 0x253c, 0x256e, 0x256f => true,
                    0x2500, 0x2501 => true,
                    else => false,
                };
                const right = switch (cp) {
                    0x2500, 0x2501, 0x250c, 0x2514, 0x251c, 0x252c, 0x2534, 0x253c, 0x256d, 0x2570 => true,
                    else => false,
                };
                const up = switch (cp) {
                    0x2502, 0x2503, 0x2514, 0x2518, 0x251c, 0x2524, 0x2534, 0x253c, 0x256f, 0x2570 => true,
                    else => false,
                };
                const down = switch (cp) {
                    0x2502, 0x2503, 0x250c, 0x2510, 0x251c, 0x2524, 0x252c, 0x253c, 0x256d, 0x256e => true,
                    else => false,
                };
                if (left) try self.pushSolid(allocator, .{ .x = cell_x, .y = cy, .w = cx - cell_x + stroke, .h = stroke }, fg);
                if (right) try self.pushSolid(allocator, .{ .x = cx, .y = cy, .w = cell_x + cell_w - cx, .h = stroke }, fg);
                if (up) try self.pushSolid(allocator, .{ .x = cx, .y = cell_y, .w = stroke, .h = cy - cell_y + stroke }, fg);
                if (down) try self.pushSolid(allocator, .{ .x = cx, .y = cy, .w = stroke, .h = cell_y + cell_h - cy }, fg);
            },
            else => return false,
        }
        return true;
    }
};

pub const GlRenderer = struct {
    gl: GlApi,
    solid_program: u32,
    glyph_program: u32,
    solid_vao: u32,
    solid_vbo: u32,
    glyph_vao: u32,
    glyph_vbo: u32,
    atlas_texture: u32,
    solid_viewport: i32,
    glyph_viewport: i32,
    atlas_uniform: i32,

    pub fn init(loader: LoaderFn) !GlRenderer {
        const gl = try GlApi.load(loader);
        const solid_program = try makeProgram(gl, solid_vertex_shader, solid_fragment_shader);
        errdefer gl.delete_program(solid_program);
        const glyph_program = try makeProgram(gl, glyph_vertex_shader, glyph_fragment_shader);
        errdefer gl.delete_program(glyph_program);

        var renderer = GlRenderer{
            .gl = gl,
            .solid_program = solid_program,
            .glyph_program = glyph_program,
            .solid_vao = 0,
            .solid_vbo = 0,
            .glyph_vao = 0,
            .glyph_vbo = 0,
            .atlas_texture = 0,
            .solid_viewport = gl.get_uniform_location(solid_program, "u_viewport"),
            .glyph_viewport = gl.get_uniform_location(glyph_program, "u_viewport"),
            .atlas_uniform = gl.get_uniform_location(glyph_program, "u_atlas"),
        };
        gl.gen_vertex_arrays(1, @ptrCast(&renderer.solid_vao));
        gl.gen_buffers(1, @ptrCast(&renderer.solid_vbo));
        gl.bind_vertex_array(renderer.solid_vao);
        gl.bind_buffer(GL_ARRAY_BUFFER, renderer.solid_vbo);
        configureAttribute(gl, 0, 4, @offsetOf(types.SolidQuad, "x"), @sizeOf(types.SolidQuad));
        configureAttribute(gl, 1, 4, @offsetOf(types.SolidQuad, "r"), @sizeOf(types.SolidQuad));
        configureAttribute(gl, 2, 2, @offsetOf(types.SolidQuad, "radius"), @sizeOf(types.SolidQuad));

        gl.gen_vertex_arrays(1, @ptrCast(&renderer.glyph_vao));
        gl.gen_buffers(1, @ptrCast(&renderer.glyph_vbo));
        gl.bind_vertex_array(renderer.glyph_vao);
        gl.bind_buffer(GL_ARRAY_BUFFER, renderer.glyph_vbo);
        configureAttribute(gl, 0, 4, @offsetOf(types.GlyphQuad, "x"), @sizeOf(types.GlyphQuad));
        configureAttribute(gl, 1, 4, @offsetOf(types.GlyphQuad, "u0"), @sizeOf(types.GlyphQuad));
        configureAttribute(gl, 2, 4, @offsetOf(types.GlyphQuad, "r"), @sizeOf(types.GlyphQuad));
        configureAttribute(gl, 3, 1, @offsetOf(types.GlyphQuad, "kind"), @sizeOf(types.GlyphQuad));
        gl.gen_textures(1, @ptrCast(&renderer.atlas_texture));
        gl.bind_texture(GL_TEXTURE_2D, renderer.atlas_texture);
        gl.tex_parameter_i(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        gl.tex_parameter_i(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        gl.tex_parameter_i(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        gl.tex_parameter_i(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        gl.use_program(glyph_program);
        gl.uniform_1i(renderer.atlas_uniform, 0);
        gl.bind_vertex_array(0);
        return renderer;
    }

    pub fn deinit(self: *GlRenderer) void {
        self.gl.delete_textures(1, @ptrCast(&self.atlas_texture));
        self.gl.delete_buffers(1, @ptrCast(&self.solid_vbo));
        self.gl.delete_buffers(1, @ptrCast(&self.glyph_vbo));
        self.gl.delete_vertex_arrays(1, @ptrCast(&self.solid_vao));
        self.gl.delete_vertex_arrays(1, @ptrCast(&self.glyph_vao));
        self.gl.delete_program(self.solid_program);
        self.gl.delete_program(self.glyph_program);
        self.* = undefined;
    }

    pub fn uploadAtlas(self: *GlRenderer, width: u16, height: u16, pixels: []const u8) void {
        self.gl.active_texture(GL_TEXTURE0);
        self.gl.bind_texture(GL_TEXTURE_2D, self.atlas_texture);
        self.gl.pixel_store_i(GL_UNPACK_ALIGNMENT, 1);
        self.gl.tex_image_2d(GL_TEXTURE_2D, 0, GL_RGBA8, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, pixels.ptr);
    }

    pub fn render(self: *GlRenderer, viewport_w: u32, viewport_h: u32, clear_color: types.Rgba, batch: *const RenderBatch) void {
        const rgba = clear_color.toNorm();
        self.gl.viewport(0, 0, @intCast(viewport_w), @intCast(viewport_h));
        self.gl.clear_color(rgba[0], rgba[1], rgba[2], rgba[3]);
        self.gl.clear(GL_COLOR_BUFFER_BIT);
        self.gl.enable(GL_BLEND);
        self.gl.blend_func(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
        // Two passes, so an overlay covers the text below it.
        const solids_split = @min(batch.overlay_solids orelse batch.solids.items.len, batch.solids.items.len);
        const glyphs_split = @min(batch.overlay_glyphs orelse batch.glyphs.items.len, batch.glyphs.items.len);
        self.drawSolids(viewport_w, viewport_h, batch.solids.items[0..solids_split]);
        self.drawGlyphs(viewport_w, viewport_h, batch.glyphs.items[0..glyphs_split]);
        self.drawSolids(viewport_w, viewport_h, batch.solids.items[solids_split..]);
        self.drawGlyphs(viewport_w, viewport_h, batch.glyphs.items[glyphs_split..]);
        self.gl.bind_vertex_array(0);
    }

    fn drawSolids(self: *GlRenderer, viewport_w: u32, viewport_h: u32, quads: []const types.SolidQuad) void {
        if (quads.len == 0) return;
        self.gl.use_program(self.solid_program);
        self.gl.uniform_2f(self.solid_viewport, @floatFromInt(viewport_w), @floatFromInt(viewport_h));
        self.gl.bind_vertex_array(self.solid_vao);
        self.gl.bind_buffer(GL_ARRAY_BUFFER, self.solid_vbo);
        self.gl.buffer_data(GL_ARRAY_BUFFER, @intCast(quads.len * @sizeOf(types.SolidQuad)), quads.ptr, GL_STREAM_DRAW);
        self.gl.draw_arrays_instanced(GL_TRIANGLES, 0, 6, @intCast(quads.len));
    }

    fn drawGlyphs(self: *GlRenderer, viewport_w: u32, viewport_h: u32, quads: []const types.GlyphQuad) void {
        if (quads.len == 0) return;
        self.gl.use_program(self.glyph_program);
        self.gl.uniform_2f(self.glyph_viewport, @floatFromInt(viewport_w), @floatFromInt(viewport_h));
        self.gl.active_texture(GL_TEXTURE0);
        self.gl.bind_texture(GL_TEXTURE_2D, self.atlas_texture);
        self.gl.bind_vertex_array(self.glyph_vao);
        self.gl.bind_buffer(GL_ARRAY_BUFFER, self.glyph_vbo);
        self.gl.buffer_data(GL_ARRAY_BUFFER, @intCast(quads.len * @sizeOf(types.GlyphQuad)), quads.ptr, GL_STREAM_DRAW);
        self.gl.draw_arrays_instanced(GL_TRIANGLES, 0, 6, @intCast(quads.len));
    }
};

fn configureAttribute(gl: GlApi, index: u32, components: i32, offset: usize, stride: usize) void {
    gl.enable_vertex_attrib_array(index);
    gl.vertex_attrib_pointer(index, components, GL_FLOAT, GL_FALSE, @intCast(stride), @ptrFromInt(offset));
    gl.vertex_attrib_divisor(index, 1);
}

fn makeProgram(gl: GlApi, vertex_source: []const u8, fragment_source: []const u8) !u32 {
    const vertex = try compileShader(gl, GL_VERTEX_SHADER, vertex_source);
    defer gl.delete_shader(vertex);
    const fragment = try compileShader(gl, GL_FRAGMENT_SHADER, fragment_source);
    defer gl.delete_shader(fragment);
    const program = gl.create_program();
    if (program == 0) return error.ProgramCreationFailed;
    errdefer gl.delete_program(program);
    gl.attach_shader(program, vertex);
    gl.attach_shader(program, fragment);
    gl.link_program(program);
    var status: i32 = 0;
    gl.get_program_iv(program, GL_LINK_STATUS, &status);
    if (status == 0) {
        var log: [1024]u8 = undefined;
        var written: i32 = 0;
        gl.get_program_info_log(program, log.len, &written, &log);
        return error.ProgramLinkFailed;
    }
    return program;
}

fn compileShader(gl: GlApi, shader_type: u32, source: []const u8) !u32 {
    const shader = gl.create_shader(shader_type);
    if (shader == 0) return error.ShaderCreationFailed;
    errdefer gl.delete_shader(shader);
    const source_z = try std.heap.page_allocator.dupeZ(u8, source);
    defer std.heap.page_allocator.free(source_z);
    const sources = [_][*:0]const u8{source_z.ptr};
    gl.shader_source(shader, 1, &sources, null);
    gl.compile_shader(shader);
    var status: i32 = 0;
    gl.get_shader_iv(shader, GL_COMPILE_STATUS, &status);
    if (status == 0) {
        var log: [1024]u8 = undefined;
        var written: i32 = 0;
        gl.get_shader_info_log(shader, log.len, &written, &log);
        return error.ShaderCompileFailed;
    }
    return shader;
}

const GL_ARRAY_BUFFER = 0x8892;
const GL_BLEND = 0x0BE2;
const GL_CLAMP_TO_EDGE = 0x812F;
const GL_COLOR_BUFFER_BIT = 0x00004000;
const GL_COMPILE_STATUS = 0x8B81;
const GL_FLOAT = 0x1406;
const GL_LINEAR = 0x2601;
const GL_LINK_STATUS = 0x8B82;
const GL_ONE_MINUS_SRC_ALPHA = 0x0303;
const GL_RGBA = 0x1908;
const GL_RGBA8 = 0x8058;
const GL_SRC_ALPHA = 0x0302;
const GL_STREAM_DRAW = 0x88E0;
const GL_TEXTURE0 = 0x84C0;
const GL_TEXTURE_2D = 0x0DE1;
const GL_TEXTURE_MAG_FILTER = 0x2800;
const GL_TEXTURE_MIN_FILTER = 0x2801;
const GL_TEXTURE_WRAP_S = 0x2802;
const GL_TEXTURE_WRAP_T = 0x2803;
const GL_TRIANGLES = 0x0004;
const GL_UNPACK_ALIGNMENT = 0x0CF5;
const GL_UNSIGNED_BYTE = 0x1401;
const GL_VERTEX_SHADER = 0x8B31;
const GL_FRAGMENT_SHADER = 0x8B30;
const GL_FALSE = 0;

test "GlApi load rejects a missing symbol" {
    const null_loader = struct {
        fn load(_: [*:0]const u8) callconv(.c) ?*const anyopaque {
            return null;
        }
    }.load;
    try std.testing.expectError(error.MissingGlSymbol, GlApi.load(null_loader));
}

test "embedded shaders declare the OpenGL 3.3 contract" {
    for ([_][]const u8{ solid_vertex_shader, solid_fragment_shader, glyph_vertex_shader, glyph_fragment_shader }) |shader| {
        try std.testing.expect(std.mem.startsWith(u8, shader, "#version 330 core"));
    }
    try std.testing.expect(std.mem.indexOf(u8, solid_vertex_shader, "u_viewport") != null);
    try std.testing.expect(std.mem.indexOf(u8, glyph_vertex_shader, "u_viewport") != null);
    try std.testing.expect(std.mem.indexOf(u8, glyph_fragment_shader, "u_atlas") != null);
}

test "RenderBatch builds solids and glyphs with baseline placement and normalized UVs" {
    var batch = RenderBatch.init();
    defer batch.deinit(std.testing.allocator);
    const color = types.Rgba{ .r = 255, .g = 128, .b = 0, .a = 255 };
    try batch.pushSolid(std.testing.allocator, .{ .x = 3, .y = 4, .w = 5, .h = 6 }, color);
    try std.testing.expectEqual(@as(usize, 1), batch.solids.items.len);
    try std.testing.expectEqual(@as(f32, 3), batch.solids.items[0].x);
    try std.testing.expectEqual(@as(f32, 128.0 / 255.0), batch.solids.items[0].g);
    const metrics = types.CellMetrics{ .width_px = 8, .height_px = 16, .ascender_px = 12, .descender_px = -4, .underline_pos_px = 1, .underline_thickness_px = 1 };
    const glyph = types.AtlasGlyph{ .atlas_x = 10, .atlas_y = 20, .width = 6, .height = 9, .bearing_x = -1, .bearing_y = 8, .advance_px = 7 };
    try batch.pushGlyph(std.testing.allocator, 40, 50, metrics, glyph, 100, 80, color);
    try std.testing.expectEqual(@as(usize, 1), batch.glyphs.items.len);
    const quad = batch.glyphs.items[0];
    try std.testing.expectEqual(@as(f32, 39), quad.x);
    try std.testing.expectEqual(@as(f32, 54), quad.y);
    try std.testing.expectEqual(@as(f32, 0.1), quad.u0);
    try std.testing.expectEqual(@as(f32, 0.25), quad.v0);
    try std.testing.expectEqual(@as(f32, 0.16), quad.u1);
    try std.testing.expectEqual(@as(f32, 0.3625), quad.v1);
    try batch.pushGlyph(std.testing.allocator, 0, 0, metrics, .{ .atlas_x = 0, .atlas_y = 0, .width = 0, .height = 4, .bearing_x = 0, .bearing_y = 0, .advance_px = 4 }, 100, 80, color);
    try std.testing.expectEqual(@as(usize, 1), batch.glyphs.items.len);
}

test "cursor underline and split border quads use exact coordinates" {
    var batch = RenderBatch.init();
    defer batch.deinit(std.testing.allocator);
    const metrics = types.CellMetrics{ .width_px = 8, .height_px = 16, .ascender_px = 12, .descender_px = -4, .underline_pos_px = 1, .underline_thickness_px = 1 };
    const color = types.Rgba.fromHex(0xffffff);
    try batch.pushCursor(std.testing.allocator, 10, 20, metrics, .block, color);
    try batch.pushCursor(std.testing.allocator, 10, 20, metrics, .underline, color);
    try batch.pushCursor(std.testing.allocator, 10, 20, metrics, .bar, color);
    try std.testing.expectEqual(@as(usize, 3), batch.solids.items.len);
    try std.testing.expectEqual(types.SolidQuad{ .x = 10, .y = 20, .w = 8, .h = 16, .r = 1, .g = 1, .b = 1, .a = 1 }, batch.solids.items[0]);
    try std.testing.expectEqual(@as(f32, 34), batch.solids.items[1].y);
    try std.testing.expectEqual(@as(f32, 2), batch.solids.items[1].h);
    try std.testing.expectEqual(@as(f32, 2), batch.solids.items[2].w);
    batch.clear();
    try batch.pushUnderline(std.testing.allocator, 4, 10, 2, metrics, .single, color);
    try std.testing.expectEqual(@as(usize, 1), batch.solids.items.len);
    try std.testing.expectEqual(@as(f32, 23), batch.solids.items[0].y);
    batch.clear();
    try batch.pushUnderline(std.testing.allocator, 4, 10, 2, metrics, .double, color);
    try std.testing.expectEqual(@as(usize, 2), batch.solids.items.len);
    try std.testing.expectEqual(@as(f32, 25), batch.solids.items[1].y);
    batch.clear();
    try batch.pushUnderline(std.testing.allocator, 4, 10, 1, metrics, .curly, color);
    try std.testing.expectEqual(@as(usize, 4), batch.solids.items.len);
    batch.clear();
    try batch.pushUnderline(std.testing.allocator, 4, 10, 1, metrics, .none, color);
    try std.testing.expectEqual(@as(usize, 0), batch.solids.items.len);
    try batch.pushSplitBorder(std.testing.allocator, .{ .x = 2, .y = 3, .w = 20, .h = 10 }, 2, color);
    try std.testing.expectEqual(@as(usize, 4), batch.solids.items.len);
    try std.testing.expectEqual(types.SolidQuad{ .x = 2, .y = 3, .w = 20, .h = 2, .r = 1, .g = 1, .b = 1, .a = 1 }, batch.solids.items[0]);
    try std.testing.expectEqual(@as(f32, 20), batch.solids.items[3].x);
}

test "box drawing characters emit pixel aligned connected geometry" {
    var batch = RenderBatch.init();
    defer batch.deinit(std.testing.allocator);
    const metrics = types.CellMetrics{ .width_px = 8, .height_px = 12, .ascender_px = 9, .descender_px = -3, .underline_pos_px = 1, .underline_thickness_px = 1 };
    const fg = types.Rgba.fromHex(0xffffff);
    const cp_list = [_]u21{ 0x2500, 0x2502, 0x250c, 0x253c, 0x2588, 0x2580, 0x2584 };
    for (cp_list) |cp| {
        batch.clear();
        try std.testing.expect(try batch.pushBoxDrawing(std.testing.allocator, cp, 5, 7, metrics, fg));
        try std.testing.expect(batch.solids.items.len > 0);
        for (batch.solids.items) |quad| {
            try std.testing.expectEqual(@floor(quad.x), quad.x);
            try std.testing.expectEqual(@floor(quad.y), quad.y);
            try std.testing.expect(quad.w > 0 and quad.h > 0);
        }
    }
    batch.clear();
    try std.testing.expect(!(try batch.pushBoxDrawing(std.testing.allocator, 'A', 0, 0, metrics, fg)));
    try std.testing.expectEqual(@as(usize, 0), batch.solids.items.len);
}

test "RenderBatch clear retains allocations across frames" {
    var batch = RenderBatch.init();
    defer batch.deinit(std.testing.allocator);
    try batch.pushSolid(std.testing.allocator, .{ .x = 0, .y = 0, .w = 1, .h = 1 }, types.Rgba.fromHex(0));
    try batch.pushGlyph(std.testing.allocator, 0, 0, .{ .width_px = 1, .height_px = 1, .ascender_px = 1, .descender_px = 0, .underline_pos_px = 0, .underline_thickness_px = 1 }, .{ .atlas_x = 0, .atlas_y = 0, .width = 1, .height = 1, .bearing_x = 0, .bearing_y = 0, .advance_px = 1 }, 1, 1, types.Rgba.fromHex(0xffffff));
    const solid_capacity = batch.solids.capacity;
    const glyph_capacity = batch.glyphs.capacity;
    batch.clear();
    try std.testing.expectEqual(@as(usize, 0), batch.solids.items.len);
    try std.testing.expectEqual(@as(usize, 0), batch.glyphs.items.len);
    try batch.pushSolid(std.testing.allocator, .{ .x = 1, .y = 1, .w = 2, .h = 2 }, types.Rgba.fromHex(0xffffff));
    try batch.pushGlyph(std.testing.allocator, 0, 0, .{ .width_px = 1, .height_px = 1, .ascender_px = 1, .descender_px = 0, .underline_pos_px = 0, .underline_thickness_px = 1 }, .{ .atlas_x = 0, .atlas_y = 0, .width = 1, .height = 1, .bearing_x = 0, .bearing_y = 0, .advance_px = 1 }, 1, 1, types.Rgba.fromHex(0xffffff));
    try std.testing.expectEqual(solid_capacity, batch.solids.capacity);
    try std.testing.expectEqual(glyph_capacity, batch.glyphs.capacity);
}

test "beginOverlay marks where the covering layer starts and clear resets it" {
    const allocator = std.testing.allocator;
    var batch = RenderBatch.init();
    defer batch.deinit(allocator);
    const rect = types.RectPx{ .x = 0, .y = 0, .w = 4, .h = 4 };
    const color = types.Rgba.fromHex(0xFFFFFF);
    try batch.pushSolid(allocator, rect, color);
    batch.beginOverlay();
    try batch.pushSolid(allocator, rect, color);
    try std.testing.expectEqual(@as(?usize, 1), batch.overlay_solids);
    try std.testing.expectEqual(@as(?usize, 0), batch.overlay_glyphs);
    batch.clear();
    try std.testing.expectEqual(@as(?usize, null), batch.overlay_solids);
}
