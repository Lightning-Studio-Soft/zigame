//! **A skeleton, understood** (docs/PHYSICS.md → "A body from a skeleton"):
//! which bone is the hips, which chains are legs, arms, a tail or wings, where
//! the front is. What fits a physics body to a character reads it
//! (`physics/body_fit.zig`), and so does anything that must find the same limb
//! on two different characters.
//!
//! Three things are put together, in this order:
//!
//! 1. **The flesh.** Every skinned vertex stands somewhere at rest and follows
//!    one bone most. A bone no vertex follows and no other bone hangs from is
//!    not part of the body, and how far a chain's flesh reaches says how big
//!    it is.
//! 2. **The shape.** The hips are the first bone everything else hangs from.
//!    The trunk runs on through the bones in the middle; what leaves it
//!    sideways is a limb. A limb that stands on the ground is a leg, whatever
//!    its name (a fox's `LeftForeArm`).
//! 3. **The names** (`bone_names.zig`), where they say something: which side,
//!    which joint, and what only rides along (fingers, hair, twist bones).
//!    With no name at all the shape decides alone.
//!
//! Every position is in the engine's frame, as the model is drawn at rest:
//! metres, +Y up, the import settings applied.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const bone_names = @import("bone_names.zig");
const limb_ik = @import("limb_ik.zig");
const sampling = @import("animator.zig");

const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Mat = math.Mat;
pub const Side = bone_names.Side;
pub const Name = bone_names.Name;

/// No bone.
pub const no_node: u32 = std.math.maxInt(u32);

/// What a bone is to the body.
pub const Role = enum(u8) {
    /// Not a bone of the body: above the hips, or no bone at all.
    none,
    pelvis,
    spine,
    /// The trunk's last bones, the arms' or the front legs'.
    chest,
    neck,
    head,
    /// A collarbone, a shoulder blade: it goes with the chest.
    collar,
    upper_arm,
    forearm,
    hand,
    thigh,
    shin,
    /// The foot, or a four-legged animal's from the hock down.
    foot,
    tail,
    wing,
    /// A bone of a chain that is none of these: a tentacle, a snake.
    chain,
    /// It goes with the bone above it: fingers, toes, twist bones, the face,
    /// hair, clothes, whatever is too small to matter.
    rider,
};

/// What a chain hanging from the trunk is.
pub const LimbKind = enum(u8) { arm, leg, tail, wing, chain };

/// One chain hanging from the trunk.
pub const Limb = struct {
    kind: LimbKind,
    side: Side,
    /// The trunk bone it hangs from.
    from: u32,
    /// Its bones from the body out, riders left out.
    bones: []const u32,
};

/// A vertex at rest, the bone it follows most, and how much it follows each
/// of its four (shares of 1; the bone of a zero share means nothing).
pub const Point = struct { at: [3]f32, bone: u32, bones: [4]u32, shares: [4]f32 };

pub const Error = error{
    /// No part of the model is skinned to a skeleton, or its bones make none
    /// (`whyNone`).
    NoSkeleton,
    OutOfMemory,
};

/// What `error.NoSkeleton` means for `model`, to go on after its name.
pub fn whyNone(model: *const gltf.Model) []const u8 {
    if (model.skins.len == 0) return "has no skeleton";
    return "has bones that make no skeleton: they move no vertex, hang from each other in a circle, or stand farther apart than a world is wide";
}

/// Past this along any axis, in its own units, a model is no character: its
/// weight and its sizes are no numbers any more.
const edge: f32 = 1e9;

/// Most vertices looked at: a denser model gives every second one, or every
/// third…
const max_points = 60_000;

/// Shares of the body's size below which something is too small to matter:
/// a limb, a chain's next bone.
const limb_share = 0.06;
const bone_share = 0.04;
/// How far off the middle a chain's flesh is before it is a side's.
const lateral_share = 0.03;
/// How near the ground a leg's flesh comes, as a share of the height.
const ground_share = 0.1;
/// Bones of a nameless chain before it is a tentacle and no arm.
const tentacle_bones = 6;

pub const Rig = struct {
    arena: std.heap.ArenaAllocator,
    /// By node of the model.
    names: []const Name = &.{},
    roles: []Role = &.{},
    sides: []Side = &.{},
    /// The nearest bone above each bone, `no_node` for the first.
    parents: []const u32 = &.{},
    /// Every node's place at rest, the import settings applied.
    rest: []const Mat = &.{},
    /// How far each bone's flesh reaches from it, everything under it included.
    reach: []const f32 = &.{},
    points: []const Point = &.{},
    pelvis: u32 = 0,
    /// The hips and the bones above them up to the last that carries a limb.
    trunk: []const u32 = &.{},
    /// The neck's bones, then the head, after the trunk.
    neck: []const u32 = &.{},
    limbs: []const Limb = &.{},
    /// The character's own left and front, level and square to each other.
    left: Vec = math.vec3(1, 0, 0),
    front: Vec = math.vec3(0, 0, 1),
    /// The box round the flesh at rest.
    bounds: gltf.Bounds = .empty,
    /// The longest side of that box.
    size: f32 = 0,

    pub fn deinit(self: *Rig) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Where `node` stands at rest.
    pub fn origin(self: *const Rig, node: u32) Vec {
        return limb_ik.positionOf(self.rest[node]);
    }

    /// The bone of the body `node` goes with: itself, or the nearest above it
    /// that does not only ride along. Null above the hips.
    pub fn owner(self: *const Rig, node: u32) ?u32 {
        var walk = node;
        var steps: u32 = 0;
        while (walk < self.roles.len and steps <= gltf.max_node_depth) : (steps += 1) {
            switch (self.roles[walk]) {
                .none => {},
                .rider => {},
                else => return walk,
            }
            walk = if (self.parents[walk] != no_node) self.parents[walk] else return null;
        }
        return null;
    }

    /// The height the flesh stands.
    pub fn height(self: *const Rig) f32 {
        return self.bounds.max[1] - self.bounds.min[1];
    }

    /// The head, or null (a worm, a table).
    pub fn head(self: *const Rig) ?u32 {
        const last = if (self.neck.len > 0) self.neck[self.neck.len - 1] else return null;
        return if (self.roles[last] == .head) last else null;
    }

    /// How many limbs are of `kind`.
    pub fn count(self: *const Rig, kind: LimbKind) usize {
        var total: usize = 0;
        for (self.limbs) |limb| total += @intFromBool(limb.kind == kind);
        return total;
    }

    /// One line on what it is: `2 legs, 2 arms, a head`.
    pub fn write(self: *const Rig, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var any = false;
        for ([_]struct { LimbKind, []const u8, []const u8 }{
            .{ .leg, "leg", "legs" },
            .{ .arm, "arm", "arms" },
            .{ .wing, "wing", "wings" },
            .{ .tail, "tail", "tails" },
            .{ .chain, "chain", "chains" },
        }) |entry| {
            const total = self.count(entry[0]);
            if (total == 0) continue;
            if (any) try writer.writeAll(", ");
            try writer.print("{d} {s}", .{ total, if (total == 1) entry[1] else entry[2] });
            any = true;
        }
        if (self.head() != null) {
            try writer.writeAll(if (any) ", a head" else "a head");
            any = true;
        }
        if (!any) try writer.writeAll("one chain of bones");
    }
};

/// Understand `model`'s skeleton. `import_root` is its import settings' matrix
/// (`library.Entry.import_root`), the identity for a model as its file has it.
pub fn of(allocator: Allocator, model: *const gltf.Model, import_root: Mat) Error!Rig {
    var rig = Rig{ .arena = std.heap.ArenaAllocator.init(allocator) };
    errdefer rig.arena.deinit();
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    var builder = Builder{ .rig = &rig, .keep = rig.arena.allocator(), .scratch = scratch_state.allocator(), .model = model };
    try builder.run(import_root);
    return rig;
}

const Builder = struct {
    rig: *Rig,
    /// What the rig keeps, and what only the reading needs.
    keep: Allocator,
    scratch: Allocator,
    model: *const gltf.Model,
    is_bone: []bool = &.{},
    children: []std.ArrayList(u32) = &.{},
    /// Points under each bone, itself included.
    weight: []u32 = &.{},
    /// The sum of those points, and the lowest.
    sum: [][3]f64 = &.{},
    low: []f32 = &.{},
    limbs: std.ArrayList(Limb) = .empty,
    trunk: std.ArrayList(u32) = .empty,
    named_sides: bool = false,

    fn run(self: *Builder, import_root: Mat) Error!void {
        const node_count = self.model.nodes.len;
        const rig = self.rig;
        const world = try limb_ik.restWorld(self.scratch, self.model);
        const rest = try self.keep.alloc(Mat, node_count);
        for (rest, world) |*placed, matrix| placed.* = math.mul(matrix, import_root);
        rig.rest = rest;
        const names = try self.keep.alloc(Name, node_count);
        for (names, self.model.nodes) |*name, node| name.* = bone_names.read(node.name);
        rig.names = names;
        rig.roles = try self.keep.alloc(Role, node_count);
        @memset(rig.roles, .none);
        rig.sides = try self.keep.alloc(Side, node_count);
        for (rig.sides, names) |*side, name| side.* = name.side;

        try self.findBones();
        try self.placePoints(world, import_root);
        if (rig.points.len == 0) return error.NoSkeleton;
        try self.weigh();
        if (!self.isWithin()) return error.NoSkeleton;
        rig.pelvis = self.findPelvis() orelse return error.NoSkeleton;
        self.findSides();
        try self.walkTrunk();
        self.turnToFront();
        try self.nameLimbs();
        self.nameTrunk();
    }

    /// Every joint of a skin something is drawn with, and the nodes between
    /// two of them.
    fn findBones(self: *Builder) !void {
        const nodes = self.model.nodes;
        self.is_bone = try self.scratch.alloc(bool, nodes.len);
        @memset(self.is_bone, false);
        for (self.model.primitives) |primitive| {
            const skin = primitive.skin orelse continue;
            if (skin >= self.model.skins.len) continue;
            for (self.model.skins[skin].joints) |joint| {
                if (joint < nodes.len) self.is_bone[joint] = true;
            }
        }
        const is_joint = try self.scratch.dupe(bool, self.is_bone);
        for (is_joint, 0..) |joint, index| {
            if (!joint) continue;
            var walk = nodes[index].parent;
            var steps: u32 = 0;
            while (walk) |above| : (steps += 1) {
                if (is_joint[above] or steps > gltf.max_node_depth) break;
                walk = nodes[above].parent;
            }
            const top = walk orelse continue;
            walk = nodes[index].parent;
            while (walk) |above| {
                if (above == top) break;
                self.is_bone[above] = true;
                walk = nodes[above].parent;
            }
        }
        const parents = try self.keep.alloc(u32, nodes.len);
        self.children = try self.scratch.alloc(std.ArrayList(u32), nodes.len);
        @memset(self.children, .empty);
        for (parents, 0..) |*parent, index| {
            parent.* = no_node;
            if (!self.is_bone[index]) continue;
            var walk = nodes[index].parent;
            var steps: u32 = 0;
            while (walk) |above| : (steps += 1) {
                if (steps > gltf.max_node_depth) break;
                if (self.is_bone[above]) {
                    parent.* = above;
                    try self.children[above].append(self.scratch, @intCast(index));
                    break;
                }
                walk = nodes[above].parent;
            }
        }
        self.rig.parents = parents;
    }

    /// The skinned vertices where they stand at rest, each with the bone it
    /// follows most.
    fn placePoints(self: *Builder, world: []const Mat, import_root: Mat) !void {
        var total: usize = 0;
        for (self.model.primitives) |primitive| {
            if (primitive.skin != null) total += (primitive.skin_vertices orelse continue).len;
        }
        const stride = total / max_points + 1;
        var points: std.ArrayList(Point) = .empty;
        var bounds = gltf.Bounds.empty;
        for (self.model.primitives) |primitive| {
            const skin_index = primitive.skin orelse continue;
            if (skin_index >= self.model.skins.len) continue;
            const skin = &self.model.skins[skin_index];
            const influences = primitive.skin_vertices orelse continue;
            const matrices = try sampling.jointMatrices(self.scratch, skin, world);
            var index: usize = 0;
            while (index < influences.len and index < primitive.mesh.vertices.len) : (index += stride) {
                const influence = influences[index];
                var heaviest: usize = 0;
                var total_weight: f32 = 0;
                var follows: [4]u32 = @splat(0);
                var shares: [4]f32 = @splat(0);
                const known = for (0..4) |lane| {
                    if (!(influence.weights[lane] > 0)) continue;
                    if (influence.joints[lane] >= skin.joints.len) break false;
                    follows[lane] = skin.joints[influence.joints[lane]];
                    shares[lane] = influence.weights[lane];
                    total_weight += shares[lane];
                    if (shares[lane] > shares[heaviest]) heaviest = lane;
                } else true;
                if (!known or !(total_weight > 0) or !std.math.isFinite(total_weight)) continue;
                for (&shares) |*share| share.* /= total_weight;
                const vertex = primitive.mesh.vertices[index];
                const placed = sampling.skinPosition(influence, matrices, math.vec3(vertex.px, vertex.py, vertex.pz));
                const at = gltf.placePoint(import_root, .{ placed[0], placed[1], placed[2] });
                if (!(std.math.isFinite(at[0]) and std.math.isFinite(at[1]) and std.math.isFinite(at[2]))) continue;
                bounds.include(at);
                try points.append(self.keep, .{ .at = at, .bone = follows[heaviest], .bones = follows, .shares = shares });
            }
        }
        self.rig.points = points.items;
        self.rig.bounds = bounds;
        for (0..3) |axis| self.rig.size = @max(self.rig.size, bounds.max[axis] - bounds.min[axis]);
    }

    /// Fold every point into the bones above it.
    fn weigh(self: *Builder) !void {
        const count = self.model.nodes.len;
        self.weight = try self.scratch.alloc(u32, count);
        @memset(self.weight, 0);
        self.sum = try self.scratch.alloc([3]f64, count);
        @memset(self.sum, .{ 0, 0, 0 });
        self.low = try self.scratch.alloc(f32, count);
        @memset(self.low, std.math.inf(f32));
        const reach = try self.keep.alloc(f32, count);
        @memset(reach, 0);
        for (self.rig.points) |point| {
            var walk = point.bone;
            var steps: u32 = 0;
            while (walk != no_node and steps <= gltf.max_node_depth) : (steps += 1) {
                self.weight[walk] += 1;
                for (0..3) |axis| self.sum[walk][axis] += point.at[axis];
                self.low[walk] = @min(self.low[walk], point.at[1]);
                reach[walk] = @max(reach[walk], math.length3(vecOf(point.at) - self.rig.origin(walk))[0]);
                walk = self.rig.parents[walk];
            }
        }
        self.rig.reach = reach;
    }

    /// Whether all of its flesh, and every bone that moves some, is this side
    /// of `edge`.
    fn isWithin(self: *const Builder) bool {
        const bounds = self.rig.bounds;
        for (0..3) |axis| if (!(bounds.min[axis] >= -edge and bounds.max[axis] <= edge)) return false;
        for (self.weight, 0..) |weight, bone| {
            if (weight == 0) continue;
            if (!@reduce(.And, @abs(self.rig.origin(@intCast(bone))) <= math.splat3(edge))) return false;
        }
        return true;
    }

    /// The first bone everything hangs from: down from the heaviest root while
    /// one child holds all but a hundredth of the flesh. No farther than the
    /// hips where a name says which they are: long hair can be nearly all of it.
    fn findPelvis(self: *Builder) ?u32 {
        var top: ?u32 = null;
        for (self.is_bone, 0..) |bone, index| {
            if (!bone or self.rig.parents[index] != no_node) continue;
            if (top == null or self.weight[index] > self.weight[top.?]) top = @intCast(index);
        }
        var current = top orelse return null;
        const total = self.weight[current];
        if (total == 0) return null;
        var steps: usize = 0;
        while (steps < self.model.nodes.len) : (steps += 1) {
            const heavy = for (self.children[current].items) |child| {
                if (@as(u64, self.weight[child]) * 100 >= @as(u64, total) * 99) break child;
            } else break;
            const names = self.rig.names;
            if (names[current].kind == .pelvis and names[heavy].kind != .pelvis) break;
            current = heavy;
        }
        return current;
    }

    /// Which way is left: from the bones' names, else from the plane the
    /// skeleton mirrors in (facing +Z, or +X for one that lies along X).
    fn findSides(self: *Builder) void {
        var sums = [2]Vec{ math.vec3_zero, math.vec3_zero };
        var counts = [2]f32{ 0, 0 };
        for (self.is_bone, self.rig.names, 0..) |bone, name, index| {
            if (!bone or name.side == .middle) continue;
            const lane: usize = if (name.side == .left) 0 else 1;
            sums[lane] += self.rig.origin(@intCast(index));
            counts[lane] += 1;
        }
        if (counts[0] > 0 and counts[1] > 0) {
            var across = sums[0] / math.splat3(counts[0]) - sums[1] / math.splat3(counts[1]);
            across[1] = 0;
            if (math.length3(across)[0] > 0.02 * self.rig.size) {
                self.named_sides = true;
                return self.face(squared(limb_ik.normalized(across)));
            }
        }
        for (self.rig.sides) |*side| side.* = .middle;
        self.face(if (self.mirrors(0) >= self.mirrors(2)) math.vec3(1, 0, 0) else math.vec3(0, 0, -1));
    }

    fn face(self: *Builder, left: Vec) void {
        self.rig.left = left;
        self.rig.front = math.cross3(left, math.vec3_up);
    }

    /// How many bones have a twin across the plane square to `axis`, less
    /// those that have none.
    fn mirrors(self: *const Builder, axis: usize) i32 {
        const middle = pointOf(self.rig.origin(self.rig.pelvis))[axis];
        const near = lateral_share * self.rig.size;
        var score: i32 = 0;
        for (self.is_bone, 0..) |bone, index| {
            if (!bone) continue;
            var twin = pointOf(self.rig.origin(@intCast(index)));
            if (@abs(twin[axis] - middle) < near) continue;
            twin[axis] = 2 * middle - twin[axis];
            const found = for (self.is_bone, 0..) |other, other_index| {
                if (other and math.length3(self.rig.origin(@intCast(other_index)) - vecOf(twin))[0] < near) break true;
            } else false;
            score += if (found) 1 else -1;
        }
        return score;
    }

    /// How far left of the hips a bone's flesh is, everything under it
    /// included (its own place when it has none).
    fn sideways(self: *const Builder, bone: u32) f32 {
        const from = self.rig.origin(self.rig.pelvis);
        return math.dot3(self.centre(bone) - from, self.rig.left)[0];
    }

    fn centre(self: *const Builder, bone: u32) Vec {
        if (self.weight[bone] == 0) return self.rig.origin(bone);
        const share = 1.0 / @as(f64, @floatFromInt(self.weight[bone]));
        const sum = self.sum[bone];
        return math.vec3(@floatCast(sum[0] * share), @floatCast(sum[1] * share), @floatCast(sum[2] * share));
    }

    fn isLateral(self: *const Builder, bone: u32) bool {
        if (self.named_sides and self.rig.names[bone].side != .middle) return true;
        return @abs(self.sideways(bone)) > lateral_share * self.rig.size;
    }

    /// Big enough, and not something that only rides along.
    fn matters(self: *const Builder, bone: u32, share: f32) bool {
        const kind = self.rig.names[bone].kind;
        if (kind != .twist and kind.rides()) return false;
        return self.weight[bone] > 0 and self.rig.reach[bone] >= share * self.rig.size;
    }

    /// From the hips on through the middle, a limb for everything that leaves
    /// sideways, a tail or a chain for what is left.
    fn walkTrunk(self: *Builder) !void {
        var current = self.rig.pelvis;
        while (self.trunk.items.len < self.model.nodes.len) {
            try self.trunk.append(self.keep, current);
            var next: ?u32 = null;
            var best: f32 = -std.math.inf(f32);
            for (self.children[current].items) |child| {
                if (self.isLateral(child) or self.rig.names[child].kind == .tail) continue;
                if (!self.matters(child, bone_share)) continue;
                const score = self.trunkScore(child, 0);
                if (score > best) {
                    best = score;
                    next = child;
                }
            }
            // One lone chain backwards from the hips is a tail, not a spine.
            if (next) |child| {
                if (best < 1 and self.trunk.items.len == 1 and self.pointsBack(child) and self.hasLimb(current)) next = null;
            }
            for (self.children[current].items) |child| {
                if (next != null and child == next.?) continue;
                try self.leaveTrunk(current, child, 0);
            }
            current = next orelse break;
        }
        self.rig.trunk = self.trunk.items;
        self.rig.limbs = self.limbs.items;
    }

    /// A child of the trunk the trunk does not go on through: a limb, or a
    /// middle bone that only carries limbs (a `pelvis` beside the `spine`
    /// under one root), which rides on the trunk bone and gives it its limbs.
    fn leaveTrunk(self: *Builder, from: u32, child: u32, depth: u32) !void {
        if (depth > gltf.max_node_depth or self.isLateral(child) or !self.hasLimb(child)) return self.addLimb(from, child);
        for (self.children[child].items) |below| try self.leaveTrunk(from, below, depth + 1);
    }

    /// How much a middle bone looks like the trunk going on: the limbs and the
    /// named bones along it, then how far it reaches forward and up.
    fn trunkScore(self: *const Builder, bone: u32, depth: u32) f32 {
        if (depth > gltf.max_node_depth) return 0;
        var score: f32 = 0;
        switch (self.rig.names[bone].kind) {
            .pelvis, .spine, .chest, .neck, .head => score += 100,
            else => {},
        }
        for (self.children[bone].items) |child| {
            if (self.isLateral(child)) {
                if (self.matters(child, limb_share)) score += 10;
            } else if (self.matters(child, bone_share)) {
                score += self.trunkScore(child, depth + 1);
            }
        }
        if (depth == 0) {
            const along = self.centre(bone) - self.rig.origin(self.rig.parents[bone]);
            score += 0.5 * math.dot3(limb_ik.normalized(along), limb_ik.normalized(self.rig.front + math.vec3_up))[0];
        }
        return score;
    }

    fn pointsBack(self: *const Builder, bone: u32) bool {
        const along = limb_ik.normalized(self.centre(bone) - self.rig.origin(self.rig.parents[bone]));
        return math.dot3(along, self.rig.front)[0] < -0.3;
    }

    fn hasLimb(self: *const Builder, bone: u32) bool {
        for (self.children[bone].items) |child| {
            if (self.isLateral(child) and self.matters(child, limb_share)) return true;
        }
        return false;
    }

    /// `child` of the trunk bone `from` as a limb, when it is one.
    fn addLimb(self: *Builder, from: u32, child: u32) !void {
        if (!self.matters(child, limb_share)) return;
        const lateral = self.isLateral(child);
        var line: std.ArrayList(u32) = .empty;
        try self.mainLine(child, &line);
        if (line.items.len == 0) return;
        const side: Side = blk: {
            if (!lateral) break :blk .middle;
            for (line.items) |bone| {
                if (self.named_sides and self.rig.names[bone].side != .middle) break :blk self.rig.names[bone].side;
            }
            break :blk if (self.sideways(child) > 0) .left else .right;
        };
        try self.limbs.append(self.keep, .{
            .kind = self.kindOf(line.items, child, lateral),
            .side = side,
            .from = from,
            .bones = line.items,
        });
    }

    /// The bones of a limb: at each fork the child that reaches farthest, up
    /// to a hand (a fork of many) or a bone too small to matter.
    fn mainLine(self: *const Builder, first: u32, line: *std.ArrayList(u32)) !void {
        var current = first;
        while (line.items.len < self.model.nodes.len) {
            const kind = self.rig.names[current].kind;
            if (kind != .twist) try line.append(self.keep, current);
            if (kind == .hand) return;
            var next: ?u32 = null;
            var alike: usize = 0;
            for (self.children[current].items) |child| {
                if (!self.matters(child, bone_share)) continue;
                if (self.rig.names[child].kind == .twist and self.children[child].items.len == 0) continue;
                if (next == null or self.rig.reach[child] > self.rig.reach[next.?]) next = child;
            }
            const farthest = next orelse return;
            for (self.children[current].items) |child| {
                alike += @intFromBool(self.matters(child, bone_share) and self.rig.reach[child] > 0.5 * self.rig.reach[farthest]);
            }
            if (alike >= 3) return;
            current = farthest;
        }
    }

    fn kindOf(self: *const Builder, line: []const u32, child: u32, lateral: bool) LimbKind {
        var arm = false;
        for (line) |bone| {
            const kind = self.rig.names[bone].kind;
            if (kind == .tail) return .tail;
            if (kind == .wing) return .wing;
            if (kind.ofLeg()) return .leg;
            arm = arm or kind.ofArm() or kind == .collar;
        }
        const ground = self.rig.bounds.min[1];
        const stands = self.low[child] - ground < ground_share * self.rig.height();
        if (lateral and stands and self.low[child] < self.rig.origin(line[0])[1] - 0.25 * self.rig.reach[child]) return .leg;
        if (arm) return .arm;
        if (!lateral) return if (self.pointsBack(child)) .tail else .chain;
        return if (line.len >= tentacle_bones) .chain else .arm;
    }

    /// With no side named, the front is where the head is on an animal, where
    /// the toes point on anything else.
    fn turnToFront(self: *Builder) void {
        if (self.named_sides) return;
        const rig = self.rig;
        const last = self.trunk.items[self.trunk.items.len - 1];
        var along = math.dot3(self.centre(last) - rig.origin(rig.pelvis), rig.front)[0];
        if (@abs(along) < 0.25 * rig.size) {
            along = 0;
            for (rig.limbs) |limb| {
                if (limb.kind != .leg) continue;
                const end = limb.bones[limb.bones.len - 1];
                along += math.dot3(self.centre(end) - rig.origin(end), rig.front)[0];
            }
            if (@abs(along) < 0.01 * rig.size) return;
        }
        if (along >= 0) return;
        self.face(-rig.left);
        for (self.limbs.items) |*limb| {
            limb.side = limb.side.other();
            limb.kind = self.kindOf(limb.bones, limb.bones[0], limb.side != .middle);
        }
    }

    /// A role for each bone of each limb, by its name where it has one, else
    /// by its place in the line.
    fn nameLimbs(self: *Builder) !void {
        const rig = self.rig;
        // A nameless sideways chain that stands on nothing is a wing on what
        // already has four legs.
        const legs = rig.count(.leg);
        for (self.limbs.items) |*limb| {
            if (limb.kind != .arm or legs < 4) continue;
            const named = for (limb.bones) |bone| {
                if (rig.names[bone].kind.ofArm()) break true;
            } else false;
            if (!named) limb.kind = .wing;
        }
        for (self.children) |children| {
            for (children.items) |bone| rig.roles[bone] = .rider;
        }
        // What is above the hips is no part of the body.
        for (rig.parents, 0..) |_, index| {
            if (self.is_bone[index] and !self.isUnder(@intCast(index), rig.pelvis)) rig.roles[index] = .none;
        }
        for (self.limbs.items) |limb| {
            for (limb.bones, 0..) |bone, place| {
                rig.sides[bone] = limb.side;
                rig.roles[bone] = switch (limb.kind) {
                    .arm => self.jointOf(limb.bones, place, .{ .upper_arm, .forearm, .hand }),
                    .leg => self.jointOf(limb.bones, place, .{ .thigh, .shin, .foot }),
                    .tail => .tail,
                    .wing => if (rig.names[bone].kind == .collar) .collar else .wing,
                    .chain => .chain,
                };
            }
        }
    }

    fn isUnder(self: *const Builder, bone: u32, above: u32) bool {
        var walk = bone;
        var steps: u32 = 0;
        while (walk != no_node and steps <= gltf.max_node_depth + 1) : (steps += 1) {
            if (walk == above) return true;
            walk = self.rig.parents[walk];
        }
        return false;
    }

    /// Which of a limb's three stretches (`stretches`, from the body out) the
    /// bone at `place` belongs to.
    fn jointOf(self: *const Builder, line: []const u32, place: usize, stretches: [3]Role) Role {
        const stretch = self.stretchOf(line, place) orelse return .collar;
        return stretches[@min(stretch, 2)];
    }

    /// 0 the upper stretch, 1 the lower, 2 the hand or foot; null for a
    /// collarbone or shoulder blade ahead of them.
    fn stretchOf(self: *const Builder, line: []const u32, place: usize) ?usize {
        const names = self.rig.names;
        var named = false;
        for (line) |bone| named = named or namedStretch(names[bone].kind) != null;
        if (!named) {
            const ahead: usize = @intFromBool(self.leadsIn(line));
            if (place < ahead) return null;
            const after = place - ahead;
            // More joints than three: every one between the first and the last
            // bends like a knee.
            const joints = line.len - ahead;
            if (joints > 4 and after > 0) return if (after + 1 == joints) 2 else 1;
            return @min(after, 2);
        }
        // Named: each name says its stretch, a nameless bone is the one's
        // before it, and `arm`, `leg` and `shoulder` depend on what follows.
        var stretch: ?usize = null;
        for (line[0 .. place + 1], 0..) |bone, index| {
            const kind = names[bone].kind;
            const next: ?bone_names.Kind = if (index + 1 < line.len) names[line[index + 1]].kind else null;
            switch (kind) {
                .collar => {},
                .shoulder => {
                    const collar = next != null and (next.? == .arm or next.? == .upper_arm or next.? == .thigh or next.? == .leg);
                    if (!collar) stretch = 0;
                },
                // A run of `leg` bones is counted off; one alone after a
                // thigh is the shin.
                .arm, .leg => stretch = if (stretch) |before| @min(before + 1, 2) else 0,
                else => if (namedStretch(kind)) |says| {
                    stretch = says;
                } else if (stretch) |before| {
                    stretch = before;
                },
            }
        }
        return stretch;
    }

    fn namedStretch(kind: bone_names.Kind) ?usize {
        return switch (kind) {
            .upper_arm, .thigh, .shoulder, .arm, .leg => 0,
            .forearm, .shin => 1,
            .hand, .foot => 2,
            else => null,
        };
    }

    /// Whether a nameless limb starts with a short bone that only carries the
    /// next: a collarbone, a shoulder blade, half a pelvis.
    fn leadsIn(self: *const Builder, line: []const u32) bool {
        if (line.len < 3) return false;
        const first = self.lengthOf(line, 0);
        return first < (if (line.len >= 4) @as(f32, 0.7) else 0.35) * self.lengthOf(line, 1);
    }

    fn lengthOf(self: *const Builder, line: []const u32, place: usize) f32 {
        if (place + 1 >= line.len) return self.rig.reach[line[place]];
        return math.length3(self.rig.origin(line[place + 1]) - self.rig.origin(line[place]))[0];
    }

    /// The trunk's roles, and where the neck starts: after the last bone that
    /// carries a limb, or at the first bone called neck or head.
    fn nameTrunk(self: *Builder) void {
        const rig = self.rig;
        const line = self.trunk.items;
        var limbs_at: usize = 0;
        var any_limb = false;
        for (line, 0..) |bone, place| {
            for (rig.limbs) |limb| {
                if (limb.from != bone or limb.kind == .chain or limb.kind == .tail) continue;
                limbs_at = place;
                any_limb = true;
            }
        }
        var ends = line.len;
        for (line, 0..) |bone, place| {
            if (place == 0) continue;
            const kind = rig.names[bone].kind;
            if (kind == .neck or kind == .head) {
                ends = place;
                break;
            }
        }
        if (ends == line.len and any_limb and limbs_at > 0) ends = limbs_at + 1;
        // Legs and one more bone: a body and a head on it, not a second trunk.
        if (ends == line.len and any_limb and line.len > 2) ends = line.len - 1;
        rig.trunk = line[0..ends];
        rig.neck = line[ends..];
        for (rig.trunk, 0..) |bone, place| {
            rig.roles[bone] = if (place == 0) .pelvis else if (!any_limb) .chain else if (place == limbs_at or rig.names[bone].kind == .chest) .chest else .spine;
        }
        for (rig.neck, 0..) |bone, place| {
            const last = place + 1 == rig.neck.len;
            const named = rig.names[bone].kind;
            rig.roles[bone] = if (named == .head or (last and named != .neck)) .head else .neck;
        }
    }
};

fn vecOf(point: [3]f32) Vec {
    return math.vec3(point[0], point[1], point[2]);
}

fn pointOf(at: Vec) [3]f32 {
    return .{ at[0], at[1], at[2] };
}

/// A level direction within 15° of an axis, as that axis: a character modelled
/// a hair askew still faces straight.
fn squared(direction: Vec) Vec {
    const near = @cos(std.math.degreesToRadians(15.0));
    for ([_]Vec{ math.vec3(1, 0, 0), math.vec3(-1, 0, 0), math.vec3(0, 0, 1), math.vec3(0, 0, -1) }) |axis| {
        if (math.dot3(direction, axis)[0] > near) return axis;
    }
    return direction;
}

test {
    _ = @import("rig_tests.zig");
}
