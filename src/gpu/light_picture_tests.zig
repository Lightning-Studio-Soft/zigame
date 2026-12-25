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
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const gltf = @import("../assets/gltf.zig");
const sphere_mesh = @import("../scene/mesh/sphere.zig");
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const WorldRenderer = world_renderer.WorldRenderer;
const width: u32 = 640;
const height: u32 = 360;

/// White where a pixel has less than half of its light from texels that show its own surface.
const asking_shader =
    \\fn surface(in: Surface) -> vec4<f32> {
    \\    let light = ambient_light(in);
    \\    return vec4<f32>(select(vec3<f32>(0.0), vec3<f32>(1.0), probe_fits < 0.5) + min(light, vec3<f32>(0.0)), 1.0);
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

/// How far a picture's pixels are from the traced one's, from 0 to 255: the mean, what 95 of a
/// hundred are below, the farthest, and how many are so far off that they are dots in the picture.
const Off = struct { count: usize, mean: f64, most: f64, farthest: f64, dots: usize };

fn offBy(picture: []const u8, traced: []const u8, asks: []const u8, asked: bool) !Off {
    var all: std.ArrayList(f64) = .empty;
    defer all.deinit(allocator);
    var sum: f64 = 0;
    for (0..width * height) |pixel| {
        // White, which neither the sky nor the red wall is.
        if ((@min(asks[pixel * 4], asks[pixel * 4 + 1]) > 230) != asked) continue;
        var off: f64 = 0;
        for (0..3) |lane| off = @max(off, @abs(@as(f64, @floatFromInt(picture[pixel * 4 + lane])) - @as(f64, @floatFromInt(traced[pixel * 4 + lane]))));
        sum += off;
        try all.append(allocator, off);
    }
    if (all.items.len == 0) return error.NothingToCompare;
    std.mem.sort(f64, all.items, {}, std.sort.asc(f64));
    var dots: usize = 0;
    for (all.items) |off| dots += @intFromBool(off > 40);
    return .{ .farthest = all.items[all.items.len - 1], .dots = dots, .count = all.items.len, .mean = sum / @as(f64, @floatFromInt(all.items.len)), .most = all.items[all.items.len * 95 / 100] };
}

test "light_picture: what is too thin for a texel of its own is lit as a traced picture has it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/asks.wgsl", .data = asking_shader });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try folder.dir.realPath(testing.io, &buffer)];
    const device = try headless.sharedDevice();
    const white = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 };
    var asking = white;
    asking.setShader("assets/asks.wgsl");
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.6, 6), math.vec3(0, 0.4, 0));
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        // The same yard twice: as its shader tells which pixels have no texel, and as it looks.
        var pictures: [3][]const u8 = undefined;
        var made: usize = 0;
        defer for (pictures[0..made]) |picture| allocator.free(picture);
        for ([_]components.MaterialComponent{ asking, white }) |material| {
            var world = World.init(allocator);
            defer world.deinit();
            try yard(&world, material);
            // Red light from one side and blue from above, so what faces another way has other light.
            try stand(&world, "cube", .{ -5, 1.5, 1 }, .{ 0.2, 3, 8 }, 0, .{ .base_color = .{ 0.9, 0.1, 0.05, 1 }, .roughness = 1 });
            const sun = try world.createEntity();
            try world.setComponent(sun, Transform, .{ .position = math.vec3(0, 5, 0), .rotation = math.quatFromAxisAngle(math.vec3(0.5, -0.8, 0), math.toRadians(60)) });
            try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3 });
            const sky = try world.createEntity();
            try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.3, 0.45, 0.9, 1 }, .bounced_light = quality });
            pictures[made] = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
            made += 1;
            if (made < 2) continue;
            renderer.path_traced = .{ .samples = 256, .jitter = false };
            defer renderer.path_traced = null;
            pictures[made] = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
            made += 1;
        }
        const thin = try offBy(pictures[1], pictures[2], pictures[0], true);
        const rest = try offBy(pictures[1], pictures[2], pictures[0], false);
        var name: [32]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "thin things, {s}", .{@tagName(quality)}), width, height, &pictures);
        lab.say("thin things, {s}: {d} pixels {d:.1} of 255 off, 95 of 100 below {d:.1}, {d:.0} at most, {d} dots; the others {d:.1} and {d:.1}, {d} dots\n", .{ @tagName(quality), thin.count, thin.mean, thin.most, thin.farthest, thin.dots, rest.mean, rest.most, rest.dots });
        try testing.expect(thin.mean < 9);
        // No black dot at the rim of a ball.
        try testing.expect(thin.farthest < 60);
    }
}

test "light_picture: on a whole screen a coarse picture of the light shows what a fine one does" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const screen = [2]u32{ 1920, 1080 };
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try yard(&world, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 });
    try stand(&world, "cube", .{ -5, 1.5, 1 }, .{ 0.2, 3, 8 }, 0, .{ .base_color = .{ 0.9, 0.1, 0.05, 1 }, .roughness = 1 });
    const sun = try world.createEntity();
    try world.setComponent(sun, Transform, .{ .position = math.vec3(0, 5, 0), .rotation = math.quatFromAxisAngle(math.vec3(0.5, -0.8, 0), math.toRadians(60)) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 3 });
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.3, 0.45, 0.9, 1 }, .bounced_light = .medium });
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.6, 6), math.vec3(0, 0.4, 0));
    var pictures: [2][]const u8 = undefined;
    var made: usize = 0;
    defer for (pictures[0..made]) |picture| allocator.free(picture);
    for ([_]u32{ 4, 2 }) |coarse| {
        if (made > 0) renderer.bounced.used.?.probes.shape.coarse = coarse;
        pictures[made] = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), screen[0], screen[1], 0, null);
        made += 1;
    }
    try testing.expectEqual(2, renderer.bounced.used.?.probes.shape.coarse);
    try lab.showPictures("a coarse light", screen[0], screen[1], &pictures);
    var sum: f64 = 0;
    var dots: usize = 0;
    var most: i32 = 0;
    for (0..@as(usize, screen[0]) * screen[1]) |pixel| {
        var off: i32 = 0;
        for (0..3) |lane| off = @max(off, @as(i32, @intCast(@abs(@as(i32, pictures[0][pixel * 4 + lane]) - pictures[1][pixel * 4 + lane]))));
        sum += @floatFromInt(off);
        dots += @intFromBool(off > 20);
        most = @max(most, off);
    }
    const mean = sum / @as(f64, @floatFromInt(@as(usize, screen[0]) * screen[1]));
    lab.say("a coarse light: {d:.3} of 255 off, {d} pixels by more than 20, {d} at most\n", .{ mean, dots, most });
    try testing.expect(mean < 0.5);
    // What is thinner than its texels, and the foot of what stands on the ground.
    try testing.expect(dots < 2500);
    // No black dash where something is seen through a gap of two pixels.
    try testing.expect(most < 110);
}

/// A ball a metre wide of so few faces that they show, with the normals of a round one.
fn roughBall() ![]u8 {
    var ball = try sphere_mesh.sphere(allocator, 0.5, 10, 6);
    defer ball.deinit();
    var positions: std.ArrayList(f32) = .empty;
    defer positions.deinit(allocator);
    var normals: std.ArrayList(f32) = .empty;
    defer normals.deinit(allocator);
    for (ball.indices) |index| {
        const vertex = ball.vertices[index];
        try positions.appendSlice(allocator, &.{ vertex.px, vertex.py, vertex.pz });
        try normals.appendSlice(allocator, &.{ vertex.nx, vertex.ny, vertex.nz });
    }
    var builder = anim_fixtures.Builder{ .allocator = allocator };
    defer builder.deinit();
    const position = try builder.floats(positions.items, "VEC3", ball.indices.len);
    const normal = try builder.floats(normals.items, "VEC3", ball.indices.len);
    const json = try std.fmt.allocPrint(allocator,
        \\{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{d}}}],"bufferViews":[{s}],"accessors":[{s}],
        \\"meshes":[{{"primitives":[{{"attributes":{{"POSITION":{d},"NORMAL":{d}}}}}]}}],
        \\"nodes":[{{"mesh":0}}],"scenes":[{{"nodes":[0]}}],"scene":0}}
    , .{ builder.bin.items.len, builder.views.items, builder.accessors.items, position, normal });
    defer allocator.free(json);
    return gltf.encodeGlb(allocator, json, builder.bin.items);
}

/// How bright a row is in the middle of a picture, from 0 to 255.
fn rowMean(picture: []const u8, row: usize) f64 {
    var sum: f64 = 0;
    for (width / 2 - 15..width / 2 + 15) |column| sum += @floatFromInt(picture[(row * width + column) * 4 + 1]);
    return sum / 30;
}

test "light_picture: a ball of few faces shows none of them" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    const model = try roughBall();
    defer allocator.free(model);
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/rough.glb", .data = model });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try folder.dir.realPath(testing.io, &buffer)];
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    const white = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 };
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0.9, 2.2), math.vec3(0, 0.8, 0));
    var pictures: [2][]const u8 = undefined;
    var made: usize = 0;
    defer for (pictures[0..made]) |picture| allocator.free(picture);
    for ([_][]const u8{ "sphere", "assets/rough.glb" }) |mesh| {
        // Bright above and dark below, and no light but what has bounced and the sky's.
        var world = World.init(allocator);
        defer world.deinit();
        try stand(&world, "cube", .{ 0, -0.5, 0 }, .{ 30, 1, 30 }, 0, .{ .base_color = .{ 0.05, 0.05, 0.05, 1 }, .roughness = 1 });
        try stand(&world, mesh, .{ 0, 0.8, 0 }, .{ 1, 1, 1 }, 0, white);
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.5, 0.5, 0.5, 1 }, .bounced_light = .medium });
        pictures[made] = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        made += 1;
    }
    try lab.showPictures("a ball of few faces", width, height, &pictures);
    // The middle of the ball, without its rim, where the few faces are flatter than round.
    var all: std.ArrayList(f64) = .empty;
    defer all.deinit(allocator);
    var sum: f64 = 0;
    for (height / 2 - 70..height / 2 + 70) |row| for (width / 2 - 70..width / 2 + 70) |column| {
        const across = @as(f64, @floatFromInt(column)) - width / 2;
        const down = @as(f64, @floatFromInt(row)) - height / 2;
        if (across * across + down * down > 70 * 70) continue;
        const at = (row * width + column) * 4 + 1;
        const off = @abs(@as(f64, @floatFromInt(pictures[0][at])) - @as(f64, @floatFromInt(pictures[1][at])));
        sum += off;
        try all.append(allocator, off);
    };
    std.mem.sort(f64, all.items, {}, std.sort.asc(f64));
    const mean = sum / @as(f64, @floatFromInt(all.items.len));
    const most = all.items[all.items.len * 95 / 100];
    // And how much lighter or darker the middle of each gets from one row to the next, all of a sudden.
    var steps: [2]f64 = @splat(0);
    for (&steps, pictures) |*step, picture| {
        for (height / 2 - 60..height / 2 + 60) |row| {
            const before = rowMean(picture, row - 1) - rowMean(picture, row - 2);
            const after = rowMean(picture, row + 2) - rowMean(picture, row + 1);
            const here = rowMean(picture, row + 1) - rowMean(picture, row - 1);
            step.* = @max(step.*, @abs(here - before - after));
        }
    }
    lab.say("a ball of few faces: {d:.2} of 255 off, 95 of 100 below {d:.0}; steps of the round one {d:.2}, of the other {d:.2}\n", .{ mean, most, steps[0], steps[1] });
    try testing.expect(most < 9);
    try testing.expect(steps[0] < 1.5);
    try testing.expect(steps[1] < 3);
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
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 3, 0.01), math.vec3(0, 0, 0));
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
        for (0..height) |row| for (width / 2 - 80..width / 2 - 10) |column| {
            const more = @as(i32, picture[(row * width + column) * 4 + 1]) - pictures[0][(row * width + column) * 4 + 1];
            if (more > most) where = column;
            most = @max(most, more);
        };
        lab.say("around a wall, {s}: {d} of 255 at most, at {d}\n", .{ name, most, where });
        worst = @max(worst, most);
    }
    try testing.expect(worst < 6);
}

/// How bright the middle of a board on the picture is, from 0 to 255: the mean of so many pixels
/// around `at`, less what `without` shows there.
fn shownAt(picture: []const u8, without: []const u8, at: [2]usize) f64 {
    var sum: f64 = 0;
    for (at[1] - 6..at[1] + 6) |row| for (at[0] - 6..at[0] + 6) |column| for (0..3) |lane| {
        const place = (row * width + column) * 4 + lane;
        sum += @as(f64, @floatFromInt(picture[place])) - @as(f64, @floatFromInt(without[place]));
    };
    return sum / (12 * 12 * 3);
}

test "light_picture: what blends has the light that solid things have there" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    for ([_]components.ProjectionMode{ .perspective, .orthographic }) |mode| try holdBoards(mode);
}

/// Boards in a room, solid and blending, by a camera of that `mode`.
fn holdBoards(mode: components.ProjectionMode) !void {
    const device = try headless.sharedDevice();
    var camera = world_renderer.EntityCamera.lookingAt(math.vec3(-0.4, 1.7, 2.6), math.vec3(-0.4, 0.9, 0));
    camera.mode = mode;
    camera.ortho_size = 1.6;
    // A white room with one red wall and a lamp behind a screen: all that reaches the boards has
    // bounced. They face the camera, up, and to both sides.
    const white = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 };
    const red = components.MaterialComponent{ .base_color = .{ 0.8, 0.1, 0.1, 1 }, .roughness = 1 };
    const boards = [_][3]f32{ .{ 0.6, 0.6, 0.02 }, .{ 0.6, 0.02, 0.6 }, .{ 0.5, 0.6, 0.02 }, .{ 0.5, 0.6, 0.02 } };
    var pictures: [4][]const u8 = undefined;
    var made: usize = 0;
    defer for (pictures[0..made]) |picture| allocator.free(picture);
    for ([_]bool{ false, true }) |blends| for ([_]components.EnvironmentBouncedLight{ .off, .medium }) |quality| {
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        var world = World.init(allocator);
        defer world.deinit();
        try stand(&world, "cube", .{ 0, -0.1, 0 }, .{ 6.4, 0.2, 6.4 }, 0, white);
        try stand(&world, "cube", .{ 0, 3.1, 0 }, .{ 6.4, 0.2, 6.4 }, 0, white);
        try stand(&world, "cube", .{ 0, 1.5, -3.1 }, .{ 6.4, 3, 0.2 }, 0, white);
        try stand(&world, "cube", .{ 0, 1.5, 3.1 }, .{ 6.4, 3, 0.2 }, 0, white);
        try stand(&world, "cube", .{ -3.1, 1.5, 0 }, .{ 0.2, 3, 6.4 }, 0, red);
        try stand(&world, "cube", .{ 3.1, 1.5, 0 }, .{ 0.2, 3, 6.4 }, 0, white);
        try stand(&world, "cube", .{ 1.4, 1, 0 }, .{ 0.1, 2, 3 }, 0, white);
        var board = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 };
        if (blends) board.alpha = 0.99;
        for (boards, [_]f32{ 0, 0, 1.0, -1.0 }, 0..) |scale, turned, number| {
            try stand(&world, "cube", .{ @as(f32, @floatFromInt(number)) * 0.8 - 1.6, 0.9, 0 }, scale, turned, board);
        }
        const lamp = try world.createEntity();
        try world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(2.3, 1.2, 0)));
        try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 2.5, .range = 12, .cast_shadows = true });
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0, 0, 0, 1 }, .bounced_light = quality });
        pictures[made] = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        made += 1;
    };
    try lab.showPictures(if (mode == .perspective) "what blends" else "what blends, all rays one way", width, height, &pictures);
    const seen = camera.camera().viewProjection(@as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height)));
    for (0..boards.len) |number| {
        const clip = math.mul(math.Vec{ @as(f32, @floatFromInt(number)) * 0.8 - 1.6, 0.91, 0, 1 }, seen);
        const at = [2]usize{ @intFromFloat((clip[0] / clip[3] * 0.5 + 0.5) * width), @intFromFloat((0.5 - clip[1] / clip[3] * 0.5) * height) };
        const solid = shownAt(pictures[1], pictures[0], at);
        const blended = shownAt(pictures[3], pictures[2], at);
        lab.say("a board that blends, {s}, {d} at {d} {d}: {d:.1} of 255 more, a solid one {d:.1}\n", .{ @tagName(mode), number, at[0], at[1], blended, solid });
        try testing.expect(solid > 40 and solid < 200);
        try testing.expect(@abs(blended - solid) < 16);
    }
}

test "light_picture: no light of the room behind shows on a pane before its wall" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const white = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 };
    // Two rooms behind one another, a lamp in the far one, and a pane in the near one, closer to
    // the wall between them than a cell is deep.
    for ([_]f32{ 0.05, 0.4, 1.2 }) |before| for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        var world = World.init(allocator);
        defer world.deinit();
        try stand(&world, "cube", .{ 0, -0.1, 0 }, .{ 6.4, 0.2, 12.4 }, 0, white);
        try stand(&world, "cube", .{ 0, 3.1, 0 }, .{ 6.4, 0.2, 12.4 }, 0, white);
        for ([_]f32{ -6.1, 6.1 }) |end| try stand(&world, "cube", .{ 0, 1.5, end }, .{ 6.4, 3, 0.2 }, 0, white);
        for ([_]f32{ -3.1, 3.1 }) |side| try stand(&world, "cube", .{ side, 1.5, 0 }, .{ 0.2, 3, 12.4 }, 0, white);
        try stand(&world, "cube", .{ 0, 1.5, 0 }, .{ 6.4, 3, 0.1 }, 0, white);
        var pane = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 };
        pane.alpha = 0.99;
        try stand(&world, "cube", .{ 0, 1.5, 0.05 + before }, .{ 2, 2, 0.01 }, 0, pane);
        const lamp = try world.createEntity();
        try world.setComponent(lamp, Transform, Transform.ident.translate(math.vec3(0, 1.5, -2)));
        try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 8, .range = 12, .cast_shadows = true });
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0, 0, 0, 1 }, .bounced_light = quality });
        const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.3, 1.6, 4.5), math.vec3(0, 1.5, 0));
        const picture = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        defer allocator.free(picture);
        // The lamp's own light ends in a thin bright line where walls meet, with and without.
        world.getComponentMut(sky, components.Environment).?.bounced_light = .off;
        const without = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        defer allocator.free(without);
        var most: i32 = 0;
        for (0..width * height) |pixel| most = @max(most, @as(i32, picture[pixel * 4 + 1]) - without[pixel * 4 + 1]);
        var name: [48]u8 = undefined;
        const titled = try std.fmt.bufPrint(&name, "a pane {d:.2} before a wall, {s}", .{ before, @tagName(quality) });
        const middle = picture[(height / 2 * width + width / 2) * 4 + 1];
        const beside = picture[(height / 2 * width + 20) * 4 + 1];
        lab.say("{s}: {d} of 255 more at most, {d} in its middle, {d} beside it\n", .{ titled, most, middle, beside });
        try lab.showPictures(titled, width, height, &.{ without, picture });
        try testing.expect(most < 24);
    };
}
