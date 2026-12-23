//! GPU tests for the asset cache and textured rendering: a project directory in
//! a temp folder with the fixture GLB/PNG, rendered headless through the
//! `WorldRenderer`. Skipped when no wgpu adapter answers.
const std = @import("std");
const headless = @import("../gpu/headless.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const fixtures = @import("fixtures.zig");
const gltf = @import("gltf.zig");
const texture_mod = @import("texture.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const steady_memory = @import("../util/steady_memory.zig");

const allocator = std.testing.allocator;

/// A temp "project" holding the sample assets, with its absolute root.
const AssetDir = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !AssetDir {
        var dir: AssetDir = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer dir.tmp.cleanup();
        dir.len = try dir.tmp.dir.realPath(std.testing.io, &dir.buffer);
        try dir.tmp.dir.createDirPath(std.testing.io, "assets");
        const cube = try fixtures.cubeGlb(allocator);
        defer allocator.free(cube);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/cube.glb", .data = cube });
        const two = try fixtures.twoNodeGltf(allocator);
        defer allocator.free(two);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/two_nodes.gltf", .data = two });
        // White / pure red so lit pixels of either cell are unmistakable.
        const checker = try fixtures.checkerPng(allocator, 2, 8, .{ 255, 255, 255, 255 }, .{ 255, 0, 0, 255 });
        defer allocator.free(checker);
        try dir.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/checker.png", .data = checker });
        return dir;
    }

    fn root(self: *const AssetDir) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *AssetDir) void {
        self.tmp.cleanup();
    }
};

fn crateWorld(mesh: []const u8, material: []const u8) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, Transform, Transform.ident);
    var renderer = components.MeshRenderer{};
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(crate, components.MeshRenderer, renderer);
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-50)));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5 });
    return world;
}

const Counts = struct { white: usize, red: usize, drawn: usize };

fn countPixels(pixels: []const u8) Counts {
    var counts = Counts{ .white = 0, .red = 0, .drawn = 0 };
    const clear_r: u8 = @intFromFloat(@round(world_renderer.clear_color[0] * 255.0));
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        const red = pixels[index];
        const green = pixels[index + 1];
        const blue = pixels[index + 2];
        if (red != clear_r) counts.drawn += 1;
        if (red > 150 and green > 150 and blue > 150) counts.white += 1;
        if (red > 120 and green < 70 and blue < 70) counts.red += 1;
    }
    return counts;
}

test "a GLB crate with a PNG material renders both checker colours" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();

    var world = try crateWorld("assets/cube.glb", "assets/checker.png");
    defer world.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(assets.root());

    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.9, 0.8, 2.2), math.vec3(0, 0, 0));
    const width: u32 = 96;
    const height: u32 = 96;
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(pixels);

    const counts = countPixels(pixels);
    try std.testing.expect(counts.drawn > width * height / 8);
    try std.testing.expect(counts.white > 40);
    try std.testing.expect(counts.red > 40);
    try std.testing.expectEqual(@as(u32, 2), renderer.assets.loads);

    // A second frame hits the cache; invalidating reloads on the next frame.
    const again = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(again);
    try std.testing.expectEqual(@as(u32, 2), renderer.assets.loads);
    renderer.invalidateAsset("assets/checker.png");
    const third = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0, null);
    defer allocator.free(third);
    try std.testing.expectEqual(@as(u32, 3), renderer.assets.loads);
    try reference_picture.expectSame(pixels, third);
}

test "a JPEG material renders the same frame as the PNG of its pixels, down to the mips" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();
    const photo = for (@import("fuzz_corpus").seedsOf("jpeg")) |seed| {
        if (std.mem.eql(u8, seed.name, "420-35x27.jpg")) break seed.bytes;
    } else unreachable;
    try assets.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/photo.jpg", .data = photo });
    try assets.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/photo.png", .data = @embedFile("../image/fixtures/420.png") });

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(assets.root());
    // Near enough for the full-size level, and far enough for a mip.
    for ([_]f32{ 2.2, 12 }) |distance| {
        const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.9, 0.8, distance), math.vec3(0, 0, 0));
        var frames: [2][]u8 = undefined;
        for ([_][]const u8{ "assets/photo.jpg", "assets/photo.png" }, &frames) |material, *frame| {
            var world = try crateWorld("cube", material);
            defer world.deinit();
            frame.* = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 96, 96, 0, null);
        }
        defer for (frames) |frame| allocator.free(frame);
        try std.testing.expect(countPixels(frames[0]).drawn > 0);
        try reference_picture.expectSame(frames[1], frames[0]);
    }
}

test "a KHR_materials_unlit crate draws the same under any light; the lit one does not" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();
    const lit = try fixtures.cubeGlb(allocator);
    defer allocator.free(lit);
    const json_len = std.mem.readInt(u32, lit[12..16], .little);
    const json = try std.mem.replaceOwned(u8, allocator, lit[20..][0..json_len], "\"materials\":[{", "\"materials\":[{\"extensions\":{\"KHR_materials_unlit\":{}},");
    defer allocator.free(json);
    try std.testing.expect(json.len > json_len);
    const flat = try gltf.encodeGlb(allocator, json, lit[20 + json_len + 8 ..]);
    defer allocator.free(flat);
    try assets.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/flat.glb", .data = flat });

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(assets.root());
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.9, 0.8, 2.2), math.vec3(0, 0, 0));
    for ([_][]const u8{ "assets/flat.glb", "assets/cube.glb" }, [_]bool{ true, false }) |mesh, same| {
        var frames: [2][]u8 = undefined;
        for ([_]f32{ 2.5, 0.2 }, &frames) |intensity, *frame| {
            var world = try crateWorld(mesh, "");
            defer world.deinit();
            var entities = world.entityIterator();
            while (entities.next()) |entity| {
                if (world.getComponentMut(entity, components.LightComponent)) |light| light.intensity = intensity;
            }
            frame.* = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 64, 64, 0, null);
        }
        defer for (frames) |frame| allocator.free(frame);
        try std.testing.expect(countPixels(frames[0]).drawn > 64);
        if (same) try reference_picture.expectSame(frames[0], frames[1]) else try reference_picture.expectNotSame(frames[0], frames[1]);
    }
}

test "an untextured GLB uses its own material and embedded texture; the #Node selector and failures are cached" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(assets.root());

    // The crate's own material: the embedded two-tone PNG, so the render is
    // neither the default grey nor uniform.
    var world = try crateWorld("assets/cube.glb", "");
    defer world.deinit();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.9, 0.8, 2.2), math.vec3(0, 0, 0));
    const pixels = try headless.renderToPixels(allocator, &renderer, device.instance, &world, camera.camera(), 64, 64, 0, null);
    defer allocator.free(pixels);
    try std.testing.expect(countPixels(pixels).drawn > 64 * 64 / 8);
    const crate = renderer.assets.mesh("cube.glb").?;
    try std.testing.expectEqual(@as(usize, 1), crate.buffers.len);
    try std.testing.expect(crate.mapsOf(crate.model.primitives[0].wear(null)).base_color != null);
    try std.testing.expect(crate.materialOf(crate.model.primitives[0].wear(null)) != null);

    // Two nodes: both buffers uploaded; the selector is resolved by name at draw time.
    const two = renderer.assets.mesh("assets/two_nodes.gltf").?;
    try std.testing.expectEqual(@as(usize, 2), two.buffers.len);
    try std.testing.expect(two.model.hasPrimitiveNamed("Left"));
    var selected = try crateWorld("assets/two_nodes.gltf#Right", "red");
    defer selected.deinit();
    const one_node = try headless.renderToPixels(allocator, &renderer, device.instance, &selected, camera.camera(), 64, 64, 0, null);
    defer allocator.free(one_node);
    try std.testing.expect(countPixels(one_node).drawn > 0);

    // A missing file fails once and is not retried until invalidated.
    const loads = renderer.assets.loads;
    try std.testing.expect(renderer.assets.mesh("assets/missing.glb") == null);
    try std.testing.expect(renderer.assets.mesh("assets/missing.glb") == null);
    try std.testing.expect(renderer.assets.texture("assets/cube.glb") == null);
    try std.testing.expectEqual(loads, renderer.assets.loads);
    try std.testing.expect(renderer.assets.meshes.contains("assets/missing.glb"));
    renderer.invalidateAsset("missing.glb");
    try std.testing.expect(!renderer.assets.meshes.contains("assets/missing.glb"));
}

/// How many extra entries a rehash test inserts. `StringHashMapUnmanaged`
/// starts small and grows at ~80% load, so this is several rehashes deep —
/// the value array is guaranteed to have moved more than once.
const rehash_pressure: usize = 48;

test "a cached pointer survives every later insert into the same map" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();

    // `rehash_pressure` more PNGs and as many copies of the crate, so both the
    // texture map and the mesh map are pushed well past their initial capacity.
    const cube = try fixtures.cubeGlb(allocator);
    defer allocator.free(cube);
    for (0..rehash_pressure) |index| {
        var name: [64]u8 = undefined;
        const png_path = try std.fmt.bufPrint(&name, "assets/fill{d}.png", .{index});
        const shade: u8 = @intCast(4 + index * 3);
        const image = try fixtures.checkerPng(allocator, 2, 4, .{ shade, shade, shade, 255 }, .{ 0, 0, 0, 255 });
        defer allocator.free(image);
        try assets.tmp.dir.writeFile(std.testing.io, .{ .sub_path = png_path, .data = image });
        var mesh_name: [64]u8 = undefined;
        const glb_path = try std.fmt.bufPrint(&mesh_name, "assets/fill{d}.glb", .{index});
        try assets.tmp.dir.writeFile(std.testing.io, .{ .sub_path = glb_path, .data = cube });
    }

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(assets.root());
    const cache = &renderer.assets;

    // Hold one of each kind, exactly the way `world_renderer.resolveMaterial`
    // holds a base-colour map across the emissive map's load.
    const held_texture = cache.texture("assets/checker.png").?;
    const held_linear = cache.linearTexture("assets/checker.png").?;
    const held_mesh = cache.mesh("assets/cube.glb").?;
    const texture_view = held_texture.view;
    const texture_size = [2]u32{ held_texture.width, held_texture.height };
    const primitive_count = held_mesh.buffers.len;

    for (0..rehash_pressure) |index| {
        var name: [64]u8 = undefined;
        _ = cache.texture(try std.fmt.bufPrint(&name, "assets/fill{d}.png", .{index}));
        _ = cache.linearTexture(try std.fmt.bufPrint(&name, "assets/fill{d}.png", .{index}));
        _ = cache.mesh(try std.fmt.bufPrint(&name, "assets/fill{d}.glb", .{index}));
    }
    // The premise: those inserts really did grow the maps.
    try std.testing.expect(cache.textures.count() > rehash_pressure);
    try std.testing.expect(cache.meshes.count() > rehash_pressure);

    // Same address, same contents. With the values stored inline in the map,
    // the rehash moved them and every pointer above pointed at freed storage.
    try std.testing.expectEqual(held_texture, cache.texture("assets/checker.png").?);
    try std.testing.expectEqual(held_linear, cache.linearTexture("assets/checker.png").?);
    try std.testing.expectEqual(held_mesh, cache.mesh("assets/cube.glb").?);
    try std.testing.expectEqual(texture_view, held_texture.view);
    try std.testing.expectEqual(texture_size[0], held_texture.width);
    try std.testing.expectEqual(texture_size[1], held_texture.height);
    try std.testing.expectEqual(primitive_count, held_mesh.buffers.len);
    // The two colour spaces stay two distinct textures throughout.
    try std.testing.expect(held_texture.view != held_linear.view);
}

test "a cached tilemap pointer survives later tilemap inserts, and invalidate replaces it" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();

    try assets.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/held.map", .data = "0,1\n2,3\n" });
    for (0..rehash_pressure) |index| {
        var name: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&name, "assets/fill{d}.map", .{index});
        try assets.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "0,0\n" });
    }

    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(assets.root());
    const cache = &renderer.assets;

    const held = cache.tilemap("assets/held.map").?;
    const tiles = held.tiles.ptr;
    for (0..rehash_pressure) |index| {
        var name: [64]u8 = undefined;
        _ = cache.tilemap(try std.fmt.bufPrint(&name, "assets/fill{d}.map", .{index}));
    }
    try std.testing.expect(cache.tilemaps.count() > rehash_pressure);
    try std.testing.expectEqual(held, cache.tilemap("assets/held.map").?);
    try std.testing.expectEqual(tiles, held.tiles.ptr);
    try std.testing.expectEqual(@as(u32, 2), held.width);
    try std.testing.expectEqual(@as(i32, 3), held.at(1, 1));

    // Invalidation is the ONE thing that may move it: the entry is dropped and
    // the next lookup re-reads the (changed) file into a fresh box.
    try assets.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/held.map", .data = "7,8,9\n" });
    renderer.invalidateAsset("assets/held.map");
    const reloaded = cache.tilemap("assets/held.map").?;
    try std.testing.expectEqual(@as(u32, 3), reloaded.width);
    try std.testing.expectEqual(@as(i32, 9), reloaded.at(2, 0));
}

// ─── Import settings (docs/ASSETS.md) ────────────────────────────────────────

/// The cache the sidecar tests drive, with the asset root already pointed at
/// `dir`. Skips the whole test when there is no adapter.
const SidecarRig = struct {
    device: *headless.HeadlessDevice,
    renderer: world_renderer.WorldRenderer,

    fn init(root: []const u8) !SidecarRig {
        const device = try headless.sharedDevice();
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        renderer.setAssetRoot(root);
        return .{ .device = device, .renderer = renderer };
    }

    fn deinit(self: *SidecarRig) void {
        self.renderer.deinit();
    }
};

test "the import sidecar decides mipmaps, colour space and the sampler" {
    var assets = try AssetDir.init();
    defer assets.deinit();
    // One device for the whole story: every `HeadlessDevice.init` is a real
    // driver-level device, and a suite that opens dozens of them is how the
    // GPU tests start crashing inside the vendor DLL.
    var rig = try SidecarRig.init(assets.root());
    defer rig.deinit();
    const cache = &rig.renderer.assets;

    // Default: the whole chain. The fixture checker is 2 cells of 8 px = 16x16,
    // so that is log2(16) + 1 = 5 levels.
    const mipped = cache.texture("assets/checker.png").?;
    try std.testing.expectEqual(@as(u32, 16), mipped.width);
    try std.testing.expectEqual(@as(u32, 5), mipped.mip_levels);
    try std.testing.expectEqual(texture_mod.ColorSpace.srgb, mipped.space);
    try std.testing.expectEqual(texture_mod.Filter.linear, cache.filterFor("assets/checker.png"));

    // `mipmaps: false` is what a sprite sheet and pixel art want: a mip blends
    // neighbouring cells (or neighbouring pixels) into each other. Editing the
    // SIDECAR has to drop the ASSET, which is what this invalidate proves.
    try assets.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "assets/checker.png.import.json",
        .data = "{\"mipmaps\": false}\n",
    });
    rig.renderer.invalidateAsset("assets/checker.png.import.json");
    try std.testing.expectEqual(@as(u32, 1), cache.texture("assets/checker.png").?.mip_levels);

    // The base-colour slot asks for sRGB; the file says it holds numbers, and
    // the file wins — only the person who made it knows.
    try assets.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "assets/checker.png.import.json",
        .data = "{\"color_space\": \"linear\", \"filter\": \"nearest\"}\n",
    });
    rig.renderer.invalidateAsset("assets/checker.png.import.json");
    const forced = cache.texture("assets/checker.png").?;
    try std.testing.expectEqual(texture_mod.ColorSpace.linear, forced.space);
    try std.testing.expectEqual(texture_mod.Filter.nearest, cache.filterFor("assets/checker.png"));
    // ...and the mip chain is back, because this sidecar does not mention it.
    try std.testing.expectEqual(@as(u32, 5), forced.mip_levels);

    // A misspelt key is refused (and logged), and the texture loads with the
    // defaults rather than not loading at all.
    try assets.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "assets/checker.png.import.json",
        .data = "{\"mipmap\": false}\n",
    });
    rig.renderer.invalidateAsset("assets/checker.png.import.json");
    const recovered = cache.texture("assets/checker.png").?;
    try std.testing.expectEqual(@as(u32, 5), recovered.mip_levels);
    try std.testing.expectEqual(texture_mod.ColorSpace.srgb, recovered.space);

    // A file with no sidecar at all keeps every default.
    try std.testing.expectEqual(texture_mod.Filter.linear, cache.filterFor("assets/missing.png"));
}

// ─── A model's import settings (docs/ASSETS.md → "Import settings") ──────────

/// The box around every pixel that is not the clear colour: how big, and
/// which way round, a model came out.
const Silhouette = struct {
    drawn: usize,
    width: u32,
    height: u32,
};

fn silhouetteOf(pixels: []const u8, width: u32) Silhouette {
    const clear_r: u8 = @intFromFloat(@round(world_renderer.clear_color[0] * 255.0));
    var low_x: u32 = std.math.maxInt(u32);
    var low_y: u32 = std.math.maxInt(u32);
    var high_x: u32 = 0;
    var high_y: u32 = 0;
    var drawn: usize = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        if (pixels[index] == clear_r) continue;
        const pixel: u32 = @intCast(index / 4);
        const column = pixel % width;
        const row = pixel / width;
        low_x = @min(low_x, column);
        low_y = @min(low_y, row);
        high_x = @max(high_x, column);
        high_y = @max(high_y, row);
        drawn += 1;
    }
    if (drawn == 0) return .{ .drawn = 0, .width = 0, .height = 0 };
    return .{ .drawn = drawn, .width = high_x - low_x + 1, .height = high_y - low_y + 1 };
}

fn writeSidecar(assets: *AssetDir, asset: []const u8, json: []const u8) !void {
    var path: [128]u8 = undefined;
    const sidecar = try std.fmt.bufPrint(&path, "{s}.import.json", .{asset});
    try assets.tmp.dir.writeFile(std.testing.io, .{ .sub_path = sidecar, .data = json });
}

test "a model's sidecar scale reaches the picture, and editing it redraws on the next frame" {
    var assets = try AssetDir.init();
    defer assets.deinit();
    var rig = try SidecarRig.init(assets.root());
    defer rig.deinit();

    var world = try crateWorld("assets/cube.glb", "");
    defer world.deinit();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(0.9, 0.8, 2.2), math.vec3(0, 0, 0));
    const size: u32 = 96;
    const whole = try headless.renderToPixels(allocator, &rig.renderer, rig.device.instance, &world, camera.camera(), size, size, 0, null);
    defer allocator.free(whole);
    const full = silhouetteOf(whole, size);
    try std.testing.expect(full.drawn > size * size / 8);

    // Half the size, through the sidecar alone: the Transform never changed.
    try writeSidecar(&assets, "assets/cube.glb", "{\"scale\": 0.5}\n");
    rig.renderer.invalidateAsset("assets/cube.glb.import.json");
    const halved = try headless.renderToPixels(allocator, &rig.renderer, rig.device.instance, &world, camera.camera(), size, size, 0, null);
    defer allocator.free(halved);
    const half = silhouetteOf(halved, size);
    // A quarter of the area, give or take the perspective.
    try std.testing.expect(half.drawn * 10 < full.drawn * 4);
    try std.testing.expect(half.drawn * 10 > full.drawn * 1);
    // ...and the cached model says so in numbers: bounds of +-0.25.
    const box = rig.renderer.assets.mesh("assets/cube.glb").?.model.bounds().?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), box.max[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -0.25), box.min[0], 1e-5);

    // Deleting the key puts the picture back exactly as it was.
    try writeSidecar(&assets, "assets/cube.glb", "{}\n");
    rig.renderer.invalidateAsset("assets/cube.glb.import.json");
    const restored = try headless.renderToPixels(allocator, &rig.renderer, rig.device.instance, &world, camera.camera(), size, size, 0, null);
    defer allocator.free(restored);
    try reference_picture.expectSame(whole, restored);
}

test "up_axis z stands a Z-up model upright in the picture" {
    var assets = try AssetDir.init();
    defer assets.deinit();
    // A pillar 1.6 m long along the FILE's Z: lying down, seen from the side.
    const pillar = try fixtures.boxGlb(allocator, .{ 0.1, 0.1, 0.8 });
    defer allocator.free(pillar);
    try assets.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/pillar.glb", .data = pillar });
    var rig = try SidecarRig.init(assets.root());
    defer rig.deinit();

    var world = try crateWorld("assets/pillar.glb", "");
    defer world.deinit();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(4, 0.3, 0), math.vec3(0, 0, 0));
    const size: u32 = 96;
    const lying = try headless.renderToPixels(allocator, &rig.renderer, rig.device.instance, &world, camera.camera(), size, size, 0, null);
    defer allocator.free(lying);
    const flat = silhouetteOf(lying, size);
    try std.testing.expect(flat.width > flat.height * 2);

    try writeSidecar(&assets, "assets/pillar.glb", "{\"up_axis\": \"z\"}\n");
    rig.renderer.invalidateAsset("assets/pillar.glb.import.json");
    const standing = try headless.renderToPixels(allocator, &rig.renderer, rig.device.instance, &world, camera.camera(), size, size, 0, null);
    defer allocator.free(standing);
    const upright = silhouetteOf(standing, size);
    try std.testing.expect(upright.height > upright.width * 2);
    const box = rig.renderer.assets.mesh("assets/pillar.glb").?.model.bounds().?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), box.max[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), box.max[2], 1e-5);
}

test "merge draws a two-node file as one buffer, and the picture does not move" {
    var assets = try AssetDir.init();
    defer assets.deinit();
    var rig = try SidecarRig.init(assets.root());
    defer rig.deinit();

    var world = try crateWorld("assets/two_nodes.gltf", "red");
    defer world.deinit();
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(1, 1, 5), math.vec3(1, 0.5, 0));
    const size: u32 = 96;
    const separate = try headless.renderToPixels(allocator, &rig.renderer, rig.device.instance, &world, camera.camera(), size, size, 0, null);
    defer allocator.free(separate);
    try std.testing.expectEqual(@as(usize, 2), rig.renderer.assets.mesh("assets/two_nodes.gltf").?.buffers.len);

    try writeSidecar(&assets, "assets/two_nodes.gltf", "{\"merge\": true}\n");
    rig.renderer.invalidateAsset("assets/two_nodes.gltf.import.json");
    const merged = try headless.renderToPixels(allocator, &rig.renderer, rig.device.instance, &world, camera.camera(), size, size, 0, null);
    defer allocator.free(merged);
    const asset = rig.renderer.assets.mesh("assets/two_nodes.gltf").?;
    try std.testing.expectEqual(@as(usize, 1), asset.buffers.len);
    try std.testing.expectEqual(@as(usize, 1), asset.model.primitives.len);

    // Same triangles, same places: the silhouette is the same box, and the
    // pixel count agrees to within the edge pixels a re-rounded vertex moves.
    const before = silhouetteOf(separate, size);
    const after = silhouetteOf(merged, size);
    try std.testing.expect(before.drawn > 0);
    try std.testing.expectEqual(before.width, after.width);
    try std.testing.expectEqual(before.height, after.height);
    const difference = if (before.drawn > after.drawn) before.drawn - after.drawn else after.drawn - before.drawn;
    try std.testing.expect(difference * 100 <= before.drawn);
}

// ─── Materials as files (docs/ASSETS.md) ─────────────────────────────────────

const emerald_json =
    \\{"base_color": [0.05, 0.9, 0.2, 1], "unlit": true}
;
const broken_json =
    \\{"roughnes": 0.5}
;
const white_json =
    \\{"base_color": [1, 1, 1, 1], "unlit": true}
;
const red_json =
    \\{"base_color": [1, 0, 0, 1], "unlit": true}
;

test "an entity wearing a material FILE renders as if it carried the component" {
    var assets = try AssetDir.init();
    defer assets.deinit();
    try assets.tmp.dir.createDirPath(std.testing.io, "assets/materials");
    try assets.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "assets/materials/emerald.json",
        .data = emerald_json,
    });

    const device = try headless.sharedDevice();

    // The file, worn by naming it in `MeshRenderer.material`.
    var worn = try crateWorld("cube", "assets/materials/emerald.json");
    defer worn.deinit();
    const worn_pixels = try renderIn(device, &worn, assets.root());
    defer allocator.free(worn_pixels);

    // The same thing said inline.
    var inline_world = try crateWorld("cube", "");
    defer inline_world.deinit();
    const crate = inline_world.entitiesWith(components.MeshRenderer)[0];
    try inline_world.setComponent(crate, components.MaterialComponent, .{
        .base_color = math.vec4(0.05, 0.9, 0.2, 1),
        .unlit = true,
    });
    const inline_pixels = try renderIn(device, &inline_world, assets.root());
    defer allocator.free(inline_pixels);

    try expectSamePicture(worn_pixels, inline_pixels);
}

test "an inline Material wins over the file, and a broken file leaves the mesh drawable" {
    var assets = try AssetDir.init();
    defer assets.deinit();
    try assets.tmp.dir.createDirPath(std.testing.io, "assets/materials");
    try assets.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "assets/materials/emerald.json",
        .data = emerald_json,
    });
    const device = try headless.sharedDevice();

    // Inline red beside the file's green: the component is the more specific
    // authoring, so red is what draws.
    var world = try crateWorld("cube", "assets/materials/emerald.json");
    defer world.deinit();
    const crate = world.entitiesWith(components.MeshRenderer)[0];
    try world.setComponent(crate, components.MaterialComponent, .{
        .base_color = math.vec4(0.95, 0.05, 0.05, 1),
        .unlit = true,
    });
    const pixels = try renderIn(device, &world, assets.root());
    defer allocator.free(pixels);
    const counts = countPixels(pixels);
    try std.testing.expect(counts.red > 0);

    // A file that does not parse is logged once and the entity still draws —
    // with whatever it would have had without the file.
    try assets.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "assets/materials/broken.json",
        .data = broken_json,
    });
    var broken = try crateWorld("cube", "assets/materials/broken.json");
    defer broken.deinit();
    const broken_pixels = try renderIn(device, &broken, assets.root());
    defer allocator.free(broken_pixels);
    try std.testing.expect(countPixels(broken_pixels).drawn > 0);
}

test "editing a material file on disk changes the picture on the next frame" {
    var assets = try AssetDir.init();
    defer assets.deinit();
    try assets.tmp.dir.createDirPath(std.testing.io, "assets/materials");
    try assets.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "assets/materials/paint.json",
        .data = white_json,
    });

    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(assets.root());

    const white = renderer.assets.materialFile("assets/materials/paint.json").?;
    try std.testing.expectApproxEqAbs(@as(f32, 1), white.base_color[1], 0.001);

    try assets.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "assets/materials/paint.json",
        .data = red_json,
    });
    renderer.invalidateAsset("assets/materials/paint.json");
    const red = renderer.assets.materialFile("assets/materials/paint.json").?;
    try std.testing.expectApproxEqAbs(@as(f32, 0), red.base_color[1], 0.001);
}

/// Render `world` from the crate camera with the asset root pointed at `root`.
fn renderIn(device: *headless.HeadlessDevice, world: *const World, root: []const u8) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(root);
    const camera = world_renderer.EntityCamera.lookingAt(math.vec3(2, 2, 3), math.vec3(0, 0, 0));
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), 96, 96, 0, null);
}

/// Two renders that must agree channel for channel (a couple of units of
/// slack for the tone mapper's rounding).
fn expectSamePicture(left: []const u8, right: []const u8) !void {
    try std.testing.expectEqual(left.len, right.len);
    var worst: u32 = 0;
    for (left, right) |a, b| {
        const diff: u32 = if (a > b) a - b else b - a;
        if (diff > worst) worst = diff;
    }
    if (worst > 2) std.debug.print("material file vs inline: max channel diff {d}\n", .{worst});
    try std.testing.expect(worst <= 2);
}

// ─── Out of memory (every allocation, failed one at a time) ─────────────────

const cache_mod = @import("cache.zig");
const reference_picture = @import("../gpu/reference_picture.zig");

/// Every door into the cache once: two models (one merged by its sidecar,
/// so `applyImport` allocates too), a PNG in both colour spaces, a material
/// file, a tile map, a sidecar edit and the reload after it.
fn touchEverything(cache: *cache_mod.AssetCache) void {
    _ = cache.mesh("assets/cube.glb");
    _ = cache.mesh("assets/two_nodes.gltf");
    _ = cache.texture("assets/checker.png");
    _ = cache.linearTexture("assets/checker.png");
    _ = cache.materialFile("assets/materials/paint.json");
    _ = cache.tilemap("assets/level.map");
    _ = cache.filterFor("assets/checker.png");
    cache.invalidate("assets/two_nodes.gltf.import.json");
    _ = cache.mesh("assets/two_nodes.gltf");
}

test "every allocation the asset cache makes can fail without leaking a byte" {
    const device = try headless.sharedDevice();
    var assets = try AssetDir.init();
    defer assets.deinit();
    try assets.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/two_nodes.gltf.import.json", .data = "{\"merge\": true, \"scale\": 2}\n" });
    try assets.tmp.dir.createDirPath(std.testing.io, "assets/materials");
    try assets.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/materials/paint.json", .data = white_json });
    try assets.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "assets/level.map", .data = "0,1\n2,3\n" });
    // The material context (layout, samplers, fallbacks) a cache binds with.
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();

    // How many allocations one whole pass makes...
    const needed = blk: {
        var counting = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
        var cache = cache_mod.AssetCache.init(counting.allocator(), device.device, device.queue, renderer.assets.material);
        try cache.setRoot(assets.root());
        touchEverything(&cache);
        // The premise: the pass really loaded all of it.
        try std.testing.expect(cache.mesh("assets/cube.glb") != null);
        try std.testing.expectEqual(@as(usize, 1), cache.mesh("assets/two_nodes.gltf").?.buffers.len);
        cache.deinit();
        try std.testing.expectEqual(counting.allocated_bytes, counting.freed_bytes);
        break :blk counting.alloc_index;
    };
    try std.testing.expect(needed > 100);

    // ...and then that pass again with each one of them failing. The cache
    // answers "not loaded" (null) by design — nothing may fail a frame — so
    // the test is not whether it errors but whether it gives back every byte.
    for (0..needed) |fail_index| {
        var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = fail_index });
        {
            var cache = cache_mod.AssetCache.init(failing.allocator(), device.device, device.queue, renderer.assets.material);
            defer cache.deinit();
            cache.setRoot(assets.root()) catch continue;
            touchEverything(&cache);
        }
        if (failing.allocated_bytes == failing.freed_bytes) continue;
        std.debug.print("allocation {d} of {d} failed and {d} bytes leaked; the failed allocation was made at:\n{f}\n", .{
            fail_index,
            needed,
            failing.allocated_bytes - failing.freed_bytes,
            std.debug.FormatStackTrace{ .stack_trace = failing.getStackTrace() },
        });
        return error.MemoryLeakDetected;
    }
}
