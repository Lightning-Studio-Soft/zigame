//! Tests for the BlendTree component (struct and descriptors; the blending
//! lives in `animation/blend.zig` and `animation/motion.zig`).
const std = @import("std");
const components = @import("mod.zig");

test "BlendTree defaults: named Blend, one_d, synced, no motions" {
    const tree = components.BlendTree{};
    try std.testing.expectEqualStrings("Blend", tree.getName());
    try std.testing.expectEqual(components.BlendMode.one_d, tree.mode);
    try std.testing.expect(tree.sync);
    try std.testing.expectEqual(@as(usize, 0), tree.list().len);
}

test "addMotion appends up to eight motions" {
    var tree = components.BlendTree{};
    for (0..10) |index| tree.addMotion("Walk", @floatFromInt(index), 0);
    try std.testing.expectEqual(@as(usize, 8), tree.list().len);
    try std.testing.expectEqualStrings("Walk", tree.list()[7].getClip());
    try std.testing.expectEqual(@as(f32, 7), tree.list()[7].x);
}

test "blend_tree_meta describes every field and the motions table" {
    try std.testing.expectEqualStrings("BlendTree", components.blend_tree_meta.name);
    try std.testing.expectEqualStrings("Animation", components.blend_tree_meta.category);
    try std.testing.expectEqual(@as(usize, 6), components.blend_tree_meta.fields.len);
    try std.testing.expectEqual(@as(usize, 1), components.blend_tree_meta.rows.len);
    try std.testing.expectEqual(@as(usize, 4), components.blend_tree_meta.rows[0].fields.len);
}
