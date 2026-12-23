//! What the weather leaves on the ground, as numbers (`environment/wet_ground.zig`).
const std = @import("std");
const wet_ground = @import("wet_ground.zig");
const weather_rules = @import("weather.zig");
const Above = @import("downfall.zig").Above;

const expectEqual = std.testing.expectEqual;
const expect = std.testing.expect;

test "wet ground: dry and bare ground is all zero, whatever falls" {
    const above = Above.around(.{ 0, 2, 0 }, .{});
    const nothing = wet_ground.of(&.{ .rain = 1, .sand = 1 }, &above, 1024, 3);
    for (std.mem.asBytes(&nothing)) |byte| try expectEqual(@as(u8, 0), byte);
}

test "wet ground: it stays wet and covered after the rain and the snow are over" {
    const above = Above.around(.{ 100, 2, -40 }, .{});
    const after = wet_ground.of(&.{ .wetness = 0.7, .snow_depth = weather_rules.covering_snow }, &above, 1024, 245);
    try expectEqual([4]f32{ 0.7, 1, 0, 5 }, after.state);
    try expectEqual(@as(f32, 1024), after.map[3]);
    // The map's own middle is at 0, 0 of it, and a metre up is a metre.
    const middle = above.middle;
    for ([_][4]f32{ after.map_u, after.map_v, after.map_up }) |axis| {
        try std.testing.expectApproxEqAbs(@as(f32, 0), axis[0] * middle[0] + axis[1] * middle[1] + axis[2] * middle[2] + axis[3], 1e-3);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1), after.map_up[1], 1e-6);
}

test "wet ground: snow hides more the deeper it lies, and all of it at the depth that covers" {
    try expectEqual(@as(f32, 0), wet_ground.covered(0));
    try expectEqual(@as(f32, 0), wet_ground.covered(std.math.nan(f32)));
    var before: f32 = 0;
    for (1..16) |step| {
        const now = wet_ground.covered(@as(f32, @floatFromInt(step)) * 0.01);
        try expect(now > before and now <= 1);
        before = now;
    }
    try expectEqual(@as(f32, 1), wet_ground.covered(weather_rules.covering_snow));
    try expectEqual(@as(f32, 1), wet_ground.covered(9));
}

test "wet ground: a material turns away what it says, and one that says nothing keeps its bytes" {
    try expectEqual(@as(u7, 0), wet_ground.turnedAway(1));
    try expectEqual(@as(u7, 0), wet_ground.turnedAway(7));
    try expectEqual(@as(u7, 0), wet_ground.turnedAway(std.math.nan(f32)));
    try expectEqual(@as(u7, 127), wet_ground.turnedAway(0));
    try expectEqual(@as(u7, 127), wet_ground.turnedAway(-3));
    try expectEqual(@as(u7, 64), wet_ground.turnedAway(0.5));
}
