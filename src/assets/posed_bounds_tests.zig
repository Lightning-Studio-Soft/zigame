//! How big a model is in a pose: `posed_bounds.zig`, on the walker of `anim_fixtures.zig`,
//! whose every number can be written down.
const std = @import("std");
const anim_fixtures = @import("anim_fixtures.zig");
const gltf = @import("gltf.zig");
const posed_bounds = @import("posed_bounds.zig");

const allocator = std.testing.allocator;

fn walker() !gltf.Model {
    const bytes = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(bytes);
    return gltf.parse(allocator, bytes, null, null);
}

fn expectBox(least: [3]f32, most: [3]f32, found: ?gltf.Bounds) !void {
    const box = found orelse return error.NoBox;
    errdefer std.debug.print("from {any} to {any}\n", .{ box.min, box.max });
    for (0..3) |axis| {
        try std.testing.expectApproxEqAbs(least[axis], box.min[axis], 1e-3);
        try std.testing.expectApproxEqAbs(most[axis], box.max[axis], 1e-3);
    }
}

test "assets.posed_bounds: the box goes round a model where its clip has it, not where its file has" {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var model = try walker();
    defer model.deinit();
    // As the file has it: the body over the foot, all of it flat.
    try expectBox(.{ -0.2, 0, 0 }, .{ 0.2, 1.2, 0 }, try posed_bounds.of(scratch.allocator(), &model, null, null));
    try expectBox(.{ -0.2, 0, 0 }, .{ 0.2, 1.2, 0 }, try posed_bounds.of(scratch.allocator(), &model, null, model.findAnimation("Idle")));
    // Run begins with the leg turned by 45 degrees about X: the foot, 0.9 m under the hip at
    // 0.9 m, is 0.636 m under it and as far behind.
    try expectBox(.{ -0.2, 0.2636, -0.6364 }, .{ 0.2, 1.2, 0 }, try posed_bounds.of(scratch.allocator(), &model, null, model.findAnimation("Run")));
}

test "assets.posed_bounds: only the parts of a name are asked, and there is no box round a name nobody has" {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var model = try walker();
    defer model.deinit();
    const run = model.findAnimation("Run");
    try expectBox(.{ -0.2, 0.2636, -0.6364 }, .{ 0.2, 1.2, 0 }, try posed_bounds.of(scratch.allocator(), &model, "Body", run));
    try std.testing.expectEqual(null, try posed_bounds.of(scratch.allocator(), &model, "Sword", run));
    try std.testing.expectEqual(null, try posed_bounds.of(scratch.allocator(), &model, "Sword", null));
}

test "assets.posed_bounds: a model without a skeleton is as big in any clip" {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var walks = try walker();
    defer walks.deinit();
    const bytes = try anim_fixtures.morphGlb(allocator);
    defer allocator.free(bytes);
    var model = try gltf.parse(allocator, bytes, null, null);
    defer model.deinit();
    const still = model.boundsNamed(null).?;
    try expectBox(still.min, still.max, try posed_bounds.of(scratch.allocator(), &model, null, walks.findAnimation("Run")));
}

test "assets.posed_bounds: a character made elsewhere stands about as tall as its file says" {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var model = try gltf.parse(allocator, @embedFile("fixtures/Fox.glb"), null, null);
    defer model.deinit();
    const still = model.boundsNamed(null).?.extent();
    for ([_][]const u8{ "Survey", "Walk", "Run" }) |clip| {
        const posed = (try posed_bounds.of(scratch.allocator(), &model, null, model.findAnimation(clip).?)).?.extent();
        errdefer std.debug.print("{s}: {any}, and the file {any}\n", .{ clip, posed, still });
        try std.testing.expect(posed[1] > still[1] * 0.5 and posed[1] < still[1] * 1.5);
        try std.testing.expect(posed[2] > still[2] * 0.5 and posed[2] < still[2] * 1.5);
    }
}
