//! The clouds of a moment: the artist's while the weather is clear, the
//! weather's own over them, drifting without a jump.
const std = @import("std");
const clouds = @import("clouds.zig");
const weather_rules = @import("weather.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;

const Clouds = components.Clouds;
const Weather = components.Weather;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

fn scene(own: ?Clouds, weather: ?Weather) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    if (own) |described| try world.setComponent(try world.createNamedEntity("Clouds"), Clouds, described);
    if (weather) |described| try world.setComponent(try world.createNamedEntity("Weather"), Weather, described);
    return world;
}

fn skyOf(own: ?Clouds, weather: ?Weather) !?clouds.Sky {
    var world = try scene(own, weather);
    defer world.deinit();
    return clouds.of(&world, 0);
}

test "a sky with no clouds, a clear weather or clouds of nothing draws none" {
    try expectEqual(@as(?clouds.Sky, null), try skyOf(null, null));
    try expectEqual(@as(?clouds.Sky, null), try skyOf(null, .{ .kind = .clear }));
    try expectEqual(@as(?clouds.Sky, null), try skyOf(.{ .coverage = 0, .high_clouds = 0 }, null));
    try expectEqual(@as(?clouds.Sky, null), try skyOf(.{ .density = 0, .high_clouds = 0 }, null));
    // The thin ones alone are a sky too.
    try expect(try skyOf(.{ .coverage = 0, .high_clouds = 0.5 }, null) != null);
}

test "in clear weather the artist's clouds stand as they were made, and every other closes the sky over them" {
    const own = Clouds{ .coverage = 0.3, .kind = 0.7, .bottom = 900, .top = 2100, .density = 0.8, .color = .{ 1, 0.9, 0.8, 1 }, .wind = .{ 0, 0, 0, 0 } };
    const alone = (try skyOf(own, null)).?;
    const clear = (try skyOf(own, .{ .kind = .clear })).?;
    try expectEqual(alone, clear);
    try expectEqual(@as(f32, 0.3), alone.coverage);
    try expectEqual(@as(f32, 900), alone.bottom);
    try expectEqual(@as(f32, 2100), alone.top);

    const rain = (try skyOf(own, .{ .kind = .rain })).?;
    const storm = (try skyOf(own, .{ .kind = .storm })).?;
    try expectEqual(@as(f32, 1), rain.coverage);
    try expect(rain.bottom < alone.bottom and rain.density > alone.density);
    try expect(storm.top - storm.bottom > rain.top - rain.bottom and storm.density > rain.density);
    // Whatever they weigh, they are the colour the artist gave them.
    try expectEqual(alone.color, storm.color);
    // And a weather brings its own where nobody made any.
    try expectEqual(@as(f32, 1), (try skyOf(null, .{ .kind = .rain })).?.coverage);
}

test "a change of the weather moves the clouds without a jump, and writes nothing over the artist's" {
    const own = Clouds{ .coverage = 0.3, .kind = 0.8 };
    var world = try scene(own, .{ .kind = .clear, .blend_seconds = 10 });
    defer world.deinit();
    weather_rules.tick(&world, 1.0 / 60.0);
    const entity = components.weather_mod.owner(&world).?;
    world.getComponentMut(entity, Weather).?.kind = .storm;
    var before = clouds.of(&world, 0).?;
    for (0..700) |_| {
        weather_rules.tick(&world, 1.0 / 60.0);
        const after = clouds.of(&world, 0).?;
        try expect(@abs(after.coverage - before.coverage) < 0.01);
        try expect(@abs(after.heap - before.heap) < 0.01);
        try expect(@abs(after.bottom - before.bottom) < 10);
        try expect(@abs(after.top - before.top) < 30);
        try expect(@abs(after.density - before.density) < 0.02);
        before = after;
    }
    try expectEqual(@as(f32, 1), before.coverage);
    try expectEqual(own, components.clouds_mod.active(&world).?.*);
}

test "clouds drift with their own wind by the clock, start over without a jump, and stay over the land when the origin moves" {
    const own = Clouds{ .wind = .{ 8, 0, -4, 0 } };
    var world = try scene(own, null);
    defer world.deinit();
    const ten = clouds.of(&world, 10).?.moved;
    try expectApprox(@as(f32, 80), ten[0], 1e-3);
    try expectApprox(clouds.pattern_size - 40, ten[1], 1e-2);
    // Two days on it is as fine as in the first minute.
    const long: f64 = 172_800;
    const one = clouds.of(&world, long).?.moved;
    const next = clouds.of(&world, long + 0.125).?.moved;
    try expectApprox(@as(f32, 1), next[0] - one[0], 0.01);

    // Two cells on, the same cloud is 1,024 m nearer the scene's zero.
    const origin = try world.createNamedEntity("Origin");
    try world.setComponent(origin, components.FloatingOrigin, .{ .cell = 512, .origin_x = 2 });
    const shifted = clouds.of(&world, 10).?.moved;
    try expectApprox(@mod(ten[0] - 1024, clouds.pattern_size), shifted[0], 1e-2);
    try expectEqual(ten[1], shifted[1]);
}

test "with a weather its wind carries them, the same for whoever joins late" {
    var world = try scene(.{ .wind = .{ 50, 0, 0, 0 } }, .{ .kind = .cloudy, .wind = 10, .wind_direction = .{ 0, 0, 1, 0 } });
    defer world.deinit();
    for (0..600) |_| weather_rules.tick(&world, 1.0 / 60.0);
    const here = clouds.of(&world, 10).?.moved;
    // Whatever the clock of the computer says.
    try expectEqual(here, clouds.of(&world, 9999).?.moved);
    try expectApprox(@as(f32, 0), here[0], 1e-3);
    try expectApprox(@as(f32, 100), here[1], 0.5);
}

test "numbers a script broke are a sky all the same" {
    const nan = std.math.nan(f32);
    const sky = (try skyOf(.{ .coverage = nan, .kind = nan, .bottom = nan, .top = -5, .density = std.math.inf(f32), .color = .{ nan, 1, 1, 1 }, .detail = nan, .wind = .{ nan, 0, nan, 0 }, .high_clouds = 0.5, .shadow = nan }, null)).?;
    inline for (@typeInfo(clouds.Sky).@"struct".field_names) |name| {
        const value = @field(sky, name);
        switch (@TypeOf(value)) {
            f32 => try expect(std.math.isFinite(value)),
            [2]f32, [3]f32 => for (value) |lane| try expect(std.math.isFinite(lane)),
            else => {},
        }
    }
    try expect(sky.top > sky.bottom);
}
