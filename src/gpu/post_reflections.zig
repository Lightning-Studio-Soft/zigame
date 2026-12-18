//! Screen-space reflections (docs/RENDERING.md → "Screen-space reflections"):
//! a glossy surface mirrors what is on screen, and keeps the reflection
//! probe's picture or the sky's where its ray finds nothing there.
//!
//! One `apply` is a glossy-surface pass (`gpu/post_reflection_surface.zig`),
//! the depth buffer's nearest-depth pyramid (once a frame), one ray per glossy
//! pixel through that pyramid, the result at smaller and smaller sizes, and
//! the resolve that blurs it by roughness and writes the picture with the
//! reflections swapped (`shaders/reflections.wgsl`).
//!
//! The renderer runs it twice: over the opaque picture before anything
//! translucent is drawn, so a pane or a particle lies over a finished
//! reflection, and again for the translucent meshes themselves (water, glass).
//! The picture moves between the HDR intermediate and `picture` each time, so
//! nothing is copied; the caller goes on drawing into the view it gets back.
//!
//! Nothing is built or allocated until a camera asks for reflections and
//! something in view is glossy enough to have them. Bind groups are made per
//! frame, for the reason `gpu/post_effects.zig` gives.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gpu_types = @import("gpu_types.zig");
const forward = @import("forward_pipeline.zig");
const passes = @import("passes.zig");
const post_pipeline = @import("post_pipeline.zig");
const surface_pass = @import("post_reflection_surface.zig");

const Mat = math.Mat;
const label = surface_pass.label;

/// `shaders/reflections.wgsl`'s `ReflectUniforms`.
const Uniforms = extern struct {
    proj: [16]f32,
    inv_proj: [16]f32,
    view: [16]f32,
    size: [4]f32,
    params: [4]f32,
    shape: [4]f32,

    comptime {
        std.debug.assert(@sizeOf(Uniforms) == 240);
    }
};

/// Halvings of the depth buffer a ray may skip through: cells of 128 pixels.
const pyramid_levels: u32 = 7;
/// Sizes of the trace, its own included: the widest blur at 4K reads the last.
const trace_levels: u32 = 5;

const picture_format = post_pipeline.hdr_format;
const nearest_format = wgpu.WGPUTextureFormat_R32Float;
const reach_format = wgpu.WGPUTextureFormat_RG16Float;

/// The frame both runs belong to.
pub const Frame = struct {
    width: u32,
    height: u32,
    params: post_pipeline.Params,
    /// The camera's own matrices (never TAA's shifted ones).
    projection: Mat,
    view: Mat,
};

/// A sampled, renderable texture with a view of every mip and of all of them.
const Chain = struct {
    texture: wgpu.WGPUTexture,
    whole: wgpu.WGPUTextureView,
    levels: [pyramid_levels]wgpu.WGPUTextureView,
    count: u32,

    fn create(device: wgpu.WGPUDevice, width: u32, height: u32, wanted: u32, format: wgpu.WGPUTextureFormat, name: []const u8) Chain {
        const count = @min(wanted, std.math.log2_int(u32, @max(width, height)) + 1);
        const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = label(name),
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = count,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        var chain = Chain{ .texture = texture, .whole = wgpu.wgpuTextureCreateView(texture, null), .levels = @splat(null), .count = count };
        for (chain.levels[0..count], 0..) |*view, level| view.* = wgpu.wgpuTextureCreateView(texture, &.{
            .nextInChain = null,
            .label = label(name),
            .format = format,
            .dimension = wgpu.WGPUTextureViewDimension_2D,
            .baseMipLevel = @intCast(level),
            .mipLevelCount = 1,
            .baseArrayLayer = 0,
            .arrayLayerCount = 1,
            .aspect = wgpu.WGPUTextureAspect_All,
        });
        return chain;
    }

    /// ⚠ Destroy AND release (docs/RENDERING.md → "Traps").
    fn deinit(self: *Chain) void {
        for (self.levels[0..self.count]) |view| wgpu.wgpuTextureViewRelease(view);
        wgpu.wgpuTextureViewRelease(self.whole);
        wgpu.wgpuTextureDestroy(self.texture);
        wgpu.wgpuTextureRelease(self.texture);
        self.* = undefined;
    }
};

/// Everything made at the picture's size.
const Sized = struct {
    surface: [surface_pass.formats.len]Chain,
    nearest: Chain,
    trace: Chain,
    reach: Chain,
    /// The picture with its reflections, when the other one is the source.
    picture: Chain,

    fn create(device: wgpu.WGPUDevice, width: u32, height: u32) Sized {
        var surface: [surface_pass.formats.len]Chain = undefined;
        for (&surface, surface_pass.formats) |*target, format| target.* = .create(device, width, height, 1, format, "reflection_surface");
        return .{
            .surface = surface,
            // The depth buffer is the pyramid's first level itself.
            .nearest = .create(device, @max(width / 2, 1), @max(height / 2, 1), pyramid_levels - 1, nearest_format, "reflection_nearest"),
            .trace = .create(device, width, height, trace_levels, picture_format, "reflection_trace"),
            .reach = .create(device, width, height, trace_levels, reach_format, "reflection_reach"),
            .picture = .create(device, width, height, 1, picture_format, "reflection_picture"),
        };
    }

    fn deinit(self: *Sized) void {
        for (&self.surface) |*target| target.deinit();
        self.nearest.deinit();
        self.trace.deinit();
        self.reach.deinit();
        self.picture.deinit();
        self.* = undefined;
    }
};

const Pipelines = struct {
    nearest_first: wgpu.WGPURenderPipeline,
    nearest_next: wgpu.WGPURenderPipeline,
    trace: wgpu.WGPURenderPipeline,
    reduce: wgpu.WGPURenderPipeline,
    resolve: wgpu.WGPURenderPipeline,
    copy: wgpu.WGPURenderPipeline,
};

pub const Reflections = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    surfaces: surface_pass.SurfacePass,
    layout: wgpu.WGPUBindGroupLayout,
    sampler: wgpu.WGPUSampler,
    uniform_buffer: wgpu.WGPUBuffer,
    pipelines: Pipelines,
    /// Bound to the slots a pass does not read.
    placeholder: Chain,

    width: u32 = 0,
    height: u32 = 0,
    sized: ?Sized = null,
    /// Whether this frame's pyramid is built: the second run reuses it.
    nearest_ready: bool = false,
    /// Runs that found something glossy, ever (the tests' "costs nothing").
    runs: u64 = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Reflections {
        const shader = surface_pass.createShaderModule(device, "reflections", @embedFile("../shaders/reflections.wgsl"));
        defer pipeline_share.releaseShaderModule(shader);
        const layout = createLayout(device);
        const pipeline_layout = pipeline_share.pipelineLayout(device, &.{
            .nextInChain = null,
            .label = label("reflections_pl"),
            .bindGroupLayoutCount = 1,
            .bindGroupLayouts = &layout,
        });
        defer pipeline_share.releasePipelineLayout(pipeline_layout);
        const trace_targets = [_]wgpu.WGPUTextureFormat{ picture_format, reach_format };
        return .{
            .device = device,
            .queue = queue,
            .surfaces = .init(device),
            .layout = layout,
            .sampler = createSampler(device),
            .uniform_buffer = wgpu.wgpuDeviceCreateBuffer(device, &.{
                .nextInChain = null,
                .label = label("reflections_uniforms"),
                .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst,
                .size = @sizeOf(Uniforms),
                .mappedAtCreation = @intFromBool(false),
            }),
            .pipelines = .{
                .nearest_first = createPipeline(device, shader, pipeline_layout, &.{nearest_format}, "fs_nearest_first"),
                .nearest_next = createPipeline(device, shader, pipeline_layout, &.{nearest_format}, "fs_nearest_next"),
                .trace = createPipeline(device, shader, pipeline_layout, &trace_targets, "fs_trace"),
                .reduce = createPipeline(device, shader, pipeline_layout, &trace_targets, "fs_reduce"),
                .resolve = createPipeline(device, shader, pipeline_layout, &.{picture_format}, "fs_resolve"),
                .copy = createPipeline(device, shader, pipeline_layout, &.{picture_format}, "fs_copy"),
            },
            .placeholder = .create(device, 1, 1, 1, picture_format, "reflection_placeholder"),
        };
    }

    pub fn deinit(self: *Reflections) void {
        if (self.sized) |*sized| sized.deinit();
        self.placeholder.deinit();
        self.surfaces.deinit();
        inline for (@typeInfo(Pipelines).@"struct".field_names) |name| pipeline_share.releaseRenderPipeline(@field(self.pipelines, name));
        wgpu.wgpuBufferRelease(self.uniform_buffer);
        wgpu.wgpuSamplerRelease(self.sampler);
        pipeline_share.releaseBindGroupLayout(self.layout);
        self.* = undefined;
    }

    /// Before the frame's first `apply`: sizes and numbers.
    pub fn beginFrame(self: *Reflections, frame: Frame) void {
        if (self.sized == null or frame.width != self.width or frame.height != self.height) {
            if (self.sized) |*sized| sized.deinit();
            self.sized = .create(self.device, frame.width, frame.height);
            self.width = frame.width;
            self.height = frame.height;
        }
        self.nearest_ready = false;
        const width: f32 = @floatFromInt(frame.width);
        const height: f32 = @floatFromInt(frame.height);
        const uniforms = Uniforms{
            .proj = math.matToColMajor(frame.projection),
            .inv_proj = math.matToColMajor(zm.inverse(frame.projection)),
            .view = math.matToColMajor(frame.view),
            .size = .{ width, height, 1.0 / width, 1.0 / height },
            .params = .{ frame.params.ssr, frame.params.ssr_distance, frame.params.ssr_thickness, frame.params.ssr_max_roughness },
            .shape = .{
                @floatFromInt(self.sized.?.nearest.count + 1),
                frame.projection[1][1] * height * 0.5,
                // A perspective projection divides by the depth; an
                // orthographic one by 1.
                if (frame.projection[3][3] > 0.5) 1 else 0,
                @floatFromInt(self.sized.?.trace.count - 1),
            },
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.uniform_buffer, 0, &uniforms, @sizeOf(Uniforms));
    }

    /// The view the next picture goes into, when `source` holds this one.
    pub fn targetFor(self: *const Reflections, source: wgpu.WGPUTextureView, hdr: wgpu.WGPUTextureView) wgpu.WGPUTextureView {
        const own = self.sized.?.picture.whole;
        return if (source == own) hdr else own;
    }

    /// `source` as it is into `target`.
    pub fn copy(self: *Reflections, pipeline: *const forward.ForwardPipeline, source: wgpu.WGPUTextureView, target: wgpu.WGPUTextureView) void {
        var recording = Recording.begin(self, pipeline.depth_view);
        recording.pass(self.pipelines.copy, &.{target}, .{ .source = source });
        recording.submit();
    }

    /// Give every glossy surface of `draws` its reflection: the picture in
    /// `source`, with them, into `target`. `lit` is the picture the rays read
    /// (`source` itself, unless something lies on it that the reflection must
    /// not cover: a decal, when `target` itself may hold it). Submits;
    /// `target` is free to be drawn into after.
    pub fn apply(
        self: *Reflections,
        pipeline: *const forward.ForwardPipeline,
        draws: []const forward.DrawCommand,
        instances: []const gpu_types.InstanceData,
        max_roughness: f32,
        source: wgpu.WGPUTextureView,
        lit: wgpu.WGPUTextureView,
        target: wgpu.WGPUTextureView,
    ) void {
        const sized = &self.sized.?;
        self.runs += 1;
        var recording = Recording.begin(self, pipeline.depth_view);
        self.surfaces.record(recording.encoder, pipeline, draws, instances, max_roughness, .{
            sized.surface[0].whole, sized.surface[1].whole, sized.surface[2].whole,
        });

        if (!self.nearest_ready) {
            for (sized.nearest.levels[0..sized.nearest.count], 0..) |level, index| {
                if (index == 0) {
                    recording.pass(self.pipelines.nearest_first, &.{level}, .{});
                } else {
                    recording.pass(self.pipelines.nearest_next, &.{level}, .{ .nearest = sized.nearest.levels[index - 1] });
                }
            }
            self.nearest_ready = true;
        }

        const surface = Bindings{ .surface = sized.surface[0].whole, .replaced = sized.surface[1].whole, .weight = sized.surface[2].whole };
        var tracing = surface;
        tracing.source = lit;
        tracing.nearest = sized.nearest.whole;
        recording.pass(self.pipelines.trace, &.{ sized.trace.levels[0], sized.reach.levels[0] }, tracing);
        for (1..sized.trace.count) |level| {
            recording.pass(self.pipelines.reduce, &.{ sized.trace.levels[level], sized.reach.levels[level] }, .{
                .trace = sized.trace.levels[level - 1],
                .reach = sized.reach.levels[level - 1],
            });
        }
        var resolving = surface;
        resolving.source = source;
        resolving.trace = sized.trace.whole;
        resolving.reach = sized.reach.whole;
        recording.pass(self.pipelines.resolve, &.{target}, resolving);
        recording.submit();
    }
};

/// Whether any of `draws` can mirror the screen.
pub fn anyGlossy(draws: []const forward.DrawCommand, instances: []const gpu_types.InstanceData, max_roughness: f32) bool {
    for (draws) |draw| if (surface_pass.isGlossy(draw, instances, max_roughness)) return true;
    return false;
}

/// The textures of one full-screen pass; null is the placeholder.
const Bindings = struct {
    source: ?wgpu.WGPUTextureView = null,
    surface: ?wgpu.WGPUTextureView = null,
    replaced: ?wgpu.WGPUTextureView = null,
    weight: ?wgpu.WGPUTextureView = null,
    nearest: ?wgpu.WGPUTextureView = null,
    trace: ?wgpu.WGPUTextureView = null,
    reach: ?wgpu.WGPUTextureView = null,
};

/// One submission's encoder and the bind groups it needs alive until then.
const Recording = struct {
    owner: *const Reflections,
    encoder: wgpu.WGPUCommandEncoder,
    depth: wgpu.WGPUTextureView,
    groups: [pyramid_levels + trace_levels + 2]wgpu.WGPUBindGroup = undefined,
    count: usize = 0,

    fn begin(owner: *const Reflections, depth: wgpu.WGPUTextureView) Recording {
        return .{
            .owner = owner,
            .encoder = wgpu.wgpuDeviceCreateCommandEncoder(owner.device, &.{ .nextInChain = null, .label = label("reflections") }),
            .depth = depth,
        };
    }

    /// One full-screen triangle of `pipeline` into `targets`.
    fn pass(self: *Recording, pipeline: wgpu.WGPURenderPipeline, targets: []const wgpu.WGPUTextureView, bindings: Bindings) void {
        const blank = self.owner.placeholder.whole;
        const entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .nextInChain = null, .binding = 0, .buffer = self.owner.uniform_buffer, .offset = 0, .size = @sizeOf(Uniforms), .sampler = null, .textureView = null },
            textureEntry(1, bindings.source orelse blank),
            textureEntry(2, self.depth),
            textureEntry(3, bindings.surface orelse blank),
            textureEntry(4, bindings.replaced orelse blank),
            textureEntry(5, bindings.weight orelse blank),
            textureEntry(6, bindings.nearest orelse blank),
            textureEntry(7, bindings.trace orelse blank),
            textureEntry(8, bindings.reach orelse blank),
            .{ .nextInChain = null, .binding = 9, .buffer = null, .offset = 0, .size = 0, .sampler = self.owner.sampler, .textureView = null },
        };
        const group = wgpu.wgpuDeviceCreateBindGroup(self.owner.device, &.{
            .nextInChain = null,
            .label = label("reflections_bg"),
            .layout = self.owner.layout,
            .entryCount = entries.len,
            .entries = &entries,
        });
        self.groups[self.count] = group;
        self.count += 1;

        var attachments: [2]wgpu.WGPURenderPassColorAttachment = undefined;
        for (attachments[0..targets.len], targets) |*attachment, view| attachment.* = .{
            .view = view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Clear,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        };
        const render_pass = passes.beginRender(self.encoder, &.{
            .nextInChain = null,
            .label = label("reflections"),
            .colorAttachmentCount = targets.len,
            .colorAttachments = &attachments,
            .depthStencilAttachment = null,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        wgpu.wgpuRenderPassEncoderSetPipeline(render_pass, pipeline);
        wgpu.wgpuRenderPassEncoderSetBindGroup(render_pass, 0, group, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(render_pass, 3, 1, 0, 0);
        passes.endRender(render_pass);
    }

    fn submit(self: *Recording) void {
        const command = wgpu.wgpuCommandEncoderFinish(self.encoder, &.{ .nextInChain = null, .label = label("reflections") });
        wgpu.wgpuQueueSubmit(self.owner.queue, 1, &command);
        wgpu.wgpuCommandBufferRelease(command);
        wgpu.wgpuCommandEncoderRelease(self.encoder);
        for (self.groups[0..self.count]) |group| wgpu.wgpuBindGroupRelease(group);
        self.* = undefined;
    }
};

fn textureEntry(binding: u32, view: wgpu.WGPUTextureView) wgpu.WGPUBindGroupEntry {
    return .{ .nextInChain = null, .binding = binding, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = view };
}

fn createLayout(device: wgpu.WGPUDevice) wgpu.WGPUBindGroupLayout {
    var entries: [10]wgpu.WGPUBindGroupLayoutEntry = undefined;
    for (&entries, 0..) |*entry, binding| {
        entry.* = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
        entry.binding = @intCast(binding);
        entry.visibility = wgpu.WGPUShaderStage_Fragment;
        entry.texture = .{
            .nextInChain = null,
            .sampleType = wgpu.WGPUTextureSampleType_Float,
            .viewDimension = wgpu.WGPUTextureViewDimension_2D,
            .multisampled = @intFromBool(false),
        };
    }
    const none = std.mem.zeroes(wgpu.WGPUTextureBindingLayout);
    entries[0].texture = none;
    entries[0].buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(false), .minBindingSize = @sizeOf(Uniforms) };
    entries[2].texture.sampleType = wgpu.WGPUTextureSampleType_Depth;
    // The pyramid holds whole floats, which no browser filters without asking.
    entries[6].texture.sampleType = wgpu.WGPUTextureSampleType_UnfilterableFloat;
    entries[9].texture = none;
    entries[9].sampler = .{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering };
    return pipeline_share.bindGroupLayout(device, &.{
        .nextInChain = null,
        .label = label("reflections_bgl"),
        .entryCount = entries.len,
        .entries = &entries,
    });
}

fn createPipeline(device: wgpu.WGPUDevice, shader: wgpu.WGPUShaderModule, layout: wgpu.WGPUPipelineLayout, formats: []const wgpu.WGPUTextureFormat, fragment_entry: []const u8) wgpu.WGPURenderPipeline {
    var targets: [2]wgpu.WGPUColorTargetState = undefined;
    for (targets[0..formats.len], formats) |*target, format| target.* = .{ .nextInChain = null, .format = format, .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = label("reflections"),
        .layout = layout,
        .vertex = .{ .nextInChain = null, .module = shader, .entryPoint = label("vs_reflect"), .constantCount = 0, .constants = null, .bufferCount = 0, .buffers = null },
        .primitive = .{ .nextInChain = null, .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None, .unclippedDepth = @intFromBool(false) },
        .depthStencil = null,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{ .nextInChain = null, .module = shader, .entryPoint = label(fragment_entry), .constantCount = 0, .constants = null, .targetCount = formats.len, .targets = &targets },
    });
}

fn createSampler(device: wgpu.WGPUDevice) wgpu.WGPUSampler {
    return wgpu.wgpuDeviceCreateSampler(device, &.{
        .nextInChain = null,
        .label = label("reflections_sampler"),
        .addressModeU = wgpu.WGPUAddressMode_ClampToEdge,
        .addressModeV = wgpu.WGPUAddressMode_ClampToEdge,
        .addressModeW = wgpu.WGPUAddressMode_ClampToEdge,
        .magFilter = wgpu.WGPUFilterMode_Linear,
        .minFilter = wgpu.WGPUFilterMode_Linear,
        .mipmapFilter = wgpu.WGPUMipmapFilterMode_Linear,
        .lodMinClamp = 0.0,
        .lodMaxClamp = trace_levels,
        .compare = wgpu.WGPUCompareFunction_Undefined,
        .maxAnisotropy = 1,
    });
}
