//! The scene rays are traced through, on a real device (`gpu/trace_scene.zig`):
//! a ray meets there what it meets when every triangle is tried on the CPU, in a
//! still world, a moving one and one whose meshes and trees are made off the
//! frame; and a surface's colour, glow and holes come from its pictures.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const headless = @import("headless.zig");
const light_mod = @import("../scene/light/light.zig");
const math = @import("../math/vec.zig");
const path_tracer = @import("path_tracer.zig");
const texture_mod = @import("../assets/texture.zig");
const small_picture = @import("../assets/small_picture.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const steady_memory = @import("../util/steady_memory.zig");
const cube_mesh = @import("../scene/mesh/cube.zig");
const plane_mesh = @import("../scene/mesh/plane.zig");
const sphere_mesh = @import("../scene/mesh/sphere.zig");
const torus_mesh = @import("../scene/mesh/torus.zig");
const gpu_errors = @import("gpu_errors.zig");
const support = @import("trace_test_support.zig");
const trace_bvh = @import("trace_bvh.zig");
const trace_mesh = @import("trace_mesh.zig");
const trace_pool = @import("trace_pool.zig");
const trace_scene = @import("trace_scene.zig");
const trace_visit = @import("trace_visit.zig");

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

test "trace_scene: a ray that begins inside of the ball around somebody's limb gets out, and out of nothing else" {
    var scene = try support.sceneWith(allocator, .{ .background = false });
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    // Two limbs over each other, one of them with a skin that has two sides, and a wall past them; and a ball that is a ball.
    const first = try scene.place(shapes[1], zm.translation(0, 0, 0), .{ .ball = true });
    const second = try scene.place(shapes[1], zm.translation(0.3, 0, 0), .{ .ball = true, .two_sided = true });
    const wall = try scene.place(shapes[0], zm.translation(3, 0, 0), .{});
    const ball = try scene.place(shapes[1], zm.translation(0, 4, 0), .{});
    try scene.commit();
    const along = [3]f32{ 1, 0, 0 };
    const rays = [_]support.Ray{
        .{ .origin = .{ 0.2, 0, 0 }, .direction = along },
        .{ .origin = .{ -2, 0, 0 }, .direction = along },
        .{ .origin = .{ 0, 4, 0 }, .direction = along },
        .{ .origin = .{ 3, 0, 0 }, .direction = along },
        .{ .origin = .{ 0.2, 0, 0 }, .direction = .{ -1, 0, 0 } },
    };
    const out = try support.ask(allocator, &scene, &rays, Wanted.out);
    defer allocator.free(out);
    // From within both it meets the wall. From outside a limb is there, and a wall or a ball has its inside.
    for ([_]u32{ wall, first, ball, wall }, [_]bool{ false, false, true, true }, out[0..4]) |thing, behind, *answer| {
        try testing.expect(answer.met());
        try testing.expectEqual(thing, answer.instance);
        try testing.expectEqual(behind, answer.behind != 0);
    }
    try testing.expect(!out[4].met());
    // Whoever doesn't ask for that meets the inside of the limb: so a probe knows that somebody stands over it.
    const nearest = try support.ask(allocator, &scene, &rays, Wanted.nearest);
    defer allocator.free(nearest);
    try testing.expectEqual(first, nearest[0].instance);
    try testing.expect(nearest[0].behind != 0);
    try testing.expectEqual(second, nearest[4].instance);
}

test "trace_scene: a ray from inside of a box meets that one's own side before those of the boxes that touch it" {
    // Rounding differs from place to place, so at one of them it may come out right by itself. It grows with how flat a ray goes at the
    // side. A probe asks only those that go straight at one how far off it is (`PROBE_STRAIGHT`): none of them may miss it, and few others.
    var generator: std.Random.DefaultPrng = .init(0x746f7563);
    const random = generator.random();
    var by_chance: usize = 0;
    for ([_]f32{ 0, 3, 20, 100 }) |far| {
        var scene = try support.sceneWith(allocator, .{ .background = false });
        defer scene.deinit();
        const shapes = try addShapes(&scene);
        var rays: [12 * 128]support.Ray = undefined;
        var straight: [rays.len]f32 = undefined;
        var boxes: [12]u32 = undefined;
        for (0..12) |number| {
            const middle = [3]f32{ far + 8 * @as(f32, @floatFromInt(number)) + random.float(f32), randomIn(random, 1), far + random.float(f32) };
            var size: [3]f32 = undefined;
            for (&size) |*side| side.* = 0.1 + random.float(f32);
            boxes[number] = try scene.place(shapes[0], zm.mul(zm.scaling(size[0], size[1], size[2]), zm.translation(middle[0], middle[1], middle[2])), .{});
            // One on each side, wider than that side is.
            for (0..6) |side| {
                const axis = side / 2;
                var at = middle;
                at[axis] += (if (side % 2 == 0) @as(f32, 1) else -1) * (size[axis] + 0.5) / 2;
                var wide: [3]f32 = @splat(3);
                wide[axis] = 0.5;
                _ = try scene.place(shapes[0], zm.mul(zm.scaling(wide[0], wide[1], wide[2]), zm.translation(at[0], at[1], at[2])), .{});
            }
            for (rays[128 * number ..][0..128], straight[128 * number ..][0..128]) |*ray, *lean| {
                ray.* = .{ .origin = undefined, .direction = undefined };
                for (&ray.origin, middle, size) |*lane, center, whole| lane.* = center + 0.45 * randomIn(random, whole);
                const towards = [3]f32{ randomIn(random, 1), randomIn(random, 1), randomIn(random, 1) };
                const length = @sqrt(towards[0] * towards[0] + towards[1] * towards[1] + towards[2] * towards[2]);
                for (&ray.direction, towards) |*lane, one| lane.* = one / length;
                var out = std.math.inf(f32);
                for (ray.origin, ray.direction, middle, size) |from, along, center, whole| {
                    const after = (center + std.math.copysign(whole / 2, along) - from) / along;
                    if (after >= out) continue;
                    out = after;
                    lean.* = @abs(along);
                }
            }
        }
        try scene.commit();
        const within = try support.ask(allocator, &scene, &rays, Wanted.within);
        defer allocator.free(within);
        var missed: usize = 0;
        for (within, rays, straight, 0..) |*answer, ray, lean, number| {
            if (lean < 0.7) {
                missed += @intFromBool(answer.instance != boxes[number / 128] or answer.behind == 0);
                continue;
            }
            errdefer std.debug.print("{d} m away, ray {d} from {any} along {any}: thing {d} after {d}, from behind: {d}\n", .{ far, number, ray.origin, ray.direction, answer.instance, answer.at, answer.behind });
            try testing.expectEqual(boxes[number / 128], answer.instance);
            try testing.expect(answer.behind != 0);
        }
        errdefer std.debug.print("{d} m away, {d} of {d} rays miss their own side\n", .{ far, missed, rays.len });
        try testing.expect(missed < rays.len / 100);
        const nearest = try support.ask(allocator, &scene, &rays, Wanted.nearest);
        defer allocator.free(nearest);
        for (nearest) |*answer| by_chance += @intFromBool(answer.behind == 0);
    }
    // Asked for no more than the nearest, some do meet the other one first.
    try testing.expect(by_chance > 0);
}

/// The triangles of a cube that are looked at from within: a room.
fn roomOf() !trace_scene.Triangles {
    var cube = try cube_mesh.cube(allocator);
    defer cube.deinit();
    const triangles = try support.trianglesOf(allocator, &cube);
    for (triangles.vertices) |*corner| {
        for ([_]*f32{ &corner.nx, &corner.ny, &corner.nz }) |lane| lane.* = -lane.*;
    }
    return triangles;
}

test "trace_scene: of two sides in one plane a ray from within meets the one first that lies around where it begins" {
    var generator: std.Random.DefaultPrng = .init(0x74757273);
    const random = generator.random();
    var scene = try support.sceneWith(allocator, .{ .background = false });
    defer scene.deinit();
    const crate = (try addShapes(&scene))[0];
    var plane = try plane_mesh.plane(allocator, 2);
    defer plane.deinit();
    const sheet = try scene.addMesh(.{ .source = 2, .part = 0 }, try support.trianglesOf(allocator, &plane));
    const room = try scene.addMesh(.{ .source = 3, .part = 0 }, try roomOf());
    const facing_down = zm.rotationX(std.math.pi);
    const Case = struct { from: [3]f32, up: bool, meets: u32, behind: bool };
    const kinds = 8;
    var cases: [6 * kinds]Case = undefined;
    for (0..6) |number| {
        // Each in a place of its own, and at a height that no number says exactly.
        const x = 4 * @as(f32, @floatFromInt(number)) + random.float(f32);
        const height = random.float(f32);
        const own = cases[kinds * number ..][0..kinds];
        // Two rooms of one mesh each, one over the other.
        const low = try scene.place(room, zm.mul(zm.scaling(2, 0.7, 2), zm.translation(x, height - 0.35, 0)), .{});
        const high = try scene.place(room, zm.mul(zm.scaling(2, 0.9, 2), zm.translation(x, height + 0.45, 0)), .{});
        own[0] = .{ .from = .{ x, height - 0.3, 0 }, .up = true, .meets = low, .behind = false };
        own[1] = .{ .from = .{ x, height + 0.3, 0 }, .up = false, .meets = high, .behind = false };
        // A ceiling and the floor over it, a sheet each.
        const floor = try scene.place(sheet, zm.translation(x, height, 4), .{});
        const ceiling = try scene.place(sheet, zm.mul(facing_down, zm.translation(x, height, 4)), .{});
        own[2] = .{ .from = .{ x, height + 0.3, 4 }, .up = false, .meets = floor, .behind = false };
        own[3] = .{ .from = .{ x, height - 0.3, 4 }, .up = true, .meets = ceiling, .behind = false };
        // The ground and a crate on it, out of which no way leads down. And one under the ground, with another over it: all touch.
        const ground = try scene.place(sheet, zm.translation(x, height, 8), .{});
        _ = try scene.place(crate, zm.mul(zm.scaling(1.5, 0.8, 1.5), zm.translation(x, height + 0.4, 8)), .{});
        own[4] = .{ .from = .{ x, height + 0.3, 8 }, .up = false, .meets = ground, .behind = false };
        own[5] = .{ .from = .{ x, height - 0.3, 8 }, .up = true, .meets = ground, .behind = true };
        const buried = try scene.place(crate, zm.mul(zm.scaling(1.5, 0.8, 1.5), zm.translation(x, height - 0.4, 12)), .{});
        _ = try scene.place(sheet, zm.translation(x, height, 12), .{});
        _ = try scene.place(crate, zm.mul(zm.scaling(1.5, 0.8, 1.5), zm.translation(x, height + 0.4, 12)), .{});
        own[6] = .{ .from = .{ x, height - 0.3, 12 }, .up = true, .meets = buried, .behind = true };
        // A house, and the plaster on its walls from within.
        const inside = zm.mul(zm.scaling(2, 0.8, 2), zm.translation(x, height, 16));
        _ = try scene.place(crate, inside, .{});
        const plaster = try scene.place(room, inside, .{});
        own[7] = .{ .from = .{ x, height + 0.1, 16 }, .up = true, .meets = plaster, .behind = false };
    }
    var rays: [cases.len * 32]support.Ray = undefined;
    var far: [rays.len]f32 = undefined;
    for (&rays, &far, 0..) |*ray, *metres, number| {
        const case = cases[number / 32];
        const slant = [2]f32{ randomIn(random, 0.6), randomIn(random, 0.6) };
        const length = @sqrt(slant[0] * slant[0] + slant[1] * slant[1] + 1);
        ray.* = .{ .origin = case.from, .direction = .{ slant[0] / length, (if (case.up) @as(f32, 1) else -1) / length, slant[1] / length } };
        metres.* = 0.3 * length;
    }
    try scene.commit();
    const answers = try support.ask(allocator, &scene, &rays, Wanted.within);
    defer allocator.free(answers);
    for (answers, far, 0..) |*answer, metres, number| {
        const case = cases[number / 32];
        errdefer std.debug.print("case {d} at place {d}: thing {d} after {d} instead of thing {d} after {d}, from behind: {d}\n", .{ number / 32 % kinds, number / 32 / kinds, answer.instance, answer.at, case.meets, metres, answer.behind });
        try testing.expectEqual(case.meets, answer.instance);
        try testing.expectEqual(case.behind, answer.behind != 0);
        // Its turn is no part of how far off it is.
        try testing.expectApproxEqAbs(metres, answer.at, 1.0e-5);
    }
}

test "trace_scene: what moved is met where it is now, what left nowhere, and both trees say so" {
    var scene = try support.sceneWith(allocator, .{});
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    scene.finishBuilding(null);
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
        scene.move(ids[7], randomPlace(random, 6));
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
            scene.move(id, place.*);
        }
        try scene.commit();
        stretched += @intFromBool(scene.stretches > 0);
        if (frame % 10 == 9) try expectSame(&scene, &rays, 200);
    }
    try testing.expectEqual(@as(u32, 60), scene.moving.count);
    try testing.expect(stretched > 30 and stretched < 40);
    // Left alone long enough, it all stands still again.
    for (ids[0..60]) |id| scene.move(id, randomPlace(random, 6));
    for (0..70) |_| try scene.commit();
    try testing.expectEqual(@as(u32, 120), scene.still.count);
    try testing.expectEqual(@as(u32, 0), scene.moving.count);
    try expectSame(&scene, &rays, 200);
}

test "trace_scene: things that stand elsewhere are another level, somebody who runs isn't" {
    var scene = try support.sceneWith(allocator, .{});
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    scene.finishBuilding(null);
    var generator: std.Random.DefaultPrng = .init(5);
    const random = generator.random();
    // A runner of forty parts between twenty walls.
    var parts: [40]trace_scene.InstanceId = undefined;
    var walls: [20]trace_scene.InstanceId = undefined;
    for (&parts) |*id| id.* = try scene.place(shapes[1], randomPlace(random, 6), .{});
    for (&walls) |*id| id.* = try scene.place(shapes[0], randomPlace(random, 6), .{});
    for (0..4) |_| {
        for (parts) |id| scene.move(id, randomPlace(random, 6));
        try scene.commit();
    }
    // The same scene, read again: the walls are where they were.
    for (parts) |id| scene.move(id, randomPlace(random, 6));
    try testing.expect(!scene.isAnother());
    // Another one, whose walls have the same numbers.
    for (walls) |id| scene.move(id, randomPlace(random, 6));
    try testing.expect(scene.isAnother());
    scene.standAnew();
    try scene.commit();
    try testing.expectEqual(@as(u32, 60), scene.still.count);
    for (scene.instances.items) |*instance| try testing.expect(!instance.moves);
}

// ⚠ In a still what the world before had elsewhere under the same number counted as something that moves, and what had glowed there was asked for
// its light. So the picture was another than without the one before it.
test "trace_scene: a picture that stands alone knows of nothing before it, and still has its meshes built off the frame" {
    var scene = try support.sceneWith(allocator, .{ .alone = true });
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    try testing.expect(scene.loader != null);
    var generator: std.Random.DefaultPrng = .init(23);
    const random = generator.random();
    var ids: [60]trace_scene.InstanceId = undefined;
    for (&ids, 0..) |*id, number| id.* = try scene.place(shapes[number % 3], randomPlace(random, 6), if (number < 2) .{ .glow = .{ 2, 2, 2 } } else .{});
    try scene.commitWhole();
    try testing.expectEqual(2, scene.glowing.items.len);
    // Of the next one's things a few stand elsewhere, as few as wait among what moves otherwise, and one that glowed is dark.
    for (ids[10..15]) |id| scene.move(id, randomPlace(random, 6));
    scene.repaint(ids[0], .{});
    try scene.commitWhole();
    try testing.expectEqual(@as(u32, 60), scene.still.count);
    for (scene.instances.items) |*instance| try testing.expect(!instance.moves);
    try testing.expectEqualSlices(trace_scene.InstanceId, ids[1..2], scene.glowing.items);
}

test "trace_scene: a level that goes is told to the graphics card in one piece" {
    var scene = try support.sceneWith(allocator, .{ .background = false });
    defer scene.deinit();
    var shape = try cube_mesh.cube(allocator);
    defer shape.deinit();
    const box = try scene.addMesh(.{ .source = 1 }, try support.trianglesOf(allocator, &shape));
    var ids: [900]trace_scene.InstanceId = undefined;
    for (&ids, 0..) |*id, number| {
        id.* = try scene.place(box, zm.translation(@floatFromInt(number % 30 * 2), 0, @floatFromInt(number / 30 * 2)), support.matte(.{ 0.5, 0.5, 0.5 }));
    }
    for (0..3) |_| try scene.commit();
    try testing.expectEqual(@as(usize, 900), scene.still.count);
    const before = scene.pool.writes;
    // Everything but the last.
    for (ids[0..899]) |id| scene.remove(id);
    for (0..3) |_| try scene.commit();
    try testing.expect(scene.pool.writes - before <= 2);
    var rays: [900]support.Ray = undefined;
    for (&rays, 0..) |*ray, number| ray.* = .{ .origin = .{ @floatFromInt(number % 30 * 2), 9, @floatFromInt(number / 30 * 2) }, .direction = .{ 0, -1, 0 }, .limit = 20 };
    const answers = try support.ask(allocator, &scene, &rays, Wanted.nearest);
    defer allocator.free(answers);
    for (answers, 0..) |answer, number| try testing.expectEqual(number == 899, answer.met());
}

test "trace_scene: what starts and stops again and again does so as usual, until it has stood for a while" {
    var scene = try support.sceneWith(allocator, .{});
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    scene.finishBuilding(null);
    // As large as a lift's cabin: a smaller one is a crate, and goes on moving when it stands.
    const cabin = zm.scaling(2, 2, 2);
    const lift = try scene.place(shapes[0], cabin, .{});
    try scene.commit();
    scene.changed_all = false;
    var height: f32 = 0;
    // A door that opens, shuts and opens. A lift goes on, and is one of those again later.
    for ([_]bool{ false, false, false, true, true, true, false }, 0..) |usual, start| {
        if (start == 6) for (0..900) |_| try scene.commit();
        var said: usize = 0;
        for (0..16) |picture| {
            if (picture < 4) {
                height += 0.05;
                scene.move(lift, zm.mul(cabin, zm.translation(0, height, 0)));
            }
            try scene.commit();
            for (scene.changes.items) |*change| if (change.shape) {
                try testing.expectEqual(usual, change.usual);
                said += 1;
            };
            scene.changes.clearRetainingCapacity();
        }
        // That it began, and that it stands.
        try testing.expectEqual(@as(usize, 2), said);
    }
}

test "trace_scene: a door that swung shut says so where it stops, a wall that was put there doesn't" {
    var scene = try support.sceneWith(allocator, .{});
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    scene.finishBuilding(null);
    const leaf = zm.scaling(1, 2, 0.1);
    const door = try scene.place(shapes[0], leaf, .{});
    try scene.commit();
    scene.changed_all = false;
    // In four pictures, in one, and in two of which the first is nearly all of the way.
    for ([_][]const f32{ &.{ 0.25, 0.5, 0.75, 1 }, &.{4}, &.{ 7, 7.1 } }, [_]bool{ true, false, true }) |ways, stops| {
        for (ways) |off| {
            scene.move(door, zm.mul(leaf, zm.translation(off, 0, 0)));
            try scene.commit();
        }
        // What was there is gone: that is no stop.
        for (scene.changes.items) |*change| try testing.expect(!change.stops);
        scene.changes.clearRetainingCapacity();
        for (0..trace_scene.stop_commits + 1) |_| try scene.commit();
        try testing.expectEqual(@as(usize, 1), scene.changes.items.len);
        try testing.expect(scene.changes.items[0].shape and !scene.changes.items[0].sudden);
        try testing.expectEqual(stops, scene.changes.items[0].stops);
        scene.changes.clearRetainingCapacity();
    }
}

test "trace_scene: somebody who walked there goes on moving when they stand, what shuts an opening doesn't" {
    var scene = try support.sceneWith(allocator, .{});
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    scene.finishBuilding(null);
    const Case = struct { name: []const u8, sides: [3]f32, turned: f32 = 0, roams: bool };
    const cases = [_]Case{
        .{ .name = "somebody", .sides = .{ 0.45, 1.7, 0.35 }, .roams = true },
        .{ .name = "somebody who has turned", .sides = .{ 0.45, 1.7, 0.35 }, .turned = 0.7, .roams = true },
        .{ .name = "a beast as broad as a door", .sides = .{ 0.9, 1.9, 0.6 }, .roams = true },
        .{ .name = "a crate just under the limit", .sides = .{ 1.49, 1.49, 1.49 }, .roams = true },
        .{ .name = "a crate just over it", .sides = .{ 1.51, 1.51, 1.51 }, .roams = false },
        .{ .name = "a car", .sides = .{ 4.2, 1.4, 1.8 }, .roams = false },
        .{ .name = "a cupboard's door, shut", .sides = .{ 0.5, 1.8, 0.03 }, .roams = false },
        .{ .name = "a cupboard's door, ajar", .sides = .{ 0.5, 1.8, 0.03 }, .turned = 0.8, .roams = false },
        .{ .name = "a wall panel", .sides = .{ 0.6, 2.4, 0.1 }, .roams = false },
        .{ .name = "a safe's door", .sides = .{ 0.9, 2.1, 0.4 }, .roams = false },
        .{ .name = "somebody's chest", .sides = .{ 0.5, 0.45, 0.2 }, .roams = true },
    };
    var ids: [cases.len]trace_scene.InstanceId = undefined;
    const Place = struct {
        fn of(case: *const Case, number: usize, off: f32) math.Mat {
            const size = zm.mul(zm.scaling(case.sides[0], case.sides[1], case.sides[2]), zm.rotationY(case.turned));
            return zm.mul(size, zm.translation(@as(f32, @floatFromInt(number)) * 6 + off, 0, 0));
        }
    };
    for (&ids, &cases, 0..) |*id, *case, number| id.* = try scene.place(shapes[0], Place.of(case, number, 0), .{});
    try scene.commit();
    // Where they were put they stand, whoever they are.
    for (ids) |id| try testing.expect(!scene.instances.items[id].moves);
    for (1..5) |step| {
        for (ids, &cases, 0..) |id, *case, number| scene.move(id, Place.of(case, number, 0.1 * @as(f32, @floatFromInt(step))));
        try scene.commit();
    }
    for (ids) |id| try testing.expect(scene.instances.items[id].moves);
    // Long enough for the tree of what stands still as well.
    for ([_]usize{ trace_scene.stop_commits + 1, 80 }) |many| {
        for (0..many) |_| try scene.commit();
        for (ids, &cases) |id, *case| {
            errdefer std.debug.print("{s}\n", .{case.name});
            try testing.expectEqual(case.roams, scene.instances.items[id].moves);
        }
    }
    // Somebody who stood is somewhere else at once: that is news. As they walk on it isn't.
    scene.changed_all = false;
    for ([_]bool{ true, false }, [_]f32{ 3, 5.5 }) |news, off| {
        scene.changes.clearRetainingCapacity();
        scene.move(ids[0], Place.of(&cases[0], 0, off));
        try testing.expectEqual(@as(usize, 2), scene.changes.items.len);
        for (scene.changes.items) |*change| try testing.expect(change.sudden == news and !change.shape);
        try scene.commit();
    }
    // The world goes elsewhere with all that is in it: each of them is what it was.
    for (ids, &cases, 0..) |id, *case, number| scene.move(id, Place.of(case, number, 100));
    scene.standStill();
    for (ids, &cases) |id, *case| {
        errdefer std.debug.print("{s}, in a world that moved\n", .{case.name});
        try testing.expectEqual(case.roams, scene.instances.items[id].moves);
    }
    // Somebody who has grown as large as a wall is one where they stop.
    const giant: Case = .{ .name = "a giant", .sides = .{ 1.6, 6, 1.2 }, .roams = false };
    scene.move(ids[0], Place.of(&giant, 0, 100));
    for (0..trace_scene.stop_commits + 1) |_| try scene.commit();
    try testing.expect(!scene.instances.items[ids[0]].moves);
    // Another world: what is there now nobody has seen walk.
    for (ids, &cases, 0..) |id, *case, number| scene.move(id, Place.of(case, number, 200));
    scene.standAnew();
    for (ids) |id| try testing.expect(!scene.instances.items[id].moves);
}

test "trace_scene: somebody who sways stays, a crate that is pushed is on its way however slowly" {
    var scene = try support.sceneWith(allocator, .{});
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    scene.finishBuilding(null);
    const somebody = zm.scaling(0.45, 1.7, 0.35);
    const crate = zm.scaling(1.2, 1.2, 1.2);
    const who = try scene.place(shapes[0], somebody, .{});
    const pushed = try scene.place(shapes[0], crate, .{});
    try scene.commit();
    var along: f32 = 0;
    // They walk 40 pictures long, then stand and breathe. The crate goes on at 20 centimetres a second. At 240 pictures
    // a second as at 60.
    for ([_]u32{ 17, 4 }) |passes| {
        scene.passes = passes;
        const each = @as(f32, @floatFromInt(passes)) / 1000;
        for (0..2400 / passes) |picture| {
            const time = @as(f32, @floatFromInt(picture)) * each;
            const walked = 1.4 * @min(time, 0.7) + 0.004 * @sin(3 * time);
            along += 0.2 * each;
            scene.move(who, zm.mul(somebody, zm.translation(walked, 0, 9)));
            scene.move(pushed, zm.mul(crate, zm.translation(along, 0, -9)));
            try scene.commit();
            errdefer std.debug.print("after {d:.2} s, {d} ms a picture\n", .{ time, passes });
            if (time > 0.3) try testing.expect(scene.instances.items[pushed].goes);
            if (time > 0.1 and time < 0.7) try testing.expect(scene.instances.items[who].goes);
            if (time > 1.4) try testing.expect(!scene.instances.items[who].goes and scene.instances.items[who].moves);
        }
    }
}

test "trace_scene: an origin that moves takes everything along, and nothing changed" {
    var scene = try support.sceneWith(allocator, .{});
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    scene.finishBuilding(null);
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
    scene.move(ids[7], places[7]);
    try scene.commit();
    scene.changed_all = false;
    scene.changes.clearRetainingCapacity();
    try testing.expectEqual(@as(u32, 119), scene.still.count);
    const trees = scene.still_version;

    scene.shiftOrigin(.{ -1024, 0, 512 });
    for (ids, &places, 0..) |id, *place, number| {
        // What hangs on something else is rounded another way.
        const rounding: f32 = if (number % 2 == 0) 0 else 1.0 / 8192.0;
        place.*[3] += zm.f32x4(-1024 + rounding, 0, 512, 0);
        scene.move(id, place.*);
    }
    try scene.commit();
    try testing.expectEqual(@as(usize, 0), scene.changes.items.len);
    try testing.expectEqual(trees, scene.still_version);
    try testing.expectEqual(@as(u32, 119), scene.still.count);
    try testing.expectEqual(@as(u32, 1), scene.moving.count);
    // Where a body was before it moved came along as well.
    const body = scene.bodyOf(ids[7]).?;
    for (body.at, body.from, [3]f32{ 0, 0.5, 0 }) |now, before, step| try testing.expectApproxEqAbs(step, now - before, 1.0e-3);
    var rays: [600]support.Ray = undefined;
    randomRays(random, 6, &rays);
    for (&rays) |*ray| for (&ray.origin, out, [3]f32{ -1024, 0, 512 }) |*lane, there, by| {
        lane.* += there + by;
    };
    try expectSame(&scene, &rays, 200);

    // Whoever moves at that very moment has moved, and so has one that takes a
    // small step later on.
    scene.shiftOrigin(.{ 0, 512, 0 });
    for (ids, &places, 0..) |id, *place, number| {
        place.*[3] += zm.f32x4(0, if (number == 20) 512.25 else 512, 0, 0);
        scene.move(id, place.*);
    }
    try scene.commit();
    try testing.expectEqual(@as(usize, 2), scene.changes.items.len);
    try testing.expectEqual(@as(u32, 118), scene.still.count);
    scene.changes.clearRetainingCapacity();
    places[21][3] += zm.f32x4(1.0 / 8192.0, 0, 0, 0);
    scene.move(ids[21], places[21]);
    try testing.expectEqual(@as(usize, 2), scene.changes.items.len);
}

test "trace_scene: an origin that moves while the still tree is made takes along what comes with it" {
    var scene = try support.sceneWith(allocator, .{ .still_at_once = 40 });
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    scene.finishBuilding(null);
    var generator: std.Random.DefaultPrng = .init(43);
    const random = generator.random();
    var places: [200]math.Mat = undefined;
    var ids: [200]trace_scene.InstanceId = undefined;
    for (&ids, &places, 0..) |*id, *place, number| {
        place.* = zm.mul(randomPlace(random, 6), zm.translation(1100, 3, -700));
        id.* = try scene.place(shapes[number % 3], place.*, .{});
    }
    try scene.commit();
    // It is on its way, or this says nothing.
    try testing.expect(scene.still_job != null);
    scene.shiftOrigin(.{ -1024, 0, 512 });
    for (ids, &places) |id, *place| {
        place.*[3] += zm.f32x4(-1024, 0, 512, 0);
        scene.move(id, place.*);
    }
    scene.finishBuilding(null);
    for (0..2) |_| try scene.commit();
    try testing.expect(scene.still_job == null);
    try testing.expectEqual(@as(u32, ids.len), scene.still.count);
    var rays: [600]support.Ray = undefined;
    randomRays(random, 6, &rays);
    for (&rays) |*ray| {
        for (&ray.origin, [3]f32{ 1100 - 1024, 3, -700 + 512 }) |*lane, there| lane.* += there;
    }
    try expectSame(&scene, &rays, 200);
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
    scene.move(ids.items[11], randomPlace(random, 40));
    scene.remove(ids.swapRemove(12));
    scene.repaint(ids.items[13], .{ .base = .{ 1, 0, 0 } });
    scene.finishBuilding(null);
    try scene.commit();
    scene.finishBuilding(null);
    try scene.commit();
    var rays: [200]support.Ray = undefined;
    randomRays(random, 40, &rays);
    try expectSame(&scene, &rays, 50);
    try testing.expect(scene.still.count >= most / 2 - 2);

    const before = wgpu.wgpuBufferGetSize(scene.world_buffer.?);
    for (0..most / 2) |number| try ids.append(allocator, try scene.place(shapes[number % 3], randomPlace(random, 40), .{}));
    try scene.commit();
    scene.finishBuilding(null);
    try scene.commit();
    try testing.expect(wgpu.wgpuBufferGetSize(scene.world_buffer.?) > before);
    try expectSame(&scene, &rays, 50);
    try testing.expectEqual(@as(usize, most - 1), ids.items.len);
    try testing.expectEqual(ids.items.len, scene.still.count + scene.moving.count);
}

test "trace_scene: what rays meet they go on meeting while the still tree is made again" {
    var scene = try support.sceneWith(allocator, .{ .still_at_once = 40 });
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    scene.finishBuilding(null);
    var generator: std.Random.DefaultPrng = .init(19);
    const random = generator.random();
    var ids: [300]trace_scene.InstanceId = undefined;
    var trees: usize = 0;
    for (0..ids.len) |number| {
        ids[number] = try scene.place(shapes[number % 3], randomPlace(random, 20), .{});
        try scene.commit();
        trees += @intFromBool(scene.still_job != null);
        for (ids[0 .. number + 1]) |id| try testing.expect(scene.boxOf(id) != null);
        scene.finishBuilding(null);
    }
    // Often enough, off the frame, or this says nothing.
    try testing.expect(trees > 4);
    // As much as a world of its own waits for the tree and comes with it.
    try scene.commit();
    var many: [200]trace_scene.InstanceId = undefined;
    for (&many, 0..) |*id, number| id.* = try scene.place(shapes[number % 3], randomPlace(random, 20), .{});
    try testing.expect(scene.isComing(many[0]));
    try scene.commit();
    for (many) |id| try testing.expect(scene.isComing(id) and scene.boxOf(id) == null);
    scene.finishBuilding(null);
    try scene.commit();
    for (many) |id| try testing.expect(!scene.isComing(id) and scene.boxOf(id) != null);
}

/// The scene's own books agree with each other: nothing is on its way, whatever is
/// placed is in one tree, once, and the GPU has heard of it.
fn expectOrder(scene: *TraceScene) !void {
    try testing.expect(scene.whole() and !scene.moving_stale);
    try testing.expectEqual(@as(usize, 0), scene.homeless + scene.waiting.items.len + scene.dirty.items.len);
    var free: usize = 0;
    var still: usize = 0;
    var loose: usize = 0;
    for (scene.instances.items, 0..) |*instance, number| {
        const id: trace_scene.InstanceId = @intCast(number);
        switch (instance.place) {
            .free => free += 1,
            .still => {
                still += 1;
                const node = &scene.still.nodes[instance.child / trace_bvh.width];
                try testing.expectEqual(trace_bvh.leaf_bit | id, node.children[instance.child % trace_bvh.width]);
            },
            .loose => {
                loose += 1;
                try testing.expectEqual(@as(usize, 1), std.mem.countScalar(trace_scene.InstanceId, scene.loose.items, id));
            },
            .waiting, .absent, .joining => return error.TestUnexpectedResult,
        }
    }
    var leaves: usize = 0;
    for (scene.still.nodes) |*node| for (node.children) |child| {
        leaves += @intFromBool(trace_bvh.Leaf.of(child) != null);
    };
    try testing.expectEqual(scene.free.items.len, free);
    try testing.expectEqual(@as(usize, scene.still.count), still);
    try testing.expectEqual(leaves, still);
    try testing.expectEqual(@as(usize, scene.moving.count), loose);
    try testing.expectEqual(scene.loose.items.len, loose);
}

/// Boxes and balls in ninety places that come, rise, change their look and go.
const Life = struct {
    ids: [places]?trace_scene.InstanceId = @splat(null),
    up: [places]f32 = @splat(0),

    const places = 90;

    fn placeOf(self: *const Life, index: usize) math.Mat {
        return zm.translation(@floatFromInt(index % 10 * 2), self.up[index], @floatFromInt(index / 10 * 2));
    }

    /// One picture's worth. Whoever is refused memory asks again in the next.
    fn step(self: *Life, scene: *TraceScene, memory: std.mem.Allocator, shape: *const mesh_mod.Mesh, number: usize) !void {
        const box = scene.findMesh(.{ .source = 1 }) orelse try scene.addMesh(.{ .source = 1 }, try support.trianglesOf(memory, shape));
        const ball = scene.findMesh(.{ .source = 2 }) orelse try scene.addRecipe(.{ .source = 2 }, .{ .make = makeBall });
        for (&self.ids, &self.up, 0..) |*id, *up, index| {
            const known = id.* orelse {
                if (index < (number + 1) * 20) id.* = try scene.place(if (index % 3 == 0) ball else box, self.placeOf(index), support.matte(.{ 0.5, 0.5, 0.5 }));
                continue;
            };
            switch ((index + number) % 7) {
                0 => {
                    up.* += 1;
                    scene.move(known, self.placeOf(index));
                },
                1 => scene.repaint(known, support.matte(.{ 0.1, 0.2, 0.3 })),
                2 => if (number > 4) {
                    scene.remove(known);
                    id.* = null;
                },
                else => {},
            }
        }
        try scene.commit();
    }

    fn makeBall(memory: std.mem.Allocator, _: *const [12]u32) std.mem.Allocator.Error!trace_scene.Triangles {
        var ball = try sphere_mesh.sphere(memory, 0.5, 12, 8);
        defer ball.deinit();
        return support.trianglesOf(memory, &ball);
    }
};

/// A life in which allocation number `refused` fails, and with it all that follow
/// until its picture is done. Afterwards all is as it should be. How many there were:
/// about, where a mesh is built on a thread of its own.
fn livesWithout(refused: usize, options: trace_scene.Options) !usize {
    var failing: std.testing.FailingAllocator = .init(steady_memory.allocator, .{ .fail_index = refused });
    const memory = failing.allocator();
    var scene = try support.sceneWith(memory, options);
    defer scene.deinit();
    var shape = try cube_mesh.cube(allocator);
    defer shape.deinit();
    var life: Life = .{};
    for (0..14) |number| {
        life.step(&scene, memory, &shape, number) catch |err| try testing.expectEqual(error.OutOfMemory, err);
        // On a busy machine the threads that build would come to nothing meanwhile.
        if (number % 4 == 3) scene.finishBuilding(null);
        if (failing.has_induced_failure) failing.fail_index = std.math.maxInt(usize);
    }
    failing.fail_index = std.math.maxInt(usize);
    for (0..4) |_| {
        scene.finishBuilding(null);
        try scene.commit();
    }
    const asked = failing.alloc_index;
    try expectOrder(&scene);
    var there: usize = 0;
    for (life.ids, 0..) |id, index| {
        there += @intFromBool(id != null);
        const box = scene.boxOf(id orelse continue).?;
        const at: [4]f32 = life.placeOf(index)[3];
        for (box.min, box.max, at[0..3]) |least, most, middle| try testing.expectApproxEqAbs(middle, (least + most) / 2, 1e-3);
    }
    try testing.expectEqual(there, scene.instanceCount());
    if (refused % 8 != 0) {
        try support.flush();
        return asked;
    }
    // Down onto each place, a little beside a ball's pole.
    var rays: [Life.places]support.Ray = undefined;
    for (&rays, 0..) |*ray, index| {
        const at: [4]f32 = life.placeOf(index)[3];
        ray.* = .{ .origin = .{ at[0] + 0.1, at[1] + 0.9, at[2] + 0.07 }, .direction = .{ 0, -1, 0 }, .limit = 0.8 };
    }
    const answers = try support.ask(allocator, &scene, &rays, Wanted.nearest);
    defer allocator.free(answers);
    for (answers, life.ids) |answer, id| {
        try testing.expectEqual(id != null, answer.met());
        if (id) |known| try testing.expectEqual(known, answer.instance);
    }
    return asked;
}

test "trace_scene: memory refused at any time is made good once there is some" {
    // Everything in the frame, then meshes and trees off it.
    for ([_]trace_scene.Options{ .{ .background = false }, .{ .still_at_once = 20 } }) |options| {
        const asked = try livesWithout(std.math.maxInt(usize), options);
        try testing.expect(asked > 40);
        var refused: usize = 0;
        while (refused < asked) : (refused += 1 + refused / 64) _ = try livesWithout(refused, options);
    }
}

test "trace_scene: in a full pool all that is there goes on being met, and the rest comes once there is room" {
    var scene = try support.sceneWith(allocator, .{});
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    scene.finishBuilding(null);
    var generator: std.Random.DefaultPrng = .init(128);
    const random = generator.random();
    for (0..60) |number| _ = try scene.place(shapes[number % 3], randomPlace(random, 6), .{});
    try scene.commit();
    try testing.expectEqual(@as(u32, 60), scene.still.count);
    var rays: [600]support.Ray = undefined;
    randomRays(random, 6, &rays);
    const before = try support.ask(allocator, &scene, &rays, Wanted.nearest);
    defer allocator.free(before);

    // Triangles have taken all there is.
    const most = scene.pool.most;
    scene.pool.most = scene.pool.ranges.size;
    var taken: std.ArrayList(trace_pool.Ranges.Range) = .empty;
    defer taken.deinit(allocator);
    while (scene.pool.ranges.free.items.len > 0) {
        const len = scene.pool.ranges.free.items[0].len;
        try taken.append(allocator, .{ .at = (try scene.pool.take(allocator, len, scene.pool.most)).?, .len = len });
    }
    // More things than the trees have room for, and one with a mesh of its own.
    for (0..400) |number| _ = try scene.place(shapes[number % 3], randomPlace(random, 6), .{});
    var cube = try cube_mesh.cube(allocator);
    defer cube.deinit();
    const late = try scene.addMesh(.{ .source = 3 }, try support.trianglesOf(allocator, &cube));
    const last = try scene.place(late, zm.translation(20, 0, 0), .{});
    for (0..100) |_| {
        scene.finishBuilding(null);
        try scene.commit();
        // As the light probes ask what is near them.
        try testing.expect(trace_visit.meets(&scene, .{ .min = @splat(-20), .max = @splat(20) }, 1));
    }
    try testing.expectEqual(@as(u32, 60), scene.still.count);
    try testing.expect(scene.boxOf(last) == null and scene.warned_full);
    const during = try support.ask(allocator, &scene, &rays, Wanted.nearest);
    defer allocator.free(during);
    for (before, during) |then, now| {
        try testing.expectEqual(then.instance, now.instance);
        try testing.expectEqual(then.at, now.at);
    }

    scene.pool.most = most;
    for (taken.items) |range| scene.pool.release(allocator, range);
    try scene.commit();
    try testing.expect(scene.boxOf(last) != null);
    try expectSame(&scene, &rays, 200);
    for (0..70) |_| try scene.commit();
    try testing.expectEqual(@as(u32, 461), scene.still.count);
    try expectOrder(&scene);
    try expectSame(&scene, &rays, 200);
}

/// A node of boxes that every ray meets, with `next` behind each of its first `ways`.
fn leadsTo(next: u32, ways: u32) trace_bvh.Node {
    // 255 steps of 256 metres along each side, around the middle of the world.
    const step: u32 = 127 + 8;
    var children: [trace_bvh.width]u32 = @splat(trace_bvh.no_child);
    @memset(children[0..ways], next);
    return .{
        .origin = @splat(-32768),
        .steps = ways << 24 | step << 16 | step << 8 | step,
        .lo_x = @splat(0),
        .hi_x = @splat(255),
        .lo_y = @splat(0),
        .hi_y = @splat(255),
        .lo_z = @splat(0),
        .hi_z = @splat(255),
        .children = children,
    };
}

test "trace_scene: rays come to an end in a tree that leads back to itself or is too deep, and a picture has its light again after" {
    var stage = try support.Stage.init();
    defer stage.deinit();
    try stage.lightUp(1);
    const scene = &stage.scene;
    var generator: std.Random.DefaultPrng = .init(0x6c6f6f70);
    const random = generator.random();
    for (0..600) |_| _ = try scene.place(stage.box, randomPlace(random, 9), .{});
    try scene.commit();
    scene.finishBuilding(null);
    try scene.commit();
    var rays: [256]support.Ray = undefined;
    randomRays(random, 9, &rays);
    const sound = try support.ask(allocator, scene, &rays, Wanted.nearest);
    defer allocator.free(sound);
    const options = path_tracer.Options{ .samples = 1, .bounces = 2, .jitter = false };
    const right = try stage.sumsOf(.{ 0, 0, 14 }, .{ 0, 0, 0 }, 1, 16, options);
    defer allocator.free(right);

    const device = try headless.sharedDevice();
    const root = scene.still.at.? / trace_mesh.node_words;
    const nodes = scene.still.nodes;
    const place = @as(u64, scene.still.at.?) * trace_pool.word_bytes;
    try testing.expect(nodes.len > trace_bvh.stack_size);
    const damaged = try allocator.alloc(trace_bvh.Node, nodes.len);
    defer allocator.free(damaged);
    for ([_]enum { back_to_itself, too_deep }{ .back_to_itself, .too_deep }) |damage| {
        for (damaged, 1..) |*node, number| node.* = switch (damage) {
            .back_to_itself => leadsTo(root, 1),
            .too_deep => leadsTo(if (number < nodes.len) root + @as(u32, @intCast(number)) else trace_bvh.no_child, trace_bvh.width),
        };
        wgpu.wgpuQueueWriteBuffer(device.queue, scene.pool.buffer.?, place, damaged.ptr, damaged.len * @sizeOf(trace_bvh.Node));
        for ([_]u32{ Wanted.nearest, Wanted.any }) |wanted| {
            const answers = try support.ask(allocator, scene, &rays, wanted);
            defer allocator.free(answers);
            for (answers) |answer| try testing.expect(!answer.met());
        }
        // Whatever it shows, there is a picture.
        const picture = try stage.sumsOf(.{ 0, 0, 14 }, .{ 0, 0, 0 }, 1, 16, options);
        defer allocator.free(picture);
        for (picture) |pixel| for (pixel) |lane| try testing.expect(std.math.isFinite(lane));
        wgpu.wgpuQueueWriteBuffer(device.queue, scene.pool.buffer.?, place, nodes.ptr, nodes.len * @sizeOf(trace_bvh.Node));
        const again = try support.ask(allocator, scene, &rays, Wanted.nearest);
        defer allocator.free(again);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(sound), std.mem.sliceAsBytes(again));
        const mended = try stage.sumsOf(.{ 0, 0, 14 }, .{ 0, 0, 0 }, 1, 16, options);
        defer allocator.free(mended);
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(right), std.mem.sliceAsBytes(mended));
    }
}

test "trace_scene: what there is no room for is left out, and comes in when something goes" {
    var scene = try support.sceneWith(allocator, .{ .background = false, .most = 40 });
    defer scene.deinit();
    const shapes = try addShapes(&scene);
    var generator: std.Random.DefaultPrng = .init(41);
    const random = generator.random();
    var ids: [60]trace_scene.InstanceId = undefined;
    for (&ids, 0..) |*id, number| id.* = try scene.place(shapes[number % 3], randomPlace(random, 6), .{ .glow = .{ 1, 1, 1 } });
    try scene.commit();
    var rays: [400]support.Ray = undefined;
    randomRays(random, 6, &rays);
    try testing.expectEqual(@as(usize, 60), scene.instanceCount());
    try testing.expectEqual(@as(usize, 40), scene.still.count + scene.moving.count);
    try testing.expect(scene.warned_crowded and !scene.makesRoom());
    for (ids, 0..) |id, number| try testing.expectEqual(number < 40, scene.boxOf(id) != null);
    try expectSame(&scene, &rays, 100);
    // Whatever is said of those that are left out, nothing of it goes where the buffer has ended.
    for (ids[40..]) |id| {
        scene.move(id, randomPlace(random, 6));
        scene.repaint(id, .{ .base = .{ 1, 0, 0 }, .glow = .{ 2, 0, 0 } });
    }
    scene.shiftOrigin(.{ 1, 0, 0 });
    try scene.commit();
    try testing.expectEqual(@as(usize, 40), scene.still.count + scene.moving.count);
    // Ten that are met go, and five that are not: ten of the fifteen that are left get their room.
    for (ids[0..10]) |id| scene.remove(id);
    for (ids[55..]) |id| scene.remove(id);
    for (ids[40..55], 0..) |*id, number| {
        try testing.expectEqual(number < 10, scene.makesRoom());
        if (number < 10) id.* = try scene.takeIn(id.*);
        try testing.expectEqual(number < 10, scene.hasRoom(id.*));
    }
    try scene.commit();
    try testing.expectEqual(@as(usize, 45), scene.instanceCount());
    try testing.expectEqual(@as(usize, 40), scene.still.count + scene.moving.count);
    for (ids[10..50]) |id| try testing.expect(scene.boxOf(id) != null);
    try expectSame(&scene, &rays, 100);
    // All go, and what comes next has room.
    for (ids[10..55]) |id| scene.remove(id);
    for (ids[0..40]) |*id| id.* = try scene.place(shapes[0], randomPlace(random, 6), .{});
    try scene.commit();
    for (ids[0..40]) |id| try testing.expect(scene.boxOf(id) != null);
    try testing.expectEqual(@as(usize, 0), scene.crowded);
}

test "trace_scene: however much there is, the card takes the work" {
    const errors = gpu_errors.count();
    var scene = try support.sceneWith(allocator, .{ .background = false });
    defer scene.deinit();
    var cube = try cube_mesh.cube(allocator);
    defer cube.deinit();
    const box = try scene.addMesh(.{ .source = 1 }, try support.trianglesOf(allocator, &cube));
    _ = try scene.place(box, math.identity(), .{});
    // More than 128 MB of lamps, and one sun behind them. Each is 64 bytes.
    const lamps = try allocator.alloc(light_mod.GpuLight, 1_500_000);
    defer allocator.free(lamps);
    @memset(lamps, .{ .dir_w = 1, .col_w = 5, .pos_y = 3, .pos_w = 12 });
    lamps[lamps.len - 1].dir_w = 0;
    try scene.setLights(lamps);
    try scene.commit();
    try testing.expectEqual(@as(u32, 1), scene.sun_count);
    const down = [_]support.Ray{.{ .origin = .{ 0.1, 4, 0.2 }, .direction = .{ 0, -1, 0 } }};
    const answers = try support.ask(allocator, &scene, &down, Wanted.nearest);
    defer allocator.free(answers);
    try testing.expectEqual(errors, gpu_errors.count());
    try testing.expectApproxEqAbs(@as(f32, 3.5), answers[0].at, 1e-3);
    // As much as there is ever room for, of everything.
    const whole = (@as(u64, trace_scene.most_instances) * (trace_scene.instance_words + trace_scene.glow_words) + @as(u64, trace_scene.most_lights) * trace_scene.light_words) * trace_pool.word_bytes;
    try testing.expect(whole <= trace_scene.most_geometry_bytes);
    for ([_]u32{ 0, 1, 599_999, 600_000, trace_scene.most_instances, std.math.maxInt(u32) / 2 }) |count| {
        const room = TraceScene.roomFor(count, 256, trace_scene.most_instances);
        try testing.expect(room <= trace_scene.most_instances and room >= @min(count, trace_scene.most_instances));
    }
}

test "trace_scene: the next level's mesh gets the room the last one's had" {
    var scene = try support.sceneWith(allocator, .{});
    defer scene.deinit();
    var ball = try sphere_mesh.sphere(allocator, 0.5, 96, 64);
    defer ball.deinit();
    const first = try scene.addMesh(.{ .source = 1 }, try support.trianglesOf(allocator, &ball));
    const old = try scene.place(first, zm.identity(), .{});
    scene.finishBuilding(null);
    try scene.commit();
    // One and a half of them is all there is room for.
    scene.pool.most = scene.pool.ranges.used * 3 / 2;
    scene.remove(old);
    const second = try scene.addMesh(.{ .source = 2 }, try support.trianglesOf(allocator, &ball));
    const new = try scene.place(second, zm.translation(3, 0, 0), .{});
    scene.finishBuilding(null);
    for (0..4) |_| try scene.commit();
    try testing.expect(scene.findMesh(.{ .source = 1 }) == null);
    try testing.expect(scene.boxOf(new) != null);
    // Nothing was left out for good, so nobody hears of it.
    try testing.expect(!scene.warned_full);
    try expectOrder(&scene);
    try expectSame(&scene, &.{.{ .origin = .{ 3.1, 2, 0.07 }, .direction = .{ 0, -1, 0 } }}, 1);
}

test "trace_scene: a GPU error that has a larger pool dropped loses no mesh" {
    gpu_errors.test_expects_errors = true;
    defer gpu_errors.resetForTest();
    var ball = try sphere_mesh.sphere(allocator, 0.5, 96, 64);
    defer ball.deinit();
    for ([_]bool{ false, true }) |background| {
        var scene = try support.sceneWith(allocator, .{ .background = background });
        defer scene.deinit();
        const shapes = try addShapes(&scene);
        var generator: std.Random.DefaultPrng = .init(14);
        const random = generator.random();
        for (0..60) |number| _ = try scene.place(shapes[number % 3], randomPlace(random, 6), .{});
        scene.finishBuilding(null);
        try scene.commit();
        var rays: [200]support.Ray = undefined;
        randomRays(random, 6, &rays);
        try expectSame(&scene, &rays, 40);
        const dropped = gpu_errors.droppedSubmits();
        const size = scene.pool.ranges.size;
        gpu_errors.report("validation", "one a test makes");
        const large = try scene.addMesh(.{ .source = 2 }, try support.trianglesOf(allocator, &ball));
        _ = try scene.place(large, zm.identity(), .{});
        scene.finishBuilding(null);
        try testing.expectEqual(dropped + 1, gpu_errors.droppedSubmits());
        try testing.expectEqual(size, scene.pool.ranges.size);
        for (0..2) |_| try scene.commit();
        try testing.expect(scene.pool.ranges.size > size);
        try expectOrder(&scene);
        try expectSame(&scene, &rays, 40);
    }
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

test "trace_scene: things that turn have the picture they glow by looked at once" {
    const device = try headless.sharedDevice();
    var colours = fourColours(device);
    defer colours.deinit();
    const small = try allocator.create(small_picture.SmallPicture);
    small.* = .{ .allocator = allocator, .width = 2, .height = 2, .coding = .rgba8, .encoding = .linear, .bytes = try allocator.dupe(u8, &.{ 255, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255 }) };
    colours.small = small;
    var scene = try support.sceneWith(allocator, .{ .background = false, .large_glow_only = true });
    defer scene.deinit();
    const mesh = (try addShapes(&scene))[0];
    const tile = try scene.tiles.tileOf(&colours);
    const glows: trace_scene.Surface = .{ .glow = .{ 4, 4, 4 }, .glow_tile = tile };
    var limb = glows;
    limb.whole = 3;
    // Two sizes of one mesh, and a limb of the first size.
    const sizes = [_]f32{ 0.4, 0.9, 0.4 };
    var ids: [sizes.len]trace_scene.InstanceId = undefined;
    for (&ids, sizes, [_]trace_scene.Surface{ glows, glows, limb }, 0..) |*id, size, surface, number| {
        id.* = try scene.place(mesh, zm.mul(zm.scaling(size, size, size), zm.translation(@floatFromInt(number * 10), 0, 0)), surface);
    }
    for (0..100) |step| {
        const turn = zm.matFromRollPitchYaw(@as(f32, @floatFromInt(step)) * 0.37, @as(f32, @floatFromInt(step)) * 0.21, 0);
        for (ids, sizes, 0..) |id, size, number| scene.move(id, zm.mul(zm.mul(zm.scaling(size, size, size), turn), zm.translation(@floatFromInt(number * 10), 0, 0)));
        try scene.commit();
    }
    try testing.expectEqual(@as(usize, sizes.len - 1), mesh.painted.young.count());
}

test "trace_scene: what glows is listed in one order, whatever came and went before it" {
    const glows: trace_scene.Surface = .{ .glow = .{ 4, 2, 1 } };
    var lists: [2][5]f32 = undefined;
    for (&lists, 0..) |*list, turn| {
        var scene = try support.sceneWith(allocator, .{ .background = false });
        defer scene.deinit();
        const mesh = (try addShapes(&scene))[0];
        var ids: [5]trace_scene.InstanceId = undefined;
        if (turn == 0) {
            for (&ids, 0..) |*id, number| id.* = try scene.place(mesh, zm.translation(@floatFromInt(number * 10), 0, 0), glows);
        } else {
            // Others were there first, one of these wasn't lit yet, and they came in another order.
            for (0..3) |number| ids[number] = try scene.place(mesh, zm.translation(0, @floatFromInt(number * 10 + 10), 0), glows);
            for (0..2) |_| try scene.commit();
            for (ids[0..3]) |id| scene.remove(id);
            for ([_]usize{ 3, 0, 4, 2, 1 }) |number| ids[number] = try scene.place(mesh, zm.translation(@floatFromInt(number * 10), 0, 0), if (number == 2) .{} else glows);
            for (0..2) |_| try scene.commit();
            try testing.expectEqual(4, scene.glow_entries.items.len);
            scene.repaint(ids[2], glows);
        }
        // Neither the one that is dark nor the one with holes can be asked.
        const dark = try scene.place(mesh, zm.translation(5, 0, 5), support.matte(.{ 0.5, 0.5, 0.5 }));
        const holed = try scene.place(mesh, zm.translation(15, 0, 5), .{ .glow = .{ 4, 4, 4 }, .cutoff = 0.5 });
        for (0..2) |_| try scene.commit();
        try testing.expectEqual(5, scene.glow_entries.items.len);
        for (list, scene.glow_entries.items, 1..) |*place, *entry, number| {
            place.* = entry.middle[0];
            try testing.expectEqual(@as(u32, @intCast(number)), scene.records.items[entry.instance][7][3]);
        }
        for ([_]trace_scene.InstanceId{ dark, holed }) |id| try testing.expectEqual(0, scene.records.items[id][7][3]);
        scene.remove(ids[1]);
        try scene.commit();
        try testing.expectEqual(4, scene.glow_entries.items.len);
    }
    try testing.expectEqual(lists[0], lists[1]);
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
