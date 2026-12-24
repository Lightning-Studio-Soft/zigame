//! **The haze a weather brings** (docs/RENDERING.md → "Weather"): how thick it
//! is over the scene's own fog, and its colour. Where the scene has `air` it is
//! more of that, and light shines through it; else it is fog, and the sky
//! behind it fades with the land. Pure numbers.
const std = @import("std");
const components = @import("../components/mod.zig");
const uniforms = @import("uniforms.zig");
const weather = @import("weather.zig");

const Environment = components.Environment;
const EnvUniforms = uniforms.EnvUniforms;

/// Metres of it between the ground and the open sky.
const deep: f32 = 120;
/// Metres up from which there is no more of it on the way down.
const reach: f32 = 600;
/// How fast it thins with the height where the scene has air, per metre.
const thinning: f32 = 0.01;

const grey = [3]f32{ 1, 1, 1 };
const sand = [3]f32{ 1.15, 0.86, 0.52 };

pub const Haze = struct {
    /// Fog per metre.
    density: f32,
    color: [3]f32,

    /// The haze of this moment, or null when the air is clear.
    pub fn of(now: *const weather.Now) ?Haze {
        if (!(now.fog > 0)) return null;
        var color: [3]f32 = undefined;
        for (&color, grey, sand) |*channel, clear, dusty| channel.* = clear + (dusty - clear) * now.sand;
        return .{ .density = now.fog, .color = color };
    }

    /// Into `environment`'s own air, a copy for this frame.
    pub fn intoAir(self: *const Haze, environment: *Environment) void {
        const own = std.math.clamp(uniforms.finite(environment.air_density, 0), 0, 10);
        const all = own + self.density;
        const share = self.density / all;
        environment.air_density = all;
        environment.air_height_falloff = mix(uniforms.finite(environment.air_height_falloff, 0), thinning, share);
        var color: [4]f32 = environment.air_color;
        for (color[0..3], self.color) |*channel, dusty| channel.* = mix(channel.*, @min(dusty, 1), share);
        environment.air_color = color;
    }

    /// Into packed uniforms, once they hold the light under the clouds, for a
    /// camera `height` metres over the ground.
    pub fn intoFog(self: *const Haze, out: *EnvUniforms, height: f32) void {
        // From high up all of it is on the way already, and no more comes.
        const density = self.density * @min(1, reach / @max(height, 1));
        const params = out.fog_params;
        var share: f32 = 1;
        if (out.fog_color[3] == 1) {
            // Fog between two distances ends sooner, where this one is as thick.
            const end = 3 / density;
            share = params[1] / (params[1] + end);
            out.fog_params[1] = @min(params[1], end);
            out.fog_params[0] = @min(params[0], out.fog_params[1] * 0.5);
        } else {
            const own = if (out.fog_color[3] == 2) params[2] else 0;
            share = density / (own + density);
            out.fog_params[2] = own + density;
            out.fog_params[3] = params[3] * (1 - share);
            out.fog_color[3] = 2;
        }
        for (0..3) |channel| {
            const around = @max(out.sh[0][channel] * mean_of_sh * out.lighting[1], 0);
            out.fog_color[channel] = mix(out.fog_color[channel], around * self.color[channel], share);
        }
        out.fog_params2[2] = self.density * deep * @exp(-@max(height, 0) / deep);
    }
};

/// The mean of a sphere of light over its first coefficient.
const mean_of_sh: f32 = 0.282095;

fn mix(from: f32, to: f32, share: f32) f32 {
    return from + (to - from) * share;
}

test "clear air is no haze, and a sandstorm's is thick and yellow" {
    try std.testing.expectEqual(null, Haze.of(&.{ .cover = 1, .sand = 1 }));
    const storm = Haze.of(&.{ .fog = 0.06, .sand = 1 }).?;
    try std.testing.expect(storm.color[0] > storm.color[2] * 2);
    const rain = Haze.of(&.{ .fog = 0.004, .rain = 1 }).?;
    try std.testing.expectEqual(rain.color[0], rain.color[2]);
}

test "it is more of the scene's own air, and leaves a little of it nearly as it was" {
    var environment = Environment{ .air = true, .air_density = 0.02, .air_color = .{ 0, 0, 1, 1 }, .air_height_falloff = 0.05 };
    (Haze{ .density = 1e-6, .color = grey }).intoAir(&environment);
    try std.testing.expectApproxEqAbs(@as(f32, 0.02), environment.air_density, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), environment.air_height_falloff, 1e-4);
    (Haze{ .density = 0.06, .color = grey }).intoAir(&environment);
    try std.testing.expectApproxEqAbs(@as(f32, 0.08), environment.air_density, 1e-5);
    try std.testing.expect(environment.air_color[0] > 0.7);
}

test "as fog it adds to what the scene has, whichever kind that is, and begins from nothing" {
    const Case = struct { mode: f32, params: [4]f32 };
    for ([_]Case{ .{ .mode = 0, .params = @splat(0) }, .{ .mode = 1, .params = .{ 10, 80, 0, 0 } }, .{ .mode = 2, .params = .{ 0, 0, 0.02, 0.1 } } }) |case| {
        var out: EnvUniforms = .{ .fog_color = .{ 0.3, 0.3, 0.3, case.mode }, .fog_params = case.params };
        out.sh[0] = .{ 1, 1, 1, 0 };
        out.lighting[1] = 1;
        const before = uniforms.fogFactor(&out, .{ 0, 2, 0 }, .{ 0, 2, -60 });
        var faint = out;
        (Haze{ .density = 1e-7, .color = grey }).intoFog(&faint, 2);
        try std.testing.expectApproxEqAbs(before, uniforms.fogFactor(&faint, .{ 0, 2, 0 }, .{ 0, 2, -60 }), 1e-3);
        (Haze{ .density = 0.06, .color = grey }).intoFog(&out, 2);
        try std.testing.expect(uniforms.fogFactor(&out, .{ 0, 2, 0 }, .{ 0, 2, -60 }) > @max(before + 0.02, 0.95));
        try std.testing.expect(out.fog_params2[2] > 5);
        // From space there is none before the sky, and the land is still seen.
        var high = EnvUniforms{};
        (Haze{ .density = 0.002, .color = grey }).intoFog(&high, 100_000);
        try std.testing.expect(high.fog_params2[2] < 1e-6);
        try std.testing.expect(uniforms.fogFactor(&high, .{ 0, 100_000, 0 }, .{ 0, 0, 0 }) < 0.75);
    }
}
