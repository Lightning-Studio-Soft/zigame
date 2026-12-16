//! Tests for `Levels`: the level list on the start scene, round-tripped
//! through the scene JSON, found by the lowest id, and the targets a
//! `start_level` row names resolved against it.
const std = @import("std");
const levels = @import("levels.zig");
const components = @import("mod.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const serialization = @import("../scene/serialization.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "the defaults list no level, unlock in order and name the usual screens" {
    const value = levels.Levels{};
    try expectEqual(@as(usize, 0), value.rows().len);
    try expectEqual(levels.Unlock.in_order, value.unlock);
    try expectEqualStrings("title", value.getMenuScreen());
    try expectEqualStrings("hud", value.getHudScreen());
    try expectEqualStrings("level_complete", value.getCompleteScreen());
    try expectEqualStrings("", value.getFinishedScreen());
    try expectEqualStrings("", value.getScoreVariable());
    // Two row tables: the levels, and the reactions every behaviour has.
    try expect(levels.meta.rowTable("levels") != null);
    try expect(levels.meta.rowTable("reactions") != null);
    try expect(levels.meta.description.len > 0);
}

test "a target is a name, a number from 1, or the scene file" {
    var value = levels.Levels{};
    try expect(value.add("Meadow", "scenes/level1.json"));
    try expect(value.add("Canyon", "scenes/level2.json"));
    try expect(value.add("3", "scenes/level3.json"));
    try expectEqual(@as(?usize, 0), value.find("Meadow"));
    try expectEqual(@as(?usize, 1), value.find("2"));
    // A name wins over a number: the level CALLED "3" is the third here too,
    // but a level named "1" would win over the first row.
    try expectEqual(@as(?usize, 2), value.find("3"));
    try expectEqual(@as(?usize, 1), value.find("scenes/level2.json"));
    try expectEqual(@as(?usize, null), value.find("4"));
    try expectEqual(@as(?usize, null), value.find("0"));
    try expectEqual(@as(?usize, null), value.find("Desert"));
    try expectEqual(@as(?usize, null), value.find(""));
    try expect(levels.isTargetWord("next"));
    try expect(levels.isTargetWord("current"));
    try expect(levels.isTargetWord(""));
    try expect(!levels.isTargetWord("Meadow"));
}

test "the last level's completion shows the finished screen when there is one" {
    var value = levels.Levels{};
    _ = value.add("One", "scenes/one.json");
    _ = value.add("Two", "scenes/two.json");
    try expectEqualStrings("level_complete", value.screenAfter(0));
    try expectEqualStrings("level_complete", value.screenAfter(1));
    value.setFinishedScreen("the_end");
    try expectEqualStrings("level_complete", value.screenAfter(0));
    try expectEqualStrings("the_end", value.screenAfter(1));
}

test "a scene file's list round-trips, and a row longer than the room is refused" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    const text =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Game","parent":null,"components":{"Levels":{
        \\  "levels":[{"name":"Meadow","scene":"scenes/level1.json"},{"name":"Canyon","scene":"scenes/level2.json"}],
        \\  "unlock":"all","score_variable":"coins","finished_screen":"the_end",
        \\  "reactions":[{"on":"custom","event":"level_started","do":"set_variable","target":"coins","value":"0"}]}}}]}
    ;
    try serialization.worldFromJson(allocator, &world, &registry, text);
    const list = levels.find(&world).?;
    try expectEqual(@as(usize, 2), list.rows().len);
    try expectEqualStrings("Canyon", list.rows()[1].getName());
    try expectEqualStrings("scenes/level2.json", list.rows()[1].getScene());
    try expectEqual(levels.Unlock.all, list.unlock);
    try expectEqualStrings("coins", list.getScoreVariable());
    try expectEqualStrings("the_end", list.getFinishedScreen());
    // An omitted screen keeps its default.
    try expectEqualStrings("title", list.getMenuScreen());
    try expectEqual(@as(u8, 1), list.reaction_count);

    const saved = try serialization.worldToJson(allocator, &world, &registry);
    defer allocator.free(saved);
    var again = world_mod.World.init(allocator);
    defer again.deinit();
    try serialization.worldFromJson(allocator, &again, &registry, saved);
    const resaved = try serialization.worldToJson(allocator, &again, &registry);
    defer allocator.free(resaved);
    try expectEqualStrings(saved, resaved);

    // 64 bytes: one more than a row's scene holds.
    const long_path = "scenes/" ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++ ".json";
    const too_long = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Game\",\"parent\":null,\"components\":{\"Levels\":{\"levels\":[{\"name\":\"x\",\"scene\":\"" ++ long_path ++ "\"}]}}}]}";
    try std.testing.expectError(error.InvalidValue, serialization.worldFromJson(allocator, &world, &registry, too_long));
}

test "the lowest id's list is the game's" {
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    const lowest = try world.createEntity();
    const higher = try world.createEntity();
    var wrong = levels.Levels{};
    _ = wrong.add("Wrong", "scenes/wrong.json");
    var right = levels.Levels{};
    _ = right.add("Right", "scenes/right.json");
    try world.setComponent(higher, levels.Levels, wrong);
    try world.setComponent(lowest, levels.Levels, right);
    try expectEqualStrings("Right", levels.find(&world).?.rows()[0].getName());
    try expectEqual(@as(?world_mod.Entity, lowest), levels.owner(&world));
}
