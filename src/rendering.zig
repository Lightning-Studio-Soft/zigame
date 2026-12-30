/// zigame-rendering: GPU pipeline, buffers, shaders, shadows.
/// Depends on core + scene + wgpu (C dependency).
pub const wgpu = @import("wgpu");

pub const device = @import("gpu/device.zig");
pub const buffer = @import("gpu/buffer.zig");
pub const pipeline = @import("gpu/pipeline.zig");
pub const renderer = @import("gpu/renderer.zig");
pub const gpu_types = @import("gpu/gpu_types.zig");
pub const forward_pipeline = @import("gpu/forward_pipeline.zig");
pub const cluster = @import("gpu/cluster.zig");
pub const constants = @import("gpu/constants.zig");
pub const shadow = @import("gpu/shadow_system.zig");
pub const compute = @import("gpu/compute.zig");
/// The swapchain format rule and the present pass (docs/RENDERING.md -> "The swapchain").
pub const surface_format = @import("gpu/surface_format.zig");
pub const surface_present = @import("gpu/surface_present.zig");

pub const GpuDevice = device.GpuDevice;
pub const renderFrame = renderer.renderFrame;

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
}
