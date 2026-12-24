//! `Decal` without a device: its defaults and descriptors.
const std = @import("std");
const decal_mod = @import("decal.zig");

test "Decal defaults: a 1 m white box, painted, half fading on turned surfaces" {
    const decal = decal_mod.Decal{};
    try std.testing.expectEqualStrings("", decal.getTexture());
    try std.testing.expectEqual(@as(f32, 1), decal.size[0]);
    try std.testing.expectEqual(@as(f32, 1), decal.size[1]);
    try std.testing.expectEqual(@as(f32, 1), decal.size[2]);
    try std.testing.expectEqual(decal_mod.Blend.alpha, decal.blend);
    try std.testing.expectEqual(@as(f32, 0.5), decal.normal_fade);
    try std.testing.expectEqual(@as(i32, 0), decal.order);
    // What 1.1 added is off: a scene of before is drawn as it was.
    try std.testing.expect(!decal.lit);
    try std.testing.expect(!decal.only_parent);
    try std.testing.expectEqual(@as(f32, 0), decal.fade_distance);
}

test "Decal texture path round-trips and is cut at 127 bytes" {
    var decal = decal_mod.Decal{};
    decal.setTexture("assets/decals/scorch.png");
    try std.testing.expectEqualStrings("assets/decals/scorch.png", decal.getTexture());
    const long: [200]u8 = @splat('x');
    decal.setTexture(&long);
    try std.testing.expectEqual(@as(usize, 127), decal.getTexture().len);
}

test "Decal describes nine fields and names its two blends" {
    try std.testing.expectEqual(@as(usize, 9), decal_mod.fields.len);
    try std.testing.expectEqualStrings("Decal", decal_mod.meta.name);
    const blend = decal_mod.meta.field("blend") orelse return error.NoBlendField;
    try std.testing.expectEqual(@as(usize, 2), blend.enum_names.len);
}
