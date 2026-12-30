//! Water — a rectangle of moving water: a grid displaced by three rolling
//! waves, lit like any surface, translucent when its colour's alpha is below
//! one (docs/RENDERING.md → "Terrain and water").
//!
//! The surface lies in the entity's local XZ plane, centred on it. Its waves
//! are a pure function of the scene's clock, so a replay, a screenshot at a
//! given time and a web build all see the same water; a stopped scene's
//! water stands still. With an `Environment` the surface reflects the sky
//! (its image-based lighting), so low `roughness` reads as glassy water.
//!
//! **`clarity` above 0 is water one sees into** (docs/RENDERING.md → "Water one
//! sees into"): its colour grows with its depth, it bends what lies under it,
//! foams where it meets land and whatever stands in it, and throws patterns of
//! light on its floor. At 0, the default, it is the flat water a scene has always
//! had and nothing of the rest is read.
//!
//! **`shader` is water of the project's own** (docs/RENDERING.md → "Water of your
//! own"): a WGSL file that says how high the surface is, how it looks, or both,
//! over the same search for where the eye meets it.
const std = @import("std");
const zm = @import("zmath");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// One number for `Water.shader`.
pub const ShaderValue = struct { value: f32 = 0 };
/// How many of them there may be.
pub const most_values = 32;

pub const Water = struct {
    /// Width (X) and length (Z) in metres, before `Transform.scale`.
    size: math.Vec = .{ 20, 20, 0, 0 },
    /// Vertices along each side (2..256).
    resolution: u32 = 64,
    /// Linear RGB and opacity: below 1 alpha the water is see-through.
    color: math.Vec = .{ 0.05, 0.3, 0.45, 0.8 },
    /// Metres from the lowest trough to the highest crest, every wave together.
    wave_height: f32 = 0.2,
    /// Metres from one crest to the next, of the largest wave.
    wave_length: f32 = 6,
    /// How fast the largest wave travels, in metres per second (the smaller
    /// ones travel slower, as deep water's do).
    wave_speed: f32 = 1.2,
    /// Which way the largest wave travels, in degrees about Y (0 is +X).
    direction: f32 = 0,
    /// 0 a mirror, 1 matte.
    roughness: f32 = 0.08,
    /// Metres down one sees through it, and the switch of all that follows: 0
    /// is water of one colour and one opacity (`color`).
    clarity: f32 = 0,
    /// How much foam lies where it is shallow: along a shore and round what
    /// stands in it.
    foam: f32 = 0.6,
    /// Metres of depth the foam goes out to.
    foam_width: f32 = 0.35,
    /// The small waves the wind draws on it, over the large ones: 0 glassy, 1 a
    /// fresh wind.
    chop: f32 = 0.35,
    /// How strongly the sun's light, gathered by those waves, plays on its floor.
    caustics: f32 = 0.6,
    /// How strongly whoever wades, swims or falls into it stirs it: rings, foam,
    /// splashes and the drops that run off them. 0 leaves it alone.
    ripples: f32 = 1,
    /// Metres along the square round the camera in which it is stirred. Its cells
    /// grow with it: a leg wants 16, a ship 60.
    ripple_area: f32 = 16,
    /// How dark what it wets is: the ground under it, and a strip over its edge.
    wetness: f32 = 0.6,
    /// Metres of water under the surface. A camera in it sees as one does under
    /// water; one that is deeper is under its floor, in the dry.
    depth: f32 = 50,
    /// Metres from low water to high water: the whole surface rises and falls by it.
    tide: f32 = 0,
    /// Seconds from one high water to the next.
    tide_time: f32 = 600,
    /// Metres a second along the entity's X and Z that what drifts on it is carried:
    /// its foam and small waves, and what floats in a `Buoyancy` on the same entity.
    current: math.Vec = .{ 0, 0, 0, 0 },
    /// A WGSL file that draws it, and what that may read.
    shader: [128]u8 = @splat(0),
    shader_len: u8 = 0,
    shader_texture1: [128]u8 = @splat(0),
    shader_texture1_len: u8 = 0,
    shader_texture2: [128]u8 = @splat(0),
    shader_texture2_len: u8 = 0,
    /// How far under and over its rest a surface of `shader`'s own may be, metres. 0
    /// is the large waves' own height, for a file that leaves the surface alone.
    shader_reach: math.Vec = .{ 0, 0, 0, 0 },
    shader_values: [most_values]ShaderValue = @splat(.{}),
    shader_value_count: u8 = 0,

    /// The project's file that draws it, empty for the engine's own water.
    pub fn getShader(self: *const Water) []const u8 {
        return self.shader[0..self.shader_len];
    }

    pub fn setShader(self: *Water, path: []const u8) void {
        const len = @min(path.len, self.shader.len - 1);
        @memcpy(self.shader[0..len], path[0..len]);
        self.shader[len] = 0;
        self.shader_len = @intCast(len);
    }

    /// How far over its place the tide has it at `time`, metres. It begins half way
    /// up and rising.
    pub fn tideAt(self: *const Water, time: f32) f32 {
        if (!(self.tide != 0) or !std.math.isFinite(self.tide) or !(self.tide_time > 0)) return 0;
        return 0.5 * self.tide * sine(.steady, 2 * std.math.pi * @mod(time / self.tide_time, 1));
    }

    /// How fast that lifts it, metres a second.
    pub fn tideSpeed(self: *const Water, time: f32) f32 {
        if (!(self.tide != 0) or !std.math.isFinite(self.tide) or !(self.tide_time > 0)) return 0;
        const turns = 2 * std.math.pi / self.tide_time;
        return 0.5 * self.tide * turns * cosine(.steady, 2 * std.math.pi * @mod(time / self.tide_time, 1));
    }

    /// Whether it is drawn as water one sees into.
    pub fn isDeep(self: *const Water) bool {
        return self.clarity > 0 and std.math.isFinite(self.clarity);
    }
};

/// What the sines of the waves are made of.
pub const Sines = enum {
    /// Additions and multiplications, which every machine rounds alike
    /// (`math/steady.zig`): what a body floats on, what a script is told and what the
    /// graphics card is given.
    steady,
    /// The C library's: the grid a water without `clarity` has been drawn by since
    /// 1.0.0, whose pictures keep their every byte.
    library,
};

fn sine(comptime sines: Sines, angle: f32) f32 {
    return if (sines == .steady) zm.sin(angle) else @sin(angle);
}

fn cosine(comptime sines: Sines, angle: f32) f32 {
    return if (sines == .steady) zm.cos(angle) else @cos(angle);
}

/// One of the three waves `surfaceAt` sums.
pub const Wave = struct {
    /// Unit direction of travel in the XZ plane.
    direction: [2]f32,
    /// Radians per metre (2 pi / wavelength).
    number: f32,
    /// Metres from the rest level to a crest.
    amplitude: f32,
    /// Radians per second (the wave number times its speed).
    frequency: f32,
};

/// The three waves of `water`: the largest along `direction`, two smaller
/// ones crossing it (0.61 and 0.37 of its length, half and a quarter of its
/// height), each travelling at deep water's speed for its length. Their
/// heights add to at most `wave_height` from trough to crest.
pub fn waves(comptime sines: Sines, water: *const Water) [3]Wave {
    const weights = [3]f32{ 1.0, 0.5, 0.25 };
    const lengths = [3]f32{ 1.0, 0.61, 0.37 };
    const turns = [3]f32{ 0, 35, -55 };
    const total: f32 = weights[0] + weights[1] + weights[2];
    const base_length = @max(water.wave_length, 0.05);
    var out: [3]Wave = undefined;
    for (&out, weights, lengths, turns) |*wave, weight, length_ratio, turn| {
        const angle = (water.direction + turn) * (std.math.pi / 180.0);
        const length = base_length * length_ratio;
        const number = 2.0 * std.math.pi / length;
        wave.* = .{
            .direction = .{ cosine(sines, angle), sine(sines, angle) },
            .number = number,
            .amplitude = @max(water.wave_height, 0) * 0.5 * weight / total,
            .frequency = number * @max(water.wave_speed, 0) * @sqrt(length_ratio),
        };
    }
    return out;
}

/// The surface at local `(x, z)` at `time` seconds: its height above the
/// rest level and its unit normal.
pub const Sample = struct {
    height: f32,
    normal: [3]f32,
};

/// Sum the three waves at local `(x, z)` at `time` — a pure function of its
/// arguments, so every run of a scene sees the same water.
pub fn surfaceAt(comptime sines: Sines, wave_set: *const [3]Wave, x: f32, z: f32, time: f32) Sample {
    var height: f32 = 0;
    var slope_x: f32 = 0;
    var slope_z: f32 = 0;
    for (wave_set) |wave| {
        const phase = wave.number * (wave.direction[0] * x + wave.direction[1] * z) - wave.frequency * time;
        height += wave.amplitude * sine(sines, phase);
        const rise = wave.amplitude * wave.number * cosine(sines, phase);
        slope_x += rise * wave.direction[0];
        slope_z += rise * wave.direction[1];
    }
    const length = @sqrt(slope_x * slope_x + 1 + slope_z * slope_z);
    return .{ .height = height, .normal = .{ -slope_x / length, 1 / length, -slope_z / length } };
}

pub const fields = [_]FieldDescriptor{
    .{ .name = "size", .display_name = "Size", .field_type = .vec2, .min = 0.01, .max = 100000.0, .speed = 0.5, .tooltip = "Width (X) and length (Z) in metres, centred on the entity." },
    .{ .name = "resolution", .display_name = "Resolution", .field_type = .int, .min = 2.0, .max = 256.0, .tooltip = "Vertices along each side (2..256)." },
    .{ .name = "color", .display_name = "Color", .field_type = .color, .tooltip = "Linear RGB and opacity: below 1 the water is see-through." },
    .{ .name = "wave_height", .display_name = "Wave Height", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.01, .tooltip = "Metres from the lowest trough to the highest crest; 0 is still water." },
    .{ .name = "wave_length", .display_name = "Wave Length", .field_type = .float, .min = 0.05, .max = 10000.0, .speed = 0.05, .tooltip = "Metres from crest to crest of the largest wave." },
    .{ .name = "wave_speed", .display_name = "Wave Speed", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.05, .tooltip = "How fast the waves travel, metres per second." },
    .{ .name = "direction", .display_name = "Direction", .field_type = .float, .min = -360.0, .max = 360.0, .speed = 1.0, .tooltip = "Which way the largest wave travels, degrees about Y (0 is +X)." },
    .{ .name = "roughness", .display_name = "Roughness", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "0 a mirror, 1 matte." },
    .{ .name = "clarity", .display_name = "Clarity", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.05, .omit_default = true, .since = "1.1.0", .presentation = true, .tooltip = "Metres down one sees through it: 0.5 a muddy pond, 4 a lake, 20 a tropical sea. Above 0 the water has depth, bends what is under it, foams at its shores and throws light on its floor, and costs the graphics card much more; 0 is one flat colour." },
    .{ .name = "foam", .display_name = "Foam", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .since = "1.1.0", .presentation = true, .tooltip = "How much foam lies along its shores and round what stands in it; still water has none, whatever this says. Needs Clarity." },
    .{ .name = "foam_width", .display_name = "Foam Width", .field_type = .float, .min = 0.01, .max = 100.0, .speed = 0.01, .omit_default = true, .since = "1.1.0", .presentation = true, .tooltip = "Metres of depth the foam at a shore goes out to. Needs Clarity." },
    .{ .name = "chop", .display_name = "Chop", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .since = "1.1.0", .presentation = true, .tooltip = "The small waves the wind draws over the large ones, along Direction: 0 glassy, 1 a fresh wind. Needs Clarity." },
    .{ .name = "caustics", .display_name = "Caustics", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .since = "1.1.0", .presentation = true, .tooltip = "How strongly the sun's light, gathered by the small waves, plays on its floor. Needs Clarity, Chop and a sun." },
    .{ .name = "ripples", .display_name = "Ripples", .field_type = .float, .min = 0.0, .max = 4.0, .speed = 0.01, .omit_default = true, .since = "1.1.0", .presentation = true, .tooltip = "How strongly whoever wades, swims or falls into it stirs it: rings, foam, splashes and the drops that run off them. 0 leaves it alone. Needs Clarity." },
    .{ .name = "ripple_area", .display_name = "Ripple Area", .field_type = .float, .min = 4.0, .max = 400.0, .speed = 0.5, .omit_default = true, .since = "1.1.0", .presentation = true, .tooltip = "Metres along the square round the camera in which it is stirred: 16 for people and animals, 60 for ships, whose rings are coarser. Needs Ripples." },
    .{ .name = "wetness", .display_name = "Wetness", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .since = "1.1.0", .presentation = true, .tooltip = "How dark what it wets is: the ground under it and a strip over its edge, as high as its waves run up. Needs Clarity." },
    .{ .name = "depth", .display_name = "Depth", .field_type = .float, .min = 0.0, .max = 100000.0, .speed = 0.5, .omit_default = true, .since = "1.1.0", .tooltip = "Metres of water under the surface: a camera in it sees as one does under water, a deeper one is in the dry again (a cellar under a lake). 0 is a surface with no water in it. Needs Clarity." },
    .{ .name = "tide", .display_name = "Tide", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.05, .omit_default = true, .since = "1.1.0", .tooltip = "Metres from low water to high water: the surface rises and falls by it with the scene's clock. A script or a Mover can move the entity up and down instead." },
    .{ .name = "tide_time", .display_name = "Tide Time", .field_type = .float, .min = 1.0, .max = 100000.0, .speed = 1.0, .omit_default = true, .since = "1.1.0", .tooltip = "Seconds from one high water to the next." },
    .{ .name = "current", .display_name = "Current", .field_type = .vec2, .min = -100.0, .max = 100.0, .speed = 0.05, .omit_default = true, .since = "1.1.0", .tooltip = "Metres a second along this entity's X and Z that its foam and small waves drift, and what floats in a Buoyancy with Follow Water on the same entity." },
    .{ .name = "shader", .display_name = "Shader", .field_type = .string, .len_field = "shader_len", .section = "Your own water", .omit_default = true, .since = "1.1.0", .presentation = true, .tooltip = "A WGSL file under assets/shaders/ with fn water(in: Water) -> vec4<f32>, fn water_height(at: vec2<f32>) -> f32, or both. Needs Clarity. Empty is the engine's own water." },
    .{ .name = "shader_texture1", .display_name = "Shader Texture 1", .field_type = .string, .len_field = "shader_texture1_len", .section = "Your own water", .omit_default = true, .since = "1.1.0", .presentation = true, .tooltip = "First picture for the water's shader (PNG or JPEG under assets/). Empty is white." },
    .{ .name = "shader_texture2", .display_name = "Shader Texture 2", .field_type = .string, .len_field = "shader_texture2_len", .section = "Your own water", .omit_default = true, .since = "1.1.0", .presentation = true, .tooltip = "Second picture for the water's shader (PNG or JPEG under assets/). Empty is white." },
    .{ .name = "shader_reach", .display_name = "Shader Reach", .field_type = .vec2, .min = 0.0, .max = 10000.0, .speed = 0.1, .section = "Your own water", .omit_default = true, .since = "1.1.0", .presentation = true, .tooltip = "How far under and over its rest fn water_height may put the surface, in metres. The tighter, the faster it is found. 0 and 0 is as far as Wave Height goes." },
};

const rows = [_]component_meta.RowsDescriptor{.{
    .name = "shader_values",
    .count_field = "shader_value_count",
    .display_name = "Shader Values",
    .tooltip = "Numbers the water's shader reads as water_value(0) through water_value(31). Missing values are zero.",
    .row_name = "Value",
    .numbers = true,
    .omit_default = true,
    .since = "1.1.0",
    .fields = &.{.{ .name = "value", .display_name = "Value", .field_type = .float, .presentation = true, .tooltip = "One number for the water's shader." }},
}};

pub const meta = component_meta.describeWithRows(Water, .{
    .name = "Water",
    .category = "Rendering",
    .description = "A rectangle of moving water, lit and see-through, its waves driven by the scene clock. With Clarity it has depth, foam at its shores and light on its floor.",
    .also = "sea ocean lake river waves shore beach foam pond pool caustics tide current",
}, &fields, &rows);

test "a tide begins half way up, is highest a quarter of its time later and comes back" {
    const water = Water{ .tide = 4, .tide_time = 100 };
    try std.testing.expectEqual(@as(f32, 0), water.tideAt(0));
    try std.testing.expectApproxEqAbs(@as(f32, 2), water.tideAt(25), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -2), water.tideAt(75), 1e-5);
    // The same after many of them, to the last bit.
    try std.testing.expectEqual(water.tideAt(25), water.tideAt(1025));
    try std.testing.expectEqual(@as(f32, 0), (Water{}).tideAt(25));
    try std.testing.expectEqual(@as(f32, 0), (Water{ .tide = 4, .tide_time = 0 }).tideAt(25));
}
