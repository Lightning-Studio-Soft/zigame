//! A character whose file gives its bones as one matrix each falls, lies and
//! gets up as one whose file gives a move, a turn and a size, and is drawn
//! where its body is.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const bones = @import("../animation/bones_fixture.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const mirrored = @import("../animation/mirrored_fixture.zig");
const ragdoll_control = @import("ragdoll_control.zig");
const Stage = @import("ragdoll_fixture.zig").Stage;
const Who = @import("ragdoll_fixture.zig").Who;

const expect = std.testing.expect;

/// A stage of `who` without its clips, its bones as matrices if `given`, and
/// mirrored from its root down if `way` says how.
fn stageOf(who: Who, given: bool, way: ?[3]f32) !*Stage {
    const stage = try Stage.init(who);
    errdefer stage.deinit();
    const model: *gltf.Model = @constCast(&stage.library.get(who.file()).?.model);
    if (way) |across| {
        var node = model.skins[0].joints[0];
        while (model.nodes[node].parent) |above| node = above;
        try mirrored.mirrorFrom(model, node, across);
    }
    model.animations = &.{};
    if (given) bones.asMatrices(model);
    return stage;
}

/// How far the bones of its body are drawn from where the body has them.
fn drawnOff(stage: *Stage) !f32 {
    const record = stage.record();
    const drawn = try stage.drawn();
    var most: f32 = 0;
    for (record.entry.plan.list(), 0..) |*part, index| most = @max(most, math.length3(limb_ik.positionOf(drawn[part.bone]) - record.places[index].at)[0]);
    return most;
}

fn apart(one: *Stage, other: *Stage) !f32 {
    var most: f32 = 0;
    for (try one.drawn(), try other.drawn()) |mine, theirs| most = @max(most, math.length3(limb_ik.positionOf(mine) - limb_ik.positionOf(theirs))[0]);
    return most;
}

test "one whose bones are given as matrices is drawn where its body lies, and gets up" {
    const cases = [_]struct { Who, ?[3]f32 }{ .{ .climber, null }, .{ .climber, mirrored.ways[0] }, .{ .fox, null }, .{ .fox, mirrored.ways[2] } };
    for (cases) |case| {
        errdefer std.debug.print("\n{s}, mirrored {any}\n", .{ @tagName(case[0]), case[1] });
        const plain = try stageOf(case[0], false, case[1]);
        defer plain.deinit();
        const given = try stageOf(case[0], true, case[1]);
        defer given.deinit();
        const both = [2]*Stage{ plain, given };
        for (both) |stage| {
            stage.run(5);
            const character = ragdoll_control.of(&stage.world, &stage.library, stage.hero).?;
            try expect(ragdoll_control.fall(&stage.world, stage.simulation, &character, .{ .impulse = math.vec3(0.4, 0.3, 1) * math.splat3(character.body.mass), .part = 1 }));
        }
        var early: f32 = 0;
        var off: f32 = 0;
        const stood = (try given.drawn())[given.record().entry.plan.parts[0].bone];
        for (0..200) |step| {
            for (both) |stage| stage.tick();
            if (step < 30) early = @max(early, try apart(plain, given));
            // It is told to fall, and does from the step after.
            if (given.record().mode == .limp) off = @max(off, try drawnOff(given)) else try expect(step == 0);
        }
        const lies = (try given.drawn())[given.record().entry.plan.parts[0].bone];
        std.debug.print("[matrix bones] {s}: drawn {d:.5} m from its body at most, {d:.5} m from its twin in the first half second\n", .{ @tagName(case[0]), off, early });
        try expect(math.length3(limb_ik.positionOf(lies) - limb_ik.positionOf(stood))[0] > 0.2);
        // As it lands its joints give a little, which its bones don't.
        try expect(off < 0.05);
        try expect(early < 1e-4);
        for (both) |stage| stage.ragdoll().rise();
        for (0..200) |_| for (both) |stage| stage.tick();
        for (both) |stage| try std.testing.expectEqual(components.RagdollState.animated, stage.ragdoll().state);
        // Each where it got up, standing as its file has it.
        const model = &given.library.get(case[0].file()).?.model;
        for (try given.drawn(), model.nodes) |matrix, *node| {
            if (node.parent == null) continue;
            const over = (try given.drawn())[node.parent.?];
            const local = math.mul(matrix, zm.inverse(over));
            for (local, node.matrix) |mine, theirs| try expect(math.length3(mine - theirs)[0] < 2e-3 * (1 + math.length3(theirs)[0]));
        }
    }
}

test "a push rocks bones given as matrices, and a hand hangs from them" {
    const plain = try stageOf(.climber, false, null);
    defer plain.deinit();
    const given = try stageOf(.climber, true, null);
    defer given.deinit();
    const both = [2]*Stage{ plain, given };
    for (both) |stage| stage.run(5);
    const stood = try given.boneAt("LeftHand");
    var most: f32 = 0;
    var swung: f32 = 0;
    for (0..60) |step| {
        for (both) |stage| {
            if (step == 2) {
                const character = ragdoll_control.of(&stage.world, &stage.library, stage.hero).?;
                _ = ragdoll_control.push(&stage.world, stage.simulation, &character, .{ .impulse = math.vec3(0.3, 0.1, 0.8) * math.splat3(character.body.mass) });
            }
            if (step == 40) stage.ragdoll().setLoose("left arm");
            stage.tick();
        }
        most = @max(most, try apart(plain, given));
        swung = @max(swung, math.length3(try given.boneAt("LeftHand") - stood)[0]);
    }
    try expect(swung > 0.05);
    try expect(most < 1e-3);
}
