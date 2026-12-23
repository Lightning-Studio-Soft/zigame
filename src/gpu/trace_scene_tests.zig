//! The scene rays are traced through, on a real device (`gpu/trace_scene.zig`):
//! a ray meets there what it meets when every triangle is tried on the CPU, in a
//! still world, a moving one and one whose meshes and trees are made off the
//! frame; and a surface's colour, glow and holes come from its pictures.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const headless = @import("headless.zig");
const math = @import("../math/vec.zig");
const texture_mod = @import("../assets/texture.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const cube_mesh = @import("../scene/mesh/cube.zig");
const plane_mesh = @import("../scene/mesh/plane.zig");
const sphere_mesh = @import("../scene/mesh/sphere.zig");
const torus_mesh = @import("../scene/mesh/torus.zig");
const support = @import("trace_test_support.zig");
const trace_scene = @import("trace_scene.zig");

const testing = std.testing;
const allocator = testing.allocator;
const TraceScene = trace_scene.TraceScene;
const Wanted = support.Wanted;

fn randomIn(random: std.Random, reach: f32) f32 {
    return (random.float(f32) * 2 - 1) * reach;
}

/// Turned, stretched and somewhere within `reach`.
fn randomPlace(random: std.Random, reach: f32) math.Mat {
    const size = zm.scaling(0.4 + random.float(f32) * 2, 0.4 + random.float(f32) * 2, 0.4 + random.float(f32) * 2);
    const turn = zm.matFromRollPitchYaw(randomIn(random, 3), randomIn(random, 3), randomIn(random, 3));
    return zm.mul(zm.mul(size, turn), zm.translation(randomIn(random, reach), randomIn(random, reach), randomIn(random, reach)));
}

fn randomRays(random: std.Random, reach: f32, rays: []support.Ray) void {
    for (rays) |*ray| {
        const from = [3]f32{ randomIn(random, reach * 1.5), randomIn(random, reach * 1.5), randomIn(random, reach * 1.5) };
        const towards = [3]f32{ randomIn(random, reach * 0.6), randomIn(random, reach * 0.6), randomIn(random, reach * 0.6) };
        ray.* = .{ .origin = from, .direction = .{ towards[0] - from[0], towards[1] - from[1], towards[2] - from[2] } };
    }
}

/// The scene's three meshes: a cube, a ball and a ring.
fn addShapes(scene: *TraceScene) ![3]*trace_scene.Mesh {
    var shapes = [_]mesh_mod.Mesh{
        try cube_mesh.cube(allocator),
        try sphere_mesh.sphere(allocator, 0.5, 24, 16),
        try torus_mesh.torus(allocator, 0.5, 0.2, 32, 16),
    };
    defer for (&shapes) |*mesh| mesh.deinit();
    var added: [3]*trace_scene.Mesh = undefined;
    for (&added, &shapes, 0..) |*slot, *mesh, part| slot.* = try scene.addMesh(.{ .source = 1, .part = @intCast(part) }, try support.trianglesOf(allocator, mesh));
    return added;
}

/// Every ray meets on the GPU what it meets on the CPU, and at least `least`
/// of them meet something.
fn expectSame(scene: *TraceScene, rays: []const support.Ray, least: usize) !void {
    const answers = try support.ask(allocator, scene, rays, Wanted.nearest);
    defer allocator.free(answers);
    const blocked = try support.ask(allocator, scene, rays, Wanted.any);
    defer allocator.free(blocked);
    var met: usize = 0;
    var near_edges: usize = 0;
    for (rays, answers, blocked) |ray, answer, block| {
        const expected = scene.trace(.{ .origin = ray.origin, .direction = ray.direction }, ray.limit);
        try testing.expectEqual(answer.met(), block.met());
        // A ray along an edge may be told apart by the last bit of a number.
        if ((expected != null) != answer.met()) {
            near_edges += 1;
            continue;
        }
        const known = expected orelse continue;
        met += 1;
        if (@abs(known.hit.at - answer.at) > 2e-3 * known.hit.at) {
            near_edges += 1;
            continue;
        }
        const place = scene.boxOf(answer.instance).?;
        for (place.min, place.max, answer.position) |low, high, lane| try testing.expect(lane > low - 0.01 and lane < high + 0.01);
    }
    try testing.expect(near_edges <= rays.len / 500);
    try testing.expect(met >= least);
}

test "trace_scene: a ray meets on the GPU what trying every triangle meets" {
    var scene = try support.sceneWith(allocator, .{ .background = false });
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    var generator: std.Random.DefaultPrng = .init(0x7363656e);
    const random = generator.random();
    for (0..240) |number| _ = try scene.place(shapes[number % 3], randomPlace(random, 9), .{});
    try scene.commit();
    var rays: [2000]support.Ray = undefined;
    randomRays(random, 9, &rays);
    try expectSame(&scene, &rays, 1000);
    // Nothing there at all.
    var empty = try support.sceneWith(allocator, .{ .background = false });
    defer empty.deinit();
    try empty.commit();
    try expectSame(&empty, rays[0..64], 0);
}

test "trace_scene: what moved is met where it is now, what left nowhere, and both trees say so" {
    var scene = try support.sceneWith(allocator, .{});
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    try scene.finishBuilding(null);
    var generator: std.Random.DefaultPrng = .init(77);
    const random = generator.random();
    var ids: [120]trace_scene.InstanceId = undefined;
    for (&ids, 0..) |*id, number| id.* = try scene.place(shapes[number % 3], randomPlace(random, 6), .{});
    try scene.commit();
    try testing.expect(scene.changed_all);
    scene.changed_all = false;
    var rays: [600]support.Ray = undefined;
    randomRays(random, 6, &rays);
    try expectSame(&scene, &rays, 200);
    try testing.expectEqual(@as(u32, 120), scene.still.count);
    // Nothing was said, so nothing is done.
    try scene.commit();
    try testing.expectEqual(@as(usize, 0), scene.changes.items.len);

    // One moves every frame, one goes, one comes.
    for (0..4) |_| {
        try scene.move(ids[7], randomPlace(random, 6));
        try scene.commit();
        try testing.expect(scene.changes.items.len > 0);
        scene.changes.clearRetainingCapacity();
        try expectSame(&scene, &rays, 200);
    }
    try testing.expectEqual(@as(u32, 119), scene.still.count);
    try testing.expectEqual(@as(u32, 1), scene.moving.count);
    const gone = scene.boxOf(ids[3]).?;
    scene.remove(ids[3]);
    ids[3] = try scene.place(shapes[0], randomPlace(random, 6), .{});
    try scene.commit();
    try testing.expectEqualDeep(gone, scene.changes.items[0].box);
    try expectSame(&scene, &rays, 200);
    // Half of them never stop. For some frames their tree is only stretched.
    var stretched: usize = 0;
    var places: [60]math.Mat = undefined;
    for (&places) |*place| place.* = randomPlace(random, 6);
    for (0..40) |frame| {
        for (ids[0..60], &places) |id, *place| {
            place.* = zm.mul(place.*, zm.translation(randomIn(random, 0.1), randomIn(random, 0.1), randomIn(random, 0.1)));
            try scene.move(id, place.*);
        }
        try scene.commit();
        stretched += @intFromBool(scene.stretches > 0);
        if (frame % 10 == 9) try expectSame(&scene, &rays, 200);
    }
    try testing.expectEqual(@as(u32, 60), scene.moving.count);
    try testing.expect(stretched > 30 and stretched < 40);
    // Left alone long enough, it all stands still again.
    for (ids[0..60]) |id| try scene.move(id, randomPlace(random, 6));
    for (0..70) |_| try scene.commit();
    try testing.expectEqual(@as(u32, 120), scene.still.count);
    try testing.expectEqual(@as(u32, 0), scene.moving.count);
    try expectSame(&scene, &rays, 200);
}

test "trace_scene: an origin that moves takes everything along, and nothing changed" {
    var scene = try support.sceneWith(allocator, .{});
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    try scene.finishBuilding(null);
    var generator: std.Random.DefaultPrng = .init(41);
    const random = generator.random();
    const out = [3]f32{ 1100, 3, -700 };
    var places: [120]math.Mat = undefined;
    var ids: [120]trace_scene.InstanceId = undefined;
    for (&ids, &places, 0..) |*id, *place, number| {
        place.* = zm.mul(randomPlace(random, 6), zm.translation(out[0], out[1], out[2]));
        id.* = try scene.place(shapes[number % 3], place.*, .{});
    }
    try scene.commit();
    places[7] = zm.mul(places[7], zm.translation(0, 0.5, 0));
    try scene.move(ids[7], places[7]);
    try scene.commit();
    scene.changed_all = false;
    scene.changes.clearRetainingCapacity();
    try testing.expectEqual(@as(u32, 119), scene.still.count);
    const trees = scene.still_version;

    try scene.shiftOrigin(.{ -1024, 0, 512 });
    for (ids, &places, 0..) |id, *place, number| {
        // What hangs on something else is rounded another way.
        const rounding: f32 = if (number % 2 == 0) 0 else 1.0 / 8192.0;
        place.*[3] += zm.f32x4(-1024 + rounding, 0, 512, 0);
        try scene.move(id, place.*);
    }
    try scene.commit();
    try testing.expectEqual(@as(usize, 0), scene.changes.items.len);
    try testing.expectEqual(trees, scene.still_version);
    try testing.expectEqual(@as(u32, 119), scene.still.count);
    try testing.expectEqual(@as(u32, 1), scene.moving.count);
    var rays: [600]support.Ray = undefined;
    randomRays(random, 6, &rays);
    for (&rays) |*ray| for (&ray.origin, out, [3]f32{ -1024, 0, 512 }) |*lane, there, by| {
        lane.* += there + by;
    };
    try expectSame(&scene, &rays, 200);

    // Whoever moves at that very moment has moved, and so has one that takes a
    // small step later on.
    try scene.shiftOrigin(.{ 0, 512, 0 });
    for (ids, &places, 0..) |id, *place, number| {
        place.*[3] += zm.f32x4(0, if (number == 20) 512.25 else 512, 0, 0);
        try scene.move(id, place.*);
    }
    try scene.commit();
    try testing.expectEqual(@as(usize, 2), scene.changes.items.len);
    try testing.expectEqual(@as(u32, 118), scene.still.count);
    scene.changes.clearRetainingCapacity();
    places[21][3] += zm.f32x4(1.0 / 8192.0, 0, 0, 0);
    try scene.move(ids[21], places[21]);
    try testing.expectEqual(@as(usize, 2), scene.changes.items.len);
}

test "trace_scene: thousands stand up off the frame, and more of them grow the buffers under the rest" {
    var scene = try support.sceneWith(allocator, .{});
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    var generator: std.Random.DefaultPrng = .init(5000);
    const random = generator.random();
    const most = 6000;
    var ids: std.ArrayList(trace_scene.InstanceId) = .empty;
    defer ids.deinit(allocator);
    for (0..most / 2) |number| try ids.append(allocator, try scene.place(shapes[number % 3], randomPlace(random, 40), .{}));
    try scene.commit();
    // Moved, gone and repainted while the tree is being made.
    try scene.commit();
    try scene.move(ids.items[11], randomPlace(random, 40));
    scene.remove(ids.swapRemove(12));
    try scene.repaint(ids.items[13], .{ .base = .{ 1, 0, 0 } });
    try scene.finishBuilding(null);
    try scene.commit();
    try scene.finishBuilding(null);
    try scene.commit();
    var rays: [200]support.Ray = undefined;
    randomRays(random, 40, &rays);
    try expectSame(&scene, &rays, 50);
    try testing.expect(scene.still.count >= most / 2 - 2);

    const before = wgpu.wgpuBufferGetSize(scene.world_buffer.?);
    for (0..most / 2) |number| try ids.append(allocator, try scene.place(shapes[number % 3], randomPlace(random, 40), .{}));
    try scene.commit();
    try scene.finishBuilding(null);
    try scene.commit();
    try testing.expect(wgpu.wgpuBufferGetSize(scene.world_buffer.?) > before);
    try expectSame(&scene, &rays, 50);
    try testing.expectEqual(@as(usize, most - 1), ids.items.len);
    try testing.expectEqual(ids.items.len, scene.still.count + scene.moving.count);
}

/// Four texels: red, green, blue and one that isn't there.
fn fourColours(device: *const headless.HeadlessDevice) texture_mod.Texture {
    const pixels = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 0 };
    return .init(device.device, device.queue, 2, 2, &pixels, .linear);
}

test "trace_scene: a surface shows its picture, its glow and its holes" {
    const device = try headless.sharedDevice();
    var colours = fourColours(device);
    defer colours.deinit();
    var scene = try support.sceneWith(allocator, .{ .background = false });
    defer scene.deinit();
    var plane = try plane_mesh.plane(allocator, 1);
    defer plane.deinit();
    const mesh = try scene.addMesh(.{ .source = 2 }, try support.trianglesOf(allocator, &plane));
    const tile = try scene.tiles.tileOf(&colours);
    try testing.expectEqual(tile, try scene.tiles.tileOf(&colours));
    // One above the other, facing up: a cutout, a glowing one and a plain floor.
    _ = try scene.place(mesh, zm.translation(0, 2, 0), .{ .base = .{ 1, 1, 1 }, .base_tile = tile, .cutoff = 0.5, .roughness = 0.25, .metallic = 1 });
    _ = try scene.place(mesh, zm.translation(0, 1, 0), .{ .base = .{ 0.5, 0.5, 0.5 }, .glow = .{ 4, 4, 4 }, .glow_tile = tile, .casts = false });
    _ = try scene.place(mesh, zm.translation(0, 0, 0), .{ .base = .{ 0.2, 0.4, 0.6 }, .unlit = true });
    try scene.commit();
    // Down through the middle of each quarter of the planes.
    var rays: [4]support.Ray = undefined;
    for (&rays, [_][2]f32{ .{ -0.25, -0.25 }, .{ 0.25, -0.25 }, .{ -0.25, 0.25 }, .{ 0.25, 0.25 } }) |*ray, at| ray.* = .{ .origin = .{ at[0], 5, at[1] }, .direction = .{ 0, -1, 0 } };
    const answers = try support.ask(allocator, &scene, &rays, Wanted.nearest);
    defer allocator.free(answers);
    var shown: [4]usize = @splat(0);
    var holes: usize = 0;
    for (answers) |answer| {
        try testing.expect(answer.met());
        if (@abs(answer.position[1] - 2) < 1e-3) {
            // Two texels a side, read smoothly: a little of the next one is in it.
            const lane = std.mem.indexOfMax(f32, &answer.base);
            try testing.expectApproxEqAbs(@as(f32, 1), answer.base[lane], 0.05);
            try testing.expectApproxEqAbs(@as(f32, 1), answer.base[0] + answer.base[1] + answer.base[2], 0.05);
            try testing.expectApproxEqAbs(@as(f32, 0.25), answer.roughness, 1e-3);
            try testing.expectApproxEqAbs(@as(f32, 1), answer.metallic, 1e-3);
            try testing.expectApproxEqAbs(@as(f32, 1), answer.normal[1], 1e-3);
            shown[lane] += 1;
        } else {
            // Through the hole, on what glows below it.
            try testing.expectApproxEqAbs(@as(f32, 1), answer.position[1], 1e-3);
            holes += 1;
        }
    }
    try testing.expectEqual([4]usize{ 1, 1, 1, 0 }, shown);
    try testing.expectEqual(@as(usize, 1), holes);

    // From under the cutout: the glow, four times its picture's colours.
    for (&rays) |*ray| ray.origin[1] = 1.5;
    const glowing = try support.ask(allocator, &scene, &rays, Wanted.nearest);
    defer allocator.free(glowing);
    var glow: [3]f32 = @splat(0);
    for (glowing) |answer| {
        for (&glow, answer.glow) |*sum, lane| sum.* += lane;
    }
    // Red, green, blue and a white texel that isn't there but still has a colour.
    for (glow) |lane| try testing.expectApproxEqAbs(@as(f32, 8), lane, 0.2);

    // A shadow ray passes what casts none, and ends at the floor.
    const shadows = try support.ask(allocator, &scene, &rays, Wanted.any | Wanted.casters);
    defer allocator.free(shadows);
    for (shadows) |answer| {
        try testing.expectApproxEqAbs(@as(f32, 1.5), answer.at, 1e-3);
        // Unlit: what it shows is its glow.
        try testing.expectEqualDeep([3]f32{ 0, 0, 0 }, answer.base);
        try testing.expectApproxEqAbs(@as(f32, 0.6), answer.glow[2], 1e-3);
    }
    // A camera under a one-sided floor sees through it; a light's ray doesn't.
    for (&rays) |*ray| ray.* = .{ .origin = .{ ray.origin[0], -1, ray.origin[2] }, .direction = .{ 0, 1, 0 } };
    const under = try support.ask(allocator, &scene, &rays, Wanted.fronts);
    defer allocator.free(under);
    for (under) |answer| try testing.expect(!answer.met());
    const back = try support.ask(allocator, &scene, &rays, Wanted.nearest);
    defer allocator.free(back);
    for (back) |answer| {
        try testing.expect(answer.met() and answer.behind == 1);
        try testing.expectApproxEqAbs(@as(f32, -1), answer.face[1], 1e-3);
        try testing.expectApproxEqAbs(@as(f32, -1), answer.normal[1], 1e-3);
    }
}

test "trace_scene: a mesh nobody uses leaves the pool, and its place is used again" {
    var scene = try support.sceneWith(allocator, .{ .background = false });
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    const id = try scene.place(shapes[1], zm.identity(), .{});
    try scene.commit();
    const used = scene.pool.ranges.used;
    for (0..300) |_| try scene.commit();
    try testing.expect(scene.findMesh(.{ .source = 1, .part = 0 }) == null);
    try testing.expect(scene.findMesh(.{ .source = 1, .part = 1 }) == shapes[1]);
    try testing.expect(scene.pool.ranges.used < used);
    scene.remove(id);
    for (0..300) |_| try scene.commit();
    try testing.expect(scene.findMesh(.{ .source = 1, .part = 1 }) == null);
    const again = try addShapes(&scene);
    _ = try scene.place(again[2], zm.translation(1, 0, 0), .{});
    try scene.commit();
    var rays: [256]support.Ray = undefined;
    var generator: std.Random.DefaultPrng = .init(9);
    randomRays(generator.random(), 1, &rays);
    try expectSame(&scene, &rays, 5);
}
