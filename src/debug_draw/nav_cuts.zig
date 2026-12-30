//! **The walkable ground cut to its slopes**, for the `nav_mesh` debug layer
//! (docs/NAVIGATION.md → "Seeing it"): the pieces each tile is drawn in, where
//! they are on the mesh. From where it is seen is none of their business, so
//! they stay while the camera moves.
//!
//! To cut a hill takes thousands of looks at the ground. A tile is cut again
//! when it is another one, or is so much nearer or farther that it should be
//! finer or coarser. A picture may be given so many looks and no more: what is
//! still uncut then waits for the next one.
const std = @import("std");
const mesh_mod = @import("../nav/mesh.zig");
const tile_mod = @import("../nav/tile.zig");
const search = @import("../nav/search.zig");
const Settings = @import("../nav/settings.zig").Settings;

const Mesh = mesh_mod.Mesh;
const Ref = mesh_mod.Ref;
const Allocator = std.mem.Allocator;

/// Looks at the ground for one picture of an editor.
pub const looks_a_frame = 8192;
/// Metres to the eye up to which the ground is cut as fine as it ever is.
const finest_within: f32 = 60;
/// Metres the ground may leave a piece by there before the piece is cut.
const smooth: f32 = 0.06;
/// How often a piece is cut at most.
const most_cuts = 5;

/// How coarse the ground is cut `away` metres from the eye: with every two
/// steps it may leave a piece by twice as much.
fn stepAt(away: f32) u8 {
    const growth = @min(@max(1, away / finest_within), 1 << 20);
    return @intFromFloat(@floor(2 * @log2(growth * 1.1)));
}

/// Metres the ground may leave a piece by at a step.
fn leavesAt(step: u8) f32 {
    return smooth * @exp2(@as(f32, @floatFromInt(step)) / 2);
}

/// The steps a tile is cut for: its own, and at the border to each tile beside
/// it the finer one of the two, so that both have the same pieces there.
const Steps = struct { own: u8, borders: [4]u8 };

/// A triangle of the ground.
pub const Piece = struct { corners: [3][3]f32, area: u8 };

/// A part of a polygon's side.
pub const Line = struct {
    from: [3]f32,
    to: [3]f32,
    item: u16,
    edge: u8,
    /// Whether the ground ends there, or another polygon begins.
    ends: bool = false,
};

/// One tile.
pub const Cut = struct {
    /// The step this picture wants; none is coarser than all.
    wanted: u8 = none,
    /// What `Slot.digest` was, and the steps; null for one that was never cut.
    digest: u64 = 0,
    steps: ?Steps = null,
    pieces: std.ArrayList(Piece) = .empty,
    lines: std.ArrayList(Line) = .empty,
    /// How many of `lines` are where the ground ends, as of `Cuts.turn`.
    ends: usize = 0,
    turn: u64 = 0,

    const none = std.math.maxInt(u8);
};

pub const Cuts = struct {
    allocator: Allocator,
    /// By the number of the tile's slot.
    list: std.ArrayList(Cut) = .empty,
    /// The mesh they were cut from, and which one that is of all so far.
    settings: ?Settings = null,
    digest: u64 = 0,
    revision: u64 = 0,
    turn: u64 = 0,
    /// Looks left for this picture, and whether they were too few.
    left: usize = 0,
    behind: bool = false,
    /// Looks at the ground so far.
    looks: u64 = 0,

    pub fn init(allocator: Allocator) Cuts {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Cuts) void {
        for (self.list.items) |*cut| {
            cut.pieces.deinit(self.allocator);
            cut.lines.deinit(self.allocator);
        }
        self.list.deinit(self.allocator);
    }

    /// The next picture is of `mesh`, for `looks` looks at most. Say `want` for
    /// every tile in it before the first `of`.
    pub fn begin(self: *Cuts, mesh: *const Mesh, looks: usize) Allocator.Error!void {
        self.left = looks;
        self.behind = false;
        const same = if (self.settings) |*settings| std.meta.eql(settings.*, mesh.settings) else false;
        for (self.list.items) |*cut| {
            cut.wanted = Cut.none;
            if (!same) cut.steps = null;
        }
        if (!same or self.digest != mesh.digest or self.revision != mesh.revision) self.turn += 1;
        self.settings = mesh.settings;
        self.digest = mesh.digest;
        self.revision = mesh.revision;
        const more = mesh.slots.items.len -| self.list.items.len;
        try self.list.appendNTimes(self.allocator, .{}, more);
    }

    /// The tile in a slot is `away` metres from the eye.
    pub fn want(self: *Cuts, slot: u32, away: f32) void {
        self.list.items[slot].wanted = stepAt(away);
    }

    /// The tile in a slot, as it is wanted. With no looks left it is as it was
    /// cut before, or null when it was another tile then.
    pub fn of(self: *Cuts, mesh: *const Mesh, slot: u32) Allocator.Error!?*const Cut {
        const cut = &self.list.items[slot];
        const tile = &mesh.slots.items[slot];
        var steps: Steps = .{ .own = cut.wanted, .borders = @splat(cut.wanted) };
        for (&steps.borders, tile.beside) |*border, beside| {
            if (beside < self.list.items.len) border.* = @min(border.*, self.list.items[beside].wanted);
        }
        const known = cut.steps != null and cut.digest == tile.digest;
        if (!known or !std.meta.eql(cut.steps.?, steps)) {
            if (self.left > 0) {
                try self.make(mesh, slot, steps, cut);
            } else {
                self.behind = true;
                if (!known) return null;
            }
        }
        // Where the ground ends is a matter of the tiles beside it too.
        if (cut.turn != self.turn) {
            cut.ends = 0;
            for (cut.lines.items, 0..) |*line, at| {
                const before = if (at > 0) &cut.lines.items[at - 1] else null;
                line.ends = if (before != null and before.?.item == line.item and before.?.edge == line.edge) before.?.ends else mesh.endsAt(refOf(mesh, slot, line.item), line.edge);
                cut.ends += @intFromBool(line.ends);
            }
            cut.turn = self.turn;
        }
        return cut;
    }

    fn make(self: *Cuts, mesh: *const Mesh, slot: u32, steps: Steps, cut: *Cut) Allocator.Error!void {
        cut.steps = null;
        cut.turn = 0;
        cut.pieces.clearRetainingCapacity();
        cut.lines.clearRetainingCapacity();
        const tile = &mesh.slots.items[slot].tile;
        for (tile.polygons, 0..) |*polygon, item| {
            const cutter: Cutter = .{
                .cuts = self,
                .cut = cut,
                .mesh = mesh,
                .ref = refOf(mesh, slot, @intCast(item)),
                .area = polygon.area,
                .leaves = leavesAt(steps.own),
            };
            var buffer: [tile_mod.max_corners][3]f32 = undefined;
            const corners = mesh.cornersOf(cutter.ref, &buffer);
            if (corners.len < 3) continue;
            const times: u32 = if (mesh.isLevel(cutter.ref)) 0 else most_cuts;
            var sides: [tile_mod.max_corners]Cutter.Corner = undefined;
            for (corners, sides[0..corners.len], polygon.sides[0..corners.len]) |corner, *side, border| {
                side.* = .{ .at = corner, .leaves = if (border == tile_mod.inland) cutter.leaves else leavesAt(steps.borders[border]) };
            }
            const last = corners.len - 1;
            for (sides[1..last], sides[2..corners.len], 1..) |one, other, at| try cutter.piece(.{
                if (at == 1) sides[0] else cutter.inner(corners[0]),
                one,
                if (at + 1 == last) other else cutter.inner(other.at),
            }, times);
            for (sides[0..corners.len], 0..) |side, edge| try cutter.along(side, corners[polygon.next(edge)], @intCast(edge), times);
        }
        cut.digest = mesh.slots.items[slot].digest;
        cut.steps = steps;
    }
};

fn refOf(mesh: *const Mesh, slot: u32, item: u16) Ref {
    return .{ .item = item, .slot = @intCast(slot), .salt = mesh.slots.items[slot].salt };
}

/// One polygon being cut.
const Cutter = struct {
    cuts: *Cuts,
    cut: *Cut,
    mesh: *const Mesh,
    ref: Ref,
    area: u8,
    /// Metres the ground may leave a piece by.
    leaves: f32,

    /// A corner, and how far the ground may leave the side from it to the next.
    const Corner = struct { at: [3]f32, leaves: f32 };

    /// A corner that a side inside of the polygon begins at.
    fn inner(self: *const Cutter, at: [3]f32) Corner {
        return .{ .at = at, .leaves = self.leaves };
    }

    /// A triangle of the ground, cut where the ground leaves it. Whether a side
    /// is cut is a matter of that side alone: pieces that share one always meet.
    fn piece(self: *const Cutter, corners: [3]Corner, times: u32) Allocator.Error!void {
        var halves: [3]?Corner = @splat(null);
        if (times > 0) for (&halves, corners, [3]Corner{ corners[1], corners[2], corners[0] }) |*half, from, to| {
            if (self.bend(from.at, to.at, from.leaves)) |middle| half.* = .{ .at = middle, .leaves = from.leaves };
        };
        var cut: u32 = 0;
        for (halves) |half| cut += @intFromBool(half != null);
        // Turned so that the sides that are cut come first.
        const turn: usize = switch (cut) {
            1 => if (halves[0] != null) 0 else if (halves[1] != null) 1 else 2,
            2 => if (halves[2] == null) 0 else if (halves[0] == null) 1 else 2,
            else => 0,
        };
        const first = corners[turn];
        const second = corners[(turn + 1) % 3];
        const third = corners[(turn + 2) % 3];
        const one = halves[turn];
        const two = halves[(turn + 1) % 3];
        const three = halves[(turn + 2) % 3];
        const pieces: []const [3]Corner = switch (cut) {
            0 => if (times == 0) &.{} else if (self.hump(corners)) |middle| &.{ .{ first, self.inner(second.at), middle }, .{ second, self.inner(third.at), middle }, .{ third, self.inner(first.at), middle } } else &.{},
            1 => &.{ .{ first, self.inner(one.?.at), third }, .{ one.?, second, self.inner(third.at) } },
            2 => &.{ .{ one.?, second, self.inner(two.?.at) }, .{ first, self.inner(one.?.at), self.inner(two.?.at) }, .{ self.inner(first.at), two.?, third } },
            else => &.{ .{ first, self.inner(one.?.at), three.? }, .{ one.?, second, self.inner(two.?.at) }, .{ self.inner(three.?.at), two.?, third }, .{ self.inner(one.?.at), self.inner(two.?.at), self.inner(three.?.at) } },
        };
        if (pieces.len == 0) return self.cut.pieces.append(self.cuts.allocator, .{ .corners = .{ first.at, second.at, third.at }, .area = self.area });
        for (pieces) |smaller| try self.piece(smaller, times - 1);
    }

    /// One side of the polygon.
    fn along(self: *const Cutter, one: Corner, two: [3]f32, edge: u8, times: u32) Allocator.Error!void {
        if (times > 0) if (self.bend(one.at, two, one.leaves)) |middle| {
            try self.along(one, middle, edge, times - 1);
            return self.along(.{ .at = middle, .leaves = one.leaves }, two, edge, times - 1);
        };
        try self.cut.lines.append(self.cuts.allocator, .{ .from = one.at, .to = two, .item = self.ref.item, .edge = edge });
    }

    /// The ground halfway between two of its points, when it is not where a
    /// straight line from one to the other has it.
    fn bend(self: *const Cutter, one: [3]f32, two: [3]f32, most: f32) ?[3]f32 {
        if (search.flatDistance(one, two) < self.mesh.settings.cell * 4) return null;
        var middle: [3]f32 = undefined;
        var leaves = false;
        for ([3]f32{ 0.25, 0.75, 0.5 }) |share| {
            var line: [3]f32 = undefined;
            for (&line, one, two) |*to, from, other| to.* = from * (1 - share) + other * share;
            middle = self.look(line) orelse return null;
            if (@abs(middle[1] - line[1]) > most) leaves = true;
        }
        return if (leaves) middle else null;
    }

    /// The ground in the middle of a triangle whose sides lie on it, when the middle does not.
    fn hump(self: *const Cutter, corners: [3]Corner) ?Corner {
        if (search.flatDistance(corners[0].at, corners[1].at) < self.mesh.settings.cell * 4) return null;
        var line: [3]f32 = undefined;
        for (&line, corners[0].at, corners[1].at, corners[2].at) |*to, one, two, three| to.* = (one + two + three) / 3;
        const middle = self.look(line) orelse return null;
        return if (@abs(middle[1] - line[1]) > self.leaves) self.inner(middle) else null;
    }

    fn look(self: *const Cutter, place: [3]f32) ?[3]f32 {
        self.cuts.looks += 1;
        self.cuts.left -|= 1;
        return self.mesh.closestIn(self.ref, place);
    }
};
