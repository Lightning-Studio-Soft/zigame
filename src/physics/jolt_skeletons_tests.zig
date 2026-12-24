//! Characters that fall, in Jolt (`jolt_skeletons.zig`): when the bodies are
//! there and when they are not, how a fall begins, what a body at rest costs,
//! how one gets up and where it stands then. Every number is measured on the
//! drawn skeleton, the way the renderer would draw it (`ragdoll_fixture.zig`).
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const body_pose = @import("../animation/body_pose.zig");
const body_sample = @import("../animation/body_sample.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const steady_memory = @import("../util/steady_memory.zig");
const body_plan = @import("body_plan.zig");
const fixture = @import("ragdoll_fixture.zig");
const getting_up = @import("getting_up.zig");
const jolt_skeletons = @import("jolt_skeletons.zig");
const physics = @import("physics.zig");
const ragdoll_control = @import("ragdoll_control.zig");

const Stage = fixture.Stage;
const Who = fixture.Who;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

/// Fall, and lie there until it has settled; how many steps that took.
fn fallAndSettle(stage: *Stage, most: usize) !usize {
    stage.ragdoll().fall();
    for (0..most) |index| {
        stage.tick();
        if (stage.ragdoll().settled) return index;
    }
    return error.NeverSettled;
}

test "a character that plays its clips has no bodies, and its capsule walks as ever" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(30);
    try expectEqual(@as(usize, 0), stage.jolt().skeletons.body_count);
    try expectEqual(@as(usize, 1), stage.jolt().characters.count());
    try expect(stage.character().grounded);
    try expect(stage.world.getComponent(stage.model, body_pose.BodyPose) == null);
}

test "a character told to fall lies on the floor, no joint flies, and it settles and sleeps" {
    for (Who.all) |who| {
        const stage = try Stage.init(who);
        defer stage.deinit();
        stage.run(20);
        const stood = stage.library.body(body_sample.meshOf(&stage.world, stage.model).?, "").?.height * stage.modelScale();
        stage.ragdoll().fall();
        _ = try stage.moved();
        var film = fixture.Film.init();
        defer film.deinit();
        if (who == .fox or who == .swarmling) {
            film.back = 2;
            film.look[1] = 0.3;
        }
        var fastest: Stage.Moved = .{};
        var settled_at: ?u32 = null;
        for (0..300) |index| {
            if (index % 10 == 0 and index < 160) try film.take(stage);
            stage.tick();
            const moved = try stage.moved();
            if (moved.distance > fastest.distance) fastest = moved;
            if (settled_at == null and stage.ragdoll().settled) settled_at = @intCast(index);
        }
        try film.keep(@tagName(who));
        std.debug.print("\n[fall] {s}: settled after {?d} steps, fastest joint {s} {d:.3} m a step, side {s}, pelvis {d:.3} of {d:.3}", .{
            @tagName(who), settled_at, fastest.joint, fastest.distance, @tagName(stage.ragdoll().side), stage.ragdoll().position[1], stood,
        });
        try expect(settled_at.? < 200);
        // Falling from its own height nothing is faster than 9 m/s.
        try expect(fastest.distance < 0.15);
        try expect(stage.ragdoll().position[1] < stood * 0.6);
        try expect(try stage.lowestJoint() > -0.04);
        for (stage.record().parts[0..stage.record().count]) |part| try expect(!part.body.isActive());
        // Its capsule is out of the simulation; its entity went with the pelvis.
        try expectEqual(@as(usize, 0), stage.jolt().characters.count());
        const hero = stage.heroAt();
        try expectApproxEqAbs(stage.ragdoll().position[0], hero[0], 1e-3);
        try expectApproxEqAbs(stage.ragdoll().position[2], hero[2], 1e-3);
    }
}

// A leg that is straight holds what is over it up: limp, one stood there most
// of a second and bowed.
test "the knees of one that stands straight give way as it is told to fall" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(20);
    const stood = (try stage.boneAt("Hips"))[1];
    stage.ragdoll().fall();
    stage.run(36);
    const down = (try stage.boneAt("Hips"))[1];
    std.debug.print("\n[knees] the pelvis is at {d:.3} of {d:.3} after 36 steps", .{ down, stood });
    try expect(down < stood * 0.65);
}

test "a fall begins in the pose that was drawn, and every bone goes on at the speed it had" {
    const stage = try Stage.init(.fox);
    defer stage.deinit();
    stage.clips().setClip("Run");
    stage.run(20);
    // It runs, its legs swinging, at 4 m/s.
    _ = stage.simulation.move(stage.hero, math.vec3(1, 0, 4));
    stage.run(20);
    const joints = stage.library.get("assets/fox.glb").?.model.skins[0].joints;
    const first = try stage.drawn();
    stage.ragdoll().fall();
    stage.tick();
    // The clips had it for this step too: it is the last pose of theirs.
    try expectEqual(@as(usize, 0), stage.jolt().skeletons.body_count);
    const second = try stage.drawn();
    stage.tick();
    try expect(stage.jolt().skeletons.body_count > 0);
    const third = try stage.drawn();
    const limp = stage.world.getComponent(stage.model, body_pose.BodyPose).?;
    var swung: f32 = 0;
    for (joints) |joint| {
        const part = std.mem.indexOfScalar(u32, limp.bones[0..limp.count], joint) orelse continue;
        const before = limb_ik.positionOf(second[joint]) - limb_ik.positionOf(first[joint]);
        const after = limb_ik.positionOf(third[joint]) - limb_ik.positionOf(second[joint]);
        swung = @max(swung, math.length3(before - math.vec3(1.0 / 60.0, 0, 4.0 / 60.0))[0]);
        // Within 3 cm of going straight on, for bones that did 3 to 13 cm.
        errdefer std.debug.print("\n{s} (part {d}): {d:.4} then {d:.4}\n", .{ stage.library.get("assets/fox.glb").?.model.nodes[joint].name, part, before, after });
        try expect(math.length3(after - before)[0] < 0.03);
    }
    std.debug.print("\n[speed] the fastest bone goes {d:.3} m a step past the body's own", .{swung});
    try expect(swung > 0.015);
}

test "at rest nothing of it moves or is written, and a push wakes it" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(10);
    _ = try fallAndSettle(stage, 240);
    const kept = stage.ragdoll().*;
    try expectEqual(@as(u8, stage.record().count - 1), kept.joint_count);
    const revision = stage.world.write_revision;
    const shown = stage.world.getComponent(stage.model, body_pose.BodyPose).?.*;
    stage.run(60);
    try expect(std.meta.eql(kept, stage.ragdoll().*));
    try expect(shown.eql(stage.world.getComponent(stage.model, body_pose.BodyPose).?));
    try expect(stage.world.write_revision - revision < 1000);
    // One hard kick at the chest.
    try expect(stage.simulation.applyImpulseAtPoint(stage.hero, math.vec3(0, 60, 80), stage.record().places[2].at));
    stage.run(2);
    try expect(!stage.ragdoll().settled and stage.ragdoll().time > kept.time);
    stage.run(200);
    try expect(stage.ragdoll().settled);
    try expect(math.length3(stage.ragdoll().position - kept.position)[0] > 0.1);
}

test "it gets up where it lies with no jump, stands there in its capsule and plays its clips again" {
    for (Who.all) |who| {
        const stage = try Stage.init(who);
        defer stage.deinit();
        stage.run(20);
        _ = stage.simulation.move(stage.hero, math.vec3(2.5, 0, 1));
        stage.run(20);
        _ = try fallAndSettle(stage, 300);
        const lay = stage.ragdoll().position;
        const lying = try stage.drawn();
        const hips = limb_ik.positionOf(lying[stage.record().entry.plan.parts[0].bone]);
        try expect(math.length3(hips - lay)[0] < 1e-3);
        var film = fixture.Film.init();
        defer film.deinit();
        film.look = math.vec3(lay[0], if (who == .fox or who == .swarmling) 0.3 else 0.6, lay[2]);
        if (who == .fox or who == .swarmling) film.back = 2;
        _ = try stage.moved();
        stage.ragdoll().rise();
        var fastest: Stage.Moved = .{};
        var took: usize = 0;
        while (stage.ragdoll().state != .animated) : (took += 1) {
            if (took > 200) return error.NeverStood;
            if (took % 8 == 0) try film.take(stage);
            stage.tick();
            const moved = try stage.moved();
            if (moved.distance > fastest.distance) fastest = moved;
            try expect(try stage.lowestJoint() > -0.05);
        }
        for (0..20) |_| {
            stage.tick();
            const moved = try stage.moved();
            if (moved.distance > fastest.distance) fastest = moved;
        }
        try film.take(stage);
        var name: [64]u8 = undefined;
        try film.keep(try std.fmt.bufPrint(&name, "{s}_up", .{@tagName(who)}));
        const hero = stage.heroAt();
        std.debug.print("\n[up] {s}: {d} steps, fastest joint {s} {d:.3} m a step, stands {d:.2} m from where it lay", .{
            @tagName(who), took, fastest.joint, fastest.distance, math.length3(math.vec3(hero[0] - lay[0], 0, hero[2] - lay[2]))[0],
        });
        try expect(fastest.distance < 0.07);
        try expect(math.length3(math.vec3(hero[0] - lay[0], 0, hero[2] - lay[2]))[0] < 0.6);
        try expect(stage.world.getComponent(stage.model, body_pose.BodyPose) == null);
        try expectEqual(@as(usize, 0), stage.jolt().skeletons.body_count);
        try expectEqual(@as(usize, 1), stage.jolt().characters.count());
        try expect(stage.character().grounded);
        // Nothing the engine kept is left: a scene saved now is as before.
        try expect(std.meta.eql(components.Ragdoll{}, stage.ragdoll().*));
    }
}

// Each part was blended by the way it points in the world while the trunk under
// it turned upright, so an arm could come to be half a turn from where it was
// going, and went on around the other side.
test "it gets up from however it lies and no limb turns over" {
    for ([_]bool{ false, true }) |clipped| {
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        if (clipped) for (std.enums.values(components.ragdoll_mod.Side)) |side| stage.ragdoll().setClip(side, "Idle");
        var worst: Stage.Moved = .{};
        var worst_round: usize = 0;
        const parts = [_][]const u8{ "left arm", "chest", "right leg", "head", "right arm", "LeftFoot" };
        for (0..12) |round| {
            stage.run(30);
            const character = ragdoll_control.of(&stage.world, &stage.library, stage.hero).?;
            const angle = 2.4 * @as(f32, @floatFromInt(round));
            const speed = 2.2 + 0.6 * @as(f32, @floatFromInt(round % 3));
            const way = math.vec3(@sin(angle), 0.2, @cos(angle));
            const part = character.partNamed(parts[round % parts.len]) orelse return error.TestUnexpectedResult;
            try expect(ragdoll_control.fall(&stage.world, stage.simulation, &character, .{ .impulse = way * math.splat3(speed * character.body.mass), .part = part }));
            for (0..500) |_| {
                stage.tick();
                if (stage.ragdoll().settled) break;
            } else return error.NeverSettled;
            stage.ragdoll().rise();
            _ = try stage.moved();
            for (0..200) |_| {
                stage.tick();
                const moved = try stage.moved();
                if (moved.distance > worst.distance) {
                    worst = moved;
                    worst_round = round;
                }
                if (stage.ragdoll().state == .animated) break;
            } else return error.NeverStood;
        }
        std.debug.print("\n[rises] twelve times {s} a clip: {s} goes {d:.3} m in one step at most (time {d})", .{ if (clipped) "with" else "without", worst.joint, worst.distance, worst_round });
        try expect(worst.distance < 0.12);
    }
}

// All of it went into the arm, which weighs two kilos: it went round the body
// at 28 m/s.
test "a hard push on an arm throws the body and doesn't whip the arm round it" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(20);
    const character = ragdoll_control.of(&stage.world, &stage.library, stage.hero).?;
    const thrown: f32 = 3.5;
    try expect(ragdoll_control.push(&stage.world, stage.simulation, &character, .{ .impulse = math.vec3(0, 0, character.body.mass * thrown), .part = character.partNamed("left arm").? }));
    _ = try stage.moved();
    var fastest: Stage.Moved = .{};
    var goes: f32 = 0;
    for (0..12) |index| {
        stage.tick();
        const moved = try stage.moved();
        if (moved.distance > fastest.distance) fastest = moved;
        if (index != 5) continue;
        // The whole of it goes as fast as the push made it.
        for (stage.record().parts[0..stage.record().count], stage.record().entry.plan.list()) |part, planned| goes += part.body.getLinearVelocity()[2] * planned.mass / character.body.mass;
    }
    std.debug.print("\n[thrown] {s} goes {d:.3} m a step at most, the whole of it {d:.2} m/s", .{ fastest.joint, fastest.distance, goes });
    try expect(fastest.distance < 0.2);
    try expectApproxEqAbs(thrown, goes, 0.25);
}

// A shot told as its shooter saw it hit the arm where that was some ticks ago.
test "a push at a point its part has left lands on the part's edge" {
    var ends: [2][body_plan.max_parts]body_plan.Place = undefined;
    for (&ends, [_]f32{ 0.5, 50 }) |*places, off| {
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        stage.run(20);
        const character = ragdoll_control.of(&stage.world, &stage.library, stage.hero).?;
        const arm = character.partNamed("LeftForearm").?;
        stage.ragdoll().fall();
        stage.run(20);
        const middle = stage.record().places[arm].point(stage.record().entry.plan.parts[arm].middle);
        _ = ragdoll_control.push(&stage.world, stage.simulation, &character, .{ .impulse = math.vec3(0, 0, 3), .part = arm, .point = middle - math.vec3(0, off, 0) });
        stage.run(3);
        places.* = stage.record().places;
    }
    for (ends[0], ends[1]) |near, far| try expect(math.length3(near.at - far.at)[0] < 1e-3);
}

test "it gets up by itself after lying still as long as it was told to" {
    const stage = try Stage.init(.fighter);
    defer stage.deinit();
    stage.ragdoll().get_up_after = 1.5;
    stage.run(10);
    _ = try fallAndSettle(stage, 240);
    // Lying still counts from when it was, not from when it slept.
    while (stage.ragdoll().state == .limp) {
        try expect(stage.record().still < 1.5 + 1.5 * fixture.step_seconds);
        stage.tick();
    }
    try expect(stage.record().still >= 1.5);
    try expectEqual(components.RagdollState.getting_up, stage.ragdoll().state);
}

test "under a low ceiling it lies on, and gets up when there is room" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(10);
    _ = try fallAndSettle(stage, 240);
    const lay = stage.ragdoll().position;
    const lid = try stage.addBlock(math.vec3(lay[0], 1.15, lay[2]), math.vec3(4, 0.1, 4));
    stage.run(2);
    stage.ragdoll().rise();
    stage.run(60);
    try expectEqual(components.RagdollState.limp, stage.ragdoll().state);
    try expect(stage.ragdoll().settled);
    stage.world.destroyEntity(lid);
    stage.run(20);
    try expectEqual(components.RagdollState.getting_up, stage.ragdoll().state);
}

// Every try was an order to get up that the next step took back: once in
// sixteen steps it said that it was getting up, and then that it had come to
// rest again.
test "with no room to get up it lies as it lay for as long as it tries" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(10);
    _ = try fallAndSettle(stage, 240);
    stage.run(30);
    const lay = stage.ragdoll().position;
    _ = try stage.addBlock(math.vec3(lay[0], 1.15, lay[2]), math.vec3(4, 0.1, 4));
    stage.run(2);
    for ([_]f32{ 0, 0.2 }) |after| {
        stage.ragdoll().get_up_after = after;
        const lies = stage.ragdoll().*;
        try expect(lies.settled and lies.time > 0.5);
        for (0..80) |step| {
            if (after == 0 and step % 20 == 0) stage.ragdoll().rise();
            stage.tick();
            const now = stage.ragdoll();
            errdefer std.debug.print("\n[no room] step {d}: {t}, settled {}, for {d:.3} s, not {d:.3}\n", .{ step, now.state, now.settled, now.time, lies.time });
            try expect(std.meta.eql(lies, now.*));
        }
    }
}

// It looked for the ground as deep as its entity is over its feet: a model with
// no capsule has its own at its feet, and never found any.
test "one with no capsule gets up where it lies too" {
    for (Who.all) |who| {
        const stage = try Stage.initBare(who);
        defer stage.deinit();
        stage.run(20);
        const stood = stage.ragdoll().*;
        _ = try fallAndSettle(stage, 300);
        const lay = stage.ragdoll().position;
        stage.ragdoll().rise();
        _ = try stage.moved();
        var fastest: Stage.Moved = .{};
        var took: usize = 0;
        while (stage.ragdoll().state != .animated) : (took += 1) {
            errdefer std.debug.print("\n[bare] {t} after {d} steps: {t}, asked {}\n", .{ who, took, stage.ragdoll().state, stage.record().asked });
            if (took > 200) return error.NeverStood;
            stage.tick();
            const moved = try stage.moved();
            if (moved.distance > fastest.distance) fastest = moved;
            try expect(try stage.lowestJoint() > -0.05);
        }
        const at = stage.heroAt();
        const aside = math.length3(math.vec3(at[0] - lay[0], 0, at[2] - lay[2]))[0];
        std.debug.print("\n[bare] {t}: up after {d} steps, fastest joint {s} {d:.3} m a step, its feet at {d:.3}, {d:.2} m from where it lay", .{ who, took, fastest.joint, fastest.distance, at[1], aside });
        try expect(fastest.distance < 0.07);
        try expect(@abs(at[1]) < 0.002 and aside < 0.6);
        try expect(std.meta.eql(stood, stage.ragdoll().*));
    }
    std.debug.print("\n", .{});
}

test "a wall beside the body keeps it from standing up in it" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(10);
    _ = try fallAndSettle(stage, 240);
    const lay = stage.ragdoll().position;
    // The wall is where it would stand: from the pelvis on to -X.
    _ = try stage.addBlock(math.vec3(lay[0] - 1.02, 1, lay[2]), math.vec3(1, 1, 4));
    stage.run(2);
    stage.ragdoll().rise();
    stage.run(2);
    try expectEqual(components.RagdollState.getting_up, stage.ragdoll().state);
    const radius = stage.character().radius;
    try expect(stage.heroAt()[0] - radius > lay[0] - 0.03);
}

test "a body the game puts somewhere else goes there, and so does one it pushes" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(10);
    _ = try fallAndSettle(stage, 240);
    const lay = stage.ragdoll().position;
    stage.world.getComponentMut(stage.hero, components.Transform).?.position += math.vec3(6, 1, 0);
    stage.run(1);
    try expectApproxEqAbs(lay[0] + 6, stage.ragdoll().position[0], 0.02);
    try expectApproxEqAbs(lay[1] + 1, stage.ragdoll().position[1], 0.02);
    stage.run(200);
    try expect(stage.ragdoll().settled);
    try expectApproxEqAbs(lay[0] + 6, stage.ragdoll().position[0], 0.3);
    try expectApproxEqAbs(lay[1], stage.ragdoll().position[1], 0.15);

    try expect(stage.simulation.setVelocity(stage.hero, math.vec3(0, 3, 0)));
    stage.run(1);
    try expectApproxEqAbs(@as(f32, 3), stage.simulation.getVelocity(stage.hero).?[1], 0.3);
}

// A body that sleeps touches nothing, like any other that does
// (docs/PHYSICS.md -> "Collision events").
test "sixteen parts on a floor are one touch, told when it begins and when it ends" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(10);
    stage.ragdoll().fall();
    var began: usize = 0;
    var ended: usize = 0;
    const count = struct {
        fn of(self: *Stage, begins: *usize, ends: *usize) void {
            for (self.simulation.events()) |event| {
                const pair = (event.a == self.hero and event.b == self.floor) or (event.a == self.floor and event.b == self.hero);
                if (!pair) continue;
                if (event.began) begins.* += 1 else ends.* += 1;
            }
        }
    }.of;
    errdefer std.debug.print("\n[touch] began {d} ended {d}\n", .{ began, ended });
    for (0..120) |_| {
        stage.tick();
        count(stage, &began, &ended);
        try expect(began <= ended + 1);
    }
    try expect(began >= 1 and began == ended + 1);
    try expect(stage.simulation.overlaps(stage.hero, stage.floor));
    try expect(stage.simulation.setVelocity(stage.hero, math.vec3(0, 5, 0)));
    for (0..12) |_| {
        stage.tick();
        count(stage, &began, &ended);
    }
    try expectEqual(began, ended);
    try expect(!stage.simulation.overlaps(stage.hero, stage.floor));
}

test "two runs of one pile of characters are the same bit for bit" {
    var last: ?[6]components.Ragdoll = null;
    for (0..2) |_| {
        const stage = try Stage.init(.fighter);
        defer stage.deinit();
        var models: [6]u32 = undefined;
        for (&models, 0..) |*model, index| {
            const hero = try stage.world.createNamedEntity("One of them");
            model.* = try stage.addCharacter(hero, math.vec3(0.5 * @as(f32, @floatFromInt(index)), 0, 0));
            stage.world.getComponentMut(hero, components.CharacterBody).?.collide_characters = false;
        }
        stage.run(5);
        for (models, 0..) |model, index| {
            stage.world.getComponentMut(model, components.Ragdoll).?.fall();
            // One of them is taken away as it falls.
            if (index == 3) stage.world.destroyEntity(models[1]);
            stage.run(2);
        }
        stage.run(60);
        var now: [6]components.Ragdoll = @splat(.{});
        for (models, &now) |model, *kept| kept.* = (stage.world.getComponent(model, components.Ragdoll) orelse continue).*;
        if (last) |before| {
            for (before, now) |was, is| {
                try expectEqual(was.position, is.position);
                try expectEqual(was.rotation, is.rotation);
                try expectEqual(was.joint_count, is.joint_count);
            }
        }
        last = now;
    }
}

/// Go on for some steps, put the simulation and the world back and go on
/// again: every bone is drawn where it was the first time, to the bit.
fn goesOnAsItDid(stage: *Stage, comptime when: []const u8) !void {
    const allocator = std.testing.allocator;
    const saved = try stage.simulation.saveState(allocator);
    defer allocator.free(saved);
    var world = try WorldSnapshot.capture(allocator, &stage.world);
    defer world.deinit(allocator);
    var first: [25][]math.Mat = undefined;
    for (&first) |*pose| {
        stage.tick();
        pose.* = try stage.drawn();
    }
    try stage.simulation.restoreState(saved);
    try world.restore(&stage.world);
    for (first, 1..) |then, step| {
        stage.tick();
        for (then, try stage.drawn()) |was, is| {
            if (std.mem.eql(u8, std.mem.asBytes(&was), std.mem.asBytes(&is))) continue;
            std.debug.print("\n{t}, put back " ++ when ++ ": step {d} draws a bone {d:.5} m from where it was\n", .{ stage.who, step, math.length3(was[3] - is[3])[0] });
            return error.TestUnexpectedResult;
        }
    }
}

/// How many of its parts have been in each other since it fell, pair by pair.
fn overlapping(stage: *Stage) usize {
    var pairs: usize = 0;
    for (stage.record().apart) |others| pairs += others.count();
    return pairs;
}

test "one put back as it falls, lies or gets up goes on as it did, to the bit" {
    for ([_]Who{ .climber, .fox, .climber }, 0..) |who, turn| {
        const stage = try Stage.init(who);
        defer stage.deinit();
        // The last one falls with its hands in its thighs, and they come out.
        const hands_in = turn == 2;
        if (hands_in) {
            var posed = components.PosedBones{};
            try posed.set("LeftUpperArm", .{ .turn = .{ 0, 0, -92 } }, 0);
            try posed.set("RightUpperArm", .{ .turn = .{ 0, 0, 92 } }, 0);
            try stage.world.setComponent(stage.model, components.PosedBones, posed);
        }
        stage.run(20);
        stage.ragdoll().fall();
        stage.run(3);
        const fell_with = overlapping(stage);
        try goesOnAsItDid(stage, "just fallen");
        if (hands_in) try expect(overlapping(stage) < fell_with);
        try goesOnAsItDid(stage, "in the air");
        try goesOnAsItDid(stage, "as it landed");
        for (0..300) |_| {
            if (stage.ragdoll().settled) break;
            stage.tick();
        }
        try goesOnAsItDid(stage, "asleep");
        const lay = try stage.simulation.saveState(std.testing.allocator);
        defer std.testing.allocator.free(lay);
        stage.ragdoll().rise();
        stage.run(2);
        try goesOnAsItDid(stage, "on its way up");
        // Up it has no bodies, and what is kept of one that lies is no longer its.
        try std.testing.expectError(error.StateMismatch, stage.simulation.restoreState(lay));
    }
}

test "one whose simulation begins anew as it is told to play its clips plays them, and falls again" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(10);
    _ = try fallAndSettle(stage, 240);
    stage.simulation.reset();
    stage.ragdoll().clearState();
    stage.run(5);
    try expectEqual(@as(usize, 0), stage.jolt().skeletons.body_count);
    try expect(stage.world.getComponent(stage.model, body_pose.BodyPose) == null);
    stage.ragdoll().fall();
    stage.run(5);
    try expectEqual(@as(usize, stage.record().entry.plan.count), stage.jolt().skeletons.body_count);
}

test "one whose bodies find no memory plays on, and falls once there is some" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    var refused: usize = 0;
    // Each allocation of a fall is the one that fails, and all after it.
    while (true) : (refused += 1) {
        try expect(refused < 200);
        stage.simulation.destroy();
        var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
        stage.simulation = try physics.PhysicsWorld.create(failing.allocator());
        stage.ragdoll().clearState();
        stage.run(3);
        failing.fail_index = failing.alloc_index + refused;
        stage.ragdoll().fall();
        stage.run(8);
        const ran_out = failing.has_induced_failure;
        // Limp with every body there, or playing its clips with none.
        const bodies = stage.jolt().skeletons.body_count;
        try expect(bodies == 0 or bodies == stage.record().entry.plan.count);
        failing.fail_index = std.math.maxInt(usize);
        if (stage.ragdoll().state == .animated) stage.ragdoll().fall();
        stage.run(8);
        try expectEqual(components.RagdollState.limp, stage.ragdoll().state);
        try expectEqual(stage.record().entry.plan.count, stage.jolt().skeletons.body_count);
        // What it allocates with goes when this round does.
        stage.simulation.destroy();
        stage.simulation = try physics.PhysicsWorld.create(std.testing.allocator);
        if (!ran_out) break;
    }
    try expect(refused > 2);
}

test "with every body taken, one with a strength or a loose arm plays on, and asks for its own once a second" {
    for ([_]bool{ true, false }) |stands| {
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        const table = &stage.jolt().skeletons;
        stage.run(5);
        const taken = @TypeOf(stage.jolt().*).max_bodies;
        table.body_count += taken;
        if (stands) try stage.world.setComponent(stage.model, components.ActiveRagdoll, .{}) else stage.ragdoll().setLoose("left arm");
        var asked: usize = 0;
        for (0..150) |_| {
            stage.tick();
            asked += @intFromBool(stage.record().crowded == jolt_skeletons.crowded_steps);
            try expectEqual(@as(u8, 0), stage.record().count);
        }
        try expectEqual(@as(usize, 3), asked);
        table.body_count -= taken;
        stage.run(jolt_skeletons.crowded_steps + 2);
        try expectEqual(stage.record().entry.plan.count, stage.record().count);
        try expectEqual(if (stands) jolt_skeletons.Mode.standing else .loose, stage.record().mode);
    }
}

test "one that lies is found lying by a simulation that never saw it fall" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(10);
    _ = try fallAndSettle(stage, 240);
    const lay = stage.ragdoll().*;
    const before = try stage.drawn();
    // The world alone is kept, as a save or a late player has it.
    stage.world.removeComponent(stage.model, body_pose.BodyPose);
    stage.simulation.reset();
    stage.run(1);
    try expect(stage.jolt().skeletons.body_count > 0);
    const after = try stage.drawn();
    for (before, after) |was, is| {
        try expect(math.length3(limb_ik.positionOf(was) - limb_ik.positionOf(is))[0] < 0.01);
    }
    stage.run(60);
    try expect(stage.ragdoll().settled);
    try expect(math.length3(stage.ragdoll().position - lay.position)[0] < 0.01);
}

test "one laid down out of a file has whole turns, however many joints down a part is" {
    var generator = std.Random.DefaultPrng.init(31);
    const random = generator.random();
    for (Who.all) |who| {
        const stage = try Stage.init(who);
        defer stage.deinit();
        stage.run(3);
        const record = stage.record();
        const pose = jolt_skeletons.posedNow(&stage.library, &stage.world, record).?;
        var ragdoll = stage.ragdoll().*;
        var worst: f32 = 0;
        for (0..400) |_| {
            ragdoll.rotation = .{ random.floatNorm(f32), random.floatNorm(f32), random.floatNorm(f32), random.floatNorm(f32) };
            const places = jolt_skeletons.fromFields(record, &ragdoll, record.frame, &pose);
            for (places[0..record.entry.plan.count]) |place| worst = @max(worst, @abs(@reduce(.Add, place.turn * place.turn) - 1));
        }
        // Jolt takes 1e-5 for the turns of two bodies and of what joins them, one after the other.
        errdefer std.debug.print("\n[laid] {s}: the square of a turn's length is {e} off\n", .{ @tagName(who), worst });
        try expect(worst < 5e-7);
    }
}

test "a place and a push no body can take, out of a file or from another machine, are held" {
    const far = math.vec3(-1e38, 1e38, std.math.nan(f32));
    for ([_]bool{ false, true }) |told| {
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        stage.run(5);
        // A push that is told of rocks it, or doesn't.
        stage.ragdoll().push = far;
        stage.ragdoll().pushes +%= 1;
        if (told) try components.ragdoll_mod.heard(&stage.world, stage.model, 0);
        stage.run(5);
        for (try stage.drawn()) |matrix| try expect(math.length3(matrix[3])[0] < 10);
        const ragdoll = stage.ragdoll();
        ragdoll.state = .limp;
        ragdoll.time = 1;
        ragdoll.position = far;
        stage.simulation.reset();
        var most: usize = 0;
        for (0..5) |_| {
            if (told) {
                stage.ragdoll().position = far;
                stage.ragdoll().time += fixture.step_seconds;
                try components.ragdoll_mod.heard(&stage.world, stage.model, 0);
            }
            stage.run(1);
            most = @max(most, stage.jolt().skeletons.body_count);
            for (try stage.drawn()) |matrix| try expect(math.length3(matrix[3])[0] < 2e6);
        }
        // It had its bodies, at the edge of what they can be at.
        try expect(most > 10);
    }
}

test "a body file saved while it lies gives it that body where it lies" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(10);
    _ = try fallAndSettle(stage, 240);
    const lay = stage.ragdoll().position;
    const count = stage.record().count;
    try stage.write("assets/climber.glb.body.json",
        \\{ "parts": [
        \\  { "bone": "Hips", "shape": "box", "from": [0, 0.93, 0], "to": [0, 1.07, 0], "width": 0.3, "depth": 0.2, "mass": 40 },
        \\  { "bone": "Chest", "shape": "box", "from": [0, 1.3, 0], "to": [0, 1.45, 0], "width": 0.35, "depth": 0.2, "mass": 20 },
        \\  { "bone": "Neck", "shape": "sphere", "from": [0, 1.65, 0], "to": [0, 1.65, 0], "radius": 0.12, "mass": 5 }
        \\] }
    );
    stage.library.invalidate("assets/climber.glb.body.json");
    // Between the change and the next step nothing reads the old body.
    _ = stage.simulation.raycast(lay + math.vec3(0, 3, 0), math.vec3(0, -1, 0), 10);
    stage.run(1);
    try expectEqual(@as(u8, 3), stage.record().count);
    try expect(count != 3);
    try expect(math.length3(stage.ragdoll().position - lay)[0] < 0.05);
}

test "off a ledge and down the stairs it goes through nothing" {
    for ([_]Who{ .climber, .fox }) |who| {
        const stage = try Stage.init(who);
        defer stage.deinit();
        // A ledge three metres up, and steps of half a metre under it.
        stage.world.getComponentMut(stage.hero, components.Transform).?.position += math.vec3(0, 3, 0);
        _ = try stage.addBlock(math.vec3(0, 1.5, -1), math.vec3(2, 1.5, 1.6));
        for (0..5) |step| {
            const height = 2.5 - 0.5 * @as(f32, @floatFromInt(step));
            _ = try stage.addBlock(math.vec3(0, height / 2, 0.85 + 0.5 * @as(f32, @floatFromInt(step))), math.vec3(2, height / 2, 0.25));
        }
        stage.run(10);
        _ = stage.simulation.move(stage.hero, math.vec3(0, 0, 3));
        stage.run(6);
        stage.ragdoll().fall();
        var lowest: f32 = 9;
        for (0..400) |_| {
            stage.tick();
            lowest = @min(lowest, try stage.lowestJoint());
        }
        std.debug.print("\n[stairs] {s}: lowest joint {d:.3}, pelvis at {d:.2}, settled {}", .{ @tagName(who), lowest, stage.ragdoll().position, stage.ragdoll().settled });
        try expect(lowest > -0.06);
        try expect(stage.ragdoll().position[1] < 2.6);
        try expect(stage.ragdoll().settled);
    }
}

test "a small one and a big one fall, and weigh what their size says" {
    for ([_]f32{ 0.4, 2.5 }) |size| {
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        const transform = stage.world.getComponentMut(stage.hero, components.Transform).?;
        transform.scale = math.vec3(size, size, size);
        transform.position[1] = 0.9 * size;
        stage.character().height = 1.8 * size;
        stage.character().radius = 0.3 * size;
        stage.run(10);
        const steps = try fallAndSettle(stage, 500);
        std.debug.print("\n[size] {d}: settled after {d} steps, pelvis {d:.3}", .{ size, steps, stage.ragdoll().position[1] });
        try expectApproxEqAbs(size * size * size, stage.record().heavier, 1e-3 * size * size * size);
        try expect(stage.ragdoll().position[1] < 0.55 * size);
        try expect(try stage.lowestJoint() > -0.05 * size);
    }
    // A file in centimetres is meant to be drawn at a hundredth: this fox, 1.5 m
    // with its tail, weighed 83 milligrams there.
    const stage = try Stage.init(.fox);
    defer stage.deinit();
    stage.run(1);
    const mass = stage.record().entry.mass * stage.record().heavier;
    try expect(mass > 20 and mass < 120);
}

test "one drawn as no body can be plays its clips, and falls once it is drawn as it was" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(5);
    const drawn_well = stage.world.getComponent(stage.model, components.Transform).?.*;
    const stood = try stage.boneAt("Head");
    const wrongs = [_]struct { []const u8, math.Vec, math.Vec }{
        .{ "mirrored", drawn_well.position, math.vec3(-1, 1, 1) },
        .{ "turned inside out", drawn_well.position, math.vec3(-1, -1, -1) },
        .{ "flat", drawn_well.position, math.vec3(1, 0, 1) },
        .{ "too small", drawn_well.position, math.vec3(1e-30, 1e-30, 1e-30) },
        .{ "too big", drawn_well.position, math.vec3(1e38, 1e38, 1e38) },
        .{ "nowhere", math.vec3(1e38, 0, 0), math.vec3(1, 1, 1) },
    };
    for (wrongs) |wrong| {
        errdefer std.debug.print("\n{s}\n", .{wrong[0]});
        const drawn_so = components.Transform{ .position = wrong[1], .rotation = drawn_well.rotation, .scale = wrong[2] };
        // It is told to fall, and has nothing to fall with.
        stage.world.getComponentMut(stage.model, components.Transform).?.* = drawn_so;
        stage.run(2);
        const character = ragdoll_control.of(&stage.world, &stage.library, stage.hero).?;
        try expect(!ragdoll_control.fall(&stage.world, stage.simulation, &character, null));
        try expect(!ragdoll_control.push(&stage.world, stage.simulation, &character, .{ .impulse = math.vec3(900, 0, 0), .part = 0 }));
        try expectEqual(components.RagdollState.animated, stage.ragdoll().state);
        // A scene says it lies all the same.
        stage.ragdoll().fall();
        stage.run(4);
        try expectEqual(@as(usize, 0), stage.jolt().skeletons.body_count);
        try expect(stage.world.getComponent(stage.model, body_pose.BodyPose) == null);
        stage.world.getComponentMut(stage.model, components.Transform).?.* = drawn_well;
        stage.run(20);
        try expectEqual(@as(usize, stage.record().entry.plan.count), stage.jolt().skeletons.body_count);
        try expect((try stage.boneAt("Head"))[1] < stood[1] - 0.05);
        // The same as it falls.
        stage.world.getComponentMut(stage.model, components.Transform).?.* = drawn_so;
        stage.run(2);
        try expectEqual(@as(usize, 0), stage.jolt().skeletons.body_count);
        try expect(stage.world.getComponent(stage.model, body_pose.BodyPose) == null);
        stage.world.getComponentMut(stage.model, components.Transform).?.* = drawn_well;
        stage.ragdoll().clearState();
        stage.run(30);
        try expect(@abs((try stage.boneAt("Head"))[1] - stood[1]) < 0.02);
    }
}

test "two fall in one place and neither is thrown" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const other = try stage.world.createNamedEntity("Other");
    const model = try stage.addCharacter(other, math.vec3(0.35, 0, 0.1));
    stage.world.getComponentMut(stage.hero, components.CharacterBody).?.collide_characters = false;
    stage.world.getComponentMut(other, components.CharacterBody).?.collide_characters = false;
    stage.run(10);
    stage.world.getComponentMut(model, components.Ragdoll).?.fall();
    stage.ragdoll().fall();
    stage.run(1);
    _ = try stage.moved();
    var fastest: f32 = 0;
    for (0..300) |_| {
        stage.tick();
        fastest = @max(fastest, (try stage.moved()).distance);
    }
    std.debug.print("\n[pile] fastest joint {d:.3} m a step", .{fastest});
    try expect(fastest < 0.17);
    try expect(stage.ragdoll().settled and stage.world.getComponent(model, components.Ragdoll).?.settled);
}

test "one told to play its clips again while it lies does so at once, and a scene without one is untouched" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(10);
    _ = try fallAndSettle(stage, 240);
    stage.ragdoll().state = .animated;
    stage.run(1);
    try expectEqual(@as(usize, 0), stage.jolt().skeletons.body_count);
    try expect(std.meta.eql(components.Ragdoll{}, stage.ragdoll().*));
    try expectEqual(@as(usize, 1), stage.jolt().characters.count());
    stage.world.removeComponent(stage.model, components.Ragdoll);
    stage.run(1);
    try expectEqual(@as(usize, 0), stage.jolt().skeletons.records.count());
    try expectEqual(@as(usize, 0), stage.jolt().skeletons.order.items.len);
}
