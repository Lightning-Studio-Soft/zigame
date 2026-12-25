//! **Places along a character's bones** for the `skeleton` shape: sparks that
//! run down an arm, a body of smoke. Read from the pose the character has now,
//! evenly by length, so a long bone has more of them than a finger.
const std = @import("std");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const animation = @import("../animation/animation.zig");
const gltf = @import("../assets/gltf.zig");
const asset_path = @import("../assets/asset_path.zig");
const params = @import("params.zig");

const SurfacePoint = params.SurfacePoint;

/// The most places one step of one emitter reads.
const most_places = 256;

/// Fill `out` with places along the bones of `entity` whose name holds
/// `filter` (every bone when it is empty), in the world. A bone runs from its
/// own joint to each joint under it. How many were written: 0 for something
/// that has no skeleton.
pub fn along(world: *const World, library: *animation.Library, entity: Entity, filter: []const u8, out: []SurfacePoint) usize {
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return 0;
    if (!asset_path.isAssetRef(renderer.getMesh())) return 0;
    const entry = library.get(renderer.getMesh()) orelse return 0;
    const model = &entry.model;
    if (model.skins.len == 0) return 0;
    const scratch = library.frameAllocator();
    const inside = nodesInModel(scratch, world, entity, model) catch return 0;
    const to_world = math.mul(entry.import_root, world_matrices.worldOf(world, entity));
    const joints = scratch.alloc(bool, model.nodes.len) catch return 0;
    @memset(joints, false);
    for (model.skins) |*skin| for (skin.joints) |joint| if (joint < joints.len) {
        joints[joint] = true;
    };
    var bones: std.ArrayList([2][3]f32) = .empty;
    for (joints, 0..) |is_joint, index| {
        if (!is_joint) continue;
        const node = &model.nodes[index];
        if (filter.len > 0 and std.ascii.findIgnoreCase(node.name, filter) == null) continue;
        const start = placeOf(math.mul(inside[index], to_world));
        var ends: usize = 0;
        for (node.children) |child| {
            if (child >= joints.len or !joints[child]) continue;
            bones.append(scratch, .{ start, placeOf(math.mul(inside[child], to_world)) }) catch return 0;
            ends += 1;
        }
        // The tip of a finger, the top of a head: a place, not a line.
        if (ends == 0) bones.append(scratch, .{ start, start }) catch return 0;
    }
    return spread(bones.items, out[0..@min(out.len, most_places)]);
}

fn placeOf(matrix: math.Mat) [3]f32 {
    return .{ matrix[3][0], matrix[3][1], matrix[3][2] };
}

fn nodesInModel(scratch: std.mem.Allocator, world: *const World, entity: Entity, model: *const gltf.Model) ![]math.Mat {
    if (animation.layers.planOf(scratch, world, entity, model)) |plan| {
        var posed = try animation.layers.evaluate(scratch, model, &plan);
        return animation.animator.worldMatrices(scratch, model, try posed.locals(scratch, model));
    }
    const rest = try scratch.alloc(math.Mat, model.nodes.len);
    for (model.nodes, rest) |*node, *local| local.* = node.matrix;
    return animation.animator.worldMatrices(scratch, model, rest);
}

/// Places along `bones`, evenly by length. Every bone has one at least while
/// there is room.
fn spread(bones: []const [2][3]f32, out: []SurfacePoint) usize {
    if (bones.len == 0 or out.len == 0) return 0;
    var total: f32 = 0;
    for (bones) |*bone| total += lengthOf(bone);
    const spare: f32 = @floatFromInt(out.len -| bones.len);
    var written: usize = 0;
    for (bones) |*bone| {
        const own = lengthOf(bone);
        const share = if (total > 1e-6 and std.math.isFinite(total)) own / total else 0;
        const count = 1 + @as(usize, @intFromFloat(@floor(share * spare)));
        for (0..count) |nth| {
            if (written == out.len) return written;
            const along_it = (@as(f32, @floatFromInt(nth)) + 0.5) / @as(f32, @floatFromInt(count));
            var point: SurfacePoint = .{};
            for (&point.position, bone[0], bone[1]) |*lane, start, end| lane.* = start + (end - start) * along_it;
            if (own > 1e-6) for (&point.normal, bone[0], bone[1]) |*lane, start, end| {
                lane.* = (end - start) / own;
            };
            if (!std.math.isFinite(point.position[0] + point.position[1] + point.position[2])) continue;
            out[written] = point;
            written += 1;
        }
    }
    return written;
}

fn lengthOf(bone: *const [2][3]f32) f32 {
    var sum: f32 = 0;
    for (bone[0], bone[1]) |start, end| sum += (end - start) * (end - start);
    return @sqrt(sum);
}

test "effects: places along bones follow their length, and every bone has one" {
    const bones = [_][2][3]f32{
        .{ .{ 0, 0, 0 }, .{ 3, 0, 0 } },
        .{ .{ 0, 1, 0 }, .{ 1, 1, 0 } },
        .{ .{ 5, 5, 5 }, .{ 5, 5, 5 } },
    };
    var out: [43]SurfacePoint = undefined;
    const count = spread(&bones, &out);
    var on: [3]usize = @splat(0);
    for (out[0..count]) |*point| {
        const which: usize = if (point.position[1] == 0) 0 else if (point.position[1] == 1) 1 else 2;
        on[which] += 1;
        if (which == 0) try std.testing.expectApproxEqAbs(@as(f32, 1), point.normal[0], 1e-6);
    }
    try std.testing.expectEqual(@as(usize, 1), on[2]);
    try std.testing.expectApproxEqAbs(@as(f32, 3), @as(f32, @floatFromInt(on[0])) / @as(f32, @floatFromInt(on[1])), 0.3);
    var few: [2]SurfacePoint = undefined;
    try std.testing.expectEqual(@as(usize, 2), spread(&bones, &few));
}
