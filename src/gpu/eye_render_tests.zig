//! **A camera without perspective looks the same way everywhere** (`scene_to_eye` in
//! `shaders/scene_uniforms.wgsl`): what shines, and what always faces the camera, looks as it does
//! through a lens so long that it stands far off, and gets no lighter towards the picture's edges.
const std = @import("std");
const components = @import("../components/mod.zig");
const fixture = @import("sky_stage_fixture.zig");
const headless = @import("headless.zig");
const support = @import("render_test_support.zig");

const allocator = std.testing.allocator;
const tall = 135;
const wide = tall * 16 / 9;

/// The smooth ground `material` is, seen 35 degrees from above, 8 metres of it from top to bottom:
/// without perspective from 12 metres off, and through a lens 300 metres off.
fn pictures(material: components.MaterialComponent) ![2][]u8 {
    const half: f32 = 4;
    var stage = try fixture.Stage.init(.{ .sky = .atmosphere, .time_of_day = 11, .sun_tilt = 25 });
    defer stage.deinit();
    try stage.thing("cube", .{ 0, -0.5, 0 }, .{ 60, 1, 60 }, material);
    var shown: [2][]u8 = undefined;
    for (&shown, [_]f32{ 12, 300 }, [_]components.ProjectionMode{ .orthographic, .perspective }) |*pixels, off, mode| {
        stage.view = fixture.lookingFrom(.{ 0, off * 0.5736, off * 0.8192 }, .{ 0, 0, 0 });
        stage.view.mode = mode;
        stage.view.ortho_size = half;
        stage.view.fov_y = 2 * std.math.atan(half / off);
        pixels.* = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), wide, tall, stage.time, null, stage.settings);
    }
    return shown;
}

test "eye: without perspective smooth ground shines as evenly as through a very long lens" {
    const smooth = components.MaterialComponent{ .base_color = .{ 0.02, 0.02, 0.02, 1 }, .roughness = 0.3 };
    var coated = smooth;
    coated.roughness = 0.9;
    coated.clearcoat = 1;
    coated.clearcoat_roughness = 0.3;
    var all = true;
    for ([_]components.MaterialComponent{ smooth, coated }, [_][]const u8{ "plain", "coated" }) |material, name| {
        const shown = try pictures(material);
        defer for (shown) |pixels| allocator.free(pixels);
        var most: f64 = 0;
        // The corners and the middle.
        for ([_][2]u32{ .{ 4, 4 }, .{ wide - 12, 4 }, .{ 4, tall - 12 }, .{ wide - 12, tall - 12 }, .{ wide / 2, tall / 2 } }) |at| {
            const here = fixture.mean(shown[0], wide, at[0], at[1], 8, 8);
            const there = fixture.mean(shown[1], wide, at[0], at[1], 8, 8);
            for (here, there) |one, other| most = @max(most, @abs(one - other));
        }
        const good = most < 3;
        all = all and good;
        if (!good or support.printMode()) std.debug.print("\n[eye] {s} ground without perspective is off by {d:.1} of 255\n", .{ name, most });
    }
    try std.testing.expect(all);
}

test "eye: no shader but one works out the way to the eye from where the camera is" {
    const sources = [_]struct { []const u8, []const u8 }{
        .{ "pbr.wgsl", @embedFile("../shaders/pbr.wgsl") },
        .{ "pbr_layers.wgsl", @embedFile("../shaders/pbr_layers.wgsl") },
        .{ "pbr_surface.wgsl", @embedFile("../shaders/pbr_surface.wgsl") },
        .{ "custom_material.wgsl", @embedFile("../shaders/custom_material.wgsl") },
        .{ "decals_lit.wgsl", @embedFile("../shaders/decals_lit.wgsl") },
        .{ "decal_surface_deep.wgsl", @embedFile("../shaders/decal_surface_deep.wgsl") },
        .{ "reflection_surface.wgsl", @embedFile("../shaders/reflection_surface.wgsl") },
        .{ "fur_light.wgsl", @embedFile("../shaders/fur_light.wgsl") },
        .{ "frame_views.wgsl", @embedFile("../shaders/frame_views.wgsl") },
        .{ "crowd_vs.wgsl", @embedFile("../shaders/crowd_vs.wgsl") },
        .{ "particles.wgsl", @embedFile("../shaders/particles.wgsl") },
        .{ "sprites.wgsl", @embedFile("../shaders/sprites.wgsl") },
    };
    var own: usize = 0;
    for (sources) |source| {
        try std.testing.expect(std.mem.indexOf(u8, source[1], "scene_to_eye(") != null);
        var lines = std.mem.splitScalar(u8, source[1], '\n');
        var number: usize = 0;
        while (lines.next()) |line| {
            number += 1;
            if (std.mem.indexOf(u8, line, "normalize(scene.camera_pos") == null) continue;
            own += 1;
            std.debug.print("{s}:{d}: {s}\n", .{ source[0], number, std.mem.trim(u8, line, " ") });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), own);
}
