//! **Where a mesh that bends can be, whatever it is doing** (docs/RENDERING.md →
//! "Unseen characters"): a box around every vertex in every pose the file's
//! clips can give, at any time and in any blend, however a joint is turned on
//! top. Worked out once when a model loads (`attach`), so the renderer can tell
//! that a character is out of the picture without posing it.
//!
//! How: turning a joint never moves what hangs from it further away than it is
//! long. So a joint is found within the sum of the lengths of the bones above
//! it, from the first one that turns; that one is found where the clips' own
//! keys put it, through the nodes above it, which stand still. A vertex is
//! between the places its joints would each carry it to, and no further from a
//! joint than it was when it was bound.
//!
//! A model this cannot vouch for has no box, and is drawn wherever it is:
//! numbers that are not finite, a key that is no rotation, weights that do not
//! add up to one.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gltf = @import("gltf.zig");
const matrix_parts = @import("../math/matrix_parts.zig");
const Box = @import("tilemap_chunks.zig").Box;

const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Mat = math.Mat;

/// Where one primitive with a skin or with morph targets can be, in the space
/// its joint matrices put it in (its own, before `Primitive.transform`).
pub const PoseBounds = struct {
    /// Whatever its clips do with it, and with any joint that is `free` turned
    /// any way besides: a foot planted, a hand that reaches, a head that looks.
    by_clips: Reach,
    /// And with any joint at all turned.
    by_hand: Reach,
    /// By node: a clip moves it or something it hangs from, so that `by_clips`
    /// is around it however it is turned. In a file that walks, all but the few
    /// nodes above the hips. The model's own memory.
    free: []const bool,
    /// The furthest each whole morph target moves a vertex, in the mesh's own
    /// space (the model's own memory), and how much larger a pose makes that.
    morphs: []const f32,
    stretch: f32,
    /// Every node is as large along each of its axes, so a move of a joint in
    /// the model's space is a move of what hangs from it by as much.
    even: bool,

    pub const Reach = struct {
        box: Box,
        /// How much further out it can be for each whole clip added on top
        /// (an additive layer); null where a clip also grows something.
        added: ?f32,
    };

    /// Whether `node` may be turned by hand inside `by_clips`.
    pub fn isFree(self: *const PoseBounds, node: u32) bool {
        return node < self.free.len and self.free[node];
    }

    /// What is done to one pose besides playing its clips.
    pub const Doing = struct {
        /// A joint that is not `free` is turned by something else.
        by_hand: bool = false,
        /// Clips added on top, by their weights (`andAdded`).
        added: f32 = 0,
        /// A joint is moved this far in the model's space.
        moved: f32 = 0,
        /// How far the morph targets worn move a vertex (`carried`).
        morphs: f32 = 0,

        /// One more clip on top, `weight` of it: it may also undo what those
        /// under it did.
        pub fn andAdded(self: *Doing, weight: f32) void {
            if (weight > 0) self.added = self.added * (1 + weight) + weight;
        }
    };

    /// The furthest the mesh's shapes together move a vertex, worn with these
    /// `weights`, one for each (none for the rest).
    pub fn carried(self: *const PoseBounds, weights: []const f32) f32 {
        var sum: f32 = 0;
        const count = @min(weights.len, self.morphs.len);
        for (weights[0..count], self.morphs[0..count]) |weight, far| {
            if (weight != 0) sum += @abs(weight) * far;
        }
        return sum;
    }

    /// The box of a pose; null when it may be anywhere.
    pub fn boxOf(self: *const PoseBounds, doing: Doing) ?Box {
        const reach = if (doing.by_hand) &self.by_hand else &self.by_clips;
        if (doing.moved > 0 and !self.even) return null;
        var further = doing.moved + doing.morphs * self.stretch;
        if (doing.added > 0) further += doing.added * (reach.added orelse return null);
        return grown(reach.box, further);
    }

    /// The box of the mesh drawn with no pose at all, its morph targets moving a
    /// vertex as far as `morphs` (`carried`); `rest` is its own box.
    pub fn boxAtRest(_: *const PoseBounds, rest: Box, morphs: f32) ?Box {
        return grown(rest, morphs * (1 + spare));
    }
};

/// `box` with this much more around it; null for what is no size.
pub fn grown(box: Box, by: f32) ?Box {
    if (!(by >= 0 and by < std.math.floatMax(f32))) return null;
    var out = box;
    for (&out.min, &out.max) |*low, *high| {
        low.* -= by;
        high.* += by;
    }
    return out;
}

/// Give every primitive of `model` that bends its bounds, kept by the model.
pub fn attach(scratch: Allocator, model: *gltf.Model) error{OutOfMemory}!void {
    for (@constCast(model.primitives)) |*primitive| {
        if (primitive.skin == null and primitive.morph != null) primitive.pose_bounds = try boundsUnskinned(model.arena.allocator(), primitive);
    }
    if (model.skins.len == 0) return;
    var arena = std.heap.ArenaAllocator.init(scratch);
    defer arena.deinit();
    const moves = try Moves.of(arena.allocator(), model) orelse return;
    const by_clips = try moves.places(arena.allocator(), model, false);
    const by_hand = try moves.places(arena.allocator(), model, true);
    const free = try model.arena.allocator().alloc(bool, model.nodes.len);
    for (by_clips, free) |*place, *is| is.* = place.fixed == null;
    for (@constCast(model.primitives)) |*primitive| {
        if (primitive.skin == null) continue;
        primitive.pose_bounds = try boundsOf(arena.allocator(), model, primitive, &moves, by_clips, by_hand, free);
    }
}

/// How far one quaternion's length may be from 1. A pose is made of what the
/// file says, and a longer one also makes things larger (`turnSize`).
const not_a_turn = 0.01;
/// A key this near the node's own turn, lane by lane, turns nothing: a
/// millimetre at the end of an arm, inside `spare`.
const no_turn = 2e-4;
/// The box is this much larger than what was worked out, for the rounding.
const spare = 0.01;
/// The largest value of glTF's two tangent weights (t³ − 2t² + t).
const tangent_most = 4.0 / 27.0;

/// What the clips do to each node's own transform.
const Moves = struct {
    /// The box of its translations, at rest and at every time of every clip.
    low: []Vec,
    high: []Vec,
    /// The most it scales by, along any axis, and the most its turns do.
    most: []f32,
    turned: []f32,
    /// Something turns it.
    turns: []bool,
    /// Something grows it.
    grows: bool = false,
    even: bool = true,
    /// Every node after its parent.
    order: []const u32,

    /// Null when a number in the file is not one to build on.
    fn of(arena: Allocator, model: *const gltf.Model) error{OutOfMemory}!?Moves {
        const count = model.nodes.len;
        var moves = Moves{
            .low = try arena.alloc(Vec, count),
            .high = try arena.alloc(Vec, count),
            .most = try arena.alloc(f32, count),
            .turned = try arena.alloc(f32, count),
            .turns = try arena.alloc(bool, count),
            .order = try parentsFirst(arena, model) orelse return null,
        };
        for (model.nodes, 0..) |*node, index| {
            const place = if (node.has_matrix) node.matrix[3] else node.translation;
            moves.low[index] = place;
            moves.high[index] = place;
            moves.turns[index] = false;
            moves.turned[index] = 1;
            if (node.has_matrix) {
                moves.most[index] = largest(node.matrix);
                if (!isEven(node.matrix)) moves.even = false;
            } else {
                moves.most[index] = scaleOf(node.scale);
                moves.turned[index] = turnSize(node.rotation) orelse return null;
                moves.noteEven(node.scale);
            }
        }
        for (model.animations) |*clip| for (clip.channels) |channel| {
            if (channel.node >= count or channel.sampler >= clip.samplers.len) return null;
            const node = &model.nodes[channel.node];
            // Its own clips leave a node that is given as a matrix alone, and
            // nothing moves a sheared one; a kept pose and a borrowed clip move
            // the others (`Pose.follows`).
            if (node.has_matrix and (clip.source == .model or node.isSheared())) continue;
            if (!moves.take(channel, &clip.samplers[channel.sampler], node.rest())) return null;
        };
        return moves;
    }

    fn noteEven(self: *Moves, scale: Vec) void {
        const size = scaleOf(scale);
        for (0..3) |axis| {
            const along: [4]f32 = scale;
            if (!(@abs(@abs(along[axis]) - size) <= 1e-3 * size)) self.even = false;
        }
    }

    /// One channel's keys, of a node that stands as `rest` without them. False
    /// for a number that is not one.
    fn take(self: *Moves, channel: gltf.Channel, sampler: *const gltf.Sampler, rest: matrix_parts.Parts) bool {
        if (channel.path == .weights) return true;
        const parts: usize = if (channel.path == .rotation) 4 else 3;
        const keys = sampler.times.len;
        const cubic = sampler.interpolation == .cubicspline;
        const stride = parts * @as(usize, if (cubic) 3 else 1);
        if (sampler.components != parts or sampler.values.len < keys * stride) return false;
        const index = channel.node;
        // Without a key it is put at nothing (`animator.sampleVec3`).
        if (keys == 0) switch (channel.path) {
            .translation => self.widen(index, math.vec3_zero),
            .scale => self.grows = true,
            .rotation => self.turns[index] = true,
            .weights => {},
        };
        for (0..keys) |key| {
            const value = readKey(sampler.values, key * stride + (if (cubic) parts else 0), parts);
            // How far the curve strays from the line between this key and the
            // next: each tangent's own weight, at its largest.
            var strays: Vec = @splat(0);
            if (cubic) {
                const leaves = readKey(sampler.values, key * stride + 2 * parts, parts);
                const arrives = readKey(sampler.values, key * stride, parts);
                const after = if (key + 1 < keys) sampler.times[key + 1] - sampler.times[key] else 0;
                const before = if (key > 0) sampler.times[key] - sampler.times[key - 1] else 0;
                const next = if (key + 1 < keys) readKey(sampler.values, (key + 1) * stride, parts) else @as(Vec, @splat(0));
                const last = if (key > 0) readKey(sampler.values, (key - 1) * stride + 2 * parts, parts) else @as(Vec, @splat(0));
                const onward = (@abs(leaves) + @abs(next)) * math.splat(tangent_most * after);
                const since = (@abs(last) + @abs(arrives)) * math.splat(tangent_most * before);
                strays = @max(onward, since);
            }
            if (!isFinite(value) or !isFinite(strays)) return false;
            switch (channel.path) {
                .translation => {
                    self.widen(index, value - strays);
                    self.widen(index, value + strays);
                },
                .scale => {
                    self.most[index] = @max(self.most[index], scaleOf(@abs(value) + strays));
                    if (!(scaleOf(@abs(value - rest.size) + strays) <= 1e-4 * scaleOf(rest.size))) self.grows = true;
                    self.noteEven(value);
                },
                .rotation => {
                    // A cubic one is made a unit long after (`sampleQuat`).
                    if (!cubic) self.turned[index] = @max(self.turned[index], turnSize(value) orelse return false);
                    const off = @min(@reduce(.Max, @abs(value - rest.turn)), @reduce(.Max, @abs(value + rest.turn)));
                    if (cubic or !(off <= no_turn)) self.turns[index] = true;
                },
                .weights => {},
            }
        }
        return true;
    }

    fn widen(self: *Moves, index: u32, place: Vec) void {
        self.low[index] = @min(self.low[index], place);
        self.high[index] = @max(self.high[index], place);
    }

    /// Where every node's origin can be, in the model's space. With `by_hand`
    /// any node may be turned, else only those a clip turns.
    fn places(self: *const Moves, arena: Allocator, model: *const gltf.Model, by_hand: bool) error{OutOfMemory}![]Place {
        const root = rootOf(model);
        const out = try arena.alloc(Place, model.nodes.len);
        for (self.order) |index| {
            const node = &model.nodes[index];
            const above: Place = if (node.parent) |parent| out[parent] else .{ .fixed = math.identity(), .low = @splat(0), .high = @splat(0), .most = 1, .sway = 0 };
            const low = self.low[index];
            const high = self.high[index];
            const wide = math.length3(high - low)[0];
            var place = Place{ .fixed = null, .low = above.low, .high = above.high, .most = above.most * self.most[index] * self.turned[index], .sway = above.sway + above.most * wide };
            if (above.fixed) |frame| {
                // Nothing above it moves: exactly where its own keys put it.
                const box = transformed(low, high, frame);
                place.low = box[0];
                place.high = box[1];
                const stands = !by_hand and !self.turns[index] and !self.grows and @reduce(.And, low == high);
                if (stands) {
                    place.fixed = math.mul(node.matrix, frame);
                    place.most = largest(place.fixed.?);
                }
            } else {
                var far = math.length3(@max(@abs(low), @abs(high)))[0];
                if (index == root) far *= withoutTravel(model, index);
                const reach = math.splat3(above.most * far);
                place.low = above.low - reach;
                place.high = above.high + reach;
            }
            out[index] = place;
        }
        return out;
    }
};

/// How much further out a root is with its travel taken out of it: at the
/// height it has at one time, over the place it has at another
/// (`root_motion.strip`), told apart as the nodes above it rest.
fn withoutTravel(model: *const gltf.Model, root: u32) f32 {
    var frame = math.identity();
    var above = model.nodes[root].parent;
    while (above) |node| : (above = model.nodes[node].parent) frame = math.mul(frame, model.nodes[node].matrix);
    frame[3] = .{ 0, 0, 0, 1 };
    const back = zm.inverse(frame);
    var height = math.identity();
    var place = math.identity();
    for (&height, &place, &frame) |*up, *across, *axis| {
        across.* = math.mul(axis.* * math.vec4(1, 0, 1, 0), back);
        up.* -= across.*;
    }
    return largest(height) + largest(place);
}

/// Where one node's origin can be, and how large what hangs from it.
const Place = struct {
    /// Its world matrix, when nothing moves it or anything above it.
    fixed: ?Mat,
    low: Vec,
    high: Vec,
    /// The most a length in its own space becomes in the model's.
    most: f32,
    /// How much further its origin can be for each clip added on top.
    sway: f32,
};

fn boundsOf(arena: Allocator, model: *const gltf.Model, primitive: *const gltf.Primitive, moves: *const Moves, by_clips: []const Place, by_hand: []const Place, free: []const bool) error{OutOfMemory}!?PoseBounds {
    const number = primitive.skin orelse return null;
    const skinned = primitive.skin_vertices orelse return null;
    if (number >= model.skins.len) return null;
    const skin = &model.skins[number];
    const vertices = primitive.mesh.vertices;
    if (vertices.len == 0 or skinned.len != vertices.len or skin.inverse_bind.len < skin.joints.len) return null;
    // How far from each joint what it carries is, in the joint's own space.
    const reach = try arena.alloc(f32, skin.joints.len);
    @memset(reach, -1);
    for (vertices, skinned) |*vertex, *follows| {
        const point = math.vec4(vertex.px, vertex.py, vertex.pz, 1);
        var sum: f32 = 0;
        for (follows.joints, follows.weights) |joint, weight| {
            sum += weight;
            if (weight == 0) continue;
            if (!(weight > 0) or joint >= reach.len) return null;
            const from = math.mul(point, skin.inverse_bind[joint]);
            const far = math.length3(from)[0];
            if (!std.math.isFinite(far)) return null;
            reach[joint] = @max(reach[joint], far);
        }
        if (!(@abs(sum - 1) <= 1e-3)) return null;
    }
    var out = PoseBounds{ .by_clips = undefined, .by_hand = undefined, .free = free, .morphs = try morphReaches(model.arena.allocator(), primitive) orelse return null, .stretch = 0, .even = moves.even };
    for ([_][]const Place{ by_clips, by_hand }, [_]*PoseBounds.Reach{ &out.by_clips, &out.by_hand }) |places, into| {
        var low: Vec = @splat(std.math.inf(f32));
        var high: Vec = @splat(-std.math.inf(f32));
        var added: f32 = 0;
        for (skin.joints, reach, skin.inverse_bind[0..skin.joints.len]) |node, far, *undo| {
            if (far < 0) continue;
            if (node >= places.len) return null;
            const place = &places[node];
            const around = math.splat3(place.most * far);
            low = @min(low, place.low - around);
            high = @max(high, place.high + around);
            added = @max(added, place.sway);
            out.stretch = @max(out.stretch, place.most * largest(undo.*) * (1 + spare));
        }
        const larger = math.splat3(spare * math.length3(high - low)[0]);
        low -= larger;
        high += larger;
        into.* = .{ .box = .{ .min = .{ low[0], low[1], low[2] }, .max = .{ high[0], high[1], high[2] } }, .added = if (moves.grows) null else added * (1 + spare) };
        for (into.box.min, into.box.max) |from, to| if (!std.math.isFinite(from) or !std.math.isFinite(to)) return null;
        if (!std.math.isFinite(added)) return null;
    }
    return if (std.math.isFinite(out.stretch)) out else null;
}

/// A mesh with morph targets and no skin stands where its node does.
fn boundsUnskinned(memory: Allocator, primitive: *const gltf.Primitive) error{OutOfMemory}!?PoseBounds {
    var box = Box{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) };
    for (primitive.mesh.vertices) |*vertex| for ([3]f32{ vertex.px, vertex.py, vertex.pz }, 0..) |at, axis| {
        if (!std.math.isFinite(at)) return null;
        box.min[axis] = @min(box.min[axis], at);
        box.max[axis] = @max(box.max[axis], at);
    };
    if (primitive.mesh.vertices.len == 0) return null;
    const still = PoseBounds.Reach{ .box = box, .added = 0 };
    return .{ .by_clips = still, .by_hand = still, .free = &.{}, .morphs = try morphReaches(memory, primitive) orelse return null, .stretch = 1 + spare, .even = true };
}

/// The furthest each whole morph target moves one of the vertices, in `memory`;
/// null for a distance that is no number.
fn morphReaches(memory: Allocator, primitive: *const gltf.Primitive) error{OutOfMemory}!?[]const f32 {
    const morph = if (primitive.morph) |*worn| worn else return &.{};
    const reaches = try memory.alloc(f32, morph.targets.len);
    for (morph.targets, reaches) |*target, *most| {
        most.* = 0;
        for (target.positions) |by| {
            const far = @sqrt(by[0] * by[0] + by[1] * by[1] + by[2] * by[2]);
            if (!std.math.isFinite(far)) return null;
            most.* = @max(most.*, far);
        }
    }
    return reaches;
}

/// The nodes, each after its parent; null when one is its own ancestor.
fn parentsFirst(arena: Allocator, model: *const gltf.Model) error{OutOfMemory}!?[]const u32 {
    const count = model.nodes.len;
    const depths = try arena.alloc(u32, count);
    const starts = try arena.alloc(u32, gltf.max_node_depth + 2);
    @memset(starts, 0);
    for (model.nodes, depths) |*node, *depth| {
        depth.* = 0;
        var at = node.parent;
        while (at) |index| : (depth.* += 1) {
            if (index >= count or depth.* > gltf.max_node_depth) return null;
            at = model.nodes[index].parent;
        }
        if (depth.* > gltf.max_node_depth) return null;
        starts[depth.* + 1] += 1;
    }
    for (starts[1..], starts[0 .. starts.len - 1]) |*start, before| start.* += before;
    const order = try arena.alloc(u32, count);
    for (depths, 0..) |depth, index| {
        order[starts[depth]] = @intCast(index);
        starts[depth] += 1;
    }
    return order;
}

/// `root_motion.rootJoint`, for any skin: the first joint that hangs from none.
fn rootOf(model: *const gltf.Model) ?u32 {
    if (model.skins.len == 0) return null;
    const joints = model.skins[0].joints;
    for (joints) |joint| {
        if (joint >= model.nodes.len) return null;
        const parent = model.nodes[joint].parent orelse return joint;
        if (std.mem.indexOfScalar(u32, joints, parent) == null) return joint;
    }
    return if (joints.len > 0) joints[0] else null;
}

/// The box of the box `low` to `high` placed by `frame`.
fn transformed(low: Vec, high: Vec, frame: Mat) [2]Vec {
    const middle = (low + high) * math.splat3(0.5);
    const half: [4]f32 = (high - low) * math.splat3(0.5);
    const center = math.mul(math.vec4(middle[0], middle[1], middle[2], 1), frame);
    var reach: Vec = @splat(0);
    for (0..3) |axis| reach += @abs(frame[axis]) * math.splat(half[axis]);
    return .{ math.vec3(center[0] - reach[0], center[1] - reach[1], center[2] - reach[2]), math.vec3(center[0] + reach[0], center[1] + reach[1], center[2] + reach[2]) };
}

/// The most a vector grows by going through `matrix`'s three axes: exact where
/// they stand square to each other, and never too little.
fn largest(matrix: Mat) f32 {
    var most: f32 = 0;
    for (0..3) |row| {
        var sum: f32 = 0;
        for (0..3) |other| sum += @abs(math.dot3(matrix[row], matrix[other])[0]);
        most = @max(most, sum);
    }
    return @sqrt(most);
}

/// Its three axes are as long as each other and stand square.
fn isEven(matrix: Mat) bool {
    const size = math.dot3(matrix[0], matrix[0])[0];
    for (0..3) |row| {
        if (!(@abs(math.dot3(matrix[row], matrix[row])[0] - size) <= 2e-3 * size)) return false;
        if (!(@abs(math.dot3(matrix[row], matrix[(row + 1) % 3])[0]) <= 1e-3 * size)) return false;
    }
    return true;
}

fn isFinite(value: Vec) bool {
    return @reduce(.And, @abs(value) <= math.splat(std.math.floatMax(f32)));
}

fn scaleOf(scale: Vec) f32 {
    return @max(@abs(scale[0]), @max(@abs(scale[1]), @abs(scale[2])));
}

/// How much larger than itself a quaternion of this length makes a thing; null
/// for one that is no turn.
fn turnSize(turn: Vec) ?f32 {
    const length = zm.length4(turn)[0];
    const off = @abs(length - 1);
    if (!(off <= not_a_turn)) return null;
    return 1 + 4 * off;
}

fn readKey(values: []const f32, offset: usize, parts: usize) Vec {
    var lanes: [4]f32 = @splat(0);
    for (lanes[0..parts], values[offset..][0..parts]) |*lane, value| lane.* = value;
    return lanes;
}

test {
    _ = @import("pose_bounds_tests.zig");
}
