//! **The kept draws' instances on the GPU** (docs/RENDERING.md → "Kept
//! draws"): one buffer holds every kept row's instance and is written only
//! where a row changed; each frame uploads the picks, four bytes a drawn
//! instance, and a compute pass copies those instances, in drawing order, into
//! the buffer the passes draw from. The passes see what they always saw: a
//! vertex buffer with this frame's instances side by side.
//!
//! On a frame that hides (`gpu/kept_hide.zig`), what the camera sees of each
//! draw comes first and the draw is told how many that are.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const passes = @import("passes.zig");
const submit = @import("submit.zig");
const gpu_types = @import("gpu_types.zig");
const kept_hide = @import("kept_hide.zig");
const velocity_pass = @import("velocity_pass.zig");

const InstanceData = gpu_types.InstanceData;
const Air = @import("../environment/plant_wind.zig").Air;
const PreviousModel = velocity_pass.PreviousModel;

pub const source = @embedFile("../shaders/kept_gather.wgsl");
/// `@workgroup_size` in the shader.
const group_size = 64;
/// Groups one dispatch may have (WebGPU's own limit).
const max_groups = 65535;
/// The most a storage buffer binding holds on any device (WebGPU's default,
/// which the renderer asks no more than).
const max_binding = 128 << 20;
/// Changed rows that lie in so many next to each other are written from the CPU, those
/// between them too: in less time than it takes to record the scatter pass.
const most_near = 256;
/// Instances one gather can draw from, and draw. Past it the CPU lays them out.
pub const max_instances: usize = @min(max_binding / @sizeOf(InstanceData), max_groups * group_size);

/// One frame's work.
pub const Input = struct {
    /// What its pass is timed as.
    name: []const u8 = "kept_gather",
    /// Every row's instance; null for rows the caller writes (`writeRows`).
    rows: ?[]const InstanceData,
    /// The rows whose instance changed since the last `encode`.
    stale: []const u32 = &.{},
    /// `kept_draws.Arranged.ids`.
    picks: []const u32,
    /// The frame's own instances, for the picks with `kept_draws.fresh_bit`,
    /// and how many the buffer has room for.
    fresh: wgpu.WGPUBuffer,
    fresh_capacity: u32,
    /// On a frame with 1.0's motion vectors, which draw every instance: where each
    /// of `fresh` was drawn last.
    fresh_before: ?wgpu.WGPUBuffer = null,
    /// The same on a frame that draws what moved alone, for what the wind leans:
    /// not on the GPU yet, and nothing where no pick is one of `fresh`.
    fresh_models: ?[]const PreviousModel = null,
    /// Test every pick first, and gather the seen of each run before the others.
    hide: ?kept_hide.Input = null,
    /// The wind that leans the kept rows with a share of it, this frame's and
    /// the last one's (`kept_growth.Making.share`).
    air: [2]Air = @splat(.{}),
};

/// A buffer that grows by doubling and never shrinks.
pub const Growing = struct {
    handle: wgpu.WGPUBuffer = null,
    capacity: usize = 0,

    /// Room for `count` items of `stride` bytes; true when it is another buffer now.
    pub fn ensure(self: *Growing, device: wgpu.WGPUDevice, name: []const u8, usage: wgpu.WGPUBufferUsage, stride: usize, count: usize) bool {
        if (self.handle != null and count <= self.capacity) return false;
        const most = max_binding / stride;
        const capacity = @min(@max(std.math.ceilPowerOfTwoAssert(usize, @max(count, 256)), 256), @max(most, count));
        if (self.handle != null) wgpu.wgpuBufferRelease(self.handle);
        self.handle = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .nextInChain = null,
            .label = label(name),
            .usage = usage | wgpu.WGPUBufferUsage_CopyDst,
            .size = capacity * stride,
            .mappedAtCreation = @intFromBool(false),
        });
        self.capacity = capacity;
        return true;
    }

    pub fn write(self: *const Growing, queue: wgpu.WGPUQueue, bytes: []const u8) void {
        if (bytes.len > 0) wgpu.wgpuQueueWriteBuffer(queue, self.handle, 0, bytes.ptr, bytes.len);
    }

    pub fn deinit(self: *const Growing) void {
        if (self.handle != null) wgpu.wgpuBufferRelease(self.handle);
    }
};

pub const Gather = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    scatter: compute.ComputePipeline,
    /// By whether the picks were tested, and whether each takes where it was drawn
    /// last along; each made the first frame that needs it.
    gathers: [2][2]?compute.ComputePipeline = @splat(@splat(null)),
    hider: ?kept_hide.Hider = null,
    /// Every row's instance.
    rows: Growing = .{},
    /// The changed ones on their way there, and where each goes.
    changed: Growing = .{},
    places: Growing = .{},
    picks: Growing = .{},
    /// File placements often choose exactly the same rows for many frames.
    /// This buffer receives only queue writes, including the optional run tail.
    last_picks: ?u64 = null,
    pick_uploads: u64 = 0,
    /// What the passes draw from.
    gathered: Growing = .{},
    gathered_before: Growing = .{},
    /// `Input.fresh_models`.
    models: Growing = .{},
    scatter_sizes: wgpu.WGPUBuffer,
    gather_sizes: wgpu.WGPUBuffer,
    /// `rows` holds every row but the stale ones; false until it first did and
    /// after a frame the CPU laid out.
    current: bool = false,
    /// In so many rows the changed ones are near each other; none in a test of the scatter pass.
    most_near: u32 = most_near,
    /// The instances of the changed rows, side by side.
    scratch: std.ArrayList(InstanceData) = .empty,
    first_runs: std.ArrayList(u32) = .empty,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Gather {
        return .{
            .device = device,
            .queue = queue,
            .scatter = .init(device, "kept_scatter", source, "scatter", &.{
                layout(0, wgpu.WGPUBufferBindingType_Uniform),
                layout(1, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
                layout(2, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
                layout(3, wgpu.WGPUBufferBindingType_Storage),
            }),
            .scatter_sizes = createSizes(device),
            .gather_sizes = createSizes(device),
        };
    }

    pub fn deinit(self: *Gather, allocator: std.mem.Allocator) void {
        self.scatter.deinit();
        for (&self.gathers) |*pair| for (pair) |*slot| if (slot.*) |*pipeline| pipeline.deinit();
        if (self.hider) |*hider| hider.deinit(allocator);
        inline for (.{ &self.rows, &self.changed, &self.places, &self.picks, &self.gathered, &self.gathered_before, &self.models }) |buffer| buffer.deinit();
        wgpu.wgpuBufferRelease(self.scatter_sizes);
        wgpu.wgpuBufferRelease(self.gather_sizes);
        self.scratch.deinit(allocator);
        self.first_runs.deinit(allocator);
        self.* = undefined;
    }

    pub const Target = struct {
        instances: wgpu.WGPUBuffer,
        /// Where each was drawn last, when they take that along.
        before: ?wgpu.WGPUBuffer,
    };

    /// Room for `count` rows that `writeRows` writes; the first `written` of
    /// those there were stay as they are. False when a GPU error dropped the
    /// copy of them: they have to be written again.
    pub fn growRows(self: *Gather, written: usize, count: usize) bool {
        if (self.rows.handle != null and count <= self.rows.capacity) return true;
        const before = self.rows;
        defer before.deinit();
        self.rows = .{};
        _ = self.ensureRows(count);
        if (before.handle == null or written == 0) return true;
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = label("kept_rows") });
        wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, before.handle, 0, self.rows.handle, 0, written * @sizeOf(InstanceData));
        return submit.submitEncoderChecked(self.queue, encoder, "kept_rows");
    }

    fn ensureRows(self: *Gather, count: usize) bool {
        return self.rows.ensure(self.device, "kept_rows", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopySrc, @sizeOf(InstanceData), count);
    }

    /// `instances` from row `first` on, before this frame's `encode`.
    pub fn writeRows(self: *const Gather, first: usize, instances: []const InstanceData) void {
        const bytes = std.mem.sliceAsBytes(instances);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.rows.handle, first * @sizeOf(InstanceData), bytes.ptr, bytes.len);
    }

    /// The buffers `count` instances will be drawn from: what a draw names
    /// before `encode` has filled them. Good until the next call.
    pub fn target(self: *Gather, count: usize, moving: bool) Target {
        const usage = wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_Storage;
        _ = self.gathered.ensure(self.device, "kept_gathered", usage, @sizeOf(InstanceData), count);
        if (moving) _ = self.gathered_before.ensure(self.device, "kept_gathered_before", usage, @sizeOf(PreviousModel), count);
        return .{ .instances = self.gathered.handle, .before = if (moving) self.gathered_before.handle else null };
    }

    /// What tests the picks; made the first time it is asked for.
    pub fn hiding(self: *Gather, allocator: std.mem.Allocator) !*kept_hide.Hider {
        if (self.hider == null) self.hider = try .init(allocator, self.device, self.queue);
        return &self.hider.?;
    }

    /// Bring the rows up to date and gather the picks into `target`, in
    /// `encoder`; `sent` once that is submitted.
    pub fn encode(self: *Gather, allocator: std.mem.Allocator, encoder: wgpu.WGPUCommandEncoder, input: Input) !void {
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label(input.name), .timestampWrites = null });
        const rows = input.rows orelse &.{};
        const whole = input.rows == null or self.writeWhole(allocator, rows, input.stale);
        const scattered = if (whole) null else self.scatterChanged(rows, input.stale, pass);
        const taken = self.take(allocator, input, pass);
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
        if (input.hide) |hide| self.hider.?.copyOut(allocator, encoder, hide, input.picks.len);
        if (scattered) |group| wgpu.wgpuBindGroupRelease(group);
        wgpu.wgpuBindGroupRelease(try taken);
    }

    /// What `encode` recorded was submitted (`arrived`). When a GPU error
    /// dropped it instead the changed rows never came, and nothing answers.
    pub fn sent(self: *Gather, arrived: bool) void {
        if (!arrived) self.current = false;
        if (self.hider) |*hider| if (arrived) hider.listen() else {
            hider.sent = null;
        };
    }

    /// Bring `rows` up to `instances` in `encoder`, `stale` being those that
    /// changed since: for who reads the rows themselves (`gpu/shadow_cull.zig`).
    /// No pass when it would have nothing to do: Metal gives an empty one no
    /// time, and a frame with such a pass in it has none either.
    pub fn bringRows(self: *Gather, allocator: std.mem.Allocator, encoder: wgpu.WGPUCommandEncoder, instances: []const InstanceData, stale: []const u32) void {
        if (self.writeWhole(allocator, instances, stale)) return;
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("kept_rows"), .timestampWrites = null });
        const group = self.scatterChanged(instances, stale, pass);
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
        wgpu.wgpuBindGroupRelease(group);
    }

    /// Room for `rows`, and all of them written at once when there are none to
    /// go on from, when most of them changed, or when there is no memory to say
    /// which did; a stretch of them when the changed ones lie near each other.
    /// False when those are left for `scatterChanged`.
    fn writeWhole(self: *Gather, allocator: std.mem.Allocator, rows: []const InstanceData, stale: []const u32) bool {
        const grown = self.ensureRows(rows.len);
        self.scratch.clearRetainingCapacity();
        if (!grown and self.current and stale.len * 2 <= rows.len) {
            if (stale.len == 0) return true;
            if (stale.len <= self.most_near) {
                const first, const last = std.mem.minMax(u32, stale);
                if (last - first < self.most_near) {
                    self.writeRows(first, rows[first .. last + 1]);
                    return true;
                }
            }
            if (self.scratch.ensureTotalCapacity(allocator, stale.len)) return false else |_| {}
        }
        self.rows.write(self.queue, std.mem.sliceAsBytes(rows));
        self.current = true;
        return true;
    }

    /// The changed rows through the scatter pass, whose bind group this returns.
    fn scatterChanged(self: *Gather, rows: []const InstanceData, stale: []const u32, pass: wgpu.WGPUComputePassEncoder) wgpu.WGPUBindGroup {
        for (stale) |row| self.scratch.appendAssumeCapacity(rows[row]);
        _ = self.changed.ensure(self.device, "kept_changed", wgpu.WGPUBufferUsage_Storage, @sizeOf(InstanceData), stale.len);
        _ = self.places.ensure(self.device, "kept_places", wgpu.WGPUBufferUsage_Storage, @sizeOf(u32), stale.len);
        self.changed.write(self.queue, std.mem.sliceAsBytes(self.scratch.items));
        self.places.write(self.queue, std.mem.sliceAsBytes(stale));
        writeSizes(self.queue, self.scatter_sizes, .{ .count = @intCast(stale.len) });
        const group = self.scatter.createBindGroup(&.{
            entry(0, self.scatter_sizes, @sizeOf(Sizes)),
            entry(1, self.changed.handle, stale.len * @sizeOf(InstanceData)),
            entry(2, self.places.handle, stale.len * @sizeOf(u32)),
            entry(3, self.rows.handle, rows.len * @sizeOf(InstanceData)),
        });
        dispatch(pass, &self.scatter, group, stale.len);
        return group;
    }

    fn take(self: *Gather, allocator: std.mem.Allocator, input: Input, pass: wgpu.WGPUComputePassEncoder) !wgpu.WGPUBindGroup {
        const count = input.picks.len;
        const moving = input.fresh_before != null or input.fresh_models != null;
        if (input.rows == null) _ = self.ensureRows(1);
        const held = if (input.rows) |rows| @max(rows.len, 1) else self.rows.capacity;
        // Behind the picks: where each block of them is among the runs.
        const first_runs = try self.firstRuns(allocator, input);
        const replaced = self.picks.ensure(self.device, "kept_picks", wgpu.WGPUBufferUsage_Storage, @sizeOf(u32), count + first_runs.len);
        const stamp = if (input.rows == null) std.hash.Wyhash.hash(
            std.hash.Wyhash.hash(0x5343, std.mem.sliceAsBytes(input.picks)),
            std.mem.sliceAsBytes(first_runs),
        ) else null;
        if (replaced or stamp == null or self.last_picks != stamp) {
            self.picks.write(self.queue, std.mem.sliceAsBytes(input.picks));
            if (first_runs.len > 0) wgpu.wgpuQueueWriteBuffer(self.queue, self.picks.handle, count * @sizeOf(u32), first_runs.ptr, first_runs.len * @sizeOf(u32));
            self.pick_uploads += 1;
            self.last_picks = stamp;
        }
        writeSizes(self.queue, self.gather_sizes, .{
            .count = @intCast(count),
            .runs = if (input.hide) |hide| @intCast(hide.runs.len) else 0,
            .blocks = kept_hide.Hider.blocksOf(count),
            .first_runs = @intCast(count),
            .air = input.air,
        });
        const shared = [4]wgpu.WGPUBindGroupEntry{
            entry(0, self.gather_sizes, @sizeOf(Sizes)),
            entry(4, self.rows.handle, held * @sizeOf(InstanceData)),
            entry(5, input.fresh, @min(@as(u64, input.fresh_capacity) * @sizeOf(InstanceData), max_binding / @sizeOf(InstanceData) * @sizeOf(InstanceData))),
            entry(6, self.picks.handle, (count + first_runs.len) * @sizeOf(u32)),
        };
        var entries: [9]wgpu.WGPUBindGroupEntry = undefined;
        var bound = std.ArrayList(wgpu.WGPUBindGroupEntry).initBuffer(&entries);
        bound.appendSliceAssumeCapacity(&shared);
        bound.appendAssumeCapacity(entry(7, self.gathered.handle, count * @sizeOf(InstanceData)));
        if (moving) {
            bound.appendAssumeCapacity(entry(8, input.fresh_before orelse self.modelsOf(input.fresh_models.?), wgpu.WGPU_WHOLE_SIZE));
            bound.appendAssumeCapacity(entry(9, self.gathered_before.handle, count * @sizeOf(PreviousModel)));
        }
        if (input.hide) |hide| {
            self.hider.?.encode(pass, hide, count, &shared);
            bound.appendAssumeCapacity(self.hider.?.runsEntry(10, hide.runs.len));
            bound.appendAssumeCapacity(self.hider.?.workEntry(11));
        }
        const pipeline = self.gatherFor(input.hide != null, moving);
        const group = pipeline.createBindGroup(bound.items);
        dispatch(pass, pipeline, group, count);
        return group;
    }

    fn modelsOf(self: *Gather, models: []const PreviousModel) wgpu.WGPUBuffer {
        _ = self.models.ensure(self.device, "kept_models_before", wgpu.WGPUBufferUsage_Storage, @sizeOf(PreviousModel), models.len);
        self.models.write(self.queue, std.mem.sliceAsBytes(models));
        return self.models.handle;
    }

    fn firstRuns(self: *Gather, allocator: std.mem.Allocator, input: Input) ![]const u32 {
        const hide = input.hide orelse return &.{};
        self.first_runs.clearRetainingCapacity();
        const into = try self.first_runs.addManyAsSlice(allocator, kept_hide.Hider.blocksOf(input.picks.len) + 1);
        kept_hide.Hider.firstRuns(hide.runs, into);
        return into;
    }

    pub fn gatherFor(self: *Gather, tested: bool, moving: bool) *const compute.ComputePipeline {
        const slot = &self.gathers[@intFromBool(tested)][@intFromBool(moving)];
        if (slot.* == null) {
            var entries: [9]wgpu.WGPUBindGroupLayoutEntry = undefined;
            var bound = std.ArrayList(wgpu.WGPUBindGroupLayoutEntry).initBuffer(&entries);
            bound.appendAssumeCapacity(layout(0, wgpu.WGPUBufferBindingType_Uniform));
            for ([_]u32{ 4, 5, 6 }) |binding| bound.appendAssumeCapacity(layout(binding, wgpu.WGPUBufferBindingType_ReadOnlyStorage));
            bound.appendAssumeCapacity(layout(7, wgpu.WGPUBufferBindingType_Storage));
            if (moving) {
                bound.appendAssumeCapacity(layout(8, wgpu.WGPUBufferBindingType_ReadOnlyStorage));
                bound.appendAssumeCapacity(layout(9, wgpu.WGPUBufferBindingType_Storage));
            }
            if (tested) {
                bound.appendAssumeCapacity(layout(10, wgpu.WGPUBufferBindingType_ReadOnlyStorage));
                bound.appendAssumeCapacity(layout(11, wgpu.WGPUBufferBindingType_Storage));
            }
            const name = if (tested) (if (moving) "gather_seen_moving" else "gather_seen") else (if (moving) "gather_moving" else "gather");
            slot.* = .init(self.device, name, if (tested) kept_hide.source else source, name, bound.items);
        }
        return &slot.*.?;
    }
};

fn dispatch(pass: wgpu.WGPUComputePassEncoder, pipeline: *const compute.ComputePipeline, group: wgpu.WGPUBindGroup, count: usize) void {
    wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline.handle);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, @intCast((count + group_size - 1) / group_size), 1, 1);
}

fn createSizes(device: wgpu.WGPUDevice) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{
        .nextInChain = null,
        .label = label("kept_sizes"),
        .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst,
        .size = @sizeOf(Sizes),
        .mappedAtCreation = @intFromBool(false),
    });
}

/// `Sizes` in the shader.
const Sizes = extern struct {
    count: u32,
    runs: u32 = 0,
    blocks: u32 = 0,
    first_runs: u32 = 0,
    air: [2]Air = @splat(.{}),
};

fn writeSizes(queue: wgpu.WGPUQueue, buffer: wgpu.WGPUBuffer, sizes: Sizes) void {
    wgpu.wgpuQueueWriteBuffer(queue, buffer, 0, &sizes, @sizeOf(Sizes));
}

pub fn layout(binding: u32, kind: wgpu.WGPUBufferBindingType) wgpu.WGPUBindGroupLayoutEntry {
    var out = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
    out.binding = binding;
    out.visibility = wgpu.WGPUShaderStage_Compute;
    out.buffer = .{ .nextInChain = null, .type = kind, .hasDynamicOffset = @intFromBool(false), .minBindingSize = 0 };
    return out;
}

pub fn entry(binding: u32, buffer: wgpu.WGPUBuffer, size: u64) wgpu.WGPUBindGroupEntry {
    return .{ .nextInChain = null, .binding = binding, .buffer = buffer, .offset = 0, .size = size, .sampler = null, .textureView = null };
}

pub fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}
