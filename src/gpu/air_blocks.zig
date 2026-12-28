//! **The sun's map as the air asks it** (docs/RENDERING.md → "Air that light
//! shines through"): blocks of its texels at five sizes, each with the share of
//! it that lies in front, how deep that is, and how deep what is behind lies.
//! `shaders/air_blocks.wgsl` makes them, `shaders/air_sun.wgsl` asks them.
//!
//! A cell of the air is mostly wider than a thin shaft of light and the board
//! beside it. A few of its points that say yes or no miss the shafts by chance,
//! and every cell errs in its own way: smears. A block as wide as the cell says
//! how much of it is lit.
//!
//! **Made where the map changed** (`gpu/shadow_keep.zig`), most often nowhere, and a
//! quarter a frame where that is much (`air_block_turns.zig`).
//! What changed is remembered until it is made, so a frame without air leaves nothing
//! stale behind. Nor does a probe's capture, which draws maps of its own over the
//! window's: those are drawn again, and their blocks stay (`world_shadows.Maps.told_blocks`).
//!
//! **Only for air under a sun with a shadow**: else there is no texture, no
//! pipeline and no pass.
const std = @import("std");
const wgpu = @import("wgpu");
const air = @import("air.zig");
const compute = @import("compute.zig");
const constants = @import("constants.zig");
const numbers = @import("../environment/air.zig");
const passes = @import("passes.zig");
const shadow_keep = @import("shadow_keep.zig");
const turns = @import("air_block_turns.zig");
const air_asked = @import("air_asked.zig");

const Rect = shadow_keep.Rect;
pub const Map = turns.Map;
pub const Sheet = turns.Sheet;
const label = air.label;
pub const most_layers = constants.MAX_SUN_CASCADES;

/// Where a block lies in the texture, for the shader that asks them, too.
pub const sheet_source = @embedFile("../shaders/air_sheet.wgsl");
const source = sheet_source ++ @embedFile("../shaders/air_blocks.wgsl");

/// Blocks of the finest size along a tile, which one workgroup makes (`TILE`).
const tile = 16;
/// The smallest map cut into blocks: the wider sizes have to fit beside size 1.
const smallest_side = 256;
/// Texels along the widest block read from the map (`from_map`).
const widest_block = 16;

/// `Work` in the shader without its tiles, field for field.
const Head = extern struct { side: u32, across: u32, spare: [2]u32 = .{ 0, 0 } };
/// `Tile` in the shader, field for field.
const Tile = extern struct {
    /// Which of its layer's, 8 bits along and 8 down, and above them the layer.
    at: u32,
    /// Texels from a place in the sheet to the map's own, going round: 16 bits along and 16 down.
    back: u32,
    /// How much deeper a place lies in the sheet than in the map, as a part of its depth.
    deeper: f32,
};
const tiles_size = @sizeOf(Head) + turns.most_tiles * @sizeOf(Tile);

/// The rows of cells of the finest grid (`air_quality` high), the only one that asks blocks: while
/// the sun turns they are made anew in every frame, and that costs more than all of a coarser fog.
const finest_rows = 90;

/// Whether a window is wider than about 17 to 9: its cells are wide and low, and one that looks along
/// a shaft has all of its light in one half, which steps through its middle miss. They ask the map.
pub fn wide(size: [2]u32) bool {
    return @as(u64, size[0]) * 9 * 20 > @as(u64, size[1]) * 16 * 21;
}

/// How many blocks of size 1 lie along a layer of a map `side` texels wide, for
/// a view cut into `rows` rows of cells; 0 for a map that isn't cut into blocks.
/// The first layer has twice as many, too.
pub fn acrossOf(side: u32, rows: u32) u32 {
    if (rows < finest_rows or side < smallest_side or !std.math.isPowerOfTwo(side)) return 0;
    const across = @min(side / 4, 512);
    return if (side / across <= widest_block) across else 0;
}

/// The texture's sides: `sheet_corner` in air_sheet.wgsl says what lies where.
pub fn sidesOf(across: u32, layers: u32) [2]u32 {
    return .{
        2 * across + 1 + @min(layers, 2) * (across + across / 2 + 2),
        if (layers > 2) 2 * (across + 1) else 2 * across + 1,
    };
}

pub const AirBlocks = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    texture: wgpu.WGPUTexture = null,
    view: wgpu.WGPUTextureView = null,
    /// The map they are of: texels along its side, and its layers.
    side: u32 = 0,
    layers: u32 = 0,
    /// Blocks of size 1 along a layer; 0: the map isn't cut into blocks.
    across: u32 = 0,
    /// Another number whenever `view` is another texture.
    generation: u32 = 0,
    /// What changed since its blocks were made, and whose turn it is.
    turns: turns.Turns = .{},
    /// The view depth at which each layer of the map ends.
    splits: [most_layers]f32 = @splat(std.math.inf(f32)),
    /// Every frame makes all that is due (a test compares the two).
    at_once: bool = false,
    /// ... and also where no cell asks.
    everywhere: bool = false,
    made: ?Made = null,
    /// Tiles made since the start, and the dispatches that made them, for the tests.
    made_tiles: u64 = 0,
    dispatches: u64 = 0,
    /// What they are made by; a test hands one that no card takes.
    shader: []const u8 = source,

    const Made = struct {
        pipeline: compute.ComputePipeline,
        around: wgpu.WGPUSampler,
        tiles: wgpu.WGPUBuffer,
    };

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) AirBlocks {
        return .{ .device = device, .queue = queue };
    }

    /// Give everything back.
    pub fn release(self: *AirBlocks) void {
        self.free();
        if (self.made) |*made| {
            made.pipeline.deinit();
            wgpu.wgpuSamplerRelease(made.around);
            wgpu.wgpuBufferRelease(made.tiles);
        }
        self.made = null;
    }

    fn free(self: *AirBlocks) void {
        if (self.view != null) wgpu.wgpuTextureViewRelease(self.view);
        if (self.texture != null) {
            wgpu.wgpuTextureDestroy(self.texture);
            wgpu.wgpuTextureRelease(self.texture);
        }
        self.view = null;
        self.texture = null;
        self.side = 0;
        self.layers = 0;
        self.across = 0;
    }

    /// Room for a map of this size, asked by a grid with `rows` rows of cells;
    /// with a `side` of 0, or one that isn't cut into blocks, a texture of one
    /// texel stands in, and the cells ask the map. What makes them is made here
    /// as well, where the caller still sees a card refuse it.
    pub fn resize(self: *AirBlocks, side: u32, layers: u32, rows: u32) void {
        const across = acrossOf(side, rows);
        const wanted: [2]u32 = if (across == 0) .{ 1, 1 } else .{ side, layers };
        if (self.view != null and self.side == wanted[0] and self.layers == wanted[1] and self.across == across) return;
        self.free();
        const sides: [2]u32 = if (across == 0) .{ 1, 1 } else sidesOf(across, layers);
        self.texture = wgpu.wgpuDeviceCreateTexture(self.device, &.{
            .nextInChain = null,
            .label = label("air_blocks"),
            .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_StorageBinding,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = sides[0], .height = sides[1], .depthOrArrayLayers = 1 },
            .format = wgpu.WGPUTextureFormat_R32Uint,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        if (self.texture != null) self.view = wgpu.wgpuTextureCreateView(self.texture, &.{
            .nextInChain = null,
            .label = label("air_blocks"),
            .format = wgpu.WGPUTextureFormat_R32Uint,
            .dimension = wgpu.WGPUTextureViewDimension_2D,
            .baseMipLevel = 0,
            .mipLevelCount = 1,
            .baseArrayLayer = 0,
            .arrayLayerCount = 1,
            .aspect = wgpu.WGPUTextureAspect_All,
        });
        self.side = wanted[0];
        self.layers = wanted[1];
        self.across = across;
        self.generation +%= 1;
        self.turns = .{};
        if (across > 0) _ = self.ensureMade();
    }

    /// Tiles along each layer.
    fn tilesAlong(self: *const AirBlocks) [most_layers]u32 {
        var out: [most_layers]u32 = @splat(self.across / tile);
        out[0] *= 2;
        return out;
    }

    /// The map is drawn this frame, as `maps` has its layers, which end at `splits` of the view depth: what lies in
    /// `other` of each changed, or null, all of it; and something is `moving` there.
    pub fn drew(self: *AirBlocks, maps: []const Map, splits: *const [most_layers]f32, other: *const [most_layers]?[]const Rect, moving: *const [most_layers][]const Rect) void {
        if (self.across == 0) return;
        const along = self.tilesAlong();
        // One map alone serves all of the view (`cascade_at` in air_sun.wgsl).
        self.splits = if (maps.len > 1) splits.* else @splat(std.math.inf(f32));
        for (maps[0..@min(maps.len, self.layers)], 0..) |*map, layer| {
            self.turns.drew(layer, map, self.side, along[layer], other[layer], moving[layer]);
        }
    }

    /// Bring them up to the `map`, which was drawn just now, or a quarter of them: all `at_once` for a
    /// picture by itself and a view's first frame. Only what the cells of `rays`, which reach so many metres, can
    /// ask. Answers where they lie; null without blocks.
    pub fn record(self: *AirBlocks, encoder: wgpu.WGPUCommandEncoder, map: wgpu.WGPUTextureView, at_once: bool, rays: *const numbers.Rays, reach: f32) ?Sheet {
        if (self.across == 0) return null;
        const along = self.tilesAlong();
        const view = air_asked.View{ .rays = rays.*, .reach = reach, .splits = self.splits };
        const frame = self.turns.take(self.layers, self.side, &along, at_once or self.at_once, if (self.everywhere) null else &view);
        self.make(encoder, map, &frame);
        return self.turns.sheet(self.layers, self.side);
    }

    fn back(self: *const AirBlocks, shift: [2]i32) u32 {
        const side: i32 = @intCast(self.side);
        return @as(u32, @intCast(@mod(-shift[0], side))) | @as(u32, @intCast(@mod(-shift[1], side))) << 16;
    }

    /// The tiles of a frame on their way to the card, some hundreds at a time.
    const Sending = struct {
        queue: wgpu.WGPUQueue,
        buffer: wgpu.WGPUBuffer,
        held: [512]Tile = undefined,
        count: usize = 0,
        sent: u64 = 0,

        fn put(self: *Sending, layer: usize, x: usize, y: usize, shift_back: u32, deeper: f32) void {
            if (self.count == self.held.len) self.send();
            self.held[self.count] = .{ .at = @intCast(x | y << 8 | layer << 16), .back = shift_back, .deeper = deeper };
            self.count += 1;
        }

        fn send(self: *Sending) void {
            if (self.count > 0) wgpu.wgpuQueueWriteBuffer(self.queue, self.buffer, @sizeOf(Head) + self.sent * @sizeOf(Tile), &self.held, self.count * @sizeOf(Tile));
            self.sent += self.count;
            self.count = 0;
        }
    };

    fn make(self: *AirBlocks, encoder: wgpu.WGPUCommandEncoder, map: wgpu.WGPUTextureView, frame: *const turns.Frame) void {
        const count = frame.count();
        if (count == 0) return;
        const made = self.ensureMade();
        const head = Head{ .side = self.side, .across = self.across };
        wgpu.wgpuQueueWriteBuffer(self.queue, made.tiles, 0, &head, @sizeOf(Head));
        var sending = Sending{ .queue = self.queue, .buffer = made.tiles };
        for (&frame.tiles, frame.shift, 0..) |*tiles, shift, layer| {
            const shift_back = self.back(shift);
            for (tiles.rows, 0..) |held, y| {
                var row = held;
                while (row != 0) : (row &= row - 1) sending.put(layer, @ctz(row), y, shift_back, 0);
            }
        }
        for (frame.moved[0..frame.moved_count]) |*moved| sending.put(moved.layer, moved.x, moved.y, self.back(moved.shift), moved.deeper);
        sending.send();
        const group = made.pipeline.createBindGroup(&.{
            compute.bufferBindGroupEntry(0, made.tiles, tiles_size),
            air.viewBinding(1, map),
            air.samplerBinding(2, made.around),
            air.viewBinding(3, self.view),
        });
        defer wgpu.wgpuBindGroupRelease(group);
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("air_blocks"), .timestampWrites = null });
        wgpu.wgpuComputePassEncoderSetPipeline(pass, made.pipeline.handle);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
        // One for all: between two the card would wait, for both write the sheet.
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, @intCast(count), 1, 1);
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
        self.made_tiles += count;
        self.dispatches += 1;
    }

    fn ensureMade(self: *AirBlocks) *const Made {
        if (self.made == null) self.take(createPipeline(self.device, self.shader));
        return &self.made.?;
    }

    /// Make them through `pipeline` from now on, which is this one's own then. When it has none.
    pub fn take(self: *AirBlocks, pipeline: compute.ComputePipeline) void {
        self.made = .{
            .pipeline = pipeline,
            .around = nearest(self.device),
            .tiles = air.createBuffer(self.device, "air_blocks_tiles", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, tiles_size),
        };
    }
};

/// The pass that makes them, by `shader`, on whatever thread.
pub fn createPipeline(device: wgpu.WGPUDevice, shader: []const u8) compute.ComputePipeline {
    var layout = [_]wgpu.WGPUBindGroupLayoutEntry{
        compute.storageBufferEntry(0, true),
        air.textureEntry(1, wgpu.WGPUTextureSampleType_Depth, wgpu.WGPUTextureViewDimension_2DArray),
        air.samplerEntry(2, wgpu.WGPUSamplerBindingType_NonFiltering),
        air.emptyEntry(3),
    };
    layout[3].storageTexture.access = wgpu.WGPUStorageTextureAccess_WriteOnly;
    layout[3].storageTexture.format = wgpu.WGPUTextureFormat_R32Uint;
    layout[3].storageTexture.viewDimension = wgpu.WGPUTextureViewDimension_2D;
    return .init(device, "air_blocks", shader, "cs_blocks", &layout);
}

/// A sampler that gathers what is there, and mixes nothing. It goes round, as the sun's map does.
pub fn nearest(device: wgpu.WGPUDevice) wgpu.WGPUSampler {
    var descriptor = std.mem.zeroes(wgpu.WGPUSamplerDescriptor);
    descriptor.label = label("air_blocks");
    descriptor.addressModeU = wgpu.WGPUAddressMode_Repeat;
    descriptor.addressModeV = wgpu.WGPUAddressMode_Repeat;
    descriptor.addressModeW = wgpu.WGPUAddressMode_ClampToEdge;
    descriptor.magFilter = wgpu.WGPUFilterMode_Nearest;
    descriptor.minFilter = wgpu.WGPUFilterMode_Nearest;
    descriptor.mipmapFilter = wgpu.WGPUMipmapFilterMode_Nearest;
    descriptor.maxAnisotropy = 1;
    return wgpu.wgpuDeviceCreateSampler(device, &descriptor);
}
