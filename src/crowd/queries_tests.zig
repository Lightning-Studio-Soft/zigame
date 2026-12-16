const std = @import("std");
const simulation = @import("simulation.zig");
const queries = @import("queries.zig");

const Simulation = simulation.Simulation;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const region = simulation.Region{ .min_x = -10, .min_z = -10, .size_x = 20, .size_z = 20, .cell_size = 1 };

fn line(sim: *Simulation) void {
    // Five units along +X at x = 0, 1, 2, 3, 4 and one off to the side.
    for (0..5) |index| _ = sim.units.spawnOne(@floatFromInt(index), 0, 0, 1, 0, 2);
    _ = sim.units.spawnOne(2, 0, 3, 1, 0, 2);
}

test "sphere, cone and box counts and collection in index order" {
    var sim = try Simulation.init(allocator, region, .{ .capacity = 8 });
    defer sim.deinit();
    line(&sim);
    try expectEqual(@as(u32, 3), queries.count(&sim, .{ .sphere = .{ .centre = .{ 2, 0, 0 }, .radius = 1.01 } }));
    // 2.5 m takes the whole line (the ends are 2 m away) and not (2, 3).
    try expectEqual(@as(u32, 5), queries.count(&sim, .{ .sphere = .{ .centre = .{ 2, 0, 0 }, .radius = 2.5 } }));
    try expectEqual(@as(u32, 6), queries.count(&sim, .{ .sphere = .{ .centre = .{ 2, 0, 0 }, .radius = 3.01 } }));
    // A cone from the origin looking +X, 90° wide: the five on the axis (the
    // one AT the apex counts), not the one at (2, 3) — 56° off, past the 45° edge.
    try expectEqual(@as(u32, 5), queries.count(&sim, .{ .cone = .{ .apex = .{ 0, 0, 0 }, .direction = .{ 1, 0 }, .radius = 10, .half_angle_cos = 0.7071 } }));
    // A wide cone (66° each side) takes it too.
    try expectEqual(@as(u32, 6), queries.count(&sim, .{ .cone = .{ .apex = .{ 0, 0, 0 }, .direction = .{ 1, 0 }, .radius = 10, .half_angle_cos = 0.4 } }));
    // …and a short one stops before it.
    try expectEqual(@as(u32, 3), queries.count(&sim, .{ .cone = .{ .apex = .{ 0, 0, 0 }, .direction = .{ 1, 0 }, .radius = 2.5, .half_angle_cos = 0.4 } }));
    try expectEqual(@as(u32, 2), queries.count(&sim, .{ .box = .{ .min = .{ 1.5, -1 }, .max = .{ 3.5, 1 } } }));

    var out: [2]u32 = undefined;
    var total: u32 = 0;
    const written = queries.collect(&sim, .{ .box = .{ .min = .{ 0.5, -5 }, .max = .{ 10, 5 } } }, &out, &total);
    try expectEqual(@as(usize, 2), written);
    try expectEqual(@as(u32, 5), total);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, &out);
}

test "damage wounds, then kills; kill by id; the dead are not counted" {
    var sim = try Simulation.init(allocator, region, .{ .capacity = 8, .health = 2 });
    defer sim.deinit();
    line(&sim);
    try expectEqual(@as(u32, 3), queries.damage(&sim, .{ .sphere = .{ .centre = .{ 2, 0, 0 }, .radius = 1.01 } }, 1));
    try expectEqual(@as(f32, 1), sim.units.health[2]);
    try expect(sim.units.isAlive(2));
    try expectEqual(@as(u32, 3), queries.damage(&sim, .{ .sphere = .{ .centre = .{ 2, 0, 0 }, .radius = 1.01 } }, 1));
    try expect(!sim.units.isAlive(2));
    try expectEqual(@as(u32, 3), queries.count(&sim, .{ .box = .{ .min = .{ -10, -10 }, .max = .{ 10, 10 } } }));
    // Kill outright with 0, by id, and refuse an id that is gone.
    const sixth = sim.units.id[5];
    try expect(queries.kill(&sim, sixth));
    try expect(!queries.kill(&sim, sixth));
    try expect(!queries.kill(&sim, 99));
    try expectEqual(@as(u32, 2), queries.damage(&sim, .{ .box = .{ .min = .{ -10, -10 }, .max = .{ 10, 10 } } }, 0));
    try expectEqual(@as(u32, 0), queries.count(&sim, .{ .box = .{ .min = .{ -10, -10 }, .max = .{ 10, 10 } } }));
    try sim.reap();
    try expectEqual(@as(u32, 0), sim.aliveCount());
    try expectEqual(@as(usize, 6), sim.deaths.items.len);
}

test "a ray finds the nearest unit along it within the radius" {
    var sim = try Simulation.init(allocator, region, .{ .capacity = 8 });
    defer sim.deinit();
    line(&sim);
    try expectEqual(@as(?u32, 0), queries.raycast(&sim, .{ -5, 0 }, .{ 2, 0 }, 20, 0.3));
    try expectEqual(@as(?u32, 2), queries.raycast(&sim, .{ 1.5, 0.2 }, .{ 1, 0 }, 20, 0.3));
    // Too short, too far off the line, or backwards: nothing.
    try expectEqual(@as(?u32, null), queries.raycast(&sim, .{ -5, 0 }, .{ 1, 0 }, 4, 0.3));
    try expectEqual(@as(?u32, null), queries.raycast(&sim, .{ -5, 1 }, .{ 1, 0 }, 20, 0.3));
    try expectEqual(@as(?u32, null), queries.raycast(&sim, .{ -5, 0 }, .{ -1, 0 }, 20, 0.3));
    try expectEqual(@as(?u32, null), queries.raycast(&sim, .{ -5, 0 }, .{ 0, 0 }, 20, 0.3));
    // Up the line x = 2 from below: the one on the axis comes first, and from
    // above it only the one off the axis is ahead.
    try expectEqual(@as(?u32, 2), queries.raycast(&sim, .{ 2, -5 }, .{ 0, 1 }, 20, 0.3));
    try expectEqual(@as(?u32, 5), queries.raycast(&sim, .{ 2, 1 }, .{ 0, 1 }, 20, 0.3));
}

test "nearest: the closest live unit in reach, the first row on a tie, nothing out of reach" {
    var sim = try Simulation.init(allocator, region, .{ .capacity = 8 });
    defer sim.deinit();
    line(&sim);
    // From (2.6, 0): x = 3 is 0.4 away, x = 2 is 0.6.
    try expectEqual(@as(?u32, 3), queries.nearest(&sim, .{ 2.6, 0 }, 5));
    // Exactly between x = 1 and x = 2: the lower row wins.
    try expectEqual(@as(?u32, 1), queries.nearest(&sim, .{ 1.5, 0 }, 5));
    // The one at (2, 3) from above it.
    try expectEqual(@as(?u32, 5), queries.nearest(&sim, .{ 2, 3.4 }, 1));
    try expectEqual(@as(?u32, null), queries.nearest(&sim, .{ 9, 9 }, 2));
    // A dead unit is not a target.
    sim.units.state[3] = 1;
    try expectEqual(@as(?u32, 2), queries.nearest(&sim, .{ 2.6, 0 }, 5));
}
