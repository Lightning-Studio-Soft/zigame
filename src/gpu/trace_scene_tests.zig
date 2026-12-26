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
    const lift = try scene.place(shapes[0], zm.translation(0, 0, 0), .{});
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
                scene.move(lift, zm.translation(0, height, 0));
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
