//! Streamed terrain chunks as static mesh bodies (docs/PROCGEN.md →
//! "Collision"): a chunk's triangles become one static body a ray hits, the
//! hit names the planet's entity, a body is replaced by its key, removed by
//! it, and a reset drops them all; the 2D engine declines.
const std = @import("std");
const physics = @import("physics.zig");
const math = @import("../math/vec.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A 10 x 10 m quad at height `y`, two triangles, wound upward.
fn quad(y: f32) struct { positions: [4][3]f32, indices: [6]u32 } {
    return .{
        .positions = .{ .{ -5, y, -5 }, .{ 5, y, -5 }, .{ 5, y, 5 }, .{ -5, y, 5 } },
        .indices = .{ 0, 2, 1, 0, 3, 2 },
    };
}

test "a static mesh body is hit by a ray, names its entity, is replaced by key and removed" {
    const world = try physics.PhysicsWorld.create(std.testing.allocator);
    defer world.destroy();
    try expectEqual(@as(usize, 0), world.staticMeshCount());

    const floor = quad(0);
    try world.setStaticMesh(42, 7, &floor.positions, &floor.indices, .{ 0, 0, 0 }, .{ 0, 0, 0, 1 });
    try expectEqual(@as(usize, 1), world.staticMeshCount());
    world.step(1.0 / 60.0);
    const hit = world.raycast(math.vec3(1, 5, 1), math.vec3(0, -1, 0), 20) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(u64, 7), hit.entity);
    try std.testing.expectApproxEqAbs(@as(f32, 0), hit.point[1], 0.01);
    try expect(hit.normal[1] > 0.9);

    // The same key with new triangles replaces the body: one body, higher up.
    const raised = quad(2);
    try world.setStaticMesh(42, 7, &raised.positions, &raised.indices, .{ 0, 0, 0 }, .{ 0, 0, 0, 1 });
    try expectEqual(@as(usize, 1), world.staticMeshCount());
    world.step(1.0 / 60.0);
    const higher = world.raycast(math.vec3(1, 5, 1), math.vec3(0, -1, 0), 20) orelse return error.TestUnexpectedResult;
    try std.testing.expectApproxEqAbs(@as(f32, 2), higher.point[1], 0.01);

    // Placed: the body's position offsets the triangles.
    try world.setStaticMesh(43, 8, &floor.positions, &floor.indices, .{ 20, 1, 0 }, .{ 0, 0, 0, 1 });
    world.step(1.0 / 60.0);
    const placed = world.raycast(math.vec3(20, 5, 0), math.vec3(0, -1, 0), 20) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(u64, 8), placed.entity);
    try std.testing.expectApproxEqAbs(@as(f32, 1), placed.point[1], 0.01);

    world.removeStaticMesh(42);
    world.removeStaticMesh(42);
    try expectEqual(@as(usize, 1), world.staticMeshCount());
    world.step(1.0 / 60.0);
    try expect(world.raycast(math.vec3(1, 5, 1), math.vec3(0, -1, 0), 20) == null);

    // A reset (Stop, a scene load) drops them like every other body.
    world.reset();
    try expectEqual(@as(usize, 0), world.staticMeshCount());
    world.step(1.0 / 60.0);
    try expect(world.raycast(math.vec3(20, 5, 0), math.vec3(0, -1, 0), 20) == null);
}

test "an empty mesh is refused and the 2D engine declines" {
    const world = try physics.PhysicsWorld.create(std.testing.allocator);
    defer world.destroy();
    try std.testing.expectError(error.EmptyMesh, world.setStaticMesh(1, 1, &.{}, &.{}, .{ 0, 0, 0 }, .{ 0, 0, 0, 1 }));

    const flat = try physics.PhysicsWorld.createWith(std.testing.allocator, .two_d);
    defer flat.destroy();
    const floor = quad(0);
    try std.testing.expectError(error.NotSupported, flat.setStaticMesh(1, 1, &floor.positions, &floor.indices, .{ 0, 0, 0 }, .{ 0, 0, 0, 1 }));
    flat.removeStaticMesh(1);
    try expectEqual(@as(usize, 0), flat.staticMeshCount());
}
