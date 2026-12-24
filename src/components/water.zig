//! Water — a rectangle of moving water: a grid displaced by three rolling
//! waves, lit like any surface, translucent when its colour's alpha is below
//! one (docs/RENDERING.md → "Terrain and water").
//!
//! The surface lies in the entity's local XZ plane, centred on it. Its waves
//! are a pure function of the scene's clock, so a replay, a screenshot at a
//! given time and a web build all see the same water; a stopped scene's
//! water stands still. With an `Environment` the surface reflects the sky
//! (its image-based lighting), so low `roughness` reads as glassy water.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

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
};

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
pub fn waves(water: *const Water) [3]Wave {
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
            .direction = .{ @cos(angle), @sin(angle) },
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
pub fn surfaceAt(wave_set: *const [3]Wave, x: f32, z: f32, time: f32) Sample {
    var height: f32 = 0;
    var slope_x: f32 = 0;
    var slope_z: f32 = 0;
    for (wave_set) |wave| {
        const phase = wave.number * (wave.direction[0] * x + wave.direction[1] * z) - wave.frequency * time;
        height += wave.amplitude * @sin(phase);
        const rise = wave.amplitude * wave.number * @cos(phase);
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
};

pub const meta = component_meta.describe(Water, .{
    .name = "Water",
    .category = "Rendering",
    .description = "A rectangle of moving water, lit and see-through, its waves driven by the scene clock.",
    .also = "sea ocean lake river waves",
}, &fields);
