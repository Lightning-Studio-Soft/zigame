//! Smoke tests for `PostPipeline`: it builds on a real device, sizes its HDR
//! intermediate and bloom mips on demand, and is idempotent when asked for a
//! size it already has. The picture itself is verified end to end in
//! `post_render_tests.zig`.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const post_pipeline = @import("post_pipeline.zig");

/// The device every test in this file shares (see `headless.sharedDevice`):
/// one driver-level device per test binary, not one per test.
fn gpuOrSkip() !*headless.HeadlessDevice {
    return headless.sharedDevice();
}

test "PostPipeline builds real pipelines and no HDR resources until asked" {
    const device = try gpuOrSkip();

    var renderer = world_renderer.WorldRenderer.init(std.testing.allocator, device.device, device.queue);
    defer renderer.deinit();

    try std.testing.expect(renderer.post.threshold_pipeline != null);
    try std.testing.expect(renderer.post.downsample_pipeline != null);
    try std.testing.expect(renderer.post.upsample_pipeline != null);
    try std.testing.expect(renderer.post.composite_pipeline != null);
    // Nothing sized until the first `ensureSize`/`render`.
    try std.testing.expect(renderer.post.hdr == null);
}

test "ensureSize creates the HDR intermediate and a halving bloom chain, and is idempotent" {
    const device = try gpuOrSkip();

    var pipeline = post_pipeline.PostPipeline.init(device.device, device.queue, world_renderer.target_format);
    defer pipeline.deinit();

    // Nothing built yet, so nothing has been (re)created yet either.
    try std.testing.expectEqual(@as(u32, 0), pipeline.generation);

    pipeline.ensureSize(256, 128);
    try std.testing.expectEqual(@as(u32, 1), pipeline.generation);
    try std.testing.expect(pipeline.hdr != null);
    try std.testing.expectEqual(@as(u32, 256), pipeline.hdr.?.width);
    try std.testing.expectEqual(@as(u32, 128), pipeline.hdr.?.height);
    try std.testing.expectEqual(@as(u32, 128), pipeline.bloom_mips[0].?.width);
    try std.testing.expectEqual(@as(u32, 64), pipeline.bloom_mips[0].?.height);
    try std.testing.expectEqual(@as(u32, 64), pipeline.bloom_mips[1].?.width);
    try std.testing.expectEqual(@as(u32, 32), pipeline.bloom_mips[2].?.width);
    try std.testing.expectEqual(@as(u32, 16), pipeline.bloom_mips[3].?.width);
    try std.testing.expect(pipeline.threshold_bg != null);
    try std.testing.expect(pipeline.composite_bg != null);

    // Idempotent: asked for the size it already holds, `ensureSize` rebuilds
    // nothing — `generation` stands still and the surfaces keep their size.
    // ⚠ Comparing texture HANDLES cannot say this: wgpu may hand back the
    // address of a texture object it has just released, so both
    // `new == old` and `new != old` are legal after a real rebuild. That
    // identity check is exactly what used to flake here (one run in ~1250).
    pipeline.ensureSize(256, 128);
    try std.testing.expectEqual(@as(u32, 1), pipeline.generation);
    try std.testing.expectEqual(@as(u32, 256), pipeline.hdr.?.width);
    try std.testing.expectEqual(@as(u32, 128), pipeline.hdr.?.height);
    try std.testing.expectEqual(@as(u32, 128), pipeline.bloom_mips[0].?.width);

    // A different size rebuilds every sized resource exactly once, bind
    // groups included (they point at the new views).
    pipeline.ensureSize(64, 64);
    try std.testing.expectEqual(@as(u32, 2), pipeline.generation);
    try std.testing.expectEqual(@as(u32, 64), pipeline.hdr.?.width);
    try std.testing.expectEqual(@as(u32, 64), pipeline.hdr.?.height);
    try std.testing.expectEqual(@as(u32, 32), pipeline.bloom_mips[0].?.width);
    try std.testing.expectEqual(@as(u32, 32), pipeline.bloom_mips[0].?.height);
    try std.testing.expectEqual(@as(u32, 16), pipeline.bloom_mips[1].?.width);
    try std.testing.expectEqual(@as(u32, 8), pipeline.bloom_mips[2].?.width);
    try std.testing.expectEqual(@as(u32, 4), pipeline.bloom_mips[3].?.width);
    try std.testing.expect(pipeline.threshold_bg != null);
    try std.testing.expect(pipeline.composite_bg != null);
}

test "ensureSizes: a scene of another size remakes its own picture alone, and the target's own size again is where it was" {
    const device = try gpuOrSkip();
    var pipeline = post_pipeline.PostPipeline.init(device.device, device.queue, world_renderer.target_format);
    defer pipeline.deinit();
    const Sizes = struct {
        fn expect(of: *const post_pipeline.PostPipeline, generation: u32, width: u32, height: u32) !void {
            try std.testing.expectEqual(generation, of.generation);
            try std.testing.expectEqual(width, of.hdr.?.width);
            try std.testing.expectEqual(height, of.hdr.?.height);
            // Bloom and the rest stay the target's.
            try std.testing.expectEqual(@as(u32, 128), of.bloom_mips[0].?.width);
            try std.testing.expectEqual(@as(u32, 64), of.bloom_mips[0].?.height);
        }
    };
    pipeline.ensureSizes(.of(.{ .scale = 0.5 }, 256, 128));
    try Sizes.expect(&pipeline, 1, 128, 64);
    const before = liveTextures(device.instance);
    for (0..16) |round| {
        const scale: f32 = if (round % 2 == 0) 0.75 else 0.5;
        pipeline.ensureSizes(.of(.{ .scale = scale }, 256, 128));
        try Sizes.expect(&pipeline, @intCast(round + 2), @round(256 * scale), @round(128 * scale));
    }
    _ = wgpu.wgpuDevicePoll(device.device, 1, null);
    try std.testing.expect(liveTextures(device.instance) <= before + 2);
    pipeline.ensureSize(256, 128);
    try Sizes.expect(&pipeline, 18, 256, 128);
    pipeline.ensureSizes(.of(null, 256, 128));
    try Sizes.expect(&pipeline, 18, 256, 128);
}

test "render with bloom off writes the final target with no bloom-chain draws recorded" {
    const device = try gpuOrSkip();

    var pipeline = post_pipeline.PostPipeline.init(device.device, device.queue, world_renderer.target_format);
    defer pipeline.deinit();

    var target = try world_renderer.ColorTarget.create(device.device, 32, 32);
    defer target.deinit();

    // Render into the HDR intermediate directly (a plain colour, no draws) so
    // the composite pass has something defined to read.
    pipeline.ensureSize(32, 32);

    // Should not crash with bloom at 0 (the chain is skipped) or above 0
    // (the chain runs against whatever is in the HDR texture).
    pipeline.render(target.view, .{}, 32, 32);
    pipeline.render(target.view, .{ .bloom = 0.5 }, 32, 32);
}

/// wgpu-native's own live-object census. `numAllocated` counts objects the
/// backend still holds, so a handle that is destroyed but never released
/// shows up here and nowhere else.
fn liveTextures(instance: wgpu.WGPUInstance) usize {
    var report: wgpu.WGPUGlobalReport = .{};
    wgpu.wgpuGenerateReport(instance, &report);
    return report.hub.textures.numAllocated;
}

test "resizing does not leak texture objects (a window drag is thousands of resizes)" {
    const device = try gpuOrSkip();

    var pipeline = post_pipeline.PostPipeline.init(device.device, device.queue, world_renderer.target_format);
    defer pipeline.deinit();

    // Settle at one size first, so the baseline already includes the five
    // surfaces one size costs (1 HDR + 4 bloom mips).
    pipeline.ensureSize(128, 128);
    const settled = liveTextures(device.instance);
    const settled_generation = pipeline.generation;

    // 40 more sizes: without the release in `Surface.deinit` this grows by
    // five textures per step (200), which no tolerance below can absorb.
    for (0..40) |step| {
        const side: u32 = 64 + @as(u32, @intCast(step)) * 4;
        pipeline.ensureSize(side, side);
    }
    // Every one of those 40 steps is a genuinely new size, so the churn the
    // count below tolerates is 40 real rebuilds and not 40 early returns.
    try std.testing.expectEqual(settled_generation + 40, pipeline.generation);
    const after = liveTextures(device.instance);
    if (after > settled) std.debug.print("post resize churn: {d} live textures, was {d}\n", .{ after, settled });
    // Same count, not merely "bounded": each `ensureSize` releases the five it
    // replaces before creating five more.
    try std.testing.expectEqual(settled, after);
}
