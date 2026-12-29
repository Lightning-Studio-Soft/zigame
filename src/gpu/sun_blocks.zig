//! **The sun's map in blocks** (docs/RENDERING.md → "Soft shadows"): the nearest
//! and the farthest depth around every 8x8 texels of it. A soft shadow's edge
//! takes 48 reads of the map, spread over 129 texels, and nearly every pixel's
//! are answered alike: all of them farther than the pixel, or all of them
//! nearer. `sun_known` in `sun_soft.wgsl` asks this first, and gives the
//! very answer the 48 would.
//!
//! **Five levels**, by how many texels past its block each knows (`reaches`).
//! The first is made from the map, each wider one from the one before, so a
//! level costs a few reads a block however far it reaches.
//!
//! **Behind the clusters.** They lie in the buffer of the clusters' offsets,
//! after them, as two floats where a cluster has two numbers: some surfaces have
//! every texture a shader may name already.
//!
//! **Bounds**, in a project whose shadows meet what throws them
//! (`shaders/sun_meets.wgsl`): three numbers a block, a plane before which
//! nothing lies in the place of the nearest depth. Such a pixel asks right beside
//! the surface it is on, and ground the light falls on aslant would be before
//! itself in every block.
//!
//! **Made with the map.** What a frame draws of the map (`gpu/shadow_keep.zig`)
//! is made here again, and as far around it as a level reaches; most often
//! nothing. Without a sun that has a size there is no room for them and no pass.
//!
//! **Only where they pay** (`SunBlocks.plan`). A sun that turns has whole layers
//! drawn again and again, and all their blocks cost more than they save a small
//! picture: then none are made, and the map is read as it was without them.
const std = @import("std");
const wgpu = @import("wgpu");
const air = @import("air.zig");
const compute = @import("compute.zig");
const constants = @import("constants.zig");
const passes = @import("passes.zig");
const shadow_keep = @import("shadow_keep.zig");

const Rect = shadow_keep.Rect;
const Region = shadow_keep.Region;
const most_layers = constants.MAX_SUN_CASCADES;
const label = @import("kept_gather.zig").label;

const source = @embedFile("../shaders/sun_blocks.wgsl");

/// Texels along a block's side (`BLOCK` in the shader, `SUN_BLOCK` in `pbr.wgsl`).
pub const block = 8;
/// How many texels beyond its own a block of each level knows
/// (`sun_around` in `sun_soft.wgsl` picks by them).
pub const reaches = [_]i32{ 2, 10, 18, 34, 66 };
const level_count: u32 = reaches.len;
/// How far beside a block each level reads the one before it.
pub const aparts = [reaches.len]u32{ 0, 1, 1, 2, 4 };
/// The smallest map worth it, and one whose widest reach doesn't meet itself.
const smallest_side = 256;

/// `Part` in the shader, field for field.
const Step = extern struct {
    first: [2]u32,
    size: [2]u32,
    side: u32,
    read_at: u32,
    write_at: u32,
    apart: u32,
    layer: u32,
    knows: u32,
    padding: [2]u32 = @splat(0),
};
const step_stride: u32 = 256;
const most_steps = most_layers * reaches.len * Region.most;
/// How many blocks a frame may make for each pixel of its picture: having them
/// saves a pixel what 3.3 to 3.5 of them take, on an M5, in a furnished room and
/// in a field of cubes.
pub const blocks_a_pixel = 3;
/// How many frames after a layer was last drawn whole its sun may still be turning.
const turning = 30;
/// Under a sun that turns, a picture without blocks saves up for them by this
/// part of what they would be worth: what is made and soon thrown away again
/// costs no more than that.
const patience = 8;

/// Blocks `[x0, x1)` by `[y0, y1)` of a map `side` blocks wide that a change of
/// `rect`'s texels reaches at `level`. The whole map where it would go round.
pub fn touched(rect: Rect, level: usize, side: i32) Rect {
    const reach = reaches[level];
    var out = Rect{
        .x0 = @divFloor(rect.x0 - reach, block),
        .y0 = @divFloor(rect.y0 - reach, block),
        .x1 = @divFloor(rect.x1 + reach - 1, block) + 1,
        .y1 = @divFloor(rect.y1 + reach - 1, block) + 1,
    };
    if (out.x1 - out.x0 >= side) {
        out.x0 = 0;
        out.x1 = side;
    }
    if (out.y1 - out.y0 >= side) {
        out.y0 = 0;
        out.y1 = side;
    }
    return out;
}

pub const SunBlocks = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// Texels along the side of the map there is room for; 0: no room is held.
    side: u32 = 0,
    layers: u32 = 0,
    /// They are bounds (above).
    bounds: bool = false,
    /// Off: every pixel of a soft shadow reads the map itself, as the tests that hold the two together ask.
    on: bool = true,
    /// `blocks_a_pixel`, for the tests that want them however small their picture is.
    worth: u64 = blocks_a_pixel,
    /// This frame's lit shader asks them.
    asked: bool = false,
    /// The layers whose blocks are not the map's any more.
    stale: [most_layers]bool = @splat(true),
    /// Of which texels this frame makes them, and the layers it asks (`plan`).
    work: [most_layers]Region = @splat(.none),
    used: [most_layers]bool = @splat(false),
    /// What each layer has saved up for its blocks, in blocks (`plan`).
    saved: [most_layers]u64 = @splat(0),
    /// Frames since a layer was drawn whole.
    rested: u32 = 0,
    /// Passes and blocks made since the start, for the tests.
    made_passes: u64 = 0,
    made_blocks: u64 = 0,
    /// For nearest and farthest depths, and for bounds.
    made: [2]?Made = @splat(null),

    const Made = struct {
        first: compute.ComputePipeline,
        second: compute.ComputePipeline,
        wider: compute.ComputePipeline,
        around: wgpu.WGPUSampler,
        steps: wgpu.WGPUBuffer,
    };

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) SunBlocks {
        return .{ .device = device, .queue = queue };
    }

    pub fn deinit(self: *SunBlocks) void {
        for (&self.made) |*slot| if (slot.*) |*made| {
            made.first.deinit();
            made.second.deinit();
            made.wider.deinit();
            wgpu.wgpuSamplerRelease(made.around);
            wgpu.wgpuBufferRelease(made.steps);
        };
        self.* = undefined;
    }

    /// Whether a map `side` texels wide can be cut into them.
    pub fn suits(side: u32) bool {
        return side >= smallest_side and side % block == 0;
    }

    /// Hold room for a map of this size, or with a `side` of 0 none. Whether
    /// that is another size than before: the buffer has to be made anew.
    pub fn resize(self: *SunBlocks, side: u32, layers: u32, bounds: bool) bool {
        const wanted = if (side == 0) 0 else layers;
        if (side == self.side and wanted == self.layers and (side == 0 or bounds == self.bounds)) return false;
        self.side = side;
        self.layers = wanted;
        self.bounds = bounds;
        self.stale = @splat(true);
        self.saved = @splat(0);
        return true;
    }

    /// Blocks in one level of one layer.
    fn levelBlocks(self: *const SunBlocks) u32 {
        const across = self.side / block;
        return across * across;
    }

    /// Numbers of 4 bytes a block.
    fn numbers(self: *const SunBlocks) u32 {
        return if (self.bounds) 3 else 2;
    }

    /// What they take of the card, in bytes.
    pub fn bytes(self: *const SunBlocks) u64 {
        return @as(u64, self.levelBlocks()) * reaches.len * self.layers * self.numbers() * @sizeOf(f32);
    }

    /// What the lit shader looks a layer up with: the number of the pair in the
    /// clusters' buffer its first block begins at, or 0 while nobody may ask.
    pub fn firstOf(self: *const SunBlocks, layer: usize) f32 {
        if (!self.asked or layer >= self.layers or !self.used[layer]) return 0;
        return @floatFromInt(constants.TOTAL_CLUSTERS + @as(u32, @intCast(layer)) * level_count * self.levelBlocks() * self.numbers() / 2);
    }

    /// Say which layers this frame's pixels ask, and what is made for it, once it
    /// is known what of the map is drawn: `drawn` of each layer, or null, all of
    /// it. Each layer saves up what blocks are worth to its share of the `pixels`:
    /// nobody knows how many lie in which, so each has as many as the others. Its
    /// blocks are paid from that. One that can't pay for what is drawn of it does
    /// without, and what is drawn of it all the time keeps it from saving.
    ///
    /// While the sun turns, whole layers are drawn, the near ones most often. Then
    /// all pay together, for the blocks of all or for none: those of the far ones
    /// alone save nothing where no pixel lies in them, and only where every layer
    /// has its blocks is it sure what they save. None are made that the next turn
    /// throws away. A layer that isn't drawn keeps those it has.
    pub fn plan(self: *SunBlocks, drawn: ?*const [most_layers]Region, pixels: u64) void {
        self.work = @splat(.none);
        self.used = @splat(false);
        const whole: Region = .of(.square(self.side));
        const whole_layer = self.blocksOf(&whole);
        var changes: [most_layers]u64 = @splat(0);
        self.rested +|= 1;
        for (changes[0..self.layers], 0..) |*change, layer| {
            // Parts that lie across each other can come to more than all of it.
            change.* = @min(self.blocksOf(if (drawn) |of| &of[layer] else &whole), whole_layer);
            if (change.* == whole_layer) self.rested = 0;
        }
        const together = self.rested < turning;
        const group = if (together) self.layers else 1;
        const worth = pixels *| self.worth / @max(self.layers, 1) *| group;
        var first: usize = 0;
        while (self.asked and first < self.layers) : (first += group) {
            var saved: u64 = 0;
            var change: u64 = 0;
            var cost: u64 = 0;
            for (first..first + group) |layer| {
                saved += self.saved[layer];
                change += changes[layer];
                cost += if (self.stale[layer]) whole_layer else changes[layer];
            }
            // A long rest pays for the first turn after it, and not for every one.
            const purse = @min(saved +| worth, whole_layer * group * @as(u64, if (together) 2 else 1));
            // Blocks that are made while the sun turns have to last: the next frame can pay for whatever it draws.
            const lasts = !together or cost == change or purse -| cost +| worth >= whole_layer * group;
            const pays = cost <= purse and lasts;
            const left = if (pays)
                purse - cost
            else if (together and change < worth)
                saved + (worth - change) / patience
            else
                purse -| change;
            for (first..first + group) |layer| {
                self.saved[layer] = left / group;
                const all = self.stale[layer] or changes[layer] == whole_layer;
                if (!pays and (all or changes[layer] > 0)) continue;
                self.used[layer] = true;
                self.work[layer] = if (all) whole else drawn.?[layer];
            }
        }
        // Until they are made: a frame may end before it is drawn.
        for (changes[0..self.layers], self.stale[0..self.layers]) |change, *stale| {
            if (change > 0) stale.* = true;
        }
    }

    /// How many blocks, over all levels, a change of `region`'s texels makes anew.
    fn blocksOf(self: *const SunBlocks, region: *const Region) u64 {
        var sum: u64 = 0;
        for (region.slice()) |rect| for (0..reaches.len) |level| {
            sum += touched(rect, level, @intCast(self.side / block)).area();
        };
        return sum;
    }

    /// Bring them up to the map, which was drawn just now, as `plan` has it. They
    /// lie in `buffer`, after the clusters.
    pub fn record(self: *SunBlocks, encoder: wgpu.WGPUCommandEncoder, map: wgpu.WGPUTextureView, buffer: wgpu.WGPUBuffer) void {
        const across: i32 = @intCast(self.side / block);
        const work = &self.work;
        var any = false;
        for (work[0..self.layers], self.used[0..self.layers], self.stale[0..self.layers]) |*region, used, *stale| {
            if (used) stale.* = false;
            if (!region.isEmpty()) any = true;
        }
        if (!any) return;

        const made = self.ensureMade();
        var entries = [_]wgpu.WGPUBindGroupEntry{
            compute.bufferBindGroupEntry(0, made.steps, @sizeOf(Step)),
            compute.bufferBindGroupEntry(1, buffer, self.bytes()),
            air.viewBinding(2, map),
            air.samplerBinding(3, made.around),
        };
        entries[1].offset = constants.TOTAL_CLUSTERS * @sizeOf([2]f32);
        const group = made.first.createBindGroup(&entries);
        defer wgpu.wgpuBindGroupRelease(group);

        var written: [most_steps * step_stride]u8 = @splat(0);
        var count: u32 = 0;
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("sun_blocks"), .timestampWrites = null });
        // A level of every part before the next one reads it.
        for (reaches, aparts, 0..) |_, apart, level| {
            const pipeline = switch (level) {
                0 => &made.first,
                1 => &made.second,
                else => &made.wider,
            };
            wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline.handle);
            for (work[0..self.layers], 0..) |*region, layer| for (region.slice()) |rect| {
                const part = touched(rect, level, across);
                const wide: u32 = @intCast(part.x1 - part.x0);
                const high: u32 = @intCast(part.y1 - part.y0);
                const first: u32 = @as(u32, @intCast(layer)) * level_count * self.levelBlocks();
                const before: u32 = @intCast(level -| 1);
                const step = Step{
                    .first = .{ @intCast(@mod(part.x0, across)), @intCast(@mod(part.y0, across)) },
                    .size = .{ wide, high },
                    .side = @intCast(across),
                    .read_at = first + before * self.levelBlocks(),
                    .write_at = first + @as(u32, @intCast(level)) * self.levelBlocks(),
                    .apart = apart,
                    .layer = @intCast(layer),
                    .knows = @intCast(block / 2 + reaches[before]),
                };
                @memcpy(written[count * step_stride ..][0..@sizeOf(Step)], std.mem.asBytes(&step));
                var offset = count * step_stride;
                wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 1, &offset);
                wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (wide + 7) / 8, (high + 7) / 8, 1);
                count += 1;
                self.made_blocks += @as(u64, wide) * high;
            };
        }
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
        wgpu.wgpuQueueWriteBuffer(self.queue, made.steps, 0, &written, count * step_stride);
        self.made_passes += 1;
        self.work = @splat(.none);
    }

    /// Its pipelines, once one of the two kinds is asked for.
    fn ensureMade(self: *SunBlocks) *const Made {
        return self.warmUp(self.bounds);
    }

    /// The pipelines of one kind, for a host that warms up under a soft sun; else the first frame makes them.
    pub fn warmUp(self: *SunBlocks, bounds: bool) *const Made {
        const slot = &self.made[@intFromBool(bounds)];
        if (slot.*) |*made| return made;
        var layout = [_]wgpu.WGPUBindGroupLayoutEntry{
            compute.uniformBufferEntry(0),
            compute.storageBufferEntry(1, false),
            air.textureEntry(2, wgpu.WGPUTextureSampleType_Depth, wgpu.WGPUTextureViewDimension_2DArray),
            air.samplerEntry(3, wgpu.WGPUSamplerBindingType_NonFiltering),
        };
        layout[0].buffer.hasDynamicOffset = @intFromBool(true);
        layout[0].buffer.minBindingSize = @sizeOf(Step);
        slot.* = .{
            .first = .init(self.device, "sun_blocks_first", source, if (bounds) "cs_first_bound" else "cs_first", &layout),
            .second = .init(self.device, "sun_blocks_second", source, if (bounds) "cs_second_bound" else "cs_second", &layout),
            .wider = .init(self.device, "sun_blocks_wider", source, if (bounds) "cs_wider_bound" else "cs_wider", &layout),
            .around = wgpu.wgpuDeviceCreateSampler(self.device, &.{
                .nextInChain = null,
                .label = label("sun_blocks"),
                .addressModeU = wgpu.WGPUAddressMode_Repeat,
                .addressModeV = wgpu.WGPUAddressMode_Repeat,
                .addressModeW = wgpu.WGPUAddressMode_ClampToEdge,
                .magFilter = wgpu.WGPUFilterMode_Nearest,
                .minFilter = wgpu.WGPUFilterMode_Nearest,
                .mipmapFilter = wgpu.WGPUMipmapFilterMode_Nearest,
                .lodMinClamp = 0,
                .lodMaxClamp = 0,
                .compare = wgpu.WGPUCompareFunction_Undefined,
                .maxAnisotropy = 1,
            }),
            .steps = wgpu.wgpuDeviceCreateBuffer(self.device, &.{
                .nextInChain = null,
                .label = label("sun_blocks_steps"),
                .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst,
                .size = most_steps * step_stride,
                .mappedAtCreation = @intFromBool(false),
            }),
        };
        return &slot.*.?;
    }
};

test {
    _ = @import("sun_blocks_tests.zig");
    _ = @import("sun_blocks_render_tests.zig");
    _ = @import("sun_blocks_lookup_tests.zig");
}
