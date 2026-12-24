//! Fuzz target: the poses beside a model (`<model>.glb.poses.json`,
//! `animation/pose_file.zig`) — what a scene plays by name, and what `zigame
//! check` reads. What parses becomes clips of a small skeleton the way every
//! loader does it, and each must be one a pose can be sampled from: its nodes
//! there, its keys whole, its turns turns. Written and read again, the file
//! gives the same bytes.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const gltf = @import("../../assets/gltf.zig");
const math = @import("../../math/vec.zig");
const pose_file = @import("../../animation/pose_file.zig");
const pose_mod = @import("../../animation/pose.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// A model's `*.poses.json` (`animation/pose_file.zig`).
pub const target = Target{
    .name = "pose_file",
    .format = .json,
    .run = runPoses,
    .dictionary = &.{
        "poses", "turn", "move",    "Hips",
        "Head",  "Aim",  "LeftArm", "Sit",
        "360",   "-90",  "1000000", "0.0001",
    },
};

const bones = [_]gltf.Node{
    .{ .name = "Hips", .translation = math.vec3(0, 1, 0), .rotation = .{ 0, 0.6, 0, 0.8 } },
    .{ .name = "Head", .parent = 0, .translation = math.vec3(0, 0.6, 0) },
    .{ .name = "LeftArm", .parent = 0, .translation = math.vec3(0.2, 0.5, 0), .rotation = .{ 0, 0, 0.6, 0.8 } },
};

fn runPoses(allocator: Allocator, input: []const u8) anyerror!void {
    var problem: pose_file.Problem = .{};
    var file = try pose_file.parse(allocator, input, &problem);
    defer file.deinit();
    for (file.poses) |*pose| {
        _ = pose_file.lineOf(input, pose.name, "");
        for (pose.bones) |*bone| _ = pose_file.lineOf(input, pose.name, bone.name);
    }
    try play(allocator, &file);

    const first = try pose_file.encode(allocator, file.poses);
    defer allocator.free(first);
    var again = pose_file.parse(allocator, first, &problem) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("pose_file: the engine does not read the poses it wrote", first, err);
    };
    defer again.deinit();
    const second = try pose_file.encode(allocator, again.poses);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("pose_file: re-encoding wrote different bytes", first, second);
}

/// The poses as the clips of a model, each sampled.
fn play(allocator: Allocator, file: *const pose_file.File) !void {
    var nodes = bones;
    for (&nodes) |*node| node.matrix = math.mul(math.quatToMat(node.rotation), math.translationV(node.translation));
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var model = gltf.Model{ .arena = &arena, .nodes = &nodes };
    try pose_file.addTo(&model, file);
    if (model.animations.len != file.poses.len) return common.oracle("pose_file: a pose that became no clip", "", "");
    var pose = try pose_mod.Pose.initRest(allocator, &model);
    defer pose.deinit(allocator);
    for (model.animations) |*clip| {
        for (clip.channels) |channel| {
            if (channel.node >= nodes.len or channel.sampler >= clip.samplers.len) return common.oracle("pose_file: a clip that moves no node", clip.name, "");
            const sampler = &clip.samplers[channel.sampler];
            if (sampler.values.len != sampler.times.len * sampler.components) return common.oracle("pose_file: a key without its values", clip.name, "");
        }
        pose.reset(&model);
        pose.sample(clip, 0.5);
        for (pose.rotations, pose.translations) |rotation, translation| {
            const length = @reduce(.Add, rotation * rotation);
            if (!(@abs(length - 1) < 1e-3)) return common.oracle("pose_file: a turn that is none", clip.name, "");
            const lanes: [4]f32 = translation;
            for (lanes[0..3]) |lane| if (!std.math.isFinite(lane)) return common.oracle("pose_file: a bone moved to nowhere", clip.name, "");
        }
    }
}
