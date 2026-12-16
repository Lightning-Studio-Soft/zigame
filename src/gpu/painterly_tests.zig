//! **The painterly pass against the filter it is** (docs/RENDERING.md →
//! "Stylized post"): its picture for a small noisy source, held to a Kuwahara
//! filter computed here the plain way, window by window, at every radius and
//! at the picture's edges.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const headless = @import("headless.zig");
const compute = @import("compute.zig");
const post_effects = @import("post_effects.zig");
const post_pipeline = @import("post_pipeline.zig");

const allocator = std.testing.allocator;
const width = 40;
const height = 24;
const Pixel = [4]f32;

fn texture(device: wgpu.WGPUDevice, format: wgpu.WGPUTextureFormat, usage: wgpu.WGPUTextureUsage) wgpu.WGPUTexture {
    return wgpu.wgpuDeviceCreateTexture(device, &.{
        .nextInChain = null,
        .label = .{ .data = "painterly_test", .length = 14 },
        .usage = usage,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
        .format = format,
        .mipLevelCount = 1,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    });
}

/// Patches of colour with noise over them, some far brighter than white, and
/// an alpha of its own: edges to keep and grain to flatten.
fn sourcePicture() [height][width][4]f16 {
    var random = std.Random.DefaultPrng.init(7);
    const roll = random.random();
    var patches: [6][10][3]f32 = undefined;
    for (&patches) |*row| for (row) |*patch| {
        const bright: f32 = if (roll.int(u8) < 40) 12 else 1;
        for (patch) |*channel| channel.* = roll.float(f32) * bright;
    };
    var picture: [height][width][4]f16 = undefined;
    for (&picture, 0..) |*row, y| for (row, 0..) |*pixel, x| {
        const patch = patches[y / 4][x / 4];
        for (0..3) |channel| pixel[channel] = @floatCast(patch[channel] * (0.8 + 0.4 * roll.float(f32)));
        pixel[3] = @floatCast(roll.float(f32));
    };
    return picture;
}

/// The painted picture, as the GPU's float values.
fn paint(device: *headless.HeadlessDevice, source: *const [height][width][4]f16, radius: u32) ![]Pixel {
    const scene = texture(device.device, post_pipeline.hdr_format, wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopyDst);
    defer wgpu.wgpuTextureRelease(scene);
    defer wgpu.wgpuTextureDestroy(scene);
    const scene_view = wgpu.wgpuTextureCreateView(scene, null);
    defer wgpu.wgpuTextureViewRelease(scene_view);
    wgpu.wgpuQueueWriteTexture(
        device.queue,
        &.{ .texture = scene, .mipLevel = 0, .origin = .{ .x = 0, .y = 0, .z = 0 }, .aspect = wgpu.WGPUTextureAspect_All },
        source,
        @sizeOf(@TypeOf(source.*)),
        &.{ .offset = 0, .bytesPerRow = width * 8, .rowsPerImage = height },
        &.{ .width = width, .height = height, .depthOrArrayLayers = 1 },
    );
    const depth = texture(device.device, wgpu.WGPUTextureFormat_Depth32Float, wgpu.WGPUTextureUsage_TextureBinding);
    defer wgpu.wgpuTextureRelease(depth);
    defer wgpu.wgpuTextureDestroy(depth);
    const depth_view = wgpu.wgpuTextureCreateView(depth, null);
    defer wgpu.wgpuTextureViewRelease(depth_view);

    var effects = post_effects.PostEffects.init(device.device, device.queue);
    defer effects.deinit();
    const painted = effects.run(.{
        .scene = scene_view,
        .depth = depth_view,
        .width = width,
        .height = height,
        // The setting is a radius in a 1080-pixel-tall picture.
        .params = .{ .painterly = @as(f32, @floatFromInt(radius)) * 1080.0 / height },
        .projection = zm.identity(),
    });

    // The pass's output is a texture nothing can copy from: read it in a
    // compute pass.
    const read_source =
        \\@group(0) @binding(0) var painted: texture_2d<f32>;
        \\@group(0) @binding(1) var<storage, read_write> values: array<vec4<f32>>;
        \\@compute @workgroup_size(1)
        \\fn read(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    values[id.y * textureDimensions(painted).x + id.x] = textureLoad(painted, id.xy, 0);
        \\}
    ;
    var pipeline = compute.ComputePipeline.init(device.device, "painterly_read", read_source, "read", &.{
        .{
            .nextInChain = null,
            .binding = 0,
            .visibility = wgpu.WGPUShaderStage_Compute,
            .texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_UnfilterableFloat, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = 0 },
        },
        compute.storageBufferEntry(1, false),
    });
    defer pipeline.deinit();
    const bytes = width * height * @sizeOf(Pixel);
    const values = compute.createStorageBuffer(device.device, "painterly_values", bytes);
    defer wgpu.wgpuBufferRelease(values);
    const back = compute.createReadbackBuffer(device.device, "painterly_back", bytes);
    defer wgpu.wgpuBufferRelease(back);
    const group = pipeline.createBindGroup(&.{
        .{ .nextInChain = null, .binding = 0, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = painted },
        compute.bufferBindGroupEntry(1, values, bytes),
    });
    defer wgpu.wgpuBindGroupRelease(group);
    compute.ComputePass.dispatchAndCopy(device.device, device.queue, &pipeline, group, width, height, 1, values, back, bytes);
    const mapped = compute.mapBufferSync(device.instance, back, bytes) orelse return error.MapFailed;
    defer wgpu.wgpuBufferUnmap(back);
    const out = try allocator.alloc(Pixel, width * height);
    @memcpy(std.mem.sliceAsBytes(out), mapped[0..bytes]);
    return out;
}

const Window = struct { mean: [3]f64, variance: f64 };

/// The window `radius` texels from (x, y) toward `dir`, held inside the
/// picture.
fn windowAt(source: *const [height][width][4]f16, x: usize, y: usize, dir: [2]i64, radius: u32) Window {
    var sum: [3]f64 = @splat(0);
    var squares: [3]f64 = @splat(0);
    for (0..radius + 1) |down| for (0..radius + 1) |along| {
        const tap_x = std.math.clamp(@as(i64, @intCast(x)) + dir[0] * @as(i64, @intCast(along)), 0, width - 1);
        const tap_y = std.math.clamp(@as(i64, @intCast(y)) + dir[1] * @as(i64, @intCast(down)), 0, height - 1);
        const tap = source[@intCast(tap_y)][@intCast(tap_x)];
        for (0..3) |channel| {
            sum[channel] += tap[channel];
            squares[channel] += @as(f64, tap[channel]) * tap[channel];
        }
    };
    const count: f64 = @floatFromInt((radius + 1) * (radius + 1));
    var out = Window{ .mean = undefined, .variance = 0 };
    for (0..3) |channel| {
        out.mean[channel] = sum[channel] / count;
        out.variance += @max(squares[channel] / count - out.mean[channel] * out.mean[channel], 0);
    }
    return out;
}

test "painterly: every pixel is the mean of its flattest window, at each radius and at the picture's edges" {
    const device = try headless.sharedDevice();
    const source = sourcePicture();
    for (0..9) |radius_index| {
        const radius: u32 = @intCast(radius_index);
        const painted = try paint(device, &source, radius);
        defer allocator.free(painted);
        var worst: f64 = 0;
        var changed: usize = 0;
        for (0..height) |y| for (0..width) |x| {
            const pixel = painted[y * width + x];
            try std.testing.expectApproxEqAbs(@as(f32, source[y][x][3]), pixel[3], 1e-3);
            if (radius > 0 and @abs(pixel[0] - source[y][x][0]) > 0.01) changed += 1;
            var windows: [4]Window = undefined;
            var least: f64 = std.math.inf(f64);
            for ([_][2]i64{ .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 }, .{ 1, 1 } }, &windows) |dir, *window| {
                window.* = windowAt(&source, x, y, dir, radius);
                least = @min(least, window.variance);
            }
            // Two windows as flat as each other to the GPU's rounding: either
            // is right.
            var off: f64 = std.math.inf(f64);
            for (windows) |window| {
                if (window.variance > least * 1.005 + 1e-7) continue;
                var apart: f64 = 0;
                for (0..3) |channel| apart = @max(apart, @abs(window.mean[channel] - pixel[channel]) / @max(window.mean[channel], 0.05));
                off = @min(off, apart);
            }
            worst = @max(worst, off);
        };
        std.debug.print("\n[painterly] radius {d}: {d} of {d} pixels repainted, worst {d:.5} of the right mean away\n", .{ radius, changed, width * height, worst });
        try std.testing.expect(worst < 0.002);
        if (radius > 0) try std.testing.expect(changed > width * height / 2);
    }
}
