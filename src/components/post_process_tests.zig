//! `PostProcess` — defaults are a no-op stack, the descriptors cover every
//! field, and a component added by meta round-trips through a descriptor
//! write.
const std = @import("std");
const components = @import("mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const World = @import("../ecs/world.zig").World;

const PostProcess = components.PostProcess;

test "PostProcess defaults are a no-op stack" {
    const post = PostProcess{};
    try std.testing.expect(post.enabled);
    try std.testing.expectEqual(@as(f32, 0), post.exposure);
    try std.testing.expectEqual(components.Tonemap.aces, post.tonemap);
    try std.testing.expectEqual(@as(f32, 0), post.bloom);
    try std.testing.expectEqual(@as(f32, 1), post.bloom_threshold);
    try std.testing.expectEqual(@as(f32, 0), post.vignette);
    try std.testing.expectEqual(@as(f32, 1), post.saturation);
    try std.testing.expectEqual(@as(f32, 1), post.contrast);
    try std.testing.expectEqual(@as(f32, 1), post.color_tint[0]);
    try std.testing.expectEqual(@as(f32, 1), post.color_tint[3]);
    try std.testing.expectEqual(@as(f32, 0), post.chromatic_aberration);
    try std.testing.expectEqual(@as(f32, 0), post.film_grain);
    try std.testing.expectEqual(@as(f32, 0), post.grain_seed);
    try std.testing.expect(!post.fxaa);
    // The screen-space effects are off (docs/RENDERING.md -> "Screen-space effects").
    try std.testing.expectEqual(@as(f32, 0), post.ssao);
    try std.testing.expectEqual(@as(f32, 0), post.ssr);
    try std.testing.expectEqual(@as(f32, 0), post.depth_of_field);
    try std.testing.expectEqual(@as(f32, 0), post.motion_blur);
    try std.testing.expect(!post.taa);
}

test "the descriptors cover every exposed field and carry their ranges" {
    const meta = components.post_process_meta;
    try std.testing.expectEqualStrings("PostProcess", meta.name);
    try std.testing.expectEqualStrings("Rendering", meta.category);
    try std.testing.expectEqual(@as(usize, 42), meta.fields.len);
    try std.testing.expectEqual(@sizeOf(PostProcess), meta.size);

    for (meta.fields) |descriptor| {
        try std.testing.expect(descriptor.display_name.len > 0);
        try std.testing.expect(descriptor.tooltip.len > 0);
    }

    const exposure = meta.field("exposure").?;
    try std.testing.expectEqual(@as(f64, -10), exposure.min);
    try std.testing.expectEqual(@as(f64, 10), exposure.max);
    const bloom = meta.field("bloom").?;
    try std.testing.expectEqual(@as(f64, 0), bloom.min);
    try std.testing.expectEqual(@as(f64, 1), bloom.max);
    const tonemap = meta.field("tonemap").?;
    try std.testing.expectEqual(component_meta.FieldType.enum_field, tonemap.field_type);
    try std.testing.expectEqual(@as(usize, 3), tonemap.enum_names.len);
    try std.testing.expectEqualStrings("aces", tonemap.enum_names[0]);
    try std.testing.expectEqualStrings("reinhard", tonemap.enum_names[1]);
    try std.testing.expectEqualStrings("none", tonemap.enum_names[2]);
    try std.testing.expectEqual(component_meta.FieldType.color, meta.field("color_tint").?.field_type);
    try std.testing.expectEqual(component_meta.FieldType.bool, meta.field("enabled").?.field_type);
    try std.testing.expectEqual(component_meta.FieldType.bool, meta.field("fxaa").?.field_type);
}

test "a PostProcess added by meta gets the struct defaults and writes through a descriptor" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Camera");
    const meta = &components.post_process_meta;
    const bytes = try world.ensureComponentByMeta(entity, meta);

    const stored: *const PostProcess = @ptrCast(@alignCast(bytes));
    try std.testing.expectEqual(@as(f32, 1), stored.saturation);

    field_access.writeFloat(bytes, meta.field("vignette").?, 0.4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), world.getComponent(entity, PostProcess).?.vignette, 0.0001);

    try field_access.writeEnumName(bytes, meta.field("tonemap").?, "none");
    try std.testing.expectEqual(components.Tonemap.none, world.getComponent(entity, PostProcess).?.tonemap);
}
