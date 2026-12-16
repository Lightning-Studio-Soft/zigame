//! Tests for the behaviour phase as a whole: the order inside one tick, and
//! that it is deterministic (the same frames twice, the same digest twice).
const std = @import("std");
const behaviours = @import("behaviours.zig");
const reactions = @import("reactions.zig");
const event_bus = @import("event_bus.zig");
const variables = @import("variables.zig");
const components = @import("mod.zig");
const digest = @import("../harness/digest.zig");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Transform = @import("../math/transform.zig").Transform;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// The little game the Phase 10 gate is made of, in one function so two runs of
/// it can be compared: a counter label, three coins and a player walking past.
fn playTheScene(world: *World, registry: *const ComponentRegistry, bus: *event_bus.Bus) !u64 {
    const game = try world.createNamedEntity("Game");
    var table = components.Variables{};
    table.declare("coins").?.number = 0;
    table.declare("total").?.number = 3;
    try world.setComponent(game, components.Variables, table);

    const hud = try world.createNamedEntity("Counter");
    var label = components.Label{};
    label.setText("Coins: {coins} / {total}");
    try world.setComponent(hud, components.Label, label);

    const player = try world.createNamedEntity("Player");
    try world.setComponent(player, Transform, .{ .position = math.vec3(-2, 0, 0) });
    try world.setComponent(player, components.Tag, components.Tag.init("player"));

    for (0..3) |index| {
        const coin = try world.createNamedEntity("Coin");
        try world.setComponent(coin, Transform, .{ .position = math.vec3(@floatFromInt(index), 0, 0) });
        try world.setComponent(coin, components.Collectible, .{ .radius = 0.4 });
    }

    var ctx = reactions.Context{ .world = world, .registry = registry, .bus = bus };
    var frame: usize = 0;
    while (frame < 60) : (frame += 1) {
        const position = -2.0 + @as(f32, @floatFromInt(frame)) * 0.1;
        world.getComponentMut(player, Transform).?.position = math.vec3(position, 0, 0);
        behaviours.tick(&ctx, 1.0 / 60.0);
        behaviours.resolveLabels(&ctx);
    }
    try expectEqualStrings("Coins: 3 / 3", world.getComponent(hud, components.Label).?.getText());
    return digest.worldDigest(world, registry);
}

test "the behaviour phase counts, binds the label, and two runs agree on the digest" {
    var first: u64 = 0;
    for (0..2) |run| {
        var world = World.init(allocator);
        defer world.deinit();
        var registry = ComponentRegistry.init(allocator);
        defer registry.deinit();
        try components.registerBuiltins(&registry);
        var bus = event_bus.Bus.init(allocator);
        defer bus.deinit();

        const value = try playTheScene(&world, &registry, &bus);
        if (run == 0) first = value else try expectEqual(first, value);
    }
}

test "a reaction that loads a scene only asks; the host does the loading" {
    var world = World.init(allocator);
    defer world.deinit();
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var bus = event_bus.Bus.init(allocator);
    defer bus.deinit();

    const player = try world.createNamedEntity("Player");
    try world.setComponent(player, Transform, .{ .position = math.vec3(0, 0, 0) });
    try world.setComponent(player, components.Tag, components.Tag.init("player"));

    const finish = try world.createNamedEntity("Finish");
    try world.setComponent(finish, Transform, .{ .position = math.vec3(0, 0, 0) });
    var trigger = components.Trigger{};
    trigger.reactions[0] = .{ .on = .enter, .do = .load_scene };
    @memcpy(trigger.reactions[0].target[0.."scenes/win.json".len], "scenes/win.json");
    trigger.reactions[0].target_len = 15;
    trigger.reaction_count = 1;
    try world.setComponent(finish, components.Trigger, trigger);

    var ctx = reactions.Context{ .world = &world, .registry = &registry, .bus = &bus };
    behaviours.tick(&ctx, 1.0 / 60.0);

    try expectEqualStrings("scenes/win.json", ctx.requestedScene().?);
    // The world is untouched: replacing it is the host's job, after the tick.
    try expect(world.isAlive(finish));
}
