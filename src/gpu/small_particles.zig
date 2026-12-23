//! Small particles, drawn at the size the picture is shown (docs/RENDERING.md →
//! "Render scale" → "Small particles"). A spark two pixels wide is a single drawn one
//! at half the size, on the next frame it is somewhere else, and nothing can be rebuilt
//! from that: it comes out softer, dimmer, or not at all. So a frame that draws its
//! scene smaller, or rebuilds it over time, draws only its large particles with the
//! scene, and this draws the small ones onto the whole picture, hidden by what stands
//! before them in the scene's depth (`shaders/particles_small.wgsl` has both parts).
//! Nothing is built before a frame needs it, and the pipelines of a scene drawn at full
//! size know nothing of it.
const std = @import("std");
const wgpu = @import("wgpu");
const passes = @import("passes.zig");
const submit = @import("submit.zig");
const pipeline_share = @import("pipeline_share.zig");
const forward = @import("forward_pipeline.zig");
const screen_pass = @import("screen_pass.zig");
const particle_pipeline = @import("particle_pipeline.zig");
const FrameSize = @import("render_scale.zig").FrameSize;

const DrawCommand = particle_pipeline.DrawCommand;
const ParticlePipeline = particle_pipeline.ParticlePipeline;
const label = screen_pass.label;

/// `shaders/particles_small.wgsl`'s `SmallUniforms`.
const Uniforms = extern struct {
    scene: [4]f32,
    jitter: [4]f32,
};

/// Which particles a pipeline draws: the large ones, with the scene, or the small ones,
/// onto the whole picture.
pub const Part = enum { large, small };

/// What one frame's small particles are drawn from, and onto what.
pub const Inputs = struct {
    /// The whole picture, and whether it holds light or what the screen shows.
    target: wgpu.WGPUTextureView,
    light: bool,
    /// `ForwardPipeline.scene_bind_group`, of this frame's camera.
    scene: wgpu.WGPUBindGroup,
    /// The scene's depth, at the size it was drawn.
    depth: wgpu.WGPUTextureView,
    size: FrameSize,
    /// How far the frame's jitter moved the scene, in its pixels.
    jitter: [2]f32,
    instances: wgpu.WGPUBuffer,
    draws: []const DrawCommand,
};

pub const SmallParticles = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    shader: wgpu.WGPUShaderModule,
    /// Group 3: `Uniforms` and the scene's depth.
    layout: wgpu.WGPUBindGroupLayout,
    /// Group 2 of an emitter that the CPU simulates.
    no_layout: wgpu.WGPUBindGroupLayout,
    nothing: wgpu.WGPUBindGroup,
    uniforms: wgpu.WGPUBuffer,
    /// By the part, who simulates them, how they blend, and whether they go onto light.
    pipelines: [2][2][2][2]?wgpu.WGPURenderPipeline = @splat(@splat(@splat(@splat(null)))),

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) SmallParticles {
        const no_layout = screen_pass.createLayout(device, "particles_small_none", &.{});
        return .{
            .device = device,
            .queue = queue,
            .shader = particle_pipeline.createShaderModule(device, "particles_small", particle_pipeline.shader_source ++ @embedFile("../shaders/particles_small.wgsl")),
            .layout = screen_pass.createLayoutFor(device, "particles_small", &.{ .uniform, .depth }, wgpu.WGPUShaderStage_Vertex | wgpu.WGPUShaderStage_Fragment),
            .no_layout = no_layout,
            .nothing = screen_pass.createGroup(device, "particles_small_none", no_layout, &.{}),
            .uniforms = screen_pass.createUniforms(device, "particles_small", @sizeOf(Uniforms)),
        };
    }

    pub fn deinit(self: *SmallParticles) void {
        for (&self.pipelines) |*by_simulation| for (by_simulation) |*by_blend| for (by_blend) |*by_light| for (by_light) |pipeline| {
            if (pipeline) |made| pipeline_share.releaseRenderPipeline(made);
        };
        wgpu.wgpuBufferRelease(self.uniforms);
        wgpu.wgpuBindGroupRelease(self.nothing);
        pipeline_share.releaseBindGroupLayout(self.no_layout);
        pipeline_share.releaseBindGroupLayout(self.layout);
        pipeline_share.releaseShaderModule(self.shader);
    }

    /// Draw the small ones of `inputs.draws` onto the picture, submitted. Strips are
    /// not particles: the scene has them.
    pub fn render(self: *SmallParticles, from: *const ParticlePipeline, inputs: Inputs) void {
        const any = for (inputs.draws) |draw| {
            if (draw.kind != .strip) break true;
        } else false;
        if (!any) return;
        const size = inputs.size;
        const ratio = size.ratio();
        const uniforms = Uniforms{
            .scene = .{ ratio[0], ratio[1], inputs.jitter[0], inputs.jitter[1] },
            .jitter = .{ 2 * inputs.jitter[0] / @as(f32, @floatFromInt(size.width)), -2 * inputs.jitter[1] / @as(f32, @floatFromInt(size.height)), 0, 0 },
        };
        wgpu.wgpuQueueWriteBuffer(self.queue, self.uniforms, 0, &uniforms, @sizeOf(Uniforms));
        const group = screen_pass.createGroup(self.device, "particles_small", self.layout, &.{ .{ .uniform = .{ .buffer = self.uniforms, .size = @sizeOf(Uniforms) } }, .{ .view = inputs.depth } });
        defer wgpu.wgpuBindGroupRelease(group);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = label("particles_small") });
        const color = wgpu.WGPURenderPassColorAttachment{
            .view = inputs.target,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        const pass = passes.beginRender(encoder, &.{
            .nextInChain = null,
            .label = label("particles_small"),
            .colorAttachmentCount = 1,
            .colorAttachments = &color,
            .depthStencilAttachment = null,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, inputs.scene, 0, null);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 3, group, 0, null);
        var bound: ?wgpu.WGPURenderPipeline = null;
        for (inputs.draws) |draw| {
            if (draw.kind == .strip) continue;
            const pipeline = self.pipelineFor(from, .small, draw, inputs.light) orelse continue;
            if (bound != pipeline) wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
            bound = pipeline;
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, draw.material_bind_group, 0, null);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, if (draw.kind == .gpu) draw.gpu_group else self.nothing, 0, null);
            if (draw.kind == .billboard) wgpu.wgpuRenderPassEncoderSetVertexBuffer(
                pass,
                0,
                inputs.instances,
                @as(u64, draw.instance_offset) * @sizeOf(particle_pipeline.ParticleInstance),
                @as(u64, draw.instance_count) * @sizeOf(particle_pipeline.ParticleInstance),
            );
            wgpu.wgpuRenderPassEncoderDraw(pass, 4, draw.instance_count, 0, 0);
        }
        passes.endRender(pass);
        submit.submitEncoder(self.queue, encoder, "particles_small");
    }

    /// Every pipeline a frame can ask for, made now; a frame makes only the ones it
    /// draws with.
    pub fn warmUp(self: *SmallParticles, from: *const ParticlePipeline) void {
        for (std.enums.values(Part)) |part| for ([_]particle_pipeline.Kind{ .billboard, .gpu }) |kind| for (std.enums.values(particle_pipeline.Blend)) |blend| for ([_]bool{ false, true }) |light| {
            _ = self.pipelineFor(from, part, .{ .instance_offset = 0, .instance_count = 0, .material_bind_group = null, .blend = blend, .kind = kind }, light);
        };
    }

    /// The pipeline of `draw`, which is no strip, for the particles of `part`. Null
    /// for a GPU emitter whose pipelines were never built, as in the scene.
    pub fn pipelineFor(self: *SmallParticles, from: *const ParticlePipeline, part: Part, draw: DrawCommand, light: bool) ?wgpu.WGPURenderPipeline {
        const simulated = draw.kind == .gpu;
        const slot = &self.pipelines[@intFromBool(part == .small)][@intFromBool(simulated)][@intFromBool(draw.blend == .additive)][@intFromBool(light)];
        if (slot.*) |made| return made;
        const simulation = if (simulated) (from.gpu_pipelines orelse return null).group_layout else self.no_layout;
        const layouts = [_]wgpu.WGPUBindGroupLayout{ from.scene_bind_group_layout, from.material_bind_group_layout, simulation, self.layout };
        const count: usize = if (part == .small) 4 else if (simulated) 3 else 2;
        const layout = pipeline_share.pipelineLayout(self.device, &.{ .nextInChain = null, .label = label("particles_small"), .bindGroupLayoutCount = count, .bindGroupLayouts = &layouts });
        defer pipeline_share.releasePipelineLayout(layout);
        slot.* = particle_pipeline.createPipelineWith(self.device, .{
            .shader = self.shader,
            .layout = layout,
            .format = if (light) from.hdr_format else from.color_format,
            .blend = draw.blend,
            .kind = draw.kind,
            .vertex = switch (part) {
                .large => if (simulated) "vs_large_gpu" else "vs_large",
                .small => if (simulated) "vs_small_gpu" else "vs_small",
            },
            .fragment = if (part == .large) "fs_large" else "fs_small",
            .fragment_constants = &.{ forward.constantEntry("ADDS", draw.blend == .additive), forward.constantEntry("SHOWN", !light) },
            .tests_depth = part == .large,
        });
        return slot.*;
    }
};

test {
    _ = @import("small_particles_render_tests.zig");
}
