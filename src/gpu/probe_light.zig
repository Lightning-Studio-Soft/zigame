//! **What light probes know, and what of it is shown** (docs/RENDERING.md → "Bounced
//! light"). The probes of `light_probes.zig` learn by turns and from few rays each. What
//! they learn goes into a texture of its own, where only their own rays look for it, and
//! from there into the one every surface reads, a share of the difference at every
//! picture and all of them together: light that changes does so evenly
//! (`shaders/light_probe_show.wgsl`).
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const trace_pass = @import("trace_pass.zig");
const env_uniforms = @import("../environment/uniforms.zig");

const text = trace_pass.text;

const shader = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++
    @embedFile("../shaders/light_probes.wgsl") ++ @embedFile("../shaders/light_probe_show.wgsl");

const format = wgpu.WGPUTextureFormat_RGBA16Float;

/// Corners of what is drawn for a probe: two pictures of light and its mean.
const corners = 18;

pub const ProbeLight = struct {
    device: wgpu.WGPUDevice,
    /// The learned light: the two pictures of every probe, and below them their means.
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    sides: [2]u32,
    layout: wgpu.WGPUBindGroupLayout,
    /// For probes that go on from what they show, and for those that began anew.
    pipelines: [2]?wgpu.WGPURenderPipeline = .{ null, null },

    /// Room for pictures of `sides` texels, all probes' together.
    pub fn init(device: wgpu.WGPUDevice, sides: [2]u32) !ProbeLight {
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
        var uniforms = compute.uniformBufferEntry(8);
        uniforms.visibility = wgpu.WGPUShaderStage_Vertex;
        var known = trace_pass.textureEntry(17, wgpu.WGPUTextureViewDimension_2D, wgpu.WGPUTextureSampleType_Float);
        known.visibility = wgpu.WGPUShaderStage_Vertex | wgpu.WGPUShaderStage_Fragment;
        return .{
            .device = device,
            .texture = texture,
            .view = wgpu.wgpuTextureCreateView(texture, null) orelse return error.OutOfMemory,
            .sides = sides,
            .layout = trace_pass.bindGroupLayout(device, "probe_light", &.{ uniforms, known }),
        };
    }

    pub fn deinit(self: *ProbeLight) void {
        for (self.pipelines) |held| if (held) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        pipeline_share.releaseBindGroupLayout(self.layout);
        trace_pass.dropTexture(self.texture, self.view);
        self.* = undefined;
    }

    /// Bytes of GPU memory it holds.
    pub fn byteCount(self: *const ProbeLight) u64 {
        return @as(u64, self.sides[0]) * self.sides[1] * 8;
    }

    /// What `shown` has of `probes` probes goes on to what is known by `share` of the
    /// difference, and all the way where a probe began anew. `environment` holds the
    /// uniforms that say where they are kept.
    pub fn show(self: *ProbeLight, encoder: wgpu.WGPUCommandEncoder, shown: wgpu.WGPUTextureView, environment: wgpu.WGPUBuffer, probes: u32, share: f32) void {
        const group = trace_pass.bindGroup(self.device, "probe_light", self.layout, &.{
            trace_pass.bufferEntry(8, environment, 0, @sizeOf(env_uniforms.EnvUniforms)),
            trace_pass.viewEntry(17, self.view),
        });
        defer wgpu.wgpuBindGroupRelease(group);
        const attachment = wgpu.WGPURenderPassColorAttachment{
            .nextInChain = null,
            .view = shown,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        };
        const pass = passes.beginRender(encoder, &.{
            .nextInChain = null,
            .label = text("probe_blend"),
            .colorAttachmentCount = 1,
            .colorAttachments = &attachment,
            .depthStencilAttachment = null,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
        for (&self.pipelines, [_]f64{ share, 1 }, [_][]const u8{ "vs_probe_goes_on", "vs_probe_begins" }) |*held, part, entry| {
            if (part <= 0) continue;
            if (held.* == null) held.* = self.pipelineOf(entry);
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, held.*.?);
            wgpu.wgpuRenderPassEncoderSetBlendConstant(pass, &.{ .r = part, .g = part, .b = part, .a = part });
            wgpu.wgpuRenderPassEncoderDraw(pass, corners, probes, 0, 0);
        }
        passes.endRender(pass);
    }

    fn pipelineOf(self: *const ProbeLight, entry: []const u8) wgpu.WGPURenderPipeline {
        var wgsl = wgpu.WGPUShaderSourceWGSL{
            .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
            .code = text(shader),
        };
        const module = pipeline_share.shaderModule(self.device, &.{ .nextInChain = @ptrCast(&wgsl), .label = text("probe_light") });
        defer pipeline_share.releaseShaderModule(module);
        const layout = pipeline_share.pipelineLayout(self.device, &.{
            .nextInChain = null,
            .label = text("probe_light"),
            .bindGroupLayoutCount = 1,
            .bindGroupLayouts = &self.layout,
        });
        defer pipeline_share.releasePipelineLayout(layout);
        const part = wgpu.WGPUBlendComponent{ .operation = wgpu.WGPUBlendOperation_Add, .srcFactor = wgpu.WGPUBlendFactor_Constant, .dstFactor = wgpu.WGPUBlendFactor_OneMinusConstant };
        const blend = wgpu.WGPUBlendState{ .color = part, .alpha = part };
        const target = wgpu.WGPUColorTargetState{ .nextInChain = null, .format = format, .blend = &blend, .writeMask = wgpu.WGPUColorWriteMask_All };
        return pipeline_share.renderPipeline(self.device, &.{
            .nextInChain = null,
            .label = text("probe_light"),
            .layout = layout,
            .vertex = .{ .nextInChain = null, .module = module, .entryPoint = text(entry), .constantCount = 0, .constants = null, .bufferCount = 0, .buffers = null },
            .primitive = .{ .nextInChain = null, .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None, .unclippedDepth = @intFromBool(false) },
            .depthStencil = null,
            .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
            .fragment = &.{ .nextInChain = null, .module = module, .entryPoint = text("fs_probe_shown"), .constantCount = 0, .constants = null, .targetCount = 1, .targets = &target },
        });
    }
};
