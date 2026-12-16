//! `Light2D` and `SpriteLighting` without a device: defaults and descriptors.
const std = @import("std");
const light2d_mod = @import("light2d.zig");
const sprite_lighting_mod = @import("sprite_lighting.zig");

test "Light2D defaults: a white point light, 5 m, soft rim, a metre up" {
    const light = light2d_mod.Light2D{};
    try std.testing.expectEqual(light2d_mod.Kind.point, light.kind);
    try std.testing.expectEqual(@as(f32, 1), light.intensity);
    try std.testing.expectEqual(@as(f32, 5), light.radius);
    try std.testing.expectEqual(@as(f32, 2), light.falloff);
    try std.testing.expectEqual(@as(f32, 1), light.height);
    try std.testing.expectEqual(@as(usize, 6), light2d_mod.fields.len);
    const kind = light2d_mod.meta.field("kind") orelse return error.NoKindField;
    try std.testing.expectEqual(@as(usize, 2), kind.enum_names.len);
}

test "SpriteLighting defaults: lit, no normal map, full strength; the path round-trips" {
    var lighting = sprite_lighting_mod.SpriteLighting{};
    try std.testing.expect(lighting.lit);
    try std.testing.expectEqual(@as(f32, 1), lighting.normal_strength);
    try std.testing.expectEqualStrings("", lighting.getNormalMap());
    lighting.setNormalMap("assets/hero_n.png");
    try std.testing.expectEqualStrings("assets/hero_n.png", lighting.getNormalMap());
    try std.testing.expectEqual(@as(usize, 3), sprite_lighting_mod.fields.len);
}
