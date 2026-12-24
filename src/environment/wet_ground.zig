//! **What the weather leaves on every surface** (docs/RENDERING.md → "Wet and
//! snowed-on ground"), as `pbr.wgsl` reads it: how wet the ground is, how much
//! of it snow covers, the rings rain draws in the puddles, and where the map
//! from above is (`downfall.zig`), which keeps what is under a roof dry and bare.
//!
//! **All zero is no weather**: nothing is wet, nothing is covered, and the
//! shader reads no map. Pure Zig; the shading itself is `env_weathered`.
const std = @import("std");
const weather_rules = @import("weather.zig");
const downfall = @import("downfall.zig");

const Above = downfall.Above;

/// The end of `EnvUniforms` (`environment/uniforms.zig`), byte for byte.
pub const Lookup = extern struct {
    /// `.x` how wet, `.y` how much of the ground snow hides, `.z` how much
    /// rain draws rings, each 0 to 1; `.w` the rings' clock in seconds.
    state: [4]f32 = @splat(0),
    /// The map from above: metres along its u, along its v and over its
    /// middle, each `dot(axis.xyz, point) + axis.w`.
    map_u: [4]f32 = @splat(0),
    map_v: [4]f32 = @splat(0),
    map_up: [4]f32 = @splat(0),
    /// `.x` metres along a side, `.y` how high over its middle it begins, `.z`
    /// how many metres down it sees, `.w` texels along a side; 0 is no map, and
    /// everything is out in the open.
    map: [4]f32 = @splat(0),
};

/// Seconds after which the rings start over: whole lives of every ring, and few
/// enough that a float still tells one frame from the next.
const clock_turns: f32 = 240;

/// Whether `now` leaves anything on the ground that has to be drawn.
pub fn lies(now: *const weather_rules.Now) bool {
    return now.wetness > 0 or now.snow_depth > 0;
}

/// This frame's ground. `texels` is the size of the map from above, 0 without one.
pub fn of(now: *const weather_rules.Now, above: *const Above, texels: u32, seconds: f32) Lookup {
    if (!lies(now)) return .{};
    return .{
        .state = .{
            now.wetness,
            covered(now.snow_depth),
            now.rain,
            if (std.math.isFinite(seconds)) @mod(seconds, clock_turns) else 0,
        },
        .map_u = above.row(above.u),
        .map_v = above.row(above.v),
        .map_up = above.row(above.up),
        .map = .{ Above.side, Above.over, Above.over + Above.under, @floatFromInt(texels) },
    };
}

/// How much of the ground this many metres of snow hide, 0 to 1. The first
/// snow shows soonest: a little of it already whitens a field.
pub fn covered(depth: f32) f32 {
    if (!(depth > 0)) return 0;
    return @sqrt(@min(depth / weather_rules.covering_snow, 1));
}

/// How much of the weather a material turns away, as its instance carries it:
/// whole 127ths. A material that says nothing (1) is 0, so its instance has the
/// bytes it always had.
pub fn turnedAway(weather: f32) u7 {
    if (!(weather < 1)) return 0;
    return @intFromFloat(@round((1 - @max(weather, 0)) * 127));
}

test {
    _ = @import("wet_ground_tests.zig");
}
