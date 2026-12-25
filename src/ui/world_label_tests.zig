const std = @import("std");
const world_label = @import("world_label.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const effects = @import("../effects/effects.zig");

const World = world_mod.World;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A camera at (0, 0, 5) looking at the origin, and one thing to name.
fn scene() !struct { world: World, camera: u32, subject: u32 } {
    var world = World.init(allocator);
    errdefer world.deinit();
    const camera = try world.createEntity();
    try world.setName(camera, "Camera");
    try world.setComponent(camera, components.Transform, .{ .position = .{ 0, 0, 5, 1 } });
    try world.setComponent(camera, components.CameraComponent, .{});
    const subject = try world.createEntity();
    try world.setName(subject, "Player");
    try world.setComponent(subject, components.Transform, .{ .position = .{ 0, 0, 0, 1 } });
    try world.setComponent(subject, components.Label, .{ .world = true });
    return .{ .world = world, .camera = camera, .subject = subject };
}

test "a tag at the origin lands in the middle of the frame, a metre up" {
    var built = try scene();
    defer built.world.deinit();
    const placed = world_label.place(&built.world, built.subject, 1280, 720).?;
    try expect(placed.on_screen);
    try expectEqual(@as(f32, 640), placed.x);
    // The default offset is a metre up, so the tag is ABOVE the centre line.
    try expect(placed.y < 360);
    try expect(placed.distance > 4.9 and placed.distance < 5.1);
}

test "an entity off to the side is clamped to the edge and says it is off screen" {
    var built = try scene();
    defer built.world.deinit();
    const transform = built.world.getComponentMut(built.subject, components.Transform).?;
    transform.position = .{ 1000, 0, 0, 1 };
    const placed = world_label.place(&built.world, built.subject, 1280, 720).?;
    try expect(!placed.on_screen);
    try expect(placed.x >= 0 and placed.x <= 1280);
    try expect(placed.y >= 0 and placed.y <= 720);
}

test "behind the camera is nothing at all, not a mirrored tag on the far side" {
    var built = try scene();
    defer built.world.deinit();
    const transform = built.world.getComponentMut(built.subject, components.Transform).?;
    // The camera looks down -z from z = 5, so z = 20 is behind it.
    transform.position = .{ 0, 0, 20, 1 };
    try expect(world_label.place(&built.world, built.subject, 1280, 720) == null);
}

test "a scene with no camera places nothing" {
    var world = World.init(allocator);
    defer world.deinit();
    const subject = try world.createEntity();
    try world.setComponent(subject, components.Transform, .{});
    try expect(world_label.place(&world, subject, 640, 360) == null);
}

test "the camera is the active one with the highest priority, lowest id on a tie" {
    var built = try scene();
    defer built.world.deinit();
    // A second camera, further away and higher priority, wins.
    const other = try built.world.createEntity();
    try built.world.setComponent(other, components.Transform, .{ .position = .{ 0, 0, 20, 1 } });
    try built.world.setComponent(other, components.CameraComponent, .{ .priority = 5 });
    var view = world_label.activeCamera(&built.world).?;
    try expectEqual(@as(f32, 20), view.position[2]);

    // …unless it is switched off, when the first one takes it back.
    built.world.getComponentMut(other, components.CameraComponent).?.active = false;
    view = world_label.activeCamera(&built.world).?;
    try expectEqual(@as(f32, 5), view.position[2]);

    // A tie goes to the lower entity id, so two runs agree.
    built.world.getComponentMut(other, components.CameraComponent).?.active = true;
    built.world.getComponentMut(other, components.CameraComponent).?.priority = 0;
    view = world_label.activeCamera(&built.world).?;
    try expectEqual(@as(f32, 5), view.position[2]);
}

test "a tag shakes as little as the picture does, and what a script asks for with the game" {
    var built = try scene();
    defer built.world.deinit();
    const world = &built.world;
    const point = math.Vec{ 0.5, 0.5, 0, 1 };
    const still = world_label.projectPoint(world, point, 1280, 720).?;
    const camera = world.entitiesWith(components.CameraComponent)[0];
    world.getComponentMut(camera, components.CameraComponent).?.triggerShake(0.5, 1);
    world.getComponentMut(camera, components.CameraComponent).?.tickShake(0.05);
    const tagged = try world.createEntity();
    try world.setComponent(tagged, components.Transform, .{ .position = point });
    const whole = world_label.place(world, tagged, 1280, 720).?;
    try expect(@abs(whole.x - still.x) > 5);
    // Whoever looks wants none of it: the tag stands where the picture does.
    world.viewer.shake = 0;
    try expectEqual(still.x, world_label.place(world, tagged, 1280, 720).?.x);
    // A script's answer is the same on every machine.
    try expectEqual(whole.x, world_label.projectPoint(world, point, 1280, 720).?.x);
}

test "a tag shakes with the blast that shakes the picture, and what a script asks for does not" {
    var built = try scene();
    defer built.world.deinit();
    const world = &built.world;
    var system: effects.System = .init(allocator, "");
    defer system.deinit();
    var why: effects.format.Diag = .{};
    _ = try system.library.put("blast",
        \\{"length": 1, "shakes": [{"name": "throw", "strength": 0.4, "lasts": 1, "reach": 30}]}
    , &why);
    world.effects = &system;
    const point = math.Vec{ 0.5, 0.5, 0, 1 };
    const tagged = try world.createEntity();
    try world.setComponent(tagged, components.Transform, .{ .position = point });
    const still = world_label.place(world, tagged, 1280, 720).?;
    _ = system.play(&.{ .name = "blast", .seed = 5 }).?;
    for (0..3) |_| system.tick(&.{}, 1.0 / 60.0);
    const thrown = world_label.place(world, tagged, 1280, 720).?;
    try expect(@abs(thrown.x - still.x) + @abs(thrown.y - still.y) > 5);
    // A script's answer is the same on every machine.
    try expectEqual(still.x, world_label.projectPoint(world, point, 1280, 720).?.x);
    // Whoever looks wants none of it: the tag stands where the picture does.
    world.viewer.shake = 0;
    try expectEqual(still, world_label.place(world, tagged, 1280, 720).?);
}

test "an orthographic camera places a tag too" {
    var built = try scene();
    defer built.world.deinit();
    const camera = built.world.getComponentMut(built.camera, components.CameraComponent).?;
    camera.mode = .orthographic;
    camera.ortho_size = 10;
    const placed = world_label.place(&built.world, built.subject, 1000, 1000).?;
    try expect(placed.on_screen);
    try expectEqual(@as(f32, 500), placed.x);
    // A metre up out of ten is a twentieth of the frame above the middle.
    try expectEqual(@as(f32, 450), placed.y);
}

test "in a tall window a tag is where a film's wider picture has what it names, and the ray through it finds it" {
    var built = try scene();
    defer built.world.deinit();
    const world = &built.world;
    world.getComponentMut(built.subject, components.Transform).?.position = .{ 1, 0.5, 0, 1 };
    world.getComponentMut(built.subject, components.Label).?.world_offset = math.vec3(0, 0, 0);
    const camera = world.getComponentMut(built.camera, components.CameraComponent).?;
    camera.fov = 60;
    const cut_off = world_label.place(world, built.subject, 540, 960).?;
    try world.setComponent(built.camera, @import("../story/film_lens.zig").Lens, .{ .film = 1 });
    const placed = world_label.place(world, built.subject, 540, 960).?;
    // As far to the side as a window of four by three has it, to the pixel.
    const share = 1.0 / (5.0 * @tan(math.toRadians(30.0)) * 4.0 / 3.0);
    try std.testing.expectApproxEqAbs(@as(f32, 270 + 270 * share), placed.x, 0.51);
    try expect(cut_off.x > placed.x + 50);
    for ([_]components.ProjectionMode{ .perspective, .orthographic }) |mode| {
        world.getComponentMut(built.camera, components.CameraComponent).?.mode = mode;
        const at = world_label.place(world, built.subject, 540, 960).?;
        const ray = world_label.screenToRay(world_label.activeCamera(world).?, at.x, at.y, 540, 960).?;
        const reach = -ray.origin[2] / ray.direction[2];
        const hit = ray.origin + ray.direction * math.splat3(reach);
        try std.testing.expectApproxEqAbs(@as(f32, 1), hit[0], 0.03);
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), hit[1], 0.03);
    }
}
