//! `Material` — defaults, the derived values the renderer reads, the texture
//! slots and the descriptor coverage that keeps the inspector, the schema and
//! Lua in step with the struct.
const std = @import("std");
const components = @import("mod.zig");
const material_mod = @import("material.zig");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const World = @import("../ecs/world.zig").World;

const Material = components.MaterialComponent;

test "Material defaults are the neutral material" {
    const material = Material{};
    try std.testing.expectEqual(@as(f32, 1), material.base_color[0]);
    try std.testing.expectEqual(@as(f32, 1), material.base_color[3]);
    try std.testing.expectEqual(@as(f32, 0), material.metallic);
    try std.testing.expectEqual(@as(f32, 0.5), material.roughness);
    try std.testing.expectEqual(@as(f32, 0), material.emissive[0]);
    try std.testing.expectEqual(@as(f32, 1), material.emissive_strength);
    try std.testing.expectEqual(@as(f32, 1), material.normal_scale);
    try std.testing.expectEqual(@as(f32, 1), material.alpha);
    try std.testing.expect(!material.double_sided);
    try std.testing.expect(!material.unlit);
    try std.testing.expect(!material.isTranslucent());
    try std.testing.expectEqualStrings("", material.getBaseColorTexture());
    try std.testing.expectEqualStrings("", material.getNormalTexture());
}

test "emissiveRadiance multiplies colour by strength and never goes negative" {
    var material = Material{ .emissive = .{ 0.5, 0.25, 0.0, 1 }, .emissive_strength = 4 };
    const radiance = material.emissiveRadiance();
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), radiance[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), radiance[1], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), radiance[2], 0.0001);

    material.emissive_strength = -3;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), material.emissiveRadiance()[0], 0.0001);
}

test "alpha below 1 marks the material translucent" {
    try std.testing.expect((Material{ .alpha = 0.999 }).isTranslucent());
    try std.testing.expect((Material{ .alpha = 0.0 }).isTranslucent());
    try std.testing.expect(!(Material{ .alpha = 1.0 }).isTranslucent());
}

test "every texture slot stores, reads back and truncates independently" {
    var material = Material{};
    material.setBaseColorTexture("assets/crate.png");
    material.setMetallicRoughnessTexture("assets/crate_mr.png");
    material.setNormalTexture("assets/crate_n.png");
    material.setEmissiveTexture("assets/crate_e.png");
    try std.testing.expectEqualStrings("assets/crate.png", material.getBaseColorTexture());
    try std.testing.expectEqualStrings("assets/crate_mr.png", material.getMetallicRoughnessTexture());
    try std.testing.expectEqualStrings("assets/crate_n.png", material.getNormalTexture());
    try std.testing.expectEqualStrings("assets/crate_e.png", material.getEmissiveTexture());

    // Longer than the buffer: truncated to capacity - 1, still NUL-terminated.
    const long: [400]u8 = @splat('x');
    material.setNormalTexture(&long);
    try std.testing.expectEqual(material_mod.max_texture_path_len, material.getNormalTexture().len);
    try std.testing.expectEqual(@as(u8, 0), material.normal_texture[material_mod.max_texture_path_len]);
    // The other slots are untouched by a write to one of them.
    try std.testing.expectEqualStrings("assets/crate.png", material.getBaseColorTexture());

    material.setNormalTexture("");
    try std.testing.expectEqualStrings("", material.getNormalTexture());
}

test "the descriptors cover every exposed field and carry their ranges" {
    const meta = components.material_meta;
    try std.testing.expectEqualStrings("Material", meta.name);
    try std.testing.expectEqualStrings("Rendering", meta.category);
    try std.testing.expectEqual(@as(usize, 60), meta.fields.len);
    try std.testing.expectEqual(@sizeOf(Material), meta.size);

    for (meta.fields) |descriptor| {
        try std.testing.expect(descriptor.display_name.len > 0);
        try std.testing.expect(descriptor.tooltip.len > 0);
        if (descriptor.field_type == .string) {
            try std.testing.expectEqual(material_mod.texture_path_capacity, descriptor.capacity);
            try std.testing.expect(descriptor.len_offset != null);
        }
    }

    const roughness = meta.field("roughness").?;
    try std.testing.expectEqual(@as(f64, 0), roughness.min);
    try std.testing.expectEqual(@as(f64, 1), roughness.max);
    const strength = meta.field("emissive_strength").?;
    try std.testing.expectEqual(@as(f64, 100), strength.max);
    const scale = meta.field("normal_scale").?;
    try std.testing.expectEqual(@as(f64, 2), scale.max);
    try std.testing.expectEqual(component_meta.FieldType.color, meta.field("emissive").?.field_type);
    try std.testing.expectEqual(component_meta.FieldType.bool, meta.field("unlit").?.field_type);
    try std.testing.expectEqual(component_meta.FieldType.enum_field, meta.field("alpha_mode").?.field_type);
    try std.testing.expectEqual(component_meta.FieldType.vec2, meta.field("uv_scale").?.field_type);
    try std.testing.expectEqual(@as(f64, 1), meta.field("alpha_cutoff").?.max);
    // Draw-only: an art style's surface never moves the state digest.
    try std.testing.expect(meta.field("keep_base").?.presentation);
    // So are the surface layers, each named as the model's own
    // (`assets/surface_layers.zig`), the occlusion map's, the depth, the detail
    // and the tiling: an older scene's digest stands, and its file is saved as
    // it was.
    const Layers = @import("../assets/surface_layers.zig").Layers;
    inline for (comptime std.meta.fieldNames(Layers)) |name| {
        // A map's own settings, which only a file has.
        if (comptime std.mem.eql(u8, name, "clearcoat_normal_scale") or std.mem.eql(u8, name, "iridescence_thickness_min")) continue;
        try std.testing.expect(@hasField(Material, name));
        try std.testing.expect(meta.field(name).?.presentation and meta.field(name).?.omit_default);
    }
    for ([_][]const u8{ "occlusion_texture", "occlusion_strength", "depth", "height_texture", "depth_shadow", "depth_cut", "detail_normal_texture", "detail_scale", "detail_strength", "far_scale", "tiling", "mapping" }) |name| {
        try std.testing.expect(meta.field(name).?.presentation and meta.field(name).?.omit_default);
    }
    try std.testing.expect(Layers.from(&Material{}).worn().eql(.empty));
}

test "alpha_mode decides the pass, and the cutoff the renderer uploads" {
    // blend (the default) is the behaviour every scene written before alpha
    // modes existed means: alpha below 1 goes to the translucent pass.
    const blended = Material{ .alpha = 0.4 };
    try std.testing.expect(blended.isTranslucent());
    try std.testing.expectEqual(@as(f32, 0), blended.effectiveCutoff());
    try std.testing.expectEqual(@as(f32, 0.4), blended.effectiveAlpha());

    // A cutout is binary: it stays in the opaque (and shadow-casting) pass
    // however low its alpha is.
    const leaf = Material{ .alpha = 0.4, .alpha_mode = .cutout, .alpha_cutoff = 0.3 };
    try std.testing.expect(!leaf.isTranslucent());
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), leaf.effectiveCutoff(), 0.0001);

    // A cutout that asks for 0 still gets a test: 0 is the shader's "no alpha
    // test at all" signal, so it must never be uploaded for a cutout.
    const degenerate = Material{ .alpha_mode = .cutout, .alpha_cutoff = 0 };
    try std.testing.expect(degenerate.effectiveCutoff() > 0);

    const solid = Material{ .alpha = 0.4, .alpha_mode = .@"opaque" };
    try std.testing.expect(!solid.isTranslucent());
    try std.testing.expectEqual(@as(f32, 1), solid.effectiveAlpha());
    try std.testing.expectEqual(@as(f32, 0), solid.effectiveCutoff());
}

test "the UV transform defaults to the identity" {
    const material = Material{};
    try std.testing.expectEqual(@as(f32, 1), material.uv_scale[0]);
    try std.testing.expectEqual(@as(f32, 1), material.uv_scale[1]);
    try std.testing.expectEqual(@as(f32, 0), material.uv_offset[0]);
    try std.testing.expectEqual(@as(f32, 0), material.uv_offset[1]);
}

test "a Material added by meta gets the struct defaults and writes through a descriptor" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Prop");
    const meta = &components.material_meta;
    const bytes = try world.ensureComponentByMeta(entity, meta);

    const stored: *const Material = @ptrCast(@alignCast(bytes));
    try std.testing.expectEqual(@as(f32, 0.5), stored.roughness);

    field_access.writeFloat(bytes, meta.field("roughness").?, 0.2);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), world.getComponent(entity, Material).?.roughness, 0.0001);
}
