//! **Which finest chunks of a voxel world something may meet** (`voxel_ground_ops.zig`):
//! a box beside something that moves, a line, a region, all in the world's own space.
//! From the lattice, the land's bounds and the edits alone: whatever is built or drawn,
//! the answer is the same.
const std = @import("std");
const planet = @import("../procgen/planet.zig");
const chunk_world = @import("../procgen/chunk_world.zig");
const edits_mod = @import("../procgen/edits.zig");
const field_mod = @import("../procgen/field.zig");
const opening = @import("../terrain/opening.zig");
const physics = @import("../physics/physics.zig");
const Swath = @import("ground_place.zig").Swath;

const ChunkKey = planet.ChunkKey;
const ChunkWorld = planet.ChunkWorld;
const Box = edits_mod.Box;
const Edit = edits_mod.Edit;

/// Where the triangles of a world's finest chunks can be.
pub const Lay = struct {
    world: *const ChunkWorld,
    past: Past,
    /// Everywhere it was ever dug or filled.
    changed: ?Box,

    pub fn of(world: *const ChunkWorld) Lay {
        return .{ .world = world, .past = .of(world), .changed = changedOf(world) };
    }

    /// Where the triangles of the chunk at `key`, or of all in the node there, may be.
    pub fn boxOf(self: *const Lay, key: ChunkKey) Box {
        const box = self.world.chunkBox(key);
        if (self.world.currentSpec().window) |window| if (window.atFace(key)) return grown(box, self.past.face);
        return grown(box, @splat(self.past.inside));
    }

    /// The chunks whose triangles may be between `min` and `max`.
    pub fn about(self: *const Lay, min: [3]f32, max: [3]f32) Span {
        if (self.world.currentSpec().window != null) {
            const wide: Span = .about(self.world, min, max, self.past.face);
            const along = self.world.finestAlong();
            // Only those against a side reach that far.
            if (wide.low[0] == 0 or wide.low[2] == 0 or wide.end[0] == along[0] or wide.end[2] == along[2]) return wide;
        }
        return .about(self.world, min, max, @splat(self.past.inside));
    }

    /// Whether there may be ground in the chunk or the node at `key` at all.
    pub fn mayHold(self: *const Lay, key: ChunkKey) bool {
        const around = grown(self.world.chunkBox(key), @splat(self.world.cellSize(key.level)));
        if (self.world.landMayCross(key, around)) return true;
        const changed = self.changed orelse return false;
        return changed.intersects(around);
    }

    /// The edits that may reach a finest chunk `swath` comes to, in the order of the log.
    pub fn changesIn(self: *const Lay, allocator: std.mem.Allocator, swath: Swath, out: *std.ArrayList(Edit)) error{OutOfMemory}!void {
        out.clearRetainingCapacity();
        const world = self.world;
        // From the swath to the far side of such a chunk, and the cell it reads past that.
        var past = self.past.face;
        for (&past) |*aside| aside.* += world.chunkSize(0) + world.cellSize(0);
        for (world.edits.slice()) |*edit| {
            const box = grown(edit.bounds(world.editReach(0)), past);
            if (swath.meets(box.min, box.max)) try out.append(allocator, edit.*);
        }
    }

    /// `mayHold`, asked of every one of the `changes` there are around (`changesIn`): what none
    /// of them reaches is as it was, and there is no ground inside of what was dug, or filled,
    /// last.
    pub fn holdsGround(self: *const Lay, key: ChunkKey, changes: []const Edit) bool {
        const world = self.world;
        const cell = world.cellSize(key.level);
        const around = grown(world.chunkBox(key), @splat(cell));
        var left = changes.len;
        while (left > 0) {
            left -= 1;
            const edit = &changes[left];
            if (!edit.bounds(world.editReach(0)).intersects(around)) continue;
            if (edit.op == .smooth or !edit.holds(grown(around, @splat(cell)))) return true;
            // Towards the sides of a window the map's own ground comes through.
            const window = world.currentSpec().window orelse return false;
            return window.openness(around.min) < 1 or window.openness(around.max) < 1;
        }
        return world.landMayCross(key, around);
    }
};

/// How far the triangles of a chunk go past its box, metres.
pub const Past = struct {
    /// Those it shares with the chunks beside it end in their first cells.
    inside: f32,
    /// One against a side of a window ends on the map's own samples, and a quad past them
    /// (`chunk_join.zig` → "To the map's own line").
    face: [3]f32,

    fn of(world: *const ChunkWorld) Past {
        // A little more, for what turning a box into its space loses.
        const cell = world.cellSize(0) * 1.0625;
        const window = world.currentSpec().window orelse return .{ .inside = cell, .face = @splat(cell) };
        // The steepest the map is beside one of its sides.
        var rise: f32 = 0;
        const last: i32 = @intCast(window.opening.quads);
        for ([2]i32{ 0, last }, [2]i32{ -1, last + 1 }) |side, out| {
            var at: i32 = -1;
            while (at <= last) : (at += 1) rise = @max(
                rise,
                @abs(window.sampleHeight(side, at) - window.sampleHeight(side, at + 1)),
                @abs(window.sampleHeight(side, at) - window.sampleHeight(out, at)),
                @abs(window.sampleHeight(at, side) - window.sampleHeight(at + 1, side)),
                @abs(window.sampleHeight(at, side) - window.sampleHeight(at, out)),
            );
        }
        const aside = window.step + cell;
        return .{ .inside = cell, .face = .{ aside, cell + 2 * rise + window.step * opening.overlap_depth, aside } };
    }
};

/// `box`, `past` bigger on every side.
pub fn grown(box: Box, past: [3]f32) Box {
    var out = box;
    for (&out.min, &out.max, past) |*low, *high, more| {
        low.* -= more;
        high.* += more;
    }
    return out;
}

/// The box about every edit there is, with what each can change around it.
pub fn changedOf(world: *const ChunkWorld) ?Box {
    var all: ?Box = null;
    for (world.edits.slice()) |*edit| {
        const one = edit.bounds(world.editReach(0));
        if (all) |*box| {
            for (&box.min, &box.max, one.min, one.max) |*low, *high, from, to| {
                low.* = @min(low.*, from);
                high.* = @max(high.*, to);
            }
        } else all = one;
    }
    return all;
}

/// Finest chunks side by side, in the order of their keys.
pub const Span = struct {
    low: [3]u32,
    /// One past the last.
    end: [3]u32,
    at: [3]u32,

    /// Those that a box comes to with `past` around it. What is no place at all has none.
    pub fn about(world: *const ChunkWorld, min: [3]f32, max: [3]f32, past: [3]f32) Span {
        const size = world.chunkSize(0);
        const along = world.finestAlong();
        var self: Span = undefined;
        for (0..3) |axis| {
            const most: f32 = @floatFromInt(along[axis]);
            const first = @floor((min[axis] - past[axis] - world.root_min[axis]) / size);
            const last = @floor((max[axis] + past[axis] - world.root_min[axis]) / size);
            const any = last >= 0 and first < most;
            self.low[axis] = if (any) @intFromFloat(@max(first, 0)) else 0;
            self.end[axis] = if (any) @intFromFloat(@min(last + 1, most)) else 0;
        }
        self.at = self.low;
        return self;
    }

    pub fn count(self: *const Span) u64 {
        var all: u64 = 1;
        for (self.low, self.end) |low, end| all *= end - low;
        return all;
    }

    pub fn has(self: *const Span, key: ChunkKey) bool {
        for ([3]u32{ key.x, key.y, key.z }, self.low, self.end) |at, low, end| if (at < low or at >= end) return false;
        return true;
    }

    pub fn next(self: *Span) ?ChunkKey {
        for (self.at, self.end) |at, end| if (at >= end) return null;
        const key = ChunkKey{ .level = 0, .x = @intCast(self.at[0]), .y = @intCast(self.at[1]), .z = @intCast(self.at[2]) };
        self.at[2] += 1;
        if (self.at[2] < self.end[2]) return key;
        self.at[2] = self.low[2];
        self.at[1] += 1;
        if (self.at[1] < self.end[1]) return key;
        self.at[1] = self.low[1];
        self.at[0] += 1;
        return key;
    }
};

/// A chunk something may meet, and the share of its way at which a line comes to it.
pub const Met = struct {
    key: u64,
    share: f32,
};

/// **The chunks something may meet**, down the octree past what has no ground: on a line
/// the nearest first, but for those side by side, in a region those nearest to its middle.
pub const Near = struct {
    lay: *const Lay,
    /// The line with all that is about it, or the box about the region.
    swath: Swath,
    /// The radius of a ball, null for a box and for a line.
    ball: ?f32 = null,
    line: bool,
    /// The edits around the region, once somebody looked them up (`Lay.changesIn`): what they
    /// left no ground in is passed over from then on.
    changes: ?[]const Edit = null,
    nodes: [8 * (@as(usize, field_mod.max_detail) + 1)]Node = undefined,
    count: usize = 0,

    const Node = struct {
        key: ChunkKey,
        /// The share of the line at which that comes to it, or its metres from the middle.
        away: f32,

        /// The nearest last, which is taken first.
        fn lessThan(_: void, one: Node, other: Node) bool {
            if (one.away != other.away) return one.away > other.away;
            return ChunkKey.lessThan({}, other.key, one.key);
        }
    };

    /// Those on a line. One that goes nowhere comes to none.
    pub fn along(lay: *const Lay, swath: Swath) Near {
        var self = Near{ .lay = lay, .swath = swath, .line = true };
        for (swath.line.along) |way| if (way != 0) self.begin();
        return self;
    }

    /// Those in a region.
    pub fn around(lay: *const Lay, swath: Swath, ball: ?f32) Near {
        var self = Near{ .lay = lay, .swath = swath, .ball = ball, .line = false };
        self.begin();
        return self;
    }

    fn begin(self: *Near) void {
        self.nodes[0] = .{ .key = .{ .level = self.lay.world.currentSpec().detail, .x = 0, .y = 0, .z = 0 }, .away = 0 };
        self.count = @intFromBool(self.swath.isFinite());
    }

    /// The next one, or null when there is none left that `question` still looks at.
    pub fn next(self: *Near, question: *const physics.Question) ?Met {
        while (self.count > 0) {
            self.count -= 1;
            const node = self.nodes[self.count];
            const share = if (self.line) node.away else 0;
            if (question.past(share)) continue;
            if (self.changes) |changes| if (!self.lay.holdsGround(node.key, changes)) continue;
            if (node.key.level == 0) return .{ .key = node.key.pack(), .share = share };
            const first = self.count;
            for (0..8) |index| {
                const key = node.key.child(@intCast(index));
                if (self.lay.world.currentSpec().window) |window| if (window.outside(key)) continue;
                const box = self.lay.boxOf(key);
                const enters = self.swath.enters(box.min, box.max) orelse continue;
                const away = if (self.line) enters else chunk_world.distanceToBox(self.swath.line.from, box);
                if (self.ball) |radius| if (away > radius) continue;
                if (!self.lay.mayHold(key)) continue;
                self.nodes[self.count] = .{ .key = key, .away = away };
                self.count += 1;
            }
            std.sort.insertion(Node, self.nodes[first..self.count], {}, Node.lessThan);
        }
        return null;
    }
};

test {
    _ = @import("ground_chunks_tests.zig");
}
