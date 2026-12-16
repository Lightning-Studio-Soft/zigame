//! Tests for the `Joint` component's data, metadata and the one thing it does
//! in the behaviour phase (the `broke` event). How a joint HOLDS bodies is
//! `src/physics/joints_tests.zig`, against both engines.
const std = @import("std");
const components = @import("mod.zig");
const joint_mod = @import("joint.zig");
const support = @import("behaviour_test_support.zig");
const math = @import("../math/vec.zig");
const null_entity = @import("../ecs/sparse_set.zig").null_entity;

test "Joint defaults are a free hinge about +Y to the world" {
    const joint = components.Joint{};
    try std.testing.expectEqual(components.JointKind.hinge, joint.kind);
    try std.testing.expectEqual(null_entity, joint.target);
    try std.testing.expect(!joint.limited);
    try std.testing.expectEqual(components.JointMotor.off, joint.motor);
    try std.testing.expect(!joint.collide_connected);
    try std.testing.expect(joint.enabled);
    try std.testing.expectEqual(@as(f32, 0), joint.break_force);
    try std.testing.expectEqual(math.Vec{ 0, 1, 0, 0 }, joint_mod.unitAxis(joint));
}

test "Joint metadata describes every authored field and none of the runtime ones" {
    try std.testing.expectEqualStrings("Joint", components.joint_meta.name);
    try std.testing.expectEqualStrings("Physics", components.joint_meta.category);
    try std.testing.expectEqual(@as(usize, 20), components.joint_meta.fields.len);
    for ([_][]const u8{ "value", "broken", "reported" }) |runtime| {
        try std.testing.expect(components.joint_meta.field(runtime) == null);
    }
    for (components.joint_meta.fields) |field| try std.testing.expect(field.tooltip.len > 0);
}

test "a zero axis is read as +Y and any other is made unit length" {
    try std.testing.expectEqual(math.Vec{ 0, 1, 0, 0 }, joint_mod.unitAxis(.{ .axis = .{ 0, 0, 0, 0 } }));
    const axis = joint_mod.unitAxis(.{ .axis = .{ 0, 0, -3, 0 } });
    try std.testing.expectApproxEqAbs(@as(f32, -1), axis[2], 1e-6);
}

test "a joint physics marked broken emits broke once, in the behaviour phase" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const chain = try fixture.spawnAt("Chain", math.vec3(0, 3, 0));
    try fixture.world.setComponent(chain, components.Joint, .{ .kind = .point });
    fixture.run(2);
    try std.testing.expect(!fixture.recorder.sawTopic(joint_mod.broke_event));

    // What `writeBack` does when the solver snaps it.
    fixture.world.getComponentMut(chain, components.Joint).?.broken = true;
    fixture.run(3);
    try std.testing.expect(fixture.recorder.sawTopic(joint_mod.broke_event));
    var count: usize = 0;
    for (fixture.recorder.seen.items) |event| {
        if (std.mem.eql(u8, event.topic(), joint_mod.broke_event) and event.source == chain) count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}
