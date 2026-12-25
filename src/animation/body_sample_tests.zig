//! Where a body's parts are in the pose a character is drawn in
//! (`body_sample.zig`): its clip, its layers and its limbs, and the pose of a
//! step ago of one that was told to fall.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const body_plan = @import("../physics/body_plan.zig");
const fixture = @import("../physics/ragdoll_fixture.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const body_sample = @import("body_sample.zig");
const limb_ik = @import("limb_ik.zig");

const expect = std.testing.expect;

test "each part is on its bone in the pose that is drawn, layers and all" {
    const stage = try fixture.Stage.init(.fox);
    defer stage.deinit();
    stage.clips().setClip("Run");
    try stage.world.setComponent(stage.model, components.AnimationLayers, .{});
    const layer = stage.world.getComponentMut(stage.model, components.AnimationLayers).?.add("Head", "Walk").?;
    layer.setBones("b_Head_05");
    stage.run(9);
    const mesh = body_sample.meshOf(&stage.world, stage.model).?;
    const loaded = stage.library.get(mesh).?;
    const body = stage.library.body(mesh, "").?;
    const places = body_sample.placesOf(stage.arena.allocator(), &stage.world, stage.model, loaded, body, .shown).?;
    const drawn = try stage.drawn();
    const frame = body_plan.Frame.of(world_matrices.worldOf(&stage.world, stage.model));
    for (body.plan.list(), places[0..body.plan.count]) |*part, place| {
        const at = frame.place(place).at;
        try expect(math.length3(at - limb_ik.positionOf(drawn[part.bone]))[0] < 1e-4);
    }
}

test "one told to fall keeps the pose it had before its clips moved on, and nobody else keeps any" {
    const stage = try fixture.Stage.init(.fox);
    defer stage.deinit();
    stage.clips().setClip("Run");
    stage.run(9);
    try expect(stage.world.getComponent(stage.model, body_sample.BodyStart) == null);
    const mesh = body_sample.meshOf(&stage.world, stage.model).?;
    const loaded = stage.library.get(mesh).?;
    const body = stage.library.body(mesh, "").?;
    const before = body_sample.placesOf(stage.arena.allocator(), &stage.world, stage.model, loaded, body, .shown).?;
    stage.ragdoll().fall();
    stage.animate();
    const kept = stage.world.getComponent(stage.model, body_sample.BodyStart).?;
    const after = body_sample.placesOf(stage.arena.allocator(), &stage.world, stage.model, loaded, body, .shown).?;
    var went: f32 = 0;
    for (0..body.plan.count) |index| {
        try std.testing.expectEqual(before[index], kept.places[index]);
        went = @max(went, math.length3(after[index].at - before[index].at)[0]);
    }
    // The clip did move on: the two are a step apart.
    try expect(went > 0.5);
}
