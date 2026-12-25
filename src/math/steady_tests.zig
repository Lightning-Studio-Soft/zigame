//! Tests for `steady.zig`: right to the last digits, and the same bits on every
//! machine (each pinned to what one made of it).
const std = @import("std");
const steady = @import("steady.zig");

const expectEqual = std.testing.expectEqual;

test "what fades is right to a ten-millionth, from nothing to all of it" {
    var over: f32 = 0;
    while (over < 30) : (over = over * 1.07 + 0.001) {
        const right = @exp(-@as(f64, over));
        errdefer std.debug.print("\nfading({d}) is {d}, not {d}\n", .{ over, steady.fading(over), right });
        try std.testing.expectApproxEqRel(right, @as(f64, steady.fading(over)), 1.2e-7);
    }
    try expectEqual(@as(f32, 1), steady.fading(0));
    try expectEqual(@as(f32, 1), steady.fading(-3));
    try expectEqual(@as(f32, 1), steady.fading(std.math.nan(f32)));
    try expectEqual(@as(f32, 0), steady.fading(std.math.inf(f32)));
}

test "the power of ten a number begins with" {
    const cases = [_]struct { f64, i32 }{
        .{ 1, 0 },                 .{ 9.999, 0 },             .{ 10, 1 },      .{ 1000, 3 },
        .{ 1e22, 22 },             .{ 0.1, -1 },              .{ 0.0999, -2 }, .{ 0.5, -1 },
        .{ @as(f32, 0.01), -3 },   .{ @as(f32, 0.001), -3 },  .{ 0, 0 },       .{ -4, 0 },
        .{ std.math.inf(f64), 0 }, .{ std.math.nan(f64), 0 },
    };
    for (cases) |case| {
        errdefer std.debug.print("\nmagnitude({d}) is {d}, not {d}\n", .{ case[0], steady.magnitude(case[0]), case[1] });
        try expectEqual(case[1], steady.magnitude(case[0]));
    }
}

test "the same bits on every machine" {
    var made: [4]u32 = undefined;
    for ([_]f32{ 1.0 / 7.2, 0.0641, 1, 5.5 }, &made) |over, *bits| bits.* = @bitCast(steady.fading(over));
    errdefer std.debug.print("\nfading gives {x} {x} {x} {x}\n", .{ made[0], made[1], made[2], made[3] });
    try expectEqual([4]u32{ 0x3f5ecd9a, 0x3f701af3, 0x3ebc5ab2, 0x3b85ea53 }, made);
}
