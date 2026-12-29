//! The decal pass (docs/RENDERING.md → "Decals"): after the opaque pass and
//! before any translucent draw, every `Decal`'s box is drawn back faces only
//! and each pixel it covers is projected into the box from the opaque pass's
//! depth (`shaders/decals.wgsl`; `shaders/decals_lit.wgsl` for one the light
//! falls on). There is no depth attachment — the scene depth is READ, as a
//! texture — so a decal never changes what the depth test does for the draws
//! after it.
//!
//! Group 0 is `ForwardPipeline.scene_bind_group` (the camera, the
//! Environment's fog, the lights and shadows of a lit one) or a reflection
//! probe's, group 1 its material layout (the pictures go through
//! `AssetCache.nearGroup` like a mesh's), group 2 this pass's own: the scene
//! depth view, a uniform with the inverse view-projection, and what the
//! surfaces under the decals are (`gpu/decal_surface.zig`) or one empty texel.
//! Two blend modes — `alpha` paints, `multiply` darkens — each with an HDR twin
//! for the post-processing intermediate. The four of an unlit decal are built
//! at init, the others when a frame first needs one.
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const forward = @import("forward_pipeline.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const math = @import("../math/vec.zig");

/// One decal, per instance: its box (the entity's world matrix times
/// `Decal.size`) and that box's inverse, both column-major as WGSL reads
/// them, and what it looks like. 208 bytes; an unlit one reads the first 160.
pub const DecalInstance = extern struct {
    model_c0: [4]f32,
    model_c1: [4]f32,
    model_c2: [4]f32,
    model_c3: [4]f32,
    inverse_c0: [4]f32,
    inverse_c1: [4]f32,
    inverse_c2: [4]f32,
    inverse_c3: [4]f32,
    /// Straight RGBA 0..1, linear.
    color: [4]f32,
    /// `.x` normal fade 0..1; `.y` and `.z` the first and the last of the
    /// receivers it lies on (`gpu/world_decals.zig`), 0 for anyone; `.w` what
    /// a lit one has and is (`Has`).
    params: [4]f32,
    /// A lit one's metallic, roughness, normal-map strength and occlusion
    /// strength.
    surface: [4]f32 = .{ 0, 1, 0, 0 },
    /// `.rgb` what it emits, `.a` how much of the weather it takes
    /// (`Material.weather`).
    emissive: [4]f32 = @splat(0),
    /// The part of its maps it shows: `.xy` how much of them, `.zw` from where
    /// on.
    uv: [4]f32 = .{ 1, 1, 0, 0 },

    /// `params.w`.
    pub const Has = packed struct(u3) {
        /// A roughness of its own, for one that only tints.
        roughness: bool = false,
        /// An occlusion map that is not the red of the metallic-roughness one.
        occlusion_map: bool = false,
        /// A material no light falls on (`Material.unlit`).
        unlit: bool = false,
    };

    /// The instance for a box placed by the row-vector `box` matrix (zmath's
    /// memory order is what WGSL reads as column-major — `math.matToColMajor`).
    pub fn init(box: math.Mat, inverse: math.Mat, color: math.Vec, normal_fade: f32) DecalInstance {
        return .{
            .model_c0 = box[0],
            .model_c1 = box[1],
            .model_c2 = box[2],
            .model_c3 = box[3],
            .inverse_c0 = inverse[0],
            .inverse_c1 = inverse[1],
            .inverse_c2 = inverse[2],
            .inverse_c3 = inverse[3],
            .color = .{ color[0], color[1], color[2], color[3] },
            .params = .{ normal_fade, 0, 0, 0 },
        };
    }
};

/// The pass's own uniform (`DecalFrame` in the shader). 80 bytes.
pub const FrameUniform = extern struct {
    inv_view_proj: [16]f32,
    /// `.xy` the target's size in pixels.
    screen: [4]f32,
};

comptime {
    std.debug.assert(@sizeOf(DecalInstance) == 208);
    std.debug.assert(@sizeOf(FrameUniform) == 80);
}

/// How a run of decals meets the surface (`components.DecalBlend`, kept as
/// its own type so this file needs nothing from the ECS layer).
pub const Blend = enum(u8) { alpha, multiply };

/// One instanced draw: `instance_count` decals from `instance_offset`, in the
/// order they land, all wearing `material_bind_group` with `blend`.
pub const DrawCommand = struct {
    instance_offset: u32,
    instance_count: u32,
    material_bind_group: wgpu.WGPUBindGroup,
    blend: Blend,
    /// The light falls on them.
    lit: bool = false,
    /// A reflection probe's group 0, for lit ones inside its box; null is the
    /// scene's own.
    scene_bind_group: ?wgpu.WGPUBindGroup = null,
};

/// A view and which making of its texture it is of (never compared by address
/// alone: docs/RENDERING.md → "Traps").
pub const Picture = struct {
    view: wgpu.WGPUTextureView,
    generation: u64,

    fn eql(one: Picture, two: Picture) bool {
        return one.view == two.view and one.generation == two.generation;
    }
};

/// What a frame's decals are drawn into, and what they read.
pub const Frame = struct {
    scene_bind_group: wgpu.WGPUBindGroup,
    target: wgpu.WGPUTextureView,
    width: u32,
    height: u32,
    hdr: bool,
    /// The opaque pass's.
    depth: Picture,
    inv_view_proj: math.Mat,
    /// What the surfaces are, in a frame whose decals have to know.
    surfaces: ?Picture = null,
    /// They have to know, and nothing can say it yet: what draws `surfaces` is
    /// being made. The lit ones stay away until it is.
    surfaces_wait: bool = false,
    /// The light from around is the light probes' (`ForwardPipeline.probes`).
    probes: bool = false,
    /// (`ForwardPipeline.hardSunOnly`)
    hard_sun: bool = false,
};

/// Which pipeline a run goes through.
pub const Variant = packed struct(u6) {
    hdr: bool,
    blend: enum(u1) { alpha, multiply },
    lit: bool = false,
    surfaces: bool = false,
    /// Lit, in a frame with light probes.
    probes: bool = false,
    /// A lit one that draws a hard sun alone (`ForwardPipeline.hardSunOnly`).
    hard_sun: bool = false,

    fn fragmentEntry(self: Variant) []const u8 {
        if (self.lit) return switch (self.blend) {
            .alpha => if (self.hdr) "fs_lit_decal_hdr" else "fs_lit_decal",
            .multiply => if (self.hdr) "fs_tint_decal_hdr" else "fs_tint_decal",
        };
        return switch (self.blend) {
            .alpha => if (self.hdr) "fs_alpha_hdr" else "fs_alpha",
            .multiply => if (self.hdr) "fs_multiply_hdr" else "fs_multiply",
        };
    }
};

/// Vertices of the procedural box: six faces of two triangles.
const box_vertices: u32 = 36;

const box_src = @embedFile("../shaders/decal_box.wgsl");
const plain_src = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ box_src ++ @embedFile("../shaders/decals.wgsl");
/// The main pass's own lights, shadows and ambient.
const lit_src = forward.alone_shader_src ++ box_src ++ @embedFile("../shaders/decals_lit.wgsl");

/// All that one of them is made from (`gpu/pipeline_builder.zig`).
pub const Recipe = struct {
    device: wgpu.WGPUDevice,
    layout: wgpu.WGPUPipelineLayout,
    format: wgpu.WGPUTextureFormat,
    variant: Variant,

    pub fn make(self: *const Recipe) wgpu.WGPURenderPipeline {
        return createPipeline(self.device, self.layout, self.format, self.variant);
    }
};

pub const DecalPipeline = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// `[hdr]`.
    formats: [2]wgpu.WGPUTextureFormat,
    pipelines: [1 << @bitSizeOf(Variant)]pipeline_builder.Slot = @splat(.{}),
    layout: wgpu.WGPUPipelineLayout,
    frame_layout: wgpu.WGPUBindGroupLayout,
    frame_buffer: wgpu.WGPUBuffer,
    /// One empty texel: no surface is known.
    no_surfaces: wgpu.WGPUTexture,
    no_surfaces_view: wgpu.WGPUTextureView,
    /// Group 2, for the depth and the surfaces it was made of.
    frame_group: wgpu.WGPUBindGroup = null,
    bound: [2]Picture = @splat(.{ .view = null, .generation = 0 }),
    instance_buffer: wgpu.WGPUBuffer,
    instance_capacity: u32,

    pub fn init(
        device: wgpu.WGPUDevice,
        queue: wgpu.WGPUQueue,
        color_format: wgpu.WGPUTextureFormat,
        hdr_format: wgpu.WGPUTextureFormat,
        scene_bind_group_layout: wgpu.WGPUBindGroupLayout,
        material_bind_group_layout: wgpu.WGPUBindGroupLayout,
    ) DecalPipeline {
        var entries: [3]wgpu.WGPUBindGroupLayoutEntry = @splat(std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry));
        for (&entries, 0..) |*entry, binding| {
            entry.binding = @intCast(binding);
            entry.visibility = wgpu.WGPUShaderStage_Fragment;
        }
        entries[0].texture = .{ .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2D };
        entries[1].buffer = .{ .type = wgpu.WGPUBufferBindingType_Uniform, .minBindingSize = @sizeOf(FrameUniform) };
        entries[2].texture = .{ .sampleType = wgpu.WGPUTextureSampleType_Uint, .viewDimension = wgpu.WGPUTextureViewDimension_2D };
        const frame_layout = pipeline_share.bindGroupLayout(device, &.{ .entryCount = entries.len, .entries = &entries });

        const layouts = [_]wgpu.WGPUBindGroupLayout{ scene_bind_group_layout, material_bind_group_layout, frame_layout };
        const no_surfaces = wgpu.wgpuDeviceCreateTexture(device, &.{
            .label = .{ .data = "decal_no_surfaces", .length = 17 },
            .usage = wgpu.WGPUTextureUsage_TextureBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = 1, .height = 1, .depthOrArrayLayers = 1 },
            .format = wgpu.WGPUTextureFormat_RG32Uint,
            .mipLevelCount = 1,
            .sampleCount = 1,
        });
        const initial_capacity: u32 = 16;
        var self = DecalPipeline{
            .device = device,
            .queue = queue,
            .formats = .{ color_format, hdr_format },
            .layout = pipeline_share.pipelineLayout(device, &.{
                .label = .{ .data = "decal_pl", .length = 8 },
                .bindGroupLayoutCount = layouts.len,
                .bindGroupLayouts = &layouts,
            }),
            .frame_layout = frame_layout,
            .frame_buffer = createBuffer(device, "decal_frame", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(FrameUniform)),
            .no_surfaces = no_surfaces,
            .no_surfaces_view = wgpu.wgpuTextureCreateView(no_surfaces, null),
            .instance_buffer = createBuffer(device, "decal_instances", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst, @as(u64, initial_capacity) * @sizeOf(DecalInstance)),
            .instance_capacity = initial_capacity,
        };
        for ([_]bool{ false, true }) |hdr| for ([_]Variant{ .{ .hdr = hdr, .blend = .alpha }, .{ .hdr = hdr, .blend = .multiply } }) |variant| {
            self.slotOf(variant).pipeline = self.recipeOf(variant).make();
        };
        return self;
    }

    pub fn deinit(self: *DecalPipeline) void {
        for (&self.pipelines) |*slot| slot.release();
        if (self.frame_group) |group| wgpu.wgpuBindGroupRelease(group);
        pipeline_share.releasePipelineLayout(self.layout);
        pipeline_share.releaseBindGroupLayout(self.frame_layout);
        wgpu.wgpuTextureViewRelease(self.no_surfaces_view);
        wgpu.wgpuTextureRelease(self.no_surfaces);
        wgpu.wgpuBufferRelease(self.frame_buffer);
        wgpu.wgpuBufferRelease(self.instance_buffer);
    }

    /// Draw `draws` over `instances` into the frame's target, projected onto
    /// its depth. A no-op with no draws: no encoder, no pass. What is missing
    /// `builder` makes; a run of lit ones is not drawn until it is there.
    pub fn render(self: *DecalPipeline, builder: *pipeline_builder.Builder, frame: *const Frame, instances: []const DecalInstance, draws: []const DrawCommand) void {
        if (draws.len == 0 or instances.len == 0) return;
        self.ensureCapacity(@intCast(instances.len));
        wgpu.wgpuQueueWriteBuffer(self.queue, self.instance_buffer, 0, instances.ptr, instances.len * @sizeOf(DecalInstance));
        const uniform = FrameUniform{
            .inv_view_proj = math.matToColMajor(frame.inv_view_proj),
            .screen = .{ @floatFromInt(frame.width), @floatFromInt(frame.height), 0, 0 },
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.frame_buffer, 0, &uniform, @sizeOf(FrameUniform));
        self.bind(frame.depth, frame.surfaces orelse .{ .view = self.no_surfaces_view, .generation = 0 });

        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .label = .{ .data = "decals", .length = 6 } });
        const color_attachment = wgpu.WGPURenderPassColorAttachment{
            .view = frame.target,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        const pass = passes.beginRender(encoder, &.{
            .label = .{ .data = "decals", .length = 6 },
            .colorAttachmentCount = 1,
            .colorAttachments = &color_attachment,
        });
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, self.frame_group, 0, null);
        var current: ?wgpu.WGPURenderPipeline = null;
        var current_scene: wgpu.WGPUBindGroup = null;
        for (draws) |draw| {
            const variant = Variant{
                .hdr = frame.hdr,
                .blend = switch (draw.blend) {
                    .alpha => .alpha,
                    .multiply => .multiply,
                },
                .lit = draw.lit,
                .surfaces = frame.surfaces != null or frame.surfaces_wait,
                .probes = draw.lit and frame.probes,
                .hard_sun = draw.lit and frame.hard_sun,
            };
            const wanted = self.askNow(builder, variant);
            const pipeline = (if (frame.surfaces_wait) null else wanted) orelse plain: {
                // One that no light falls on can do without knowing: those are
                // always there.
                if (draw.lit) continue;
                break :plain self.slotOf(.{ .hdr = variant.hdr, .blend = variant.blend }).pipeline;
            };
            if (current != pipeline) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
                current = pipeline;
            }
            const scene = draw.scene_bind_group orelse frame.scene_bind_group;
            if (current_scene != scene) {
                wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, scene, 0, null);
                current_scene = scene;
            }
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, draw.material_bind_group, 0, null);
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, self.instance_buffer, @as(u64, draw.instance_offset) * @sizeOf(DecalInstance), @as(u64, draw.instance_count) * @sizeOf(DecalInstance));
            wgpu.wgpuRenderPassEncoderDraw(pass, box_vertices, draw.instance_count, 0, 0);
        }
        passes.endRender(pass);
        submit.submitEncoder(self.queue, encoder, "decals");
    }

    /// Make every pipeline a decal can ask for; a frame makes the lit ones as
    /// they are first asked for.
    pub fn makeAll(self: *DecalPipeline, builder: *pipeline_builder.Builder) void {
        for (0..self.pipelines.len) |bits| {
            const variant: Variant = @bitCast(@as(u6, @intCast(bits)));
            if (variant.lit or !(variant.probes or variant.hard_sun)) _ = self.ask(builder, variant);
        }
    }

    /// The pipeline of such a decal, or null: it is still being made.
    pub fn ask(self: *DecalPipeline, builder: *pipeline_builder.Builder, variant: Variant) ?wgpu.WGPURenderPipeline {
        return builder.get(self.slotOf(variant), .{ .decal = self.recipeOf(variant) });
    }

    /// The same for a frame, which the one for the other kind of sun does meanwhile.
    fn askNow(self: *DecalPipeline, builder: *pipeline_builder.Builder, variant: Variant) ?wgpu.WGPURenderPipeline {
        const own = self.slotOf(variant);
        var other = variant;
        other.hard_sun = !variant.hard_sun;
        const stand_in = if (variant.lit and own.pipeline == null) self.slotOf(other).pipeline else null;
        const there = stand_in orelse return self.ask(builder, variant);
        // One that draws a soft sun draws a hard one as well.
        if (!variant.hard_sun) builder.behind(own, .{ .decal = self.recipeOf(variant) });
        return own.pipeline orelse there;
    }

    fn slotOf(self: *DecalPipeline, variant: Variant) *pipeline_builder.Slot {
        return &self.pipelines[@as(u6, @bitCast(variant))];
    }

    fn recipeOf(self: *const DecalPipeline, variant: Variant) Recipe {
        return .{ .device = self.device, .layout = self.layout, .format = self.formats[@intFromBool(variant.hdr)], .variant = variant };
    }

    /// Grow the instance buffer (2x) to hold `count` decals. Called once per
    /// frame, before the one upload — never between two writes.
    fn ensureCapacity(self: *DecalPipeline, count: u32) void {
        if (count <= self.instance_capacity) return;
        var capacity = self.instance_capacity;
        while (capacity < count) capacity *= 2;
        wgpu.wgpuBufferRelease(self.instance_buffer);
        self.instance_buffer = createBuffer(self.device, "decal_instances", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst, @as(u64, capacity) * @sizeOf(DecalInstance));
        self.instance_capacity = capacity;
    }

    /// Point group 2 at the frame's depth and surfaces, rebuilding it only when
    /// one of the textures was replaced.
    fn bind(self: *DecalPipeline, depth: Picture, surfaces: Picture) void {
        if (self.frame_group != null and self.bound[0].eql(depth) and self.bound[1].eql(surfaces)) return;
        if (self.frame_group) |group| wgpu.wgpuBindGroupRelease(group);
        const entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .binding = 0, .textureView = depth.view },
            .{ .binding = 1, .buffer = self.frame_buffer, .offset = 0, .size = @sizeOf(FrameUniform) },
            .{ .binding = 2, .textureView = surfaces.view },
        };
        self.frame_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .layout = self.frame_layout, .entryCount = entries.len, .entries = &entries });
        self.bound = .{ depth, surfaces };
    }
};

fn createPipeline(device: wgpu.WGPUDevice, layout: wgpu.WGPUPipelineLayout, color_format: wgpu.WGPUTextureFormat, variant: Variant) wgpu.WGPURenderPipeline {
    const shader = if (variant.lit) forward.createLitShader(device, "lit_decal_shader", lit_src, if (variant.hard_sun) .hard else .both) else createShaderModule(device, "decal_shader", plain_src);
    defer pipeline_share.releaseShaderModule(shader);
    // An unlit one needs no more of its instance than where it is and its color.
    var attributes: [@sizeOf(DecalInstance) / 16]wgpu.WGPUVertexAttribute = undefined;
    for (&attributes, 0..) |*attribute, index| {
        attribute.* = .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = index * 16, .shaderLocation = @intCast(index) };
    }
    const vertex_layout = wgpu.WGPUVertexBufferLayout{
        .arrayStride = @sizeOf(DecalInstance),
        .stepMode = wgpu.WGPUVertexStepMode_Instance,
        .attributeCount = if (variant.lit) attributes.len else 10,
        .attributes = &attributes,
    };
    const kept_alpha = wgpu.WGPUBlendComponent{ .srcFactor = wgpu.WGPUBlendFactor_Zero, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add };
    const blend_state: wgpu.WGPUBlendState = switch (variant.blend) {
        // Painted: standard translucency, the target's own alpha kept.
        .alpha => .{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_SrcAlpha, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = kept_alpha,
        },
        // Darkening: `src * dst`, the shader writes the factor. A lit one's can
        // be above 1, so it writes half of it and is taken twice.
        .multiply => .{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_Dst, .dstFactor = if (variant.lit) wgpu.WGPUBlendFactor_Src else wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = kept_alpha,
        },
    };
    const constants = [_]wgpu.WGPUConstantEntry{
        forward.constantEntry("DECAL_SURFACES", variant.surfaces),
        forward.constantEntry("DECAL_TINTS", variant.blend == .multiply),
    } ++ forward.probeConstants(variant.probes, false);
    const entry = variant.fragmentEntry();
    const target = wgpu.WGPUColorTargetState{ .format = color_format, .blend = &blend_state, .writeMask = wgpu.WGPUColorWriteMask_All };
    return pipeline_share.renderPipeline(device, &.{
        .label = .{ .data = "decals", .length = 6 },
        .layout = layout,
        .vertex = .{
            .module = shader,
            .entryPoint = if (variant.lit) .{ .data = "vs_lit_decal", .length = 12 } else .{ .data = "vs_main", .length = 7 },
            .bufferCount = 1,
            .buffers = &vertex_layout,
        },
        // Back faces only: every pixel of the box's footprint exactly once,
        // from outside or inside it.
        .primitive = .{ .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_Front },
        .multisample = .{ .count = 1, .mask = 0xFFFFFFFF },
        .fragment = &.{
            .module = shader,
            .entryPoint = .{ .data = entry.ptr, .length = entry.len },
            // The tint and the probes are switches of the lit one's alone.
            .constantCount = if (variant.lit) constants.len else 1,
            .constants = &constants,
            .targetCount = 1,
            .targets = &target,
        },
    });
}

fn createShaderModule(device: wgpu.WGPUDevice, label: []const u8, source: []const u8) wgpu.WGPUShaderModule {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = .{ .data = source.ptr, .length = source.len },
    };
    return pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = .{ .data = label.ptr, .length = label.len } });
}

fn createBuffer(device: wgpu.WGPUDevice, label: []const u8, usage: u32, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{ .label = .{ .data = label.ptr, .length = label.len }, .usage = usage, .size = size, .mappedAtCreation = @intFromBool(false) });
}
