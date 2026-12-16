//! `PostProcess.fxaa` against the reference (docs/RENDERING.md →
//! "Post-processing" → "FXAA"): the same scene rendered with post-processing
//! and FXAA off gives the image FXAA would read; `fxaa_reference.zig` — NVIDIA
//! FXAA 3.11, preset 12, transliterated on the CPU — turns that into the
//! reference picture; the frame rendered with `fxaa = true` must be it, pixel
//! for pixel within the rounding of a GPU's bilinear weights, everywhere FXAA's
//! answer does not hang on a comparison landing exactly on its threshold
//! (`fxaa_reference.Probe`).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const fxaa_reference = @import("fxaa_reference.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;

const width: u32 = 320;
const height: u32 = 240;

/// Shapes with hard, slanted silhouettes over the clear colour — the edges
/// FXAA exists for, at every angle — lit by a sun, or flat (`unlit`).
fn edgeWorld(fxaa: bool, unlit: bool) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const shapes = [_]struct { mesh: []const u8, position: math.Vec, material: []const u8 }{
        .{ .mesh = "cube", .position = math.vec3(-0.9, 0, 0), .material = "white" },
        .{ .mesh = "sphere", .position = math.vec3(0.8, 0.2, 0), .material = "yellow" },
        .{ .mesh = "cone", .position = math.vec3(0, -0.2, 0.9), .material = "red" },
    };
    for (shapes) |shape| {
        const entity = try world.createNamedEntity("Shape");
        try world.setComponent(entity, Transform, Transform.ident.withRotation(math.normalize3(math.vec3(0.3, 1, 0.2)), 0.6).translate(shape.position));
        var mesh = components.MeshRenderer{ .cast_shadows = false };
        mesh.setMesh(shape.mesh);
        mesh.setMaterial(shape.material);
        try world.setComponent(entity, components.MeshRenderer, mesh);
        if (unlit) try world.setComponent(entity, components.MaterialComponent, .{ .unlit = true });
    }
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, Transform.ident.withRotation(math.normalize3(math.vec3(-1, 0.4, 0.2)), 0.9));
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = false });
    const camera = try world.createNamedEntity("Camera");
    try world.setComponent(camera, components.CameraComponent, .{ .active = true });
    try world.setComponent(camera, components.PostProcess, .{ .fxaa = fxaa });
    return world;
}

fn render(world: *const World) ![]u8 {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const view = world_renderer.EntityCamera.lookingAt(math.vec3(0.4, 1.2, 3.4), math.vec3(0, 0, 0));
    return headless.renderToPixels(allocator, &renderer, device.instance, world, view.camera(), width, height, 0, null);
}

const Comparison = struct {
    /// Pixels the reference changed at all: how much work FXAA did.
    reference_changed: usize = 0,
    /// Pixels with more than one legitimate answer (`fxaa_reference.answers`:
    /// a comparison on its exact threshold, decided by rounding).
    ambiguous: usize = 0,
    /// Pixels the GPU drew more than 2/255 away from EVERY legitimate answer.
    off: usize = 0,
    /// Among the pixels with one answer: the worst and mean distance.
    worst: u32 = 0,
    mean: f64 = 0,
};

fn compare(unlit: bool) !Comparison {
    var plain = try edgeWorld(false, unlit);
    defer plain.deinit();
    const input = try render(&plain);
    defer allocator.free(input);
    var smoothed = try edgeWorld(true, unlit);
    defer smoothed.deinit();
    const gpu = try render(&smoothed);
    defer allocator.free(gpu);

    const image = fxaa_reference.Image{ .pixels = input, .width = width, .height = height };
    const reference = try fxaa_reference.apply(allocator, image, .{});
    defer allocator.free(reference);

    var result: Comparison = .{};
    var total_difference: u64 = 0;
    var unambiguous: usize = 0;
    for (0..height) |row| {
        for (0..width) |column| {
            const index = (row * width + column) * 4;
            if (!std.mem.eql(u8, reference[index..][0..3], input[index..][0..3])) result.reference_changed += 1;
            const possible = fxaa_reference.answers(image, @intCast(column), @intCast(row), .{});
            const drawn = [3]u8{ gpu[index], gpu[index + 1], gpu[index + 2] };
            if (!possible.contains(drawn, 2)) result.off += 1;
            if (possible.count > 1) {
                result.ambiguous += 1;
                continue;
            }
            unambiguous += 1;
            for (0..3) |channel| {
                const difference: u32 = @abs(@as(i32, drawn[channel]) - @as(i32, reference[index + channel]));
                total_difference += difference;
                result.worst = @max(result.worst, difference);
            }
        }
    }
    result.mean = @as(f64, @floatFromInt(total_difference)) / @as(f64, @floatFromInt(unambiguous * 3));
    std.debug.print("fxaa vs reference FXAA 3.11 ({s}): the reference changed {d} pixels; {d} have two legitimate answers (an exact threshold tie); the GPU is more than 2/255 from every answer in {d}; elsewhere worst {d}, mean |diff| {d:.4}\n", .{ if (unlit) "flat colours" else "lit", result.reference_changed, result.ambiguous, result.off, result.worst, result.mean });
    return result;
}

test "fxaa = true draws what the reference FXAA 3.11 draws from the same lit frame" {
    const result = try compare(false);
    // The comparison means something: the reference really smoothed edges.
    try std.testing.expect(result.reference_changed > 500);
    // Every pixel is one of FXAA's answers, within the 8-bit bilinear
    // weights of the final fetch.
    try std.testing.expectEqual(@as(usize, 0), result.off);
    try std.testing.expect(result.mean < 0.05);
    // And the answer is unique for most of what FXAA touched, so "one of the
    // answers" is not a loose net.
    try std.testing.expect(result.ambiguous * 4 < result.reference_changed);
}

test "fxaa = true matches the reference on flat colours, ties included" {
    // Flat colours are FXAA's worst case for ties (a span end fetching
    // 72.25/255 against a threshold of 52.25/255): the GPU still has to give
    // one of the answers FXAA allows at every pixel.
    const result = try compare(true);
    try std.testing.expect(result.reference_changed > 500);
    try std.testing.expectEqual(@as(usize, 0), result.off);
    try std.testing.expect(result.mean < 0.05);
    try std.testing.expect(result.ambiguous * 4 < result.reference_changed);
}
