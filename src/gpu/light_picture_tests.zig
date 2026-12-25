//! The picture of the light that has bounced (docs/RENDERING.md → "Bounced light",
//! `light_picture.zig`): which pixels have their light from it, and that no light gets around a
//! wall in it. How right that light is, against a path traced picture, is in
//! `bounced_light_tests.zig`.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const support = @import("trace_test_support.zig");
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const WorldRenderer = world_renderer.WorldRenderer;
const width: u32 = 640;
const height: u32 = 360;

/// White where a pixel asked the probes itself.
const asking_shader =
    \\fn surface(in: Surface) -> vec4<f32> {
    \\    let light = ambient_light(in);
    \\    return vec4<f32>(select(vec3<f32>(0.0), vec3<f32>(1.0), probe_asked) + min(light, vec3<f32>(0.0)), 1.0);
    \\}
;

fn stand(world: *World, mesh: []const u8, position: [3]f32, scale: [3]f32, turned: f32, material: components.MaterialComponent) !void {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, .{
        .position = math.vec3(position[0], position[1], position[2]),
        .rotation = Transform.ident.withRotation(math.vec3_up, turned).rotation,
        .scale = math.vec3(scale[0], scale[1], scale[2]),
    });
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    try world.setComponent(entity, components.MaterialComponent, material);
}

/// A yard with crates, balls and a fence of posts as thin as a finger, and wires between them.
fn yard(world: *World, material: components.MaterialComponent) !void {
    try stand(world, "cube", .{ 0, -0.5, 0 }, .{ 60, 1, 60 }, 0, material);
    for (0..5) |number| {
        const at: f32 = @floatFromInt(number);
        try stand(world, "cube", .{ at * 1.7 - 4, 0.4, -at * 1.3 }, .{ 0.8, 0.8, 0.8 }, at * 0.7, material);
        try stand(world, "sphere", .{ at * 1.5 - 2.5, 0.35, 2 - at * 0.9 }, .{ 0.7, 0.7, 0.7 }, 0, material);
    }
    for (0..12) |number| try stand(world, "cube", .{ @as(f32, @floatFromInt(number)) * 0.5 - 3, 0.5, 2.6 }, .{ 0.02, 1, 0.02 }, 0.3, material);
    for (0..3) |number| try stand(world, "cube", .{ -0.25, @as(f32, @floatFromInt(number)) * 0.4 + 0.15, 2.6 }, .{ 5.5, 0.006, 0.006 }, 0, material);
}

test "light_picture: next to every pixel has its light from the picture, thin things too" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/asks.wgsl", .data = asking_shader });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try folder.dir.realPath(testing.io, &buffer)];
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    renderer.bounced.rounds = 2;
    var world = World.init(allocator);
    defer world.deinit();
    var material = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 };
    material.setShader("assets/asks.wgsl");
    try yard(&world, material);
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0, 0, 0, 1 }, .bounced_light = .low });
    var most: f64 = 0;
    for ([_][2][3]f32{ .{ .{ 0, 1.6, 6 }, .{ 0, 0.4, 0 } }, .{ .{ 3, 0.3, 5 }, .{ 0, 0.3, 0 } }, .{ .{ -9, 7, 14 }, .{ 0, 0, 0 } } }, 0..) |look, number| {
        const camera = world_renderer.EntityCamera.lookingAt(math.vec3(look[0][0], look[0][1], look[0][2]), math.vec3(look[1][0], look[1][1], look[1][2]));
        const picture = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        defer allocator.free(picture);
        var asked: f64 = 0;
        for (0..width * height) |pixel| asked += @floatFromInt(@intFromBool(picture[pixel * 4 + 1] > 128));
        const share = asked / (width * height);
        var name: [48]u8 = undefined;
        const titled = try std.fmt.bufPrint(&name, "who asks {d}", .{number});
        lab.say("{s}: {d:.4} of the pixels\n", .{ titled, share });
        try lab.showPictures(titled, width, height, &.{picture});
        most = @max(most, share);
    }
    try testing.expect(most < 0.02);
}

test "light_picture: seen from above, no light comes around a wall" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    // A lamp on one side, lower than the wall. The other side sees nothing that it lights, but in
    // the picture they are a hand apart.
    const white = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 };
    var world = World.init(allocator);
    defer world.deinit();
    try stand(&world, "cube", .{ 0, -0.5, 0 }, .{ 12, 1, 12 }, 0, white);
    try stand(&world, "cube", .{ 0, 0.4, 0 }, .{ 0.1, 0.8, 12 }, 0, white);
    const lamp = try world.createEntity();
    try world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(3, 0.5, 0)));
    try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 40, .range = 12 });
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0, 0, 0, 1 } });
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(-0.2, 3, 0.01), math.vec3(-0.2, 0, 0));
    var pictures: [4][]const u8 = undefined;
    var made: usize = 0;
    defer for (pictures[0..made]) |picture| allocator.free(picture);
    for ([_]components.EnvironmentBouncedLight{ .off, .low, .medium, .high }) |quality| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        pictures[made] = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        made += 1;
    }
    try lab.showPictures("around a wall", width, height, &pictures);
    var worst: i32 = 0;
    for (pictures[1..], [_][]const u8{ "low", "medium", "high" }) |picture, name| {
        // The floor on the dark side, up to the wall's foot.
        var most: i32 = 0;
        var where: usize = 0;
        for (0..height) |row| for (width / 2 - 60..width / 2 + 16) |column| {
            const more = @as(i32, picture[(row * width + column) * 4 + 1]) - pictures[0][(row * width + column) * 4 + 1];
            if (more > most) where = column;
            most = @max(most, more);
        };
        lab.say("around a wall, {s}: {d} of 255 at most, at {d}\n", .{ name, most, where });
        worst = @max(worst, most);
    }
    try testing.expect(worst < 6);
}
