//! The sprite/tilemap billboard pass (docs/RENDERING.md → "Sprites and
//! tilemaps"): alpha-blended textured quads, one instance per live `Sprite`
//! or non-empty `Tilemap` cell, drawn after opaque meshes and before
//! particles, depth-tested against the 3D scene but never writing depth, and
//! never appearing in any shadow pass — the exact same shape as
//! `particle_pipeline.zig`, with two differences: sprites are not always
//! camera-facing (`SpriteInstance.center.w` picks per-instance), and there is
//! only one blend variant (no additive glow mode for 2D art).
//!
//! Reuses `ForwardPipeline`'s group-0 (`scene_bind_group`, only `view_proj`/
//! `camera_pos` read) and group-1 (`material_bind_group_layout`) exactly like
//! particles do, so a sprite's texture goes through the same
//! `AssetCache.materialGroup` memoization — no new caching code here. The
//! "no texture" default (`Sprite.texture` empty) is not baked into this
//! pipeline the way the particle pass bakes its dot: leaving
//! `MaterialMaps.base_color` null already falls back to the pipeline's
//! existing 1×1 white (`ForwardPipeline.white_texture`), which is exactly a
//! plain white quad tinted by `Sprite.color`.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const gpu_types = @import("gpu_types.zig");

const SpriteInstance = gpu_types.SpriteInstance;

/// Point lights the sprite pass reads per frame (docs/RENDERING.md → "2D
/// lighting"): the nearest to the camera when a scene has more.
pub const max_lights_2d = 16;

/// One point `Light2D` as the shader reads it. 48 bytes.
pub const Light2DGpu = extern struct {
    /// `.xyz` world position, `.w` radius in metres.
    position_radius: [4]f32 = .{ 0, 0, 0, 1 },
    /// `.rgb` linear colour, `.w` intensity.
    color_intensity: [4]f32 = .{ 0, 0, 0, 0 },
    /// `.x` falloff exponent, `.y` height above the sprite plane.
    params: [4]f32 = .{ 1, 0, 0, 0 },
};

/// The sprite pass's 2D lights (group 2): `Lights2D` in `shaders/sprites.wgsl`.
/// All zero — `header.x` 0 — means the scene has no `Light2D`, and every
/// sprite draws exactly as it did before 2D lighting existed. 800 bytes.
pub const Lights2D = extern struct {
    /// `.x` 1 when the scene has any `Light2D`, `.y` how many point lights follow.
    header: [4]f32 = .{ 0, 0, 0, 0 },
    /// `.rgb` the sum of every ambient light (colour x intensity).
    ambient: [4]f32 = .{ 0, 0, 0, 0 },
    lights: [max_lights_2d]Light2DGpu = @splat(.{}),
};

comptime {
    std.debug.assert(@sizeOf(Light2DGpu) == 48);
    std.debug.assert(@sizeOf(Lights2D) == 32 + max_lights_2d * 48);
}

/// One instanced draw: a contiguous run of `instance_count` sprites/tiles
/// (already sorted by layer, then y, by `gpu/world_renderer.zig`) starting at
/// `instance_offset` in the shared instance buffer, all sampling
/// `material_bind_group`.
pub const DrawCommand = struct {
    instance_offset: u32,
    instance_count: u32,
    material_bind_group: wgpu.WGPUBindGroup,
};

pub const SpritePipeline = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    pipeline: wgpu.WGPURenderPipeline,
    /// HDR twin of `pipeline` (docs/RENDERING.md → "Post-processing"): the
    /// same shader module's `fs_main_hdr` entry point (no gamma encode),
    /// targeting the post-processing intermediate's format instead of
    /// `color_format`. Built unconditionally at init so `render` never
    /// creates a pipeline mid-frame; selected only while a camera's
    /// `PostProcess` is active.
    pipeline_hdr: wgpu.WGPURenderPipeline,
    /// Group 2: the frame's 2D lights (`Lights2D`), rewritten every frame by
    /// `uploadLights` — all zero for a scene without a `Light2D`.
    lights_layout: wgpu.WGPUBindGroupLayout,
    lights_buffer: wgpu.WGPUBuffer,
    lights_group: wgpu.WGPUBindGroup,

    pub fn init(
        device: wgpu.WGPUDevice,
        queue: wgpu.WGPUQueue,
        color_format: wgpu.WGPUTextureFormat,
        hdr_format: wgpu.WGPUTextureFormat,
        scene_bind_group_layout: wgpu.WGPUBindGroupLayout,
        material_bind_group_layout: wgpu.WGPUBindGroupLayout,
    ) SpritePipeline {
        // `environment.wgsl` + `tonemap.wgsl` for the fog (docs/RENDERING.md →
        // "Environment"): a sprite fades into the same fog colour a mesh does.
        const shader_src = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/sprites.wgsl");
        const shader = createShaderModule(device, "sprite_shader", shader_src);
        defer pipeline_share.releaseShaderModule(shader);

        var lights_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
        lights_entry.binding = 0;
        lights_entry.visibility = wgpu.WGPUShaderStage_Fragment;
        lights_entry.buffer = .{ .type = wgpu.WGPUBufferBindingType_Uniform, .minBindingSize = @sizeOf(Lights2D) };
        const lights_layout = pipeline_share.bindGroupLayout(device, &.{ .entryCount = 1, .entries = &lights_entry });
        const lights_buffer = createBuffer(device, "sprite_lights", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(Lights2D));
        const unlit = Lights2D{};
        wgpu.wgpuQueueWriteBuffer(queue, lights_buffer, 0, &unlit, @sizeOf(Lights2D));
        const lights_bind_entry = wgpu.WGPUBindGroupEntry{ .binding = 0, .buffer = lights_buffer, .offset = 0, .size = @sizeOf(Lights2D) };
        const lights_group = wgpu.wgpuDeviceCreateBindGroup(device, &.{ .layout = lights_layout, .entryCount = 1, .entries = &lights_bind_entry });

        const bind_group_layouts = [_]wgpu.WGPUBindGroupLayout{ scene_bind_group_layout, material_bind_group_layout, lights_layout };
        const pl_desc = wgpu.WGPUPipelineLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "sprite_pl", .length = 9 },
            .bindGroupLayoutCount = bind_group_layouts.len,
            .bindGroupLayouts = &bind_group_layouts,
        };
        const pipeline_layout = pipeline_share.pipelineLayout(device, &pl_desc);
        defer pipeline_share.releasePipelineLayout(pipeline_layout);

        const pipeline = createPipeline(device, shader, pipeline_layout, color_format, "fs_main");
        const pipeline_hdr = createPipeline(device, shader, pipeline_layout, hdr_format, "fs_main_hdr");

        return .{
            .device = device,
            .queue = queue,
            .pipeline = pipeline,
            .pipeline_hdr = pipeline_hdr,
            .lights_layout = lights_layout,
            .lights_buffer = lights_buffer,
            .lights_group = lights_group,
        };
    }

    pub fn deinit(self: *SpritePipeline) void {
        pipeline_share.releaseRenderPipeline(self.pipeline);
        pipeline_share.releaseRenderPipeline(self.pipeline_hdr);
        wgpu.wgpuBindGroupRelease(self.lights_group);
        wgpu.wgpuBufferRelease(self.lights_buffer);
        pipeline_share.releaseBindGroupLayout(self.lights_layout);
    }

    /// This frame's 2D lights (docs/RENDERING.md → "2D lighting"); a
    /// default `Lights2D` for a scene without any.
    pub fn uploadLights(self: *const SpritePipeline, lights: *const Lights2D) void {
        wgpu.wgpuQueueWriteBuffer(self.queue, self.lights_buffer, 0, lights, @sizeOf(Lights2D));
    }

    /// A fresh instance buffer for `capacity` sprites/tiles. Caller owns it
    /// (`gpu/world_renderer.zig` grows/replaces it like the other instance
    /// buffers, 2× on demand).
    pub fn createInstanceBuffer(self: *const SpritePipeline, capacity: u32) wgpu.WGPUBuffer {
        return createBuffer(self.device, "sprite_instances", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst, @as(u64, capacity) * @sizeOf(SpriteInstance));
    }

    pub fn uploadInstances(self: *const SpritePipeline, buffer: wgpu.WGPUBuffer, instances: []const SpriteInstance) void {
        const bytes: []const u8 = @as([*]const u8, @ptrCast(instances.ptr))[0 .. instances.len * @sizeOf(SpriteInstance)];
        wgpu.wgpuQueueWriteBuffer(self.queue, buffer, 0, bytes.ptr, bytes.len);
    }

    /// One pass over `target_view`, loading (never clearing) both the colour
    /// target and `depth_view` — the opaque pass already filled them this
    /// frame — and never writing depth. `scene_bind_group` is
    /// `ForwardPipeline.scene_bind_group`, already current for this frame's
    /// camera. A no-op with zero draws (no encoder is even created).
    ///
    /// `hdr` selects `pipeline_hdr` (linear, un-gamma-encoded output into
    /// `target_view`, which must then be `gpu/post_pipeline.hdr_format`)
    /// instead of `pipeline` — set by `WorldRenderer.render` only while a
    /// camera's `PostProcess` is active (docs/RENDERING.md → "Post-processing").
    pub fn render(
        self: *const SpritePipeline,
        scene_bind_group: wgpu.WGPUBindGroup,
        target_view: wgpu.WGPUTextureView,
        depth_view: wgpu.WGPUTextureView,
        instance_buffer: wgpu.WGPUBuffer,
        draws: []const DrawCommand,
        hdr: bool,
    ) void {
        if (draws.len == 0) return;
        const encoder_desc = wgpu.WGPUCommandEncoderDescriptor{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "sprites", .length = 7 } };
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &encoder_desc);

        const color_attachment = wgpu.WGPURenderPassColorAttachment{
            .view = target_view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        // A read-only attachment must declare no load/store op at all (see
        // `gpu/particle_pipeline.zig`'s identical comment and
        // docs/RENDERING.md → "Traps"): the pass only *tests* against the
        // opaque scene's depth, it never touches it.
        const depth_attachment = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = depth_view,
            .depthLoadOp = wgpu.WGPULoadOp_Undefined,
            .depthStoreOp = wgpu.WGPUStoreOp_Undefined,
            .depthClearValue = 1.0,
            .depthReadOnly = @intFromBool(true),
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilClearValue = 0,
            .stencilReadOnly = @intFromBool(true),
        };
        const desc = wgpu.WGPURenderPassDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "sprites", .length = 7 },
            .colorAttachmentCount = 1,
            .colorAttachments = &color_attachment,
            .depthStencilAttachment = &depth_attachment,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        };
        const pass = passes.beginRender(encoder, &desc);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, scene_bind_group, 0, null);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, self.lights_group, 0, null);
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, if (hdr) self.pipeline_hdr else self.pipeline);

        for (draws) |draw| {
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, draw.material_bind_group, 0, null);
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(
                pass,
                0,
                instance_buffer,
                @as(u64, draw.instance_offset) * @sizeOf(SpriteInstance),
                @as(u64, draw.instance_count) * @sizeOf(SpriteInstance),
            );
            wgpu.wgpuRenderPassEncoderDraw(pass, 4, draw.instance_count, 0, 0);
        }

        passes.endRender(pass);

        const cmd_desc = wgpu.WGPUCommandBufferDescriptor{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "sprites", .length = 7 } };
        const cmd_buf = wgpu.wgpuCommandEncoderFinish(encoder, &cmd_desc);
        wgpu.wgpuQueueSubmit(self.queue, 1, &cmd_buf);
        wgpu.wgpuCommandBufferRelease(cmd_buf);
        wgpu.wgpuCommandEncoderRelease(encoder);
    }
};

fn createPipeline(
    device: wgpu.WGPUDevice,
    shader: wgpu.WGPUShaderModule,
    layout: wgpu.WGPUPipelineLayout,
    color_format: wgpu.WGPUTextureFormat,
    fragment_entry: []const u8,
) wgpu.WGPURenderPipeline {
    const instance_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 0, .shaderLocation = 0 }, // center
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 1 }, // right
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 32, .shaderLocation = 2 }, // up
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 48, .shaderLocation = 3 }, // uv_rect
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 64, .shaderLocation = 4 }, // color
    };
    const vertex_layout = wgpu.WGPUVertexBufferLayout{
        .arrayStride = @sizeOf(SpriteInstance),
        .stepMode = wgpu.WGPUVertexStepMode_Instance,
        .attributeCount = instance_attrs.len,
        .attributes = &instance_attrs,
    };

    // Standard translucency; the caller sorts draws by layer then y.
    const blend_state = wgpu.WGPUBlendState{
        .color = .{ .srcFactor = wgpu.WGPUBlendFactor_SrcAlpha, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
        .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
    };
    const color_target = wgpu.WGPUColorTargetState{
        .nextInChain = null,
        .format = color_format,
        .blend = &blend_state,
        .writeMask = wgpu.WGPUColorWriteMask_All,
    };

    // Depth-tested against the opaque scene, never written — several
    // overlapping sprites never occlude one another via depth, only via the
    // blend itself plus the caller's layer/y sort.
    const depth_stencil = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .depthWriteEnabled = @intFromBool(false),
        .depthCompare = wgpu.WGPUCompareFunction_Less,
        .stencilFront = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilBack = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };

    const pipeline_desc = wgpu.WGPURenderPipelineDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "sprites", .length = 7 },
        .layout = layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = wgpu.WGPUStringView{ .data = "vs_main", .length = 7 },
            .constantCount = 0,
            .constants = null,
            .bufferCount = 1,
            .buffers = &vertex_layout,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleStrip,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            // Both sides draw: a non-billboard sprite rotated to face away
            // from the camera should still show its (mirrored) art rather
            // than vanish, and a billboard is camera-facing by construction.
            .cullMode = wgpu.WGPUCullMode_None,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = &depth_stencil,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{
            .nextInChain = null,
            .module = shader,
            .entryPoint = wgpu.WGPUStringView{ .data = fragment_entry.ptr, .length = fragment_entry.len },
            .constantCount = 0,
            .constants = null,
            .targetCount = 1,
            .targets = &color_target,
        },
    };
    return pipeline_share.renderPipeline(device, &pipeline_desc);
}

fn createShaderModule(device: wgpu.WGPUDevice, label: []const u8, source: []const u8) wgpu.WGPUShaderModule {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = wgpu.WGPUStringView{ .data = source.ptr, .length = source.len },
    };
    const desc = wgpu.WGPUShaderModuleDescriptor{
        .nextInChain = @ptrCast(&wgsl),
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
    };
    return pipeline_share.shaderModule(device, &desc);
}

fn createBuffer(device: wgpu.WGPUDevice, label: []const u8, usage: u32, size: u64) wgpu.WGPUBuffer {
    const desc = wgpu.WGPUBufferDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .usage = usage,
        .size = @max(size, @sizeOf(SpriteInstance)), // never a zero-size buffer (also the 2D lights' 800)
        .mappedAtCreation = @intFromBool(false),
    };
    return wgpu.wgpuDeviceCreateBuffer(device, &desc);
}

test {
    _ = @import("sprite_pipeline_tests.zig");
}
