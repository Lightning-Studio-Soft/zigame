//! Every kind of surface the engine draws takes its light from the light probes
//! once `Environment.bounced_light` is on (docs/RENDERING.md → "Bounced light").
//! They stand in a closed room, under a sky that is blue and lamps that are not:
//! whatever is blue in the picture has light that can't be there.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const crowd = @import("../crowd/crowd.zig");
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const support = @import("trace_test_support.zig");
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const WorldRenderer = world_renderer.WorldRenderer;
const width: u32 = 640;
const height: u32 = 320;

/// Lit by the engine through the calls a custom shader has for it.
const custom_shader =
    \\fn surface(in: Surface) -> vec4<f32> {
    \\    let whole = pbr_lighting(in);
    \\    return vec4<f32>(select(whole, in.base_color * (ambient_light(in) + direct_light(in) / 3.14159265), in.normal.y > 0.5), 1.0);
    \\}
;

/// As one was written for 1.0.0, whose `ambient_image_based` doesn't ask where it
/// is. Blue where what it gets isn't what arrives where its pixel asks.
const older_shader =
    \\fn surface(in: Surface) -> vec4<f32> {
    \\    let asks = in.world_position + probe_nearer(in.world_position, dpdx(in.world_position), dpdy(in.world_position));
    \\    let f0 = mix(vec3<f32>(0.04), in.base_color, 0.5);
    \\    let around = ambient_image_based(in.normal, in.view_dir, in.base_color, 0.5, 0.3, f0);
    \\    let here = probe_ambient(asks, in.normal, in.normal, in.view_dir, in.base_color, 0.5, 0.3);
    \\    return vec4<f32>(select(around, vec3<f32>(0.0, 0.0, 1.0), any(abs(around - here) > vec3<f32>(0.001))), 1.0);
    \\}
;

/// A folder with what the scene's files are, for as long as a test runs.
const Files = struct {
    tmp: testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn init() !Files {
        var files = Files{ .tmp = testing.tmpDir(.{}) };
        errdefer files.tmp.cleanup();
        files.len = try files.tmp.dir.realPath(testing.io, &files.buffer);
        try files.tmp.dir.createDirPath(testing.io, "assets/shaders");
        try files.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/shaders/own.wgsl", .data = custom_shader });
        try files.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/shaders/older.wgsl", .data = older_shader });
        try files.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/fox.glb", .data = @embedFile("../assets/fixtures/Fox.glb") });
        // Stones of four texels with a joint of one around them.
        var stones: [16 * 16 * 4]u8 = undefined;
        for (0..16 * 16) |texel| stones[texel * 4 ..][0..4].* = if (texel % 5 == 4 or texel / 16 % 5 == 4) .{ 40, 40, 40, 255 } else @splat(255);
        const heights = try png.encodeRgba(allocator, 16, 16, &stones);
        defer allocator.free(heights);
        try files.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/heights.png", .data = heights });
        return files;
    }

    fn root(self: *const Files) []const u8 {
        return self.buffer[0..self.len];
    }
};

fn stand(world: *World, mesh: []const u8, transform: Transform, material: ?components.MaterialComponent) !Entity {
    const entity = try world.createEntity();
    try world.setComponent(entity, Transform, transform);
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    if (material) |look| try world.setComponent(entity, components.MaterialComponent, look);
    return entity;
}

fn build(world: *World, low: [3]f32, high: [3]f32, material: components.MaterialComponent) !void {
    _ = try stand(world, "cube", .{
        .position = math.vec3((low[0] + high[0]) / 2, (low[1] + high[1]) / 2, (low[2] + high[2]) / 2),
        .rotation = Transform.ident.rotation,
        .scale = math.vec3(high[0] - low[0], high[1] - low[1], high[2] - low[2]),
    }, material);
}

fn at(across: f32, up: f32, deep: f32) Transform {
    return Transform.ident.translate(math.vec3(across, up, deep));
}

fn painted(metallic: f32, roughness: f32) components.MaterialComponent {
    return .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .metallic = metallic, .roughness = roughness };
}

/// A room 10 x 3 x 6 metres without a window, with one of everything in it.
fn closedRoom(world: *World) !void {
    const white = painted(0, 0.9);
    try build(world, .{ -0.3, -0.3, -0.3 }, .{ 10.3, 0, 6.3 }, white);
    try build(world, .{ -0.3, 3, -0.3 }, .{ 10.3, 3.3, 6.3 }, white);
    try build(world, .{ -0.3, 0, -0.3 }, .{ 0, 3, 6.3 }, white);
    try build(world, .{ 10, 0, -0.3 }, .{ 10.3, 3, 6.3 }, white);
    try build(world, .{ 0, 0, -0.3 }, .{ 10, 3, 0 }, white);
    try build(world, .{ 0, 0, 6 }, .{ 10, 3, 6.3 }, white);
    for ([_][3]f32{ .{ 2.6, 2.6, 3.4 }, .{ 7.4, 2.6, 3.4 } }) |place| {
        const lamp = try world.createEntity();
        try world.setComponent(lamp, Transform, at(place[0], place[1], place[2]));
        try world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .color = .{ 1, 0.6, 0, 1 }, .intensity = 7, .range = 12 });
    }

    // Behind: polished metal, dull metal, gloss, toon, and the layers.
    _ = try stand(world, "sphere", at(0.9, 0.5, 1.2), painted(1, 0));
    _ = try stand(world, "sphere", at(2.1, 0.5, 1.2), painted(1, 0.45));
    _ = try stand(world, "sphere", at(3.3, 0.5, 1.2), painted(0, 0.1));
    var toon = painted(0, 0.5);
    toon.model = .toon;

    _ = try stand(world, "sphere", at(4.5, 0.5, 1.2), toon);
    var coated = painted(0.2, 0.6);
    coated.clearcoat = 1;
    coated.clearcoat_roughness = 0.05;
    _ = try stand(world, "sphere", at(5.7, 0.5, 1.2), coated);
    var cloth = painted(0, 0.9);
    cloth.sheen_color = .{ 1, 1, 1, 1 };
    cloth.diffuse_transmission = 0.5;
    _ = try stand(world, "sphere", at(6.9, 0.5, 1.2), cloth);
    var own = painted(0, 0.6);
    const path = "assets/shaders/own.wgsl";
    @memcpy(own.shader[0..path.len], path);
    own.shader_len = path.len;
    _ = try stand(world, "cube", at(8.1, 0.5, 1.2), own);
    var older = painted(0, 0.6);
    older.setShader("assets/shaders/older.wgsl");
    _ = try stand(world, "cube", .{ .position = math.vec3(5.1, 1.7, 0.8), .rotation = Transform.ident.rotation, .scale = math.vec3(0.7, 0.7, 0.7) }, older);
    // What shows what is behind it, and shines.
    var glass = painted(0, 0.05);
    glass.alpha = 0.4;
    _ = try stand(world, "sphere", at(9.2, 0.5, 1.2), glass);

    // Before them wet stones that stand out, paint that shines, and a stain.
    var stones = painted(0, 0.5);
    stones.depth = 0.05;
    stones.setHeightTexture("assets/heights.png");
    const block = try stand(world, "cube", .{ .position = math.vec3(6.6, 0.25, 4.4), .rotation = Transform.ident.rotation, .scale = math.vec3(0.5, 0.5, 0.5) }, stones);
    try world.setComponent(block, components.SurfaceWear, .{ .dirt = 0.4, .wetness = 0.8 });
    for ([_]f32{ 2.6, 4.6 }, [_]components.DecalBlend{ .alpha, .multiply }) |across, blend| {
        const mark = try world.createEntity();
        try world.setComponent(mark, Transform, at(across, 0, 4.4));
        try world.setComponent(mark, components.Decal, .{ .size = .{ 0.6, 0.3, 0.6, 0 }, .lit = true, .blend = blend });
        try world.setComponent(mark, components.MaterialComponent, painted(0.5, 0.1));
    }

    // In front: a character, a crowd, water, ground.
    const fox = try stand(world, "assets/fox.glb", .{ .position = math.vec3(2, 0, 2.6), .rotation = Transform.ident.withRotation(math.vec3_up, 1.2).rotation, .scale = math.vec3(0.011, 0.011, 0.011) }, null);
    var animator = components.Animator{ .playing = false, .time = 0.3 };
    animator.setClip("Walk");
    try world.setComponent(fox, components.Animator, animator);
    const swarm = try world.createEntity();
    try world.setComponent(swarm, Transform, at(3.7, 0, 3.4));
    var units = components.Crowd{ .capacity = 64, .spawn_at_start = 9, .spawn_radius = 0.7, .region_size = 6, .radius = 0.2, .unit_height = 0.6 };
    @memcpy(units.material[0..5], "white");
    units.material_len = 5;
    try world.setComponent(swarm, components.Crowd, units);
    const pool = try world.createEntity();
    try world.setComponent(pool, Transform, at(5.4, 0.1, 3.3));
    try world.setComponent(pool, components.Water, .{ .size = .{ 1.8, 1.8, 0, 0 }, .resolution = 8, .color = .{ 0.5, 0.5, 0.1, 0.8 }, .wave_height = 0.02, .wave_length = 1 });
    const ground = try world.createEntity();
    try world.setComponent(ground, Transform, at(8.2, 0.12, 3.3));
    var hills = components.Terrain{ .size = 2.6, .resolution = 16, .height = 0.3, .frequency = 0.8 };
    @memcpy(hills.material[0..5], "white");
    hills.material_len = 5;
    try world.setComponent(ground, components.Terrain, hills);
}

/// The share of the pixels with more than `least` of 255 in their blue, and the
/// mean of the red.
fn blueAndRed(pixels: []const u8, least: u8) [2]f64 {
    var blue: f64 = 0;
    var red: f64 = 0;
    for (0..pixels.len / 4) |pixel| {
        blue += @floatFromInt(@intFromBool(pixels[pixel * 4 + 2] > least));
        red += @floatFromInt(pixels[pixel * 4]);
    }
    const count: f64 = @floatFromInt(pixels.len / 4);
    return .{ blue / count, red / count };
}

test "bounced_light: no kind of surface shows the sky in a room without a window" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var files = try Files.init();
    defer files.tmp.cleanup();
    const device = try headless.sharedDevice();
    var renderer = WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(files.root());
    var world = World.init(allocator);
    defer world.deinit();
    try closedRoom(&world);
    const sky = try world.createEntity();
    try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0, 0, 3, 1 } });
    var crowds = crowd.Crowds.init(allocator, testing.io);
    crowds.threads = 1;
    defer crowds.deinit();
    try crowds.sync(&world);

    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(5, 2.5, 5.9), math.vec3(5, 0.1, 1.9));
    var pictures: [2][]const u8 = undefined;
    for ([_]components.EnvironmentBouncedLight{ .off, .low }, &pictures) |quality, *picture| {
        world.getComponentMut(sky, components.Environment).?.bounced_light = quality;
        picture.* = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    }
    defer for (pictures) |picture| allocator.free(picture);
    if (lab.wants("surfaces")) {
        world.getComponentMut(sky, components.Environment).?.bounced_light = .high;
        const high = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        defer allocator.free(high);
        renderer.path_traced = .{ .samples = 2048 };
        const traced = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
        defer allocator.free(traced);
        renderer.path_traced = null;
        try lab.showPictures("surfaces traced", width, height, &.{ pictures[1], high, traced });
        for ([_]u8{ 3, 8, 16, 32, 64 }) |least| lab.say("surfaces: over {d}: {d:.5}\n", .{ least, blueAndRed(pictures[1], least)[0] });
    }
    const blues = try allocator.dupe(u8, pictures[1]);
    defer allocator.free(blues);
    var most: u8 = 0;
    for (0..blues.len / 4) |pixel| {
        most = @max(most, blues[pixel * 4 + 2]);
        const lit: u8 = blues[pixel * 4 + 2];
        for (blues[pixel * 4 ..][0..3]) |*lane| lane.* = lit;
    }
    lab.say("surfaces: bluest {d}\n", .{most});
    try lab.showPictures("surfaces", width, height, &.{ pictures[0], pictures[1], blues });
    const off = blueAndRed(pictures[0], 60);
    const on = blueAndRed(pictures[1], 8);
    lab.say("surfaces: off {d:.4} blue, red {d:.1}; on {d:.5} blue, red {d:.1}\n", .{ off[0], off[1], on[0], on[1] });
    try testing.expect(off[0] > 0.95);
    // Next to nothing, and faint: a line of pixels where a polished ball touches the
    // floor, and others along the lower edges of the crowd.
    try testing.expect(on[0] < 0.004);
    try testing.expect(most <= 80);
    // It isn't dark in there: the lamps' light gets around.
    try testing.expect(on[1] > 60);
}

test "bounced_light: on a bumpy floor the light ends as on a smooth one" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var files = try Files.init();
    defer files.tmp.cleanup();
    // Ridges with one side to the left and one to the right.
    var ridges: [16 * 16 * 4]u8 = undefined;
    for (0..16 * 16) |texel| ridges[texel * 4 ..][0..4].* = .{ if (texel % 16 < 8) 70 else 186, 128, 240, 255 };
    const bytes = try png.encodeRgba(allocator, 16, 16, &ridges);
    defer allocator.free(bytes);
    try files.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/ridges.png", .data = bytes });
    const device = try headless.sharedDevice();
    // Under the edge of a slab, seen from the side.
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.5, 1.6, 3.2), math.vec3(0.5, 0, 0.6));
    var pictures: [2][]const u8 = undefined;
    for ([_][]const u8{ "", "assets/ridges.png" }, &pictures) |normals, *picture| {
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        renderer.setAssetRoot(files.root());
        var world = World.init(allocator);
        defer world.deinit();
        var floor = painted(0, 0.95);
        floor.uv_scale = .{ 60, 60, 0, 0 };
        floor.setNormalTexture(normals);
        try build(&world, .{ -6, -0.3, -6 }, .{ 6, 0, 6 }, floor);
        try build(&world, .{ -4, 0.3, -4 }, .{ 4, 0.5, 0.9 }, painted(0, 0.95));
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.8, 0.8, 0.8, 1 }, .bounced_light = .low });
        picture.* = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    }
    defer for (pictures) |picture| allocator.free(picture);
    try lab.showPictures("ridges", width, height, &.{ pictures[0], pictures[1] });
    var apart: f64 = 0;
    var far: f64 = 0;
    for (pictures[0], pictures[1]) |smooth, bumpy| {
        const off = @abs(@as(i32, smooth) - bumpy);
        apart += @floatFromInt(off);
        if (off > 24) far += 1;
    }
    const count: f64 = @floatFromInt(pictures[0].len);
    lab.say("ridges: {d:.3} off, {d:.4} over 24\n", .{ apart / count, far / count });
    try testing.expect(far / count < 0.002);
}

test "bounced_light: a lit mark that looks like the floor it lies on has the floor's light" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.5, 1.6, 3.2), math.vec3(0.5, 0, 0.6));
    var pictures: [2][]const u8 = undefined;
    for ([_]bool{ false, true }, &pictures) |marked, *picture| {
        var renderer = WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        var world = World.init(allocator);
        defer world.deinit();
        // Darker the farther it is under the slab.
        try build(&world, .{ -6, -0.3, -6 }, .{ 6, 0, 6 }, painted(0, 0.95));
        try build(&world, .{ -4, 0.3, -4 }, .{ 4, 0.5, 0.9 }, painted(0, 0.95));
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.8, 0.8, 0.8, 1 }, .bounced_light = .low });
        if (marked) {
            const mark = try world.createEntity();
            try world.setComponent(mark, Transform, Transform.ident);
            try world.setComponent(mark, components.Decal, .{ .size = .{ 10, 0.2, 10, 0 }, .lit = true });
            try world.setComponent(mark, components.MaterialComponent, painted(0, 0.95));
        }
        picture.* = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    }
    defer for (pictures) |picture| allocator.free(picture);
    var most: u32 = 0;
    var far: f64 = 0;
    for (pictures[0], pictures[1]) |bare, marked| {
        const off = @abs(@as(i32, bare) - marked);
        most = @max(most, off);
        if (off > 6) far += 1;
    }
    const count: f64 = @floatFromInt(pictures[0].len);
    lab.say("marked: {d} at most, {d:.4} over 6\n", .{ most, far / count });
    // Where the slab's edge is before the floor a pixel has some of each.
    try testing.expect(far / count < 0.002);
}
