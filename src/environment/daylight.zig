//! **Where the sun is, and whether it is day** (docs/RENDERING.md → "Lamps at
//! dusk"): the one place that knows. The tick asks it for `dawn` and `dusk`, the
//! renderer for how bright each `NightLight` is.
//!
//! The two answer in different arithmetic on purpose. An event is part of the
//! game, so it goes by the clock alone: up from 6 to 18, whatever the sun's
//! tilt. How far a lamp has come up is for the eye, and may take a sine.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const atmosphere = @import("atmosphere.zig");
const presets = @import("presets.zig");
const weather_rules = @import("weather.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;
const Bus = @import("../components/event_bus.zig").Bus;

const Environment = components.Environment;
const NightLight = components.NightLight;

/// The hours the sun rises and sets at.
pub const dawn_hour: f32 = 6;
pub const dusk_hour: f32 = 18;

/// A sun as dim as this is a moon: the `night` preset turns the scene's light
/// down, and leaves it over the horizon.
const moonlight: f32 = 0.6;

/// Whether the sun of an `atmosphere` sky is up. Null under any other sky,
/// which has no clock.
pub fn isUp(environment: *const Environment) ?bool {
    if (environment.sky != .atmosphere) return null;
    if (!std.math.isFinite(environment.time_of_day)) return null;
    const hour = @mod(environment.time_of_day, 24);
    return hour >= dawn_hour and hour < dusk_hour;
}

/// **Say when the sun has risen or set**, on the bus, about the entity with the
/// `Environment`: in the tick, after the clock moved. It is heard in the next
/// step, whoever moved the clock, `day_length` or a script. The first step after
/// a start says nothing: that the day began so is no event.
pub fn tick(world: *World, bus: *Bus) void {
    if (!bus.tells_day) return;
    const entity = components.environment_mod.owner(world) orelse return;
    const environment = world.getComponent(entity, Environment) orelse return;
    const up = isUp(environment) orelse return;
    const now: components.environment_mod.SunWas = if (up) .up else .down;
    const before = environment.sun_was;
    if (before == now) return;
    const hour = environment.time_of_day;
    world.getComponentMut(entity, Environment).?.sun_was = now;
    if (before == .unknown) return;
    var event = components.event_bus.Event{ .kind = .custom, .source = entity, .number = hour };
    event.setName(if (up) "dawn" else "dusk");
    bus.emitNextFrame(event);
}

/// The daylight of one frame, for as many lamps as there are.
pub const Day = struct {
    /// The unit vector toward the sun; null when there is none to speak of.
    sun: ?[3]f32 = null,
    /// The middle of the planet the lamps stand on: each has its own dusk.
    planet: ?[3]f32 = null,
    /// 0 fair … 1 a storm's dark.
    storm: f32 = 0,

    pub fn of(world: *const World) Day {
        var day = Day{};
        if (weather_rules.now(world)) |now| day.storm = smooth((now.dark - 0.7) / 0.25);
        if (components.environment_mod.active(world)) |environment| if (environment.sky == .atmosphere) {
            day.sun = atmosphere.sunDirection(environment.time_of_day, environment.sun_tilt);
            day.planet = planetOf(world);
            return day;
        };
        const entity = presets.firstDirectional(world) orelse return day;
        const light = world.getComponent(entity, components.LightComponent) orelse return day;
        const strength = light.intensity * @max(light.color[0], light.color[1], light.color[2]);
        if (!(strength > moonlight)) return day;
        const transform = world.getComponent(entity, Transform) orelse return day;
        const ahead: [4]f32 = transform.forward();
        day.sun = .{ -ahead[0], -ahead[1], -ahead[2] };
        return day;
    }

    /// Degrees the sun stands over the horizon at `place`; -90 without one.
    pub fn height(self: *const Day, place: [3]f32) f32 {
        const sun = self.sun orelse return -90;
        var up = [3]f32{ 0, 1, 0 };
        if (self.planet) |center| {
            const out = [3]f32{ place[0] - center[0], place[1] - center[1], place[2] - center[2] };
            const length = @sqrt(out[0] * out[0] + out[1] * out[1] + out[2] * out[2]);
            if (length > 1e-3) up = .{ out[0] / length, out[1] / length, out[2] / length };
        }
        const sine = sun[0] * up[0] + sun[1] * up[1] + sun[2] * up[2];
        if (!std.math.isFinite(sine)) return -90;
        return std.math.radiansToDegrees(std.math.asin(std.math.clamp(sine, -1, 1)));
    }

    /// How far up `lamp` is, 0 off to 1 all of it.
    pub fn levelOf(self: *const Day, lamp: *const NightLight, entity: Entity, place: [3]f32) f32 {
        var sun = self.height(place);
        if (lamp.in_storms) sun += (@min(sun, -30) - sun) * self.storm;
        const own: f32 = @floatFromInt(weather_rules.random(0, entity, 3) % 1024);
        const comes_on = finite(lamp.sun_below, 3) - @max(finite(lamp.spread, 0), 0) * own / 1024;
        const fade = @max(finite(lamp.fade, 0), 0);
        if (sun >= comes_on) return 0;
        if (sun <= comes_on - fade) return 1;
        return smooth((comes_on - sun) / fade);
    }
};

/// `entity`'s level by where its own `Transform` has it: 1 when it is no
/// `NightLight`.
pub fn levelIn(world: *const World, day: *const Day, entity: Entity) f32 {
    const lamp = world.getComponent(entity, NightLight) orelse return 1;
    const transform = world.getComponent(entity, Transform);
    const place: [4]f32 = if (transform) |it| it.position else .{ 0, 0, 0, 0 };
    return day.levelOf(lamp, entity, place[0..3].*);
}

fn planetOf(world: *const World) ?[3]f32 {
    var lowest: ?Entity = null;
    for (world.entitiesWith(components.Planet)) |entity| {
        if (lowest == null or entity < lowest.?) lowest = entity;
    }
    const transform = world.getComponent(lowest orelse return null, Transform) orelse return .{ 0, 0, 0 };
    const center: [4]f32 = transform.position;
    return center[0..3].*;
}

fn smooth(share: f32) f32 {
    const clean = std.math.clamp(share, 0, 1);
    return clean * clean * (3 - 2 * clean);
}

fn finite(value: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) value else fallback;
}

test {
    _ = @import("daylight_tests.zig");
}
