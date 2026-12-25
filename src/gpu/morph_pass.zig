//! **Shapes worn on the graphics card** (docs/RENDERING.md → "Animation" →
//! "Morph targets"): the vertices of a part with much to move are moved by one
//! compute pass before the frame's own passes, into the vertex buffer they are
//! drawn from. The processor sends the weights and nothing else.
//!
//! What it writes is what `animation.morph.apply` would have, but for the last
//! digit, so whoever reads the vertices (shadows, outlines, motion vectors, a wear
//! that stays on its skin) does not know which of the two it was. The processor
//! takes over wherever the card cannot: a part with little to move or too much for
//! one buffer (`assets/morph_lists.zig`), and every part until the pipeline is
//! there.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");
const kept_gather = @import("kept_gather.zig");
const loading = @import("../assets/loader.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const morph_lists = @import("../assets/morph_lists.zig");
const gltf = @import("../assets/gltf.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const world_skinning = @import("world_skinning.zig");

const Allocator = std.mem.Allocator;
const MorphKey = world_skinning.MorphKey;
const label = kept_gather.label;
const layout = kept_gather.layout;
const entry = kept_gather.entry;

pub const source = @embedFile("../shaders/morph.wgsl");

/// `@workgroup_size` in the shader.
const group_size = 64;

/// Where the weights of one dispatch may begin: `minStorageBufferOffsetAlignment`
/// is 256 or less on every device (the reasoning `constants.JOINT_DRAW_STRIDE_BYTES`
/// uses).
const slot_alignment = 256;

/// `Worn` in the shader, without its weights.
const Head = extern struct {
    vertices: u32,
    stride: u32,
    turns: u32,
    reserved: u32 = 0,
};

/// Which of the two moves the vertices.
pub const Way = enum { by_size, processor, card };

/// One part's shapes on the card, for every entity that wears them. A
/// `MeshBuffer` holds them.
pub const Moves = struct {
    first: wgpu.WGPUBuffer,
    shapes: wgpu.WGPUBuffer,
    moves: wgpu.WGPUBuffer,
    turns: bool,

    pub fn upload(device: wgpu.WGPUDevice, lists: *const morph_lists.Lists) Moves {
        return .{
            .first = storage(device, "shape_firsts", std.mem.sliceAsBytes(lists.first)),
            .shapes = storage(device, "shape_numbers", std.mem.sliceAsBytes(lists.shapes)),
            .moves = storage(device, "shape_moves", std.mem.sliceAsBytes(lists.moves)),
            .turns = lists.turns,
        };
    }

    pub fn release(self: *const Moves) void {
        for ([_]wgpu.WGPUBuffer{ self.first, self.shapes, self.moves }) |buffer| wgpu.wgpuBufferRelease(buffer);
    }

    fn storage(device: wgpu.WGPUDevice, name: []const u8, bytes: []const u8) wgpu.WGPUBuffer {
        const buffer = wgpu.wgpuDeviceCreateBuffer(device, &.{
            .nextInChain = null,
            .label = label(name),
            .usage = wgpu.WGPUBufferUsage_Storage,
            .size = bytes.len,
            .mappedAtCreation = @intFromBool(true),
        });
        if (wgpu.wgpuBufferGetMappedRange(buffer, 0, bytes.len)) |range| @memcpy(@as([*]u8, @ptrCast(range))[0..bytes.len], bytes);
        wgpu.wgpuBufferUnmap(buffer);
        return buffer;
    }
};

/// What one morphed copy is bound with, kept while it stays the same. A copy
/// with motion vectors is written into two buffers by turns, so there are two.
pub const Groups = struct {
    /// A group, and the buffers it is known by. They are held as long as it is:
    /// wgpu-native gives the address of a buffer that went to one it makes later,
    /// and a group doesn't keep an address from that (docs/RENDERING.md → "A
    /// released texture view can come back at the same address").
    const Bound = struct {
        out: wgpu.WGPUBuffer,
        moves: wgpu.WGPUBuffer,
        weights: wgpu.WGPUBuffer,
        group: wgpu.WGPUBindGroup,

        fn hold(self: *const Bound) void {
            for ([_]wgpu.WGPUBuffer{ self.out, self.moves, self.weights }) |buffer| wgpu.wgpuBufferAddRef(buffer);
        }

        fn release(self: *const Bound) void {
            wgpu.wgpuBindGroupRelease(self.group);
            for ([_]wgpu.WGPUBuffer{ self.out, self.moves, self.weights }) |buffer| wgpu.wgpuBufferRelease(buffer);
        }
    };

    bound: [2]?Bound = .{ null, null },
    next: u1 = 0,

    pub fn release(self: *Groups) void {
        for (&self.bound) |*slot| if (slot.*) |*there| {
            there.release();
            slot.* = null;
        };
    }

    /// The group that writes `out`, made when none is there. A model's `rest` comes
    /// and goes with its `moves`.
    pub fn of(self: *Groups, pipeline: *const compute.ComputePipeline, rest: wgpu.WGPUBuffer, moves: *const Moves, weights: wgpu.WGPUBuffer, weights_size: u64, out: wgpu.WGPUBuffer) wgpu.WGPUBindGroup {
        for (self.bound) |slot| if (slot) |there| {
            if (there.out == out and there.moves == moves.moves and there.weights == weights) return there.group;
        };
        const whole = wgpu.WGPU_WHOLE_SIZE;
        const group = pipeline.createBindGroup(&.{
            entry(0, rest, whole),        entry(1, moves.first, whole),    entry(2, moves.shapes, whole),
            entry(3, moves.moves, whole), entry(4, weights, weights_size), entry(5, out, whole),
        });
        const slot = &self.bound[self.next];
        self.next +%= 1;
        if (slot.*) |*there| there.release();
        slot.* = .{ .out = out, .moves = moves.moves, .weights = weights, .group = group };
        slot.*.?.hold();
        return group;
    }
};

const Dispatch = struct {
    key: MorphKey,
    rest: wgpu.WGPUBuffer,
    moves: Moves,
    offset: u32,
    size: u32,
    vertices: u32,
};

pub const MorphPass = struct {
    pipeline: ?compute.ComputePipeline = null,
    order: ?*Order = null,
    /// The weights of a frame's dispatches, one slot after another.
    weights: kept_gather.Growing = .{},
    staged: std.ArrayList(u8) = .empty,
    dispatches: std.ArrayList(Dispatch) = .empty,
    /// Who moves a part that both could; a test and a bench say.
    way: Way = .by_size,
    /// Parts the last frame that moved any had the card move, for tests.
    dispatched: usize = 0,

    /// The pipeline, made by the renderer's workers beside the frames that would
    /// wait for it (`Builder.lend`).
    const Order = struct {
        job: loading.Job = .{ .run = run },
        device: wgpu.WGPUDevice,
        made: ?compute.ComputePipeline = null,

        fn run(job: *loading.Job, _: std.Io) void {
            const self: *Order = @fieldParentPtr("job", job);
            pipeline_share.ordered = true;
            defer pipeline_share.ordered = false;
            self.made = make(self.device);
        }
    };

    /// Goes after the renderer's builder: its workers have the order.
    pub fn deinit(self: *MorphPass, allocator: Allocator) void {
        if (self.order) |order| {
            if (order.made) |*made| made.deinit();
            allocator.destroy(order);
        }
        if (self.pipeline) |*pipeline| pipeline.deinit();
        self.weights.deinit();
        self.staged.deinit(allocator);
        self.dispatches.deinit(allocator);
        self.* = .{};
    }

    pub fn make(device: wgpu.WGPUDevice) compute.ComputePipeline {
        var entries: [6]wgpu.WGPUBindGroupLayoutEntry = undefined;
        for (&entries, 0..) |*slot, binding| slot.* = layout(@intCast(binding), if (binding == 5) wgpu.WGPUBufferBindingType_Storage else wgpu.WGPUBufferBindingType_ReadOnlyStorage);
        entries[4].buffer.hasDynamicOffset = @intFromBool(true);
        return .init(device, "morph", source, "cs_wear", &entries);
    }

    /// Whether the card can move vertices this frame. The first to ask has the
    /// pipeline made: at once, or in a live window by a worker of `builder`. The
    /// processor goes on until it is there, and no picture waits: it is the same.
    pub fn ready(self: *MorphPass, allocator: Allocator, device: wgpu.WGPUDevice, builder: *pipeline_builder.Builder) bool {
        if (self.pipeline != null) return true;
        if (self.order) |order| {
            // It is idle once it has run and a frame has begun since.
            if (order.job.state != .idle) return false;
            self.pipeline = order.made;
            allocator.destroy(order);
            self.order = null;
            return self.pipeline != null;
        }
        if (self.send(allocator, device, builder)) return false;
        self.pipeline = make(device);
        return true;
    }

    fn send(self: *MorphPass, allocator: Allocator, device: wgpu.WGPUDevice, builder: *pipeline_builder.Builder) bool {
        if (!builder.beside) return false;
        const order = allocator.create(Order) catch return false;
        order.* = .{ .device = device };
        if (!builder.lend(&order.job)) {
            allocator.destroy(order);
            return false;
        }
        self.order = order;
        return true;
    }

    /// Have the card write the copy `key` this frame: `rest` moved by `moves` as
    /// `weights` say, one for each of `morph`'s shapes.
    pub fn add(self: *MorphPass, allocator: Allocator, key: MorphKey, rest: wgpu.WGPUBuffer, moves: *const Moves, morph: *const gltf.Morph, weights: []const f32, vertices: u32) error{OutOfMemory}!void {
        var turns = false;
        for (morph.targets, weights) |*target, weight| {
            if (weight != 0 and target.normals != null) turns = true;
        }
        const head = Head{ .vertices = vertices, .stride = if (moves.turns) 6 else 3, .turns = @intFromBool(turns) };
        const size = @sizeOf(Head) + weights.len * @sizeOf(f32);
        const offset = self.staged.items.len;
        const room = try self.staged.addManyAsSlice(allocator, std.mem.alignForward(usize, size, slot_alignment));
        errdefer self.staged.shrinkRetainingCapacity(offset);
        @memcpy(room[0..@sizeOf(Head)], std.mem.asBytes(&head));
        @memcpy(room[@sizeOf(Head)..size], std.mem.sliceAsBytes(weights));
        @memset(room[size..], 0);
        try self.dispatches.append(allocator, .{ .key = key, .rest = rest, .moves = moves.*, .offset = @intCast(offset), .size = @intCast(size), .vertices = vertices });
    }

    /// Once everything the frame draws is known, and before a pass of it is
    /// submitted: move what was asked for. `copies` are the frame's morphed ones;
    /// one that a GPU error left unwritten says so, and is written on the next.
    pub fn finish(self: *MorphPass, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, copies: *std.AutoHashMapUnmanaged(MorphKey, world_skinning.MorphBuffer)) void {
        if (self.dispatches.items.len == 0) return;
        defer {
            self.dispatches.clearRetainingCapacity();
            self.staged.clearRetainingCapacity();
        }
        const pipeline = &self.pipeline.?;
        _ = self.weights.ensure(device, "worn_shapes", wgpu.WGPUBufferUsage_Storage, 1, self.staged.items.len);
        self.weights.write(queue, self.staged.items);
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device, &.{ .nextInChain = null, .label = label("morph") });
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("morph"), .timestampWrites = null });
        wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline.handle);
        self.dispatched = 0;
        for (self.dispatches.items) |*dispatch| {
            // Collected twice (textures came), one may have been let go since.
            const copy = copies.getPtr(dispatch.key) orelse continue;
            const group = copy.groups.of(pipeline, dispatch.rest, &dispatch.moves, self.weights.handle, dispatch.size, copy.buffer);
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 1, &dispatch.offset);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (dispatch.vertices + group_size - 1) / group_size, 1, 1);
            self.dispatched += 1;
        }
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
        if (!submit.submitEncoderChecked(queue, encoder, "morph")) self.unwritten(copies);
    }

    /// A frame begins. One that ended in an error on its way may have left what it
    /// asked for.
    pub fn begin(self: *MorphPass, copies: *std.AutoHashMapUnmanaged(MorphKey, world_skinning.MorphBuffer)) void {
        if (self.dispatches.items.len == 0) return;
        self.unwritten(copies);
        self.dispatches.clearRetainingCapacity();
        self.staged.clearRetainingCapacity();
    }

    fn unwritten(self: *const MorphPass, copies: *std.AutoHashMapUnmanaged(MorphKey, world_skinning.MorphBuffer)) void {
        for (self.dispatches.items) |*dispatch| if (copies.getPtr(dispatch.key)) |copy| {
            copy.written = false;
        };
    }
};

comptime {
    // The shader reads a vertex as eight numbers.
    std.debug.assert(@sizeOf(mesh_mod.Vertex) == 8 * @sizeOf(f32));
    std.debug.assert(@sizeOf(Head) == 16);
}

test {
    _ = @import("morph_pass_tests.zig");
    _ = @import("morph_bench_tests.zig");
}
