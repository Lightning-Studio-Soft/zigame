/// Renderer: clear-color pass + future forward rendering.
const std = @import("std");
const wgpu = @import("wgpu");
const GpuDevice = @import("device.zig").GpuDevice;

pub const ClearColor = struct {
    r: f64 = 0.2,
    g: f64 = 0.2,
    b: f64 = 0.2,
    a: f64 = 1.0,
};

/// Execute a single frame: acquire texture → clear → present.
pub fn renderFrame(gpu: *GpuDevice, clear: ClearColor) void {
    const surface_texture = gpu.currentTexture() orelse {
        // Surface lost — need resize
        gpu.resize(gpu.width, gpu.height);
        return;
    };

    const view = wgpu.wgpuTextureCreateView(surface_texture.texture, null);
    defer wgpu.wgpuTextureViewRelease(view);

    const encoder = gpu.createEncoder();

    const color_attachment = wgpu.WGPURenderPassColorAttachment{
        .view = view,
        .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
        .resolveTarget = null,
        .loadOp = wgpu.WGPULoadOp_Clear,
        .storeOp = wgpu.WGPUStoreOp_Store,
        .clearValue = .{ .r = clear.r, .g = clear.g, .b = clear.b, .a = clear.a },
    };

    const render_pass_desc = wgpu.WGPURenderPassDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "main", .length = 4 },
        .colorAttachmentCount = 1,
        .colorAttachments = &color_attachment,
        .depthStencilAttachment = null,
        .occlusionQuerySet = null,
        .timestampWrites = null,
    };

    const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &render_pass_desc);
    // Future: bind pipeline, set vertex/index buffers, draw calls here
    wgpu.wgpuRenderPassEncoderEnd(pass);
    wgpu.wgpuRenderPassEncoderRelease(pass);

    gpu.submit(encoder);
    gpu.present();
}
