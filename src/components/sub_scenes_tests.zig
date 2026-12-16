//! Tests for `SubScenes`: a row table of paths, round-tripped through the
//! scene JSON, found by the lowest id like every other per-scene singleton.
const std = @import("std");
const sub_scenes = @import("sub_scenes.zig");
const components = @import("mod.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const serialization = @import("../scene/serialization.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "the defaults list nothing and the only descriptor is the row table" {
    const value = sub_scenes.SubScenes{};
    try expectEqual(@as(usize, 0), value.rows().len);
    try expectEqual(@as(usize, 0), sub_scenes.fields.len);
    try expect(sub_scenes.meta.rowTable("scenes") != null);
    try expect(sub_scenes.meta.description.len > 0);
}

test "a scene file's list round-trips, and a row longer than the room is refused" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    const text =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Game","parent":null,"components":{"SubScenes":{"scenes":[{"path":"scenes/level1.json"},{"path":"scenes/sky.json"}]}}}]}
    ;
    try serialization.worldFromJson(allocator, &world, &registry, text);
    const list = sub_scenes.find(&world).?;
    try expectEqual(@as(usize, 2), list.rows().len);
    try expectEqualStrings("scenes/sky.json", list.rows()[1].getPath());
    const saved = try serialization.worldToJson(allocator, &world, &registry);
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "\"path\": \"scenes/level1.json\"") != null);

    // 64 bytes: one more than a row holds.
    const long_path = "scenes/" ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++ ".json";
    const too_long = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Game\",\"parent\":null,\"components\":{\"SubScenes\":{\"scenes\":[{\"path\":\"" ++ long_path ++ "\"}]}}}]}";
    try std.testing.expectError(error.InvalidValue, serialization.worldFromJson(allocator, &world, &registry, too_long));
}

test "the lowest id's list is the one a session reads" {
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    const lowest = try world.createEntity();
    const higher = try world.createEntity();
    var wrong = sub_scenes.SubScenes{ .scene_count = 1 };
    wrong.scenes[0].setPath("scenes/wrong.json");
    var right = sub_scenes.SubScenes{ .scene_count = 1 };
    right.scenes[0].setPath("scenes/right.json");
    // Added in the other order, so store order is not what decides.
    try world.setComponent(higher, sub_scenes.SubScenes, wrong);
    try world.setComponent(lowest, sub_scenes.SubScenes, right);
    try expectEqualStrings("scenes/right.json", sub_scenes.find(&world).?.rows()[0].getPath());
}
