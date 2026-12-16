//! Tests for the FootIk component (struct and descriptors; the IK itself is
//! `animation/foot_ik.zig`).
const std = @import("std");
const components = @import("mod.zig");

test "FootIk defaults: no feet named, half a metre up and down, full weight, on" {
    const ik = components.FootIk{};
    try std.testing.expectEqualStrings("", ik.getLeftFoot());
    try std.testing.expectEqualStrings("", ik.getRightFoot());
    try std.testing.expectEqual(@as(f32, 0.5), ik.ray_up);
    try std.testing.expectEqual(@as(f32, 0.5), ik.ray_down);
    try std.testing.expectEqual(@as(f32, 1), ik.weight);
    try std.testing.expect(ik.enabled);
}

test "FootIk foot names set, read back and truncate at 31 bytes" {
    var ik = components.FootIk{};
    ik.setLeftFoot("LeftFoot");
    ik.setRightFoot("mixamorig:RightFoot");
    try std.testing.expectEqualStrings("LeftFoot", ik.getLeftFoot());
    try std.testing.expectEqualStrings("mixamorig:RightFoot", ik.getRightFoot());
    const long: [40]u8 = @splat('f');
    ik.setLeftFoot(&long);
    try std.testing.expectEqual(@as(u8, 31), ik.left_foot_len);
}

test "foot_ik_meta describes every field" {
    try std.testing.expectEqualStrings("FootIk", components.foot_ik_meta.name);
    try std.testing.expectEqualStrings("Animation", components.foot_ik_meta.category);
    try std.testing.expectEqual(@as(usize, 6), components.foot_ik_meta.fields.len);
}
