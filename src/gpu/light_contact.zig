//! The soft shade under what touches the ground (docs/RENDERING.md → "Bounced light",
//! `shaders/light_contact.wgsl`): the light probes stand a step apart, so how closed in a
//! surface is by what is nearer than that is found in the picture's own depth, for every
//! fourth pixel, and only the light that has bounced is lessened by it (`light_picture.zig`).
const std = @import("std");
const wgpu = @import("wgpu");
const forward = @import("forward_pipeline.zig");
const kept_gather = @import("kept_gather.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const shadow_contact = @import("shadow_contact.zig");
const trace_pass = @import("trace_pass.zig");

const label = kept_gather.label;
const shader = @embedFile("../shaders/light_contact.wgsl");
const source = @embedFile("../shaders/contact_view.wgsl") ++ shader;
/// Its functions for a shader whose first bind group is the scene's: what it binds itself is in
/// the second.
pub const second_group = moved: {
    @setEvalBranchQuota(4 * shader.len * 20);
    const from = "@group(0)";
    var made: [shader.len]u8 = shader.*;
    _ = std.mem.replace(u8, shader, from, "@group(1)", &made);
    const kept = made;
    break :moved kept;
};
const openness_format = wgpu.WGPUTextureFormat_RG16Float;

/// A texture half a picture's size.
const Held = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    width: u32,
    height: u32,

    /// ⚠ Destroy AND release (docs/RENDERING.md → "Traps").
    fn drop(held: *?Held) void {
        if (held.*) |made| {
            wgpu.wgpuTextureViewRelease(made.view);
            wgpu.wgpuTextureDestroy(made.texture);
            wgpu.wgpuTextureRelease(made.texture);
        }
        held.* = null;
    }

    fn ensure(held: *?Held, device: wgpu.WGPUDevice, name: []const u8, format: wgpu.WGPUTextureFormat, width: u32, height: u32) wgpu.WGPUTextureView {
        if (held.*) |made| if (made.width == width and made.height == height) return made.view;
        drop(held);
        const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .label = label(name),
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
        });
        held.* = .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null), .width = width, .height = height };
        return held.*.?.view;
    }
};

pub const LightContact = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    buffer: wgpu.WGPUBuffer,
    /// Of the depth and the camera, and with the openness.
    layouts: [2]wgpu.WGPUBindGroupLayout,
    /// How free every fourth pixel is, on the ways it looks itself and with those around it.
    open: wgpu.WGPURenderPipeline,
    spread: wgpu.WGPURenderPipeline,
    openness: [2]?Held = .{ null, null },

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) LightContact {
        var entries: [3]wgpu.WGPUBindGroupLayoutEntry = @splat(std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry));
        for (&entries, 0..) |*entry, binding| {
            entry.binding = @intCast(binding);
            entry.visibility = wgpu.WGPUShaderStage_Fragment;
        }
        entries[0].texture = .{ .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2D };
        entries[1].buffer = .{ .type = wgpu.WGPUBufferBindingType_Uniform, .minBindingSize = @sizeOf(shadow_contact.Frame) };
        entries[2].texture = .{ .sampleType = wgpu.WGPUTextureSampleType_UnfilterableFloat, .viewDimension = wgpu.WGPUTextureViewDimension_2D };
        var layouts: [2]wgpu.WGPUBindGroupLayout = undefined;
        for (&layouts, 2..) |*layout, count| {
            layout.* = pipeline_share.bindGroupLayout(device, &.{ .label = label("light_contact"), .entryCount = count, .entries = &entries });
        }
        return .{
            .device = device,
            .queue = queue,
            .buffer = wgpu.wgpuDeviceCreateBuffer(device, &.{ .label = label("light_contact"), .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .size = @sizeOf(shadow_contact.Frame) }),
            .layouts = layouts,
            .open = makePipeline(device, layouts[0], "fs_probe_open"),
            .spread = makePipeline(device, layouts[1], "fs_probe_spread"),
        };
    }

    pub fn deinit(self: *LightContact) void {
        pipeline_share.releaseRenderPipeline(self.open);
        pipeline_share.releaseRenderPipeline(self.spread);
        for (self.layouts) |layout| pipeline_share.releaseBindGroupLayout(layout);
        self.letGo();
        wgpu.wgpuBufferRelease(self.buffer);
        self.* = undefined;
    }

    /// Give the pictures' memory back: the frame has no use for them.
    pub fn letGo(self: *LightContact) void {
        for (&self.openness) |*held| Held.drop(held);
    }

    /// What `record` needs of a picture `width` x `height` from `view`: something within `reach`
    /// metres closes a surface in. About the finest probes' step, for what is larger they know.
    pub fn prepare(self: *LightContact, view: *const shadow_contact.ContactPass.View, reach: f32, width: u32, height: u32) void {
        var frame = shadow_contact.Frame.of(view, width, height);
        frame.depths[3] = reach;
        wgpu.wgpuQueueWriteBuffer(self.queue, self.buffer, 0, &frame, @sizeOf(shadow_contact.Frame));
        for (&self.openness) |*held| _ = Held.ensure(held, self.device, "light_contact_open", openness_format, (width + 1) / 2, (height + 1) / 2);
    }

    /// The camera and the picture (`ContactFrame`), for a pass that goes on from here.
    pub fn frameEntry(self: *const LightContact, binding: u32) wgpu.WGPUBindGroupEntry {
        return trace_pass.bufferEntry(binding, self.buffer, 0, @sizeOf(shadow_contact.Frame));
    }

    /// How free each surface is that `depth_view` shows, until the next picture.
    pub fn record(self: *LightContact, encoder: wgpu.WGPUCommandEncoder, depth_view: wgpu.WGPUTextureView) wgpu.WGPUTextureView {
        const entries = [_]wgpu.WGPUBindGroupEntry{ trace_pass.viewEntry(0, depth_view), self.frameEntry(1), trace_pass.viewEntry(2, self.openness[0].?.view) };
        const looks = trace_pass.bindGroup(self.device, "light_contact", self.layouts[0], entries[0..2]);
        defer wgpu.wgpuBindGroupRelease(looks);
        const spreads = trace_pass.bindGroup(self.device, "light_contact", self.layouts[1], &entries);
        defer wgpu.wgpuBindGroupRelease(spreads);
        draw(encoder, "light_open", self.openness[0].?.view, looks, self.open);
        draw(encoder, "light_spread", self.openness[1].?.view, spreads, self.spread);
        return self.openness[1].?.view;
    }

    fn draw(encoder: wgpu.WGPUCommandEncoder, name: []const u8, target: wgpu.WGPUTextureView, group: wgpu.WGPUBindGroup, pipeline: wgpu.WGPURenderPipeline) void {
        const attachment = wgpu.WGPURenderPassColorAttachment{
            .view = target,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .loadOp = wgpu.WGPULoadOp_Clear,
            .storeOp = wgpu.WGPUStoreOp_Store,
        };
        const pass = passes.beginRender(encoder, &.{ .label = label(name), .colorAttachmentCount = 1, .colorAttachments = &attachment });
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        passes.endRender(pass);
    }
};

fn makePipeline(device: wgpu.WGPUDevice, group_layout: wgpu.WGPUBindGroupLayout, entry: []const u8) wgpu.WGPURenderPipeline {
    const module = forward.createShaderModule(device, "light_contact", source);
    defer pipeline_share.releaseShaderModule(module);
    const layout = pipeline_share.pipelineLayout(device, &.{ .label = label("light_contact"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &group_layout });
    defer pipeline_share.releasePipelineLayout(layout);
    const target = wgpu.WGPUColorTargetState{ .format = openness_format, .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
    return pipeline_share.renderPipeline(device, &.{
        .label = label("light_contact"),
        .layout = layout,
        .vertex = .{ .module = module, .entryPoint = label("vs_probe_contact") },
        .primitive = .{ .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None },
        .multisample = .{ .count = 1, .mask = 0xFFFFFFFF },
        .fragment = &.{ .module = module, .entryPoint = label(entry), .targetCount = 1, .targets = &target },
    });
}

test {
    _ = @import("light_contact_render_tests.zig");
}
