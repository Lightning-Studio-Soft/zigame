//! The transparency planner without a device (`gpu/transparency.zig`): where
//! each particle emitter goes among the sorted translucent meshes.
const std = @import("std");
const transparency = @import("transparency.zig");

const allocator = std.testing.allocator;
const Step = transparency.Step;

fn expectSteps(expected: []const Step, actual: []const Step) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try std.testing.expectEqualDeep(want, got);
}

test "no translucent mesh: every emitter after the sprites, in the world's order" {
    var result = try transparency.plan(allocator, &.{}, &.{ 3, 9, 1 });
    defer result.deinit(allocator);
    try expectSteps(&.{}, result.before_sprites);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, result.emitter_order);
    try std.testing.expectEqual(transparency.Range{ .start = 0, .end = 3 }, result.after_sprites);
    try std.testing.expectEqualSlices(u32, &.{}, result.breaks);
}

test "no emitter: the meshes in one step" {
    var result = try transparency.plan(allocator, &.{ 9, 5, 2 }, &.{});
    defer result.deinit(allocator);
    try expectSteps(&.{.{ .meshes = .{ .start = 0, .end = 3 } }}, result.before_sprites);
    try std.testing.expectEqual(transparency.Range{ .start = 0, .end = 0 }, result.after_sprites);
}

test "emitters nearer than every mesh keep the old order: meshes, sprites, then emitters" {
    var result = try transparency.plan(allocator, &.{ 9, 5 }, &.{ 1, 4, 2 });
    defer result.deinit(allocator);
    try expectSteps(&.{.{ .meshes = .{ .start = 0, .end = 2 } }}, result.before_sprites);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, result.emitter_order);
    try std.testing.expectEqual(transparency.Range{ .start = 0, .end = 3 }, result.after_sprites);
}

test "an emitter behind a pane is drawn before it, and splits the run it falls in" {
    // Meshes at 10, 8, 5, 3 m; a fire at 6 m sits between the second and third.
    var result = try transparency.plan(allocator, &.{ 10, 8, 5, 3 }, &.{6});
    defer result.deinit(allocator);
    try expectSteps(&.{
        .{ .meshes = .{ .start = 0, .end = 2 } },
        .{ .particles = .{ .start = 0, .end = 1 } },
        .{ .meshes = .{ .start = 2, .end = 4 } },
    }, result.before_sprites);
    try std.testing.expectEqualSlices(u32, &.{2}, result.breaks);
    try std.testing.expectEqual(transparency.Range{ .start = 1, .end = 1 }, result.after_sprites);
}

test "an emitter behind every mesh goes first, with no break" {
    var result = try transparency.plan(allocator, &.{ 10, 8 }, &.{20});
    defer result.deinit(allocator);
    try expectSteps(&.{
        .{ .particles = .{ .start = 0, .end = 1 } },
        .{ .meshes = .{ .start = 0, .end = 2 } },
    }, result.before_sprites);
    try std.testing.expectEqualSlices(u32, &.{}, result.breaks);
}

test "emitters in one slot keep the world's order; a mesh between two reorders them" {
    // Emitter 0 at 4 m (after all three meshes), 1 at 9 m (after the first),
    // 2 at 8.5 m (also after the first).
    var result = try transparency.plan(allocator, &.{ 10, 7, 5 }, &.{ 4, 9, 8.5 });
    defer result.deinit(allocator);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 0 }, result.emitter_order);
    try expectSteps(&.{
        .{ .meshes = .{ .start = 0, .end = 1 } },
        .{ .particles = .{ .start = 0, .end = 2 } },
        .{ .meshes = .{ .start = 1, .end = 3 } },
    }, result.before_sprites);
    try std.testing.expectEqual(transparency.Range{ .start = 2, .end = 3 }, result.after_sprites);
}

test "layers of effects go just before their meshes, after the emitters there, and split the runs" {
    const depths = [_]f32{ 10, 8, 6, 4 };
    // One emitter where a layer goes too, and one where none does.
    var result = try transparency.planWith(allocator, &depths, &.{ 7, 5 }, &.{ 0, 2 });
    defer result.deinit(allocator);
    try expectSteps(&.{
        .{ .effects = 0 },
        .{ .meshes = .{ .start = 0, .end = 2 } },
        .{ .particles = .{ .start = 0, .end = 1 } },
        .{ .effects = 1 },
        .{ .meshes = .{ .start = 2, .end = 3 } },
        .{ .particles = .{ .start = 1, .end = 2 } },
        .{ .meshes = .{ .start = 3, .end = 4 } },
    }, result.before_sprites);
    try std.testing.expectEqualSlices(u32, &.{ 2, 3 }, result.breaks);
    // One layer only, and no emitter at all.
    var alone = try transparency.planWith(allocator, &depths, &.{}, &.{3});
    defer alone.deinit(allocator);
    try expectSteps(&.{
        .{ .meshes = .{ .start = 0, .end = 3 } },
        .{ .effects = 0 },
        .{ .meshes = .{ .start = 3, .end = 4 } },
    }, alone.before_sprites);
    try std.testing.expectEqualSlices(u32, &.{3}, alone.breaks);
}

test "a tie goes after the mesh, as the old order had it; a NaN depth goes after the sprites" {
    try std.testing.expectEqual(@as(u32, 2), transparency.slotOf(&.{ 10, 6, 3 }, 6));
    try std.testing.expectEqual(@as(u32, 3), transparency.slotOf(&.{ 10, 6, 3 }, std.math.nan(f32)));
    try std.testing.expectEqual(@as(u32, 0), transparency.slotOf(&.{ 10, 6, 3 }, 11));
}
