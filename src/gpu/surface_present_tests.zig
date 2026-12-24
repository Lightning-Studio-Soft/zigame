//! The present pass on a real wgpu device (docs/RENDERING.md → "The
//! swapchain"): every byte value through it, into each swapchain format a
//! surface may offer. A texture of that format stands in for the swapchain —
//! the pass cannot tell the difference, and a test can read it back.
//!
//! The frame through the WHOLE standalone path (world, HUD, screens) is
//! `runtime/standalone_surface_tests.zig`; the choice of route is
//! `surface_format_tests.zig`.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const compute = @import("compute.zig");
const world_renderer = @import("world_renderer.zig");
const surface_format = @import("surface_format.zig");
const surface_present = @import("surface_present.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const ColorTarget = world_renderer.ColorTarget;
const Presenter = surface_present.Presenter;

/// Wide enough for every byte value in one row.
const width: u32 = 256;
const height: u32 = 4;

/// A texture of `format` that plays the swapchain: a render attachment the
/// test can also copy out of.
fn standIn(device: wgpu.WGPUDevice, format: wgpu.WGPUTextureFormat, side_x: u32, side_y: u32) !ColorTarget {
    return standInFor(device, format, side_x, side_y, 0);
}

/// One that can be used in one more way.
fn standInFor(device: wgpu.WGPUDevice, format: wgpu.WGPUTextureFormat, side_x: u32, side_y: u32, more: wgpu.WGPUTextureUsage) !ColorTarget {
    const texture = wgpu.wgpuDeviceCreateTexture(device, &wgpu.WGPUTextureDescriptor{
        .nextInChain = null,
        .label = .{ .data = "swapchain_stand_in", .length = 18 },
        .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_CopySrc | more,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = side_x, .height = side_y, .depthOrArrayLayers = 1 },
        .format = format,
        .mipLevelCount = 1,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    }) orelse return error.TextureCreate;
    const view = wgpu.wgpuTextureCreateView(texture, null) orelse return error.TextureCreate;
    return .{ .texture = texture, .view = view, .width = side_x, .height = side_y };
}

/// Every byte value in every channel, four rows of different mixes (alpha
/// included), as RGBA8.
fn ramp() [width * height * 4]u8 {
    var pixels: [width * height * 4]u8 = undefined;
    for (0..height) |row| {
        for (0..width) |column| {
            const value: u8 = @intCast(column);
            const at = (row * width + column) * 4;
            const texel: [4]u8 = switch (row) {
                0 => .{ value, 255 - value, value *% 7, 255 },
                1 => .{ value *% 3, value, 255 - value, value },
                2 => .{ value, value, value, 255 },
                else => .{ 255, 0, value, 255 - value },
            };
            @memcpy(pixels[at..][0..4], &texel);
        }
    }
    return pixels;
}

/// Put `pixels` into the presenter's offscreen frame, as a host's passes would.
fn fill(queue: wgpu.WGPUQueue, frame: ColorTarget, pixels: []const u8) void {
    const destination = wgpu.WGPUTexelCopyTextureInfo{
        .texture = frame.texture,
        .mipLevel = 0,
        .origin = .{ .x = 0, .y = 0, .z = 0 },
        .aspect = wgpu.WGPUTextureAspect_All,
    };
    const layout = wgpu.WGPUTexelCopyBufferLayout{ .offset = 0, .bytesPerRow = frame.width * 4, .rowsPerImage = frame.height };
    const extent = wgpu.WGPUExtent3D{ .width = frame.width, .height = frame.height, .depthOrArrayLayers = 1 };
    wgpu.wgpuQueueWriteTexture(queue, &destination, pixels.ptr, pixels.len, &layout, &extent);
}

/// The ramp through a presenter for `plan` into a stand-in of the format the
/// plan configures (so a wrong choice is a wrong picture here, never a pass
/// of the wrong format — which would abort the binary at submit): the bytes
/// the swapchain ends up holding, and how many validation errors it took.
const Presented = struct { pixels: []u8, errors: usize };

fn present(device: *headless.HeadlessDevice, plan: surface_format.Plan) !Presented {
    var presenter = Presenter.init(device.device, device.queue, plan);
    defer presenter.deinit();
    var surface = try standIn(device.device, plan.surface_format, width, height);
    defer surface.deinit();
    const frame = try presenter.target(surface);
    const scope = compute.ErrorScope.push(device.device, device.instance);
    const source = ramp();
    fill(device.queue, frame, &source);
    presenter.submit(surface.view);
    const errors = scope.pop();
    const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &surface);
    return .{ .pixels = pixels, .errors = errors };
}

/// The largest per-channel difference between the ramp and `presented`,
/// read as BGRA when `swap_red_blue`.
fn worstDifference(presented: []const u8, swap_red_blue: bool) u8 {
    const source = ramp();
    var worst: u8 = 0;
    var index: usize = 0;
    while (index < source.len) : (index += 4) {
        const expected = source[index..][0..4];
        const got = presented[index..][0..4];
        const order = if (swap_red_blue) [4]usize{ 2, 1, 0, 3 } else [4]usize{ 0, 1, 2, 3 };
        for (0..4) |channel| {
            const want = expected[channel];
            const have = got[order[channel]];
            worst = @max(worst, if (want > have) want - have else have - want);
        }
    }
    return worst;
}

test "the present pass copies every byte value into a BGRA8Unorm swapchain, red and blue swapped and nothing else" {
    const device = try headless.sharedDevice();
    // The Linux run's surface: `[Bgra8UnormSrgb, Bgra8Unorm]` for a game window.
    const plan = surface_format.choose(&.{ surface_format.bgra8_unorm_srgb, surface_format.bgra8_unorm }, &surface_format.world_direct);
    try std.testing.expectEqual(surface_format.Route.present_pass, plan.route);
    try std.testing.expectEqual(surface_format.bgra8_unorm, plan.surface_format);
    const result = try present(device, plan);
    defer allocator.free(result.pixels);
    try std.testing.expectEqual(@as(usize, 0), result.errors);
    // Exact: a unorm byte out through a float and back is the same byte.
    try std.testing.expectEqual(@as(u8, 0), worstDifference(result.pixels, true));
}

test "an sRGB-only swapchain gets the frame's bytes back, not encoded twice" {
    const device = try headless.sharedDevice();
    for ([_]surface_format.Format{ surface_format.bgra8_unorm_srgb, surface_format.rgba8_unorm_srgb }) |format| {
        const plan = surface_format.choose(&.{format}, &surface_format.world_direct);
        try std.testing.expect(plan.decode_srgb);
        try std.testing.expectEqual(format, plan.surface_format);
        const result = try present(device, plan);
        defer allocator.free(result.pixels);
        try std.testing.expectEqual(@as(usize, 0), result.errors);
        // The stored bytes ARE the encoded values: decode-then-encode gives the
        // frame back to within the rounding of one step. Without the decode a
        // mid grey 128 would read 188.
        const worst = worstDifference(result.pixels, format == surface_format.bgra8_unorm_srgb);
        std.debug.print("{s}: worst channel difference {d}\n", .{ surface_format.name(format), worst });
        try std.testing.expect(worst <= 1);
    }
}

test "the direct route draws into the swapchain itself and records nothing" {
    const device = try headless.sharedDevice();
    const plan = surface_format.choose(&.{ surface_format.rgba8_unorm, surface_format.bgra8_unorm }, &surface_format.world_direct);
    try std.testing.expectEqual(surface_format.Route.direct, plan.route);
    var presenter = Presenter.init(device.device, device.queue, plan);
    defer presenter.deinit();
    try std.testing.expect(presenter.pipeline == null);
    var surface = try standIn(device.device, wgpu.WGPUTextureFormat_RGBA8Unorm, 8, 8);
    defer surface.deinit();
    const frame = try presenter.target(surface);
    try std.testing.expectEqual(surface.view, frame.view);
    try std.testing.expectEqual(surface.texture, frame.texture);
    try std.testing.expect(presenter.frame == null);
    try std.testing.expectEqual(@as(wgpu.WGPUTextureFormat, wgpu.WGPUTextureFormat_RGBA8Unorm), presenter.renderFormat());
}

test "a picture with holes is put into a canvas of either kind as it is" {
    const device = try headless.sharedDevice();
    const source = ramp();
    for ([_]surface_format.Format{ surface_format.bgra8_unorm, surface_format.rgba8_unorm }) |format| {
        const is_swapped = format == surface_format.bgra8_unorm;
        const plan = surface_format.choose(&.{format}, &surface_format.world_direct);
        try std.testing.expectEqual(if (is_swapped) surface_format.Route.present_pass else .direct, plan.route);
        var presenter = Presenter.init(device.device, device.queue, plan);
        defer presenter.deinit();
        var picture = try standInFor(device.device, surface_format.rgba8_unorm, width, height, wgpu.WGPUTextureUsage_CopyDst);
        defer picture.deinit();
        fill(device.queue, picture, &source);
        var canvas = try standInFor(device.device, format, width, height, if (is_swapped) 0 else wgpu.WGPUTextureUsage_CopyDst);
        defer canvas.deinit();
        const scope = compute.ErrorScope.push(device.device, device.instance);
        // Twice, as a page asks for one picture after another.
        try presenter.show(&picture, canvas);
        try presenter.show(&picture, canvas);
        try std.testing.expectEqual(@as(usize, 0), scope.pop());
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &canvas);
        defer allocator.free(pixels);
        // How much of it can be seen through is a channel like the others.
        try std.testing.expectEqual(@as(u8, 0), worstDifference(pixels, is_swapped));
    }
}

test "a pipeline built for RGBA8 in a BGRA8 pass is the validation error the Linux run died of" {
    // The control for every `errors == 0` above and in the standalone's frame
    // tests: the scope does see a format mismatch, so a zero is a zero. No
    // submit — the command buffer is rejected at finish and dropped.
    const device = try headless.sharedDevice();
    const wrong = surface_format.Plan{ .surface_format = surface_format.rgba8_unorm, .route = .present_pass };
    var presenter = Presenter.init(device.device, device.queue, wrong);
    defer presenter.deinit();
    var surface = try standIn(device.device, wgpu.WGPUTextureFormat_BGRA8Unorm, 8, 8);
    defer surface.deinit();
    _ = try presenter.target(surface);
    const scope = compute.ErrorScope.push(device.device, device.instance);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &wgpu.WGPUCommandEncoderDescriptor{
        .nextInChain = null,
        .label = .{ .data = "mismatch", .length = 8 },
    });
    presenter.encode(encoder, surface.view);
    const commands = wgpu.wgpuCommandEncoderFinish(encoder, &wgpu.WGPUCommandBufferDescriptor{
        .nextInChain = null,
        .label = .{ .data = "mismatch", .length = 8 },
    });
    wgpu.wgpuCommandBufferRelease(commands);
    wgpu.wgpuCommandEncoderRelease(encoder);
    try std.testing.expectEqual(@as(usize, 1), scope.pop());
}

test "a window resized forty times through the present pass leaks nothing" {
    const device = try headless.sharedDevice();
    const Cycle = struct {
        fn run(gpu: *headless.HeadlessDevice) !void {
            const plan = surface_format.choose(&.{surface_format.bgra8_unorm}, &surface_format.world_direct);
            var presenter = Presenter.init(gpu.device, gpu.queue, plan);
            defer presenter.deinit();
            for (0..40) |step| {
                const side: u32 = 16 + @as(u32, @intCast(step % 7)) * 8;
                var surface = try standIn(gpu.device, wgpu.WGPUTextureFormat_BGRA8Unorm, side, side);
                defer surface.deinit();
                _ = try presenter.target(surface);
                presenter.submit(surface.view);
            }
            _ = wgpu.wgpuDevicePoll(gpu.device, @intFromBool(true), null);
        }
    };
    try Cycle.run(device);
    const guard = headless.CensusGuard.take(device.instance);
    try Cycle.run(device);
    try guard.expectFlat("forty presents at seven sizes");
}

test "a frame that is read again is drawn beside the swapchain and shown byte for byte, and into it once nobody reads it" {
    const device = try headless.sharedDevice();
    const plan = surface_format.choose(&.{surface_format.rgba8_unorm}, &surface_format.world_direct);
    try std.testing.expectEqual(surface_format.Route.direct, plan.route);
    var presenter = Presenter.init(device.device, device.queue, plan);
    defer presenter.deinit();
    var surface = try standIn(device.device, plan.surface_format, width, height);
    defer surface.deinit();
    try expect((try presenter.target(surface)).texture == surface.texture);
    try expect(presenter.pipeline == null);

    presenter.readBack(true);
    const frame = try presenter.target(surface);
    try expect(frame.texture != surface.texture);
    const scope = compute.ErrorScope.push(device.device, device.instance);
    const source = ramp();
    fill(device.queue, frame, &source);
    presenter.submit(surface.view);
    try std.testing.expectEqual(@as(usize, 0), scope.pop());
    const shown = try headless.readback(allocator, device.instance, device.device, device.queue, &surface);
    defer allocator.free(shown);
    try std.testing.expectEqual(@as(u8, 0), worstDifference(shown, false));

    presenter.readBack(false);
    try expect((try presenter.target(surface)).texture == surface.texture);
    try expect(presenter.frame == null);
}
