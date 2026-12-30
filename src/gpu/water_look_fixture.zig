//! What the render tests of water one sees into share: a stage with a floor, a
//! `Water` and things that stand in it, and two places a person would like to
//! see (`water_look_render_tests.zig`).
const std = @import("std");
const stage_fixture = @import("sky_stage_fixture.zig");
const headless = @import("headless.zig");
const ForwardPipeline = @import("forward_pipeline.zig").ForwardPipeline;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
pub const Stage = stage_fixture.Stage;
pub const width = stage_fixture.width;
pub const height = stage_fixture.height;
pub const lookingFrom = stage_fixture.lookingFrom;

/// Pale sand, so that all that is seen on it is the water's doing.
pub const sand = components.MaterialComponent{ .base_color = .{ 0.33, 0.26, 0.17, 1 }, .roughness = 0.95 };
pub const chalk = components.MaterialComponent{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 1 };
pub const wood = components.MaterialComponent{ .base_color = .{ 0.22, 0.13, 0.07, 1 }, .roughness = 0.8 };
pub const rock = components.MaterialComponent{ .base_color = .{ 0.24, 0.23, 0.21, 1 }, .roughness = 0.9 };

/// Under a clear sky, the sun high behind the camera's left.
pub fn day() !Stage {
    return Stage.init(.{ .sky = .atmosphere, .time_of_day = 11, .sun_tilt = 25 });
}

/// For a test of what the smallest shader leaves out, or of a soft sun's: Windows' software driver is given no other
/// (`water_pipeline.Look`).
pub fn needsAll(owner: *const ForwardPipeline) !void {
    if (owner.misreads_rays) return error.SkipZigTest;
}

/// The surface lies at `level`.
pub fn water(stage: *Stage, level: f32, described: components.Water) !Entity {
    const entity = try stage.world.createNamedEntity("Water");
    try stage.world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(0, level, 0)));
    try stage.world.setComponent(entity, components.Water, described);
    return entity;
}

/// Ground that falls towards +X by `fall` metres a metre, through y = 0 at x = 0.
pub fn slope(stage: *Stage, fall: f32, material: components.MaterialComponent) !void {
    const angle = std.math.atan(fall);
    const turned = Transform.ident.withRotation(math.vec3(0, 0, 1), -angle);
    var placed = turned.withScaleVec(math.vec3(500, 1, 500));
    placed.position = math.vec3(-0.5 * @sin(angle), -0.5 * @cos(angle), 0);
    const entity = try stage.world.createNamedEntity("Slope");
    var mesh = components.MeshRenderer{};
    mesh.setMesh("cube");
    try stage.world.setComponent(entity, Transform, placed);
    try stage.world.setComponent(entity, components.MeshRenderer, mesh);
    try stage.world.setComponent(entity, components.MaterialComponent, material);
}

/// Mean and spread of the brightness of a rectangle of a picture, 0 to 255.
pub fn spread(pixels: []const u8, wide: u32, x0: u32, y0: u32, w: u32, h: u32) [2]f64 {
    var sum: f64 = 0;
    var squares: f64 = 0;
    for (y0..y0 + h) |y| for (x0..x0 + w) |x| {
        const pixel = pixels[(y * wide + x) * 4 ..][0..3];
        const luma = 0.299 * @as(f64, @floatFromInt(pixel[0])) + 0.587 * @as(f64, @floatFromInt(pixel[1])) + 0.114 * @as(f64, @floatFromInt(pixel[2]));
        sum += luma;
        squares += luma * luma;
    };
    const count: f64 = @floatFromInt(@as(u64, w) * h);
    return .{ sum / count, @sqrt(@max(squares / count - (sum / count) * (sum / count), 0)) };
}

/// A beach with a jetty and rocks, for a picture large enough to judge a look by.
pub fn beach(stage: *Stage) !void {
    try slope(stage, 0.11, sand);
    // A jetty that runs out from the sand.
    for (0..7) |index| {
        const x = -2.0 + @as(f32, @floatFromInt(index)) * 2.2;
        for ([_]f32{ -5.2, -6.8 }) |z| try stage.thing("cylinder", .{ x, -0.4, z }, .{ 0.2, 3, 0.2 }, wood);
    }
    try stage.thing("cube", .{ 4.6, 0.95, -6 }, .{ 15, 0.1, 2 }, wood);
    for ([_][5]f32{
        .{ 2.2, -0.15, -0.6, 1.1, 0.8 }, .{ 3.3, -0.35, 0.3, 0.8, 0.7 },  .{ 1.2, -0.1, 0.4, 0.5, 0.4 },
        .{ 5.6, -0.6, 2.2, 1.9, 1.5 },   .{ -1.6, 0.15, -2.4, 0.7, 0.5 }, .{ 9.5, -1.0, -1.5, 2.6, 2.4 },
    }) |boulder| try stage.thing("sphere", boulder[0..3].*, .{ boulder[3], boulder[4], boulder[3] * 0.85 }, rock);
}

/// `stage` from `eye` as a person would see it, kept where a folder is there
/// for it (`sky_stage_fixture.keep`).
pub fn photograph(stage: *Stage, name: []const u8, eye: [3]f32, at: [3]f32) !void {
    const wide = 1280;
    const tall = 720;
    stage.view = lookingFrom(eye, at);
    const pixels = try headless.renderToPixelsWithSettings(allocator, &stage.renderer, stage.device.instance, &stage.world, stage.view.camera(), wide, tall, stage.time, null, .{
        .weather_quality = .high,
        .post_process = .{ .bloom = 0.1, .fxaa = true },
    });
    defer allocator.free(pixels);
    try stage_fixture.keep(name, wide, tall, pixels);
}
