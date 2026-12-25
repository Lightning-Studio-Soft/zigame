//! The soft shade under what touches the ground (docs/RENDERING.md → "Bounced light",
//! `shaders/light_contact.wgsl`): the light probes stand a step apart, so the last of the
//! light under a wheel is taken away here, by the picture's own depth, and only of the light
//! that has bounced. Made the first time a picture with bounced light is drawn. As the contact
//! shadows (`shadow_contact.zig`) do, a picture with light in it still is multiplied where it
//! is, and one that is tone mapped as it is drawn goes through a texture here.
const std = @import("std");
const wgpu = @import("wgpu");
const forward = @import("forward_pipeline.zig");
const kept_gather = @import("kept_gather.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const post_pipeline = @import("post_pipeline.zig");
const shadow_contact = @import("shadow_contact.zig");
const submit = @import("submit.zig");

const label = kept_gather.label;
const source = @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/contact_view.wgsl") ++ @embedFile("../shaders/light_contact.wgsl");
const openness_format = wgpu.WGPUTextureFormat_RG16Float;

/// A texture of a picture's size, or half of it.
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
    color_format: wgpu.WGPUTextureFormat,
    buffer: wgpu.WGPUBuffer,
    /// Of the depth and the camera, with the openness, and with the picture as well.
    layouts: [3]wgpu.WGPUBindGroupLayout,
    /// How free every fourth pixel is, on the ways it looks itself and with those around it.
    open: wgpu.WGPURenderPipeline,
    spread: wgpu.WGPURenderPipeline,
    /// The two draws of a picture with light in it still.
    lessens: ?[2]wgpu.WGPURenderPipeline = null,
    /// The one of a picture that is tone mapped already.
    shows: ?wgpu.WGPURenderPipeline = null,
    openness: [2]?Held = .{ null, null },
    /// The opaque picture, tone mapped, before its shade.
    picture: ?Held = null,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, color_format: wgpu.WGPUTextureFormat) LightContact {
        var entries: [4]wgpu.WGPUBindGroupLayoutEntry = @splat(std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry));
        for (&entries, 0..) |*entry, binding| {
            entry.binding = @intCast(binding);
            entry.visibility = wgpu.WGPUShaderStage_Fragment;
        }
        entries[0].texture = .{ .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2D };
        entries[1].buffer = .{ .type = wgpu.WGPUBufferBindingType_Uniform, .minBindingSize = @sizeOf(shadow_contact.Frame) };
        for (entries[2..]) |*entry| entry.texture = .{ .sampleType = wgpu.WGPUTextureSampleType_UnfilterableFloat, .viewDimension = wgpu.WGPUTextureViewDimension_2D };
        var layouts: [3]wgpu.WGPUBindGroupLayout = undefined;
        for (&layouts, 2..) |*layout, count| {
            layout.* = pipeline_share.bindGroupLayout(device, &.{ .label = label("light_contact"), .entryCount = count, .entries = &entries });
        }
        return .{
            .device = device,
            .queue = queue,
            .color_format = color_format,
            .buffer = wgpu.wgpuDeviceCreateBuffer(device, &.{ .label = label("light_contact"), .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .size = @sizeOf(shadow_contact.Frame) }),
            .layouts = layouts,
            .open = makePipeline(device, layouts[0], openness_format, "fs_probe_open", null, wgpu.WGPUColorWriteMask_All),
            .spread = makePipeline(device, layouts[1], openness_format, "fs_probe_spread", null, wgpu.WGPUColorWriteMask_All),
        };
    }

    /// Make what `render` draws with for a picture with light in it still (`hdr`), or for
    /// one that is tone mapped already, unless it is there.
    pub fn ensure(self: *LightContact, hdr: bool) void {
        if (!hdr) {
            if (self.shows == null) self.shows = makePipeline(self.device, self.layouts[2], self.color_format, "fs_probe_shown", null, wgpu.WGPUColorWriteMask_All);
            return;
        }
        if (self.lessens != null) return;
        // What is there is kept, but for its alpha: `new + there * (1 - new)`.
        const left = wgpu.WGPUBlendState{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_Zero, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
        };
        // It is multiplied by its alpha, which is 1 again.
        const lessened = wgpu.WGPUBlendState{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_Zero, .dstFactor = wgpu.WGPUBlendFactor_DstAlpha, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
        };
        self.lessens = .{
            makePipeline(self.device, self.layouts[1], post_pipeline.hdr_format, "fs_probe_left", &left, wgpu.WGPUColorWriteMask_Alpha),
            makePipeline(self.device, self.layouts[1], post_pipeline.hdr_format, "fs_probe_lessens", &lessened, wgpu.WGPUColorWriteMask_All),
        };
    }

    pub fn deinit(self: *LightContact) void {
        pipeline_share.releaseRenderPipeline(self.open);
        pipeline_share.releaseRenderPipeline(self.spread);
        if (self.lessens) |made| for (made) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        if (self.shows) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        for (self.layouts) |layout| pipeline_share.releaseBindGroupLayout(layout);
        self.letGo();
        wgpu.wgpuBufferRelease(self.buffer);
        self.* = undefined;
    }

    /// Where the opaque part of a tone-mapped frame is drawn for `render` to read.
    pub fn pictureView(self: *LightContact, width: u32, height: u32) wgpu.WGPUTextureView {
        return Held.ensure(&self.picture, self.device, "light_contact_picture", self.color_format, width, height);
    }

    /// Give the pictures' memory back: the frame has no use for them.
    pub fn letGo(self: *LightContact) void {
        for (&self.openness) |*held| Held.drop(held);
        Held.drop(&self.picture);
    }

    /// The same of the picture alone, which one with light in it still doesn't need.
    pub fn dropPicture(self: *LightContact) void {
        Held.drop(&self.picture);
    }

    /// Lessen the light in `target` that has bounced where `depth_view`, the picture's own
    /// opaque depth, shows something within `reach` metres: about the finest probes' step, for
    /// what is larger they know themselves. Without `hdr` it gets what is in `pictureView`. After
    /// `ensure` for the same `hdr`.
    pub fn render(self: *LightContact, target: wgpu.WGPUTextureView, depth_view: wgpu.WGPUTextureView, view: *const shadow_contact.ContactPass.View, reach: f32, width: u32, height: u32, hdr: bool) void {
        var frame = shadow_contact.Frame.of(view, width, height);
        frame.depths[3] = reach;
        wgpu.wgpuQueueWriteBuffer(self.queue, self.buffer, 0, &frame, @sizeOf(shadow_contact.Frame));
        var openness: [2]wgpu.WGPUTextureView = undefined;
        for (&openness, &self.openness) |*known, *held| known.* = Held.ensure(held, self.device, "light_contact_open", openness_format, (width + 1) / 2, (height + 1) / 2);
        var entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .binding = 0, .textureView = depth_view },
            .{ .binding = 1, .buffer = self.buffer, .offset = 0, .size = @sizeOf(shadow_contact.Frame) },
            .{ .binding = 2, .textureView = openness[0] },
            .{ .binding = 3, .textureView = if (hdr) null else self.picture.?.view },
        };
        const looks = self.bind(0, &entries);
        defer wgpu.wgpuBindGroupRelease(looks);
        const spreads = self.bind(1, &entries);
        defer wgpu.wgpuBindGroupRelease(spreads);
        entries[2].textureView = openness[1];
        const group = self.bind(if (hdr) 1 else 2, &entries);
        defer wgpu.wgpuBindGroupRelease(group);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .label = label("light_contact") });
        draw(encoder, openness[0], wgpu.WGPULoadOp_Clear, looks, &.{self.open});
        draw(encoder, openness[1], wgpu.WGPULoadOp_Clear, spreads, &.{self.spread});
        if (hdr) draw(encoder, target, wgpu.WGPULoadOp_Load, group, &self.lessens.?) else draw(encoder, target, wgpu.WGPULoadOp_Clear, group, &.{self.shows.?});
        submit.submitEncoder(self.queue, encoder, "light_contact");
    }

    /// The first two of `entries`, and one more for each layout after the first. Released by
    /// the caller.
    fn bind(self: *const LightContact, which: usize, entries: *const [4]wgpu.WGPUBindGroupEntry) wgpu.WGPUBindGroup {
        return wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .label = label("light_contact"), .layout = self.layouts[which], .entryCount = which + 2, .entries = entries });
    }

    fn draw(encoder: wgpu.WGPUCommandEncoder, target: wgpu.WGPUTextureView, load: wgpu.WGPULoadOp, group: wgpu.WGPUBindGroup, pipelines: []const wgpu.WGPURenderPipeline) void {
        const attachment = wgpu.WGPURenderPassColorAttachment{
            .view = target,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .loadOp = load,
            .storeOp = wgpu.WGPUStoreOp_Store,
        };
        const pass = passes.beginRender(encoder, &.{ .label = label("light_contact"), .colorAttachmentCount = 1, .colorAttachments = &attachment });
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        for (pipelines) |pipeline| {
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
            wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        }
        passes.endRender(pass);
    }
};

fn makePipeline(device: wgpu.WGPUDevice, group_layout: wgpu.WGPUBindGroupLayout, format: wgpu.WGPUTextureFormat, entry: []const u8, blend: ?*const wgpu.WGPUBlendState, writes: wgpu.WGPUColorWriteMask) wgpu.WGPURenderPipeline {
    const module = forward.createShaderModule(device, "light_contact", source);
    defer pipeline_share.releaseShaderModule(module);
    const layout = pipeline_share.pipelineLayout(device, &.{ .label = label("light_contact"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &group_layout });
    defer pipeline_share.releasePipelineLayout(layout);
    const target = wgpu.WGPUColorTargetState{ .format = format, .blend = blend, .writeMask = writes };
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
