//! Tests for `jolt_rocking.zig`: pushes on characters that stand, walk and
//! run, on the stage of `ragdoll_fixture.zig`.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const body_pose = @import("../animation/body_pose.zig");
const body_sample = @import("../animation/body_sample.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const body_cache = @import("body_cache.zig");
const body_plan = @import("body_plan.zig");
const fixture = @import("ragdoll_fixture.zig");
const ragdoll_control = @import("ragdoll_control.zig");
const rocking = @import("ragdoll_rocking.zig");

const Stage = fixture.Stage;
const Who = fixture.Who;
const Vec = math.Vec;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// What each of them is hit on, and how hard: an arm or a tail or a leg.
fn target(who: Who) struct { name: []const u8, speed: f32 } {
    return switch (who) {
        .climber, .fighter => .{ .name = "left arm", .speed = 0.5 },
        .fox => .{ .name = "tail", .speed = 0.5 },
        .swarmling => .{ .name = "left leg", .speed = 0.3 },
    };
}

fn hero(stage: *Stage) ragdoll_control.Character {
    return ragdoll_control.of(&stage.world, &stage.library, stage.hero).?;
}

/// Push it so that the whole of it would gain `speed` along `way`.
fn pushBy(stage: *Stage, part: u8, way: Vec, speed: f32) bool {
    const character = hero(stage);
    const record = stage.record();
    const mass = record.entry.mass * record.heavier;
    return ragdoll_control.push(&stage.world, stage.simulation, &character, .{ .part = part, .impulse = way * math.splat3(mass * speed) });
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

test "a push rocks the limb it hits, the clip plays on, and in the time it is given nothing of it is left" {
    for (Who.all) |who| {
        errdefer std.debug.print("\n[{s}]\n", .{@tagName(who)});
        const stage = try Stage.init(who);
        defer stage.deinit();
        const calm = try Stage.init(who);
        defer calm.deinit();
        var film = fixture.Film.init();
        defer film.deinit();
        if (who == .climber or who == .fighter) film.look[1] = 1;
        stage.run(30);
        calm.run(30);
        const hit = target(who);
        const part = hero(stage).partNamed(hit.name).?;
        const swings = stage.record().entry.swings[part];
        try expect(!pushBy(stage, part, math.vec3(0.3, 0, -1), hit.speed));
        var widest: f32 = 0;
        var widest_at: usize = 0;
        var fastest: f32 = 0;
        _ = try stage.moved();
        for (0..40) |step| {
            stage.tick();
            calm.tick();
            const away = try farthest(stage, calm, swings);
            if (away > widest) {
                widest = away;
                widest_at = step;
            }
            fastest = @max(fastest, (try stage.moved()).distance);
            // Everything else is where it would have been, to the last bit.
            try expectEqual(@as(f32, 0), try farthest(stage, calm, swings.complement()));
            if (step < 12 or step % 6 == 0) try film.take(stage);
            try expectEqual(@as(usize, 0), stage.jolt().skeletons.body_count);
        }
        std.debug.print("\n[rock] {s}: \"{s}\" goes {d:.3} m, widest at step {d}, {d:.3} m a step at most", .{ @tagName(who), hit.name, widest, widest_at, fastest });
        try expect(widest > 0.05 and widest < 0.9);
        try expect(widest_at >= 3 and widest_at <= 8);
        try expectEqual(@as(f32, 0), try farthest(stage, calm, swings));
        try expect(stage.world.getComponent(stage.model, body_pose.BodyPose) == null);
        try expect(stage.ragdoll().state == .animated);
        try expectEqual(@as(i32, 1), @as(i32, stage.ragdoll().pushes));
        try film.keep(switch (who) {
            .climber => "rock_climber",
            .fox => "rock_fox",
            .fighter => "rock_fighter",
            .swarmling => "rock_swarmling",
        });
    }
}

test "whatever the clip does underneath, a push bends no joint past its end" {
    for ([_]struct { who: Who, clip: []const u8 }{ .{ .who = .fox, .clip = "Run" }, .{ .who = .fighter, .clip = "walk_forward" }, .{ .who = .swarmling, .clip = "attack" } }) |case| {
        const stage = try Stage.init(case.who);
        defer stage.deinit();
        errdefer std.debug.print("\n[{s} {s}]\n", .{ @tagName(case.who), case.clip });
        stage.clips().setClip(case.clip);
        stage.run(8);
        const entry = stage.record().entry;
        const loaded = stage.library.get(case.who.file()).?;
        const scratch = stage.arena.allocator();
        var swung: f32 = 0;
        var earlier = body_sample.placesOf(scratch, &stage.world, stage.model, loaded, entry, .underneath).?;
        for (0..240) |step| {
            // A part after another, from every side, at every phase of the clip.
            if (step % 7 == 0) {
                const angle = @as(f32, @floatFromInt(step)) * 0.7;
                stage.ragdoll().knock_down = 0;
                _ = pushBy(stage, @intCast((step / 7) % entry.plan.count), math.vec3(@sin(angle), 0.2, @cos(angle)), 1.2);
            }
            stage.tick();
            const shown = body_sample.placesOf(scratch, &stage.world, stage.model, loaded, entry, .shown).?;
            const under = body_sample.placesOf(scratch, &stage.world, stage.model, loaded, entry, .underneath).?;
            for (entry.plan.list(), 0..) |*part, index| {
                if (part.above == body_plan.no_part) continue;
                const now = math.qmul(shown[index].turn, limb_ik.conjugate(shown[part.above].turn));
                const plain = math.qmul(under[index].turn, limb_ik.conjugate(under[part.above].turn));
                swung = @max(swung, rockAngle(now, plain));
                // The clip moves on by one step after the swing was fitted to
                // it, and what that does to a twist grows as a joint folds.
                const moved = rockAngle(plain, math.qmul(earlier[index].turn, limb_ik.conjugate(earlier[part.above].turn)));
                const folded = part.joint.bentBy(plain);
                const grows = 1 / @max(@cos(@min(@sqrt(folded.bend * folded.bend + folded.side * folded.side), 3) / 2), 0.1);
                errdefer std.debug.print("\n{s} at step {d}: {any} over {any}, moved {d:.3}\n", .{ loaded.model.nodes[part.bone].name, step, part.joint.bentBy(now), folded, moved });
                try expect(rocking.past(&part.joint, now) <= rocking.past(&part.joint, plain) + 0.03 + moved * grows);
            }
            earlier = under;
        }
        try expect(swung > 0.5);
    }
}

fn rockAngle(first: math.Quat, second: math.Quat) f32 {
    const between = math.qmul(first, limb_ik.conjugate(second));
    return 2 * std.math.atan2(math.length3(between)[0], @abs(between[3]));
}

test "what lately pushed it adds up, and at knock_down it falls" {
    const back = math.vec3(0, 0, -1);
    {
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        stage.run(5);
        const chest = hero(stage).partNamed("chest").?;
        // Light ones a tenth of a second apart: the fourth is one too many.
        var felled: ?usize = null;
        for (0..6) |count| {
            if (pushBy(stage, chest, back, 0.7)) {
                felled = count;
                break;
            }
            stage.run(6);
        }
        try expectEqual(@as(?usize, 3), felled);
        stage.run(2);
        try expect(stage.ragdoll().state == .limp);
        try expect(stage.jolt().skeletons.body_count > 0);
    }
    {
        // The same ones two seconds apart never do.
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        stage.run(5);
        for (0..6) |_| {
            try expect(!pushBy(stage, 2, back, 0.7));
            stage.run(120);
        }
        try expect(stage.ragdoll().state == .animated);
        // At 0 nothing does.
        stage.ragdoll().knock_down = 0;
        try expect(!pushBy(stage, 2, back, 30));
        stage.run(3);
        try expect(stage.ragdoll().state == .animated);
    }
    {
        // The simulation's own door knows it too, a step later.
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        stage.run(5);
        const head = (try stage.boneAt("Head")) + math.vec3(0, 0.05, 0);
        try expect(stage.simulation.applyImpulseAtPoint(stage.hero, math.vec3(0, 0, -20), head));
        stage.run(1);
        try expect(stage.record().rock.any());
        try expect(stage.record().rock.swinging.isSet(hero(stage).partNamed("head").?));
        try expect(stage.simulation.applyImpulseAtPoint(stage.hero, math.vec3(0, 0, -200), head));
        stage.run(2);
        try expect(stage.ragdoll().state == .limp);
        stage.run(20);
        // Thrown back, not only down.
        try expect(stage.ragdoll().position[2] < -0.5);
    }
}

test "one knocked over while it rocks falls from how it is drawn" {
    const stage = try Stage.init(.fighter);
    defer stage.deinit();
    stage.run(20);
    const arm = hero(stage).partNamed("left arm").?;
    try expect(!pushBy(stage, arm, math.vec3(0, 0, -1), 1));
    stage.run(1);
    const bone = stage.library.get(stage.who.file()).?.model.nodes[stage.record().entry.plan.parts[arm + 2].bone].name;
    var steps: [4]Vec = undefined;
    var last = try stage.boneAt(bone);
    for (&steps, 0..) |*step, index| {
        // The arm is on its way out when it is told to fall.
        if (index == 0) stage.ragdoll().fall();
        stage.tick();
        const now = try stage.boneAt(bone);
        step.* = now - last;
        last = now;
    }
    try expect(stage.jolt().skeletons.body_count > 0);
    try expect(!stage.record().rock.any());
    std.debug.print("\n[rock] then falls: the hand goes {d:.3}, then with its body {d:.3}, {d:.3} and {d:.3} m a step", .{ math.length3(steps[0])[0], math.length3(steps[1])[0], math.length3(steps[2])[0], math.length3(steps[3])[0] });
    try expect(math.length3(steps[0])[0] > 0.02);
    // The body goes on as the swing was going.
    for (steps[0..3], steps[1..]) |step, next| try expect(math.length3(next - step)[0] < 0.02);
}

test "a machine that is only told of a push rocks it the same" {
    const stage = try Stage.init(.fighter);
    defer stage.deinit();
    const watcher = try Stage.init(.fighter);
    defer watcher.deinit();
    stage.run(20);
    watcher.run(20);
    const arm = hero(stage).partNamed("left arm").?;
    try expect(!pushBy(stage, arm, math.vec3(0.2, 0, -1), 0.6));
    stage.run(1);
    watcher.run(1);
    // What the component says is all that is sent.
    const sent = stage.ragdoll().*;
    try expectEqual(@as(u8, 1), sent.pushes);
    try expectEqual(arm, sent.pushed_part);
    watcher.ragdoll().pushes = sent.pushes;
    watcher.ragdoll().pushed_part = sent.pushed_part;
    watcher.ragdoll().push = sent.push;
    var widest: f32 = 0;
    for (0..12) |_| {
        const there = stage.record().rock.turned[arm];
        watcher.tick();
        const here = watcher.record().rock.turned[arm];
        widest = @max(widest, math.length3(there)[0]);
        // The clips breathe: a step later the arm hangs a hair differently.
        try expect(math.length3(there - here)[0] < 0.02);
        stage.tick();
    }
    try expect(widest > 0.2);
    // Told once, it rocks once.
    watcher.run(60);
    try expect(!watcher.record().rock.any());
}

test "a push at rock 0 rocks nothing and still knocks down, and one that gets up is not rocked" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    stage.run(5);
    stage.ragdoll().rock = 0;
    try expect(!pushBy(stage, 2, math.vec3(0, 0, -1), 1));
    stage.run(1);
    try expect(!stage.record().rock.any());
    try expect(pushBy(stage, 2, math.vec3(0, 0, -1), 1.5));
    stage.run(240);
    stage.ragdoll().rock = 1;
    stage.ragdoll().rise();
    stage.run(10);
    try expect(stage.ragdoll().state == .getting_up);
    try expect(!pushBy(stage, 2, math.vec3(0, 0, -1), 0.5));
    stage.run(1);
    try expect(!stage.record().rock.any());
    // A hard one puts it back on the floor.
    try expect(pushBy(stage, 2, math.vec3(0, 0, -1), 2.5));
    stage.run(3);
    try expect(stage.ragdoll().state == .limp);
    try expect(stage.jolt().skeletons.body_count > 0);
}

test {
    _ = body_cache;
}
