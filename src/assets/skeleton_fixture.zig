//! **Skeletons for the tests of where a pose can be** (`pose_bounds_tests.zig`,
//! `animation/pose_reach_tests.zig`): random ones with random clips, a skin and
//! two morph targets; and joints in a row, for one rule at a time.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gltf = @import("gltf.zig");
const animator = @import("../animation/animator.zig");
const motion = @import("../animation/motion.zig");
const root_motion = @import("../animation/root_motion.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;
const Pose = @import("../animation/pose.zig").Pose;
const Box = @import("tilemap_chunks.zig").Box;

const Vec = math.Vec;
const Mat = math.Mat;

/// What one random skeleton may have.
pub const Kind = struct {
    grows: bool = false,
    uneven: bool = false,
    curves: bool = false,
    /// Its clips move few of its nodes.
    still: bool = false,
    /// Its clips are another file's, which also move a node its own file gives
    /// as a matrix.
    borrows: bool = false,
};

pub const Maker = struct {
    random: std.Random,
    arena: std.mem.Allocator,
    kind: Kind,

    pub fn between(self: *Maker, low: f32, high: f32) f32 {
        return low + (high - low) * self.random.float(f32);
    }

    pub fn place(self: *Maker, size: f32) Vec {
        return math.vec3(self.between(-size, size), self.between(-size, size), self.between(-size, size));
    }

    pub fn turn(self: *Maker) math.Quat {
        return zm.normalize4(math.vec4(self.between(-1, 1), self.between(-1, 1), self.between(-1, 1), self.between(-1, 1) + 1e-3));
    }

    fn scale(self: *Maker) Vec {
        if (self.kind.uneven) return math.vec3(self.between(0.5, 1.6), self.between(0.5, 1.6), self.between(0.5, 1.6));
        return math.splat3(if (self.random.boolean()) 1 else self.between(0.5, 1.6));
    }

    /// Keys of one channel, as a file has them.
    fn keys(self: *Maker, path: gltf.Path, around: Vec) !gltf.Sampler {
        const count = 1 + self.random.uintLessThan(usize, 4);
        const parts: usize = if (path == .rotation) 4 else 3;
        const how: gltf.Interpolation = if (self.kind.curves and self.random.boolean()) .cubicspline else if (self.random.uintLessThan(u8, 5) == 0) .step else .linear;
        const times = try self.arena.alloc(f32, count);
        for (times, 0..) |*time, index| time.* = @as(f32, @floatFromInt(index)) * 0.4;
        var values: std.ArrayList(f32) = .empty;
        for (0..count) |_| {
            if (how == .cubicspline) for (0..parts) |_| try values.append(self.arena, self.between(-2, 2));
            const value: [4]f32 = switch (path) {
                .rotation => self.turn(),
                .scale => self.scale(),
                else => around + self.place(0.5),
            };
            try values.appendSlice(self.arena, value[0..parts]);
            if (how == .cubicspline) for (0..parts) |_| try values.append(self.arena, self.between(-2, 2));
        }
        return .{ .times = times, .values = values.items, .components = parts, .interpolation = how };
    }

    pub fn model(self: *Maker, arena: *std.heap.ArenaAllocator) !gltf.Model {
        const random = self.random;
        const count = 3 + random.uintLessThan(usize, 9);
        const nodes = try self.arena.alloc(gltf.Node, count);
        for (nodes, 0..) |*node, index| {
            node.* = .{ .translation = self.place(0.6), .rotation = if (random.boolean()) math.qidentity else self.turn() };
            if (self.kind.grows or index == 0) node.scale = self.scale();
            // The first stands over the skeleton, as an exporter's armature
            // does; some of the rest are a file's own matrices.
            if (index > 0) node.parent = @intCast(if (random.uintLessThan(u8, 3) == 0) random.uintLessThan(usize, index) else index - 1);
            node.matrix = math.mul(math.scalingV(node.scale), math.mul(math.quatToMat(node.rotation), math.translationV(node.translation)));
            if (random.uintLessThan(u8, 6) == 0) {
                node.has_matrix = true;
                node.translation = @splat(0);
                node.rotation = math.qidentity;
                node.scale = math.splat3(1);
            }
        }
        const clips = try self.arena.alloc(gltf.Animation, 3);
        for (clips) |*clip| {
            var channels: std.ArrayList(gltf.Channel) = .empty;
            var samplers: std.ArrayList(gltf.Sampler) = .empty;
            for (nodes, 0..) |*node, index| for ([_]gltf.Path{ .translation, .rotation, .scale }) |path| {
                if (index == 0 and random.uintLessThan(u8, 4) != 0) continue;
                const wanted = switch (path) {
                    .translation => random.uintLessThan(u8, 4) == 0,
                    .rotation => random.uintLessThan(u8, 3) != 0,
                    else => self.kind.grows and random.uintLessThan(u8, 4) == 0,
                };
                if (!wanted or (self.kind.still and random.uintLessThan(u8, 10) != 0)) continue;
                try channels.append(self.arena, .{ .node = @intCast(index), .path = path, .sampler = @intCast(samplers.items.len) });
                try samplers.append(self.arena, try self.keys(path, node.translation));
            };
            clip.* = .{ .channels = channels.items, .samplers = samplers.items, .duration = 1.2 };
            if (self.kind.borrows) clip.source = .borrowed;
        }
        for (nodes, 0..) |*node, index| {
            var children: std.ArrayList(u32) = .empty;
            for (nodes, 0..) |*other, child| if (other.parent == @as(u32, @intCast(index))) try children.append(self.arena, @intCast(child));
            node.children = children.items;
        }
        var out = gltf.Model{ .arena = arena, .nodes = nodes, .animations = clips };
        // Bound where the skeleton rests.
        var rest = try Pose.initRest(self.arena, &out);
        const world = try animator.worldMatrices(self.arena, &out, try rest.locals(self.arena, &out));
        const joints = try self.arena.alloc(u32, count - 1);
        const undo = try self.arena.alloc(Mat, count - 1);
        for (joints, undo, 1..) |*joint, *matrix, index| {
            joint.* = @intCast(index);
            matrix.* = zm.inverse(world[index]);
        }
        out.skins = try self.arena.dupe(gltf.Skin, &.{.{ .joints = joints, .inverse_bind = undo }});
        const vertices = try self.arena.alloc(Vertex, 60);
        const follows = try self.arena.alloc(gltf.SkinVertex, vertices.len);
        for (vertices, follows) |*vertex, *follow| {
            const nearest = random.uintLessThan(usize, joints.len);
            const point = world[joints[nearest]][3] + self.place(0.25);
            vertex.* = .{ .px = point[0], .py = point[1], .pz = point[2], .nx = 0, .ny = 1, .nz = 0, .u = 0, .v = 0 };
            follow.* = .{};
            var sum: f32 = 0;
            for (&follow.joints, &follow.weights, 0..) |*joint, *weight, index| {
                joint.* = @intCast(if (index == 0) nearest else random.uintLessThan(usize, joints.len));
                weight.* = if (index == 0) 1 else if (random.boolean()) random.float(f32) else 0;
                sum += weight.*;
            }
            for (&follow.weights) |*weight| weight.* /= sum;
        }
        const targets = try self.arena.alloc(gltf.MorphTarget, 2);
        for (targets) |*target| {
            const moves = try self.arena.alloc([3]f32, vertices.len);
            for (moves) |*by| {
                const lanes: [4]f32 = self.place(0.2);
                by.* = lanes[0..3].*;
            }
            target.* = .{ .positions = moves };
        }
        out.primitives = try self.arena.dupe(gltf.Primitive, &.{.{ .name = "Body", .morph = .{ .targets = targets }, .mesh = .{ .allocator = self.arena, .vertices = vertices, .indices = &.{} }, .transform = math.identity(), .material = null, .skin = 0, .skin_vertices = follows }});
        return out;
    }

    /// A blend of up to three clips at any time, the root's travel taken out of
    /// some.
    pub fn recipe(self: *Maker, of: *const gltf.Model, root: bool) motion.Recipe {
        var out = motion.Recipe{};
        for (0..1 + self.random.uintLessThan(usize, 3)) |_| {
            out.add(.{ .clip = @intCast(self.random.uintLessThan(usize, of.animations.len)), .time = self.between(-0.1, 1.4), .weight = self.between(0.05, 1) });
        }
        if (root) if (root_motion.rootJoint(of)) |joint| {
            out.root = joint;
        };
        return out;
    }
};

/// The furthest any vertex of `pose` is outside `box`, wearing `weights` of the
/// morph targets; 0 or less when all are inside.
pub fn outside(arena: std.mem.Allocator, model: *const gltf.Model, primitive: *const gltf.Primitive, pose: *const Pose, weights: []const f32, box: Box) !f32 {
    const world = try animator.worldMatrices(arena, model, try pose.locals(arena, model));
    return outsideOf(primitive, try animator.jointMatrices(arena, &model.skins[primitive.skin.?], world), weights, box);
}

/// The same for a pose as the GPU takes it.
pub fn outsideOf(primitive: *const gltf.Primitive, matrices: []const Mat, weights: []const f32, box: Box) f32 {
    var furthest: f32 = -std.math.inf(f32);
    for (primitive.mesh.vertices, primitive.skin_vertices.?, 0..) |vertex, follow, index| {
        var point = math.vec4(vertex.px, vertex.py, vertex.pz, 1);
        for (primitive.morph.?.targets, weights[0..primitive.morph.?.targets.len]) |*target, weight| {
            const by = target.positions[index];
            point += math.vec4(by[0], by[1], by[2], 0) * math.splat(weight);
        }
        var at: Vec = @splat(0);
        for (follow.joints, follow.weights) |joint, weight| at += math.mul(point, matrices[joint]) * math.splat(weight);
        const lanes: [4]f32 = at;
        for (box.min, box.max, lanes[0..3]) |low, high, lane| furthest = @max(furthest, @max(low - lane, lane - high));
    }
    return furthest;
}

/// Nodes that hang from each other in a row, all but the first `over` joints of
/// a skin, each with a vertex right on it; and one clip.
pub fn rowOf(arena: *std.heap.ArenaAllocator, over: usize, nodes: []gltf.Node, channels: []const gltf.Channel, samplers: []gltf.Sampler) !gltf.Model {
    const memory = arena.allocator();
    for (nodes, 0..) |*node, index| {
        if (index > 0) node.parent = @intCast(index - 1);
        node.matrix = math.mul(math.scalingV(node.scale), math.mul(math.quatToMat(node.rotation), math.translationV(node.translation)));
    }
    var out = gltf.Model{ .arena = arena, .nodes = nodes, .animations = try memory.dupe(gltf.Animation, &.{.{ .channels = channels, .samplers = samplers, .duration = 1 }}) };
    var rest = try Pose.initRest(memory, &out);
    const world = try animator.worldMatrices(memory, &out, try rest.locals(memory, &out));
    const count = nodes.len - over;
    const joints = try memory.alloc(u32, count);
    const undo = try memory.alloc(Mat, count);
    const vertices = try memory.alloc(Vertex, count);
    const follows = try memory.alloc(gltf.SkinVertex, count);
    const moves = try memory.alloc([3]f32, count);
    for (joints, undo, vertices, follows, moves, 0..) |*joint, *matrix, *vertex, *follow, *by, index| {
        joint.* = @intCast(over + index);
        matrix.* = zm.inverse(world[over + index]);
        const at = world[over + index][3];
        vertex.* = .{ .px = at[0], .py = at[1], .pz = at[2], .nx = 0, .ny = 1, .nz = 0, .u = 0, .v = 0 };
        follow.* = .{ .joints = .{ @intCast(index), 0, 0, 0 }, .weights = .{ 1, 0, 0, 0 } };
        by.* = .{ 0, 1, 0 };
    }
    out.skins = try memory.dupe(gltf.Skin, &.{.{ .joints = joints, .inverse_bind = undo }});
    out.primitives = try memory.dupe(gltf.Primitive, &.{.{
        .name = "Body",
        .morph = .{ .targets = try memory.dupe(gltf.MorphTarget, &.{.{ .positions = moves }}) },
        .mesh = .{ .allocator = memory, .vertices = vertices, .indices = &.{} },
        .transform = math.identity(),
        .material = null,
        .skin = 0,
        .skin_vertices = follows,
    }});
    return out;
}
