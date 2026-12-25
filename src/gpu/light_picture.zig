//! **The light that has bounced as a picture of its own** (docs/RENDERING.md → "Bounced light"),
//! half as wide and half as high as the scene's. To ask the light probes costs more than all else
//! a pixel does, so they are asked once for every four pixels, before the scene is drawn, and the
//! lit shaders take the light from the picture (`shaders/light_probes.wgsl`, `probe_light_here`).
//! In the same submit as the scene, right before its main pass:
//!
//! 1. **The depth** of all that is opaque, drawn once more without a surface. A thing that is not
//!    in it, or that bends in a shader of its own, asks the probes itself.
//! 2. **The shade where things touch** (`light_contact.zig`), from that depth.
//! 3. **The light** (`cs_probe_picture`): what the probes have for what each texel shows, and
//!    where and which way its surface is.
//! 4. **Evenly along that surface** (`cs_probe_gather`, `cs_probe_show`), less the shade, and into
//!    the probes' texture, whose slot is the only one lit shaders have.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const forward = @import("forward_pipeline.zig");
const light_contact = @import("light_contact.zig");
const math = @import("../math/vec.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const shadow_contact = @import("shadow_contact.zig");
const trace_pass = @import("trace_pass.zig");

const EnvUniforms = env_uniforms.EnvUniforms;
const label = trace_pass.text;

/// The texels' format, which the probes' texture has as well.
pub const format = wgpu.WGPUTextureFormat_RGBA16Float;
/// The light, the light in a narrow cone, the surface, and what another normal gets: two by two in
/// the probes' texture.
const part_count = 4;

const source = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/light_probes.wgsl") ++
    @embedFile("../shaders/contact_view.wgsl") ++ light_contact.second_group ++ @embedFile("../shaders/light_picture.wgsl");

/// What its parts take together, two by two, in the probes' texture.
pub fn roomOf(width: u32, height: u32) [2]u32 {
    const sides = sidesOf(width, height);
    return .{ sides[0] * 2, sides[1] * 2 };
}

/// How large the picture of one `width` x `height` is.
pub fn sidesOf(width: u32, height: u32) [2]u32 {
    return .{ (width + 1) / 2, (height + 1) / 2 };
}

/// What a frame's picture is made from.
pub const Now = struct {
    view: shadow_contact.ContactPass.View,
    view_proj: math.Mat,
    /// The main pass's.
    draws: []const forward.DrawCommand,
    /// The probes' texture, with room for the picture.
    probes: wgpu.WGPUTextureView,
    /// How far around it a surface is closed in by what is near, in metres.
    reach: f32,
    width: u32,
    height: u32,
};

const Texture = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
};

pub const LightPicture = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    contact: light_contact.LightContact,
    /// The camera's matrix, as a shadow pass has its light's.
    camera: wgpu.WGPUBuffer,
    camera_group: ?wgpu.WGPUBindGroup = null,
    /// Group 0 of the pass that asks the probes, and of those after it, and group 1 of each.
    probes_layout: wgpu.WGPUBindGroupLayout,
    told_layout: wgpu.WGPUBindGroupLayout,
    asks_layout: wgpu.WGPUBindGroupLayout,
    gathers_layout: wgpu.WGPUBindGroupLayout,
    shows_layout: wgpu.WGPUBindGroupLayout,
    asks: wgpu.WGPUComputePipeline,
    gathers: wgpu.WGPUComputePipeline,
    shows: wgpu.WGPUComputePipeline,
    depth: ?Texture = null,
    /// What the probes say, and the light of the places around each texel.
    parts: ?[part_count]Texture = null,
    gathered: ?Texture = null,
    width: u32 = 0,
    height: u32 = 0,
    now: ?Now = null,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) LightPicture {
        const flat = wgpu.WGPUTextureViewDimension_2D;
        const probes_layout = trace_pass.bindGroupLayout(device, "light_picture_probes", &.{
            compute.uniformBufferEntry(8),
            trace_pass.textureEntry(11, flat, wgpu.WGPUTextureSampleType_Float),
            trace_pass.samplerEntry(12),
        });
        const told_layout = trace_pass.bindGroupLayout(device, "light_picture_told", &.{compute.uniformBufferEntry(8)});
        var asks: [3 + part_count]wgpu.WGPUBindGroupLayoutEntry = undefined;
        asks[0..3].* = .{
            trace_pass.textureEntry(0, flat, wgpu.WGPUTextureSampleType_Depth),
            compute.uniformBufferEntry(1),
            trace_pass.textureEntry(2, flat, wgpu.WGPUTextureSampleType_UnfilterableFloat),
        };
        const camera = compute.uniformBufferEntry(1);
        var reads: [part_count]wgpu.WGPUBindGroupLayoutEntry = undefined;
        for (asks[3..], &reads, 0..) |*made, *read, part| {
            made.* = trace_pass.storageTextureEntry(@intCast(4 + part), flat, format);
            read.* = trace_pass.textureEntry(@intCast(8 + part), flat, wgpu.WGPUTextureSampleType_UnfilterableFloat);
        }
        const asks_layout = trace_pass.bindGroupLayout(device, "light_picture_asks", &asks);
        const gathers_layout = trace_pass.bindGroupLayout(device, "light_picture_gathers", &.{ camera, reads[0], reads[2], trace_pass.storageTextureEntry(13, flat, format) });
        const shows_layout = trace_pass.bindGroupLayout(device, "light_picture_shows", &([_]wgpu.WGPUBindGroupLayoutEntry{camera} ++ reads ++ [_]wgpu.WGPUBindGroupLayoutEntry{
            trace_pass.textureEntry(12, flat, wgpu.WGPUTextureSampleType_UnfilterableFloat),
            trace_pass.storageTextureEntry(14, flat, format),
        }));
        return .{
            .device = device,
            .queue = queue,
            .contact = .init(device, queue),
            .camera = compute.createUniformBuffer(device, "light_picture_camera", std.mem.asBytes(&std.mem.zeroes([16]f32))),
            .probes_layout = probes_layout,
            .told_layout = told_layout,
            .asks_layout = asks_layout,
            .gathers_layout = gathers_layout,
            .shows_layout = shows_layout,
            .asks = trace_pass.pipeline(device, "light_picture", source, "cs_probe_picture", &.{ probes_layout, asks_layout }, &.{ .{ .name = "PROBE_LIT", .value = 1 }, .{ .name = "PROBE_PICTURE", .value = 1 } }),
            .gathers = trace_pass.pipeline(device, "light_picture", source, "cs_probe_gather", &.{ told_layout, gathers_layout }, &.{}),
            .shows = trace_pass.pipeline(device, "light_picture", source, "cs_probe_show", &.{ told_layout, shows_layout }, &.{}),
        };
    }

    pub fn deinit(self: *LightPicture) void {
        self.letGo();
        self.contact.deinit();
        if (self.camera_group) |group| wgpu.wgpuBindGroupRelease(group);
        trace_pass.dropBuffer(self.camera);
        for ([_]wgpu.WGPUComputePipeline{ self.asks, self.gathers, self.shows }) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
        for ([_]wgpu.WGPUBindGroupLayout{ self.probes_layout, self.told_layout, self.asks_layout, self.gathers_layout, self.shows_layout }) |layout| pipeline_share.releaseBindGroupLayout(layout);
        self.* = undefined;
    }

    /// Give the pictures' memory back: the frame has no use for them.
    pub fn letGo(self: *LightPicture) void {
        self.contact.letGo();
        if (self.depth) |held| trace_pass.dropTexture(held.texture, held.view);
        if (self.parts) |parts| for (parts) |held| trace_pass.dropTexture(held.texture, held.view);
        if (self.gathered) |held| trace_pass.dropTexture(held.texture, held.view);
        self.depth = null;
        self.parts = null;
        self.gathered = null;
        self.width = 0;
        self.height = 0;
    }

    fn make(self: *const LightPicture, name: []const u8, sides: [2]u32, of: wgpu.WGPUTextureFormat, usage: wgpu.WGPUTextureUsage) !Texture {
        const texture = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .label = label(name),
            .usage = usage | wgpu.WGPUTextureUsage_TextureBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = sides[0], .height = sides[1], .depthOrArrayLayers = 1 },
            .format = of,
            .mipLevelCount = 1,
            .sampleCount = 1,
        }) orelse return error.OutOfMemory;
        errdefer trace_pass.dropTexture(texture, null);
        return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null) orelse return error.OutOfMemory };
    }

    /// Room for a frame's picture, which `record` then makes. Nothing may fail after it.
    pub fn prepare(self: *LightPicture, now: Now) !void {
        self.now = null;
        if (self.width != now.width or self.height != now.height) {
            self.letGo();
            errdefer self.letGo();
            self.depth = try self.make("light_depth", .{ now.width, now.height }, wgpu.WGPUTextureFormat_Depth32Float, wgpu.WGPUTextureUsage_RenderAttachment);
            var parts: [part_count]Texture = undefined;
            var made: usize = 0;
            errdefer for (parts[0..made]) |held| trace_pass.dropTexture(held.texture, held.view);
            while (made < part_count) : (made += 1) parts[made] = try self.make("light_picture", sidesOf(now.width, now.height), format, wgpu.WGPUTextureUsage_StorageBinding);
            self.gathered = try self.make("light_picture", sidesOf(now.width, now.height), format, wgpu.WGPUTextureUsage_StorageBinding);
            self.parts = parts;
            self.width = now.width;
            self.height = now.height;
        }
        const matrix = math.matToBytes(now.view_proj);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.camera, 0, &matrix, matrix.len);
        self.contact.prepare(&now.view, now.reach, now.width, now.height);
        self.now = now;
    }

    /// Where the picture of one `width` x `height` is, for the shaders
    /// (`EnvUniforms.probe_picture`): below row `top` of the probes' texture.
    pub fn told(top: u32, width: u32, height: u32, reach: f32) [4]f32 {
        return .{ @floatFromInt(top), @floatFromInt(width), @floatFromInt(height), reach };
    }

    /// `ForwardPipeline.light_step`.
    pub fn record(context: *anyopaque, encoder: wgpu.WGPUCommandEncoder, pipeline: *const forward.ForwardPipeline) void {
        const self: *LightPicture = @ptrCast(@alignCast(context));
        const now = self.now orelse return;
        self.now = null;
        self.drawDepth(encoder, pipeline, now.draws);
        const open = self.contact.record(encoder, self.depth.?.view);

        const probes = trace_pass.bindGroup(self.device, "light_picture_probes", self.probes_layout, &.{
            trace_pass.bufferEntry(8, pipeline.env_uniform_buffer, 0, @sizeOf(EnvUniforms)),
            trace_pass.viewEntry(11, now.probes),
            trace_pass.samplerBinding(12, pipeline.env_sampler),
        });
        defer wgpu.wgpuBindGroupRelease(probes);
        const where = trace_pass.bindGroup(self.device, "light_picture_told", self.told_layout, &.{trace_pass.bufferEntry(8, pipeline.env_uniform_buffer, 0, @sizeOf(EnvUniforms))});
        defer wgpu.wgpuBindGroupRelease(where);
        const camera = self.contact.frameEntry(1);
        var asked: [3 + part_count]wgpu.WGPUBindGroupEntry = undefined;
        asked[0..3].* = .{ trace_pass.viewEntry(0, self.depth.?.view), camera, trace_pass.viewEntry(2, open) };
        var reads: [part_count]wgpu.WGPUBindGroupEntry = undefined;
        for (self.parts.?, asked[3..], &reads, 0..) |held, *made, *read, part| {
            made.* = trace_pass.viewEntry(@intCast(4 + part), held.view);
            read.* = trace_pass.viewEntry(@intCast(8 + part), held.view);
        }
        const gathered = self.gathered.?.view;
        const asks = trace_pass.bindGroup(self.device, "light_picture_asks", self.asks_layout, &asked);
        defer wgpu.wgpuBindGroupRelease(asks);
        const gathers = trace_pass.bindGroup(self.device, "light_picture_gathers", self.gathers_layout, &.{ camera, reads[0], reads[2], trace_pass.viewEntry(13, gathered) });
        defer wgpu.wgpuBindGroupRelease(gathers);
        const shows = trace_pass.bindGroup(self.device, "light_picture_shows", self.shows_layout, &([_]wgpu.WGPUBindGroupEntry{camera} ++ reads ++ [_]wgpu.WGPUBindGroupEntry{ trace_pass.viewEntry(12, gathered), trace_pass.viewEntry(14, now.probes) }));
        defer wgpu.wgpuBindGroupRelease(shows);

        const sides = sidesOf(now.width, now.height);
        run(encoder, "light_asks", self.asks, .{ probes, asks }, sides);
        run(encoder, "light_gathers", self.gathers, .{ where, gathers }, sides);
        run(encoder, "light_shows", self.shows, .{ where, shows }, sides);
    }

    /// One of the passes, for every texel.
    fn run(encoder: wgpu.WGPUCommandEncoder, name: []const u8, pipeline: wgpu.WGPUComputePipeline, groups: [2]wgpu.WGPUBindGroup, sides: [2]u32) void {
        const pass = trace_pass.begin(encoder, name);
        wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
        for (groups, 0..) |group, index| wgpu.wgpuComputePassEncoderSetBindGroup(pass, @intCast(index), group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (sides[0] + 7) / 8, (sides[1] + 7) / 8, 1);
        trace_pass.end(pass);
    }

    fn drawDepth(self: *LightPicture, encoder: wgpu.WGPUCommandEncoder, pipeline: *const forward.ForwardPipeline, draws: []const forward.DrawCommand) void {
        if (self.camera_group == null) {
            self.camera_group = trace_pass.bindGroup(self.device, "light_picture_camera", pipeline.shadow_bind_group_layout, &.{trace_pass.bufferEntry(0, self.camera, 0, @sizeOf([16]f32))});
        }
        const attachment = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = self.depth.?.view,
            .depthLoadOp = wgpu.WGPULoadOp_Clear,
            .depthStoreOp = wgpu.WGPUStoreOp_Store,
            .depthClearValue = 1.0,
            .depthReadOnly = @intFromBool(false),
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilClearValue = 0,
            .stencilReadOnly = @intFromBool(true),
        };
        const pass = passes.beginRender(encoder, &.{ .label = label("light_depth"), .colorAttachmentCount = 0, .colorAttachments = null, .depthStencilAttachment = &attachment });
        const nowhere: u32 = 0;
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.camera_group.?, 1, &nowhere);
        var current: wgpu.WGPURenderPipeline = null;
        for (draws) |*draw| {
            // A crowd's units bend in a shader of their own, and glass shows what is behind it.
            if (draw.shadow_only or draw.translucent or draw.indirect != null or draw.seesThrough()) continue;
            pipeline.encodeDepthDraw(pass, draw, &current);
        }
        passes.endRender(pass);
    }
};

test {
    _ = @import("light_picture_tests.zig");
}
