//! What falls, in numbers: nothing without weather, more of the same places
//! with more rain, no jump where a count starts over, and a map from above that
//! stands still while the camera goes about in the middle of it.
const std = @import("std");
const downfall = @import("downfall.zig");
const wind_mod = @import("wind.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;
const Above = downfall.Above;

test "a dry sky lets nothing fall, and neither does one that is under the camera" {
    try expectEqual(@as(u32, 0), downfall.falling(&.{ .now = .{ .wind = .{ 9, 0 } }, .carried = null, .seconds = 4 }, 1).total);
    const rain = downfall.falling(&.{ .now = .{ .rain = 1 }, .carried = null, .seconds = 4, .share = downfall.shareAt(5000, 700, 2000) }, 1);
    try expectEqual(@as(u32, 0), rain.len);
    try expectEqual(@as(f32, 1), downfall.shareAt(2, 700, 2000));
    try expectApprox(0.5, downfall.shareAt(1350, 700, 2000), 1e-5);
}

test "each kind has its own drops, one behind the other, and a change of weather holds them all" {
    const all = downfall.falling(&.{ .now = .{ .rain = 0.5, .snow = 0.25, .sand = 1 }, .carried = null, .seconds = 1 }, 1);
    var next: u32 = 0;
    for (all.slice()) |layer| {
        try expectEqual(next, layer.places[0]);
        next += layer.places[1];
        // The shader takes sixty-four at a time.
        try expectEqual(@as(u32, 0), layer.places[1] % 64);
    }
    try expectEqual(next, all.total);
    try expect(all.len <= downfall.most_layers);
    try expectEqual(@as(f32, 0.5), all.layers[0].shape[3]);
    const fewer = downfall.falling(&.{ .now = .{ .rain = 0.5, .snow = 0.25, .sand = 1 }, .carried = null, .seconds = 1 }, 4);
    try expectEqual(all.total, fewer.total * 4);
}

test "rain goes on where the wind's way starts over, and a second later is a second further" {
    const end = wind_mod.longest_way;
    const before = downfall.falling(&.{ .now = .{ .rain = 1, .snow = 1, .wind = .{ 6, 0 } }, .carried = .{ end - 0.5, 0 }, .seconds = 2 }, 1);
    const after = downfall.falling(&.{ .now = .{ .rain = 1, .snow = 1, .wind = .{ 6, 0 } }, .carried = .{ 0, 0 }, .seconds = 2 }, 1);
    const later = downfall.falling(&.{ .now = .{ .rain = 1, .snow = 1, .wind = .{ 6, 0 } }, .carried = .{ 0, 0 }, .seconds = 3 }, 1);
    for (before.slice(), after.slice(), later.slice()) |one, two, three| {
        const box = one.velocity[3];
        const share: f32 = if (one.velocity[1] < -5) 0.5 else 1;
        try expectApprox(0.5 * share, @mod(two.moved[0] - one.moved[0], box), 1e-3);
        try expectApprox(@mod(two.velocity[1], box), @mod(three.moved[1] - two.moved[1], box), 1e-3);
        for (0..3) |axis| try expect(one.moved[axis] >= 0 and one.moved[axis] <= box);
    }
    // Where nobody plays the clock carries it, along its own streaks.
    const still = downfall.falling(&.{ .now = .{ .rain = 1, .wind = .{ 6, 0 } }, .carried = null, .seconds = 1 }, 1);
    try expectApprox(still.layers[0].velocity[0], still.layers[0].moved[0], 1e-4);
}

test "around a planet it falls toward the ground there" {
    const up = [3]f32{ 1, 0, 0 };
    const all = downfall.falling(&.{ .now = .{ .rain = 1, .wind = .{ 6, 2 } }, .carried = null, .seconds = 1, .up = up }, 1);
    // The wind along X would be up: only what goes along the ground is left.
    try expectApprox(-8.5, all.layers[0].velocity[0], 1e-5);
    try expectApprox(1, all.layers[0].velocity[2], 1e-5);
}

test "splashes and flakes go round without a jump" {
    const now = downfall.splashAt(100);
    const next = downfall.splashAt(100 + downfall.splash_seconds);
    try expectApprox(now[0] + 1, next[0], 0);
    try expectApprox(now[1], next[1], 1e-4);
    try expect(downfall.splashAt(1e7)[0] < 65_536 and downfall.splashAt(-3)[0] == 0);
    try expectApprox(downfall.swayAt(1), downfall.swayAt(7), 1e-5);
}

fn projected(above: *const Above, point: [3]f32) [3]f32 {
    const matrix = above.viewProj();
    var out: [3]f32 = undefined;
    for (&out, 0..) |*lane, column| {
        lane.* = matrix[3][column];
        for (0..3) |axis| lane.* += point[axis] * matrix[axis][column];
    }
    return out;
}

test "the map from above stands still under a camera that goes about, and holds all that falls around it" {
    const one = Above.around(.{ 3, 2, -5 }, .{});
    try std.testing.expectEqualDeep(one, Above.around(.{ -5, 20, 5 }, .{}));
    // A step over the edge of its middle, to any side.
    for ([_][3]f32{ .{ 6.1, 2, -5 }, .{ -6.1, 2, -5 }, .{ 3, 2, 6.1 }, .{ 3, 2, -6.1 } }) |eye| try expect(!std.meta.eql(one, Above.around(eye, .{})));
    // The largest box around a camera as far from the middle as it goes.
    for ([_]f32{ -40, 40 }) |x| for ([_]f32{ -40, 40 }) |z| {
        const at = projected(&one, .{ x, 0, z });
        try expect(@abs(at[0]) < 1 and @abs(at[1]) < 1);
        // `shaders/downfall.wgsl` reads the texel a place falls into.
        try expectApprox(x / Above.side + 0.5, at[0] * 0.5 + 0.5, 1e-5);
        try expectApprox(z / Above.side + 0.5, 0.5 - at[1] * 0.5, 1e-5);
    };
    // What is higher is nearer, and nothing a person builds is cut off.
    const roof = projected(&one, .{ 0, 30, 0 })[2];
    const floor = projected(&one, .{ 0, 0, 0 })[2];
    try expect(roof < floor and roof > 0 and floor < 1);
    try expectApprox(30, (floor - roof) * (Above.over + Above.under), 1e-2);
    try expect(one.holds(.{ 40, 0, 0 }, .{ 60, 1, 1 }) and !one.holds(.{ 60, 0, 0 }, .{ 70, 1, 1 }));
    const inf = std.math.inf(f32);
    try expect(one.holds(.{ -inf, -inf, -inf }, .{ inf, inf, inf }));
}

test "the map from above looks down on a planet wherever one stands" {
    const ground = downfall.Ground{ .centre = .{ 10, 0, 0 }, .radius = 6000 };
    for ([_][3]f32{ .{ 0, 1, 0 }, .{ 1, 0, 0 }, .{ 0, 0, -1 }, .{ 0.6, -0.64, 0.48 } }) |way| {
        const eye = [3]f32{ 10 + way[0] * 6002, way[1] * 6002, way[2] * 6002 };
        const above = Above.around(eye, ground);
        const here = projected(&above, eye);
        try expect(@abs(here[0]) < 0.4 and @abs(here[1]) < 0.4);
        const higher = projected(&above, .{ 10 + way[0] * 6010, way[1] * 6010, way[2] * 6010 });
        try expect(higher[2] < here[2]);
        var straight: f32 = 0;
        for (0..3) |axis| straight += above.up[axis] * way[axis];
        try expect(straight > 0.9999);
    }
}

test "a lower quality has fewer drops, and auto is by the card" {
    const Quality = downfall.Quality;
    try expectEqual(Quality.high.picture(false), Quality.auto.picture(false));
    try expectEqual(Quality.medium.picture(true), Quality.auto.picture(true));
    try expect(Quality.low.picture(false).part > Quality.medium.picture(false).part);
}
