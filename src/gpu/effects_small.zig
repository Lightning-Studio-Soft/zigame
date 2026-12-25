//! **An effect's small particles, onto the whole picture** (docs/EFFECTS.md ->
//! "Fewer pixels"): a frame that draws its scene smaller than it is shown, or
//! rebuilds it over time, would lose sparks a pixel or two wide. As with a
//! `ParticleEmitter`'s (`small_particles.zig`), the scene draws the large ones
//! and these are drawn once the picture is whole, hidden by what stands before
//! them in the scene's depth and by the smoke they lie in.
//!
//! A game whose scene is as large as its window makes nothing of this.
const std = @import("std");
const wgpu = @import("wgpu");
const buffers = @import("effects_buffers.zig");
const effects_draw = @import("effects_draw.zig");
const effects_sim = @import("effects_sim.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const FrameSize = @import("render_scale.zig").FrameSize;

const Growing = buffers.Growing;

pub const shader_source = effects_draw.draw_source ++ effects_draw.through_source ++ @embedFile("../shaders/effects_small.wgsl");

/// Pixels of the scene from which on a particle is all the scene's own:
/// `LARGE_FROM` of effects_small.wgsl.
pub const large_from: f32 = 10;

/// `Small` of effects_small.wgsl.
const Uniforms = extern struct {
    scene: [4]f32,
    jitter: [2]f32,
    count: u32 = 0,
    left_out: u32 = 0,
    smoke: [effects_draw.most_smoke]u32 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(Uniforms) == 32 + 4 * effects_draw.most_smoke);
}

/// The whole picture, and the scene it was made from.
pub const Onto = struct {
    view: wgpu.WGPUTextureView,
    format: wgpu.WGPUTextureFormat,
    size: FrameSize,
    /// How far the frame's jitter moved the scene, in its pixels.
    jitter: [2]f32,
};

/// What of the effects `Small.drawWithin` draws.
pub const Within = struct {
    layer: u32 = 0,
    /// The whole picture gets the small ones.
    without_small: bool = false,
};

pub const Small = struct {
    layout: wgpu.WGPUBindGroupLayout = null,
    large: effects_draw.TwoPipelines = .{},
    small: effects_draw.TwoPipelines = .{},
    within: effects_draw.TwoPipelines = .{},
    uniforms: Growing = .{ .label = "effects small", .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .least = @sizeOf(Uniforms) },

    pub fn deinit(self: *Small) void {
        self.uniforms.deinit();
        self.large.deinit();
        self.small.deinit();
        self.within.deinit();
        if (self.layout != null) pipeline_share.releaseBindGroupLayout(self.layout);
        self.* = undefined;
    }

    pub fn largeFor(self: *Small, drawing: *effects_draw.EffectsDraw, format: wgpu.WGPUTextureFormat) wgpu.WGPURenderPipeline {
        drawing.prepare();
        return self.large.of(drawing.device, &.{
            .label = "effects large",
            .source = shader_source,
            .vertex = "vs_large",
            .fragment = "fs_large",
            .format = format,
            .layouts = &.{drawing.pipelines.?.draw_layout},
        });
    }

    /// The scene's part of what `drawing` has gathered, in place of its own
    /// `draw`: those that are not small.
    pub fn drawLarge(self: *Small, pass: wgpu.WGPURenderPassEncoder, drawing: *effects_draw.EffectsDraw, sim: *const effects_sim.Simulation, format: wgpu.WGPUTextureFormat, behind: *const effects_draw.Behind, pictures: *const effects_draw.PictureViews) void {
        if (!drawing.ready) return;
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.largeFor(drawing, format));
        drawing.drawAll(pass, sim, &drawing.look, behind, pictures);
    }

    /// What draws those that lie in smoke drawn at half the resolution.
    pub fn withinFor(self: *Small, device: wgpu.WGPUDevice, format: wgpu.WGPUTextureFormat) wgpu.WGPURenderPipeline {
        self.prepareLayout(device);
        return self.within.of(device, &.{
            .label = "effects within smoke",
            .source = shader_source,
            .vertex = "vs_within",
            .fragment = "fs_within",
            .format = format,
            .layouts = &.{self.layout},
        });
    }

    /// The scene's part of what `drawing` has gathered where the coarse smoke
    /// lies in the picture already, at half the resolution (`effects_half.zig`):
    /// each as visible as the smoke before it leaves it.
    pub fn drawWithin(self: *Small, pass: wgpu.WGPURenderPassEncoder, queue: wgpu.WGPUQueue, drawing: *const effects_draw.EffectsDraw, sim: *const effects_sim.Simulation, format: wgpu.WGPUTextureFormat, behind: *const effects_draw.Behind, pictures: *const effects_draw.PictureViews, which: Within) void {
        if (!drawing.ready) return;
        var uniforms: Uniforms = .{ .scene = .{ 1, 1, 0, 0 }, .jitter = .{ 0, 0 }, .left_out = @intFromBool(which.without_small) };
        uniforms.count = drawing.smokeBefore(.{ .layer = which.layer, .coarse = true }, &uniforms.smoke);
        self.draws(pass, queue, self.withinFor(drawing.device, format), drawing, sim, behind, pictures, &uniforms);
    }

    /// Draw all that `drawing` has gathered with one of the pipelines that
    /// know the smoke.
    fn draws(self: *Small, pass: wgpu.WGPURenderPassEncoder, queue: wgpu.WGPUQueue, pipeline: wgpu.WGPURenderPipeline, drawing: *const effects_draw.EffectsDraw, sim: *const effects_sim.Simulation, behind: *const effects_draw.Behind, pictures: *const effects_draw.PictureViews, uniforms: *const Uniforms) void {
        const device = drawing.device;
        _ = self.uniforms.ensure(device, @sizeOf(Uniforms), null);
        self.uniforms.write(queue, 0, std.mem.asBytes(uniforms));
        const group = buffers.groupOf(device, "effects small", self.layout, &(drawing.drawHeld(sim, &drawing.look, behind, pictures) ++ [_]buffers.Held{
            .{ .buffer = &self.uniforms },
            .{ .buffer = &drawing.clouds.list },
        }), null);
        defer wgpu.wgpuBindGroupRelease(group);
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        wgpu.wgpuRenderPassEncoderDrawIndirect(pass, drawing.arguments.handle, 0);
    }

    fn prepareLayout(self: *Small, device: wgpu.WGPUDevice) void {
        if (self.layout != null) return;
        const vertex = wgpu.WGPUShaderStage_Vertex;
        const own = [_]wgpu.WGPUBindGroupLayoutEntry{
            buffers.binding(11, vertex | wgpu.WGPUShaderStage_Fragment, .uniform),
            buffers.binding(12, vertex, .read),
        };
        self.layout = buffers.layoutOf(device, "effects small", &(effects_draw.drawBindings() ++ own));
    }

    /// What draws the small ones onto the whole picture.
    pub fn smallFor(self: *Small, device: wgpu.WGPUDevice, format: wgpu.WGPUTextureFormat) wgpu.WGPURenderPipeline {
        self.prepareLayout(device);
        return self.small.of(device, &.{
            .label = "effects small",
            .source = shader_source,
            .vertex = "vs_small",
            .fragment = "fs_small",
            .format = format,
            .layouts = &.{self.layout},
            .in_world = false,
        });
    }

    /// Draw the small ones of what `drawing` has gathered onto `onto`.
    pub fn draw(self: *Small, encoder: wgpu.WGPUCommandEncoder, queue: wgpu.WGPUQueue, drawing: *const effects_draw.EffectsDraw, sim: *const effects_sim.Simulation, onto: *const Onto, behind: *const effects_draw.Behind, pictures: *const effects_draw.PictureViews) void {
        const device = drawing.device;
        const pipeline = self.smallFor(device, onto.format);
        var uniforms: Uniforms = .{
            .scene = onto.size.ratio() ++ onto.jitter,
            .jitter = .{ 2 * onto.jitter[0] / @as(f32, @floatFromInt(onto.size.width)), -2 * onto.jitter[1] / @as(f32, @floatFromInt(onto.size.height)) },
        };
        uniforms.count = drawing.smokeBefore(.{}, &uniforms.smoke);
        const pass = effects_draw.beginOn(encoder, "effects_small", onto.view, null);
        self.draws(pass, queue, pipeline, drawing, sim, behind, pictures, &uniforms);
        passes.endRender(pass);
    }
};
