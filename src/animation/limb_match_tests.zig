//! Tests for `limb_match.zig`: an arm that reaches becomes one turned by hand
//! and back, and nobody sees either change.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const climb = @import("climb_fixture.zig");
const layers_mod = @import("layers.zig");
const library_mod = @import("library.zig");
const limb_ik = @import("limb_ik.zig");
const limb_match = @import("limb_match.zig");
const mirrored = @import("mirrored_fixture.zig");
const system = @import("system.zig");

const Vec = math.Vec;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const dt: f32 = 1.0 / 60.0;
const most_nodes = 64;

/// The climber with a left hand that reaches.
const Rig = struct {
    project: climb.ClimbProject,
    library: library_mod.Library,
    world: world_mod.World,
    entity: world_mod.Entity,

    fn init(rig: *Rig, clip: []const u8, pole: Vec) !void {
        rig.project = try climb.ClimbProject.init();
        errdefer rig.project.deinit();
        rig.library = library_mod.Library.init(std.testing.allocator);
        rig.library.setRoot(rig.project.root());
        rig.world = world_mod.World.init(std.testing.allocator);
        rig.entity = try rig.world.createEntity();
        try rig.world.setComponent(rig.entity, components.Transform, .{});
        var renderer = components.MeshRenderer{};
        renderer.setMesh("assets/climber.glb");
        try rig.world.setComponent(rig.entity, components.MeshRenderer, renderer);
        if (clip.len > 0) {
            var animator = components.Animator{};
            animator.setClip(clip);
            try rig.world.setComponent(rig.entity, components.Animator, animator);
        }
        var ik = components.LimbIk{};
        const limb = ik.add("LeftHand", "LeftHand").?;
        limb.pad = math.vec3(climb.left_palm[0], climb.left_palm[1], climb.left_palm[2]);
        limb.pole = pole;
        limb.fade = 0.3;
        try rig.world.setComponent(rig.entity, components.LimbIk, ik);
    }

    fn deinit(rig: *Rig) void {
        rig.world.deinit();
        rig.library.deinit();
        rig.project.deinit();
    }

    fn entry(rig: *Rig) *const library_mod.Entry {
        return rig.library.get("assets/climber.glb").?;
    }

    fn hand(rig: *Rig) *components.LimbIkLimb {
        return &rig.world.getComponentMut(rig.entity, components.LimbIk).?.limbs[0];
    }

    fn posed(rig: *Rig) *components.PosedBones {
        return rig.world.getComponentMut(rig.entity, components.PosedBones).?;
    }

    fn tick(rig: *Rig) void {
        system.tickWith(&rig.world, .{ .library = &rig.library }, dt);
    }

    fn match(rig: *Rig, to: limb_match.To, ease: ?f32) !void {
        try limb_match.match(rig.library.frameAllocator(), &rig.world, rig.entity, rig.entry(), 0, to, ease);
    }

    /// Where every bone is as it is drawn.
    fn drawn(rig: *Rig) ![most_nodes]Vec {
        const model = &rig.entry().model;
        const scratch = rig.library.frameAllocator();
        const plan = layers_mod.planOf(scratch, &rig.world, rig.entity, model) orelse layers_mod.Plan{ .base = .{} };
        const pose = try layers_mod.evaluate(scratch, model, &plan);
        var out: [most_nodes]Vec = @splat(math.vec3_zero);
        for (try limb_ik.worldOf(scratch, model, &pose), 0..) |matrix, index| out[index] = limb_ik.positionOf(matrix);
        return out;
    }

    fn at(rig: *Rig, places: *const [most_nodes]Vec, bone: []const u8) Vec {
        return places[limb_ik.nodeNamed(&rig.entry().model, bone).?];
    }
};

/// The farthest any bone is from where it was.
fn farthest(from: *const [most_nodes]Vec, to: *const [most_nodes]Vec) f32 {
    var most: f32 = 0;
    for (from, to) |was, now| most = @max(most, math.length3(now - was)[0]);
    return most;
}

test "a hand that reaches is turned by hand from where it is, and back again" {
    var rig: Rig = undefined;
    try rig.init("", math.vec3_zero);
    defer rig.deinit();
    rig.hand().reachFor(math.vec3(0.4, 1.7, 0.35), math.vec3_zero);
    for (0..40) |_| rig.tick();
    const reached = try rig.drawn();
    try expect(math.length3(rig.hand().contact - math.vec3(0.4, 1.7, 0.35))[0] < 2e-3);

    try rig.match(.fk, 0);
    try expect(farthest(&reached, &try rig.drawn()) < 2e-4);
    for (0..40) |_| rig.tick();
    try expect(farthest(&reached, &try rig.drawn()) < 2e-4);
    try expectEqual(@as(usize, 3), rig.posed().list().len);
    try expectEqual(components.LimbIkMode.free, rig.hand().mode);

    // From there a bone is turned by hand.
    const elbow = rig.posed().find("LeftForearm").?.*;
    try rig.posed().set("LeftForearm", .{ .turn = .{ elbow.turn[0], elbow.turn[1], elbow.turn[2] + 40 } }, 0);
    const turned = try rig.drawn();
    try expect(math.length3(rig.at(&turned, "LeftHand") - rig.at(&reached, "LeftHand"))[0] > 0.1);

    // And led by the hand again: the palm stays there while the turns die out
    // under it, and the wrist turns about it as slowly as they do.
    try rig.match(.ik, 0.3);
    try expect(farthest(&turned, &try rig.drawn()) < 2e-4);
    var off: f32 = 0;
    var most: f32 = 0;
    var last = turned;
    for (0..60) |_| {
        rig.tick();
        const now = try rig.drawn();
        off = @max(off, math.length3(rig.hand().contact - rig.hand().target)[0]);
        most = @max(most, farthest(&last, &now));

        last = now;
    }
    std.debug.print("\n[match] the palm is held within {d:.5} m, a bone goes {d:.4} m a step at most\n", .{ off, most });
    try expect(off < 1e-3 and most < 0.012);
    try expectEqual(@as(usize, 0), rig.posed().list().len);
}

/// How far a bone goes at most in each of the next `count` steps, and how far
/// the palm is from where it is held.
fn watch(rig: *Rig, count: usize, last: *[most_nodes]Vec, out: []f32) !f32 {
    var off: f32 = 0;
    for (out[0..count]) |*length| {
        rig.tick();
        const now = try rig.drawn();
        length.* = farthest(last, &now);
        last.* = now;
        if (rig.hand().mode == .reach) off = @max(off, math.length3(rig.hand().contact - rig.hand().target)[0]);
    }
    return off;
}

/// The longest of `steps` against their mean.
fn peak(steps: []const f32) f32 {
    var total: f32 = 0;
    for (steps) |length| total += length;
    return std.mem.max(f32, steps) / (total / @as(f32, @floatFromInt(steps.len)));
}

test "an arm the file mirrors goes over and back as one it doesn't" {
    var worst: f32 = 0;
    for (mirrored.ways) |way| {
        var rigs: [2]Rig = undefined;
        try rigs[0].init("", math.vec3_zero);
        defer rigs[0].deinit();
        try rigs[1].init("", math.vec3_zero);
        defer rigs[1].deinit();
        const model = @constCast(&rigs[1].entry().model);
        try mirrored.mirrorFrom(model, limb_ik.nodeNamed(model, "LeftUpperArm").?, way);
        for (&rigs) |*rig| rig.hand().reachFor(math.vec3(0.4, 1.7, 0.35), math.vec3_zero);
        var most: f32 = 0;
        for (0..120) |step| {
            for (&rigs) |*rig| {
                if (step == 40) try rig.match(.fk, 0);
                if (step == 50) try rig.posed().set("LeftForearm", .{ .turn = .{ 10, -20, 40 } }, 0);
                if (step == 60) try rig.match(.ik, 0.3);
                rig.tick();
            }
            most = @max(most, farthest(&try rigs[0].drawn(), &try rigs[1].drawn()));
        }
        std.debug.print("[match] an arm mirrored across {any}: {d:.5} m from the other at most\n", .{ way, most });
        worst = @max(worst, most);
    }
    try expect(worst < 1e-3);
}

test "with a clip under it and an elbow that has a side, nothing jumps" {
    var rig: Rig = undefined;
    try rig.init("Idle", math.vec3(0, -1, -0.5));
    defer rig.deinit();
    rig.hand().reachFor(math.vec3(0.4, 1.7, 0.35), math.vec3_zero);
    for (0..40) |_| rig.tick();
    var last = try rig.drawn();
    var steps: [60]f32 = undefined;
    _ = try watch(&rig, 20, &last, &steps);
    const still = std.mem.max(f32, steps[0..20]);
    try rig.match(.fk, null);
    _ = try watch(&rig, 40, &last, &steps);
    try expect(std.mem.max(f32, steps[0..40]) < still + 2e-4);

    // Turned by hand it eases to a stop: the longest step is the first, twice
    // the mean one.
    try rig.posed().set("LeftUpperArm", .{ .turn = .{ 20, 30, -50 } }, 0.5);
    _ = try watch(&rig, 60, &last, &steps);
    try expect(peak(steps[0..30]) < 2.2);

    // Led again it goes the same way to where the elbow points, and the palm
    // stays all the way.
    try rig.match(.ik, 0.3);
    const off = try watch(&rig, 60, &last, &steps);
    std.debug.print("\n[match] led again: {d:.4} m in the longest step, {d:.2} of the mean, the palm within {d:.5} m, after it {d:.5}\n", .{ std.mem.max(f32, steps[0..18]), peak(steps[0..18]), off, std.mem.max(f32, steps[18..]) });
    try expect(peak(steps[0..18]) < 2.2 and off < 1e-3 and std.mem.max(f32, steps[18..]) < still + 2e-4);
    const now = try rig.drawn();
    const line = limb_ik.normalized(rig.at(&now, "LeftHand") - rig.at(&now, "LeftUpperArm"));
    const elbow = rig.at(&now, "LeftForearm") - rig.at(&now, "LeftUpperArm");
    const side = elbow - line * math.dot3(elbow, line);
    const pole = math.vec3(0, -1, -0.5) - line * math.dot3(math.vec3(0, -1, -0.5), line);
    try expect(limb_ik.angleBetween(side, pole) < 0.02);
}

test "what happens to it on the way back to the limb doesn't show either" {
    var rig: Rig = undefined;
    try rig.init("Idle", math.vec3(0, -1, -0.5));
    defer rig.deinit();
    rig.hand().reachFor(math.vec3(0.4, 1.7, 0.35), math.vec3_zero);
    for (0..40) |_| rig.tick();
    try rig.match(.fk, null);
    try rig.posed().set("LeftUpperArm", .{ .turn = .{ 20, 30, -50 } }, 0);
    rig.tick();
    var last = try rig.drawn();
    var steps: [60]f32 = undefined;

    // By hand again half way.
    try rig.match(.ik, 0.3);
    _ = try watch(&rig, 9, &last, &steps);
    const pace = steps[8];
    try rig.match(.fk, null);
    _ = try watch(&rig, 30, &last, &steps);
    std.debug.print("\n[match] stopped half way: {d:.5} m after {d:.4} a step\n", .{ std.mem.max(f32, steps[0..30]), pace });
    try expect(std.mem.max(f32, steps[0..30]) < 2e-4);
    try expectEqual(@as(usize, 3), rig.posed().list().len);

    // Let go half way: from there to the clip.
    try rig.match(.ik, 0.3);
    _ = try watch(&rig, 9, &last, &steps);
    rig.hand().release();
    _ = try watch(&rig, 40, &last, &steps);
    std.debug.print("[match] let go half way: {d:.2} of the mean step\n", .{peak(steps[0..18])});
    try expect(peak(steps[0..18]) < 3);
    try expectEqual(@as(usize, 0), rig.posed().list().len);
    try expect(std.mem.max(f32, steps[20..40]) < 1e-3);

    // A limb that shows only in part has half of the clip at the end.
    try rig.posed().set("LeftUpperArm", .{ .turn = .{ 20, 30, -50 } }, 0);
    rig.tick();
    last = try rig.drawn();
    rig.hand().weight = 0.5;
    try rig.match(.ik, 0.3);
    _ = try watch(&rig, 40, &last, &steps);
    std.debug.print("[match] half of it: {d:.2} of the mean step, after it {d:.5}\n", .{ peak(steps[0..18]), std.mem.max(f32, steps[18..40]) });
    try expect(peak(steps[0..18]) < 3 and std.mem.max(f32, steps[18..40]) < 1e-3);

    // The limbs switched off on the way.
    try rig.posed().set("LeftUpperArm", .{ .turn = .{ 20, 30, -50 } }, 0);
    rig.hand().weight = 1;
    rig.tick();
    last = try rig.drawn();
    try rig.match(.ik, 0.3);
    _ = try watch(&rig, 9, &last, &steps);
    rig.world.removeComponent(rig.entity, components.LimbIk);
    rig.world.removeComponent(rig.entity, limb_ik.Solve);
    for (steps[0..40]) |*length| {
        rig.tick();
        const now = try rig.drawn();
        length.* = farthest(&last, &now);
        last = now;
    }
    std.debug.print("[match] its LimbIk gone half way: {d:.2} of the mean step\n", .{peak(steps[0..18])});
    try expect(peak(steps[0..18]) < 3 and rig.posed().list().len == 0);
}

test "a chain of four and its fingers go over the same way" {
    var rig: Rig = undefined;
    try rig.init("Idle", math.vec3_zero);
    defer rig.deinit();
    rig.hand().bends = 4;
    rig.hand().bend = 90;
    rig.hand().setFingers("LeftMiddle1");
    rig.hand().grip = 50;
    rig.hand().reachFor(math.vec3(0.45, 1.6, 0.4), math.vec3_zero);
    for (0..60) |_| rig.tick();
    var last = try rig.drawn();
    var steps: [60]f32 = undefined;
    const tip = "LeftMiddle2";
    const closed = rig.at(&last, tip) - rig.at(&last, "LeftHand");

    try rig.match(.fk, 0.3);
    try expect(farthest(&last, &try rig.drawn()) < 3e-4);
    _ = try watch(&rig, 40, &last, &steps);
    const open = rig.at(&last, tip) - rig.at(&last, "LeftHand");
    std.debug.print("\n[match] the finger's joint goes {d:.4} m as it opens, {d:.2} of the mean step\n", .{ math.length3(open - closed)[0], peak(steps[0..18]) });
    try expect(math.length3(open - closed)[0] > 0.01 and peak(steps[0..18]) < 2.3);
    try expectEqual(@as(usize, 5), rig.posed().list().len);

    try rig.posed().set("LeftForearm", .{ .turn = .{ 0, -40, 20 } }, 0);
    rig.tick();
    last = try rig.drawn();
    try rig.match(.ik, 0.3);
    const off = try watch(&rig, 40, &last, &steps);
    std.debug.print("[match] four bones back: {d:.4} m in the longest step, {d:.2} of the mean, the palm within {d:.5}, after it {d:.5}\n", .{ std.mem.max(f32, steps[0..18]), peak(steps[0..18]), off, std.mem.max(f32, steps[18..40]) });
    // As near as the passes over four bones bring it by themselves.
    try expect(peak(steps[0..18]) < 2.6 and off < rig.hand().gap + 1e-3 and std.mem.max(f32, steps[18..40]) < 2e-3);
    try expectEqual(@as(usize, 0), rig.posed().list().len);

    // One whose bones may not turn far enough to hold it there from the clip
    // goes to where they do, no faster.
    try rig.match(.fk, 0);
    try rig.posed().set("LeftForearm", .{ .turn = .{ 0, -40, 20 } }, 0);
    rig.tick();
    last = try rig.drawn();
    rig.hand().bend = 20;
    try rig.match(.ik, 0.3);
    const short = try watch(&rig, 40, &last, &steps);
    std.debug.print("[match] and held short: {d:.2} of the mean step, the palm {d:.3} m from there in the end, after it {d:.5}\n", .{ peak(steps[0..18]), short, std.mem.max(f32, steps[18..40]) });
    try expect(peak(steps[0..18]) < 3 and short > 0.02 and std.mem.max(f32, steps[18..40]) < 2e-3);
}

test "between the two by its weight, the hand goes as far each step" {
    var rig: Rig = undefined;
    try rig.init("", math.vec3_zero);
    defer rig.deinit();
    try rig.world.setComponent(rig.entity, components.PosedBones, .{});
    try rig.posed().set("LeftUpperArm", .{ .turn = .{ 0, 0, -70 } }, 0);
    rig.hand().fade = 0;
    rig.hand().weight = 0;
    rig.hand().reachFor(math.vec3(0.35, 1.75, 0.4), math.vec3_zero);
    rig.tick();
    var last = try rig.drawn();
    const start = rig.at(&last, "LeftHand");
    var most: f32 = 0;
    for (1..61) |step| {
        rig.hand().weight = @as(f32, @floatFromInt(step)) / 60.0;
        rig.tick();
        const now = try rig.drawn();
        most = @max(most, math.length3(rig.at(&now, "LeftHand") - rig.at(&last, "LeftHand"))[0]);
        last = now;
    }
    const whole = math.length3(rig.at(&last, "LeftHand") - start)[0];
    std.debug.print("\n[match] {d:.3} m in 60 steps, {d:.4} m in the longest\n", .{ whole, most });
    try expect(whole > 0.5 and most < 3 * whole / 60.0);
}

test "a limb that isn't there is refused" {
    var rig: Rig = undefined;
    try rig.init("", math.vec3_zero);
    defer rig.deinit();
    rig.tick();
    try std.testing.expectError(error.NoLimb, limb_match.match(rig.library.frameAllocator(), &rig.world, rig.entity, rig.entry(), 1, .fk, 0));
    rig.hand().setBone("LeftHnad");
    try std.testing.expectError(error.NoBone, rig.match(.fk, 0));
    // One that is switched off shows nothing to go on from.
    rig.hand().setBone("LeftHand");
    try rig.world.setComponent(rig.entity, components.PosedBones, .{ .enabled = false });
    try std.testing.expectError(error.SwitchedOff, rig.match(.fk, 0));
}

test "an arm straight up goes back to the limb without lifting the character" {
    var rig: Rig = undefined;
    try rig.init("Idle", math.vec3_zero);
    defer rig.deinit();
    rig.tick();
    // The clip's hand hangs down; this one is straight above the shoulder.
    try rig.world.setComponent(rig.entity, components.PosedBones, .{});
    try rig.posed().set("LeftUpperArm", .{ .turn = .{ 0, 0, 80 } }, 0);
    try rig.posed().set("LeftForearm", .{ .turn = .{ 0, 0, 0 } }, 0);
    try rig.posed().set("LeftHand", .{ .turn = .{ 0, 0, 0 } }, 0);
    rig.tick();
    var last = try rig.drawn();
    try rig.match(.ik, 0.2);
    const wrist = rig.at(&last, "LeftHand");
    var lifted: f32 = 0;
    var gone: f32 = 0;
    var steps: [40]f32 = undefined;
    for (&steps) |*length| {
        rig.tick();
        const now = try rig.drawn();
        lifted = @max(lifted, math.length3(rig.world.getComponent(rig.entity, components.LimbIk).?.offset)[0]);
        gone = @max(gone, math.length3(rig.at(&now, "LeftHand") - wrist)[0]);
        length.* = farthest(&last, &now);
        last = now;
    }
    // The hand turns right over in those twelve steps, and nothing else shows.
    std.debug.print("\n[match] straight up and back: the body moves {d:.4} m, the wrist {d:.4} m, a bone at most {d:.4} m a step, {d:.2} of the mean, after it {d:.5}\n", .{ lifted, gone, std.mem.max(f32, &steps), peak(steps[0..12]), std.mem.max(f32, steps[12..]) });
    try expect(lifted < 1e-3 and gone < 0.04);
    try expect(peak(steps[0..12]) < 2.5 and std.mem.max(f32, steps[12..]) < 1e-3);
    try expect(rig.posed().list().len == 0);
}
