const std = @import("std");
const wgpu = @import("wgpu");
const surface_mod = @import("overlay_surface.zig");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");

fn textures(instance: wgpu.WGPUInstance) usize {
    var report: wgpu.WGPUGlobalReport = .{};
    wgpu.wgpuGenerateReport(instance, &report);
    return report.hub.textures.numAllocated;
}

test "visual quality: resizing the anti-aliased overlay releases its old textures" {
    const device = try headless.sharedDevice();
    const depth = wgpu.wgpuDeviceCreateTexture(device.device, &.{
        .usage = wgpu.WGPUTextureUsage_TextureBinding,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = 32, .height = 32, .depthOrArrayLayers = 1 },
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .mipLevelCount = 1,
        .sampleCount = 1,
    });
    defer wgpu.wgpuTextureRelease(depth);
    const view = wgpu.wgpuTextureCreateView(depth, null);
    defer wgpu.wgpuTextureViewRelease(view);
    const before = textures(device.instance);
    {
        var surface = surface_mod.OverlaySurface.init(device.device, world_renderer.target_format);
        defer surface.deinit();
        try std.testing.expectEqual(before, textures(device.instance));
        surface.ensure(32, 32, view, 0);
        const active = textures(device.instance);
        try std.testing.expectEqual(before + 2, active);
        for (0..40) |step| {
            const size: u32 = 40 + @as(u32, @intCast(step)) * 2;
            surface.ensure(size, size, view, 0);
            try std.testing.expectEqual(active, textures(device.instance));
        }
    }
    try std.testing.expectEqual(before, textures(device.instance));
}

test "a depth view at a recycled address is bound again when the pipeline's depth generation moved" {
    // The ABA an editor screenshot at another size produced: the preview's
    // depth texture is released by one resize and its successor lands at the
    // same address after the next, and a bind group kept on the pointer then
    // samples a destroyed texture — wgpu aborts the submit. The same pointer
    // twice here stands in for the recycled address.
    const device = try headless.sharedDevice();
    const depth = wgpu.wgpuDeviceCreateTexture(device.device, &.{
        .usage = wgpu.WGPUTextureUsage_TextureBinding,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = 16, .height = 16, .depthOrArrayLayers = 1 },
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .mipLevelCount = 1,
        .sampleCount = 1,
    });
    defer wgpu.wgpuTextureRelease(depth);
    const view = wgpu.wgpuTextureCreateView(depth, null);
    defer wgpu.wgpuTextureViewRelease(view);
    var surface = surface_mod.OverlaySurface.init(device.device, world_renderer.target_format);
    defer surface.deinit();

    surface.ensure(16, 16, view, 7);
    try std.testing.expectEqual(@as(u32, 1), surface.depth_binds);
    // The same view, the same generation: nothing to redo.
    surface.ensure(16, 16, view, 7);
    try std.testing.expectEqual(@as(u32, 1), surface.depth_binds);
    // The same ADDRESS after a resize: it is a new texture, so it is bound again.
    surface.ensure(16, 16, view, 8);
    try std.testing.expectEqual(@as(u32, 2), surface.depth_binds);
}
