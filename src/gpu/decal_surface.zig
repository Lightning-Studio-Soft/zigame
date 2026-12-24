//! **What lies under a frame's decals** (docs/RENDERING.md → "Decals"): the
//! meshes that have to say more of themselves than how far they are, drawn a
//! second time against the depth the main pass left, into two whole numbers a
//! pixel: which way the surface faces, its own bumps included, how rough it is,
//! whose it is, and how far behind its mesh it lies. `shaders/decal_surface.wgsl`
//! writes them and `shaders/decal_box.wgsl` reads them.
//!
//! Nothing is built or allocated until a decal needs it: one the light falls
//! on, one for some meshes and not for others, one on a surface with depth
//! (`gpu/world_decals.zig` says which meshes). A pixel no mesh wrote is a plain
//! one, whose way the depth around it tells.
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const gpu_types = @import("gpu_types.zig");
const forward = @import("forward_pipeline.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const surface_pass = @import("post_reflection_surface.zig");
const decal_pipeline = @import("decal_pipeline.zig");

const format = wgpu.WGPUTextureFormat_RG32Uint;
const source = @embedFile("../shaders/decal_surface.wgsl");

const marked = surface_pass.Spec{
    .label = "decal_surface",
    .plain = surface_pass.sources(source),
    .deep = surface_pass.deepSources(source ++ @embedFile("../shaders/decal_surface_deep.wgsl")),
    .targets = &.{format},
    .takes = takes,
    .lit = false,
    .vertex = vertexEntry,
    .fragment = .{ @splat("fs_decal_surface"), @splat("fs_decal_surface_deep") },
    // What the weather leaves is laid on the finished decal (`decals_lit.wgsl`).
    .weathered = false,
};

fn takes(draw: forward.DrawCommand, _: []const gpu_types.InstanceData, _: f32) bool {
    return draw.instance_count > 0;
}

fn vertexEntry(parts: surface_pipeline.PartSet) []const u8 {
    return if (parts.contains(.wear)) "vs_decal_surface_worn" else "vs_decal_surface";
}

pub const DecalSurface = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    pass: surface_pass.SurfacePass,
    /// Every pipeline a frame wanted was there once: from then on a new kind of
    /// mesh goes unmarked while its own is made, and no decal goes away for it.
    whole: bool = false,
    texture: wgpu.WGPUTexture = null,
    view: wgpu.WGPUTextureView = null,
    width: u32 = 0,
    height: u32 = 0,
    /// Counts the textures there were, for whoever keeps a group with one.
    generation: u64 = 0,
    /// What it draws, and for how many there is room.
    instances: wgpu.WGPUBuffer = null,
    capacity: u32 = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) DecalSurface {
        return .{ .device = device, .queue = queue, .pass = .init(device, &marked) };
    }

    pub fn deinit(self: *DecalSurface) void {
        self.release();
        if (self.instances) |buffer| wgpu.wgpuBufferRelease(buffer);
        self.pass.deinit();
        self.* = undefined;
    }

    /// Draw `draws`, whose instances are `instances`, and answer what holds them,
    /// or null: they cannot be drawn yet. `hdr` is what the main pass drew into.
    pub fn draw(self: *DecalSurface, pipeline: *forward.ForwardPipeline, draws: []forward.DrawCommand, instances: []const gpu_types.InstanceData, width: u32, height: u32, hdr: bool) ?decal_pipeline.Picture {
        if (self.pass.prepare(pipeline, draws, instances, 0, hdr)) self.whole = true;
        if (!self.whole) return null;
        self.ensureSize(width, height);
        if (instances.len > self.capacity) {
            if (self.instances) |buffer| wgpu.wgpuBufferRelease(buffer);
            self.capacity = std.math.ceilPowerOfTwoAssert(u32, @max(@as(u32, @intCast(instances.len)), 16));
            self.instances = pipeline.createInstanceBuffer(self.capacity);
        }
        wgpu.wgpuQueueWriteBuffer(self.queue, self.instances, 0, instances.ptr, instances.len * @sizeOf(gpu_types.InstanceData));
        for (draws) |*command| command.instance_buffer = self.instances;
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .label = surface_pass.label("decal_surface") });
        self.pass.record(encoder, pipeline, draws, instances, 0, hdr, &.{self.view});
        submit.submitEncoder(self.queue, encoder, "decal_surface");
        return .{ .view = self.view, .generation = self.generation };
    }

    fn ensureSize(self: *DecalSurface, width: u32, height: u32) void {
        if (self.texture != null and self.width == width and self.height == height) return;
        self.release();
        self.texture = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = surface_pass.label("decal_surface"),
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
        });
        self.view = wgpu.wgpuTextureCreateView(self.texture, null);
        self.width = width;
        self.height = height;
        self.generation += 1;
    }

    fn release(self: *DecalSurface) void {
        if (self.view) |view| wgpu.wgpuTextureViewRelease(view);
        if (self.texture) |texture| wgpu.wgpuTextureRelease(texture);
        self.view = null;
        self.texture = null;
    }
};
