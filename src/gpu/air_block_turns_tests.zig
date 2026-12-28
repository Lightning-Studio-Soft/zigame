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
const Turns = turns.Turns;

pub const side = 2048;
pub const along = along: {
    var out: [turns.most_layers]u32 = @splat(32);
    out[0] = 64;
    break :along out;
};
const quarter = (64 * 64 + 32 * 32) / turns.bands;

/// A sun that has turned by `degrees`, over a camera at `x`; both layers of a map.
pub fn mapsOf(degrees: f32, x: f32) [2]turns.Map {
    return mapsAround(degrees, x, .{ 5, 20 });
}

/// The same with layers that reach as far as `radii`.
fn mapsAround(degrees: f32, x: f32, radii: [2]f32) [2]turns.Map {
    var out: [2]turns.Map = undefined;
    const angle = math.toRadians(degrees);
    const direction = math.vec3(@sin(angle), -@cos(angle), 0);
    for (&out, radii) |*map, radius| {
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

/// What of both layers' maps changed, or where something moves: rectangles in texels.
pub const Places = [2][]const Rect;
pub const nowhere: Places = .{ &.{}, &.{} };

fn draw(all: *Turns, maps: *const [2]turns.Map, changed: ?*const Places) turns.Frame {
    return drawMoving(all, maps, changed, &nowhere);
}

fn drawMoving(all: *Turns, maps: *const [2]turns.Map, changed: ?*const Places, moving: *const Places) turns.Frame {
    for (maps, moving, 0..) |*map, places, layer| all.drew(layer, map, side, along[layer], if (changed) |both| both[layer] else null, places);
    return all.take(2, side, &along, false, null);
}

/// How many tiles it makes. None of them twice: the card makes all at the same time.
pub fn tilesOf(frame: *const turns.Frame) u64 {
    var seen = frame.tiles;
    for (frame.moved[0..frame.moved_count]) |*moved| {
        if (seen[moved.layer].has(moved.x, moved.y)) std.debug.panic("tile {d}, {d} of layer {d} is made twice", .{ moved.x, moved.y, moved.layer });
        seen[moved.layer].add(.{ .x0 = moved.x, .y0 = moved.y, .x1 = moved.x + 1, .y1 = moved.y + 1 }, @intCast(along[moved.layer]));
    }
    var out: u64 = 0;
    for (&seen, along) |*tiles, wide| {
        for (tiles.rows, 0..) |row, y| if (row != 0 and (y >= wide or row >> @intCast(wide - 1) >> 1 != 0)) std.debug.panic("a tile beside a layer of {d}", .{wide});
        out += tiles.count();
    }
    std.debug.assert(out == frame.count());
    return out;
}

test "the first frame makes all blocks, and a frame that draws little makes that at once" {
    var all = Turns{};
    const maps = mapsOf(0, 0);
    try expectEqual(@as(u64, 4 * quarter), tilesOf(&draw(&all, &maps, null)));
    // Texels 100 to 300 of the first layer lie in 9 tiles of 32 texels along, and down.
    const little = Places{ &.{.{ .x0 = 100, .y0 = 100, .x1 = 300, .y1 = 300 }}, &.{} };
    try expectEqual(@as(u64, 49), tilesOf(&draw(&all, &maps, &little)));
    try expectEqual(@as(u64, 0), tilesOf(&draw(&all, &maps, &nowhere)));
    try expect(!all.waiting());
}

test "under a sun that turns each frame makes a quarter, and no block is older than three frames" {
    var all = Turns{};
    _ = draw(&all, &mapsOf(0, 0), null);
    var made_in: [2][turns.bands]u32 = @splat(@splat(0));
    for (1..40) |frame| {
        const made = draw(&all, &mapsOf(@as(f32, @floatFromInt(frame)) * 0.05, 0), null);
        try expectEqual(@as(u64, quarter), tilesOf(&made));
        for (&made_in, made.tiles[0..2], along[0..2]) |*layer, *tiles, wide| for (tiles.rows[0..wide], 0..) |row, y| {
            if (row != 0) layer[y * turns.bands / wide] = @intCast(frame);
        };
        if (frame >= 4) for (&made_in) |*layer| for (layer) |last| try expect(frame - last <= 3);
    }
    // The sun stands still: the quarters that wait are made, and then nothing is.
    const maps = mapsOf(1.95, 0);
    var frames: u32 = 0;
    while (all.waiting()) : (frames += 1) _ = draw(&all, &maps, &nowhere);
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
            // The tiles are made where the sheet is asked for them.
            for (sheet.shift[layer][0..2], parts.shift[layer]) |there, texels| try expectEqual(there, @as(f32, @floatFromInt(@mod(texels, side))) / side);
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

test "two views in turn, whose maps are not alike, do not push each other's blocks along" {
    var all = Turns{};
    const views = [_][2]turns.Map{ mapsOf(20, 0), mapsAround(20, 3.3, .{ 4, 14 }) };
    var first: [2]turns.Sheet = undefined;
    for (0..12) |frame| for (&views, &first) |*maps, *before| {
        // Nothing of the other view's serves.
        try expectEqual(@as(u64, 4 * quarter), tilesOf(&draw(&all, maps, null)));
        const sheet = all.sheet(2, side);
        if (frame == 0) before.* = sheet;
        try expectEqual(before.shift, sheet.shift);
    };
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

/// How far beside the place where it is asked, in texels, what a frame makes of the first layer has `at`, and
/// how much deeper; null when it makes nothing there.
fn offIn(all: *const Turns, map: *const turns.Map, frame: *const turns.Frame, at: [3]f32) ?[3]f32 {
    const sheet = all.sheet(2, side);
    const here = placeIn(map, at);
    const band: usize = @intFromFloat(@mod(here[1] + sheet.shift[0][1], 1) * turns.bands);
    var asked = here;
    for (&asked, sheet.turned[0][band]) |*part, row| {
        for (row, [4]f32{ here[0] - 0.5, here[1] - 0.5, here[2], 1 }) |factor, along_it| part.* += factor * along_it;
    }
    for (asked[0..2], sheet.shift[0][0..2]) |*part, shift| part.* += shift;
    var tile: [2]u8 = undefined;
    for (&tile, asked[0..2]) |*to, place| to.* = @intFromFloat(@floor(@mod(place, 1) * 64));
    const shift: [2]i32, const deeper: f32 = if (frame.tiles[0].has(tile[0], tile[1])) .{ frame.shift[0], 0 } else for (frame.moved[0..frame.moved_count]) |*moved| {
        if (moved.layer == 0 and moved.x == tile[0] and moved.y == tile[1]) break .{ moved.shift, moved.deeper };
    } else return null;
    var off: [3]f32 = undefined;
    for (off[0..2], asked[0..2], here[0..2], shift) |*to, place, own, texels_on| {
        const texels = (place - own) * side - @as(f32, @floatFromInt(texels_on));
        to.* = texels - side * @round(texels / side);
    }
    off[2] = asked[2] - here[2] - deeper;
    return off;
}

test "under a sun that turns what moves is made at once, where it is and where it was, and lies where it is asked" {
    var all = Turns{};
    _ = draw(&all, &mapsOf(0, 0), null);
    var was: ?[3]f32 = null;
    for (1..40) |frame| {
        const maps = mapsOf(@as(f32, @floatFromInt(frame)) * 0.05, 0);
        const at = [3]f32{ -2 + @as(f32, @floatFromInt(frame)) * 0.1, 1, -1 };
        var places: [2][1]Rect = undefined;
        for (&maps, &places) |*map, *rect| {
            const place = placeIn(map, at);
            const x: i32 = @intFromFloat(place[0] * side);
            const y: i32 = @intFromFloat(place[1] * side);
            // It is thin and runs: where it was is outside of what is made around it now.
            rect.* = .{.{ .x0 = x - 5, .y0 = y - 5, .x1 = x + 5, .y1 = y + 5 }};
        }
        const parts = drawMoving(&all, &maps, null, &.{ &places[0], &places[1] });
        // Two tiles by two, or three by three with what is around it, now and before, in both layers.
        try expect(tilesOf(&parts) >= quarter and tilesOf(&parts) <= quarter + 2 * 2 * 9);
        for ([_]?[3]f32{ at, was }) |place| if (place) |point| {
            const off = offIn(&all, &maps[0], &parts, point) orelse return error.TestUnexpectedResult;
            // Half a texel, what the place is off for its depth, and a millimetre deeper.
            try expect(@abs(off[0]) < 1.6 and @abs(off[1]) < 1.6 and @abs(off[2]) < 1e-5);
        };
        was = at;
    }
}

/// A sun `around` the sky and `high` over the ground, in degrees; both layers of a map.
fn mapsUnder(around: f32, high: f32) [2]turns.Map {
    var out: [2]turns.Map = undefined;
    const turned = math.toRadians(around);
    const up = math.toRadians(high);
    const direction = math.vec3(@sin(turned) * @cos(up), -@sin(up), -@cos(turned) * @cos(up));
    for (&out, [2]f32{ 5, 20 }) |*map, radius| {
        const eye = math.vec4(0, 0, 0, 1) - direction * math.splat(50);
        map.* = .{
            .view_proj = zm.mul(zm.lookToRh(eye, direction, math.vec3(0, 1, 0)), zm.orthographicRh(2 * radius, 2 * radius, 0, 100)),
            .window = .square(side),
            .center = math.vec3(0, 0, 0),
            .texel = 2 * radius / side,
            .depth = 100,
        };
    }
    return out;
}

test "a wide thing that moves lies as near to where it is asked as a narrow one, however fast the sun turns" {
    for ([_][2]f32{ .{ 0.05, 0 }, .{ 0.15, 0.05 }, .{ 0.4, 0 } }) |rate| {
        const narrow = try farthestOff(rate, 40);
        // Half a texel, for tiles lie whole texels on, and what the map is turned by then across a quarter's height.
        try expect(narrow < 0.6 + 4 * (rate[0] + rate[1]));
        for ([_]i32{ 500, 1000, 1400, 1900 }) |wide| try expect(try farthestOff(rate, wide) < narrow + 0.5);
    }
}

test "a wide thing that moves has no seam, and where there is no room for all of it in a quarter none is made" {
    for ([_][2]f32{ .{ 0.05, 0 }, .{ 0.15, 0.05 }, .{ 0.4, 0 } }) |rate| {
        var all = Turns{};
        _ = draw(&all, &mapsUnder(100, 35), null);
        var none: usize = 0;
        for (1..40) |frame| {
            const time: f32 = @floatFromInt(frame);
            const maps = mapsUnder(100 + rate[0] * time, 35 + rate[1] * time);
            // Of the three quarters that wait there is room for one: it takes sixty by sixteen tiles.
            const made = drawMoving(&all, &maps, null, &.{ &.{.{ .x0 = 60, .y0 = 20, .x1 = 1960, .y1 = 2030 }}, &.{} });
            _ = tilesOf(&made);
            if (made.moved_count == 0) continue;
            var rows: [64][64]?[2]i32 = @splat(@splat(null));
            for (made.moved[0..made.moved_count]) |*moved| rows[moved.y][moved.x] = moved.shift;
            for (0..turns.bands) |band| {
                var count: usize = 0;
                for (rows[band * 16 ..][0..16]) |*row| for (row, 0..) |shift, x| if (shift) |here| {
                    count += 1;
                    // Two beside one another differ by a texel at most, by four where the sun flies.
                    const there = row[(x + 1) % 64] orelse continue;
                    for (here, there) |one, other| try expect(@as(f32, @floatFromInt(@abs(one - other))) <= 1 + 9 * (rate[0] + rate[1]));
                };
                none += @intFromBool(count == 0);
                try expect(count == 0 or count >= 14 * 59);
            }
        }
        try expect(none > 20);
    }
}

/// Of all tiles made for a thing `wide` texels across, the farthest from where its middle is asked, in texels.
fn farthestOff(rate: [2]f32, wide: i32) !f32 {
    var worst: f32 = 0;
    var seen: usize = 0;
    var all = Turns{};
    _ = draw(&all, &mapsUnder(100, 35), null);
    for (1..40) |frame| {
        const time: f32 = @floatFromInt(frame);
        const maps = mapsUnder(100 + rate[0] * time, 35 + rate[1] * time);
        const from = 60 + @as(i32, @intCast(frame % 4));
        const made = drawMoving(&all, &maps, null, &.{ &.{.{ .x0 = from, .y0 = 300, .x1 = from + wide, .y1 = 1700 }}, &.{} });
        _ = tilesOf(&made);
        const sheet = all.sheet(2, side);
        for (made.moved[0..made.moved_count]) |*moved| {
            // The place in the window that the tile's middle holds.
            var place = [4]f32{ 0, 0, 0.5, 1 };
            for (place[0..2], [2]i32{ moved.x, moved.y }, made.shift[0]) |*to, tile, shift| to.* = @as(f32, @floatFromInt(@mod(tile * 32 + 16 - shift, side))) / side - 0.5;
            for (sheet.turned[0][moved.y / 16][0..2], moved.shift, made.shift[0]) |row, there, here| {
                var asked: f32 = 0;
                for (row, place) |factor, along_it| asked += factor * along_it;
                worst = @max(worst, @abs(@as(f32, @floatFromInt(there - here)) - asked * side));
            }
        }
        seen += made.moved_count;
    }
    try expect(seen > 0);
    return worst;
}

test "a window that jumps far, again and again, is owed no more than the sheet holds" {
    var all = Turns{};
    var maps = mapsOf(0, 0);
    _ = draw(&all, &maps, null);
    for (1..60) |jump| {
        // To and fro over one map that goes round, farther each time: two players of one screen, or a door that
        // leads elsewhere. The window is not quite as wide as the sheet, and meets a quarter twice.
        const far = @as(i32, @intCast(jump)) * if (jump % 2 == 0) @as(i32, 5000) else -5000;
        const down = @divTrunc(far, 3);
        for (&maps) |*map| map.window = .{ .x0 = far, .y0 = down, .x1 = far + 1900, .y1 = down + 1900 };
        const parts = draw(&all, &maps, null);
        try expect(tilesOf(&parts) <= 6 * quarter);
    }
}

test "what moved far away while no fog was drawn is not made when it is" {
    var all = Turns{};
    _ = draw(&all, &mapsOf(0, 0), null);
    // A hundred metres down the map and then as far across it, with somebody at the camera's side.
    for (1..2000) |frame| {
        const gone = @as(f32, @floatFromInt(frame)) * 0.1;
        var maps = mapsOf(0, @max(gone - 100, 0));
        for (&maps, 0..) |*map, layer| {
            map.view_proj = zm.mul(zm.translation(0, 0, -@min(gone, 100)), map.view_proj);
            map.center[2] = @min(gone, 100);
            all.drew(layer, map, side, along[layer], null, &.{.{ .x0 = 1000, .y0 = 1000, .x1 = 1040, .y1 = 1040 }});
        }
    }
    const parts = all.take(2, side, &along, false, null);
    try expect(tilesOf(&parts) <= 4 * quarter);
}

test "where much moves, no more than a turn's worth is made besides the turn" {
    var all = Turns{};
    const everywhere = Places{ &.{.square(side)}, &.{.square(side)} };
    _ = drawMoving(&all, &mapsOf(0, 0), null, &everywhere);
    for (1..12) |frame| {
        const parts = drawMoving(&all, &mapsOf(@as(f32, @floatFromInt(frame)) * 0.05, 0), null, &everywhere);
        try expect(tilesOf(&parts) <= 2 * quarter);
    }
}

/// Forty that walk, each their own way, `apart` texels from one another, from `first` on in both layers.
fn walkersIn(first: i32, apart: i32, frame: usize) [40]Rect {
    var out: [40]Rect = undefined;
    for (&out, 0..) |*rect, index| {
        const number: i32 = @intCast(index);
        const way = @mod(@as(i32, @intCast(frame)) * (@mod(number, 5) - 2) + number * 7, 60);
        const x = first + @mod(number, 8) * apart + way;
        const y = first + @divFloor(number, 8) * apart + way;
        rect.* = .{ .x0 = x, .y0 = y, .x1 = x + 30, .y1 = y + 30 };
    }
    return out;
}

/// The frame in which each tile of the first layer was made last.
const Ages = struct {
    made: [64][64]usize = @splat(@splat(0)),

    fn see(self: *Ages, parts: *const turns.Frame, frame: usize) void {
        for (&self.made, 0..) |*row, y| for (row, 0..) |*last, x| if (parts.tiles[0].has(x, y)) {
            last.* = frame;
        };
        for (parts.moved[0..parts.moved_count]) |*moved| if (moved.layer == 0) {
            self.made[moved.y][moved.x] = frame;
        };
    }

    /// How old the oldest tile is that a texel of `places` lies in. A quarter that waits has them some texels
    /// from there, so those are left out that lie so near a tile's edge.
    fn oldest(self: *const Ages, all: *const Turns, map: *const turns.Map, shift: [2]i32, places: []const Rect, frame: usize) usize {
        const sheet = all.sheet(1, side);
        const deep = placeIn(map, .{ 0, 0, 0 })[2];
        var most: usize = 0;
        for (places) |place| {
            var y = place.y0;
            while (y < place.y1) : (y += 8) {
                var x = place.x0;
                while (x < place.x1) : (x += 8) {
                    const lies = [2]f32{ @floatFromInt(@mod(x + shift[0], side)), @floatFromInt(@mod(y + shift[1], side)) };
                    const band: usize = @intFromFloat(lies[1] / (side / turns.bands));
                    var tile: [2]usize = undefined;
                    const near = for (&tile, lies, sheet.turned[0][band][0..2]) |*to, own, row| {
                        var on = own;
                        for (row, [4]f32{ @as(f32, @floatFromInt(x)) / side - 0.5, @as(f32, @floatFromInt(y)) / side - 0.5, deep, 1 }) |factor, part| on += factor * part * side;
                        const within = @mod(on, 32);
                        if (within < 3 or within > 29) break true;
                        to.* = @intFromFloat(@mod(on, side) / 32);
                    } else false;
                    if (!near) most = @max(most, frame - self.made[tile[1]][tile[0]]);
                }
            }
        }
        return most;
    }
};

test "under a sun that turns what lies between people who walk is no older than they are" {
    var all = Turns{};
    var ages = Ages{};
    _ = draw(&all, &mapsOf(0, 0), null);
    var before = shadow_keep.Region.none;
    var shift = [2]i32{ 0, 0 };
    for (1..40) |frame| {
        const maps = mapsOf(@as(f32, @floatFromInt(frame)) * 0.05, 0);
        const walkers = walkersIn(500, 120, frame);
        const parts = drawMoving(&all, &maps, null, &.{ &walkers, &.{} });
        try expect(tilesOf(&parts) <= 2 * quarter);
        ages.see(&parts, frame);
        // All of the ground they walk on, from the first to the last of them.
        var ground = walkers[0];
        for (&walkers) |*rect| ground = ground.both(rect.*);
        var few = shadow_keep.Region.none;
        for (&walkers) |rect| few.add(rect);
        try expect(few.area() > ground.area() * 2 / 3);
        try expectEqual(@as(usize, 0), ages.oldest(&all, &maps[0], parts.shift[0], few.slice(), frame));
        // Nor is what lay between them a frame ago, which another map had elsewhere.
        const across = parts.shift[0][0] - shift[0];
        const down = parts.shift[0][1] - shift[1];
        for (before.rects[0..before.count]) |*rect| rect.* = .{ .x0 = rect.x0 - across, .y0 = rect.y0 - down, .x1 = rect.x1 - across, .y1 = rect.y1 - down };
        try expectEqual(@as(usize, 0), ages.oldest(&all, &maps[0], parts.shift[0], before.slice(), frame));
        before = few;
        shift = parts.shift[0];
    }
    // The sun stands still, and nothing waits any more: just where they are and were.
    const maps = mapsOf(1.95, 0);
    for (40..44) |frame| _ = drawMoving(&all, &maps, &nowhere, &.{ &walkersIn(500, 120, frame), &.{} });
    const parts = drawMoving(&all, &maps, &nowhere, &.{ &walkersIn(500, 120, 44), &.{} });
    var right = tilesUnder(&walkersIn(500, 120, 44), &maps[0], parts.shift[0], 64);
    for (&right.rows, tilesUnder(&walkersIn(500, 120, 43), &maps[0], parts.shift[0], 64).rows) |*row, more| row.* |= more;
    try expectEqual(right.rows, parts.tiles[0].rows);
    try expectEqual(right.count(), tilesOf(&parts));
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

/// Whether it makes the first two tiles of every row of the first layer.
fn makesFirstTwo(frame: *const turns.Frame) bool {
    for (0..64) |row| if (!frame.tiles[0].has(0, row) or !frame.tiles[0].has(1, row)) return false;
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
    for (&maps, 0..) |*map, layer| all.drew(layer, map, side, along[layer], &.{}, &.{});
    try expect(makesFirstTwo(&draw(&all, &maps, null)));
}

test "the tiles that a drawn part of the map lies in, also where the map goes round" {
    // Texels 60 to 70 lie in the first two tiles of 64, -1 in the one before them.
    try expectEqual(Rect{ .x0 = 0, .y0 = -1, .x1 = 2, .y1 = 1 }, turns.touched(.{ .x0 = 60, .y0 = -1, .x1 = 70, .y1 = 64 }, 64, 16));
    // Round the whole map: every tile once.
    try expectEqual(Rect{ .x0 = 0, .y0 = 3, .x1 = 16, .y1 = 4 }, turns.touched(.{ .x0 = -10, .y0 = 200, .x1 = 1030, .y1 = 210 }, 64, 16));
}

/// The tiles in which any texel of `rects` lies that is in the window, one by one.
fn tilesUnder(rects: []const Rect, map: *const turns.Map, shift: [2]i32, wide: i32) turns.Tiles {
    var out = turns.Tiles.none;
    for (rects) |rect| {
        const held = rect.within(map.window);
        var y = held.y0;
        while (y < held.y1) : (y += 1) {
            var x = held.x0;
            while (x < held.x1) : (x += 1) {
                const at = [2]i32{ @divFloor(@mod(x + shift[0], side), @divExact(side, wide)), @divFloor(@mod(y + shift[1], side), @divExact(side, wide)) };
                out.add(.{ .x0 = at[0], .y0 = at[1], .x1 = at[0] + 1, .y1 = at[1] + 1 }, wide);
            }
        }
    }
    return out;
}

test "under a sun at rest just the tiles are made in which something moves or moved, also over the map's edge" {
    var random = std.Random.DefaultPrng.init(7);
    const dice = random.random();
    var all = Turns{};
    var maps = mapsOf(0, 0);
    _ = draw(&all, &maps, null);
    var was: [2][24]Rect = @splat(@splat(.{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 }));
    for (0..60) |frame| {
        // The camera goes along the map, which goes round, and what moves reaches over the window's edge or is gone.
        const before = maps;
        for (&maps) |*map| {
            map.window.x0 += if (frame % 3 == 0) 37 else 0;
            map.window.x1 = map.window.x0 + side;
        }
        var now: [2][24]Rect = undefined;
        for (&now, &maps) |*layer, *map| for (layer) |*rect| {
            const x = map.window.x0 + dice.intRangeAtMost(i32, -80, side + 40);
            const y = map.window.y0 + dice.intRangeAtMost(i32, -80, side + 40);
            rect.* = (Rect{ .x0 = x, .y0 = y, .x1 = x + dice.intRangeAtMost(i32, 1, 60), .y1 = y + dice.intRangeAtMost(i32, 1, 60) }).within(map.window);
        };
        const made = drawMoving(&all, &maps, &nowhere, &.{ &now[0], &now[1] });
        _ = tilesOf(&made);
        for (&maps, &before, 0..) |*map, *old, layer| {
            const wide: i32 = @intCast(along[layer]);
            var right = tilesUnder(&now[layer], map, made.shift[layer], wide);
            // Where it was, also where that has left the window by now.
            const left = tilesUnder(&was[layer], old, made.shift[layer], wide);
            const came = tilesUnder(&.{.{ .x0 = old.window.x1, .y0 = 0, .x1 = map.window.x1, .y1 = side }}, map, made.shift[layer], wide);
            for (&right.rows, left.rows, came.rows) |*row, more, new| row.* |= more | new;
            try expectEqual(right.rows, made.tiles[layer].rows);
        }
        was = now;
    }
}

test "more than a quarter that moves under a sun at rest is made in the same frame, and each tile once" {
    var all = Turns{};
    const maps = mapsOf(0, 0);
    _ = draw(&all, &maps, null);
    // Two hundred things two tiles wide and high, as many in each quarter, that go round a square of four.
    const size = side / 64;
    var places: [4][200]Rect = undefined;
    for (&places, [_][2]i32{ .{ 0, 0 }, .{ 2, 0 }, .{ 2, 2 }, .{ 0, 2 } }) |*frame, corner| for (frame, 0..) |*rect, index| {
        const in_quarter = @divFloor(index, 4);
        const x: i32 = @intCast((in_quarter % 16) * 4);
        const y: i32 = @intCast((index % 4) * 16 + (in_quarter / 16) * 4);
        rect.* = .{ .x0 = (x + corner[0]) * size + 1, .y0 = (y + corner[1]) * size + 1, .x1 = (x + corner[0] + 2) * size - 1, .y1 = (y + corner[1] + 2) * size - 1 };
    };
    // And in the other layer eight in a row, a tile between each two: that stays as it is.
    var row_of: [8]Rect = undefined;
    for (&row_of, 0..) |*rect, index| rect.* = .{ .x0 = @intCast(index * 128 + 20), .y0 = 340, .x1 = @intCast(index * 128 + 40), .y1 = 360 };
    _ = drawMoving(&all, &maps, &nowhere, &.{ &places[0], &row_of });
    for (1..20) |frame| {
        const made = drawMoving(&all, &maps, &nowhere, &.{ &places[frame % 4], &row_of });
        var right = tilesUnder(&places[frame % 4], &maps[0], .{ 0, 0 }, 64);
        for (&right.rows, tilesUnder(&places[(frame - 1) % 4], &maps[0], .{ 0, 0 }, 64).rows) |*row, more| row.* |= more;
        try expectEqual(@as(u64, 1600), right.count());
        try expectEqual(@as(u64, 1600 + 8), tilesOf(&made));
        try expectEqual(right.rows, made.tiles[0].rows);
        try expectEqual(tilesUnder(&row_of, &maps[1], .{ 0, 0 }, 32).rows, made.tiles[1].rows);
    }
    // They stand still: where they were a frame ago is made once more, and then nothing is.
    try expectEqual(@as(u64, 800 + 8), tilesOf(&draw(&all, &maps, &nowhere)));
    try expectEqual(@as(u64, 0), tilesOf(&draw(&all, &maps, &nowhere)));
}

test "more than there is room for: then the frame makes all that is due, and nothing is left out" {
    for ([_]f32{ 0, 0.05 }) |degrees| {
        var all = Turns{};
        _ = draw(&all, &mapsOf(0, 0), null);
        var many: [turns.most_stirred + 100]Rect = undefined;
        for (&many, 0..) |*rect, index| {
            const at: i32 = @intCast(index);
            rect.* = .{ .x0 = @mod(at, 32) * 64, .y0 = @divFloor(at, 32) * 64, .x1 = @mod(at, 32) * 64 + 8, .y1 = @divFloor(at, 32) * 64 + 8 };
        }
        for (1..6) |frame| {
            const maps = mapsOf(degrees * @as(f32, @floatFromInt(frame)), 0);
            const made = drawMoving(&all, &maps, if (degrees == 0) &nowhere else null, &.{ &many, &many });
            for (maps[0..], 0..) |*map, layer| {
                const wide: i32 = @intCast(along[layer]);
                const right = tilesUnder(&many, map, made.shift[layer], wide);
                for (right.rows, made.tiles[layer].rows) |wanted, row| try expect(wanted & ~row == 0);
            }
            try expect(!all.waiting());
            if (degrees != 0) try expectEqual(@as(u64, 4 * quarter), tilesOf(&made));
        }
    }
}

test "what the window left behind is not made where the map goes round" {
    var all = Turns{};
    _ = draw(&all, &mapsOf(0, 0), null);
    var made_for: u32 = 0;
    var out_of_it: u32 = 0;
    for (1..16) |frame| {
        // The camera walks away from something that stands and moves its limbs, twenty texels a frame.
        const maps = mapsOf(@as(f32, @floatFromInt(frame)) * 0.05, @as(f32, @floatFromInt(frame)) * 0.1);
        const place = placeIn(&maps[0], .{ -4.2, 0, -1 });
        const x: i32 = @intFromFloat(@floor(place[0] * side));
        const y: i32 = @intFromFloat(@floor(place[1] * side));
        const rect = (Rect{ .x0 = x - 6, .y0 = y - 6, .x1 = x + 6, .y1 = y + 6 }).within(.square(side));
        const made = drawMoving(&all, &maps, null, &.{ &.{rect}, &.{} });
        _ = tilesOf(&made);
        // Of what reaches over the edge by now, no tile that lies outside, which the other end has; the edge itself
        // goes through one.
        for (made.moved[0..made.moved_count]) |*moved| {
            const middle = x + @mod(@as(i32, moved.x) * 32 + 16 - moved.shift[0] - x + side / 2, side) - side / 2;
            try expect(middle >= -16 and middle <= side + 16);
        }
        // With the rim around it, now and a frame ago.
        if (x < -12 or x > side + 12) {
            out_of_it += 1;
            try expectEqual(@as(usize, 0), made.moved_count);
        } else made_for += @intFromBool(made.moved_count > 0);
    }
    try expect(made_for >= 5 and out_of_it >= 4);
}
