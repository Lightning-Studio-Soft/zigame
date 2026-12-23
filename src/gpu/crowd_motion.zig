//! Where a crowd's units stood on the last frame, for the motion vectors
//! (docs/RENDERING.md → "Screen-space effects" → "Motion vectors",
//! `velocity_pass.zig`). A crowd is placed on the GPU from the simulation's
//! rows (`crowd_draw.zig`), so its past is kept there too: a compute pass
//! (`shaders/crowd_motion.wgsl`) places every instance once more, hands the
//! draw the place it kept last frame and keeps this one instead. It runs only
//! on frames that draw motion vectors, and its buffers are made on the first.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const crowd_draw = @import("crowd_draw.zig");

/// Instances a workgroup looks at (`shaders/crowd_motion.wgsl`).
const group_size: u32 = 256;
/// Bytes of `history` an instance has: its place, its look, its id and frame.
const history_bytes: u64 = 48;

/// `CrowdMotionFrame` in `shaders/crowd_motion.wgsl`.
const FrameNumbers = extern struct {
    now: u32,
    before: u32,
    spare: [2]u32 = @splat(0),
};

/// One crowd's kept places on one line of frames (`crowd_draw.State.motion`),
/// released with it: 80 bytes an instance.
pub const Places = struct {
    /// Every slot's place, look, id and the frame it was drawn on.
    history: wgpu.WGPUBuffer,
    /// The last frame's place of every instance this frame draws.
    before: wgpu.WGPUBuffer,
    update_group: wgpu.WGPUBindGroup,
    draw_group: wgpu.WGPUBindGroup,

    pub fn release(self: *Places) void {
        wgpu.wgpuBindGroupRelease(self.update_group);
        wgpu.wgpuBindGroupRelease(self.draw_group);
        wgpu.wgpuBufferRelease(self.history);
        wgpu.wgpuBufferRelease(self.before);
    }
};

/// The pass that keeps them, owned by `velocity_pass.VelocityPass`: one for
/// each line of frames (`frame_past.zig`), which counts its own frames and has
/// places of its own to keep them in.
pub const CrowdMotion = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    update_layout: ?wgpu.WGPUBindGroupLayout = null,
    /// The vertex stages' group (`shaders/velocity_crowd.wgsl`, group 2).
    draw_layout: ?wgpu.WGPUBindGroupLayout = null,
    pipeline: ?wgpu.WGPUComputePipeline = null,
    frame_buffer: ?wgpu.WGPUBuffer = null,
    /// Counts the frames that kept places. 0 is a slot never written.
    number: u32 = 0,
    /// Whose frames: the window's (0), or the pictures' asked for in between.
    line: u1 = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) CrowdMotion {
        return .{ .device = device, .queue = queue };
    }

    pub fn deinit(self: *CrowdMotion) void {
        if (self.pipeline) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
        if (self.update_layout) |layout| pipeline_share.releaseBindGroupLayout(layout);
        if (self.draw_layout) |layout| pipeline_share.releaseBindGroupLayout(layout);
        if (self.frame_buffer) |buffer| wgpu.wgpuBufferRelease(buffer);
    }

    /// Give every crowd drawn this frame somewhere to keep its places, and
    /// its draws the group they read the last ones from. Answers whether there
    /// is any. `continues`: the last frame kept them too.
    pub fn prepare(self: *CrowdMotion, crowds: *crowd_draw.CrowdDraw, continues: bool) bool {
        var any = false;
        var states = crowds.states.valueIterator();
        while (states.next()) |entry| {
            const state = entry.*;
            if (state.seen != crowds.frame) continue;
            if (!any) {
                any = true;
                self.ensurePipeline();
                // Past the last frame's number when that one kept nothing.
                self.number +%= if (continues) 1 else 2;
                const numbers = FrameNumbers{ .now = self.number, .before = self.number -% 1 };
                wgpu.wgpuQueueWriteBuffer(self.queue, self.frame_buffer.?, 0, &numbers, @sizeOf(FrameNumbers));
            }
            const kept = &state.motion[self.line];
            if (kept.* == null) kept.* = self.makePlaces(state.rows, state.capacity, state.params, state.placed, state.instance_capacity);
            const places = kept.*.?.draw_group;
            const animated = state.groups_vat_id != 0;
            state.mesh_draw.motion = .{ .shape = if (animated) .animated else .mesh, .places = places };
            state.lod_draw.motion = .{ .shape = .animated_lod, .places = places };
            state.impostor_draw.motion = .{ .shape = .card, .places = places };
        }
        return any;
    }

    /// Record the pass that hands over the last places and keeps this
    /// frame's. After the crowds' cull passes, before the velocity pass.
    pub fn record(self: *const CrowdMotion, encoder: wgpu.WGPUCommandEncoder, crowds: *const crowd_draw.CrowdDraw) void {
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("crowd_motion"), .timestampWrites = null });
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.pipeline.?);
        var states = crowds.states.valueIterator();
        while (states.next()) |entry| {
            const state = entry.*;
            if (state.seen != crowds.frame) continue;
            const kept = state.motion[self.line] orelse continue;
            const groups = (state.considered + group_size - 1) / group_size;
            if (groups == 0) continue;
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, kept.update_group, 0, null);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, @min(groups, crowd_draw.cull_groups_x), (groups + crowd_draw.cull_groups_x - 1) / crowd_draw.cull_groups_x, 1);
        }
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
    }

    fn makePlaces(self: *const CrowdMotion, rows: wgpu.WGPUBuffer, capacity: u32, params: wgpu.WGPUBuffer, placed: wgpu.WGPUBuffer, instances: u32) Places {
        const before_bytes = crowd_draw.placedBytes(instances);
        const kept_bytes = @as(u64, @max(instances, 1)) * history_bytes;
        // Both start as zeroes: no slot's last frame is one that was drawn.
        const history = createBuffer(self.device, "crowd_history", wgpu.WGPUBufferUsage_Storage, kept_bytes);
        const before = createBuffer(self.device, "crowd_places_before", wgpu.WGPUBufferUsage_Storage, before_bytes);
        const update_entries = [_]wgpu.WGPUBindGroupEntry{
            crowd_draw.bufferEntry(0, rows, 0, crowd_draw.rowsBytes(capacity)),
            crowd_draw.bufferEntry(1, params, 0, @sizeOf(crowd_draw.Params)),
            crowd_draw.bufferEntry(2, placed, 0, before_bytes),
            crowd_draw.bufferEntry(3, history, 0, kept_bytes),
            crowd_draw.bufferEntry(4, before, 0, before_bytes),
            crowd_draw.bufferEntry(5, self.frame_buffer.?, 0, @sizeOf(FrameNumbers)),
        };
        const draw_entries = [_]wgpu.WGPUBindGroupEntry{crowd_draw.bufferEntry(0, before, 0, before_bytes)};
        return .{
            .history = history,
            .before = before,
            .update_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("crowd_motion"), .layout = self.update_layout.?, .entryCount = update_entries.len, .entries = &update_entries }),
            .draw_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("crowd_places_before"), .layout = self.draw_layout.?, .entryCount = draw_entries.len, .entries = &draw_entries }),
        };
    }

    /// The pass and its layouts, made on the first crowd.
    pub fn ensurePipeline(self: *CrowdMotion) void {
        if (self.pipeline != null) return;
        const compute = wgpu.WGPUShaderStage_Compute;
        const update_entries = [_]wgpu.WGPUBindGroupLayoutEntry{
            crowd_draw.bufferLayout(0, compute, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
            crowd_draw.bufferLayout(1, compute, wgpu.WGPUBufferBindingType_Uniform),
            crowd_draw.bufferLayout(2, compute, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
            crowd_draw.bufferLayout(3, compute, wgpu.WGPUBufferBindingType_Storage),
            crowd_draw.bufferLayout(4, compute, wgpu.WGPUBufferBindingType_Storage),
            crowd_draw.bufferLayout(5, compute, wgpu.WGPUBufferBindingType_Uniform),
        };
        const draw_entries = [_]wgpu.WGPUBindGroupLayoutEntry{crowd_draw.bufferLayout(0, wgpu.WGPUShaderStage_Vertex, wgpu.WGPUBufferBindingType_ReadOnlyStorage)};
        self.update_layout = pipeline_share.bindGroupLayout(self.device, &.{ .nextInChain = null, .label = label("crowd_motion"), .entryCount = update_entries.len, .entries = &update_entries });
        self.draw_layout = pipeline_share.bindGroupLayout(self.device, &.{ .nextInChain = null, .label = label("crowd_places_before"), .entryCount = draw_entries.len, .entries = &draw_entries });
        self.frame_buffer = createBuffer(self.device, "crowd_motion_frame", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(FrameNumbers));
        const shader = crowd_draw.createShaderModule(self.device, "crowd_motion", source);
        defer pipeline_share.releaseShaderModule(shader);
        const layout = pipeline_share.pipelineLayout(self.device, &.{ .nextInChain = null, .label = label("crowd_motion"), .bindGroupLayoutCount = 1, .bindGroupLayouts = &self.update_layout.? });
        defer pipeline_share.releasePipelineLayout(layout);
        self.pipeline = pipeline_share.computePipeline(self.device, &.{
            .nextInChain = null,
            .label = label("crowd_motion"),
            .layout = layout,
            .compute = .{ .nextInChain = null, .module = shader, .entryPoint = label("cs_crowd_motion"), .constantCount = 0, .constants = null },
        });
    }
};

const source = @embedFile("../shaders/crowd_common.wgsl") ++ @embedFile("../shaders/crowd_rows.wgsl") ++ @embedFile("../shaders/crowd_motion.wgsl");

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

fn createBuffer(device: wgpu.WGPUDevice, name: []const u8, usage: wgpu.WGPUBufferUsage, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{ .nextInChain = null, .label = label(name), .usage = usage, .size = size, .mappedAtCreation = @intFromBool(false) });
}
