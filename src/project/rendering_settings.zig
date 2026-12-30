//! Saved rendering defaults: post-processing, where a camera's PostProcess
//! component takes precedence, and how much memory textures may take. Pure data
//! and validation, independent of the renderer and GPU backend.
const std = @import("std");

pub const Error = error{InvalidRenderingSettings};
pub const Tonemap = enum { aces, reinhard, none };
const BouncedLight = @import("../components/environment.zig").BouncedLight;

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

/// How large the scene is drawn against the screen it is shown on
/// (docs/RENDERING.md -> "Render scale"). The HUD, the screens and the text
/// are always drawn at the screen's own size.
pub const Resolution = struct {
    /// The drawn picture's side as a share of the screen's: 0.5 draws a quarter
    /// of the pixels, 2 draws four times as many and averages them.
    scale: f32 = 1,
    /// The least and the most a player may choose instead (`Setting`
    /// `render_scale`); `scale` itself is always allowed.
    min_scale: f32 = 0.5,
    max_scale: f32 = 1,
    /// Frames a second a window holds by drawing the scene smaller when the GPU
    /// is late and larger when it has time, between `min_scale` and `max_scale`,
    /// from `scale` on (`gpu/scale_hold.zig`); 0 leaves the scale alone. A
    /// picture somebody asks for is always drawn at `scale`.
    frame_rate: f32 = 0,
    /// With a frame rate, auto times the scene before settling on a picture.
    /// Project preserves the authored settings and the adapter's fur default.
    quality: Quality = .project,
    /// Optional number or flag. While zero or missing, keep the last choice
    /// and scale. For example, a game can allow changes only on its title.
    quality_when: []const u8 = "",
    /// How the picture is made the size of the screen.
    upscaler: Upscaler = .temporal,
    /// How much of the sharpness an average over time loses is given back, 0
    /// to 1; `temporal` only.
    sharpness: f32 = 0.5,

    /// Explicit levels also let the bench draw what the window selected.
    pub const Quality = enum {
        project,
        auto,
        standard,
        balanced,
        low,
        minimum,

        /// The sun uses its fixed filter at these levels.
        pub fn hardSun(self: Quality) bool {
            return self == .balanced or self == .low or self == .minimum;
        }

        /// Auto coats have a twelve-layer ceiling here. Explicit coats stay put.
        pub fn economical(self: Quality) bool {
            return self == .low or self == .minimum;
        }

        /// How much of water one sees into is drawn here (docs/RENDERING.md → "Water one
        /// sees into").
        pub fn water(self: Quality) WaterDetail {
            return switch (self) {
                .project, .auto, .standard => .full,
                .balanced => .less,
                .low, .minimum => .least,
            };
        }

        /// What is made here of the light a scene lets bounce. Never `off`: that
        /// lets the sky into a closed room, and turns the night in it into day.
        pub fn bounces(self: Quality, asked: BouncedLight) BouncedLight {
            const most: BouncedLight = switch (self) {
                .project, .auto, .standard => return asked,
                .balanced => .medium,
                .low, .minimum => .low,
            };
            return if (@backingInt(asked) > @backingInt(most)) most else asked;
        }
    };

    pub const Upscaler = enum {
        /// From this frame and the ones before it: more detail than was drawn,
        /// and smooth edges. A frame with none before it, a frame drawn larger
        /// than the screen and a browser's frame use `spatial`.
        temporal,
        /// From this frame alone.
        spatial,
    };

    /// The smallest and the largest scale of all.
    pub const least_scale: f32 = 0.33;
    pub const most_scale: f32 = 2;

    /// The lowest and the highest frame rate that can be held.
    pub const least_rate: f32 = 15;
    pub const most_rate: f32 = 500;

    pub fn validate(self: Resolution) Error!void {
        for ([_]f32{ self.scale, self.min_scale, self.max_scale }) |scale| try range(scale, least_scale, most_scale);
        if (self.min_scale > self.max_scale) return error.InvalidRenderingSettings;
        if (self.frame_rate != 0) try range(self.frame_rate, least_rate, most_rate);
        if (self.quality_when.len > @import("../components/variables.zig").max_name_len) return error.InvalidRenderingSettings;
        try range(self.sharpness, 0, 1);
    }

    /// The least and the most the scale may become while the game runs.
    pub fn limits(self: Resolution) [2]f32 {
        return .{ @min(self.min_scale, self.scale), @max(self.max_scale, self.scale) };
    }
};

/// How much of its look a water one sees into has: all of it, all but what one would have
/// to look for, or plain water. `WATER_DETAIL` in `shaders/water.wgsl`.
pub const WaterDetail = enum(u2) { full, less, least };

/// `rendering.air_quality` in `project.json`.
pub const AirQuality = @import("../environment/air.zig").Quality;
/// `rendering.cloud_quality` in `project.json`.
pub const CloudQuality = @import("../environment/cloud_cover.zig").Quality;
/// `rendering.weather_quality` in `project.json`.
pub const WeatherQuality = @import("../environment/downfall.zig").Quality;

pub const Settings = struct {
    /// Null keeps the renderer's existing path when the camera has no override.
    post_process: ?PostProcess = null,
    /// Null draws the scene at the size of the screen.
    resolution: ?Resolution = null,
    /// How fine the grid behind `Environment.air` is (`environment/air.zig`):
    /// `auto` asks the graphics card. Null, left out of the file, is `auto`.
    air_quality: ?AirQuality = null,
    /// How large the picture of the clouds is and how closely it looks
    /// (`environment/cloud_cover.zig`), the same way.
    cloud_quality: ?CloudQuality = null,
    /// How many drops and flakes fall around the camera, and how fine the map
    /// is that knows the roofs (`environment/downfall.zig`), the same way.
    weather_quality: ?WeatherQuality = null,
    /// Null is `Textures` as it starts.
    textures: ?Textures = null,

    pub fn validate(self: Settings) Error!void {
        if (self.post_process) |post| try post.validate();
        if (self.resolution) |resolution| try resolution.validate();
        if (self.textures) |textures| try textures.validate();
    }

    /// The same for a photo (`zigame capture`): worth every pixel, it is never
    /// drawn smaller than it is.
    pub fn forPhoto(self: Settings) Settings {
        var settings = self;
        if (settings.resolution) |*resolution| resolution.scale = @max(resolution.scale, 1);
        return settings;
    }

    /// What holds, saved or not: the answer to a person or an agent who asks.
    pub fn resolved(self: Settings) Settings {
        var settings = self;
        if (settings.textures == null) settings.textures = .{};
        return settings;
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
        // Its value is checked with the merged manifest, like every other.
        if (std.mem.eql(u8, entry.key_ptr.*, "air_quality") or std.mem.eql(u8, entry.key_ptr.*, "cloud_quality") or std.mem.eql(u8, entry.key_ptr.*, "weather_quality")) continue;
        const known = if (std.mem.eql(u8, entry.key_ptr.*, "post_process"))
            onlyFieldsOf(PostProcess, entry.value_ptr.*)
        else if (std.mem.eql(u8, entry.key_ptr.*, "resolution"))
            onlyFieldsOf(Resolution, entry.value_ptr.*)
        else if (std.mem.eql(u8, entry.key_ptr.*, "textures"))
            onlyFieldsOf(Textures, entry.value_ptr.*)
        else
            false;
        if (!known) return error.InvalidRenderingSettings;
    }
    var object: std.json.ObjectMap = .empty;
    try object.put(arena.allocator(), "rendering", value);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(std.json.Value{ .object = object }, .{}, &writer.writer) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}

/// Whether `value` is null, or an object that names nothing `Block` lacks.
fn onlyFieldsOf(comptime Block: type, value: std.json.Value) bool {
    if (value == .null) return true;
    if (value != .object) return false;
    var fields = value.object.iterator();
    while (fields.next()) |field| {
        var known = false;
        inline for (@typeInfo(Block).@"struct".field_names) |name| {
            if (std.mem.eql(u8, field.key_ptr.*, name)) known = true;
        }
        if (!known) return false;
    }
    return true;
}
