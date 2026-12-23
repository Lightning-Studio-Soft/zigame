//! **How far the wind leans a plant** (docs/RENDERING.md → "What grows on the
//! ground"): a thing that grew stands where it stands, and its top goes with
//! the wind at its foot, sways about there at a pace its height gives, and
//! comes back. Only shown: nothing in the game reads it.
//!
//! `shaders/kept_gather.wgsl` says the same on the GPU, for what is kept there:
//! the two change together.
const std = @import("std");
const weather_mod = @import("../components/weather.zig");
const weather_rules = @import("weather.zig");
const clouds = @import("clouds.zig");
const Wind = @import("wind.zig").Wind;
const World = @import("../ecs/world.zig").World;

/// Ticks after which every plant is back where its swaying began, 64 seconds:
/// each sways a whole number of times in them.
pub const round_ticks: u32 = 3840;
/// How far a top goes at most, in heights, and the wind that takes it half the
/// way, in metres a second.
const furthest: f32 = 0.4;
const half_way: f32 = 20;
/// Sways a second of a plant one metre tall.
const pace: f32 = 0.9;
/// Turns a sway is ahead for each metre along X and Z, so that no two are alike.
const ahead = [2]f32{ 0.31, 0.47 };

/// The wind over what grows, for one frame. `Air` in the shader.
pub const Air = extern struct {
    /// `Wind.velocity`, then `Wind.carried`.
    flow: [4]f32 = @splat(0),
    gusts: f32 = 0,
    /// Where in its round the swaying is, 0 to 1.
    round: f32 = 0,
    seed: i32 = 0,
    /// 1 in a scene with weather.
    blows: u32 = 0,
    /// Turns the scene's zero is ahead of the land's, 0 to 1: a floating origin
    /// that moves changes where a plant is, and not how it stands.
    origin: f32 = 0,
    _pad: [3]f32 = @splat(0),

    pub fn of(world: *const World) ?Air {
        const weather = weather_mod.active(world) orelse return null;
        const wind = weather_rules.windOf(world) orelse return null;
        var out = in(&wind, weather.age);
        out.origin = turnsAt(clouds.originOf(world));
        return out;
    }

    /// How far ahead a place `metres` from the land's zero is.
    pub fn turnsAt(metres: [2]f64) f32 {
        const turns = metres[0] * ahead[0] + metres[1] * ahead[1];
        return if (std.math.isFinite(turns)) @floatCast(turns - @floor(turns)) else 0;
    }

    pub fn in(wind: *const Wind, tick: u32) Air {
        return .{
            .flow = .{ wind.velocity[0], wind.velocity[1], wind.carried[0], wind.carried[1] },
            .gusts = wind.gusts,
            .round = @as(f32, @floatFromInt(tick % round_ticks)) / round_ticks,
            .seed = wind.seed,
            .blows = 1,
        };
    }

    /// Where `axis`, from a plant's foot to its top, points in this wind: as
    /// long as it was. `share` is how much of the wind it gives way to.
    pub fn lean(self: *const Air, axis: [3]f32, foot: [3]f32, share: f32) [3]f32 {
        const tall = @sqrt(dot(axis, axis));
        if (!(tall > 0) or !(share > 0)) return axis;
        const wind = Wind{ .velocity = self.flow[0..2].*, .carried = self.flow[2..4].*, .gusts = self.gusts, .seed = self.seed };
        const blowing = wind.at(foot);
        const up = [3]f32{ axis[0] / tall, axis[1] / tall, axis[2] / tall };
        const along = dot(blowing, up);
        const level = [3]f32{ blowing[0] - up[0] * along, blowing[1] - up[1] * along, blowing[2] - up[2] * along };
        const pressed = dot(level, level);
        if (!(pressed > 1e-6)) return axis;
        const speed = @sqrt(pressed);
        const way = [3]f32{ level[0] / speed, level[1] / speed, level[2] / speed };
        const aside = [3]f32{ up[1] * way[2] - up[2] * way[1], up[2] * way[0] - up[0] * way[2], up[0] * way[1] - up[1] * way[0] };
        const far = share * furthest * pressed / (pressed + half_way * half_way);
        const sways = swaysOf(tall);
        const turns = part(foot[0] * ahead[0] + foot[2] * ahead[1] + self.origin) + part(self.round * sways);
        const forth = far * (1 + 0.35 * @sin(std.math.tau * part(turns)));
        const across = far * 0.18 * @sin(std.math.tau * part(turns * 2 + 0.2));
        var out: [3]f32 = undefined;
        for (&out, up, way, aside) |*lane, u, w, a| lane.* = u + w * forth + a * across;
        const long = tall / @sqrt(dot(out, out));
        for (&out) |*lane| lane.* *= long;
        return out;
    }
};

/// How often one `tall` metres high sways in a round: a small one fast, a tree
/// slowly.
pub fn swaysOf(tall: f32) f32 {
    return @floor(pace * @as(f32, @floatFromInt(round_ticks / 60)) / @sqrt(std.math.clamp(tall, 0.05, 400))) + 1;
}

/// How much of the wind a thing of `scale` gives way to when its rule lets it
/// take `share`: all when it is three times as tall as it is wide, as a pine or
/// a blade of grass is, and none when it is no taller than wide, as a rock.
pub fn shareOf(scale: [3]f32, share: f32) f32 {
    const wide = @max(@abs(scale[0]), @abs(scale[2]));
    const tall = @abs(scale[1]);
    if (!(share > 0) or !(tall > 0) or !std.math.isFinite(tall) or !std.math.isFinite(wide)) return 0;
    if (!(wide > 0)) return @min(share, 1);
    return @min(share, 1) * std.math.clamp((tall / wide - 1) / 2, 0, 1);
}

fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn part(value: f32) f32 {
    return value - @floor(value);
}

test {
    _ = @import("plant_wind_tests.zig");
}
