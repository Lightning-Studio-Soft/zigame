//! What the wind does to a plant: its foot and its height stay, it leans the way
//! the wind blows and more in more of it, sways without a jump where its round
//! starts over, and stands still when nothing blows, when it is told to and
//! when it is no taller than wide.
const std = @import("std");
const plant_wind = @import("plant_wind.zig");
const components = @import("../components/mod.zig");
const Wind = @import("wind.zig").Wind;
const World = @import("../ecs/world.zig").World;
const Air = plant_wind.Air;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

const pine = [3]f32{ 0, 6, 0 };

fn steady(speed: f32, tick: u32) Air {
    return .in(&.{ .velocity = .{ speed, 0 }, .gusts = 0 }, tick);
}

fn length(of: [3]f32) f32 {
    return @sqrt(of[0] * of[0] + of[1] * of[1] + of[2] * of[2]);
}

test "a plant leans the way the wind blows, further in more of it, and is as long as it was" {
    var last: f32 = 0;
    for ([_]f32{ 2, 5, 12, 25, 60 }) |speed| {
        // Over its whole round, so that where it sways to counts out.
        var sum: f32 = 0;
        for (0..64) |step| {
            const top = steady(speed, @intCast(step * 60)).lean(pine, .{ 3, 0, 7 }, 1);
            try expectApproxEqAbs(@as(f32, 6), length(top), 1e-4);
            try expect(top[0] > 0 and top[1] > 0);
            // Never further than its cap and its sway take it.
            try expect(top[0] / top[1] < 0.55);
            try expect(@abs(top[2]) < top[0]);
            sum += top[0] / 64;
        }
        try expect(sum > last);
        last = sum;
    }
    // At 12 m/s about a tenth of its height.
    const breeze = steady(12, 0).lean(pine, .{ 3, 0, 7 }, 1);
    try expect(breeze[0] > 0.3 and breeze[0] < 0.9);
}

test "nothing leans without wind, without a share of it, or without height" {
    try expectEqual(pine, steady(0, 100).lean(pine, .{ 3, 0, 7 }, 1));
    try expectEqual(pine, steady(20, 100).lean(pine, .{ 3, 0, 7 }, 0));
    try expectEqual([3]f32{ 0, 0, 0 }, steady(20, 100).lean(.{ 0, 0, 0 }, .{ 3, 0, 7 }, 1));
    // A wind along the stem has nothing to push on.
    try expectEqual([3]f32{ 6, 0, 0 }, steady(20, 100).lean(.{ 6, 0, 0 }, .{ 3, 0, 7 }, 1));
}

test "a plant sways from tick to tick without a jump, where its round starts over too, and two apart not alike" {
    for ([_]f32{ 0.3, 1.1, 6, 25 }) |tall| {
        const stem = [3]f32{ 0, tall, 0 };
        var most: f32 = 0;
        var before = steady(14, plant_wind.round_ticks - 90).lean(stem, .{ 3, 0, 7 }, 1);
        for (plant_wind.round_ticks - 89..plant_wind.round_ticks + 90) |tick| {
            const now = steady(14, @intCast(tick)).lean(stem, .{ 3, 0, 7 }, 1);
            most = @max(most, length(.{ now[0] - before[0], now[1] - before[1], now[2] - before[2] }));
            before = now;
        }
        try expect(most > 0);
        try expect(most < tall * 0.02);
    }
    const one = steady(14, 10).lean(pine, .{ 3, 0, 7 }, 1);
    const other = steady(14, 10).lean(pine, .{ 4.5, 0, 8 }, 1);
    try expect(!std.mem.eql(f32, &one, &other));
}

test "a plant stands as it stood when the floating origin moves" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, components.Weather, .{ .begun = true, .now_wind = .{ 14, 3, 0, 0 }, .age = 700 });
    const land = try world.createNamedEntity("Land");
    try world.setComponent(land, components.FloatingOrigin, .{ .cell = 512 });
    // Gusts keep their place by `Wind.carried`, which is not asked here.
    var air = Air.of(&world).?;
    air.gusts = 0;
    const before = air.lean(pine, .{ 1124.5, 0, -382.25 }, 1);
    // Two cells along X and one back along Z: the same place of the land.
    const origin = world.getComponentMut(land, components.FloatingOrigin).?;
    origin.origin_x = 2;
    origin.origin_z = -1;
    air = Air.of(&world).?;
    air.gusts = 0;
    const after = air.lean(pine, .{ 100.5, 0, 129.75 }, 1);
    for (before, after) |one, other| try expectApproxEqAbs(one, other, 2e-3);
    air.origin = 0;
    const jumped = air.lean(pine, .{ 100.5, 0, 129.75 }, 1);
    try expect(length(.{ jumped[0] - after[0], jumped[1] - after[1], jumped[2] - after[2] }) > 0.02);
}

test "what is tall and thin gives way, and what is no taller than wide does not" {
    try expectEqual(@as(f32, 1), plant_wind.shareOf(.{ 1.5, 6, 1.5 }, 1));
    try expectEqual(@as(f32, 0.5), plant_wind.shareOf(.{ 1.5, 6, 1.5 }, 0.5));
    try expectEqual(@as(f32, 0), plant_wind.shareOf(.{ 1.5, 6, 1.5 }, 0));
    try expectEqual(@as(f32, 0), plant_wind.shareOf(.{ 1.3, 0.8, 1.1 }, 1));
    try expectEqual(@as(f32, 0), plant_wind.shareOf(.{ 1, 1, 1 }, 1));
    try expectEqual(@as(f32, 0.5), plant_wind.shareOf(.{ 1, 2, 0.2 }, 1));
    try expectEqual(@as(f32, 0), plant_wind.shareOf(.{ 1, std.math.nan(f32), 1 }, 1));
    try expectEqual(@as(f32, 0), plant_wind.shareOf(.{ 1, 4, 1 }, std.math.nan(f32)));
}

test "the air is the weather's wind, and there is none in a scene without weather" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try expect(Air.of(&world) == null);
    const sky = try world.createNamedEntity("Sky");
    try world.setComponent(sky, components.Weather, .{ .begun = true, .now_wind = .{ 9, -4, 120, 35 }, .age = plant_wind.round_ticks + 960 });
    const air = Air.of(&world).?;
    try expectEqual([4]f32{ 9, -4, 120, 35 }, air.flow);
    try expectEqual(@as(f32, 0.25), air.round);
    try expectEqual(@as(u32, 1), air.blows);
}
