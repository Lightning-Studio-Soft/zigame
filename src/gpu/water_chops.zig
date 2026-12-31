//! **A picture of the small waves** for water one sees into at a lower picture quality
//! (docs/RENDERING.md → "Water one sees into"): drawn once a frame, whatever waters there
//! are, for its waves are those of the clock alone and turn with each water's own wind.
//! Made when such a level first draws such water; at the full quality there is none.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const screen_pass = @import("screen_pass.zig");
const submit = @import("submit.zig");
const trace_pass = @import("trace_pass.zig");
const chop = @import("../water/chop.zig");

const source = @embedFile("../shaders/water_chops.wgsl");
const format = wgpu.WGPUTextureFormat_RGBA16Float;
/// Texels along a square: seven and more on its shortest wave.
const side = 128;
/// A lean and a bend of each square.
const layers = 2 * chop.square_count;

/// An array of `layers` pictures, `texels` along a side.
pub const Squares = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,

    /// One texel of each says there are no waves.
    pub fn create(device: wgpu.WGPUDevice, texels: u32, written: bool) Squares {
        const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = screen_pass.label("water_chops"),
            .usage = wgpu.WGPUTextureUsage_TextureBinding | (if (written) wgpu.WGPUTextureUsage_StorageBinding else 0),
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = texels, .height = texels, .depthOrArrayLayers = layers },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        const view = wgpu.wgpuTextureCreateView(texture, &.{
            .nextInChain = null,
            .label = screen_pass.label("water_chops"),
            .format = format,
            .dimension = wgpu.WGPUTextureViewDimension_2DArray,
            .baseMipLevel = 0,
            .mipLevelCount = 1,
            .baseArrayLayer = 0,
            .arrayLayerCount = layers,
            .aspect = wgpu.WGPUTextureAspect_All,
            .usage = wgpu.WGPUTextureUsage_None,
        });
        return .{ .texture = texture, .view = view };
    }

    pub fn deinit(self: *Squares) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureDestroy(self.texture);
        wgpu.wgpuTextureRelease(self.texture);
    }
};

/// One in every `WaterPipelines`.
pub const Chops = struct {
    squares: Squares,
    numbers: wgpu.WGPUBuffer,
    group: wgpu.WGPUBindGroup,
    layout: wgpu.WGPUBindGroupLayout,
    pipeline: wgpu.WGPUComputePipeline,
    /// The moment they are drawn for.
    time: ?f32 = null,

    pub fn create(device: wgpu.WGPUDevice) Chops {
        const squares = Squares.create(device, side, true);
        const numbers = screen_pass.createUniforms(device, "water_chops", @sizeOf([chop.count][4]f32));
        var uniform = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
        uniform.visibility = wgpu.WGPUShaderStage_Compute;
        uniform.buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(false), .minBindingSize = 0 };
        const entries = [2]wgpu.WGPUBindGroupLayoutEntry{ uniform, trace_pass.storageTextureEntry(1, wgpu.WGPUTextureViewDimension_2DArray, format) };
        const layout = pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = screen_pass.label("water_chops"), .entryCount = entries.len, .entries = &entries });
        return .{
            .squares = squares,
            .numbers = numbers,
            .group = screen_pass.createGroup(device, "water_chops", layout, &.{ .{ .uniform = .{ .buffer = numbers, .size = @sizeOf([chop.count][4]f32) } }, .{ .view = squares.view } }),
            .layout = layout,
            .pipeline = trace_pass.pipeline(device, "water_chops", source, "cs_chops", &.{layout}, &.{}),
        };
    }

    pub fn deinit(self: *Chops) void {
        pipeline_share.releaseComputePipeline(self.pipeline);
        wgpu.wgpuBindGroupRelease(self.group);
        pipeline_share.releaseBindGroupLayout(self.layout);
        wgpu.wgpuBufferRelease(self.numbers);
        self.squares.deinit();
    }

    /// Have the squares show the waves at `time`, once for all that is drawn then. After work the
    /// graphics card refused they show none, and are drawn again for the same moment too.
    pub fn draw(self: *Chops, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, time: f32) void {
        if (self.time == time) return;
        const waves = chop.onSquares(time);
        wgpu.wgpuQueueWriteBuffer(queue, self.numbers, 0, &waves, @sizeOf(@TypeOf(waves)));
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device, &.{ .nextInChain = null, .label = screen_pass.label("water_chops") });
        const pass = trace_pass.begin(encoder, "water_chops");
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.pipeline);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, self.group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, side / 8, side / 8, chop.square_count);
        trace_pass.end(pass);
        self.time = if (submit.submitEncoderChecked(queue, encoder, "water_chops")) time else null;
    }
};
