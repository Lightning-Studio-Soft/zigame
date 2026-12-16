//! Relevance's decisions over a world: a radius from the client's player,
//! a margin to leave, a tree deciding as one, the own player and the
//! always-relevant (0) entities kept.
const std = @import("std");
const relevance = @import("relevance.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const math = @import("../math/vec.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;
const allocator = std.testing.allocator;
const World = world_mod.World;

fn thing(world: *World, name: []const u8, x: f32, radius: f32) !u32 {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, components.Transform, .{ .position = math.vec3(x, 0, 0) });
    try world.setComponent(entity, components.Replicated, .{ .relevance = radius });
    return entity;
}

test "relevance: an entity is relevant within its radius of the client's player, and leaves only past the margin" {
    var world = World.init(allocator);
    defer world.deinit();
    const player = try thing(&world, "Two", 0, 10);
    try world.setComponent(player, components.PlayerSlot, .{ .slot = 2 });
    const crate = try thing(&world, "Crate", 11, 10);
    const score = try thing(&world, "Score", 500, 0);

    const anchor = relevance.anchorOf(&world, 2).?;
    try expectApproxEqAbs(@as(f32, 0), anchor[0], 1e-6);
    // Entering needs the radius; leaving needs the radius × 1.2.
    try expect(!relevance.decide(&world, crate, 2, anchor, false));
    try expect(relevance.decide(&world, crate, 2, anchor, true));
    world.getComponentMut(crate, components.Transform).?.position = math.vec3(12.5, 0, 0);
    try expect(!relevance.decide(&world, crate, 2, anchor, true));
    // 0 is always; the own player always; a client with no player has all.
    try expect(relevance.decide(&world, score, 2, anchor, false));
    try expect(relevance.decide(&world, player, 2, .{ 1000, 0, 0 }, false));
    try expect(relevance.decide(&world, crate, 3, relevance.anchorOf(&world, 3), false));
    try expect(relevance.anchorOf(&world, 3) == null);
}

test "relevance: a tree decides as one: by its topmost replicated entity's radius and place" {
    var world = World.init(allocator);
    defer world.deinit();
    const player = try thing(&world, "Two", 0, 0);
    try world.setComponent(player, components.PlayerSlot, .{ .slot = 2 });
    const cart = try thing(&world, "Cart", 30, 10);
    // A wheel near the player, but on the far cart: it goes with the cart.
    const wheel = try thing(&world, "Wheel", -29, 0);
    try world.setParent(wheel, cart);
    const anchor = relevance.anchorOf(&world, 2).?;
    try expectEqual(cart, relevance.rootOf(&world, wheel));
    try expectEqual(@as(u32, 1), relevance.depthOf(&world, wheel));
    try expect(!relevance.decide(&world, wheel, 2, anchor, false));
    try expect(!relevance.decide(&world, cart, 2, anchor, false));
    world.getComponentMut(cart, components.Transform).?.position = math.vec3(5, 0, 0);
    try expect(relevance.decide(&world, wheel, 2, anchor, false));
}

test "relevance: the anchor is the mass-weighted centre of the slot's replicated entities" {
    var world = World.init(allocator);
    defer world.deinit();
    const body = try thing(&world, "Body", 0, 0);
    try world.setComponent(body, components.PlayerSlot, .{ .slot = 4 });
    try world.setComponent(body, components.RigidBody, .{ .mass = 3 });
    const hand = try thing(&world, "Hand", 4, 0);
    try world.setParent(hand, body);
    try world.setComponent(hand, components.RigidBody, .{ .mass = 1 });
    // The hand's local x of 4 under a body at 0: world x 4.
    try expectApproxEqAbs(@as(f32, 1), relevance.anchorOf(&world, 4).?[0], 1e-5);
}
