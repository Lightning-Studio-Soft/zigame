//! **Which blocks of the sun's map are made this frame, and where they lie**
//! (`air_blocks.zig`). Those of what little changed, at once. Where much did,
//! a quarter of each layer a frame, in turn: under a sun that turns all of the
//! map is another in every frame, and no block is ever more than three frames
//! old.
//!
//! The quarters that wait are of maps that are gone, and each new map begins
//! somewhere else in the world. So the sheet of blocks has a place of its own
//! for every map (`Laid.shift`): what stands in the middle of the picture stays
//! where it was, to the texel. Away from there a sun that turned has moved it,
//! so a quarter that waits is asked where its own map had the place
//! (`Sheet.turned`), and a shaft stays at its gap. Only what a window newly
//! holds is made at once, however much is due, and what moves, where it is and
//! where it was a frame ago (`Layer.stirred`): in turn, somebody's shadow would
//! go through the air in jumps. In a quarter that waits so is what lies between
//! them, in a few rectangles (`Layer.stir`). A shaft lags there by up to three
//! frames, and where it is made early it runs a little ahead, for it is asked as
//! the older map had it: with a tile here and there made early, a shaft that
//! went through both kinds was wider in every fourth frame. And everything is
//! made at once where the sun was turned too far to go on: the first frame, a
//! sun that is set.
//!
//! Of all that only what the fog in view can ask is made (`air_asked.zig`). The rest is `Layer.blank`, and none of
//! it waits once the view reaches it.
//!
//! No tile is made twice in a frame. They are all made at the same time, so of
//! two that write one place either could be last.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const asked = @import("air_asked.zig");
const constants = @import("constants.zig");
const shadow_keep = @import("shadow_keep.zig");

const Mat = math.Mat;
const Rect = shadow_keep.Rect;
const Region = shadow_keep.Region;
pub const most_layers = constants.MAX_SUN_CASCADES;

/// Parts of a layer, one below the other, that take turns.
pub const bands = 4;
/// How far a waiting quarter may lie from where it belongs by now, in metres,
/// at the window's corners and at the end of a shadow as long as `reach`: the
/// width of a cell there, and in the wider maps, whose cells are farther away,
/// so many texels.
const most_off: f32 = 0.12;
const most_texels_off: f32 = 10;
const reach: f32 = 10;
/// Texels around what moved: so far a frame of a sun that turns may take the place where it was.
const around_moved = 4;
/// Places where something moves that a layer remembers: of two frames, as many each as `world_shadows` tells.
pub const most_stirred = 512;
/// Tiles beside one another that lie equally far from their place in a quarter that waits. Under a sun that turns
/// fast, those at the ends of all 64 would lie 8 texels off.
const most_across = 16;
/// Tiles along a layer, at most.
const most_along = 64;

/// Tiles of a layer, which goes round: a bit for each. Rectangles would be few and wide where many small things
/// move, and most of what lay in them would be made for nothing.
pub const Tiles = struct {
    rows: [most_along]u64 = @splat(0),

    pub const none: Tiles = .{};

    /// The bits of the tiles `x0` to `x1` of a row, in a layer `along` tiles wide, which may go round.
    fn bitsOf(x0: i32, x1: i32, along: i32) u64 {
        const all = @as(u64, std.math.maxInt(u64)) >> @intCast(most_along - along);
        const long = x1 - x0;
        if (long >= along) return all;
        if (long <= 0) return 0;
        const from = (@as(u64, 1) << @intCast(long)) - 1;
        const first = @mod(x0, along);
        return (from << @intCast(first) | if (first == 0) 0 else from >> @intCast(along - first)) & all;
    }

    /// The tiles of `rect`.
    pub fn add(self: *Tiles, rect: Rect, along: i32) void {
        const row = bitsOf(rect.x0, rect.x1, along);
        var down = rect.y0;
        while (down < @min(rect.y1, rect.y0 + along)) : (down += 1) self.rows[@intCast(@mod(down, along))] |= row;
    }

    fn addAll(self: *Tiles, other: *const Tiles) void {
        for (&self.rows, other.rows) |*row, more| row.* |= more;
    }

    fn remove(self: *Tiles, other: *const Tiles) void {
        for (&self.rows, other.rows) |*row, gone| row.* &= ~gone;
    }

    fn keep(self: *Tiles, other: *const Tiles) void {
        for (&self.rows, other.rows) |*row, kept| row.* &= kept;
    }

    pub fn has(self: *const Tiles, x: usize, y: usize) bool {
        return self.rows[y] >> @intCast(x) & 1 != 0;
    }

    pub fn count(self: *const Tiles) u64 {
        var out: u64 = 0;
        for (self.rows) |row| out += @popCount(row);
        return out;
    }
};

/// A layer of the sun's map as a frame draws it.
pub const Map = struct {
    /// World to the map's first corner, from which the texture goes round.
    view_proj: Mat,
    /// The part of the light's plane it holds, in texels from there.
    window: Rect,
    /// What it is fitted around.
    center: math.Vec,
    /// Metres along a texel, and along its depth.
    texel: f32,
    depth: f32,

    /// Whether a texel of the other is as wide as one of this, and as much deeper. A camera that walks
    /// moves the last digits of both.
    fn isLike(self: *const Map, other: *const Map) bool {
        return std.math.approxEqRel(f32, self.texel, other.texel, 0.01) and std.math.approxEqRel(f32, self.depth, other.depth, 0.01);
    }

    /// How far a waiting quarter may lie from where it belongs, in texels.
    pub fn mostOff(self: *const Map) f32 {
        return @max(most_off / self.texel, most_texels_off);
    }

    /// Where it has `point`, in texels from the first corner, and how deep.
    pub fn placeOf(self: *const Map, point: math.Vec, side: f32) [3]f32 {
        const clip: [4]f32 = zm.mul(math.vec4(point[0], point[1], point[2], 1), self.view_proj);
        return .{ (clip[0] * 0.5 + 0.5) * side, (0.5 - clip[1] * 0.5) * side, clip[2] };
    }

    /// The point of the world at the part `x` and `y` of its window, `further` metres along the light from what
    /// it is fitted around.
    fn pointOf(self: *const Map, back: Mat, x: f32, y: f32, further: f32, side: f32) math.Vec {
        const across = @as(f32, @floatFromInt(self.window.x0)) + x * @as(f32, @floatFromInt(self.window.x1 - self.window.x0));
        const down = @as(f32, @floatFromInt(self.window.y0)) + y * @as(f32, @floatFromInt(self.window.y1 - self.window.y0));
        const deep = self.placeOf(self.center, side)[2] + further / self.depth;
        return zm.mul(math.vec4(across / side * 2 - 1, 1 - down / side * 2, deep, 1), back);
    }
};

/// A map, and where the sheet has its first corner.
pub const Laid = struct {
    map: Map,
    /// Texels of the map to texels of the sheet.
    shift: [2]i32 = .{ 0, 0 },

    pub fn window(self: *const Laid) Rect {
        return self.shifted(self.map.window);
    }

    fn shifted(self: *const Laid, rect: Rect) Rect {
        return .{ .x0 = rect.x0 + self.shift[0], .y0 = rect.y0 + self.shift[1], .x1 = rect.x1 + self.shift[0], .y1 = rect.y1 + self.shift[1] };
    }

    /// `map` laid so that the middle of its window stays where this one has it. One that is not like it, of
    /// another view, begins at the sheet's corner: two in turn would push each other along.
    fn next(self: *const Laid, map: *const Map, side: f32) Laid {
        if (!self.map.isLike(map)) return .{ .map = map.* };
        const middle = map.pointOf(zm.inverse(map.view_proj), 0.5, 0.5, 0, side);
        const there = self.map.placeOf(middle, side);
        const here = map.placeOf(middle, side);
        var out = Laid{ .map = map.*, .shift = self.shift };
        for (&out.shift, there[0..2], here[0..2]) |*shift, old, new| shift.* += @intFromFloat(@round(std.math.clamp(old - new, -1e6, 1e6)));
        return out;
    }

    /// `Sheet.turned` of a quarter of this map while `now` is drawn: both have straight lines, so four points say it.
    fn from(self: *const Laid, now: *const Laid, side: f32) [3][4]f32 {
        const back = zm.inverse(now.map.view_proj);
        var off: [4][3]f32 = undefined;
        for (&off, [4][3]f32{ .{ 0.5, 0.5, 0 }, .{ 1, 0.5, 0 }, .{ 0.5, 1, 0 }, .{ 0.5, 0.5, reach } }) |*to, at| {
            const point = now.map.pointOf(back, at[0], at[1], at[2], side);
            const there = self.map.placeOf(point, side);
            const here = now.map.placeOf(point, side);
            for (to[0..2], 0..) |*part, axis| part.* = (there[axis] - here[axis] + @as(f32, @floatFromInt(self.shift[axis] - now.shift[axis]))) / side;
            to[2] = there[2] - here[2];
        }
        const depth = now.map.placeOf(now.map.center, side)[2];
        var out: [3][4]f32 = undefined;
        for (&out, 0..) |*row, axis| {
            const deeper = (off[3][axis] - off[0][axis]) * now.map.depth / reach;
            row.* = .{ (off[1][axis] - off[0][axis]) * 2, (off[2][axis] - off[0][axis]) * 2, deeper, off[0][axis] - deeper * depth };
        }
        return out;
    }

    /// How far from where `now` has a place, blocks of this map have it: whole texels, and as a part of the depth.
    const Off = struct { texels: [2]i32 = .{ 0, 0 }, deeper: f32 = 0 };

    /// That in the middle of `rect`, which is in texels of the sheet.
    fn offAt(self: *const Laid, now: *const Laid, rect: Rect, side: f32) Off {
        const at = [4]f32{
            (@as(f32, @floatFromInt(rect.x0 + rect.x1)) * 0.5 - @as(f32, @floatFromInt(now.shift[0]))) / side - 0.5,
            (@as(f32, @floatFromInt(rect.y0 + rect.y1)) * 0.5 - @as(f32, @floatFromInt(now.shift[1]))) / side - 0.5,
            now.map.placeOf(now.map.center, side)[2],
            1,
        };
        var off: [3]f32 = @splat(0);
        for (&off, self.from(now, side)) |*part, row| {
            for (row, at) |factor, along| part.* += factor * along;
        }
        return .{ .texels = .{ @intFromFloat(@round(off[0] * side)), @intFromFloat(@round(off[1] * side)) }, .deeper = off[2] };
    }

    /// Whether blocks of this map still tell what is where `now` is asked.
    fn serves(self: *const Laid, now: *const Laid, side: f32) bool {
        if (!self.map.isLike(&now.map)) return false;
        const back = zm.inverse(now.map.view_proj);
        for ([_][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 }, .{ 0.5, 0.5, -reach }, .{ 0.5, 0.5, reach } }) |at| {
            const point = now.map.pointOf(back, at[0], at[1], at[2], side);
            const there = self.map.placeOf(point, side);
            const here = now.map.placeOf(point, side);
            for (0..2) |axis| {
                const off = there[axis] - here[axis] + @as(f32, @floatFromInt(self.shift[axis] - now.shift[axis]));
                if (!(@abs(off) <= now.map.mostOff())) return false;
            }
        }
        return true;
    }
};

const Layer = struct {
    now: ?Laid = null,
    /// Whether every quarter was made once.
    made: bool = false,
    /// What a quarter was made of, where that is not `now`.
    older: [bands]?Laid = @splat(null),
    /// Tiles of the sheet whose map changed since they were made.
    due: Tiles = .none,
    /// Those of a place the window did not hold before: what is in them is of
    /// somewhere else altogether, and never waits.
    entered: Tiles = .none,
    /// Those the view in hand can ask.
    asked: Tiles = .none,
    /// Those that were to be made while no view asked them: what is in them is old, and never waits.
    blank: Tiles = .none,
    /// Where something moved when the map was drawn last: that is another picture once it has gone.
    left: Tiles = .none,
    /// Where something moves, in texels of the sheet, since `newest`, and before that where it did a frame ago:
    /// a quarter that waits has this made at once.
    stirred: [most_stirred]Rect = undefined,
    stirred_count: usize = 0,
    newest: usize = 0,

    fn waits(self: *const Layer, side: f32) bool {
        const now = if (self.now) |*now| now else return true;
        if (!self.made) return false;
        for (&self.older) |*older| if (older.*) |*laid| if (!laid.serves(now, side)) return false;
        return true;
    }

    /// Something moves in `rects` of the map as it is `now`.
    fn stirs(self: *Layer, rects: []const Rect, wide: i32, along: i32) void {
        const now = &self.now.?;
        // More than there is room for, as when no fog is drawn for many frames: the next one makes all.
        if (self.stirred_count + rects.len > most_stirred) {
            self.made = false;
            self.stirred_count = 0;
        }
        self.newest = self.stirred_count;
        self.left = .none;
        for (rects) |rect| if (!rect.isEmpty()) {
            const there = now.shifted(rect);
            self.left.add(touched(there, wide, along), along);
            if (self.stirred_count == most_stirred) continue;
            self.stirred[self.stirred_count] = there;
            self.stirred_count += 1;
        };
    }

    /// The frame is made: of what moved it is `newest` that will be a frame ago.
    fn settle(self: *Layer) void {
        const kept = self.stirred_count - self.newest;
        std.mem.copyForwards(Rect, self.stirred[0..kept], self.stirred[self.newest..self.stirred_count]);
        self.stirred_count = kept;
        self.newest = 0;
    }

    /// What is `stirred` is made of the map as it is `now`, but for the quarter that has its `turn`: as much of it
    /// as there is `room` for. Answers what is left of that.
    fn stir(self: *Layer, index: usize, side: u32, along: u32, turn: usize, room: u64, out: *Frame) u64 {
        const window = self.now.?.window();
        const stirred = self.stirred[0..self.stirred_count];
        var few = Region.none;
        // Each frame's by themselves: joined with the other's, the rectangles may leave out what lay between them.
        for ([_][]const Rect{ stirred[0..self.newest], stirred[self.newest..] }) |places| {
            var own = Region.none;
            // Not what lies outside by now: the sheet has another place there, and this is made when it enters.
            for (places) |place| if (!place.within(window).isEmpty()) own.add(place);
            for (own.slice()) |rect| few.add(.{ .x0 = rect.x0 - around_moved, .y0 = rect.y0 - around_moved, .x1 = rect.x1 + around_moved, .y1 = rect.y1 + around_moved });
        }
        const left = self.make(.current, stirred, index, side, along, turn, room, out);
        return self.make(.waiting, few.slice(), index, side, along, turn, left, out);
    }

    /// Quarters that are of the map as it is `now`, or those that wait.
    const Quarters = enum { current, waiting };

    /// The tiles of `rects` in such `quarters`. One that waits has every tile where its own map had it, so that is
    /// where they go: piece by piece, each as far on as its middle is. What a rectangle has in a quarter is made
    /// all or not at all: with one half new and the other old a shaft would tear.
    fn make(self: *Layer, quarters: Quarters, rects: []const Rect, index: usize, side: u32, along: u32, turn: usize, room: u64, out: *Frame) u64 {
        const now = &self.now.?;
        const tiles: i32 = @intCast(along);
        const wide: i32 = @intCast(side / along);
        const high = @divExact(tiles, bands);
        const done = &out.moved_in[index];
        var left = room;
        for (rects) |all| {
            const rect = all.within(now.window());
            if (rect.isEmpty()) continue;
            const width = rect.x1 - rect.x0;
            var in_row: [most_along / most_across]struct { from: i32, to: i32, across: u64, off: Laid.Off } = undefined;
            const pieces = in_row[0..@intCast(@divFloor(width - 1, most_across * wide) + 1)];
            var row = rect.y0;
            while (row < rect.y1) {
                const first = @divFloor(row, high * wide) * high;
                const top = row;
                row = @min(rect.y1, (first + high) * wide);
                const band: usize = @intCast(@mod(@divExact(first, high), bands));
                if (band == turn or (self.older[band] != null) != (quarters == .waiting)) continue;
                var cost: u64 = 0;
                for (pieces, 0..) |*piece, number| {
                    const at: i32 = @intCast(number);
                    const count: i32 = @intCast(pieces.len);
                    var texels = Rect{ .x0 = rect.x0 + @divFloor(width * at, count), .y0 = top, .x1 = rect.x0 + @divFloor(width * (at + 1), count), .y1 = row };
                    const off: Laid.Off = if (self.older[band]) |*older| older.offAt(now, texels, @floatFromInt(side)) else .{};
                    texels = .{ .x0 = texels.x0 + off.texels[0], .y0 = texels.y0 + off.texels[1], .x1 = texels.x1 + off.texels[0], .y1 = texels.y1 + off.texels[1] };
                    const lies = touched(texels, wide, tiles);
                    piece.* = .{ .from = std.math.clamp(lies.y0, first, first + high), .to = std.math.clamp(lies.y1, first, first + high), .across = Tiles.bitsOf(lies.x0, lies.x1, tiles), .off = off };
                    // Where the quarter waits all that it holds, also what another rectangle has of it.
                    var y = piece.from;
                    while (y < piece.to) : (y += 1) {
                        const down: usize = @intCast(@mod(y, tiles));
                        const some = piece.across & self.asked.rows[down];
                        cost += @popCount(if (quarters == .waiting) some else some & ~done.rows[down]);
                    }
                }
                if (cost > left) continue;
                left -= cost;
                for (pieces) |*piece| {
                    var y = piece.from;
                    while (y < piece.to) : (y += 1) {
                        const down: usize = @intCast(@mod(y, tiles));
                        self.blank.rows[down] |= piece.across & ~self.asked.rows[down];
                        var some = piece.across & self.asked.rows[down] & ~done.rows[down];
                        done.rows[down] |= some;
                        // Of the map as it is, and where that has it: made like any other.
                        if (quarters == .current) {
                            out.tiles[index].rows[down] |= some;
                            continue;
                        }
                        while (some != 0) : (some &= some - 1) {
                            out.moved[out.moved_count] = .{ .layer = @intCast(index), .x = @ctz(some), .y = @intCast(down), .shift = .{ now.shift[0] + piece.off.texels[0], now.shift[1] + piece.off.texels[1] }, .deeper = piece.off.deeper };
                            out.moved_count += 1;
                        }
                    }
                }
            }
        }
        return left;
    }

    /// Those of `fresh`, asked for the first time since they were to be made: as the map is `now`, and in a quarter
    /// that waits where that one has them. Answers how many of them lie in such.
    fn waitingOf(self: *const Layer, fresh: *const Tiles, along: u32) u64 {
        var out: u64 = 0;
        for (&self.older, 0..) |*older, band| if (older.* != null) {
            for (fresh.rows[band * along / bands ..][0 .. along / bands]) |row| out += @popCount(row);
        };
        return out;
    }

    fn catchUp(self: *Layer, index: usize, side: u32, along: u32, done: *const Tiles, out: *Frame) void {
        var fresh = self.blank;
        fresh.keep(&self.asked);
        self.blank.remove(&fresh);
        fresh.remove(done);
        const now = &self.now.?;
        const wide: i32 = @intCast(side / along);
        for (fresh.rows[0..along], 0..) |held, y| {
            const older = if (self.older[y * bands / along]) |*older| older else {
                out.tiles[index].rows[y] |= held;
                continue;
            };
            var row = held;
            while (row != 0) : (row &= row - 1) {
                const x: i32 = @ctz(row);
                const down: i32 = @intCast(y);
                const off = older.offAt(now, placed(.{ x, down }, wide, now.window(), @intCast(side)), @floatFromInt(side));
                out.moved[out.moved_count] = .{ .layer = @intCast(index), .x = @intCast(x), .y = @intCast(y), .shift = .{ now.shift[0] + off.texels[0], now.shift[1] + off.texels[1] }, .deeper = off.deeper };
                out.moved_count += 1;
            }
        }
    }
};

/// For the shader, of each layer: what to add to a place in the map, as a part of its side, to have it in
/// the sheet.
pub const Sheet = extern struct {
    shift: [most_layers][4]f32 = @splat(@splat(0)),
    /// And in a quarter that waits: across, down and in depth, each to be taken times the place from the
    /// middle of the window, its depth, and 1.
    turned: [most_layers][bands][3][4]f32 = @splat(@splat(@splat(@splat(0)))),
};

/// A tile that is made where a waiting quarter has it: where the map begins in the sheet for it, in texels, and how
/// much deeper it lies there.
pub const Moved = struct { layer: u8, x: u8, y: u8, shift: [2]i32, deeper: f32 };
/// Moved tiles a frame makes, at most: as many as a turn (`Turns.take`).
pub const most_moved = (most_along * most_along + (most_layers - 1) * (most_along / 2) * (most_along / 2)) / bands;
/// Tiles a frame makes, at most.
pub const most_tiles = bands * most_moved;

/// What one frame makes, and no tile of it twice: of each layer `tiles`, where the map begins at `shift` in the
/// sheet, and those that `moved`.
pub const Frame = struct {
    tiles: [most_layers]Tiles = @splat(.none),
    shift: [most_layers][2]i32 = @splat(.{ 0, 0 }),
    moved: [most_moved]Moved = undefined,
    moved_count: usize = 0,
    /// Of each layer, the tiles made because something moves there, before what entered: that is made as the map
    /// has it now, also in a quarter that waits.
    moved_in: [most_layers]Tiles = @splat(.none),

    pub fn count(self: *const Frame) u64 {
        var out: u64 = self.moved_count;
        for (&self.tiles) |*tiles| out += tiles.count();
        return out;
    }
};

pub const Turns = struct {
    layers: [most_layers]Layer = @splat(.{}),
    turn: u32 = 0,

    /// `layer` is drawn as `map`, a texture of `side` texels cut into `along`
    /// tiles; what lies in `other` of it changed, or null: all of it; and something is `moving` there, or was
    /// when it was drawn before.
    pub fn drew(self: *Turns, layer: usize, map: *const Map, side: u32, along: u32, other: ?[]const Rect, moving: []const Rect) void {
        const own = &self.layers[layer];
        const tiles: i32 = @intCast(along);
        const wide: i32 = @intCast(side / along);
        const left = own.left;
        const before = own.now orelse {
            own.now = .{ .map = map.* };
            own.due.add(.square(along), tiles);
            own.stirs(moving, wide, tiles);
            return;
        };
        const same = std.mem.eql(u8, std.mem.asBytes(&before.map.view_proj), std.mem.asBytes(&map.view_proj));
        own.now = if (same) .{ .map = map.*, .shift = before.shift } else before.next(map, @floatFromInt(side));
        const now = &own.now.?;
        own.stirs(moving, wide, tiles);
        var strips = Region.none;
        shadow_keep.addEntered(&strips, before.window(), now.window());
        for (strips.slice()) |rect| own.entered.add(touched(rect, wide, tiles), tiles);
        if (same) {
            own.due.addAll(&own.entered);
            own.due.addAll(&left);
            own.due.addAll(&own.left);
            for (other orelse &.{map.window}) |rect| if (!rect.isEmpty()) own.due.add(touched(now.shifted(rect), wide, tiles), tiles);
            return;
        }
        for (&own.older) |*older| {
            if (older.* == null) older.* = before;
        }
        own.due.add(.square(along), tiles);
    }

    /// What this frame makes of the first `count` layers, a layer cut into
    /// `along` tiles, taken as made: everything `at_once`, or in turn; of what `view` can ask, or all.
    pub fn take(self: *Turns, count: usize, side: u32, along: *const [most_layers]u32, at_once: bool, view: ?*const asked.View) Frame {
        var out = Frame{};
        const layers = self.layers[0..count];
        var due: u64 = 0;
        var all: u64 = 0;
        var in_view: u64 = 0;
        var turned = false;
        var finished: [most_layers]bool = @splat(false);
        for (layers, along[0..count], 0..) |*layer, tiles, index| {
            all += @as(u64, tiles) * tiles;
            layer.asked = .none;
            if (layer.now) |*now| {
                if (view) |seen| layer.asked = seen.tilesOf(index, now, side, tiles) else layer.asked.add(.square(tiles), @intCast(tiles));
            }
            in_view += layer.asked.count();
        }
        // What moves may cost as much again as a turn; the nearest map comes first.
        var room = all / bands;
        for (layers, along[0..count], 0..) |*layer, tiles, index| {
            var fresh = layer.blank;
            fresh.keep(&layer.asked);
            const late = layer.waitingOf(&fresh, tiles);
            finished[index] = !layer.waits(@floatFromInt(side)) or late > room / 2;
            if (finished[index]) finish(layer, index, &out) else room -= late;
            var owed = layer.due;
            owed.keep(&layer.asked);
            due += owed.count();
            for (&layer.older) |*older| turned = turned or older.* != null;
        }
        const little = at_once or due <= (if (turned) in_view else all) / bands;
        for (layers, along[0..count], 0..) |*layer, tiles, index| {
            const now = if (layer.now) |*now| now else continue;
            out.shift[index] = now.shift;
            defer layer.settle();
            if (finished[index]) continue;
            if (little) {
                finish(layer, index, &out);
                continue;
            }
            room = layer.stir(index, side, tiles, self.turn, room, &out);
            var made = layer.entered;
            const high: i32 = @intCast(tiles / bands);
            const first = @as(i32, @intCast(self.turn)) * high;
            var turn = Tiles.none;
            turn.add(.{ .x0 = 0, .y0 = first, .x1 = @intCast(tiles), .y1 = first + high }, @intCast(tiles));
            for (&made.rows, layer.due.rows, turn.rows) |*to, owed, has_turn| to.* |= owed & has_turn;
            layer.blank.addAll(&made);
            made.remove(&out.moved_in[index]);
            made.keep(&layer.asked);
            out.tiles[index].addAll(&made);
            layer.entered = .none;
            layer.older[self.turn] = null;
            for (layer.due.rows[self.turn * tiles / bands ..][0 .. tiles / bands]) |*owed| owed.* = 0;
            made.addAll(&out.moved_in[index]);
            layer.blank.remove(&made);
            layer.catchUp(index, side, tiles, &made, &out);
            // What was made of the map as it is, and lies where that has it, is due no more.
            for (&layer.older, 0..) |*older, band| if (older.* == null) {
                for (layer.due.rows[band * tiles / bands ..][0 .. tiles / bands], out.tiles[index].rows[band * tiles / bands ..][0 .. tiles / bands]) |*owed, has| owed.* &= ~has;
            };
        }
        if (!little) self.turn = (self.turn + 1) % bands;
        return out;
    }

    /// All that is due of a layer.
    fn finish(layer: *Layer, index: usize, out: *Frame) void {
        if (layer.now == null) return;
        // Whatever entered or moves changed, and is due as well.
        layer.blank.addAll(&layer.due);
        var made = layer.blank;
        made.keep(&layer.asked);
        layer.blank.remove(&made);
        out.tiles[index].addAll(&made);
        layer.due = .none;
        layer.entered = .none;
        layer.older = @splat(null);
        layer.made = true;
    }

    /// Where the first `count` layers lie in the sheet.
    pub fn sheet(self: *const Turns, count: usize, side: u32) Sheet {
        var out = Sheet{};
        const wide: f32 = @floatFromInt(side);
        for (self.layers[0..count], out.shift[0..count], out.turned[0..count]) |*layer, *shift, *turned| {
            const now = if (layer.now) |*now| now else continue;
            for (shift[0..2], now.shift) |*part, texels| part.* = @as(f32, @floatFromInt(@mod(texels, @as(i32, @intCast(side))))) / wide;
            for (turned, &layer.older) |*more, *older| if (older.*) |*laid| {
                more.* = laid.from(now, wide);
            };
        }
        return out;
    }

    /// Whether a quarter waits.
    pub fn waiting(self: *const Turns) bool {
        for (&self.layers) |*layer| for (&layer.older) |*older| if (older.* != null) return true;
        return false;
    }
};

/// The texels of a tile where the `window` has them, for the sheet goes round after `side`.
pub fn placed(tile: [2]i32, wide: i32, window: Rect, side: i32) Rect {
    const half = @divExact(wide, 2);
    const x = window.x0 + @mod(tile[0] * wide + half - window.x0, side) - half;
    const y = window.y0 + @mod(tile[1] * wide + half - window.y0, side) - half;
    return .{ .x0 = x, .y0 = y, .x1 = x + wide, .y1 = y + wide };
}

/// The tiles, `[x0, x1)` by `[y0, y1)`, that `rect`'s texels lie in, of a map
/// `side` tiles of `wide` texels across. The whole map where it would go round.
pub fn touched(rect: Rect, wide: i32, side: i32) Rect {
    var out = Rect{
        .x0 = @divFloor(rect.x0, wide),
        .y0 = @divFloor(rect.y0, wide),
        .x1 = @divFloor(rect.x1 - 1, wide) + 1,
        .y1 = @divFloor(rect.y1 - 1, wide) + 1,
    };
    if (out.x1 - out.x0 >= side) {
        out.x0 = 0;
        out.x1 = side;
    }
    if (out.y1 - out.y0 >= side) {
        out.y0 = 0;
        out.y1 = side;
    }
    return out;
}
