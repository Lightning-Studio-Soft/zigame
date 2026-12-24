//! How a path-traced picture is cut into work (`gpu/path_pieces.zig`), by what
//! graphics cards made up here would take for it.
const std = @import("std");
const path_pieces = @import("path_pieces.zig");

const testing = std.testing;
const Piece = path_pieces.Piece;
const Pieces = path_pieces.Pieces;
const tile_side = path_pieces.tile_side;

const wanted_ns = 50 * std.time.ns_per_ms;
/// Longer than this nothing else on the screen may wait.
const most_ns = 250 * std.time.ns_per_ms;

test "path_pieces: every pixel gets each of its samples once, whatever a piece takes" {
    const width = 600;
    const first_row = 40;
    const rows = 300;
    const columns = (width + tile_side - 1) / tile_side;
    for ([_]u32{ 0, 1, 7, 200 }) |always| {
        var random = std.Random.DefaultPrng.init(always);
        var had: [columns][rows]u32 = @splat(@splat(0));
        var pieces: Pieces = .{ .width = width, .first_row = first_row, .rows = rows, .samples = 130, .wanted_ns = wanted_ns, .always = always };
        while (pieces.next()) |piece| {
            try testing.expectEqual(0, piece.corner[0] % tile_side);
            try testing.expectEqual(@min(tile_side, width - piece.corner[0]), piece.extent[0]);
            const from = piece.corner[1] - first_row;
            // Within one tile, and in the shader's groups.
            try testing.expectEqual(0, from % 8);
            try testing.expect(piece.extent[1] > 0);
            try testing.expectEqual(from / tile_side, (from + piece.extent[1] - 1) / tile_side);
            for (had[piece.corner[0] / tile_side][from..][0..piece.extent[1]]) |*samples| {
                try testing.expectEqual(piece.first_sample, samples.*);
                samples.* += piece.samples;
            }
            // From nothing at all to eight times what it should.
            pieces.done(piece, random.random().uintAtMost(u64, 1) * random.random().uintAtMost(u64, 8 * wanted_ns));
        }
        for (had) |column| for (column) |samples| try testing.expectEqual(130, samples);
    }
}

test "path_pieces: things after a sky never hold the graphics card" {
    // What one sample of a tile full of things takes: a plain room's, six thousand
    // things' under a thousand lamps, and those on a card many times slower.
    for ([_]u64{ 300 * std.time.ns_per_us, 18 * std.time.ns_per_ms, 700 * std.time.ns_per_ms }) |full_ns| {
        // Three tiles across: sky, half sky and half things, things.
        var pieces: Pieces = .{ .width = 3 * tile_side, .first_row = 0, .rows = 2 * tile_side, .samples = 256, .wanted_ns = wanted_ns };
        var longest: u64 = 0;
        var whole: u64 = 0;
        var made: u64 = 0;
        while (pieces.next()) |piece| {
            const took = 100 * std.time.ns_per_us + fullRows(piece) * piece.samples * full_ns / tile_side;
            longest = @max(longest, took);
            whole += took;
            made += 1;
            pieces.done(piece, took);
        }
        testing.expect(longest <= most_ns) catch |err| {
            std.debug.print("{d} ms a sample of a tile: one piece takes {d} ms\n", .{ full_ns / std.time.ns_per_ms, longest / std.time.ns_per_ms });
            return err;
        };
        // And not in crumbs either: a piece is as long as it should be, but for the
        // first few of a tile and what is cheap at 64 samples.
        try testing.expect(made <= 3 * whole / wanted_ns + 6 * 12);
    }
}

/// How many of the piece's rows are full of things.
fn fullRows(piece: Piece) u64 {
    const half = tile_side / 2;
    const from = piece.corner[1] % tile_side;
    return switch (piece.corner[0] / tile_side) {
        0 => 0,
        1 => (from + piece.extent[1]) -| @max(from, half),
        else => piece.extent[1],
    };
}
