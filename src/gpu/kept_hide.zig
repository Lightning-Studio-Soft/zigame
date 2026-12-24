//! **Which of the picks the camera sees** (docs/RENDERING.md → "What hides
//! what"): each one's box is tested against this frame's depth pyramid
//! (`gpu/depth_pyramid.zig`), and the seen are counted and put before the hidden
//! ones of their draw (`shaders/kept_hide.wgsl`), on the way into the gather
//! (`gpu/kept_gather.zig`). The camera's passes then draw as many of a draw's
//! instances as the GPU says; the shadow passes draw them all.
//!
//! What was hidden comes back a frame or two later (`hear`), for the choice of
//! the next occluders and for the numbers a person reads: never for the
//! picture. A browser hears nothing back.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const culling = @import("culling.zig");
const depth_pyramid = @import("depth_pyramid.zig");
const DrawCommand = @import("forward_pipeline.zig").DrawCommand;
const kept_gather = @import("kept_gather.zig");
const pipeline_share = @import("pipeline_share.zig");

const Allocator = std.mem.Allocator;
const Growing = kept_gather.Growing;
const label = kept_gather.label;

/// Every entry point that hides, and what they share with the gather.
pub const source = kept_gather.source ++ depth_pyramid.hidden_source ++ @embedFile("../shaders/kept_hide.wgsl");

/// `block_picks`, `span_blocks` and the workgroup sizes in the shader.
const block_picks = 32;
const span_blocks = 64;
const span_group = 16;
const run_group = 16;
/// The words of one draw's arguments.
const argument_words = 5;
/// Frames whose answers may be on their way at once.
const slot_count = 3;
/// A browser's own loop is never waited for, nor asked.
const hears = builtin.cpu.arch != .wasm32;

/// One instanced draw's picks (`Run` in the shader, field for field).
pub const Run = extern struct {
    first: u32,
    count: u32,
    /// The indices, or the vertices of a mesh without, of one instance.
    corners: u32,
    flags: Flags,
    /// The mesh's own box: the middle, and half the size.
    middle: [4]f32 = @splat(0),
    size: [4]f32 = @splat(0),

    pub const Flags = packed struct(u32) {
        /// Its instances are tested.
        tested: bool = false,
        /// The shadow passes draw the hidden ones too.
        casts: bool = false,
        _: u30 = 0,
    };

    comptime {
        std.debug.assert(@sizeOf(Run) == 48);
    }

    /// The picks `draw` draws, `count` from the `first` on. They are tested when
    /// it is drawn into the picture and each stands in `bounds`, its mesh's own
    /// box; null: anywhere.
    pub fn of(draw: *const DrawCommand, bounds: ?culling.Box, first: u32, count: u32) Run {
        var run = Run{
            .first = first,
            .count = count,
            .corners = cornersOf(draw),
            .flags = .{ .casts = draw.cast_shadows },
        };
        const box = bounds orelse return run;
        if (draw.shadow_only) return run;
        run.flags.tested = true;
        for (run.middle[0..3], run.size[0..3], box.min, box.max) |*middle, *size, low, high| {
            middle.* = (low + high) * 0.5;
            size.* = (high - low) * 0.5;
        }
        return run;
    }
};

/// Three for each triangle of one instance.
pub fn cornersOf(draw: *const DrawCommand) u32 {
    return if (draw.index_buffer != null) draw.index_count else draw.vertex_count;
}

/// A pick somebody wants to hear of: where it is among the picks, and what the
/// asker calls it.
pub const Asked = struct { place: u32, name: u32 };

/// One frame's test.
pub const Input = struct {
    /// `DepthPyramid.record`'s group.
    pyramid: wgpu.WGPUBindGroup,
    runs: []const Run,
    asked: []const Asked = &.{},
};

/// What a frame hid.
pub const Hidden = struct {
    /// Instances tested, and of those the hidden ones and their triangles.
    tested: u64 = 0,
    instances: u64 = 0,
    triangles: u64 = 0,

    pub fn plus(self: Hidden, other: Hidden) Hidden {
        return .{
            .tested = self.tested + other.tested,
            .instances = self.instances + other.instances,
            .triangles = self.triangles + other.triangles,
        };
    }
};

/// An answer on its way back.
const Slot = struct {
    buffer: Growing = .{},
    state: std.atomic.Value(State) = .init(.idle),
    /// Which frame it is of: a later one has the higher number.
    frame: u64 = 0,
    blocks: u32 = 0,
    runs: std.ArrayList(Run) = .empty,
    asked: std.ArrayList(Asked) = .empty,

    const State = enum(u8) { idle, pending, ready, failed };

    fn bytes(self: *const Slot) usize {
        return (self.blocks + self.runs.items.len * argument_words) * @sizeOf(u32);
    }
};

pub const Hider = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    layout: wgpu.WGPUBindGroupLayout,
    /// In the order they run in.
    pipelines: [4]wgpu.WGPUComputePipeline,
    runs: Growing = .{},
    work: Growing = .{},
    arguments: Growing = .{},
    group: wgpu.WGPUBindGroup = null,
    slots: *[slot_count]Slot,
    frame: u64 = 0,
    /// Answers of this frame and those before it are nobody's any more.
    forgotten: u64 = 0,
    /// Copied out this frame and not asked to be mapped yet.
    sent: ?*Slot = null,

    const entry_points = [4][]const u8{ "hide", "sum_spans", "sum_all", "count_runs" };

    pub fn init(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Allocator.Error!Hider {
        const slots = try allocator.create([slot_count]Slot);
        slots.* = @splat(.{});
        const entries = [_]wgpu.WGPUBindGroupLayoutEntry{
            kept_gather.layout(0, wgpu.WGPUBufferBindingType_Uniform),
            kept_gather.layout(4, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
            kept_gather.layout(5, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
            kept_gather.layout(6, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
            kept_gather.layout(10, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
            kept_gather.layout(11, wgpu.WGPUBufferBindingType_Storage),
            kept_gather.layout(12, wgpu.WGPUBufferBindingType_Storage),
        };
        const own = pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label("kept_hide"), .entryCount = entries.len, .entries = &entries });
        const tested = depth_pyramid.testLayoutOf(device);
        defer pipeline_share.releaseBindGroupLayout(tested);
        const groups = [_]wgpu.WGPUBindGroupLayout{ own, tested };
        const layout = pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = label("kept_hide"), .bindGroupLayoutCount = groups.len, .bindGroupLayouts = &groups });
        defer pipeline_share.releasePipelineLayout(layout);
        var wgsl = wgpu.WGPUShaderSourceWGSL{
            .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
            .code = label(source),
        };
        const module = pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = label("kept_hide") });
        defer pipeline_share.releaseShaderModule(module);
        var pipelines: [4]wgpu.WGPUComputePipeline = undefined;
        for (&pipelines, entry_points) |*pipeline, name| pipeline.* = pipeline_share.computePipeline(device, &.{
            .nextInChain = null,
            .label = label(name),
            .layout = layout,
            .compute = .{ .nextInChain = null, .module = module, .entryPoint = label(name), .constantCount = 0, .constants = null },
        });
        return .{ .device = device, .queue = queue, .layout = own, .pipelines = pipelines, .slots = slots };
    }

    pub fn deinit(self: *Hider, allocator: Allocator) void {
        self.dropGroup();
        for (self.pipelines) |pipeline| pipeline_share.releaseComputePipeline(pipeline);
        pipeline_share.releaseBindGroupLayout(self.layout);
        inline for (.{ &self.runs, &self.work, &self.arguments }) |buffer| buffer.deinit();
        for (self.slots) |*slot| {
            if (slot.state.load(.acquire) == .ready) wgpu.wgpuBufferUnmap(slot.buffer.handle);
            if (slot.buffer.handle != null) wgpu.wgpuBufferDestroy(slot.buffer.handle);
        }
        // Every cancelled answer calls back before its slot is freed.
        if (hears) for (0..1024) |_| {
            if (!self.isWaiting()) break;
            _ = wgpu.wgpuDevicePoll(self.device, @intFromBool(true), null);
        };
        for (self.slots) |*slot| {
            slot.buffer.deinit();
            slot.runs.deinit(allocator);
            slot.asked.deinit(allocator);
        }
        allocator.destroy(self.slots);
        self.* = undefined;
    }

    fn isWaiting(self: *const Hider) bool {
        for (self.slots) |*slot| if (slot.state.load(.acquire) == .pending) return true;
        return false;
    }

    fn dropGroup(self: *Hider) void {
        if (self.group != null) wgpu.wgpuBindGroupRelease(self.group);
        self.group = null;
    }

    /// The buffer `runs` draws will take their arguments from, before `encode`
    /// has written them: `argumentsAt` says where. Good until the next call.
    pub fn target(self: *Hider, runs: usize) wgpu.WGPUBuffer {
        _ = self.arguments.ensure(self.device, "kept_arguments", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_Indirect | wgpu.WGPUBufferUsage_CopySrc, argument_words * @sizeOf(u32), runs);
        return self.arguments.handle;
    }

    pub fn argumentsAt(run: usize) u64 {
        return run * argument_words * @sizeOf(u32);
    }

    /// How many words of bits `count` picks have: one is left over, so that
    /// every place up to `count` itself is in one.
    pub fn blocksOf(count: usize) u32 {
        return @intCast(count / block_picks + 1);
    }

    /// For each block of picks the run its first is in, and one more for the
    /// end: `into` holds `blocksOf(count) + 1`.
    pub fn firstRuns(runs: []const Run, into: []u32) void {
        var run: usize = 0;
        for (into, 0..) |*slot, block| {
            while (run + 1 < runs.len and runs[run + 1].first <= block * block_picks) run += 1;
            slot.* = @intCast(run);
        }
    }

    /// The test, before the gather of the same `pass`. `shared` are the
    /// gather's own entries, for the bindings 0, 4, 5 and 6.
    pub fn encode(self: *Hider, pass: wgpu.WGPUComputePassEncoder, input: Input, count: usize, shared: *const [4]wgpu.WGPUBindGroupEntry) void {
        const blocks = blocksOf(count);
        const spans = std.math.divCeil(u32, blocks, span_blocks) catch unreachable;
        _ = self.runs.ensure(self.device, "kept_runs", wgpu.WGPUBufferUsage_Storage, @sizeOf(Run), input.runs.len);
        _ = self.work.ensure(self.device, "kept_seen", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopySrc, @sizeOf(u32), 2 * blocks + spans);
        self.runs.write(self.queue, std.mem.sliceAsBytes(input.runs));
        const entries = shared.* ++ [_]wgpu.WGPUBindGroupEntry{
            self.runsEntry(10, input.runs.len),
            self.workEntry(11),
            kept_gather.entry(12, self.arguments.handle, argumentsAt(input.runs.len)),
        };
        self.dropGroup();
        self.group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("kept_hide"), .layout = self.layout, .entryCount = entries.len, .entries = &entries });
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, self.group, 0, null);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 1, input.pyramid, 0, null);
        const groups = [4]u32{ blocks, std.math.divCeil(u32, spans, span_group) catch unreachable, 1, @intCast(std.math.divCeil(usize, input.runs.len, run_group) catch unreachable) };
        for (self.pipelines, groups) |pipeline, across| {
            wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, across, 1, 1);
        }
    }

    /// The runs and what was found out about their picks, for the gather.
    pub fn runsEntry(self: *const Hider, binding: u32, runs: usize) wgpu.WGPUBindGroupEntry {
        return kept_gather.entry(binding, self.runs.handle, runs * @sizeOf(Run));
    }

    pub fn workEntry(self: *const Hider, binding: u32) wgpu.WGPUBindGroupEntry {
        return kept_gather.entry(binding, self.work.handle, self.work.capacity * @sizeOf(u32));
    }

    /// Send for this frame's answer, when there is a place for it. After the
    /// pass, in the same `encoder`; `listen` once that is submitted.
    pub fn copyOut(self: *Hider, allocator: Allocator, encoder: wgpu.WGPUCommandEncoder, input: Input, count: usize) void {
        self.frame += 1;
        if (!hears) return;
        const slot = for (self.slots) |*slot| {
            if (slot.state.load(.acquire) == .idle) break slot;
        } else return;
        slot.runs.clearRetainingCapacity();
        slot.asked.clearRetainingCapacity();
        // Without the memory nobody hears of this frame.
        slot.runs.appendSlice(allocator, input.runs) catch return;
        slot.asked.appendSlice(allocator, input.asked) catch return;
        slot.blocks = blocksOf(count);
        slot.frame = self.frame;
        _ = slot.buffer.ensure(self.device, "kept_heard", wgpu.WGPUBufferUsage_MapRead, 1, slot.bytes());
        const bits = slot.blocks * @sizeOf(u32);
        wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, self.work.handle, 0, slot.buffer.handle, 0, bits);
        wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, self.arguments.handle, 0, slot.buffer.handle, bits, argumentsAt(input.runs.len));
        self.sent = slot;
    }

    /// What is on its way is of a picture that is gone: a frame hid nothing.
    pub fn forget(self: *Hider) void {
        self.forgotten = self.frame;
    }

    pub fn listen(self: *Hider) void {
        const slot = self.sent orelse return;
        self.sent = null;
        slot.state.store(.pending, .release);
        _ = wgpu.wgpuBufferMapAsync(slot.buffer.handle, wgpu.WGPUMapMode_Read, 0, slot.bytes(), .{
            .nextInChain = null,
            .mode = wgpu.WGPUCallbackMode_AllowSpontaneous,
            .callback = &mapped,
            .userdata1 = @ptrCast(slot),
            .userdata2 = null,
        });
    }

    fn mapped(status: wgpu.WGPUMapAsyncStatus, _: wgpu.WGPUStringView, userdata1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const slot: *Slot = @ptrCast(@alignCast(userdata1));
        slot.state.store(if (status == wgpu.WGPUMapAsyncStatus_Success) .ready else .failed, .release);
    }

    /// Let the answers that are there come in; with `wait`, every one that is
    /// on its way.
    pub fn poll(self: *Hider, wait: bool) void {
        if (hears) for (0..1024) |_| {
            _ = wgpu.wgpuDevicePoll(self.device, @intFromBool(wait), null);
            if (!wait or !self.isWaiting()) break;
        };
    }

    /// Of the latest frame whose answer came in (`poll`) since the last call,
    /// unless that was forgotten: what it hid, and `told` for each pick it was
    /// asked about.
    pub fn hear(self: *Hider, context: anytype, comptime told: fn (@TypeOf(context), name: u32, hidden: bool) void) ?Hidden {
        var latest: ?*Slot = null;
        for (self.slots) |*slot| switch (slot.state.load(.acquire)) {
            .idle, .pending => {},
            .failed => slot.state.store(.idle, .release),
            .ready => {
                const older = if (latest) |known| (if (known.frame > slot.frame) slot else known) else null;
                if (older != slot) latest = slot;
                if (older) |left| giveBack(left);
            },
        };
        const slot = latest orelse return null;
        defer giveBack(slot);
        if (slot.frame <= self.forgotten) return null;
        const bytes: [*]const u32 = @ptrCast(@alignCast(wgpu.wgpuBufferGetConstMappedRange(slot.buffer.handle, 0, slot.bytes()) orelse return null));
        for (slot.asked.items) |asked| {
            const seen = bytes[asked.place / block_picks] >> @intCast(asked.place % block_picks) & 1;
            told(context, asked.name, seen == 0);
        }
        var out = Hidden{};
        for (slot.runs.items, 0..) |run, index| {
            if (!run.flags.tested) continue;
            const seen = bytes[slot.blocks + index * argument_words + 1];
            out.tested += run.count;
            out.instances += run.count - @min(seen, run.count);
            out.triangles += @as(u64, run.count - @min(seen, run.count)) * (run.corners / 3);
        }
        return out;
    }

    fn giveBack(slot: *Slot) void {
        wgpu.wgpuBufferUnmap(slot.buffer.handle);
        slot.state.store(.idle, .release);
    }
};

test {
    _ = @import("kept_hide_tests.zig");
}
