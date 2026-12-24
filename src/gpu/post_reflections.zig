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
const submit_mod = @import("submit.zig");
const pipeline_share = @import("pipeline_share.zig");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gpu_types = @import("gpu_types.zig");
const forward = @import("forward_pipeline.zig");
const passes = @import("passes.zig");
const post_pipeline = @import("post_pipeline.zig");
const screen_pass = @import("screen_pass.zig");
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

/// `shaders/reflections.wgsl`'s `PastUniforms`.
const PastUniforms = extern struct {
    to_last: [16]f32,
    goes_on: [4]f32,

    comptime {
        std.debug.assert(@sizeOf(PastUniforms) == 80);
    }
};

/// Halvings of the depth buffer a ray may skip through: cells of 128 pixels.
const pyramid_levels: u32 = 7;
/// Sizes of the trace, its own included: the widest blur at 4K reads the last.
const trace_levels: u32 = 5;

const picture_format = post_pipeline.hdr_format;
const nearest_format = wgpu.WGPUTextureFormat_R32Float;
const reach_format = wgpu.WGPUTextureFormat_RG16Float;
const held_format = wgpu.WGPUTextureFormat_RG16Float;

/// What a picture that is rebuilt over time gives its trace, to be a mean of the last
/// ones (`fs_trace_over_time`).
pub const OverTime = struct {
    /// Counts the camera's frames, and the world they are of.
    frame: u64,
    world: u64,
    /// This frame's view space to the last frame's clip space.
    to_last: Mat,
    /// Whether this frame goes on from the last one.
    follows: bool,
    /// What moved by itself on the last frame (`velocity_pass.zig`); null when nothing
    /// did.
    motion: ?wgpu.WGPUTextureView,
};

/// The frame both runs belong to.
pub const Frame = struct {
    width: u32,
    height: u32,
    params: post_pipeline.Params,
    /// The camera's own matrices (never TAA's shifted ones).
    projection: Mat,
    view: Mat,
    /// Mirror what is a single pixel wide or high as well (a lamp down the
    /// street, and at half the side the lamp before it).
    small_things: bool = false,
    over_time: ?OverTime = null,
};

/// A sampled, renderable texture with a view of every mip and of all of them.
const Chain = struct {
    texture: wgpu.WGPUTexture,
    whole: wgpu.WGPUTextureView,
    levels: [pyramid_levels]wgpu.WGPUTextureView,
    count: u32,

    fn levelsOf(width: u32, height: u32, wanted: u32) u32 {
        return @min(wanted, std.math.log2_int(u32, @max(width, height)) + 1);
    }

    fn create(device: wgpu.WGPUDevice, width: u32, height: u32, wanted: u32, format: wgpu.WGPUTextureFormat, name: []const u8) Chain {
        const count = levelsOf(width, height, wanted);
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
    /// The picture with its reflections, when the other one is the source.
    picture: Chain,

    fn create(device: wgpu.WGPUDevice, width: u32, height: u32) Sized {
        var surface: [surface_pass.formats.len]Chain = undefined;
        for (&surface, surface_pass.formats) |*target, format| target.* = .create(device, width, height, 1, format, "reflection_surface");
        return .{
            .surface = surface,
            // The depth buffer is the pyramid's first level itself.
            .nearest = .create(device, @max(width / 2, 1), @max(height / 2, 1), pyramid_levels - 1, nearest_format, "reflection_nearest"),
            .picture = .create(device, width, height, 1, picture_format, "reflection_picture"),
        };
    }

    fn deinit(self: *Sized) void {
        for (&self.surface) |*target| target.deinit();
        self.nearest.deinit();
        self.picture.deinit();
        self.* = undefined;
    }
};

/// One trace: what the rays met and how far away, at its own size and at smaller and
/// smaller ones. `held` is what the next frame has to know of a mean.
const Rays = struct {
    width: u32,
    height: u32,
    trace: Chain,
    reach: Chain,
    held: ?Chain = null,

    /// The one in `slot` at this size, made again when the size is another.
    fn at(slot: *?Rays, device: wgpu.WGPUDevice, width: u32, height: u32) *Rays {
        if (slot.*) |*rays| {
            if (rays.width == width and rays.height == height) return rays;
            rays.deinit();
        }
        slot.* = .{
            .width = width,
            .height = height,
            .trace = .create(device, width, height, trace_levels, picture_format, "reflection_trace"),
            .reach = .create(device, width, height, trace_levels, reach_format, "reflection_reach"),
        };
        return &slot.*.?;
    }

    fn deinit(self: *Rays) void {
        self.trace.deinit();
        self.reach.deinit();
        if (self.held) |*held| held.deinit();
        self.* = undefined;
    }
};

/// What only a trace over time needs, made on its first frame.
const Settling = struct {
    layout: wgpu.WGPUBindGroupLayout,
    uniforms: wgpu.WGPUBuffer,
    pipeline: wgpu.WGPURenderPipeline,

    fn init(device: wgpu.WGPUDevice, first: wgpu.WGPUBindGroupLayout) Settling {
        const shader = surface_pass.createShaderModule(device, "reflections", @embedFile("../shaders/reflections.wgsl"));
        defer pipeline_share.releaseShaderModule(shader);
        const layout = screen_pass.createLayout(device, "reflections_past", &.{ .uniform, .texture, .texture, .texture, .texture });
        const layouts = [_]wgpu.WGPUBindGroupLayout{ first, layout };
        const pipeline_layout = pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = label("reflections_past"), .bindGroupLayoutCount = layouts.len, .bindGroupLayouts = &layouts });
        defer pipeline_share.releasePipelineLayout(pipeline_layout);
        return .{
            .layout = layout,
            .uniforms = screen_pass.createUniforms(device, "reflections_past", @sizeOf(PastUniforms)),
            .pipeline = createPipelineWith(device, shader, pipeline_layout, &(trace_targets ++ .{held_format}), "fs_trace_over_time", &.{forward.constantEntry("SMALL_THINGS", true)}),
        };
    }

    fn deinit(self: *Settling) void {
        pipeline_share.releaseRenderPipeline(self.pipeline);
        wgpu.wgpuBufferRelease(self.uniforms);
        pipeline_share.releaseBindGroupLayout(self.layout);
        self.* = undefined;
    }
};

const Pipelines = struct {
    nearest_first: wgpu.WGPURenderPipeline,
    nearest_next: wgpu.WGPURenderPipeline,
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
    /// The trace, without and with `Frame.small_things`: a constant of the
    /// pipeline, so the one without is 1.0's to the byte. Each is made on its
    /// first frame.
    traces: [2]?wgpu.WGPURenderPipeline = .{ null, null },
    small_things: bool = false,
    /// Bound to the slots a pass does not read.
    placeholder: Chain,

    width: u32 = 0,
    height: u32 = 0,
    sized: ?Sized = null,
    /// The last two traces. `newest` is the one the next frame's mean goes on from, of
    /// `held_frame`; every run writes the other.
    rays: [2]?Rays = .{ null, null },
    newest: u1 = 0,
    held_frame: ?u64 = null,
    held_world: u64 = 0,
    over_time: ?OverTime = null,
    settling: ?Settling = null,
    /// Whether this frame's pyramid is built: the second run reuses it.
    nearest_ready: bool = false,
    /// Runs that found something glossy, ever (the tests' "costs nothing").
    runs: u64 = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Reflections {
        const shader = surface_pass.createShaderModule(device, "reflections", @embedFile("../shaders/reflections.wgsl"));
        defer pipeline_share.releaseShaderModule(shader);
        const layout = createLayout(device);
        const pipeline_layout = createPipelineLayout(device, layout);
        defer pipeline_share.releasePipelineLayout(pipeline_layout);
        return .{
            .device = device,
            .queue = queue,
            .surfaces = .init(device, &surface_pass.glossy),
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

                .reduce = createPipeline(device, shader, pipeline_layout, &trace_targets, "fs_reduce"),
                .resolve = createPipeline(device, shader, pipeline_layout, &.{picture_format}, "fs_resolve"),
                .copy = createPipeline(device, shader, pipeline_layout, &.{picture_format}, "fs_copy"),
            },
            .placeholder = .create(device, 1, 1, 1, picture_format, "reflection_placeholder"),
        };
    }

    /// Give back all that is of the picture's size; the next frame's mean starts anew.
    pub fn dropSurfaces(self: *Reflections) void {
        if (self.sized) |*sized| sized.deinit();
        self.sized = null;
        self.dropRays();
    }

    fn dropRays(self: *Reflections) void {
        for (&self.rays) |*slot| {
            if (slot.*) |*rays| rays.deinit();
            slot.* = null;
        }
        self.held_frame = null;
    }

    pub fn deinit(self: *Reflections) void {
        self.dropSurfaces();
        if (self.settling) |*settling| settling.deinit();
        self.placeholder.deinit();
        self.surfaces.deinit();
        inline for (@typeInfo(Pipelines).@"struct".field_names) |name| pipeline_share.releaseRenderPipeline(@field(self.pipelines, name));
        for (self.traces) |made| if (made) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        wgpu.wgpuBufferRelease(self.uniform_buffer);
        wgpu.wgpuSamplerRelease(self.sampler);
        pipeline_share.releaseBindGroupLayout(self.layout);
        self.* = undefined;
    }

    /// The trace, without or with what is a single pixel wide.
    pub fn tracePipeline(self: *Reflections, small_things: bool) wgpu.WGPURenderPipeline {
        const way = &self.traces[@intFromBool(small_things)];
        if (way.*) |made| return made;
        const shader = surface_pass.createShaderModule(self.device, "reflections", @embedFile("../shaders/reflections.wgsl"));
        defer pipeline_share.releaseShaderModule(shader);
        const pipeline_layout = createPipelineLayout(self.device, self.layout);
        defer pipeline_share.releasePipelineLayout(pipeline_layout);
        const made = createPipelineWith(self.device, shader, pipeline_layout, &trace_targets, "fs_trace", &.{forward.constantEntry("SMALL_THINGS", small_things)});
        way.* = made;
        return made;
    }

    /// The trace of a picture rebuilt over time.
    pub fn settlingPipeline(self: *Reflections) wgpu.WGPURenderPipeline {
        if (self.settling == null) self.settling = .init(self.device, self.layout);
        return self.settling.?.pipeline;
    }

    /// Before the frame's first `apply`: sizes and numbers.
    pub fn beginFrame(self: *Reflections, frame: Frame) void {
        self.small_things = frame.small_things;
        self.over_time = frame.over_time;
        // One trace is enough for a frame that is a mean of no others.
        if (frame.over_time == null and self.held_frame != null) self.dropRays();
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
                @floatFromInt(Chain.levelsOf(frame.width, frame.height, trace_levels) - 1),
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
    /// not cover: a decal, when `target` itself may hold it). `settles`: these are
    /// the draws whose trace is a mean over time, when the frame has one. Submits;
    /// `target` is free to be drawn into after.
    pub fn apply(
        self: *Reflections,
        pipeline: *forward.ForwardPipeline,
        draws: []const forward.DrawCommand,
        instances: []const gpu_types.InstanceData,
        max_roughness: f32,
        source: wgpu.WGPUTextureView,
        lit: wgpu.WGPUTextureView,
        target: wgpu.WGPUTextureView,
        settles: bool,
    ) void {
        const sized = &self.sized.?;
        const rays = Rays.at(&self.rays[1 - self.newest], self.device, self.width, self.height);
        self.runs += 1;
        var recording = Recording.begin(self, pipeline.depth_view);
        // Into the HDR picture, as every frame with reflections is.
        self.surfaces.record(recording.encoder, pipeline, draws, instances, max_roughness, true, &.{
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
        const over_time = if (settles) self.over_time else null;
        if (over_time) |mean| {
            self.traceOverTime(&recording, tracing, rays, mean);
        } else {
            recording.pass(self.tracePipeline(self.small_things), &.{ rays.trace.levels[0], rays.reach.levels[0] }, tracing);
        }
        for (1..rays.trace.count) |level| {
            recording.pass(self.pipelines.reduce, &.{ rays.trace.levels[level], rays.reach.levels[level] }, .{
                .trace = rays.trace.levels[level - 1],
                .reach = rays.reach.levels[level - 1],
            });
        }
        var resolving = surface;
        resolving.source = source;
        resolving.trace = rays.trace.whole;
        resolving.reach = rays.reach.whole;
        recording.pass(self.pipelines.resolve, &.{target}, resolving);
        recording.submit();
        if (over_time) |mean| {
            self.newest = 1 - self.newest;
            self.held_frame = mean.frame;
            self.held_world = mean.world;
        }
    }

    /// The trace into `rays`, and with it the mean of the last frames', when the frame
    /// before this one left one.
    fn traceOverTime(self: *Reflections, recording: *Recording, tracing: Bindings, rays: *Rays, mean: OverTime) void {
        const pipeline = self.settlingPipeline();
        const settling = &self.settling.?;
        if (rays.held == null) rays.held = .create(self.device, rays.width, rays.height, 1, held_format, "reflection_held");
        const last = &self.rays[self.newest];
        const goes_on = mean.follows and self.held_frame != null and self.held_frame.? +% 1 == mean.frame and self.held_world == mean.world and last.* != null and last.*.?.held != null;
        const uniforms = PastUniforms{ .to_last = math.matToColMajor(mean.to_last), .goes_on = .{ if (goes_on) 1 else 0, if (mean.motion != null) 1 else 0, 0, 0 } };
        wgpu.wgpuQueueWriteBuffer(self.queue, settling.uniforms, 0, &uniforms, @sizeOf(PastUniforms));
        const blank = self.placeholder.whole;
        const past = screen_pass.createGroup(self.device, "reflections_past", settling.layout, &.{
            .{ .uniform = .{ .buffer = settling.uniforms, .size = @sizeOf(PastUniforms) } },
            .{ .view = if (goes_on) last.*.?.trace.whole else blank },
            .{ .view = if (goes_on) last.*.?.reach.whole else blank },
            .{ .view = if (goes_on) last.*.?.held.?.whole else blank },
            .{ .view = if (goes_on) mean.motion orelse blank else blank },
        });
        recording.keep(past);
        recording.passWith(pipeline, &.{ rays.trace.levels[0], rays.reach.levels[0], rays.held.?.whole }, tracing, past);
    }
};

/// Whether any of `draws` can mirror the screen.
pub fn anyGlossy(pipeline: *const forward.ForwardPipeline, draws: []const forward.DrawCommand, instances: []const gpu_types.InstanceData, max_roughness: f32) bool {
    for (draws) |draw| if (surface_pass.isGlossy(draw, instances, surface_pass.smoothUnder(pipeline, draw, max_roughness))) return true;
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
    groups: [pyramid_levels + trace_levels + 3]wgpu.WGPUBindGroup = undefined,
    count: usize = 0,

    fn begin(owner: *const Reflections, depth: wgpu.WGPUTextureView) Recording {
        return .{
            .owner = owner,
            .encoder = wgpu.wgpuDeviceCreateCommandEncoder(owner.device, &.{ .nextInChain = null, .label = label("reflections") }),
            .depth = depth,
        };
    }

    /// `group` is released once the recording is submitted.
    fn keep(self: *Recording, group: wgpu.WGPUBindGroup) void {
        self.groups[self.count] = group;
        self.count += 1;
    }

    /// One full-screen triangle of `pipeline` into `targets`.
    fn pass(self: *Recording, pipeline: wgpu.WGPURenderPipeline, targets: []const wgpu.WGPUTextureView, bindings: Bindings) void {
        self.passWith(pipeline, targets, bindings, null);
    }

    /// The same with group 1 as well.
    fn passWith(self: *Recording, pipeline: wgpu.WGPURenderPipeline, targets: []const wgpu.WGPUTextureView, bindings: Bindings, second: ?wgpu.WGPUBindGroup) void {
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
        self.keep(group);

        var attachments: [3]wgpu.WGPURenderPassColorAttachment = undefined;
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
        if (second) |past| wgpu.wgpuRenderPassEncoderSetBindGroup(render_pass, 1, past, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(render_pass, 3, 1, 0, 0);
        passes.endRender(render_pass);
    }

    fn submit(self: *Recording) void {
        submit_mod.submitEncoder(self.owner.queue, self.encoder, "reflections");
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

/// What the trace writes, and each halving of it.
const trace_targets = [_]wgpu.WGPUTextureFormat{ picture_format, reach_format };

fn createPipelineLayout(device: wgpu.WGPUDevice, layout: wgpu.WGPUBindGroupLayout) wgpu.WGPUPipelineLayout {
    return pipeline_share.pipelineLayout(device, &.{
        .nextInChain = null,
        .label = label("reflections_pl"),
        .bindGroupLayoutCount = 1,
        .bindGroupLayouts = &layout,
    });
}

fn createPipeline(device: wgpu.WGPUDevice, shader: wgpu.WGPUShaderModule, layout: wgpu.WGPUPipelineLayout, formats: []const wgpu.WGPUTextureFormat, fragment_entry: []const u8) wgpu.WGPURenderPipeline {
    return createPipelineWith(device, shader, layout, formats, fragment_entry, &.{});
}

/// `createPipeline` with the shader's `override` constants set.
fn createPipelineWith(device: wgpu.WGPUDevice, shader: wgpu.WGPUShaderModule, layout: wgpu.WGPUPipelineLayout, formats: []const wgpu.WGPUTextureFormat, fragment_entry: []const u8, constants: []const wgpu.WGPUConstantEntry) wgpu.WGPURenderPipeline {
    var targets: [3]wgpu.WGPUColorTargetState = undefined;
    for (targets[0..formats.len], formats) |*target, format| target.* = .{ .nextInChain = null, .format = format, .blend = null, .writeMask = wgpu.WGPUColorWriteMask_All };
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = label("reflections"),
        .layout = layout,
        .vertex = .{ .nextInChain = null, .module = shader, .entryPoint = label("vs_reflect"), .constantCount = 0, .constants = null, .bufferCount = 0, .buffers = null },
        .primitive = .{ .nextInChain = null, .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None, .unclippedDepth = @intFromBool(false) },
        .depthStencil = null,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{ .nextInChain = null, .module = shader, .entryPoint = label(fragment_entry), .constantCount = constants.len, .constants = constants.ptr, .targetCount = formats.len, .targets = &targets },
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
