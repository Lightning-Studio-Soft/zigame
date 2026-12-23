//! The weather in the mix, by its numbers on an engine with no device: rain is
//! heard under the clouds and not over them, a gust as it passes; thunder comes
//! as long after the strike as sound takes, once, and nothing in a scene that
//! does not play or was told to be silent; a roof makes it quieter.
const std = @import("std");
const audio = @import("audio.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const lightning = @import("../environment/lightning.zig");
const weather_rules = @import("../environment/weather.zig");

const Weather = components.Weather;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const step: f32 = 1.0 / 60.0;

const Storm = struct {
    engine: *audio.AudioEngine,
    world: World,
    weather: u32,
    block: [800 * 2]f32 = undefined,

    fn init(described: Weather) !Storm {
        const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = "." });
        errdefer engine.destroy();
        var world = World.init(allocator);
        errdefer world.deinit();
        const ears = try world.createNamedEntity("Ears");
        try world.setComponent(ears, Transform, .{});
        try world.setComponent(ears, components.AudioListener, .{});
        const weather = try world.createNamedEntity("Weather");
        try world.setComponent(weather, Weather, described);
        return .{ .engine = engine, .world = world, .weather = weather };
    }

    fn deinit(self: *Storm) void {
        self.engine.destroy();
        self.world.deinit();
    }

    /// One tick, and how loud its sixtieth of a second was.
    fn tick(self: *Storm, plays: bool) !f32 {
        if (plays) weather_rules.tick(&self.world, step);
        self.engine.update(&self.world, step);
        if (self.engine.readFrames(&self.block) != 800) return error.ShortRead;
        var sum: f32 = 0;
        for (self.block) |sample| sum += sample * sample;
        return @sqrt(sum / @as(f32, self.block.len));
    }

    /// The first tick with thunder in it, of so many.
    fn firstThunder(self: *Storm, ticks: u32) !?u32 {
        for (1..ticks + 1) |number| {
            _ = try self.tick(true);
            const node = self.engine.weather.node orelse continue;
            for (node.sound.claps) |clap| if (clap != null) return @intCast(number);
        }
        return null;
    }

    /// How loud a second of it is, once the first two are over.
    fn loudness(self: *Storm) !f32 {
        for (0..120) |_| _ = try self.tick(true);
        var sum: f32 = 0;
        for (0..60) |_| sum += try self.tick(true);
        return sum / 60;
    }
};

/// The tick the first thunder is due at.
fn due(seed: i32) f32 {
    var first = std.math.inf(f32);
    for (0..12) |turn| for (lightning.inTurn(seed, 1, @intCast(turn), .{ 0, 0, 0 }, .{}).slice()) |strike| {
        const after = lightning.thunderAfter(.{ 0, 0, 0 }, strike.place) * 60;
        first = @min(first, @as(f32, @floatFromInt(strike.began)) + after);
    };
    return first;
}

test "thunder is heard when its sound has come all the way, the same for every listener there" {
    const when = due(4);
    try expect(when < 1800);
    for (0..2) |_| {
        var storm = try Storm.init(.{ .kind = .storm, .seed = 4 });
        defer storm.deinit();
        const heard = (try storm.firstThunder(1900)).?;
        try expect(@abs(@as(f32, @floatFromInt(heard)) - when) < 4);
    }
}

test "rain has no thunder, and a storm that is silent or stands still no sound at all" {
    var rain = try Storm.init(.{ .kind = .rain, .seed = 4 });
    defer rain.deinit();
    try std.testing.expectEqual(null, try rain.firstThunder(@intFromFloat(due(4) + 30)));
    var silent = try Storm.init(.{ .kind = .storm, .seed = 4, .sound = false });
    defer silent.deinit();
    for (0..@as(usize, @intFromFloat(due(4))) + 30) |_| try expect(try silent.tick(true) == 0);
    var still = try Storm.init(.{ .kind = .storm, .seed = 4 });
    defer still.deinit();
    for (0..60) |_| try expect(try still.tick(false) == 0);
    try expect(still.engine.weather.node == null);
}

test "a rollback does not say a strike twice, and another moment of the game begins anew" {
    var storm = try Storm.init(.{ .kind = .storm, .seed = 4 });
    defer storm.deinit();
    const state = &storm.engine.weather;
    var most: usize = 0;
    while (state.len == 0) : (most += 1) {
        _ = try storm.tick(true);
        try expect(most < 1800);
    }
    const before = state.len;
    storm.world.getComponentMut(storm.weather, Weather).?.age -= 8;
    for (0..8) |_| _ = try storm.tick(true);
    try std.testing.expectEqual(before, state.len);
    storm.world.getComponentMut(storm.weather, Weather).?.age += 100_000;
    _ = try storm.tick(true);
    try std.testing.expectEqual(@as(usize, 0), state.len);
}

fn covered(_: *anyopaque, _: math.Vec, _: math.Vec, _: u32, _: u32) bool {
    return true;
}

test "rain is heard under its clouds and not over them, and a storm is louder than fog" {
    var loud: [3]f32 = undefined;
    for (&loud, [_]components.weather_mod.Kind{ .fog, .rain, .storm }) |*sum, kind| {
        var scene = try Storm.init(.{ .kind = kind, .seed = 4 });
        defer scene.deinit();
        sum.* = try scene.loudness();
    }
    try expect(loud[0] < 0.01 and loud[1] > 0.01 and loud[2] > loud[1] * 1.2);
    // As high as an airliner, then where there is no air.
    for ([_]f32{ 8_000, 40_000 }) |height| {
        var scene = try Storm.init(.{ .kind = .rain, .seed = 4 });
        defer scene.deinit();
        const ears = scene.world.entitiesWith(components.AudioListener)[0];
        scene.world.getComponentMut(ears, Transform).?.position = .{ 0, height, 0, 1 };
        const high = try scene.loudness();
        const node = scene.engine.weather.node.?;
        try expect(node.sound.air_to.rain == 0 and high < loud[1]);
        if (height > 20_000) try expect(node.sound.air_to.wind == 0 and high < 1e-3);
    }
}

test "under a roof a storm is quieter" {
    var loud: [2]f32 = @splat(0);
    for (&loud, [_]bool{ false, true }) |*sum, roof| {
        var storm = try Storm.init(.{ .kind = .storm, .seed = 4 });
        defer storm.deinit();
        var nothing: u8 = 0;
        if (roof) storm.engine.occluder = .{ .ctx = &nothing, .blocked = covered };
        for (0..@as(usize, @intFromFloat(due(4))) + 60) |_| sum.* += try storm.tick(true);
    }
    try expect(loud[1] > 0 and loud[1] < loud[0] * 0.9);
}

test "thunder is as late where the ticks come two at a time, as they do to a client of a match" {
    const when = due(4);
    var storm = try Storm.init(.{ .kind = .storm, .seed = 4 });
    defer storm.deinit();
    const heard = for (1..@as(usize, @intFromFloat(when * 2)) + 60) |number| {
        weather_rules.tick(&storm.world, step);
        const weather = storm.world.getComponentMut(storm.weather, Weather).?;
        const own = weather.age;
        // A snapshot of every second tick, and one step of the client's own.
        weather.age = own - own % 2 + 1;
        _ = try storm.tick(false);
        storm.world.getComponentMut(storm.weather, Weather).?.age = own;
        const node = storm.engine.weather.node orelse continue;
        const rolls = for (node.sound.claps) |clap| {
            if (clap != null) break true;
        } else false;
        if (rolls) break @as(f32, @floatFromInt(number));
    } else return error.NoThunder;
    errdefer std.debug.print("thunder due at tick {d:.0} is heard at {d:.0}\n", .{ when, heard });
    try expect(@abs(heard - when) < 6);
}

test "the weather is heard on the bus called ambient where the project has one, else on sfx" {
    for ([_]bool{ true, false }) |has| {
        const table = audio.buses.fromManifest(allocator, if (has) "{\"audio\":{\"buses\":{\"ambient\":1}}}" else "{}");
        const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = ".", .buses = table });
        defer engine.destroy();
        var world = World.init(allocator);
        defer world.deinit();
        const ears = try world.createNamedEntity("Ears");
        try world.setComponent(ears, Transform, .{});
        try world.setComponent(ears, components.AudioListener, .{});
        try world.setComponent(try world.createNamedEntity("Weather"), Weather, .{ .kind = .rain });
        var block: [800 * 2]f32 = undefined;
        for (0..60) |_| {
            weather_rules.tick(&world, step);
            engine.update(&world, step);
            try std.testing.expectEqual(@as(usize, 800), engine.readFrames(&block));
        }
        try expect(engine.busLevel("master").?.rms > 0);
        try std.testing.expectEqual(!has, engine.busLevel("sfx").?.rms > 0);
        if (has) try expect(engine.busLevel("ambient").?.rms > 0);
    }
}
