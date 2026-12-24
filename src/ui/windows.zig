//! **Where a player put a window** (docs/UI.md -> "Windows a player arranges"): how far it
//! is from where its file has it, how big it was made, and what taking hold of it and
//! dragging does to that. Everything is in pixels at 1080p.
//!
//! Drawn by `window_layout.zig`, worked by `window_input.zig`, kept for the player by
//! `ops/window_ops.zig`.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;
const null_entity = sparse_set.null_entity;

/// A place is written down in steps of this much, which a file says in few digits.
const step: f32 = 0.25;

/// Where a window is, against what its file says.
pub const Place = struct {
    /// From where its corner would be.
    offset: [2]f32 = .{ 0, 0 },
    /// What it was made; 0 is what its file says.
    size: [2]f32 = .{ 0, 0 },
    is_locked: bool = false,

    /// Nobody has touched it.
    pub fn isAsWritten(self: *const Place) bool {
        return std.meta.eql(self.*, Place{});
    }

    /// The same in the steps it is kept in, with nothing in it that no file could say.
    pub fn rounded(self: Place) Place {
        var out = self;
        for ([_]*[2]f32{ &out.offset, &out.size }) |pair| for (pair) |*number| {
            number.* = if (std.math.isFinite(number.*)) std.math.clamp(@round(number.* / step) * step, -65536, 65536) + 0 else 0;
        };
        for (&out.size) |*number| number.* = @max(number.*, 0);
        return out;
    }
};

/// A corner and a size.
pub const Box = struct {
    at: [2]f32,
    size: [2]f32,

    fn far(self: *const Box, axis: usize) f32 {
        return self.at[axis] + self.size[axis];
    }
};

/// What of a window a hand has: its near (−1) or far (1) edge each way; 0 and 0 is the
/// whole of it.
pub const Grip = struct {
    x: i8 = 0,
    y: i8 = 0,

    pub fn isWhole(self: Grip) bool {
        return self.x == 0 and self.y == 0;
    }

    fn along(self: Grip, axis: usize) i8 {
        return if (axis == 0) self.x else self.y;
    }
};

/// What a window may be made and where it may be put.
pub const Limits = struct {
    least: [2]f32 = .{ 0, 0 },
    /// 0 is as big as the room.
    most: [2]f32 = .{ 0, 0 },
    /// The screen.
    room: [2]f32,

    fn sized(self: *const Limits, axis: usize, wanted: f32) f32 {
        const most = if (self.most[axis] > 0) @min(self.most[axis], self.room[axis]) else self.room[axis];
        return @max(@min(wanted, most), @min(self.least[axis], most));
    }
};

/// The box of a window that its file would put at `own`. One nobody touched is there to
/// the last bit; any other is wholly on the screen, also when that is smaller or of another
/// shape than the one it was put on.
pub fn boxOf(own: Box, place: Place, limits: *const Limits) Box {
    if (place.offset[0] == 0 and place.offset[1] == 0 and place.size[0] == 0 and place.size[1] == 0) return own;
    var out = own;
    for (0..2) |axis| {
        if (place.size[axis] > 0) out.size[axis] = limits.sized(axis, place.size[axis]);
        out.at[axis] += place.offset[axis];
    }
    return inside(out, limits);
}

/// On the screen; of one that is bigger than that, its top left corner with its bar.
fn inside(box: Box, limits: *const Limits) Box {
    var out = box;
    for (0..2) |axis| out.at[axis] = @max(@min(out.at[axis], limits.room[axis] - out.size[axis]), 0);
    return out;
}

/// The place that puts the window of `own` into `box`. What was not resized keeps the size
/// its file says, and goes with it when the file is edited.
pub fn placeOf(own: Box, box: Box, before: Place, grip: Grip) Place {
    var out = before;
    for (0..2) |axis| {
        out.offset[axis] = box.at[axis] - own.at[axis];
        if (grip.along(axis) != 0) out.size[axis] = box.size[axis];
    }
    return out.rounded();
}

/// **What dragging makes of it**: `from` is the box it was when it was taken, `by` how far
/// the hand went since. An edge that comes within `snap` of the screen's or of another
/// window's stands at that.
pub fn dragged(from: Box, grip: Grip, by: [2]f32, limits: *const Limits, others: []const Box, snap: f32) Box {
    var out = from;
    if (grip.isWhole()) {
        for (0..2) |axis| out.at[axis] += by[axis];
        const near = out;
        for (0..2) |axis| {
            const low = snapping(near, axis, near.at[axis], limits, others, snap);
            const high = snapping(near, axis, near.far(axis), limits, others, snap);
            if (@abs(low orelse snap + 1) <= @abs(high orelse snap + 1)) {
                out.at[axis] += low orelse 0;
            } else {
                out.at[axis] += high orelse 0;
            }
        }
        return inside(out, limits);
    }
    for (0..2) |axis| {
        const way = grip.along(axis);
        if (way == 0) continue;
        const edge = (if (way > 0) from.far(axis) else from.at[axis]) + by[axis];
        const held = edge + (snapping(from, axis, edge, limits, others, snap) orelse 0);
        // The other edge stays where it is.
        const edge_now = std.math.clamp(held, 0, @max(limits.room[axis], 0));
        const size = limits.sized(axis, if (way > 0) edge_now - from.at[axis] else from.far(axis) - edge_now);
        if (way < 0) out.at[axis] = from.far(axis) - size;
        out.size[axis] = size;
    }
    return out;
}

/// How far an edge of `box` at `edge` is from one it is to stand at; null when there is
/// none that near.
fn snapping(box: Box, axis: usize, edge: f32, limits: *const Limits, others: []const Box, snap: f32) ?f32 {
    if (!(snap > 0)) return null;
    var best: ?f32 = null;
    for ([_]f32{ 0, limits.room[axis] }) |line| nearer(&best, line - edge, snap);
    const across = 1 - axis;
    for (others) |*other| {
        // Only one it stands beside or over: the edge of a window at the other end of
        // the screen is no edge here.
        if (box.at[across] > other.far(across) + snap or box.far(across) < other.at[across] - snap) continue;
        nearer(&best, other.at[axis] - edge, snap);
        nearer(&best, other.far(axis) - edge, snap);
    }
    return best;
}

fn nearer(best: *?f32, away: f32, snap: f32) void {
    if (@abs(away) > snap) return;
    if (best.*) |found| if (@abs(found) <= @abs(away)) return;
    best.* = away;
}

/// A window in somebody's hand.
pub const Held = struct {
    entity: Entity,
    grip: Grip = .{},
    /// A pad or the keys have it, until accept or back.
    by_keys: bool = false,
    /// Where the pointer took it, in the screen's pixels, and its box and place then.
    from: [2]f32 = .{ 0, 0 },
    box: Box,
    before: Place,
    /// The pointer has gone far enough to mean it.
    is_going: bool = false,
    /// How far a pad has moved it, and how much bigger it made it.
    moved: [2]f32 = .{ 0, 0 },
    grown: [2]f32 = .{ 0, 0 },
};

/// An edge or a corner that lights up: the pointer is where it can be taken.
pub const Edge = struct {
    entity: Entity = null_entity,
    grip: Grip = .{},
};

/// The windows of one screen, as its player has them.
pub const Windows = struct {
    places: std.AutoArrayHashMapUnmanaged(Entity, Place) = .empty,
    /// Where the file has each, as the last layout found it: what a place counts from.
    own: std.AutoArrayHashMapUnmanaged(Entity, Box) = .empty,
    /// Those that were pressed, the last one last: over the others.
    raised: std.ArrayList(Entity) = .empty,
    held: ?Held = null,
    edge: Edge = .{},
    /// One whose place is to be kept for the player.
    changed: Entity = null_entity,
    /// Its cross was pressed: the screen goes.
    closes: bool = false,
    /// The title pressed last, and at which frame of the screen's clock.
    pressed: Entity = null_entity,
    pressed_at: u32 = 0,

    pub fn deinit(self: *Windows, allocator: Allocator) void {
        self.places.deinit(allocator);
        self.own.deinit(allocator);
        self.raised.deinit(allocator);
        self.* = undefined;
    }

    /// The widgets are other ones now (`View.follow`): `other` says which one an old one
    /// is, or null_entity for none.
    pub fn follow(self: *Windows, allocator: Allocator, worlds: anytype) void {
        var places: std.AutoArrayHashMapUnmanaged(Entity, Place) = .empty;
        for (self.places.keys(), self.places.values()) |old, place| {
            const now = worlds.other(old);
            if (now != null_entity) places.put(allocator, now, place) catch break;
        }
        self.places.deinit(allocator);
        self.places = places;
        var kept: usize = 0;
        for (self.raised.items) |old| {
            const now = worlds.other(old);
            if (now == null_entity) continue;
            self.raised.items[kept] = now;
            kept += 1;
        }
        self.raised.shrinkRetainingCapacity(kept);
        self.own.clearRetainingCapacity();
        self.held = null;
        self.edge = .{};
        self.changed = null_entity;
        self.pressed = null_entity;
    }

    pub fn placeOf(self: *const Windows, entity: Entity) Place {
        return self.places.get(entity) orelse .{};
    }

    /// Put one somewhere; one that is where its file has it is not kept.
    pub fn put(self: *Windows, allocator: Allocator, entity: Entity, place: Place) error{OutOfMemory}!void {
        if (place.isAsWritten()) {
            _ = self.places.orderedRemove(entity);
        } else {
            try self.places.put(allocator, entity, place);
        }
    }

    /// Over the others of its screen. False when it was already.
    pub fn raise(self: *Windows, allocator: Allocator, entity: Entity) error{OutOfMemory}!bool {
        const raised = self.raised.items;
        if (raised.len != 0 and raised[raised.len - 1] == entity) return false;
        if (std.mem.indexOfScalar(Entity, raised, entity)) |index| _ = self.raised.orderedRemove(index);
        try self.raised.append(allocator, entity);
        return true;
    }

    /// How far up one is: 0 for one that was never pressed.
    pub fn heightOf(self: *const Windows, entity: Entity) usize {
        return if (std.mem.indexOfScalar(Entity, self.raised.items, entity)) |index| index + 1 else 0;
    }

    /// Nobody has hold of one any more. `keeps` is whether it stays where it is now.
    pub fn letGo(self: *Windows, allocator: Allocator, keeps: bool) void {
        const held = self.held orelse return;
        self.held = null;
        if (keeps) {
            if (!std.meta.eql(self.placeOf(held.entity), held.before)) self.changed = held.entity;
            return;
        }
        // (It was there before: putting it back needs no memory.)
        self.put(allocator, held.entity, held.before) catch {};
    }
};

test {
    _ = @import("windows_tests.zig");
}
