//! Lights that are switched off (docs/RENDERING.md → "Lights"): they cost
//! nothing, change nothing, and a scene with only such lights is dark.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const world_lighting = @import("world_lighting.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const reference_picture = @import("reference_picture.zig");
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;
const Light = components.LightComponent;
const size: u32 = 160;

/// A floor and two balls on it, one PBR and one `second` (a toon one has a
/// rim), under `lights`, each 3 m up and a step further right than the one
/// before.
fn scene(lights: []const Light, second: components.MaterialModel) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const floor = try world.createNamedEntity("Floor");
    try world.setComponent(floor, Transform, Transform.ident.withScale(20).translate(.{ 0, -10, 0, 0 }));
    var cube = components.MeshRenderer{};
    cube.setMesh("cube");
    cube.setMaterial("white");
    try world.setComponent(floor, components.MeshRenderer, cube);
    for ([_]f32{ -1.2, 1.2 }, 0..) |x, index| {
        const ball = try world.createNamedEntity(if (index == 1) "Second" else "First");
        try world.setComponent(ball, Transform, Transform.ident.translate(.{ x, 1, 0, 0 }));
        var sphere = components.MeshRenderer{};
        sphere.setMesh("sphere");
        sphere.setMaterial("white");
        try world.setComponent(ball, components.MeshRenderer, sphere);
        if (index == 1) try world.setComponent(ball, components.MaterialComponent, .{ .model = second, .rim_width = 0.4, .rim_color = .{ 1, 1, 1, 1 } });
    }
    for (lights, 0..) |light, index| {
        var name: [16]u8 = undefined;
        const entity = try world.createNamedEntity(try std.fmt.bufPrint(&name, "Light{d}", .{index}));
        const step: f32 = @floatFromInt(index);
        // Turned down towards the floor, for the suns and the spots.
        const down = Transform.ident.withRotation(.{ 1, 0, 0, 0 }, -0.8 - 0.2 * step);
        try world.setComponent(entity, Transform, down.translate(.{ step - 1, 3, 1.5, 0 }));
        try world.setComponent(entity, Light, light);
    }
    return world;
}

/// The picture of `world`, and how many lights the frame shaded with.
fn render(renderer: *world_renderer.WorldRenderer, device: *headless.HeadlessDevice, world: *const World) !struct { pixels: []u8, lights: usize } {
    var camera = world_renderer.EntityCamera.lookingAt(.{ 0, 2.2, 6, 1 }, .{ 0, 0.8, 0, 1 });
    const pixels = try headless.renderToPixels(allocator, renderer, device.instance, world, camera.camera(), size, size, 0, null);
    return .{ .pixels = pixels, .lights = renderer.builder.lights.items.len };
}

fn brightness(pixels: []const u8) u64 {
    var sum: u64 = 0;
    for (pixels, 0..) |value, index| if (index % 4 != 3) {
        sum += value;
    };
    return sum / (pixels.len / 4 * 3);
}

/// A frame under `lights` shades with `shaded` of them, and is the picture
/// `same_as` gives.
fn expectLights(device: *headless.HeadlessDevice, second: components.MaterialModel, lights: []const Light, shaded: usize, same_as: []const Light) !void {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = try scene(lights, second);
    defer world.deinit();
    const picture = try render(&renderer, device, &world);
    defer allocator.free(picture.pixels);
    var plain = try scene(same_as, second);
    defer plain.deinit();
    const expected = try render(&renderer, device, &plain);
    defer allocator.free(expected.pixels);
    try std.testing.expectEqual(shaded, picture.lights);
    try reference_picture.expectSame(expected.pixels, picture.pixels);
}

const sun = Light{ .kind = .directional, .intensity = 1.5 };
const lamp = Light{ .kind = .point, .intensity = 6, .range = 8 };

test "dark lights: a light switched off is not shaded, and the picture is the one without it" {
    const device = try headless.sharedDevice();
    const lit = [_]Light{ sun, lamp };
    // Last in the list, so the lit ones stand where they do alone.
    const off = [_]Light{
        .{ .kind = .point, .intensity = 0, .range = 8 },
        .{ .kind = .point, .intensity = 5, .range = 8, .color = .{ 0, 0, 0, 1 } },
        .{ .kind = .point, .intensity = 5, .range = 0 },
        .{ .kind = .spot, .intensity = 0, .range = 8 },
        .{ .kind = .directional, .intensity = 0 },
        .{ .kind = .directional, .intensity = 0, .cast_shadows = false },
    };
    for (&off) |*light| try std.testing.expect(world_lighting.isDark(light));
    try expectLights(device, .toon, &(lit ++ off), lit.len, &lit);
}

test "dark lights: a lamp with no range lights nothing, not the box of pixels it stands in" {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var pictures: [3][]u8 = undefined;
    for ([_]f32{ 8, 0, -8 }, &pictures) |range, *picture| {
        var world = try scene(&.{ sun, .{ .kind = .point, .intensity = 5, .range = range, .cast_shadows = false } }, .pbr);
        defer world.deinit();
        // Low over the floor between the balls, in plain view.
        const entity = world.entitiesWith(Light)[1];
        try world.setComponent(entity, Transform, Transform.ident.translate(.{ 0, 0.4, 2, 0 }));
        picture.* = (try render(&renderer, device, &world)).pixels;
    }
    defer for (pictures) |pixels| allocator.free(pixels);
    var alone = try scene(&.{sun}, .pbr);
    defer alone.deinit();
    const without = try render(&renderer, device, &alone);
    defer allocator.free(without.pixels);
    var changed: [3]usize = @splat(0);
    for (pictures, &changed) |pixels, *count| {
        for (0..size * size) |index| count.* += @intFromBool(!std.mem.eql(u8, pixels[index * 4 ..][0..4], without.pixels[index * 4 ..][0..4]));
    }
    std.debug.print("\n[dark lights] pixels a lamp changes, at range 8: {d}, 0: {d}, -8: {d}\n", .{ changed[0], changed[1], changed[2] });
    try std.testing.expect(changed[0] > 1000);
    for (pictures[1..]) |pixels| try reference_picture.expectSame(without.pixels, pixels);
}

test "dark lights: a lamp that is off does not light the rim of a toon surface" {
    // The rim is brighter on the side a light's band reaches, however little
    // the light gives: so Lamplighter's lanterns lit the rims around them
    // while they were out.
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const weak = Light{ .kind = .directional, .intensity = 0.2 };
    var changed: [2]usize = @splat(0);
    for ([_]f32{ 1e-5, 0 }, &changed) |intensity, *count| {
        var pictures: [2][]u8 = undefined;
        for (&pictures, 1..) |*picture, lights| {
            var world = try scene(([_]Light{ weak, .{ .kind = .point, .intensity = intensity, .range = 9, .cast_shadows = false } })[0..lights], .toon);
            defer world.deinit();
            // The sun comes from the left and the lamp stands low on the
            // right, where the sun leaves the toon ball's rim dark.
            try world.setComponent(world.entitiesWith(Light)[0], Transform, Transform.ident.withRotation(.{ 0, 1, 0, 0 }, -std.math.pi / 2.0));
            if (lights == 2) try world.setComponent(world.entitiesWith(Light)[1], Transform, Transform.ident.translate(.{ 4, 0.6, 1, 0 }));
            picture.* = (try render(&renderer, device, &world)).pixels;
        }
        defer for (pictures) |pixels| allocator.free(pixels);
        for (0..size * size) |index| count.* += @intFromBool(!std.mem.eql(u8, pictures[0][index * 4 ..][0..4], pictures[1][index * 4 ..][0..4]));
        if (intensity == 0) try reference_picture.expectSame(pictures[0], pictures[1]);
    }
    std.debug.print("\n[dark lights] rim pixels a lamp too faint to see changes: {d}, one that is off: {d}\n", .{ changed[0], changed[1] });
    try std.testing.expect(changed[0] > 20);
}

test "dark lights: a dark sun stays only while a later sun is shadowed through its map" {
    const device = try headless.sharedDevice();
    const dark = Light{ .kind = .directional, .intensity = 0 };
    // Too weak to see and not switched off: the picture with that sun kept.
    const faint = Light{ .kind = .directional, .intensity = 1e-20 };
    var unshadowed = sun;
    unshadowed.cast_shadows = false;
    try expectLights(device, .pbr, &.{ dark, sun }, 2, &.{ faint, sun });
    try expectLights(device, .pbr, &.{ dark, unshadowed }, 1, &.{ faint, unshadowed });
    try expectLights(device, .pbr, &.{ dark, dark, lamp }, 1, &.{ faint, faint, lamp });
}

test "dark lights: the god rays stay the first sun's, also when it is switched off" {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    // The moon comes after the sun and shines into the camera over the floor.
    var moon = sun;
    moon.cast_shadows = false;
    var pictures: [3][]u8 = undefined;
    const first = [_]Light{ .{ .kind = .directional, .intensity = 0 }, .{ .kind = .directional, .intensity = 1e-20 }, moon };
    for (&first, &pictures) |light, *picture| {
        var world = try scene(&.{ light, moon }, .pbr);
        defer world.deinit();
        for (world.entitiesWith(Light)) |entity| {
            try world.setComponent(entity, Transform, Transform.ident.withRotation(.{ 0, 1, 0, 0 }, std.math.pi).translate(.{ 0, 3, 0, 0 }));
        }
        const eye = try world.createNamedEntity("Eye");
        try world.setComponent(eye, components.CameraComponent, .{});
        try world.setComponent(eye, components.PostProcess, .{ .god_rays = 1 });
        picture.* = (try render(&renderer, device, &world)).pixels;
    }
    defer for (pictures) |pixels| allocator.free(pixels);
    std.debug.print("\n[dark lights] god rays, first sun off {d}, too faint {d}, on {d}\n", .{ brightness(pictures[0]), brightness(pictures[1]), brightness(pictures[2]) });
    try std.testing.expect(brightness(pictures[2]) > brightness(pictures[1]) + 5);
    try reference_picture.expectSame(pictures[1], pictures[0]);
}

test "dark lights: a scene whose lights are all switched off is dark, also right after they were on" {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = try scene(&.{ sun, lamp }, .toon);
    defer world.deinit();
    const on = try render(&renderer, device, &world);
    defer allocator.free(on.pixels);
    for (world.entitiesWith(Light)) |entity| {
        var light = world.getComponent(entity, Light).?.*;
        light.intensity = 0;
        try world.setComponent(entity, Light, light);
    }
    const off = try render(&renderer, device, &world);
    defer allocator.free(off.pixels);

    var fresh = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer fresh.deinit();
    const never_on = try render(&fresh, device, &world);
    defer allocator.free(never_on.pixels);
    // A scene with no Light at all is the one that gets a default sun.
    var bare = try scene(&.{}, .toon);
    defer bare.deinit();
    const default_sun = try render(&fresh, device, &bare);
    defer allocator.free(default_sun.pixels);

    std.debug.print("\n[dark lights] brightness: on {d}, off {d}, never on {d}, no Light {d}\n", .{ brightness(on.pixels), brightness(off.pixels), brightness(never_on.pixels), brightness(default_sun.pixels) });
    try std.testing.expectEqual(@as(usize, 0), off.lights);
    try std.testing.expectEqual(@as(usize, 1), default_sun.lights);
    try std.testing.expect(brightness(off.pixels) < brightness(on.pixels));
    try std.testing.expect(brightness(off.pixels) < brightness(default_sun.pixels));
    try reference_picture.expectSame(never_on.pixels, off.pixels);
}
