//! **Fading what stands in the way** (docs/RENDERING.md → "Fading what is in
//! the way"): which meshes the game camera draws faded because they come
//! between it and its `FollowCamera`'s target, or sit right in front of the
//! lens — and how far each has faded, eased so nothing ever pops.
//!
//! Two halves, both pure (core tier: no GPU, so they run in the fast
//! `zig build test`):
//!
//! - **`Sight` decides.** A mesh's world box fades when it comes within reach
//!   of the line from the camera to the target's focus. The reach is a cone,
//!   `radius` wide at the camera and nothing at the focus — what can hide the
//!   target from a lens that size: wide by the camera, where a trunk beside
//!   the line of sight fills half the frame, and narrowing to the focus, so
//!   the ground the target stands on (a few centimetres under its middle)
//!   never counts however small the target or wide the dial. A box within
//!   `near` of the camera fades whatever the line does (a branch on the
//!   lens). A box wholly below the lower end of the line or wholly above the
//!   higher one never fades (the floor under a low camera, a flower bed, a
//!   corridor's ceiling — none can come between the two).
//! - **A box that holds the target is looked at closer** (`Verdict.look_closer`):
//!   the box of a tree whose canopy is over the player, or of an island with a
//!   hill on it, holds the player whether or not the mesh is in the way. Only
//!   its triangles can say, so the renderer casts a `Fan` of nine rays from
//!   the focus toward the lens through them; one hit fades it. A box more than
//!   `level_extent` across that holds the target is the level it is in and
//!   never fades (walls are what `FollowCamera.pull_in` is for).
//! - **`Fades` eases.** The renderer keeps one by entity id and moves every
//!   fade toward where it is going by the scene clock the frame renders at
//!   (`ease_seconds` for the whole way), so a paused game holds still and the
//!   picture is the same at the same time of the same run. A fresh table, a
//!   clock that jumps or runs back (a load, Stop then Play) and another world
//!   settle every fade at once: the first frame a renderer draws shows the
//!   fades already where they are going, and so does every readback (the
//!   renderer does not even ask the table then — `WorldRenderer.readback`).
//!
//! The answer reaches the shader packed into `InstanceData.flags.x` beside
//! the receive-shadows bit (`packFlag`): an unfaded instance's lane is exactly
//! the 0 or 1 it always was, which is what keeps a scene with nothing faded
//! byte for byte the frame it was.
const std = @import("std");
const culling = @import("culling.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;

/// An axis-aligned box in world space (the culling tests' box).
pub const Box = culling.Box;

/// Seconds a mesh takes to fade all the way out, or back in.
pub const ease_seconds: f32 = 0.25;
/// A step of the scene clock longer than this (a load, a fresh Play, a
/// renderer that has not drawn for a while) settles every fade at once.
pub const max_step: f32 = 0.5;
/// Steps of the convex search along the line: the bracket shrinks by the
/// golden ratio each time, to a ten-billionth of the line by the last.
const search_steps: u32 = 48;
/// The golden section's inner point, as a fraction of the bracket.
const golden: f32 = 0.6180339887;
/// Above this a dial is not a size anyone means; held to it.
const max_reach: f32 = 1000;
/// A box this many metres across (x or z) that holds the target is the level
/// or the room it stands in, never something in front of it.
pub const level_extent: f32 = 20;
/// Rays in a `Fan`: one along the line, the rest around the lens.
pub const fan_rays: usize = 9;
/// Metres from the focus a fan's rays start: what touches the target's own
/// middle is not in front of it.
pub const fan_start: f32 = 0.1;

/// What `Sight.judge` makes of a box.
pub const Verdict = enum {
    /// Not in the way.
    clear,
    /// In the way: it fades.
    blocked,
    /// It holds the target: only the mesh's own triangles can say (`Fan`).
    look_closer,
};

/// **The view one frame fades for**: the game camera, the target's middle and
/// the two dials (`FollowCamera.fade_radius`, `fade_near`).
pub const Sight = struct {
    eye: [3]f32,
    focus: [3]f32,
    /// How far from the line a box may be at the camera's end and still
    /// fade, in metres; the reach narrows to nothing at the focus.
    radius: f32,
    /// Anything this close to the camera fades, in metres.
    near: f32,
    /// False when the eye or the focus is not a number: nothing fades.
    valid: bool,

    /// A sight from `eye` to `focus`. A dial that is negative, infinite or
    /// not a number is 0; one past `max_reach` is held to it.
    pub fn init(eye: [3]f32, focus: [3]f32, radius: f32, near: f32) Sight {
        var valid = true;
        for (0..3) |axis| {
            if (!std.math.isFinite(eye[axis]) or !std.math.isFinite(focus[axis])) valid = false;
        }
        return .{ .eye = eye, .focus = focus, .radius = dial(radius), .near = dial(near), .valid = valid };
    }

    /// What a mesh whose world box is `box` is: clear, in the way, or a box
    /// around the target that needs its triangles looked at (`Fan`).
    pub fn judge(self: Sight, box: Box) Verdict {
        if (!self.valid or !finiteBox(box)) return .clear;
        // Wholly below the lower end of the line or wholly above the higher
        // one, it cannot come between them: the floor under a low camera, a
        // flower bed, the ceiling over a camera in a corridor. Only the
        // reach's width could touch it, and that width is the lens's, not
        // the ground's.
        if (box.max[1] < @min(self.eye[1], self.focus[1]) or box.min[1] > @max(self.eye[1], self.focus[1])) return .clear;
        if (contains(box, self.focus)) {
            // The level or the room the target is in: never.
            if (box.max[0] - box.min[0] > level_extent or box.max[2] - box.min[2] > level_extent) return .clear;
            // A canopy over it, a hill under it: its triangles decide.
            return .look_closer;
        }
        if (self.near > 0 and pointBoxDistanceSquared(self.eye, box) <= self.near * self.near) return .blocked;
        // Quick reject: the cone lies inside the line's box grown by the
        // radius, and most of a level is nowhere near that.
        for (0..3) |axis| {
            const low = @min(self.eye[axis], self.focus[axis]) - self.radius;
            const high = @max(self.eye[axis], self.focus[axis]) + self.radius;
            if (box.max[axis] < low or box.min[axis] > high) return .clear;
        }
        return if (taperedGap(self.eye, self.focus, self.radius, box) <= 0) .blocked else .clear;
    }

    /// Whether a box is in the way on its own (`judge` says `blocked`); a box
    /// around the target is not, until its triangles say so.
    pub fn blocks(self: Sight, box: Box) bool {
        return self.judge(box) == .blocked;
    }

    /// The rays a box around the target is tested along (`Fan`).
    pub fn fan(self: Sight) Fan {
        return Fan.init(self);
    }
};

/// **Nine rays from the target toward the lens**: one to the camera, eight to
/// a circle `radius` wide around it, square to the line — the cone `judge`
/// measures boxes against, sampled. A mesh whose box holds the target fades
/// when one of its triangles crosses one of them (`hitsTriangle`). Each ray
/// starts `fan_start` from the focus. Built in world space; `transformed`
/// carries it into a mesh's own space (an affine map keeps where along a ray
/// a triangle is crossed), so the triangles are tested as stored.
pub const Fan = struct {
    starts: [fan_rays][3]f32,
    ends: [fan_rays][3]f32,
    /// The box around every ray, for a cheap reject per triangle.
    bounds: Box,

    fn init(sight: Sight) Fan {
        var out: Fan = undefined;
        const line = sub(sight.eye, sight.focus);
        const length = @sqrt(dot(line, line));
        const along = if (length > 1e-6) scale(line, 1 / length) else [3]f32{ 0, 1, 0 };
        // Two axes square to the line: across it, and up it.
        const helper: [3]f32 = if (@abs(along[1]) < 0.9) .{ 0, 1, 0 } else .{ 1, 0, 0 };
        const across = normalized(cross(along, helper));
        const up = cross(across, along);
        const start_share = if (length > fan_start) fan_start / length else 0;
        for (0..fan_rays) |index| {
            var end = sight.eye;
            if (index > 0) {
                const angle = @as(f32, @floatFromInt(index - 1)) * (2 * std.math.pi / @as(f32, fan_rays - 1));
                end = add(end, add(scale(across, @cos(angle) * sight.radius), scale(up, @sin(angle) * sight.radius)));
            }
            out.ends[index] = end;
            out.starts[index] = add(sight.focus, scale(sub(end, sight.focus), start_share));
        }
        out.bounds = boundsOf(out.starts, out.ends);
        return out;
    }

    /// The fan through a row-vector matrix (`[x y z 1] · rows`, zmath's
    /// convention): into a mesh's own space with the inverse of its world
    /// matrix.
    pub fn transformed(self: Fan, rows: [4][4]f32) Fan {
        var out: Fan = undefined;
        for (0..fan_rays) |index| {
            out.starts[index] = transformPoint(self.starts[index], rows);
            out.ends[index] = transformPoint(self.ends[index], rows);
        }
        out.bounds = boundsOf(out.starts, out.ends);
        return out;
    }

    /// Whether the triangle `a b c` crosses any ray (either face; Möller and
    /// Trumbore's test).
    pub fn hitsTriangle(self: *const Fan, a: [3]f32, b: [3]f32, c: [3]f32) bool {
        for (0..3) |axis| {
            const low = @min(a[axis], b[axis], c[axis]);
            const high = @max(a[axis], b[axis], c[axis]);
            if (high < self.bounds.min[axis] or low > self.bounds.max[axis]) return false;
        }
        const edge_one = sub(b, a);
        const edge_two = sub(c, a);
        for (self.starts, self.ends) |start, end| {
            const direction = sub(end, start);
            const pivot = cross(direction, edge_two);
            const determinant = dot(edge_one, pivot);
            if (@abs(determinant) < 1e-12) continue;
            const inverse = 1 / determinant;
            const offset = sub(start, a);
            const first = dot(offset, pivot) * inverse;
            if (first < 0 or first > 1) continue;
            const turned = cross(offset, edge_one);
            const second = dot(direction, turned) * inverse;
            if (second < 0 or first + second > 1) continue;
            const along = dot(edge_two, turned) * inverse;
            if (along >= 0 and along <= 1) return true;
        }
        return false;
    }
};

fn add(left: [3]f32, right: [3]f32) [3]f32 {
    return .{ left[0] + right[0], left[1] + right[1], left[2] + right[2] };
}

fn sub(left: [3]f32, right: [3]f32) [3]f32 {
    return .{ left[0] - right[0], left[1] - right[1], left[2] - right[2] };
}

fn scale(vector: [3]f32, factor: f32) [3]f32 {
    return .{ vector[0] * factor, vector[1] * factor, vector[2] * factor };
}

fn dot(left: [3]f32, right: [3]f32) f32 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

fn cross(left: [3]f32, right: [3]f32) [3]f32 {
    return .{
        left[1] * right[2] - left[2] * right[1],
        left[2] * right[0] - left[0] * right[2],
        left[0] * right[1] - left[1] * right[0],
    };
}

fn normalized(vector: [3]f32) [3]f32 {
    const length = @sqrt(dot(vector, vector));
    return if (length > 1e-12) scale(vector, 1 / length) else .{ 1, 0, 0 };
}

fn transformPoint(point: [3]f32, rows: [4][4]f32) [3]f32 {
    var out: [3]f32 = undefined;
    for (0..3) |column| {
        out[column] = point[0] * rows[0][column] + point[1] * rows[1][column] + point[2] * rows[2][column] + rows[3][column];
    }
    return out;
}

fn boundsOf(starts: [fan_rays][3]f32, ends: [fan_rays][3]f32) Box {
    var out = Box{ .min = starts[0], .max = starts[0] };
    for (starts ++ ends) |point| {
        for (0..3) |axis| {
            out.min[axis] = @min(out.min[axis], point[axis]);
            out.max[axis] = @max(out.max[axis], point[axis]);
        }
    }
    return out;
}

/// A dial as a usable size: 0 for anything negative or not finite.
fn dial(value: f32) f32 {
    if (!std.math.isFinite(value) or value <= 0) return 0;
    return @min(value, max_reach);
}

fn finiteBox(box: Box) bool {
    for (0..3) |axis| {
        if (!std.math.isFinite(box.min[axis]) or !std.math.isFinite(box.max[axis])) return false;
    }
    return true;
}

fn contains(box: Box, point: [3]f32) bool {
    for (0..3) |axis| {
        if (point[axis] < box.min[axis] or point[axis] > box.max[axis]) return false;
    }
    return true;
}

/// Squared distance from `point` to the nearest point of `box` (0 inside).
pub fn pointBoxDistanceSquared(point: [3]f32, box: Box) f32 {
    var sum: f32 = 0;
    for (0..3) |axis| {
        const gap = @max(box.min[axis] - point[axis], 0, point[axis] - box.max[axis]);
        sum += gap * gap;
    }
    return sum;
}

/// The smallest `distance(point(s), box) - radius * (1 - s)` along the line
/// from `eye` (s = 0) to `focus` (s = 1): at or below 0, the box meets the
/// tapered reach. The distance from a point moving along a line to a box is
/// convex in `s`, and the subtracted radius is linear, so the whole is convex
/// and a golden-section search finds its minimum — a fixed number of steps,
/// the same floats on every machine.
fn taperedGap(eye: [3]f32, focus: [3]f32, radius: f32, box: Box) f32 {
    var low: f32 = 0;
    var high: f32 = 1;
    var left = high - golden * (high - low);
    var right = low + golden * (high - low);
    var left_value = gapAt(eye, focus, radius, box, left);
    var right_value = gapAt(eye, focus, radius, box, right);
    for (0..search_steps) |_| {
        if (left_value <= right_value) {
            high = right;
            right = left;
            right_value = left_value;
            left = high - golden * (high - low);
            left_value = gapAt(eye, focus, radius, box, left);
        } else {
            low = left;
            left = right;
            left_value = right_value;
            right = low + golden * (high - low);
            right_value = gapAt(eye, focus, radius, box, right);
        }
    }
    // The ends are candidates too: a convex function on [0, 1] may be least
    // at either one, which the open bracket only approaches.
    const ends = @min(gapAt(eye, focus, radius, box, 0), gapAt(eye, focus, radius, box, 1));
    return @min(@min(left_value, right_value), ends);
}

fn gapAt(eye: [3]f32, focus: [3]f32, radius: f32, box: Box, along: f32) f32 {
    var point: [3]f32 = undefined;
    for (0..3) |axis| point[axis] = eye[axis] + (focus[axis] - eye[axis]) * along;
    return @sqrt(pointBoxDistanceSquared(point, box)) - radius * (1 - along);
}

/// How far a frame moves every fade: all the way (`snap`), or by this
/// fraction of the whole fade.
pub const Step = union(enum) {
    snap,
    ease: f32,
};

/// **Every mesh's fade, eased**, by entity id: the renderer's side table
/// (`WorldRenderer.fades`). Dense, like the world matrices, so a frame costs
/// an array read per mesh and never a hash lookup.
pub const Fades = struct {
    /// Each entity's fade before easing, 0 (drawn whole) … 1 (fully faded).
    amounts: std.ArrayList(f32) = .empty,
    /// The frame each entity was last moved on; an entity not moved on the
    /// frame before starts from nothing.
    frames: std.ArrayList(u32) = .empty,
    /// This frame's number (moves every `begin`).
    frame: u32 = 1,
    /// The scene time of the last frame, or null: the next one settles.
    clock: ?f32 = null,
    /// The world the last frame drew (`World.write_revision >> 40`).
    world: u64 = 0,

    pub fn deinit(self: *Fades, allocator: std.mem.Allocator) void {
        self.amounts.deinit(allocator);
        self.frames.deinit(allocator);
        self.* = undefined;
    }

    /// Forget the clock: the next frame settles every fade (a frame drawn
    /// from another camera came between).
    pub fn forget(self: *Fades) void {
        self.clock = null;
    }

    /// Start a frame drawn at scene time `time` of world `identity` with ids
    /// below `id_limit`, and say how far it moves every fade.
    pub fn begin(self: *Fades, allocator: std.mem.Allocator, time: f32, identity: u64, id_limit: usize) error{OutOfMemory}!Step {
        const previous = self.frame;
        self.frame +%= 1;
        if (self.amounts.items.len < id_limit) {
            const old = self.amounts.items.len;
            try self.amounts.resize(allocator, id_limit);
            try self.frames.resize(allocator, id_limit);
            @memset(self.amounts.items[old..], 0);
            // Never "moved last frame": a new id starts from nothing.
            @memset(self.frames.items[old..], previous -% 1);
        }
        const last = self.clock;
        const last_world = self.world;
        self.clock = time;
        self.world = identity;
        const before = last orelse return .snap;
        if (identity != last_world) return .snap;
        const elapsed = time - before;
        if (!(elapsed >= 0) or elapsed > max_step) return .snap;
        return .{ .ease = elapsed / ease_seconds };
    }

    /// `entity`'s fade this frame, moved one `step` toward fully faded when
    /// `wanted`, toward drawn whole otherwise — eased in and out (a
    /// smoothstep over the linear amount). `entity` must be below the
    /// `id_limit` `begin` was given.
    pub fn advance(self: *Fades, entity: Entity, wanted: bool, step: Step) f32 {
        const index: usize = entity;
        const goal: f32 = if (wanted) 1 else 0;
        const before: f32 = if (self.frames.items[index] == self.frame -% 1) self.amounts.items[index] else 0;
        const amount = switch (step) {
            .snap => goal,
            .ease => |delta| if (wanted) @min(before + delta, 1) else @max(before - delta, 0),
        };
        self.amounts.items[index] = amount;
        self.frames.items[index] = self.frame;
        return eased(amount);
    }
};

/// The smoothstep a fade is drawn through: slow out of rest, slow into it.
pub fn eased(amount: f32) f32 {
    const clamped = std.math.clamp(amount, 0, 1);
    return clamped * clamped * (3 - 2 * clamped);
}

/// The share of a mesh's pixels the dither removes: how far it has faded
/// (`eased`, 0 … 1) times what `opacity` (`FollowCamera.fade_opacity`: 0
/// gone, 1 never faded) does not keep.
pub fn removedFraction(amount: f32, opacity: f32) f32 {
    const faded = if (std.math.isFinite(amount)) std.math.clamp(amount, 0, 1) else 0;
    const kept = if (std.math.isFinite(opacity)) std.math.clamp(opacity, 0, 1) else 1;
    return faded * (1 - kept);
}

/// Steps of fade the packed lane carries (bits 1–8 of `flags.x`).
pub const levels: f32 = 255;

/// `share` (0 … 1, or below 0: `packFlag`) as the packed lane carries it: whole 255ths. What a pass
/// that reads the share unpacked (an outline's `flags.w`) is handed, so it
/// drops exactly the pixels its mesh drops.
pub fn quantized(share: f32) f32 {
    const clamped = if (std.math.isFinite(share)) std.math.clamp(share, -1, 1) else 0;
    return @round(clamped * levels) / levels;
}

/// `InstanceData.flags.x`: bit 0 whether the instance receives shadows, bits
/// 1–8 the share of its pixels the occluder dither removes (0–255). Whole
/// numbers in an `f32`, exact. With nothing removed the lane is the 0 or 1
/// it always was. Below 0, bit 13 says it is the other pixels of the screen
/// door that go (a detail level coming in). `vertex_io.wgsl`'s `flags_receive_shadows` and
/// `flags_fade` unpack it.
pub fn packFlag(receive_shadows: bool, removed: f32) f32 {
    const share = if (std.math.isFinite(removed)) std.math.clamp(removed, -1, 1) else 0;
    const level: f32 = @round(@abs(share) * levels);
    const other: f32 = if (share < 0 and level > 0) 8192 else 0;
    return (if (receive_shadows) @as(f32, 1) else 0) + 2 * level + other;
}

test {
    _ = @import("occluder_fade_tests.zig");
}
