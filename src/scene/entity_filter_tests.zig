//! The filter grammar (`entity_filter.zig`) over a bare `World`: the `%layer`
//! sigil the scene tree gained with Phase 12's tags and layers, the layer an
//! entity is on, and `collect` — what the `select` op's `filter` selects.
const std = @import("std");
const entity_filter = @import("entity_filter.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Filter = entity_filter.Filter;
const metas = &components.builtin_metas;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn tagged(world: *World, name: []const u8, tag: []const u8) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, components.Tag, components.Tag.init(tag));
    return entity;
}

fn withCollider(world: *World, name: []const u8, layer: []const u8) !Entity {
    const entity = try world.createNamedEntity(name);
    var collider = components.Collider{};
    @memcpy(collider.layer[0..layer.len], layer);
    collider.layer_len = @intCast(layer.len);
    try world.setComponent(entity, components.Collider, collider);
    return entity;
}

fn withCharacter(world: *World, name: []const u8, layer: []const u8) !Entity {
    const entity = try world.createNamedEntity(name);
    var body = components.CharacterBody{};
    @memcpy(body.layer[0..layer.len], layer);
    body.layer_len = @intCast(layer.len);
    try world.setComponent(entity, components.CharacterBody, body);
    return entity;
}

test "filter: % is the collision-layer sigil, and a lone % matches everything" {
    const layer = Filter.parse("%enemy");
    try expectEqual(Filter.Kind.layer, layer.kind);
    try expectEqualStrings("enemy", layer.needle);
    try expectEqual(Filter.Kind.all, Filter.parse("%").kind);
    try expectEqual(Filter.Kind.all, Filter.parse("  % ").kind);
    // The other sigils are unchanged.
    try expectEqual(Filter.Kind.tag, Filter.parse("@enemy").kind);
    try expectEqual(Filter.Kind.id, Filter.parse("#3").kind);
    try expectEqual(Filter.Kind.component, Filter.parse(":Rigid").kind);
    try expectEqual(Filter.Kind.name, Filter.parse("50% off").kind);
}

test "filter: an entity's layer is its Collider's, else its CharacterBody's, and empty is default" {
    var world = World.init(allocator);
    defer world.deinit();
    const wall = try withCollider(&world, "Wall", "");
    const ghost = try withCollider(&world, "Ghost", "ghost");
    const hero = try withCharacter(&world, "Hero", "player");
    const plain = try world.createNamedEntity("Marker");
    try expectEqualStrings("default", entity_filter.layerOf(&world, wall).?);
    try expectEqualStrings("ghost", entity_filter.layerOf(&world, ghost).?);
    try expectEqualStrings("player", entity_filter.layerOf(&world, hero).?);
    // Nothing that collides: no layer at all, not `default`.
    try expect(entity_filter.layerOf(&world, plain) == null);

    // Both: the Collider is the shape the matrix is applied to, so it wins.
    var body = components.CharacterBody{};
    @memcpy(body.layer[0..5], "enemy");
    body.layer_len = 5;
    try world.setComponent(ghost, components.CharacterBody, body);
    try expectEqualStrings("ghost", entity_filter.layerOf(&world, ghost).?);
}

test "filter: %layer matches the layer by substring in any case, and %default finds the unnamed ones" {
    var world = World.init(allocator);
    defer world.deinit();
    const wall = try withCollider(&world, "Wall", "");
    const ghost = try withCollider(&world, "Ghost", "Ghost");
    const hero = try withCharacter(&world, "Hero", "player");
    const plain = try world.createNamedEntity("Marker");

    const by_ghost = Filter.parse("%ghost");
    try expect(entity_filter.matches(&world, metas, ghost, by_ghost));
    try expect(!entity_filter.matches(&world, metas, wall, by_ghost));
    try expect(!entity_filter.matches(&world, metas, plain, by_ghost));
    try expect(entity_filter.matches(&world, metas, hero, Filter.parse("%PLAY")));
    const by_default = Filter.parse("%default");
    try expect(entity_filter.matches(&world, metas, wall, by_default));
    try expect(!entity_filter.matches(&world, metas, hero, by_default));
    try expect(!entity_filter.matches(&world, metas, plain, by_default));
}

test "filter: capital and small letters are alike in a name, a tag and a layer, and accents don't count" {
    var world = World.init(allocator);
    defer world.deinit();
    const sword = try tagged(&world, "Épée", "Ennemi_Blessé");
    const other = try tagged(&world, "Меч", "Ήρωας");
    const wall = try withCollider(&world, "Mur", "Décor");

    for ([_]struct { typed: []const u8, finds: Entity }{
        .{ .typed = "épée", .finds = sword },
        .{ .typed = "EPEE", .finds = sword },
        .{ .typed = "меч", .finds = other },
        .{ .typed = "@blessé", .finds = sword },
        .{ .typed = "@ηρωασ", .finds = other },
        .{ .typed = "%DÉCOR", .finds = wall },
    }) |case| {
        var found: std.ArrayList(Entity) = .empty;
        defer found.deinit(allocator);
        try entity_filter.collect(allocator, &world, metas, Filter.parse(case.typed), &found);
        errdefer std.debug.print("\"{s}\"\n", .{case.typed});
        try std.testing.expectEqualSlices(Entity, &.{case.finds}, found.items);
    }
}

test "filter: collect answers every match in id order, and an empty filter selects nothing" {
    var world = World.init(allocator);
    defer world.deinit();
    const first = try tagged(&world, "Goblin", "enemy");
    _ = try tagged(&world, "Coin", "coin");
    const second = try tagged(&world, "Orc", "Enemy");
    const third = try tagged(&world, "Boss", "enemy_boss");

    var found: std.ArrayList(Entity) = .empty;
    defer found.deinit(allocator);
    try entity_filter.collect(allocator, &world, metas, Filter.parse("@enemy"), &found);
    try std.testing.expectEqualSlices(Entity, &.{ first, second, third }, found.items);

    found.clearRetainingCapacity();
    try entity_filter.collect(allocator, &world, metas, Filter.parse(""), &found);
    try expectEqual(@as(usize, 0), found.items.len);
    try entity_filter.collect(allocator, &world, metas, Filter.parse("@"), &found);
    try expectEqual(@as(usize, 0), found.items.len);
}

test "filter: tagOf answers the tag, and nothing for an empty or missing one" {
    var world = World.init(allocator);
    defer world.deinit();
    const coin = try tagged(&world, "Coin", "coin");
    const blank = try tagged(&world, "Blank", "");
    const plain = try world.createNamedEntity("Marker");
    try expectEqualStrings("coin", entity_filter.tagOf(&world, coin).?);
    try expect(entity_filter.tagOf(&world, blank) == null);
    try expect(entity_filter.tagOf(&world, plain) == null);
}
