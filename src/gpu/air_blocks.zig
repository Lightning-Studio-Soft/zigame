//! **The shadow maps as the air asks them** (docs/RENDERING.md → "Air that light
//! shines through"): blocks of their texels at five sizes, each with the share of
//! it that lies in front, how deep that is, and how deep what is behind lies.
//! `shaders/air_blocks.wgsl` makes them; `shaders/air_sun.wgsl` and
//! `shaders/air_lamps.wgsl` ask them.
//!
//! A cell of the air is mostly wider than a thin shaft of light and the board
//! beside it. A few of its points that say yes or no miss the shafts by chance,
//! and every cell errs in its own way: smears. A block as wide as the cell says
//! how much of it is lit.
//!
//! **Made where the map was drawn** (`gpu/shadow_keep.zig`), most often nowhere.
//! What was drawn is remembered until it is made, so a frame without air, or a
//! probe's capture that draws maps of its own, leaves nothing stale behind.
//!
//! **Only for air that a light with a shadow shines into**: else there is no
//! texture, no pipeline and no pass.
const std = @import("std");
const wgpu = @import("wgpu");
const air = @import("air.zig");
const compute = @import("compute.zig");
const constants = @import("constants.zig");
const forward = @import("forward_pipeline.zig");
const shadow = @import("shadow_system.zig");
const shadow_atlas = @import("shadow_atlas.zig");
const passes = @import("passes.zig");
const shadow_keep = @import("shadow_keep.zig");

const Rect = shadow_keep.Rect;
const Region = shadow_keep.Region;
const label = air.label;
pub const most_layers = constants.MAX_SUN_CASCADES;
const most_pages = shadow_atlas.pages;
const most_faces = constants.MAX_SHADOW_CASTING_LIGHTS * 6;
/// A grid with fewer rows asks no fine blocks of the sun's: its cells are coarse.
const coarse_rows = 64;
/// Bytes that all blocks may hold together, and for such a coarse grid. What the
/// sun's leave of it is the lamps'.
pub const most_bytes: [2]u64 = .{ 12_600_000, 4_200_000 };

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
    kind: u32,
    padding: [3]u32 = @splat(0),
};
/// Whose map a part is of, as the shader counts them.
const Kind = enum(u32) { sun, page, face };
const part_stride: u32 = 256;
const most_parts = most_layers * Region.most + most_pages + most_faces;

/// How many blocks of size 1 lie along a layer of a map `side` texels wide, for
/// a view cut into `rows` rows of cells (coarse cells ask no fine blocks); 0 for
/// a map that isn't cut into blocks. The first layer has twice as many, too.
pub fn acrossOf(side: u32, rows: u32) u32 {
    if (side < smallest_side or !std.math.isPowerOfTwo(side)) return 0;
    const across = @min(side / 4, @as(u32, if (rows < coarse_rows) 256 else 512));
    return if (side / across <= widest_block) across else 0;
}

/// The texture's sides: `sheet_sun` in air_sheet.wgsl says what lies where.
pub fn sidesOf(across: u32, layers: u32) [2]u32 {
    return .{
        2 * across + 1 + @min(layers, 2) * (across + across / 2 + 2),
        if (layers > 2) 2 * (across + 1) else 2 * across + 1,
    };
}

/// The same of the lamps' (`sheet_page`, `sheet_face`), with `across` blocks of
/// size 1 along a page and half as many along a face. The shaders read `across`
/// and the rows of pages back from the width (`lamps_across`, `lamps_rows`).
pub fn lampSidesOf(maps: LampMaps, across: u32) [2]u32 {
    const rows_of_pages = std.math.divCeil(u32, maps.pages, 4) catch unreachable;
    const rows_of_faces = std.math.divCeil(u32, maps.faces, 8) catch unreachable;
    return .{ 6 * across + 16 + rows_of_pages, rows_of_pages * (across + 2) + rows_of_faces * (across / 2 + 2) };
}

/// How finely the lamps' maps are cut: as finely as cells ask where a few share
/// `room` bytes, coarser the more there are.
pub fn lampAcrossOf(maps: LampMaps, room: u64) u32 {
    return for ([_]u32{ 256, 128 }) |across| {
        if (bytesOf(lampSidesOf(maps, across)) <= room) break across;
    } else 64;
}

pub fn bytesOf(sides: [2]u32) u64 {
    return @as(u64, sides[0]) * sides[1] * 4;
}

/// The tiles, `[x0, x1)` by `[y0, y1)`, that `rect`'s texels lie in, of a map
/// `side` tiles of `wide` texels across. The whole map where it would go round.
pub fn touched(rect: Rect, wide: i32, side: i32) Rect {
    var out = Rect{
        .x0 = @divFloor(rect.x0, wide),
        .y0 = @divFloor(rect.y0, wide),
        .x1 = @divFloor(rect.x1 - 1, wide) + 1,
        .y1 = @divFloor(rect.y1 - 1, wide) + 1,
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

/// How many maps of lamps a frame has.
pub const LampMaps = struct {
    pub const none = LampMaps{};

    /// Pages with maps of spots, or of all lamps (`gpu/shadow_atlas.zig`).
    pages: u32 = 0,
    /// Faces of lamps that have a map of their own for each.
    faces: u32 = 0,

    pub fn of(frame: *const shadow.ShadowFrameData, atlas: ?*const shadow_atlas.Pages) LampMaps {
        if (atlas) |all| return .{ .pages = all.inUse() };
        return .{ .pages = frame.spot_shadow_count, .faces = 6 * frame.local_shadow_count };
    }
};

/// What of the lamps' maps is drawn in a frame, page by page and face by face.
pub const Lamps = struct {
    pages: [most_pages]Region = @splat(.none),
    faces: [most_faces]Region = @splat(.none),
};

/// One texture with blocks. One texel stands in where there are none.
const Sheet = struct {
    texture: wgpu.WGPUTexture = null,
    view: wgpu.WGPUTextureView = null,
    sides: [2]u32 = .{ 0, 0 },

    fn free(self: *Sheet) void {
        if (self.view != null) wgpu.wgpuTextureViewRelease(self.view);
        if (self.texture != null) {
            wgpu.wgpuTextureDestroy(self.texture);
            wgpu.wgpuTextureRelease(self.texture);
        }
        self.* = .{};
    }

    fn is(self: *const Sheet, sides: [2]u32) bool {
        return self.view != null and std.mem.eql(u32, &self.sides, &sides);
    }

    fn make(self: *Sheet, device: wgpu.WGPUDevice, name: []const u8, sides: [2]u32) void {
        self.free();
        self.sides = sides;
        self.texture = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = label(name),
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
            .label = label(name),
            .format = wgpu.WGPUTextureFormat_R32Uint,
            .dimension = wgpu.WGPUTextureViewDimension_2D,
            .baseMipLevel = 0,
            .mipLevelCount = 1,
            .baseArrayLayer = 0,
            .arrayLayerCount = 1,
            .aspect = wgpu.WGPUTextureAspect_All,
        });
    }
};

pub const AirBlocks = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    sun: Sheet = .{},
    lamps: Sheet = .{},
    /// The sun's map they are of: texels along its side, and its layers.
    side: u32 = 0,
    layers: u32 = 0,
    /// The lamps' maps there is room for (`needLamps`), and their blocks of size
    /// 1 along a page.
    lamp_maps: LampMaps = .none,
    lamps_across: u32 = 0,
    /// Bytes that the sun's blocks leave for them.
    room: u64 = 0,
    /// Blocks of size 1 along a layer of the sun's map; 0: it isn't cut into blocks.
    across: u32 = 0,
    /// Another number whenever one of the views is another texture.
    generation: u32 = 0,
    /// What of each layer was drawn since its blocks were made.
    due: [most_layers]Region = @splat(.none),
    lamps_due: Lamps = .{},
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
        self.sun.free();
        self.lamps.free();
        if (self.made) |*made| {
            made.pipeline.deinit();
            wgpu.wgpuSamplerRelease(made.around);
            wgpu.wgpuBufferRelease(made.parts);
        }
        self.made = null;
    }

    /// Room for the blocks of a sun's map of this size, asked by a grid with
    /// `rows` rows of cells. Where there are none, the cells ask the map. What
    /// makes them is made here as well, where the caller still sees a card refuse it.
    pub fn resize(self: *AirBlocks, side: u32, layers: u32, rows: u32) void {
        // The lamps' grow with the frame's maps (`record`); until then one texel stands in.
        if (self.lamps.view == null) self.lamps.make(self.device, "air_lamp_blocks", .{ 1, 1 });
        self.across = acrossOf(side, rows);
        const sides: [2]u32 = if (self.across == 0) .{ 1, 1 } else sidesOf(self.across, layers);
        self.layers = layers;
        self.room = most_bytes[@intFromBool(rows < coarse_rows)] -| bytesOf(sides);
        if (self.sun.is(sides) and self.side == side) return;
        self.side = side;
        self.sun.make(self.device, "air_blocks", sides);
        self.generation +%= 1;
        self.drewSun(null);
        if (self.across > 0) _ = self.ensureMade();
    }

    /// A frame has these maps of lamps. The room for them grows and stays, until a
    /// frame has none: a lamp that comes and goes makes no new texture each time.
    pub fn needLamps(self: *AirBlocks, maps: LampMaps) void {
        const has = self.lamp_maps;
        const any = maps.pages + maps.faces > 0;
        self.lamp_maps = if (any) .{ .pages = @max(has.pages, maps.pages), .faces = @max(has.faces, maps.faces) } else .none;
    }

    fn resizeLamps(self: *AirBlocks) void {
        self.lamps_across = lampAcrossOf(self.lamp_maps, self.room);
        const sides: [2]u32 = if (self.lamp_maps.pages + self.lamp_maps.faces == 0) .{ 1, 1 } else lampSidesOf(self.lamp_maps, self.lamps_across);
        if (self.lamps.is(sides)) return;
        self.lamps.make(self.device, "air_lamp_blocks", sides);
        self.generation +%= 1;
        self.drewLamps(null);
    }

    /// The sun's map is drawn this frame: `drawn` of each layer, or null, all of it.
    /// Whether a map was drawn, in part or whole, since its blocks were made.
    pub fn isBehind(self: *const AirBlocks) bool {
        for (&self.due) |*due| if (due.count > 0) return true;
        for (&self.lamps_due.pages) |*due| if (due.count > 0) return true;
        for (&self.lamps_due.faces) |*due| if (due.count > 0) return true;
        return false;
    }

    pub fn drewSun(self: *AirBlocks, drawn: ?*const [most_layers]Region) void {
        for (&self.due, 0..) |*due, layer| {
            if (drawn) |regions| due.addAll(&regions[layer]) else due.* = .of(.square(self.side));
        }
    }

    /// The lamps' maps are drawn: `drawn` of them, or null, all.
    pub fn drewLamps(self: *AirBlocks, drawn: ?*const Lamps) void {
        for (&self.lamps_due.pages, 0..) |*due, page| {
            if (drawn) |lamps| due.addAll(&lamps.pages[page]) else due.* = .of(.square(constants.SPOT_SHADOW_SIZE));
        }
        for (&self.lamps_due.faces, 0..) |*due, face| {
            if (drawn) |lamps| due.addAll(&lamps.faces[face]) else due.* = .of(.square(constants.POINT_SHADOW_SIZE));
        }
    }

    /// The parts of a frame's maps to cut into blocks.
    const Parts = struct {
        written: [most_parts * part_stride]u8 = undefined,
        sizes: [most_parts][2]u32 = undefined,
        count: u32 = 0,

        fn add(self: *Parts, rect: Rect, side: u32, across: u32, kind: Kind, layer: usize) void {
            // The sun's first layer begins with blocks twice as fine.
            const along = if (kind == .sun and layer == 0) 2 * across else across;
            const block = side / along;
            const tiles_along: i32 = @intCast(along / tile);
            const tiles = touched(rect, @intCast(block * tile), tiles_along);
            const part = Part{
                .first = .{ @intCast(@mod(tiles.x0, tiles_along)), @intCast(@mod(tiles.y0, tiles_along)) },
                .size = .{ @intCast(tiles.x1 - tiles.x0), @intCast(tiles.y1 - tiles.y0) },
                .side = side,
                .block = block,
                .layer = @intCast(layer),
                .across = across,
                .kind = @backingInt(kind),
            };
            @memcpy(self.written[self.count * part_stride ..][0..@sizeOf(Part)], std.mem.asBytes(&part));
            self.sizes[self.count] = part.size;
            self.count += 1;
        }
    };

    /// Bring them up to the maps of `scene`, which were drawn just now.
    pub fn record(self: *AirBlocks, encoder: wgpu.WGPUCommandEncoder, scene: *const forward.ForwardPipeline) void {
        self.resizeLamps();
        var parts = Parts{};
        if (self.across > 0) for (self.due[0..self.layers], 0..) |*due, layer| {
            for (due.slice()) |rect| parts.add(rect, self.side, self.across, .sun, layer);
            due.* = .none;
        };
        const suns = parts.count;
        // Few texels each: one part holds all that was drawn of it.
        for (self.lamps_due.pages[0..self.lamp_maps.pages], 0..) |*due, page| {
            if (holding(due)) |rect| parts.add(rect, constants.SPOT_SHADOW_SIZE, self.lamps_across, .page, page);
            due.* = .none;
        }
        const pages = parts.count;
        for (self.lamps_due.faces[0..self.lamp_maps.faces], 0..) |*due, face| {
            if (holding(due)) |rect| parts.add(rect, constants.POINT_SHADOW_SIZE, self.lamps_across / 2, .face, face);
            due.* = .none;
        }
        if (parts.count == 0) return;
        const made = self.ensureMade();
        wgpu.wgpuQueueWriteBuffer(self.queue, made.parts, 0, &parts.written, parts.count * part_stride);
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("air_blocks"), .timestampWrites = null });
        wgpu.wgpuComputePassEncoderSetPipeline(pass, made.pipeline.handle);
        self.dispatch(pass, &parts, 0, suns, scene.csm_view, self.sun.view);
        self.dispatch(pass, &parts, suns, pages, scene.spot_shadow_view, self.lamps.view);
        if (parts.count > pages) {
            // The scene binds them as cubes.
            const faces = forward.createLayeredView(scene.point_shadow_texture, wgpu.WGPUTextureViewDimension_2DArray, most_faces, "air_blocks_faces");
            defer wgpu.wgpuTextureViewRelease(faces);
            self.dispatch(pass, &parts, pages, parts.count, faces, self.lamps.view);
        }
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
    }

    /// The parts from `first` to `end`, which are of `map`, into `sheet`.
    fn dispatch(self: *AirBlocks, pass: wgpu.WGPUComputePassEncoder, parts: *const Parts, first: u32, end: u32, map: wgpu.WGPUTextureView, sheet: wgpu.WGPUTextureView) void {
        if (first == end) return;
        const made = &self.made.?;
        const group = made.pipeline.createBindGroup(&.{
            compute.bufferBindGroupEntry(0, made.parts, @sizeOf(Part)),
            air.viewBinding(1, map),
            air.samplerBinding(2, made.around),
            air.viewBinding(3, sheet),
        });
        defer wgpu.wgpuBindGroupRelease(group);
        for (parts.sizes[first..end], first..) |size, index| {
            const offset: u32 = @as(u32, @intCast(index)) * part_stride;
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 1, &offset);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, size[0], size[1], 1);
            self.made_tiles += @as(u64, size[0]) * size[1];
        }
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
            .parts = air.createBuffer(self.device, "air_blocks_parts", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, most_parts * part_stride),
        };
        return &self.made.?;
    }
};

/// The one part that holds all of a region, or null when nothing is in it.
fn holding(region: *const Region) ?Rect {
    var all: ?Rect = null;
    for (region.slice()) |rect| {
        if (rect.isEmpty()) continue;
        all = if (all) |known| known.both(rect) else rect;
    }
    return all;
}

/// A sampler that gathers what is there, and mixes nothing.
pub fn nearest(device: wgpu.WGPUDevice) wgpu.WGPUSampler {
    var descriptor = std.mem.zeroes(wgpu.WGPUSamplerDescriptor);
    descriptor.label = label("air_blocks");
    descriptor.addressModeU = wgpu.WGPUAddressMode_ClampToEdge;
    descriptor.addressModeV = wgpu.WGPUAddressMode_ClampToEdge;
    descriptor.addressModeW = wgpu.WGPUAddressMode_ClampToEdge;
    descriptor.magFilter = wgpu.WGPUFilterMode_Nearest;
    descriptor.minFilter = wgpu.WGPUFilterMode_Nearest;
    descriptor.mipmapFilter = wgpu.WGPUMipmapFilterMode_Nearest;
    descriptor.maxAnisotropy = 1;
    return wgpu.wgpuDeviceCreateSampler(device, &descriptor);
}
