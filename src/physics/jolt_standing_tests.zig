//! Tests for `jolt_standing.zig`: characters that stand and walk by their own
//! strength, on the stage of `ragdoll_fixture.zig`.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const body_pose = @import("../animation/body_pose.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const body_plan = @import("body_plan.zig");
const fixture = @import("ragdoll_fixture.zig");
const ragdoll_control = @import("ragdoll_control.zig");

const Stage = fixture.Stage;
const Who = fixture.Who;
const Vec = math.Vec;
const ActiveRagdoll = components.ActiveRagdoll;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn hero(stage: *Stage) ragdoll_control.Character {
    return ragdoll_control.of(&stage.world, &stage.library, stage.hero).?;
}

fn strong(stage: *Stage, active: ActiveRagdoll) !void {
    try stage.world.setComponent(stage.model, ActiveRagdoll, active);
}

fn dials(stage: *Stage) *ActiveRagdoll {
    return stage.world.getComponentMut(stage.model, ActiveRagdoll).?;
}

/// Push it so that the whole of it would gain `speed` along `way`.
fn pushBy(stage: *Stage, name: []const u8, way: Vec, speed: f32) bool {
    const character = hero(stage);
    const record = stage.record();
    const mass = record.entry.mass * record.heavier;
    return ragdoll_control.push(&stage.world, stage.simulation, &character, .{ .part = character.partNamed(name).?, .impulse = way * math.splat3(mass * speed) });
}

/// The farthest any joint of the body is from where `calm` has it, metres.
fn farthest(stage: *Stage, calm: *Stage) !f32 {
    return (try farthestJoint(stage, calm)).away;
}

const Away = struct {
    away: f32 = 0,
    name: []const u8 = "",
    step: usize = 0,
    /// What of that is more than its clip moves in two steps.
    late: f32 = 0,
};

fn farthestJoint(stage: *Stage, calm: *Stage) !Away {
    const first = try stage.drawn();
    const second = try calm.drawn();
    const loaded = stage.library.get(stage.who.file()).?;
    const plan = &stage.record().entry.plan;
    var most: Away = .{};
    for (loaded.model.skins[0].joints) |joint| {
        if (plan.part_of[joint] == body_plan.no_part) continue;
        const away = math.length3(limb_ik.positionOf(first[joint]) - limb_ik.positionOf(second[joint]))[0];
        if (away > most.away) most = .{ .away = away, .name = loaded.model.nodes[joint].name };
    }
    return most;
}

fn walkClip(who: Who) []const u8 {
    return switch (who) {
        .climber => "Idle",
        .fox => "Walk",
        .fighter => "walk_forward",
        .swarmling => "walk",
    };
}

test "nobody touches it: it moves as its clips do, standing, walking and dashing" {
    for (Who.all) |who| {
        errdefer std.debug.print("\n[{s}]\n", .{@tagName(who)});
        const stage = try Stage.init(who);
        defer stage.deinit();
        const calm = try Stage.init(who);
        defer calm.deinit();
        try strong(stage, .{});
        for ([_]*Stage{ stage, calm }) |each| each.clips().setClip(walkClip(who));
        var standing: Away = .{};
        var going: Away = .{};
        const before = try std.testing.allocator.dupe(math.Mat, try calm.drawn());
        defer std.testing.allocator.free(before);
        var last: f32 = 0;
        for (0..240) |step| {
            for ([_]*Stage{ stage, calm }) |each| {
                // It walks, stops dead, and dashes back.
                const speed: f32 = if (step < 60) 0 else if (step < 120) 1.5 else if (step < 180) 0 else -7;
                _ = each.simulation.move(each.hero, math.vec3(0, 0, speed));
                each.tick();
            }
            var away = try farthestJoint(stage, calm);
            away.step = step;
            const clip = try calm.drawn();
            var fastest: f32 = 0;
            for (clip, before) |now, then| fastest = @max(fastest, math.length3(limb_ik.positionOf(now) - limb_ik.positionOf(then))[0]);
            @memcpy(before, clip);
            away.late = away.away - fastest - last;
            last = fastest;
            const most = if (step < 60) &standing else &going;
            if (away.late > most.late or step == 0) most.* = away;
            try expect(stage.ragdoll().state == .animated);
        }
        std.debug.print("\n[strong] {s}: {s} {d:.3} m from its clip standing (step {d}, {d:.3} more than two steps of it), {s} {d:.3} going (step {d}, {d:.3})", .{
            @tagName(who), standing.name, standing.away, standing.step, standing.late, going.name, going.away, going.step, going.late,
        });
        try expectEqual(stage.record().entry.plan.count, @as(u8, @intCast(stage.jolt().skeletons.body_count)));
        const height = stage.record().entry.height * stage.modelScale();
        try expect(dials(stage).standing);
        // It is a step behind its clip, and no more: not at the corners of one
        // either, nor where one snaps back.
        try expect(standing.late < 0.02 * height);
        try expect(going.late < 0.02 * height);
        try expect(math.length3(stage.heroAt() - calm.heroAt())[0] < 1e-3);
    }
}

test "a shove sways it, and it comes back to its clip" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const calm = try Stage.init(.climber);
    defer calm.deinit();
    try strong(stage, .{});
    stage.run(30);
    calm.run(30);
    var film = fixture.Film.init();
    defer film.deinit();
    film.look[1] = 0.9;
    film.from = math.vec3(1.05, 0.12, 0.1);
    try expect(!pushBy(stage, "chest", math.vec3(0, 0, -1), 1.2));
    var widest: f32 = 0;
    for (0..180) |step| {
        stage.tick();
        calm.tick();
        widest = @max(widest, try farthest(stage, calm));
        if (step % 4 == 0 and step < 56) try film.take(stage);
    }
    const left = try farthest(stage, calm);
    std.debug.print("\n[strong] shoved by 1.2 m/s it sways {d:.3} m, and is {d:.3} m from its clip three seconds later", .{ widest, left });
    try expect(stage.ragdoll().state == .animated);
    try expect(widest > 0.12);
    try expect(left < 0.05);
    try expectEqual(@as(i32, 1), @as(i32, stage.ragdoll().pushes));
    try film.keep("strong_shove");
}

test "balance says how hard a push it takes, and what is too much throws it down" {
    const back = math.vec3(0, 0, -1);
    for ([_]struct { balance: f32, speed: f32, falls: bool }{
        .{ .balance = 1, .speed = 1.4, .falls = false },
        .{ .balance = 1, .speed = 2.4, .falls = true },
        .{ .balance = 0.5, .speed = 1.4, .falls = true },
        .{ .balance = 2, .speed = 2.4, .falls = false },
    }) |case| {
        errdefer std.debug.print("\n[{any}]\n", .{case});
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        try strong(stage, .{ .balance = case.balance });
        stage.run(30);
        try expectEqual(case.falls, pushBy(stage, "chest", back, case.speed));
        stage.run(90);
        try expectEqual(case.falls, stage.ragdoll().state == .limp);
        // Thrown back, not only down.
        if (case.falls) try expect(stage.ragdoll().position[2] < -0.3);
    }
}

test "a weaker one is shoved farther, and one too weak for its own weight goes down" {
    var widest: [3]f32 = @splat(0);
    for (&widest, [_]f32{ 1, 0.4, 0.15 }) |*most, strength| {
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        const calm = try Stage.init(.climber);
        defer calm.deinit();
        try strong(stage, .{ .strength = strength });
        stage.run(5);
        calm.run(5);
        _ = pushBy(stage, "left arm", math.vec3(0, 0, -1), 0.5);
        for (0..60) |_| {
            stage.tick();
            calm.tick();
            most.* = @max(most.*, try farthest(stage, calm));
        }
        std.debug.print("\n[strong] strength {d}: its hand goes {d:.3} m, {s}", .{ strength, most.*, @tagName(stage.ragdoll().state) });
        try expectEqual(strength < 0.25, stage.ragdoll().state == .limp);
    }
    try expect(widest[1] > 1.2 * widest[0]);
}

test "limp lays it down for as long as it is on, and off again it gets up and stands" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    try strong(stage, .{});
    stage.ragdoll().get_up_after = 0.2;
    stage.run(30);
    dials(stage).limp = true;
    stage.run(260);
    try expect(stage.ragdoll().state == .limp);
    try expect(stage.ragdoll().settled);
    dials(stage).limp = false;
    stage.run(150);
    try expect(stage.ragdoll().state == .animated);
    try expect(dials(stage).standing);
    try expect(stage.record().mode == .standing);
}

test "a crate that flies at it meets its body: a light one bounces off, a heavy one bowls it over" {
    for ([_]struct { mass: f32, falls: bool }{ .{ .mass = 2, .falls = false }, .{ .mass = 120, .falls = true } }) |case| {
        errdefer std.debug.print("\n[{d} kg]\n", .{case.mass});
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        const calm = try Stage.init(.climber);
        defer calm.deinit();
        try strong(stage, .{});
        stage.run(10);
        calm.run(10);
        const crate = try stage.addBlock(math.vec3(0, 1.3, 2), math.vec3(0.2, 0.2, 0.2));
        const body = stage.world.getComponentMut(crate, components.RigidBody).?;
        body.motion = .dynamic;
        body.mass = case.mass;
        stage.tick();
        calm.tick();
        _ = stage.simulation.setVelocity(crate, math.vec3(0, 1.5, -6));
        var widest: f32 = 0;
        for (0..70) |_| {
            stage.tick();
            calm.tick();
            widest = @max(widest, try farthest(stage, calm));
        }
        const at = stage.world.getComponent(crate, components.Transform).?.position;
        std.debug.print("\n[strong] {d} kg at 6 m/s moves it {d:.3} m, and lands at {d:.2}", .{ case.mass, widest, at[2] });
        try expectEqual(case.falls, stage.ragdoll().state == .limp);
        try expect(widest > 0.02);
        // It went no farther than what it hit let it.
        if (!case.falls) try expect(at[2] > -0.1);
    }
}

test "with an arm that hangs loose the rest stands as before" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.clips().setClip("Hang");
    try strong(stage, .{});
    stage.ragdoll().setLoose("LeftUpperArm");
    stage.run(200);
    try expect(stage.ragdoll().state == .animated);
    const left = (try stage.boneAt("LeftHand"))[1] - (try stage.boneAt("LeftUpperArm"))[1];
    const right = (try stage.boneAt("RightHand"))[1] - (try stage.boneAt("RightUpperArm"))[1];
    std.debug.print("\n[strong] its loose hand hangs {d:.3} over its shoulder, the other {d:.3}", .{ left, right });
    try expect(left < -0.4 and right > 0.4);
}

test "with no capsule it stands by its strength too, a hard push throws it down, and it stands again" {
    for (Who.all) |who| {
        errdefer std.debug.print("\n[strong, bare] {t}\n", .{who});
        const stage = try Stage.initBare(who);
        defer stage.deinit();
        const calm = try Stage.initBare(who);
        defer calm.deinit();
        try strong(stage, .{});
        stage.ragdoll().get_up_after = 0.3;
        var widest: f32 = 0;
        for (0..120) |_| {
            stage.tick();
            calm.tick();
            widest = @max(widest, try farthest(stage, calm));
        }
        try expect(stage.record().mode == .standing and dials(stage).standing);
        const character = hero(stage);
        const record = stage.record();
        const shove = math.splat3(record.entry.mass * record.heavier * 5) * math.vec3(0, 0, -1);
        try expect(ragdoll_control.push(&stage.world, stage.simulation, &character, .{ .part = 1, .impulse = shove }));
        stage.run(30);
        try expect(stage.ragdoll().state == .limp);
        const thrown = stage.ragdoll().position[2];
        var took: usize = 30;
        while (stage.ragdoll().state != .animated or stage.record().mode != .standing) : (took += 1) {
            if (took > 700) return error.NeverStood;
            stage.tick();
        }
        stage.run(60);
        std.debug.print("\n[strong, bare] {t}: {d:.3} m from its clip at most, thrown to {d:.2}, stands again after {d} steps, its feet at {d:.3}", .{ who, widest, thrown, took, stage.heroAt()[1] });
        try expect(stage.ragdoll().state == .animated and dials(stage).standing);
        try expect(@abs(stage.heroAt()[1]) < 0.002);
    }
    std.debug.print("\n", .{});
}

test "without its strength it stands by its clips again, and the box doll never sees it" {
    const stage = try Stage.init(.fox);
    defer stage.deinit();
    const calm = try Stage.init(.fox);
    defer calm.deinit();
    try strong(stage, .{});
    stage.run(40);
    calm.run(40);
    try expectEqual(@as(usize, 0), stage.jolt().ragdolls.count());
    try expect(try farthest(stage, calm) > 0);
    stage.world.removeComponent(stage.model, ActiveRagdoll);
    stage.run(3);
    calm.run(3);
    try expectEqual(@as(f32, 0), try farthest(stage, calm));
    try expectEqual(@as(usize, 0), stage.jolt().skeletons.body_count);
    try expect(stage.world.getComponent(stage.model, body_pose.BodyPose) == null);
}

test "two that stand by their strength are the same bit for bit, and a saved one goes on the same way" {
    const first = try Stage.init(.fighter);
    defer first.deinit();
    const second = try Stage.init(.fighter);
    defer second.deinit();
    for ([_]*Stage{ first, second }) |stage| {
        stage.clips().setClip("walk_forward");
        try strong(stage, .{ .strength = 0.8 });
        stage.run(40);
        _ = pushBy(stage, "left arm", math.vec3(1, 0, -1), 0.6);
    }
    for (0..40) |_| {
        first.tick();
        second.tick();
        try expectEqual(@as(f32, 0), try farthest(first, second));
    }
    const allocator = std.testing.allocator;
    const saved = try first.simulation.saveState(allocator);
    defer allocator.free(saved);
    // The world is the game's to put back.
    const clips = first.clips().*;
    const pose = first.world.getComponent(first.model, body_pose.BodyPose).?.*;
    for (0..20) |_| first.tick();
    try expect(first.ragdoll().state == .animated);
    try first.simulation.restoreState(saved);
    first.clips().* = clips;
    try first.world.setComponent(first.model, body_pose.BodyPose, pose);

    for (0..20) |step| {
        first.tick();
        second.tick();
        const away = try farthestJoint(first, second);

        errdefer std.debug.print("\nat step {d}: {s} {d:.4}\n", .{ step, away.name, away.away });
        try expect(away.away < 1e-3);
    }
}
