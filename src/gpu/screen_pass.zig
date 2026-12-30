//! What a full-screen pass is made of, for the passes with a file of their
//! own (`layer_change.zig`, `upscaler.zig`): a texture to draw into, a bind
//! group layout from a list of what the shader reads, a pipeline, and the
//! draw of one triangle over the target.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");

/// A texture a pass draws into and the next reads.
pub const Surface = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    width: u32,
    height: u32,

    pub fn create(device: wgpu.WGPUDevice, width: u32, height: u32, format: wgpu.WGPUTextureFormat, name: []const u8) Surface {
        const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = label(name),
            // Copied from by the tests that read one back.
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopySrc,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = @max(width, 1), .height = @max(height, 1), .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null), .width = @max(width, 1), .height = @max(height, 1) };
    }

    /// ⚠ Destroy AND release (docs/RENDERING.md → "Traps").
    pub fn deinit(self: *Surface) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureDestroy(self.texture);
        wgpu.wgpuTextureRelease(self.texture);
        self.* = undefined;
    }

    /// The surface in `slot` at this size and format, made again when the
    /// size is another.
    pub fn ensure(slot: *?Surface, device: wgpu.WGPUDevice, width: u32, height: u32, format: wgpu.WGPUTextureFormat, name: []const u8) *Surface {
        if (slot.*) |*surface| {
            if (surface.width == @max(width, 1) and surface.height == @max(height, 1)) return surface;
            surface.deinit();
            slot.* = null;
        }
        slot.* = create(device, width, height, format, name);
        return &slot.*.?;
    }

    pub fn drop(slot: *?Surface) void {
        if (slot.*) |*surface| surface.deinit();
        slot.* = null;
    }
};

/// What one binding of a pass is, by its place in the list.
pub const Kind = enum { uniform, texture, texture_array, exact_texture, depth, sampler };

/// The layout of a fragment stage that reads `kinds`, binding 0 first.
pub fn createLayout(device: wgpu.WGPUDevice, name: []const u8, kinds: []const Kind) wgpu.WGPUBindGroupLayout {
    return createLayoutFor(device, name, kinds, wgpu.WGPUShaderStage_Fragment);
}

/// The same for the stages of `visibility`.
pub fn createLayoutFor(device: wgpu.WGPUDevice, name: []const u8, kinds: []const Kind, visibility: wgpu.WGPUShaderStage) wgpu.WGPUBindGroupLayout {
    var entries: [12]wgpu.WGPUBindGroupLayoutEntry = undefined;
    for (kinds, entries[0..kinds.len], 0..) |kind, *entry, index| {
        entry.* = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
        entry.binding = @intCast(index);
        entry.visibility = visibility;
        switch (kind) {
            .uniform => entry.buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(false), .minBindingSize = 0 },
            .texture => entry.texture = textureLayout(wgpu.WGPUTextureSampleType_Float),
            .texture_array => {
                entry.texture = textureLayout(wgpu.WGPUTextureSampleType_Float);
                entry.texture.viewDimension = wgpu.WGPUTextureViewDimension_2DArray;
            },
            .exact_texture => entry.texture = textureLayout(wgpu.WGPUTextureSampleType_UnfilterableFloat),
            .depth => entry.texture = textureLayout(wgpu.WGPUTextureSampleType_Depth),
            .sampler => entry.sampler = .{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering },
        }
    }
    return pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label(name), .entryCount = kinds.len, .entries = &entries });
}

fn textureLayout(sample_type: wgpu.WGPUTextureSampleType) wgpu.WGPUTextureBindingLayout {
    return .{ .nextInChain = null, .sampleType = sample_type, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };
}

/// One resource of a pass, in the order of its layout.
pub const Binding = union(enum) {
    uniform: struct { buffer: wgpu.WGPUBuffer, size: u64 },
    view: wgpu.WGPUTextureView,
    sampler: wgpu.WGPUSampler,
};

/// A pass's bind group. Made per frame and released after the submit: the
/// views are other objects', and a new one can come back at an old address.
pub fn createGroup(device: wgpu.WGPUDevice, name: []const u8, layout: wgpu.WGPUBindGroupLayout, bindings: []const Binding) wgpu.WGPUBindGroup {
    var entries: [12]wgpu.WGPUBindGroupEntry = undefined;
    for (bindings, entries[0..bindings.len], 0..) |binding, *entry, index| {
        entry.* = .{ .nextInChain = null, .binding = @intCast(index), .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = null };
        switch (binding) {
            .uniform => |uniform| {
                entry.buffer = uniform.buffer;
                entry.size = uniform.size;
            },
            .view => |view| entry.textureView = view,
            .sampler => |sampler| entry.sampler = sampler,
        }
    }
    return wgpu.wgpuDeviceCreateBindGroup(device, &.{ .nextInChain = null, .label = label(name), .layout = layout, .entryCount = bindings.len, .entries = &entries });
}

/// A pipeline that covers its targets with one triangle: `vertex` places it,
/// `fragment` colours it, one target a format.
pub fn createPipeline(
    device: wgpu.WGPUDevice,
    name: []const u8,
    source: []const u8,
    layout: wgpu.WGPUBindGroupLayout,
    vertex: []const u8,
    fragment: []const u8,
    formats: []const wgpu.WGPUTextureFormat,
) wgpu.WGPURenderPipeline {
    var wgsl = wgpu.WGPUShaderSourceWGSL{ .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL }, .code = label(source) };
    const shader = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = label(name) });
    defer pipeline_share.releaseShaderModule(shader);
    const pipeline_layout = pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = label(name), .bindGroupLayoutCount = 1, .bindGroupLayouts = &layout });
    defer pipeline_share.releasePipelineLayout(pipeline_layout);
    var targets: [4]wgpu.WGPUColorTargetState = undefined;
    for (formats, targets[0..formats.len]) |format, *target| target.* = .{ .nextInChain = null, .format = format, .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = label(name),
        .layout = pipeline_layout,
        .vertex = .{ .nextInChain = null, .module = shader, .entryPoint = label(vertex), .constantCount = 0, .constants = null, .bufferCount = 0, .buffers = null },
        .primitive = .{ .nextInChain = null, .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None, .unclippedDepth = @intFromBool(false) },
        .depthStencil = null,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{ .nextInChain = null, .module = shader, .entryPoint = label(fragment), .constantCount = 0, .constants = null, .targetCount = formats.len, .targets = &targets },
    });
}

/// Draw `pipeline` over all of `targets`.
pub fn draw(encoder: wgpu.WGPUCommandEncoder, name: []const u8, pipeline: wgpu.WGPURenderPipeline, group: wgpu.WGPUBindGroup, targets: []const wgpu.WGPUTextureView) void {
    var attachments: [4]wgpu.WGPURenderPassColorAttachment = undefined;
    for (targets, attachments[0..targets.len]) |view, *attachment| attachment.* = .{
        .view = view,
        .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
        .resolveTarget = null,
        .loadOp = wgpu.WGPULoadOp_Clear,
        .storeOp = wgpu.WGPUStoreOp_Store,
        .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    };
    const pass = passes.beginRender(encoder, &.{
        .nextInChain = null,
        .label = label(name),
        .colorAttachmentCount = targets.len,
        .colorAttachments = &attachments,
        .depthStencilAttachment = null,
        .occlusionQuerySet = null,
        .timestampWrites = null,
    });
    wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
    wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
    passes.endRender(pass);
}

/// A sampler that blends between texels and stops at the edges.
pub fn createSampler(device: wgpu.WGPUDevice, name: []const u8) wgpu.WGPUSampler {
    return wgpu.wgpuDeviceCreateSampler(device, &.{
        .nextInChain = null,
        .label = label(name),
        .addressModeU = wgpu.WGPUAddressMode_ClampToEdge,
        .addressModeV = wgpu.WGPUAddressMode_ClampToEdge,
        .addressModeW = wgpu.WGPUAddressMode_ClampToEdge,
        .magFilter = wgpu.WGPUFilterMode_Linear,
        .minFilter = wgpu.WGPUFilterMode_Linear,
        .mipmapFilter = wgpu.WGPUMipmapFilterMode_Nearest,
        .lodMinClamp = 0.0,
        .lodMaxClamp = 1.0,
        .compare = wgpu.WGPUCompareFunction_Undefined,
        .maxAnisotropy = 1,
    });
}

/// A uniform buffer of `size` bytes.
pub fn createUniforms(device: wgpu.WGPUDevice, name: []const u8, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{ .nextInChain = null, .label = label(name), .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .size = size, .mappedAtCreation = @intFromBool(false) });
}

pub fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}
