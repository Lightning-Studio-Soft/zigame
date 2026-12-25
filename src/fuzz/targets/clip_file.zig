//! Fuzz target: the clips a model borrows (`<model>.glb.clips.json`,
//! `animation/clip_file.zig`) — what gives a character another's walk, and what
//! `zigame check` reads. What parses is borrowed the way every loader does it,
//! from one small skeleton to another with other names: each clip that comes out
//! must be one a pose can be sampled from (its nodes there, its keys whole, its
//! turns turns, every place finite), whatever bones were paired, turned and
//! stretched. Written and read again, the file gives the same bytes.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const gltf = @import("../../assets/gltf.zig");
const math = @import("../../math/vec.zig");
const mesh = @import("../../scene/mesh/mesh.zig");
const clip_file = @import("../../animation/clip_file.zig");
const pose_mod = @import("../../animation/pose.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// A model's `*.clips.json` (`animation/clip_file.zig`).
pub const target = Target{
    .name = "clip_file",
    .format = .json,
    .run = runClips,
    .dictionary = &.{
        "clips",           "bones",          "turns",  "stride",  "feet",
        "hands",           "Walk",           "Wave",   "Hips",    "LeftArm",
        "LeftForeArm",     "LeftHand",       "pelvis", "thigh_l", "foot_l",
        "assets/hero.glb", "assets/fox.glb", "0.001",  "1000",    "-1000000",
        "true",            "false",
    },
};

const Bone = struct { name: []const u8, other: []const u8, parent: ?u32, at: [3]f32 };

/// A person cut short, with the names of each of the two.
const bones = [_]Bone{
    .{ .name = "Hips", .other = "pelvis", .parent = null, .at = .{ 0, 0.9, 0 } },
    .{ .name = "Spine", .other = "spine_01", .parent = 0, .at = .{ 0, 1.1, 0 } },
    .{ .name = "Head", .other = "head", .parent = 1, .at = .{ 0, 1.5, 0 } },
    .{ .name = "LeftArm", .other = "upperarm_l", .parent = 1, .at = .{ 0.18, 1.4, 0 } },
    .{ .name = "LeftForeArm", .other = "lowerarm_l", .parent = 3, .at = .{ 0.44, 1.4, 0 } },
    .{ .name = "LeftHand", .other = "hand_l", .parent = 4, .at = .{ 0.68, 1.4, 0 } },
    .{ .name = "RightArm", .other = "upperarm_r", .parent = 1, .at = .{ -0.18, 1.4, 0 } },
    .{ .name = "RightForeArm", .other = "lowerarm_r", .parent = 6, .at = .{ -0.44, 1.4, 0 } },
    .{ .name = "RightHand", .other = "hand_r", .parent = 7, .at = .{ -0.68, 1.4, 0 } },
    .{ .name = "LeftUpLeg", .other = "thigh_l", .parent = 0, .at = .{ 0.1, 0.86, 0 } },
    .{ .name = "LeftLeg", .other = "calf_l", .parent = 9, .at = .{ 0.1, 0.48, 0.01 } },
    .{ .name = "LeftFoot", .other = "foot_l", .parent = 10, .at = .{ 0.1, 0.08, 0 } },
    .{ .name = "RightUpLeg", .other = "thigh_r", .parent = 0, .at = .{ -0.1, 0.86, 0 } },
    .{ .name = "RightLeg", .other = "calf_r", .parent = 12, .at = .{ -0.1, 0.48, 0.01 } },
    .{ .name = "RightFoot", .other = "foot_r", .parent = 13, .at = .{ -0.1, 0.08, 0 } },
};

/// One of the two in `arena`: its joints, three points of flesh on each, and the
/// clips when it is the one that lends.
fn figure(arena: *std.heap.ArenaAllocator, lends: bool, size: f32) !gltf.Model {
    const keep = arena.allocator();
    const nodes = try keep.alloc(gltf.Node, bones.len);
    const joints = try keep.alloc(u32, bones.len);
    const undo = try keep.alloc(math.Mat, bones.len);
    const vertices = try keep.alloc(mesh.Vertex, bones.len * 3);
    const influences = try keep.alloc(gltf.SkinVertex, bones.len * 3);
    for (&bones, nodes, joints, undo, 0..) |*bone, *node, *joint, *back, index| {
        const at = math.vec3(bone.at[0], bone.at[1], bone.at[2]) * math.splat3(size);
        const above = if (bone.parent) |parent| math.vec3(bones[parent].at[0], bones[parent].at[1], bones[parent].at[2]) * math.splat3(size) else math.vec3_zero;
        node.* = .{ .name = if (lends) bone.name else bone.other, .parent = bone.parent, .translation = at - above };
        node.matrix = math.translationV(node.translation);
        joint.* = @intCast(index);
        back.* = math.translationV(-at);
        for (vertices[index * 3 ..][0..3], influences[index * 3 ..][0..3], [_]math.Vec{ math.vec3(0.04, 0, 0.02), math.vec3(-0.04, 0, 0.02), math.vec3(0, -0.06, -0.03) }) |*vertex, *influence, off| {
            vertex.* = mesh.Vertex.new(at + off, math.vec3_up, math.vec3_zero);
            influence.* = .{ .joints = .{ @intCast(index), 0, 0, 0 }, .weights = .{ 1, 0, 0, 0 } };
        }
    }
    const skins = try keep.alloc(gltf.Skin, 1);
    skins[0] = .{ .joints = joints, .inverse_bind = undo };
    const primitives = try keep.alloc(gltf.Primitive, 1);
    primitives[0] = .{ .name = "Skin", .mesh = .{ .vertices = vertices, .indices = &.{}, .allocator = keep }, .transform = math.identity(), .material = null, .skin = 0, .skin_vertices = influences };
    return .{ .arena = arena, .nodes = nodes, .skins = skins, .primitives = primitives, .animations = if (lends) @constCast(&clips) else &.{} };
}

const half = std.math.sqrt1_2;
const clips = [_]gltf.Animation{
    .{ .name = "Walk", .duration = 0.4, .channels = &.{
        .{ .node = 0, .path = .translation, .sampler = 0 },
        .{ .node = 9, .path = .rotation, .sampler = 1 },
        .{ .node = 10, .path = .rotation, .sampler = 2 },
        .{ .node = 12, .path = .rotation, .sampler = 2 },
    }, .samplers = &.{
        .{ .times = &.{ 0, 0.2, 0.4 }, .values = &.{ 0, 0.9, 0, 0, 0.3, 0.2, 0, 0.9, 0.4 }, .components = 3 },
        .{ .times = &.{ 0, 0.4 }, .values = &.{ 0, 0, 0, 1, half, 0, 0, half }, .components = 4 },
        .{ .times = &.{0.1}, .values = &.{ 0.6, 0, 0, 0.8 }, .components = 4 },
    } },
    .{ .name = "Wave", .duration = 0.1, .channels = &.{
        .{ .node = 3, .path = .rotation, .sampler = 0 },
        .{ .node = 6, .path = .rotation, .sampler = 0 },
    }, .samplers = &.{
        .{ .times = &.{ 0, 0.1 }, .values = &.{ 0, 0, half, half, 0, half, 0, -half }, .components = 4, .interpolation = .step },
    } },
};

fn runClips(allocator: Allocator, input: []const u8) anyerror!void {
    var problem: clip_file.Problem = .{};
    var file = try clip_file.parse(allocator, input, &problem);
    defer file.deinit();
    for (file.lenders) |*lender| {
        _ = clip_file.lineOf(input, lender.file, "");
        for (lender.options.bones) |*bone| _ = clip_file.lineOf(input, lender.file, bone.bone);
        try play(allocator, lender);
    }

    const first = try clip_file.encode(allocator, file.lenders);
    defer allocator.free(first);
    var again = clip_file.parse(allocator, first, &problem) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("clip_file: the engine does not read the file it wrote", first, err);
    };
    defer again.deinit();
    const second = try clip_file.encode(allocator, again.lenders);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("clip_file: re-encoding wrote different bytes", first, second);
}

/// What `lender` says, borrowed from one figure by the other, each clip
/// sampled.
fn play(allocator: Allocator, lender: *const clip_file.Lender) !void {
    var mine = std.heap.ArenaAllocator.init(allocator);
    defer mine.deinit();
    var theirs = std.heap.ArenaAllocator.init(allocator);
    defer theirs.deinit();
    var model = try figure(&mine, false, 0.6);
    const other = try figure(&theirs, true, 1);
    clip_file.borrow(allocator, &model, &other, lender, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Every bone may have been given to none.
        error.NothingAlike => return,
        error.NoSkeleton => return common.oracle("clip_file: a figure that lost its skeleton", lender.file, ""),
    };
    var pose = try pose_mod.Pose.initRest(allocator, &model);
    defer pose.deinit(allocator);
    for (model.animations) |*clip| {
        if (clip.source != .borrowed or clip.name.len == 0) return common.oracle("clip_file: a clip that isn't borrowed", clip.name, "");
        for (clip.channels) |channel| {
            if (channel.node >= model.nodes.len or channel.sampler >= clip.samplers.len) return common.oracle("clip_file: a clip that moves no node", clip.name, "");
            const sampler = &clip.samplers[channel.sampler];
            if (sampler.times.len == 0 or sampler.values.len != sampler.times.len * sampler.components) return common.oracle("clip_file: a key without its values", clip.name, "");
        }
        for ([_]f32{ 0, 0.07, 0.4 }) |seconds| {
            pose.reset(&model);
            pose.sample(clip, seconds);
            for (pose.rotations, pose.translations) |rotation, translation| {
                const length = @reduce(.Add, rotation * rotation);
                if (!(@abs(length - 1) < 1e-3)) return common.oracle("clip_file: a turn that is none", clip.name, "");
                const lanes: [4]f32 = translation;
                for (lanes[0..3]) |lane| if (!std.math.isFinite(lane)) return common.oracle("clip_file: a bone moved to nowhere", clip.name, "");
            }
        }
    }
}
