//! **A picture cut out of nothing** (docs/UI.md -> "A 3D model on a screen"): a material
//! that is not see-through still writes the alpha of its texture, which nobody sees in a
//! window and everybody would see on a screen, as holes. This pass makes solid what has
//! depth, after the frame and before anybody paints it.
const std = @import("std");
const wgpu = @import("wgpu");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");
const world_renderer = @import("world_renderer.zig");

const label = "solid_alpha";

pub const SolidAlpha = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    pipeline: wgpu.WGPURenderPipeline,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) SolidAlpha {
        const source = @embedFile("../shaders/solid_alpha.wgsl");
        var wgsl = wgpu.WGPUShaderSourceWGSL{
            .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
            .code = .{ .data = source.ptr, .length = source.len },
        };
        const shader = pipeline_share.shaderModule(device, &wgpu.WGPUShaderModuleDescriptor{
            .nextInChain = @ptrCast(&wgsl),
            .label = .{ .data = label, .length = label.len },
        });
        defer pipeline_share.releaseShaderModule(shader);
        const layout = pipeline_share.pipelineLayout(device, &wgpu.WGPUPipelineLayoutDescriptor{
            .nextInChain = null,
            .label = .{ .data = label, .length = label.len },
            .bindGroupLayoutCount = 0,
            .bindGroupLayouts = null,
        });
        defer pipeline_share.releasePipelineLayout(layout);
        const color_target = wgpu.WGPUColorTargetState{
            .nextInChain = null,
            .format = world_renderer.target_format,
            .blend = null,
            .writeMask = wgpu.WGPUColorWriteMask_Alpha,
        };
        const untouched = wgpu.WGPUStencilFaceState{
            .compare = wgpu.WGPUCompareFunction_Always,
            .failOp = wgpu.WGPUStencilOperation_Keep,
            .depthFailOp = wgpu.WGPUStencilOperation_Keep,
            .passOp = wgpu.WGPUStencilOperation_Keep,
        };
        const depth = wgpu.WGPUDepthStencilState{
            .nextInChain = null,
            .format = wgpu.WGPUTextureFormat_Depth32Float,
            .depthWriteEnabled = wgpu.WGPUOptionalBool_False,
            .depthCompare = wgpu.WGPUCompareFunction_Greater,
            .stencilFront = untouched,
            .stencilBack = untouched,
            .stencilReadMask = 0,
            .stencilWriteMask = 0,
            .depthBias = 0,
            .depthBiasSlopeScale = 0,
            .depthBiasClamp = 0,
        };
        const pipeline = pipeline_share.renderPipeline(device, &wgpu.WGPURenderPipelineDescriptor{
            .nextInChain = null,
            .label = .{ .data = label, .length = label.len },
            .layout = layout,
            .vertex = .{
                .nextInChain = null,
                .module = shader,
                .entryPoint = .{ .data = "vs_main", .length = 7 },
                .constantCount = 0,
                .constants = null,
                .bufferCount = 0,
                .buffers = null,
            },
            .primitive = .{
                .nextInChain = null,
                .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
                .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
                .frontFace = wgpu.WGPUFrontFace_CCW,
                .cullMode = wgpu.WGPUCullMode_None,
                .unclippedDepth = @intFromBool(false),
            },
            .depthStencil = &depth,
            .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
            .fragment = &.{
                .nextInChain = null,
                .module = shader,
                .entryPoint = .{ .data = "fs_main", .length = 7 },
                .constantCount = 0,
                .constants = null,
                .targetCount = 1,
                .targets = &color_target,
            },
        });
        return .{ .device = device, .queue = queue, .pipeline = pipeline };
    }

    pub fn deinit(self: *SolidAlpha) void {
        pipeline_share.releaseRenderPipeline(self.pipeline);
        self.* = undefined;
    }

    /// Let nothing through `view` where `depth_view`, of the same size, has something.
    pub fn run(self: *const SolidAlpha, view: wgpu.WGPUTextureView, depth_view: wgpu.WGPUTextureView) void {
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &wgpu.WGPUCommandEncoderDescriptor{
            .nextInChain = null,
            .label = .{ .data = label, .length = label.len },
        }) orelse return;
        const attachment = wgpu.WGPURenderPassColorAttachment{
            .view = view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        };
        const depth = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = depth_view,
            .depthLoadOp = wgpu.WGPULoadOp_Load,
            .depthStoreOp = wgpu.WGPUStoreOp_Store,
            .depthClearValue = 1.0,
            .depthReadOnly = @intFromBool(false),
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilClearValue = 0,
            .stencilReadOnly = @intFromBool(false),
        };
        const pass = passes.beginRender(encoder, &wgpu.WGPURenderPassDescriptor{
            .nextInChain = null,
            .label = .{ .data = label, .length = label.len },
            .colorAttachmentCount = 1,
            .colorAttachments = &attachment,
            .depthStencilAttachment = &depth,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, self.pipeline);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        passes.endRender(pass);
        submit.submitEncoder(self.queue, encoder, label);
    }
};

test {
    std.testing.refAllDecls(@This());
}
