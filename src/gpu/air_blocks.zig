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
//! **Made where the map was drawn** (`gpu/shadow_keep.zig`), most often nowhere, and a
//! quarter a frame where that is much (`air_block_turns.zig`).
//! What was drawn is remembered until it is made, so a frame without air, or a
//! probe's capture that draws maps of its own, leaves nothing stale behind.
//!
//! **Only for air under a sun with a shadow**: else there is no texture, no
//! pipeline and no pass.
const std = @import("std");
const wgpu = @import("wgpu");
const air = @import("air.zig");
const compute = @import("compute.zig");
const constants = @import("constants.zig");
const passes = @import("passes.zig");
const shadow_keep = @import("shadow_keep.zig");
const turns = @import("air_block_turns.zig");

const Region = shadow_keep.Region;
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

/// `Part` in the shader, field for field.
const Part = extern struct {
    first: [2]u32,
    size: [2]u32,
    side: u32,
    block: u32,
    layer: u32,
    across: u32,
    /// Texels from a place in the sheet to the map's own, going round.
    back: [2]u32,
    spare: [2]u32 = .{ 0, 0 },
};
const part_stride: u32 = 256;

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
    /// What was drawn since its blocks were made, and whose turn it is.
    turns: turns.Turns = .{},
    /// Every frame makes all that is due (a test compares the two).
    at_once: bool = false,
    made: ?Made = null,
    /// Tiles made since the start, for the tests.
    made_tiles: u64 = 0,
    /// What they are made by; a test hands one that no card takes.
    shader: []const u8 = source,

    const Made = struct {
        pipeline: compute.ComputePipeline,
        around: wgpu.WGPUSampler,
        parts: wgpu.WGPUBuffer,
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
            wgpu.wgpuBufferRelease(made.parts);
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

    /// The map is drawn this frame, as `maps` has its layers: `drawn` of each, or null, all of it.
    pub fn drew(self: *AirBlocks, maps: []const Map, drawn: ?*const [most_layers]Region) void {
        if (self.across == 0) return;
        const along = self.tilesAlong();
        for (maps[0..@min(maps.len, self.layers)], 0..) |*map, layer| {
            self.turns.drew(layer, map, self.side, along[layer], if (drawn) |regions| &regions[layer] else null);
        }
    }

    /// Bring them up to the `map`, which was drawn just now, or a quarter of them: all `at_once` for a
    /// picture by itself and a view's first frame. Answers where they lie; null without blocks.
    pub fn record(self: *AirBlocks, encoder: wgpu.WGPUCommandEncoder, map: wgpu.WGPUTextureView, at_once: bool) ?Sheet {
        if (self.across == 0) return null;
        const along = self.tilesAlong();
        const parts = self.turns.take(self.layers, self.side, &along, at_once or self.at_once);
        self.make(encoder, map, parts.parts[0..parts.count], &along);
        return self.turns.sheet(self.layers, self.side);
    }

    fn back(self: *const AirBlocks, shift: i32) u32 {
        return @intCast(@mod(-shift, @as(i32, @intCast(self.side))));
    }

    fn make(self: *AirBlocks, encoder: wgpu.WGPUCommandEncoder, map: wgpu.WGPUTextureView, parts: []const turns.Part, along: *const [most_layers]u32) void {
        if (parts.len == 0) return;
        var written: [turns.most_parts * part_stride]u8 = undefined;
        for (parts, 0..) |*wanted, index| {
            const across: i32 = @intCast(along[wanted.layer]);
            const tiles = &wanted.tiles;
            const part = Part{
                .first = .{ @intCast(@mod(tiles.x0, across)), @intCast(@mod(tiles.y0, across)) },
                .size = .{ @intCast(tiles.x1 - tiles.x0), @intCast(tiles.y1 - tiles.y0) },
                .side = self.side,
                .block = self.side / (along[wanted.layer] * tile),
                .layer = wanted.layer,
                .across = self.across,
                .back = .{ self.back(wanted.shift[0]), self.back(wanted.shift[1]) },
            };
            @memcpy(written[index * part_stride ..][0..@sizeOf(Part)], std.mem.asBytes(&part));
        }
        const made = self.ensureMade();
        wgpu.wgpuQueueWriteBuffer(self.queue, made.parts, 0, &written, parts.len * part_stride);
        const group = made.pipeline.createBindGroup(&.{
            compute.bufferBindGroupEntry(0, made.parts, @sizeOf(Part)),
            air.viewBinding(1, map),
            air.samplerBinding(2, made.around),
            air.viewBinding(3, self.view),
        });
        defer wgpu.wgpuBindGroupRelease(group);
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("air_blocks"), .timestampWrites = null });
        wgpu.wgpuComputePassEncoderSetPipeline(pass, made.pipeline.handle);
        for (parts, 0..) |*wanted, index| {
            const offset: u32 = @as(u32, @intCast(index)) * part_stride;
            const size = [2]u32{ @intCast(wanted.tiles.x1 - wanted.tiles.x0), @intCast(wanted.tiles.y1 - wanted.tiles.y0) };
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 1, &offset);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, size[0], size[1], 1);
            self.made_tiles += @as(u64, size[0]) * size[1];
        }
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
    }

    fn ensureMade(self: *AirBlocks) *const Made {
        if (self.made) |*made| return made;
        var layout = [_]wgpu.WGPUBindGroupLayoutEntry{
            compute.uniformBufferEntry(0),
            air.textureEntry(1, wgpu.WGPUTextureSampleType_Depth, wgpu.WGPUTextureViewDimension_2DArray),
            air.samplerEntry(2, wgpu.WGPUSamplerBindingType_NonFiltering),
            air.emptyEntry(3),
        };
        layout[0].buffer.hasDynamicOffset = @intFromBool(true);
        layout[0].buffer.minBindingSize = @sizeOf(Part);
        layout[3].storageTexture.access = wgpu.WGPUStorageTextureAccess_WriteOnly;
        layout[3].storageTexture.format = wgpu.WGPUTextureFormat_R32Uint;
        layout[3].storageTexture.viewDimension = wgpu.WGPUTextureViewDimension_2D;
        self.made = .{
            .pipeline = .init(self.device, "air_blocks", self.shader, "cs_blocks", &layout),
            .around = nearest(self.device),
            .parts = air.createBuffer(self.device, "air_blocks_parts", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, turns.most_parts * part_stride),
        };
        return &self.made.?;
    }
};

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
