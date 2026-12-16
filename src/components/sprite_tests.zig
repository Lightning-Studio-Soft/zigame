//! Tests for the Sprite component (struct + descriptors only — the render
//! path lives in `gpu/sprite_pipeline.zig` / `gpu/world_renderer.zig`, tested
//! there).
const std = @import("std");
const components = @import("mod.zig");

test "Sprite defaults" {
    const sprite = components.Sprite{};
    try std.testing.expectEqualStrings("", sprite.getTexture());
    try std.testing.expectEqual(@as(f32, 1.0), sprite.size[0]);
    try std.testing.expectEqual(@as(f32, 1.0), sprite.size[1]);
    try std.testing.expectEqual(@as(f32, 0.5), sprite.pivot[0]);
    try std.testing.expectEqual(@as(f32, 0.5), sprite.pivot[1]);
    try std.testing.expectEqual(@as(f32, 1), sprite.color[3]);
    try std.testing.expect(!sprite.flip_x);
    try std.testing.expect(!sprite.flip_y);
    try std.testing.expectEqual(@as(u32, 0), sprite.frame);
    try std.testing.expectEqual(@as(f32, 1.0), sprite.frames[0]);
    try std.testing.expectEqual(@as(f32, 1.0), sprite.frames[1]);
    try std.testing.expectEqual(@as(i32, 0), sprite.layer);
    try std.testing.expect(!sprite.billboard);
    // `auto` defers to the texture's import sidecar, which with no
    // sidecar is `linear` — so the default picture is unchanged.
    try std.testing.expectEqual(components.SpriteFilter.auto, sprite.filter);
}

test "Sprite get/set texture" {
    var sprite = components.Sprite{};
    sprite.setTexture("assets/hero.png");
    try std.testing.expectEqualStrings("assets/hero.png", sprite.getTexture());
}

test "Sprite set texture truncates at 127 bytes" {
    var sprite = components.Sprite{};
    const long_name: [200]u8 = @splat('x');
    sprite.setTexture(&long_name);
    try std.testing.expectEqual(@as(u8, 127), sprite.texture_len);
    const expected: [127]u8 = @splat('x');
    try std.testing.expectEqualStrings(&expected, sprite.getTexture());
}

test "sprite_meta describes every field" {
    try std.testing.expectEqualStrings("Sprite", components.sprite_meta.name);
    try std.testing.expectEqualStrings("Rendering", components.sprite_meta.category);
    try std.testing.expectEqual(@as(usize, 11), components.sprite_meta.fields.len);
}
