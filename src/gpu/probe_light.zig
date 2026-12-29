//! **What light probes know, and what of it is shown** (docs/RENDERING.md → "Bounced
//! light"). The probes of `light_probes.zig` learn by turns and from few rays each. What
//! they learn goes into a texture of its own, where only their own rays look for it, and
//! from there into the one every surface reads, a share of the difference at every
//! picture and all of them together: light that changes does so evenly
//! (`shaders/light_probe_show.wgsl`). Those that have learned nothing for a while show all
//! they know, and cost nothing.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const pipeline_share = @import("pipeline_share.zig");
const trace_pass = @import("trace_pass.zig");
const env_uniforms = @import("../environment/uniforms.zig");

const text = trace_pass.text;

const shader = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++
    @embedFile("../shaders/light_probes.wgsl") ++ @embedFile("../shaders/light_probe_show.wgsl");

const format = wgpu.WGPUTextureFormat_RGBA16Float;

pub const ProbeLight = struct {
    /// Where the pairs begin in what `show` takes.
    pub const due_begins: usize = 2;

    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// The learned light: the two pictures of every probe, and below them their means.
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    sides: [2]u32,
    /// What of it is shown, which no pass can read where the surfaces do (`probe_has`).
    has: wgpu.WGPUBuffer,
    has_bytes: u64,
    /// Which pairs show more of what they know (`ProbeDue`).
    due: wgpu.WGPUBuffer,
    due_bytes: u64,
    layout: wgpu.WGPUBindGroupLayout,
    pipeline: ?wgpu.WGPUComputePipeline = null,

    /// Room for pictures of `sides` texels, those of all `pairs` of probes together.
    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, sides: [2]u32, pairs: u32) !ProbeLight {
        const texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = text("probe_light"),
            .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_StorageBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = sides[0], .height = sides[1], .depthOrArrayLayers = 1 },
            .format = format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        }) orelse return error.OutOfMemory;
        errdefer trace_pass.dropTexture(texture, null);
        const has_bytes = @as(u64, sides[0]) * sides[1] * 8;
        const due_bytes = (@as(u64, pairs) + due_begins) * 4;
        return .{
            .device = device,
            .queue = queue,
            .texture = texture,
            .view = wgpu.wgpuTextureCreateView(texture, null) orelse return error.OutOfMemory,
            .sides = sides,
            .has = storage(device, "probe_has", has_bytes),
            .has_bytes = has_bytes,
            .due = storage(device, "probe_due", due_bytes),
            .due_bytes = due_bytes,
            .layout = trace_pass.bindGroupLayout(device, "probe_light", &.{
                compute.uniformBufferEntry(8),
                trace_pass.textureEntry(17, wgpu.WGPUTextureViewDimension_2D, wgpu.WGPUTextureSampleType_Float),
                compute.storageBufferEntry(18, true),
                compute.storageBufferEntry(19, false),
                trace_pass.storageTextureEntry(26, wgpu.WGPUTextureViewDimension_2D, format),
            }),
        };
    }

    pub fn deinit(self: *ProbeLight) void {
        if (self.pipeline) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
        pipeline_share.releaseBindGroupLayout(self.layout);
        for ([_]wgpu.WGPUBuffer{ self.has, self.due }) |buffer| trace_pass.dropBuffer(buffer);
        trace_pass.dropTexture(self.texture, self.view);
        self.* = undefined;
    }

    /// Make its pipeline, on whatever thread, before the first `show`.
    pub fn make(self: *ProbeLight) void {
        self.pipeline = trace_pass.pipeline(self.device, "probe_light", shader, "show_probes", &.{self.layout}, &.{});
    }

    /// Bytes of GPU memory it holds.
    pub fn byteCount(self: *const ProbeLight) u64 {
        return @as(u64, self.sides[0]) * self.sides[1] * 8 + self.has_bytes + self.due_bytes;
    }

    /// What `shown` has of the pairs in `due` goes on to what is known by a share of the
    /// difference, and all the way where a probe began anew. `due` is that share as the bits
    /// of a number, a number that is another one each time, and then the pairs (`ProbeDue`). `environment` holds the uniforms that say
    /// where they are kept.
    pub fn show(self: *ProbeLight, encoder: wgpu.WGPUCommandEncoder, shown: wgpu.WGPUTextureView, environment: wgpu.WGPUBuffer, due: []const u32) void {
        if (due.len <= due_begins) return;
        wgpu.wgpuQueueWriteBuffer(self.queue, self.due, 0, due.ptr, due.len * @sizeOf(u32));
        const group = trace_pass.bindGroup(self.device, "probe_light", self.layout, &.{
            trace_pass.bufferEntry(8, environment, 0, @sizeOf(env_uniforms.EnvUniforms)),
            trace_pass.viewEntry(17, self.view),
            trace_pass.bufferEntry(18, self.due, 0, self.due_bytes),
            trace_pass.bufferEntry(19, self.has, 0, self.has_bytes),
            trace_pass.viewEntry(26, shown),
        });
        defer wgpu.wgpuBindGroupRelease(group);
        const pass = trace_pass.begin(encoder, "probe_shows");
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.pipeline.?);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, @intCast(due.len - due_begins), 1, 1);
        trace_pass.end(pass);
    }
};

fn storage(device: wgpu.WGPUDevice, name: []const u8, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{ .label = text(name), .usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, .size = size });
}
