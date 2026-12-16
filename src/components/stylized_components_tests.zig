//! The stylized components as data (docs/RENDERING.md → "Toon shading",
//! "Outlines", "Anime face shading"): registered after every older
//! component, round-tripping through scene JSON with their toon fields, and
//! a default `Material` still spelling the PBR model — what keeps every older
//! scene file meaning what it meant.
const std = @import("std");
const components = @import("mod.zig");
const serialization = @import("../scene/serialization.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const sparse_set = @import("../ecs/sparse_set.zig");

const testing = std.testing;
const allocator = testing.allocator;

test "Outline, FaceShading and HitFlash are registered, after every older component" {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    try testing.expect(registry.getMetaByName("Outline") != null);
    try testing.expect(registry.getMetaByName("FaceShading") != null);
    try testing.expect(registry.getMetaByName("HitFlash") != null);
    // After every older component (a scene file's order is registration
    // order); other streams append after them, so this is order, not position.
    const outline = indexOf("Outline").?;
    try testing.expect(indexOf("Occluder").? < outline);
    try testing.expectEqual(outline + 1, indexOf("FaceShading").?);
    try testing.expectEqual(outline + 2, indexOf("HitFlash").?);
}

fn indexOf(name: []const u8) ?usize {
    for (components.builtin_metas, 0..) |meta, index| {
        if (std.mem.eql(u8, meta.name, name)) return index;
    }
    return null;
}

test "a default Material is the PBR model, one band, no shader, no ramp" {
    const material = components.MaterialComponent{};
    try testing.expectEqual(components.MaterialModel.pbr, material.model);
    try testing.expect(!material.isToon());
    try testing.expectEqual(@as(u8, 1), material.bandCount());
    try testing.expectEqual(@as(usize, 0), material.getShader().len);
    try testing.expectEqual(@as(usize, 0), material.getRampTexture().len);
    // A custom shader takes the surface away from the toon model.
    var custom = components.MaterialComponent{ .model = .toon };
    try testing.expect(custom.isToon());
    custom.setShader("assets/shaders/stripes.wgsl");
    try testing.expect(!custom.isToon());
    // The band count is clamped to 1..4 whatever the file says.
    const many = components.MaterialComponent{ .toon_bands = 9 };
    try testing.expectEqual(@as(u8, 4), many.bandCount());
    const none = components.MaterialComponent{ .toon_bands = 0 };
    try testing.expectEqual(@as(u8, 1), none.bandCount());
}

test "a toon Material round-trips through scene JSON with every toon field" {
    var world = World.init(allocator);
    defer world.deinit();
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const entity = try world.createNamedEntity("Hero");
    var material = components.MaterialComponent{
        .model = .toon,
        .toon_bands = 3,
        .toon_thresholds = .{ 0.4, 0.6, 0.8, 0.9 },
        .toon_softness = .{ 0.01, 0.02, 0.03, 0.04 },
        .shadow_tint = .{ 0.3, 0.3, 0.5, 1 },
        .rim_width = 0.25,
        .rim_color = .{ 1, 0.5, 0.25, 1 },
        .specular_size = 0.2,
        .specular_sharpness = 0.5,
    };
    material.setRampTexture("assets/ramp.png");
    try world.setComponent(entity, components.MaterialComponent, material);
    try world.setComponent(entity, components.Outline, .{ .width = 3.5, .color = .{ 0.1, 0, 0, 1 }, .vertex_alpha_width = true });
    var face = components.FaceShading{ .head = entity, .softness = 0.05 };
    face.setTexture("assets/face.png");
    try world.setComponent(entity, components.FaceShading, face);
    try world.setComponent(entity, components.HitFlash, .{ .strength = 0.5, .decay = 3 });

    const json = try serialization.worldToJson(allocator, &world, &registry);
    defer allocator.free(json);
    try testing.expect(std.mem.indexOf(u8, json, "\"model\": \"toon\"") != null or std.mem.indexOf(u8, json, "\"model\":\"toon\"") != null);

    var loaded = World.init(allocator);
    defer loaded.deinit();
    try serialization.worldFromJson(allocator, &loaded, &registry, json);
    const back = loaded.getComponent(entity, components.MaterialComponent).?;
    try testing.expectEqual(components.MaterialModel.toon, back.model);
    try testing.expectEqual(@as(u8, 3), back.toon_bands);
    try testing.expectApproxEqAbs(@as(f32, 0.6), back.toon_thresholds[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.04), back.toon_softness[3], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), back.shadow_tint[2], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.25), back.rim_width, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.2), back.specular_size, 1e-6);
    try testing.expectEqualStrings("assets/ramp.png", back.getRampTexture());
    const outline = loaded.getComponent(entity, components.Outline).?;
    try testing.expectApproxEqAbs(@as(f32, 3.5), outline.width, 1e-6);
    try testing.expect(outline.vertex_alpha_width);
    const shading = loaded.getComponent(entity, components.FaceShading).?;
    try testing.expectEqualStrings("assets/face.png", shading.getTexture());
    try testing.expectEqual(entity, shading.head);
    try testing.expect(shading.active());
    const flash = loaded.getComponent(entity, components.HitFlash).?;
    try testing.expectApproxEqAbs(@as(f32, 0.5), flash.strength, 1e-6);
}

test "an Outline's effective width is clamped, and zero when off or NaN" {
    const plain = components.Outline{ .width = 3 };
    try testing.expectEqual(@as(f32, 3), plain.effectiveWidth());
    const off = components.Outline{ .width = 3, .enabled = false };
    try testing.expectEqual(@as(f32, 0), off.effectiveWidth());
    const huge = components.Outline{ .width = 1000 };
    try testing.expectEqual(components.outline_mod.max_width, huge.effectiveWidth());
    const nan = components.Outline{ .width = std.math.nan(f32) };
    try testing.expectEqual(@as(f32, 0), nan.effectiveWidth());
    const negative = components.Outline{ .width = -2 };
    try testing.expectEqual(@as(f32, 0), negative.effectiveWidth());
}

test "a FaceShading without a map is inactive, and its head defaults to none" {
    const bare = components.FaceShading{};
    try testing.expect(!bare.active());
    try testing.expectEqual(sparse_set.null_entity, bare.head);
    var mapped = components.FaceShading{};
    mapped.setTexture("assets/face_shadow.png");
    try testing.expect(mapped.active());
    mapped.enabled = false;
    try testing.expect(!mapped.active());
}

test "a PostProcess's stylized fields default to no-ops" {
    const post = components.PostProcess{};
    try testing.expectEqual(@as(f32, 0), post.edges);
    try testing.expectEqual(@as(f32, 0), post.pixelate);
    try testing.expectEqual(@as(f32, 0), post.posterize);
    try testing.expectEqual(@as(f32, 0), post.dither);
    try testing.expectEqual(@as(f32, 0), post.halftone);
    try testing.expectEqual(@as(f32, 0), post.painterly);
    try testing.expectEqual(@as(f32, 0), post.crt);
    try testing.expectEqual(@as(f32, 0), post.god_rays);
    try testing.expectEqual(@as(f32, 0), post.speed_lines);
    try testing.expectEqual(@as(i32, 0), post.impact_frames);
    try testing.expectEqual(@as(usize, 0), post.getLut().len);
    var graded = components.PostProcess{};
    graded.setLut("assets/looks/warm.cube");
    try testing.expectEqualStrings("assets/looks/warm.cube", graded.getLut());
}
