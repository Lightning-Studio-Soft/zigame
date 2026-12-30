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

test "a camera without perspective has the map around what it looks at, however far off it stands" {
    const Looked = downfall.Looked;
    // Seen from above at two tilts, a town on a hill 80 metres high: its houses say where the ground is.
    for ([_]f32{ 0.35, 0.6 }) |down| for ([_]f32{ 10, 60, 200 }) |off| {
        const forward = [3]f32{ 0, -down, -@sqrt(1 - down * down) };
        var looked = Looked.from(.{ 5, 80 - forward[1] * off, -forward[2] * off }, forward, .{});
        for (0..8) |index| looked.add(.{ @floatFromInt(index), if (index % 2 == 0) 80 else 83, 0 }, .{ 0, 0 });
        const place = looked.place(.{}, 1000);
        for (place, [3]f32{ 5, 80, 0 }) |here, there| try expectApprox(there, here, 5);
        // Around the camera the map has it only while that stands close.
        const own = Above.around(looked.eye, .{});
        try expect((@abs(alongside(&own, .{ 5, 80, 0 })) < Above.side / 2) == (off < 50));
        try expect(@abs(alongside(&Above.around(place, .{}), .{ 5, 80, 0 })) <= 12);
    };
}

fn alongside(above: *const Above, point: [3]f32) f32 {
    const row = above.row(above.v);
    return row[0] * point[0] + row[1] * point[1] + row[2] * point[2] + row[3];
}

test "the place an orthographic camera looks at glides as it does, whatever comes into the picture and leaves it" {
    const Thing = struct { x: f32, y: f32, z: f32 };
    // A picture 24 metres high of a street, of a village of floors and roofs, and of a town with more of them than one counts.
    for ([_]f32{ 0.35, 0.57 }) |down| for ([_]usize{ 24, 400, 4000 }) |count| {
        const along = @sqrt(1 - down * down);
        var random = std.Random.DefaultPrng.init(count);
        const things = try std.testing.allocator.alloc(Thing, count);
        defer std.testing.allocator.free(things);
        for (things, 0..) |*thing, index| {
            const house = things[index -| 1];
            thing.* = if (index % 2 == 1) .{ .x = house.x, .y = 6, .z = house.z } else .{
                .x = random.random().float(f32) * 90 - 10,
                .y = 0,
                .z = random.random().float(f32) * 60 - 30,
            };
        }
        var before: ?[3]f32 = null;
        var most: f32 = 0;
        for (0..280) |step| {
            const x = @as(f32, @floatFromInt(step)) * 0.25;
            var looked = downfall.Looked.from(.{ x, 60 * down, 60 * along }, .{ 0, -down, -along }, .{});
            for (things) |thing| looked.add(.{ thing.x, thing.y, thing.z }, .{ (thing.x - x) / 21, (thing.y * along - thing.z * down) / 12 });
            const place = looked.place(.{}, 1000);
            if (before) |last| most = @max(most, @abs(place[2] - last[2]));
            before = place;
        }
        errdefer std.debug.print("{d} steep, {d} things: the place jumps by {d:.2} metres\n", .{ down, count, most });
        // A step of the camera is as long.
        try expect(most < 0.25);
    };
}

test "from the side the things in the picture say how far off its middle is, and an empty one has the flat land" {
    const Looked = downfall.Looked;
    const middle = [2]f32{ 0, 0 };
    // A game of four things, and mountains far behind it.
    var beside = Looked.from(.{ 3, 20, 40 }, .{ 0, 0, -1 }, .{});
    for ([_]f32{ -2, 0, 0, 2 }) |z| beside.add(.{ 0, 21, z }, middle);
    beside.add(.{ 0, 25, -900 }, middle);
    for (beside.place(.{}, 1000), [3]f32{ 3, 20, 0 }) |here, there| try expectApprox(there, here, 1);
    // Nothing in it: where flat land is, a planet's too, or, seen from the side, the camera's own place.
    const down = [3]f32{ 0, -0.6, -0.8 };
    var empty = Looked.from(.{ 0, 30, 40 }, down, .{});
    // Behind the camera.
    empty.add(.{ 0, 60, 80 }, middle);
    for (empty.place(.{}, 1000), [3]f32{ 0, 0, 0 }) |here, there| try expectApprox(there, here, 1e-3);
    const round = downfall.Ground{ .centre = .{ 0, -6000, 0 }, .radius = 6000 };
    for (Looked.from(.{ 0, 200, 0 }, .{ 0, -1, 0 }, round).place(round, 1000), [3]f32{ 0, 0, 0 }) |here, there| try expectApprox(there, here, 1e-2);
    try std.testing.expectEqual([3]f32{ 0, 30, 40 }, Looked.from(.{ 0, 30, 40 }, .{ 0, 0, -1 }, .{}).place(.{}, 1000));
    // No farther than it sees, and nothing that has a bad number counts.
    var short = Looked.from(.{ 0, 30, 40 }, down, .{});
    short.add(.{ 0, std.math.nan(f32), 0 }, middle);
    short.add(.{ 0, 0, 0 }, .{ std.math.nan(f32), 0 });
    for (short.place(.{}, 10), [3]f32{ 0, 24, 32 }) |here, there| try expectApprox(there, here, 1e-3);
}

test "a camera without perspective that turns from the side to above has its place go along" {
    var before: ?[3]f32 = null;
    for (0..200) |step| {
        const turn = @as(f32, @floatFromInt(step)) * 0.005;
        const forward = [3]f32{ 0, -@sin(turn), -@cos(turn) };
        // It turns around the middle of the game, forty metres off.
        var looked = downfall.Looked.from(.{ 0, -forward[1] * 40, -forward[2] * 40 }, forward, .{});
        for ([_]f32{ -3, 0, 4 }) |z| looked.add(.{ 0, 1, z }, .{ 0, 0 });
        const place = looked.place(.{}, 1000);
        if (before) |last| for (place, last) |here, there| try expect(@abs(here - there) < 1);
        before = place;
    }
}
