//! The contact shadows' pass (docs/RENDERING.md → "Contact shadows",
//! `shaders/shadow_contact.wgsl`): one triangle over the opaque picture, which it
//! darkens where the scene's own depth shows something close by between a surface
//! and a light. Made the first time a scene asks (`Environment.contact_shadows`).
//! A picture with light in it still is multiplied where it is. One that is tone
//! mapped as it is drawn has to be read for that, which a window's cannot be: its
//! opaque part is drawn into a texture here, and goes from there to its target.
const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const Rays = @import("../environment/air.zig").Rays;
const forward = @import("forward_pipeline.zig");
const kept_gather = @import("kept_gather.zig");
const passes = @import("passes.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const pipeline_share = @import("pipeline_share.zig");
const post_pipeline = @import("post_pipeline.zig");
const submit = @import("submit.zig");
const sun_asks = @import("sun_asks.zig");

const label = kept_gather.label;
pub const source = forward.alone_shader_src ++ @embedFile("../shaders/contact_view.wgsl") ++ @embedFile("../shaders/shadow_contact.wgsl");

/// Metres a shadow reaches at most.
pub const longest: f32 = 5;

/// `ContactFrame` in the shader, field for field.
pub const Frame = extern struct {
    /// The camera turned as it is and standing at zero (`skyProjection`).
    view_proj: [16]f32,
    rays: Rays,
    /// What a depth is made of (the projection's `[2][2]` and `[3][2]`), and how far
    /// a shadow reaches. For a shade (`light_picture.zig`) a texel's width in pixels, and
    /// how far that reaches.
    depths: [4]f32,
    /// The target's size in pixels.
    screen: [4]f32,

    /// Of a picture `width` x `height` that `view` has drawn.
    pub fn of(view: *const ContactPass.View, width: u32, height: u32) Frame {
        const turned = env_uniforms.skyProjection(view.view, view.projection);
        const eye: [4]f32 = view.eye;
        const forward_axis: [4]f32 = view.forward;
        // From zero as well: only the lights and the maps ask where the camera is.
        var rays = Rays.of(turned, .{ 0, 0, 0 }, forward_axis[0..3].*);
        rays.eye[0..3].* = eye[0..3].*;
        return .{
            .view_proj = math.matToColMajor(turned),
            .rays = rays,
            .depths = .{ view.projection[2][2], view.projection[3][2], view.reach, 0 },
            .screen = .{ @floatFromInt(width), @floatFromInt(height), 0, 0 },
        };
    }
};

/// How far `Environment.contact_shadows` reaches, whatever a file says; 0 is off.
pub fn reachOf(asked: f32) f32 {
    if (!(asked > 0)) return 0;
    return @min(asked, longest);
}

/// The opaque picture, tone mapped, before its contact shadows.
const Picture = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    width: u32,
    height: u32,

    /// ⚠ Destroy AND release (docs/RENDERING.md → "Traps").
    fn deinit(self: *Picture) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureDestroy(self.texture);
        wgpu.wgpuTextureRelease(self.texture);
        self.* = undefined;
    }
};

/// All that one of its pipelines is made from (`gpu/pipeline_builder.zig`).
pub const Recipe = struct {
    device: wgpu.WGPUDevice,
    scene: wgpu.WGPUBindGroupLayout,
    layout: wgpu.WGPUBindGroupLayout,
    format: wgpu.WGPUTextureFormat,
    hdr: bool,
    /// For frames with light probes (`ForwardPipeline.probes`).
    probes: bool,
    suns: sun_asks.Suns,

    pub fn make(self: *const Recipe) wgpu.WGPURenderPipeline {
        const module = forward.createLitShader(self.device, "contact_shadows", source, self.suns);
        defer pipeline_share.releaseShaderModule(module);
        const groups = [_]wgpu.WGPUBindGroupLayout{ self.scene, self.layout };
        const layout = pipeline_share.pipelineLayout(self.device, &.{ .label = label("contact_shadows"), .bindGroupLayoutCount = groups.len, .bindGroupLayouts = &groups });
        defer pipeline_share.releasePipelineLayout(layout);
        return pipelineFor(self.device, module, layout, self.format, self.hdr, self.probes);
    }
};

pub const ContactPass = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// For the picture as it is shown, and for one with light in it still.
    layouts: [2]wgpu.WGPUBindGroupLayout,
    /// The same two, and again for a hard sun alone (`sun_asks.Suns`), first for frames
    /// without light probes, then for those with them (docs/RENDERING.md → "Bounced light").
    pipelines: [2]std.EnumArray(sun_asks.Suns, [2]pipeline_builder.Slot) = @splat(.initFill(@splat(.{}))),
    buffer: wgpu.WGPUBuffer,
    color_format: wgpu.WGPUTextureFormat,
    picture: ?Picture = null,

    pub const View = struct {
        view: math.Mat,
        projection: math.Mat,
        eye: math.Vec,
        forward: math.Vec,
        reach: f32,
    };

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, color_format: wgpu.WGPUTextureFormat) ContactPass {
        var entries: [3]wgpu.WGPUBindGroupLayoutEntry = @splat(std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry));
        entries[0].binding = 8;
        entries[0].visibility = wgpu.WGPUShaderStage_Fragment;
        entries[0].texture = .{ .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2D };
        entries[1].binding = 9;
        entries[1].visibility = wgpu.WGPUShaderStage_Fragment;
        entries[1].buffer = .{ .type = wgpu.WGPUBufferBindingType_Uniform, .minBindingSize = @sizeOf(Frame) };
        entries[2].binding = 10;
        entries[2].visibility = wgpu.WGPUShaderStage_Fragment;
        entries[2].texture = .{ .sampleType = wgpu.WGPUTextureSampleType_UnfilterableFloat, .viewDimension = wgpu.WGPUTextureViewDimension_2D };
        var layouts: [2]wgpu.WGPUBindGroupLayout = undefined;
        for (&layouts, [_]usize{ 3, 2 }) |*layout, count| {
            layout.* = pipeline_share.bindGroupLayout(device, &.{ .label = label("contact_shadows"), .entryCount = count, .entries = &entries });
        }
        return .{
            .device = device,
            .queue = queue,
            .layouts = layouts,
            .color_format = color_format,
            .buffer = wgpu.wgpuDeviceCreateBuffer(device, &.{ .label = label("contact_shadows"), .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .size = @sizeOf(Frame) }),
        };
    }

    pub fn deinit(self: *ContactPass) void {
        for (&self.pipelines) |*lights| for (&lights.values) |*kinds| for (kinds) |*slot| slot.release();
        for (self.layouts) |layout| pipeline_share.releaseBindGroupLayout(layout);
        self.letGo();
        wgpu.wgpuBufferRelease(self.buffer);
        self.* = undefined;
    }

    /// The pipeline that `owner`'s next picture goes through, made the first time such
    /// a picture asks; the other kind with it, where that is quick.
    pub fn ensure(self: *ContactPass, owner: *forward.ForwardPipeline, hdr: bool) wgpu.WGPURenderPipeline {
        if (!owner.sparing) _ = self.ensureKind(owner, !hdr);
        return self.ensureKind(owner, hdr);
    }

    fn ensureKind(self: *ContactPass, owner: *forward.ForwardPipeline, hdr: bool) wgpu.WGPURenderPipeline {
        const which = @intFromBool(hdr);
        const suns: sun_asks.Suns = if (owner.hardSunOnly()) .hard else .both;
        const lights = &self.pipelines[@intFromBool(owner.probes)];
        const own = &lights.getPtr(suns)[which];
        const other = &lights.getPtr(if (suns == .hard) .both else .hard)[which];
        return owner.eitherOf(own, other, suns == .both, .{ .contact = .{
            .device = self.device,
            .scene = owner.scene_bind_group_layout,
            .layout = self.layouts[which],
            .format = if (hdr) post_pipeline.hdr_format else self.color_format,
            .hdr = hdr,
            .probes = owner.probes,
            .suns = suns,
        } });
    }

    /// Where the opaque part of a tone-mapped frame is drawn for `render` to read.
    pub fn pictureView(self: *ContactPass, width: u32, height: u32) wgpu.WGPUTextureView {
        if (self.picture) |*held| {
            if (held.width == width and held.height == height) return held.view;
            self.letGo();
        }
        const texture = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = label("contact_picture"),
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = self.color_format,
            .mipLevelCount = 1,
            .sampleCount = 1,
        });
        self.picture = .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null), .width = width, .height = height };
        return self.picture.?.view;
    }

    /// Give the picture's memory back: the frame has no use for it.
    pub fn letGo(self: *ContactPass) void {
        if (self.picture) |*held| held.deinit();
        self.picture = null;
    }

    /// Darken `target` by what `depth_view`, its own opaque depth, shows. Without
    /// `hdr` it gets what is in `pictureView`, darkened.
    pub fn render(self: *ContactPass, owner: *forward.ForwardPipeline, target: wgpu.WGPUTextureView, view: *const View, width: u32, height: u32, hdr: bool) void {
        const pipeline = self.ensure(owner, hdr);
        const frame = Frame.of(view, width, height);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.buffer, 0, &frame, @sizeOf(Frame));
        const entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .binding = 8, .textureView = owner.depth_view },
            .{ .binding = 9, .buffer = self.buffer, .offset = 0, .size = @sizeOf(Frame) },
            .{ .binding = 10, .textureView = if (hdr) null else self.picture.?.view },
        };
        const which = @intFromBool(hdr);
        const group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .label = label("contact_shadows"), .layout = self.layouts[which], .entryCount = if (hdr) 2 else 3, .entries = &entries });
        defer wgpu.wgpuBindGroupRelease(group);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .label = label("contact_shadows") });
        const attachment = wgpu.WGPURenderPassColorAttachment{
            .view = target,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .loadOp = if (hdr) wgpu.WGPULoadOp_Load else wgpu.WGPULoadOp_Clear,
            .storeOp = wgpu.WGPUStoreOp_Store,
        };
        const pass = passes.beginRender(encoder, &.{ .label = label("contact_shadows"), .colorAttachmentCount = 1, .colorAttachments = &attachment });
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, owner.scene_bind_group, 0, null);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, group, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        passes.endRender(pass);
        submit.submitEncoder(self.queue, encoder, "contact_shadows");
    }
};

fn pipelineFor(device: wgpu.WGPUDevice, module: wgpu.WGPUShaderModule, layout: wgpu.WGPUPipelineLayout, format: wgpu.WGPUTextureFormat, hdr: bool, probes: bool) wgpu.WGPURenderPipeline {
    // What is there times what is written; its alpha stays.
    const blend = wgpu.WGPUBlendState{
        .color = .{ .srcFactor = wgpu.WGPUBlendFactor_Dst, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
        .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_Zero, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
    };
    const target = wgpu.WGPUColorTargetState{ .format = format, .blend = if (hdr) &blend else null, .writeMask = wgpu.WGPUColorWriteMask_All };
    const constants = forward.probeConstants(probes, false);
    return pipeline_share.renderPipeline(device, &.{
        .label = label("contact_shadows"),
        .layout = layout,
        .vertex = .{ .module = module, .entryPoint = label("vs_contact") },
        .primitive = .{ .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None },
        .multisample = .{ .count = 1, .mask = 0xFFFFFFFF },
        .fragment = &.{ .module = module, .entryPoint = label(if (hdr) "fs_contact_hdr" else "fs_contact"), .constantCount = constants.len, .constants = &constants, .targetCount = 1, .targets = &target },
    });
}

test {
    _ = @import("shadow_contact_render_tests.zig");
}
