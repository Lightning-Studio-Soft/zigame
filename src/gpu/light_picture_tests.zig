//! The picture of the light that has bounced (docs/RENDERING.md → "Bounced light",
//! `light_picture.zig`): which pixels have their light from it, and that no light gets around a
//! wall in it. How right that light is, against a path traced picture, is in
//! `bounced_light_tests.zig`.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const headless = @import("headless.zig");
const light_picture = @import("light_picture.zig");
const light_probes = @import("light_probes.zig");
const live_tests = @import("light_follow_tests.zig");
const pipeline_share = @import("pipeline_share.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const support = @import("trace_test_support.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const gltf = @import("../assets/gltf.zig");
const png = @import("../image/png.zig");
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
/// hundred are below, the farthest, how much darker one is at most, and how many are so far off
/// that they are dots in the picture.
const Off = struct { count: usize, mean: f64, most: f64, farthest: f64, darker: f64, dots: usize };

fn offBy(picture: []const u8, traced: []const u8, asks: []const u8, asked: bool) !Off {
    var all: std.ArrayList(f64) = .empty;
    defer all.deinit(allocator);
    var sum: f64 = 0;
    var darker: f64 = 0;
    for (0..width * height) |pixel| {
        // White, which neither the sky nor the red wall is.
        if ((@min(asks[pixel * 4], asks[pixel * 4 + 1]) > 230) != asked) continue;
        var off: f64 = 0;
        for (0..3) |lane| {
            const less = @as(f64, @floatFromInt(traced[pixel * 4 + lane])) - @as(f64, @floatFromInt(picture[pixel * 4 + lane]));
            off = @max(off, @abs(less));
            darker = @max(darker, less);
        }
        sum += off;
        try all.append(allocator, off);
    }
    if (all.items.len == 0) return error.NothingToCompare;
    std.mem.sort(f64, all.items, {}, std.sort.asc(f64));
    var dots: usize = 0;
    for (all.items) |off| dots += @intFromBool(off > 40);
    return .{ .farthest = all.items[all.items.len - 1], .darker = darker, .dots = dots, .count = all.items.len, .mean = sum / @as(f64, @floatFromInt(all.items.len)), .most = all.items[all.items.len * 95 / 100] };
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
        lab.say("thin things, {s}: {d} pixels {d:.1} of 255 off, 95 of 100 below {d:.1}, {d:.0} at most, {d:.0} darker, {d} dots; the others {d:.1} and {d:.1}, {d:.0} darker, {d} dots\n", .{ @tagName(quality), thin.count, thin.mean, thin.most, thin.farthest, thin.darker, thin.dots, rest.mean, rest.most, rest.darker, rest.dots });
        try testing.expect(thin.mean < 9);
        // No black dot at the rim of a ball.
        try testing.expect(thin.darker < 30);
    }
}

test "light_picture: a texel of the light is a few pixels wide, as the picture's size allows" {
    const sizes = [_][2]u32{ .{ 640, 360 }, .{ 1280, 720 }, .{ 1920, 1080 }, .{ 2560, 1440 }, .{ 3840, 2160 } };
    for ([_]light_probes.Quality{ .low, .medium, .high }, [_][sizes.len]u32{ .{ 2, 2, 3, 4, 4 }, .{ 2, 2, 2, 3, 4 }, .{ 2, 2, 2, 2, 2 } }) |quality, steps| {
        const shape = quality.shape();
        for (sizes, steps) |size, step| {
            const room = light_picture.Room.of(100, size[0], size[1], shape.coarse, shape.coarsest, light_probes.largest_side);
            try testing.expectEqual(step, room.step);
        }
        // One larger than there is room for has larger texels, and all of it fits.
        const room = light_picture.Room.of(100, light_probes.largest_side, light_probes.largest_side, shape.coarse, shape.coarsest, light_probes.largest_side);
        try testing.expect(room.sides()[0] <= light_probes.largest_side and 100 + room.sides()[1] <= light_probes.largest_side);
        // What toon surfaces ask is of twice as many pixels, and of more in a picture that has little room for it below its light: that is as fine as it was.
        for ([_][2]u32{ .{ 1920, 1080 }, .{ 3840, 2160 }, .{ 3840, 2400 }, .{ 4096, 2304 } }, [_]u32{ 4, 6, 12, 9 }) |size, toon| {
            if (quality != .high) break;
            const large = light_picture.Room.of(shape.texels()[1], size[0], size[1], shape.coarse, shape.coarsest, light_probes.largest_side);
            try testing.expectEqual([2]u32{ 2, toon }, .{ large.step, large.toon });
        }
    }
}

test "light_picture: of the largest pictures too every list fits into a binding and every pass into its groups" {
    // What WebGPU promises of every device.
    const most_bytes = 128 << 20;
    const most_groups = 65_535;
    const largest = light_probes.largest_side;
    // The passes over a list take 64 texels a group.
    try testing.expect(std.mem.indexOf(u8, @embedFile("../shaders/light_picture.wgsl"), "const PROBE_FEW_GROUP: u32 = 64u;") != null);
    const sides = [_]u32{ 1, 2, 7, 64, 600, 1024, 1080, 1440, 1600, 2047, 2048, 2160, 2400, 2880, 3840, 4096, 4320, 5120, 7680, largest - 1, largest };
    for (std.enums.values(light_probes.Quality)) |quality| {
        const shape = quality.shape();
        for (sides) |across| for (sides) |down| {
            errdefer std.debug.print("{t}, {d}x{d}\n", .{ quality, across, down });
            const top = shape.texels()[1];
            const room = light_picture.Room.of(top, across, down, shape.coarse, shape.coarsest, largest);
            try testing.expect(room.sides()[0] <= largest and top + room.sides()[1] <= largest);
            // And below it what toon surfaces ask, but for a picture so high that nothing is left.
            try testing.expect(room.toon > 0 or down >= 7680);
            try testing.expect(room.sidesWithToon()[0] <= largest and top + room.sidesWithToon()[1] <= largest);
            const texels = room.texels();
            const all = @as(u64, texels[0]) * texels[1];
            for ([_]u64{ light_picture.fewBytes(room), light_picture.farBytes(room, shape.asks.every_other), light_picture.farBytes(room, false) }) |bytes| try testing.expect(bytes <= most_bytes);
            // What is far away starts them in one row, and the few in as many as it takes.
            try testing.expect(std.math.divCeil(u64, all, 64) catch unreachable <= most_groups);
            // And what draws over the whole picture or its texels, eight by eight a group.
            try testing.expect(@max(across, down, texels[0], texels[1]) / 8 < most_groups);
        };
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
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.3, 0.45, 0.9, 1 }, .bounced_light = .low });
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.6, 6), math.vec3(0, 0.4, 0));
    var pictures: [2][]const u8 = undefined;
    var made: usize = 0;
    defer for (pictures[0..made]) |picture| allocator.free(picture);
    // The probes are there from the first picture on.
    allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 32, 18, 0, null));
    for ([_]u32{ 2, 4 }) |coarse| {
        renderer.bounced.used.?.probes.shape.coarse = coarse;
        pictures[made] = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), screen[0], screen[1], 0, null);
        made += 1;
    }
    try testing.expectEqual(4, renderer.bounced.used.?.probes.shape.coarse);
    try lab.showPictures("a coarse light", screen[0], screen[1], &pictures);
    if (lab.wants("feet")) {
        renderer.path_traced = .{ .samples = 256, .jitter = false };
        const traced = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), screen[0], screen[1], 0, null);
        defer allocator.free(traced);
        try lab.showPictures("a coarse light, traced", screen[0], screen[1], &.{traced});
    }
    var sum: f64 = 0;
    var dots: usize = 0;
    var darker: i32 = 0;
    var lighter: usize = 0;
    for (0..@as(usize, screen[0]) * screen[1]) |pixel| {
        var off: i32 = 0;
        for (0..3) |lane| {
            const less = @as(i32, pictures[0][pixel * 4 + lane]) - pictures[1][pixel * 4 + lane];
            off = @max(off, @as(i32, @intCast(@abs(less))));
            darker = @max(darker, less);
        }
        sum += @floatFromInt(off);
        dots += @intFromBool(off > 20);
        lighter += @intFromBool(off > 90);
    }
    const mean = sum / @as(f64, @floatFromInt(@as(usize, screen[0]) * screen[1]));
    lab.say("a coarse light: {d:.3} of 255 off, {d} pixels by more than 20, {d} darker at most, {d} by more than 90\n", .{ mean, dots, darker, lighter });
    try testing.expect(mean < 0.5);
    // What is thinner than its texels, and the foot of what stands on the ground.
    try testing.expect(dots < 2500);
    // No black dash where something is seen through a gap of two pixels.
    try testing.expect(darker < 90);
    // And where a ball touches the ground, which is black for a few pixels in the fine one.
    try testing.expect(lighter < 10);
}

/// How far the light along a ledge goes up and down where a traced picture's doesn't, of 255: what
/// 95 of a hundred places are below, and the farthest; and how much lighter it is on the line itself.
/// The ledge goes from `from` to `to`, and is a pixel or a few high. Looked at along lines so many
/// pixels below it as `rows` says: each pixel is held against the middle of the ones beside it.
fn unevenAlong(picture: []const u8, traced: []const u8, sides: [2]u32, camera: *const world_renderer.EntityCamera, from: [3]f32, to: [3]f32, rows: []const f32) ![3]f64 {
    const beside = 16;
    const across: f32 = @floatFromInt(sides[0]);
    const down: f32 = @floatFromInt(sides[1]);
    const seen = math.mul(camera.viewMatrix(), camera.projectionMatrix(across / down));
    var ends: [2][2]f32 = undefined;
    for (&ends, [_][3]f32{ from, to }) |*end, place| {
        const clip = math.mul(math.vec4(place[0], place[1], place[2], 1), seen);
        end.* = .{ (clip[0] / clip[3] * 0.5 + 0.5) * across, (0.5 - clip[1] / clip[3] * 0.5) * down };
    }
    const first: usize = @intFromFloat(@max(ends[0][0], 0));
    const last: usize = @intFromFloat(@min(ends[1][0], across - 1));
    const more = try allocator.alloc(f64, last - first);
    defer allocator.free(more);
    var lighter: f64 = 0;
    var all: std.ArrayList(f64) = .empty;
    defer all.deinit(allocator);
    for (rows) |lower| {
        for (more, first..) |*own, column| {
            const part = (@as(f32, @floatFromInt(column)) + 0.5 - ends[0][0]) / (ends[1][0] - ends[0][0]);
            const row: usize = @intFromFloat(ends[0][1] + (ends[1][1] - ends[0][1]) * part + lower);
            const at = (row * sides[0] + column) * 4 + 1;
            own.* = @as(f64, @floatFromInt(picture[at])) - @as(f64, @floatFromInt(traced[at]));
            if (lower == 0) lighter += own.*;
        }
        for (beside..more.len - beside) |place| {
            var middle: f64 = 0;
            for (more[place - beside .. place + beside + 1]) |own| middle += own / (2 * beside + 1);
            try all.append(allocator, @abs(more[place] - middle));
        }
    }
    std.mem.sort(f64, all.items, {}, std.sort.asc(f64));
    return .{ all.items[all.items.len * 95 / 100], all.items[all.items.len - 1], lighter / @as(f64, @floatFromInt(more.len)) };
}

/// A thing to look along: where it begins and ends, and on which rows of pixels beside that line.
const Along = struct { name: []const u8, from: [3]f32, to: [3]f32, rows: []const f32 };

test "light_picture: a ledge a pixel or three high, a rail, a mat's rim and a gap have the same light all along them" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const screen = [2]u32{ 1920, 1080 };
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const white = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 };
    // A wall with a board along its foot, and a thin shelf: their tops see the sky, and the wall
    // half of it and dark ground.
    try stand(&world, "cube", .{ 0, -0.5, 0 }, .{ 30, 1, 30 }, 0, .{ .base_color = .{ 0.05, 0.05, 0.05, 1 }, .roughness = 1 });
    try stand(&world, "cube", .{ 0, 1.5, -0.15 }, .{ 9, 3, 0.3 }, 0, white);
    try stand(&world, "cube", .{ 0, 0.06, 0.01 }, .{ 9, 0.12, 0.02 }, 0, white);
    try stand(&world, "cube", .{ 0, 0.7, 0.03 }, .{ 9, 0.02, 0.06 }, 0, white);
    // And a round rail, whose front faces straight away from the wall, and a blind's folds, each about
    // two texels high, every other one a little farther out.
    for (0..7) |number| {
        const fold: f32 = @floatFromInt(number);
        try stand(&world, "cylinder", if (number == 0) .{ 0, 1.1, 0.15 } else .{ 0, 1.96 + 0.04 * fold, if (number % 2 == 0) 0.122 else 0.1 }, if (number == 0) .{ 0.12, 9, 0.12 } else .{ 0.045, 9, 0.045 }, 0, white);
        const round = world.entitiesWith(components.MeshRenderer);
        world.getComponentMut(round[round.len - 1], Transform).?.rotation = math.quatFromAxisAngle(math.vec3(0, 0, 1), math.toRadians(90));
    }
    // Red light from one side.
    try stand(&world, "cube", .{ -4, 1.5, 2 }, .{ 0.2, 3, 4 }, 0, .{ .base_color = .{ 0.9, 0.1, 0.05, 1 }, .roughness = 1 });
    // A mat of two centimetres that lies askew, and two drawers with a gap of four millimetres, which
    // is as deep.
    try stand(&world, "cube", .{ -0.6, 0.01, 1.6 }, .{ 2, 0.02, 1.2 }, 0.35, white);
    try stand(&world, "cube", .{ 1.6, 0.149, 0.5 }, .{ 1.4, 0.298, 0.8 }, 0, white);
    try stand(&world, "cube", .{ 1.6, 0.451, 0.5 }, .{ 1.4, 0.298, 0.8 }, 0, white);
    try stand(&world, "cube", .{ 1.6, 0.3, 0.5 }, .{ 1.38, 0.1, 0.792 }, 0, white);
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.6, 0.6, 0.6, 1 } });
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.8, 1.5, 4.5), math.vec3(-0.2, 0.7, 0));
    renderer.path_traced = .{ .samples = 256, .jitter = false };
    const traced = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), screen[0], screen[1], 0, null);
    defer allocator.free(traced);
    renderer.path_traced = null;
    var worst = [2]f64{ 0, 0 };
    // And with texels as large as those of a picture twice as wide.
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high, .low }, [_][]const u8{ "low", "medium", "high", "coarse" }) |quality, level| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        if (std.mem.eql(u8, level, "coarse")) {
            const small = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 32, 18, 0, null);
            allocator.free(small);
            renderer.bounced.used.?.probes.shape.coarse = 4;
        }
        const picture = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), screen[0], screen[1], 0, null);
        defer allocator.free(picture);
        var name: [32]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "ledges, {s}", .{level}), screen[0], screen[1], &.{ picture, traced });
        const beside = [_]f32{ -4, 0, 4 };
        for ([_]Along{
            .{ .name = "a skirting board", .from = .{ -2.2, 0.12, 0.01 }, .to = .{ 0.7, 0.12, 0.01 }, .rows = &beside },
            .{ .name = "a shelf", .from = .{ -2.2, 0.71, 0.03 }, .to = .{ 2.2, 0.71, 0.03 }, .rows = &beside },
            .{ .name = "a rail", .from = .{ -2.2, 1.1, 0.21 }, .to = .{ 2.2, 1.1, 0.21 }, .rows = &beside },
            .{ .name = "a rail's lower rim", .from = .{ -2.2, 1.0402, 0.1555 }, .to = .{ 2.2, 1.0402, 0.1555 }, .rows = &.{ -3, -2 } },
            // Not where two folds touch: the traced picture has dashes there.
            .{ .name = "a blind's fold", .from = .{ -2.2, 2.12, 0.1445 }, .to = .{ 2.2, 2.12, 0.1445 }, .rows = &.{ -2, 0, 2 } },
            .{ .name = "a fold behind", .from = .{ -2.2, 2.08, 0.1225 }, .to = .{ 2.2, 2.08, 0.1225 }, .rows = &.{ -1, 1 } },
            // On the mat, before its front rim.
            .{ .name = "a mat's rim", .from = matAt(.{ -0.95, 0.02, 0.57 }), .to = matAt(.{ 0.95, 0.02, 0.57 }), .rows = &.{ -2, 0 } },
            .{ .name = "a gap", .from = .{ 0.95, 0.3, 0.9 }, .to = .{ 2.25, 0.3, 0.9 }, .rows = &.{ -3, -2, 2, 3 } },
        }) |along| {
            const most, const farthest, const lighter = try unevenAlong(picture, traced, screen, &camera, along.from, along.to, along.rows);
            lab.say("along {s}, {s}: 95 of 100 places below {d:.1}, {d:.1} at most, {d:.1} lighter\n", .{ along.name, level, most, farthest, lighter });
            worst = .{ @max(worst[0], most), @max(worst[1], farthest) };
        }
    }
    // Dashes are ten and twenty, and the grain of the traced picture at the rail's rim is six.
    try testing.expect(worst[0] < 9.5);
    try testing.expect(worst[1] < 17);
}

/// Of 100 columns of pixels along a line in the world, how many show it no darker than what is six to nine
/// rows above and below it, and how much darker the whole column is on average.
fn gapAlong(picture: []const u8, sides: [2]u32, camera: *const world_renderer.EntityCamera, from: [3]f32, to: [3]f32) [2]f64 {
    const across: f32 = @floatFromInt(sides[0]);
    const down: f32 = @floatFromInt(sides[1]);
    const seen = math.mul(camera.viewMatrix(), camera.projectionMatrix(across / down));
    var ends: [2][2]f32 = undefined;
    for (&ends, [_][3]f32{ from, to }) |*end, place| {
        const clip = math.mul(math.vec4(place[0], place[1], place[2], 1), seen);
        end.* = .{ (clip[0] / clip[3] * 0.5 + 0.5) * across, (0.5 - clip[1] / clip[3] * 0.5) * down };
    }
    const first: usize = @intFromFloat(ends[0][0]);
    const last: usize = @intFromFloat(ends[1][0]);
    var none: f64 = 0;
    var darker: f64 = 0;
    for (first..last) |column| {
        const part = (@as(f32, @floatFromInt(column)) + 0.5 - ends[0][0]) / (ends[1][0] - ends[0][0]);
        const middle: usize = @intFromFloat(ends[0][1] + (ends[1][1] - ends[0][1]) * part);
        var beside: f64 = 0;
        var inside: f64 = 0;
        for (middle - 9..middle + 10) |row| {
            const light: f64 = @floatFromInt(picture[(row * sides[0] + column) * 4 + 1]);
            if (@abs(@as(f64, @floatFromInt(row)) - @as(f64, @floatFromInt(middle))) < 6) inside += light / 11 else beside += light / 8;
        }
        const own = 11 * (beside - inside);
        darker += own;
        if (own < 8) none += 1;
    }
    const all: f64 = @floatFromInt(last - first);
    return .{ 100 * none / all, darker / all };
}

test "light_picture: a gap a pixel wide between two boards is a dark line without breaks" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const screen = [2]u32{ 1280, 720 };
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const white = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 };
    try stand(&world, "cube", .{ 0, -0.5, 0 }, .{ 30, 1, 30 }, 0, .{ .base_color = .{ 0.05, 0.05, 0.05, 1 }, .roughness = 1 });
    try stand(&world, "cube", .{ 0, 1.5, -0.15 }, .{ 9, 3, 0.3 }, 0, white);
    // Boards of six centimetres on it, rolled by two degrees, so that a gap goes from one row of pixels to the
    // next. The gaps are 6, 8 and 10 millimetres wide, and a pixel is five.
    const roll = math.toRadians(2);
    const gaps = [_]f32{ 0.006, 0.008, 0.010 };
    var middles: [gaps.len]f32 = undefined;
    var up: f32 = -0.3;
    for (0..gaps.len + 1) |number| {
        try stand(&world, "cube", .{ -@sin(roll) * up, 1 + @cos(roll) * up, 0.03 }, .{ 2.6, 0.2, 0.06 }, 0, white);
        const boards = world.entitiesWith(components.MeshRenderer);
        world.getComponentMut(boards[boards.len - 1], Transform).?.rotation = math.quatFromAxisAngle(math.vec3(0, 0, 1), roll);
        if (number == gaps.len) break;
        middles[number] = up + 0.1 + gaps[number] / 2;
        up += 0.2 + gaps[number];
    }
    const sky = try world.createEntity();
    // Under the sky alone: a scene without any light has a sun.
    const dark = try world.createEntity();
    try world.setComponent(dark, Transform, .{});
    try world.setComponent(dark, components.LightComponent, .{ .kind = .directional, .intensity = 0 });
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1, 3.3), math.vec3(0, 1, 0));
    var worst = [2]f64{ 0, 1000 };
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.6, 0.6, 0.6, 1 }, .bounced_light = quality });
        const picture = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), screen[0], screen[1], 0, null);
        defer allocator.free(picture);
        var name: [32]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "gaps, {s}", .{@tagName(quality)}), screen[0], screen[1], &.{picture});
        for (gaps, middles) |gap, middle| {
            const along = [2]f32{ @cos(roll), @sin(roll) };
            const at = [3]f32{ -@sin(roll) * middle, 1 + @cos(roll) * middle, 0.06 };
            const none, const darker = gapAlong(picture, screen, &camera, .{ at[0] - 1.1 * along[0], at[1] - 1.1 * along[1], at[2] }, .{ at[0] + 1.1 * along[0], at[1] + 1.1 * along[1], at[2] });
            lab.say("a gap of {d:.0} mm, {s}: not there in {d:.0} of 100 columns, {d:.0} darker\n", .{ gap * 1000, @tagName(quality), none, darker });
            worst = .{ @max(worst[0], none), @min(worst[1], darker) };
        }
    }
    errdefer std.debug.print("gaps between boards: not there in {d:.0} of 100 columns, {d:.0} darker at least\n", .{ worst[0], worst[1] });
    // Where the wall in a gap has the light of the boards beside it, half of the narrowest one is not there.
    try testing.expect(worst[0] < 10);
    try testing.expect(worst[1] > 20);
}

/// Where a place on the mat of that test is in the world.
fn matAt(place: [3]f32) [3]f32 {
    const turned = math.rotate(Transform.ident.withRotation(math.vec3_up, 0.35).rotation, math.vec3(place[0], 0, place[2]));
    return .{ turned[0] - 0.6, place[1], turned[2] + 1.6 };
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
    try testing.expect(steps[1] < 2.6);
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

/// A normal map that leans by as much everywhere, or of round bumps, eight to a side, that lean by up to
/// about 35 degrees. Caller frees.
fn leansPng(evenly: ?[2]f32) ![]u8 {
    const side = 128;
    var pixels: [side * side * 4]u8 = undefined;
    for (0..side) |row| for (0..side) |column| {
        const turn: f32 = 8 * 2 * std.math.pi / @as(f32, side);
        const across = turn * @as(f32, @floatFromInt(column));
        const down = turn * @as(f32, @floatFromInt(row));
        const leans = evenly orelse .{ -0.7 * @cos(across) * @sin(down), -0.7 * @sin(across) * @cos(down) };
        const long = @sqrt(leans[0] * leans[0] + leans[1] * leans[1] + 1);
        for (pixels[(row * side + column) * 4 ..][0..3], [3]f32{ leans[0], leans[1], 1 }) |*lane, part| lane.* = @intFromFloat(@round((part / long * 0.5 + 0.5) * 255));
        pixels[(row * side + column) * 4 + 3] = 255;
    };
    return png.encodeRgba(allocator, side, side, &pixels);
}

/// By what the bumps of a plate are told: how light a pixel is, or how much more red than blue it has.
const Told = enum {
    light,
    red,

    fn of(self: Told, picture: []const u8, pixel: usize) f64 {
        const green: f64 = @floatFromInt(picture[pixel * 4 + 1]);
        const more_red = @as(f64, @floatFromInt(picture[pixel * 4])) - @as(f64, @floatFromInt(picture[pixel * 4 + 2]));
        return if (self == .light) green else more_red;
    }

    fn mean(self: Told, picture: []const u8) f64 {
        var sum: f64 = 0;
        for (height / 2 - plate..height / 2 + plate) |row| for (width / 2 - plate..width / 2 + plate) |column| {
            sum += self.of(picture, row * width + column);
        };
        return sum / ((2 * plate) * (2 * plate));
    }
};

const polished = components.MaterialComponent{ .base_color = .{ 0.95, 0.95, 0.95, 1 }, .metallic = 1, .roughness = 0.5 };

test "light_picture: a plate of metal mirrors the room by its normal map" {
    try holdPlate(polished, .{ .base_color = .{ 0.03, 0.03, 0.03, 1 }, .roughness = 1 }, .light, .{ 0.6, 0.9 });
}

test "light_picture: a bump of metal that leans towards a red wall is red" {
    try holdPlate(polished, .{ .base_color = .{ 0.8, 0.03, 0.02, 1 }, .roughness = 1 }, .red, .{ 0.5, 0.8 });
}

test "light_picture: the bumps of a dull plate are as light and as dark as traced" {
    try holdPlate(.{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 }, .{ .base_color = .{ 0.03, 0.03, 0.03, 1 }, .roughness = 1 }, .light, .{ 0.8, 0.97 });
}

/// A bumpy plate before a wall, against the traced one: how much of what goes up and down there
/// has to do so in the picture, and how alike both have to be.
fn holdPlate(made_of: components.MaterialComponent, wall: components.MaterialComponent, told: Told, least: [2]f64) !void {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    const bumps = try leansPng(null);
    defer allocator.free(bumps);
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/bumps.png", .data = bumps });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try folder.dir.realPath(testing.io, &buffer)];
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    var world = World.init(allocator);
    defer world.deinit();
    // The sky is bright, the ground is dark, and there is a wall on either side: what a bump shows
    // depends on where it leans.
    const dark = components.MaterialComponent{ .base_color = .{ 0.03, 0.03, 0.03, 1 }, .roughness = 1 };
    try stand(&world, "cube", .{ 0, -0.5, 0 }, .{ 30, 1, 30 }, 0, dark);
    try stand(&world, "cube", .{ -2.2, 1.5, 1 }, .{ 0.2, 3, 4 }, 0, wall);
    var bumpy = made_of;
    bumpy.setNormalTexture("assets/bumps.png");
    try stand(&world, "cube", .{ 0, 1, 0 }, .{ 2, 2, 0.1 }, 0, bumpy);
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.5, 0.5, 0.5, 1 }, .bounced_light = .low });
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.3, 1.2, 2.6), math.vec3(0, 1, 0));
    renderer.path_traced = .{ .samples = 1024, .jitter = false };
    const traced = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(traced);
    renderer.path_traced = null;
    for ([_]components.EnvironmentBouncedLight{ .low, .high }) |quality| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        const picture = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        defer allocator.free(picture);
        var name: [48]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "a bumpy plate, {s}, {s}", .{ @tagName(told), @tagName(quality) }), width, height, &.{ picture, traced });
        // How much of what goes up and down in the traced picture does so here, and how much here is
        // of its own.
        const middle = [2]f64{ told.mean(picture), told.mean(traced) };
        var both: f64 = 0;
        var own: f64 = 0;
        var theirs: f64 = 0;
        for (height / 2 - plate..height / 2 + plate) |row| for (width / 2 - plate..width / 2 + plate) |column| {
            const here = told.of(picture, row * width + column) - middle[0];
            const there = told.of(traced, row * width + column) - middle[1];
            both += here * there;
            own += here * here;
            theirs += there * there;
        };
        const count: f64 = (2 * plate) * (2 * plate);
        lab.say("a bumpy plate, {s}, {s}: {d:.2} of the traced one's bumps, alike by {d:.2}; the traced one goes {d:.1} up and down\n", .{ @tagName(told), @tagName(quality), both / theirs, both / @sqrt(@max(own * theirs, 1)), @sqrt(theirs / count) });
        try testing.expect(theirs / count > 25);
        try testing.expect(both / theirs > least[0]);
        try testing.expect(both / @sqrt(own * theirs) > least[1]);
    }
}

/// Half the side of the middle of the plate that the test looks at, in pixels.
const plate = 80;

/// How many of a hundred pixels around `middle`, up to `reach` from it, are lighter or darker by more than 2 of
/// 255 than the four that are three pixels off are on average. A dot is one of them, and so is an edge.
fn spots(picture: []const u8, middle: [2]f32, reach: [2]f32, round: bool) f64 {
    var count: f64 = 0;
    var all: f64 = 0;
    for (@intFromFloat(middle[1] - reach[1])..@intFromFloat(middle[1] + reach[1])) |row| for (@intFromFloat(middle[0] - reach[0])..@intFromFloat(middle[0] + reach[0])) |column| {
        const off = [2]f32{ (@as(f32, @floatFromInt(column)) - middle[0]) / reach[0], (@as(f32, @floatFromInt(row)) - middle[1]) / reach[1] };
        if (round and off[0] * off[0] + off[1] * off[1] > 1) continue;
        const at = row * width + column;
        var beside: f64 = 0;
        for ([_]usize{ at - 3, at + 3, at - 3 * width, at + 3 * width }) |other| beside += @as(f64, @floatFromInt(picture[other * 4 + 1])) / 4;
        count += @floatFromInt(@intFromBool(@abs(@as(f64, @floatFromInt(picture[at * 4 + 1])) - beside) > 2));
        all += 1;
    };
    return 100 * count / all;
}

/// How much darker the wall is right above the floor than a hand's breadth higher, as a share.
fn darkerFoot(picture: []const u8) f64 {
    var light: [2]f64 = @splat(0);
    for (&light, [_]usize{ 226, 243 }) |*sum, first| for (first..first + 5) |row| for (150..330) |column| {
        sum.* += @floatFromInt(picture[(row * width + column) * 4 + 1]);
    };
    return 1 - light[1] / light[0];
}

// ⚠ The texels of the light that share it ask towards sixteen ways, and each measured by itself how the light leans: where a wall
// with a normal map meets another every one of them was a dot. And on a ball there was an edge wherever the next four texels of
// what a probe knows begin. What stands close by hides less from a normal that leans away from it: a wall whose
// bumps face the floor gets darker towards it.
test "light_picture: with a normal map a dull wall has no dots, and a ball neither dots nor edges" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    const names = [_][]const u8{ "assets/down.png", "assets/aside.png" };
    for (names, [_][2]f32{ .{ 0, 0.6 }, .{ 0.6, 0 } }) |name, leans| {
        const bytes = try leansPng(leans);
        defer allocator.free(bytes);
        try folder.dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes });
    }
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try folder.dir.realPath(testing.io, &buffer)];
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    // A room without a lamp but a glowing plate on the wall to the left.
    const grey = components.MaterialComponent{ .base_color = .{ 0.6, 0.6, 0.6, 1 }, .roughness = 1 };
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.1, 2.6), math.vec3(0, 0.9, -1));
    for (names, 0..) |name, turn| {
        var world = World.init(allocator);
        defer world.deinit();
        try stand(&world, "cube", .{ 0, -0.1, 0 }, .{ 6, 0.2, 6 }, 0, grey);
        try stand(&world, "cube", .{ 0, 2.7, 0 }, .{ 6, 0.2, 6 }, 0, grey);
        try stand(&world, "cube", .{ 0, 1.3, 3.1 }, .{ 6, 2.6, 0.2 }, 0, grey);
        for ([_]f32{ -2.6, 2.6 }) |across| try stand(&world, "cube", .{ across, 1.3, 0 }, .{ 0.2, 2.6, 6 }, 0, grey);
        var shines = grey;
        shines.emissive = .{ 1, 0.9, 0.8, 1 };
        shines.emissive_strength = 6;
        try stand(&world, "cube", .{ -2.48, 1.3, 0.4 }, .{ 0.02, 1, 1.4 }, 0, shines);
        var bumpy = grey;
        bumpy.setNormalTexture(name);
        try stand(&world, "cube", .{ 0, 1.3, -1.6 }, .{ 5, 2.6, 0.2 }, 0, bumpy);
        try stand(&world, "sphere", .{ 0.7, 0.75, 0 }, .{ 1, 1, 1 }, 0, bumpy);
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0, 0, 0, 1 }, .bounced_light = .low });
        var foot: f64 = 0;
        if (turn == 0) {
            renderer.path_traced = .{ .samples = 256, .jitter = false };
            defer renderer.path_traced = null;
            const traced = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
            defer allocator.free(traced);
            try lab.showPictures("leaning down, traced", width, height, &.{traced});
            foot = darkerFoot(traced);
        }
        for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
            world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
            const picture = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
            defer allocator.free(picture);
            var titled: [64]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&titled, "leaning {s}, {s}", .{ name[7 .. name.len - 4], @tagName(quality) }), width, height, &.{picture});
            const ball = spots(picture, .{ 417, 208 }, .{ 52, 52 }, true);
            const wall = spots(picture, .{ 230, 143 }, .{ 104, 96 }, false);
            const darker = darkerFoot(picture);
            lab.say("leaning {s}, {s}: {d:.2} of 100 pixels of the ball stand out, {d:.2} of the wall; its foot is {d:.3} darker, traced {d:.3}\n", .{ name[7 .. name.len - 4], @tagName(quality), ball, wall, darker, foot });
            try testing.expect(ball < 0.9);
            try testing.expect(wall < 0.3);
            if (turn == 0) try testing.expect(darker > 0.4 * foot);
        }
    }
}

/// A part of something flat, looked at every millimetre: where it begins, and which way it goes on.
const Flat = struct {
    name: []const u8,
    from: [3]f32,
    down: [3]f32,
    rows: usize,
    /// What `blots` may say of it.
    most: [2]f64,
};

/// How far places on something flat are lighter or darker than what is a centimetre around them,
/// where the traced picture's aren't, of 255: what 95 of a hundred are below, and the farthest.
fn blots(picture: []const u8, traced: []const u8, sides: [2]u32, camera: *const world_renderer.EntityCamera, flat: Flat) ![2]f64 {
    const columns = 100;
    const most_rows = 60;
    const around = 10;
    const seen = math.mul(camera.viewMatrix(), camera.projectionMatrix(@as(f32, @floatFromInt(sides[0])) / @as(f32, @floatFromInt(sides[1]))));
    var lighter: [most_rows][columns]f64 = undefined;
    for (lighter[0..flat.rows], 0..) |*line, down| for (line, 0..) |*own, across| {
        const lower = 0.001 * @as(f32, @floatFromInt(down));
        const at = math.vec4(flat.from[0] + 0.001 * @as(f32, @floatFromInt(across)), flat.from[1] + flat.down[1] * lower, flat.from[2] + flat.down[2] * lower, 1);
        const clip = math.mul(at, seen);
        const column: usize = @intFromFloat((clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(sides[0])));
        const row: usize = @intFromFloat((0.5 - clip[1] / clip[3] * 0.5) * @as(f32, @floatFromInt(sides[1])));
        own.* = 0;
        // The middle of nine pixels, for the grain of the traced picture.
        for (row - 1..row + 2) |next_row| for (column - 1..column + 2) |next| {
            const pixel = (next_row * sides[0] + next) * 4 + 1;
            own.* += (@as(f64, @floatFromInt(picture[pixel])) - @as(f64, @floatFromInt(traced[pixel]))) / 9;
        };
    };
    var all: std.ArrayList(f64) = .empty;
    defer all.deinit(allocator);
    for (around..flat.rows - around) |down| for (around..columns - around) |across| {
        var middle: f64 = 0;
        for (lighter[down - around ..][0 .. 2 * around + 1]) |*line| for (line[across - around ..][0 .. 2 * around + 1]) |beside| {
            middle += beside / ((2 * around + 1) * (2 * around + 1));
        };
        try all.append(allocator, @abs(lighter[down][across] - middle));
    };
    std.mem.sort(f64, all.items, {}, std.sort.asc(f64));
    return .{ all.items[all.items.len * 95 / 100], all.items[all.items.len - 1] };
}

test "light_picture: the shade under a table for dolls, close by, has no blots" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const screen = [2]u32{ 1280, 720 };
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const floor = components.MaterialComponent{ .base_color = .{ 0.6, 0.45, 0.35, 1 }, .roughness = 1 };
    const wood = components.MaterialComponent{ .base_color = .{ 0.4, 0.25, 0.12, 1 }, .roughness = 1 };
    // Fourteen centimetres wide, with legs of six millimetres: right before the camera they are as
    // wide on the picture as a cupboard across a room.
    try stand(&world, "cube", .{ 0, -0.5, 0 }, .{ 4, 1, 4 }, 0, floor);
    try stand(&world, "cube", .{ 0, 0.5, -0.27 }, .{ 4, 1, 0.2 }, 0, floor);
    try stand(&world, "cube", .{ 0, 0.073, 0 }, .{ 0.14, 0.006, 0.09 }, 0, wood);
    for (0..4) |leg| {
        const across: f32 = if (leg % 2 == 0) -0.062 else 0.062;
        try stand(&world, "cube", .{ across, 0.035, if (leg < 2) -0.037 else 0.037 }, .{ 0.006, 0.07, 0.006 }, 0, wood);
    }
    // The sky alone: a scene without a light would have the sun it is given then.
    const none = try world.createEntity();
    try world.setComponent(none, Transform, .ident);
    try world.setComponent(none, components.LightComponent, .{ .kind = .directional, .intensity = 0 });
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.6, 0.6, 0.6, 1 } });
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.01, 0.1, 0.4), math.vec3(0, 0.035, 0));
    renderer.path_traced = .{ .samples = 1024, .jitter = false };
    const traced = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), screen[0], screen[1], 0, null);
    defer allocator.free(traced);
    renderer.path_traced = null;
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        const picture = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), screen[0], screen[1], 0, null);
        defer allocator.free(picture);
        var name: [48]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "a doll's table, {s}", .{@tagName(quality)}), screen[0], screen[1], &.{ picture, traced });
        for ([_]Flat{
            .{ .name = "the floor under it", .from = .{ -0.05, 0, -0.03 }, .down = .{ 0, 0, 1 }, .rows = 60, .most = .{ 1.9, 3.6 } },
            // With a leg as deep as a cupboard there are streaks on it, 2.7 to 3.6 and up to 5.1.
            .{ .name = "the wall behind it", .from = .{ -0.05, 0.047, -0.17 }, .down = .{ 0, -1, 0 }, .rows = 45, .most = .{ 2.2, 3.2 } },
        }) |flat| {
            const most, const farthest = try blots(picture, traced, screen, &camera, flat);
            lab.say("a doll's table, {s}, {s}: 95 of 100 places within {d:.2}, {d:.2} at most\n", .{ @tagName(quality), flat.name, most, farthest });
            try testing.expect(most < flat.most[0] and farthest < flat.most[1]);
        }
    }
}

test "light_picture: where every other texel asks, the light is what it is where all do" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const screen = [2]u32{ 1280, 720 };
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try yard(&world, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 });
    try stand(&world, "cube", .{ -5, 1.5, 1 }, .{ 0.2, 3, 8 }, 0, .{ .base_color = .{ 0.9, 0.1, 0.05, 1 }, .roughness = 1 });
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.3, 0.45, 0.9, 1 }, .bounced_light = .low });
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.6, 6), math.vec3(0, 0.4, 0));
    var pictures: [2][]const u8 = undefined;
    var made: usize = 0;
    defer for (pictures[0..made]) |picture| allocator.free(picture);
    for ([_]bool{ true, false }) |every_other| {
        if (made > 0) renderer.bounced.used.?.probes.shape.asks.every_other = every_other;
        pictures[made] = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), screen[0], screen[1], 0, null);
        made += 1;
    }
    try lab.showPictures("every other", screen[0], screen[1], &pictures);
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
    lab.say("every other: {d:.3} of 255 off, {d} pixels by more than 20, {d} at most\n", .{ mean, dots, most });
    try testing.expect(mean < 0.5);
    // A post, a wire or the rim of a ball that nobody beside it has asked for.
    try testing.expect(dots < 100);
}

test "light_picture: a field of things a few pixels large is hardly on the list of the few" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const screen = [2]u32{ 1280, 720 };
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.bounced.rounds = 2;
    var world = World.init(allocator);
    defer world.deinit();
    const grey = components.MaterialComponent{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 1 };
    try stand(&world, "cube", .{ 0, -0.5, 0 }, .{ 400, 1, 400 }, 0, grey);
    for (0..120 * 120) |number| {
        const column: f32 = @floatFromInt(number % 120);
        const row: f32 = @floatFromInt(number / 120);
        try stand(&world, "cube", .{ (column - 60) * 2, 0.5, -20 - row * 2 }, .{ 0.8, 1, 0.8 }, 0, grey);
    }
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.3, 0.45, 0.9, 1 }, .bounced_light = .low });
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 14, 30), math.vec3(0, 0, -40));
    const counted = compute.createStorageBuffer(device.device, "light_counted", light_picture.counted_bytes) orelse return error.OutOfMemory;
    defer wgpu.wgpuBufferRelease(counted);
    for (0..2) |_| {
        allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), screen[0], screen[1], 0, null));
        renderer.light_picture.?.counted = counted;
    }
    const sides = renderer.light_picture.?.held[0].room.?.texels();
    const lists = try support.readBuffer(allocator, u32, device, counted, 3);
    defer allocator.free(lists);
    const all: f64 = @floatFromInt(@as(usize, sides[0]) * sides[1]);
    const asking = @as(f64, @floatFromInt(lists[0])) / all;
    const showing = @as(f64, @floatFromInt(lists[2])) / all;
    lab.say("a field: {d:.3} of the texels are on the list of those that ask later, and {d:.3} on the last pass's\n", .{ asking, showing });
    try testing.expect(asking > 0 and asking < 0.08);
    // And the last pass finds no narrow surfaces there, or nearly half of them were on its list.
    try testing.expect(showing < 0.08);
}

/// A picture whose light is asked for plainly first and again where that can't tell, beside one where every texel is
/// asked with all looks at once.
const InTwo = struct {
    /// How many texels are asked for later: alone or for a second surface, and because the plain looks can't tell. And
    /// how many the last pass has left.
    lists: [3]u32,
    texels: u32,
    /// How many bytes of the picture differ, and by how much at most.
    off: usize,
    most: u8,

    fn of(renderer: *WorldRenderer, world: *const World, camera: *const world_renderer.EntityCamera, sides: [2]u32, name: []const u8) !InTwo {
        const device = try headless.sharedDevice();
        const counted = compute.createStorageBuffer(device.device, "light_counted", light_picture.counted_bytes) orelse return error.OutOfMemory;
        defer wgpu.wgpuBufferRelease(counted);
        // The first picture lets the light settle, and has the pipelines made.
        allocator.free(try headless.renderToPixels(allocator, renderer, device.instance, world, camera.camera(), sides[0], sides[1], 0, null));
        const light = &renderer.light_picture.?;
        light.counted = counted;
        const plain = try headless.renderToPixels(allocator, renderer, device.instance, world, camera.camera(), sides[0], sides[1], 0, null);
        defer allocator.free(plain);
        light.counted = null;
        const apart = world.getComponent(world.entitiesWith(components.Environment)[0], components.Environment).?.bounced_light == .low;
        const asks: light_picture.Step = if (apart) .asks_apart else .asks;
        const made = light.pipelines.get(asks).?;
        const all_looks = light.askPipeline(false, apart);
        defer pipeline_share.releaseComputePipeline(all_looks);
        light.pipelines.set(asks, all_looks);
        defer light.pipelines.set(asks, made);
        const whole = try headless.renderToPixels(allocator, renderer, device.instance, world, camera.camera(), sides[0], sides[1], 0, null);
        defer allocator.free(whole);
        try lab.showPictures(name, sides[0], sides[1], &.{ plain, whole });
        const lists = try support.readBuffer(allocator, u32, device, counted, 3);
        defer allocator.free(lists);
        const texels = light.held[0].room.?.texels();
        var out = InTwo{ .lists = lists[0..3].*, .texels = texels[0] * texels[1], .off = 0, .most = 0 };
        for (plain, whole) |one, other| {
            out.most = @max(out.most, @max(one, other) - @min(one, other));
            out.off += @intFromBool(one != other);
        }
        lab.say("asked in two, {s}: of {d} texels {d} are asked for later and {d} again; {d} bytes differ, by {d} at most\n", .{ name, out.texels, out.lists[0], out.lists[1], out.off, out.most });
        return out;
    }

    /// Two programs may round the last bit another way, here and there, and nothing more.
    fn expectSame(self: InTwo) !void {
        errdefer std.debug.print("{d} bytes differ, by {d} at most\n", .{ self.off, self.most });
        try testing.expect(self.most <= 1 and self.off <= self.texels / 100);
    }
};

test "light_picture: asked plainly first, and again where that can't tell, the light is what all looks at once find" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const Place = enum { room, yard, field };
    const device = try headless.sharedDevice();
    for (std.enums.values(Place)) |place| {
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        if (place == .field) renderer.bounced.rounds = 2;
        var world = World.init(allocator);
        defer world.deinit();
        const grey = components.MaterialComponent{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 0.6 };
        const camera = switch (place) {
            .room => blk: {
                try roomWithDoor(&world);
                break :blk world_renderer.EntityCamera.lookingAt(math.vec3(3.4, 1.5, 3.3), math.vec3(0, 1, 1.4));
            },
            .yard => blk: {
                try yard(&world, grey);
                break :blk world_renderer.EntityCamera.lookingAt(math.vec3(0, 1.6, 6), math.vec3(0, 0.4, 0));
            },
            .field => blk: {
                try stand(&world, "cube", .{ 0, -0.5, 0 }, .{ 200, 1, 200 }, 0, grey);
                for (0..60 * 60) |number| {
                    const column: f32 = @floatFromInt(number % 60);
                    const row: f32 = @floatFromInt(number / 60);
                    try stand(&world, "cube", .{ (column - 30) * 2, 0.5, 4 - row * 2 }, .{ 0.8, 1, 0.8 }, 0, grey);
                }
                break :blk world_renderer.EntityCamera.lookingAt(math.vec3(0, 5, 14), math.vec3(0, 0, -10));
            },
        };
        const sky = try world.createEntity();
        for ([_]components.EnvironmentBouncedLight{ .low, .high }) |quality| {
            try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .bounced_light = quality });
            var name: [48]u8 = undefined;
            const two = try InTwo.of(&renderer, &world, &camera, .{ 1280, 720 }, try std.fmt.bufPrint(&name, "{s}, {s}", .{ @tagName(place), @tagName(quality) }));
            try two.expectSame();
            // Without some that are asked again this would hold for a plain pass that never says so.
            if (place == .field) try testing.expect(two.lists[1] > two.texels / 40);
        }
    }
}

test "light_picture: where a graphics card loses how well a place is seen, the place asks once more and isn't black" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    // An Apple M5 loses it now and then, and no other card was seen to. So here it is lost in slats all across the room, once all of a level's
    // looks have made it what it is.
    const asked = "        if (PROBE_PLAIN && (probe_asks_on";
    try testing.expectEqual(1, std.mem.count(u8, light_picture.source, asked));
    const loses = try std.mem.replaceOwned(u8, allocator, light_picture.source, asked, "        if (fract(position.x * 2.0) < 0.2) {\n            clear = 0.0;\n        }\n" ++ asked);
    defer allocator.free(loses);
    const counted = compute.createStorageBuffer(device.device, "light_counted", light_picture.counted_bytes) orelse return error.OutOfMemory;
    defer wgpu.wgpuBufferRelease(counted);
    const sides = [2]u32{ 1280, 720 };
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(3.4, 1.5, 3.3), math.vec3(0, 1, 1.4));
    for ([_]components.EnvironmentBouncedLight{ .low, .high }) |quality| {
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        var world = World.init(allocator);
        defer world.deinit();
        try roomWithDoor(&world);
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .bounced_light = quality });
        // The first picture lets the light settle, and has the pipelines made.
        allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), sides[0], sides[1], 0, null));
        const light = &renderer.light_picture.?;
        light.counted = counted;
        const asks: light_picture.Step = if (quality == .low) .asks_apart else .asks;
        const made = light.pipelines.get(asks).?;
        const losing = light.askPipelineOf(loses, true, quality == .low);
        defer pipeline_share.releaseComputePipeline(losing);
        defer light.pipelines.set(asks, made);
        var pictures: [2][]u8 = undefined;
        var drawn: usize = 0;
        defer for (pictures[0..drawn]) |picture| allocator.free(picture);
        var again: [2]u32 = undefined;
        for (&pictures, &again, [_]wgpu.WGPUComputePipeline{ made, losing }) |*picture, *times, with| {
            light.pipelines.set(asks, with);
            picture.* = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), sides[0], sides[1], 0, null);
            drawn += 1;
            const lists = try support.readBuffer(allocator, u32, device, counted, 2);
            defer allocator.free(lists);
            times.* = lists[1];
        }
        try lab.showPictures("lost", sides[0], sides[1], &pictures);
        var off: usize = 0;
        var most: u8 = 0;
        for (pictures[0], pictures[1]) |whole, lost| {
            most = @max(most, @max(whole, lost) - @min(whole, lost));
            off += @intFromBool(whole != lost);
        }
        const texels = light.held[0].room.?.texels();
        const all = texels[0] * texels[1];
        errdefer std.debug.print("{t}: {d} bytes differ, by {d} at most; of {d} texels {d} asked once more, and {d} where nothing is lost\n", .{ quality, off, most, all, again[1], again[0] });
        // Or nothing was lost, and this says nothing.
        try testing.expect(again[1] > again[0] + all / 20);
        // Two programs may round the last bit another way, here and there.
        try testing.expect(most <= 1 and off <= all / 100);
    }
}

test "light_picture: the plain looks tell the light of nearly every place in a room, whatever compiles them" {
    // No card is needed for it: Direct3D 12's FXC had dropped the branch that leads to the plain looks, in Windows' software driver as well. All of the
    // texels were asked with all looks from the beginning, and the picture was right.
    const device = try headless.sharedDevice();
    for ([_]components.EnvironmentBouncedLight{ .low, .high }) |quality| {
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.bounced.rounds = 4;
        var world = World.init(allocator);
        defer world.deinit();
        try roomWithDoor(&world);
        try world.setComponent(try world.createEntity(), components.Environment, .{ .sky = .gradient, .bounced_light = quality });
        const camera = world_renderer.EntityCamera.lookingAt(math.vec3(3.4, 1.5, 3.3), math.vec3(0, 1, 1.4));
        const counted = compute.createStorageBuffer(device.device, "light_counted", light_picture.counted_bytes) orelse return error.OutOfMemory;
        defer wgpu.wgpuBufferRelease(counted);
        for (0..2) |_| {
            allocator.free(try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 320, 180, 0, null));
            renderer.light_picture.?.counted = counted;
        }
        const sides = renderer.light_picture.?.held[0].room.?.texels();
        const lists = try support.readBuffer(allocator, u32, device, counted, 4);
        defer allocator.free(lists);
        const texels = sides[0] * sides[1];
        const asked = if (quality == .low) texels / 2 else texels;
        errdefer std.debug.print("{t}: of {d} texels {d} are asked plainly, and {d} with all looks\n", .{ quality, asked, lists[3], lists[1] });
        try testing.expect(lists[3] * 10 > asked * 9);
        // Four times as many as on Vulkan, which has 409 at `high` and 423 at `low`.
        try testing.expect(lists[1] < 1700);
    }
}

test "light_picture: with every texel on the list twice, all have their light" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    const bumps = try leansPng(null);
    defer allocator.free(bumps);
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/bumps.png", .data = bumps });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try folder.dir.realPath(testing.io, &buffer)];
    const device = try headless.sharedDevice();
    // The second one has more on its list than a card takes in one row of groups.
    for ([_][2]u32{ .{ 256, 144 }, .{ 4096, 2304 } }) |sides| {
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.bounced.rounds = 2;
        renderer.setAssetRoot(root);
        var world = World.init(allocator);
        defer world.deinit();
        // In every texel, two pixels wide, a bar of bumpy metal and the wall behind it: the plain looks aren't enough for
        // the one, and the other is a second surface.
        const high: f32 = 2;
        const pixel = high / @as(f32, @floatFromInt(sides[1]));
        const wide = pixel * @as(f32, @floatFromInt(sides[0]));
        var metal = components.MaterialComponent{ .base_color = .{ 0.95, 0.95, 0.95, 1 }, .metallic = 1, .roughness = 0.5 };
        metal.setNormalTexture("assets/bumps.png");
        try stand(&world, "cube", .{ 0, 0, -0.35 }, .{ 2 * wide, 2 * high, 0.1 }, 0, .{ .base_color = .{ 0.8, 0.3, 0.2, 1 }, .roughness = 1 });
        for (0..sides[0] / 2) |number| {
            const at = (2 * @as(f32, @floatFromInt(number)) + 0.5) * pixel - 0.5 * wide;
            try stand(&world, "cube", .{ at, 0, 0 }, .{ pixel, 2 * high, 0.02 }, 0, metal);
        }
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.5, 0.6, 0.8, 1 }, .bounced_light = .high });
        var camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 0, 3), math.vec3(0, 0, 0));
        camera.mode = .orthographic;
        camera.ortho_size = 0.5 * high;
        var name: [48]u8 = undefined;
        const two = try InTwo.of(&renderer, &world, &camera, sides, try std.fmt.bufPrint(&name, "bars, {d} wide", .{sides[0]}));
        try testing.expectEqual(2 * two.texels, two.lists[0] + two.lists[1]);
        try two.expectSame();
    }
}

test "light_picture: with nobody on the list the light is there all the same" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    for ([_]bool{ true, false }) |floor| {
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        var world = World.init(allocator);
        defer world.deinit();
        if (floor) try stand(&world, "cube", .{ 0, -0.5, 0 }, .{ 60, 1, 60 }, 0, .{ .base_color = .{ 0.5, 0.5, 0.5, 1 }, .roughness = 1 });
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.5, 0.6, 0.8, 1 }, .bounced_light = .high });
        const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 3, 0), math.vec3(0, 0, -1));
        const two = try InTwo.of(&renderer, &world, &camera, .{ 640, 360 }, if (floor) "a floor" else "the sky alone");
        try testing.expectEqual([2]u32{ 0, 0 }, two.lists[0..2].*);
        try two.expectSame();
    }
}

/// How a floor's light goes from one texel of its picture to the next, each two by two pixels, of 255:
/// the share of the steps that are more than 6, and how light the floor is. Looked at where `floor` says so,
/// away from the full sun.
fn hardSteps(picture: []const u8, sides: [2]u32, floor: []const bool) struct { hard: f64, light: f64 } {
    const across = sides[0] / 2;
    var steps: f64 = 0;
    var hard: f64 = 0;
    var all: f64 = 0;
    for (0..sides[1] / 2 - 1) |row| for (0..across - 1) |column| {
        const place = row * across + column;
        if (!floor[place]) continue;
        for ([_]usize{ 1, across }) |onward| {
            if (!floor[place + onward]) continue;
            var light = [2]i32{ 0, 0 };
            for (&light, [_]usize{ place, place + onward }) |*sum, texel| {
                for (0..4) |part| sum.* += picture[((texel / across * 2 + part / 2) * sides[0] + texel % across * 2 + part % 2) * 4 + 1];
            }
            if (@max(light[0], light[1]) > 4 * 170) continue;
            steps += 1;
            hard += @floatFromInt(@intFromBool(@abs(light[0] - light[1]) > 4 * 6));
            all += @as(f64, @floatFromInt(light[0])) / 4;
        }
    };
    return .{ .hard = hard / @max(steps, 1), .light = all / @max(steps, 1) };
}

/// A room whose door stands a hand's breadth ajar, the sun and a bright yard behind it. Between the floor and
/// the yard is a gap of 5 cm.
fn roomWithDoor(world: *World) !void {
    const plaster = components.MaterialComponent{ .base_color = .{ 0.86, 0.84, 0.8, 1 }, .roughness = 0.95 };
    const boards = components.MaterialComponent{ .base_color = .{ 0.5, 0.45, 0.4, 1 }, .roughness = 0.35 };
    try stand(world, "cube", .{ 2, -0.125, 2 }, .{ 4.5, 0.25, 4.5 }, 0, boards);
    try stand(world, "cube", .{ -10, -0.13, 2 }, .{ 19.4, 0.25, 30 }, 0, .{ .base_color = .{ 0.5, 0.48, 0.42, 1 }, .roughness = 1 });
    // The ceiling, the wall with the door in it, and the other three.
    for ([_][2][3]f32{
        .{ .{ 2, 2.825, 2 }, .{ 4.5, 0.25, 4.5 } },
        .{ .{ -0.125, 1.35, 0.475 }, .{ 0.25, 2.7, 1.45 } },
        .{ .{ -0.125, 2.375, 1.65 }, .{ 0.25, 0.65, 0.9 } },
        .{ .{ -0.125, 1.35, 3.175 }, .{ 0.25, 2.7, 2.15 } },
        .{ .{ 4.125, 1.35, 2 }, .{ 0.25, 2.7, 4.5 } },
        .{ .{ 2, 1.35, -0.125 }, .{ 4, 2.7, 0.25 } },
        .{ .{ 2, 1.35, 4.125 }, .{ 4, 2.7, 0.25 } },
    }) |box| try stand(world, "cube", box[0], box[1], 0, plaster);
    try stand(world, "cube", .{ -0.265, 1.02, 1.618 }, .{ 0.03, 2.03, 0.88 }, -0.384, .{ .base_color = .{ 0.15, 0.3, 0.25, 1 }, .roughness = 0.4 });
    const sun = try world.createEntity();
    try world.setComponent(sun, Transform, .{ .position = math.vec3(0, 20, 0), .rotation = math.vec4(-0.26042, -0.47686, -0.15035, 0.82594) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.78, 1 }, .intensity = 20, .shadow_cascades = 3, .shadow_distance = 40 });
}

test "light_picture: in the gap before a door ajar no small place is lit by the sky outdoors" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const screen = [2]u32{ 1280, 720 };
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try roomWithDoor(&world);
    const sky = try world.createEntity();
    var looks = world_renderer.EntityCamera.lookingAt(math.vec3(1.2, 1.5, 1.2), math.vec3(-0.1, 1.1, 1.7));
    looks.fov_y = math.toRadians(65);
    const seen = math.mul(looks.viewMatrix(), looks.projectionMatrix(@as(f32, screen[0]) / screen[1]));
    // At `high` the sun's light on the sill reaches down there, as it does in the traced picture.
    for ([_]components.EnvironmentBouncedLight{ .low, .medium }) |quality| {
        try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.55, 0.85, 1.7, 1 }, .horizon_color = .{ 1.5, 1.7, 2, 1 }, .ground_color = .{ 0.45, 0.42, 0.36, 1 }, .bounced_light = quality });
        const picture = try headless.renderToPixels(allocator, &renderer, device.instance, &world, looks.camera(), screen[0], screen[1], 0, null);
        defer allocator.free(picture);
        var name: [48]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "gap, {s}", .{@tagName(quality)}), screen[0], screen[1], &.{picture});
        // Along the middle of the yard's edge, as it is seen over the floor's: a light every millimetre.
        var line: [360]f64 = undefined;
        for (&line, 0..) |*light, step| {
            const clip = math.mul(math.vec4(-0.3, -0.026, 1.67 + @as(f32, @floatFromInt(step)) * 0.001, 1), seen);
            const at = [2]usize{ @intFromFloat((clip[0] / clip[3] * 0.5 + 0.5) * screen[0]), @intFromFloat((0.5 - clip[1] / clip[3] * 0.5) * screen[1]) };
            light.* = @floatFromInt(picture[(at[1] * screen[0] + at[0]) * 4 + 1]);
        }
        // How far 2 cm of it are from the 10 cm around them.
        var most: f64 = 0;
        for (50..line.len - 50) |middle| {
            var near: f64 = 0;
            var around: f64 = 0;
            for (line[middle - 10 ..][0..20]) |light| near += light / 20;
            for (line[middle - 50 ..][0..100]) |light| around += light / 100;
            most = @max(most, @abs(near - around));
        }
        lab.say("a gap, {s}: a place is {d:.1} of 255 lighter or darker than what is beside it, at {d:.0}\n", .{ @tagName(quality), most, line[line.len / 2] });
        errdefer std.debug.print("a gap, {s}: a place is {d:.1} of 255 lighter or darker than what is beside it\n", .{ @tagName(quality), most });
        try testing.expect(most < 4);
    }
}

test "light_picture: the floor by a door ajar has no squares of the light behind it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const screen = [2]u32{ 1280, 720 };
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    try roomWithDoor(&world);
    const sky = try world.createEntity();
    const looks = world_renderer.EntityCamera.lookingAt(math.vec3(1.2, 1.5, 1.2), math.vec3(-0.1, 0.7, 1.7));
    const seen = math.mul(looks.viewMatrix(), looks.projectionMatrix(@as(f32, screen[0]) / screen[1]));
    const floor = try allocator.alloc(bool, screen[0] / 2 * (screen[1] / 2));
    defer allocator.free(floor);
    @memset(floor, false);
    for (0..360) |step_x| for (0..840) |step_z| {
        const place = [2]f32{ -0.24 + @as(f32, @floatFromInt(step_x)) * 0.001, 1.24 + @as(f32, @floatFromInt(step_z)) * 0.001 };
        // Not under the leaf, nor right before it.
        if (place[0] < -0.2 - (place[1] - 1.618) * 0.404) continue;
        const clip = math.mul(math.vec4(place[0], 0, place[1], 1), seen);
        const at = [2]f32{ (clip[0] / clip[3] * 0.25 + 0.25) * screen[0], (0.25 - clip[1] / clip[3] * 0.25) * screen[1] };
        if (at[0] < 0 or at[1] < 0 or at[0] >= screen[0] / 2 or at[1] >= screen[1] / 2) continue;
        floor[@as(usize, @intFromFloat(at[1])) * (screen[0] / 2) + @as(usize, @intFromFloat(at[0]))] = true;
    };
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.55, 0.85, 1.7, 1 }, .horizon_color = .{ 1.5, 1.7, 2, 1 }, .ground_color = .{ 0.45, 0.42, 0.36, 1 }, .bounced_light = quality });
        const picture = try headless.renderToPixels(allocator, &renderer, device.instance, &world, looks.camera(), screen[0], screen[1], 0, null);
        defer allocator.free(picture);
        var name: [48]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "squares, {s}", .{@tagName(quality)}), screen[0], screen[1], &.{picture});
        const steps = hardSteps(picture, screen, floor);
        lab.say("squares, {s}: {d:.4} of the steps are hard, the floor is {d:.1} of 255 light\n", .{ @tagName(quality), steps.hard, steps.light });
        // Where a place outdoors brings all its light in, it is 0.038 at `low` and 0.021 at `medium`.
        try testing.expect(steps.hard < @as(f64, switch (quality) {
            .low => 0.035,
            .medium => 0.015,
            else => 0.03,
        }));
        // A floor without that light has no squares either.
        try testing.expect(steps.light > 30);
    }
}

test "light_picture: a dull floor under a window has no light of the sky behind the wall" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(testing.io, "assets");
    const white = try png.encodeRgba(allocator, 2, 2, &@as([16]u8, @splat(255)));
    defer allocator.free(white);
    try folder.dir.writeFile(testing.io, .{ .sub_path = "assets/white.png", .data = white });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try folder.dir.realPath(testing.io, &buffer)];
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.8, 1.3, 1.8), math.vec3(0, 0, -1.8));
    for ([_]f32{ 0.6, 0.7, 0.8, 0.9 }) |roughness| {
        // The same floor twice. With a map, which may make it smoother anywhere, it always looks for what
        // stands in its mirror's way; this one says 1 everywhere, so there is no other difference.
        var pictures: [2][]const u8 = undefined;
        var made: usize = 0;
        defer for (pictures[0..made]) |picture| allocator.free(picture);
        for ([_]bool{ false, true }) |mapped| {
            var world = World.init(allocator);
            defer world.deinit();
            var boards = components.MaterialComponent{ .base_color = .{ 0.25, 0.12, 0.06, 1 }, .roughness = roughness };
            if (mapped) boards.setMetallicRoughnessTexture("assets/white.png");
            try stand(&world, "cube", .{ 0, -0.1, 0 }, .{ 6.4, 0.2, 6.4 }, 0, boards);
            // The ceiling, three walls, and the one with a window from 0.9 to 2.2 metres up.
            for ([_][2][3]f32{
                .{ .{ 0, 2.8, 0 }, .{ 6.4, 0.2, 6.4 } },
                .{ .{ -3.1, 1.35, 0 }, .{ 0.2, 2.7, 6 } },
                .{ .{ 3.1, 1.35, 0 }, .{ 0.2, 2.7, 6 } },
                .{ .{ 0, 1.35, 3.1 }, .{ 6.4, 2.7, 0.2 } },
                .{ .{ 0, 0.45, -3.1 }, .{ 6.4, 0.9, 0.2 } },
                .{ .{ 0, 2.45, -3.1 }, .{ 6.4, 0.5, 0.2 } },
            }) |box| try stand(&world, "cube", box[0], box[1], 0, .{ .base_color = .{ 0.5, 0.4, 0.3, 1 }, .roughness = 1 });
            const sky = try world.createEntity();
            try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 4, 6, 10, 1 }, .bounced_light = .low });
            pictures[made] = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
            made += 1;
        }
        var name: [48]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "a dull floor, {d:.1}", .{roughness}), width, height, &pictures);
        var brighter: usize = 0;
        var most: i32 = 0;
        for (0..width * height) |pixel| {
            var more: i32 = 0;
            for (0..3) |lane| more = @max(more, @as(i32, pictures[0][pixel * 4 + lane]) - pictures[1][pixel * 4 + lane]);
            brighter += @intFromBool(more > 8);
            most = @max(most, more);
        }
        lab.say("a dull floor, {d:.1} rough: {d} pixels more than 8 brighter than with the look, {d} at most\n", .{ roughness, brighter, most });
        errdefer std.debug.print("a floor {d:.1} rough: {d} pixels brighter\n", .{ roughness, brighter });
        try testing.expect(brighter < 100);
    }
}

/// A closed hall ninety metres long with four lamp panels in the half that is close.
fn longHall(world: *World) !void {
    try hallUpTo(world, -85.15);
}

/// That hall, or one whose end wall stands somewhere else.
fn hallUpTo(world: *World, end: f32) !void {
    const wall = components.MaterialComponent{ .base_color = .{ 0.95, 0.95, 0.95, 1 }, .roughness = 1 };
    try stand(world, "cube", .{ 0, -0.15, -40 }, .{ 8.6, 0.3, 90 }, 0, wall);
    try stand(world, "cube", .{ 0, 5.15, -40 }, .{ 8.6, 0.3, 90 }, 0, wall);
    for ([_]f32{ -4.15, 4.15 }) |x| try stand(world, "cube", .{ x, 2.5, -40 }, .{ 0.3, 5, 90 }, 0, wall);
    try stand(world, "cube", .{ 0, 2.5, 5.15 }, .{ 8.6, 5.6, 0.3 }, 0, wall);
    var shines = wall;
    shines.emissive = .{ 1, 1, 1, 1 };
    shines.emissive_strength = 3;
    for (0..4) |panel| try stand(world, "cube", .{ 0, 4.97, -3 - 15 * @as(f32, @floatFromInt(panel)) }, .{ 2, 0.04, 2 }, 0, shines);
    try stand(world, "cube", .{ 0, 2.5, end }, .{ 8.6, 5.6, 0.3 }, 0, wall);
    const dark = try world.createEntity();
    try world.setComponent(dark, components.LightComponent, .{ .kind = .directional, .intensity = 0 });
}

// ⚠ A still picture of this hall sent all of its rays in one go, nine times 64 after each other from every texel: more than a
// second of work for a fast card at `low`. At `medium` the driver took the card for hung, and every program lost it.
test "light_picture: a still picture's far rays go out a few at a time, and how they are cut shows nowhere" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const screen = [2]u32{ 96, 64 };
    const device = try headless.sharedDevice();
    for ([_]components.EnvironmentBouncedLight{ .low, .medium, .high }) |quality| {
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        var world = World.init(allocator);
        defer world.deinit();
        try longHall(&world);
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 1, 1, 1, 1 }, .bounced_light = quality });
        const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0, 2.8, 0), math.vec3(0, 2.8, -65));
        const picture = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), screen[0], screen[1], 0, null);
        defer allocator.free(picture);
        const made = &renderer.light_picture.?;
        errdefer std.debug.print("{s}: {d:.2} of a pass in one go\n", .{ @tagName(quality), made.far_at_once });
        try testing.expect(made.far_at_once > 0 and made.far_at_once <= 1.0 / 8.0);
        // What the last pass had on its list, and how many rays each of those: no more than it was cut for.
        const list = try support.readBuffer(allocator, u32, device, made.held[0].far.?, 4);
        defer allocator.free(list);
        const shape = light_probes.Quality.shape(std.meta.stringToEnum(light_probes.Quality, @tagName(quality)).?);
        const sent = @as(u64, list[0]) * (list[1] & 0xffff);
        lab.say("far rays, {s}: {d} places, {d} rays each, {d:.3} of a pass in one go\n", .{ @tagName(quality), list[0], list[1] & 0xffff, made.far_at_once });
        try testing.expect(sent > 10_000);
        try testing.expect(sent <= light_picture.mostFarRays(made.held[0].room.?, shape.asks.every_other, light_picture.farRays(shape)[1]));
        // Once more as it was, and in one, in a few, in one for each ray of a texel, and in more than that.
        for ([_]u32{ 0, 1, 2, 16, 64, 512 }) |parts| {
            made.far_parts_always = parts;
            const other = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), screen[0], screen[1], 0, null);
            defer allocator.free(other);
            if (parts > 0) try testing.expectEqual(1 / @as(f32, @floatFromInt(parts)), made.far_at_once);
            errdefer std.debug.print("in {d} parts\n", .{parts});
            try testing.expectEqualSlices(u8, picture, other);
        }
    }
}

/// A small dark room with a crate in it and a lit panel on its wall.
fn lampRoom(world: *World) !void {
    const paint = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 };
    for ([_]f32{ -0.1, 3.1 }) |y| try stand(world, "cube", .{ 0, y, 0 }, .{ 6.4, 0.2, 6.4 }, 0, paint);
    for ([_]f32{ -3.1, 3.1 }) |x| try stand(world, "cube", .{ x, 1.5, 0 }, .{ 0.2, 3, 6.4 }, 0, paint);
    for ([_]f32{ -3.1, 3.1 }) |z| try stand(world, "cube", .{ 0, 1.5, z }, .{ 6.4, 3, 0.2 }, 0, paint);
    try stand(world, "cube", .{ -1, 0.5, -1 }, .{ 1, 1, 1 }, 0.4, paint);
    var shines = paint;
    shines.emissive = .{ 1, 0.7, 0.4, 1 };
    shines.emissive_strength = 2;
    try stand(world, "cube", .{ -2.96, 1.4, 1 }, .{ 0.04, 0.6, 0.6 }, 0, shines);
}

// ⚠ Three things of the still before showed in the next one. Rays read the pictures of a probe that had learned nothing yet, and those had its light:
// at `high` a step of 255 here and there. What the next world has elsewhere under the same number counted as something that moves, and was not among
// what stands still: a hall after a yard. And what had glowed under that number was asked for its light as a lamp is: a room after the hall's panels.
test "light_picture: a still picture has nothing of the one before it, whatever that one showed" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const screen = [2]u32{ 96, 64 };
    const device = try headless.sharedDevice();
    const Shown = enum { open_hall, hall, yard, room };
    const Still = struct {
        fn of(renderer: *WorldRenderer, instance: wgpu.WGPUInstance, shown: Shown) ![]u8 {
            var world = World.init(allocator);
            defer world.deinit();
            switch (shown) {
                .open_hall => try hallUpTo(&world, -185),
                .hall => try longHall(&world),
                .yard => try yard(&world, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 }),
                .room => try lampRoom(&world),
            }
            const sky = try world.createEntity();
            const colour: [4]f32 = if (shown == .room) .{ 0, 0, 0, 1 } else .{ 1, 1, 1, 1 };
            try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = colour, .bounced_light = .high });
            const camera: world_renderer.EntityCamera = if (shown == .room) .lookingAt(math.vec3(2.4, 1.6, 2.4), math.vec3(-1, 0.6, -1)) else .lookingAt(math.vec3(0, 2.8, 0), math.vec3(0, 2.8, -65));
            return headless.renderToPixels(allocator, renderer, instance, &world, camera.camera(), screen[0], screen[1], 0, null);
        }
    };
    var kept = WorldRenderer.init(allocator, device.device, device.queue);
    defer kept.deinit();
    // The hall and the room as a renderer shows them that has drawn nothing before.
    var alone: [2][]u8 = undefined;
    var drawn: usize = 0;
    defer for (alone[0..drawn]) |picture| allocator.free(picture);
    for ([_]Shown{ .hall, .room }) |shown| {
        var fresh = WorldRenderer.init(allocator, device.device, device.queue);
        defer fresh.deinit();
        alone[drawn] = try Still.of(&fresh, device.instance, shown);
        drawn += 1;
    }
    var off: usize = 0;
    for ([_]Shown{ .yard, .hall, .open_hall, .hall, .room }, 1..) |shown, number| {
        const picture = try Still.of(&kept, device.instance, shown);
        defer allocator.free(picture);
        const right = alone[@intFromBool(shown == .room)];
        var others: usize = 0;
        for (0..screen[0] * screen[1]) |pixel| others += @intFromBool(!std.mem.eql(u8, picture[pixel * 4 ..][0..3], right[pixel * 4 ..][0..3]));
        // The open hall looks another way than the closed one, or the next one could have none of its light.
        if (shown == .open_hall) try testing.expect(others > screen[0] * screen[1] / 20);
        if (shown == .open_hall or shown == .yard or others == 0) continue;
        std.debug.print("still {d}, {s}: {d} pixels are other than without those before it\n", .{ number, @tagName(shown), others });
        off += others;
    }
    try testing.expectEqual(0, off);
}

// ⚠ To the shaders a window's first picture is one that stands alone, as a still picture is, but it has no room for what its texels
// have found between two parts.
test "light_picture: a window's first picture of a hall is the same however its far rays are cut" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const now = try live_tests.Live.init();
    defer now.deinit();
    try longHall(&now.world);
    const sky = try now.world.createEntity();
    try now.world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 1, 1, 1, 1 }, .bounced_light = .low });
    now.from = .lookingAt(math.vec3(0, 2.8, 0), math.vec3(0, 2.8, -65));
    try now.rest();
    var pictures: [3][]u8 = undefined;
    var made: usize = 0;
    defer for (pictures[0..made]) |picture| allocator.free(picture);
    for ([_]u32{ 1, 2, 8 }) |parts| {
        const light = &now.renderer.light_picture.?;
        light.far_parts_always = parts;
        // As after a change of whose picture it is.
        light.known[0].before = null;
        try now.frames(1);
        pictures[made] = try now.shown();
        made += 1;
        const list = try support.readBuffer(allocator, u32, device, light.held[0].far.?, 4);
        defer allocator.free(list);
        lab.say("a window's first picture in {d} parts: {d} places, {d} rays each\n", .{ parts, list[0], list[1] & 0xffff });
        // More than one ray to a texel: with one there are no steps.
        try testing.expect(list[0] > 64 and list[1] & 0xffff > 1);
        errdefer std.debug.print("in {d} parts\n", .{parts});
        try testing.expectEqualSlices(u8, pictures[0], pictures[made - 1]);
    }
}
