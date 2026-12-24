//! **The weather, moved and read** (docs/RENDERING.md → "Weather"): what each
//! kind is made of, how one comes after another, what it leaves on the ground,
//! and which kinds follow each other when it changes by itself.
//!
//! Part of the simulation: `tick` reads the component and the step's length and
//! nothing else, in arithmetic every machine does alike. Who draws or plays it
//! asks `now` and `windOf`, which write nothing.
const std = @import("std");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const wind_mod = @import("wind.zig");
const Wind = wind_mod.Wind;

const Weather = components.Weather;
const Kind = components.weather_mod.Kind;
const Climate = components.weather_mod.Climate;

/// What the sky does at one moment, each number clean.
pub const Now = struct {
    /// 0 no cloud of the weather's own, 1 closed.
    cover: f32 = 0,
    /// 0 a flat sheet, 0.5 heaps, 1 towers.
    heap: f32 = 0,
    /// How dark the clouds are from below.
    dark: f32 = 0,
    /// Fog per metre, added to the scene's own air.
    fog: f32 = 0,
    rain: f32 = 0,
    snow: f32 = 0,
    sand: f32 = 0,
    lightning: f32 = 0,
    /// Metres a second along X and Z.
    wind: [2]f32 = .{ 0, 0 },
    wetness: f32 = 0,
    /// Metres that lie.
    snow_depth: f32 = 0,
};

const Made = struct { sky: [4]f32, fall: [4]f32, wind: f32 };

/// The numbers of a kind at full strength: cover, heap, dark, fog a metre;
/// rain, snow, sand, lightning; metres of wind a second.
fn made(kind: Kind) Made {
    return switch (kind) {
        .clear => .{ .sky = .{ 0, 0.5, 0, 0 }, .fall = .{ 0, 0, 0, 0 }, .wind = 2 },
        .cloudy => .{ .sky = .{ 0.5, 0.5, 0.1, 0 }, .fall = .{ 0, 0, 0, 0 }, .wind = 4 },
        .overcast => .{ .sky = .{ 0.95, 0.15, 0.5, 0.001 }, .fall = .{ 0, 0, 0, 0 }, .wind = 5 },
        .rain => .{ .sky = .{ 1, 0.3, 0.65, 0.004 }, .fall = .{ 0.7, 0, 0, 0 }, .wind = 6 },
        .storm => .{ .sky = .{ 1, 0.9, 1, 0.006 }, .fall = .{ 1, 0, 0, 1 }, .wind = 14 },
        .snow => .{ .sky = .{ 0.95, 0.1, 0.35, 0.006 }, .fall = .{ 0, 0.8, 0, 0 }, .wind = 3 },
        .fog => .{ .sky = .{ 0.6, 0, 0.2, 0.05 }, .fall = .{ 0, 0, 0, 0 }, .wind = 0.8 },
        .sandstorm => .{ .sky = .{ 0.3, 0, 0.3, 0.06 }, .fall = .{ 0, 0, 1, 0 }, .wind = 18 },
    };
}

const Target = struct { sky: [4]f32, fall: [4]f32, wind: [2]f32 };

/// Where the weather is once the change is over.
fn targetOf(weather: *const Weather) Target {
    const clear = made(.clear);
    const whole = made(weather.kind);
    const share = std.math.clamp(finite(weather.intensity, 1), 0, 1);
    var out: Target = undefined;
    for (0..4) |lane| {
        out.sky[lane] = mix(clear.sky[lane], whole.sky[lane], share);
        out.fall[lane] = mix(clear.fall[lane], whole.fall[lane], share);
    }
    const own = finite(weather.wind, 0);
    const speed = if (own > 0) @min(own, 100) else mix(clear.wind, whole.wind, share);
    const toward: [4]f32 = weather.wind_direction;
    const x = std.math.clamp(finite(toward[0], 1), -1000, 1000);
    const z = std.math.clamp(finite(toward[2], 0), -1000, 1000);
    const length = @sqrt(x * x + z * z);
    out.wind = if (length > 1e-4) .{ speedOf(speed * x / length), speedOf(speed * z / length) } else .{ speed, 0 };
    return out;
}

/// Metres of snow that hide the ground.
pub const covering_snow: f32 = 0.15;
pub const deepest_snow: f32 = 0.5;
/// Seconds of the hardest rain that soak dry ground, and of sun that dry it.
pub const wetting_seconds: f32 = 40;
pub const drying_seconds: f32 = 240;
const covering_seconds: f32 = 180;
const melting_seconds: f32 = 600;

/// How wet this much rain makes the ground in the end: a drizzle leaves it damp.
fn wettest(rain: f32) f32 {
    return @min(rain * 1.6, 1);
}

/// The weather all there, as a scene begins with it.
fn begin(weather: *Weather) void {
    const target = targetOf(weather);
    weather.begun = true;
    weather.heading = weather.kind;
    weather.change = 1;
    weather.now_sky = target.sky;
    weather.now_fall = target.fall;
    weather.now_wind = .{ target.wind[0], target.wind[1], 0, 0 };
    weather.wetness = @max(between(weather.wetness, 1), wettest(target.fall[0]));
    weather.snow_depth = @max(between(weather.snow_depth, deepest_snow), target.fall[1] * covering_snow);
}

/// For a weather that is made while the game plays: it comes as a change does,
/// out of a clear sky. `way` is how far the clouds that stand there have come,
/// and they go on from it.
pub fn beginClear(weather: *Weather, way: [2]f32) void {
    const kind = weather.kind;
    weather.kind = .clear;
    begin(weather);
    weather.kind = kind;
    const wind: [4]f32 = weather.now_wind;
    weather.now_wind = .{ wind[0], wind[1], way[0], way[1] };
}

/// **One step of the weather**, called from the tick while the game plays.
pub fn tick(world: *World, dt: f32) void {
    const entity = components.weather_mod.owner(world) orelse return;
    const weather = world.getComponentMut(entity, Weather) orelse return;
    if (!weather.begun) begin(weather);
    weather.age +%= 1;
    changeByItself(weather, dt);
    approach(weather, dt);
    var wind = windIn(weather);
    wind.carry(dt);
    weather.now_wind = .{ wind.velocity[0], wind.velocity[1], wind.carried[0], wind.carried[1] };
    ground(weather, dt);
}

/// The blend, from wherever the weather is to where `kind` has it: a change in
/// the middle of another begins from there, and nothing jumps.
fn approach(weather: *Weather, dt: f32) void {
    const target = targetOf(weather);
    var sky: [4]f32 = weather.now_sky;
    var fall: [4]f32 = weather.now_fall;
    var wind: [4]f32 = weather.now_wind;
    if (weather.heading != weather.kind) {
        weather.heading = weather.kind;
        weather.change = 0;
    }
    weather.change = between(weather.change, 1);
    if (weather.change == 1) {
        const there = std.meta.eql(sky, target.sky) and std.meta.eql(fall, target.fall) and std.meta.eql(wind[0..2].*, target.wind);
        if (there) return;
        // The same kind, stronger, or another wind.
        weather.change = 0;
    }
    const seconds = std.math.clamp(finite(weather.blend_seconds, 20), 0, 86_400);
    const step = if (seconds > 0) dt / seconds else 1;
    const left = 1 - weather.change;
    if (step >= left - 1e-6) {
        weather.change = 1;
        weather.now_sky = target.sky;
        weather.now_fall = target.fall;
        weather.now_wind = .{ target.wind[0], target.wind[1], wind[2], wind[3] };
        return;
    }
    // This step's share of what is left makes the whole way a straight line.
    const share = step / left;
    for (0..4) |lane| {
        sky[lane] = mix(finite(sky[lane], 0), target.sky[lane], share);
        fall[lane] = mix(finite(fall[lane], 0), target.fall[lane], share);
    }
    for (0..2) |lane| wind[lane] = mix(finite(wind[lane], 0), target.wind[lane], share);
    weather.change += step;
    weather.now_sky = sky;
    weather.now_fall = fall;
    weather.now_wind = wind;
}

/// The world was moved by this much under a floating origin: what the gusts are
/// measured from moves along, so the wind at a spot of the land goes on.
pub fn shiftOrigin(world: *World, along_x: f32, along_z: f32) void {
    const entity = components.weather_mod.owner(world) orelse return;
    const weather = world.getComponentMut(entity, Weather) orelse return;
    if (!weather.begun) return;
    var wind = windIn(weather);
    wind.carried = .{ wind.carried[0] + along_x, wind.carried[1] + along_z };
    wind.carry(0);
    weather.now_wind = .{ wind.velocity[0], wind.velocity[1], wind.carried[0], wind.carried[1] };
}

/// What rain, snow and sun leave on the ground.
fn ground(weather: *Weather, dt: f32) void {
    const fall: [4]f32 = weather.now_fall;
    const sky: [4]f32 = weather.now_sky;
    const rain = between(fall[0], 1);
    const snow = between(fall[1], 1);
    var wet = between(weather.wetness, 1);
    var lies = between(weather.snow_depth, deepest_snow);
    if (snow > 0) {
        lies = @min(lies + dt * snow * covering_snow / covering_seconds, deepest_snow);
    } else if (lies > 0 and weather.climate != .cold) {
        lies = @max(lies - dt * (1 + 4 * rain) * covering_snow / melting_seconds, 0);
        wet = @max(wet, @min(wet + dt / wetting_seconds, 0.6));
    }
    if (rain > 0 and wet < wettest(rain)) {
        wet = @min(wet + dt * rain / wetting_seconds, wettest(rain));
    } else if (rain == 0 and (lies == 0 or weather.climate == .cold)) {
        // Under a closed sky the ground dries slower.
        wet = @max(wet - dt * (1 - 0.6 * between(sky[0], 1)) / drying_seconds, 0);
    }
    weather.wetness = wet;
    weather.snow_depth = lies;
}

/// The kinds that follow `kind` when it changes by itself: what a day has, step
/// by step, so that no storm stands in a blue sky.
pub fn followers(climate: Climate, kind: Kind) []const Kind {
    return switch (climate) {
        .mild => switch (kind) {
            .clear => &.{ .cloudy, .cloudy, .fog },
            .cloudy => &.{ .clear, .clear, .overcast },
            .overcast => &.{ .cloudy, .rain, .rain },
            .rain => &.{ .overcast, .cloudy, .storm },
            .storm => &.{ .rain, .overcast },
            .fog => &.{ .clear, .cloudy },
            .snow, .sandstorm => &.{.cloudy},
        },
        .cold => switch (kind) {
            .clear => &.{ .cloudy, .cloudy, .fog },
            .cloudy => &.{ .clear, .overcast, .overcast },
            .overcast => &.{ .cloudy, .snow, .snow },
            .snow => &.{ .overcast, .cloudy },
            .fog => &.{ .clear, .cloudy },
            .rain, .storm, .sandstorm => &.{.overcast},
        },
        .dry => switch (kind) {
            .clear => &.{ .cloudy, .sandstorm },
            .cloudy => &.{ .clear, .clear, .sandstorm },
            .sandstorm => &.{ .clear, .cloudy },
            .overcast, .rain, .storm, .snow, .fog => &.{ .cloudy, .clear },
        },
    };
}

fn changeByItself(weather: *Weather, dt: f32) void {
    const minutes = std.math.clamp(finite(weather.changes_minutes, 0), 0, 1440);
    if (minutes == 0) {
        weather.until_change = 0;
        return;
    }
    // Told to change, it stays with that for a while.
    if (weather.heading != weather.kind) weather.until_change = 0;
    const until = finite(weather.until_change, 0);
    if (until <= 0) {
        weather.until_change = span(weather, minutes);
        return;
    }
    weather.until_change = until - dt;
    if (weather.until_change > 0) return;
    weather.turn +%= 1;
    const next = followers(weather.climate, weather.kind);
    weather.kind = next[random(weather.seed, weather.turn, 1) % next.len];
    // `heading` follows in `approach`: this is no change it was told.
    weather.until_change = span(weather, minutes);
}

/// Seconds a kind stays, half to one and a half times `minutes`.
fn span(weather: *const Weather, minutes: f32) f32 {
    const share: f32 = @floatFromInt(random(weather.seed, weather.turn, 2) % 1024);
    return minutes * 60 * (0.5 + share / 1024);
}

/// A number of its own for each seed, place in a row, and question.
pub fn random(seed: i32, index: u32, question: u32) u32 {
    var hash: u32 = @as(u32, @bitCast(seed)) *% 0x9E3779B1;
    hash ^= index *% 0x85EBCA77;
    hash ^= question *% 0xC2B2AE3D;
    hash = (hash ^ (hash >> 15)) *% 0x2C1B3C6D;
    hash = (hash ^ (hash >> 12)) *% 0x297A2D39;
    return hash ^ (hash >> 15);
}

/// What the scene's weather is at this moment, or null when it has none. One
/// that has not been played yet is what a run begins with.
pub fn now(world: *const World) ?Now {
    return nowOf(components.weather_mod.active(world) orelse return null);
}

pub fn nowOf(weather: *const Weather) Now {
    var shown = weather.*;
    if (!shown.begun) begin(&shown);
    const sky: [4]f32 = shown.now_sky;
    const fall: [4]f32 = shown.now_fall;
    const wind: [4]f32 = shown.now_wind;
    return .{
        .cover = between(sky[0], 1),
        .heap = between(sky[1], 1),
        .dark = between(sky[2], 1),
        .fog = between(sky[3], 10),
        .rain = between(fall[0], 1),
        .snow = between(fall[1], 1),
        .sand = between(fall[2], 1),
        .lightning = between(fall[3], 1),
        .wind = .{ speedOf(wind[0]), speedOf(wind[1]) },
        .wetness = between(shown.wetness, 1),
        .snow_depth = between(shown.snow_depth, deepest_snow),
    };
}

/// The wind over the scene, or null when it has no weather.
pub fn windOf(world: *const World) ?Wind {
    var weather = (components.weather_mod.active(world) orelse return null).*;
    if (!weather.begun) begin(&weather);
    return windIn(&weather);
}

/// The wind that blows on something at `place` that takes `share` of it; none
/// in a scene without weather.
pub fn windOn(world: *const World, place: [3]f32, share: f32) [3]f32 {
    const part = between(share, 1);
    if (part == 0) return .{ 0, 0, 0 };
    const wind = windOf(world) orelse return .{ 0, 0, 0 };
    var out = wind.at(place);
    for (&out) |*lane| lane.* *= part;
    return out;
}

fn windIn(weather: *const Weather) Wind {
    const state: [4]f32 = weather.now_wind;
    const fall: [4]f32 = weather.now_fall;
    return .{
        .velocity = .{ speedOf(state[0]), speedOf(state[1]) },
        .carried = .{ @rem(finite(state[2], 0), wind_mod.longest_way), @rem(finite(state[3], 0), wind_mod.longest_way) },
        // A storm's wind comes in gusts.
        .gusts = 0.35 + 0.3 * between(fall[3], 1),
        .seed = weather.seed,
    };
}

fn speedOf(value: f32) f32 {
    return std.math.clamp(finite(value, 0), -100, 100);
}

fn between(value: f32, most: f32) f32 {
    return std.math.clamp(finite(value, 0), 0, most);
}

fn mix(from: f32, to: f32, share: f32) f32 {
    return from + (to - from) * share;
}

fn finite(value: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) value else fallback;
}

test {
    _ = @import("weather_tests.zig");
}
