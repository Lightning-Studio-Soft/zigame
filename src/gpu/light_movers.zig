//! **Who is on their way** (docs/RENDERING.md → "The picture of the light"): the boxes of what goes from one place to another near
//! the camera, and which way. The probes stand in rows, and a surface that stands is lit by those before it: by the nearest row alone for
//! three quarters of the way to the next. For who walks nearly all the light between two rows came within five centimetres so, in one
//! picture. Their surfaces are lit by the rows on both sides of them, along their way (`PROBE_LIFT_GOING` in light_probes.wgsl), and
//! one gives way to the other evenly. Whose a surface is it is told by their limbs: who stands beside them, or the wall they brush, is lit
//! as before.
//!
//! It comes and goes bit by bit: who stops has the light of who has always stood there, three seconds later. A picture that takes no time, a
//! still or a photo, is told of nobody.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const matrix_parts = @import("../math/matrix_parts.zig");
const Box = @import("trace_bvh.zig").Box;

const Movers = @This();

/// So many a picture is told of: those nearest to the camera.
pub const most = 16;
/// And so many are followed. A character is a dozen of them, one for each limb.
pub const most_known = 192;
/// Farther off nobody sees a row of probes go by, in metres.
const farthest = 24;
/// From this on somebody goes, in metres a second. Slower than that a row's light takes fifteen pictures to come, as it is; and who
/// stands and breathes is no faster.
const slowest = 0.2;
/// Their pace is the mean over about so many seconds. Longer, and who sets off has walked past a row before anybody knows of it.
const paced_over = 0.05;
/// How far somebody goes until all of it holds, in metres: sooner than they are past a row, but not all at once, and who only shifts their
/// weight has next to nothing of it.
const begins_within = 0.075;
/// Seconds until none of it does. Where the light of who walks and of who stands is not the same, it goes from one to the other while
/// nothing moves, so slowly that nobody sees it; and who goes on again soon still has the first.
const ends_in = 3;
/// Farther than this in one picture nobody walks: they were put there, or the world's origin moved. In metres.
const a_leap = 1.5;
/// How far beyond the boxes that rays meet a character's skin and clothes go, in metres.
const margin = 0.1;

/// `ProbeMover` in light_movers.wgsl.
pub const Mover = extern struct {
    /// .xyz the middle of its box in the world, and half its size. .w its first limb, and the one after its last.
    middle: [4]f32,
    half: [4]f32,
    /// .xyz the way it goes, or came from, as long as the share of it that holds: 1 for who is well on their way.
    way: [4]f32,

    /// Its box as rays meet it.
    pub fn boxOf(self: *const Mover) Box {
        var box: Box = undefined;
        for (&box.min, &box.max, self.middle[0..3], self.half[0..3]) |*low, *high, at, side| {
            low.* = at - side + margin;
            high.* = at + side - margin;
        }
        return box;
    }
};

/// `ProbeLimb` in light_movers.wgsl: a limb as it lies, in a box that is turned with it. The box around that is mostly air for a pole on
/// somebody's shoulder.
pub const Limb = extern struct {
    /// .xyz the middle in the world.
    middle: [4]f32,
    /// How it is turned, a quaternion.
    turn: [4]f32,
    /// .xyz half its size.
    half: [4]f32,

    /// What fills `bounds` in a thing at `matrix`.
    pub fn of(bounds: *const Box, matrix: math.Mat) Limb {
        const parts = matrix_parts.of(matrix);
        var limb = Limb{ .middle = undefined, .turn = parts.turn, .half = @splat(0) };
        var middle = math.vec4(0, 0, 0, 1);
        inline for (0..3) |axis| {
            middle[axis] = (bounds.min[axis] + bounds.max[axis]) / 2;
            limb.half[axis] = (bounds.max[axis] - bounds.min[axis]) / 2 * @abs(parts.size[axis]);
        }
        limb.middle = zm.mul(middle, matrix);
        return limb;
    }
};

/// One of the things rays meet that don't stand still, as `TraceScene.bodyOf` tells of it.
pub const Body = struct {
    at: [3]f32,
    /// Where it was in the picture before it moved the last time.
    from: [3]f32,
    box: Box,
    limb: Limb,
    moves: bool,
    /// It hasn't moved since it was put there.
    fresh: bool,
};

const Known = struct {
    id: u32,
    at: [3]f32,
    box: Box,
    limb: Limb,
    /// Metres a second, over the last time.
    pace: [3]f32 = @splat(0),
    way: [3]f32 = @splat(0),

    /// They were at `from` until `passed` seconds ago.
    fn goOn(self: *Known, from: [3]f32, moves: bool, passed: f32) void {
        const step = apart(self.at, from);
        // Put there, they go on as they did.
        if (step <= a_leap) self.pace = paceOf(self.pace, from, self.at, passed);
        const goes = moves and lengthOf(self.pace) >= slowest;
        self.way = wayOf(self.way, if (goes) self.pace else null, if (!goes) passed / ends_in else if (step <= a_leap) step / begins_within else 0);
    }
};

known: [most_known]Known = undefined,
known_count: usize = 0,
told: [most]Mover = undefined,
told_count: usize = 0,
told_limbs: [most_known]Limb = undefined,
limbs_count: usize = 0,
/// `TraceScene.clock` when it was last looked at.
clock: ?u32 = null,

/// Those a picture is told of.
pub fn all(self: *const Movers) []const Mover {
    return self.told[0..self.told_count];
}

/// And their limbs.
pub fn limbs(self: *const Movers) []const Limb {
    return self.told_limbs[0..self.limbs_count];
}

pub fn forget(self: *Movers) void {
    self.known_count = 0;
    self.told_count = 0;
    self.limbs_count = 0;
    self.clock = null;
}

/// Look at who has gone where in `scene`, a `TraceScene`, since the last time, seen from `eye`.
pub fn follow(self: *Movers, scene: anytype, eye: [3]f32) void {
    const passed: f32 = if (self.clock) |before| @as(f32, @floatFromInt(@min(scene.clock -% before, 100))) / 1000 else 0;
    self.clock = scene.clock;
    if (passed > 0) self.goOn(scene, passed);
    for (scene.loose.items) |id| {
        const body = scene.bodyOf(id) orelse continue;
        if (!body.moves or body.fresh) continue;
        // They stand by how far off they are since the last time: with room for no more, the last one makes way for one who is nearer.
        const full = self.known_count == most_known;
        if (offFrom(&body.box, eye) >= if (full) offFrom(&self.known[most_known - 1].box, eye) else farthest) continue;
        if (self.knows(id) or !scene.isSomebody(id)) continue;
        if (!full) self.known_count += 1;
        const one = &self.known[self.known_count - 1];
        one.* = .{ .id = id, .at = body.at, .box = body.box, .limb = body.limb };
        // In their first picture already: a row they set off right before is past in the next.
        if (passed == 0) continue;
        one.goOn(body.from, true, passed);
    }
    self.tell(eye);
}

fn knows(self: *const Movers, id: u32) bool {
    for (self.known[0..self.known_count]) |*one| if (one.id == id) return true;
    return false;
}

/// Where those that are known have got to in `passed` seconds.
fn goOn(self: *Movers, scene: anytype, passed: f32) void {
    var kept: usize = 0;
    for (self.known[0..self.known_count]) |before| {
        const body = scene.bodyOf(before.id) orelse continue;
        // The number of who is gone may be another thing's by now.
        if (body.fresh or !scene.isSomebody(before.id)) continue;
        var one = before;
        one.at = body.at;
        one.goOn(before.at, body.moves, passed);
        one.box = body.box;
        one.limb = body.limb;
        if (!body.moves and lengthOf(one.way) == 0) continue;
        self.known[kept] = one;
        kept += 1;
    }
    self.known_count = kept;
}

fn paceOf(pace: [3]f32, from: [3]f32, to: [3]f32, passed: f32) [3]f32 {
    const step = [3]f32{ to[0] - from[0], to[1] - from[1], to[2] - from[2] };
    const new = 1 - @exp(-passed / paced_over);
    var now = pace;
    for (&now, step) |*lane, by| lane.* += (by / passed - lane.*) * new;
    return now;
}

/// Their way, no more than `most_now` nearer to that of `pace`, or to none.
fn wayOf(way: [3]f32, pace: ?[3]f32, most_now: f32) [3]f32 {
    var to: [3]f32 = @splat(0);
    if (pace) |goes| {
        // To and fro is one way: who turns round has their light from as far ahead all the time.
        const turns: f32 = if (goes[0] * way[0] + goes[1] * way[1] + goes[2] * way[2] < 0) -1 else 1;
        for (&to, goes) |*lane, along| lane.* = turns * along / lengthOf(goes);
    }
    const far = apart(to, way);
    if (far <= most_now) return to;
    var now = way;
    for (&now, to) |*lane, there| lane.* += (there - lane.*) * most_now / far;
    return now;
}

/// Limbs that touch and go the same way are one body.
fn tell(self: *Movers, eye: [3]f32) void {
    std.mem.sort(Known, self.known[0..self.known_count], eye, struct {
        fn nearer(from: [3]f32, one: Known, other: Known) bool {
            const near = offFrom(&one.box, from);
            const far = offFrom(&other.box, from);
            return if (near != far) near < far else one.id < other.id;
        }
    }.nearer);
    var boxes: [most]Box = undefined;
    var ways: [most][3]f32 = undefined;
    var count: usize = 0;
    var whose: [most_known]u8 = @splat(most);
    each: for (self.known[0..self.known_count], 0..) |*one, number| {
        if (lengthOf(one.way) == 0) continue;
        for (boxes[0..count], ways[0..count], 0..) |*box, *way, body| {
            if (!touches(box, &one.box) or @min(apart(way.*, one.way), apart(.{ -way[0], -way[1], -way[2] }, one.way)) > 0.5) continue;
            for (&box.min, &box.max, one.box.min, one.box.max) |*low, *high, least, greatest| {
                low.* = @min(low.*, least);
                high.* = @max(high.*, greatest);
            }
            if (lengthOf(one.way) > lengthOf(way.*)) way.* = one.way;
            whose[number] = @intCast(body);
            continue :each;
        }
        if (count == most) continue;
        boxes[count] = one.box;
        ways[count] = one.way;
        whose[number] = @intCast(count);
        count += 1;
    }
    self.told_count = count;
    self.limbs_count = 0;
    for (self.told[0..count], boxes[0..count], ways[0..count], 0..) |*mover, *box, way, body| {
        const first = self.limbs_count;
        for (self.known[0..self.known_count], whose[0..self.known_count]) |*one, of| {
            if (of != body) continue;
            self.told_limbs[self.limbs_count] = one.limb;
            self.limbs_count += 1;
        }
        mover.* = .{ .middle = .{ 0, 0, 0, @floatFromInt(first) }, .half = .{ 0, 0, 0, @floatFromInt(self.limbs_count) }, .way = way ++ [1]f32{0} };
        for (mover.middle[0..3], mover.half[0..3], box.min, box.max) |*middle, *half, low, high| {
            middle.* = (low + high) / 2;
            half.* = (high - low) / 2 + margin;
        }
    }
}

fn lengthOf(way: [3]f32) f32 {
    return @sqrt(way[0] * way[0] + way[1] * way[1] + way[2] * way[2]);
}

fn apart(one: [3]f32, other: [3]f32) f32 {
    return lengthOf(.{ one[0] - other[0], one[1] - other[1], one[2] - other[2] });
}

fn touches(one: *const Box, other: *const Box) bool {
    for (one.min, one.max, other.min, other.max) |low, high, least, greatest| {
        if (least > high + margin or greatest < low - margin) return false;
    }
    return true;
}

fn offFrom(box: *const Box, eye: [3]f32) f32 {
    var off: [3]f32 = undefined;
    for (&off, box.min, box.max, eye) |*by, low, high, at| by.* = @max(low - at, at - high, 0);
    return lengthOf(off);
}

test {
    _ = @import("light_movers_tests.zig");
}
