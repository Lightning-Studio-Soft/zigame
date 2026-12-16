//! Smoke tests for `SpritePipeline`: it builds on a real device. The picture
//! itself is verified end to end in `sprite_render_tests.zig`.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");

/// The device every test in this file shares (see `headless.sharedDevice`):
/// one driver-level device per test binary, not one per test.
fn gpuOrSkip() !*headless.HeadlessDevice {
    return headless.sharedDevice();
}

test "SpritePipeline builds a real pipeline" {
    const device = try gpuOrSkip();

    var renderer = world_renderer.WorldRenderer.init(std.testing.allocator, device.device, device.queue);
    defer renderer.deinit();

    try std.testing.expect(renderer.sprite_pipeline.pipeline != null);
}

test "createInstanceBuffer never asks the device for a zero-size buffer" {
    const device = try gpuOrSkip();

    var renderer = world_renderer.WorldRenderer.init(std.testing.allocator, device.device, device.queue);
    defer renderer.deinit();

    const buffer = renderer.sprite_pipeline.createInstanceBuffer(0);
    defer wgpu.wgpuBufferRelease(buffer);
    try std.testing.expect(buffer != null);
}
