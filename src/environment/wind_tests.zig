//! The wind: still when there is none, steady without gusts, the wind it says on
//! average, and gusts that arrive downwind later as they were.
const std = @import("std");
const wind_mod = @import("wind.zig");
const Wind = wind_mod.Wind;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "no wind is no wind, and one without gusts is the same everywhere" {
    const still = Wind{};
    try expectEqual([3]f32{ 0, 0, 0 }, still.at(.{ 12, 3, -40 }));
    const steady = Wind{ .velocity = .{ 3, -4 }, .gusts = 0 };
    for ([_][3]f32{ .{ 0, 0, 0 }, .{ 100, 5, -7 }, .{ -3000.5, 0, 12 } }) |place| {
        const blows = steady.at(place);
        try expectEqual(@as(f32, 3), blows[0]);
        try expectEqual(@as(f32, 0), blows[1]);
        try expectEqual(@as(f32, -4), blows[2]);
    }
}

test "a gust travels over the land with the wind, and is on average the wind it says" {
    const before = Wind{ .velocity = .{ 8, 0 }, .seed = 7 };
    var after = before;
    // Two seconds in steps: 16 metres.
    for (0..128) |_| after.carry(1.0 / 64.0);
    try expectEqual(@as(f32, 16), after.carried[0]);
    var total: f64 = 0;
    var weakest: f32 = 100;
    var strongest: f32 = 0;
    var changed: usize = 0;
    for (0..64) |row| for (0..64) |column| {
        const x: f32 = @floatFromInt(column * 8);
        const z: f32 = @floatFromInt(row * 8);
        const here = before.at(.{ x, 0, z });
        try expectEqual(here, after.at(.{ x + 16, 0, z }));
        if (!std.meta.eql(here, after.at(.{ x, 0, z }))) changed += 1;
        total += here[0];
        weakest = @min(weakest, here[0]);
        strongest = @max(strongest, here[0]);
    };
    const mean = total / (64 * 64);
    errdefer std.debug.print("wind of 8: mean {d:.2}, {d:.2} to {d:.2}, {d} places changed\n", .{ mean, weakest, strongest, changed });
    try expect(@abs(mean - 8) < 0.8);
    try expect(weakest >= 0 and weakest < 7 and strongest > 9);
    try expect(changed > 4000);
}

test "a place that is no number, and one far out of the world, have a wind that is one" {
    const windy = Wind{ .velocity = .{ 5, 5 } };
    const nan = std.math.nan(f32);
    for ([_][3]f32{ .{ nan, 0, 0 }, .{ 0, 0, std.math.inf(f32) }, .{ 1e30, 1e30, -1e30 } }) |place| {
        for (windy.at(place)) |lane| try expect(std.math.isFinite(lane));
    }
    // The way the gusts come starts over long before a step gets lost in it.
    var far = Wind{ .velocity = .{ 100, 0 }, .carried = .{ wind_mod.longest_way - 50, 0 } };
    far.carry(1.0 / 60.0);
    try expect(far.carried[0] > wind_mod.longest_way - 50);
    far.carry(1);
    try expect(far.carried[0] < 100);
}
