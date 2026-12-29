//! **How a path-traced picture is cut into work** (docs/RENDERING.md → "Path
//! tracing"). A graphics card finishes what it was given before it draws anything
//! else, a window included, and a driver takes a card for hung that works at one
//! thing for two seconds: the device is lost, and the program with it. So a picture
//! is given to it in pieces.
//!
//! What a piece takes is known only from those before it, and they may have shown
//! nothing but sky. So a tile begins with one sample, a few rows at a time, and goes
//! on with as much as takes `wanted_ns` by the dearest of its rows. How the work is
//! cut changes no pixel.
//!
//! The time of a piece is the graphics card's own, where it tells it (`CardClock`).
const std = @import("std");

/// Sides of a tile, a multiple of the shader's workgroup.
pub const tile_side: u32 = 256;
/// Rows go to the graphics card in groups of so many.
const group_side: u32 = 8;
/// The most rows of a piece that has some nobody knows anything of yet.
const unseen_rows: u32 = 64;
/// The most samples of a piece.
const most_at_once: u32 = 64;

/// Some rows of a tile, and which of their samples.
pub const Piece = struct {
    corner: [2]u32,
    extent: [2]u32,
    first_sample: u32,
    samples: u32,
};

/// The pieces of a band of a picture: make what `next` says, tell `done`, until
/// there is nothing left.
pub const Pieces = struct {
    width: u32,
    first_row: u32,
    rows: u32,
    /// Samples every pixel gets, at least one.
    samples: u32,
    /// How long a piece should take the graphics card.
    wanted_ns: u64,
    /// Samples of a piece, of a whole tile and whatever they take; 0: by `wanted_ns`.
    always: u32 = 0,

    /// The tile it is at, from the band's corner.
    left: u32 = 0,
    top: u32 = 0,
    /// Samples the whole tile has, and how many more it is getting.
    taken: u32 = 0,
    count: u32 = 1,
    /// Rows that have those already, and how many the next piece adds.
    down: u32 = 0,
    height: u32 = unseen_rows,
    /// Nanoseconds a row takes for a sample: the dearest since `taken` changed, and
    /// of the round of the whole tile before that (which may have been the last tile's).
    dearest: f64 = 0,
    known: f64 = 0,

    /// What to make next, or null when every pixel has its samples.
    pub fn next(self: *const Pieces) ?Piece {
        if (self.width == 0 or self.top >= self.rows) return null;
        const extent = self.tile();
        const most = if (self.taken == 0) unseen_rows else tile_side;
        return .{
            .corner = .{ self.left, self.first_row + self.top + self.down },
            .extent = .{ extent[0], if (self.always > 0) extent[1] else @min(self.height, most, extent[1] - self.down) },
            .first_sample = self.taken,
            .samples = @min(if (self.always > 0) self.always else self.count, self.samples - self.taken),
        };
    }

    /// `piece`, which `next` gave last, is made and took so long.
    pub fn done(self: *Pieces, piece: Piece, took_ns: u64) void {
        const work: f64 = @floatFromInt(piece.extent[1] * piece.samples);
        const took: f64 = @floatFromInt(@max(took_ns, 1));
        self.dearest = @max(self.dearest, took / work);
        const rows = self.tile()[1];
        self.down += piece.extent[1];
        if (self.down < rows) {
            self.height = self.rowsThatFit(piece.samples);
            return;
        }
        self.known = self.dearest;
        self.dearest = 0;
        self.down = 0;
        self.taken += piece.samples;
        if (self.taken < self.samples) {
            self.count = @max(self.fitting(rows, most_at_once), 1);
        } else {
            self.taken = 0;
            self.count = 1;
            self.left += tile_side;
            if (self.left >= self.width) {
                self.left = 0;
                self.top += tile_side;
            }
        }
        self.height = self.rowsThatFit(self.count);
    }

    fn tile(self: *const Pieces) [2]u32 {
        return .{ @min(tile_side, self.width - self.left), @min(tile_side, self.rows - self.top) };
    }

    fn rowsThatFit(self: *const Pieces, samples: u32) u32 {
        return @max(self.fitting(samples, tile_side) / group_side, 1) * group_side;
    }

    /// How many samples of so many rows, or rows of so many samples, take `wanted_ns`.
    fn fitting(self: *const Pieces, each: u32, most: u32) u32 {
        const wanted: f64 = @floatFromInt(self.wanted_ns);
        const one = @max(self.known, self.dearest) * @as(f64, @floatFromInt(each));
        return @intFromFloat(@min(wanted / one, @as(f64, @floatFromInt(most))));
    }
};

/// **What a piece took the graphics card itself.** By the clock on the wall a piece also
/// takes what other programs draw meanwhile. Beside a few of those the pieces shrank to
/// eight rows, each waited its turn again, and a picture of a minute took an hour.
///
/// But a driver may give the wrong unit for its card's clock, and a clock may stand still or
/// begin again. By one that says too little the pieces would grow until the card is taken for
/// hung. So what it misses of the time on the wall, from the end of one piece to the end of the
/// next, counts as the piece's own. A right one misses nothing, whatever is drawn in between, but
/// how late the program hears of an end: some milliseconds while the processor is busy, and the
/// next pieces are that much smaller.
pub const CardClock = struct {
    /// The end of the last piece the card told of.
    since: ?Ends = null,

    const Ends = struct { card_ns: u64, wall_ns: u64 };

    /// What the card says of a piece: how long it was at it, and when it was done.
    pub const Told = struct { took_ns: u64, ended_ns: u64 };

    /// What a piece counts for that was done at `ended_ns`, `took_ns` after it was given to
    /// the card, both by the clock on the wall.
    pub fn counts(self: *CardClock, told: ?Told, took_ns: u64, ended_ns: u64) u64 {
        const card = told orelse return took_ns;
        const ends = Ends{ .card_ns = card.ended_ns, .wall_ns = ended_ns };
        defer self.since = ends;
        const since = self.since orelse return took_ns;
        const by_card = ends.card_ns -| since.card_ns;
        const by_wall = ends.wall_ns -| since.wall_ns;
        return @min(took_ns, card.took_ns +| (by_wall -| by_card));
    }
};

test {
    _ = @import("path_pieces_tests.zig");
}
