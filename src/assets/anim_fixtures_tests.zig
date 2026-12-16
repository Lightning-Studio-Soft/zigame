//! The animated fixtures parse to exactly what their file comment promises —
//! the numbers every Phase 17 animation test is measured against.
const std = @import("std");
const gltf = @import("gltf.zig");
const anim_fixtures = @import("anim_fixtures.zig");
const animator = @import("../animation/animator.zig");
const math = @import("../math/vec.zig");

const testing = std.testing;

fn parseWalker(allocator: std.mem.Allocator) !gltf.Model {
    const bytes = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(bytes);
    var diag = gltf.Diag{};
    return gltf.parse(allocator, bytes, null, &diag) catch |err| {
        std.debug.print("walker.glb: {s}\n", .{diag.message()});
        return err;
    };
}

fn jointPosition(world: []const math.Mat, node: usize) [3]f32 {
    return .{ world[node][3][0], world[node][3][1], world[node][3][2] };
}

fn expectPosition(expected: [3]f32, actual: [3]f32) !void {
    for (expected, actual) |want, got| try testing.expectApproxEqAbs(want, got, 1e-5);
}

test "walker.glb: one skin of four joints, two primitives sharing it, three clips" {
    var model = try parseWalker(testing.allocator);
    defer model.deinit();
    try testing.expectEqual(@as(usize, 5), model.nodes.len);
    try testing.expectEqual(@as(usize, 1), model.skins.len);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, model.skins[0].joints);
    try testing.expectEqual(@as(usize, 2), model.primitives.len);
    for (model.primitives) |primitive| try testing.expectEqual(@as(?u32, 0), primitive.skin);
    try testing.expectApproxEqAbs(@as(f32, 1), model.findAnimation("Idle").?.duration, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), model.findAnimation("Walk").?.duration, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), model.findAnimation("Run").?.duration, 1e-6);
}

test "walker.glb: joint positions at rest, mid-Walk and end of Walk" {
    const allocator = testing.allocator;
    var model = try parseWalker(allocator);
    defer model.deinit();
    const walk = model.findAnimation("Walk").?;

    const rest = try animator.evaluateLocals(allocator, &model, model.findAnimation("Idle").?, 0);
    defer allocator.free(rest);
    const rest_world = try animator.worldMatrices(allocator, &model, rest);
    defer allocator.free(rest_world);
    try expectPosition(.{ 0, 1, 0 }, jointPosition(rest_world, 0));
    try expectPosition(.{ 0.1, 0.9, 0 }, jointPosition(rest_world, 1));
    try expectPosition(.{ 0.1, 0.45, 0 }, jointPosition(rest_world, 2));
    try expectPosition(.{ 0.1, 0, 0 }, jointPosition(rest_world, 3));

    const mid = try animator.evaluateLocals(allocator, &model, walk, 0.5);
    defer allocator.free(mid);
    const mid_world = try animator.worldMatrices(allocator, &model, mid);
    defer allocator.free(mid_world);
    try expectPosition(.{ 0, 1, 1 }, jointPosition(mid_world, 0));

    // End of Walk: the hips 2 m forward, the leg swung 90° about +X — the
    // foot (0.9 m below the hip at rest) now 0.9 m BEHIND it (−Z).
    const end = try animator.evaluateLocals(allocator, &model, walk, 1);
    defer allocator.free(end);
    const end_world = try animator.worldMatrices(allocator, &model, end);
    defer allocator.free(end_world);
    try expectPosition(.{ 0, 1, 2 }, jointPosition(end_world, 0));
    try expectPosition(.{ 0.1, 0.9, 1.1 }, jointPosition(end_world, 3));
}
