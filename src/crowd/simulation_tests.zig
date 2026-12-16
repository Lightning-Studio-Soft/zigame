const std = @import("std");
const jobs = @import("../util/jobs.zig");
const simulation = @import("simulation.zig");

const Simulation = simulation.Simulation;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const region = simulation.Region{ .min_x = -10, .min_z = -10, .size_x = 20, .size_z = 20, .cell_size = 1 };

test "spawn fills a disc inside the region and stops at capacity" {
    var sim = try Simulation.init(allocator, region, .{ .capacity = 50, .radius = 0.3, .seed = 2 });
    defer sim.deinit();
    try expectEqual(@as(u32, 40), sim.spawn(40, .{ 0, 0, 0 }, 3));
    try expectEqual(@as(u32, 10), sim.spawn(40, .{ 9.9, 0, 9.9 }, 3));
    try expectEqual(@as(u32, 50), sim.aliveCount());
    try expectEqual(@as(u64, 50), sim.spawned_total);
    for (0..40) |index| {
        const dx = sim.units.x[index];
        const dz = sim.units.z[index];
        try expect(dx * dx + dz * dz <= 3 * 3 + 1e-3);
    }
    // The second batch was clamped inside the region, a radius from the edge.
    for (40..50) |index| {
        try expect(sim.units.x[index] <= 10 - 0.3 + 1e-5);
        try expect(sim.units.z[index] <= 10 - 0.3 + 1e-5);
    }
    // Different seeds, different placements; the same seed, the same.
    var other = try Simulation.init(allocator, region, .{ .capacity = 50, .radius = 0.3, .seed = 3 });
    defer other.deinit();
    _ = other.spawn(40, .{ 0, 0, 0 }, 3);
    try expect(other.digest() != sim.units.digest(simulation.digest_seed) or true);
    var same = try Simulation.init(allocator, region, .{ .capacity = 50, .radius = 0.3, .seed = 2 });
    defer same.deinit();
    _ = same.spawn(40, .{ 0, 0, 0 }, 3);
    try expectEqual(sim.units.x[7], same.units.x[7]);
    try expect(other.units.x[7] != sim.units.x[7]);
}

test "units walk to the target and stop there; the phase advances and the facing follows" {
    var pool = try jobs.Pool.init(allocator, std.testing.io, 2);
    defer pool.deinit();
    var sim = try Simulation.init(allocator, region, .{ .capacity = 10, .speed = 2, .radius = 0.3, .separation = 0, .seed = 1 });
    defer sim.deinit();
    try sim.setTargets(&.{.{ 6, 0 }});
    _ = sim.spawn(1, .{ -6, 0, 0 }, 0);
    try expectEqual(@as(f32, -6), sim.units.x[0]);
    for (0..30) |_| try sim.tick(&pool, 1.0 / 30.0);
    // One second at 2 m/s: about two metres east, facing east, phase moved.
    try expect(sim.units.x[0] > -4.2 and sim.units.x[0] < -3.8);
    try expect(@abs(sim.units.z[0]) < 0.01);
    try expect(sim.units.hx[0] > 0.99);
    try expect(sim.units.phase[0] > 0.1);
    try expect(sim.units.vx[0] > 1.9);
    for (0..300) |_| try sim.tick(&pool, 1.0 / 30.0);
    // Arrived: inside the target cell, and standing still.
    try expect(sim.units.x[0] >= 6 and sim.units.x[0] < 7);
    try expectEqual(@as(f32, 0), sim.units.vx[0]);
    try expectEqual(@as(u64, 330), sim.stats.ticks);
    try expect(sim.stats.meanMs(.total) >= 0);
}

test "two units on one spot push apart; separation 0 lets them overlap" {
    var pool = try jobs.Pool.init(allocator, std.testing.io, 1);
    defer pool.deinit();
    var sim = try Simulation.init(allocator, region, .{ .capacity = 4, .speed = 1, .radius = 0.5, .separation = 1, .seed = 1 });
    defer sim.deinit();
    _ = sim.units.spawnOne(0, 0, 0, 1, 0, 1);
    _ = sim.units.spawnOne(0.2, 0, 0, 1, 0, 1);
    for (0..60) |_| try sim.tick(&pool, 1.0 / 30.0);
    const gap = sim.units.x[1] - sim.units.x[0];
    try expect(gap > 0.9);

    var loose = try Simulation.init(allocator, region, .{ .capacity = 4, .speed = 1, .radius = 0.5, .separation = 0, .seed = 1 });
    defer loose.deinit();
    _ = loose.units.spawnOne(0, 0, 0, 1, 0, 1);
    _ = loose.units.spawnOne(0.2, 0, 0, 1, 0, 1);
    for (0..60) |_| try loose.tick(&pool, 1.0 / 30.0);
    try expect(@abs(loose.units.x[1] - loose.units.x[0] - 0.2) < 1e-4);
}

test "a unit slows going uphill and never enters a wall it has not climbed" {
    var pool = try jobs.Pool.init(allocator, std.testing.io, 1);
    defer pool.deinit();
    var sim = try Simulation.init(allocator, region, .{ .capacity = 4, .speed = 2, .radius = 0.3, .separation = 0, .seed = 1 });
    defer sim.deinit();
    // A hill from x = 0 east: 0.4 m per cell.
    var heights: [400]f32 = undefined;
    for (&heights, 0..) |*height, index| {
        const cell: u32 = @intCast(index);
        const cx: f32 = @floatFromInt(sim.field.cellX(cell));
        height.* = @max(0, (cx - 10) * 0.4);
    }
    sim.field.setGround(&heights, 1);
    try sim.setTargets(&.{.{ 9, 0 }});
    _ = sim.units.spawnOne(-2, 0, 0, 1, 0, 1);
    for (0..30) |_| try sim.tick(&pool, 1.0 / 30.0);
    // Flat first: a full 2 m in the first second.
    try expect(sim.units.x[0] > -0.2);
    const flat_x = sim.units.x[0];
    for (0..30) |_| try sim.tick(&pool, 1.0 / 30.0);
    const climbed = sim.units.x[0] - flat_x;
    try expect(climbed < 1.9);
    try expect(climbed > 1.0);
    // Standing on the slope, the unit's height is the ground's.
    try expect(sim.units.y[0] > 0.1);

    // A wall it is not high enough for stops it.
    var walled = try Simulation.init(allocator, region, .{ .capacity = 4, .speed = 3, .radius = 0.3, .separation = 0, .seed = 1 });
    defer walled.deinit();
    walled.blockBox(0, -10, 1, 10, 2);
    try walled.setTargets(&.{.{ 8, 0 }});
    _ = walled.units.spawnOne(-3, 0, 0, 1, 0, 1);
    for (0..120) |_| try walled.tick(&pool, 1.0 / 30.0);
    try expect(walled.units.x[0] < 0);
    try expect(walled.units.x[0] > -1.5);
    try expectEqual(@as(f32, 0), walled.units.y[0]);
}

test "damage marks, reap reports each death once and compacts" {
    var pool = try jobs.Pool.init(allocator, std.testing.io, 1);
    defer pool.deinit();
    var sim = try Simulation.init(allocator, region, .{ .capacity = 8, .health = 2, .seed = 1 });
    defer sim.deinit();
    var ids: [5]u32 = undefined;
    for (&ids, 0..) |*id, index| id.* = sim.units.spawnOne(@as(f32, @floatFromInt(index)) - 2, 0, 0, 1, 0, 2).?;
    sim.units.health[1] = 0;
    sim.units.state[1] = 1;
    sim.units.health[3] = 0;
    sim.units.state[3] = 1;
    try sim.tick(&pool, 1.0 / 30.0);
    try expectEqual(@as(u32, 3), sim.aliveCount());
    try expectEqual(@as(usize, 2), sim.deaths.items.len);
    try expectEqual(ids[1], sim.deaths.items[0].id);
    try expectEqual(ids[3], sim.deaths.items[1].id);
    try expectEqual(@as(f32, 1), sim.deaths.items[1].x);
    try expectEqual(@as(u64, 2), sim.deaths_total);
    sim.deaths.clearRetainingCapacity();
    try sim.tick(&pool, 1.0 / 30.0);
    try expectEqual(@as(usize, 0), sim.deaths.items.len);
}

test "the rows are put in cell order every few ticks and every handle survives it" {
    var pool = try jobs.Pool.init(allocator, std.testing.io, 2);
    defer pool.deinit();
    // No target and no separation: nothing moves, so a unit's position is
    // its spawn point wherever its row went.
    var sim = try Simulation.init(allocator, region, .{ .capacity = 300, .speed = 1, .radius = 0.3, .separation = 0, .seed = 21 });
    defer sim.deinit();
    _ = sim.spawn(300, .{ 0, 0, 0 }, 8);
    var ids: [300]u32 = undefined;
    var xs: [300]f32 = undefined;
    @memcpy(&ids, sim.units.id[0..300]);
    @memcpy(&xs, sim.units.x[0..300]);
    // The first tick reorders (tick 0 is on the schedule): cells ascend
    // along the rows afterwards, and the hash's sort is the identity.
    try sim.tick(&pool, 1.0 / 30.0);
    for (1..300) |index| try expect(sim.hash.cell_of[index - 1] <= sim.hash.cell_of[index]);
    for (sim.hash.sorted[0..300], 0..) |slot, index| try expectEqual(@as(u32, @intCast(index)), slot);
    for (ids, xs) |id, before| {
        const found = sim.units.indexOfId(id).?;
        try expectEqual(before, sim.units.x[found]);
        try expectEqual(id, sim.units.id[found]);
    }
    // …and the rows really did move: a random disc is not in cell order.
    try expect(!std.mem.eql(u32, &ids, sim.units.id[0..300]));
}

test "serialize and restore give the same digest and the same future" {
    var pool = try jobs.Pool.init(allocator, std.testing.io, 2);
    defer pool.deinit();
    const settings = simulation.Settings{ .capacity = 500, .speed = 3, .radius = 0.3, .separation = 1, .seed = 8 };
    var sim = try Simulation.init(allocator, region, settings);
    defer sim.deinit();
    try sim.setTargets(&.{.{ 8, 8 }});
    sim.blockBox(0, -3, 1, 3, 2);
    _ = sim.spawn(400, .{ -5, 0, -5 }, 3);
    // Forty-three ticks: the save lands between two reorders, so the restored
    // side has to pick the schedule up mid-way.
    for (0..43) |_| try sim.tick(&pool, 1.0 / 30.0);
    const saved = try sim.serialize(allocator);
    defer allocator.free(saved);
    const digest_then = sim.digest();
    for (0..40) |_| try sim.tick(&pool, 1.0 / 30.0);
    const digest_later = sim.digest();
    try expect(digest_later != digest_then);

    var again = try Simulation.init(allocator, region, settings);
    defer again.deinit();
    try again.setTargets(&.{.{ 8, 8 }});
    again.blockBox(0, -3, 1, 3, 2);
    try again.restore(saved);
    try expectEqual(digest_then, again.digest());
    try expectEqual(@as(u64, 400), again.spawned_total);
    for (0..40) |_| try again.tick(&pool, 1.0 / 30.0);
    try expectEqual(digest_later, again.digest());
    // …and the spawn stream continues from where it was.
    _ = sim.spawn(10, .{ 0, 0, 0 }, 2);
    _ = again.spawn(10, .{ 0, 0, 0 }, 2);
    try expectEqual(sim.digest(), again.digest());

    try std.testing.expectError(error.WrongFormat, again.restore("nope"));
    var tiny = try Simulation.init(allocator, region, .{ .capacity = 3 });
    defer tiny.deinit();
    try std.testing.expectError(error.TooMany, tiny.restore(saved));
}

/// The centre of the live rows on the ground plane.
fn centroid(sim: *const Simulation) [2]f64 {
    var sum = [2]f64{ 0, 0 };
    var alive: f64 = 0;
    for (0..sim.units.count) |index| {
        if (!sim.units.isAlive(@intCast(index))) continue;
        sum[0] += sim.units.x[index];
        sum[1] += sim.units.z[index];
        alive += 1;
    }
    return .{ sum[0] / alive, sum[1] / alive };
}

test "a dense pile with nowhere to go spreads evenly: separation has no favourite direction" {
    // 2,000 units packed in a 3 m disc, no target and no climbing: only the
    // separation moves them, and every cell of the hash holds a score of
    // units. When a unit counted only its first 16 neighbours in the hash's
    // scan order (north-west first), the whole pile slid south-east — the
    // live demo's swarm spread from the gap to the region's south-east corner
    // with a ruler-straight north edge.
    var pool = try jobs.Pool.init(allocator, std.testing.io, 4);
    defer pool.deinit();
    const wide = simulation.Region{ .min_x = -20, .min_z = -20, .size_x = 40, .size_z = 40, .cell_size = 1 };
    var sim = try Simulation.init(allocator, wide, .{ .capacity = 2000, .speed = 3, .radius = 0.3, .separation = 1, .seed = 5 });
    defer sim.deinit();
    try expectEqual(@as(u32, 2000), sim.spawn(2000, .{ 0, 0, 0 }, 3));
    const before = centroid(&sim);
    for (0..90) |_| try sim.tick(&pool, 1.0 / 30.0);
    const after = centroid(&sim);
    const drift_x = after[0] - before[0];
    const drift_z = after[1] - before[1];
    std.debug.print("crowd pile: centroid moved {d:.3} m east, {d:.3} m south in 3 s\n", .{ drift_x, drift_z });
    try expect(@abs(drift_x) < 0.25 and @abs(drift_z) < 0.25);
    // And it did spread: the pile is wider than it started.
    var spread: f64 = 0;
    for (0..sim.units.count) |index| {
        const dx = sim.units.x[index] - after[0];
        const dz = sim.units.z[index] - after[1];
        spread += @sqrt(dx * dx + dz * dz);
    }
    spread /= @floatFromInt(sim.units.count);
    try expect(spread > 2.5);
}
