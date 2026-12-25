//! Where the surfaces are (`gpu/trace_visit.zig`), against where they were put.
const std = @import("std");
const zm = @import("zmath");
const support = @import("trace_test_support.zig");
const trace_bvh = @import("trace_bvh.zig");
const trace_visit = @import("trace_visit.zig");
const cube_mesh = @import("../scene/mesh/cube.zig");

const testing = std.testing;
const allocator = testing.allocator;

const Met = struct {
    boxes: std.ArrayList(trace_bvh.Box) = .empty,

    pub fn meet(self: *Met, box: trace_bvh.Box) void {
        self.boxes.append(allocator, box) catch unreachable;
    }

    /// Whether one of the boxes is within `slack` of `point`.
    fn near(self: *const Met, point: [3]f32, slack: f32) bool {
        next: for (self.boxes.items) |box| {
            for (box.min, box.max, point) |low, high, value| if (value < low - slack or value > high + slack) continue :next;
            return true;
        }
        return false;
    }
};

test "trace_visit: a turned slab is met along its faces and not in the space around it" {
    var scene = try support.sceneWith(allocator, .{ .background = false });
    defer scene.deinit();
    var cube = try cube_mesh.cube(allocator);
    defer cube.deinit();
    const mesh = try scene.addMesh(.{ .source = 1 }, try support.trianglesOf(allocator, &cube));
    // 20 x 0.2 x 6 metres, leaning 45 degrees, its middle at (3, 1, 0).
    const lean: f32 = @sqrt(0.5);
    const slab = zm.mul(zm.scaling(20, 0.2, 6), zm.mul(zm.rotationZ(std.math.pi / 4.0), zm.translation(3, 1, 0)));
    _ = try scene.place(mesh, slab, .{});
    try scene.commit();

    var met: Met = .{};
    defer met.boxes.deinit(allocator);
    trace_visit.visit(&scene, .still, .{ .min = .{ -4, -4, -4 }, .max = .{ 10, 6, 4 } }, 0.5, &met);
    try testing.expect(met.boxes.items.len > 0);
    // On the slab's top, all along it.
    var along: f32 = -6;
    while (along <= 5) : (along += 0.25) {
        const top = [3]f32{ 3 + (along - 0.1) * lean, 1 + (along + 0.1) * lean, 1.3 };
        if (top[0] < -4 or top[0] > 10 or top[1] < -4 or top[1] > 6) continue;
        try testing.expect(met.near(top, 1.0e-3));
        // A metre above it there is nothing.
        try testing.expect(!met.near(.{ top[0] - lean, top[1] + lean, top[2] }, 0));
    }
    for (met.boxes.items) |box| for (box.min, box.max) |low, high| try testing.expect(high - low <= 0.5);

    // What lies outside is left out.
    met.boxes.clearRetainingCapacity();
    trace_visit.visit(&scene, .still, .{ .min = .{ -4, 3, -4 }, .max = .{ 0, 6, 4 } }, 0.5, &met);
    try testing.expectEqual(@as(usize, 0), met.boxes.items.len);
    trace_visit.visit(&scene, .loose, .{ .min = .{ -40, -40, -40 }, .max = .{ 40, 40, 40 } }, 0.5, &met);
    try testing.expectEqual(@as(usize, 0), met.boxes.items.len);
}

test "trace_visit: what moves is met where it went" {
    var scene = try support.sceneWith(allocator, .{ .background = false });
    defer scene.deinit();
    var cube = try cube_mesh.cube(allocator);
    defer cube.deinit();
    const mesh = try scene.addMesh(.{ .source = 1 }, try support.trianglesOf(allocator, &cube));
    scene.options.background = true;
    const id = try scene.place(mesh, zm.scaling(0.4, 0.4, 0.4), .{});
    try scene.commit();
    scene.move(id, zm.mul(zm.scaling(0.4, 0.4, 0.4), zm.translation(5, 0, 0)));
    try scene.commit();
    var met: Met = .{};
    defer met.boxes.deinit(allocator);
    trace_visit.visit(&scene, .loose, .{ .min = .{ -9, -9, -9 }, .max = .{ 9, 9, 9 } }, 0.5, &met);
    try testing.expectEqual(@as(usize, 1), met.boxes.items.len);
    try testing.expect(met.near(.{ 5, 0, 0 }, 0) and !met.near(.{ 0, 0, 0 }, 1));
}

test "trace_visit: what was just put down stands there, and what moves does not" {
    var scene = try support.sceneWith(allocator, .{ .background = false });
    defer scene.deinit();
    var cube = try cube_mesh.cube(allocator);
    defer cube.deinit();
    const mesh = try scene.addMesh(.{ .source = 1 }, try support.trianglesOf(allocator, &cube));
    scene.options.background = true;
    _ = try scene.place(mesh, zm.translation(90, 0, 0), .{});
    try scene.commit();
    // As a piece of ground that takes the place of the one before it.
    const id = try scene.place(mesh, zm.identity(), .{});
    try scene.commit();
    try testing.expectEqual(@as(usize, 1), scene.loose.items.len);
    try testing.expect(trace_visit.meets(&scene, .{ .min = .{ -2, -2, -2 }, .max = .{ 2, 2, 2 } }, 0.5));
    try testing.expect(!trace_visit.meets(&scene, .{ .min = .{ 3, -2, -2 }, .max = .{ 7, 2, 2 } }, 0.5));
    scene.move(id, zm.translation(5, 0, 0));
    try scene.commit();
    try testing.expect(!trace_visit.meets(&scene, .{ .min = .{ 3, -2, -2 }, .max = .{ 7, 2, 2 } }, 0.5));
}
