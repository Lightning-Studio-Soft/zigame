//! Tests for `InputContext` (`components/input_context.zig`): whose it is, what
//! it turns on, and where the engine puts one.
const std = @import("std");
const input_context = @import("input_context.zig");
const player_slot = @import("player_slot.zig");
const action_context = @import("../runtime/action_context.zig");
const World = @import("../ecs/world.zig").World;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const InputContext = input_context.InputContext;
const PlayerSlot = player_slot.PlayerSlot;

fn project() action_context.Contexts {
    var contexts: action_context.Contexts = .{};
    contexts.ensure("on_foot").?.on = true;
    _ = contexts.ensure("driving");
    _ = contexts.ensure("aiming");
    return contexts;
}

test "a world with none has the contexts that start on" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const contexts = project();
    try expectEqual(@as(action_context.Set, 0b001), input_context.asked(&world, &contexts, 1));
    try expectEqual(@as(action_context.Set, 0b001), input_context.asked(&world, &contexts, 2));
}

test "a context is turned on for the player who drives the entity, and off again" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const contexts = project();
    const one = try world.createNamedEntity("One");
    const two = try world.createNamedEntity("Two");
    try world.setComponent(two, PlayerSlot, .{ .slot = 2 });

    // Player 2's goes on their own entity, wherever it was asked from.
    try expect(try input_context.set(&world, 2, "driving", true, one));
    try expect(world.getComponent(one, InputContext) == null);
    const theirs = world.getComponent(two, InputContext).?;
    try expectEqualStrings("driving", theirs.getOn());
    try expectEqual(@as(u8, 0), theirs.player);
    try expectEqual(@as(action_context.Set, 0b011), input_context.asked(&world, &contexts, 2));
    try expectEqual(@as(action_context.Set, 0b001), input_context.asked(&world, &contexts, 1));

    try expect(try input_context.set(&world, 2, "aiming", true, null));
    try expect(try input_context.set(&world, 2, "on_foot", false, null));
    try expectEqual(@as(action_context.Set, 0b110), input_context.asked(&world, &contexts, 2));
    try expectEqualStrings("driving, aiming", world.getComponent(two, InputContext).?.getOn());
    try expect(try input_context.set(&world, 2, "driving", false, null));
    try expect(try input_context.set(&world, 2, "on_foot", true, null));
    try expectEqual(@as(action_context.Set, 0b101), input_context.asked(&world, &contexts, 2));

    // Player 1 has no slot in this scene: the entity that asked is the place.
    try expect(try input_context.set(&world, 1, "driving", true, one));
    try expectEqual(@as(action_context.Set, 0b011), input_context.asked(&world, &contexts, 1));
}

test "it reaches the entities under the player's own, and goes with its entity" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const contexts = project();
    const body = try world.createNamedEntity("Body");
    try world.setComponent(body, PlayerSlot, .{ .slot = 3 });
    const hand = try world.createNamedEntity("Hand");
    try world.setParent(hand, body);
    var held = InputContext{};
    held.setOn("aiming");
    try world.setComponent(hand, InputContext, held);
    try expectEqual(@as(action_context.Set, 0b101), input_context.asked(&world, &contexts, 3));
    try expectEqual(@as(action_context.Set, 0b001), input_context.asked(&world, &contexts, 1));
    _ = world.destroyEntity(hand);
    try expectEqual(@as(action_context.Set, 0b001), input_context.asked(&world, &contexts, 3));
}

test "a name that cannot be one, a list with no room and nowhere to put it are refused" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const one = try world.createNamedEntity("One");
    try expect(!try input_context.set(&world, 1, "two words", true, one));
    try expect(!try input_context.set(&world, 1, "driving", true, null));
    var name: [30]u8 = @splat('a');
    try expect(try input_context.set(&world, 1, &name, true, one));
    name[0] = 'b';
    try expect(try input_context.set(&world, 1, &name, true, one));
    name[0] = 'c';
    try expect(try input_context.set(&world, 1, &name, true, one));
    name[0] = 'd';
    try expect(!try input_context.set(&world, 1, &name, true, one));
    try expectEqual(@as(usize, 3), std.mem.count(u8, world.getComponent(one, InputContext).?.getOn(), "aaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
}
