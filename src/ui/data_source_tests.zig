const std = @import("std");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const components = @import("../components/mod.zig");
const data_source = @import("data_source.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn createNamed(world: *World, name: []const u8) !u32 {
    const entity = try world.createEntity();
    try world.setName(entity, name);
    return entity;
}

test "an address is an entity, a component and its table, or every entity with one" {
    const named = data_source.Address.of("Player/Inventory.items").?;
    try expectEqualStrings("Player", named.entity);
    try expectEqualStrings("Inventory", named.component);
    try expectEqualStrings("items", named.table);
    const first = data_source.Address.of("Inventory.items").?;
    try expectEqualStrings("", first.entity);
    try expect(data_source.Address.of("*/Health").?.isEveryEntity());
    for ([_][]const u8{ "bag", "", "/Health", "Player/", "Player/Health", ".items", "Inventory.", "*/Health.current" }) |other| {
        try expect(data_source.Address.of(other) == null);
    }
}

test "a component's table is a list's rows, whichever component it is" {
    var world = World.init(allocator);
    defer world.deinit();
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const game = try createNamed(&world, "Game");
    var variables = components.Variables{};
    variables.declare("coins").?.number = 12;
    variables.declare("title").?.setText("Ada");
    try world.setComponent(game, components.Variables, variables);

    const address = data_source.Address.of("Game/Variables.vars").?;
    try expect(data_source.missing(&world, &registry, address) == null);
    const rows = (try data_source.read(arena.allocator(), &world, &registry, address)).?;
    try expectEqual(@as(usize, 2), rows.len);
    var set = @import("data.zig").Set.init(allocator);
    defer set.deinit();
    try set.replace(rows);
    try expectEqualStrings("coins", set.rows.items[0].get("name").text);
    try expectEqual(@as(f64, 12), set.rows.items[0].get("number").number);

    try expectEqual(data_source.Miss.table, data_source.missing(&world, &registry, data_source.Address.of("Game/Variables.nothing").?).?);
    try expectEqual(data_source.Miss.component, data_source.missing(&world, &registry, data_source.Address.of("Game/Wobbly.rows").?).?);
    try expectEqual(data_source.Miss.entity, data_source.missing(&world, &registry, data_source.Address.of("Nobody/Variables.vars").?).?);
    try expect(try data_source.read(arena.allocator(), &world, &registry, data_source.Address.of("Nobody/Variables.vars").?) == null);
}

test "every entity with a component is a row of its own, and keeps it" {
    var world = World.init(allocator);
    defer world.deinit();
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var set = @import("data.zig").Set.init(allocator);
    defer set.deinit();

    const ada = try createNamed(&world, "Ada");
    try world.setComponent(ada, components.Health, .{ .current = 40, .max = 90 });
    const bo = try createNamed(&world, "Bo");
    try world.setComponent(bo, components.Health, .{ .current = 70, .max = 70 });
    const address = data_source.Address.of("*/Health").?;
    try set.replace((try data_source.read(arena.allocator(), &world, &registry, address)).?);
    try expectEqual(@as(usize, 2), set.count());
    try expectEqualStrings("Ada", set.rows.items[0].get("name").text);
    try expectEqual(@as(f64, 90), set.rows.items[0].get("max").number);
    const second = set.rows.items[1].identity;

    // The first one leaves; the second is still the row it was.
    world.destroyEntity(ada);
    try set.replace((try data_source.read(arena.allocator(), &world, &registry, address)).?);
    try expectEqual(@as(usize, 1), set.count());
    try expectEqual(second, set.rows.items[0].identity);
    try expectEqualStrings("Bo", set.rows.items[0].get("name").text);
}
