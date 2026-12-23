//! The particle billboard pass (docs/RENDERING.md → "Particles"): camera-
//! facing quads, one instance per live particle, drawn after the forward
//! pipeline's opaque and translucent geometry, depth-tested against it but
//! never writing depth, and never appearing in any shadow pass.
//!
//! Deliberately reuses two things `ForwardPipeline` already owns rather than
//! inventing new ones: **group 0** is its `scene_bind_group` (this pass only
//! reads `view_proj`/`camera_pos` out of it) and **group 1** is its
//! `material_bind_group_layout` (`assets/texture.zig`), so a particle's
//! custom texture goes through the exact same `AssetCache.materialGroup`
//! memoization a `MeshRenderer`'s does — `gpu/world_renderer.zig` builds the
//! `MaterialMaps{ .base_color = ... }` for a draw and calls that cache, no
//! new caching code here. What IS new: two render pipelines (alpha-blended,
//! additive — `Blend`), and the procedurally generated "soft round dot"
//! texture every emitter with an empty `texture` field draws through, baked
//! once at `init` (never a file on disk).
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const texture_mod = @import("../assets/texture.zig");
const gpu_types = @import("gpu_types.zig");
const SmallParticles = @import("small_particles.zig").SmallParticles;

const Texture = texture_mod.Texture;
pub const ParticleInstance = gpu_types.ParticleInstance;

/// One ribbon/trail strip corner — `particles/ribbon.zig`'s `Vertex`.
pub const StripVertex = @import("../particles/ribbon.zig").Vertex;

/// How a particle's colour combines with the pixels behind it — mirrors
/// `components.ParticleBlend`, kept as its own type so this file has no
/// dependency on the component/ECS layer.
pub const Blend = enum(u8) { alpha, additive };

/// One instanced draw: a contiguous run of `instance_count` particles
/// (already built and, for `blend == .alpha`, already sorted back-to-front
/// by `gpu/world_renderer.zig`) starting at `instance_offset` in the shared
/// instance buffer, all sampling `material_bind_group` (an `AssetCache`
/// -memoized group over `ForwardPipeline.material_bind_group_layout`).
pub const DrawCommand = struct {
    instance_offset: u32,
    instance_count: u32,
    material_bind_group: wgpu.WGPUBindGroup,
    blend: Blend,
    /// A billboard run (instances) or a ribbon/trail strip (vertices in the
    /// strip buffer: `instance_offset` is then the first vertex and
    /// `instance_count` the vertex count), or a GPU-simulated emitter
    /// (`instance_count` slots of the storage buffer in `gpu_group`).
    kind: Kind = .billboard,
    /// Group 2 of a `.gpu` draw: the emitter's particle buffer and
    /// parameters (`gpu/gpu_particles.zig`). Null for the other kinds.
    gpu_group: wgpu.WGPUBindGroup = null,
};

/// What a `DrawCommand` draws.
pub const Kind = enum(u8) { billboard, strip, gpu };

/// The GPU-simulation pipelines (in `Variant` order) and their group 2.
pub const GpuPipelines = struct {
    group_layout: wgpu.WGPUBindGroupLayout,
    pipelines: [4]wgpu.WGPURenderPipeline,
};

/// Index of a lazily built pipeline in its four: blend, then HDR.
fn variant(blend: Blend, hdr: bool) usize {
    return @as(usize, @backingInt(blend)) + @as(usize, if (hdr) 2 else 0);
}

/// `environment.wgsl` and `tonemap.wgsl` for the fog (docs/RENDERING.md →
/// "Environment"): a particle fades into the same fog colour a mesh does.
pub const shader_source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/particles_gpu_common.wgsl") ++ @embedFile("../shaders/particles.wgsl");

/// Side of the procedurally generated default dot texture, in texels.
const dot_size: u32 = 32;

pub const ParticlePipeline = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    alpha_pipeline: wgpu.WGPURenderPipeline,
    additive_pipeline: wgpu.WGPURenderPipeline,
    /// HDR twins of `alpha_pipeline`/`additive_pipeline` (docs/RENDERING.md →
    /// "Post-processing"): the same shader module's `fs_main_hdr` entry point
    /// (no gamma encode), targeting the post-processing intermediate's
    /// format. Built unconditionally at init so `render` never creates a
    /// pipeline mid-frame; selected only while a camera's `PostProcess` is
    /// active.
    alpha_pipeline_hdr: wgpu.WGPURenderPipeline,
    additive_pipeline_hdr: wgpu.WGPURenderPipeline,
    /// The same four for ribbon and trail strips (`vs_ribbon`, a vertex
    /// buffer of `ribbon.Vertex`, a triangle list) — docs/RENDERING.md →
    /// "Particles" → "Ribbons and trails" — in `Variant` order. **Built on
    /// first use** (`ensureStrips`), so a scene with no ribbon costs no extra
    /// pipeline, and no shader compile at start-up (a browser compiles every
    /// pipeline it is handed: eight more at start cost the web gate frames).
    strip_pipelines: ?[4]wgpu.WGPURenderPipeline = null,
    /// The same four again for GPU-simulated emitters (`vs_gpu`, no vertex
    /// buffer, the particles read from group 2) — docs/RENDERING.md →
    /// "Particles" → "GPU simulation" — and their group-2 layout (a read-only
    /// storage buffer and a uniform, both seen by the vertex stage;
    /// `gpu/gpu_particles.zig` builds each emitter's bind group against it).
    /// Built on first use (`ensureGpu`).
    gpu_pipelines: ?GpuPipelines = null,

    /// What the lazily built pipelines are made from: the particle shader
    /// module, the two-group layout, the borrowed group layouts and the
    /// target formats.
    shader: wgpu.WGPUShaderModule,
    pipeline_layout: wgpu.WGPUPipelineLayout,
    scene_bind_group_layout: wgpu.WGPUBindGroupLayout,
    material_bind_group_layout: wgpu.WGPUBindGroupLayout,
    color_format: wgpu.WGPUTextureFormat,
    hdr_format: wgpu.WGPUTextureFormat,
    /// The "no texture" fallback: a real, small, radial-gradient texture —
    /// not the pipeline's plain-white 1×1 (that would draw hard-edged
    /// squares) — so `gpu/world_renderer.zig` can treat "custom PNG" and
    /// "the default dot" identically, as two `MaterialMaps.base_color`
    /// choices, with zero shader branching either way.
    default_dot_texture: Texture,

    pub fn init(
        device: wgpu.WGPUDevice,
        queue: wgpu.WGPUQueue,
        color_format: wgpu.WGPUTextureFormat,
        hdr_format: wgpu.WGPUTextureFormat,
        scene_bind_group_layout: wgpu.WGPUBindGroupLayout,
        material_bind_group_layout: wgpu.WGPUBindGroupLayout,
    ) ParticlePipeline {
        const shader = createShaderModule(device, "particle_shader", shader_source);

        const bind_group_layouts = [_]wgpu.WGPUBindGroupLayout{ scene_bind_group_layout, material_bind_group_layout };
        const pl_desc = wgpu.WGPUPipelineLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "particle_pl", .length = 11 },
            .bindGroupLayoutCount = bind_group_layouts.len,
            .bindGroupLayouts = &bind_group_layouts,
        };
        const pipeline_layout = pipeline_share.pipelineLayout(device, &pl_desc);

        const alpha_pipeline = createPipeline(device, shader, pipeline_layout, color_format, .alpha, "fs_main", .billboard);
        // Additive light fades OUT in fog rather than toward the fog colour
        // (adding fog colour would brighten the frame), so it has its own pair.
        const additive_pipeline = createPipeline(device, shader, pipeline_layout, color_format, .additive, "fs_additive", .billboard);
        const alpha_pipeline_hdr = createPipeline(device, shader, pipeline_layout, hdr_format, .alpha, "fs_main_hdr", .billboard);
        const additive_pipeline_hdr = createPipeline(device, shader, pipeline_layout, hdr_format, .additive, "fs_additive_hdr", .billboard);

        const default_dot_texture = buildDotTexture(device, queue);

        return .{
            .device = device,
            .queue = queue,
            .alpha_pipeline = alpha_pipeline,
            .additive_pipeline = additive_pipeline,
            .alpha_pipeline_hdr = alpha_pipeline_hdr,
            .additive_pipeline_hdr = additive_pipeline_hdr,
            .shader = shader,
            .pipeline_layout = pipeline_layout,
            .scene_bind_group_layout = scene_bind_group_layout,
            .material_bind_group_layout = material_bind_group_layout,
            .color_format = color_format,
            .hdr_format = hdr_format,
            .default_dot_texture = default_dot_texture,
        };
    }

    pub fn deinit(self: *ParticlePipeline) void {
        self.default_dot_texture.deinit();
        pipeline_share.releaseRenderPipeline(self.alpha_pipeline);
        pipeline_share.releaseRenderPipeline(self.additive_pipeline);
        pipeline_share.releaseRenderPipeline(self.alpha_pipeline_hdr);
        pipeline_share.releaseRenderPipeline(self.additive_pipeline_hdr);
        if (self.strip_pipelines) |pipelines| {
            for (pipelines) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        }
        if (self.gpu_pipelines) |gpu| {
            for (gpu.pipelines) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
            pipeline_share.releaseBindGroupLayout(gpu.group_layout);
        }

        pipeline_share.releasePipelineLayout(self.pipeline_layout);
        pipeline_share.releaseShaderModule(self.shader);
    }

    /// Build the four strip pipelines if this is the first frame with a
    /// ribbon or a trail.
    pub fn ensureStrips(self: *ParticlePipeline) void {
        if (self.strip_pipelines != null) return;
        self.strip_pipelines = .{
            createPipeline(self.device, self.shader, self.pipeline_layout, self.color_format, .alpha, "fs_main", .strip),
            createPipeline(self.device, self.shader, self.pipeline_layout, self.color_format, .additive, "fs_additive", .strip),
            createPipeline(self.device, self.shader, self.pipeline_layout, self.hdr_format, .alpha, "fs_main_hdr", .strip),
            createPipeline(self.device, self.shader, self.pipeline_layout, self.hdr_format, .additive, "fs_additive_hdr", .strip),
        };
    }

    /// Build the GPU-simulation pipelines and their group-2 layout if this is
    /// the first frame with a `simulation: gpu` emitter; answers the layout.
    pub fn ensureGpu(self: *ParticlePipeline) wgpu.WGPUBindGroupLayout {
        if (self.gpu_pipelines) |gpu| return gpu.group_layout;
        var entries = [_]wgpu.WGPUBindGroupLayoutEntry{ std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry), std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry) };
        entries[0].binding = 0;
        entries[0].visibility = wgpu.WGPUShaderStage_Vertex;
        entries[0].buffer.type = wgpu.WGPUBufferBindingType_ReadOnlyStorage;
        entries[1].binding = 1;
        entries[1].visibility = wgpu.WGPUShaderStage_Vertex;
        entries[1].buffer.type = wgpu.WGPUBufferBindingType_Uniform;
        const group_layout_desc = wgpu.WGPUBindGroupLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "particles_gpu_draw", .length = 18 },
            .entryCount = entries.len,
            .entries = &entries,
        };
        const group_layout = pipeline_share.bindGroupLayout(self.device, &group_layout_desc);
        const layouts = [_]wgpu.WGPUBindGroupLayout{ self.scene_bind_group_layout, self.material_bind_group_layout, group_layout };
        const layout_desc = wgpu.WGPUPipelineLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "particle_gpu_pl", .length = 15 },
            .bindGroupLayoutCount = layouts.len,
            .bindGroupLayouts = &layouts,
        };
        const layout = pipeline_share.pipelineLayout(self.device, &layout_desc);
        defer pipeline_share.releasePipelineLayout(layout);
        self.gpu_pipelines = .{
            .group_layout = group_layout,
            .pipelines = .{
                createPipeline(self.device, self.shader, layout, self.color_format, .alpha, "fs_main", .gpu),
                createPipeline(self.device, self.shader, layout, self.color_format, .additive, "fs_additive", .gpu),
                createPipeline(self.device, self.shader, layout, self.hdr_format, .alpha, "fs_main_hdr", .gpu),
                createPipeline(self.device, self.shader, layout, self.hdr_format, .additive, "fs_additive_hdr", .gpu),
            },
        };
        return group_layout;
    }

    /// A fresh vertex buffer for `capacity` strip vertices (ribbons and
    /// trails). Caller owns it; grown 2× on demand like the instance buffer.
    pub fn createStripBuffer(self: *const ParticlePipeline, capacity: u32) wgpu.WGPUBuffer {
        return createBuffer(self.device, "particle_strips", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst, @as(u64, capacity) * @sizeOf(StripVertex));
    }

    pub fn uploadStrips(self: *const ParticlePipeline, buffer: wgpu.WGPUBuffer, vertices: []const StripVertex) void {
        const bytes: []const u8 = @as([*]const u8, @ptrCast(vertices.ptr))[0 .. vertices.len * @sizeOf(StripVertex)];
        wgpu.wgpuQueueWriteBuffer(self.queue, buffer, 0, bytes.ptr, bytes.len);
    }

    /// A fresh instance buffer for `capacity` particles. Caller owns it
    /// (`gpu/world_renderer.zig` grows/replaces it like the mesh instance
    /// buffer, 2× on demand).
    fn pipelineFor(self: *const ParticlePipeline, draw: DrawCommand, hdr: bool, apart: ?*SmallParticles) ?wgpu.WGPURenderPipeline {
        if (apart) |small| if (draw.kind != .strip) return small.pipelineFor(self, .large, draw, hdr);
        return pipelineForImpl(self, draw, hdr);
    }

    pub fn createInstanceBuffer(self: *const ParticlePipeline, capacity: u32) wgpu.WGPUBuffer {
        return createBuffer(self.device, "particle_instances", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_CopyDst, @as(u64, capacity) * @sizeOf(ParticleInstance));
    }

    pub fn uploadInstances(self: *const ParticlePipeline, buffer: wgpu.WGPUBuffer, instances: []const ParticleInstance) void {
        const bytes: []const u8 = @as([*]const u8, @ptrCast(instances.ptr))[0 .. instances.len * @sizeOf(ParticleInstance)];
        wgpu.wgpuQueueWriteBuffer(self.queue, buffer, 0, bytes.ptr, bytes.len);
    }

    /// One pass over `target_view`, loading (never clearing) both the colour
    /// target and `depth_view` — the main pass already filled them this
    /// frame — and never writing depth. `scene_bind_group` is
    /// `ForwardPipeline.scene_bind_group`, already current for this frame's
    /// camera (`WorldRenderer.render` uploads it before either pass runs).
    /// A no-op with zero draws (no encoder is even created).
    ///
    /// `hdr` selects the `_hdr` pipeline pair (linear, un-gamma-encoded
    /// output into `target_view`, which must then be
    /// `gpu/post_pipeline.hdr_format`) instead of the LDR pair — set by
    /// `WorldRenderer.render` only while a camera's `PostProcess` is active
    /// (docs/RENDERING.md → "Post-processing"). `apart`: what draws the small
    /// ones later, and then only the large ones are drawn here.
    pub fn render(
        self: *const ParticlePipeline,
        scene_bind_group: wgpu.WGPUBindGroup,
        target_view: wgpu.WGPUTextureView,
        depth_view: wgpu.WGPUTextureView,
        instance_buffer: wgpu.WGPUBuffer,
        strip_buffer: wgpu.WGPUBuffer,
        draws: []const DrawCommand,
        hdr: bool,
        apart: ?*SmallParticles,
    ) void {
        if (draws.len == 0) return;
        const encoder_desc = wgpu.WGPUCommandEncoderDescriptor{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "particles", .length = 9 } };
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &encoder_desc);

        const color_attachment = wgpu.WGPURenderPassColorAttachment{
            .view = target_view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        // A read-only attachment must declare no load/store op at all (WebGPU
        // validation: "LoadOp must be None for read-only attachments") — the
        // pass only *tests* against the main pass's depth, it never touches it.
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
            .label = wgpu.WGPUStringView{ .data = "particles", .length = 9 },
            .colorAttachmentCount = 1,
            .colorAttachments = &color_attachment,
            .depthStencilAttachment = &depth_attachment,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        };
        const pass = passes.beginRender(encoder, &desc);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, scene_bind_group, 0, null);

        var current: ?wgpu.WGPURenderPipeline = null;
        for (draws) |draw| {
            // A strip or GPU draw whose pipelines were never built is skipped
            // (the renderer builds them before it adds such a draw).
            const pipeline = self.pipelineFor(draw, hdr, apart) orelse continue;
            if (current != pipeline) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
                current = pipeline;
            }
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, draw.material_bind_group, 0, null);
            if (draw.kind == .gpu) {
                wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, draw.gpu_group, 0, null);
                wgpu.wgpuRenderPassEncoderDraw(pass, 4, draw.instance_count, 0, 0);
                continue;
            }
            if (draw.kind == .strip) {
                wgpu.wgpuRenderPassEncoderSetVertexBuffer(
                    pass,
                    0,
                    strip_buffer,
                    @as(u64, draw.instance_offset) * @sizeOf(StripVertex),
                    @as(u64, draw.instance_count) * @sizeOf(StripVertex),
                );
                wgpu.wgpuRenderPassEncoderDraw(pass, draw.instance_count, 1, 0, 0);
                continue;
            }
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(
                pass,
                0,
                instance_buffer,
                @as(u64, draw.instance_offset) * @sizeOf(ParticleInstance),
                @as(u64, draw.instance_count) * @sizeOf(ParticleInstance),
            );
            wgpu.wgpuRenderPassEncoderDraw(pass, 4, draw.instance_count, 0, 0);
        }

        passes.endRender(pass);

        submit.submitEncoder(self.queue, encoder, "particles");
    }
};

/// The pipeline a draw needs: its kind (billboard or strip), its blend, and
/// whether the frame is going through post-processing's HDR target.
fn pipelineForImpl(self: *const ParticlePipeline, draw: DrawCommand, hdr: bool) ?wgpu.WGPURenderPipeline {
    return switch (draw.kind) {
        .billboard => if (hdr) switch (draw.blend) {
            .alpha => self.alpha_pipeline_hdr,
            .additive => self.additive_pipeline_hdr,
        } else switch (draw.blend) {
            .alpha => self.alpha_pipeline,
            .additive => self.additive_pipeline,
        },
        .strip => if (self.strip_pipelines) |pipelines| pipelines[variant(draw.blend, hdr)] else null,
        .gpu => if (self.gpu_pipelines) |gpu| gpu.pipelines[variant(draw.blend, hdr)] else null,
    };
}

/// A `dot_size × dot_size` RGBA8 soft round dot: white, full alpha at the
/// centre, smoothstepped to fully transparent at the edge. Baked once in
/// code — never a PNG on disk — and bound exactly like a custom texture
/// (`docs/RENDERING.md` → "Particles").
fn buildDotTexture(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Texture {
    var pixels: [dot_size * dot_size * 4]u8 = undefined;
    const half: f32 = @as(f32, @floatFromInt(dot_size)) * 0.5;
    var y: u32 = 0;
    while (y < dot_size) : (y += 1) {
        var x: u32 = 0;
        while (x < dot_size) : (x += 1) {
            const dx = (@as(f32, @floatFromInt(x)) + 0.5 - half) / half;
            const dy = (@as(f32, @floatFromInt(y)) + 0.5 - half) / half;
            const dist = @sqrt(dx * dx + dy * dy);
            // smoothstep(1, 0.35, dist): 1 at the centre, 0 past the edge.
            const t = std.math.clamp((dist - 1.0) / (0.35 - 1.0), 0.0, 1.0);
            const alpha_f = t * t * (3.0 - 2.0 * t);
            const alpha: u8 = @intFromFloat(@round(alpha_f * 255.0));
            const index = (y * dot_size + x) * 4;
            pixels[index + 0] = 255;
            pixels[index + 1] = 255;
            pixels[index + 2] = 255;
            pixels[index + 3] = alpha;
        }
    }
    return Texture.init(device, queue, dot_size, dot_size, &pixels, .srgb);
}

fn createPipeline(
    device: wgpu.WGPUDevice,
    shader: wgpu.WGPUShaderModule,
    layout: wgpu.WGPUPipelineLayout,
    color_format: wgpu.WGPUTextureFormat,
    blend: Blend,
    fragment_entry: []const u8,
    kind: Kind,
) wgpu.WGPURenderPipeline {
    return createPipelineWith(device, .{ .shader = shader, .layout = layout, .format = color_format, .blend = blend, .fragment = fragment_entry, .kind = kind });
}

/// What a particle pipeline is made of.
pub const Making = struct {
    shader: wgpu.WGPUShaderModule,
    layout: wgpu.WGPUPipelineLayout,
    format: wgpu.WGPUTextureFormat,
    blend: Blend,
    kind: Kind,
    /// Its vertex stage, or null for its kind's own.
    vertex: ?[]const u8 = null,
    fragment: []const u8,
    fragment_constants: []const wgpu.WGPUConstantEntry = &.{},
    /// Whether its pass has the scene's depth to test against.
    tests_depth: bool = true,
};

pub fn createPipelineWith(device: wgpu.WGPUDevice, making: Making) wgpu.WGPURenderPipeline {
    const kind = making.kind;
    const instance_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 }, // position
        .{ .format = wgpu.WGPUVertexFormat_Float32, .offset = 12, .shaderLocation = 1 }, // size
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 2 }, // color
        .{ .format = wgpu.WGPUVertexFormat_Float32, .offset = 32, .shaderLocation = 3 }, // rotation
    };
    // A strip vertex (`particles/ribbon.zig` `Vertex`): position, u, colour, v.
    const strip_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 }, // position
        .{ .format = wgpu.WGPUVertexFormat_Float32, .offset = 12, .shaderLocation = 1 }, // u
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 2 }, // color
        .{ .format = wgpu.WGPUVertexFormat_Float32, .offset = 32, .shaderLocation = 3 }, // v
    };
    const vertex_layout = switch (kind) {
        .billboard, .gpu => wgpu.WGPUVertexBufferLayout{
            .arrayStride = @sizeOf(ParticleInstance),
            .stepMode = wgpu.WGPUVertexStepMode_Instance,
            .attributeCount = instance_attrs.len,
            .attributes = &instance_attrs,
        },
        .strip => wgpu.WGPUVertexBufferLayout{
            .arrayStride = @sizeOf(StripVertex),
            .stepMode = wgpu.WGPUVertexStepMode_Vertex,
            .attributeCount = strip_attrs.len,
            .attributes = &strip_attrs,
        },
    };
    const vertex_entry: []const u8 = making.vertex orelse switch (kind) {
        .billboard => "vs_main",
        .strip => "vs_ribbon",
        .gpu => "vs_gpu",
    };
    // A GPU draw pulls its particles from group 2: no vertex buffer at all.
    const buffer_count: usize = if (kind == .gpu) 0 else 1;

    // alpha: standard translucency, back-to-front sorted by the caller.
    // additive: light adds on top; order does not matter.
    const blend_state = switch (making.blend) {
        .alpha => wgpu.WGPUBlendState{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_SrcAlpha, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
        },
        .additive => wgpu.WGPUBlendState{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_SrcAlpha, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_Zero, .dstFactor = wgpu.WGPUBlendFactor_One, .operation = wgpu.WGPUBlendOperation_Add },
        },
    };
    const color_target = wgpu.WGPUColorTargetState{
        .nextInChain = null,
        .format = making.format,
        .blend = &blend_state,
        .writeMask = wgpu.WGPUColorWriteMask_All,
    };

    // Depth-tested against the opaque+translucent scene, never written —
    // several overlapping particles never occlude one another via depth,
    // only via the blend itself (and the caller's back-to-front sort for
    // alpha blending).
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
        .label = wgpu.WGPUStringView{ .data = "particles", .length = 9 },
        .layout = making.layout,
        .vertex = .{
            .nextInChain = null,
            .module = making.shader,
            .entryPoint = wgpu.WGPUStringView{ .data = vertex_entry.ptr, .length = vertex_entry.len },
            .constantCount = 0,
            .constants = null,
            .bufferCount = buffer_count,
            .buffers = &vertex_layout,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = switch (kind) {
                .billboard, .gpu => wgpu.WGPUPrimitiveTopology_TriangleStrip,
                .strip => wgpu.WGPUPrimitiveTopology_TriangleList,
            },
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            // Camera-facing by construction: either winding is visible.
            .cullMode = wgpu.WGPUCullMode_None,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = if (making.tests_depth) &depth_stencil else null,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{
            .nextInChain = null,
            .module = making.shader,
            .entryPoint = wgpu.WGPUStringView{ .data = making.fragment.ptr, .length = making.fragment.len },
            .constantCount = making.fragment_constants.len,
            .constants = making.fragment_constants.ptr,
            .targetCount = 1,
            .targets = &color_target,
        },
    };
    return pipeline_share.renderPipeline(device, &pipeline_desc);
}

pub fn createShaderModule(device: wgpu.WGPUDevice, label: []const u8, source: []const u8) wgpu.WGPUShaderModule {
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
        .size = @max(size, @sizeOf(ParticleInstance)), // never a zero-size buffer
        .mappedAtCreation = @intFromBool(false),
    };
    return wgpu.wgpuDeviceCreateBuffer(device, &desc);
}

test {
    _ = @import("particle_pipeline_tests.zig");
}
