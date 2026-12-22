//! The square a height map is left open in: around its box, on whole steps of
//! samples, and made of the same quads at every level it is drawn at.
const std = @import("std");
const opening_mod = @import("opening.zig");

const Opening = opening_mod.Opening;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "opening: the smallest square of whole steps around the box, on the map" {
    // 60 samples across around (200, 300): 170 to 230, 270 to 330.
    const found = Opening.over(1024, .{ 200, 300 }, .{ 60, 60 }).?;
    try expectEqual(Opening{ .column = 160, .row = 256, .quads = 80 }, found);
    // A long box: the short way it grows about the middle.
    const long = Opening.over(1024, .{ 200, 300 }, .{ 200, 20 }).?;
    try expectEqual(@as(u32, 208), long.quads);
    try expectEqual(@as(u32, 96), long.column);
    try expect(long.row <= 288 and long.row + long.quads >= 310);
    try expect(@abs(@as(f32, @floatFromInt(long.row + long.quads / 2)) - 300) <= 16);
    // A box on the steps, and a long one in the middle between two: rounding
    // moves neither.
    for ([_]f32{ -2e-3, 0, 2e-3 }) |off| {
        try expectEqual(Opening{ .column = 176, .row = 272, .quads = 64 }, Opening.over(1024, .{ 208 + off, 304 - off }, .{ 64, 64 }).?);
        try expectEqual(Opening{ .column = 176, .row = 256, .quads = 64 }, Opening.over(1024, .{ 208 + off, 296 + off }, .{ 64, 8 }).?);
    }
    // Over the map's corner it stays on the map.
    try expectEqual(Opening{ .column = 0, .row = 960, .quads = 64 }, Opening.over(1024, .{ 10, 1020 }, .{ 100, 20 }).?);
    // Wider than thirty-two steps: wider steps.
    const wide = Opening.over(4096, .{ 2000, 2000 }, .{ 900, 900 }).?;
    try expectEqual(@as(u32, 0), wide.column % 32);
    try expect(wide.quads >= 900 and wide.quads <= 1024 and wide.quads % 32 == 0);
    // The whole of a map, whatever its side.
    try expectEqual(Opening{ .column = 0, .row = 0, .quads = 288 }, Opening.over(299, .{ 150, 150 }, .{ 1000, 1000 }).?);

    try expect(Opening.over(1024, .{ -1, 300 }, .{ 60, 60 }) == null);
    try expect(Opening.over(1024, .{ 200, 1025 }, .{ 60, 60 }) == null);
    try expect(Opening.over(1024, .{ std.math.nan(f32), 300 }, .{ 60, 60 }) == null);
    try expect(Opening.over(15, .{ 7, 7 }, .{ 4, 4 }) == null);
}

test "opening: every level leaves out the same square while its quads are no wider than a step, and never more" {
    const opening = Opening.over(1024, .{ 200, 300 }, .{ 60, 60 }).?;
    for (0..8) |level_index| {
        const level: u5 = @intCast(level_index);
        const wide = @as(u32, 1) << level;
        const across = 1024 / wide;
        var area: u32 = 0;
        for (0..across) |row| for (0..across) |column| {
            if (!opening.takesQuad(level, @intCast(column), @intCast(row))) continue;
            area += wide * wide;
            // Its edges stay put while it slides into the next level's.
            const corner = [2]u32{ @as(u32, @intCast(column)) * wide, @as(u32, @intCast(row)) * wide };
            try expect(corner[0] >= opening.column and corner[0] + wide <= opening.column + opening.quads);
            try expect(corner[1] >= opening.row and corner[1] + wide <= opening.row + opening.quads);
        };
        if (2 * wide <= opening_mod.alignment) try expectEqual(opening.quads * opening.quads, area);
        try expect(area <= opening.quads * opening.quads);
    }
}

test "opening: a list of them is one number, and none at all is 0" {
    const one = Opening{ .column = 16, .row = 32, .quads = 64 };
    const other = Opening{ .column = 80, .row = 32, .quads = 64 };
    try expectEqual(@as(u64, 0), opening_mod.digestOf(&.{}));
    try expect(opening_mod.digestOf(&.{one}) != opening_mod.digestOf(&.{ one, other }));
    // Side by side is not over each other.
    try expect(!one.overlaps(other) and one.overlaps(one));
    try expect(one.holdsSample(17, 33) and !one.holdsSample(16, 40) and !one.holdsSample(80, 40));
}
