//! **Where the light in the fog is another because something moved in it**
//! (docs/RENDERING.md → "Steady without trails"). A cell of the fog remembers
//! many frames while the camera rests, and the shaft of a door that opens came
//! in for as long. So behind what moved, and only there, it remembers a few:
//! `kept_at` in `shaders/air_sum.wgsl` asks for each cell whether one of these
//! boxes stands between it and the light. A mill whose shadow no cell lies in
//! costs the picture nothing, nor does a sun that turns all day.
//!
//! A few frames are grainier than many, so it is for light that comes and goes
//! and not for good. What goes round and round, or keeps moving without ever
//! leaving the place it began in (a mill, the arm of a crane), counts as
//! standing still after a second or two, and what sets out again and again (a
//! machine, a door in a hurry) from its fourth time on. It is known for three
//! seconds after it last moved, over a cut of the camera too, and only then is
//! it a new one. A table that is made anew (a game that rolls back, a texture
//! that arrives) changes none of that: each finds its caster again.
//!
//! The cells ask about a few boxes, and a hall may be full of people. Each
//! caster that moves has a place of its own here, found by its row in the table
//! of casters (`shadow_casters.zig`), and those are asked about that cover the
//! most light: large ones, and near ones, whose shadow can be seen, and first of
//! all one that has only just begun to move, as a door does. One that was asked
//! about stays until another is worth clearly more, and one that stands between
//! many lamps leaves room for the next. What finds no room is remembered as if
//! it stood still.
//!
//! Nothing is written down unless a fog asked of late (`Moves.listen`).
const std = @import("std");
const math = @import("../math/vec.zig");
const culling = @import("culling.zig");
const shadow = @import("shadow_system.zig");
const GpuLight = @import("../scene/light/light.zig").GpuLight;
const Entity = @import("../ecs/sparse_set.zig").Entity;

const Allocator = std.mem.Allocator;
const Box = culling.Box;

/// Pairs of a box and a light that every cell asks about.
pub const most = 8;
/// Lights whose shadows are looked at.
const most_lights = 32;
/// How many are looked at for those pairs: more only where the largest throw
/// their shadows out of the picture.
const most_looks = 256;
/// Frames a box counts for at least after it moved; at most twice as many. Two
/// of `moving_memory` in environment/air.zig, after which an eighth of what was
/// there before is left.
pub const held_frames = 20;
/// Frames of moving where it already was, and nowhere else, after which one
/// counts as standing still.
pub const round_frames = 60;
/// Frames of moving after which one does that never left the place it began in:
/// longer than a door takes.
pub const busy_frames = 120;
/// Times that one may set out before it does: a door that is opened, closed and
/// opened again. A machine that stops and goes sets out for ever.
pub const most_starts = 3;
/// Frames for which one is known after it last moved.
pub const known_frames = 180;
/// Frames after which nothing is written down any more if no fog asks.
const listened_frames = 120;
/// So many times as much another has to cover to take a place.
const clearly_more = 1.5;
/// So many times as much counts one in the first `round_frames` of its way: a car covers a door many times over.
const newly = 16;

/// `AirMove` in `shaders/air.wgsl`: a box; the way to the sun with .w 0, or
/// where a lamp is with 1.
pub const GpuMove = extern struct {
    low: [4]f32,
    high: [4]f32,
    light: [4]f32,
};

const no_row = std.math.maxInt(u32);

/// Whose a row is, whatever its number: the entity's first, its second and so on.
pub const Owner = struct { entity: Entity, part: u32 };

/// One that moves.
const Place = struct {
    /// Whose it is; none when that caster went, or jumped somewhere else.
    row: u32,
    /// Whose row it is, while the table that has it is made anew.
    waits: ?Owner = null,
    /// All of where it was in the spell of frames it last moved in, and in the
    /// one before that.
    now: Box,
    before: ?Box = null,
    spell: u32,
    /// All of where it ever was, and for how many frames it moved since that
    /// last grew.
    ever: Box,
    round: u32 = 0,
    /// Where it began, whether it was ever clear of that, and for how many frames
    /// it moved: short stops count, and frames in which nobody could tell.
    first: Box,
    left: bool = false,
    busy: u32 = 0,
    /// How often it set out, each time after it had stood still for a spell.
    starts: u32 = 1,
    /// The frames it was made in, set out in and last moved in.
    made: u32,
    set_out: u32,
    last: u32,
    /// The frame in which it was suddenly somewhere else. It begins anew there
    /// with its next move, unless everything jumped (`Moves.cut`).
    jumped: ?u32 = null,
    /// The cells ask about it.
    asked: bool = false,

    fn at(row: u32, box: Box, clock: u32) Place {
        return .{ .row = row, .now = box, .spell = clock / held_frames, .ever = box, .first = box, .made = clock, .set_out = clock, .last = clock -% 1 };
    }

    /// It is, or was, in `box` in the frame `clock`.
    fn was(self: *Place, box: Box, clock: u32) void {
        if (self.jumped) |frame| if (frame != clock) {
            const starts = self.starts +| 1;
            self.* = .{ .row = self.row, .now = self.now, .before = self.before, .spell = self.spell, .ever = self.now, .first = self.now, .starts = starts, .made = self.made, .set_out = clock, .last = clock -% 1, .asked = self.asked };
        };
        const spell = clock / held_frames;
        if (self.spell != spell) {
            self.before = if (self.spell +% 1 == spell) self.now else null;
            self.now = box;
            self.spell = spell;
        } else self.now = around(self.now, box);
        if (self.last != clock) {
            var frames = clock -% self.last;
            if (frames > held_frames) {
                self.set_out = clock;
                self.starts +|= 1;
                frames = 1;
            }
            self.last = clock;
            self.busy +|= frames;
            self.round +|= frames;
        }
        if (!touch(box, self.first)) self.left = true;
        const ever = around(self.ever, box);
        if (sizeOf(ever) <= sizeOf(self.ever) * 1.02) return;
        self.ever = ever;
        self.round = 0;
    }

    /// Where it was of late; null when that is too long ago.
    fn whole(self: *const Place, clock: u32) ?Box {
        const spell = clock / held_frames;
        if (self.spell == spell) return if (self.before) |before| around(self.now, before) else self.now;
        return if (self.spell +% 1 == spell) self.now else null;
    }

    /// It goes on, but the light it moves in is none that comes in by a door.
    pub fn rests(self: *const Place) bool {
        if (self.jumped != null) return self.starts >= most_starts;
        return self.starts > most_starts or self.round > round_frames or (self.busy > busy_frames and !self.left);
    }

    /// Everything jumped, the camera with it: this one stands in `box` now, and goes on as it did.
    fn carried(self: *Place, box: Box, clock: u32) void {
        self.now = box;
        self.before = null;
        self.spell = clock / held_frames;
        self.ever = box;
        self.first = box;
        self.jumped = null;
    }
};

pub const Moves = struct {
    places: std.ArrayList(Place) = .empty,
    /// The place of each row, one more than its number; 0 for none.
    of_row: std.ArrayList(u32) = .empty,
    /// Room to choose in, for each place.
    order: std.ArrayList(Ranked) = .empty,
    clock: u32 = 0,
    /// Frames for which it still writes down what moves.
    listening: u32 = 0,

    pub fn deinit(self: *Moves, allocator: Allocator) void {
        self.places.deinit(allocator);
        self.of_row.deinit(allocator);
        self.order.deinit(allocator);
        self.* = undefined;
    }

    /// A fog asks: what moves from the next frame on is written down.
    pub fn listen(self: *Moves) void {
        self.listening = listened_frames;
    }

    /// Nothing is known to have moved, and the rows are others.
    pub fn forget(self: *Moves) void {
        self.places.clearRetainingCapacity();
        self.of_row.clearRetainingCapacity();
    }

    /// The table is made anew, and its rows will be others: each place waits for the caster whose it is, which
    /// `owners.ownerOf(row)` names.
    pub fn wait(self: *Moves, owners: anytype) void {
        for (self.places.items) |*place| {
            if (place.row == no_row) continue;
            place.waits = owners.ownerOf(place.row);
            place.row = no_row;
        }
        self.of_row.clearRetainingCapacity();
    }

    /// The table is there again: `owners.rowOf(owner)` is the row of each, null for one that went meanwhile.
    pub fn goOn(self: *Moves, allocator: Allocator, owners: anytype) void {
        for (self.places.items, 1..) |*place, number| {
            const owner = place.waits orelse continue;
            place.waits = null;
            const row = owners.rowOf(owner) orelse continue;
            self.reach(allocator, row) catch continue;
            if (self.of_row.items[row] != 0) continue;
            self.of_row.items[row] = @intCast(number);
            place.row = row;
        }
    }

    /// The caster of `row` is in `box` in a table made anew: somewhere else than before, it jumped.
    pub fn standsAnew(self: *Moves, allocator: Allocator, row: u32, box: Box) void {
        if (row >= self.of_row.items.len or self.of_row.items[row] == 0) return;
        const before = self.places.items[self.of_row.items[row] - 1].now;
        if (!touch(before, box)) self.moved(allocator, row, before, box);
    }

    /// One more frame.
    pub fn next(self: *Moves) void {
        self.clock +%= 1;
        self.listening -|= 1;
        if (self.listening == 0) return self.forget();
        if (self.clock % held_frames != 0) return;
        var index = self.places.items.len;
        while (index > 0) {
            index -= 1;
            const place = &self.places.items[index];
            // One that has no caster any more is only where the light was.
            const known: u32 = if (place.row == no_row and place.waits == null) 2 * held_frames else known_frames;
            if (self.clock -% place.last > known) self.drop(index);
        }
    }

    /// The caster of `row` was in `from` and is in `to`, the same twice for one that came. Without memory it is
    /// remembered as if it stood still.
    pub fn moved(self: *Moves, allocator: Allocator, row: u32, from: Box, to: Box) void {
        if (self.listening == 0 or !hasEnd(from) or !hasEnd(to)) return;
        const place = self.placeOf(allocator, row, from) catch return;
        place.was(from, self.clock);
        if (touch(from, to)) return place.was(to, self.clock);
        // It jumped: what lies between has the light it had.
        var there = place.*;
        there.row = no_row;
        place.now = to;
        place.before = null;
        place.jumped = self.clock;
        self.append(allocator, there) catch {};
    }

    /// Whether the caster of `row` has a place here.
    pub fn knows(self: *const Moves, row: u32) bool {
        return row < self.of_row.items.len and self.of_row.items[row] != 0;
    }

    /// The caster of `row` was in `box` and throws no shadow any more.
    pub fn gone(self: *Moves, allocator: Allocator, row: u32, box: Box) void {
        self.moved(allocator, row, box, box);
        if (row >= self.of_row.items.len or self.of_row.items[row] == 0) return;
        self.places.items[self.of_row.items[row] - 1].row = no_row;
        self.of_row.items[row] = 0;
    }

    /// The camera is somewhere else, so the fog remembers nothing, and what is new in this frame alone has no
    /// light to give back. Where the origin of the world moved each caster jumped, and none of them moves for it.
    pub fn cut(self: *Moves) void {
        var index = self.places.items.len;
        while (index > 0) {
            index -= 1;
            const place = &self.places.items[index];
            const jumped = place.jumped == self.clock;
            if (place.made == self.clock or (place.row == no_row and place.waits == null and place.last == self.clock)) {
                self.drop(index);
            } else if (jumped) place.carried(place.now, self.clock);
        }
    }

    fn reach(self: *Moves, allocator: Allocator, row: u32) Allocator.Error!void {
        if (row >= self.of_row.items.len) try self.of_row.appendNTimes(allocator, 0, row + 1 - self.of_row.items.len);
    }

    fn placeOf(self: *Moves, allocator: Allocator, row: u32, box: Box) Allocator.Error!*Place {
        try self.reach(allocator, row);
        if (self.of_row.items[row] == 0) {
            try self.append(allocator, .at(row, box, self.clock));
            self.of_row.items[row] = @intCast(self.places.items.len);
        }
        return &self.places.items[self.of_row.items[row] - 1];
    }

    fn append(self: *Moves, allocator: Allocator, place: Place) Allocator.Error!void {
        try self.order.ensureTotalCapacity(allocator, self.places.items.len + 1);
        try self.places.append(allocator, place);
    }

    fn drop(self: *Moves, index: usize) void {
        const row = self.places.swapRemove(index).row;
        if (row != no_row) self.of_row.items[row] = 0;
        if (index == self.places.items.len) return;
        const other = self.places.items[index].row;
        if (other != no_row) self.of_row.items[other] = @intCast(index + 1);
    }

    /// Each place with every light of `lights` whose shadow it may throw where the view `view_proj` from `eye`
    /// sees it, those that cover the most first and the sun before the lamps: how many were written.
    pub fn behind(self: *Moves, lights: []const GpuLight, view_proj: math.Mat, eye: [3]f32, out: *[most]GpuMove) usize {
        const order = &self.order;
        order.clearRetainingCapacity();
        for (self.places.items, 0..) |*place, index| {
            defer place.asked = false;
            if (place.rests()) continue;
            const box = place.whole(self.clock) orelse continue;
            const stays: f32 = if (place.asked) clearly_more else 1;
            const new: f32 = if (self.clock -% place.set_out <= round_frames) newly else 1;
            const covers = coversOf(box, eye) * stays * new;
            order.appendAssumeCapacity(.{ .place = @intCast(index), .covers = covers, .worth = covers });
        }
        if (order.items.len == 0) return 0;
        const sight = culling.Sight.of(view_proj);
        var casting: [most_lights]struct { light: *const GpuLight, from: [4]f32, seen: culling.Volume } = undefined;
        var cast: usize = 0;
        for ([_]bool{ true, false }) |suns| for (lights) |*light| {
            if ((light.dir_w == 0) != suns or !shadow.castsShadows(light.*) or cast == most_lights) continue;
            const from: [4]f32 = if (suns) .{ -light.dir_x, -light.dir_y, -light.dir_z, 0 } else .{ light.pos_x, light.pos_y, light.pos_z, 1 };
            casting[cast] = .{ .light = light, .from = from, .seen = culling.castersInto(&sight, from, 0.5) };
            cast += 1;
        };
        var heap = order.items;
        var parent = heap.len / 2;
        while (parent > 0) {
            parent -= 1;
            Ranked.sink(heap, parent);
        }
        var count: usize = 0;
        for (0..most_looks) |_| {
            if (count == most or heap.len == 0) break;
            const first = &heap[0];
            const place = &self.places.items[first.place];
            const box = place.whole(self.clock).?;
            const found = for (casting[first.light..cast], first.light..) |*one, index| {
                if (one.from[3] == 1 and !culling.sphereIntersectsBox(.{ .center = one.from[0..3].*, .radius = one.light.pos_w }, box)) continue;
                if (one.seen.intersects(box)) break index;
            } else null;
            if (found) |index| {
                place.asked = true;
                out[count] = .{
                    .low = .{ box.min[0], box.min[1], box.min[2], 0 },
                    .high = .{ box.max[0], box.max[1], box.max[2], 0 },
                    .light = casting[index].from,
                };
                count += 1;
                // Its next light after those of others that cover half of it, a third and so on.
                first.pairs += 1;
                first.light = @intCast(index + 1);
                first.worth = first.covers / @as(f32, @floatFromInt(first.pairs + 1));
            }
            if (found == null or first.light >= cast) {
                heap[0] = heap[heap.len - 1];
                heap = heap[0 .. heap.len - 1];
            }
            Ranked.sink(heap, 0);
        }
        return count;
    }
};

/// A place that may be asked about, in a heap with the one of the most worth on top.
const Ranked = struct {
    place: u32,
    /// How many of its lights are asked about, and the next to look at.
    pairs: u32 = 0,
    light: u32 = 0,
    covers: f32,
    worth: f32,

    fn before(one: *const Ranked, other: *const Ranked) bool {
        return one.worth > other.worth or (one.worth == other.worth and one.place < other.place);
    }

    fn sink(heap: []Ranked, from: usize) void {
        var at = from;
        while (2 * at + 1 < heap.len) {
            var child = 2 * at + 1;
            if (child + 1 < heap.len and heap[child + 1].before(&heap[child])) child += 1;
            if (!heap[child].before(&heap[at])) return;
            std.mem.swap(Ranked, &heap[child], &heap[at]);
            at = child;
        }
    }
};

/// How much light `box` covers, seen from `eye`: a door in the far wall is more than a cup on the table.
fn coversOf(box: Box, eye: [3]f32) f32 {
    var squared: f32 = 0;
    var sides: [3]f32 = undefined;
    for (eye, box.min, box.max, &sides) |at, low, high, *side| {
        const off = @max(low - at, at - high, 0);
        squared += off * off;
        side.* = high - low;
    }
    const area = sides[0] * sides[1] + sides[1] * sides[2] + sides[2] * sides[0];
    return area * @sqrt(area) / (20 + @sqrt(squared));
}

/// The sum of its sides: a flat box has one too.
fn sizeOf(box: Box) f32 {
    return box.max[0] - box.min[0] + box.max[1] - box.min[1] + box.max[2] - box.min[2];
}

fn hasEnd(box: Box) bool {
    for (box.min, box.max) |low, high| if (!(low <= high and high - low < std.math.inf(f32))) return false;
    return true;
}

fn around(left: Box, right: Box) Box {
    var out = left;
    for (0..3) |axis| {
        out.min[axis] = @min(left.min[axis], right.min[axis]);
        out.max[axis] = @max(left.max[axis], right.max[axis]);
    }
    return out;
}

fn touch(left: Box, right: Box) bool {
    for (0..3) |axis| if (left.min[axis] > right.max[axis] or right.min[axis] > left.max[axis]) return false;
    return true;
}

test {
    _ = @import("air_moves_tests.zig");
}
