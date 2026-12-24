//! **A model with mirrored bones, for the tests of what turns bones**: any
//! model, its bones from one down mirrored as some tools leave the bones they
//! made from the other side's (a negative scale). Skinned and playing its clips
//! it is the same to look at.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const limb_ik = @import("limb_ik.zig");

const Mat = math.Mat;
const Quat = math.Quat;
const Vec = math.Vec;

/// The ways a file does it: across one axis, across all three, and across two,
/// which mirrors nothing and turns the bone half round.
pub const ways = [_][3]f32{ .{ -1, 1, 1 }, .{ 1, 1, -1 }, .{ -1, -1, -1 }, .{ -1, -1, 1 } };

/// Mirror the bones of `model` from `top` down across the axes `way` says -1
/// for. What it allocates is the model's.
pub fn mirrorFrom(model: *gltf.Model, top: u32, way: [3]f32) !void {
    const memory = model.arena.allocator();
    const signs = math.vec4(way[0], way[1], way[2], 1);
    for (model.nodes, 0..) |*node, index| {
        if (!isUnder(model, @intCast(index), top)) continue;
        if (index == top) node.scale *= signs else {
            node.translation *= signs;
            node.rotation = turnedOver(node.rotation, way);
        }
        node.matrix = limb_ik.localMatrix(node.translation, node.rotation, node.scale);
    }
    for (model.skins) |*skin| {
        const binds = try memory.dupe(Mat, skin.inverse_bind);
        for (binds, skin.joints) |*bind, joint| {
            if (!isUnder(model, joint, top)) continue;
            for (bind) |*row| row.* *= signs;
        }
        skin.inverse_bind = binds;
    }
    for (model.animations) |*animation| {
        const samplers = try memory.dupe(gltf.Sampler, animation.samplers);
        for (animation.channels) |channel| {
            if (!isUnder(model, channel.node, top)) continue;
            const sampler = &samplers[channel.sampler];
            const values = try memory.dupe(f32, animation.samplers[channel.sampler].values);
            const at_top = channel.node == top;
            switch (channel.path) {
                .rotation => if (!at_top) for (0..values.len / 4) |key| {
                    values[key * 4 ..][0..4].* = turnedOver(values[key * 4 ..][0..4].*, way);
                },
                .translation, .scale => if (at_top == (channel.path == .scale)) for (values, 0..) |*value, lane| {
                    value.* *= way[lane % 3];
                },
                else => {},
            }
            sampler.values = values;
        }
        animation.samplers = samplers;
    }
}

/// A rotation as it reads from behind the mirror.
fn turnedOver(turn: Quat, way: [3]f32) Quat {
    const all = way[0] * way[1] * way[2];
    return .{ turn[0] * way[0] * all, turn[1] * way[1] * all, turn[2] * way[2] * all, turn[3] };
}

/// Whether `node` is `top` or hangs from it.
pub fn isUnder(model: *const gltf.Model, node: u32, top: u32) bool {
    var walk: ?u32 = node;
    while (walk) |at| : (walk = model.nodes[at].parent) if (at == top) return true;
    return false;
}

/// The most two poses differ: `mirrored` is of the model whose bones from `top`
/// down were mirrored, `plain` of the one it was. Each bone's axes count as its
/// place does, so a bone turned the wrong way is told too.
pub fn apart(model: *const gltf.Model, plain: []const Mat, mirrored: []const Mat, top: u32, way: [3]f32) f32 {
    var most: f32 = 0;
    for (plain, mirrored, 0..) |one, other, node| {
        const under = isUnder(model, @intCast(node), top);
        for (0..3) |row| {
            const sign: f32 = if (under) way[row] else 1;
            most = @max(most, math.length3(one[row] * math.splat3(sign) - other[row])[0]);
        }
        most = @max(most, math.length3(one[3] - other[3])[0]);
    }
    return most;
}
