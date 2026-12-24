//! **Which clouds stand in the sky at one moment** (docs/RENDERING.md →
//! "Clouds"): the scene's own `Clouds`, the ones its `Weather` brings, and how
//! far the wind has carried them. It reads the world and writes nothing, so what
//! the artist set is there again when the weather has passed.
const std = @import("std");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const weather_rules = @import("weather.zig");
const wind_mod = @import("wind.zig");

const Clouds = components.Clouds;

/// Metres after which the pattern of the clouds comes again. What the wind has
/// carried starts over at a multiple of it, so no cloud jumps then.
pub const pattern_size: f32 = 32_768;
comptime {
    std.debug.assert(@rem(wind_mod.longest_way, pattern_size) == 0);
}

/// The lowest layer there is to draw, from its bottom to its top.
const thinnest_layer: f32 = 50;

/// The clouds of one frame, every number clean.
pub const Sky = struct {
    /// 0 none … 1 closed.
    coverage: f32,
    /// 0 a sheet, 0.5 heaps, 1 towers.
    heap: f32,
    /// Metres over the ground; `top` is always the higher one.
    bottom: f32,
    top: f32,
    density: f32,
    color: [3]f32,
    detail: f32,
    high: f32,
    shadow: f32,
    /// Metres the pattern has moved along X and Z in the scene's coordinates,
    /// 0 to `pattern_size`: a place reads the pattern at itself less this.
    moved: [2]f32,
    seed: i32,
};

/// **The clouds of `world`** `seconds` into the game, or null when there is
/// nothing to draw: no `Clouds`, and no weather that has any.
pub fn of(world: *const World, seconds: f64) ?Sky {
    const own = components.clouds_mod.active(world);
    const weather = weather_rules.now(world);
    if (own == null and weather == null) return null;
    // A weather in a scene without clouds of its own begins with an empty sky.
    const artist: Clouds = if (own) |clouds| clouds.* else .{ .coverage = 0, .high_clouds = 0 };
    const color: [4]f32 = artist.color;
    var sky = Sky{
        .coverage = within(artist.coverage, 0, 1, 0),
        .heap = within(artist.kind, 0, 1, 0.5),
        .bottom = within(artist.bottom, 0, 20_000, 1200),
        .top = within(artist.top, 0, 30_000, 3200),
        .density = within(artist.density, 0, 10, 1),
        .color = .{ within(color[0], 0, 1, 1), within(color[1], 0, 1, 1), within(color[2], 0, 1, 1) },
        .detail = within(artist.detail, 0, 1, 0.5),
        .high = within(artist.high_clouds, 0, 1, 0),
        .shadow = within(artist.shadow, 0, 1, 1),
        .moved = .{ 0, 0 },
        .seed = artist.seed,
    };
    sky.top = @max(sky.top, sky.bottom + thinnest_layer);
    if (weather) |now| {
        // `clear` has no cover: there the artist's sky stands as it was made.
        const share = within(now.cover, 0, 1, 0);
        const dark = within(now.dark, 0, 1, 0) * share;
        sky.coverage = @max(sky.coverage, share);
        sky.heap = mix(sky.heap, within(now.heap, 0, 1, 0.5), share);
        // Rain hangs low, and a storm's towers stand high.
        const layer = sky.top - sky.bottom;
        sky.bottom *= 1 - 0.45 * dark;
        sky.top = sky.bottom + layer * (1 + 1.5 * dark * sky.heap);
        // Not a colour but more water: what is dark under them is their depth.
        sky.density *= 1 + 1.5 * dark;
        sky.high *= 1 - share;
    }
    if (sky.density <= 0) sky.coverage = 0;
    if (sky.coverage <= 0 and sky.high <= 0) return null;
    sky.moved = movedBy(world, &artist, seconds);
    return sky;
}

/// How far the scene's own clouds have come, or null when it has none: a weather
/// that is made now carries them on from there.
pub fn ownWay(world: *const World, seconds: f64) ?[2]f32 {
    const way = movedBy(world, components.clouds_mod.active(world) orelse return null, seconds);
    if (world.entitiesWith(components.Planet).len == 0) return way;
    // As `movedBy` reads a wind's way there.
    const origin = originOf(world);
    return .{ wrap(way[0] - origin[0]), wrap(way[1] - origin[1]) };
}

/// How far the pattern has come: with the `Weather`'s wind, which is state of the
/// game and knows where the origin is, else with their own by the clock.
fn movedBy(world: *const World, clouds: *const Clouds, seconds: f64) [2]f32 {
    const origin = originOf(world);
    // Around a planet a place is counted from its centre, which moves with the
    // origin as everything does: there the way it has come knows nothing of it.
    const round = world.entitiesWith(components.Planet).len != 0;
    if (weather_rules.windOf(world)) |wind| {
        const back: [2]f64 = if (round) origin else .{ 0, 0 };
        return .{ wrap(wind.carried[0] + back[0]), wrap(wind.carried[1] + back[1]) };
    }
    const wind: [4]f32 = clouds.wind;
    const time = if (std.math.isFinite(seconds)) seconds else 0;
    const start: [2]f64 = if (round) .{ 0, 0 } else origin;
    return .{
        wrap(within(wind[0], -200, 200, 0) * time - start[0]),
        wrap(within(wind[2], -200, 200, 0) * time - start[1]),
    };
}

/// Where the scene's zero is over the land, in metres along X and Z.
pub fn originOf(world: *const World) [2]f64 {
    const zero = zeroOf(world);
    return .{ zero[0], zero[2] };
}

/// Where flat land has its zero of height in the scene. The floating origin goes
/// up with a camera that flies, and leaves it that far below the scene's own.
pub fn landHeight(world: *const World) f32 {
    return @floatCast(0 - zeroOf(world)[1]);
}

/// Where the scene's zero is over the land, metres: what its first
/// `FloatingOrigin` (the lowest id) has moved.
pub fn zeroOf(world: *const World) [3]f64 {
    var lowest: ?@import("../ecs/sparse_set.zig").Entity = null;
    for (world.entitiesWith(components.FloatingOrigin)) |entity| {
        if (lowest == null or entity < lowest.?) lowest = entity;
    }
    const origin = world.getComponent(lowest orelse return .{ 0, 0, 0 }, components.FloatingOrigin) orelse return .{ 0, 0, 0 };
    const cell: f64 = if (std.math.isFinite(origin.cell)) origin.cell else 0;
    var out: [3]f64 = undefined;
    for (&out, [_]i32{ origin.origin_x, origin.origin_y, origin.origin_z }) |*metres, cells| metres.* = @as(f64, @floatFromInt(cells)) * cell;
    return out;
}

fn wrap(metres: f64) f32 {
    const share: f32 = @floatCast(@mod(metres, pattern_size));
    // The last hair under the size rounds up to it.
    return if (share >= pattern_size) 0 else share;
}

fn within(value: f32, low: f32, high: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) std.math.clamp(value, low, high) else fallback;
}

fn mix(from: f32, to: f32, share: f32) f32 {
    return from + (to - from) * share;
}

test {
    _ = @import("clouds_tests.zig");
}
