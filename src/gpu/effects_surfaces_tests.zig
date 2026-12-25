//! Places on a model's skin: on it, spread by area, the same every time, and
//! none where there is no skin.
const std = @import("std");
const math = @import("../math/vec.zig");
const surfaces = @import("effects_surfaces.zig");
const params = @import("../effects/params.zig");
const cube_mesh = @import("../scene/mesh/cube.zig");
const sphere_mesh = @import("../scene/mesh/sphere.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

const testing = std.testing;

test "effects: places on a cube's skin lie on its faces, as many on each" {
    var cube = try cube_mesh.cube(testing.allocator);
    defer cube.deinit();
    var places: [600]params.SurfacePoint = undefined;
    const count = try surfaces.scatter(testing.allocator, &.{.{ .vertices = cube.vertices, .indices = cube.indices, .placed = math.identity() }}, &places);
    try testing.expectEqual(places.len, count);
    var on_face: [6]u32 = @splat(0);
    for (&places) |*place| {
        var on: ?usize = null;
        for (0..3) |axis| {
            // Half a metre out, facing out.
            if (@abs(@abs(place.position[axis]) - 0.5) > 1e-5 or @abs(place.normal[axis]) < 0.999) continue;
            try testing.expect(place.position[axis] * place.normal[axis] > 0);
            on = axis * 2 + @intFromBool(place.normal[axis] > 0);
        }
        on_face[on orelse return error.OffTheSkin] += 1;
        // Six square metres in six hundred places.
        try testing.expectApproxEqAbs(@as(f32, 0.1), place.apart, 1e-4);
    }
    for (on_face) |number| try testing.expectEqual(@as(u32, 100), number);
}

test "effects: a large triangle has as many more places as it is larger" {
    const corners = [_]Vertex{
        .new(math.vec3(0, 0, 0), math.vec3(0, 1, 0), math.vec3(0, 0, 0)), .new(math.vec3(0, 0, 1), math.vec3(0, 1, 0), math.vec3(0, 0, 0)), .new(math.vec3(1, 0, 0), math.vec3(0, 1, 0), math.vec3(0, 0, 0)),
        .new(math.vec3(5, 0, 0), math.vec3(0, 1, 0), math.vec3(0, 0, 0)), .new(math.vec3(5, 0, 3), math.vec3(0, 1, 0), math.vec3(0, 0, 0)), .new(math.vec3(8, 0, 0), math.vec3(0, 1, 0), math.vec3(0, 0, 0)),
    };
    var places: [1000]params.SurfacePoint = undefined;
    _ = try surfaces.scatter(testing.allocator, &.{.{ .vertices = &corners, .indices = &.{ 0, 1, 2, 3, 4, 5 }, .placed = math.identity() }}, &places);
    var small: usize = 0;
    for (&places) |*place| {
        if (place.position[0] <= 1) small += 1;
        try testing.expectApproxEqAbs(@as(f32, 1), place.normal[1], 1e-5);
    }
    try testing.expectApproxEqAbs(@as(f32, 100), @as(f32, @floatFromInt(small)), 1);
}

test "effects: nothing to stand on gives no places, and broken numbers no crash" {
    var places: [16]params.SurfacePoint = undefined;
    try testing.expectEqual(@as(usize, 0), try surfaces.scatter(testing.allocator, &.{}, &places));
    const one = [_]Vertex{.new(math.vec3(1, 1, 1), math.vec3(0, 1, 0), math.vec3(0, 0, 0))};
    // A triangle with no width, and one that names corners it does not have.
    try testing.expectEqual(@as(usize, 0), try surfaces.scatter(testing.allocator, &.{.{ .vertices = &one, .indices = &.{ 0, 0, 0, 0, 7, 9, 0 }, .placed = math.identity() }}, &places));
    var ball = try sphere_mesh.sphere(testing.allocator, 0.5, 16, 8);
    defer ball.deinit();
    _ = try surfaces.scatter(testing.allocator, &.{ .{ .vertices = &one, .indices = &.{ 0, 7, 9 }, .placed = math.identity() }, .{ .vertices = ball.vertices, .indices = ball.indices, .placed = math.identity() } }, &places);
    for (&places) |*place| try testing.expect(std.math.hypot(std.math.hypot(place.position[0], place.position[1]), place.position[2]) > 0.4);
}
