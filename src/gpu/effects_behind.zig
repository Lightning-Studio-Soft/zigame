//! **Glass and water before an effect** (docs/EFFECTS.md -> "How it runs",
//! docs/RENDERING.md -> "Transparency"): all that plays is drawn at once, over
//! the translucent meshes. What stands behind one of those is drawn ahead of
//! it instead, so that the pane or the water lies over it. Which effects do is
//! found out here, by looking at each along a few lines: what comes first, it
//! or the mesh?
//!
//! How far off the middles of the two are, which gives an emitter its place
//! (`transparency.zig`), would not do: the middle of a lake says nothing of a
//! fire on its shore. Core tier: boxes and lines, no GPU.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const culling = @import("culling.zig");

const Mat = math.Mat;
const Box = culling.Box;

/// Who looks.
pub const Eye = struct {
    place: [3]f32,
    right: [3]f32,
    up: [3]f32,
    forward: [3]f32,
    /// False: every line of sight runs along `forward`.
    perspective: bool = true,

    /// Metres `place` is in front of it.
    pub fn depthOf(self: *const Eye, place: [3]f32) f32 {
        return dot(sub(place, self.place), self.forward);
    }

    /// Where the line of sight to `place` begins.
    fn startOf(self: *const Eye, place: [3]f32) [3]f32 {
        return if (self.perspective) self.place else along(place, self.forward, -self.depthOf(place));
    }
};

/// Where what is seen of an effect is: about evenly in a box. Its parts count
/// for as much as is seen of them, so a few sparks that fly far off do not
/// make the box of a ball of fire many times as large.
pub const Cloud = struct {
    weight: f64 = 0,
    sum: [3]f64 = @splat(0),
    square: [3]f64 = @splat(0),

    /// A part of it fills the box around `place` that is `half` as wide to
    /// each side, and counts for `weight`.
    pub fn add(self: *Cloud, place: [3]f32, half: [3]f32, weight: f32) void {
        if (!(weight > 0) or !std.math.isFinite(weight)) return;
        for (&self.sum, &self.square, place, half) |*sum, *square, lane, side| {
            const at: f64 = lane;
            const wide: f64 = side;
            sum.* += at * weight;
            square.* += (at * at + wide * wide / 3) * weight;
        }
        self.weight += weight;
    }

    pub fn box(self: *const Cloud) struct { middle: [3]f32, half: [3]f32 } {
        var middle: [3]f32 = @splat(0);
        var half: [3]f32 = @splat(0);
        if (self.weight > 0) for (&middle, &half, self.sum, self.square) |*lane, *side, sum, square| {
            const at = sum / self.weight;
            lane.* = @floatCast(at);
            side.* = @floatCast(@sqrt(3 * @max(square / self.weight - at * at, 0)));
        };
        return .{ .middle = middle, .half = half };
    }
};

/// Where a cloud is looked at: its middle, and to each side of it.
const looks = [_][2]f32{ .{ 0, 0 }, .{ 0.6, 0 }, .{ -0.6, 0 }, .{ 0, 0.6 }, .{ 0, -0.6 } };
/// A box this much thinner than it is wide is a sheet through its middle: the
/// glass of a door, or water, whose box is as high as its waves.
const sheet = 0.25;

/// A translucent mesh.
pub const Pane = struct {
    /// Its box in its own lanes; null when nobody knows how far it reaches.
    box: ?Box,
    /// From the world into those lanes.
    into: Mat,
    middle: [3]f32,
    /// It is wide and high: what a game has made small to nothing is not.
    covers: bool = true,

    /// Of a mesh that fills `box` and stands at `model`.
    pub fn of(box: ?Box, model: Mat) Pane {
        var own = box orelse return .{ .box = null, .into = model, .middle = .{ model[3][0], model[3][1], model[3][2] } };
        const middle = own.center();
        var sizes: [3]f32 = undefined;
        for (&sizes, 0..) |*size, axis| size.* = (own.max[axis] - own.min[axis]) * zm.length3(model[axis])[0];
        const thin = std.mem.findMin(f32, &sizes);
        const least = @min(sizes[(thin + 1) % 3], sizes[(thin + 2) % 3]);
        if (!(least > 0)) return .{ .box = own, .into = model, .middle = middle, .covers = false };
        if (sizes[thin] < sheet * least) {
            own.min[thin] = middle[thin];
            own.max[thin] = middle[thin];
        }
        const there = zm.mul(math.vec4(middle[0], middle[1], middle[2], 1), model);
        // Pressed flat by its scale there is no way back across it. How long
        // that side is taken to be does not matter: it is a sheet.
        var stands = model;
        if (!(zm.length3(model[thin])[0] > 0)) stands[thin] = zm.normalize3(zm.cross3(model[(thin + 1) % 3], model[(thin + 2) % 3]));
        return .{ .box = own, .into = zm.inverse(stands), .middle = .{ there[0], there[1], there[2] } };
    }

    /// Whether more of what fills the box around `middle`, `half` as wide to
    /// each side, is seen through it than before it.
    pub fn hides(self: *const Pane, eye: *const Eye, middle: [3]f32, half: [3]f32) bool {
        if (!self.covers) return false;
        const away = eye.depthOf(middle);
        const own_depth = eye.depthOf(self.middle);
        if (self.box == null) return own_depth < away;
        const wide = across(half, eye.right);
        const high = across(half, eye.up);
        var before: i32 = 0;
        // Through its own middle first: a bottle before a wall of smoke is
        // met by no other look.
        const start = eye.startOf(self.middle);
        const far = if (!eye.perspective) 1 else if (own_depth > 0) away / own_depth else std.math.inf(f32);
        const passes = sub(if (eye.perspective) along(start, sub(self.middle, start), far) else self.middle, middle);
        if (@abs(dot(passes, eye.right)) < wide and @abs(dot(passes, eye.up)) < high) before += if (own_depth < away) 1 else -1;
        for (looks) |look| {
            const place = along(along(middle, eye.right, look[0] * wide), eye.up, look[1] * high);
            const met = self.meets(eye.startOf(place), place) orelse continue;
            // (What lies right in it is seen before it.)
            before += if (met < 0.999) 1 else -1;
        }
        return before > 0;
    }

    /// Which share of the way from `from` to `to` lies before it, more than 1
    /// when it comes only after `to`; null when it is not on that line.
    fn meets(self: *const Pane, from: [3]f32, to: [3]f32) ?f32 {
        const box = &self.box.?;
        const start: [4]f32 = zm.mul(math.vec4(from[0], from[1], from[2], 1), self.into);
        const end: [4]f32 = zm.mul(math.vec4(to[0], to[1], to[2], 1), self.into);
        var enter = -std.math.inf(f32);
        var leave = std.math.inf(f32);
        for (0..3) |axis| {
            const way = end[axis] - start[axis];
            if (@abs(way) < 1e-9) {
                if (start[axis] < box.min[axis] or start[axis] > box.max[axis]) return null;
                continue;
            }
            const one = (box.min[axis] - start[axis]) / way;
            const other = (box.max[axis] - start[axis]) / way;
            enter = @max(enter, @min(one, other));
            leave = @min(leave, @max(one, other));
        }
        if (!(enter <= leave)) return null;
        // From inside of it, its far side is met.
        const met = if (enter > 0) enter else leave;
        return if (met > 0 and std.math.isFinite(met)) met else null;
    }
};

/// The most times the effects of one picture are drawn apart.
pub const most_layers = 6;
/// In place of a mesh's number: none lies before it.
pub const none = std.math.maxInt(u32);

/// Those to be drawn ahead of the same mesh are one layer. `before` has, for
/// each effect, the number of the first mesh that has to lie over it, in the
/// order they are drawn, or `none`; it gets the number of its layer. The
/// meshes the layers go ahead of are returned, in `out`; what nothing lies
/// over is the layer after those. Where there are too many, the farthest are
/// one, ahead of all that has to lie over any of them.
pub fn layers(before: []u32, out: *[most_layers - 1]u32) []const u32 {
    var count: usize = 0;
    for (before) |mesh| {
        if (mesh == none) continue;
        var place: usize = 0;
        while (place < count and out[place] < mesh) place += 1;
        if (place < count and out[place] == mesh) continue;
        if (count < out.len) {
            std.mem.copyBackwards(u32, out[place + 1 .. count + 1], out[place..count]);
            out[place] = mesh;
            count += 1;
            continue;
        }
        // The first of all stays and the one after it makes room: this one,
        // when it is that.
        if (place == 0) out[0] = mesh;
        if (place < 2) continue;
        std.mem.copyForwards(u32, out[1 .. place - 1], out[2..place]);
        out[place - 1] = mesh;
    }
    for (before) |*mesh| {
        if (mesh.* == none) {
            mesh.* = @intCast(count);
            continue;
        }
        var layer = count - 1;
        while (out[layer] > mesh.*) layer -= 1;
        mesh.* = @intCast(layer);
    }
    return out[0..count];
}

/// How far a box reaches from its middle along `way`.
fn across(half: [3]f32, way: [3]f32) f32 {
    var out: f32 = 0;
    for (half, way) |side, lane| out += side * @abs(lane);
    return out;
}

fn sub(left: [3]f32, right: [3]f32) [3]f32 {
    return .{ left[0] - right[0], left[1] - right[1], left[2] - right[2] };
}

fn dot(left: [3]f32, right: [3]f32) f32 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

fn along(place: [3]f32, way: [3]f32, far: f32) [3]f32 {
    return .{ place[0] + way[0] * far, place[1] + way[1] * far, place[2] + way[2] * far };
}

test {
    _ = @import("effects_behind_tests.zig");
}
