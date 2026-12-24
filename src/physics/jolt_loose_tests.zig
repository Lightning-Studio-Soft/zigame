//! Tests for `jolt_loose.zig`: an arm, a tail and a leg that hang from a
//! character while its clips play, on the stage of `ragdoll_fixture.zig`.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const body_pose = @import("../animation/body_pose.zig");
const body_sample = @import("../animation/body_sample.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const body_plan = @import("body_plan.zig");
const fixture = @import("ragdoll_fixture.zig");
const jolt_world = @import("jolt_world.zig");
const ragdoll_control = @import("ragdoll_control.zig");
const rocking = @import("ragdoll_rocking.zig");

const Stage = fixture.Stage;
const Vec = math.Vec;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn hero(stage: *Stage) ragdoll_control.Character {
    return ragdoll_control.of(&stage.world, &stage.library, stage.hero).?;
}

/// The parts at and under the one `name` means.
fn under(stage: *Stage, name: []const u8) body_plan.PartSet {
    const plan = &stage.record().entry.plan;
    const top = hero(stage).partNamed(name).?;
    var out = body_plan.PartSet.empty;
    for (0..plan.count) |index| if (plan.isUnder(index, top)) out.set(index);
    return out;
}

/// The farthest any joint of `parts` is from where `calm` has it, metres.
fn farthest(stage: *Stage, calm: *Stage, parts: body_plan.PartSet) !f32 {
    const first = try stage.drawn();
    const second = try calm.drawn();
    const loaded = stage.library.get(stage.who.file()).?;
    const plan = &stage.record().entry.plan;
    var most: f32 = 0;
    for (loaded.model.skins[0].joints) |joint| {
        const part = plan.part_of[joint];
        if (part == body_plan.no_part or !parts.isSet(part)) continue;
        most = @max(most, math.length3(limb_ik.positionOf(first[joint]) - limb_ik.positionOf(second[joint]))[0]);
    }
    return most;
}

/// No joint of what hangs is past its end by more than a hair.
fn expectInRange(stage: *Stage, parts: body_plan.PartSet) !void {
    const record = stage.record();
    const loaded = stage.library.get(stage.who.file()).?;
    const shown = body_sample.placesOf(stage.arena.allocator(), &stage.world, stage.model, loaded, record.entry, .shown).?;
    for (record.entry.plan.list(), 0..) |*part, index| {
        if (!parts.isSet(index) or !parts.isSet(part.above)) continue;
        const turn = math.qmul(shown[index].turn, limb_ik.conjugate(shown[part.above].turn));
        errdefer std.debug.print("\n{s}: {any}\n", .{ loaded.model.nodes[part.bone].name, part.joint.bentBy(turn) });
        try expect(rocking.past(&part.joint, turn) < 0.12);
    }
}

test "an arm named loose falls out of its clip and hangs, and the rest of the character plays on untouched" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const calm = try Stage.init(.climber);
    defer calm.deinit();
    for ([_]*Stage{ stage, calm }) |each| {
        each.clips().setClip("Hang");
        each.run(20);
    }
    var film = fixture.Film.init();
    defer film.deinit();
    const held = (try stage.boneAt("LeftHand"))[1] - (try stage.boneAt("LeftUpperArm"))[1];
    try expect(held > 0.3);
    const arm = under(stage, "LeftUpperArm");
    stage.ragdoll().setLoose("LeftUpperArm");
    var fastest: f32 = 0;
    _ = try stage.moved();
    for (0..150) |step| {
        stage.tick();
        calm.tick();
        fastest = @max(fastest, (try stage.moved()).distance);
        // Everything else is where it would have been, to the last bit.
        try expectEqual(@as(f32, 0), try farthest(stage, calm, arm.complement()));
        if (step > 60) try expectInRange(stage, arm);
        if (step % 6 == 0 and step < 84) try film.take(stage);
    }
    const hangs = (try stage.boneAt("LeftHand"))[1] - (try stage.boneAt("LeftUpperArm"))[1];
    std.debug.print("\n[loose] the hand goes from {d:.3} over its shoulder to {d:.3}, {d:.3} m a step at most", .{ held, hangs, fastest });
    try expect(hangs < -0.4);
    // Falling a metre takes about 4.4 m/s at the end of it.
    try expect(fastest < 0.12);
    // It is there on its own account: the character stands, and nothing fell.
    try expect(stage.ragdoll().state == .animated);
    try expectEqual(@as(usize, stage.record().entry.plan.count), stage.jolt().skeletons.body_count);
    try expect(stage.world.getComponent(stage.model, body_pose.BodyPose) != null);
    try film.keep("loose_arm");
}

test "a bone held half hangs half way, and one held at nothing stays in its clip" {
    var heights: [3]f32 = undefined;
    for (&heights, [_][]const u8{ "LeftUpperArm 1", "LeftUpperArm 0.5", "LeftUpperArm 0" }) |*height, loose| {
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        stage.clips().setClip("Hang");
        stage.ragdoll().setLoose(loose);
        stage.run(240);
        height.* = (try stage.boneAt("LeftHand"))[1] - (try stage.boneAt("LeftUpperArm"))[1];
    }
    std.debug.print("\n[loose] a hand held at 0, 0.5 and 1: {d:.3}, {d:.3}, {d:.3} m over its shoulder", .{ heights[0], heights[1], heights[2] });
    try expect(heights[0] < -0.4 and heights[2] > 0.3);
    try expect(heights[1] > heights[0] + 0.08 and heights[1] < heights[2] - 0.08);
}

test "a tail that hangs half loose trails behind the run and sways, inside its joints" {
    const stage = try Stage.init(.fox);
    defer stage.deinit();
    const calm = try Stage.init(.fox);
    defer calm.deinit();
    for ([_]*Stage{ stage, calm }) |each| {
        each.clips().setClip("Run");
        each.run(20);
    }
    var film = fixture.Film.init();
    defer film.deinit();
    const tail = under(stage, "tail");
    stage.ragdoll().setLoose("tail 0.6");
    var least: f32 = std.math.inf(f32);
    var most: f32 = 0;
    var fastest: f32 = 0;
    _ = try stage.moved();
    for (0..180) |step| {
        stage.tick();
        calm.tick();
        fastest = @max(fastest, (try stage.moved()).distance);
        try expectEqual(@as(f32, 0), try farthest(stage, calm, tail.complement()));
        if (step < 60) continue;
        const away = try farthest(stage, calm, tail);
        least = @min(least, away);
        most = @max(most, away);
        try expectInRange(stage, tail);
        if (step % 4 == 0 and step < 116) try film.take(stage);
    }
    std.debug.print("\n[loose] the tail is {d:.3} to {d:.3} m from its clip, {d:.3} m a step at most", .{ least, most, fastest });
    try expect(most > 0.05);
    try expect(most - least > 0.02);
    try film.keep("loose_tail");
}

test "what is no longer named goes back to its clip with no jump, and then nothing of it is left" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const calm = try Stage.init(.climber);
    defer calm.deinit();
    for ([_]*Stage{ stage, calm }) |each| {
        each.clips().setClip("Hang");
        each.run(10);
    }
    stage.ragdoll().setLoose("LeftUpperArm, RightForearm 0.8");
    stage.run(100);
    calm.run(100);
    _ = try stage.moved();
    // One of the two: the other hangs on.
    stage.ragdoll().setLoose("RightForearm 0.8");
    var fastest: f32 = 0;
    var way: f32 = 0;
    for (0..60) |_| {
        stage.tick();
        calm.tick();
        const went = (try stage.moved()).distance;
        fastest = @max(fastest, went);
        way += went;
    }
    try expectEqual(@as(f32, 0), try farthest(stage, calm, under(stage, "RightForearm").complement()));
    try expect(try farthest(stage, calm, under(stage, "RightForearm")) > 0.1);
    stage.ragdoll().setLoose("");
    for (0..60) |_| {
        stage.tick();
        calm.tick();
        fastest = @max(fastest, (try stage.moved()).distance);
    }
    std.debug.print("\n[loose] {d:.3} m back into its clip, {d:.3} m a step at most", .{ way, fastest });
    // The whole of it in the 24 steps of `blend`: an even start and end takes
    // half as much again in the middle, and no step stands out more.
    try expect(fastest < 1.9 * way / 24);
    try expectEqual(@as(f32, 0), try farthest(stage, calm, stage.record().entry.plan.every()));
    try expectEqual(@as(usize, 0), stage.jolt().skeletons.body_count);
    try expect(stage.world.getComponent(stage.model, body_pose.BodyPose) == null);
}

test "one with a loose arm falls from how it hangs, and the arm hangs again once it is up" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.ragdoll().setLoose("LeftUpperArm");
    stage.run(60);
    try expectEqual(@as(usize, 16), stage.jolt().skeletons.body_count);
    _ = try stage.moved();
    stage.ragdoll().fall();
    var fastest: f32 = 0;
    for (0..6) |_| {
        stage.tick();
        fastest = @max(fastest, (try stage.moved()).distance);
    }
    // It has only begun to fall: a jump would be one of its bodies' making.
    try expect(fastest < 0.05);
    try expect(stage.ragdoll().state == .limp);
    try expectEqual(@as(usize, 16), stage.jolt().skeletons.body_count);
    stage.run(200);
    stage.ragdoll().rise();
    stage.run(150);
    try expect(stage.ragdoll().state == .animated);
    try expect(stage.record().mode == .loose);
    try expectEqual(@as(usize, 16), stage.jolt().skeletons.body_count);
}

test "put somewhere else, what hangs goes along as it hangs" {
    const stage = try Stage.init(.fox);
    defer stage.deinit();
    stage.ragdoll().setLoose("tail");
    stage.run(200);
    const before = (try stage.boneAt("b_Tail03_014")) - stage.heroAt();
    const transform = stage.world.getComponentMut(stage.hero, components.Transform).?;
    transform.position += math.vec3(40, 0, -25);
    _ = stage.simulation.teleport(stage.hero, transform.position, null);
    for (0..10) |_| {
        stage.tick();
        const now = (try stage.boneAt("b_Tail03_014")) - stage.heroAt();
        try expect(math.length3(now - before)[0] < 0.05);
    }
}

test "what hangs is met by no ray and no script, pushes no crate and moves no capsule" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const calm = try Stage.init(.climber);
    defer calm.deinit();
    // A crate that has come to rest beside its feet.
    var crate: @TypeOf(stage.hero) = 0;
    for ([_]*Stage{ calm, stage }) |each| {
        crate = try each.addBlock(math.vec3(0.5, 0.1, 0), math.vec3(0.1, 0.1, 0.1));
        each.world.getComponentMut(crate, components.RigidBody).?.motion = .dynamic;
        each.run(30);
    }
    const stood = stage.world.getComponent(crate, components.Transform).?.position;
    stage.ragdoll().setLoose("LeftUpperArm");
    for (0..90) |_| {
        stage.tick();
        calm.tick();
        for (stage.simulation.events()) |event| {
            try expect(event.a != stage.hero and event.b != stage.hero);
        }
    }
    try expectEqual(calm.heroAt(), stage.heroAt());
    const now = stage.world.getComponent(crate, components.Transform).?.position;
    try expect(math.length3(now - stood)[0] < 0.02);
    // A ray finds the arm where it is drawn, and says which part it is.
    const part = hero(stage).partNamed("LeftHand").?;
    stage.tick();
    const hand = stage.record().drawn[part].point(stage.record().entry.plan.parts[part].middle);
    const hit = stage.simulation.raycast(hand + math.vec3(0, 0, 3), math.vec3(0, 0, -1), 5) orelse return error.TestUnexpectedResult;
    try expectEqual(stage.hero, hit.entity);
    try expectEqual(@as(?u8, part), hit.part);
}

test "two with a loose arm and a loose tail are the same bit for bit, and a saved one goes on the same way" {
    const first = try Stage.init(.fox);
    defer first.deinit();
    const second = try Stage.init(.fox);
    defer second.deinit();
    for ([_]*Stage{ first, second }) |stage| {
        stage.clips().setClip("Walk");
        stage.ragdoll().setLoose("tail 0.7, head 0.4");
    }
    for (0..120) |_| {
        first.tick();
        second.tick();
        try expectEqual(@as(f32, 0), try farthest(first, second, first.record().entry.plan.every()));
    }
    const allocator = std.testing.allocator;
    const saved = try first.simulation.saveState(allocator);
    defer allocator.free(saved);
    // The world is the game's to put back.
    const clips = first.clips().*;
    const pose = first.world.getComponent(first.model, body_pose.BodyPose).?.*;
    var after: [20][4]f32 = undefined;
    for (&after) |*turn| {
        first.tick();
        turn.* = first.world.getComponent(first.model, body_pose.BodyPose).?.turns[first.record().entry.plan.count - 1];
    }
    try first.simulation.restoreState(saved);
    first.clips().* = clips;
    try first.world.setComponent(first.model, body_pose.BodyPose, pose);
    for (after, 0..) |turn, step| {
        first.tick();
        const now = first.world.getComponent(first.model, body_pose.BodyPose).?.turns[first.record().entry.plan.count - 1];
        errdefer std.debug.print("\nstep {d}: {any} was {any}\n", .{ step, now, turn });
        for (turn, now) |was, is| try std.testing.expectApproxEqAbs(was, is, 1e-4);
    }
}

test "a push too hard for an arm that hangs goes on into what it hangs from, and fades there" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const calm = try Stage.init(.climber);
    defer calm.deinit();
    for ([_]*Stage{ stage, calm }) |each| {
        each.ragdoll().setLoose("LeftUpperArm");
        each.run(60);
    }
    const character = hero(stage);
    const arm = under(stage, "LeftUpperArm");
    // As much as makes all of it go 1.2 m/s: the hand alone would go 90.
    const impulse = math.vec3(0, 0, character.body.mass * 1.2);
    try expect(!ragdoll_control.push(&stage.world, stage.simulation, &character, .{ .impulse = impulse, .part = character.partNamed("LeftHand").? }));
    var fastest: f32 = 0;
    var sways: f32 = 0;
    _ = try stage.moved();
    for (0..180) |step| {
        stage.tick();
        calm.tick();
        fastest = @max(fastest, (try stage.moved()).distance);
        const off = try farthest(stage, calm, arm.complement());
        sways = @max(sways, off);
        if (step == 179) try expect(off < 0.002);
    }
    std.debug.print("\n[loose] pushed hard at its hanging hand, that goes {d:.3} m a step at most and the rest of it sways {d:.3} m", .{ fastest, sways });
    try expect(sways > 0.02);
    try expect(fastest < 0.2);
    try expectEqual(components.RagdollState.animated, stage.ragdoll().state);
    try expectInRange(stage, arm);
}

test "a name nothing has hangs nothing, and a number no sane hand writes is held to its ends" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.ragdoll().setLoose("Wing, , LeftUpperArm nan, Tail 4, RightUpperArm -3");
    stage.run(5);
    try expect(!stage.record().loose.any());
    try expectEqual(@as(usize, 0), stage.jolt().skeletons.body_count);
    // Hips can't hang: it is what the rest hangs from. All under it does.
    stage.ragdoll().setLoose("Hips");
    stage.run(60);
    try expect(stage.record().loose.any());
    try expect(!stage.record().free.isSet(0));
    try expect(stage.ragdoll().state == .animated);
    _ = jolt_world;
}
