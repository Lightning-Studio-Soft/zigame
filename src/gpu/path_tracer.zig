//! **The picture as light itself would make it** (docs/RENDERING.md → "Path
//! tracing"): paths followed back from the camera through `gpu/trace_scene.zig`,
//! many a pixel. Seconds a picture, so it is for a still: what the quick ways of
//! lighting are held against, and a door of its own (`zigame screenshot
//! --path-traced`).
//!
//! The picture is made in bands of rows, and a band in short pieces of work for the
//! graphics card (`path_pieces.zig`): nothing else on the screen has to wait. For a
//! window that goes on drawing it is made a few pieces at a time (`path_job.zig`).
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const blocking_io = @import("../util/blocking_io.zig");
const compute = @import("compute.zig");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const submit = @import("submit.zig");
const gpu_errors = @import("gpu_errors.zig");
const log = @import("../util/log.zig").scoped(.gpu);
const path_pieces = @import("path_pieces.zig");
const trace_pass = @import("trace_pass.zig");
const trace_scene = @import("trace_scene.zig");
const gpu_types = @import("gpu_types.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const post_pipeline = @import("post_pipeline.zig");
const forward_pipeline = @import("forward_pipeline.zig");

const Mat = zm.Mat;
const text = trace_pass.text;

pub const shader = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++
    @embedFile("../shaders/trace_scene.wgsl") ++ @embedFile("../shaders/path_tracer.wgsl");
pub const shown_shader = forward_pipeline.sky_air_shader_src ++ @embedFile("../shaders/path_shown.wgsl");

/// How a picture is made. The more samples, the less grain and the longer it takes.
pub const Options = struct {
    samples: u32 = default_samples,
    /// How often light may bounce on its way from a lit surface to the camera.
    bounces: u32 = 12,
    /// Samples fall anywhere in their pixel, which smooths edges; otherwise in its middle.
    jitter: bool = true,
    /// Surfaces show their colour and no shine: a test's.
    matte: bool = false,
    /// How rough a surface at least is once a matte one lies between it and the
    /// camera: a mirror's glint on a wall is grain for hours, and a soft spot after this.
    blunt: f32 = 0.3,
    /// Samples a piece of work takes; 0: as many as the graphics card is quick to make.
    piece: u32 = 0,
    /// Which part of the picture this render makes.
    part: Part = .whole,
};

/// What one render does of a path-traced picture.
pub const Part = enum {
    /// All of it.
    whole,
    /// It gets everything ready and shows nothing: the paths are followed after it,
    /// a little at a time (`path_job.PathJob`).
    start,
    /// It shows the picture whose paths are followed.
    end,
};

pub const default_samples: u32 = 256;
pub const most_samples: u32 = 65536;
pub const most_bounces: u32 = 64;

/// What rays read of the camera and of the sky's light (`ForwardPipeline`'s own).
pub const Sky = struct {
    scene: wgpu.WGPUBuffer,
    environment: wgpu.WGPUBuffer,
    specular: wgpu.WGPUTextureView,
    sampler: wgpu.WGPUSampler,
};

/// What the sky behind a picture and the air before it are drawn with: the very
/// things the render that shows it drew them with, whose air is its own.
pub const Around = struct {
    scene: wgpu.WGPUBuffer,
    environment: wgpu.WGPUBuffer,
    /// What the scene's shaders have as `env_background`, and an HDRI sky's picture.
    background: wgpu.WGPUTextureView,
    panorama: wgpu.WGPUTextureView,
    sampler: wgpu.WGPUSampler,
};

pub const Picture = struct {
    /// As of its last `commit`.
    scene: *trace_scene.TraceScene,
    sky: Sky,
    /// Where the camera is, and its view-projection `undone`.
    eye: [3]f32,
    to_world: Mat,
    width: u32,
    height: u32,
    options: Options = .{},
};

/// Where a picture is shown: over the opaque pass's colour, by its depth.
pub const Target = struct {
    color: wgpu.WGPUTextureView,
    depth: wgpu.WGPUTextureView,
    format: wgpu.WGPUTextureFormat,
    /// The colour is linear light for the post passes, not a finished picture.
    hdr: bool,
    around: Around,
};

/// Pixels a band holds at most: 48 MiB of sums.
const most_band_pixels: u32 = 3 << 20;
/// How long one piece of work should take the graphics card at most.
pub const wanted_ns: u64 = 50 * std.time.ns_per_ms;
/// How often a piece is given to the graphics card before it is said to refuse it.
const tries = 3;

const flag_jitter: u32 = 1;
const flag_matte: u32 = 2;

/// `PathFrame` in the shader.
const Frame = extern struct {
    to_world: [16]f32,
    eye: [3]f32,
    spare: u32 = 0,
    size: [2]u32,
    first_row: u32,
    bounces: u32,
    corner: [2]u32,
    extent: [2]u32,
    first_sample: u32,
    samples: u32,
    flags: u32,
    blunt: f32,
};

/// A camera's view-projection turned round: from the screen to places measured
/// from the camera at `eye`. With places in the world, one far from zero would
/// have no digits left for its near plane, and look a little to the side.
pub fn undone(view_proj: Mat, eye: [3]f32) Mat {
    return zm.inverse(zm.mul(zm.translation(eye[0], eye[1], eye[2]), view_proj));
}

/// `ShownFrame` in the shader.
const Shown = extern struct {
    to_world: [16]f32,
    size: [2]u32,
    first_row: u32,
    samples: u32,
};

pub const PathTracer = struct {
    allocator: std.mem.Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    layout: wgpu.WGPUBindGroupLayout,
    /// What shows a picture: its numbers and this render's, and the panorama.
    shown_layouts: [2]wgpu.WGPUBindGroupLayout,
    pipeline: ?wgpu.WGPUComputePipeline = null,
    /// Into a finished picture, and into linear light.
    shown_pipelines: [2]?ShownPipeline = .{ null, null },
    frame: wgpu.WGPUBuffer,
    shown: wgpu.WGPUBuffer,
    sums: ?wgpu.WGPUBuffer = null,
    seen: ?wgpu.WGPUBuffer = null,
    room: u32 = 0,
    /// What the longest piece of the last picture took the graphics card.
    longest_ns: u64 = 0,
    /// The graphics card's own clock, and whether it is believed.
    clock: passes.FrameClock = .{},
    card: path_pieces.CardClock = .{},

    const ShownPipeline = struct { format: wgpu.WGPUTextureFormat, handle: wgpu.WGPURenderPipeline };

    /// Rows of a picture whose samples are being summed.
    pub const Band = struct {
        pieces: path_pieces.Pieces,
        /// The sky's textures stay for as long as this names them.
        group: wgpu.WGPUBindGroup,
        /// The scene's own, good until something in it changes.
        scene_group: wgpu.WGPUBindGroup,

        pub fn deinit(self: *Band) void {
            wgpu.wgpuBindGroupRelease(self.group);
            self.* = undefined;
        }
    };

    pub fn init(allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) PathTracer {
        return .{
            .allocator = allocator,
            .device = device,
            .queue = queue,
            .layout = trace_pass.bindGroupLayout(device, "path_tracer", &.{
                compute.uniformBufferEntry(0),
                compute.uniformBufferEntry(8),
                trace_pass.textureEntry(9, wgpu.WGPUTextureViewDimension_2D, wgpu.WGPUTextureSampleType_Float),
                trace_pass.samplerEntry(12),
                compute.uniformBufferEntry(20),
                compute.storageBufferEntry(21, false),
                compute.storageBufferEntry(22, false),
            }),
            .shown_layouts = .{
                trace_pass.bindGroupLayout(device, "path_shown", &.{
                    inFragment(compute.uniformBufferEntry(0)),
                    inFragment(compute.uniformBufferEntry(8)),
                    inFragment(trace_pass.textureEntry(10, wgpu.WGPUTextureViewDimension_2D, wgpu.WGPUTextureSampleType_Float)),
                    inFragment(trace_pass.samplerEntry(12)),
                    inFragment(compute.uniformBufferEntry(20)),
                    inFragment(compute.storageBufferEntry(21, true)),
                    inFragment(compute.storageBufferEntry(22, true)),
                    inFragment(trace_pass.textureEntry(23, wgpu.WGPUTextureViewDimension_2D, wgpu.WGPUTextureSampleType_Depth)),
                }),
                trace_pass.bindGroupLayout(device, "path_shown_panorama", &.{
                    inFragment(trace_pass.textureEntry(0, wgpu.WGPUTextureViewDimension_2D, wgpu.WGPUTextureSampleType_Float)),
                }),
            },
            .frame = compute.createUniformBuffer(device, "path_frame", std.mem.asBytes(&std.mem.zeroes(Frame))),
            .shown = compute.createUniformBuffer(device, "path_shown", std.mem.asBytes(&std.mem.zeroes(Shown))),
        };
    }

    pub fn deinit(self: *PathTracer) void {
        if (self.pipeline) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
        for (self.shown_pipelines) |held| if (held) |one| pipeline_share.releaseRenderPipeline(one.handle);
        self.clock.deinit();
        trace_pass.dropBuffer(self.sums);
        trace_pass.dropBuffer(self.seen);
        trace_pass.dropBuffer(self.frame);
        trace_pass.dropBuffer(self.shown);
        pipeline_share.releaseBindGroupLayout(self.layout);
        for (self.shown_layouts) |layout| pipeline_share.releaseBindGroupLayout(layout);
        self.* = undefined;
    }

    /// Make `picture` and show it in `target`. Answers when it is done.
    pub fn paint(self: *PathTracer, picture: Picture, target: Target) !void {
        self.longest_ns = 0;
        const rows = bandRows(picture);
        var first_row: u32 = 0;
        while (first_row < picture.height) : (first_row += rows) {
            const count = @min(rows, picture.height - first_row);
            try self.trace(picture, first_row, count);
            self.show(picture, target, first_row, count);
        }
    }

    /// How many rows of `picture` are made at a time.
    pub fn bandRows(picture: Picture) u32 {
        return std.math.clamp(most_band_pixels / @max(picture.width, 1), 1, @max(picture.height, 1));
    }

    /// Sum the samples of the picture's rows from `first_row` on into `sums`.
    pub fn trace(self: *PathTracer, picture: Picture, first_row: u32, rows: u32) !void {
        var band = try self.begin(picture, first_row, rows);
        defer band.deinit();
        while (try self.step(picture, &band)) |_| {}
    }

    /// Get ready to sum the samples of the picture's rows from `first_row` on:
    /// `step` does, until it answers null. One band at a time.
    pub fn begin(self: *PathTracer, picture: Picture, first_row: u32, rows: u32) !Band {
        const scene_group = try picture.scene.bindGroup();
        self.makeRoom(picture.width * rows);
        if (self.pipeline == null) self.pipeline = trace_pass.pipeline(self.device, "path_tracer", shader, "follow_paths", &.{ self.layout, picture.scene.layout }, &.{.{ .name = "TRACE_SMOOTH", .value = 1 }});
        const pixels: u64 = @as(u64, picture.width) * rows;
        return .{
            .pieces = .{
                .width = picture.width,
                .first_row = first_row,
                .rows = rows,
                .samples = std.math.clamp(picture.options.samples, 1, most_samples),
                .wanted_ns = wanted_ns,
                .always = picture.options.piece,
            },
            .group = trace_pass.bindGroup(self.device, "path_tracer", self.layout, &.{
                trace_pass.bufferEntry(0, picture.sky.scene, 0, @sizeOf(gpu_types.SceneUniforms)),
                trace_pass.bufferEntry(8, picture.sky.environment, 0, @sizeOf(env_uniforms.EnvUniforms)),
                trace_pass.viewEntry(9, picture.sky.specular),
                trace_pass.samplerBinding(12, picture.sky.sampler),
                trace_pass.bufferEntry(20, self.frame, 0, @sizeOf(Frame)),
                trace_pass.bufferEntry(21, self.sums.?, 0, pixels * 16),
                trace_pass.bufferEntry(22, self.seen.?, 0, pixels * 16),
            }),
            .scene_group = scene_group,
        };
    }

    /// Make the next piece of `band` and answer how long that took by the clock on the
    /// wall, or null when every sample is in the sums.
    pub fn step(self: *PathTracer, picture: Picture, band: *Band) !?u64 {
        const piece = band.pieces.next() orelse return null;
        const frame = Frame{
            .to_world = matToColumns(picture.to_world),
            .eye = picture.eye,
            .size = .{ picture.width, picture.height },
            .first_row = band.pieces.first_row,
            .bounces = @min(picture.options.bounces, most_bounces),
            .corner = piece.corner,
            .extent = piece.extent,
            .first_sample = piece.first_sample,
            .samples = piece.samples,
            .flags = (if (picture.options.jitter) flag_jitter else 0) | (if (picture.options.matte) flag_matte else 0),
            .blunt = picture.options.blunt,
        };
        // Who times this whole render has the passes' clock already.
        const timed = !passes.isTiming();
        if (timed) self.clock.beginTimes(self.allocator, self.device, self.queue);
        defer if (timed) self.clock.end();
        const began = now();
        try self.dispatch(&frame, band.group, band.scene_group);
        const ended = now();
        const counts = self.card.counts(if (timed) self.told() else null, ended -| began, ended);
        self.longest_ns = @max(self.longest_ns, counts);
        band.pieces.done(piece, counts);
        return ended -| began;
    }

    /// What the graphics card says of the piece it has just made, or null when it says nothing.
    fn told(self: *PathTracer) ?path_pieces.CardClock.Told {
        self.clock.end();
        self.clock.finish();
        const frame = self.clock.latest() orelse return null;
        return .{ .took_ns = frame.span_ns orelse return null, .ended_ns = frame.ended_ns orelse return null };
    }

    fn now() u64 {
        return @intCast(@max(std.Io.Timestamp.now(blocking_io.io(), .awake).nanoseconds, 0));
    }

    /// Have the graphics card make one piece, and wait for it.
    fn dispatch(self: *PathTracer, frame: *const Frame, group: wgpu.WGPUBindGroup, scene_group: wgpu.WGPUBindGroup) !void {
        wgpu.wgpuQueueWriteBuffer(self.queue, self.frame, 0, frame, @sizeOf(Frame));
        // A GPU error, whoever's work it was in, has the next submission dropped:
        // without a second try the picture had a hole there.
        for (0..tries) |refused| {
            if (gpu_errors.deviceLost()) break;
            const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = text("path_tracer") });
            const pass = trace_pass.begin(encoder, "path_tracer");
            wgpu.wgpuComputePassEncoderSetPipeline(pass, self.pipeline.?);
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, trace_scene.group_index, scene_group, 0, null);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (frame.extent[0] + 7) / 8, (frame.extent[1] + 7) / 8, 1);
            trace_pass.end(pass);
            if (!submit.submitEncoderChecked(self.queue, encoder, "path_tracer")) continue;
            // One piece at a time: a queue of them would hold up everything else.
            _ = wgpu.wgpuDevicePoll(self.device, @intFromBool(true), null);
            if (gpu_errors.deviceLost()) break;
            gpu_errors.madeAgain(@intCast(refused));
            return;
        }
        if (gpu_errors.deviceLost()) {
            log.err("The graphics card stopped answering while it followed light's paths, so there is no picture. Restart zigame, then ask for fewer samples or a smaller picture.", .{});
            return error.DeviceLost;
        }
        log.err("The graphics card can't follow light's paths here (its error is above), so there is no picture.", .{});
        return error.WorkRefused;
    }

    /// Show the rows whose samples were summed last.
    pub fn show(self: *PathTracer, picture: Picture, target: Target, first_row: u32, rows: u32) void {
        const slot = &self.shown_pipelines[@intFromBool(target.hdr)];
        if (slot.*) |held| if (held.format != target.format) {
            pipeline_share.releaseRenderPipeline(held.handle);
            slot.* = null;
        };
        if (slot.* == null) slot.* = .{ .format = target.format, .handle = self.shownPipeline(target) };
        const frame = Shown{
            .to_world = matToColumns(picture.to_world),
            .size = .{ picture.width, picture.height },
            .first_row = first_row,
            .samples = std.math.clamp(picture.options.samples, 1, most_samples),
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.shown, 0, &frame, @sizeOf(Shown));
        const pixels: u64 = @as(u64, picture.width) * rows;
        const around = &target.around;
        const groups = [2]wgpu.WGPUBindGroup{
            trace_pass.bindGroup(self.device, "path_shown", self.shown_layouts[0], &.{
                trace_pass.bufferEntry(0, around.scene, 0, @sizeOf(gpu_types.SceneUniforms)),
                trace_pass.bufferEntry(8, around.environment, 0, @sizeOf(env_uniforms.EnvUniforms)),
                trace_pass.viewEntry(10, around.background),
                trace_pass.samplerBinding(12, around.sampler),
                trace_pass.bufferEntry(20, self.shown, 0, @sizeOf(Shown)),
                trace_pass.bufferEntry(21, self.sums.?, 0, pixels * 16),
                trace_pass.bufferEntry(22, self.seen.?, 0, pixels * 16),
                trace_pass.viewEntry(23, target.depth),
            }),
            trace_pass.bindGroup(self.device, "path_shown_panorama", self.shown_layouts[1], &.{trace_pass.viewEntry(0, around.panorama)}),
        };
        defer for (groups) |group| wgpu.wgpuBindGroupRelease(group);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = text("path_shown") });
        const attachment = wgpu.WGPURenderPassColorAttachment{
            .view = target.color,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        const pass = passes.beginRender(encoder, &.{
            .nextInChain = null,
            .label = text("path_shown"),
            .colorAttachmentCount = 1,
            .colorAttachments = &attachment,
            .depthStencilAttachment = null,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, slot.*.?.handle);
        for (groups, 0..) |group, index| wgpu.wgpuRenderPassEncoderSetBindGroup(pass, @intCast(index), group, 0, null);
        wgpu.wgpuRenderPassEncoderSetScissorRect(pass, 0, first_row, picture.width, rows);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        passes.endRender(pass);
        submit.submitEncoder(self.queue, encoder, "path_shown");
    }

    fn shownPipeline(self: *PathTracer, target: Target) wgpu.WGPURenderPipeline {
        var wgsl = wgpu.WGPUShaderSourceWGSL{
            .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
            .code = text(shown_shader),
        };
        const module = pipeline_share.shaderModule(self.device, &.{ .nextInChain = @ptrCast(&wgsl), .label = text("path_shown") });
        defer pipeline_share.releaseShaderModule(module);
        const pipeline_layout = pipeline_share.pipelineLayout(self.device, &.{
            .nextInChain = null,
            .label = text("path_shown"),
            .bindGroupLayoutCount = self.shown_layouts.len,
            .bindGroupLayouts = &self.shown_layouts,
        });
        defer pipeline_share.releasePipelineLayout(pipeline_layout);
        const over = wgpu.WGPUBlendComponent{ .operation = wgpu.WGPUBlendOperation_Add, .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha };
        const blend = wgpu.WGPUBlendState{ .color = over, .alpha = over };
        const color = wgpu.WGPUColorTargetState{ .nextInChain = null, .format = target.format, .blend = &blend, .writeMask = wgpu.WGPUColorWriteMask_All };
        return pipeline_share.renderPipeline(self.device, &.{
            .nextInChain = null,
            .label = text("path_shown"),
            .layout = pipeline_layout,
            .vertex = .{ .nextInChain = null, .module = module, .entryPoint = text("vs_shown"), .constantCount = 0, .constants = null, .bufferCount = 0, .buffers = null },
            .primitive = .{ .nextInChain = null, .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None, .unclippedDepth = @intFromBool(false) },
            .depthStencil = null,
            .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
            .fragment = &.{ .nextInChain = null, .module = module, .entryPoint = text(if (target.hdr) "fs_shown_hdr" else "fs_shown"), .constantCount = 0, .constants = null, .targetCount = 1, .targets = &color },
        });
    }

    fn makeRoom(self: *PathTracer, pixels: u32) void {
        if (pixels <= self.room) return;
        trace_pass.dropBuffer(self.sums);
        trace_pass.dropBuffer(self.seen);
        self.sums = compute.createStorageBuffer(self.device, "path_sums", @as(u64, pixels) * 16);
        self.seen = compute.createStorageBuffer(self.device, "path_seen", @as(u64, pixels) * 16);
        self.room = pixels;
    }
};

fn inFragment(entry: wgpu.WGPUBindGroupLayoutEntry) wgpu.WGPUBindGroupLayoutEntry {
    var moved = entry;
    moved.visibility = wgpu.WGPUShaderStage_Fragment;
    return moved;
}

fn matToColumns(matrix: Mat) [16]f32 {
    return @bitCast(@import("../math/vec.zig").matToColMajor(matrix));
}

test {
    _ = @import("path_tracer_tests.zig");
    _ = @import("path_job.zig");
    _ = @import("path_pieces.zig");
}
