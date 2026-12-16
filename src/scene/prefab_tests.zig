//! Tests for prefabs: the instance entry's round trip,
//! overrides, nested prefabs and cycles, hot reload, apply and revert — all
//! over an in-memory file map, so nothing here touches a disk.
const std = @import("std");
const prefab = @import("prefab.zig");
const serialization = @import("serialization.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const digest = @import("../harness/digest.zig");
const math = @import("../math/vec.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const ComponentRegistry = registry_mod.ComponentRegistry;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Prefab files by path, handed to the library as its reader.
const Files = struct {
    map: std.StringHashMap([]const u8),

    fn read(ctx: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *Files = @ptrCast(@alignCast(ctx));
        const text = self.map.get(path) orelse return error.FileNotFound;
        return gpa.dupe(u8, text);
    }
};

const Fixture = struct {
    registry: ComponentRegistry,
    files: Files,
    library: prefab.Library,
    notes: prefab.Notes,

    fn init(self: *Fixture) !void {
        self.registry = ComponentRegistry.init(allocator);
        errdefer self.registry.deinit();
        try components.registerBuiltins(&self.registry);
        self.files = .{ .map = std.StringHashMap([]const u8).init(allocator) };
        self.library = prefab.Library.init(allocator, &self.registry, .{ .ctx = &self.files, .read = Files.read });
        self.notes = prefab.Notes.init(allocator);
    }

    fn deinit(self: *Fixture) void {
        self.notes.deinit();
        self.library.deinit();
        self.files.map.deinit();
        self.registry.deinit();
    }

    fn put(self: *Fixture, path: []const u8, text: []const u8) !void {
        try self.files.map.put(path, text);
    }

    fn load(self: *Fixture, world: *World, text: []const u8) !void {
        var diag = prefab.Diag{};
        prefab.loadText(&self.library, world, text, &diag, &self.notes) catch |err| {
            std.debug.print("load failed: {s}\n", .{diag.message()});
            return err;
        };
    }

    fn save(self: *Fixture, world: *const World) ![]u8 {
        return prefab.writeDocument(allocator, &self.library, world, &self.notes);
    }

    /// Load `text`, save it, load the save and save again: the two saves
    /// must be the same bytes. Answers the first save.
    fn roundTrip(self: *Fixture, text: []const u8) ![]u8 {
        var first = World.init(allocator);
        defer first.deinit();
        try self.load(&first, text);
        const saved = try self.save(&first);
        errdefer allocator.free(saved);
        var second = World.init(allocator);
        defer second.deinit();
        try self.load(&second, saved);
        const again = try self.save(&second);
        defer allocator.free(again);
        try expectEqualStrings(saved, again);
        try expectEqual(digest.worldDigest(&first, &self.registry), digest.worldDigest(&second, &self.registry));
        return saved;
    }
};

const player_prefab =
    \\{
    \\  "zigame_scene": 1,
    \\  "entities": [
    \\    { "id": 0, "name": "Player", "parent": null, "components": {
    \\        "Transform": { "position": [0, 0, 0] },
    \\        "MeshRenderer": { "mesh": "cube", "material": "blue" },
    \\        "Tag": { "value": "player" },
    \\        "Mover": { "mode": "look_at", "target": 1 } } },
    \\    { "id": 1, "name": "Hat", "parent": 0, "components": {
    \\        "Transform": { "position": [0, 1, 0] },
    \\        "MeshRenderer": { "mesh": "cone", "material": "red" } } },
    \\    { "id": 2, "name": "Eyes", "parent": 0, "components": {
    \\        "Transform": { "position": [0, 0.5, 0.4] } } }
    \\  ]
    \\}
;

const level_one =
    \\{
    \\  "zigame_scene": 1,
    \\  "entities": [
    \\    { "id": 0, "name": "Camera", "parent": null, "components": {
    \\        "Transform": { "position": [0, 2, 8] }, "Camera": {},
    \\        "FollowCamera": { "target": 5 } } },
    \\    { "id": 5, "name": "Player", "parent": null, "prefab": "prefabs/player.json",
    \\      "components": { "Transform": { "position": [3, 0, 0] } } }
    \\  ]
    \\}
;

fn meshOf(world: *const World, entity: Entity) []const u8 {
    return world.getComponent(entity, components.MeshRenderer).?.getMaterial();
}

fn childNamed(world: *const World, parent: Entity, name: []const u8) ?Entity {
    for (world.getChildren(parent) orelse &.{}) |child| {
        if (std.mem.eql(u8, world.getName(child) orelse "", name)) return child;
    }
    return null;
}

test "an instance expands into the prefab's entities, links and all" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("prefabs/player.json", player_prefab);

    var world = World.init(allocator);
    defer world.deinit();
    try fixture.load(&world, level_one);

    // The root keeps the entry's id, name and placement; its children are the
    // prefab's, in the prefab's order, with ids the scene never used.
    try expectEqual(@as(usize, 4), world.entityCount());
    const hat = childNamed(&world, 5, "Hat").?;
    const eyes = childNamed(&world, 5, "Eyes").?;
    try expectEqual(@as(Entity, 6), hat);
    try expectEqual(@as(Entity, 7), eyes);
    try expectEqual(@as(f32, 3), world.getComponent(5, components.Transform).?.position[0]);
    try expectEqualStrings("red", meshOf(&world, hat));
    // A reference inside the prefab now points at this instance's entity.
    try expectEqual(hat, world.getComponent(5, components.Mover).?.target);
    // …and one from outside the instance still points at its root.
    try expectEqual(@as(Entity, 5), world.getComponent(0, components.FollowCamera).?.target);

    const root_link = world.getComponent(5, prefab.Link).?;
    try expectEqualStrings("prefabs/player.json", root_link.getSource());
    try expectEqual(@as(Entity, 5), root_link.root);
    try expectEqual(@as(u32, 0), root_link.local);
    const hat_link = world.getComponent(hat, prefab.Link).?;
    try expectEqualStrings("", hat_link.getSource());
    try expectEqual(@as(Entity, 5), hat_link.root);
    try expectEqual(@as(u32, 1), hat_link.local);
    try expectEqual(@as(?Entity, 5), prefab.instanceRoot(&world, eyes));
    try expectEqual(@as(?Entity, null), prefab.instanceRoot(&world, 0));
}

test "an untouched instance saves only its ids and placement, byte-identical on the next save" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("prefabs/player.json", player_prefab);

    const saved = try fixture.roundTrip(level_one);
    defer allocator.free(saved);
    // One entry for the instance: no Hat or Eyes entry, no Prefab component,
    // no MeshRenderer copied out of the prefab — only where it stands.
    try expect(std.mem.indexOf(u8, saved, "\"name\": \"Hat\"") == null);
    try expect(std.mem.indexOf(u8, saved, "\"Prefab\"") == null);
    try expect(std.mem.indexOf(u8, saved, "\"MeshRenderer\"") == null);
    try expect(std.mem.indexOf(u8, saved, "\"Mover\"") == null);
    try expect(std.mem.indexOf(u8, saved, "\"ids\": {\"1\": 6, \"2\": 7}") != null);
    try expect(std.mem.indexOf(u8, saved, "\"position\": [3, 0, 0]") != null);
}

test "one override survives save and load, and nothing else is written" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("prefabs/player.json", player_prefab);

    var world = World.init(allocator);
    defer world.deinit();
    try fixture.load(&world, level_one);
    const hat = childNamed(&world, 5, "Hat").?;
    world.getComponentMut(hat, components.MeshRenderer).?.setMaterial("gold");

    const saved = try fixture.save(&world);
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "\"material\": \"gold\"") != null);
    // The mesh did not change, so it is not in the file.
    try expect(std.mem.indexOf(u8, saved, "\"cone\"") == null);

    var again = World.init(allocator);
    defer again.deinit();
    try fixture.load(&again, saved);
    try expectEqualStrings("gold", meshOf(&again, hat));
    try expectEqualStrings("cone", again.getComponent(hat, components.MeshRenderer).?.getMesh());
    try expectEqual(digest.worldDigest(&world, &fixture.registry), digest.worldDigest(&again, &fixture.registry));
    const second = try fixture.save(&again);
    defer allocator.free(second);
    try expectEqualStrings(saved, second);
}

test "added, removed and renamed things round-trip through the instance entry" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("prefabs/player.json", player_prefab);

    var world = World.init(allocator);
    defer world.deinit();
    try fixture.load(&world, level_one);
    const hat = childNamed(&world, 5, "Hat").?;
    const eyes = childNamed(&world, 5, "Eyes").?;
    // A component added, one taken off, a rename, an entity deleted and one
    // added under the instance.
    try world.setComponent(5, components.Spinner, .{ .degrees_per_second = 30 });
    world.removeComponent(5, components.Tag);
    try world.setName(hat, "Crown");
    world.destroyEntity(eyes);
    const badge = try world.createNamedEntity("Badge");
    try world.setParent(badge, hat);

    const text = try fixture.save(&world);
    defer allocator.free(text);
    const saved = try fixture.roundTrip(text);
    defer allocator.free(saved);
    try expectEqualStrings(text, saved);
    try expect(std.mem.indexOf(u8, saved, "\"Tag\": null") != null);
    try expect(std.mem.indexOf(u8, saved, "\"2\": null") != null);
    try expect(std.mem.indexOf(u8, saved, "\"name\": \"Crown\"") != null);
    try expect(std.mem.indexOf(u8, saved, "\"name\": \"Badge\"") != null);

    var again = World.init(allocator);
    defer again.deinit();
    try fixture.load(&again, saved);
    try expect(again.getComponent(5, components.Spinner) != null);
    try expect(again.getComponent(5, components.Tag) == null);
    try expectEqualStrings("Crown", again.getName(hat).?);
    // The deleted entity stays deleted (its id may have been reused since).
    try expect(childNamed(&again, 5, "Eyes") == null);
    try expectEqual(@as(?Entity, hat), again.getParent(badge));
    // The added entity is not part of the instance.
    try expect(again.getComponent(badge, prefab.Link) == null);
}

test "writeDocument writes a world with no prefab exactly as the serializer does" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, components.Transform, .{});
    const plain = try serialization.worldToJson(allocator, &world, &fixture.registry);
    defer allocator.free(plain);
    const written = try fixture.save(&world);
    defer allocator.free(written);
    try expectEqualStrings(plain, written);
}

const hat_prefab =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Hat", "parent": null, "components": {
    \\      "Transform": {}, "MeshRenderer": { "mesh": "cone", "material": "red" } } },
    \\  { "id": 1, "name": "Feather", "parent": 0, "components": { "Transform": { "position": [0, 0.5, 0] } } }
    \\] }
;

const hat_prefab_green =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Hat", "parent": null, "components": {
    \\      "Transform": {}, "MeshRenderer": { "mesh": "cone", "material": "green" } } },
    \\  { "id": 1, "name": "Feather", "parent": 0, "components": { "Transform": { "position": [0, 0.5, 0] } } }
    \\] }
;

const hatted_prefab =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Player", "parent": null, "components": { "Transform": {}, "MeshRenderer": { "mesh": "cube" } } },
    \\  { "id": 1, "name": "Hat", "parent": 0, "prefab": { "source": "prefabs/hat.json", "ids": {"1": 2} },
    \\    "components": { "Transform": { "position": [0, 1, 0] } } }
    \\] }
;

const hatted_level =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 3, "name": "Player", "parent": null, "prefab": "prefabs/hatted.json" }
    \\] }
;

test "a prefab holding another prefab expands through both, and saves as one entry" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("prefabs/hat.json", hat_prefab);
    try fixture.put("prefabs/hatted.json", hatted_prefab);

    var world = World.init(allocator);
    defer world.deinit();
    try fixture.load(&world, hatted_level);
    try expectEqual(@as(usize, 3), world.entityCount());
    const hat = childNamed(&world, 3, "Hat").?;
    const feather = childNamed(&world, hat, "Feather").?;
    try expectEqualStrings("red", meshOf(&world, hat));
    // The nested instance's placement override came through.
    try expectEqual(@as(f32, 1), world.getComponent(hat, components.Transform).?.position[1]);
    // Every entity links to the OUTER instance, by its id in hatted.json.
    try expectEqual(@as(Entity, 3), world.getComponent(feather, prefab.Link).?.root);
    try expectEqual(@as(u32, 2), world.getComponent(feather, prefab.Link).?.local);

    const saved = try fixture.roundTrip(hatted_level);
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "prefabs/hat.json") == null);
}

test "a prefab that contains itself is refused, naming the chain" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("prefabs/a.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "A", "parent": null, "components": {} },
        \\  { "id": 1, "name": "B", "parent": 0, "prefab": "prefabs/b.json" } ] }
    );
    try fixture.put("prefabs/b.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "B", "parent": null, "components": {} },
        \\  { "id": 1, "name": "A", "parent": 0, "prefab": "prefabs/a.json" } ] }
    );
    var world = World.init(allocator);
    defer world.deinit();
    var diag = prefab.Diag{};
    try std.testing.expectError(error.PrefabCycle, prefab.loadText(&fixture.library, &world,
        \\{ "zigame_scene": 1, "entities": [ { "id": 9, "name": "A", "parent": null, "prefab": "prefabs/a.json" } ] }
    , &diag, null));
    try expect(std.mem.indexOf(u8, diag.message(), "prefabs/a.json -> prefabs/b.json -> prefabs/a.json") != null);
    try expectEqual(@as(?Entity, 9), diag.entity);
    try expectEqual(@as(usize, 0), world.entityCount());
}

test "a missing prefab and a prefab with two roots are refused with a message" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    var diag = prefab.Diag{};
    try std.testing.expectError(error.PrefabNotFound, prefab.loadText(&fixture.library, &world,
        \\{ "zigame_scene": 1, "entities": [ { "id": 4, "name": "X", "parent": null, "prefab": "prefabs/nope.json" } ] }
    , &diag, null));
    try expectEqualStrings("entity 4: prefab prefabs/nope.json does not exist", diag.message());

    try fixture.put("prefabs/two.json",
        \\{ "zigame_scene": 1, "entities": [ { "id": 0, "name": "A", "parent": null }, { "id": 1, "name": "B", "parent": null } ] }
    );
    try std.testing.expectError(error.InvalidPrefab, prefab.loadText(&fixture.library, &world,
        \\{ "zigame_scene": 1, "entities": [ { "id": 4, "name": "X", "parent": null, "prefab": "prefabs/two.json" } ] }
    , &diag, null));
    try expect(std.mem.indexOf(u8, diag.message(), "exactly one root") != null);
}

test "an override of an entity the prefab no longer has is forgiven, noted, and dropped on save" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("prefabs/player.json", player_prefab);
    var world = World.init(allocator);
    defer world.deinit();
    try fixture.load(&world,
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 5, "name": "Player", "parent": null, "prefab": { "source": "prefabs/player.json",
        \\      "ids": {"1": 6, "2": 7, "9": 20},
        \\      "overrides": { "9": { "components": { "Tag": { "value": "gone" } } } } } },
        \\  { "id": 21, "name": "Pin", "parent": 20, "components": {} }
        \\] }
    );
    // Entity 20 was the prefab's 9, which it no longer has: the pin moved up.
    try expectEqual(@as(?Entity, 5), world.getParent(21));
    try expect(fixture.notes.items().len >= 2);
    const saved = try fixture.save(&world);
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "\"9\"") == null);
    try expect(std.mem.indexOf(u8, saved, "gone") == null);
}

test "a prefab edited on disk reaches every instance and keeps each one's overrides" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("prefabs/hat.json", hat_prefab);
    try fixture.put("prefabs/hatted.json", hatted_prefab);

    var world = World.init(allocator);
    defer world.deinit();
    try fixture.load(&world,
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 3, "name": "Player", "parent": null, "prefab": "prefabs/hatted.json" },
        \\  { "id": 10, "name": "Hat", "parent": null, "prefab": { "source": "prefabs/hat.json", "ids": {"1": 11} },
        \\    "components": { "MeshRenderer": { "mesh": "sphere" } } }
        \\] }
    );
    const nested_hat = childNamed(&world, 3, "Hat").?;
    try expectEqualStrings("red", meshOf(&world, nested_hat));

    var diag = prefab.Diag{};
    const result = try prefab.reload(allocator, &fixture.library, &world, "prefabs/hat.json", hat_prefab_green, &diag, null);
    // Both instances use hat.json: one directly, one through hatted.json.
    try expectEqual(@as(usize, 2), result.instances);
    try expectEqualStrings("green", meshOf(&world, nested_hat));
    try expectEqualStrings("green", meshOf(&world, 10));
    // Ids and overrides survive the rebuild.
    try expectEqualStrings("sphere", world.getComponent(10, components.MeshRenderer).?.getMesh());
    try expectEqual(@as(Entity, 11), childNamed(&world, 10, "Feather").?);

    // A new text that does not load leaves everything as it was.
    try std.testing.expectError(error.InvalidPrefab, prefab.reload(allocator, &fixture.library, &world, "prefabs/hat.json", "{ not json", &diag, null));
    try expectEqualStrings("green", meshOf(&world, 10));
}

test "apply writes one instance into its prefab and every other instance follows, keeping its own overrides" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("prefabs/player.json", player_prefab);
    var world = World.init(allocator);
    defer world.deinit();
    try fixture.load(&world,
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 5, "name": "Player", "parent": null, "prefab": "prefabs/player.json",
        \\    "components": { "Transform": { "position": [3, 0, 0] } } },
        \\  { "id": 20, "name": "Player 2", "parent": null, "prefab": "prefabs/player.json",
        \\    "components": { "Transform": { "position": [-3, 0, 0] }, "Tag": { "value": "second" } } }
        \\] }
    );
    const hat = childNamed(&world, 5, "Hat").?;
    world.getComponentMut(hat, components.MeshRenderer).?.setMaterial("gold");
    try world.setComponent(5, components.Spinner, .{});

    var diag = prefab.Diag{};
    var applied = try prefab.applyPrefab(allocator, &fixture.library, &world, hat, &diag);
    defer applied.deinit(allocator);
    try expectEqualStrings("prefabs/player.json", applied.path);
    try expectEqual(@as(usize, 1), applied.reach());
    // The new prefab: the gold hat and the spinner, the root still at the origin.
    try expect(std.mem.indexOf(u8, applied.text, "gold") != null);
    try expect(std.mem.indexOf(u8, applied.text, "\"Spinner\"") != null);
    try expect(std.mem.indexOf(u8, applied.text, "[3, 0, 0]") == null);
    try fixture.put("prefabs/player.json", applied.text);
    try prefab.finishApply(&fixture.library, &world, &applied, &diag, null);

    const other_hat = childNamed(&world, 20, "Hat").?;
    try expectEqualStrings("gold", meshOf(&world, other_hat));
    try expect(world.getComponent(20, components.Spinner) != null);
    try expectEqualStrings("second", world.getComponent(20, components.Tag).?.slice());
    try expectEqual(@as(f32, -3), world.getComponent(20, components.Transform).?.position[0]);

    // The applied instance has nothing left to say but where it stands.
    var info = (try prefab.describe(allocator, &fixture.library, &world, hat)).?;
    defer info.deinit(allocator);
    try expectEqual(@as(usize, 0), info.marks.len);
    var root_info = (try prefab.describe(allocator, &fixture.library, &world, 5)).?;
    defer root_info.deinit(allocator);
    try expectEqual(@as(usize, 1), root_info.marks.len);
    try expectEqualStrings("position", root_info.marks[0].field);
}

test "revert puts back one field, one component, or the whole instance at its placement" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("prefabs/player.json", player_prefab);
    var world = World.init(allocator);
    defer world.deinit();
    try fixture.load(&world, level_one);
    const hat = childNamed(&world, 5, "Hat").?;
    const eyes = childNamed(&world, 5, "Eyes").?;
    var diag = prefab.Diag{};

    const renderer = world.getComponentMut(hat, components.MeshRenderer).?;
    renderer.setMaterial("gold");
    renderer.setMesh("sphere");
    try prefab.revert(allocator, &fixture.library, &world, .{ .entity = hat, .component = "MeshRenderer", .field = "material" }, &diag);
    try expectEqualStrings("red", meshOf(&world, hat));
    try expectEqualStrings("sphere", world.getComponent(hat, components.MeshRenderer).?.getMesh());

    try world.setComponent(hat, components.Spinner, .{});
    try prefab.revert(allocator, &fixture.library, &world, .{ .entity = hat, .component = "Spinner" }, &diag);
    try expect(world.getComponent(hat, components.Spinner) == null);

    // The name alone.
    try world.setName(hat, "Crown");
    try prefab.revert(allocator, &fixture.library, &world, .{ .entity = hat, .field = "name" }, &diag);
    try expectEqualStrings("Hat", world.getName(hat).?);
    try expectEqualStrings("sphere", world.getComponent(hat, components.MeshRenderer).?.getMesh());
    try std.testing.expectError(error.UnknownField, prefab.revert(allocator, &fixture.library, &world, .{ .entity = hat, .field = "mesh" }, &diag));

    // Everything: the rename, the deleted child and the remaining mesh
    // override go back; the instance stays where it was put.
    try world.setName(hat, "Crown");
    world.destroyEntity(eyes);
    try prefab.revert(allocator, &fixture.library, &world, .{ .entity = 5 }, &diag);
    try expectEqualStrings("Hat", world.getName(hat).?);
    try expectEqualStrings("cone", world.getComponent(hat, components.MeshRenderer).?.getMesh());
    try expect(childNamed(&world, 5, "Eyes") != null);
    try expectEqual(@as(f32, 3), world.getComponent(5, components.Transform).?.position[0]);
    var info = (try prefab.describe(allocator, &fixture.library, &world, 5)).?;
    defer info.deinit(allocator);
    try expectEqual(@as(usize, 1), info.marks.len);
}

test "make turns a subtree into a prefab at the origin, and the subtree into its instance" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    const cart = try world.createNamedEntity("Cart");
    try world.setComponent(cart, components.Transform, .{ .position = math.vec3(4, 0, 2) });
    const wheel = try world.createNamedEntity("Wheel");
    try world.setParent(wheel, cart);
    try world.setComponent(wheel, components.Mover, .{ .target = cart });
    const outside = try world.createNamedEntity("Tree");
    try world.setComponent(cart, components.FollowCamera, .{ .target = outside });

    var diag = prefab.Diag{};
    var made = try prefab.makePrefab(allocator, &fixture.library, &world, cart, "prefabs/cart.json", &diag);
    defer made.deinit(allocator);
    // A reference out of the subtree cannot be kept, and is counted.
    try expectEqual(@as(usize, 1), made.cleared);
    try expect(std.mem.indexOf(u8, made.text, "[4, 0, 2]") == null);
    try fixture.put("prefabs/cart.json", made.text);
    try prefab.finishMake(&fixture.library, &world, &made);
    try expectEqual(@as(?Entity, cart), prefab.instanceRoot(&world, wheel));

    const saved = try fixture.save(&world);
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "\"prefab\"") != null);
    try expect(std.mem.indexOf(u8, saved, "[4, 0, 2]") != null);
    var again = World.init(allocator);
    defer again.deinit();
    try fixture.load(&again, saved);
    try expectEqual(digest.worldDigest(&world, &fixture.registry), digest.worldDigest(&again, &fixture.registry));
    // Inside the prefab the wheel still looks at its own cart.
    try expectEqual(cart, again.getComponent(wheel, components.Mover).?.target);
    // …and the camera reference the prefab could not hold is the instance's
    // own override now.
    try expectEqual(outside, again.getComponent(cart, components.FollowCamera).?.target);

    // An entity inside an instance is not a prefab of its own.
    try std.testing.expectError(error.InsideInstance, prefab.makePrefab(allocator, &fixture.library, &world, wheel, "prefabs/wheel.json", &diag));
}

test "instantiate places a fresh instance, and two instances are independent" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("prefabs/player.json", player_prefab);
    var world = World.init(allocator);
    defer world.deinit();
    var diag = prefab.Diag{};
    const first = try prefab.instantiate(allocator, &fixture.library, &world, "prefabs/player.json", null, null, &diag);
    const second = try prefab.instantiate(allocator, &fixture.library, &world, "prefabs/player.json", null, "Rival", &diag);
    try expectEqual(@as(usize, 6), world.entityCount());
    try expectEqualStrings("Player", world.getName(first).?);
    try expectEqualStrings("Rival", world.getName(second).?);
    const first_hat = childNamed(&world, first, "Hat").?;
    const second_hat = childNamed(&world, second, "Hat").?;
    try expectEqual(first_hat, world.getComponent(first, components.Mover).?.target);
    try expectEqual(second_hat, world.getComponent(second, components.Mover).?.target);
    const saved = try fixture.save(&world);
    defer allocator.free(saved);
    const again = try fixture.roundTrip(saved);
    defer allocator.free(again);
    try expectEqualStrings(saved, again);
}

test "a copied member is an ordinary entity; a copied instance stays one" {
    var world = World.init(allocator);
    defer world.deinit();
    const root = try world.createEntity();
    const member = try world.createEntity();
    try world.setParent(member, root);
    try world.setComponent(root, prefab.Link, try prefab.Link.link("prefabs/x.json", root, 0));
    try world.setComponent(member, prefab.Link, try prefab.Link.link("", root, 1));
    const copied_member = try world.createEntity();
    try world.setComponent(copied_member, prefab.Link, try prefab.Link.link("", root, 1));
    prefab.detachCopies(&world, &.{copied_member});
    try expect(world.getComponent(copied_member, prefab.Link) == null);
    // A copy of the whole instance links to its own copied root.
    const copied_root = try world.createEntity();
    try world.setComponent(copied_root, prefab.Link, try prefab.Link.link("prefabs/x.json", copied_root, 0));
    prefab.detachCopies(&world, &.{copied_root});
    try expect(world.getComponent(copied_root, prefab.Link) != null);
    // A link to nothing is left alone: a copy of every component is a copy.
    const bare = try world.createEntity();
    try world.setComponent(bare, prefab.Link, .{});
    prefab.detachCopies(&world, &.{bare});
    try expect(world.getComponent(bare, prefab.Link) != null);
}

test "the helpers: a line for an entry, a default path, a where-used count, a shallow read" {
    const text =
        \\{
        \\  "entities": [
        \\    { "id": 3, "prefab": {"source": "prefabs/a.json", "ids": {"1": 4}} },
        \\    {
        \\      "id": 12,
        \\      "prefab": "prefabs/a.json"
        \\    }
        \\  ]
        \\}
    ;
    try expectEqual(@as(?u32, 3), prefab.lineOfEntity(text, 3));
    try expectEqual(@as(?u32, 5), prefab.lineOfEntity(text, 12));
    try expectEqual(@as(?u32, null), prefab.lineOfEntity(text, 4));

    var buffer: [80]u8 = undefined;
    try expectEqualStrings("prefabs/red_crate_2.json", prefab.defaultPath(&buffer, "Red Crate (2)"));
    try expectEqualStrings("prefabs/prefab.json", prefab.defaultPath(&buffer, "!!"));

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    var counts = std.StringHashMap(u32).init(allocator);
    defer {
        var keys = counts.keyIterator();
        while (keys.next()) |key| allocator.free(key.*);
        counts.deinit();
    }
    try prefab.countInstances(parsed.value, &counts);
    try expectEqual(@as(?u32, 2), counts.get("prefabs/a.json"));

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const shallow = try prefab.shallowDocument(arena_state.allocator(), try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(),
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 3, "name": "P", "parent": null, "prefab": "prefabs/a.json",
        \\    "components": { "Transform": { "position": [1, 0, 0] }, "Tag": null } },
        \\  { "id": 9, "name": "Pin", "parent": 4, "components": {} } ] }
    , .{}));
    var world = World.init(allocator);
    defer world.deinit();
    var diag = serialization.Diag{};
    try serialization.worldFromValueDiag(&world, &registry, shallow, &diag);
    try expectEqual(@as(f32, 1), world.getComponent(3, components.Transform).?.position[0]);
    try expectEqual(@as(?Entity, null), world.getParent(9));
}

test "an instance whose ids name an entity past the scene format's bound is refused" {
    // The ids map CREATES entities, and the counter that numbers the prefab
    // entities it leaves out starts above its highest value — so an id near
    // the top of `u32` asked for tens of GiB, and one more wrapped the counter
    // (found by the fuzz harness, docs/TESTING.md -> "Fuzzing").
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("prefabs/player.json", player_prefab);
    var world = World.init(allocator);
    defer world.deinit();
    var diag = prefab.Diag{};
    const mapped =
        \\{"zigame_scene":1,"entities":[{"id":5,"name":"P","parent":null,
        \\"prefab":{"source":"prefabs/player.json","ids":{"0":5,"1":2000000}},"components":{}}]}
    ;
    try std.testing.expectError(error.InvalidEntity, prefab.loadText(&fixture.library, &world, mapped, &diag, &fixture.notes));
    const instance_id = "{\"zigame_scene\":1,\"entities\":[{\"id\":4000000000,\"prefab\":\"prefabs/player.json\",\"components\":{}}]}";
    try std.testing.expectError(error.InvalidEntity, prefab.loadText(&fixture.library, &world, instance_id, &diag, &fixture.notes));
    try std.testing.expectEqual(@as(usize, 0), world.entityCount());
}

// ─── A small project that expands to a huge world ───────
// Nesting depth and cycles were bounded; the NUMBER of entities a load makes was
// not. Each level below multiplies by 64, so five small files would expand to
// four million entities on open — every file's world is now held to
// `prefab.max_entities`, checked before anything is made.

/// A prefab of one root holding `count` instances of `child` (or `count` plain
/// entities when `child` is null), sixteen to a group entity — a parent holds
/// at most `Children.max_children`.
fn fanOut(buffer: *std.ArrayList(u8), count: usize, child: ?[]const u8) ![]const u8 {
    buffer.clearRetainingCapacity();
    try buffer.appendSlice(allocator, "{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Root\", \"parent\": null, \"components\": {} }");
    const groups = (count + 15) / 16;
    for (1..groups + 1) |group| {
        try buffer.print(allocator, ", {{ \"id\": {d}, \"name\": \"Group {d}\", \"parent\": 0, \"components\": {{}} }}", .{ group, group });
    }
    for (0..count) |index| {
        const id = groups + 1 + index;
        const group = 1 + index / 16;
        if (child) |path| {
            try buffer.print(allocator, ", {{ \"id\": {d}, \"name\": \"Item {d}\", \"parent\": {d}, \"prefab\": \"{s}\" }}", .{ id, id, group, path });
        } else {
            try buffer.print(allocator, ", {{ \"id\": {d}, \"name\": \"Item {d}\", \"parent\": {d}, \"components\": {{}} }}", .{ id, id, group });
        }
    }
    try buffer.appendSlice(allocator, " ] }");
    return allocator.dupe(u8, buffer.items);
}

test "a nest of prefabs that would expand past max_entities is refused before it is made" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);
    // 18 → 1,157 → 74,053 → 1,184,850 entities: the last is past the format's
    // own limit (serialization.max_entity_id), the ones before it are not.
    const leaf = try fanOut(&buffer, 16, null);
    defer allocator.free(leaf);
    const middle = try fanOut(&buffer, 64, "prefabs/leaf.json");
    defer allocator.free(middle);
    const upper = try fanOut(&buffer, 64, "prefabs/middle.json");
    defer allocator.free(upper);
    const top = try fanOut(&buffer, 16, "prefabs/upper.json");
    defer allocator.free(top);
    try fixture.put("prefabs/leaf.json", leaf);
    try fixture.put("prefabs/middle.json", middle);
    try fixture.put("prefabs/upper.json", upper);
    try fixture.put("prefabs/top.json", top);

    var diag = prefab.Diag{};
    const upper_base = try fixture.library.base("prefabs/upper.json", &diag);
    try expectEqual(@as(usize, 74_053), upper_base.order.len);
    try std.testing.expectError(error.InvalidPrefab, fixture.library.base("prefabs/top.json", &diag));
    try expect(std.mem.indexOf(u8, diag.message(), "entities") != null);

    // A scene placing it is refused the same way, and its world stays empty.
    var world = World.init(allocator);
    defer world.deinit();
    try std.testing.expectError(error.InvalidPrefab, prefab.loadText(&fixture.library, &world,
        \\{ "zigame_scene": 1, "entities": [ { "id": 3, "name": "Top", "parent": null, "prefab": "prefabs/top.json" } ] }
    , &diag, null));
    try expectEqual(@as(usize, 0), world.entityCount());
}

test "apply refuses to write a prefab that would contain an instance of itself" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.put("prefabs/hat.json", hat_prefab);
    var world = World.init(allocator);
    defer world.deinit();
    try fixture.load(&world,
        \\{ "zigame_scene": 1, "entities": [ { "id": 5, "name": "Hat", "parent": null, "prefab": "prefabs/hat.json" } ] }
    );
    // A second hat placed INSIDE the first: applying the first would write
    // hat.json holding an instance of hat.json.
    var diag = prefab.Diag{};
    _ = try prefab.instantiate(allocator, &fixture.library, &world, "prefabs/hat.json", 5, "Inner hat", &diag);
    try std.testing.expectError(error.PrefabCycle, prefab.applyPrefab(allocator, &fixture.library, &world, 5, &diag));
    try expect(std.mem.indexOf(u8, diag.message(), "prefabs/hat.json") != null);
    // The prefab's text is what it was.
    const text = try fixture.library.text("prefabs/hat.json");
    try expectEqualStrings(hat_prefab, text);
}
