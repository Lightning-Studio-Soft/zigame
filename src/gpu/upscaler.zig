//! The scene's picture, made the size of the screen (docs/RENDERING.md →
//! "Render scale"). A frame whose scene is drawn at another size than it is
//! shown at ends its scene here: a frame with post-processing before bloom and
//! the composite (`light`), one without straight onto its target (`show`).
//!
//! Nothing is made until a frame is drawn at another size.
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const pipeline_share = @import("pipeline_share.zig");
const post_pipeline = @import("post_pipeline.zig");
const screen_pass = @import("screen_pass.zig");
const FrameSize = @import("render_scale.zig").FrameSize;

const Surface = screen_pass.Surface;

/// `shaders/upscale.wgsl`'s `UpscaleUniforms`.
const Uniforms = extern struct {
    size: [4]f32,
    flags: [4]f32,

    comptime {
        std.debug.assert(@sizeOf(Uniforms) == 32);
    }
};

/// Which way the size goes.
const Way = enum { enlarge, reduce };

/// What a picture holds: light, or what a screen shows.
pub const Holds = enum { light, shown };

pub const Upscaler = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// The frame's target format.
    shown_format: wgpu.WGPUTextureFormat,
    layout: wgpu.WGPUBindGroupLayout,
    uniforms: wgpu.WGPUBuffer,
    /// By what the picture holds and which way it goes; made on first use.
    pipelines: [2][2]?wgpu.WGPURenderPipeline = @splat(@splat(null)),
    /// Where a frame without post-processing draws its scene.
    screen: ?Surface = null,
    /// The picture at the screen's size, for the composite: `light` fills it, or
    /// `TemporalUpscaler.add`. Nothing in it is read by a later frame, so every
    /// line of frames has the same one.
    whole: ?Surface = null,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, shown_format: wgpu.WGPUTextureFormat) Upscaler {
        return .{
            .device = device,
            .queue = queue,
            .shown_format = shown_format,
            .layout = screen_pass.createLayout(device, "upscale", &.{ .uniform, .texture }),
            .uniforms = screen_pass.createUniforms(device, "upscale_uniforms", @sizeOf(Uniforms)),
        };
    }

    /// Every pipeline now, instead of as frames ask for them.
    pub fn warmUp(self: *Upscaler) void {
        for (std.enums.values(Holds)) |holds| for (std.enums.values(Way)) |way| {
            _ = self.pipelineFor(holds, way);
        };
    }

    pub fn deinit(self: *Upscaler) void {
        self.dropSurfaces();
        for (self.pipelines) |ways| for (ways) |made| if (made) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        wgpu.wgpuBufferRelease(self.uniforms);
        pipeline_share.releaseBindGroupLayout(self.layout);
        self.* = undefined;
    }

    /// Give back the pictures: for a window that draws at its own size again.
    pub fn dropSurfaces(self: *Upscaler) void {
        Surface.drop(&self.screen);
        Surface.drop(&self.whole);
    }

    /// Where a frame without post-processing draws its scene: the target's own
    /// format, so everything in it draws as it does on the target. `show`
    /// ends it.
    pub fn screenView(self: *Upscaler, size: FrameSize) wgpu.WGPUTextureView {
        return Surface.ensure(&self.screen, self.device, size.width, size.height, self.shown_format, "upscale_screen").view;
    }

    /// The finished `screenView` onto the frame's own `target`, submitted.
    pub fn show(self: *Upscaler, size: FrameSize, target: wgpu.WGPUTextureView) void {
        self.run(size, self.screen.?.view, .shown, target);
    }

    /// Where the picture at the screen's size goes, in linear light: what bloom
    /// and the composite read.
    pub fn wholeView(self: *Upscaler, size: FrameSize) wgpu.WGPUTextureView {
        return Surface.ensure(&self.whole, self.device, size.shown_width, size.shown_height, post_pipeline.hdr_format, "upscale_whole").view;
    }

    /// `picture`, linear light at the drawn size, onto `wholeView`. Submitted.
    pub fn light(self: *Upscaler, size: FrameSize, picture: wgpu.WGPUTextureView) wgpu.WGPUTextureView {
        const whole = self.wholeView(size);
        self.run(size, picture, .light, whole);
        return whole;
    }

    fn run(self: *Upscaler, size: FrameSize, picture: wgpu.WGPUTextureView, holds: Holds, target: wgpu.WGPUTextureView) void {
        const uniforms = Uniforms{
            .size = .{ @floatFromInt(size.width), @floatFromInt(size.height), @floatFromInt(size.shown_width), @floatFromInt(size.shown_height) },
            .flags = .{ if (holds == .light) 1 else 0, 0, 0, 0 },
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.uniforms, 0, &uniforms, @sizeOf(Uniforms));
        const group = screen_pass.createGroup(self.device, "upscale", self.layout, &.{ .{ .uniform = .{ .buffer = self.uniforms, .size = @sizeOf(Uniforms) } }, .{ .view = picture } });
        defer wgpu.wgpuBindGroupRelease(group);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = screen_pass.label("upscale") });
        // A picture that is the right size already is handed on as it is.
        screen_pass.draw(encoder, "upscale", self.pipelineFor(holds, if (size.width >= size.shown_width) .reduce else .enlarge), group, &.{target});
        submit.submitEncoder(self.queue, encoder, "upscale");
    }

    fn pipelineFor(self: *Upscaler, holds: Holds, way: Way) wgpu.WGPURenderPipeline {
        const slot = &self.pipelines[@backingInt(holds)][@backingInt(way)];
        if (slot.* == null) slot.* = screen_pass.createPipeline(
            self.device,
            "upscale",
            @embedFile("../shaders/upscale.wgsl"),
            self.layout,
            "vs_upscale",
            switch (way) {
                .enlarge => "fs_enlarge",
                .reduce => "fs_reduce",
            },
            &.{if (holds == .light) post_pipeline.hdr_format else self.shown_format},
        );
        return slot.*.?;
    }
};
