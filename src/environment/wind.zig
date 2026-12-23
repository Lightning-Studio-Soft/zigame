//! **The wind**, as one function of a place (docs/RENDERING.md → "Weather"): a
//! steady wind, and gusts that travel over the land with it. The state it
//! needs, how far the gusts have come, is the `Weather`'s, moved in the tick.
//!
//! Additions, multiplications and integer hashes alone, never a sine: what the
//! wind moves is part of the game, and has to be the same on every machine.
const std = @import("std");
const noise = @import("../procgen/noise.zig");

/// Metres across a gust, and across the small ones inside it.
pub const gust_size: f32 = 40;
const small_gust_size: f32 = 11;
const sideways_size: f32 = 25;

/// How far gusts are carried before they start over, which shows as one gust
/// that ends early: hours of a strong wind, and still 3 cm fine in an `f32`.
pub const longest_way: f32 = 262_144;

pub const Wind = struct {
    /// Metres a second along X and Z, gusts apart.
    velocity: [2]f32 = .{ 0, 0 },
    /// Metres the gusts have come.
    carried: [2]f32 = .{ 0, 0 },
    /// How uneven it is: 0 steady, 1 nearly still between the gusts.
    gusts: f32 = 0.35,
    seed: i32 = 1,

    /// Metres a second at `place` in the world.
    pub fn at(self: *const Wind, place: [3]f32) [3]f32 {
        const along = self.velocity[0];
        const across = self.velocity[1];
        if (along == 0 and across == 0) return .{ 0, 0, 0 };
        const x = near(place[0]) - self.carried[0];
        const z = near(place[2]) - self.carried[1];
        const large = noise.perlin2d(self.seed, x / gust_size, z / gust_size);
        const small = noise.perlin2d(self.seed +% 1, x / small_gust_size, z / small_gust_size);
        const strength = @max(1 + self.gusts * (1.4 * large + 0.5 * small), 0);
        const aside = self.gusts * 0.6 * noise.perlin2d(self.seed +% 2, x / sideways_size, z / sideways_size);
        const speed = @sqrt(along * along + across * across);
        return .{
            along * strength - across * aside,
            speed * self.gusts * 0.2 * small,
            across * strength + along * aside,
        };
    }

    /// The gusts a step further on their way.
    pub fn carry(self: *Wind, dt: f32) void {
        for (&self.carried, self.velocity) |*way, speed| way.* = @rem(way.* + speed * dt, longest_way);
    }
};

/// A coordinate the noise can take: a place that is no number has the origin's
/// wind.
fn near(value: f32) f32 {
    return if (std.math.isFinite(value)) std.math.clamp(value, -4e6, 4e6) else 0;
}

test {
    _ = @import("wind_tests.zig");
}
