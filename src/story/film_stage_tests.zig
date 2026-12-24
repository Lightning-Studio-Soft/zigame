//! Tests for which camera the picture is taken from (`film_stage.zig`).
const std = @import("std");
const components = @import("../components/mod.zig");
const film_lens = @import("film_lens.zig");
const film_stage = @import("film_stage.zig");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const expectEqual = std.testing.expectEqual;

test "the player's camera is the best that no story films with" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try expectEqual(null, film_stage.playersCamera(&world));
    var made: [4]u32 = undefined;
    for (&made, [_]i32{ 0, 5, 1000, 2000 }) |*entity, priority| {
        entity.* = try world.createEntity();
        try world.setComponent(entity.*, Transform, .{});
        try world.setComponent(entity.*, components.CameraComponent, .{ .priority = priority });
    }
    try world.setComponent(made[2], components.Timeline, .{});
    try world.setComponent(made[3], film_stage.TalkCamera, .{});
    try expectEqual(@as(?u32, made[1]), film_stage.playersCamera(&world));
    // A conversation borrows a time line's picture as well.
    try expectEqual(@as(?u32, made[2]), film_stage.cameraUnder(&world));
    world.getComponentMut(made[1], components.CameraComponent).?.active = false;
    try expectEqual(@as(?u32, made[0]), film_stage.playersCamera(&world));
}

test "a picture is taken with the lens the view has and the reach the player's camera has" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const game = try world.createEntity();
    try world.setComponent(game, Transform, .{});
    try world.setComponent(game, components.CameraComponent, .{ .near = 0.3, .far = 777 });
    const parent = try world.createEntity();
    try world.setComponent(parent, Transform, .{ .position = math.vec3(10, 0, 0) });
    const film = try world.createEntity();
    try world.setParent(film, parent);
    try film_stage.take(&world, film, .{ .position = .{ 1, 2, 3 }, .fov = 33 }, 9, .comes_on);
    const camera = world.getComponent(film, components.CameraComponent).?;
    try expectEqual(@as(f32, 33), camera.fov);
    try expectEqual(@as(f32, 777), camera.far);
    try expectEqual(@as(i32, 9), camera.priority);
    // Where it is in the world, whatever it hangs from.
    const seen = film_stage.viewOf(&world, film).?;
    for ([_]f32{ 1, 2, 3 }, seen.position) |wanted, found| try std.testing.expectApproxEqAbs(wanted, found, 1e-5);
}

test "a film's camera remembers a step for the frames between two, counts its cuts, and is nobody's when it is over" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const film = try world.createEntity();
    const Expected = struct { before: f32, cuts: u32 };
    for ([_]film_stage.Join{ .comes_on, .goes_on, .cuts, .goes_on }, [_]f32{ 40, 42, 30, 31 }, [_]Expected{
        .{ .before = 40, .cuts = 0 },
        .{ .before = 40, .cuts = 0 },
        .{ .before = 30, .cuts = 1 },
        .{ .before = 30, .cuts = 1 },
    }) |join, fov, wanted| {
        try film_stage.take(&world, film, .{ .fov = fov, .focus = 3, .blur = 0.6, .shape = 2.39 }, 9, join);
        const lens = film_lens.of(&world, film).?;
        try expectEqual(wanted, Expected{ .before = lens.before, .cuts = lens.cuts });
        try expectEqual([4]f32{ 3, 0.6, 2.39, 1 }, .{ lens.focus, lens.blur, lens.shape, lens.film });
    }
    film_stage.rest(&world, film, true);
    try expectEqual(film_lens.Lens{ .cuts = 2 }, film_lens.of(&world, film).?);
    try expectEqual(false, world.getComponent(film, components.CameraComponent).?.active);
}

test "a flat game is filmed flat, and by a deep camera only when the shot names one" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const game = try world.createEntity();
    try world.setComponent(game, Transform, .{ .position = math.vec3(0, 0, 10) });
    try world.setComponent(game, components.CameraComponent, .{ .mode = .orthographic, .ortho_size = 5 });
    try world.setComponent(game, components.PostProcess, .{});
    const own = film_stage.viewOf(&world, game).?;
    try expectEqual([2]f32{ 5, 0 }, .{ own.flat, own.film });
    try expectEqual(game, own.look);
    const film = try world.createEntity();
    var view = own;
    view.flat = 3;
    try film_stage.take(&world, film, view, 9, .comes_on);
    var camera = world.getComponent(film, components.CameraComponent).?.*;
    try expectEqual(components.camera_mod.ProjectionMode.orthographic, camera.mode);
    try expectEqual(@as(f32, 3), camera.ortho_size);
    try expectEqual(@as(f32, 3), film_lens.of(&world, film).?.before);
    view.flat = 0;
    try film_stage.take(&world, film, view, 9, .goes_on);
    camera = world.getComponent(film, components.CameraComponent).?.*;
    try expectEqual(components.camera_mod.ProjectionMode.perspective, camera.mode);
    // Its angle is nothing its height has to do with.
    try expectEqual(camera.fov, film_lens.of(&world, film).?.before);
}
