//! How a path-traced picture is cut into work (`gpu/path_pieces.zig`), by what
//! graphics cards made up here would take for it.
const std = @import("std");
const path_pieces = @import("path_pieces.zig");

const testing = std.testing;
const CardClock = path_pieces.CardClock;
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

/// A graphics card that is asked for a picture of three tiles, sky, half things and things, which take
/// `full_ns` a sample.
const Card = struct {
    full_ns: u64 = 18 * std.time.ns_per_ms,
    /// What the other programs draw between one piece and the next.
    others_ns: u64 = 0,
    clock: Clock = .right,
    /// How long into the picture one that goes wrong is right.
    right_ns: u64 = 0,

    const Clock = enum {
        /// It tells no time.
        none,
        right,
        /// Its driver says a tick is a nanosecond, and it is 83.
        other_unit,
        still,
        /// It begins again every 200 milliseconds.
        begins_again,
        /// Right for the hour before this picture and for `right_ns` of it, then it stands still.
        stops,
        /// The same, then it goes at a hundredth.
        slows,
    };
    const Made = struct { pieces: u64 = 0, whole_ns: u64 = 0, longest_ns: u64 = 0 };

    fn makes(self: Card) Made {
        var pieces: Pieces = .{ .width = 3 * tile_side, .first_row = 0, .rows = tile_side, .samples = 256, .wanted_ns = wanted_ns };
        var clock: CardClock = .{};
        var made: Made = .{};
        var now: u64 = 1 * std.time.ns_per_s;
        if (self.clock == .stops or self.clock == .slows) {
            // The last piece of the picture before this one.
            _ = clock.counts(.{ .took_ns = 1000, .ended_ns = now }, 1000, now);
            now += std.time.ns_per_hour;
        }
        const wrong_from = now + self.right_ns;
        while (pieces.next()) |piece| {
            const own = 100 * std.time.ns_per_us + fullRows(piece) * piece.samples * self.full_ns / tile_side;
            const took = self.others_ns + own;
            now += took;
            made.pieces += 1;
            made.whole_ns += own;
            made.longest_ns = @max(made.longest_ns, own);
            const told: ?CardClock.Told = switch (self.clock) {
                .none => null,
                // The two clocks began at other moments.
                .right => .{ .took_ns = own, .ended_ns = now + 77 * std.time.ns_per_s },
                .other_unit => .{ .took_ns = own / 83, .ended_ns = now / 83 },
                .still => .{ .took_ns = 0, .ended_ns = 5 },
                .begins_again => .{ .took_ns = own, .ended_ns = now % (200 * std.time.ns_per_ms) },
                .stops, .slows => .{ .took_ns = self.goesWrong(now, wrong_from) - self.goesWrong(now - own, wrong_from), .ended_ns = self.goesWrong(now, wrong_from) },
            };
            pieces.done(piece, clock.counts(told, took, now));
        }
        return made;
    }

    /// What a clock says at `now` that is right until `from`.
    fn goesWrong(self: Card, now: u64, from: u64) u64 {
        if (now <= from) return now;
        return if (self.clock == .stops) from else from + (now - from) / 100;
    }
};

test "path_pieces: what other programs draw makes no crumbs of a picture" {
    const alone = (Card{}).makes();
    for ([_]u64{ 30, 300, 3000 }) |others_ms| {
        const others_ns = others_ms * std.time.ns_per_ms;
        const beside = (Card{ .others_ns = others_ns }).makes();
        // The first piece has none before it to compare the clocks from. It counts by the one on the wall, and
        // so the first two rounds of its tile go eight rows at a time.
        try testing.expect(beside.pieces <= alone.pieces + 2 * tile_side / 8);
        try testing.expect(beside.longest_ns <= most_ns);
        // By the clock on the wall it is many times as many, and each waits its turn.
        const by_wall = (Card{ .others_ns = others_ns, .clock = .none }).makes();
        try testing.expect(others_ms < 300 or by_wall.pieces > 5 * alone.pieces);
    }
}

test "path_pieces: a clock that says too little is not believed" {
    // Beside it the card may have work of its own or not: by none of these does a piece hold it.
    for ([_]Card.Clock{ .other_unit, .still, .begins_again, .stops, .slows }) |clock| for ([_]u64{ 0, 40, 300 }) |others_ms| {
        for ([_]u64{ 300 * std.time.ns_per_us, 18 * std.time.ns_per_ms, 700 * std.time.ns_per_ms }) |full_ns| {
            // Within a piece, or while others draw before one: then that one took nothing at all.
            for (0..12) |later| {
                const right_ns = 3 * std.time.ns_per_s + later * 40 * std.time.ns_per_ms;
                const made = (Card{ .full_ns = full_ns, .others_ns = others_ms * std.time.ns_per_ms, .clock = clock, .right_ns = right_ns }).makes();
                testing.expect(made.longest_ns <= most_ns) catch |err| {
                    std.debug.print("{t} after {d} ms, {d} ms a sample, others {d} ms: one piece takes {d} ms\n", .{ clock, right_ns / std.time.ns_per_ms, full_ns / std.time.ns_per_ms, others_ms, made.longest_ns / std.time.ns_per_ms });
                    return err;
                };
            }
        }
    };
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
