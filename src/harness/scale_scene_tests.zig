//! `harness/scale_scene.zig`: the generated project Phase 18's targets are
//! measured on holds exactly what its spec names, loads as a scene, and is the
//! same bytes on every machine — which is what lets CI gate its counts.
const std = @import("std");
const scale_scene = @import("scale_scene.zig");
const png = @import("../image/png.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");

const allocator = std.testing.allocator;

test "the scale scene holds exactly the entities its spec names, and loads" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    const spec: scale_scene.Spec = .{};
    const json = try scale_scene.sceneJson(allocator, spec, 0);
    defer allocator.free(json);

    var world = world_mod.World.init(allocator);
    defer world.deinit();
    try serialization.worldFromJson(allocator, &world, &registry, json);

    try std.testing.expectEqual(@as(usize, 10_502), world.entityCount());
    try std.testing.expectEqual(scale_scene.entityCount(spec), @as(u32, @intCast(world.entityCount())));
    try std.testing.expectEqual(@as(usize, 500), world.entitiesWith(components.ScriptComponent).len);
    try std.testing.expectEqual(@as(usize, 10_500), world.entitiesWith(components.MeshRenderer).len);
    try std.testing.expectEqual(@as(usize, 1), world.entitiesWith(components.CameraComponent).len);
    // Every script names the one the fixture writes.
    for (world.entitiesWith(components.ScriptComponent)) |entity| {
        try std.testing.expectEqualStrings(scale_scene.script_path, world.getComponent(entity, components.ScriptComponent).?.getPath());
    }
}

test "the same spec writes the same bytes" {
    const spec: scale_scene.Spec = .{ .static = 300, .scripted = 30 };
    const first = try scale_scene.sceneJson(allocator, spec, 3);
    defer allocator.free(first);
    const second = try scale_scene.sceneJson(allocator, spec, 3);
    defer allocator.free(second);
    try std.testing.expectEqualStrings(first, second);
    // With textures the cubes wear them; without, the built-in colours.
    try std.testing.expect(std.mem.indexOf(u8, first, "assets/scale/tex_02.png") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "assets/scale/tex_03.png") == null);
    const plain = try scale_scene.sceneJson(allocator, spec, 0);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "assets/scale/") == null);
}

test "a texture is 1024 square of noise that does not compress, the same every time" {
    const bytes = try scale_scene.texturePng(allocator, 3);
    defer allocator.free(bytes);
    const again = try scale_scene.texturePng(allocator, 3);
    defer allocator.free(again);
    try std.testing.expectEqualSlices(u8, bytes, again);
    const other = try scale_scene.texturePng(allocator, 4);
    defer allocator.free(other);
    try std.testing.expect(!std.mem.eql(u8, bytes, other));

    // Noise weighs what its pixels do: the file is at least its RGB bytes.
    const pixels = scale_scene.texture_size * scale_scene.texture_size;
    try std.testing.expect(bytes.len >= pixels * 3);
    var image = try png.decode(allocator, bytes);
    defer image.deinit(allocator);
    try std.testing.expectEqual(scale_scene.texture_size, image.width);
    try std.testing.expectEqual(scale_scene.texture_size, image.height);
    try std.testing.expectEqual(@as(u8, 255), image.rgba[3]);
}

test "a project is written to the weight it was asked for, and its scene wears every texture" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = buffer[0..length];

    // Just over one texture's worth: two textures, on disk at least that much.
    const asked: u64 = 3_700_000;
    const written = try scale_scene.writeProject(std.testing.io, allocator, root, .{ .static = 40, .scripted = 4, .asset_bytes = asked });
    try std.testing.expectEqual(@as(u32, 44 + scale_scene.fixed_entities), written.entities);
    try std.testing.expectEqual(@as(u32, 2), written.textures);
    try std.testing.expect(written.bytes >= asked);

    const scene = try tmp.dir.readFileAlloc(std.testing.io, scale_scene.scene_path, allocator, .limited(1 << 20));
    defer allocator.free(scene);
    try std.testing.expect(std.mem.indexOf(u8, scene, "assets/scale/tex_01.png") != null);
    try std.testing.expect(std.mem.indexOf(u8, scene, "assets/scale/tex_02.png") == null);
    const script = try tmp.dir.readFileAlloc(std.testing.io, scale_scene.script_path, allocator, .limited(1 << 16));
    defer allocator.free(script);
    try std.testing.expectEqualStrings(scale_scene.script_source, script);
}
