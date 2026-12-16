//! Wave-function collapse over a tile set as data (docs/PROCGEN.md →
//! "Structures by rule"): the reader's findings, the variants and their
//! adjacency, a solve whose every seam agrees, the same seed the same grid,
//! the border, and a contradiction REPORTED, never a hang.
const std = @import("std");
const wfc = @import("wfc.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const ruins =
    \\{"version": 1, "size": [7, 6], "tile_size": 3, "border": "open",
    \\ "placement": {"count": 5, "biomes": [0, 1], "slope_max": 0.3, "seed_offset": 11},
    \\ "tiles": [
    \\  {"name": "ground", "weight": 5, "sockets": ["open", "open", "open", "open"]},
    \\  {"name": "wall", "weight": 2, "rotations": true, "sockets": ["open", "wall", "open", "wall"],
    \\   "pieces": [{"mesh": "cube", "material": "#8a8174", "offset": [0, 1.2, 0], "scale": [3, 2.4, 0.6]}]},
    \\  {"name": "corner", "weight": 1, "rotations": true, "sockets": ["open", "wall", "wall", "open"],
    \\   "pieces": [{"mesh": "cylinder", "material": "#7a7266", "offset": [0, 1.5, 0], "scale": [0.9, 3, 0.9]}]},
    \\  {"name": "end", "weight": 1, "rotations": true, "sockets": ["open", "wall", "open", "open"],
    \\   "pieces": [{"mesh": "cube", "offset": [0.75, 0.8, 0], "scale": [1.5, 1.6, 0.6]}]}
    \\ ]}
;

fn parse(json: []const u8) !wfc.TileSet {
    return wfc.TileSet.parse(json, allocator);
}

test "a tile set reads into variants: every distinct turn of a turned tile, and one of a symmetric one" {
    const set = try parse(ruins);
    try expectEqual(@as(u8, 4), set.tile_count);
    // ground 1 + wall 2 (a straight wall has two distinct turns) + corner 4 + end 4.
    try expectEqual(@as(u8, 11), set.variant_count);
    try expectEqual(@as(u32, 7), set.width);
    try expectEqual(@as(u32, 6), set.height);
    try expectEqual(@as(f32, 3), set.tile_size);
    try expectEqual(@as(u32, 5), set.placement.count);
    try expectEqual(@as(u16, 0b11), set.placement.biomes);
    try expectEqual(@as(?u8, 0), set.border);
    // The wall's weight is shared by its two turns.
    try expectEqual(@as(u32, 1000), set.variants[1].weight);
    try expectEqualStrings("cube", set.tiles[1].pieces[0].meshName());
    try expectEqualStrings("#8a8174", set.tiles[1].pieces[0].materialName());
}

fn expectEqualStrings(expected: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualStrings(expected, actual);
}

/// Every pair of neighbours agrees on the socket between them.
fn expectSeamless(set: *const wfc.TileSet, layout: *const wfc.Layout) !void {
    for (0..layout.height) |row| {
        for (0..layout.width) |column| {
            const here = set.variants[layout.at(@intCast(column), @intCast(row))];
            if (column + 1 < layout.width) {
                const east = set.variants[layout.at(@intCast(column + 1), @intCast(row))];
                try expectEqual(here.sockets[1], east.sockets[3]);
            }
            if (row + 1 < layout.height) {
                const south = set.variants[layout.at(@intCast(column), @intCast(row + 1))];
                try expectEqual(here.sockets[2], south.sockets[0]);
            }
            if (set.border) |border| {
                if (row == 0) try expectEqual(border, here.sockets[0]);
                if (row + 1 == layout.height) try expectEqual(border, here.sockets[2]);
                if (column == 0) try expectEqual(border, here.sockets[3]);
                if (column + 1 == layout.width) try expectEqual(border, here.sockets[1]);
            }
        }
    }
}

test "a solve agrees at every seam and at the border, and the same seed fills the same grid" {
    const set = try parse(ruins);
    var first: wfc.Layout = undefined;
    try wfc.solve(&set, 42, wfc.default_attempts, &first, null);
    try expectSeamless(&set, &first);
    var again: wfc.Layout = undefined;
    try wfc.solve(&set, 42, wfc.default_attempts, &again, null);
    try expectEqual(first.digest(), again.digest());
    // Other seeds make other ruins, each one seamless.
    var distinct: usize = 0;
    for (1..20) |seed| {
        var other: wfc.Layout = undefined;
        try wfc.solve(&set, seed * 7919, wfc.default_attempts, &other, null);
        try expectSeamless(&set, &other);
        if (other.digest() != first.digest()) distinct += 1;
    }
    try expect(distinct >= 15);
}

test "a tile set that cannot tile is a contradiction reported with its cell, after every attempt, in bounded time" {
    // Nothing fits above anything: north shows "a", south shows "b".
    const impossible =
        \\{"size": [4, 4], "tiles": [{"name": "stubborn", "sockets": ["a", "a", "b", "b"]}]}
    ;
    const set = try parse(impossible);
    var layout: wfc.Layout = undefined;
    var where: wfc.Contradiction = .{};
    try std.testing.expectError(error.Contradiction, wfc.solve(&set, 1, 5, &layout, &where));
    try expectEqual(@as(u8, 5), where.attempts);
    try expect(where.column < 4 and where.row < 4);
    // And the side nothing fits is named for `check`.
    try expectEqual(@as(?wfc.Direction, .north), set.deadSide(0));
}

test "a border no edge tile can show is a contradiction on the first cell" {
    const walled =
        \\{"size": [3, 3], "border": "wall", "tiles": [
        \\  {"name": "ground", "sockets": ["open", "open", "open", "open"]},
        \\  {"name": "post", "weight": 0, "sockets": ["wall", "wall", "wall", "wall"]}
        \\]}
    ;
    const set = try parse(walled);
    var layout: wfc.Layout = undefined;
    var where: wfc.Contradiction = .{};
    try std.testing.expectError(error.Contradiction, wfc.solve(&set, 3, 3, &layout, &where));
    try expectEqual(@as(u32, 0), where.column);
    try expectEqual(@as(u32, 0), where.row);
}

fn expectFinding(json: []const u8, needle: []const u8) !void {
    var diag: wfc.Diag = .{};
    try std.testing.expectError(error.InvalidTileSet, wfc.TileSet.parseDiagnosed(json, allocator, &diag));
    if (std.mem.indexOf(u8, diag.text(), needle) == null) {
        std.debug.print("expected \"{s}\" in \"{s}\"\n", .{ needle, diag.text() });
        return error.TestUnexpectedResult;
    }
}

test "the reader names what is wrong: a typo, a side missing, a mesh it cannot draw, a border no tile shows, nothing to place" {
    try expectFinding("[]", "JSON object");
    try expectFinding("{\"tiles\": []}", "no tiles");
    try expectFinding("{\"tiles\": [{\"name\": \"a\", \"sockets\": [\"x\", \"x\", \"x\", \"x\"]}], \"sizes\": [3, 3]}", "no \"sizes\"");
    try expectFinding("{\"tiles\": [{\"name\": \"a\", \"sockets\": [\"x\", \"x\", \"x\"]}]}", "four sides");
    try expectFinding("{\"tiles\": [{\"name\": \"a\", \"sockets\": [\"x\", \"x\", \"x\", \"x\"], \"pieces\": [{\"mesh\": \"teapot\"}]}]}", "teapot");
    try expectFinding("{\"border\": \"moat\", \"tiles\": [{\"name\": \"a\", \"sockets\": [\"x\", \"x\", \"x\", \"x\"]}]}", "moat");
    try expectFinding("{\"tiles\": [{\"name\": \"a\", \"weight\": 0, \"sockets\": [\"x\", \"x\", \"x\", \"x\"]}]}", "weight 0");
    try expectFinding("{\"tiles\": [{\"name\": \"a\", \"sockets\": [\"x\", \"x\", \"x\", \"x\"]}, {\"name\": \"a\", \"sockets\": [\"x\", \"x\", \"x\", \"x\"]}]}", "two tiles");
    try expectFinding("{\"size\": [30, 2], \"tiles\": [{\"name\": \"a\", \"sockets\": [\"x\", \"x\", \"x\", \"x\"]}]}", "size");
    try expectFinding("{\"placement\": {\"count\": 3, \"biome\": [1]}, \"tiles\": [{\"name\": \"a\", \"sockets\": [\"x\", \"x\", \"x\", \"x\"]}]}", "no \"biome\"");
}
