//! **`editor_capture`**: the editor window as on screen, to a PNG. The
//! swapchain is a render attachment only (no copy out of it on every GPU), so
//! the frame just presented is drawn once more — the same dvui tree, the same
//! events already consumed, the same preview texture — into a texture of the
//! frame's own format that can be read back, after that frame's present.
const std = @import("std");
const wgpu = @import("wgpu");
const dvui = @import("dvui");
const headless = @import("../gpu/headless.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const png = @import("../image/png.zig");

const ColorTarget = world_renderer.ColorTarget;

/// The device, the frame's format and its size.
pub const Gpu = struct {
    instance: wgpu.WGPUInstance,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// What the frame's pipelines are built for (`Presenter.renderFormat`).
    format: wgpu.WGPUTextureFormat,
    width: u32,
    height: u32,
};

pub const Error = error{ TextureCreate, EmptyWindow };

/// A texture of `format` the frame can be drawn into and read back from.
pub fn createTarget(device: wgpu.WGPUDevice, format: wgpu.WGPUTextureFormat, width: u32, height: u32) Error!ColorTarget {
    if (width == 0 or height == 0) return error.EmptyWindow;
    const desc = wgpu.WGPUTextureDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "driver_capture", .length = 14 },
        .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_CopySrc,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
        .format = format,
        .mipLevelCount = 1,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    };
    const texture = wgpu.wgpuDeviceCreateTexture(device, &desc) orelse return error.TextureCreate;
    const view = wgpu.wgpuTextureCreateView(texture, null) orelse {
        wgpu.wgpuTextureRelease(texture);
        return error.TextureCreate;
    };
    return .{ .texture = texture, .view = view, .width = width, .height = height };
}

/// Whether `format` keeps blue first (the readback then swaps it to RGBA).
pub fn isBgra(format: wgpu.WGPUTextureFormat) bool {
    return format == wgpu.WGPUTextureFormat_BGRA8Unorm or format == wgpu.WGPUTextureFormat_BGRA8UnormSrgb;
}

/// BGRA bytes to RGBA in place, every pixel opaque — what the screen shows.
pub fn toOpaqueRgba(pixels: []u8, bgra: bool) void {
    var index: usize = 0;
    while (index + 3 < pixels.len) : (index += 4) {
        if (bgra) std.mem.swap(u8, &pixels[index], &pixels[index + 2]);
        pixels[index + 3] = 255;
    }
}

/// Draw the frame again with `drawer.draw()` between `window.begin` and
/// `window.end`, into a readable texture, and write it to `path` as a PNG.
/// Call after the frame's present, on the frame thread.
pub fn capture(
    allocator: std.mem.Allocator,
    io: std.Io,
    gpu: Gpu,
    renderer: *dvui.render_backend,
    window: *dvui.Window,
    nano_time: i128,
    clear: wgpu.WGPUColor,
    drawer: anytype,
    path: []const u8,
) !void {
    var target = try createTarget(gpu.device, gpu.format, gpu.width, gpu.height);
    defer target.deinit();

    const encoder_desc = wgpu.WGPUCommandEncoderDescriptor{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "driver_capture", .length = 14 } };
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(gpu.device, &encoder_desc);
    const color_attachment = wgpu.WGPURenderPassColorAttachment{
        .view = target.view,
        .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
        .resolveTarget = null,
        .loadOp = wgpu.WGPULoadOp_Clear,
        .storeOp = wgpu.WGPUStoreOp_Store,
        .clearValue = clear,
    };
    const pass_desc = wgpu.WGPURenderPassDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "driver_capture", .length = 14 },
        .colorAttachmentCount = 1,
        .colorAttachments = &color_attachment,
        .depthStencilAttachment = null,
        .occlusionQuerySet = null,
        .timestampWrites = null,
    };
    const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &pass_desc);
    var pass_closed = false;
    errdefer if (!pass_closed) {
        if (renderer.current_pass) |active_pass| {
            wgpu.wgpuRenderPassEncoderEnd(active_pass);
            wgpu.wgpuRenderPassEncoderRelease(active_pass);
        } else {
            wgpu.wgpuRenderPassEncoderEnd(pass);
            wgpu.wgpuRenderPassEncoderRelease(pass);
        }
        renderer.current_pass = null;
        renderer.command_encoder = null;
        wgpu.wgpuCommandEncoderRelease(encoder);
    };
    renderer.setViewportSize(.{ .width = @floatFromInt(gpu.width), .height = @floatFromInt(gpu.height) });
    renderer.setRenderPass(pass);
    renderer.setCommandEncoder(encoder, target.view);
    try window.begin(nano_time);
    drawer.draw();
    _ = try window.end(.{ .manage_backend = false });
    // End whichever pass is active (a render target may have swapped it).
    if (renderer.current_pass) |active_pass| {
        wgpu.wgpuRenderPassEncoderEnd(active_pass);
        wgpu.wgpuRenderPassEncoderRelease(active_pass);
    } else {
        wgpu.wgpuRenderPassEncoderEnd(pass);
        wgpu.wgpuRenderPassEncoderRelease(pass);
    }
    renderer.current_pass = null;
    renderer.command_encoder = null;
    pass_closed = true;
    const command_desc = wgpu.WGPUCommandBufferDescriptor{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "driver_capture", .length = 14 } };
    const command = wgpu.wgpuCommandEncoderFinish(encoder, &command_desc);
    wgpu.wgpuQueueSubmit(gpu.queue, 1, &command);
    wgpu.wgpuCommandBufferRelease(command);
    wgpu.wgpuCommandEncoderRelease(encoder);

    const pixels = try headless.readback(allocator, gpu.instance, gpu.device, gpu.queue, &target);
    defer allocator.free(pixels);
    toOpaqueRgba(pixels, isBgra(gpu.format));
    try writePng(allocator, io, path, gpu.width, gpu.height, pixels);
}

/// `pixels` (RGBA) to `path` as a PNG.
pub fn writePng(allocator: std.mem.Allocator, io: std.Io, path: []const u8, width: u32, height: u32, pixels: []const u8) !void {
    const bytes = try png.encodeRgba(allocator, width, height, pixels);
    defer allocator.free(bytes);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
}

test "a BGRA readback becomes opaque RGBA" {
    var pixels = [_]u8{ 1, 2, 3, 0, 10, 20, 30, 128 };
    toOpaqueRgba(&pixels, true);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255, 30, 20, 10, 255 }, &pixels);
    var rgba = [_]u8{ 1, 2, 3, 0 };
    toOpaqueRgba(&rgba, false);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, &rgba);
    try std.testing.expect(isBgra(wgpu.WGPUTextureFormat_BGRA8Unorm));
    try std.testing.expect(!isBgra(wgpu.WGPUTextureFormat_RGBA8Unorm));
}
