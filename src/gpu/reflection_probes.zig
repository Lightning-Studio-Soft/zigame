//! Reflection probes on the GPU (docs/RENDERING.md → "Reflection probes"):
//! each `ReflectionProbe`'s captured cube, the prefiltered panorama built
//! from it, and the scene bind group that makes a draw reflect it.
//!
//! **A probe is the sky, locally.** `pbr.wgsl` reflects the sky through group
//! 0's `env_specular` (binding 9) and `EnvUniforms` (binding 8). A probe owns
//! a panorama in exactly that layout — equirectangular, mip i the GGX lobe of
//! roughness i/5 — and an `EnvUniforms` of its own, and a draw whose entity
//! stands in the probe's box binds the probe's variant of group 0
//! (`ForwardPipeline.sceneBindGroupWith`) instead of the scene's. The shader
//! does not change: the same function samples the sky or the probe.
//!
//! **The capture** is six renders of the scene by the world renderer itself,
//! from the probe's position, one per cube face (the point-light shadow's
//! face directions and up vectors, 90° each), into the six layers of an
//! RGBA8 cube; `Prefilter.run` then draws each mip of the panorama from that
//! cube (`shaders/probe_prefilter.wgsl`: mip 0 a mirror, the rest GGX
//! importance sampling). All on the GPU — no readback — so it works in the
//! browser build as it does natively.
const std = @import("std");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const gpu_errors = @import("gpu_errors.zig");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const math = @import("../math/vec.zig");
const Entity = @import("../ecs/world.zig").Entity;
const asset_cache = @import("../assets/cache.zig");
const texture_need = @import("../assets/texture_need.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const ibl = @import("../environment/ibl.zig");

/// Mips of a probe's panorama: roughness 0, 0.2, … 1, as the sky's chain.
pub const level_count: u32 = ibl.level_count;
/// The panorama's format, the sky's (`environment_maps.map_format`).
pub const panorama_format = wgpu.WGPUTextureFormat_RGBA16Float;
/// How well the bounced light somewhere was known at some time.
pub const Light = struct {
    /// Light bounced at all.
    bounced: bool = false,
    /// How often it had come to rest by then (`BouncedLight.settled`).
    settled: u32 = 0,
    /// The camera was near, and the light probes around it had learned.
    near: bool = false,
    /// It was the light of a picture that is measured, which has its own.
    measured: bool = false,
};

/// The captured faces' format: what every LDR render writes.
pub const face_format = wgpu.WGPUTextureFormat_RGBA8Unorm;
/// GGX samples per panorama texel above mip 0.
pub const prefilter_samples: u32 = 96;

/// The six faces a probe captures: the directions and up vectors the point
/// lights' cube shadows use (`shadow_system.buildPointLightMatrices`), which
/// is the cube layout WebGPU samples.
pub const faces = [6]struct { forward: [3]f32, up: [3]f32 }{
    .{ .forward = .{ 1, 0, 0 }, .up = .{ 0, -1, 0 } },
    .{ .forward = .{ -1, 0, 0 }, .up = .{ 0, -1, 0 } },
    .{ .forward = .{ 0, 1, 0 }, .up = .{ 0, 0, 1 } },
    .{ .forward = .{ 0, -1, 0 }, .up = .{ 0, 0, -1 } },
    .{ .forward = .{ 0, 0, 1 }, .up = .{ 0, -1, 0 } },
    .{ .forward = .{ 0, 0, -1 }, .up = .{ 0, -1, 0 } },
};

/// Uniform slots are 256 bytes apart (WebGPU's offset alignment).
const slot_stride: u64 = 256;

/// The prefilter's pipeline and the per-mip roughness it runs at, shared by
/// every probe.
pub const Prefilter = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    pipeline: wgpu.WGPURenderPipeline,
    cube_layout: wgpu.WGPUBindGroupLayout,
    level_layout: wgpu.WGPUBindGroupLayout,
    sampler: wgpu.WGPUSampler,
    /// What a capture that nothing goes over to reads in place of `Capture.Before`.
    nothing: wgpu.WGPUTexture,
    nothing_view: wgpu.WGPUTextureView,
    level_buffer: wgpu.WGPUBuffer,
    level_groups: [level_count]wgpu.WGPUBindGroup,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Prefilter {
        const source = @embedFile("../shaders/probe_prefilter.wgsl");
        var wgsl = wgpu.WGPUShaderSourceWGSL{
            .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
            .code = .{ .data = source.ptr, .length = source.len },
        };
        const shader = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = .{ .data = "probe_prefilter", .length = 15 } });
        defer pipeline_share.releaseShaderModule(shader);

        var cube_entries: [4]wgpu.WGPUBindGroupLayoutEntry = @splat(std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry));
        cube_entries[0].binding = 0;
        cube_entries[0].visibility = wgpu.WGPUShaderStage_Fragment;
        cube_entries[0].texture = .{ .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_Cube };
        cube_entries[1].binding = 1;
        cube_entries[1].visibility = wgpu.WGPUShaderStage_Fragment;
        cube_entries[1].sampler = .{ .type = wgpu.WGPUSamplerBindingType_Filtering };
        cube_entries[2].binding = 2;
        cube_entries[2].visibility = wgpu.WGPUShaderStage_Fragment;
        cube_entries[2].buffer = .{ .type = wgpu.WGPUBufferBindingType_Uniform, .minBindingSize = 16 };
        cube_entries[3].binding = 3;
        cube_entries[3].visibility = wgpu.WGPUShaderStage_Fragment;
        cube_entries[3].texture = .{ .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D };
        const cube_layout = pipeline_share.bindGroupLayout(device, &.{ .entryCount = cube_entries.len, .entries = &cube_entries });

        var level_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
        level_entry.binding = 0;
        level_entry.visibility = wgpu.WGPUShaderStage_Fragment;
        level_entry.buffer = .{ .type = wgpu.WGPUBufferBindingType_Uniform, .minBindingSize = 16 };
        const level_layout = pipeline_share.bindGroupLayout(device, &.{ .entryCount = 1, .entries = &level_entry });

        const layouts = [_]wgpu.WGPUBindGroupLayout{ cube_layout, level_layout };
        const pipeline_layout = pipeline_share.pipelineLayout(device, &.{ .bindGroupLayoutCount = layouts.len, .bindGroupLayouts = &layouts });
        defer pipeline_share.releasePipelineLayout(pipeline_layout);
        const target = wgpu.WGPUColorTargetState{ .format = panorama_format, .writeMask = wgpu.WGPUColorWriteMask_All };
        const pipeline = pipeline_share.renderPipeline(device, &.{
            .label = .{ .data = "probe_prefilter", .length = 15 },
            .layout = pipeline_layout,
            .vertex = .{ .module = shader, .entryPoint = .{ .data = "vs_main", .length = 7 } },
            .primitive = .{ .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None },
            .multisample = .{ .count = 1, .mask = 0xFFFFFFFF },
            .fragment = &.{ .module = shader, .entryPoint = .{ .data = "fs_main", .length = 7 }, .targetCount = 1, .targets = &target },
        });

        const sampler = wgpu.wgpuDeviceCreateSampler(device, &.{
            .label = .{ .data = "probe_cube", .length = 10 },
            .addressModeU = wgpu.WGPUAddressMode_ClampToEdge,
            .addressModeV = wgpu.WGPUAddressMode_ClampToEdge,
            .addressModeW = wgpu.WGPUAddressMode_ClampToEdge,
            .magFilter = wgpu.WGPUFilterMode_Linear,
            .minFilter = wgpu.WGPUFilterMode_Linear,
            .mipmapFilter = wgpu.WGPUMipmapFilterMode_Nearest,
            .lodMinClamp = 0,
            .lodMaxClamp = 1,
            .compare = wgpu.WGPUCompareFunction_Undefined,
            .maxAnisotropy = 1,
        });

        // One 16-byte level uniform per mip, 256 bytes apart, each bound by its own group.
        const level_buffer = createBuffer(device, "probe_levels", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, slot_stride * level_count);
        var level_groups: [level_count]wgpu.WGPUBindGroup = undefined;
        for (&level_groups, 0..) |*group, index| {
            const roughness = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(level_count - 1));
            const params = [4]f32{ roughness, @floatFromInt(prefilter_samples), @floatFromInt(index), 0 };
            wgpu.wgpuQueueWriteBuffer(queue, level_buffer, slot_stride * index, &params, @sizeOf([4]f32));
            const entry = wgpu.WGPUBindGroupEntry{ .binding = 0, .buffer = level_buffer, .offset = slot_stride * index, .size = 16 };
            group.* = wgpu.wgpuDeviceCreateBindGroup(device, &.{ .layout = level_layout, .entryCount = 1, .entries = &entry });
        }
        const nothing = createPanorama(device, "probe_nothing", .{ 1, 1 }, 1, wgpu.WGPUTextureUsage_TextureBinding);
        return .{
            .device = device,
            .queue = queue,
            .pipeline = pipeline,
            .cube_layout = cube_layout,
            .level_layout = level_layout,
            .sampler = sampler,
            .nothing = nothing,
            .nothing_view = wgpu.wgpuTextureCreateView(nothing, null),
            .level_buffer = level_buffer,
            .level_groups = level_groups,
        };
    }

    pub fn deinit(self: *Prefilter) void {
        for (self.level_groups) |group| wgpu.wgpuBindGroupRelease(group);
        wgpu.wgpuBufferRelease(self.level_buffer);
        wgpu.wgpuSamplerRelease(self.sampler);
        wgpu.wgpuTextureViewRelease(self.nothing_view);
        wgpu.wgpuTextureDestroy(self.nothing);
        wgpu.wgpuTextureRelease(self.nothing);
        pipeline_share.releaseRenderPipeline(self.pipeline);
        pipeline_share.releaseBindGroupLayout(self.cube_layout);
        pipeline_share.releaseBindGroupLayout(self.level_layout);
    }

    /// Draw every mip of `capture`'s panorama from its cube, the panorama
    /// turned by the scene's HDRI yaw (`cos_yaw`, `sin_yaw`) so it lines up
    /// with the sky's lookup. One that goes over from what it had before has `shows` of it.
    /// One encoder, one submit.
    pub fn run(self: *const Prefilter, capture: *Capture, cos_yaw: f32, sin_yaw: f32) void {
        const rotation = [4]f32{ cos_yaw, sin_yaw, capture.shows, 0 };
        wgpu.wgpuQueueWriteBuffer(self.queue, capture.rotation_buffer, 0, &rotation, @sizeOf([4]f32));
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .label = .{ .data = "probe_prefilter", .length = 15 } });
        for (capture.mip_views, 0..) |view, index| {
            const attachment = wgpu.WGPURenderPassColorAttachment{
                .view = view,
                .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
                .resolveTarget = null,
                .loadOp = wgpu.WGPULoadOp_Clear,
                .storeOp = wgpu.WGPUStoreOp_Store,
                .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
            };
            const pass = passes.beginRender(encoder, &.{ .label = .{ .data = "probe_prefilter", .length = 15 }, .colorAttachmentCount = 1, .colorAttachments = &attachment });
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipeline);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, if (capture.before) |before| before.group else capture.cube_group, 0, null);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, self.level_groups[index], 0, null);
            wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
            passes.endRender(pass);
        }
        submit.submitEncoder(self.queue, encoder, "probe_prefilter");
    }
};

fn createPanorama(device: wgpu.WGPUDevice, name: []const u8, size: [2]u32, levels: u32, usage: wgpu.WGPUTextureUsage) wgpu.WGPUTexture {
    return wgpu.wgpuDeviceCreateTexture(device, &.{
        .label = .{ .data = name.ptr, .length = name.len },
        .usage = usage,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = size[0], .height = size[1], .depthOrArrayLayers = 1 },
        .format = panorama_format,
        .mipLevelCount = levels,
        .sampleCount = 1,
    });
}

/// The captures of a world's probes, by the probe's entity.
pub const Captures = std.AutoHashMapUnmanaged(Entity, Capture);

/// Give back every one of `captures`.
pub fn dropCaptures(captures: *Captures, allocator: std.mem.Allocator) void {
    var each = captures.valueIterator();
    while (each.next()) |capture| capture.deinit();
    captures.clearAndFree(allocator);
}

/// One probe's GPU state: its cube, its panorama, its `EnvUniforms` and the
/// group-0 variant a draw inside its box binds.
pub const Capture = struct {
    resolution: u32,
    cube: wgpu.WGPUTexture,
    /// The whole cube, as the prefilter samples it.
    cube_view: wgpu.WGPUTextureView,
    /// One 2D view per face, as the world renderer draws into it.
    face_views: [6]wgpu.WGPUTextureView,
    panorama: wgpu.WGPUTexture,
    /// Every mip, as `pbr.wgsl` samples it (binding 9 of the probe's group 0).
    panorama_view: wgpu.WGPUTextureView,
    /// One view per mip, as the prefilter draws into it.
    mip_views: [level_count]wgpu.WGPUTextureView,
    rotation_buffer: wgpu.WGPUBuffer,
    cube_group: wgpu.WGPUBindGroup,
    /// The probe's `EnvUniforms` (binding 8 of its group 0).
    env_buffer: wgpu.WGPUBuffer,
    /// The group-0 variant, and what it was built against.
    scene_group: wgpu.WGPUBindGroup = null,
    scene_generation: u64 = 0,
    brdf_view: wgpu.WGPUTextureView = null,
    /// What the capture shows (the probe's world matrix and resolution, bit
    /// for bit); a change recaptures.
    captured_key: ?[18]u32 = null,
    /// The bounced light it was captured in.
    light: Light = .{},
    /// How much of the capture its panorama has, from 0 to 1, since the picture at `shown_at`: a light that comes into a
    /// window comes into its mirrors as slowly (`Field.shows`). And what it goes over from.
    shows: f32 = 1,
    shown_at: f32 = 0,
    before: ?Before = null,
    /// What was still on its way when it was taken: it is taken again once that
    /// is there.
    without: asset_cache.Coming = .nothing,
    /// Some of a soft sun's shadows in it have a hard edge, for their shaders were still being
    /// made (`ForwardPipeline.hardStandsIn`): it is taken again with them.
    hard_edges: bool = false,
    /// How its pictures were last taken, for one that takes them every frame:
    /// which levels of their textures they need (`world_textures.askRow`).
    sees: ?texture_need.View = null,
    /// The capture on its way, one face a frame: the next face to draw, what it
    /// will show and in which light, how much had been missing from a picture
    /// (`Builder.lacked`) when it began, and what was on its way then.
    next_face: usize = 0,
    coming_key: [18]u32 = @splat(0),
    coming_light: Light = .{},
    coming_lacked: u64 = 0,
    coming_without: asset_cache.Coming = .nothing,
    coming_hard_edges: bool = false,
    /// Captures taken, ever — what a test reads.
    captures: u32 = 0,
    /// The box a draw must stand in: its inverse (world → box, a unit cube
    /// around the origin) and its volume (the smallest box wins).
    inverse_box: math.Mat = math.identity(),
    volume: f32 = 0,
    intensity: f32 = 1,
    /// The last frame the probe's entity was seen.
    seen: u64 = 0,

    /// What the panorama had before the light, and the prefilter's group with it.
    pub const Before = struct {
        panorama: wgpu.WGPUTexture,
        view: wgpu.WGPUTextureView,
        group: wgpu.WGPUBindGroup,

        fn deinit(self: *const Before) void {
            wgpu.wgpuBindGroupRelease(self.group);
            wgpu.wgpuTextureViewRelease(self.view);
            wgpu.wgpuTextureDestroy(self.panorama);
            wgpu.wgpuTextureRelease(self.panorama);
        }
    };

    pub fn init(device: wgpu.WGPUDevice, prefilter: *const Prefilter, resolution: u32) Capture {
        const cube = wgpu.wgpuDeviceCreateTexture(device, &.{
            .label = .{ .data = "probe_cube", .length = 10 },
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = resolution, .height = resolution, .depthOrArrayLayers = 6 },
            .format = face_format,
            .mipLevelCount = 1,
            .sampleCount = 1,
        });
        const cube_view = wgpu.wgpuTextureCreateView(cube, &.{
            .format = face_format,
            .dimension = wgpu.WGPUTextureViewDimension_Cube,
            .baseMipLevel = 0,
            .mipLevelCount = 1,
            .baseArrayLayer = 0,
            .arrayLayerCount = 6,
            .aspect = wgpu.WGPUTextureAspect_All,
        });
        var face_views: [6]wgpu.WGPUTextureView = undefined;
        for (&face_views, 0..) |*view, layer| {
            view.* = wgpu.wgpuTextureCreateView(cube, &.{
                .format = face_format,
                .dimension = wgpu.WGPUTextureViewDimension_2D,
                .baseMipLevel = 0,
                .mipLevelCount = 1,
                .baseArrayLayer = @intCast(layer),
                .arrayLayerCount = 1,
                .aspect = wgpu.WGPUTextureAspect_All,
            });
        }
        const panorama = createPanorama(device, "probe_panorama", .{ resolution * 2, resolution }, level_count, wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopySrc);
        const panorama_view = wgpu.wgpuTextureCreateView(panorama, null);
        var mip_views: [level_count]wgpu.WGPUTextureView = undefined;
        for (&mip_views, 0..) |*view, mip| {
            view.* = wgpu.wgpuTextureCreateView(panorama, &.{
                .format = panorama_format,
                .dimension = wgpu.WGPUTextureViewDimension_2D,
                .baseMipLevel = @intCast(mip),
                .mipLevelCount = 1,
                .baseArrayLayer = 0,
                .arrayLayerCount = 1,
                .aspect = wgpu.WGPUTextureAspect_All,
            });
        }
        const rotation_buffer = createBuffer(device, "probe_rotation", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, 16);
        return .{
            .resolution = resolution,
            .cube = cube,
            .cube_view = cube_view,
            .face_views = face_views,
            .panorama = panorama,
            .panorama_view = panorama_view,
            .mip_views = mip_views,
            .rotation_buffer = rotation_buffer,
            .cube_group = groupOf(prefilter, cube_view, rotation_buffer, prefilter.nothing_view),
            .env_buffer = createBuffer(device, "probe_env", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(env_uniforms.EnvUniforms)),
        };
    }

    fn groupOf(prefilter: *const Prefilter, cube_view: wgpu.WGPUTextureView, rotation: wgpu.WGPUBuffer, before: wgpu.WGPUTextureView) wgpu.WGPUBindGroup {
        const entries = [_]wgpu.WGPUBindGroupEntry{
            .{ .binding = 0, .textureView = cube_view },
            .{ .binding = 1, .sampler = prefilter.sampler },
            .{ .binding = 2, .buffer = rotation, .offset = 0, .size = 16 },
            .{ .binding = 3, .textureView = before },
        };
        return wgpu.wgpuDeviceCreateBindGroup(prefilter.device, &.{ .layout = prefilter.cube_layout, .entryCount = entries.len, .entries = &entries });
    }

    /// From what the panorama has now to what the cube has, from the picture at `time` on (`goOn`).
    /// When the graphics card refuses the copy there is nothing to go over from: it stays as it is, and the
    /// capture is one that a piece was dropped of, which is taken again.
    pub fn goOver(self: *Capture, prefilter: *const Prefilter, time: f32) void {
        self.shows = 0;
        self.shown_at = time;
        if (self.before) |*before| before.deinit();
        const panorama = createPanorama(prefilter.device, "probe_before", .{ self.resolution * 2, self.resolution }, level_count, wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopyDst);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(prefilter.device, &.{ .label = .{ .data = "probe_before", .length = 12 } });
        for (0..level_count) |index| {
            const level: u5 = @intCast(index);
            wgpu.wgpuCommandEncoderCopyTextureToTexture(encoder, &.{ .texture = self.panorama, .mipLevel = level, .aspect = wgpu.WGPUTextureAspect_All }, &.{ .texture = panorama, .mipLevel = level, .aspect = wgpu.WGPUTextureAspect_All }, &.{
                .width = @max((self.resolution * 2) >> level, 1),
                .height = @max(self.resolution >> level, 1),
                .depthOrArrayLayers = 1,
            });
        }
        if (!submit.submitEncoderChecked(prefilter.queue, encoder, "probe_before")) {
            wgpu.wgpuTextureDestroy(panorama);
            wgpu.wgpuTextureRelease(panorama);
            self.before = null;
            return self.whole();
        }
        const view = wgpu.wgpuTextureCreateView(panorama, null);
        self.before = .{ .panorama = panorama, .view = view, .group = groupOf(prefilter, self.cube_view, self.rotation_buffer, view) };
    }

    /// The panorama of the picture at `time`, `more` of the cube than in the one before. A step the
    /// graphics card refused was not taken: the next picture takes it.
    pub fn goOn(self: *Capture, prefilter: *const Prefilter, cos_yaw: f32, sin_yaw: f32, time: f32, more: f32) void {
        const dropped = gpu_errors.droppedSubmits();
        const shows = self.shows;
        self.shows = @min(shows + more, 1);
        prefilter.run(self, cos_yaw, sin_yaw);
        if (gpu_errors.droppedSubmits() != dropped) {
            self.shows = shows;
            return;
        }
        self.shown_at = time;
        if (self.shows >= 1) self.whole();
    }

    /// It has all of the cube from now on.
    pub fn whole(self: *Capture) void {
        self.shows = 1;
        if (self.before) |*before| before.deinit();
        self.before = null;
    }

    /// ⚠ Bind groups before the views they hold, and every texture destroyed
    /// AND released (docs/RENDERING.md → "Traps").
    pub fn deinit(self: *Capture) void {
        if (self.scene_group) |group| wgpu.wgpuBindGroupRelease(group);
        if (self.before) |*before| before.deinit();
        wgpu.wgpuBindGroupRelease(self.cube_group);
        wgpu.wgpuBufferRelease(self.rotation_buffer);
        wgpu.wgpuBufferRelease(self.env_buffer);
        for (self.mip_views) |view| wgpu.wgpuTextureViewRelease(view);
        wgpu.wgpuTextureViewRelease(self.panorama_view);
        wgpu.wgpuTextureDestroy(self.panorama);
        wgpu.wgpuTextureRelease(self.panorama);
        for (self.face_views) |view| wgpu.wgpuTextureViewRelease(view);
        wgpu.wgpuTextureViewRelease(self.cube_view);
        wgpu.wgpuTextureDestroy(self.cube);
        wgpu.wgpuTextureRelease(self.cube);
        self.* = undefined;
    }

    /// Whether world point `position` lies in the probe's box.
    pub fn contains(self: *const Capture, position: math.Vec) bool {
        const local = math.mul(math.vec4(position[0], position[1], position[2], 1), self.inverse_box);
        const lanes: [4]f32 = local;
        for (lanes[0..3]) |lane| {
            // `!(|x| <= 0.5)`: a NaN is outside.
            if (!(@abs(lane) <= 0.5)) return false;
        }
        return true;
    }
};

/// The `EnvUniforms` a probe's draws read. With an `Environment` it is the
/// scene's own (fog, shadow filter, diffuse sky light) with the reflection
/// scale made the probe's; without one, image-based lighting is switched on
/// for these draws alone, with a uniform diffuse term equal to the flat
/// ambient every other surface gets and the probe's panorama as the
/// reflection.
pub fn probeUniforms(scene: ?*const env_uniforms.EnvUniforms, intensity: f32, max_lod: f32) env_uniforms.EnvUniforms {
    if (scene) |uniforms| {
        var out = uniforms.*;
        out.rotation[2] = intensity;
        // What it shows is what is there, not the open sky.
        out.probe_flags[0] = 1;
        // Its picture has the clouds already.
        out.clouds_under = @splat(0);
        return out;
    }
    var out = env_uniforms.disabled;
    out.lighting = .{ 1, 1, 1, 0 };
    out.rotation = .{ 1, 0, intensity, max_lod };
    // `sh_irradiance` of a constant field is `sh[0] × 0.282095`: the flat
    // ambient (`Scene.setAmbient(0.18)`) in every direction.
    const ambient = flat_ambient / sh_band0;
    out.sh[0] = .{ ambient, ambient, ambient, 0 };
    return out;
}

/// The flat ambient term every surface without an `Environment` gets
/// (`world_renderer`'s `builder.setAmbient`).
pub const flat_ambient: f32 = 0.18;
/// The first SH basis constant (`ibl.shBasis`).
const sh_band0: f32 = 0.282095;

fn createBuffer(device: wgpu.WGPUDevice, label: []const u8, usage: u32, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{ .label = .{ .data = label.ptr, .length = label.len }, .usage = usage, .size = size, .mappedAtCreation = @intFromBool(false) });
}
