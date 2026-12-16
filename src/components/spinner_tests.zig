//! Tests for the Spinner component and its tick.
const std = @import("std");
const spinner = @import("spinner.zig");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const Spinner = spinner.Spinner;

fn expectVecApprox(expected: math.Vec, actual: math.Vec, tolerance: f32) !void {
    const expected_lanes: [4]f32 = expected;
    const actual_lanes: [4]f32 = actual;
    for (expected_lanes, actual_lanes) |want, got| {
        try std.testing.expectApproxEqAbs(want, got, tolerance);
    }
}

test "Spinner defaults" {
    const value = Spinner{};
    try std.testing.expectEqual(math.vec3_up, value.axis);
    try std.testing.expectEqual(@as(f32, 90.0), value.degrees_per_second);
    try std.testing.expect(value.enabled);
    try std.testing.expectEqualStrings("Spinner", spinner.meta.name);
    try std.testing.expectEqual(@as(usize, 3), spinner.meta.fields.len);
}

test "ticking one second at 90 deg/s rotates 90 degrees about +Y" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const cube = try world.createNamedEntity("Cube");
    try world.setComponent(cube, Transform, Transform.ident);
    try world.setComponent(cube, Spinner, .{});

    spinner.tick(&world, 1.0);

    const rotation = world.getComponent(cube, Transform).?.rotation;
    const expected = math.quatFromAxisAngle(math.vec3_up, math.toRadians(90.0));
    try expectVecApprox(expected, rotation, 1e-5);
    // +90° about +Y (right-handed) turns +X into -Z.
    try expectVecApprox(math.vec3(0, 0, -1), math.rotate(rotation, math.vec3_right), 1e-5);
}

test "many small ticks compose to the same rotation" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const cube = try world.createEntity();
    try world.setComponent(cube, Transform, Transform.ident);
    try world.setComponent(cube, Spinner, .{ .axis = math.vec3(0, 0, 2), .degrees_per_second = 45.0 });

    for (0..100) |_| spinner.tick(&world, 0.02);

    const rotation = world.getComponent(cube, Transform).?.rotation;
    const expected = math.quatFromAxisAngle(math.vec3(0, 0, 1), math.toRadians(90.0));
    try expectVecApprox(expected, rotation, 1e-4);
}

test "disabled spinners, zero axes and entities without a Transform are skipped" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const disabled = try world.createEntity();
    try world.setComponent(disabled, Transform, Transform.ident);
    try world.setComponent(disabled, Spinner, .{ .enabled = false });

    const zero_axis = try world.createEntity();
    try world.setComponent(zero_axis, Transform, Transform.ident);
    try world.setComponent(zero_axis, Spinner, .{ .axis = math.vec3_zero });

    const bare = try world.createEntity();
    try world.setComponent(bare, Spinner, .{});

    spinner.tick(&world, 1.0);

    try std.testing.expectEqual(math.qidentity, world.getComponent(disabled, Transform).?.rotation);
    try std.testing.expectEqual(math.qidentity, world.getComponent(zero_axis, Transform).?.rotation);
    try std.testing.expect(world.getComponent(bare, Transform) == null);
}
