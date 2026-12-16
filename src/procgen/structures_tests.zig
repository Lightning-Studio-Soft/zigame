//! Structures stood on a world (docs/PROCGEN.md → "Structures by rule"): the
//! same seed places the same ruins bit for bit, another seed elsewhere; sites
//! keep their distance and stand on the ground the placement allows; a tile
//! set that contradicts is counted, not retried forever.
const std = @import("std");
const graph_mod = @import("graph.zig");
const field_mod = @import("field.zig");
const wfc = @import("wfc.zig");
const structures = @import("structures.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const ruins =
    \\{"size": [5, 5], "tile_size": 2, "border": "open",
    \\ "placement": {"count": 6, "slope_max": 0.6},
    \\ "tiles": [
    \\  {"name": "ground", "weight": 3, "sockets": ["open", "open", "open", "open"]},
    \\  {"name": "wall", "weight": 2, "rotations": true, "sockets": ["open", "wall", "open", "wall"],
    \\   "pieces": [{"mesh": "cube", "offset": [0, 1, 0], "scale": [2, 2, 0.5]}]},
    \\  {"name": "corner", "weight": 1, "rotations": true, "sockets": ["open", "wall", "wall", "open"],
    \\   "pieces": [{"mesh": "cylinder", "offset": [0, 1.5, 0], "scale": [0.8, 3, 0.8]}, {"mesh": "sphere", "offset": [0, 3.2, 0], "scale": [0.6, 0.6, 0.6], "turns": 1}]}
    \\ ]}
;

const spec = field_mod.Spec{ .kind = .planet, .radius = 240, .seed = 2718, .max_height = 16, .resolution = 12, .detail = 5 };

fn placeWith(seed: i32, json: []const u8) !structures.Structures {
    var graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    var world_spec = spec;
    world_spec.seed = seed;
    const field = field_mod.Field.init(&graph, world_spec);
    const set = try wfc.TileSet.parse(json, allocator);
    return structures.place(allocator, &field, &set, seed);
}

test "the same seed stands the same ruins bit for bit; another seed stands them elsewhere" {
    var first = try placeWith(2718, ruins);
    defer first.deinit();
    var again = try placeWith(2718, ruins);
    defer again.deinit();
    try expectEqual(@as(usize, 6), first.sites.len);
    try expect(first.pieces.len > first.sites.len);
    try expectEqual(first.digest(), again.digest());
    var other = try placeWith(2719, ruins);
    defer other.deinit();
    try expect(other.digest() != first.digest());
}

test "every site stands on the ground, clear of the others, with its pieces around it" {
    var graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    const field = field_mod.Field.init(&graph, spec);
    const set = try wfc.TileSet.parse(ruins, allocator);
    var placed = try structures.place(allocator, &field, &set, spec.seed);
    defer placed.deinit();
    for (placed.sites, 0..) |site, index| {
        const ground = field.surfacePoint(site.up);
        for (0..3) |axis| try std.testing.expectApproxEqAbs(ground[axis], site.center[axis], 1e-3);
        for (placed.sites[index + 1 ..]) |other| {
            const gap = [3]f32{ site.center[0] - other.center[0], site.center[1] - other.center[1], site.center[2] - other.center[2] };
            try expect(@sqrt(gap[0] * gap[0] + gap[1] * gap[1] + gap[2] * gap[2]) >= 2 * 5 * 1.5);
        }
        for (placed.pieces[site.first_piece..][0..site.piece_count]) |piece| {
            try expectEqual(@as(u16, @intCast(index)), piece.site);
            const offset = [3]f32{ piece.position[0] - site.center[0], piece.position[1] - site.center[1], piece.position[2] - site.center[2] };
            // Within the 10 m footprint (plus a pole's height) of its site.
            try expect(@sqrt(offset[0] * offset[0] + offset[1] * offset[1] + offset[2] * offset[2]) < 12);
        }
    }
    try expectEqual(@as(u32, 0), placed.contradictions);
}

test "a tile set that cannot tile leaves its sites empty and says how many" {
    const impossible =
        \\{"size": [4, 4], "placement": {"count": 3, "slope_max": 10},
        \\ "tiles": [{"name": "stubborn", "sockets": ["a", "a", "b", "b"], "pieces": [{"mesh": "cube"}]}]}
    ;
    var placed = try placeWith(5, impossible);
    defer placed.deinit();
    try expectEqual(@as(usize, 3), placed.sites.len);
    try expectEqual(@as(u32, 3), placed.contradictions);
    try expectEqual(@as(usize, 0), placed.pieces.len);
}

test "a biome no ground has places nothing, after a bounded number of draws" {
    const nowhere =
        \\{"size": [3, 3], "placement": {"count": 4, "biomes": [15]},
        \\ "tiles": [{"name": "ground", "sockets": ["o", "o", "o", "o"], "pieces": [{"mesh": "cube"}]}]}
    ;
    var placed = try placeWith(9, nowhere);
    defer placed.deinit();
    try expectEqual(@as(usize, 0), placed.sites.len);
    try expectEqual(@as(u32, 4 * 24), placed.candidates);
}

test "a volume stands its structures on its ground plane" {
    var graph = try graph_mod.Graph.parse(allocator, graph_mod.default_json);
    defer graph.deinit();
    const field = field_mod.Field.init(&graph, .{ .kind = .volume, .size = .{ 96, 32, 96 }, .seed = 4, .max_height = 6 });
    const set = try wfc.TileSet.parse(ruins, allocator);
    var placed = try structures.place(allocator, &field, &set, 4);
    defer placed.deinit();
    try expect(placed.sites.len > 0);
    for (placed.sites) |site| {
        try expect(@abs(site.center[0]) <= 96 * 0.4 and @abs(site.center[2]) <= 96 * 0.4);
        try expectEqual(field.surfacePoint(.{ site.center[0], 0, site.center[2] })[1], site.center[1]);
    }
}
