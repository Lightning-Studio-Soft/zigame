//! `world_renderer.activePostParams` is the one place a `PostProcess` read
//! out of scene JSON becomes numbers a shader multiplies, so it is the one
//! place hostile numbers have to stop. The schema type-checks a float; it
//! never range-checks one, and nothing stops a Lua script, an inspector drag
//! or a hand-edited scene from writing a NaN, an infinity or `1e30`.
//!
//! No GPU: this is a pure function over a `World`.
const std = @import("std");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");

const allocator = std.testing.allocator;
const PostProcess = components.PostProcess;

test "project rendering settings fall back only when the active camera has no override" {
    var world = World.init(allocator);
    defer world.deinit();
    const settings: @import("../project/rendering_settings.zig").Settings = .{ .post_process = .{ .exposure = 2, .bloom = 0.5, .fxaa = true } };
    try std.testing.expectEqual(@as(f32, 2), world_renderer.activePostParamsWithSettings(&world, 0, settings).?.exposure);
    const first = try world.createNamedEntity("First");
    try world.setComponent(first, components.CameraComponent, .{ .active = true });
    try world.setComponent(first, PostProcess, .{ .exposure = -1 });
    const override = world_renderer.activePostParamsWithSettings(&world, 0, settings).?;
    try std.testing.expectEqual(@as(f32, -1), override.exposure);
    try std.testing.expectEqual(@as(f32, 0), override.bloom);
    try std.testing.expect(!override.fxaa);
    world.getComponentMut(first, PostProcess).?.enabled = false;
    try std.testing.expect(world_renderer.activePostParamsWithSettings(&world, 0, settings) == null);
    const second = try world.createNamedEntity("Higher priority");
    try world.setComponent(second, components.CameraComponent, .{ .active = true, .priority = 10 });
    // A lower-priority camera's disabled override does not disable the active
    // camera's fallback. Disabling that active camera restores the first one.
    try std.testing.expectEqual(@as(f32, 2), world_renderer.activePostParamsWithSettings(&world, 0, settings).?.exposure);
    world.getComponentMut(second, components.CameraComponent).?.active = false;
    try std.testing.expect(world_renderer.activePostParamsWithSettings(&world, 0, settings) == null);
}

test "the project fallback draws an art style's stylized stages in a level whose camera has none" {
    // docs/RENDERING.md -> "Art styles": set_art_style writes the style's
    // post stages into the fallback too, so a level made later, whose camera
    // carries no PostProcess, still draws in the style.
    var world = World.init(allocator);
    defer world.deinit();
    const camera = try world.createNamedEntity("Camera");
    try world.setComponent(camera, components.CameraComponent, .{ .active = true });
    const settings: @import("../project/rendering_settings.zig").Settings = .{ .post_process = .{
        .edges = 1,
        .edge_color = .{ 0.2, 0.1, 0 },
        .edge_thickness = 2,
        .pixelate = 6,
        .posterize = 10,
        .dither = 0.35,
        .halftone = 0.55,
        .halftone_size = 7,
        .painterly = 4,
        .crt = 0.5,
        .crt_curvature = 0.3,
        .god_rays = 0.2,
        .god_rays_density = 0.8,
    } };
    const params = world_renderer.activePostParamsWithSettings(&world, 0, settings).?;
    try std.testing.expectEqual(@as(f32, 1), params.edges);
    try std.testing.expectEqual(@as(f32, 0.2), params.edge_color[0]);
    try std.testing.expectEqual(@as(f32, 0.1), params.edge_color[1]);
    try std.testing.expectEqual(@as(f32, 2), params.edge_thickness);
    try std.testing.expectEqual(@as(f32, 6), params.pixelate);
    try std.testing.expectEqual(@as(f32, 10), params.posterize);
    try std.testing.expectEqual(@as(f32, 0.35), params.dither);
    try std.testing.expectEqual(@as(f32, 0.55), params.halftone);
    try std.testing.expectEqual(@as(f32, 7), params.halftone_size);
    try std.testing.expectEqual(@as(f32, 4), params.painterly);
    try std.testing.expectEqual(@as(f32, 0.5), params.crt);
    try std.testing.expectEqual(@as(f32, 0.3), params.crt_curvature);
    try std.testing.expectEqual(@as(f32, 0.2), params.god_rays);
    try std.testing.expectEqual(@as(f32, 0.8), params.god_rays_density);
    // The defaults stay no-ops: a fallback written before the stages existed
    // draws exactly as it did.
    // A default fallback is exactly a default component: the stages it never
    // named are no-ops.
    const plain = world_renderer.activePostParamsWithSettings(&world, 0, .{ .post_process = .{} }).?;
    try std.testing.expectEqual(try paramsOf(.{}), plain);
}

/// A world whose active camera carries `post`.
fn cameraWorld(post: PostProcess) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const camera = try world.createNamedEntity("Camera");
    try world.setComponent(camera, components.CameraComponent, .{ .active = true });
    try world.setComponent(camera, PostProcess, post);
    return world;
}

fn paramsOf(post: PostProcess) !world_renderer.PostParams {
    var world = try cameraWorld(post);
    defer world.deinit();
    return world_renderer.activePostParams(&world, 0.0).?;
}

test "a default PostProcess passes through untouched" {
    const params = try paramsOf(.{});
    try std.testing.expectEqual(@as(f32, 0.0), params.exposure);
    try std.testing.expectEqual(@as(f32, 0.0), params.bloom);
    try std.testing.expectEqual(@as(f32, 1.0), params.bloom_threshold);
    try std.testing.expectEqual(@as(f32, 1.0), params.saturation);
    try std.testing.expectEqual(@as(f32, 1.0), params.contrast);
    try std.testing.expectEqual([3]f32{ 1, 1, 1 }, params.color_tint);
    try std.testing.expectEqual(@as(f32, 0.0), params.grain_time);
}

test "a NaN in any field becomes that field's own no-op, not merely a clamp" {
    const nan = std.math.nan(f32);
    const params = try paramsOf(.{
        .exposure = nan,
        .bloom = nan,
        .bloom_threshold = nan,
        .vignette = nan,
        .saturation = nan,
        .contrast = nan,
        .color_tint = .{ nan, nan, nan, 1 },
        .chromatic_aberration = nan,
        .film_grain = nan,
        .grain_seed = nan,
    });
    // Nothing may reach the shader as NaN: one NaN channel spreads through
    // the whole composite and the frame comes back black or garbage.
    for ([_]f32{
        params.exposure,             params.bloom,         params.bloom_threshold,
        params.vignette,             params.saturation,    params.contrast,
        params.color_tint[0],        params.color_tint[1], params.color_tint[2],
        params.chromatic_aberration, params.film_grain,    params.grain_time,
    }) |value| try std.testing.expect(!std.math.isNan(value));

    // And the substitute is the field's NEUTRAL value, which for the
    // multiplicative fields is 1, not the 0 a bare clamp would land on.
    try std.testing.expectEqual(@as(f32, 1.0), params.saturation);
    try std.testing.expectEqual(@as(f32, 1.0), params.contrast);
    try std.testing.expectEqual([3]f32{ 1, 1, 1 }, params.color_tint);
    try std.testing.expectEqual(@as(f32, 1.0), params.bloom_threshold);
    try std.testing.expectEqual(@as(f32, 0.0), params.exposure);
    try std.testing.expectEqual(@as(f32, 0.0), params.bloom);
}

test "an infinity is caught too, in both directions" {
    const inf = std.math.inf(f32);
    const positive = try paramsOf(.{ .exposure = inf, .bloom_threshold = inf, .grain_seed = inf });
    try std.testing.expectEqual(@as(f32, 0.0), positive.exposure);
    try std.testing.expectEqual(@as(f32, 1.0), positive.bloom_threshold);
    try std.testing.expectEqual(@as(f32, 0.0), positive.grain_time);

    const negative = try paramsOf(.{ .exposure = -inf, .saturation = -inf });
    try std.testing.expectEqual(@as(f32, 0.0), negative.exposure);
    try std.testing.expectEqual(@as(f32, 1.0), negative.saturation);
}

test "a huge but finite value is clamped to something exp2 and the grade survive" {
    const params = try paramsOf(.{
        .exposure = 1.0e30,
        .saturation = 1.0e30,
        .contrast = -5.0,
        .color_tint = .{ 1.0e30, -1.0, 3.0, 1 },
        .bloom = 12.0,
        .vignette = -2.0,
        .chromatic_aberration = 40.0,
        .film_grain = 40.0,
        .grain_seed = 1.0e30,
    });
    // `exp2(exposure)` must stay finite — the whole point of the bound.
    try std.testing.expect(std.math.isFinite(std.math.exp2(params.exposure)));
    try std.testing.expect(params.exposure <= 32.0);
    try std.testing.expect(std.math.isFinite(params.saturation));
    try std.testing.expectEqual(@as(f32, 0.0), params.contrast);
    try std.testing.expect(std.math.isFinite(params.color_tint[0]));
    try std.testing.expectEqual(@as(f32, 0.0), params.color_tint[1]);
    try std.testing.expectEqual(@as(f32, 3.0), params.color_tint[2]);
    try std.testing.expectEqual(@as(f32, 1.0), params.bloom);
    try std.testing.expectEqual(@as(f32, 0.0), params.vignette);
    try std.testing.expectEqual(@as(f32, 1.0), params.chromatic_aberration);
    try std.testing.expectEqual(@as(f32, 1.0), params.film_grain);
    try std.testing.expect(std.math.isFinite(params.grain_time));
}

test "a sane authored value is not clamped away" {
    const params = try paramsOf(.{
        .exposure = -1.5,
        .bloom = 0.4,
        .bloom_threshold = 2.5,
        .saturation = 1.8,
        .contrast = 1.2,
        .color_tint = .{ 1.0, 0.9, 0.8, 1 },
        .grain_seed = 12.5,
    });
    try std.testing.expectEqual(@as(f32, -1.5), params.exposure);
    try std.testing.expectEqual(@as(f32, 0.4), params.bloom);
    try std.testing.expectEqual(@as(f32, 2.5), params.bloom_threshold);
    try std.testing.expectEqual(@as(f32, 1.8), params.saturation);
    try std.testing.expectEqual(@as(f32, 1.2), params.contrast);
    try std.testing.expectEqual([3]f32{ 1.0, 0.9, 0.8 }, params.color_tint);
    try std.testing.expectEqual(@as(f32, 12.5), params.grain_time);
}

test "enabled = false and no camera both mean no post-processing at all" {
    var disabled = try cameraWorld(.{ .enabled = false, .bloom = 1.0 });
    defer disabled.deinit();
    try std.testing.expect(world_renderer.activePostParams(&disabled, 0.0) == null);

    var empty = World.init(allocator);
    defer empty.deinit();
    try std.testing.expect(world_renderer.activePostParams(&empty, 0.0) == null);

    // A `PostProcess` on an entity that is not the active camera is ignored:
    // the component is a property of the camera, not of the scene.
    var elsewhere = World.init(allocator);
    defer elsewhere.deinit();
    const camera = try elsewhere.createNamedEntity("Camera");
    try elsewhere.setComponent(camera, components.CameraComponent, .{ .active = true });
    const other = try elsewhere.createNamedEntity("Other");
    try elsewhere.setComponent(other, PostProcess, .{ .bloom = 1.0 });
    try std.testing.expect(world_renderer.activePostParams(&elsewhere, 0.0) == null);
}

test "the reflections' numbers come from the camera or the project, and a hostile one is clamped" {
    var world = World.init(allocator);
    defer world.deinit();
    const settings: @import("../project/rendering_settings.zig").Settings = .{ .post_process = .{ .ssr = 0.7, .ssr_distance = 12, .ssr_thickness = 0.2, .ssr_max_roughness = 0.4 } };
    const fallback = world_renderer.activePostParamsWithSettings(&world, 0, settings).?;
    try std.testing.expectEqual(@as(f32, 0.7), fallback.ssr);
    try std.testing.expectEqual(@as(f32, 12), fallback.ssr_distance);
    try std.testing.expectEqual(@as(f32, 0.2), fallback.ssr_thickness);
    try std.testing.expectEqual(@as(f32, 0.4), fallback.ssr_max_roughness);
    // Reflections are drawn before the translucent meshes, not with the
    // effects after the scene: alone they ask for none of those.
    try std.testing.expect(!fallback.wantsEffects());

    const camera = try world.createNamedEntity("Camera");
    try world.setComponent(camera, components.CameraComponent, .{ .active = true });
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    for ([_]PostProcess{
        .{ .ssr = nan, .ssr_distance = nan, .ssr_thickness = nan, .ssr_max_roughness = nan },
        .{ .ssr = inf, .ssr_distance = -inf, .ssr_thickness = inf, .ssr_max_roughness = -inf },
        .{ .ssr = 1e30, .ssr_distance = 1e30, .ssr_thickness = 0, .ssr_max_roughness = -4 },
        .{ .ssr = -1, .ssr_distance = 0, .ssr_thickness = -1e30, .ssr_max_roughness = 1e30 },
    }) |hostile| {
        try world.setComponent(camera, PostProcess, hostile);
        const params = world_renderer.activePostParams(&world, 0).?;
        try std.testing.expect(params.ssr >= 0 and params.ssr <= 1);
        try std.testing.expect(params.ssr_distance >= 0.1 and params.ssr_distance <= 1000);
        try std.testing.expect(params.ssr_thickness >= 0.01 and params.ssr_thickness <= 10);
        try std.testing.expect(params.ssr_max_roughness >= 0.05 and params.ssr_max_roughness <= 1);
    }
}
