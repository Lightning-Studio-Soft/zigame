//! **How smoke shades itself** (docs/EFFECTS.md -> "Lit smoke"): before the
//! world's light falls on the particles, where the middle of what each lit
//! emitter has in the air is, how it spreads and how much of it there is.
//! `effects_light.wgsl` reads how much of that cloud lies between a puff and
//! each light, so the far side of a cloud is dark however many puffs it is
//! made of, for the price of a few numbers a puff.
const std = @import("std");
const wgpu = @import("wgpu");
const buffers = @import("effects_buffers.zig");
const effects_sim = @import("effects_sim.zig");
const params = @import("../effects/params.zig");
const pipeline_share = @import("pipeline_share.zig");

pub const source = @embedFile("../shaders/effects_common.wgsl") ++ @embedFile("../shaders/effects_rows.wgsl") ++ @embedFile("../shaders/effects_cloud.wgsl");

/// `Cloud` of effects_common.wgsl.
const cloud_size = 48;

pub const Clouds = struct {
    made: ?struct { layout: wgpu.WGPUBindGroupLayout, pipeline: wgpu.WGPUComputePipeline } = null,
    /// One an emitter, by its record in the simulation.
    list: buffers.Growing = .{ .label = "effects clouds", .least = 16 * cloud_size },

    pub fn deinit(self: *Clouds) void {
        self.list.deinit();
        if (self.made) |made| {
            pipeline_share.releaseComputePipeline(made.pipeline);
            pipeline_share.releaseBindGroupLayout(made.layout);
        }
        self.* = undefined;
    }

    pub fn prepare(self: *Clouds, device: wgpu.WGPUDevice) void {
        if (self.made != null) return;
        const stage = wgpu.WGPUShaderStage_Compute;
        const layout = buffers.layoutOf(device, "effects clouds", &.{
            buffers.binding(0, stage, .read),
            buffers.binding(1, stage, .read),
            buffers.binding(2, stage, .read),
            buffers.binding(3, stage, .read),
            buffers.binding(4, stage, .write),
        });
        self.made = .{ .layout = layout, .pipeline = buffers.computePipelines(device, "effects clouds", source, &.{layout}, &.{"cs_cloud"})[0] };
    }

    /// Room for a cloud of every emitter `sim` has. Before a group that reads
    /// `list` is made.
    pub fn ensure(self: *Clouds, device: wgpu.WGPUDevice, sim: *const effects_sim.Simulation) void {
        _ = self.list.ensure(device, sim.emitters.size / @sizeOf(params.Emitter) * cloud_size, null);
    }

    /// The clouds of the first `count` of `shows`, in `pass`.
    pub fn measure(self: *Clouds, device: wgpu.WGPUDevice, pass: wgpu.WGPUComputePassEncoder, sim: *const effects_sim.Simulation, shows: *const buffers.Growing, count: usize) void {
        self.prepare(device);
        const group = buffers.groupOf(device, "effects clouds", self.made.?.layout, &.{
            .{ .buffer = &sim.particles },
            .{ .buffer = &sim.emitters },
            .{ .buffer = &sim.tables },
            .{ .buffer = shows },
            .{ .buffer = &self.list },
        }, null);
        defer wgpu.wgpuBindGroupRelease(group);
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.made.?.pipeline);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, @intCast(count), 1, 1);
    }
};
