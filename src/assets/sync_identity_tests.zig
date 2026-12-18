//! **Loading at once and loading in the background draw the same picture**
//! (docs/ASSETS.md → "Loading in the background"). Every test, `zigame
//! screenshot`, `bench`, a replay and the web build load at once, the editor
//! and a game in the background, so each scene here is drawn both ways on the
//! same device and the two are compared. The picture itself is compared with
//! the recorded one, so a decoder that goes wrong in both is seen too.
//!
//! The scenes cover every path a file takes: a PNG material with its whole mip
//! chain on a plane seen at a grazing angle (so the smaller levels are what is
//! sampled), a sidecar that turns the chain off, the four material slots in
//! both colour spaces, a GLB's own embedded image, a two-node glTF, a textured
//! sprite and a tile map.
const std = @import("std");
const headless = @import("../gpu/headless.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const reference_picture = @import("../gpu/reference_picture.zig");
const fixtures = @import("fixtures.zig");
const png = @import("../image/png.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const Patience = @import("../harness/patience.zig").Patience;

const allocator = std.testing.allocator;

const shot_width: u32 = 160;
const shot_height: u32 = 96;

/// A temp project holding every asset the scenes name.
const Project = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Project {
        var project: Project = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer project.tmp.cleanup();
        project.len = try project.tmp.dir.realPath(std.testing.io, &project.buffer);
        try project.tmp.dir.createDirPath(std.testing.io, "assets");
        const cube = try fixtures.cubeGlb(allocator);
        defer allocator.free(cube);
        try project.write("assets/cube.glb", cube);
        const two = try fixtures.twoNodeGltf(allocator);
        defer allocator.free(two);
        try project.write("assets/two_nodes.gltf", two);
        // 16 cells of 4 px: a 64x64 checker, seven mip levels.
        const checker = try fixtures.checkerPng(allocator, 16, 4, .{ 250, 250, 250, 255 }, .{ 200, 20, 30, 255 });
        defer allocator.free(checker);
        try project.write("assets/checker.png", checker);
        try project.write("assets/pixel.png", checker);
        try project.write("assets/pixel.png.import.json", "{\"mipmaps\": false, \"filter\": \"nearest\"}\n");
        const bumps = try gradientPng(allocator, 32, 32);
        defer allocator.free(bumps);
        try project.write("assets/bumps.png", bumps);
        const tiles = try fixtures.checkerPng(allocator, 2, 8, .{ 20, 220, 20, 255 }, .{ 220, 20, 220, 255 });
        defer allocator.free(tiles);
        try project.write("assets/tiles.png", tiles);
        try project.write("assets/level.map", "0,1,0,1,0,1\n1,0,1,0,1,0\n0,1,-1,-1,0,1\n1,0,1,0,1,0\n");
        return project;
    }

    fn write(self: *Project, path: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn root(self: *const Project) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *Project) void {
        self.tmp.cleanup();
    }
};

/// A smooth two-axis gradient: a picture whose every mip level is different,
/// and a plausible normal / metallic-roughness map.
fn gradientPng(alloc: std.mem.Allocator, width: u32, height: u32) ![]u8 {
    const pixels = try alloc.alloc(u8, @as(usize, width) * height * 4);
    defer alloc.free(pixels);
    for (0..height) |row| {
        for (0..width) |column| {
            const index = (row * width + column) * 4;
            pixels[index + 0] = @intCast(column * 255 / (width - 1));
            pixels[index + 1] = @intCast(row * 255 / (height - 1));
            pixels[index + 2] = 220;
            pixels[index + 3] = 255;
        }
    }
    return png.encodeRgba(alloc, width, height, pixels);
}

fn addMesh(world: *World, mesh: []const u8, material: []const u8, transform: Transform) !@import("../ecs/world.zig").Entity {
    const entity = try world.createNamedEntity("Mesh");
    try world.setComponent(entity, Transform, transform);
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
    return entity;
}

fn addSun(world: *World) !void {
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
}

/// A textured ground seen at a grazing angle (every mip level of the checker
/// ends up on screen), with the sidecar-mipless copy beside it, a textured
/// GLB and the two-node glTF.
fn meshScene(world: *World) !void {
    try addSun(world);
    const ground = try addMesh(world, "plane", "assets/checker.png", Transform.ident);
    try world.setComponent(ground, components.MaterialComponent, .{ .uv_scale = math.vec2(6, 6) });
    const strip = try addMesh(world, "plane", "assets/pixel.png", Transform.ident.translate(math.vec3(0, 0.01, -10)));
    try world.setComponent(strip, components.MaterialComponent, .{ .uv_scale = math.vec2(6, 6) });
    _ = try addMesh(world, "assets/cube.glb", "", Transform.ident.translate(math.vec3(-1.2, 0.5, 1)));
    _ = try addMesh(world, "assets/two_nodes.gltf", "", Transform.ident.translate(math.vec3(0.5, 0.2, 0.5)));
}

/// The four material slots, colour and numbers, on a cube and a sphere.
fn mapScene(world: *World) !void {
    try addSun(world);
    const cube = try addMesh(world, "cube", "", Transform.ident.translate(math.vec3(-0.7, 0.5, 0)));
    var maps = components.MaterialComponent{ .emissive = .{ 0.3, 0.3, 0.3, 1 }, .emissive_strength = 1 };
    maps.setBaseColorTexture("assets/checker.png");
    maps.setNormalTexture("assets/bumps.png");
    maps.setMetallicRoughnessTexture("assets/bumps.png");
    maps.setEmissiveTexture("assets/bumps.png");
    try world.setComponent(cube, components.MaterialComponent, maps);
    const ball = try addMesh(world, "sphere", "", Transform.ident.translate(math.vec3(0.7, 0.5, 0)));
    var ball_maps = components.MaterialComponent{};
    ball_maps.setBaseColorTexture("assets/bumps.png");
    ball_maps.setNormalTexture("assets/checker.png");
    try world.setComponent(ball, components.MaterialComponent, ball_maps);
}

/// A textured sprite and a tile map with holes, under an orthographic camera.
fn spriteScene(world: *World) !void {
    const card = try world.createNamedEntity("Card");
    try world.setComponent(card, Transform, Transform.ident.translate(math.vec3(4.5, 2, 0.1)));
    var sprite = components.Sprite{ .size = .{ 2, 2, 0, 0 }, .layer = 1 };
    sprite.setTexture("assets/checker.png");
    try world.setComponent(card, components.Sprite, sprite);
    const level = try world.createNamedEntity("Level");
    try world.setComponent(level, Transform, Transform.ident);
    var tile_map = components.Tilemap{ .tile_size = .{ 8, 8, 0, 0 }, .columns = 2, .width = 6, .height = 4 };
    tile_map.setTileset("assets/tiles.png");
    tile_map.setMap("assets/level.map");
    try world.setComponent(level, components.Tilemap, tile_map);
}

const Scene = enum { meshes, maps, sprites };

fn cameraOf(scene: Scene) world_renderer.EntityCamera {
    return switch (scene) {
        .meshes => .lookingAt(math.vec3(0, 1.1, 3.5), math.vec3(0, 0, -4)),
        .maps => .lookingAt(math.vec3(0.4, 1.4, 2.4), math.vec3(0, 0.4, 0)),
        .sprites => .{
            .pos = math.vec3(3, 2, 5),
            .forward = math.vec3(0, 0, -1),
            .up = math.vec3_up,
            .fov_y = 0,
            .near = 0.1,
            .far = 100,
            .mode = .orthographic,
            .ortho_size = 3,
        },
    };
}

/// `scene` drawn by a renderer of its own. In the background it draws live
/// frames until every file has landed, and the picture is the frame after.
fn draw(device: *headless.HeadlessDevice, root: []const u8, scene: Scene, background: bool) ![]u8 {
    var world = World.init(allocator);
    defer world.deinit();
    switch (scene) {
        .meshes => try meshScene(&world),
        .maps => try mapScene(&world),
        .sprites => try spriteScene(&world),
    }
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    const camera = cameraOf(scene);
    if (background) {
        renderer.setAssetLoading(.background);
        var target = try world_renderer.ColorTarget.create(device.device, shot_width, shot_height);
        defer target.deinit();
        try renderer.render(&world, camera.camera(), &target, 0);
        // The premise: the first frame did not wait for its files.
        try std.testing.expect(renderer.assets.pendingCount() > 0);
        // However long the loader's threads take: no deadline, no count of
        // frames (CI's hang stop names a wait that never ends).
        var patience: Patience = .start(std.testing.io, "the scene's files to land");
        while (renderer.assets.pendingCount() > 0) {
            if (patience.due()) std.debug.print("  {t}: {d} still loading\n", .{ scene, renderer.assets.pendingCount() });
            std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake) catch {};
            try renderer.render(&world, camera.camera(), &target, 0);
        }
    }
    return headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), shot_width, shot_height, 0, null);
}

test "a scene loaded at once and one loaded behind its frames draw the same bytes, and the recorded picture" {
    const device = try headless.sharedDevice();
    var project = try Project.init();
    defer project.deinit();
    var wrong: usize = 0;
    for (std.meta.tags(Scene)) |scene| {
        const at_once = try draw(device, project.root(), scene, false);
        defer allocator.free(at_once);
        // The premise: the scene drew something beyond the clear colour.
        const clear_r: u8 = @intFromFloat(@round(world_renderer.clear_color[0] * 255.0));
        var drawn: usize = 0;
        var index: usize = 0;
        while (index < at_once.len) : (index += 4) {
            if (at_once[index] != clear_r) drawn += 1;
        }
        try std.testing.expect(drawn > shot_width * shot_height / 8);
        const behind = try draw(device, project.root(), scene, true);
        defer allocator.free(behind);
        reference_picture.expectSame(at_once, behind) catch {
            std.debug.print("[assets] {t}: loading at once and in the background draw two pictures\n", .{scene});
            wrong += 1;
        };
        var buffer: [64]u8 = undefined;
        const key = try std.fmt.bufPrint(&buffer, "assets_{t}", .{scene});
        if (!(try reference_picture.check(.render, key, .{ .pixels = at_once, .width = shot_width, .height = shot_height })).ok()) wrong += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}
