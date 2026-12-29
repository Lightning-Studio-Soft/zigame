//! The `Environment` component: its defaults, its descriptors, the one-per-scene
//! lookup, and that a scene file carrying one round-trips (docs/RENDERING.md →
//! "Environment").
const std = @import("std");
const environment = @import("environment.zig");
const components = @import("mod.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const serialization = @import("../scene/serialization.zig");
const math = @import("../math/vec.zig");

const Environment = environment.Environment;
const allocator = std.testing.allocator;

test "defaults are a daytime gradient sky with no fog and today's shadow" {
    const value = Environment{};
    try std.testing.expectEqual(environment.Sky.gradient, value.sky);
    try std.testing.expectEqual(environment.Fog.none, value.fog);
    try std.testing.expectEqual(environment.ShadowQuality.high, value.shadow_quality);
    // The zenith is bluer than the horizon, the horizon brighter than the ground.
    try std.testing.expect(value.zenith_color[2] > value.zenith_color[0]);
    try std.testing.expect(value.horizon_color[1] > value.ground_color[1]);
    try std.testing.expectEqual(@as(f32, 1), value.sky_intensity);
    try std.testing.expectEqualStrings("", value.getHdri());
}

test "shadow quality: high is the shadow every scene without an Environment already has" {
    try std.testing.expectEqual(@as(u32, 1024), environment.ShadowQuality.low.mapSize());
    try std.testing.expectEqual(@as(u32, 2048), environment.ShadowQuality.medium.mapSize());
    try std.testing.expectEqual(@as(u32, 4096), environment.ShadowQuality.high.mapSize());
    try std.testing.expectEqual(@as(u32, 1), environment.ShadowQuality.low.taps());
    try std.testing.expectEqual(@as(u32, 9), environment.ShadowQuality.high.taps());
}

test "the HDRI path is a fixed buffer that cuts rather than overflows" {
    var value = Environment{};
    value.setHdri("assets/skies/dusk.hdr");
    try std.testing.expectEqualStrings("assets/skies/dusk.hdr", value.getHdri());
    const long: [300]u8 = @splat('a');
    value.setHdri(&long);
    try std.testing.expectEqual(environment.max_hdri_path_len, value.getHdri().len);
    value.setHdri("");
    try std.testing.expectEqualStrings("", value.getHdri());
}

test "every field is described, with a tooltip, in declaration order" {
    try std.testing.expectEqual(@as(usize, 46), environment.meta.fields.len);
    for (environment.meta.fields) |field| try std.testing.expect(field.tooltip.len > 0);
    try std.testing.expectEqualStrings("Environment", environment.meta.name);
    try std.testing.expectEqualStrings("Rendering", environment.meta.category);
}

test "one per scene: the lowest id is the one everything reads" {
    var world = World.init(allocator);
    defer world.deinit();
    try std.testing.expect(environment.active(&world) == null);
    try std.testing.expectEqual(@as(usize, 0), environment.count(&world));

    const first = try world.createNamedEntity("Environment");
    const second = try world.createNamedEntity("Another");
    try world.setComponent(second, Environment, .{ .sky = .color });
    try std.testing.expectEqual(second, environment.owner(&world).?);
    try world.setComponent(first, Environment, .{ .sky = .hdri });
    try std.testing.expectEqual(first, environment.owner(&world).?);
    try std.testing.expectEqual(environment.Sky.hdri, environment.active(&world).?.sky);
    try std.testing.expectEqual(@as(usize, 2), environment.count(&world));
}

test "a scene file carrying an Environment round-trips byte for byte" {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createNamedEntity("Environment");
    var value = Environment{
        .sky = .hdri,
        .zenith_color = math.vec4(0.2, 0.3, 0.9, 1),
        .hdri_rotation = 90,
        .sky_intensity = 1.5,
        .fog = .exponential,
        .fog_density = 0.05,
        .fog_height_falloff = 0.25,
        .shadow_quality = .medium,
    };
    value.setHdri("assets/skies/dusk.hdr");
    try world.setComponent(entity, Environment, value);

    const first = try serialization.worldToJson(allocator, &world, &registry);
    defer allocator.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"shadow_quality\": \"medium\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"hdri\": \"assets/skies/dusk.hdr\"") != null);

    var loaded = World.init(allocator);
    defer loaded.deinit();
    try serialization.worldFromJson(allocator, &loaded, &registry, first);
    const back = environment.active(&loaded).?;
    try std.testing.expectEqual(environment.Fog.exponential, back.fog);
    try std.testing.expectEqualStrings("assets/skies/dusk.hdr", back.getHdri());
    const second = try serialization.worldToJson(allocator, &loaded, &registry);
    defer allocator.free(second);
    try std.testing.expectEqualStrings(first, second);
}

test "bounced light is in a scene's file only where it is on, and no digest sees it" {
    const digest = @import("../harness/digest.zig");
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = World.init(allocator);
    defer world.deinit();
    try world.setComponent(try world.createNamedEntity("Environment"), Environment, .{});
    const before = digest.worldDigest(&world, &registry);
    const plain = try serialization.worldToJson(allocator, &world, &registry);
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "bounced_light") == null);

    world.getComponentMut(environment.owner(&world).?, Environment).?.bounced_light = .high;
    try std.testing.expectEqual(before, digest.worldDigest(&world, &registry));
    const lit = try serialization.worldToJson(allocator, &world, &registry);
    defer allocator.free(lit);
    try std.testing.expect(std.mem.indexOf(u8, lit, "\"bounced_light\": \"high\"") != null);
    var loaded = World.init(allocator);
    defer loaded.deinit();
    try serialization.worldFromJson(allocator, &loaded, &registry, lit);
    try std.testing.expectEqual(environment.BouncedLight.high, environment.active(&loaded).?.bounced_light);
}

test "out-of-range values are refused on load, naming the field" {
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var world = World.init(allocator);
    defer world.deinit();
    const bad =
        \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "Environment", "components": {"Environment": {"fog_density": -1}}}]}
    ;
    var diag = serialization.Diag{};
    try std.testing.expectError(error.InvalidValue, serialization.worldFromJsonDiag(allocator, &world, &registry, bad, &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "fog_density") != null);
}

test "the state digest covers the Environment: equal twice, different when the fog changes" {
    const digest = @import("../harness/digest.zig");
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    var first = World.init(allocator);
    defer first.deinit();
    var second = World.init(allocator);
    defer second.deinit();
    for ([_]*World{ &first, &second }) |world| {
        const entity = try world.createNamedEntity("Environment");
        try world.setComponent(entity, Environment, .{ .fog = .linear, .fog_end = 60 });
    }
    // Two identical scenes agree in one number, run after run.
    try std.testing.expectEqual(digest.worldDigest(&first, &registry), digest.worldDigest(&second, &registry));
    // A replay that diverged in the sky would say so.
    const holder = environment.owner(&second).?;
    second.getComponentMut(holder, Environment).?.fog_end = 61;
    try std.testing.expect(digest.worldDigest(&first, &registry) != digest.worldDigest(&second, &registry));
}
