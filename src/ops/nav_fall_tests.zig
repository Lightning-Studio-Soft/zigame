//! Tests for agents that fall (docs/NAVIGATION.md, docs/PHYSICS.md → "A character that
//! falls"): while one lies it goes nowhere of its own accord, once it stands it goes on
//! to where it was sent, and nobody is held up by a body in a doorway.
const std = @import("std");
const climb = @import("../animation/climb_fixture.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const support = @import("nav_test_support.zig");
const variables = @import("../components/variables.zig");
const Transform = @import("../math/transform.zig").Transform;

const Ragdoll = components.Ragdoll;
const allocator = std.testing.allocator;
const testing = std.testing;
const step: f32 = 1.0 / 60.0;

/// `name` as it plays, with the climber for its model: on itself, or on a child,
/// which one with a capsule always has. Answers who has the `Ragdoll`.
fn dress(fixture: *support.Fixture, name: []const u8, has_child: bool, get_up_after: f32) !u32 {
    const world = &fixture.session.world;
    const glb = try climb.climberGlb(allocator);
    defer allocator.free(glb);
    try fixture.session.project.writeFile("assets/climber.glb", glb);
    var model = fixture.named(name);
    if (has_child) {
        const carrier = model;
        const under: f32 = if (world.hasComponent(carrier, components.CharacterBody)) -0.95 else 0;
        model = try world.createNamedEntity("Model");
        try world.setComponent(model, Transform, .{ .position = math.vec3(0, under, 0) });
        try world.setParent(model, carrier);
    }
    var mesh: components.MeshRenderer = .{};
    mesh.setMesh("assets/climber.glb");
    try world.setComponent(model, components.MeshRenderer, mesh);
    var animator: components.Animator = .{};
    animator.setClip("Idle");
    try world.setComponent(model, components.Animator, animator);
    try world.setComponent(model, Ragdoll, .{ .get_up_after = get_up_after });
    return model;
}

test "an agent that falls lies where it fell, is not said to be stuck, and goes on once it stands" {
    var level: support.Level = .{};
    try level.block(.{ -12, -1, -12 }, .{ 12, 0, 12 });
    // One with a capsule over its model, one that is only moved, and one whose model is
    // under what is moved.
    try level.person("Guard", .{ -6, 0, -3 }, "\"points\":[{\"position\":[6,0,-3]}]");
    const ghost = try level.begin("Ghost", .{ -6, 0, 3 });
    try ghost.writeAll(",\"NavAgent\":{\"points\":[{\"position\":[6,0,3]}]}");
    const pair = try level.begin("Pair", .{ -6, 0, 7 });
    try pair.writeAll(",\"NavAgent\":{\"points\":[{\"position\":[6,0,7]}]}");
    var fixture = try level.open(1);
    defer fixture.deinit();
    const session = fixture.session;
    const world = &session.world;
    const people = [3][]const u8{ "Guard", "Ghost", "Pair" };
    var dolls: [3]u32 = undefined;
    for (people, &dolls) |name, *doll| doll.* = try dress(&fixture, name, !std.mem.eql(u8, name, "Ghost"), 1.5);
    try session.ops().setPlayState(.playing);
    for (0..60) |_| session.tick(step);

    for (dolls) |doll| world.getComponentMut(doll, Ragdoll).?.fall();
    var settled: [3]u32 = @splat(0);
    var stood: [3]?u32 = @splat(null);
    var was: [3][3]f32 = undefined;
    for (0..420) |tick| {
        session.tick(step);
        for (people, dolls, &settled, &stood, &was) |name, doll, *count, *up, *place| {
            const ragdoll = world.getComponent(doll, Ragdoll).?;
            const now = fixture.at(name);
            defer place.* = now;
            errdefer std.debug.print("\n{s}, tick {d}, {t}: {any} after {any}\n", .{ name, tick, ragdoll.state, now, place.* });
            if (session.nav.agents.walkerOf(fixture.named(name))) |walker| try testing.expect(walker.state != .stuck);
            if (ragdoll.state == .animated) {
                if (count.* > 0 and up.* == null) up.* = @intCast(tick);
                continue;
            }
            // At rest on the ground nothing takes it along.
            if (ragdoll.settled and count.* > 0) try testing.expect(@abs(now[0] - place[0]) + @abs(now[2] - place[2]) < 1e-3);
            count.* = if (ragdoll.settled) count.* + 1 else count.*;
        }
    }
    errdefer fixture.tell();
    for (people, settled, stood) |name, count, up| {
        try testing.expect(count > 0 and up != null);
        _ = try fixture.arrive(name, 20);
        try testing.expectApproxEqAbs(@as(f32, 6), fixture.at(name)[0], 0.5);
    }
    // The model still stands over what moves it, not beside it where it fell.
    for ([_]u32{ dolls[0], dolls[2] }) |model| {
        const beside = world.getComponent(model, Transform).?.position;
        try testing.expectApproxEqAbs(@as(f32, 0), beside[0], 1e-3);
        try testing.expectApproxEqAbs(@as(f32, 0), beside[2], 1e-3);
    }
}

test "somebody who lies in a doorway holds nobody up" {
    var level: support.Level = .{};
    try level.block(.{ -8, -1, -8 }, .{ 8, 0, 8 });
    try level.block(.{ -0.2, 0, -8 }, .{ 0.2, 3, -0.6 });
    try level.block(.{ -0.2, 0, 0.6 }, .{ 0.2, 3, 8 });
    try level.person("Guard", .{ -5, 0, 0 }, "\"points\":[{\"position\":[5,0,0]}]");
    const writer = try level.begin("Fallen", .{ 0, 0.95, 0 });
    try writer.writeAll(",\"CharacterBody\":{}");
    var fixture = try level.open(1);
    defer fixture.deinit();
    const session = fixture.session;
    const doll = try dress(&fixture, "Fallen", true, 0);
    try session.ops().setPlayState(.playing);
    session.tick(step);
    session.world.getComponentMut(doll, Ragdoll).?.fall();
    errdefer fixture.tell();
    _ = try fixture.arrive("Guard", 20);
    try testing.expectEqual(components.RagdollState.limp, session.world.getComponent(doll, Ragdoll).?.state);
    // It lay in the door all the time.
    try testing.expect(@abs(fixture.at("Fallen")[2]) < 1.5 and @abs(fixture.at("Fallen")[0]) < 1.5);
}

test "who falls off a ladder begins it again from the ground once they stand, and arrives once" {
    var level: support.Level = .{};
    try level.block(.{ -12, -1, -8 }, .{ 12, 0, 8 });
    try level.block(.{ 2, 0, -5 }, .{ 10, 4, 5 });
    try level.box("Ladder", .{ 1.8, 0, -0.3 }, .{ 2, 4, 0.3 }, "static", ",\"NavLink\":{\"kind\":\"ladder\",\"start\":[-0.7,-2,0],\"end\":[0.8,2,0]}");
    // A game starts the clip of a climb on `link`, so it is told for the second climb too.
    const count = "{\"on\":\"custom\",\"event\":\"link\",\"do\":\"add_to_variable\",\"target\":\"links\",\"value\":\"1\"}";
    try level.person("Guard", .{ -3, 0, 0 }, "\"points\":[{\"position\":[6,4,0]}],\"reactions\":[" ++ count ++ "]");
    const game = try level.begin("Game", .{ 0, 0, 0 });
    try game.writeAll(",\"Variables\":{\"vars\":[{\"name\":\"links\",\"number\":0}]}");
    var fixture = try level.open(1);
    defer fixture.deinit();
    const session = fixture.session;
    const doll = try dress(&fixture, "Guard", true, 0.5);
    try session.ops().setPlayState(.playing);
    const guard = fixture.named("Guard");
    errdefer fixture.tell();
    for (0..20 * 60) |_| {
        session.tick(step);
        const walker = session.nav.agents.walkerOf(guard) orelse continue;
        if (walker.crossing != null and walker.place[1] > 0.4) break;
    } else return error.NeverOnTheLadder;
    session.world.getComponentMut(doll, Ragdoll).?.fall();
    session.tick(step);
    try testing.expect(session.nav.agents.walkerOf(guard) == null);
    try testing.expectEqual(1, variables.getNumber(&session.world, "links").?);
    for (0..20 * 60) |_| {
        session.tick(step);
        if (session.nav.agents.walkerOf(guard) != null) break;
    } else return error.NeverUp;
    try testing.expect(fixture.walker("Guard").place[1] < 0.2);
    _ = try fixture.arrive("Guard", 30);
    try testing.expectEqual(2, variables.getNumber(&session.world, "links").?);
    try testing.expectApproxEqAbs(@as(f32, 4.95), fixture.at("Guard")[1], 0.1);
}
