//! Streamed terrain chunks as static mesh bodies (docs/PROCGEN.md →
//! "Collision"): a chunk's triangles become one static body a ray hits, the
//! hit names the planet's entity, a body is replaced by its key, removed by
//! it, and a reset drops them all; the 2D engine declines.
const std = @import("std");
const physics = @import("physics.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;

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

test "static_mesh: ground made apart from its body stands, moves, and outlives what it was made as" {
    const world = try physics.PhysicsWorld.create(std.testing.allocator);
    defer world.destroy();
    const floor = quad(0);
    // Wider vertices than a position, as a chunk's are.
    const Wide = struct { position: [3]f32, colour: u32 = 0 };
    var wide: [4]Wide = undefined;
    for (floor.positions, &wide) |position, *vertex| vertex.* = .{ .position = position };
    const mesh = try physics.GroundMesh.build(Wide, &wide, &floor.indices, null);
    try world.setGroundMesh(1, 7, mesh, .{ 0, 0, 0 }, .{ 0, 0, 0, 1 });
    try world.setGroundMesh(2, 8, mesh, .{ 0, 3, 0 }, .{ 0, 0, 0, 1 });
    mesh.release();
    world.step(1.0 / 60.0);
    const down = math.vec3(0, -1, 0);
    const upper = world.raycast(math.vec3(1, 9, 1), down, 20) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(u64, 8), upper.entity);

    world.moveStaticMesh(2, .{ 40, 1, 0 }, .{ 0, 0, 0, 1 });
    const lower = world.raycast(math.vec3(1, 9, 1), down, 20) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(u64, 7), lower.entity);
    const moved = world.raycast(math.vec3(41, 9, 1), down, 20) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(u64, 8), moved.entity);
    try std.testing.expectApproxEqAbs(@as(f32, 1), moved.point[1], 0.01);

    try std.testing.expectError(error.EmptyMesh, physics.GroundMesh.build(Wide, &.{}, &.{}, null));
}

test "static_mesh: what rolls or walks from mesh to mesh stays on the ground they are, level or not" {
    // Strips of ground, each a mesh of its own, that share their edges as chunks
    // share theirs.
    const strips = 24;
    const wide = 1.3;
    const Vertex = extern struct { px: f32, py: f32, pz: f32, nx: f32 = 0, ny: f32 = 1, nz: f32 = 0 };
    const Lane = struct {
        /// How far a ball and a character leave their height on their way over
        /// them, down a slope of `fall` metres a metre.
        fn cross(marked: bool, fall: f32) ![2]f32 {
            const world = try physics.PhysicsWorld.create(std.testing.allocator);
            defer world.destroy();
            for (0..strips) |strip| {
                const from = @as(f32, @floatFromInt(strip)) * wide;
                const long = @sqrt(1 + fall * fall);
                var vertices: [4]Vertex = undefined;
                for (&vertices, [_][2]f32{ .{ from, -20 }, .{ from + wide, -20 }, .{ from + wide, 20 }, .{ from, 20 } }) |*vertex, at| {
                    vertex.* = .{ .px = at[0], .py = -fall * at[0], .pz = at[1], .nx = fall / long, .ny = 1 / long };
                }
                const indices = [_]u32{ 0, 2, 1, 0, 3, 2 };
                const marks = try physics.ground_border.marksOf(Vertex, std.testing.allocator, &vertices, &indices);
                defer std.testing.allocator.free(marks);
                const mesh = try physics.GroundMesh.build(Vertex, &vertices, &indices, if (marked) marks else null);
                defer mesh.release();
                try world.setGroundMesh(strip + 1, 900, mesh, .{ 0, 0, 0 }, .{ 0, 0, 0, 1 });
            }
            var scene = World.init(std.testing.allocator);
            defer scene.deinit();
            const ball = try scene.createEntity();
            try scene.setComponent(ball, components.Transform, .{ .position = math.vec3(2, 0.52 - fall * 2, 3) });
            try scene.setComponent(ball, components.RigidBody, .{ .motion = .dynamic, .friction = 0.9 });
            try scene.setComponent(ball, components.Collider, .{ .shape = .sphere, .size = math.vec3(0.5, 0.5, 0.5) });
            const walker = try scene.createEntity();
            try scene.setComponent(walker, components.Transform, .{ .position = math.vec3(2, 0.92 - fall * 2, 0) });
            try scene.setComponent(walker, components.CharacterBody, .{});
            var rest = [2]f32{ 0, 0 };
            var off = [2]f32{ 0, 0 };
            for (0..240) |frame| {
                world.sync(&scene);
                if (frame == 30) try expect(world.setVelocity(ball, math.vec3(6, -6 * fall, 0)));
                if (frame >= 30) _ = world.move(walker, math.vec3(5, 0, 0));
                world.step(physics.fixed_dt);
                world.writeBack(&scene);
                for ([_]u32{ ball, walker }, &rest, &off) |entity, *still, *worst| {
                    const place = scene.getComponent(entity, components.Transform).?.position;
                    // Over the plane the strips are.
                    const height = place[1] + fall * place[0];
                    if (place[0] > strips * wide - 1) continue;
                    if (frame < 40) still.* = height else worst.* = @max(worst.*, @abs(height - still.*));
                }
            }
            try expect(scene.getComponent(walker, components.Transform).?.position[0] > 15);
            return off;
        }
    };
    const sharp = try Lane.cross(false, 0);
    const flat = try Lane.cross(true, 0);
    const down = try Lane.cross(true, 0.2);
    errdefer std.debug.print("a ball and a character left their height by {any} m, and by {any} m where the ground is said to go on, {any} m down a slope\n", .{ sharp, flat, down });
    try expect(sharp[0] > 0.02 and sharp[1] > 0.002);
    try expect(flat[0] < 0.002 and flat[1] < 0.001);
    try expect(down[0] < 0.004 and down[1] < 0.004);
}

test "static_mesh: a sweep meets the boxes on its way and no others" {
    const min = [3]f32{ 10, -1, -1 };
    const max = [3]f32{ 12, 1, 1 };
    const right = math.vec3(1, 0, 0);
    const Sweep = physics.Sweep;
    try expect(Sweep.ray(math.vec3(0, 0, 0), right, 20, 0).meets(min, max));
    // From inside it, away from it, short of it, beside it.
    try expect(Sweep.ray(math.vec3(11, 0, 0), right, 1, 0).meets(min, max));
    try expect(!Sweep.ray(math.vec3(0, 0, 0), math.vec3(-1, 0, 0), 20, 0).meets(min, max));
    try expect(!Sweep.ray(math.vec3(0, 0, 0), right, 9, 0).meets(min, max));
    try expect(!Sweep.ray(math.vec3(0, 3, 0), right, 20, 0).meets(min, max));
    // A ball that wide does touch it, and a direction's length is not a distance.
    try expect(Sweep.ray(math.vec3(0, 3, 0), right, 20, 2.5).meets(min, max));
    try expect(!Sweep.ray(math.vec3(0, 0, 0), math.vec3(100, 0, 0), 9, 0).meets(min, max));
    try expect(Sweep.around(math.vec3(8, 0, 0), 2.5).meets(min, max));
    try expect(!Sweep.around(math.vec3(8, 0, 0), 1.5).meets(min, max));
    // A question that is not finite meets nothing.
    try expect(!Sweep.ray(math.vec3(std.math.nan(f32), 0, 0), right, 20, 0).meets(min, max));
    try expect(!Sweep.around(math.vec3(11, 0, 0), std.math.inf(f32)).meets(min, max));
}

test "static_mesh: what moves is found where its next step takes it, and the ground never is" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const ball = try world.createEntity();
    try world.setComponent(ball, components.Transform, .{ .position = math.vec3(0, 50, 0) });
    try world.setComponent(ball, components.RigidBody, .{});
    try world.setComponent(ball, components.Collider, .{ .shape = .sphere, .radius = 0.5 });
    const simulation = try physics.PhysicsWorld.create(std.testing.allocator);
    defer simulation.destroy();
    const floor = quad(0);
    try simulation.setStaticMesh(1, 7, &floor.positions, &floor.indices, .{ 0, 0, 0 }, .{ 0, 0, 0, 1 });
    simulation.sync(&world);
    const dt: f32 = 1.0 / 60.0;
    // The floor is ground: it wakes nothing up under itself.
    try expect(!simulation.movingNear(.{ -5, -1, -5 }, .{ 5, 1, 5 }, dt, 1));
    try expect(simulation.movingNear(.{ -1, 45, -1 }, .{ 1, 48, 1 }, dt, 2));
    try expect(!simulation.movingNear(.{ -1, 45, -1 }, .{ 1, 48, 1 }, dt, 1));
    // 300 m/s down is five metres in one step.
    try expect(simulation.setVelocity(ball, math.vec3(0, -300, 0)));
    try expect(simulation.movingNear(.{ -1, 45, -1 }, .{ 1, 45.5, 1 }, dt, 0));
    try expect(!simulation.movingNear(.{ -1, 40, -1 }, .{ 1, 44, 1 }, dt, 0));
}
