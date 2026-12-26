//! **Which blocks of the sun's map are made this frame, and where they lie**
//! (`air_blocks.zig`). Those of what little was drawn, at once. Where much was,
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
//! holds is made at once, however much is due, and everything is where the sun
//! was turned too far to go on: the first frame, a sun that is set.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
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

    /// Where it has `point`, in texels from the first corner, and how deep.
    fn placeOf(self: *const Map, point: math.Vec, side: f32) [3]f32 {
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
const Laid = struct {
    map: Map,
    /// Texels of the map to texels of the sheet.
    shift: [2]i32 = .{ 0, 0 },

    fn window(self: *const Laid) Rect {
        return self.shifted(self.map.window);
    }

    fn shifted(self: *const Laid, rect: Rect) Rect {
        return .{ .x0 = rect.x0 + self.shift[0], .y0 = rect.y0 + self.shift[1], .x1 = rect.x1 + self.shift[0], .y1 = rect.y1 + self.shift[1] };
    }

    /// `map` laid so that the middle of its window stays where this one has it.
    fn next(self: *const Laid, map: *const Map, side: f32) Laid {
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

    /// Whether blocks of this map still tell what is where `now` is asked.
    fn serves(self: *const Laid, now: *const Laid, side: f32) bool {
        // A camera that walks moves the last digits of both.
        if (!std.math.approxEqRel(f32, self.map.texel, now.map.texel, 0.01) or !std.math.approxEqRel(f32, self.map.depth, now.map.depth, 0.01)) return false;
        const back = zm.inverse(now.map.view_proj);
        for ([_][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 }, .{ 0.5, 0.5, -reach }, .{ 0.5, 0.5, reach } }) |at| {
            const point = now.map.pointOf(back, at[0], at[1], at[2], side);
            const there = self.map.placeOf(point, side);
            const here = now.map.placeOf(point, side);
            for (0..2) |axis| {
                const off = there[axis] - here[axis] + @as(f32, @floatFromInt(self.shift[axis] - now.shift[axis]));
                if (!(@abs(off) <= @max(most_off / now.map.texel, most_texels_off))) return false;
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
    /// Tiles of the sheet drawn since they were made, quarter by quarter.
    due: [bands]Region = @splat(.none),
    /// Those of a place the window did not hold before: what is in them is of
    /// somewhere else altogether, and never waits.
    entered: [bands]Region = @splat(.none),

    fn waits(self: *const Layer, side: f32) bool {
        const now = if (self.now) |*now| now else return true;
        if (!self.made) return false;
        for (&self.older) |*older| if (older.*) |*laid| if (!laid.serves(now, side)) return false;
        return true;
    }

    /// The tiles of `rect` of the sheet, which may go round, are added to `list` in the quarters they lie in.
    fn owe(list: *[bands]Region, texels: Rect, wide: i32, along: i32) void {
        if (texels.isEmpty()) return;
        const high = @divExact(along, bands);
        const rect = touched(texels, wide, along);
        var row = rect.y0;
        while (row < rect.y1) {
            const at = @mod(row, along);
            const rows = @min(rect.y1 - row, high - @mod(at, high));
            list[@intCast(@divFloor(at, high))].add(.{ .x0 = rect.x0, .y0 = at, .x1 = rect.x1, .y1 = at + rows });
            row += rows;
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

/// Tiles of a layer to make, and where the map begins in the sheet, in texels.
pub const Part = struct { layer: u32, tiles: Rect, shift: [2]i32 };
/// The parts one frame makes, at most.
pub const most_parts = most_layers * 2 * bands * Region.most;
pub const Parts = struct {
    parts: [most_parts]Part = undefined,
    count: usize = 0,

    fn add(self: *Parts, layer: usize, shift: [2]i32, region: *Region) void {
        for (region.slice()) |rect| if (!rect.isEmpty()) {
            self.parts[self.count] = .{ .layer = @intCast(layer), .tiles = rect, .shift = shift };
            self.count += 1;
        };
        region.* = .none;
    }
};

pub const Turns = struct {
    layers: [most_layers]Layer = @splat(.{}),
    turn: u32 = 0,

    /// `layer` is drawn as `map`, a texture of `side` texels cut into `along`
    /// tiles; `drawn` of it anew, or null: all of it.
    pub fn drew(self: *Turns, layer: usize, map: *const Map, side: u32, along: u32, drawn: ?*const Region) void {
        const own = &self.layers[layer];
        const tiles: i32 = @intCast(along);
        const wide: i32 = @intCast(side / along);
        const before = own.now orelse {
            own.now = .{ .map = map.* };
            own.due = whole(tiles);
            return;
        };
        const same = std.mem.eql(u8, std.mem.asBytes(&before.map.view_proj), std.mem.asBytes(&map.view_proj));
        own.now = if (same) .{ .map = map.*, .shift = before.shift } else before.next(map, @floatFromInt(side));
        const now = &own.now.?;
        var strips = Region.none;
        shadow_keep.addEntered(&strips, before.window(), now.window());
        for (strips.slice()) |rect| Layer.owe(&own.entered, rect, wide, tiles);
        if (same) {
            const region = if (drawn) |region| region.* else Region.of(map.window);
            for (region.slice()) |rect| if (!rect.isEmpty()) Layer.owe(&own.due, now.shifted(rect), wide, tiles);
            return;
        }
        for (&own.older) |*older| {
            if (older.* == null) older.* = before;
        }
        own.due = whole(tiles);
    }

    /// All of a layer's tiles, quarter by quarter.
    pub fn whole(along: i32) [bands]Region {
        const high = @divExact(along, bands);
        var out: [bands]Region = undefined;
        for (&out, 0..) |*due, band| {
            const first = @as(i32, @intCast(band)) * high;
            due.* = .of(.{ .x0 = 0, .y0 = first, .x1 = along, .y1 = first + high });
        }
        return out;
    }

    /// What this frame makes of the first `count` layers, a layer cut into
    /// `along` tiles, taken as made: everything `at_once`, or in turn.
    pub fn take(self: *Turns, count: usize, side: u32, along: *const [most_layers]u32, at_once: bool) Parts {
        var out = Parts{};
        const layers = self.layers[0..count];
        var due: u64 = 0;
        var all: u64 = 0;
        for (layers, along[0..count], 0..) |*layer, tiles, index| {
            all += @as(u64, tiles) * tiles;
            if (!layer.waits(@floatFromInt(side))) finish(layer, index, &out);
            for (&layer.due) |*region| due += region.area();
        }
        const little = at_once or due <= all / bands;
        for (layers, 0..) |*layer, index| {
            const now = if (layer.now) |*now| now else continue;
            if (little) {
                finish(layer, index, &out);
                continue;
            }
            layer.entered[self.turn] = if (layer.older[self.turn] == null) layer.entered[self.turn] else .none;
            for (&layer.entered) |*region| out.add(index, now.shift, region);
            out.add(index, now.shift, &layer.due[self.turn]);
            layer.older[self.turn] = null;
        }
        if (!little) self.turn = (self.turn + 1) % bands;
        return out;
    }

    /// All that is due of a layer.
    fn finish(layer: *Layer, index: usize, out: *Parts) void {
        const now = if (layer.now) |*now| now else return;
        // Whatever entered was drawn, and is due as well.
        layer.entered = @splat(.none);
        for (&layer.due) |*region| out.add(index, now.shift, region);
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
