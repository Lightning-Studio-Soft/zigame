//! The scene's picture, rebuilt at the size of the screen from this frame and
//! the ones before it (docs/RENDERING.md → "Render scale" → "Over time"):
//! `shaders/temporal.wgsl`'s passes and what they keep from frame to frame.
//!
//! A frame goes: `begin` says how many frames of this same view came right
//! before it, `jitter` where in their pixels its samples fall, the scene is
//! drawn there, and `add` adds it to the picture so far. A frame with none
//! before it is drawn with its samples in the middle of their pixels and shown by
//! `upscaler.zig` instead, so one picture alone is always the same picture.
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const pipeline_share = @import("pipeline_share.zig");
const post_pipeline = @import("post_pipeline.zig");
const screen_pass = @import("screen_pass.zig");
const taa_jitter = @import("taa_jitter.zig");
const FrameSize = @import("render_scale.zig").FrameSize;
const Holds = @import("upscaler.zig").Holds;
const math = @import("../math/vec.zig");

const Mat = math.Mat;
const Surface = screen_pass.Surface;

/// Everything that is kept is half floats: light keeps its range, and a count
/// of samples and a depth in metres their three digits.
const format = post_pipeline.hdr_format;

/// How bright a place was on three frames and how far it swings: a byte each.
const unrest_format = wgpu.WGPUTextureFormat_RGBA8Unorm;

/// The most samples a shown pixel counts: more make a still picture no better,
/// and are slower to forget. One that moves loses some every time it is read
/// between its pixels (`past_at` in the shader), and has fewer.
const most_samples: f32 = 8;

/// How much further than its own size asks the textures of a rebuilt picture
/// are sharpened, in mips: what is too fine for one frame's samples is not for
/// those of a whole turn.
pub const texture_bias: f32 = -1;

/// For how many frames the samples of a scene that is drawn at another size say nothing
/// against the past: they fall on other places than before, and stripes as fine as the
/// new pixels are all dark on one frame and all light on the next. After three of them
/// such a place is known (`unrest_of` in `shaders/temporal.wgsl`), and any other says
/// the same as before.
const settling = 3;

/// More seconds than this between two frames and the second starts afresh: a
/// picture taken now and then is a picture of its own.
pub const longest_gap: f32 = 0.25;

/// And so does a camera that looks further aside than this (the cosine of 40
/// degrees) from one frame to the next: a cut to another view.
const widest_turn: f32 = 0.766;

/// `shaders/temporal.wgsl`'s `TemporalUniforms`.
const Uniforms = extern struct {
    reproject: [16]f32,
    reproject_sky: [16]f32,
    size: [4]f32,
    frame: [4]f32,
    depth: [4]f32,
    flags: [4]f32,
    keep: [4]f32,

    comptime {
        std.debug.assert(@sizeOf(Uniforms) == 208);
    }
};

/// What tells a frame that goes on from one that starts.
pub const Now = struct {
    /// The frame's number, one more than the last frame's when nothing came
    /// between, and the world's.
    frame: u64,
    world: u64,
    /// `renderWithSettings`' clock.
    time: f32,
    /// A picture for someone who asked, not a window's next frame.
    readback: bool,
    size: FrameSize,
    /// The camera's view matrix.
    view: Mat,
};

/// What one frame adds.
pub const Inputs = struct {
    /// The scene's picture and depth at the drawn size.
    picture: wgpu.WGPUTextureView,
    depth: wgpu.WGPUTextureView,
    /// Null on a frame where nothing moved by itself.
    velocity: ?wgpu.WGPUTextureView,
    /// Where what has no surface changed (`layer_change.zig`).
    layers: ?wgpu.WGPUTextureView,
    size: FrameSize,
    holds: Holds,
    /// This frame's clip space to the last one's, and the same for the sky.
    reproject: Mat,
    reproject_sky: Mat,
    /// The camera's own projection, without the frame's jitter.
    projection: Mat,
    /// How far the camera was moved, in drawn pixels.
    jitter: [2]f32,
    /// The camera's exposure, in stops.
    exposure: f32 = 0,
    /// 0 … 1.
    sharpness: f32,
};

pub const TemporalUpscaler = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    layout: wgpu.WGPUBindGroupLayout,
    sampler: wgpu.WGPUSampler,
    uniforms: wgpu.WGPUBuffer,
    follow_pipeline: wgpu.WGPURenderPipeline,
    gather_pipeline: wgpu.WGPURenderPipeline,
    /// By what the picture holds: light for the composite, or what the frame's
    /// target shows.
    sharpen_pipelines: [2]wgpu.WGPURenderPipeline,
    /// Bound where a frame has nothing.
    none: Surface,
    /// The last frame's and this one's, in turn.
    pasts: [2]Past = .{ .{}, .{} },
    written: usize = 0,
    /// Where every drawn pixel was, for this frame's own gathering.
    follow: ?Surface = null,
    /// The frame that wrote `pictures[written]`; null before the first.
    last: ?Last = null,
    /// The frame between `begin` and `add`.
    now: Last = undefined,

    const Last = struct {
        frame: u64,
        world: u64,
        time: f32,
        age: u32,
        width: u32,
        height: u32,
        /// Where the camera looked, as a direction in the world.
        ahead: [3]f32,
        /// The size the scene was drawn at, and how many frames of `age` had the same.
        drawn: [2]u32,
        settled: u32,
    };

    /// What one frame leaves for the next.
    const Past = struct {
        /// The picture so far, at the screen's size.
        picture: ?Surface = null,
        /// What every drawn pixel keeps, at the size its frame was drawn at.
        kept: ?Surface = null,
        /// How each has been swinging, at the same size.
        unrest: ?Surface = null,

        fn drop(self: *Past) void {
            Surface.drop(&self.picture);
            Surface.drop(&self.kept);
            Surface.drop(&self.unrest);
        }
    };

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, shown_format: wgpu.WGPUTextureFormat) TemporalUpscaler {
        const layout = screen_pass.createLayout(device, "temporal", &.{ .uniform, .texture, .depth, .exact_texture, .texture, .texture, .texture, .sampler, .texture });
        const source = @embedFile("../shaders/fur_velocity_tag.wgsl") ++ @embedFile("../shaders/temporal.wgsl");
        return .{
            .device = device,
            .queue = queue,
            .layout = layout,
            .sampler = screen_pass.createSampler(device, "temporal"),
            .uniforms = screen_pass.createUniforms(device, "temporal", @sizeOf(Uniforms)),
            .follow_pipeline = screen_pass.createPipeline(device, "temporal", source, layout, "vs_temporal", "fs_follow", &.{ format, format, unrest_format }),
            .gather_pipeline = screen_pass.createPipeline(device, "temporal", source, layout, "vs_temporal", "fs_gather", &.{format}),
            .sharpen_pipelines = .{
                screen_pass.createPipeline(device, "temporal", source, layout, "vs_temporal", "fs_sharpen", &.{format}),
                screen_pass.createPipeline(device, "temporal", source, layout, "vs_temporal", "fs_sharpen", &.{shown_format}),
            },
            .none = Surface.create(device, 1, 1, format, "temporal_none"),
        };
    }

    pub fn deinit(self: *TemporalUpscaler) void {
        self.forget();
        self.none.deinit();
        pipeline_share.releaseRenderPipeline(self.follow_pipeline);
        pipeline_share.releaseRenderPipeline(self.gather_pipeline);
        for (self.sharpen_pipelines) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        wgpu.wgpuBufferRelease(self.uniforms);
        wgpu.wgpuSamplerRelease(self.sampler);
        pipeline_share.releaseBindGroupLayout(self.layout);
        self.* = undefined;
    }

    /// Drop the past and the memory it takes.
    pub fn forget(self: *TemporalUpscaler) void {
        for (&self.pasts) |*past| past.drop();
        Surface.drop(&self.follow);
        self.last = null;
    }

    /// Start a frame: how many of this same view came right before it, one
    /// after another. 0 is a frame without a past.
    pub fn begin(self: *TemporalUpscaler, now: Now) u32 {
        self.now = .{
            .frame = now.frame,
            .world = now.world,
            .time = now.time,
            .age = 0,
            .width = now.size.shown_width,
            .height = now.size.shown_height,
            .ahead = .{ -now.view[0][2], -now.view[1][2], -now.view[2][2] },
            .drawn = .{ now.size.width, now.size.height },
            .settled = 0,
        };
        if (self.last) |last| if (goesOn(last, self.now, now.readback)) {
            self.now.age = last.age +| 1;
            if (std.mem.eql(u32, &last.drawn, &self.now.drawn)) self.now.settled = last.settled +| 1;
        };
        return self.now.age;
    }

    fn goesOn(last: Last, now: Last, readback: bool) bool {
        if (last.frame +% 1 != now.frame or last.world != now.world) return false;
        if (last.width != now.width or last.height != now.height) return false;
        var turned: f32 = 0;
        for (last.ahead, now.ahead) |before, after| turned += before * after;
        if (turned < widest_turn) return false;
        const passed = now.time - last.time;
        // Two pictures of the same moment are the same picture; a window goes
        // on drawing while the game is paused.
        if (passed == 0) return !readback;
        return passed > 0 and passed <= longest_gap;
    }

    /// How far frame `age` of a view is moved, in drawn pixels.
    pub fn jitter(age: u32, size: FrameSize) [2]f32 {
        return taa_jitter.turned(age, turn(size));
    }

    /// How many frames until the samples fall where they fell before: eight
    /// for every shown pixel, in whole fours (`taa_jitter.shuffled`).
    pub fn turn(size: FrameSize) u32 {
        const ratio = size.ratio();
        return 4 * @as(u32, @ceil(std.math.clamp(8 / (ratio[0] * ratio[1]), 8, 128) / 4));
    }

    /// Add the frame that `begin` started to the picture so far, and draw that on
    /// `target`, when there is one. Submitted.
    pub fn add(self: *TemporalUpscaler, inputs: Inputs, target: ?wgpu.WGPUTextureView) void {
        const size = inputs.size;
        const goes_on = self.now.age > 0;
        const last = &self.pasts[self.written];
        const next = &self.pasts[1 - self.written];
        const ratio = size.ratio();
        const settles = self.now.settled < @min(settling, self.now.age);
        const uniforms = Uniforms{
            .reproject = math.matToColMajor(inputs.reproject),
            .reproject_sky = math.matToColMajor(inputs.reproject_sky),
            .size = .{ @floatFromInt(size.width), @floatFromInt(size.height), @floatFromInt(size.shown_width), @floatFromInt(size.shown_height) },
            .frame = .{ inputs.jitter[0], inputs.jitter[1], @exp2(std.math.clamp(inputs.exposure, -24, 24)), inputs.sharpness },
            .depth = .{ inputs.projection[2][2], inputs.projection[3][2], inputs.projection[2][3], inputs.projection[3][3] },
            .flags = .{ if (goes_on) 1 else 0, if (inputs.velocity != null) 1 else 0, if (inputs.layers != null) 1 else 0, if (inputs.holds == .light) 1 else 0 },
            .keep = .{ 1.5 / @sqrt(ratio[0] * ratio[1]), most_samples, if (settles) 1 else 0, 0 },
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.uniforms, 0, &uniforms, @sizeOf(Uniforms));

        const none = self.none.view;
        const follow = Surface.ensure(&self.follow, self.device, size.width, size.height, format, "temporal_follow").view;
        const kept = Surface.ensure(&next.kept, self.device, size.width, size.height, format, "temporal_kept").view;
        const unrest = Surface.ensure(&next.unrest, self.device, size.width, size.height, unrest_format, "temporal_unrest").view;
        const picture = Surface.ensure(&next.picture, self.device, size.shown_width, size.shown_height, format, "temporal_picture").view;
        const past = if (goes_on) last.picture.?.view else none;
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = screen_pass.label("temporal") });
        const groups = [3]wgpu.WGPUBindGroup{
            self.group(inputs, .{ .picture = inputs.picture, .past = past, .notes = if (goes_on) last.kept.?.view else none, .unrest = if (goes_on) last.unrest.?.view else none }),
            self.group(inputs, .{ .picture = inputs.picture, .past = past, .notes = follow, .unrest = unrest }),
            self.group(inputs, .{ .picture = picture, .past = none, .notes = none, .unrest = none }),
        };
        screen_pass.draw(encoder, "temporal_follow", self.follow_pipeline, groups[0], &.{ follow, kept, unrest });
        screen_pass.draw(encoder, "temporal_gather", self.gather_pipeline, groups[1], &.{picture});
        if (target) |view| screen_pass.draw(encoder, "temporal_sharpen", self.sharpen_pipelines[@backingInt(inputs.holds)], groups[2], &.{view});
        submit.submitEncoder(self.queue, encoder, "temporal");
        for (groups) |made| wgpu.wgpuBindGroupRelease(made);
        self.written = 1 - self.written;
        self.last = self.now;
    }

    /// What a pass reads besides the frame's own depth and motion.
    const Reads = struct {
        picture: wgpu.WGPUTextureView,
        past: wgpu.WGPUTextureView,
        notes: wgpu.WGPUTextureView,
        unrest: wgpu.WGPUTextureView,
    };

    fn group(self: *TemporalUpscaler, inputs: Inputs, reads: Reads) wgpu.WGPUBindGroup {
        return screen_pass.createGroup(self.device, "temporal", self.layout, &.{
            .{ .uniform = .{ .buffer = self.uniforms, .size = @sizeOf(Uniforms) } },
            .{ .view = reads.picture },
            .{ .view = inputs.depth },
            .{ .view = inputs.velocity orelse self.none.view },
            .{ .view = reads.past },
            .{ .view = reads.notes },
            .{ .view = inputs.layers orelse self.none.view },
            .{ .sampler = self.sampler },
            .{ .view = reads.unrest },
        });
    }
};

test {
    _ = @import("temporal_upscaler_tests.zig");
}
