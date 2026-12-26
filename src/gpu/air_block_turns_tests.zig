//! Which blocks of the sun's map a frame makes (`air_block_turns.zig`): all of
//! a little, a quarter of much, and never nothing of what waits too long.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const shadow_keep = @import("shadow_keep.zig");
const turns = @import("air_block_turns.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Rect = shadow_keep.Rect;
const Region = shadow_keep.Region;
const Turns = turns.Turns;

const side = 2048;
const along = along: {
    var out: [turns.most_layers]u32 = @splat(32);
    out[0] = 64;
    break :along out;
};
const quarter = (64 * 64 + 32 * 32) / turns.bands;

/// A sun that has turned by `degrees`, over a camera at `x`; both layers of a map.
fn mapsOf(degrees: f32, x: f32) [2]turns.Map {
    var out: [2]turns.Map = undefined;
    const angle = math.toRadians(degrees);
    const direction = math.vec3(@sin(angle), -@cos(angle), 0);
    for (&out, [_]f32{ 5, 20 }) |*map, radius| {
        const eye = math.vec4(x, 0, 0, 1) - direction * math.splat(50);
        map.* = .{
            .view_proj = zm.mul(zm.lookToRh(eye, direction, math.vec3(0, 0, 1)), zm.orthographicRh(2 * radius, 2 * radius, 0, 100)),
            .window = .square(side),
            .center = math.vec3(x, 0, 0),
            .texel = 2 * radius / side,
            .depth = 100,
        };
    }
    return out;
}

fn draw(all: *Turns, maps: *const [2]turns.Map, drawn: ?*const [2]Region) turns.Parts {
    for (maps, 0..) |*map, layer| all.drew(layer, map, side, along[layer], if (drawn) |regions| &regions[layer] else null);
    return all.take(2, side, &along, false);
}

fn tilesOf(parts: *const turns.Parts) u64 {
    var out: u64 = 0;
    for (parts.parts[0..parts.count]) |*part| out += part.tiles.area();
    return out;
}

test "the first frame makes all blocks, and a frame that draws little makes that at once" {
    var all = Turns{};
    const maps = mapsOf(0, 0);
    try expectEqual(@as(u64, 4 * quarter), tilesOf(&draw(&all, &maps, null)));
    // Texels 100 to 300 of the first layer lie in 9 tiles of 32 texels along, and down.
    const little = [2]Region{ .of(.{ .x0 = 100, .y0 = 100, .x1 = 300, .y1 = 300 }), .none };
    try expectEqual(@as(u64, 49), tilesOf(&draw(&all, &maps, &little)));
    try expectEqual(@as(u64, 0), tilesOf(&draw(&all, &maps, &.{ .none, .none })));
    try expect(!all.waiting());
}

test "under a sun that turns each frame makes a quarter, and no block is older than three frames" {
    var all = Turns{};
    _ = draw(&all, &mapsOf(0, 0), null);
    var made_in: [2][turns.bands]u32 = @splat(@splat(0));
    for (1..40) |frame| {
        const parts = draw(&all, &mapsOf(@as(f32, @floatFromInt(frame)) * 0.05, 0), null);
        try expectEqual(@as(u64, quarter), tilesOf(&parts));
        for (parts.parts[0..parts.count]) |*part| {
            const high: i32 = @intCast(along[part.layer] / turns.bands);
            made_in[part.layer][@intCast(@divExact(part.tiles.y0, high))] = @intCast(frame);
        }
        if (frame >= 4) for (&made_in) |*layer| for (layer) |made| try expect(frame - made <= 3);
    }
    // The sun stands still: the quarters that wait are made, and then nothing is.
    const maps = mapsOf(1.95, 0);
    var frames: u32 = 0;
    while (all.waiting()) : (frames += 1) _ = draw(&all, &maps, &.{ .none, .none });
    try expect(frames <= 3);
}

test "a place of the world keeps its spot in the sheet while the camera walks and the sun turns" {
    var all = Turns{};
    var spots: [2]?[2]f32 = @splat(null);
    for (0..60) |frame| {
        const steps: f32 = @floatFromInt(frame);
        const x = steps * 0.06;
        const maps = mapsOf(steps * 0.05, x);
        const parts = draw(&all, &maps, null);
        // A quarter, and the strip that came into the window.
        if (frame > 0) try expect(tilesOf(&parts) <= quarter + 4 * 64 + 2 * 32);
        const sheet = all.sheet(2, side);
        for (&maps, 0..) |*map, layer| {
            const at: [4]f32 = zm.mul(math.vec4(x, 0, 0, 1), map.view_proj);
            const spot = [2]f32{ (at[0] * 0.5 + 0.5 + sheet.shift[layer][0]) * side, (0.5 - at[1] * 0.5 + sheet.shift[layer][1]) * side };
            if (spots[layer]) |before| {
                // It went as far as the camera did, over the light's plane.
                const texels = 0.06 * @cos(math.toRadians(steps * 0.05)) / map.texel;
                const across = @mod(spot[0] - before[0] + side / 2, side) - side / 2;
                const down = @mod(spot[1] - before[1] + side / 2, side) - side / 2;
                try std.testing.expectApproxEqAbs(texels, @sqrt(across * across + down * down), 1.6);
            }
            spots[layer] = spot;
        }
    }
}

test "a quarter that waits is asked where its own map had the place" {
    var all = Turns{};
    const before = mapsOf(0, 0);
    _ = draw(&all, &before, null);
    // The sun turns, the camera walks, and the map begins two centimetres later along the light.
    var after = mapsOf(0.1, 0.06);
    for (&after) |*map| map.view_proj = zm.mul(zm.translation(0, 0.02, 0), map.view_proj);
    _ = draw(&all, &after, null);
    const sheet = all.sheet(2, side);
    for (&before, &after, 0..) |*old, *new, layer| {
        // The first quarter was made just now.
        for (sheet.turned[layer][0]) |row| try expectEqual([4]f32{ 0, 0, 0, 0 }, row);
        for ([_][3]f32{ .{ 0, 0, 0 }, .{ 2, 3, -4 }, .{ -4, -2, 1 }, .{ 1, 5, 4 } }) |at| {
            const there = placeIn(old, at);
            const here = placeIn(new, at);
            const from_middle = [4]f32{ here[0] - 0.5, here[1] - 0.5, here[2], 1 };
            for (sheet.turned[layer][1..]) |quarter_of| for (quarter_of, 0..) |row, axis| {
                var asked = here[axis] + if (axis < 2) sheet.shift[layer][axis] else 0;
                for (row, from_middle) |part, along_it| asked += part * along_it;
                // A twentieth of a texel, over the sheet's edge or not; and a millimetre of depth.
                const off = asked - there[axis];
                if (axis < 2) try std.testing.expectApproxEqAbs(@as(f32, 0), (off - @round(off)) * side, 0.05) else try std.testing.expectApproxEqAbs(@as(f32, 0), off, 1e-5);
            };
        }
    }
}

/// The place of a point of the world in a map, as parts of its sides, and its depth.
fn placeIn(map: *const turns.Map, at: [3]f32) [3]f32 {
    const clip: [4]f32 = zm.mul(math.vec4(at[0], at[1], at[2], 1), map.view_proj);
    return .{ clip[0] * 0.5 + 0.5, 0.5 - clip[1] * 0.5, clip[2] };
}

test "a sun that is set and a camera that jumps make at once all that was never seen" {
    // The last goes four metres, and the first layer's window is ten wide.
    for ([_][2]turns.Map{ mapsOf(20, 0), mapsOf(0.01, 41), mapsOf(0.01, 4) }, [_]u64{ 4 * quarter, 4 * quarter, 64 * 25 }) |after, least| {
        var all = Turns{};
        _ = draw(&all, &mapsOf(0, 0), null);
        const parts = draw(&all, &after, null);
        try expect(tilesOf(&parts) >= least);
    }
}

/// Whether `parts` hold the first two tiles of every row of the first layer.
fn makesFirstTwo(parts: *const turns.Parts) bool {
    for (0..64) |row| {
        for (parts.parts[0..parts.count]) |*part| {
            const tiles = &part.tiles;
            if (part.layer == 0 and tiles.y0 <= row and row < tiles.y1 and @mod(tiles.x0, 64) == 0 and tiles.x1 - tiles.x0 >= 2) break;
        } else return false;
    }
    return true;
}

test "what a window newly holds is made at once, however much else is due" {
    var all = Turns{};
    var maps = mapsOf(0, 0);
    _ = draw(&all, &maps, null);
    // Forty texels on, and everything drawn anew: texels 2048 to 2088 go round.
    for (&maps) |*map| {
        map.window.x0 += 40;
        map.window.x1 += 40;
    }
    const parts = draw(&all, &maps, null);
    try expect(makesFirstTwo(&parts));
    try expect(tilesOf(&parts) < 2 * quarter);
}

test "what came into a window while no fog was drawn is made with the next" {
    var all = Turns{};
    var maps = mapsOf(0, 0);
    _ = draw(&all, &maps, null);
    for (&maps) |*map| {
        map.window.x0 += 40;
        map.window.x1 += 40;
    }
    for (&maps, 0..) |*map, layer| all.drew(layer, map, side, along[layer], &.none);
    try expect(makesFirstTwo(&draw(&all, &maps, null)));
}

test "the tiles that a drawn part of the map lies in, also where the map goes round" {
    // Texels 60 to 70 lie in the first two tiles of 64, -1 in the one before them.
    try expectEqual(Rect{ .x0 = 0, .y0 = -1, .x1 = 2, .y1 = 1 }, turns.touched(.{ .x0 = 60, .y0 = -1, .x1 = 70, .y1 = 64 }, 64, 16));
    // Round the whole map: every tile once.
    try expectEqual(Rect{ .x0 = 0, .y0 = 3, .x1 = 16, .y1 = 4 }, turns.touched(.{ .x0 = -10, .y0 = 200, .x1 = 1030, .y1 = 210 }, 64, 16));
}
