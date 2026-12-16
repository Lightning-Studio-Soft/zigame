//! Saved rendering defaults; camera PostProcess components take precedence.
//! Pure data and validation, independent of the renderer and GPU backend.
const std = @import("std");

pub const Error = error{InvalidRenderingSettings};
pub const Tonemap = enum { aces, reinhard, none };

/// Shader-facing defaults use the same bounds as camera post processing.
pub const PostProcess = struct {
    enabled: bool = true,
    exposure: f32 = 0,
    tonemap: Tonemap = .aces,
    bloom: f32 = 0,
    bloom_threshold: f32 = 1,
    vignette: f32 = 0,
    saturation: f32 = 1,
    contrast: f32 = 1,
    color_tint: [3]f32 = .{ 1, 1, 1 },
    chromatic_aberration: f32 = 0,
    film_grain: f32 = 0,
    grain_seed: f32 = 0,
    fxaa: bool = false,
    ssao: f32 = 0,
    ssao_radius: f32 = 0.5,
    ssr: f32 = 0,
    ssr_distance: f32 = 30,
    ssr_thickness: f32 = 0.25,
    ssr_max_roughness: f32 = 0.5,
    depth_of_field: f32 = 0,
    focus_distance: f32 = 10,
    focus_range: f32 = 3,
    motion_blur: f32 = 0,
    taa: bool = false,
    // The stylized stages (docs/RENDERING.md -> "Stylized post"), so a level
    // whose camera has no PostProcess draws the project's art style too
    // ("Art styles"). The LUT, speed lines and impact frames are a camera's
    // and a moment's, never a project default.
    edges: f32 = 0,
    edge_color: [3]f32 = .{ 0, 0, 0 },
    edge_thickness: f32 = 1.5,
    pixelate: f32 = 0,
    posterize: f32 = 0,
    dither: f32 = 0,
    halftone: f32 = 0,
    halftone_size: f32 = 6,
    painterly: f32 = 0,
    crt: f32 = 0,
    crt_curvature: f32 = 0,
    god_rays: f32 = 0,
    god_rays_density: f32 = 0.9,

    /// Reject invalid authored values before changing the saved project.
    pub fn validate(self: PostProcess) Error!void {
        try range(self.exposure, -32, 32);
        try range(self.bloom, 0, 1);
        try range(self.bloom_threshold, 0, 1e6);
        try range(self.vignette, 0, 1);
        try range(self.saturation, 0, 1024);
        try range(self.contrast, 0, 1024);
        for (self.color_tint) |channel| try range(channel, 0, 1024);
        try range(self.chromatic_aberration, 0, 1);
        try range(self.film_grain, 0, 1);
        try range(self.grain_seed, -1e6, 1e6);
        try range(self.ssao, 0, 1);
        try range(self.ssao_radius, 0.05, 5);
        try range(self.ssr, 0, 1);
        try range(self.ssr_distance, 0.1, 1000);
        try range(self.ssr_thickness, 0.01, 10);
        try range(self.ssr_max_roughness, 0.05, 1);
        try range(self.depth_of_field, 0, 1);
        try range(self.focus_distance, 0.05, 10000);
        try range(self.focus_range, 0.01, 10000);
        try range(self.motion_blur, 0, 1);
        try range(self.edges, 0, 1);
        for (self.edge_color) |channel| try range(channel, 0, 1024);
        try range(self.edge_thickness, 1, 4);
        try range(self.pixelate, 0, 64);
        try range(self.posterize, 0, 32);
        try range(self.dither, 0, 1);
        try range(self.halftone, 0, 1);
        try range(self.halftone_size, 2, 32);
        try range(self.painterly, 0, 8);
        try range(self.crt, 0, 1);
        try range(self.crt_curvature, 0, 1);
        try range(self.god_rays, 0, 1);
        try range(self.god_rays_density, 0.5, 1);
    }
};

pub const Settings = struct {
    /// Null keeps the renderer's existing path when the camera has no override.
    post_process: ?PostProcess = null,

    pub fn validate(self: Settings) Error!void {
        if (self.post_process) |post| try post.validate();
    }

    /// Normalized saved defaults, including an explicit null when unset.
    pub fn json(self: Settings, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        std.json.Stringify.value(self, .{ .whitespace = .indent_2 }, &writer.writer) catch return error.OutOfMemory;
        return writer.toOwnedSlice();
    }
};

fn range(value: f32, minimum: f32, maximum: f32) Error!void {
    if (!std.math.isFinite(value) or value < minimum or value > maximum) return error.InvalidRenderingSettings;
}

/// Validate patch names; the merged manifest validates types and values. Null
/// removes a field, restoring its default. Unknown existing fields survive.
pub fn manifestPatch(allocator: std.mem.Allocator, json: []const u8) (Error || error{OutOfMemory})![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidRenderingSettings,
    };
    if (value != .object) return error.InvalidRenderingSettings;
    var entries = value.object.iterator();
    while (entries.next()) |entry| {
        if (!std.mem.eql(u8, entry.key_ptr.*, "post_process")) return error.InvalidRenderingSettings;
        const post = entry.value_ptr.*;
        if (post == .null) continue;
        if (post != .object) return error.InvalidRenderingSettings;
        var fields = post.object.iterator();
        while (fields.next()) |field| {
            var known = false;
            inline for (@typeInfo(PostProcess).@"struct".field_names) |name| {
                if (std.mem.eql(u8, field.key_ptr.*, name)) known = true;
            }
            if (!known) return error.InvalidRenderingSettings;
        }
    }
    var object: std.json.ObjectMap = .empty;
    try object.put(arena.allocator(), "rendering", value);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(std.json.Value{ .object = object }, .{}, &writer.writer) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}
