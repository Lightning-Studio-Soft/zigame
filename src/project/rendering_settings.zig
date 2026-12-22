//! Saved rendering defaults: post-processing, where a camera's PostProcess
//! component takes precedence, and how much memory textures may take. Pure data
//! and validation, independent of the renderer and GPU backend.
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

/// How the project's textures are held (docs/ASSETS.md → "Streamed textures").
/// Presentation only: nothing a tick reads depends on it.
pub const Textures = struct {
    /// Megabytes of graphics memory they may take. While all of them fit, each
    /// is whole; over it, each has the levels the screen shows.
    budget_mb: u32 = 2048,
    /// Off, every texture is whole, whatever that takes.
    streaming: bool = true,

    pub const most_mb = 1024 * 1024;

    pub fn validate(self: Textures) Error!void {
        if (self.budget_mb == 0 or self.budget_mb > most_mb) return error.InvalidRenderingSettings;
    }
};

pub const Settings = struct {
    /// Null keeps the renderer's existing path when the camera has no override.
    post_process: ?PostProcess = null,
    /// Null is `Textures` as it starts.
    textures: ?Textures = null,

    pub fn validate(self: Settings) Error!void {
        if (self.post_process) |post| try post.validate();
        if (self.textures) |textures| try textures.validate();
    }

    /// What holds, saved or not: the answer to a person or an agent who asks.
    pub fn resolved(self: Settings) Settings {
        return .{ .post_process = self.post_process, .textures = self.textures orelse .{} };
    }

    /// Normalized saved defaults: an explicit null for post-processing that is
    /// unset, any other part only when it is set. The editor's page writes its
    /// draft back with this, as a patch: a part it has no rows for must not be
    /// in it, neither with values nor as a null, which would remove it.
    pub fn json(self: Settings, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        var stream: std.json.Stringify = .{ .writer = &writer.writer, .options = .{ .whitespace = .indent_2 } };
        self.writeParts(&stream) catch return error.OutOfMemory;
        return writer.toOwnedSlice();
    }

    fn writeParts(self: Settings, stream: *std.json.Stringify) std.json.Stringify.Error!void {
        try stream.beginObject();
        inline for (@typeInfo(Settings).@"struct".field_names) |name| {
            const always = comptime std.mem.eql(u8, name, "post_process");
            if (always or @field(self, name) != null) {
                try stream.objectField(name);
                try stream.write(@field(self, name));
            }
        }
        try stream.endObject();
    }
};

/// The fields of one part of the settings, or null: there is no such part.
fn fieldsOf(part: []const u8) ?[]const [:0]const u8 {
    if (std.mem.eql(u8, part, "post_process")) return @typeInfo(PostProcess).@"struct".field_names;
    if (std.mem.eql(u8, part, "textures")) return @typeInfo(Textures).@"struct".field_names;
    return null;
}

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
        const names = fieldsOf(entry.key_ptr.*) orelse return error.InvalidRenderingSettings;
        const part = entry.value_ptr.*;
        if (part == .null) continue;
        if (part != .object) return error.InvalidRenderingSettings;
        var fields = part.object.iterator();
        while (fields.next()) |field| {
            for (names) |name| {
                if (std.mem.eql(u8, field.key_ptr.*, name)) break;
            } else return error.InvalidRenderingSettings;
        }
    }
    var object: std.json.ObjectMap = .empty;
    try object.put(arena.allocator(), "rendering", value);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(std.json.Value{ .object = object }, .{}, &writer.writer) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}
