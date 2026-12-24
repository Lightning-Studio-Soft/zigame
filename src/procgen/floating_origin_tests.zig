//! The floating origin's arithmetic and `recentre` over a world, without a
//! Session (docs/PROCGEN.md → "The floating origin").
const std = @import("std");
const floating_origin = @import("floating_origin.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const particle_pool = @import("../particles/pool.zig");
const math = @import("../math/vec.zig");

const World = world_mod.World;
const Transform = components.Transform;
const FloatingOrigin = components.FloatingOrigin;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "no shift while the focus is inside the threshold; outside, every axis snaps to whole cells" {
    try expectEqual(@as(?floating_origin.Cells, null), floating_origin.shiftFor(.{ 1000, -1000, 5 }, 512, 1024));
    const cells = floating_origin.shiftFor(.{ 1500, -300, 700 }, 512, 1024).?;
    try expectEqual(floating_origin.Cells{ 3, -1, 1 }, cells);
    // A non-finite focus never moves the world.
    try expectEqual(@as(?floating_origin.Cells, null), floating_origin.shiftFor(.{ std.math.nan(f32), 5000, 0 }, 512, 1024));
}

test "a whole number of metres is exact across a shift and back" {
    const start: f32 = -128;
    const out = floating_origin.shifted(start, 4, 512);
    try expectEqual(@as(f32, -2176), out);
    try expectEqual(start, floating_origin.shifted(out, -4, 512));
    // And the world position it stands for does not move.
    const before = floating_origin.worldOf(.{ 10, 0, 0 }, 512, .{ start, 0, 0 });
    const after = floating_origin.worldOf(.{ 14, 0, 0 }, 512, .{ out, 0, 0 });
    try expectEqual(before[0], after[0]);
}

fn cameraWorld(camera_at: [3]f32) !struct { world: World, camera: world_mod.Entity, holder: world_mod.Entity } {
    var world = World.init(allocator);
    errdefer world.deinit();
    const camera = try world.createEntity();
    try world.setComponent(camera, Transform, .{ .position = math.vec3(camera_at[0], camera_at[1], camera_at[2]) });
    try world.setComponent(camera, components.CameraComponent, .{});
    const holder = try world.createEntity();
    try world.setComponent(holder, FloatingOrigin, .{});
    return .{ .world = world, .camera = camera, .holder = holder };
}

test "recentre moves every root back by the cells the origin moves, children with their parents" {
    var scene = try cameraWorld(.{ 1500, 10, -20 });
    defer scene.world.deinit();
    const world = &scene.world;
    const rock = try world.createEntity();
    try world.setComponent(rock, Transform, .{ .position = math.vec3(2000, 0, 0) });
    const pebble = try world.createEntity();
    try world.setComponent(pebble, Transform, .{ .position = math.vec3(1, 2, 3) });
    try world.setParent(pebble, rock);

    const cells = floating_origin.recentre(world).?;
    try expectEqual(floating_origin.Cells{ 3, 0, 0 }, cells);
    try expectEqual(@as(f32, 1500 - 1536), world.getComponent(scene.camera, Transform).?.position[0]);
    try expectEqual(@as(f32, 2000 - 1536), world.getComponent(rock, Transform).?.position[0]);
    // A child is relative to its parent: untouched.
    try expectEqual(@as(f32, 1), world.getComponent(pebble, Transform).?.position[0]);
    const state = floating_origin.stateOf(world).?;
    try expectEqual(floating_origin.Cells{ 3, 0, 0 }, state.origin);
    try expectEqual(@as(u32, 1), state.shifts);
    // Back inside the threshold: the next tick moves nothing.
    try expectEqual(@as(?floating_origin.Cells, null), floating_origin.recentre(world));
}

test "a scene that joins late is counted from where the world is by then, and so is an origin of its own" {
    var scene = try cameraWorld(.{ 1500, 10, -20 });
    defer scene.world.deinit();
    const files: floating_origin.Place = .{ .cells = .{ 100, 0, -2 } };
    const now: floating_origin.Place = .{ .cells = .{ 103, 0, -2 } };
    floating_origin.bringTo(&scene.world, files, now);
    try expectEqual(@as(f32, 1500 - 1536), scene.world.getComponent(scene.camera, Transform).?.position[0]);
    try expectEqual(now, floating_origin.placeOf(&scene.world).?);
    // Cells of another size: from zero they are as good, from elsewhere nothing moves.
    const small: floating_origin.Place = .{ .cells = .{ 1, 0, 0 }, .cell = 256 };
    floating_origin.bringTo(&scene.world, files, small);
    try expectEqual(@as(f32, 1500 - 1536), scene.world.getComponent(scene.camera, Transform).?.position[0]);
    floating_origin.bringTo(&scene.world, .{}, small);
    try expectEqual(@as(f32, 1500 - 1536 - 256), scene.world.getComponent(scene.camera, Transform).?.position[0]);
    try expectEqual(small, floating_origin.placeOf(&scene.world).?);
}

test "a disabled origin, or a scene without one, never moves anything" {
    var scene = try cameraWorld(.{ 5000, 0, 0 });
    defer scene.world.deinit();
    scene.world.getComponentMut(scene.holder, FloatingOrigin).?.enabled = false;
    try expectEqual(@as(?floating_origin.Cells, null), floating_origin.recentre(&scene.world));
    try expectEqual(@as(f32, 5000), scene.world.getComponent(scene.camera, Transform).?.position[0]);
    scene.world.removeComponent(scene.holder, FloatingOrigin);
    try expectEqual(@as(?floating_origin.Cells, null), floating_origin.recentre(&scene.world));
}

test "the focus entity wins over the camera" {
    var scene = try cameraWorld(.{ 0, 0, 0 });
    defer scene.world.deinit();
    const walker = try scene.world.createEntity();
    try scene.world.setComponent(walker, Transform, .{ .position = math.vec3(0, 0, -3000) });
    scene.world.getComponentMut(scene.holder, FloatingOrigin).?.focus = walker;
    const cells = floating_origin.recentre(&scene.world).?;
    try expectEqual(floating_origin.Cells{ 0, 0, -6 }, cells);
    try expectEqual(@as(f32, 72), scene.world.getComponent(walker, Transform).?.position[2]);
    try expectEqual(@as(f32, 3072), scene.world.getComponent(scene.camera, Transform).?.position[2]);
}

test "world-space particles move with the world; local-space ones ride their emitter" {
    var scene = try cameraWorld(.{ 2000, 0, 0 });
    defer scene.world.deinit();
    const world = &scene.world;
    const sparks = try world.createEntity();
    try world.setComponent(sparks, Transform, .{ .position = math.vec3(2000, 0, 0) });
    try world.setComponent(sparks, components.ParticleEmitter, .{});
    var pool = particle_pool.Pool{};
    pool.slots[0] = .{ .position = math.vec3(2010, 1, 0), .lifetime = 1 };
    try world.setComponent(sparks, particle_pool.Pool, pool);
    const halo = try world.createEntity();
    try world.setComponent(halo, Transform, .{ .position = math.vec3(2000, 0, 0) });
    try world.setComponent(halo, components.ParticleEmitter, .{ .local_space = true });
    var local_pool = particle_pool.Pool{};
    local_pool.slots[0] = .{ .position = math.vec3(0.5, 0, 0), .lifetime = 1 };
    try world.setComponent(halo, particle_pool.Pool, local_pool);

    _ = floating_origin.recentre(world).?;
    try expectEqual(@as(f32, 2010 - 2048), world.getComponent(sparks, particle_pool.Pool).?.slots[0].position[0]);
    try expectEqual(@as(f32, 0.5), world.getComponent(halo, particle_pool.Pool).?.slots[0].position[0]);
}

test "a place somebody wrote down is found again after the world has moved, and written down again as it was" {
    var plain = World.init(allocator);
    defer plain.deinit();
    try expectEqual([3]f32{ 1, 2, 3 }, floating_origin.driftOf(&plain).now(.{ 1, 2, 3 }));

    // The author began at cell 100; the numbers in the file are from there.
    var scene = try cameraWorld(.{ 1500, 10, -20 });
    defer scene.world.deinit();
    const world = &scene.world;
    world.getComponentMut(scene.holder, FloatingOrigin).?.origin_x = 100;
    const rock = try world.createEntity();
    try world.setComponent(rock, Transform, .{ .position = math.vec3(2000, 5, 0) });
    for ([_]f32{ 0, 0, 4000, -5500, 0 }, [_]i32{ 3, 3, 11, 0, 0 }) |step, cells| {
        world.getComponentMut(scene.camera, Transform).?.position[0] += step;
        _ = floating_origin.recentre(world);
        const drift = floating_origin.driftOf(world);
        try expectEqual(floating_origin.Cells{ cells, 0, 0 }, drift.cells);
        const now = drift.now(.{ 2000, 5, 0 });
        const there: [4]f32 = world.getComponent(rock, Transform).?.position;
        try expectEqual(there[0..3].*, now);
        try expectEqual([3]f32{ 2000, 5, 0 }, drift.written(now));
    }

    // Read back from a file, it says that it has moved and not from where: from zero.
    world.setComponent(scene.holder, FloatingOrigin, .{ .origin_x = 6, .shifts = 2 }) catch unreachable;
    try expectEqual([3]f32{ 2000 - 3072, 5, 0 }, floating_origin.driftOf(world).now(.{ 2000, 5, 0 }));
}

test "two worlds walked the same way re-centre on the same step by the same cells" {
    var first = try cameraWorld(.{ 0, 0, 0 });
    defer first.world.deinit();
    var second = try cameraWorld(.{ 0, 0, 0 });
    defer second.world.deinit();
    for (0..400) |step| {
        inline for (.{ &first, &second }) |scene| {
            scene.world.getComponentMut(scene.camera, Transform).?.position[0] += 13.7;
            scene.world.getComponentMut(scene.camera, Transform).?.position[2] -= 7.3;
            _ = floating_origin.recentre(&scene.world);
        }
        const a = floating_origin.stateOf(&first.world).?;
        const b = floating_origin.stateOf(&second.world).?;
        try expectEqual(a.origin, b.origin);
        try expectEqual(a.shifts, b.shifts);
        const pa: [4]f32 = first.world.getComponent(first.camera, Transform).?.position;
        const pb: [4]f32 = second.world.getComponent(second.camera, Transform).?.position;
        try expectEqual(@as(u32, @bitCast(pa[0])), @as(u32, @bitCast(pb[0])));
        _ = step;
    }
    try expect(floating_origin.stateOf(&first.world).?.shifts > 3);
}

test "6,000 km out the renderer's f32 path jitters by half a metre without the origin and under a millimetre with it" {
    const result = try floating_origin.jitterProbe(allocator, .{ .distance = 6_000_000, .steps = 50, .step = 0.001 });
    try expect(result.worst_error < 0.001);
    try expect(result.worst_error_without > 0.04);
    try expect(result.round_trip_exact);
}

test "a character that lies moves with the world; one that walks says no place" {
    var scene = try cameraWorld(.{ 1500, 10, -20 });
    defer scene.world.deinit();
    const world = &scene.world;
    const lies = try world.createEntity();
    try world.setComponent(lies, components.Ragdoll, .{ .state = .limp, .position = math.vec3(1498, 0.25, 3) });
    const walks = try world.createEntity();
    try world.setComponent(walks, components.Ragdoll, .{});
    _ = floating_origin.recentre(world).?;
    try expectEqual([4]f32{ 1498 - 1536, 0.25, 3, 0 }, @as([4]f32, world.getComponent(lies, components.Ragdoll).?.position));
    try expectEqual([4]f32{ 0, 0, 0, 0 }, @as([4]f32, world.getComponent(walks, components.Ragdoll).?.position));
}
