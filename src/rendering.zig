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
pub const Buffer = buffer.Buffer;
pub const RenderPipeline = pipeline.RenderPipeline;
pub const ClearColor = renderer.ClearColor;
pub const renderFrame = renderer.renderFrame;
pub const InstanceData = gpu_types.InstanceData;
pub const SceneUniforms = gpu_types.SceneUniforms;
pub const INITIAL_LIGHT_CAPACITY = constants.INITIAL_LIGHT_CAPACITY;
pub const ForwardPipeline = forward_pipeline.ForwardPipeline;
pub const ForwardConfig = forward_pipeline.ForwardConfig;
pub const MeshBuffer = forward_pipeline.MeshBuffer;
pub const DrawCommand = forward_pipeline.DrawCommand;
pub const ClusterData = cluster.ClusterData;
pub const ClusterOffset = cluster.ClusterOffset;
pub const ShadowFrameData = shadow.ShadowFrameData;
pub const buildShadowFrame = shadow.buildShadowFrame;
pub const CLUSTER_X = constants.CLUSTER_X;
pub const CLUSTER_Y = constants.CLUSTER_Y;
pub const CLUSTER_Z = constants.CLUSTER_Z;
pub const TOTAL_CLUSTERS = constants.TOTAL_CLUSTERS;
pub const NEAR_OFFSET = constants.NEAR_OFFSET;
pub const DEFAULT_SHADOW_MAP_SIZE = constants.DEFAULT_SHADOW_MAP_SIZE;
pub const CSM_CASCADE_COUNT = constants.CSM_CASCADE_COUNT;
pub const MAX_SHADOW_CASTING_LIGHTS = constants.MAX_SHADOW_CASTING_LIGHTS;
pub const ComputePipeline = compute.ComputePipeline;

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
}
