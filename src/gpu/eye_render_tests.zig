//! **A camera without perspective looks the same way everywhere** (`scene_to_eye` in
//! `shaders/scene_uniforms.wgsl`): what shines, and what always faces the camera, looks as it does
//! through a lens so long that it stands far off, and gets no lighter towards the picture's edges.
const std = @import("std");
const components = @import("../components/mod.zig");
const fixture = @import("sky_stage_fixture.zig");
const headless = @import("headless.zig");
const support = @import("render_test_support.zig");
const scenes = @import("motion_scenes.zig");
const velocity = @import("velocity_render_tests.zig");
const world_renderer = @import("world_renderer.zig");
const math = @import("../math/vec.zig");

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

/// The pixels of `mover`, `aside` metres beside the picture's middle, that are drawn, and those where the
/// motion pass (`velocity_pass.zig`) and the picture don't agree that it is there.
fn followed(mover: scenes.Mover, mode: components.ProjectionMode, aside: f32) ![2]usize {
    const device = try headless.sharedDevice();
    var scene = try scenes.Scene.init(mover, .{ .motion_blur = 1 });
    defer scene.deinit();
    if (mover == .sprite) scene.world.getComponentMut(scene.thing, components.Sprite).?.billboard = true;
    var view = scene.camera();
    view.pos += math.vec3(-aside, 0, 0);
    view.mode = mode;
    view.ortho_size = 4;
    var renderer = scene.renderer(device);
    defer renderer.deinit();
    allocator.free(try scene.draw(&renderer, device, view));
    try scene.step();
    allocator.free(try scene.draw(&renderer, device, view));
    const vectors = try velocity.readVectors(&renderer, device);
    defer allocator.free(vectors);
    // The same frame again, for the blur spreads what is drawn.
    for (scene.world.entitiesWith(components.PostProcess)) |eye| scene.world.getComponentMut(eye, components.PostProcess).?.motion_blur = 0;
    const shown = try scene.draw(&renderer, device, view);
    defer allocator.free(shown);
    var drawn: usize = 0;
    var apart: usize = 0;
    for (vectors, 0..) |vector, index| {
        const here = for (shown[index * 4 ..][0..3], world_renderer.clear_color[0..3]) |lane, clear| {
            if (@abs(@as(f64, @floatFromInt(lane)) - @round(clear * 255)) > 3) break true;
        } else false;
        drawn += @intFromBool(here);
        apart += @intFromBool(here != velocity.isOwn(vector));
    }
    return .{ drawn, apart };
}

test "eye: what always faces the camera is followed where it is drawn, with perspective and without" {
    var all = true;
    for ([_]scenes.Mover{ .sprite, .crowd_card }) |mover| for ([_]components.ProjectionMode{ .perspective, .orthographic }, [_]f32{ 2, 3.5 }) |mode, side| for ([_]f32{ 0, side }) |aside| {
        const drawn, const apart = try followed(mover, mode, aside);
        const good = drawn > 100 and apart * 50 < drawn;
        all = all and good;
        if (!good or support.printMode()) std.debug.print("\n[eye] {t}, {t}, {d} m beside the middle: {d} pixels drawn, {d} of the motion's are others\n", .{ mover, mode, aside, drawn, apart });
    };
    try std.testing.expect(all);
}
