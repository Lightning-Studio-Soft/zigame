//! Tests for the scene set: additive merges get fresh, deterministic ids;
//! every scene saves back to its own file with its own ids, byte-identical when
//! untouched; ownership follows parents and the active scene; unload removes
//! one scene only; Play's capture puts every membership back.
const std = @import("std");
const scene_set = @import("scene_set.zig");
const serialization = @import("serialization.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const ComponentRegistry = registry_mod.ComponentRegistry;
const SceneSet = scene_set.SceneSet;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A persistent scene: a camera and a player, ids 0 and 1.
const base_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,8]}}},
    \\{"id":1,"name":"Player","parent":null,"components":{"Transform":{"position":[0,0,0]},"Tag":{"value":"player"}}}
    \\]}
;

/// A level that ALSO uses ids 0 and 1, orders its roots by hand, orders a
/// parent's children by hand, and points a field at one of its own entities.
const level_json =
    \\{"zigame_scene":1,"roots":[3,0,1],"entities":[
    \\{"id":0,"name":"Ground","parent":null,"components":{"Transform":{"position":[0,-1,0]}}},
    \\{"id":1,"name":"Pile","parent":null,"children":[5,4],"components":{"Transform":{"position":[2,0,0]}}},
    \\{"id":3,"name":"Watcher","parent":null,"components":{"FollowCamera":{"target":4}}},
    \\{"id":4,"name":"Crate_1","parent":1,"components":{"Transform":{"position":[0,1,0]}}},
    \\{"id":5,"name":"Crate_2","parent":1,"components":{"Transform":{"position":[0,2,0]}}}
    \\]}
;

const Fixture = struct {
    registry: ComponentRegistry,
    world: World,
    set: SceneSet = .{},

    fn init() !Fixture {
        var registry = ComponentRegistry.init(allocator);
        errdefer registry.deinit();
        try components.registerBuiltins(&registry);
        var world = World.init(allocator);
        errdefer world.deinit();
        try serialization.worldFromJson(allocator, &world, &registry, base_json);
        var fixture = Fixture{ .registry = registry, .world = world };
        fixture.set.reset("scenes/game.json");
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.world.deinit();
        self.registry.deinit();
    }

    /// `text` in canonical saved form — what the file on disk would hold.
    fn canonical(self: *Fixture, text: []const u8) ![]u8 {
        var scratch = World.init(allocator);
        defer scratch.deinit();
        try serialization.worldFromJson(allocator, &scratch, &self.registry, text);
        return serialization.worldToJson(allocator, &scratch, &self.registry);
    }

    fn addLevel(self: *Fixture, path: []const u8, text: []const u8) !scene_set.Serial {
        var loaded = World.init(allocator);
        defer loaded.deinit();
        try serialization.worldFromJson(allocator, &loaded, &self.registry, text);
        const serial = try self.set.add(path);
        _ = try scene_set.merge(allocator, &self.world, &self.registry, &loaded, serial, null);
        return serial;
    }

    /// What saving `serial` would write.
    fn save(self: *Fixture, serial: scene_set.Serial) ![]u8 {
        var out = World.init(allocator);
        defer out.deinit();
        _ = try scene_set.extract(allocator, &self.set, &self.world, &self.registry, serial, &out);
        return serialization.worldToJson(allocator, &out, &self.registry);
    }

    fn named(self: *Fixture, name: []const u8) ?Entity {
        var iterator = self.world.entityIterator();
        while (iterator.next()) |entity| {
            if (std.mem.eql(u8, self.world.getName(entity) orelse "", name)) return entity;
        }
        return null;
    }
};

test "an additive scene gets fresh ids above the base, in its own file order" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const level = try fixture.addLevel("scenes/level1.json", level_json);
    try expectEqual(@as(usize, 7), fixture.world.entityCount());
    // The base keeps 0 and 1; the level's 0, 1, 3, 4, 5 become 2…6.
    try expectEqualStrings("Camera", fixture.world.getName(0).?);
    try expectEqualStrings("Ground", fixture.world.getName(2).?);
    try expectEqualStrings("Crate_2", fixture.world.getName(6).?);
    const crate = fixture.named("Crate_1").?;
    const member = fixture.world.getComponent(crate, scene_set.SceneMember).?;
    try expectEqual(level, member.scene);
    try expectEqual(@as(Entity, 4), member.file_id);
    // The reference follows the entity it meant, not whatever has id 4 now.
    const watcher = fixture.named("Watcher").?;
    try expectEqual(crate, fixture.world.getComponent(watcher, components.FollowCamera).?.target);
    // The hand-made child order survives.
    const pile = fixture.named("Pile").?;
    const children = fixture.world.getChildren(pile).?;
    try expectEqualStrings("Crate_2", fixture.world.getName(children[0]).?);
    // Nobody but the set can see the membership: it is not registered.
    try expect(fixture.registry.getMeta(components.typeId(scene_set.SceneMember)) == null);
}

test "every scene saves back to its own file, byte-identical when untouched" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const level = try fixture.addLevel("scenes/level1.json", level_json);

    const level_file = try fixture.canonical(level_json);
    defer allocator.free(level_file);
    const level_saved = try fixture.save(level);
    defer allocator.free(level_saved);
    try expectEqualStrings(level_file, level_saved);

    const base_file = try fixture.canonical(base_json);
    defer allocator.free(base_file);
    const base_saved = try fixture.save(scene_set.base_serial);
    defer allocator.free(base_saved);
    try expectEqualStrings(base_file, base_saved);
}

test "two scenes loaded in either order save the same files" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const other_json =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Door","parent":null,"components":{}}]}
    ;
    const other = try fixture.addLevel("scenes/other.json", other_json);
    const level = try fixture.addLevel("scenes/level1.json", level_json);
    const level_file = try fixture.canonical(level_json);
    defer allocator.free(level_file);
    const level_saved = try fixture.save(level);
    defer allocator.free(level_saved);
    try expectEqualStrings(level_file, level_saved);
    const other_file = try fixture.canonical(other_json);
    defer allocator.free(other_file);
    const other_saved = try fixture.save(other);
    defer allocator.free(other_saved);
    try expectEqualStrings(other_file, other_saved);
}

test "a new root goes to the active scene, a new child to its parent's, and a save numbers it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const level = try fixture.addLevel("scenes/level1.json", level_json);

    // Base is the edit target: a spawn is the base's, saved under its live id.
    const lamp = try fixture.world.createNamedEntity("Lamp");
    try expectEqual(scene_set.base_serial, scene_set.ownerOf(&fixture.set, &fixture.world, lamp));

    // The level becomes the target: the lamp stays the base's (claimed), a new
    // root is the level's, and a child of the level's pile is the level's
    // whatever the target.
    try fixture.set.setActive(&fixture.world, level);
    try expectEqual(scene_set.base_serial, scene_set.ownerOf(&fixture.set, &fixture.world, lamp));
    const barrel = try fixture.world.createNamedEntity("Barrel");
    try expectEqual(level, scene_set.ownerOf(&fixture.set, &fixture.world, barrel));
    try fixture.set.setActive(&fixture.world, scene_set.base_serial);
    const crate = try fixture.world.createNamedEntity("Crate_3");
    try fixture.world.setParent(crate, fixture.named("Pile").?);
    try expectEqual(level, scene_set.ownerOf(&fixture.set, &fixture.world, crate));

    // The level's next free file id is 6, then 7, and they stick.
    const saved = try fixture.save(level);
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "\"id\": 6,\n      \"name\": \"Barrel\"") != null);
    try expect(std.mem.indexOf(u8, saved, "\"id\": 7,\n      \"name\": \"Crate_3\"") != null);
    const again = try fixture.save(level);
    defer allocator.free(again);
    try expectEqualStrings(saved, again);
    // …and the base file knows nothing about either.
    const base_saved = try fixture.save(scene_set.base_serial);
    defer allocator.free(base_saved);
    try expect(std.mem.indexOf(u8, base_saved, "Barrel") == null);
    try expect(std.mem.indexOf(u8, base_saved, "Lamp") != null);
}

test "a reference into another scene is written as null and counted" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const level = try fixture.addLevel("scenes/level1.json", level_json);
    const watcher = fixture.named("Watcher").?;
    fixture.world.getComponentMut(watcher, components.FollowCamera).?.target = fixture.named("Player").?;
    var out = World.init(allocator);
    defer out.deinit();
    const report = try scene_set.extract(allocator, &fixture.set, &fixture.world, &fixture.registry, level, &out);
    try expectEqual(@as(usize, 1), report.cleared_references);
    try expectEqual(world_mod.null_entity, out.getComponent(3, components.FollowCamera).?.target);
}

test "unloading a scene destroys its entities and nothing else" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const level = try fixture.addLevel("scenes/level1.json", level_json);
    try fixture.set.setActive(&fixture.world, level);
    _ = try fixture.world.createNamedEntity("Barrel");
    const gone = try scene_set.destroyScene(allocator, &fixture.set, &fixture.world, level);
    try expectEqual(@as(usize, 6), gone);
    fixture.set.removeAt(fixture.set.indexOfSerial(level).?);
    try expectEqual(@as(usize, 2), fixture.world.entityCount());
    try expectEqual(scene_set.base_serial, fixture.set.active);
    try expectEqualStrings("Player", fixture.world.getName(1).?);
}

test "the same loads in the same order give the same live ids (a replay's promise)" {
    var first = try Fixture.init();
    defer first.deinit();
    var second = try Fixture.init();
    defer second.deinit();
    for ([_]*Fixture{ &first, &second }) |fixture| {
        const level = try fixture.addLevel("scenes/level1.json", level_json);
        _ = try scene_set.destroyScene(allocator, &fixture.set, &fixture.world, level);
        fixture.set.removeAt(fixture.set.indexOfSerial(level).?);
        _ = try fixture.addLevel("scenes/level2.json", level_json);
    }
    // Fresh ids never recycle: level 2 lands above level 1's old ones.
    try expectEqualStrings("Ground", first.world.getName(7).?);
    var left = first.world.entityIterator();
    var right = second.world.entityIterator();
    while (left.next()) |entity| try expectEqual(entity, right.next().?);
    try expect(right.next() == null);
}

test "an in-place reload reuses the live ids the file still has" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const level = try fixture.addLevel("scenes/level1.json", level_json);
    const crate = fixture.named("Crate_1").?;
    var reuse = try scene_set.reuseTable(allocator, &fixture.set, &fixture.world, level);
    defer reuse.deinit(allocator);
    _ = try scene_set.destroyScene(allocator, &fixture.set, &fixture.world, level);
    var loaded = World.init(allocator);
    defer loaded.deinit();
    try serialization.worldFromJson(allocator, &loaded, &fixture.registry, level_json);
    _ = try scene_set.merge(allocator, &fixture.world, &fixture.registry, &loaded, level, &reuse);
    try expectEqualStrings("Crate_1", fixture.world.getName(crate).?);
}

test "a subtree reparented into another scene moves with it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const level = try fixture.addLevel("scenes/level1.json", level_json);
    const pile = fixture.named("Pile").?;
    const player = fixture.named("Player").?;
    try fixture.world.setParent(pile, player);
    try scene_set.followParent(allocator, &fixture.set, &fixture.world, pile);
    try expectEqual(scene_set.base_serial, scene_set.ownerOf(&fixture.set, &fixture.world, pile));
    try expectEqual(scene_set.base_serial, scene_set.ownerOf(&fixture.set, &fixture.world, fixture.named("Crate_1").?));
    const level_saved = try fixture.save(level);
    defer allocator.free(level_saved);
    try expect(std.mem.indexOf(u8, level_saved, "Crate_1") == null);
    const base_saved = try fixture.save(scene_set.base_serial);
    defer allocator.free(base_saved);
    try expect(std.mem.indexOf(u8, base_saved, "Crate_1") != null);
}

test "a capture restores every membership onto a world rebuilt from the same snapshot" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const level = try fixture.addLevel("scenes/level1.json", level_json);
    var snapshot = try scene_set.capture(allocator, &fixture.set, &fixture.world);
    defer snapshot.deinit(allocator);
    const json = try serialization.worldToJson(allocator, &fixture.world, &fixture.registry);
    defer allocator.free(json);

    // Play: level 1 goes, a second level arrives.
    _ = try scene_set.destroyScene(allocator, &fixture.set, &fixture.world, level);
    fixture.set.removeAt(fixture.set.indexOfSerial(level).?);
    _ = try fixture.addLevel("scenes/level2.json", level_json);

    // Stop.
    try serialization.worldFromJson(allocator, &fixture.world, &fixture.registry, json);
    try scene_set.restore(&snapshot, &fixture.set, &fixture.world);
    try expectEqual(@as(usize, 2), fixture.set.count);
    try expectEqualStrings("scenes/level1.json", fixture.set.slice()[1].getPath());
    const level_file = try fixture.canonical(level_json);
    defer allocator.free(level_file);
    const saved = try fixture.save(level);
    defer allocator.free(saved);
    try expectEqualStrings(level_file, saved);
}

test "the set refuses a ninth scene and a path it cannot hold" {
    var set = SceneSet{};
    set.reset("scenes/a.json");
    for (1..scene_set.max_loaded) |_| _ = try set.add("scenes/b.json");
    try std.testing.expectError(error.TooManyScenes, set.add("scenes/c.json"));
    var long: [scene_set.max_path_len + 1]u8 = @splat('a');
    set.removeAt(3);
    try std.testing.expectError(error.PathTooLong, set.add(&long));
}

test "samePath ignores slash direction" {
    try expect(scene_set.samePath("scenes/a.json", "scenes\\a.json"));
    try expect(!scene_set.samePath("scenes/a.json", "scenes/b.json"));
}

test "a Transform reads the same after a merge (math sanity)" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.addLevel("scenes/level1.json", level_json);
    const ground = fixture.named("Ground").?;
    const lanes: [4]f32 = fixture.world.getComponent(ground, components.Transform).?.position;
    try expectEqual(@as(f32, -1), lanes[1]);
}
