//! Tests for the Animator component (struct only — playback advance lives in
//! `animation/system.zig`, tested there).
const std = @import("std");
const components = @import("mod.zig");

test "Animator defaults" {
    const animator = components.Animator{};
    try std.testing.expectEqualStrings("", animator.getClip());
    try std.testing.expectEqual(@as(f32, 1.0), animator.speed);
    try std.testing.expect(animator.playing);
    try std.testing.expect(animator.loop);
    try std.testing.expectEqual(@as(f32, 0.0), animator.time);
}

test "Animator get/set clip" {
    var animator = components.Animator{};
    animator.setClip("Walk");
    try std.testing.expectEqualStrings("Walk", animator.getClip());
}

test "Animator set clip truncates at 63 bytes" {
    var animator = components.Animator{};
    const long_name: [100]u8 = @splat('x');
    animator.setClip(&long_name);
    try std.testing.expectEqual(@as(u8, 63), animator.clip_len);
    const expected: [63]u8 = @splat('x');
    try std.testing.expectEqualStrings(&expected, animator.getClip());
}

test "animator_meta describes every field" {
    try std.testing.expectEqualStrings("Animator", components.animator_meta.name);
    try std.testing.expectEqualStrings("Animation", components.animator_meta.category);
    try std.testing.expectEqual(@as(usize, 8), components.animator_meta.fields.len);
}
