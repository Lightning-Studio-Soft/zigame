//! **What stands in the water pushes it** (docs/RENDERING.md → "Wading"): a leg, a
//! belly, a crate, each a round-ended rod or a box, seen as how much water it
//! takes the place of in every cell of the ripples (`ripples.zig`). Where it takes
//! more than a step ago the water rises, where it takes less the water falls in:
//! a wave in front of a shin, a hollow behind it, a ring round a foot that comes
//! down, and nothing at all from one that stands.
//!
//! A character's parts are one shape here: a shin inside of a thigh takes the
//! place of the same water once.
const std = @import("std");
const ripples = @import("ripples.zig");

const Field = ripples.Field;
const side = ripples.side;

/// The most parts one body has (`physics/skeleton_body.zig`'s).
pub const most_limbs = 32;
/// Water that far down moves a third as much of the surface, metres.
const felt_depth: f32 = 0.35;
/// How much of what is pushed away stands up as a wave.
const pushed: f32 = 0.55;
/// Metres of water pushed aside each second in one cell from which it froths, and
/// from which it is thrown into the air.
const froths_at: f32 = 2.2;
pub const splashes_at: f32 = 4.5;
/// How much harder than a push of the same speed a blow from above is.
const struck: f32 = 2.6;
/// A part that went farther than this in one step was put there, not moved,
/// metres a second.
const most_speed: f32 = 60;
/// The most cells of one step that throw water.
pub const most_thrown = 48;

/// One part of what wades, in the water's own frame, its heights over the water
/// as it is lifted there now.
pub const Limb = struct {
    shape: enum { rod, box } = .rod,
    /// The middles of a rod's round ends. A box's middle is `from`.
    from: [3]f32 = @splat(0),
    to: [3]f32 = @splat(0),
    radius: f32 = 0,
    /// A box's ways along, each of length one, and half its size along them.
    ways: [3][3]f32 = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    half: [3]f32 = @splat(0),

    pub fn ball(at: [3]f32, radius: f32) Limb {
        return .{ .from = at, .to = at, .radius = radius };
    }

    pub fn rod(from: [3]f32, to: [3]f32, radius: f32) Limb {
        return .{ .from = from, .to = to, .radius = radius };
    }

    /// How far it reaches from its middle along each of the water's ways.
    fn reach(self: *const Limb, axis: usize) f32 {
        return switch (self.shape) {
            .rod => @abs(self.to[axis] - self.from[axis]) * 0.5 + self.radius,
            .box => @abs(self.ways[0][axis]) * self.half[0] + @abs(self.ways[1][axis]) * self.half[1] + @abs(self.ways[2][axis]) * self.half[2],
        };
    }

    pub fn middle(self: *const Limb) [3]f32 {
        if (self.shape == .box) return self.from;
        return .{ (self.from[0] + self.to[0]) * 0.5, (self.from[1] + self.to[1]) * 0.5, (self.from[2] + self.to[2]) * 0.5 };
    }

    pub fn lowest(self: *const Limb) f32 {
        return self.middle()[1] - self.reach(1);
    }

    pub fn highest(self: *const Limb) f32 {
        return self.middle()[1] + self.reach(1);
    }

    /// The lowest place on it: what runs off it falls from there.
    pub fn lowestPlace(self: *const Limb) [3]f32 {
        var out = if (self.shape == .rod and self.to[1] < self.from[1]) self.to else self.from;
        out[1] = self.lowest();
        return out;
    }

    /// Whether the surface feels it: part of it is in the water, and near the top.
    pub fn isFelt(self: *const Limb) bool {
        return self.lowest() < 0 and self.highest() > -4 * felt_depth;
    }

    fn isWhole(self: *const Limb) bool {
        var sum: f32 = self.radius;
        for (self.from, self.to, self.half) |from, to, half| sum += from + to + half;
        for (self.ways) |way| sum += way[0] + way[1] + way[2];
        return std.math.isFinite(sum);
    }

    /// From where to where a straight line up through `(x, z)` is inside of it,
    /// or null. `soft` is half a cell: an edge that lies across one takes part of
    /// it, so a box that glides does not jump from cell to cell.
    fn inside(self: *const Limb, x: f32, z: f32, soft: f32) ?[2]f32 {
        return switch (self.shape) {
            .rod => self.insideRod(x, z, soft),
            .box => self.insideBox(x, z, soft),
        };
    }

    fn insideRod(self: *const Limb, x: f32, z: f32, soft: f32) ?[2]f32 {
        // One finger is finer than the cells: as thick as one, or it is in none.
        const radius = @max(self.radius, soft * 2.4);
        const along = [3]f32{ self.to[0] - self.from[0], self.to[1] - self.from[1], self.to[2] - self.from[2] };
        const flat = along[0] * along[0] + along[2] * along[2];
        const wide = radius + soft;
        const nearest = if (flat > 1e-9) ((x - self.from[0]) * along[0] + (z - self.from[2]) * along[2]) / flat else 0;
        const spread = if (flat > 1e-9) @min(wide / @sqrt(flat), 1) else 1;
        var low: f32 = std.math.inf(f32);
        var high: f32 = -std.math.inf(f32);
        var beside: f32 = wide * wide;
        for ([_]f32{ -1, -0.5, 0, 0.5, 1 }) |off| {
            const share = std.math.clamp(std.math.clamp(nearest, 0, 1) + off * spread, 0, 1);
            const aside = [2]f32{ self.from[0] + along[0] * share - x, self.from[2] + along[2] * share - z };
            const off_square = aside[0] * aside[0] + aside[1] * aside[1];
            beside = @min(beside, off_square);
            const left = wide * wide - off_square;
            if (left <= 0) continue;
            const over = self.from[1] + along[1] * share;
            low = @min(low, over - @sqrt(left));
            high = @max(high, over + @sqrt(left));
        }
        if (!(low < high)) return null;
        return covered(low, high, (wide - @sqrt(beside)) / (2 * soft));
    }

    fn insideBox(self: *const Limb, x: f32, z: f32, soft: f32) ?[2]f32 {
        const off = [3]f32{ x - self.from[0], -self.from[1], z - self.from[2] };
        var low: f32 = -std.math.inf(f32);
        var high: f32 = std.math.inf(f32);
        for (self.ways, self.half) |way, half| {
            const at = off[0] * way[0] + off[1] * way[1] + off[2] * way[2];
            const wide = half + soft;
            if (@abs(way[1]) < 1e-5) {
                if (@abs(at) >= wide) return null;
                continue;
            }
            const one = (-wide - at) / way[1];
            const other = (wide - at) / way[1];
            low = @max(low, @min(one, other));
            high = @min(high, @max(one, other));
        }
        if (!(low < high) or !std.math.isFinite(low + high)) return null;
        // How much of the cell it covers, where its steep sides cross the cell.
        const half_way = (low + high) * 0.5;
        var cover: f32 = 1;
        for (self.ways, self.half) |way, half| {
            if (@abs(way[1]) > 0.7) continue;
            const at = off[0] * way[0] + (off[1] + half_way) * way[1] + off[2] * way[2];
            cover = @min(cover, (half + soft - @abs(at)) / (2 * soft));
        }
        return covered(low, high, cover);
    }

    /// What is in the water of one that fills only `cover` of a cell, 0 to 1: that
    /// much less of it, from the surface down.
    fn covered(low: f32, high: f32, cover: f32) [2]f32 {
        if (low >= 0) return .{ low, high };
        const top = @min(high, 0);
        return .{ top - (top - low) * std.math.clamp(cover, 0, 1), high };
    }
};

/// Water that is thrown up from one cell.
pub const Thrown = struct {
    /// Where, in the water's own frame.
    at: [2]f32,
    /// The way out from what threw it, of length one or none.
    out: [2]f32,
    /// Metres of water pushed aside there each second.
    push: f32,
};

/// What one body did to the water in one step.
pub const Stirred = struct {
    /// How hard it pushed the water at its hardest (`Thrown.push`).
    hardest: f32 = 0,
    /// Every cell where the water was pushed hard enough to be thrown, summed: how
    /// much is, whatever the size of a cell. Square metres times push.
    splash: f32 = 0,
    count: usize = 0,
    /// Some of those cells, spread evenly over them.
    thrown: [most_thrown]Thrown = undefined,

    pub fn list(self: *const Stirred) []const Thrown {
        return self.thrown[0..self.count];
    }
};

/// The highest and the lowest of a body in each cell.
const Columns = struct {
    low: [ripples.count]f32,
    high: [ripples.count]f32,
};

/// A piece of the square, cells, the last ones not in it.
const Region = struct {
    from: [2]usize = .{ side, side },
    to: [2]usize = .{ 0, 0 },

    fn isEmpty(self: *const Region) bool {
        return self.from[0] >= self.to[0] or self.from[1] >= self.to[1];
    }

    fn include(self: *Region, other: Region) void {
        if (other.isEmpty()) return;
        for (0..2) |axis| {
            self.from[axis] = @min(self.from[axis], other.from[axis]);
            self.to[axis] = @max(self.to[axis], other.to[axis]);
        }
    }
};

/// Room to draw one body in, twice: as it was and as it is. A large one: keep it.
pub const Stirrer = struct {
    before: Columns = undefined,
    now: Columns = undefined,
    /// How fast what came down from the air in this step hit each cell, metres a second.
    blow: [ripples.count]f32 = undefined,

    /// Push `field` by a body that was `before` and is `now`, `dt` seconds later:
    /// the same parts in the same order. `strength` is `Water.ripples`.
    pub fn stir(self: *Stirrer, field: *Field, before: []const Limb, now: []const Limb, strength: f32, dt: f32) Stirred {
        var out: Stirred = .{};
        if (before.len != now.len or now.len == 0 or !(dt > 0)) return out;
        var region: Region = .{};
        for (before, now) |*old, *new| {
            if (!old.isWhole() or !new.isWhole()) return out;
            const was = old.middle();
            const is = new.middle();
            var far: f32 = 0;
            for (was, is) |from, to| far += (to - from) * (to - from);
            if (@sqrt(far) > most_speed * dt) return out;
            if (old.isFelt()) region.include(regionOf(field, old));
            if (new.isFelt()) region.include(regionOf(field, new));
        }
        if (region.isEmpty()) return out;
        for (region.from[1]..region.to[1]) |row| {
            @memset(self.blow[row * side + region.from[0] .. row * side + region.to[0]], 0);
            inline for (.{ &self.before, &self.now }) |columns| {
                @memset(columns.low[row * side + region.from[0] .. row * side + region.to[0]], std.math.inf(f32));
                @memset(columns.high[row * side + region.from[0] .. row * side + region.to[0]], -std.math.inf(f32));
            }
        }
        for (before) |*limb| draw(field, limb, &self.before);
        for (now) |*limb| draw(field, limb, &self.now);
        for (before, now) |*old, *new| {
            if (old.lowest() >= 0 and new.isFelt()) strike(field, new, (old.lowest() - new.lowest()) / dt, &self.blow);
        }
        self.push(field, region, strength, dt, &out);
        return out;
    }

    fn push(self: *const Stirrer, field: *Field, region: Region, strength: f32, dt: f32, out: *Stirred) void {
        var touched = false;
        var seen: usize = 0;
        for (region.from[1]..region.to[1]) |row| for (region.from[0]..region.to[0]) |column| {
            const at = row * side + column;
            const new = taken(self.now.low[at], self.now.high[at]);
            const old = taken(self.before.low[at], self.before.high[at]);
            const more = new - old;
            // One that stands moves nothing, whatever the last digit says.
            if (@abs(more) < 1e-5) continue;
            touched = true;
            field.height[at] = std.math.clamp(field.height[at] + pushed * strength * more, -ripples.most_height, ripples.most_height);
            var rate = @abs(more) / dt;
            // What comes down from the air hits it: as hard as that is fast, however
            // little of it is in the water yet.
            if (more > 0) rate = @max(rate, struck * self.blow[at]);
            out.hardest = @max(out.hardest, rate);
            field.foam[at] = @min(field.foam[at] + @max(rate - froths_at, 0) * 0.9 * strength * dt, 1.2);
            if (rate < splashes_at or more < 0) continue;
            out.splash += (rate - splashes_at) * field.cell * field.cell;
            // A sample of them that stays even however many there are: the n-th
            // takes the place of one of those before it.
            const place = if (seen < most_thrown) seen else seen *% 2654435761 % (seen + 1);
            seen += 1;
            if (place >= most_thrown) continue;
            out.thrown[place] = .{ .at = field.middleOf(column, row), .out = self.outward(region, column, row), .push = rate };
            out.count = @min(seen, most_thrown);
        };
        if (touched) field.wake();
    }

    /// The way the body gets thinner from a cell: out of it, at its edge.
    fn outward(self: *const Stirrer, region: Region, column: usize, row: usize) [2]f32 {
        const left = if (column > region.from[0]) self.takenAt(column - 1, row) else 0;
        const right = if (column + 1 < region.to[0]) self.takenAt(column + 1, row) else 0;
        const behind = if (row > region.from[1]) self.takenAt(column, row - 1) else 0;
        const ahead = if (row + 1 < region.to[1]) self.takenAt(column, row + 1) else 0;
        const way = [2]f32{ left - right, behind - ahead };
        const long = @sqrt(way[0] * way[0] + way[1] * way[1]);
        return if (long > 1e-5) .{ way[0] / long, way[1] / long } else .{ 0, 0 };
    }

    fn takenAt(self: *const Stirrer, column: usize, row: usize) f32 {
        return taken(self.now.low[row * side + column], self.now.high[row * side + column]);
    }
};

/// How much water of a column a body from `low` to `high` takes the place of, as
/// the surface feels it: what is deep moves it less. Metres, `felt_depth` at most.
fn taken(low: f32, high: f32) f32 {
    if (!(low < 0) or !(low < high)) return 0;
    return felt_depth * (@exp(@min(high, 0) / felt_depth) - @exp(low / felt_depth));
}

/// The cells `limb` can be in.
fn regionOf(field: *const Field, limb: *const Limb) Region {
    const middle = limb.middle();
    const from = field.start();
    var out: Region = undefined;
    for ([2]usize{ 0, 2 }, 0..) |axis, lane| {
        const wide = limb.reach(axis) + 2 * field.cell;
        const edge: f32 = @floatFromInt(side - 1);
        const low = (middle[axis] - wide - from[lane]) / field.cell;
        const high = (middle[axis] + wide - from[lane]) / field.cell;
        if (!(high > 1) or !(low < edge)) return .{};
        out.from[lane] = @intFromFloat(@max(@floor(low), 1));
        out.to[lane] = @intFromFloat(@min(@ceil(high), edge));
    }
    return out;
}

fn draw(field: *const Field, limb: *const Limb, columns: *Columns) void {
    if (!limb.isFelt()) return;
    const region = regionOf(field, limb);
    if (region.isEmpty()) return;
    for (region.from[1]..region.to[1]) |row| for (region.from[0]..region.to[0]) |column| {
        const place = field.middleOf(column, row);
        const reach = limb.inside(place[0], place[1], field.cell * 0.5) orelse continue;
        const at = row * side + column;
        columns.low[at] = @min(columns.low[at], reach[0]);
        columns.high[at] = @max(columns.high[at], reach[1]);
    };
}

fn strike(field: *const Field, limb: *const Limb, speed: f32, blow: *[ripples.count]f32) void {
    const region = regionOf(field, limb);
    if (region.isEmpty()) return;
    for (region.from[1]..region.to[1]) |row| for (region.from[0]..region.to[0]) |column| {
        const place = field.middleOf(column, row);
        if (limb.inside(place[0], place[1], field.cell * 0.5) == null) continue;
        const at = row * side + column;
        blow[at] = @max(blow[at], speed);
    };
}

test {
    _ = @import("wading_tests.zig");
}
