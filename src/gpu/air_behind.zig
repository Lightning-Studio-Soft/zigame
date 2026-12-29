//! **What fog at `high` asks the sun's blocks through, made behind the frames of a window** (docs/RENDERING.md →
//! "Air that light shines through"): the light pass that asks them, and the pass that makes them. A driver that
//! compiles slowly takes seconds for the two, and the window would stand still for as long. Until they are there each
//! point of a cell asks the sun's map by itself, as it always does in a very wide window.
//!
//! They are lent to the workers of `pipeline_builder.zig` (`Builder.lend`) as one job: there may be no more than two of
//! them, and one is to be free for what a frame asks for (`lit_ahead.least_crew`). A picture that is read back, a test
//! and a measurement wait for them, and so does a scene's first picture where the driver compiles quickly
//! (`world_air.warm`).
const std = @import("std");
const wgpu = @import("wgpu");
const loading = @import("../assets/loader.zig");
const air = @import("air.zig");
const air_blocks = @import("air_blocks.zig");
const air_seen = @import("air_seen.zig");
const compute = @import("compute.zig");
const gpu_errors = @import("gpu_errors.zig");
const pipeline_share = @import("pipeline_share.zig");
const Builder = @import("pipeline_builder.zig").Builder;

pub const Coming = struct {
    allocator: std.mem.Allocator,
    device: wgpu.WGPUDevice,
    /// Gone when the renderer ends (`Builder.deinit`), which leaves the job idle.
    workers: *loading.Loader,
    layouts: [2]wgpu.WGPUBindGroupLayout,
    /// What the blocks are made by.
    shader: []const u8,
    /// Whether the light pass is the one for a scene where light bounces.
    probes: bool,
    job: loading.Job = .{ .run = make },
    light: wgpu.WGPUComputePipeline = null,
    blocks: ?compute.ComputePipeline = null,
    seen: ?air_seen.Passes = null,
    /// The device said that something is wrong while they were made.
    doubted: std.atomic.Value(bool) = .init(false),

    /// Have both made, or null: there is no thread for it.
    pub fn order(builder: *Builder, device: wgpu.WGPUDevice, shader: []const u8, probes: bool) ?*Coming {
        const allocator = builder.allocator orelse return null;
        const self = allocator.create(Coming) catch return null;
        self.* = .{ .allocator = allocator, .device = device, .workers = undefined, .layouts = air.lightLayouts(device), .shader = shader, .probes = probes };
        if (!builder.lend(&self.job)) {
            self.destroy();
            return null;
        }
        self.workers = builder.workers.?;
        return self;
    }

    fn make(job: *loading.Job, _: std.Io) void {
        const self: *Coming = @fieldParentPtr("job", job);
        pipeline_share.ordered = true;
        defer pipeline_share.ordered = false;
        const errors = gpu_errors.count();
        self.light = air.lightPipeline(self.device, self.layouts, air.light_source, self.probes);
        self.blocks = air_blocks.createPipeline(self.device, self.shader);
        self.seen = .init(self.device);
        if (gpu_errors.count() != errors) self.doubted.store(true, .release);
    }

    /// Whether both are made, and a frame has begun since.
    pub fn isThere(self: *const Coming) bool {
        return self.job.isIdle();
    }

    /// Go on when both are made.
    pub fn finish(self: *Coming) void {
        self.workers.claim(&self.job, self.workers.io);
    }

    /// Give back what nobody took. When no worker has it.
    pub fn destroy(self: *Coming) void {
        std.debug.assert(self.isThere());
        if (self.light) |light| pipeline_share.releaseComputePipeline(light);
        if (self.blocks) |*blocks| blocks.deinit();
        if (self.seen) |*seen| seen.deinit();
        for (self.layouts) |layout| pipeline_share.releaseBindGroupLayout(layout);
        self.allocator.destroy(self);
    }
};
