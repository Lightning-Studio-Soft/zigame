//! Tests for a player's own change of the picture's colours
//! (`gpu/color_pass.zig`), on a real device.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const compute = @import("compute.zig");
const world_renderer = @import("world_renderer.zig");
const color_pass = @import("color_pass.zig");
const color_vision = @import("../runtime/color_vision.zig");

const allocator = std.testing.allocator;
const width: u32 = 256;
const height: u32 = 3;

/// A frame a pass can read, and a test fill.
fn frameOf(device: *headless.HeadlessDevice, pixels: []const u8) !world_renderer.ColorTarget {
    const texture = wgpu.wgpuDeviceCreateTexture(device.device, &wgpu.WGPUTextureDescriptor{
        .nextInChain = null,
        .label = .{ .data = "finished_frame", .length = 14 },
        .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopySrc | wgpu.WGPUTextureUsage_CopyDst,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
        .format = world_renderer.target_format,
        .mipLevelCount = 1,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    }) orelse return error.TextureCreate;
    const view = wgpu.wgpuTextureCreateView(texture, null) orelse return error.TextureCreate;
    const destination = wgpu.WGPUTexelCopyTextureInfo{ .texture = texture, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All };
    const layout = wgpu.WGPUTexelCopyBufferLayout{ .offset = 0, .bytesPerRow = width * 4, .rowsPerImage = height };
    const extent = wgpu.WGPUExtent3D{ .width = width, .height = height, .depthOrArrayLayers = 1 };
    wgpu.wgpuQueueWriteTexture(device.queue, &destination, pixels.ptr, pixels.len, &layout, &extent);
    return .{ .texture = texture, .view = view, .width = width, .height = height };
}

/// Every level of every channel, and greys.
fn ramp() [width * height * 4]u8 {
    var pixels: [width * height * 4]u8 = undefined;
    for (0..height) |row| for (0..width) |column| {
        const value: u8 = @intCast(column);
        pixels[(row * width + column) * 4 ..][0..4].* = switch (row) {
            0 => .{ value, 255 - value, value *% 7, 255 },
            1 => .{ value *% 3, value, 255 - value, value },
            else => .{ value, value, value, 255 },
        };
    };
    return pixels;
}

/// The ramp through `matrix` on the device, and the errors it took.
fn passed(matrix: *const color_vision.Matrix) !struct { pixels: []u8, errors: usize } {
    const device = try headless.sharedDevice();
    const source = ramp();
    var frame = try frameOf(device, &source);
    defer frame.deinit();
    var pass = try color_pass.ColorPass.init(device.device, device.queue);
    defer pass.deinit();
    const scope = compute.ErrorScope.push(device.device, device.instance);
    pass.apply(frame.view, width, height, matrix);
    const errors = scope.pop();
    return .{ .pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &frame), .errors = errors };
}

test "the picture on the screen is changed as the numbers say, and how see-through it is stays" {
    for ([_]color_vision.Mode{ .protan, .deutan, .tritan, .contrast }) |mode| {
        const matrix = color_vision.correction(mode, 0.8);
        const result = try passed(&matrix);
        defer allocator.free(result.pixels);
        try std.testing.expectEqual(@as(usize, 0), result.errors);
        var expected = ramp();
        color_vision.throughPicture(&matrix, &expected);
        var worst: u8 = 0;
        for (&expected, result.pixels) |want, have| worst = @max(worst, @max(want, have) - @min(want, have));
        try std.testing.expect(worst <= 1);
    }
}

test "with nothing asked for, the picture is the same to the byte and nothing is made for it" {
    const result = try passed(&color_vision.correction(.off, 1));
    defer allocator.free(result.pixels);
    const source = ramp();
    try std.testing.expectEqualSlices(u8, &source, result.pixels);
    const device = try headless.sharedDevice();
    var pass = try color_pass.ColorPass.init(device.device, device.queue);
    defer pass.deinit();
    pass.apply(null, width, height, &color_vision.unchanged);
    try std.testing.expect(pass.changed == null);
}
