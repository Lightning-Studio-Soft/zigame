//! `scene_merge.merge` on scene texts written here: disjoint edits both kept,
//! an id both sides added renumbered on the lane's side with its references,
//! a field both changed as a conflict and each choice, removals against
//! changes, taking only some entities, and what goes back to a text merge.
const std = @import("std");
const scene_merge = @import("scene_merge.zig");
const serialization = @import("../scene/serialization.zig");
const components = @import("../components/mod.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const World = serialization.World;
const Entity = serialization.Entity;
const ComponentRegistry = serialization.ComponentRegistry;

const path = "scenes/main.json";

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    registry: ComponentRegistry,

    fn init(self: *Fixture) !void {
        self.arena_state = .init(testing.allocator);
        self.registry = .init(testing.allocator);
        try components.registerBuiltins(&self.registry);
    }
    fn deinit(self: *Fixture) void {
        self.registry.deinit();
        self.arena_state.deinit();
    }
    fn arena(self: *Fixture) std.mem.Allocator {
        return self.arena_state.allocator();
    }
    fn merge(self: *Fixture, base: ?[]const u8, lane: []const u8, main: []const u8, options: scene_merge.Options) !scene_merge.Result {
        return scene_merge.merge(self.arena(), &self.registry, base, lane, main, options);
    }
    /// The merged text loaded back with the real loader.
    fn load(self: *Fixture, text: []const u8) !World {
        var world = World.init(self.arena());
        try serialization.worldFromJson(self.arena(), &world, &self.registry, text);
        return world;
    }
    /// One field as the file spells it ("" when the entity or component is not there).
    fn field(self: *Fixture, world: *const World, id: Entity, component: []const u8, name: []const u8) ![]const u8 {
        const meta = self.registry.getMetaByName(component) orelse return error.NoSuchComponent;
        const ptr = world.getComponentByMeta(id, meta) orelse return "";
        const descriptor = meta.field(name) orelse return error.NoSuchField;
        var out: std.Io.Writer.Allocating = .init(self.arena());
        var json: serialization.Stringify = .{ .writer = &out.writer };
        try serialization.writeField(&json, descriptor, ptr);
        return out.written();
    }
};

const base_scene =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}},
    \\{"id":1,"name":"Cube","parent":null,"components":{"Transform":{"position":[0,0,0]}}}]}
;

test "scene merge: disjoint edits on both sides are both kept, and an id both added is renumbered on the lane's side" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const lane =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}},
        \\{"id":1,"name":"Cube","parent":null,"components":{"Transform":{"position":[1,0,0]}}},
        \\{"id":2,"name":"Enemy","parent":1,"components":{"Transform":{"position":[0,1,0]}}}]}
    ;
    const main =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,4,9]}}},
        \\{"id":1,"name":"Cube","parent":null,"components":{"Transform":{"position":[0,0,0]}}},
        \\{"id":2,"name":"Lamp","parent":null,"components":{"Transform":{"position":[3,3,3]}}}]}
    ;
    const result = try f.merge(base_scene, lane, main, .{ .path = path });
    try expect(result.fallback == null);
    try expectEqual(@as(usize, 0), result.conflicts.len);
    try expectEqual(@as(usize, 1), result.renumbered.len);
    try expectEqual(@as(Entity, 2), result.renumbered[0].from);
    try expectEqual(@as(Entity, 3), result.renumbered[0].to);
    try expectEqualStrings("Enemy", result.renumbered[0].name);
    try expectEqual(@as(u32, 1), result.added);
    try expectEqual(@as(u32, 1), result.changed);

    var world = try f.load(result.text.?);
    try expectEqualStrings("[0, 4, 9]", try f.field(&world, 0, "Transform", "position"));
    try expectEqualStrings("[1, 0, 0]", try f.field(&world, 1, "Transform", "position"));
    try expectEqualStrings("Lamp", world.getName(2).?);
    try expectEqualStrings("Enemy", world.getName(3).?);
    try expectEqual(@as(?Entity, 1), world.getParent(3));
    try expectEqualStrings("[0, 1, 0]", try f.field(&world, 3, "Transform", "position"));
}

test "scene merge: a renumbered entity's children and references follow it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const lane =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}},
        \\{"id":1,"name":"Cube","parent":null,"components":{"Joint":{"target":3}}},
        \\{"id":2,"name":"Anchor","parent":null,"components":{"Transform":{"position":[0,5,0]}}},
        \\{"id":3,"name":"Rope","parent":2,"components":{"Joint":{"target":2}}}]}
    ;
    const main =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}},
        \\{"id":1,"name":"Cube","parent":null,"components":{"Transform":{"position":[0,0,0]}}},
        \\{"id":2,"name":"Lamp","parent":null,"components":{}},
        \\{"id":3,"name":"Rock","parent":null,"components":{"Joint":{"target":2}}}]}
    ;
    const result = try f.merge(base_scene, lane, main, .{ .path = path });
    try expectEqual(@as(usize, 0), result.conflicts.len);
    try expectEqual(@as(usize, 2), result.renumbered.len);
    var world = try f.load(result.text.?);
    // The lane's 2 and 3 are 4 and 5 now, in that order.
    try expectEqualStrings("Anchor", world.getName(4).?);
    try expectEqualStrings("Rope", world.getName(5).?);
    try expectEqual(@as(?Entity, 4), world.getParent(5));
    try expectEqualStrings("4", try f.field(&world, 5, "Joint", "target"));
    // The Cube's new Joint points at the lane's Rope, renumbered.
    try expectEqualStrings("5", try f.field(&world, 1, "Joint", "target"));
    // The main copy's own references are its own.
    try expectEqualStrings("2", try f.field(&world, 3, "Joint", "target"));
    try expectEqualStrings("Lamp", world.getName(2).?);
}

test "scene merge: a field both sides changed to different values is a conflict, and each choice takes its side" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const lane =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}},
        \\{"id":1,"name":"Cube","parent":null,"components":{"Transform":{"position":[1,0,0]}}}]}
    ;
    const main =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}},
        \\{"id":1,"name":"Cube","parent":null,"components":{"Transform":{"position":[2,0,0]}}}]}
    ;
    const open = try f.merge(base_scene, lane, main, .{ .path = path });
    try expect(open.text == null);
    try expectEqual(@as(usize, 1), open.conflicts.len);
    const conflict = open.conflicts[0];
    try expectEqualStrings("scenes/main.json#1.Transform.position", conflict.item);
    try expectEqualStrings("Cube", conflict.name);
    try expectEqualStrings("Transform", conflict.component);
    try expectEqualStrings("position", conflict.field);
    try expectEqualStrings("[1, 0, 0]", conflict.lane.?);
    try expectEqualStrings("[2, 0, 0]", conflict.main.?);
    try expectEqualStrings("[0, 0, 0]", conflict.base.?);
    try expect(conflict.chosen == null);
    try expectEqual(@as(usize, 1), open.open());

    const take_lane = try f.merge(base_scene, lane, main, .{ .path = path, .choices = .{ .all = .lane } });
    var lane_world = try f.load(take_lane.text.?);
    try expectEqualStrings("[1, 0, 0]", try f.field(&lane_world, 1, "Transform", "position"));
    try expectEqual(scene_merge.Side.lane, take_lane.conflicts[0].chosen.?);

    const take_main = try f.merge(base_scene, lane, main, .{ .path = path, .choices = .{ .all = .main } });
    var main_world = try f.load(take_main.text.?);
    try expectEqualStrings("[2, 0, 0]", try f.field(&main_world, 1, "Transform", "position"));

    // One item's own choice wins over the one for all, and an entity's covers its fields.
    const per_item = try f.merge(base_scene, lane, main, .{ .path = path, .choices = .{ .all = .main, .items = &.{.{ .item = "scenes/main.json#1", .take = .lane }} } });
    var item_world = try f.load(per_item.text.?);
    try expectEqualStrings("[1, 0, 0]", try f.field(&item_world, 1, "Transform", "position"));
}

test "scene merge: the same change on both sides is no conflict" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const both =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}},
        \\{"id":1,"name":"Box","parent":null,"components":{"Transform":{"position":[5,0,0]}}}]}
    ;
    const result = try f.merge(base_scene, both, both, .{ .path = path });
    try expectEqual(@as(usize, 0), result.conflicts.len);
    var world = try f.load(result.text.?);
    try expectEqualStrings("Box", world.getName(1).?);
    try expectEqualStrings("[5, 0, 0]", try f.field(&world, 1, "Transform", "position"));
}

test "scene merge: an entity the lane removed goes, unless the main copy changed it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const lane =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}}]}
    ;
    const main_untouched =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,3,6]}}},
        \\{"id":1,"name":"Cube","parent":null,"components":{"Transform":{"position":[0,0,0]}}}]}
    ;
    const gone = try f.merge(base_scene, lane, main_untouched, .{ .path = path });
    try expectEqual(@as(usize, 0), gone.conflicts.len);
    try expectEqual(@as(u32, 1), gone.removed);
    var gone_world = try f.load(gone.text.?);
    try expect(!gone_world.isAlive(1));
    try expectEqualStrings("[0, 3, 6]", try f.field(&gone_world, 0, "Transform", "position"));

    const main_changed =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}},
        \\{"id":1,"name":"Cube","parent":null,"components":{"Transform":{"position":[0,9,0]}}}]}
    ;
    const open = try f.merge(base_scene, lane, main_changed, .{ .path = path });
    try expectEqual(@as(usize, 1), open.conflicts.len);
    try expectEqualStrings("scenes/main.json#1", open.conflicts[0].item);
    try expect(open.conflicts[0].lane == null);

    const removed = try f.merge(base_scene, lane, main_changed, .{ .path = path, .choices = .{ .all = .lane } });
    var removed_world = try f.load(removed.text.?);
    try expect(!removed_world.isAlive(1));
    const kept = try f.merge(base_scene, lane, main_changed, .{ .path = path, .choices = .{ .all = .main } });
    var kept_world = try f.load(kept.text.?);
    try expectEqualStrings("[0, 9, 0]", try f.field(&kept_world, 1, "Transform", "position"));
}

test "scene merge: only the entities asked for are taken from the lane" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const lane =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}},
        \\{"id":1,"name":"Cube","parent":null,"components":{"Transform":{"position":[7,0,0]}}},
        \\{"id":2,"name":"Enemy","parent":null,"components":{}},
        \\{"id":3,"name":"Trees","parent":null,"components":{}},
        \\{"id":4,"name":"Oak","parent":3,"components":{}}]}
    ;
    const result = try f.merge(base_scene, lane, base_scene, .{ .path = path, .only = &.{3} });
    try expectEqual(@as(usize, 0), result.conflicts.len);
    var world = try f.load(result.text.?);
    try expect(!world.isAlive(2));
    try expectEqualStrings("Trees", world.getName(3).?);
    // What the lane added under a taken entity comes with it.
    try expectEqualStrings("Oak", world.getName(4).?);
    try expectEqual(@as(?Entity, 3), world.getParent(4));
    try expectEqualStrings("[0, 0, 0]", try f.field(&world, 1, "Transform", "position"));
}

test "scene merge: the lane's new child lands beside its lane sibling, so an ordered list stays by id" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const base =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Group","parent":null,"components":{}},
        \\{"id":1,"name":"A","parent":0,"components":{}},
        \\{"id":3,"name":"C","parent":0,"components":{}}]}
    ;
    const lane =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Group","parent":null,"components":{}},
        \\{"id":1,"name":"A","parent":0,"components":{}},
        \\{"id":2,"name":"B","parent":0,"components":{}},
        \\{"id":3,"name":"C","parent":0,"components":{}}]}
    ;
    const main =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Group","parent":null,"components":{}},
        \\{"id":1,"name":"A2","parent":0,"components":{}},
        \\{"id":3,"name":"C","parent":0,"components":{}}]}
    ;
    const result = try f.merge(base, lane, main, .{ .path = path });
    var world = try f.load(result.text.?);
    try expectEqualSlices(&.{ 1, 2, 3 }, world.getChildren(0).?);
    try expectEqualStrings("A2", world.getName(1).?);
    // No "children" list: the order is the ids'.
    try expect(std.mem.indexOf(u8, result.text.?, "\"children\"") == null);
}

test "scene merge: the lane's reorder is taken when the main copy kept the order" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const base =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Group","parent":null,"components":{}},
        \\{"id":1,"name":"A","parent":0,"components":{}},
        \\{"id":2,"name":"B","parent":0,"components":{}},
        \\{"id":3,"name":"C","parent":0,"components":{}}]}
    ;
    const lane =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Group","parent":null,"children":[3,1,2],"components":{}},
        \\{"id":1,"name":"A","parent":0,"components":{}},
        \\{"id":2,"name":"B","parent":0,"components":{}},
        \\{"id":3,"name":"C","parent":0,"components":{}}]}
    ;
    const main =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Group","parent":null,"components":{}},
        \\{"id":1,"name":"A","parent":0,"components":{}},
        \\{"id":2,"name":"Bee","parent":0,"components":{}},
        \\{"id":3,"name":"C","parent":0,"components":{}}]}
    ;
    const result = try f.merge(base, lane, main, .{ .path = path });
    var world = try f.load(result.text.?);
    try expectEqualSlices(&.{ 3, 1, 2 }, world.getChildren(0).?);
    try expectEqualStrings("Bee", world.getName(2).?);
}

test "scene merge: a scene a side cannot load goes back to a text merge" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const broken = try f.merge(base_scene, "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"components\":{\"Nope\":{}}}]}", base_scene, .{ .path = path });
    try expect(broken.fallback != null);
}

test "scene merge: a scene nobody changed comes out as the engine wrote it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const text = @embedFile("../templates/empty/scenes/main.json");
    const result = try f.merge(text, text, text, .{ .path = path });
    try expect(result.fallback == null);
    try expectEqualStrings(text, result.text.?);
}

test "scene merge: an entity both sides added alike is one entity, not renumbered (an earlier merge brought it over)" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const coin =
        \\{"id":2,"name":"Coin","parent":null,"components":{"Transform":{"position":[0,1,0]}}}
    ;
    const lane = "{\"zigame_scene\":1,\"entities\":[" ++
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}},
        \\{"id":1,"name":"Cube","parent":null,"components":{"Transform":{"position":[0,0,0]}}},
    ++ coin ++ "," ++
        \\{"id":3,"name":"Enemy","parent":null,"components":{"Transform":{}}}]}
    ;
    // The main copy took only the coin earlier, written by the engine.
    var main_world = try f.load("{\"zigame_scene\":1,\"entities\":[" ++
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}},
        \\{"id":1,"name":"Cube","parent":null,"components":{"Transform":{"position":[0,0,0]}}},
    ++ coin ++ "]}");
    const main = try serialization.worldToJson(f.arena(), &main_world, &f.registry);
    const result = try f.merge(base_scene, lane, main, .{ .path = path });
    try expectEqual(@as(usize, 0), result.renumbered.len);
    try expectEqual(@as(usize, 0), result.conflicts.len);
    var world = try f.load(result.text.?);
    try expectEqualStrings("Coin", world.getName(2).?);
    try expectEqualStrings("Enemy", world.getName(3).?);
    try expect(!world.isAlive(4));
}

test "choices: an item's own choice, then the nearest enclosing one, then the one for all" {
    const choices: scene_merge.Choices = .{ .all = .main, .items = &.{
        .{ .item = "scenes/a.json", .take = .lane },
        .{ .item = "scenes/a.json#4.Transform.position", .take = .main },
        .{ .item = "scripts/a", .take = .lane },
    } };
    try expectEqual(scene_merge.Side.main, choices.of("scenes/a.json#4.Transform.position").?);
    try expectEqual(scene_merge.Side.lane, choices.of("scenes/a.json#4.Transform.scale").?);
    try expectEqual(scene_merge.Side.lane, choices.of("scenes/a.json#42").?);
    try expectEqual(scene_merge.Side.main, choices.of("scenes/b.json").?);
    // A file's name is not a prefix of another file's.
    try expectEqual(scene_merge.Side.main, choices.of("scripts/a.lua").?);
    const none: scene_merge.Choices = .{};
    try expect(none.of("scenes/a.json") == null);
}

fn expectEqualSlices(expected: []const Entity, actual: []const Entity) !void {
    try testing.expectEqualSlices(Entity, expected, actual);
}

test "scene merge: what the lane brought is listed entity by entity, by its id in the lane's file, for a person to pick" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const lane =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}},
        \\{"id":1,"name":"Cube","parent":null,"components":{"Transform":{"position":[1,0,0]}}},
        \\{"id":2,"name":"Enemy","parent":1,"components":{"Transform":{"position":[0,1,0]}}}]}
    ;
    const main =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,4,9]}}},
        \\{"id":1,"name":"Cube","parent":null,"components":{"Transform":{"position":[0,0,0]}}},
        \\{"id":2,"name":"Lamp","parent":null,"components":{"Transform":{"position":[3,3,3]}}}]}
    ;
    const result = try f.merge(base_scene, lane, main, .{ .path = path });
    try expectEqual(@as(usize, 2), result.entities.len);
    try expectEqual(@as(Entity, 1), result.entities[0].id);
    try expectEqualStrings("Cube", result.entities[0].name);
    try expectEqual(scene_merge.EntityChange.Kind.changed, result.entities[0].change);
    // Renumbered to 3 in the merged file; the person picks it by its own id.
    try expectEqual(@as(Entity, 2), result.entities[1].id);
    try expectEqualStrings("Enemy", result.entities[1].name);
    try expectEqual(scene_merge.EntityChange.Kind.added, result.entities[1].change);

    const without_cube =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}}]}
    ;
    const removed = try f.merge(base_scene, without_cube, base_scene, .{ .path = path });
    try expectEqual(@as(usize, 1), removed.entities.len);
    try expectEqual(@as(Entity, 1), removed.entities[0].id);
    try expectEqualStrings("Cube", removed.entities[0].name);
    try expectEqual(scene_merge.EntityChange.Kind.removed, removed.entities[0].change);
}
