//! **The tiles of height-mapped terrains on the GPU** (docs/RENDERING.md →
//! "Height maps"): which are there, which are asked for, and the compute pass
//! that writes their vertices. What is drawn and where a level gives way to the
//! next is `terrain/height_tiles.zig`'s; the draws themselves are ordinary
//! meshes (`world_terrain.collectHeightTerrain`), so materials, shadows,
//! culling and motion vectors know nothing of any of this.
//!
//! **A tile costs the frame a copy of 4,761 samples**: its vertices are made by
//! the GPU, again only while the tile is between two levels and the eye moves.
//! A frame copies at most `tiles_per_frame` tiles; the coarser level stands in
//! until they are there. A picture, and the first look at a place the camera
//! was cut to, copy all they need at once.
//!
//! **Memory has a ceiling**: never more than `most_tiles`, about what the view
//! needs (some 350 at 1080p) and a few to spare. What has gone longest unseen
//! is written over.
const std = @import("std");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const culling = @import("culling.zig");
const forward = @import("forward_pipeline.zig");
const passes = @import("passes.zig");
const submit = @import("submit.zig");
const height_map = @import("../terrain/height_map.zig");
const opening_mod = @import("../terrain/opening.zig");
const height_tiles = @import("../terrain/height_tiles.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;
const log = @import("../util/log.zig").scoped(.render);

const Allocator = std.mem.Allocator;
const HeightMap = height_map.HeightMap;
const Opening = opening_mod.Opening;
const Key = height_tiles.Key;
const Pick = height_tiles.Pick;

const tile_vertices = height_tiles.tile_vertices;
/// Samples along a tile's window: two more each way, for the normals.
const window: u32 = tile_vertices + 4;
const window_words: usize = (window * window + 1) / 2;
const vertex_bytes: u64 = tile_vertices * tile_vertices * @sizeOf(Vertex);
const input_bytes: u64 = @sizeOf([4]u32) + window_words * @sizeOf(u32);

/// Bytes of one tile on the GPU.
pub const tile_bytes: u64 = vertex_bytes + input_bytes;
/// The most tiles one renderer keeps: 148 MB (a tile is 144,740 bytes).
pub const most_tiles: usize = 1024;
/// Kept past what the last frame needed, so turning back finds them.
const spare_tiles: usize = 64;
/// Tiles copied in one frame of a moving camera.
pub const tiles_per_frame: usize = 16;
/// Height-mapped terrains one renderer draws.
const most_grounds: u32 = 64;
/// The eye's own ground missing this near (a share of its level's reach) is a
/// cut, not a walk: all of it is copied at once.
const cut_share: f32 = 0.25;

/// `Frame` in `height_terrain.wgsl`.
const FrameData = extern struct {
    eye: [4]f32,
    grid: [4]f32,
    last: [4]u32,
    morph: [height_map.max_levels][4]f32,

    comptime {
        std.debug.assert(@sizeOf(FrameData) == 48 + 16 * height_map.max_levels);
        std.debug.assert(@sizeOf(FrameData) <= frame_stride);
    }
};
/// What a dynamic offset must be a multiple of.
const frame_stride: u64 = 256;

const TileKey = struct { entity: Entity, map: u64, key: Key };

const Tile = struct {
    owner: TileKey,
    vertices: wgpu.WGPUBuffer,
    input: wgpu.WGPUBuffer,
    group: wgpu.WGPUBindGroup,
    /// The last frame that wanted it.
    seen: u64,
    /// What its vertices hold; null once its samples changed.
    written: ?Written = null,

    fn release(self: *Tile) void {
        wgpu.wgpuBindGroupRelease(self.group);
        wgpu.wgpuBufferRelease(self.vertices);
        wgpu.wgpuBufferRelease(self.input);
    }
};

const Written = struct { blend: height_tiles.Blend, of: u64 };

/// The triangles left of a tile some of whose ground a volume stands in for
/// (`terrain/opening.zig`).
const Cut = struct {
    /// `opening.digestOf` what it was made for.
    of: u64,
    /// Null when no triangle is left.
    indices: wgpu.WGPUBuffer,
    count: u32,
    /// The last frame that drew it.
    seen: u64,

    fn release(self: *Cut) void {
        if (self.indices != null) wgpu.wgpuBufferRelease(self.indices);
    }
};

const CutKey = struct { tile: TileKey, quadrants: u4 };

/// One terrain as a frame sees it.
pub const View = struct {
    entity: Entity,
    map: *const HeightMap,
    /// The map's `height_map.Handle.id`.
    id: u64,
    scale: height_map.Scale,
    /// Metres of the world in one of the terrain's, per axis.
    stretch: [3]f32,
    /// The eye in the terrain's own space.
    eye: [3]f32,
    /// Pixels down the target.
    pixels: u32,
    /// Everything the view needs is there when this answers (a still picture).
    whole: bool,
    /// A look from elsewhere (a reflection probe): the player's own view keeps
    /// its place.
    glance: bool,
    /// Where volumes are the ground instead, until the next `choose`.
    openings: []const Opening = &.{},
};

/// How far a terrain's levels reached on its last frame.
const Ground = struct { map: u64, reach: height_tiles.Reach, seen: u64 };

/// What `frameStats`, the tests and the measurements read.
pub const Stats = struct {
    /// Tiles on the GPU now.
    tiles: usize = 0,
    /// Tiles copied and tiles whose vertices were written, ever.
    copied: u64 = 0,
    written: u64 = 0,
    /// Tiles the last frame wanted and did not have.
    missing: usize = 0,
    /// Tiles with a part of them left out, on the GPU now.
    cuts: usize = 0,

    pub fn bytes(self: Stats) u64 {
        return self.tiles * tile_bytes;
    }
};

pub const Field = struct {
    pipeline: ?compute.ComputePipeline = null,
    frames: wgpu.WGPUBuffer = null,
    /// Indices of a tile's drawn quadrants, by which they are.
    indices: [16]wgpu.WGPUBuffer = @splat(null),
    tiles: std.ArrayList(Tile) = .empty,
    places: std.AutoHashMapUnmanaged(TileKey, u32) = .empty,
    grounds: std.AutoHashMapUnmanaged(Entity, Ground) = .empty,
    cuts: std.AutoHashMapUnmanaged(CutKey, Cut) = .empty,
    stats: Stats = .{},

    frame: u64 = 0,
    needed: usize = 0,
    needed_before: usize = 0,
    grounds_drawn: u32 = 0,
    asked: std.ArrayList(Key) = .empty,
    absent: std.ArrayList(Key) = .empty,
    picks: std.ArrayList(Pick) = .empty,
    /// The vertices to write before this frame's passes.
    writes: std.ArrayList(Write) = .empty,
    /// The terrain `choose` last answered for.
    chosen: Chosen = undefined,
    warned_grounds: bool = false,

    const Write = struct { tile: u32, ground: u32 };
    const Chosen = struct {
        view: View,
        grid: height_tiles.Grid,
        eye: height_tiles.Eye,
        reach: height_tiles.Reach,
        ground: u32,
        /// Of the whole uniform, and of what stays when only the eye moves.
        moving: u64,
        still: u64,
    };

    pub fn deinit(self: *Field, allocator: Allocator) void {
        for (self.tiles.items) |*tile| tile.release();
        self.tiles.deinit(allocator);
        self.places.deinit(allocator);
        self.grounds.deinit(allocator);
        var cuts = self.cuts.valueIterator();
        while (cuts.next()) |cut| cut.release();
        self.cuts.deinit(allocator);
        self.asked.deinit(allocator);
        self.absent.deinit(allocator);
        self.picks.deinit(allocator);
        self.writes.deinit(allocator);
        for (self.indices) |buffer| if (buffer != null) wgpu.wgpuBufferRelease(buffer);
        if (self.frames != null) wgpu.wgpuBufferRelease(self.frames);
        if (self.pipeline) |*pipeline| pipeline.deinit();
        self.* = .{};
    }

    /// Before a frame's first terrain.
    pub fn begin(self: *Field) void {
        self.frame += 1;
        self.needed_before = self.needed;
        self.needed = 0;
        self.grounds_drawn = 0;
        self.stats.missing = 0;
        self.writes.clearRetainingCapacity();
    }

    /// The tiles of one terrain to draw this frame, every one of them there.
    /// Valid until the next `choose`.
    pub fn choose(self: *Field, allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, view: View) ![]const Pick {
        self.picks.clearRetainingCapacity();
        if (self.grounds_drawn == most_grounds) {
            if (!self.warned_grounds) log.warn("more than {d} terrains with a height map: the rest are not drawn", .{most_grounds});
            self.warned_grounds = true;
            return &.{};
        }
        self.prepare(device);
        const map = view.map;
        const grid = height_tiles.Grid.of(map, view.scale, view.stretch);
        const eye = height_tiles.Eye.over(map, view.scale, view.stretch, view.eye);
        const before: ?Ground = if (self.grounds.get(view.entity)) |ground| (if (ground.map == view.id) ground else null) else null;

        // A taller screen shows a quad larger, so each level reaches farther;
        // as far as there is room for.
        var detail = std.math.clamp(@as(f32, @floatFromInt(view.pixels)) / 1080, 1, 2);
        var want = height_tiles.Reach.wanted(map, grid, detail);
        while (true) {
            self.asked.clearRetainingCapacity();
            try height_tiles.within(allocator, map, grid, eye, &want, height_tiles.ask_ahead, &self.asked);
            if (detail <= 1 or self.needed + self.asked.items.len <= most_tiles) break;
            detail = @max(detail * 0.9, 1);
            want = height_tiles.Reach.wanted(map, grid, detail);
        }
        self.needed += self.asked.items.len;

        // Those that are here first, so that none of them is written over.
        self.absent.clearRetainingCapacity();
        var cut = before == null;
        for (self.asked.items) |key| {
            if (self.places.get(.{ .entity = view.entity, .map = view.id, .key = key })) |place| {
                self.tiles.items[place].seen = self.frame;
                continue;
            }
            try self.absent.append(allocator, key);
            const end = want.ends[key.level];
            if (!std.math.isFinite(end) or grid.distance(eye, key) < end * cut_share) cut = true;
        }
        const now = if (view.whole) self.absent.items.len else if (view.glance) 0 else if (cut) self.absent.items.len else tiles_per_frame;
        var missing: [height_map.max_levels]f32 = @splat(std.math.inf(f32));
        var copied: usize = 0;
        for (self.absent.items) |key| {
            if (copied < now and try self.copy(allocator, device, queue, view, key)) {
                copied += 1;
                continue;
            }
            self.stats.missing += 1;
            missing[key.level] = @min(missing[key.level], grid.distance(eye, key));
        }
        // Not even the whole map's own tile: nothing can stand in.
        if (!std.math.isInf(missing[map.levels - 1])) return &.{};

        const at_once = view.whole or view.glance or cut;
        const reach = want.settle(grid, missing, if (at_once) null else before.?.reach);
        if (!view.glance) try self.grounds.put(allocator, view.entity, .{ .map = view.id, .reach = reach, .seen = self.frame });
        try height_tiles.pick(allocator, map, grid, eye, &reach, &self.picks);

        var data = FrameData{
            .eye = .{ eye.x, eye.z, eye.above, view.scale.unit() },
            .grid = .{ grid.step_x, grid.step_z, view.scale.step(map), view.scale.size * 0.5 },
            .last = .{ map.quads(), 0, 0, 0 },
            .morph = @splat(.{ 1.0e30, 0, 0, 0 }),
        };
        for (0..map.levels) |level| {
            const slide = reach.morph(@intCast(level));
            data.morph[level] = .{ slide[0], slide[1], 0, 0 };
        }
        const ground = self.grounds_drawn;
        self.grounds_drawn += 1;
        wgpu.wgpuQueueWriteBuffer(queue, self.frames, ground * frame_stride, &data, @sizeOf(FrameData));
        self.chosen = .{
            .view = view,
            .grid = grid,
            .eye = eye,
            .reach = reach,
            .ground = ground,
            .moving = std.hash.Wyhash.hash(1, std.mem.asBytes(&data)),
            .still = std.hash.Wyhash.hash(2, std.mem.asBytes(&[3]f32{ data.eye[3], data.grid[2], data.grid[3] })),
        };
        return self.picks.items;
    }

    /// The mesh of a tile `choose` answered, or null when all of its ground is a
    /// volume's.
    pub fn meshOf(self: *Field, allocator: Allocator, device: wgpu.WGPUDevice, pick: Pick) !?forward.MeshBuffer {
        const tile = &self.tiles.items[self.placeOf(pick.key)];
        var mesh = forward.MeshBuffer{
            .vertex_buffer = tile.vertices,
            .vertex_count = tile_vertices * tile_vertices,
            .index_buffer = undefined,
            .index_count = undefined,
        };
        if (try self.cutOf(allocator, device, pick)) |cut| {
            if (cut.count == 0) return null;
            mesh.index_buffer = cut.indices;
            mesh.index_count = cut.count;
        } else {
            mesh.index_buffer = self.indicesOf(device, pick.quadrants);
            mesh.index_count = @popCount(pick.quadrants) * quadrant_indices;
        }
        return mesh;
    }

    /// What is left of a tile with volumes in it, or null for one with none.
    fn cutOf(self: *Field, allocator: Allocator, device: wgpu.WGPUDevice, pick: Pick) !?*const Cut {
        const view = &self.chosen.view;
        const wide = @as(u32, height_map.tile_quads) << @intCast(pick.key.level);
        for (view.openings) |opening| {
            if (opening.meets(pick.key.column * wide, pick.key.row * wide, wide)) break;
        } else return null;
        const of = opening_mod.digestOf(view.openings);
        const slot = try self.cuts.getOrPut(allocator, .{ .tile = .{ .entity = view.entity, .map = view.id, .key = pick.key }, .quadrants = pick.quadrants });
        const cut = slot.value_ptr;
        if (slot.found_existing and cut.of != of) cut.release();
        if (!slot.found_existing or cut.of != of) {
            var corners: [4 * quadrant_indices]u32 = undefined;
            const used = quadrantIndices(pick.quadrants, pick.key, view.openings, &corners);
            cut.* = .{ .of = of, .indices = if (used.len > 0) createIndices(device, used) else null, .count = @intCast(used.len), .seen = self.frame };
        }
        cut.seen = self.frame;
        return cut;
    }

    /// A tile `choose` answered is drawn (or casts a shadow) this frame: have
    /// its vertices right before the frame's passes.
    pub fn need(self: *Field, allocator: Allocator, pick: Pick) !void {
        const chosen = &self.chosen;
        const place = self.placeOf(pick.key);
        const tile = &self.tiles.items[place];
        const blend = height_tiles.Blend.of(chosen.grid, chosen.eye, &chosen.reach, pick.key);
        const wanted = Written{ .blend = blend, .of = if (blend == .some) chosen.moving else chosen.still };
        if (tile.written) |written| if (std.meta.eql(written, wanted)) return;
        try self.writes.append(allocator, .{ .tile = place, .ground = chosen.ground });
        tile.written = wanted;
    }

    fn placeOf(self: *const Field, key: Key) u32 {
        return self.places.get(.{ .entity = self.chosen.view.entity, .map = self.chosen.view.id, .key = key }).?;
    }

    /// After a frame's last terrain, before its passes are submitted: write the
    /// vertices asked for, and let go of tiles nothing has wanted for long.
    pub fn finish(self: *Field, allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) void {
        if (self.writes.items.len > 0) {
            const pipeline = &self.pipeline.?;
            const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device, &.{ .nextInChain = null, .label = label("height_terrain") });
            const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("height_terrain"), .timestampWrites = null });
            wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline.handle);
            for (self.writes.items) |write| {
                const offset: u32 = @intCast(write.ground * frame_stride);
                wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, self.tiles.items[write.tile].group, 1, &offset);
                wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (tile_vertices * tile_vertices + 63) / 64, 1, 1);
            }
            wgpu.wgpuComputePassEncoderEnd(pass);
            wgpu.wgpuComputePassEncoderRelease(pass);
            if (submit.submitEncoderChecked(queue, encoder, "height_terrain")) {
                self.stats.written += self.writes.items.len;
            } else for (self.writes.items) |write| {
                // A GPU error dropped the pass: who draws one next has it written.
                self.tiles.items[write.tile].written = null;
            }
            self.writes.clearRetainingCapacity();
        }
        self.trim();
        while (self.lostCut()) |key| {
            var cut = self.cuts.fetchRemove(key).?.value;
            cut.release();
        }
        self.stats.cuts = self.cuts.count();
        self.stats.tiles = self.tiles.items.len;
        while (self.lostGround()) |entity| _ = self.grounds.remove(entity);
        _ = allocator;
    }

    /// What is left of a tile that was not drawn for a while.
    fn lostCut(self: *const Field) ?CutKey {
        var cuts = self.cuts.iterator();
        while (cuts.next()) |entry| if (entry.value_ptr.seen + 60 < self.frame) return entry.key_ptr.*;
        return null;
    }

    /// A terrain not drawn for a while starts again when it comes back.
    fn lostGround(self: *const Field) ?Entity {
        var grounds = self.grounds.iterator();
        while (grounds.next()) |entry| if (entry.value_ptr.seen + 60 < self.frame) return entry.key_ptr.*;
        return null;
    }

    fn room(self: *const Field) usize {
        const needed = @max(self.needed, self.needed_before);
        return if (needed == 0) 0 else @min(needed + spare_tiles, most_tiles);
    }

    fn trim(self: *Field) void {
        while (self.tiles.items.len > self.room()) {
            const place = self.longestUnseen() orelse return;
            self.forget(place);
            self.tiles.items[place].release();
            const last: u32 = @intCast(self.tiles.items.len - 1);
            _ = self.tiles.swapRemove(place);
            if (place != last) self.places.getPtr(self.tiles.items[place].owner).?.* = place;
        }
    }

    /// The tile unseen for longest, or null when this frame wants them all.
    fn longestUnseen(self: *const Field) ?u32 {
        var found: ?u32 = null;
        var oldest = self.frame;
        for (self.tiles.items, 0..) |*tile, index| {
            if (tile.seen >= oldest) continue;
            oldest = tile.seen;
            found = @intCast(index);
        }
        return found;
    }

    fn forget(self: *Field, place: u32) void {
        _ = self.places.remove(self.tiles.items[place].owner);
    }

    /// Put the samples of one tile on the GPU: false when there is no room.
    fn copy(self: *Field, allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, view: View, key: Key) !bool {
        try self.tiles.ensureUnusedCapacity(allocator, 1);
        try self.places.ensureUnusedCapacity(allocator, 1);
        const place: u32 = if (self.tiles.items.len < self.room()) fresh: {
            self.tiles.appendAssumeCapacity(self.create(device));
            break :fresh @intCast(self.tiles.items.len - 1);
        } else reused: {
            const oldest = self.longestUnseen() orelse return false;
            self.forget(oldest);
            break :reused oldest;
        };
        const tile = &self.tiles.items[place];
        tile.owner = .{ .entity = view.entity, .map = view.id, .key = key };
        tile.seen = self.frame;
        tile.written = null;
        self.places.putAssumeCapacity(tile.owner, place);

        var input: Input = undefined;
        input.fill(view.map, key);
        wgpu.wgpuQueueWriteBuffer(queue, tile.input, 0, &input, @sizeOf(Input));
        self.stats.copied += 1;
        return true;
    }

    fn create(self: *Field, device: wgpu.WGPUDevice) Tile {
        const pipeline = &self.pipeline.?;
        const vertices = createBuffer(device, "height tile vertices", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopySrc, vertex_bytes);
        const input = createBuffer(device, "height tile samples", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, input_bytes);
        return .{
            .owner = undefined,
            .vertices = vertices,
            .input = input,
            .group = pipeline.createBindGroup(&.{
                compute.bufferBindGroupEntry(0, self.frames, @sizeOf(FrameData)),
                compute.bufferBindGroupEntry(1, input, input_bytes),
                compute.bufferBindGroupEntry(2, vertices, vertex_bytes),
            }),
            .seen = self.frame,
        };
    }

    fn prepare(self: *Field, device: wgpu.WGPUDevice) void {
        if (self.pipeline != null) return;
        var frames = compute.uniformBufferEntry(0);
        frames.buffer.hasDynamicOffset = @intFromBool(true);
        self.pipeline = compute.ComputePipeline.init(device, "height_terrain", @embedFile("../shaders/height_terrain.wgsl"), "cs_main", &.{
            frames,
            compute.storageBufferEntry(1, true),
            compute.storageBufferEntry(2, false),
        });
        self.frames = createBuffer(device, "height terrain frames", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, most_grounds * frame_stride);
    }

    fn indicesOf(self: *Field, device: wgpu.WGPUDevice, quadrants: u4) wgpu.WGPUBuffer {
        const slot = &self.indices[quadrants];
        if (slot.* == null) {
            var corners: [4 * quadrant_indices]u32 = undefined;
            slot.* = createIndices(device, quadrantIndices(quadrants, undefined, &.{}, &corners));
        }
        return slot.*;
    }
};

const quadrant_indices: u32 = (height_map.tile_quads / 2) * (height_map.tile_quads / 2) * 6;

fn createIndices(device: wgpu.WGPUDevice, corners: []const u32) wgpu.WGPUBuffer {
    const size: u64 = @as(u64, corners.len) * @sizeOf(u32);
    const desc = wgpu.WGPUBufferDescriptor{
        .nextInChain = null,
        .label = label("height tile indices"),
        .usage = wgpu.WGPUBufferUsage_Index,
        .size = size,
        .mappedAtCreation = @intFromBool(true),
    };
    const buffer = wgpu.wgpuDeviceCreateBuffer(device, &desc);
    if (wgpu.wgpuBufferGetMappedRange(buffer, 0, @intCast(size))) |mapped| {
        @memcpy(@as([*]u8, @ptrCast(mapped))[0..@intCast(size)], std.mem.sliceAsBytes(corners));
    }
    wgpu.wgpuBufferUnmap(buffer);
    return buffer;
}

/// The triangles of a tile's quadrants, each quad cut from its -X -Z corner to
/// its +X +Z one: as the physics and `HeightMap.heightAt` cut it. Without those
/// `openings` take from the tile `key`, which is not read when there are none.
fn quadrantIndices(quadrants: u4, key: Key, openings: []const Opening, out: *[4 * quadrant_indices]u32) []u32 {
    const half = height_map.tile_quads / 2;
    var count: usize = 0;
    for (0..4) |quadrant| {
        if (quadrants & (@as(u4, 1) << @intCast(quadrant)) == 0) continue;
        for (0..half) |down| for (0..half) |right| {
            const column = (quadrant & 1) * half + right;
            const row = (quadrant >> 1) * half + down;
            const taken = for (openings) |opening| {
                if (opening.takesQuad(key.level, key.column * height_map.tile_quads + @as(u32, @intCast(column)), key.row * height_map.tile_quads + @as(u32, @intCast(row)))) break true;
            } else false;
            if (taken) continue;
            const near: u32 = @intCast(row * tile_vertices + column);
            const beside = near + 1;
            const below = near + tile_vertices;
            const far = below + 1;
            out[count..][0..6].* = .{ near, below, far, near, far, beside };
            count += 6;
        };
    }
    return out[0..count];
}

/// `Tile` in `height_terrain.wgsl`.
const Input = extern struct {
    place: [4]u32,
    samples: [window_words]u32,

    fn fill(self: *Input, map: *const HeightMap, key: Key) void {
        const stride = @as(u32, 1) << @intCast(key.level);
        const span = height_map.tile_quads << @intCast(key.level);
        self.place = .{ key.column * span, key.row * span, stride, key.level };
        self.samples[window_words - 1] = 0;
        const out = std.mem.bytesAsSlice(u16, std.mem.sliceAsBytes(&self.samples))[0 .. window * window];
        var columns: [window]u32 = undefined;
        for (&columns, 0..) |*column, index| column.* = held(self.place[0], index, stride, map.quads());
        for (0..window) |down| {
            const row = held(self.place[1], down, stride, map.quads());
            const line = map.samples[@as(usize, row) * map.side ..][0..map.side];
            for (columns, out[down * window ..][0..window]) |column, *sample| sample.* = line[column];
        }
        if (@import("builtin").cpu.arch.endian() == .big) for (&self.samples) |*word| {
            word.* = std.math.rotl(u32, word.*, 16);
        };
    }

    /// The sample `index` vertices into the window, held to the map.
    fn held(first: u32, index: usize, stride: u32, last: u32) u32 {
        const along = @as(i64, first) + (@as(i64, @intCast(index)) - 2) * stride;
        return @intCast(std.math.clamp(along, 0, last));
    }
};

/// The box of a tile's drawn quadrants, in the terrain's own space.
pub fn boxOf(map: *const HeightMap, scale: height_map.Scale, pick: Pick) culling.Box {
    const step = scale.step(map);
    const half = scale.size * 0.5;
    const unit = scale.unit();
    var box = culling.Box{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) };
    for (0..4) |quadrant| {
        if (pick.quadrants & (@as(u4, 1) << @intCast(quadrant)) == 0) continue;
        const right: u32 = @intCast(quadrant & 1);
        const down: u32 = @intCast(quadrant >> 1);
        const part = height_tiles.tile_vertices / 2;
        const low = height_tiles.sampleOf(map, pick.key, right * part, down * part);
        const high = height_tiles.sampleOf(map, pick.key, (right + 1) * part, (down + 1) * part);
        // The finer level's own tile is this quadrant; the finest has none.
        const range = if (pick.key.level == 0)
            map.range(0, pick.key.column, pick.key.row)
        else child: {
            const column = pick.key.column * @as(u32, 2) + right;
            const row = pick.key.row * @as(u32, 2) + down;
            const across = map.tilesAcross(pick.key.level - 1);
            break :child if (column < across and row < across) map.range(pick.key.level - 1, column, row) else continue;
        };
        box.min[0] = @min(box.min[0], @as(f32, @floatFromInt(low[0])) * step - half);
        box.min[1] = @min(box.min[1], @as(f32, @floatFromInt(range.low)) * unit);
        box.min[2] = @min(box.min[2], @as(f32, @floatFromInt(low[1])) * step - half);
        box.max[0] = @max(box.max[0], @as(f32, @floatFromInt(high[0])) * step - half);
        box.max[1] = @max(box.max[1], @as(f32, @floatFromInt(range.high)) * unit);
        box.max[2] = @max(box.max[2], @as(f32, @floatFromInt(high[1])) * step - half);
    }
    return box;
}

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

fn createBuffer(device: wgpu.WGPUDevice, text: []const u8, usage: wgpu.WGPUBufferUsage, size: u64) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{ .nextInChain = null, .label = label(text), .usage = usage, .size = size, .mappedAtCreation = @intFromBool(false) });
}
