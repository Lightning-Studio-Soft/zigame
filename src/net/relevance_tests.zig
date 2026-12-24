//! Relevance's decisions over a world: a radius from the client's player, its
//! own or the project's, a margin to leave, a tree deciding as one, the own
//! player and the always-relevant entities kept; what is for a team, a party
//! or an owner; the rooms. (Line of sight: `sight_tests.zig`.)
const std = @import("std");
const relevance = @import("relevance.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const math = @import("../math/vec.zig");
const rooms_mod = @import("rooms.zig");
const story_share = @import("story_share.zig");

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

/// What keeps `entity` from the client playing `slot`, as a snapshot asks it in
/// a project that says `radius` of everything.
fn keptFrom(world: *const World, entity: u32, slot: u8, was_in: bool, radius: f32) !?relevance.Kept {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const rooms = try rooms_mod.Rooms.gather(arena.allocator(), world);
    const scene = relevance.Scene{ .allocator = allocator, .world = world, .rooms = &rooms, .radius = radius };
    var viewer = relevance.Viewer{ .slot = slot };
    defer viewer.deinit(allocator);
    viewer.look(&scene);
    return relevance.decide(&scene, &viewer, entity, was_in);
}

fn told(world: *const World, entity: u32, slot: u8, was_in: bool) !bool {
    return try keptFrom(world, entity, slot, was_in, 0) == null;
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
    try expect(!try told(&world, crate, 2, false));
    try expect(try told(&world, crate, 2, true));
    world.getComponentMut(crate, components.Transform).?.position = math.vec3(12.5, 0, 0);
    try expect(!try told(&world, crate, 2, true));
    // 0 is always; what is one's own always; a client with no player has all.
    try expect(try told(&world, score, 2, false));
    try expect(try told(&world, crate, 3, false));
    try expect(relevance.anchorOf(&world, 3) == null);
    const flag = try thing(&world, "Flag", 600, 10);
    try world.setComponent(flag, components.PlayerSlot, .{ .slot = 2 });
    try expect(try told(&world, flag, 2, false) and try told(&world, player, 2, false));
}

test "relevance: the project says how far, a thing says it better, and what is always told is told" {
    var world = World.init(allocator);
    defer world.deinit();
    const player = try thing(&world, "Two", 0, 0);
    try world.setComponent(player, components.PlayerSlot, .{ .slot = 2 });
    const crate = try thing(&world, "Crate", 30, 0);
    const tower = try thing(&world, "Tower", 30, 50);
    const score = try thing(&world, "Score", 30, 0);
    world.getComponentMut(score, components.Replicated).?.always = true;
    // Nowhere at all: no distance to speak of.
    const timer = try world.createEntity();
    try world.setComponent(timer, components.Replicated, .{});

    for ([_]u32{ crate, tower, score, timer }) |entity| try expectEqual(@as(?relevance.Kept, null), try keptFrom(&world, entity, 2, false, 0));
    try expectEqual(@as(?relevance.Kept, .distance), try keptFrom(&world, crate, 2, false, 28));
    try expectEqual(@as(?relevance.Kept, null), try keptFrom(&world, crate, 2, true, 28));
    for ([_]u32{ tower, score, timer }) |entity| try expectEqual(@as(?relevance.Kept, null), try keptFrom(&world, entity, 2, false, 28));
}

test "relevance: what is for a team, a party or its owner is told to nobody else" {
    var world = World.init(allocator);
    defer world.deinit();
    const sides = [_]struct { []const u8, []const u8 }{ .{ "red", "wolves" }, .{ "red", "" }, .{ "blue", "wolves" } };
    var players: [sides.len]u32 = undefined;
    for (sides, &players, 1..) |side, *player, slot| {
        player.* = try thing(&world, "Player", 0, 0);
        try world.setComponent(player.*, components.PlayerSlot, .{ .slot = @intCast(slot) });
        var team = components.Team{};
        team.setTeam(side[0]);
        team.setParty(side[1]);
        try world.setComponent(player.*, components.Team, team);
    }
    const Case = struct { under: ?u32, team: []const u8 = "", audience: components.Audience, told: [3]bool };
    const cases = [_]Case{
        .{ .under = players[0], .audience = .everyone, .told = .{ true, true, true } },
        .{ .under = players[0], .audience = .team, .told = .{ true, true, false } },
        .{ .under = players[0], .audience = .party, .told = .{ true, false, true } },
        .{ .under = players[0], .audience = .owner, .told = .{ true, false, false } },
        // The team's banner is nobody's, and so is a secret: the host keeps it.
        .{ .under = null, .team = "blue", .audience = .team, .told = .{ false, false, true } },
        .{ .under = null, .audience = .team, .told = .{ false, false, false } },
        .{ .under = null, .audience = .owner, .told = .{ false, false, false } },
    };
    for (cases, 0..) |case, index| {
        const entity = try thing(&world, "Thing", 0, 0);
        if (case.under) |player| try world.setParent(entity, player);
        if (case.team.len > 0) {
            var team = components.Team{};
            team.setTeam(case.team);
            try world.setComponent(entity, components.Team, team);
        }
        world.getComponentMut(entity, components.Replicated).?.* = .{ .audience = case.audience, .always = true };
        // What is under a thing that is not for someone is not for them either.
        const under = try thing(&world, "Part", 0, 0);
        try world.setParent(under, entity);
        for (case.told, 1..) |expected, slot| {
            if (expected == try told(&world, entity, @intCast(slot), true) and expected == try told(&world, under, @intCast(slot), true)) continue;
            std.debug.print("case {d}, slot {d}: expected {}\n", .{ index, slot, expected });
            return error.TestUnexpectedResult;
        }
        try expect(case.told[1] or try keptFrom(&world, entity, 2, true, 0) == .audience);
    }
}

test "relevance: a thing in another room is kept back, and what is always told is not" {
    var world = World.init(allocator);
    defer world.deinit();
    const player = try thing(&world, "Two", 0, 0);
    try world.setComponent(player, components.PlayerSlot, .{ .slot = 2 });
    const vault = try world.createNamedEntity("Vault");
    try world.setComponent(vault, components.Transform, .{ .position = math.vec3(20, 0, 0) });
    try world.setComponent(vault, components.Room, .{});
    const gold = try thing(&world, "Gold", 20, 0);
    const lid = try thing(&world, "Lid", 0, 0);
    try world.setParent(lid, gold);
    try expectEqual(@as(?relevance.Kept, .room), try keptFrom(&world, gold, 2, true, 0));
    try expectEqual(@as(?relevance.Kept, .room), try keptFrom(&world, lid, 2, true, 0));
    world.getComponentMut(player, components.Transform).?.position = math.vec3(14, 0, 0);
    try expectEqual(@as(?relevance.Kept, null), try keptFrom(&world, lid, 2, false, 0));
    world.getComponentMut(player, components.Transform).?.position = math.vec3(0, 0, 0);
    world.getComponentMut(gold, components.Replicated).?.always = true;
    try expectEqual(@as(?relevance.Kept, null), try keptFrom(&world, gold, 2, false, 0));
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
    try expectEqual(cart, relevance.rootOf(&world, wheel));
    try expectEqual(@as(u32, 1), relevance.depthOf(&world, wheel));
    try expect(!try told(&world, wheel, 2, false));
    try expect(!try told(&world, cart, 2, false));
    world.getComponentMut(cart, components.Transform).?.position = math.vec3(5, 0, 0);
    try expect(try told(&world, wheel, 2, false));
}

test "relevance: what is there for its parts decides for none of them, and is told with the first that is" {
    var world = World.init(allocator);
    defer world.deinit();
    const player = try thing(&world, "Two", 50, 0);
    try world.setComponent(player, components.PlayerSlot, .{ .slot = 2 });
    // One part went off with a hand on it, the other stayed.
    const root = try thing(&world, "Doll", 0, 0);
    try world.setComponent(root, components.PlayerSlot, .{ .slot = 1 });
    world.getComponentMut(root, components.Replicated).?.audience = .parts;
    const gone = try thing(&world, "Gone", 60, 20);
    const hand = try thing(&world, "Hand", 1, 500);
    const left = try thing(&world, "Left", 5, 20);
    try world.setParent(gone, root);
    try world.setParent(hand, gone);
    try world.setParent(left, root);
    const Kept = ?relevance.Kept;
    const Case = struct { at: f32, was_in: bool, wanted: [4]Kept };
    for ([_]Case{
        .{ .at = 50, .was_in = false, .wanted = .{ null, null, null, .distance } },
        .{ .at = 0, .was_in = false, .wanted = .{ null, .distance, .distance, null } },
        // 23 m from the one, 32 m from the other: who had it has it still.
        .{ .at = 28, .was_in = true, .wanted = .{ null, .distance, .distance, null } },
        .{ .at = 28, .was_in = false, .wanted = .{ .distance, .distance, .distance, .distance } },
    }) |case| {
        world.getComponentMut(player, components.Transform).?.position = math.vec3(case.at, 0, 0);
        for ([_]u32{ root, gone, hand, left }, case.wanted) |entity, wanted| {
            try expectEqual(wanted, try keptFrom(&world, entity, 2, case.was_in, 0));
        }
    }
    // It is as near as the nearest of them.
    try expectApproxEqAbs(@as(f32, 7), relevance.distanceTo(&world, root, .{ -2, 0, 0 }), 1e-5);
    // For whoever one of them is for.
    world.getComponentMut(player, components.Transform).?.position = math.vec3(28, 0, 0);
    for ([_]u32{ gone, left }) |part| world.getComponentMut(part, components.Replicated).?.* = .{ .audience = .owner };
    try expectEqual(@as(Kept, .audience), try keptFrom(&world, root, 2, true, 0));
    world.getComponentMut(left, components.Replicated).?.audience = .everyone;
    try expectEqual(@as(Kept, null), try keptFrom(&world, root, 2, false, 0));
    try expectEqual(@as(Kept, .audience), try keptFrom(&world, hand, 2, false, 0));
    // On a cart that is told of, the cart decides for all of it.
    world.getComponentMut(gone, components.Replicated).?.audience = .everyone;
    const cart = try thing(&world, "Cart", 100, 10);
    try world.setParent(root, cart);
    for ([_]u32{ root, gone, hand, left }) |entity| {
        try expectEqual(cart, relevance.rootOf(&world, entity));
        try expectEqual(@as(Kept, .distance), try keptFrom(&world, entity, 2, false, 0));
    }
}

test "relevance: a film is everybody's wherever it stands, and what is under it is told as if it were not there" {
    var world = World.init(allocator);
    defer world.deinit();
    const player = try thing(&world, "Two", 500, 0);
    try world.setComponent(player, components.PlayerSlot, .{ .slot = 2 });
    // The scene's root has the film; a chest and the score are under it.
    const root = try world.createNamedEntity("Yard");
    try world.setComponent(root, components.Transform, .{});
    try world.setComponent(root, components.Timeline, .{});
    const chest = try thing(&world, "Chest", 5, 20);
    const score = try thing(&world, "Score", 0, 0);
    world.getComponentMut(score, components.Replicated).?.audience = .owner;
    for ([_]u32{ chest, score }) |entity| try world.setParent(entity, root);
    try story_share.markScene(&world);
    const Kept = ?relevance.Kept;
    for ([_]bool{ false, true }) |was_in| {
        try expectEqual(@as(Kept, null), try keptFrom(&world, root, 2, was_in, 30));
        try expectEqual(@as(Kept, .distance), try keptFrom(&world, chest, 2, was_in, 30));
        try expectEqual(@as(Kept, .audience), try keptFrom(&world, score, 2, was_in, 30));
    }
    world.getComponentMut(player, components.Transform).?.position = math.vec3(8, 0, 0);
    try expectEqual(@as(Kept, null), try keptFrom(&world, chest, 2, false, 30));
    try expectEqual(chest, relevance.rootOf(&world, chest));
}

test "relevance: when no part of it is left, who had what held them has it still, and nobody else" {
    var world = World.init(allocator);
    defer world.deinit();
    const player = try thing(&world, "Two", 0, 0);
    try world.setComponent(player, components.PlayerSlot, .{ .slot = 2 });
    const root = try thing(&world, "Doll", 1, 0);
    try world.setComponent(root, components.PlayerSlot, .{ .slot = 1 });
    world.getComponentMut(root, components.Replicated).?.audience = .parts;
    try expect(try told(&world, root, 2, true));
    try expect(!try told(&world, root, 2, false));
    try expect(try told(&world, root, 1, false));
}

test "relevance: a player whose root only holds its parts together is where those are" {
    const Told = components.Replicated;
    // As a person hosts it, and as a server tells of it.
    for ([_]?Told{ null, .{ .audience = .parts } }) |root_told| {
        var world = World.init(allocator);
        defer world.deinit();
        const root = try world.createNamedEntity("Doll");
        try world.setComponent(root, components.Transform, .{});
        try world.setComponent(root, components.PlayerSlot, .{ .slot = 2 });
        if (root_told) |replicated| try world.setComponent(root, Told, replicated);
        for ([_]f32{ 28, 32 }, [_]f32{ 1, 3 }) |x, mass| {
            const part = try thing(&world, "Part", x, 0);
            try world.setParent(part, root);
            try world.setComponent(part, components.RigidBody, .{ .mass = mass });
        }
        try expectApproxEqAbs(@as(f32, 31), relevance.anchorOf(&world, 2).?[0], 1e-4);
        try expectApproxEqAbs(@as(f32, 31), relevance.placeOf(&world, root, 2).?[0], 1e-4);
        // The rooms it sees into are those round its parts.
        for ([_][]const u8{ "Cell", "Hall" }, [_][]const u8{ "Bed", "Chair" }, [_]f32{ 0, 31 }, [_]?relevance.Kept{ .room, null }) |room_name, name, x, wanted| {
            const room = try world.createNamedEntity(room_name);
            try world.setComponent(room, components.Transform, .{ .position = math.vec3(x, 0, 0) });
            try world.setComponent(room, components.Room, .{ .size = math.vec3(5, 5, 5) });
            const stands = try thing(&world, name, x, 0);
            try expectEqual(wanted, try keptFrom(&world, stands, 2, false, 0));
        }
        // One that the game tells of itself, or that has a body, has a place of
        // its own.
        try world.setComponent(root, Told, .{});
        try expectApproxEqAbs(@as(f32, 0), relevance.placeOf(&world, root, 2).?[0], 1e-4);
        world.removeComponent(root, Told);
        try world.setComponent(root, components.CharacterBody, .{});
        try expectApproxEqAbs(@as(f32, 0), relevance.placeOf(&world, root, 2).?[0], 1e-4);
    }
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
