//! 2D in the frame: sprites sorted for drawing, and tile maps — built whole, or
//! streamed by the chunks the camera sees past 256 x 256 cells (docs/RENDERING.md
//! -> "Streaming big tile maps"). Methods of `WorldRenderer`, re-declared there.

const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const gpu_types = @import("gpu_types.zig");
const asset_cache = @import("../assets/cache.zig");
const tilemap_asset = @import("../assets/tilemap.zig");
const texture_mod = @import("../assets/texture.zig");
const tilemap_chunks = @import("../assets/tilemap_chunks.zig");
const culling = @import("culling.zig");
const sprite_order = @import("sprite_order.zig");
const sprite_basis = @import("sprite_basis.zig");
const Vec = math.Vec;
const Texture = asset_cache.Texture;
const log = @import("../util/log.zig").scoped(.render);

const world_renderer = @import("world_renderer.zig");
const WorldRenderer = world_renderer.WorldRenderer;

/// One entry of the per-frame sprite/tile scratch list `collectSprites` sorts
/// before it ever touches the GPU instance buffer.
const SpriteEntry = struct {
    instance: gpu_types.SpriteInstance,
    /// `Sprite.layer` / `Tilemap.layer` — primary sort key.
    layer: i32,
    /// The instance's world-space Y — secondary sort key, so two sprites on
    /// the same layer still resolve an overlap deterministically.
    y: f32,
    bind_group: wgpu.WGPUBindGroup,

    fn lessThan(_: void, left: SpriteEntry, right: SpriteEntry) bool {
        if (left.layer != right.layer) return left.layer < right.layer;
        return left.y < right.y;
    }
};

/// Everything about one `Tilemap` entity that changes what its cells look
/// like. Equal signature (bit for bit) means the built entry list from the
/// previous frame is still exactly right, so `collectSprites` reuses it
/// instead of walking the grid again. `asset_generation` is
/// `AssetCache.generation`, which covers the two inputs that are files rather
/// than fields: the map's own contents and the tileset's pixel size.
const TilemapSignature = struct {
    asset_generation: u32,
    transform: Transform,
    grid_width: u32,
    grid_height: u32,
    tileset_width: u32,
    tileset_height: u32,
    columns: u32,
    tile_size: math.Vec,
    cell_size: math.Vec,
    layer: i32,
    filter: texture_mod.Filter,
    bind_group: usize,
    /// `SpriteLighting.lit` and the normal map's strength (baked into every
    /// cell's instance; docs/RENDERING.md → "2D lighting").
    lit: bool,
    normal_strength: f32,
    auto_tile: bool,
    auto_base: u32,
    edit_revision: u32,

    /// Field-by-field (`std.meta.eql` recurses into `Transform` and reduces
    /// the `@Vector` fields), never `std.mem.asBytes`: this struct mixes
    /// 4-byte scalars with 16-byte-aligned vectors, so it has padding, and
    /// padding in a struct literal is `undefined` — a byte compare would
    /// report "changed" on stack garbage and quietly rebuild every frame.
    /// Adding a field here needs no code change; forgetting to add one to the
    /// struct is the only way to break it.
    ///
    /// A NaN anywhere in the transform compares unequal to itself and so
    /// rebuilds every frame. That is the safe direction, and a NaN transform
    /// has bigger problems.
    pub fn eql(left: TilemapSignature, right: TilemapSignature) bool {
        return std.meta.eql(left, right);
    }
};

/// One tilemap entity's built, already-sorted entry list, kept across frames.
pub const TilemapBuild = struct {
    signature: TilemapSignature,
    /// Owned by the renderer's allocator (NOT the frame arena — it has to
    /// outlive the frame), sorted by `SpriteEntry.lessThan` at build time so
    /// the frame's own sort has nothing to do in the common single-tilemap
    /// scene.
    entries: []SpriteEntry,
    /// The last frame this entity was seen; builds not seen this frame are
    /// dropped (the entity lost its `Tilemap`, or the scene was replaced).
    seen: u64,
};

/// The cells a build covers: the whole grid, or one streamed chunk.
const TilemapRange = tilemap_chunks.Range;

/// Everything `buildTilemapEntries` reads, resolved once per entity per frame.
const TilemapBuildInputs = struct {
    tile_map: *const components.Tilemap,
    grid: *const asset_cache.TileGrid,
    patch: ?*const tilemap_asset.TilePatch = null,
    transform: *const Transform,
    tileset: *const Texture,
    columns: u32,
    bind_group: wgpu.WGPUBindGroup,
    entity: Entity,
    /// The tile map's `SpriteLighting` switches, baked into every cell.
    lit: bool = true,
    normal_strength: f32 = 0,
};

/// One BIG tilemap entity's streamed state (docs/RENDERING.md → "Streaming
/// big tile maps"): the chunks built so far, kept across frames until they
/// fall out of view and out of `tilemap_chunks.Options.max_resident_chunks`.
pub const StreamedTilemap = struct {
    /// What the kept chunks were built from; any change drops them all.
    signature: TilemapSignature,
    resident: tilemap_chunks.Resident(SpriteEntry),
    /// The last frame this entity was seen (see `TilemapBuild.seen`).
    seen: u64,
};

/// What the streamed tilemaps hold right now — the memory bound a test and
/// the perf numbers read (`WorldRenderer.tilemapStreamStats`).
pub const TilemapStreamStats = struct {
    /// Chunks kept built, across every streamed map.
    resident_chunks: usize = 0,
    /// Tile entries those chunks hold.
    resident_entries: usize = 0,
    /// Chunks built from scratch, ever.
    chunk_builds: u64 = 0,
};

/// How far ahead the sorted gather asks for an entry.
const gather_ahead = 16;

/// The world-space quad basis of a sprite or a tile (`sprite_basis.zig`).
const spriteWorldBasis = sprite_basis.fromTransform;

/// Append this entity's tile entries to the frame's list: a small map's
/// whole build, from the cache when nothing that shapes it changed since
/// the last frame and freshly built otherwise; a big map's visible chunks
/// (`appendStreamedTilemap`). Nothing when the tilemap cannot draw at all
/// (no tileset, no map, or either file failed to load — each warned once
/// — or either is still loading in the background).
///
/// `pruneTilemapBuilds` / `pruneTilemapStreams` drop what is kept for
/// entities that no longer have a `Tilemap`.
pub fn appendTilemap(
    self: *WorldRenderer,
    arena: std.mem.Allocator,
    world: *const World,
    entity: Entity,
    frustum: tilemap_chunks.Frustum,
    eye: Vec,
    out: *std.ArrayList(SpriteEntry),
) !void {
    const tile_map = world.getComponent(entity, components.Tilemap) orelse return;
    const tileset_path = tile_map.getTileset();
    if (tileset_path.len == 0) {
        if (!self.warned_unknown_tileset) {
            log.warn("entity {d}: Tilemap has no tileset", .{entity});
            self.warned_unknown_tileset = true;
        }
        return;
    }
    const tileset_texture = self.assets.texture(tileset_path) orelse {
        // Still loading in the background: nothing to draw yet, and
        // nothing wrong to say — but ask for the map too, so the two
        // files load side by side rather than one after the other.
        if (self.assets.isPending(tileset_path)) {
            if (tile_map.getMap().len > 0) _ = self.assets.tilemap(tile_map.getMap());
            return;
        }
        if (!self.warned_unknown_tileset) {
            log.warn("entity {d}: Tilemap tileset '{s}' failed to load", .{ entity, tileset_path });
            self.warned_unknown_tileset = true;
        }
        return;
    };
    const map_path = tile_map.getMap();
    if (map_path.len == 0) {
        if (!self.warned_unknown_map) {
            log.warn("entity {d}: Tilemap has no map", .{entity});
            self.warned_unknown_map = true;
        }
        return;
    }
    const grid = self.assets.tilemap(map_path) orelse {
        if (self.assets.isPending(map_path)) return;
        if (!self.warned_unknown_map) {
            log.warn("entity {d}: Tilemap map '{s}' failed to load", .{ entity, map_path });
            self.warned_unknown_map = true;
        }
        return;
    };

    const transform = self.world_matrices.transformOf(entity);
    const columns = @max(tile_map.columns, 1);
    const filter = self.spriteFilter(tile_map.filter, tile_map.getTileset());
    const lighting = self.spriteLighting(world, entity);
    const bind_group = self.assets.materialGroup(.{ .base_color = tileset_texture, .normal = lighting.normal_map }, filter);
    const signature = TilemapSignature{
        .asset_generation = self.assets.generation,
        .transform = transform,
        .grid_width = grid.width,
        .grid_height = grid.height,
        .tileset_width = tileset_texture.pictureSize()[0],
        .tileset_height = tileset_texture.pictureSize()[1],
        .columns = columns,
        .tile_size = tile_map.tile_size,
        .cell_size = tile_map.cell_size,
        .layer = tile_map.layer,
        .filter = filter,
        .bind_group = @intFromPtr(bind_group),
        .lit = lighting.lit,
        .normal_strength = lighting.strength,
        .auto_tile = tile_map.auto_tile,
        .auto_base = tile_map.auto_base,
        .edit_revision = tile_map.edit_revision,
    };

    const patch = world.getComponent(entity, tilemap_asset.TilePatch);
    const inputs = TilemapBuildInputs{ .tile_map = tile_map, .grid = grid, .patch = patch, .transform = &transform, .tileset = tileset_texture, .columns = columns, .bind_group = bind_group, .entity = entity, .lit = lighting.lit, .normal_strength = lighting.strength };
    if (tilemap_chunks.streams(grid.width, grid.height, self.tilemap_streaming)) {
        // One CELL along each of the map's axes, in the world: the same
        // basis `spriteWorldBasis` places every tile with.
        const right = transform.right() * math.splat3(transform.scale[0] * tile_map.cell_size[0]);
        const up = transform.up() * math.splat3(transform.scale[1] * tile_map.cell_size[1]);
        const placement = tilemap_chunks.Placement{
            .origin = .{ transform.position[0], transform.position[1], transform.position[2] },
            .axis_x = .{ right[0], right[1], right[2] },
            .axis_y = .{ up[0], up[1], up[2] },
            .grid_width = grid.width,
            .grid_height = grid.height,
        };
        return self.appendStreamedTilemap(arena, signature, placement, inputs, frustum, eye, out);
    }

    const slot = try self.tilemap_builds.getOrPut(self.allocator, entity);
    if (slot.found_existing) {
        slot.value_ptr.seen = self.frame_index;
        if (TilemapSignature.eql(slot.value_ptr.signature, signature)) return out.appendSlice(arena, slot.value_ptr.entries);
        self.allocator.free(slot.value_ptr.entries);
    }
    slot.value_ptr.* = .{ .signature = signature, .entries = &.{}, .seen = self.frame_index };

    const whole = TilemapRange{ .col0 = 0, .col1 = grid.width, .row0 = 0, .row1 = grid.height };
    const entries = self.buildTilemapEntries(inputs, whole) catch |err| {
        _ = self.tilemap_builds.remove(entity);
        return err;
    };
    slot.value_ptr.entries = entries;
    self.tilemap_builds_total +|= 1;
    try out.appendSlice(arena, entries);
}

/// A big map (docs/RENDERING.md → "Streaming big tile maps"): append the
/// entries of every chunk the camera's frustum touches, in ascending
/// chunk order (top to bottom, left to right — what keeps the frame's
/// stable sort putting tiles in the order a whole build would), building
/// the ones not kept yet; then drop the least recently seen beyond the
/// budget. Build and upload follow the view, never the map's size.
pub fn appendStreamedTilemap(
    self: *WorldRenderer,
    arena: std.mem.Allocator,
    signature: TilemapSignature,
    placement: tilemap_chunks.Placement,
    inputs: TilemapBuildInputs,
    frustum: tilemap_chunks.Frustum,
    eye: Vec,
    out: *std.ArrayList(SpriteEntry),
) !void {
    const slot = try self.tilemap_streams.getOrPut(self.allocator, inputs.entity);
    if (!slot.found_existing) {
        slot.value_ptr.* = .{ .signature = signature, .resident = .{}, .seen = self.frame_index };
    } else {
        slot.value_ptr.seen = self.frame_index;
        if (!TilemapSignature.eql(slot.value_ptr.signature, signature)) {
            slot.value_ptr.resident.clear(self.allocator);
            slot.value_ptr.signature = signature;
        }
    }
    const stream = slot.value_ptr;
    var visible: std.ArrayList(u32) = .empty;
    try tilemap_chunks.visibleChunks(arena, frustum, placement, &visible);
    const budget = @max(self.tilemap_streaming.max_resident_chunks, 1);
    const dropped = try tilemap_chunks.keepNearest(arena, placement, &visible, .{ eye[0], eye[1], eye[2] }, budget);
    if (dropped > 0 and !self.warned_stream_budget) {
        log.warn("entity {d}: the view shows more of the tile map than {d} chunks; the {d} farthest are not drawn", .{ inputs.entity, budget, dropped });
        self.warned_stream_budget = true;
    }
    for (visible.items) |id| {
        const chunk = stream.resident.get(id, self.frame_index) orelse blk: {
            const built = try self.buildTilemapEntries(inputs, tilemap_chunks.chunkRange(placement, id));
            try stream.resident.put(self.allocator, id, built, self.frame_index);
            break :blk built;
        };
        try out.appendSlice(arena, chunk);
    }
    stream.resident.evict(self.allocator, budget, self.frame_index);
}

/// What every streamed tilemap holds right now (the memory bound).
pub fn tilemapStreamStats(self: *const WorldRenderer) TilemapStreamStats {
    var stats = TilemapStreamStats{};
    var iter = self.tilemap_streams.valueIterator();
    while (iter.next()) |stream| {
        stats.resident_chunks += stream.resident.chunks.count();
        stats.resident_entries += stream.resident.entryCount();
        stats.chunk_builds += stream.resident.builds;
    }
    return stats;
}

/// Walk the cells of `range` (the whole grid, or one streamed chunk)
/// once: one `SpriteEntry` per non-empty, in-sheet cell, row by row, then
/// sorted so the frame's own sort has nothing left to do. A cell's entry
/// is the same bytes whichever range built it.
pub fn buildTilemapEntries(self: *WorldRenderer, inputs: TilemapBuildInputs, range: TilemapRange) ![]SpriteEntry {
    const tile_map = inputs.tile_map;
    const grid = inputs.grid;
    const transform = inputs.transform;
    const tileset_texture = inputs.tileset;
    const columns = inputs.columns;
    const bind_group = inputs.bind_group;
    const entity = inputs.entity;
    // Tiles are counted in the picture's own pixels.
    const sheet_width, const sheet_height = tileset_texture.pictureSize();
    const uv_scale = [2]f32{
        tile_map.tile_size[0] / @as(f32, @floatFromInt(sheet_width)),
        tile_map.tile_size[1] / @as(f32, @floatFromInt(sheet_height)),
    };
    const half_extent = [2]f32{ tile_map.cell_size[0] * 0.5, tile_map.cell_size[1] * 0.5 };
    // How many tiles the SHEET actually holds. `assets/tilemap.zig` caps
    // an index at `max_tile_index`, but only here is the real grid known,
    // so only here can "index 900 of a 64-tile sheet" be caught. Such a
    // cell is dropped (drawn as empty) rather than wrapped into whatever
    // tile the UV happens to land on.
    const sheet_rows: u32 = if (tile_map.tile_size[1] > 0)
        @intFromFloat(@max(1.0, @floor(@as(f32, @floatFromInt(sheet_height)) / tile_map.tile_size[1])))
    else
        1;
    const sheet_columns: u32 = if (tile_map.tile_size[0] > 0)
        @intFromFloat(@max(1.0, @floor(@as(f32, @floatFromInt(sheet_width)) / tile_map.tile_size[0])))
    else
        1;
    const sheet_tiles = @min(columns, sheet_columns) *| sheet_rows;

    var entries: std.ArrayList(SpriteEntry) = .empty;
    errdefer entries.deinit(self.allocator);
    try entries.ensureTotalCapacity(self.allocator, range.cellCount());
    // The runtime edits sorted once: asking `TilePatch.get` per cell scanned
    // up to 512 entries five times a cell (pre-release review, 2026-12).
    const patched = tilemap_asset.PatchLookup.init(inputs.patch);
    var row: u32 = range.row0;
    while (row < range.row1) : (row += 1) {
        var col: u32 = range.col0;
        while (col < range.col1) : (col += 1) {
            const raw_index = patched.tileAt(grid, col, row);
            if (raw_index < 0) continue;
            const tile_index: u32 = if (tile_map.auto_tile)
                patched.autoTileIndex(grid, col, row, tile_map.auto_base)
            else
                @intCast(raw_index);
            if (tile_index >= sheet_tiles) {
                if (!self.warned_tile_out_of_sheet) {
                    log.warn("entity {d}: tile index {d} is outside the {d}x{d}-tile sheet; the cell is drawn empty", .{ entity, tile_index, @min(columns, sheet_columns), sheet_rows });
                    self.warned_tile_out_of_sheet = true;
                }
                continue;
            }
            const tile_col = tile_index % columns;
            const tile_row = tile_index / columns;
            const uv_offset = [2]f32{
                @as(f32, @floatFromInt(tile_col)) * uv_scale[0],
                @as(f32, @floatFromInt(tile_row)) * uv_scale[1],
            };

            // Row 0 of the file is the map's topmost (highest local Y)
            // row (docs/PROJECT_FORMAT.md → "Assets"); column 0 is
            // local X = 0.
            const local_x = @as(f32, @floatFromInt(col)) * tile_map.cell_size[0];
            const local_y = @as(f32, @floatFromInt(grid.height - 1 - row)) * tile_map.cell_size[1];
            const local_center = [2]f32{ local_x + half_extent[0], local_y + half_extent[1] };
            const basis = spriteWorldBasis(transform, local_center, half_extent);

            try entries.append(self.allocator, .{
                .instance = gpu_types.SpriteInstance.init(basis.center, basis.right, basis.up, false, uv_offset, uv_scale, math.vec4(1, 1, 1, 1)).withLighting(inputs.lit, inputs.normal_strength),
                .layer = tile_map.layer,
                .y = basis.center[1],
                .bind_group = bind_group,
            });
        }
    }
    const built = try entries.toOwnedSlice(self.allocator);
    std.mem.sort(SpriteEntry, built, {}, SpriteEntry.lessThan);
    return built;
}

/// Drop every cached build not touched this frame (its entity lost its
/// `Tilemap`, was destroyed, or the whole scene was replaced).
pub fn pruneTilemapBuilds(self: *WorldRenderer) void {
    var stale: [16]Entity = undefined;
    while (true) {
        var count: usize = 0;
        var iter = self.tilemap_builds.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.seen == self.frame_index) continue;
            stale[count] = entry.key_ptr.*;
            count += 1;
            if (count == stale.len) break;
        }
        if (count == 0) return;
        for (stale[0..count]) |entity| {
            if (self.tilemap_builds.fetchRemove(entity)) |removed| self.allocator.free(removed.value.entries);
        }
    }
}

/// Drop every streamed map not touched this frame (its entity lost its
/// `Tilemap`, was destroyed, shrank below the threshold, or the scene
/// was replaced).
pub fn pruneTilemapStreams(self: *WorldRenderer) void {
    var stale: [16]Entity = undefined;
    while (true) {
        var count: usize = 0;
        var iter = self.tilemap_streams.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.seen == self.frame_index) continue;
            stale[count] = entry.key_ptr.*;
            count += 1;
            if (count == stale.len) break;
        }
        if (count == 0) return;
        for (stale[0..count]) |entity| {
            if (self.tilemap_streams.fetchRemove(entity)) |removed| {
                var resident = removed.value.resident;
                resident.deinit(self.allocator);
            }
        }
    }
}

/// Release every streamed map's chunks (renderer teardown).
pub fn dropTilemapStreams(self: *WorldRenderer) void {
    var iter = self.tilemap_streams.valueIterator();
    while (iter.next()) |stream| stream.resident.deinit(self.allocator);
    self.tilemap_streams.clearRetainingCapacity();
}

/// Release every cached build (renderer teardown).
pub fn dropTilemapBuilds(self: *WorldRenderer) void {
    var iter = self.tilemap_builds.iterator();
    while (iter.next()) |entry| self.allocator.free(entry.value_ptr.entries);
    self.tilemap_builds.clearRetainingCapacity();
}

/// Whether a world is a flat game's: sprites and tile maps before a camera that draws
/// nothing smaller for being far away, and nothing with a surface
/// (docs/RENDERING.md → "Render scale" → "A flat game").
pub fn isFlat(world: *const World, projection: math.Mat) bool {
    if (projection[3][3] < 0.5) return false;
    inline for (.{ components.MeshRenderer, components.Crowd, components.Terrain, components.Water, components.Planet }) |Solid| {
        if (world.entitiesWith(Solid).len > 0) return false;
    }
    return world.entitiesWith(components.Sprite).len > 0 or world.entitiesWith(components.Tilemap).len > 0;
}

/// Every `Sprite` and every non-empty `Tilemap` cell becomes one
/// `SpriteEntry`; the whole set is then sorted by `layer` then `y`
/// (docs/RENDERING.md → "Sprites and tilemaps": "higher layer wins on
/// overlap" — the pass never writes depth, so draw order alone decides)
/// and coalesced into contiguous same-texture runs, exactly the "sort a
/// small key, gather once" shape `collectParticles` already uses for its
/// own back-to-front sort.
pub fn collectSprites(self: *WorldRenderer, arena: std.mem.Allocator, world: *const World, frustum: tilemap_chunks.Frustum, eye: Vec) !void {
    const began = self.work.begin(world.entitiesWith(components.Sprite).len + world.entitiesWith(components.Tilemap).len != 0);
    defer self.work.end(.sprites, began);
    self.sprite_instances.clearRetainingCapacity();
    self.sprite_draws.clearRetainingCapacity();
    // Where each was on the last frame, on one that draws motion vectors.
    // A reflection probe draws them before the frame does, and is no last frame.
    const follows = self.velocity_frame and self.motion.keeps;
    if (!self.capturing) self.sprite_motion.begin(self.motion.kept);

    var entries: std.ArrayList(SpriteEntry) = .empty;
    const sprite_entities = world.entitiesWith(components.Sprite);
    try entries.ensureTotalCapacity(arena, sprite_entities.len);
    // What the previous sprite's picture resolved to: a run of sprites with
    // one texture asks the asset cache once, where each sprite made three
    // string-keyed lookups (2026-12-08).
    var resolved: ?struct {
        path: []const u8,
        filter: @TypeOf(@as(components.Sprite, undefined).filter),
        normal_map: ?*const Texture,
        group: wgpu.WGPUBindGroup,
    } = null;

    // The store's dense arrays side by side: no lookup per sprite.
    for (sprite_entities, world.componentsWith(components.Sprite)) |entity, *sprite| {
        // Off the world matrix: no decomposition per sprite.
        const world_matrix = self.world_matrices.worldOf(entity);

        const columns = @max(1.0, @round(sprite.frames[0]));
        const rows = @max(1.0, @round(sprite.frames[1]));
        const frame_f: f32 = @floatFromInt(sprite.frame);
        const cell_col = @mod(frame_f, columns);
        const cell_row = @floor(frame_f / columns);
        var uv_scale = [2]f32{ 1.0 / columns, 1.0 / rows };
        var uv_offset = [2]f32{ cell_col * uv_scale[0], cell_row * uv_scale[1] };
        if (sprite.flip_x) {
            uv_offset[0] += uv_scale[0];
            uv_scale[0] = -uv_scale[0];
        }
        if (sprite.flip_y) {
            uv_offset[1] += uv_scale[1];
            uv_scale[1] = -uv_scale[1];
        }

        const local_center = [2]f32{ (0.5 - sprite.pivot[0]) * sprite.size[0], (0.5 - sprite.pivot[1]) * sprite.size[1] };
        const half_extent = [2]f32{ sprite.size[0] * 0.5, sprite.size[1] * 0.5 };
        const basis = sprite_basis.fromMatrix(world_matrix, local_center, half_extent);
        const world_before = if (follows) self.previousWorld(entity, world_matrix) else world_matrix;
        // Out of view (docs/RENDERING.md → "Culling"). A billboard turns
        // to the camera in the shader, so it is bounded by its diagonal.
        if (self.cull_view) |view| {
            const box = if (sprite.billboard)
                culling.billboardBox(basis.center, math.length3(basis.right)[0], math.length3(basis.up)[0])
            else
                culling.quadBox(basis.center, basis.right, basis.up);
            if (!view.intersects(box) or self.occludedBox(box)) {
                self.cull_stats.sprites +|= 1;
                continue;
            }
        }

        const path = sprite.getTexture();
        // How it takes the 2D lights (docs/RENDERING.md → "2D lighting").
        const lighting = self.spriteLighting(world, entity);
        const bind_group = group: {
            if (resolved) |kept| {
                if (kept.filter == sprite.filter and kept.normal_map == lighting.normal_map and std.mem.eql(u8, kept.path, path)) break :group kept.group;
            }
            const texture = if (path.len > 0) self.assets.texture(path) else null;
            const maps = texture_mod.MaterialMaps{ .base_color = texture, .normal = lighting.normal_map };
            const group = self.assets.materialGroup(maps, self.spriteFilter(sprite.filter, path));
            resolved = .{ .path = path, .filter = sprite.filter, .normal_map = lighting.normal_map, .group = group };
            break :group group;
        };

        if (follows) try self.sprite_motion.sprite(self.allocator, entity, entries.items.len, &world_matrix, &world_before, local_center, half_extent, .{ .uv_rect = uv_offset ++ uv_scale, .picture = bind_group });
        entries.appendAssumeCapacity(.{
            .instance = gpu_types.SpriteInstance.init(basis.center, basis.right, basis.up, sprite.billboard, uv_offset, uv_scale, sprite.color).withLighting(lighting.lit, lighting.strength),
            .layer = sprite.layer,
            .y = basis.center[1],
            .bind_group = bind_group,
        });
    }

    for (world.entitiesWith(components.Tilemap)) |entity| {
        const first = entries.items.len;
        try self.appendTilemap(arena, world, entity, frustum, eye, &entries);
        if (!follows) continue;
        const now = self.world_matrices.worldOf(entity);
        const before = self.previousWorld(entity, now);
        try self.sprite_motion.tiles(self.allocator, first, entries.items.len - first, &now, &before);
    }
    self.pruneTilemapBuilds();
    self.pruneTilemapStreams();

    // A cached tilemap build is already sorted, so a scene that is one
    // tilemap (or any set that happens to concatenate in order) pays a
    // linear check instead of a sort. Otherwise the keys are sorted, not
    // the entries (`sprite_order.zig`): the same order a stable sort on
    // `SpriteEntry.lessThan` gives.
    const in_order = std.sort.isSorted(SpriteEntry, entries.items, {}, SpriteEntry.lessThan);
    var order: []const sprite_order.Keyed = &.{};
    if (!in_order) {
        const keyed = try arena.alloc(sprite_order.Keyed, entries.items.len);
        const scratch = try arena.alloc(sprite_order.Keyed, entries.items.len);
        for (entries.items, keyed, 0..) |entry, *item, index| item.* = .{ .key = sprite_order.key(entry.layer, entry.y), .index = @intCast(index) };
        order = sprite_order.sort(keyed, scratch);
    }

    try self.sprite_instances.ensureTotalCapacity(self.allocator, entries.items.len);
    var current_group: wgpu.WGPUBindGroup = null;
    for (0..entries.items.len) |position| {
        // Sorted, the entries are read in no order the cache can guess:
        // ask for one a few ahead (its 96 bytes span two lines).
        if (!in_order and position + gather_ahead < order.len) {
            const ahead: [*]const u8 = @ptrCast(&entries.items[order[position + gather_ahead].index]);
            @prefetch(ahead, .{});
            @prefetch(ahead + 64, .{});
        }
        const entry = &entries.items[if (in_order) position else order[position].index];
        if (self.sprite_draws.items.len == 0 or current_group != entry.bind_group) {
            try self.sprite_draws.append(self.allocator, .{
                .instance_offset = @intCast(self.sprite_instances.items.len),
                .instance_count = 0,
                .material_bind_group = entry.bind_group,
            });
            current_group = entry.bind_group;
        }
        self.sprite_draws.items[self.sprite_draws.items.len - 1].instance_count += 1;
        self.sprite_instances.appendAssumeCapacity(entry.instance);
    }
    if (!self.capturing) try self.sprite_motion.place(self.allocator, arena, self.sprite_instances.items, order);
}

/// Resolve `MeshRenderer.material`: empty → nothing (the mesh's own), a PNG
/// under `assets/` → white under that texture (the default grey while the
/// texture cannot load), anything else → `materialFor`.
/// The sampler a `Sprite`/`Tilemap` draw uses: its own field, or — when it
/// says `auto`, the default — the texture's import sidecar.
pub fn spriteFilter(self: *WorldRenderer, authored: anytype, texture_path: []const u8) texture_mod.Filter {
    return switch (authored) {
        .linear => .linear,
        .nearest => .nearest,
        .auto => if (texture_path.len > 0) self.assets.filterFor(texture_path) else .linear,
    };
}
