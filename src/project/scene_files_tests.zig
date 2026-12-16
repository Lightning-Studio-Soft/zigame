//! Tests for `scene_files`: which fields name a scene, rewriting them only
//! where they name the old one, refusing a name a field cannot hold, and the
//! rule for a new scene's path.
const std = @import("std");
const scene_files = @import("scene_files.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Every kind of reference, twice over, plus look-alikes that are not.
const scene =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Door","parent":null,"components":{"SceneLoader":{"scene":"scenes/old.json"},"Trigger":{"reactions":[
    \\  {"on":"enter","do":"load_scene","target":"scenes/old.json","value":"additive"},
    \\  {"on":"enter","do":"play_sound","target":"scenes/old.json"},
    \\  {"on":"exit","do":"load_scene","target":"scenes/other.json"}]}}},
    \\{"id":1,"name":"Game","parent":null,"components":{
    \\  "SubScenes":{"scenes":[{"path":"scenes/old.json"},{"path":"scenes/other.json"}]},
    \\  "Screens":{"screens":[{"name":"old","path":""},{"name":"hud","path":"ui/hud.json"}]}}},
    \\{"id":2,"name":"Button","parent":null,"components":{"Button":{"reactions":[{"on":"click","do":"load_scene","target":"scenes\\old.json"}]}}}
    \\]}
;

fn load(registry: *registry_mod.ComponentRegistry, world: *world_mod.World) !void {
    try components.registerBuiltins(registry);
    try serialization.worldFromJson(allocator, world, registry, scene);
}

test "the loader, the list, and the load_scene rows name a scene; a sound row with the same text does not" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    try load(&registry, &world);
    // Loader, two load_scene rows (one spelled with a back slash), a SubScenes row.
    try expectEqual(@as(usize, 4), scene_files.countReferences(&world, &registry, "scenes/old.json"));
    try expectEqual(@as(usize, 2), scene_files.countReferences(&world, &registry, "scenes/other.json"));
    // A Screens row with no path means ui/<name>.json.
    try expectEqual(@as(usize, 1), scene_files.countReferences(&world, &registry, "ui/old.json"));
    try expectEqual(@as(usize, 1), scene_files.countReferences(&world, &registry, "ui/hud.json"));
}

test "a rewrite changes exactly the references, and an empty screen path is written out" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    try load(&registry, &world);
    try expectEqual(@as(usize, 4), try scene_files.rewriteWorld(&world, &registry, "scenes/old.json", "scenes/new.json"));
    try expectEqual(@as(usize, 0), scene_files.countReferences(&world, &registry, "scenes/old.json"));
    try expectEqual(@as(usize, 4), scene_files.countReferences(&world, &registry, "scenes/new.json"));
    const json = try serialization.worldToJson(allocator, &world, &registry);
    defer allocator.free(json);
    // The sound row still plays what it played.
    try expectEqual(@as(usize, 1), std.mem.count(u8, json, "scenes/old.json"));

    try expectEqual(@as(usize, 1), try scene_files.rewriteWorld(&world, &registry, "ui/old.json", "ui/menu.json"));
    const screens = components.screens_mod.find(&world).?;
    try expectEqualStrings("ui/menu.json", screens.rows()[0].getPath());
    try expectEqualStrings("old", screens.rows()[0].getName());
}

test "a new name no field can hold is refused and nothing changes" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    try load(&registry, &world);
    // 48 bytes: one past a reaction row's target.
    const long = "scenes/a_scene_name_just_too_long_for_a_row.json";
    try expectEqual(@as(usize, 48), long.len);
    try std.testing.expectError(error.PathTooLong, scene_files.rewriteWorld(&world, &registry, "scenes/old.json", long));
    try expectEqual(@as(usize, 4), scene_files.countReferences(&world, &registry, "scenes/old.json"));
}

test "a new scene's path: scenes/, .json, forward slashes, no escape, room in a row" {
    try expect(scene_files.isScenePath("scenes/level3.json"));
    try expect(scene_files.isScenePath("scenes/world/level3.json"));
    try expect(!scene_files.isScenePath("scenes/.json"));
    try expect(!scene_files.isScenePath("ui/title.json"));
    try expect(!scene_files.isScenePath("scenes/level3.txt"));
    try expect(!scene_files.isScenePath("scenes/../escape.json"));
    try expect(!scene_files.isScenePath("scenes\\level3.json"));
    try expect(!scene_files.isScenePath("/scenes/level3.json"));
    try expect(!scene_files.isScenePath("scenes/a_scene_name_just_too_long_for_a_row.json"));
}

test "an empty scene is the canonical empty document" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const json = try scene_files.emptySceneJson(allocator, &registry);
    defer allocator.free(json);
    try expectEqualStrings("{\n  \"zigame_scene\": 1,\n  \"entities\": []\n}\n", json);
}
