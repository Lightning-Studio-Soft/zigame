//! `harness/land_scene.zig`: the land loads with its ground named and its
//! growth ruled, and its map is the size it was asked for and the same twice.
const std = @import("std");
const land_scene = @import("land_scene.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "the land loads: a ground eight kilometres across, three things growing on it, and a camera that flies" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    try serialization.worldFromJson(allocator, &world, &registry, land_scene.scene_source);
    const land = world.entitiesWith(components.Terrain)[0];
    const terrain = world.getComponent(land, components.Terrain).?;
    try expectEqual(8192, terrain.size);
    try expectEqualStrings(land_scene.map_path["assets/".len..], terrain.getHeightmap());
    const growth = world.getComponent(land, components.TerrainScatter).?;
    try expectEqual(3, growth.used().len);
    for (growth.used()) |*rule| try expect(rule.density > 0 and rule.draw_distance >= 100);
    const camera = world.entitiesWith(components.ScriptComponent)[0];
    try expectEqualStrings(land_scene.script_path, world.getComponent(camera, components.ScriptComponent).?.getPath());
}

test "the land is written into a project, its ground the same every time" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const side = 129;
    const bytes = try land_scene.writeProject(std.testing.io, allocator, root, .{ .side = side });
    try expectEqual(side * side * 2 + land_scene.scene_source.len + land_scene.script_source.len, bytes);
    const map = try tmp.dir.readFileAlloc(std.testing.io, land_scene.map_path, allocator, .limited(1 << 20));
    defer allocator.free(map);
    const again = try land_scene.samples(std.testing.io, allocator, side);
    defer allocator.free(again);
    var highest: u16 = 0;
    for (again, 0..) |sample, index| {
        try expectEqual(sample, std.mem.readInt(u16, map[index * 2 ..][0..2], .little));
        highest = @max(highest, sample);
    }
    // There are hills on it.
    try expect(highest > 20_000);
}
