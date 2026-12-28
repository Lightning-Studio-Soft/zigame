//! **Only the tiles that the fog in view can ask are made** (`air_asked.zig`), and none of those is ever missing or
//! older than it may be: held against a book of what every tile holds, through a camera that turns, walks and jumps
//! under a sun that rests or turns.
const std = @import("std");
const math = @import("../math/vec.zig");
const numbers = @import("../environment/air.zig");
const shadow_keep = @import("shadow_keep.zig");
const turns = @import("air_block_turns.zig");
const helpers = @import("air_block_turns_tests.zig");
const asked = @import("air_asked.zig");

const Rect = shadow_keep.Rect;
const side = helpers.side;
const along = helpers.along;
/// The two maps end here, in metres ahead of the camera.
const splits = splits: {
    var out: [turns.most_layers]f32 = @splat(0);
    out[0] = 3.5;
    out[1] = 14;
    break :splits out;
};

/// A camera at `x`, turned by `degrees` and looking a little down.
fn viewFrom(x: f32, degrees: f32) asked.View {
    const angle = math.toRadians(degrees);
    const eye = [3]f32{ x, 1.5, 0 };
    const ahead = math.normalize3(math.vec3(@sin(angle), -0.15, -@cos(angle)));
    const forward: [4]f32 = ahead;
    const seen = math.mul(math.lookAtRh(math.vec3(eye[0], eye[1], eye[2]), math.vec3(eye[0], eye[1], eye[2]) + ahead, math.vec3_up), math.perspectiveFovRh(math.toRadians(65), 16.0 / 9.0, 0.1, 200));
    return .{ .rays = .of(seen, eye, forward[0..3].*), .reach = 40, .splits = splits };
}

/// What each tile of a layer holds: the frame it was made in, and since when it is of the place it is of now, or
/// something moves there.
const Book = struct {
    made: [64][64]i32 = @splat(@splat(-1000)),
    place: [64][64][2]i32 = @splat(@splat(.{ 0, 0 })),
    since: [64][64]i32 = @splat(@splat(0)),

    fn see(self: *Book, frame: i32, laid: *const turns.Laid, tiles: u32, moving: []const Rect) void {
        const wide: i32 = @intCast(side / tiles);
        const window = laid.window();
        for (0..tiles) |y| for (0..tiles) |x| {
            const at = turns.placed(.{ @intCast(x), @intCast(y) }, wide, window, side);
            const place = [2]i32{ @divFloor(at.x0, wide), @divFloor(at.y0, wide) };
            if (!std.meta.eql(place, self.place[y][x])) self.since[y][x] = frame;
            self.place[y][x] = place;
            for (moving) |rect| {
                const there = Rect{ .x0 = rect.x0 + laid.shift[0], .y0 = rect.y0 + laid.shift[1], .x1 = rect.x1 + laid.shift[0], .y1 = rect.y1 + laid.shift[1] };
                if (!there.within(at).isEmpty()) self.since[y][x] = frame;
            }
        };
    }
};

/// How long a tile that only the sun changed may wait.
const longest = turns.bands - 1;

const Motion = struct { name: []const u8, step: f32 = 0, turn: f32 = 0, sun: f32 = 0, jumps: bool = false, somebody: bool = false };

test "a tile that the fog in view asks is there in the same frame, however the camera moves" {
    var random = std.Random.DefaultPrng.init(7);
    for ([_]Motion{
        .{ .name = "turns", .turn = 3 },
        .{ .name = "turns under a sun that turns", .turn = 3, .sun = 0.05 },
        .{ .name = "walks and turns under a sun that turns", .step = 0.06, .turn = -1, .sun = 0.05, .somebody = true },
        .{ .name = "rests under a sun that turns", .sun = 0.05, .somebody = true },
        .{ .name = "jumps", .jumps = true, .sun = 0.05 },
    }) |motion| {
        var all = turns.Turns{};
        var books: [2]Book = .{ .{}, .{} };
        var made_tiles: u64 = 0;
        var whole = turns.Turns{};
        var whole_tiles: u64 = 0;
        for (0..80) |index| {
            const frame: i32 = @intCast(index);
            const steps: f32 = @floatFromInt(index);
            const x = steps * motion.step;
            const view = viewFrom(x, steps * motion.turn + if (motion.jumps) @as(f32, @floatFromInt(index / 10)) * 100 else 0);
            const maps = helpers.mapsOf(steps * motion.sun, x);
            const at: i32 = 900 + 3 * frame;
            const walker = Rect{ .x0 = at, .y0 = 700, .x1 = at + 60, .y1 = 760 };
            const moving: helpers.Places = if (motion.somebody) .{ &.{walker}, &.{} } else helpers.nowhere;
            const changed: ?*const helpers.Places = if (motion.sun == 0 and motion.step == 0 and index > 0) &helpers.nowhere else null;
            for ([_]*turns.Turns{ &all, &whole }) |each| {
                for (&maps, moving, 0..) |*map, places, layer| each.drew(layer, map, side, along[layer], if (changed) |both| both[layer] else null, places);
            }
            const now = all.take(2, side, &along, index == 0, &view);
            made_tiles += helpers.tilesOf(&now);
            whole_tiles += helpers.tilesOf(&whole.take(2, side, &along, index == 0, null));
            for (&books, now.tiles[0..2], all.layers[0..2], along[0..2], moving, 0..) |*book, *tiles, *layer, wide, places, number| {
                book.see(frame, &layer.now.?, wide, places);
                for (0..wide) |y| for (0..wide) |column| {
                    if (tiles.has(column, y)) book.made[y][column] = frame;
                };
                for (now.moved[0..now.moved_count]) |*moved| if (moved.layer == number) {
                    book.made[moved.y][moved.x] = frame;
                };
            }
            // Cells anywhere in view: the four widest blocks around each.
            for (0..4000) |_| {
                const depth = 14 * random.random().float(f32) * random.random().float(f32);
                const layer: usize = if (depth <= splits[0]) 0 else 1;
                const own = &all.layers[layer].now.?;
                const place = own.map.placeOf(view.point(2 * random.random().float(f32) - 1, 2 * random.random().float(f32) - 1, depth), side);
                const tiles = along[layer];
                const wide: f32 = @floatFromInt(side / tiles);
                // Outside its window a cell asks the map, and the blocks beyond its edge are of no place.
                const edge = wide / 2;
                const window = own.map.window;
                if (place[0] < @as(f32, @floatFromInt(window.x0)) + edge or place[1] < @as(f32, @floatFromInt(window.y0)) + edge or place[0] >= @as(f32, @floatFromInt(window.x1)) - edge or place[1] >= @as(f32, @floatFromInt(window.y1)) - edge) continue;
                for ([_][2]f32{ .{ -0.5, -0.5 }, .{ 0.5, -0.5 }, .{ -0.5, 0.5 }, .{ 0.5, 0.5 } }) |aside| {
                    var tile: [2]usize = undefined;
                    for (&tile, place[0..2], own.shift, aside) |*to, texels, shift, part| to.* = @intCast(@mod(@as(i32, @intFromFloat(@floor((texels + @as(f32, @floatFromInt(shift))) / wide + part))), @as(i32, @intCast(tiles))));
                    const book = &books[layer];
                    const made = book.made[tile[1]][tile[0]];
                    if (made < book.since[tile[1]][tile[0]] or (motion.sun != 0 and made < frame - longest)) {
                        std.debug.print("{s}, frame {d}: tile {d}, {d} of layer {d} is asked, made in {d}, of its place since {d}\n", .{ motion.name, frame, tile[0], tile[1], layer, made, book.since[tile[1]][tile[0]] });
                        return error.TestUnexpectedResult;
                    }
                }
            }
        }
        std.debug.print("a camera {s}: {d} tiles of {d}\n", .{ motion.name, made_tiles, whole_tiles });
        // The first frame of each makes many either way.
        if (motion.sun != 0 and !motion.jumps and motion.turn == 0) try std.testing.expect(made_tiles * 2 < whole_tiles);
    }
}

test "a view that shows nothing or has no end asks for all tiles" {
    const maps = helpers.mapsOf(0, 0);
    const laid = turns.Laid{ .map = maps[0] };
    var view = viewFrom(0, 0);
    try std.testing.expect(view.tilesOf(0, &laid, side, 64).count() < 64 * 64);
    view.rays.across[0] = std.math.inf(f32);
    try std.testing.expectEqual(64 * 64, view.tilesOf(0, &laid, side, 64).count());
    // Behind the last map and past the reach of the cells nobody asks.
    view = viewFrom(0, 0);
    view.reach = 3;
    try std.testing.expectEqual(0, view.tilesOf(1, &.{ .map = maps[1] }, side, 32).count());
}
