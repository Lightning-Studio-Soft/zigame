//! A compute pipeline over several bind groups, for the passes that trace
//! (`gpu/trace_scene.zig` is their bind group 1) and those beside them.
//! `gpu/compute.zig`'s pipeline has one bind group and no constants.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");

/// A value for an `override` of the shader.
pub const Constant = struct { name: []const u8, value: f64 };

const most_constants = 16;

/// The pipeline of `entry` in `source`. `layouts` are its bind groups' in order.
/// Release it with `pipeline_share.releaseComputePipeline`.
pub fn pipeline(
    device: wgpu.WGPUDevice,
    label: []const u8,
    source: []const u8,
    entry: []const u8,
    layouts: []const wgpu.WGPUBindGroupLayout,
    constants: []const Constant,
) wgpu.WGPUComputePipeline {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = text(source),
    };
    const shader = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = text(label) });
    defer pipeline_share.releaseShaderModule(shader);
    const layout = pipeline_share.pipelineLayout(device, &.{
        .nextInChain = null,
        .label = text(label),
        .bindGroupLayoutCount = layouts.len,
        .bindGroupLayouts = layouts.ptr,
    });
    defer pipeline_share.releasePipelineLayout(layout);
    var entries: [most_constants]wgpu.WGPUConstantEntry = undefined;
    for (constants, entries[0..constants.len]) |constant, *slot| slot.* = .{ .nextInChain = null, .key = text(constant.name), .value = constant.value };
    return pipeline_share.computePipeline(device, &.{
        .nextInChain = null,
        .label = text(label),
        .layout = layout,
        .compute = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = text(entry),
            .constantCount = constants.len,
            .constants = &entries,
        },
    });
}

/// Begin a compute pass named `label`, timed under that name.
pub fn begin(encoder: wgpu.WGPUCommandEncoder, label: []const u8) wgpu.WGPUComputePassEncoder {
    return passes.beginCompute(encoder, &.{ .nextInChain = null, .label = text(label), .timestampWrites = null });
}

pub fn end(pass: wgpu.WGPUComputePassEncoder) void {
    wgpu.wgpuComputePassEncoderEnd(pass);
    wgpu.wgpuComputePassEncoderRelease(pass);
}

/// A bind group of `entries` for `layout`.
pub fn bindGroup(device: wgpu.WGPUDevice, label: []const u8, layout: wgpu.WGPUBindGroupLayout, entries: []const wgpu.WGPUBindGroupEntry) wgpu.WGPUBindGroup {
    return wgpu.wgpuDeviceCreateBindGroup(device, &.{
        .nextInChain = null,
        .label = text(label),
        .layout = layout,
        .entryCount = entries.len,
        .entries = entries.ptr,
    });
}

/// A layout of `entries`. Release it with `pipeline_share.releaseBindGroupLayout`.
pub fn bindGroupLayout(device: wgpu.WGPUDevice, label: []const u8, entries: []const wgpu.WGPUBindGroupLayoutEntry) wgpu.WGPUBindGroupLayout {
    return pipeline_share.bindGroupLayout(device, &.{
        .nextInChain = null,
        .label = text(label),
        .entryCount = entries.len,
        .entries = entries.ptr,
    });
}

/// Whether something larger the GPU couldn't give `lost` times in a row is asked for
/// in round `round`: in the next one the first time, then less and less often, because
/// each time costs an error and may cost somebody's submission.
pub fn asksAgain(round: u64, lost: u32) bool {
    return round % (@as(u64, 1) << @intCast(@min(lost -| 1, 6))) == 0;
}

/// Destroy and release a buffer that may not be there.
pub fn dropBuffer(buffer: ?wgpu.WGPUBuffer) void {
    const held = buffer orelse return;
    wgpu.wgpuBufferDestroy(held);
    wgpu.wgpuBufferRelease(held);
}

/// Destroy and release a texture and its view, which may not be there.
pub fn dropTexture(texture: ?wgpu.WGPUTexture, view: ?wgpu.WGPUTextureView) void {
    if (view) |held| wgpu.wgpuTextureViewRelease(held);
    const held = texture orelse return;
    wgpu.wgpuTextureDestroy(held);
    wgpu.wgpuTextureRelease(held);
}

pub fn text(value: []const u8) wgpu.WGPUStringView {
    return .{ .data = value.ptr, .length = value.len };
}

/// A layout entry for a texture a compute shader reads.
pub fn textureEntry(binding: u32, dimension: wgpu.WGPUTextureViewDimension, sample_type: wgpu.WGPUTextureSampleType) wgpu.WGPUBindGroupLayoutEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    entry.binding = binding;
    entry.visibility = wgpu.WGPUShaderStage_Compute;
    entry.texture = .{ .nextInChain = null, .sampleType = sample_type, .viewDimension = dimension, .multisampled = 0 };
    return entry;
}

/// A layout entry for a filtering sampler.
pub fn samplerEntry(binding: u32) wgpu.WGPUBindGroupLayoutEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    entry.binding = binding;
    entry.visibility = wgpu.WGPUShaderStage_Compute;
    entry.sampler = .{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering };
    return entry;
}

/// A layout entry for a texture a compute shader writes.
pub fn storageTextureEntry(binding: u32, dimension: wgpu.WGPUTextureViewDimension, format: wgpu.WGPUTextureFormat) wgpu.WGPUBindGroupLayoutEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    entry.binding = binding;
    entry.visibility = wgpu.WGPUShaderStage_Compute;
    entry.storageTexture = .{ .nextInChain = null, .access = wgpu.WGPUStorageTextureAccess_WriteOnly, .format = format, .viewDimension = dimension };
    return entry;
}

/// A bind group entry for a whole texture view.
pub fn viewEntry(binding: u32, view: wgpu.WGPUTextureView) wgpu.WGPUBindGroupEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupEntry);
    entry.binding = binding;
    entry.textureView = view;
    return entry;
}

/// A bind group entry for a stretch of a buffer.
pub fn bufferEntry(binding: u32, buffer: wgpu.WGPUBuffer, offset: u64, size: u64) wgpu.WGPUBindGroupEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupEntry);
    entry.binding = binding;
    entry.buffer = buffer;
    entry.offset = offset;
    entry.size = size;
    return entry;
}

/// A bind group entry for a sampler.
pub fn samplerBinding(binding: u32, sampler: wgpu.WGPUSampler) wgpu.WGPUBindGroupEntry {
    var entry = std.mem.zeroes(wgpu.WGPUBindGroupEntry);
    entry.binding = binding;
    entry.sampler = sampler;
    return entry;
}
