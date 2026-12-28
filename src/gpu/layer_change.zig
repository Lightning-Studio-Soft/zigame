//! Where the picture's past must not be trusted because of what has no surface
//! to follow (docs/RENDERING.md → "Screen-space effects" → "Motion vectors"):
//! particles, glass and the other blended layers leave neither a depth nor a
//! motion vector. The picture's luma is kept before the first of them is drawn,
//! and compared after the last (`shaders/layer_change.wgsl`): what the layers
//! added, against what they added on the last frame. Whatever keeps a history
//! (TAA, the upscaler) takes this frame's pixel where that changed, so a spark
//! keeps its light and leaves no trail, and a window that stands still goes on
//! being smoothed. Half size, and only on frames that have such a layer or had
//! one on the frame before.
//!
//! Sprites and tile maps are no such layer: they are followed by vectors of their
//! own (`sprite_motion.zig`), and what they add to the picture is left out.
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const pipeline_share = @import("pipeline_share.zig");
const screen_pass = @import("screen_pass.zig");
const moved_panes = @import("moved_panes.zig");
const math = @import("../math/vec.zig");

const Surface = screen_pass.Surface;

const surface_format = wgpu.WGPUTextureFormat_R16Float;
const layer_format = wgpu.WGPUTextureFormat_RG16Float;

const Uniforms = extern struct {
    reproject: [16]f32,
    frame: [4]f32,
    /// .x how many of `moved` there are.
    counts: [4]f32 = @splat(0),
    moved: [moved_panes.most]moved_panes.Rect = @splat(@splat(0)),
};

/// When a frame's luma is kept. A frame needs no more of them than tell what its
/// layers added: the first when one is drawn before the sprites, the last when
/// there are sprites, and the one between with both.
pub const Moment = enum {
    /// Before the first layer.
    surfaces,
    before_sprites,
    after_sprites,
};

/// What one frame's comparison reads.
pub const Inputs = struct {
    /// The picture with every layer in it, and the main pass's depth.
    picture: wgpu.WGPUTextureView,
    depth: wgpu.WGPUTextureView,
    velocity: ?wgpu.WGPUTextureView,
    width: u32,
    height: u32,
    /// This frame's clip space to the last frame's (`velocity_pass.reprojection`).
    reproject: math.Mat,
    /// The frame's number and world: the last answer is only good for the
    /// frame right after it.
    frame: u64,
    world: u64,
    /// Whether the frame drew a layer at all.
    any: bool,
    /// Where a see-through thing moved by itself.
    moved: moved_panes.Rects = .{},
};

pub const LayerChange = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    layout: wgpu.WGPUBindGroupLayout,
    sampler: wgpu.WGPUSampler,
    uniforms: wgpu.WGPUBuffer,
    surfaces_pipeline: wgpu.WGPURenderPipeline,
    layers_pipeline: wgpu.WGPURenderPipeline,
    placeholder: Surface,
    /// This frame's lumas, by the `Moment` they were kept at, and which were.
    lumas: std.EnumArray(Moment, ?Surface) = .initFill(null),
    kept: std.EnumSet(Moment) = .{},
    /// Two frames' answers in turn.
    layers: [2]?Surface = .{ null, null },
    written: usize = 0,
    /// The frame and world `layers[written]` is of, and whether that frame drew
    /// any layer; null before the first.
    last: ?struct { frame: u64, world: u64, any: bool } = null,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) LayerChange {
        const layout = screen_pass.createLayout(device, "layer_change", &.{ .uniform, .texture, .depth, .texture, .texture, .exact_texture, .sampler, .texture, .texture });
        const source = @embedFile("../shaders/fur_velocity_tag.wgsl") ++ @embedFile("../shaders/layer_change.wgsl");
        return .{
            .device = device,
            .queue = queue,
            .layout = layout,
            .sampler = screen_pass.createSampler(device, "layer_change"),
            .uniforms = screen_pass.createUniforms(device, "layer_change", @sizeOf(Uniforms)),
            .surfaces_pipeline = screen_pass.createPipeline(device, "layer_change", source, layout, "vs_layer", "fs_surfaces", &.{surface_format}),
            .layers_pipeline = screen_pass.createPipeline(device, "layer_change", source, layout, "vs_layer", "fs_layers", &.{layer_format}),
            .placeholder = Surface.create(device, 1, 1, layer_format, "layer_change_none"),
        };
    }

    pub fn deinit(self: *LayerChange) void {
        self.dropSurfaces();
        self.placeholder.deinit();
        pipeline_share.releaseRenderPipeline(self.surfaces_pipeline);
        pipeline_share.releaseRenderPipeline(self.layers_pipeline);
        wgpu.wgpuBufferRelease(self.uniforms);
        wgpu.wgpuSamplerRelease(self.sampler);
        pipeline_share.releaseBindGroupLayout(self.layout);
    }

    /// Give back what is as large as a picture; the next frame has no past.
    pub fn dropSurfaces(self: *LayerChange) void {
        for (&self.lumas.values) |*luma| Surface.drop(luma);
        for (&self.layers) |*layer| Surface.drop(layer);
        self.last = null;
    }

    /// Whether the frame before `frame` drew a layer: this one looks where it
    /// went, with or without one of its own.
    pub fn lingers(self: *const LayerChange, frame: u64, world: u64) bool {
        return self.follows(frame, world) and self.last.?.any;
    }

    fn follows(self: *const LayerChange, frame: u64, world: u64) bool {
        const last = self.last orelse return false;
        return last.frame +% 1 == frame and last.world == world;
    }

    /// Forget what an earlier frame kept and never compared.
    pub fn beginFrame(self: *LayerChange) void {
        self.kept = .{};
    }

    /// Keep the luma of `picture` as it is at `moment`.
    pub fn takeLuma(self: *LayerChange, moment: Moment, picture: wgpu.WGPUTextureView, depth: wgpu.WGPUTextureView, width: u32, height: u32) void {
        // Another size keeps the last frame's answer: it is read by where on the
        // picture something is, not by its texel.
        const target = Surface.ensure(self.lumas.getPtr(moment), self.device, (width + 1) / 2, (height + 1) / 2, surface_format, "layer_change_luma");
        const uniforms = Uniforms{ .reproject = math.matToColMajor(math.identity()), .frame = .{ @floatFromInt(width), @floatFromInt(height), 0, 0 } };
        self.run("layer_surfaces", self.surfaces_pipeline, target.view, &uniforms, picture, depth, null, null);
        self.kept.insert(moment);
    }

    /// Compare the picture, every layer in it, with the last frame's: the
    /// answer's green is how much of the light there is news, 0 to 1.
    pub fn takeLayers(self: *LayerChange, inputs: Inputs) wgpu.WGPUTextureView {
        const follows_last = self.follows(inputs.frame, inputs.world) and self.layers[self.written] != null;
        const read = self.written;
        const write = 1 - read;
        const target = Surface.ensure(&self.layers[write], self.device, (inputs.width + 1) / 2, (inputs.height + 1) / 2, layer_format, "layer_change");
        const uniforms = Uniforms{
            .reproject = math.matToColMajor(inputs.reproject),
            .frame = .{ @floatFromInt(inputs.width), @floatFromInt(inputs.height), if (inputs.velocity != null) 1 else 0, if (follows_last) 1 else 0 },
            .counts = .{ @floatFromInt(inputs.moved.count), 0, 0, 0 },
            .moved = inputs.moved.items,
        };
        const before: ?wgpu.WGPUTextureView = if (follows_last) self.layers[read].?.view else null;
        self.run("layer_change", self.layers_pipeline, target.view, &uniforms, inputs.picture, inputs.depth, before, inputs.velocity);
        self.written = write;
        self.last = .{ .frame = inputs.frame, .world = inputs.world, .any = inputs.any };
        return target.view;
    }

    /// The luma kept at `moment`; one that this frame did not keep is black.
    fn lumaView(self: *const LayerChange, moment: Moment) wgpu.WGPUTextureView {
        return if (self.kept.contains(moment)) self.lumas.get(moment).?.view else self.placeholder.view;
    }

    fn run(
        self: *LayerChange,
        name: []const u8,
        pipeline: wgpu.WGPURenderPipeline,
        target: wgpu.WGPUTextureView,
        uniforms: *const Uniforms,
        picture: wgpu.WGPUTextureView,
        depth: wgpu.WGPUTextureView,
        last: ?wgpu.WGPUTextureView,
        velocity: ?wgpu.WGPUTextureView,
    ) void {
        wgpu.wgpuQueueWriteBuffer(self.queue, self.uniforms, 0, uniforms, @sizeOf(Uniforms));
        const none = self.placeholder.view;

        const group = screen_pass.createGroup(self.device, name, self.layout, &.{
            .{ .uniform = .{ .buffer = self.uniforms, .size = @sizeOf(Uniforms) } },
            .{ .view = picture },
            .{ .view = depth },
            .{ .view = self.lumaView(.surfaces) },
            .{ .view = last orelse none },
            .{ .view = velocity orelse none },
            .{ .sampler = self.sampler },
            .{ .view = self.lumaView(.before_sprites) },
            .{ .view = self.lumaView(.after_sprites) },
        });
        defer wgpu.wgpuBindGroupRelease(group);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = screen_pass.label(name) });
        screen_pass.draw(encoder, name, pipeline, group, &.{target});
        submit.submitEncoder(self.queue, encoder, name);
    }
};

test {
    _ = @import("layer_change_render_tests.zig");
}
