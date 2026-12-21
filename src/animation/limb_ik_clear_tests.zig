//! Limb IK's clearance (`limb_ik_clear.zig`): a hand told onto a ledge's top
//! from below holds the lip until its shoulder is over the edge, a planted
//! hand whose arm would go through the rock steps to the lip, and a step over
//! the edge keeps the hand out of the rock; measured on the climber at rest
//! against planes that stand in for the physics world, every bone's box as
//! drawn (`climb_route.Clearance`).
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const system = @import("system.zig");
const library_mod = @import("library.zig");
const climb = @import("climb_fixture.zig");
const route = @import("climb_route.zig");
const FakeRock = @import("limb_ik_tick_tests.zig").FakeRock;

const World = world_mod.World;
const Entity = world_mod.Entity;
const Vec = math.Vec;
const testing = std.testing;
const dt: f32 = 1.0 / 60.0;

/// The ledge: a wall facing the climber up to `edge_y`, its top behind it.
const edge_y: f32 = 1.6;
const wall_z: f32 = 0.4;
const ledge = [_]FakeRock.Plane{
    .{ .point = math.vec3(0, 0, wall_z), .normal = math.vec3(0, 0, -1), .high = math.vec3(100, edge_y, 100) },
    .{ .point = math.vec3(0, edge_y, 0), .normal = math.vec3(0, 1, 0), .low = math.vec3(-100, -100, wall_z) },
};
/// The point on the top the hand is told to reach: 15 cm past the edge.
const wanted = math.vec3(0.3, edge_y, 0.55);
/// The body over the edge: 60 cm up and 20 cm in toward the wall, its
/// shoulder 45 cm over the edge and 20 cm from it.
const over_edge = math.vec3(0, 0.6, 0.2);
/// Ticks the body takes to go over the edge or back.
const mantle_ticks = 60;

/// How deep `point` lies in the ledge's rock (0 outside it).
fn ledgeDepth(point: [3]f32) f32 {
    if (point[2] <= wall_z or point[1] >= edge_y) return 0;
    return @min(point[2] - wall_z, edge_y - point[1]);
}

const Rig = struct {
    project: climb.ClimbProject,
    library: library_mod.Library,
    world: World,
    entity: Entity,
    rock: FakeRock,

    fn init(rig: *Rig) !void {
        rig.project = try climb.ClimbProject.init();
        errdefer rig.project.deinit();
        rig.library = library_mod.Library.init(testing.allocator);
        rig.library.setRoot(rig.project.root());
        rig.world = World.init(testing.allocator);
        rig.entity = try rig.world.createEntity();
        try rig.world.setComponent(rig.entity, components.Transform, .{});
        var renderer = components.MeshRenderer{};
        renderer.setMesh("assets/climber.glb");
        try rig.world.setComponent(rig.entity, components.MeshRenderer, renderer);
        try rig.world.setComponent(rig.entity, components.LimbIk, .{});
        // A physics mesh hits faces from both sides, each with its own normal.
        rig.rock = .{ .planes = &ledge, .both_sides = true };
    }

    fn deinit(rig: *Rig) void {
        rig.world.deinit();
        rig.library.deinit();
        rig.project.deinit();
    }

    /// The left hand, gripping with its knuckles, its elbow down and back,
    /// as thick as its widest bone (as the climb route has it).
    fn leftHand(rig: *Rig) *components.LimbIkLimb {
        const ik = rig.world.getComponentMut(rig.entity, components.LimbIk).?;
        const added = ik.add("LeftHand", "LeftHand").?;
        added.pad = math.vec3(climb.left_knuckles[0], climb.left_knuckles[1], climb.left_knuckles[2]);
        added.pole = math.vec3(0, -1, -0.5);
        added.fade = 0.1;
        added.radius = 0.045;
        return added;
    }

    fn hand(rig: *Rig) *components.LimbIkLimb {
        return &rig.world.getComponentMut(rig.entity, components.LimbIk).?.limbs[0];
    }

    fn tick(rig: *Rig) void {
        system.tickWith(&rig.world, rig.rock.hooks(&rig.library), dt);
    }

    fn move(rig: *Rig, by: Vec) void {
        rig.world.getComponentMut(rig.entity, components.Transform).?.position += by;
    }

    fn joint(rig: *Rig, name: []const u8) Vec {
        return system.boneWorldTransform(&rig.world, &rig.library, rig.entity, name).?.position;
    }

    /// The deepest any box of the left arm (upper arm, forearm, hand) goes
    /// into the ledge, as drawn now.
    fn armDepth(rig: *Rig) !f32 {
        var measured: route.Clearance = .{ .depth_of = ledgeDepth };
        try measured.add(testing.allocator, &rig.world, rig.entity, rig.library.get("assets/climber.glb").?, 0);
        return @max(measured.deepest[0].depth, @max(measured.deepest[1].depth, measured.deepest[2].depth));
    }
};

test "a hand told onto a ledge's top from below holds its lip, the arm in front of the wall; over the edge, it steps onto the top" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // The shoulder (1.45 m) is below the edge: the forearm would pass
    // through the corner to reach 15 cm onto the top.
    rig.leftHand().reachFor(wanted, math.vec3(0, 1, 0));
    var deepest: f32 = 0;
    for (0..40) |_| {
        rig.tick();
        deepest = @max(deepest, try rig.armDepth());
    }
    const held = rig.hand().*;
    try testing.expect(held.planted and held.stand_in and held.blocked);
    // On the lip: on the top, within a hand's length of the edge.
    try testing.expectApproxEqAbs(edge_y, held.goal[1], 1e-3);
    try testing.expect(held.goal[2] > wall_z and held.goal[2] < wall_z + 0.085);
    // The fingers over the top, away from the shoulder: the knuckles beyond
    // the wrist, which is in front of the wall.
    try testing.expect(held.twist != 0);
    try testing.expect(rig.joint("LeftHand")[2] < wall_z);

    // The body goes over the edge; the hand holds the lip, then once its
    // forearm clears the top steps onto the point it wants.
    var steps: u32 = 0;
    var was_stepping = false;
    for (0..2 * mantle_ticks) |frame| {
        if (frame < mantle_ticks) rig.move(over_edge * math.splat3(1.0 / @as(f32, mantle_ticks)));
        rig.tick();
        const now = rig.hand();
        if (now.stepping() and !was_stepping) steps += 1;
        was_stepping = now.stepping();
        if (now.planted and now.contact_held) try testing.expect(now.drift < 1e-3);
        deepest = @max(deepest, try rig.armDepth());
    }
    const onto = rig.hand();
    try testing.expectEqual(@as(u32, 1), steps);
    try testing.expect(onto.planted and !onto.stand_in and !onto.blocked);
    try testing.expect(math.length3(onto.goal - wanted)[0] < 1e-3);
    // No box of the arm in the rock, any tick.
    try testing.expect(deepest < route.Clearance.limit);
}

test "a hand planted on a ledge's top steps to its lip when the body drops below the edge; it never slides" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.move(over_edge);
    rig.leftHand().reachFor(wanted, math.vec3(0, 1, 0));
    for (0..40) |_| rig.tick();
    try testing.expect(rig.hand().planted and !rig.hand().stand_in);

    // Back down and out: the forearm would go through the corner.
    var steps: u32 = 0;
    var was_stepping = false;
    var deepest: f32 = 0;
    for (0..2 * mantle_ticks) |frame| {
        if (frame < mantle_ticks) rig.move(over_edge * math.splat3(-1.0 / @as(f32, mantle_ticks)));
        rig.tick();
        const now = rig.hand();
        if (now.stepping() and !was_stepping) steps += 1;
        was_stepping = now.stepping();
        if (now.planted and now.contact_held) try testing.expect(now.drift < 1e-3);
        deepest = @max(deepest, try rig.armDepth());
    }
    const held = rig.hand();
    try testing.expect(steps >= 1);
    try testing.expect(held.planted and held.stand_in);
    try testing.expect(held.goal[2] > wall_z and held.goal[2] < wall_z + 0.085);
    try testing.expect(deepest < route.Clearance.limit);
}

test "a hand's step from the wall onto the ledge's top goes over the edge, pushed out of the rock on the way" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.move(over_edge);
    rig.leftHand().reachFor(math.vec3(0.3, 1.5, wall_z), math.vec3(0, 0, -1));
    for (0..40) |_| rig.tick();
    try testing.expect(rig.hand().planted);

    rig.hand().reachFor(wanted, math.vec3(0, 1, 0));
    var pushed: f32 = 0;
    var deepest: f32 = 0;
    for (0..60) |_| {
        rig.tick();
        pushed = @max(pushed, rig.hand().pushed);
        deepest = @max(deepest, try rig.armDepth());
    }
    try testing.expect(pushed > 0.01);
    try testing.expect(deepest < route.Clearance.limit);
    try testing.expect(rig.hand().planted);
    try testing.expect(math.length3(rig.hand().goal - wanted)[0] < 1e-3);
}

test "with no raycast nothing is cleared: the hand goes where it is told" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.leftHand().reachFor(wanted, math.vec3(0, 1, 0));
    for (0..40) |_| system.tickWith(&rig.world, .{ .library = &rig.library }, dt);
    const hand = rig.hand();
    try testing.expect(!hand.stand_in and !hand.blocked);
    try testing.expectEqual(@as(f32, 0), hand.twist);
    try testing.expect(math.length3(hand.goal - wanted)[0] < 1e-6);
}
