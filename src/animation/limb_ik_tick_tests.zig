//! Limb IK in the tick (docs/RENDERING.md → "Animation" → "Limb IK"): reach,
//! find, plant, step, the body after an unreachable goal, fingers on an edge
//! and the look, on the climber against planes that stand in for the physics
//! world.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const system = @import("system.zig");
const library_mod = @import("library.zig");
const limb_ik = @import("limb_ik.zig");
const climb = @import("climb_fixture.zig");
const layers = @import("layers.zig");
const machine_mod = @import("states_machine.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Vec = math.Vec;
const testing = std.testing;
const dt: f32 = 1.0 / 60.0;

/// A stand-in for the physics world: bounded planes, hit from their front
/// (or from both sides, each reporting its own normal, as a physics mesh does).
pub const FakeRock = struct {
    pub const Plane = struct { point: Vec, normal: Vec, low: Vec = math.vec3(-100, -100, -100), high: Vec = math.vec3(100, 100, 100) };
    planes: []const Plane,
    casts: u32 = 0,
    both_sides: bool = false,

    pub fn cast(ctx: *anyopaque, origin: Vec, direction: Vec, max_distance: f32) ?system.RayHit {
        const self: *FakeRock = @ptrCast(@alignCast(ctx));
        self.casts += 1;
        var best: ?system.RayHit = null;
        var nearest = max_distance;
        for (self.planes) |plane| {
            const facing = math.dot3(direction, plane.normal)[0];
            if (!(facing < -1e-6) and !(self.both_sides and facing > 1e-6)) continue;
            const distance = math.dot3(plane.point - origin, plane.normal)[0] / facing;
            if (distance < 0 or distance > nearest) continue;
            const point = origin + direction * math.splat3(distance);
            const inside = @reduce(.And, point >= plane.low - math.splat3(1e-6)) and @reduce(.And, point <= plane.high + math.splat3(1e-6));
            if (!inside) continue;
            nearest = distance;
            best = .{ .point = point, .normal = plane.normal };
        }
        return best;
    }

    pub fn hooks(self: *FakeRock, library: *library_mod.Library) system.Hooks {
        return .{ .library = library, .raycast = .{ .ctx = self, .cast = cast } };
    }
};

const Rig = struct {
    project: climb.ClimbProject,
    library: library_mod.Library,
    world: World,
    entity: Entity,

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
    }

    fn deinit(rig: *Rig) void {
        rig.world.deinit();
        rig.library.deinit();
        rig.project.deinit();
    }

    fn ik(rig: *Rig) *components.LimbIk {
        return rig.world.getComponentMut(rig.entity, components.LimbIk).?;
    }

    fn leftHand(rig: *Rig) *components.LimbIkLimb {
        const added = rig.ik().add("LeftHand", "LeftHand").?;
        added.pad = math.vec3(climb.left_palm[0], climb.left_palm[1], climb.left_palm[2]);
        added.pole = math.vec3(0, -1, -0.5);
        added.fade = 0.1;
        return added;
    }

    fn limb(rig: *Rig, index: usize) *components.LimbIkLimb {
        return &rig.ik().limbs[index];
    }

    fn move(rig: *Rig, by: Vec) void {
        rig.world.getComponentMut(rig.entity, components.Transform).?.position += by;
    }
};

const wall = [_]FakeRock.Plane{.{ .point = math.vec3(0, 0, 0.4), .normal = math.vec3(0, 0, -1) }};

test "a hand reaches a point on a wall: it fades in over its fade, plants on arrival, the palm flat to the wall" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var rock = FakeRock{ .planes = &wall };
    const point = math.vec3(0.45, 1.8, 0.4);
    rig.leftHand().reachFor(point, math.vec3(0, 0, -1));

    system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    try testing.expectApproxEqAbs(@as(f32, 1.0 / 6.0), rig.limb(0).shown, 1e-4);
    try testing.expect(!rig.limb(0).planted);
    for (0..7) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    const hand = rig.limb(0);
    try testing.expectEqual(@as(f32, 1), hand.shown);
    try testing.expect(hand.planted);
    try testing.expect(hand.gap < 1e-3);
    try testing.expect(hand.palm >= 0 and hand.palm < 0.5);
    try testing.expectApproxEqAbs(@as(f32, 0), hand.surface, 1e-3);
    try testing.expect(hand.reach_ratio > 0.5 and hand.reach_ratio < 1);
    const solve = rig.world.getComponent(rig.entity, limb_ik.Solve).?;
    try testing.expectEqual(@as(u32, 1), solve.count);
    try testing.expectEqual(climb.node("LeftHand"), solve.limbs[0].end);
}

test "a planted hand holds its world point while the body moves, then steps when pulled too far" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var rock = FakeRock{ .planes = &wall };
    const offset = math.vec3(0.45, 1.8, 0.4);
    rig.leftHand().reachFor(offset, math.vec3(0, 0, -1));
    for (0..10) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    try testing.expect(rig.limb(0).planted);
    const held = rig.limb(0).goal;

    // The body slides along the wall 1 cm a tick; the script keeps asking for
    // the point beside it.
    var steps: u32 = 0;
    var worst_drift: f32 = 0;
    var position = math.vec3_zero;
    for (0..60) |_| {
        position += math.vec3(0.01, 0, 0);
        rig.move(math.vec3(0.01, 0, 0));
        rig.limb(0).target = position + offset;
        const was_planted = rig.limb(0).planted;
        system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
        const hand = rig.limb(0);
        if (was_planted and hand.planted) worst_drift = @max(worst_drift, hand.drift);
        if (was_planted and !hand.planted) steps += 1;
    }
    // Held to the micrometre while planted; 30 cm of pull made a step.
    try testing.expect(worst_drift < 1e-4);
    try testing.expect(steps >= 1);
    try testing.expect(math.length3(rig.limb(0).goal - held)[0] > 0.2);
}

test "find casts toward its target and lands on the surface it hits, whatever its angle" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const tilt = std.math.degreesToRadians(40);
    const normal = math.vec3(0, -@sin(tilt), -@cos(tilt));
    // An overhang: the surface faces down and out.
    const planes = [_]FakeRock.Plane{.{ .point = math.vec3(0, 1.9, 0.42), .normal = normal }};
    var rock = FakeRock{ .planes = &planes };
    const hand = rig.leftHand();
    hand.findNear(math.vec3(0.42, 1.9, 0.6), math.vec3_zero);
    hand.turn = 180;
    for (0..12) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    const found = rig.limb(0);
    try testing.expect(found.found);
    try testing.expect(found.planted);
    try testing.expect(found.palm >= 0 and found.palm < 1);
    try testing.expect(@abs(found.surface) < 1e-3);
    try testing.expect(math.length3(found.goal_normal - normal)[0] < 1e-4);
}

test "drift counts only a plant held across a tick: the tick a step lands reads none" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var rock = FakeRock{ .planes = &wall };
    const point = math.vec3(0.45, 1.8, 0.4);
    const hand = rig.leftHand();
    hand.step_height = 0.08;
    hand.reachFor(point, math.vec3(0, 0, -1));
    for (0..10) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    try testing.expect(rig.limb(0).planted);

    // A point 10 cm along: the hand steps there, over the wall in an arc.
    const next = point + math.vec3(0, 0.1, 0);
    rig.limb(0).reachFor(next, math.vec3(0, 0, -1));
    var stepped = false;
    var landed = false;
    var worst_drift: f32 = 0;
    for (0..60) |_| {
        system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
        const now = rig.limb(0);
        if (now.stepping()) stepped = true;
        if (now.planted and stepped) landed = true;
        if (now.planted) worst_drift = @max(worst_drift, now.drift);
    }
    try testing.expect(stepped and landed);
    // The arc's last frame is centimetres off the wall: none of that is drift.
    try testing.expect(worst_drift < 1e-4);
    try testing.expect(math.length3(rig.limb(0).goal - next)[0] < 1e-4);
}

test "a surface met from behind faces the limb: the found normal turns toward the ray" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // The wall's own normal faces away from the climber, as a physics mesh
    // reports a face its ray met from behind.
    const backwards = [_]FakeRock.Plane{.{ .point = math.vec3(0, 0, 0.4), .normal = math.vec3(0, 0, 1) }};
    var rock = FakeRock{ .planes = &backwards, .both_sides = true };
    const hand = rig.leftHand();
    hand.findNear(math.vec3(0.45, 1.8, 0.4), math.vec3(0, 0, 0.3));
    for (0..12) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    const found = rig.limb(0);
    try testing.expect(found.found and found.planted);
    try testing.expect(math.length3(found.goal_normal - math.vec3(0, 0, -1))[0] < 1e-4);
    // The palm on the wall, not the back of the hand.
    try testing.expect(found.palm >= 0 and found.palm < 1);
    try testing.expect(@abs(found.surface) < 1e-3);
}

test "a hand that finds its hold lets go when the rock is gone, and keeps one its cast merely misses" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var rock = FakeRock{ .planes = &wall };
    const point = math.vec3(0.45, 1.8, 0.4);
    rig.leftHand().findNear(point, math.vec3(0, 0, 0.3));
    for (0..12) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    try testing.expect(rig.limb(0).planted);

    // It looks where there is nothing, and the wall is still under it.
    rig.limb(0).target = point - math.vec3(0, 0, 1.5);
    for (0..3) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    try testing.expect(!rig.limb(0).found and rig.limb(0).planted);
    rig.limb(0).target = point;

    // The wall a metre off: nothing under it, nothing where it looks.
    const away = [_]FakeRock.Plane{.{ .point = math.vec3(0, 0, 1.4), .normal = math.vec3(0, 0, -1) }};
    rock.planes = &away;
    system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    try testing.expect(!rig.limb(0).planted);
    // The clip has it back after its fade of a tenth of a second.
    for (0..8) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    try testing.expectEqual(@as(f32, 0), rig.limb(0).shown);

    // The wall back again, it takes hold again.
    rock.planes = &wall;
    for (0..12) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    try testing.expect(rig.limb(0).planted);

    // A hand told a point holds that point, whatever is there.
    rig.limb(0).reachFor(point, math.vec3(0, 0, -1));
    for (0..12) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    rock.planes = &away;
    for (0..3) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    try testing.expect(rig.limb(0).planted);
}

test "fingers close over an edge until they touch it, and to their grip with nothing there" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // A ledge: its top at y 1.4 up to x 0.66, its front facing +x below.
    const planes = [_]FakeRock.Plane{
        .{ .point = math.vec3(0, 1.4, 0), .normal = math.vec3(0, 1, 0), .high = math.vec3(0.66, 100, 100) },
        .{ .point = math.vec3(0.66, 0, 0), .normal = math.vec3(1, 0, 0), .high = math.vec3(100, 1.4, 100) },
    };
    var rock = FakeRock{ .planes = &planes };
    const hand = rig.leftHand();
    hand.reachFor(math.vec3(0.6, 1.4, 0), math.vec3(0, 1, 0));
    hand.setFingers(climb.left_fingers);
    hand.grip = 15;
    for (0..12) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    try testing.expect(rig.limb(0).planted);
    const solve = rig.world.getComponent(rig.entity, limb_ik.Solve).?;
    // Index, middle, ring and pinky hook over the edge; the thumb lies on the top.
    for (0..4) |finger| try testing.expect(std.math.radiansToDegrees(solve.limbs[0].curls[finger]) > 25);
    try testing.expect(rig.limb(0).touching >= 4);

    // In the air: nothing to touch, every finger at its grip.
    rig.limb(0).release();
    rig.limb(0).reachFor(math.vec3(0.5, 1.9, 0.2), math.vec3(0, 1, 0));
    for (0..30) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    const free = rig.world.getComponent(rig.entity, limb_ik.Solve).?;
    for (0..5) |finger| try testing.expectApproxEqAbs(@as(f32, 15), std.math.radiansToDegrees(free.limbs[0].curls[finger]), 1e-3);
}

test "a goal out of reach moves the body toward it, within body reach, at body speed; no bone stretched" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var rock = FakeRock{ .planes = &wall };
    // 0.1 m past what the arm reaches from where the chest holds it.
    const hand = rig.leftHand();
    hand.reachFor(math.vec3(0.18, 1.45 + 0.585 + 0.1, 0.0), math.vec3_zero);
    rig.ik().body_reach = 0.25;
    rig.ik().body_speed = 1.5;
    system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    // One tick moves it at most 1.5 m/s of it.
    try testing.expect(math.length3(rig.ik().offset)[0] <= 1.5 * dt + 1e-6);
    for (0..60) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    try testing.expect(rig.limb(0).gap < 0.01);
    try testing.expect(rig.ik().offset[1] > 0.08);
    // Far past it: the body goes its 0.25 m and stops; the arm is straight at it.
    rig.limb(0).target = math.vec3(0.18, 3.5, 0);
    for (0..90) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    try testing.expectApproxEqAbs(@as(f32, 0.25), math.length3(rig.ik().offset)[0], 1e-4);
    try testing.expect(rig.limb(0).reach_ratio > 1);
}

test "the head and eyes look at an entity; a missing bone is named, not guessed" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var rock = FakeRock{ .planes = &wall };
    const thing = try rig.world.createEntity();
    try rig.world.setComponent(thing, components.Transform, .{ .position = math.vec3(1, 1.6, 2) });
    rig.ik().setLookBones("Neck 30, Head 50, LeftEye 25, RightEye 25, Tail 10");
    rig.ik().look_entity = thing;
    rig.ik().look_weight = 1;
    _ = rig.ik().add("Tail", "Tail");
    system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    const solve = rig.world.getComponent(rig.entity, limb_ik.Solve).?;
    try testing.expectEqual(@as(u32, 4), solve.look.count);
    try testing.expectApproxEqAbs(@as(f32, 1), solve.look.target[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 2), solve.look.target[2], 1e-5);
    try testing.expect(rig.limb(0).missing);
}

test "same input, same bytes: two worlds that climb alike leave the same solve and state" {
    var first: Rig = undefined;
    try first.init();
    defer first.deinit();
    var second: Rig = undefined;
    try second.init();
    defer second.deinit();
    var rock = FakeRock{ .planes = &wall };
    for ([_]*Rig{ &first, &second }) |rig| {
        rig.leftHand().reachFor(math.vec3(0.45, 1.8, 0.4), math.vec3(0, 0, -1));
        for (0..40) |tick| {
            rig.move(math.vec3(0.004, 0.002 * @as(f32, @floatFromInt(tick % 3)), 0));
            system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
        }
    }
    const one = first.world.getComponent(first.entity, limb_ik.Solve).?;
    const two = second.world.getComponent(second.entity, limb_ik.Solve).?;
    try testing.expect(one.eql(two));
    // Field by field: a struct's padding is no part of its state.
    const left = first.limb(0);
    const right = second.limb(0);
    try testing.expectEqual(left.planted, right.planted);
    try testing.expectEqual(left.goal, right.goal);
    try testing.expectEqual(left.goal_normal, right.goal_normal);
    try testing.expectEqual(left.shown, right.shown);
    try testing.expectEqual(left.step_left, right.step_left);
    try testing.expectEqual(left.gap, right.gap);
    try testing.expectEqual(left.palm, right.palm);
    try testing.expectEqual(first.ik().offset, second.ik().offset);
}

/// A machine that cross-fades the climber from standing to hanging.
const hang_machine =
    \\{
    \\  "parameters": [{ "name": "hang", "kind": "bool" }],
    \\  "states": [
    \\    { "name": "Stand", "clip": "Idle" },
    \\    { "name": "Hang", "clip": "Hang" }
    \\  ],
    \\  "transitions": [{ "from": "Stand", "to": "Hang", "when": "hang", "fade": 0.25 }]
    \\}
;
const hang_path = "assets/hang.states.json";

/// Where the left wrist is in the clips alone (no limb IK), model space.
fn clipWrist(rig: *Rig) !Vec {
    const model = &rig.library.get("assets/climber.glb").?.model;
    const plan = layers.clipPlanOf(testing.allocator, &rig.world, rig.entity, model).?;
    var pose = try layers.evaluate(testing.allocator, model, &plan);
    defer pose.deinit(testing.allocator);
    const world = try limb_ik.worldOf(testing.allocator, model, &pose);
    defer testing.allocator.free(world);
    return limb_ik.positionOf(world[climb.node("LeftHand")]);
}

test "a state machine picks the clip and limb IK bends it after: a planted hand holds its point through the machine's cross-fade" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var machine: machine_mod.Machine = .{};
    var diag: machine_mod.Diag = .{};
    try machine_mod.parse(testing.allocator, hang_machine, &machine, &diag);
    try rig.library.machines.put(testing.allocator, hang_path, machine);
    try rig.world.setComponent(rig.entity, components.Animator, .{});
    var states = components.AnimationStates{};
    states.setMachine(hang_path);
    try rig.world.setComponent(rig.entity, components.AnimationStates, states);

    var rock = FakeRock{ .planes = &wall };
    const point = math.vec3(0.45, 1.8, 0.4);
    rig.leftHand().reachFor(point, math.vec3(0, 0, -1));
    for (0..8) |_| system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
    try testing.expect(rig.limb(0).planted);
    try testing.expectEqualStrings("Idle", rig.world.getComponent(rig.entity, components.Animator).?.getClip());
    const standing = try clipWrist(&rig);
    // The wrist sits a palm's length from the contact the hand holds.
    const palm_length = math.length3(math.vec3(climb.left_palm[0], climb.left_palm[1], climb.left_palm[2]))[0];

    try testing.expect(rig.world.getComponentMut(rig.entity, components.AnimationStates).?.setParameter("hang", 1));
    var mid_fade = false;
    for (0..30) |_| {
        system.tickWith(&rig.world, rock.hooks(&rig.library), dt);
        const animator = rig.world.getComponent(rig.entity, components.Animator).?;
        if (animator.fadeWeight() > 0.2 and animator.fadeWeight() < 0.8) mid_fade = true;
        const hand = rig.limb(0);
        try testing.expect(hand.planted);
        try testing.expect(hand.gap < 1e-3);
        try testing.expect(hand.drift < 1e-4);
        // As it is drawn: the machine's clip, then the limbs (`planOf`).
        const wrist = system.boneWorldTransform(&rig.world, &rig.library, rig.entity, "LeftHand").?.position;
        try testing.expectApproxEqAbs(palm_length, math.length3(wrist - point)[0], 1e-3);
    }
    try testing.expect(mid_fade);
    try testing.expectEqualStrings("Hang", rig.world.getComponentMut(rig.entity, components.AnimationStates).?.findLayer("").?.getState());
    try testing.expectEqualStrings("Hang", rig.world.getComponent(rig.entity, components.Animator).?.getClip());
    // The machine's clip did move the arm under the held hand.
    try testing.expect(math.length3(try clipWrist(&rig) - standing)[0] > 0.05);
}
