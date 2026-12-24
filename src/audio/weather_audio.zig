//! **When the weather is heard** (docs/AUDIO.md → "The weather"): how hard it
//! rains and blows where the listener is, which strike's thunder has come as far
//! as them, from which side, and whether there is a roof over them. It reads the world and writes nothing there. A strike
//! belongs to the game (`environment/lightning.zig`); how long its sound is on
//! the way is this listener's own.
const std = @import("std");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const null_entity = @import("../ecs/sparse_set.zig").null_entity;
const math = @import("../math/vec.zig");
const lightning = @import("../environment/lightning.zig");
const weather_rules = @import("../environment/weather.zig");
const cloud_cover = @import("../environment/cloud_cover.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const engine_mod = @import("engine.zig");
const nodes = @import("nodes.zig");
const clouds = @import("../environment/clouds.zig");
const downfall = @import("../environment/downfall.zig");
const Air = @import("../sound_design/weather_sound.zig").Air;
const ma = @import("miniaudio");
const AudioEngine = engine_mod.AudioEngine;

/// The bus it is on, in a project that has one; else it is on `sfx`.
pub const bus_name = "ambient";
/// Ticks a frame may bring at once; more is another moment of the game.
const most_ticks: u32 = 120;
/// Metres up at which the air begins to be too thin to be heard, and at which
/// nothing is.
const thin_air: [2]f32 = .{ 9_000, 16_000 };
/// Metres up a roof can be.
const roof_height: f32 = 40;

/// A strike whose thunder is on its way.
const Coming = struct {
    strike: lightning.Strike,
    /// Where the scene's zero was, and seconds since.
    origin: [2]f64,
    waited: f32 = 0,
};

pub const State = struct {
    /// Made for the first scene that has a weather to hear.
    node: ?*nodes.Weather = null,
    coming: [24]Coming = undefined,
    len: usize = 0,
    /// The `Weather.age` it has heard up to; null before the first.
    age: ?u32 = null,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        if (self.node) |node| node.destroy(allocator);
        self.* = .{};
    }

    /// The scene is over, and so is its thunder.
    pub fn forget(self: *State) void {
        self.len = 0;
        self.age = null;
        if (self.node) |node| node.forget();
    }

    /// The strikes since the last frame. A rollback goes over ticks again whose
    /// strikes are on their way already; a load begins anew.
    fn listen(self: *State, weather: *const components.Weather, ear: [3]f32, land: lightning.Land) void {
        const now = weather.age;
        const before = self.age orelse now -| 1;
        if (now < before and before - now <= most_ticks) return;
        self.age = now;
        if (now < before or now - before > most_ticks) {
            self.len = 0;
            return;
        }
        const strong = weather_rules.nowOf(weather).lightning;
        if (now == before or !(strong > 0)) return;
        var turn = (before + 1) / lightning.turn_ticks;
        while (turn <= now / lightning.turn_ticks) : (turn += 1) {
            for (lightning.inTurn(weather.seed, strong, turn, ear, land).slice()) |strike| {
                if (strike.began <= before or strike.began > now or self.len == self.coming.len) continue;
                self.coming[self.len] = .{ .strike = strike, .origin = land.origin };
                self.len += 1;
            }
        }
    }

    /// The next strike whose sound is there, or null.
    fn arrived(self: *State, ear: [3]f32, land: lightning.Land) ?lightning.Strike {
        for (self.coming[0..self.len], 0..) |one, index| {
            var strike = one.strike;
            strike.place = placeNow(&one, land);
            if (lightning.thunderAfter(ear, strike.place) > one.waited) continue;
            self.len -= 1;
            self.coming[index] = self.coming[self.len];
            return strike;
        }
        return null;
    }
};

/// Where in the scene a strike was, wherever the scene has gone since.
fn placeNow(one: *const Coming, land: lightning.Land) [3]f32 {
    return .{
        one.strike.place[0] + @as(f32, @floatCast(one.origin[0] - land.origin[0])),
        if (land.ground.radius > 0) one.strike.place[1] else land.ground.centre[1],
        one.strike.place[2] + @as(f32, @floatCast(one.origin[1] - land.origin[1])),
    };
}

/// One frame of it, after the listener has its place.
pub fn sync(engine: *AudioEngine, world: *World, dt: f32) void {
    const state = &engine.weather;
    const weather = components.weather_mod.active(world) orelse return silence(state);
    // A scene that does not play has a picture of its weather, and no sound.
    if (!weather.begun or !weather.sound) return silence(state);
    const node = state.node orelse made: {
        const fresh = create(engine) orelse return;
        state.node = fresh;
        break :made fresh;
    };
    const ear: [4]f32 = engine.listener_position;
    const land = lightning.Land.of(world, groundOf(world));
    // As many ticks as went by: none while it stands still or a rollback goes
    // over old ones, two in one frame and none in the next for a match's client.
    const before = state.age;
    state.listen(weather, ear[0..3].*, land);
    const ticks: f32 = @floatFromInt(if (before) |age| @min(weather.age -| age, most_ticks) else 1);
    for (state.coming[0..state.len]) |*one| one.waited += dt * ticks;
    while (state.arrived(ear[0..3].*, land)) |strike| {
        node.thunder(.{
            .seed = strike.number,
            .distance = lightning.thunderAfter(ear[0..3].*, strike.place) * lightning.speed_of_sound,
            .strength = strike.strength,
            .side = sideOf(world, engine.listener_entity, ear[0..3].*, strike.place),
        });
    }
    node.set(1, roofOver(engine, ear[0..3].*, land.ground), airAt(world, weather, ear[0..3].*, land.ground));
}

fn silence(state: *State) void {
    state.len = 0;
    state.age = null;
    if (state.node) |node| node.set(0, 0, .{});
}

/// What falls and blows at the listener: nothing falls over the clouds, and
/// where there is no air nothing blows.
fn airAt(world: *const World, weather: *const components.Weather, ear: [3]f32, ground: cloud_cover.Ground) Air {
    const now = weather_rules.nowOf(weather);
    const height = ground.heightOf(ear);
    const share = if (clouds.of(world, 0)) |sky| downfall.shareAt(height, sky.bottom, sky.top) else 1;
    const wind = weather_rules.windOn(world, ear, 1);
    const speed = @sqrt(wind[0] * wind[0] + wind[1] * wind[1] + wind[2] * wind[2]);
    const thick = 1 - std.math.clamp((height - thin_air[0]) / (thin_air[1] - thin_air[0]), 0, 1);
    return .{ .rain = now.rain * share, .sand = now.sand * share, .wind = speed * thick };
}

fn create(engine: *AudioEngine) ?*nodes.Weather {
    const graph = ma.ma_engine_get_node_graph(engine.engine);
    const node = nodes.Weather.create(engine.allocator, graph, ma.ma_engine_get_channels(engine.engine), ma.ma_engine_get_sample_rate(engine.engine)) catch return null;
    const group = engine.groups[engine.buses.indexOf(bus_name) orelse engine.buses.indexOrDefault("")];
    if (ma.ma_node_attach_output_bus(node.node(), 0, @ptrCast(group), 0) != ma.MA_SUCCESS) {
        node.destroy(engine.allocator);
        return null;
    }
    return node;
}

/// The scene's first `Planet`, else flat ground.
fn groundOf(world: *World) cloud_cover.Ground {
    var lowest: ?Entity = null;
    for (world.entitiesWith(components.Planet)) |entity| {
        if (lowest == null or entity < lowest.?) lowest = entity;
    }
    const entity = lowest orelse return .flat(world);
    const planet = world.getComponent(entity, components.Planet) orelse return .flat(world);
    if (!(planet.radius > 0) or !std.math.isFinite(planet.radius)) return .flat(world);
    const centre: [4]f32 = world_matrices.transformOf(world, entity).position;
    return .{ .centre = centre[0..3].*, .radius = @max(planet.radius, 1) };
}

/// -1 where `place` is to the left of the listener, 1 to the right.
fn sideOf(world: *World, listener: Entity, ear: [3]f32, place: [3]f32) f32 {
    if (listener == null_entity) return 0;
    const right: [4]f32 = world_matrices.transformOf(world, listener).right();
    var along: f32 = 0;
    var far: f32 = 0;
    for (ear, place, right[0..3]) |here, there, axis| {
        along += (there - here) * axis;
        far += (there - here) * (there - here);
    }
    return if (far > 1) std.math.clamp(along / @sqrt(far), -1, 1) else 0;
}

/// How much of the sky over the listener something solid hides: a look straight
/// up and four around it.
fn roofOver(engine: *AudioEngine, ear: [3]f32, ground: cloud_cover.Ground) f32 {
    const hook = engine.occluder orelse return 0;
    var up = [3]f32{ 0, 1, 0 };
    if (ground.radius > 0) {
        var far: f32 = 0;
        for (&up, ear, ground.centre) |*lane, here, centre| {
            lane.* = here - centre;
            far += lane.* * lane.*;
        }
        if (!(far > 1)) return 0;
        for (&up) |*lane| lane.* /= @sqrt(far);
    }
    const aside = if (@abs(up[1]) > 0.7) [3]f32{ 1, 0, 0 } else [3]f32{ 0, 1, 0 };
    const u = [3]f32{ up[1] * aside[2] - up[2] * aside[1], up[2] * aside[0] - up[0] * aside[2], up[0] * aside[1] - up[1] * aside[0] };
    const v = [3]f32{ up[1] * u[2] - up[2] * u[1], up[2] * u[0] - up[0] * u[2], up[0] * u[1] - up[1] * u[0] };
    var hidden: f32 = 0;
    for ([_][2]f32{ .{ 0, 0 }, .{ 0.7, 0 }, .{ -0.7, 0 }, .{ 0, 0.7 }, .{ 0, -0.7 } }) |lean| {
        var to: [3]f32 = undefined;
        for (&to, 0..) |*lane, axis| lane.* = ear[axis] + (up[axis] + u[axis] * lean[0] + v[axis] * lean[1]) * roof_height;
        if (hook.blocked(hook.ctx, engine.listener_position, math.vec3(to[0], to[1], to[2]), null_entity, engine.listener_entity)) hidden += 0.2;
    }
    return hidden;
}

test {
    _ = @import("weather_audio_tests.zig");
}
