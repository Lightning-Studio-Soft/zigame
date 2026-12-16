//! **Colliders out of the solid tiles of a `Tilemap`.**
//!
//! A tile map is the cheapest way to draw a level and the most tedious way to
//! collide with one: a hundred-cell floor is a hundred boxes, and a hundred
//! bodies is a hundred broad-phase entries for something a person thinks of as
//! one floor. So the solid cells are **merged into runs** first — greedily
//! along a row, then down while the runs line up — and each rectangle becomes
//! one static box.
//!
//! A 32 x 32 room with a solid border is 4 boxes here rather than 124, and a
//! solid 32 x 32 block is one.
//!
//! Which tiles are solid is the component's business (`Tilemap.solid`): every
//! filled cell, or a range of tile indices, or none at all. The merge is pure
//! arithmetic over the parsed grid, so it is tested without a physics engine,
//! a GPU or a file.
//!
//! **The map file is read the way the renderer reads it**
//! (`decode.decodeTilemap`: the same reader, the same parser, the same
//! 4096 x 4096 limit), so a map the renderer draws is a map the physics
//! collides with. Until 2026-09-26 the physics read with a 4 MB ceiling of its
//! own, and a 4096 x 4096 map with `solid` set got no colliders at all.
//! Memory stays bounded by the map: the grid, one byte per cell while it
//! merges, and at most `max_boxes` boxes.
const std = @import("std");
const tilemap_asset = @import("../assets/tilemap.zig");
const asset_path = @import("../assets/asset_path.zig");
const decode = @import("../assets/decode.zig");
const components = @import("../components/mod.zig");
const blocking_io = @import("../util/blocking_io.zig");
const log = @import("../util/log.zig").scoped(.physics);

pub const TileGrid = tilemap_asset.TileGrid;
pub const Tilemap = components.Tilemap;

/// Most boxes one tile map contributes. A map that needs more than this is
/// past what a static level should be paying for, and the rest are dropped with
/// one warning (naming the map and how many) rather than filling the broad
/// phase.
pub const max_boxes: usize = 512;

/// One merged rectangle of solid cells, in **cells**: `x, y` is its top-left
/// cell (row 0 is the file's first line) and `w, h` its size.
pub const Run = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
};

/// Whether a tile index is solid under `settings`.
pub fn isSolid(settings: Tilemap, tile: i32) bool {
    return switch (settings.solid) {
        .none => false,
        .filled => tile >= 0,
        .range => tile >= settings.solid_first and tile <= settings.solid_last,
    };
}

/// Merge the solid cells of `grid` into as few rectangles as the greedy pass
/// finds, writing them into `out` and answering how many. Deterministic: the
/// same grid always gives the same rectangles in the same order.
///
/// The algorithm is the obvious one and the right one here: walk the rows in
/// order taking the longest run of solid cells not already used, then grow that
/// run downwards while the row below matches it exactly. That is one box per
/// wall, floor and pillar of a hand-drawn level.
pub fn merge(
    settings: Tilemap,
    grid: *const TileGrid,
    used: []bool,
    out: []Run,
) usize {
    return mergeCounting(settings, grid, used, out).written;
}

/// What `mergeCounting` found: how many rectangles went into `out`, and how
/// many the grid makes in all (more than `written` when `out` was too short).
pub const MergeCount = struct { written: usize, found: usize };

/// `merge`, also counting the rectangles that did not fit in `out`.
pub fn mergeCounting(
    settings: Tilemap,
    grid: *const TileGrid,
    used: []bool,
    out: []Run,
) MergeCount {
    return mergeCountingPatched(settings, grid, null, used, out);
}

/// `mergeCounting` honoring optional runtime `TilePatch` overrides.
pub fn mergeCountingPatched(
    settings: Tilemap,
    grid: *const TileGrid,
    patch: ?*const tilemap_asset.TilePatch,
    used: []bool,
    out: []Run,
) MergeCount {
    // `used` starts as "nothing to merge here": every cell that is not solid,
    // with the patch laid over the grid once (cells + entries). Asking the
    // patch per cell scanned up to 512 entries each time, ~1.7 s in Debug
    // for a 1024² map (pre-release review, 2026-12).
    const cells = @as(usize, grid.width) * grid.height;
    for (grid.tiles[0..cells], used[0..cells]) |tile, *skip| skip.* = !isSolid(settings, tile);
    if (patch) |live| {
        // Last to first, so a cell named twice ends as `TilePatch.get` reads it.
        var entry_index: usize = @min(live.count, tilemap_asset.max_tile_patches);
        while (entry_index > 0) {
            entry_index -= 1;
            const entry = live.entries[entry_index];
            if (entry.col >= grid.width or entry.row >= grid.height) continue;
            used[@as(usize, entry.row) * grid.width + entry.col] = !isSolid(settings, entry.tile);
        }
    }
    var count: usize = 0;
    var found: usize = 0;
    var row: u32 = 0;
    while (row < grid.height) : (row += 1) {
        var col: u32 = 0;
        while (col < grid.width) {
            const index = @as(usize, row) * grid.width + col;
            if (used[index]) {
                col += 1;
                continue;
            }
            // The longest run of solid cells to the right.
            var width: u32 = 1;
            while (col + width < grid.width) : (width += 1) {
                const next = index + width;
                if (used[next]) break;
            }
            // ...grown downwards while every cell of the row below matches.
            var height: u32 = 1;
            while (row + height < grid.height) : (height += 1) {
                var matches = true;
                var span: u32 = 0;
                while (span < width) : (span += 1) {
                    const below = @as(usize, row + height) * grid.width + col + span;
                    if (used[below]) {
                        matches = false;
                        break;
                    }
                }
                if (!matches) break;
            }
            var mark_row: u32 = 0;
            while (mark_row < height) : (mark_row += 1) {
                var mark_col: u32 = 0;
                while (mark_col < width) : (mark_col += 1) {
                    used[@as(usize, row + mark_row) * grid.width + col + mark_col] = true;
                }
            }
            if (count < out.len) {
                out[count] = .{ .x = col, .y = row, .w = width, .h = height };
                count += 1;
            }
            found += 1;
            col += width;
        }
    }
    return .{ .written = count, .found = found };
}

/// A run as a box in the tile map's **local** space: the centre and the
/// half-extents, in metres.
///
/// The grid is laid out in the entity's local XY plane with cell (0, 0) at the
/// entity's origin and rows running **down** (−Y), which is how the renderer
/// draws it (`gpu/sprite_pipeline.zig`), so a collider lines up with what is on
/// screen without anyone lining anything up by hand.
pub const Box = struct {
    centre: [3]f32,
    half: [3]f32,
};

/// Turn a run into its box, given the map's cell size in metres and how thick
/// a solid cell should be in Z (a 2D level wants a slab thin enough not to
/// catch anything behind it, and thick enough that nothing tunnels through).
pub fn boxOf(run: Run, cell_w: f32, cell_h: f32, depth: f32) Box {
    const width = @as(f32, @floatFromInt(run.w)) * cell_w;
    const height = @as(f32, @floatFromInt(run.h)) * cell_h;
    return .{
        .centre = .{
            @as(f32, @floatFromInt(run.x)) * cell_w + width * 0.5,
            -(@as(f32, @floatFromInt(run.y)) * cell_h + height * 0.5),
            0,
        },
        .half = .{ width * 0.5, height * 0.5, @max(depth, 0.001) * 0.5 },
    };
}

// ─── The map files, loaded once ────────────────────────────────────────────

/// A per-world cache of parsed tile maps, keyed by path — the same shape (and
/// the same reasons) as `mesh_shapes.Cache`: a level with four tile maps parses
/// four files, however many frames it runs for, and a file that cannot be read
/// warns once and then says nothing.
pub const Cache = struct {
    allocator: std.mem.Allocator,
    root: []const u8 = "",
    /// How map files are read: the disk, unless a test hands in another.
    reader: decode.Reader = .disk,
    entries: std.StringHashMapUnmanaged(TileGrid) = .empty,
    failed: std.StringHashMapUnmanaged(void) = .empty,

    pub fn init(allocator: std.mem.Allocator) Cache {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Cache) void {
        var entries = self.entries.iterator();
        while (entries.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.entries.deinit(self.allocator);
        var failures = self.failed.keyIterator();
        while (failures.next()) |key| self.allocator.free(key.*);
        self.failed.deinit(self.allocator);
        if (self.root.len != 0) self.allocator.free(self.root);
    }

    /// Point the cache at a project. Copies the path.
    pub fn setRoot(self: *Cache, root: []const u8) void {
        if (self.root.len != 0) self.allocator.free(self.root);
        self.root = self.allocator.dupe(u8, root) catch "";
    }

    /// The grid for a project-relative map path, loading it the first time.
    pub fn get(self: *Cache, path: []const u8) ?*const TileGrid {
        if (path.len == 0 or self.root.len == 0) return null;
        if (self.entries.getPtr(path)) |found| return found;
        if (self.failed.contains(path)) return null;
        const grid = self.load(path) catch |err| {
            // `NotLoaded`: the reader said why, one line up.
            log.warn("tilemap \"{s}\" has no colliders ({s})", .{ path, if (err == error.NotLoaded) "it did not load" else @errorName(err) });
            const failed_key = self.allocator.dupe(u8, path) catch return null;
            self.failed.put(self.allocator, failed_key, {}) catch self.allocator.free(failed_key);
            return null;
        };
        const key = self.allocator.dupe(u8, path) catch {
            var owned = grid;
            owned.deinit(self.allocator);
            return null;
        };
        self.entries.put(self.allocator, key, grid) catch {
            self.allocator.free(key);
            var owned = grid;
            owned.deinit(self.allocator);
            return null;
        };
        return self.entries.getPtr(path);
    }

    fn load(self: *Cache, path: []const u8) !TileGrid {
        // A path a scene file wrote: it stays in the project or is not read.
        const full = (try asset_path.joinUnder(self.allocator, self.root, path)) orelse return error.PathEscapesProject;
        defer self.allocator.free(full);
        // The renderer's own reader and parser: the same limits, and the
        // same words in the log when the file is wrong.
        const source = decode.Source{ .io = blocking_io.io(), .reader = self.reader, .allocator = self.allocator };
        return decode.decodeTilemap(source, path, full) orelse error.NotLoaded;
    }
};

/// Largest map file the collider side will read: the asset cache's ceiling
/// (a 4096 x 4096 map of five-digit indices), because it is the same read.
pub const max_map_bytes: usize = decode.max_tilemap_bytes;

/// Everything one tile map's colliders depend on, in one number, so a body is
/// rebuilt when — and only when — the map or the rule changed.
pub fn signature(settings: Tilemap) u64 {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(settings.getMap());
    hasher.update(std.mem.asBytes(&settings.solid));
    hasher.update(std.mem.asBytes(&settings.solid_first));
    hasher.update(std.mem.asBytes(&settings.solid_last));
    hasher.update(std.mem.asBytes(&settings.solid_depth));
    hasher.update(std.mem.asBytes(&settings.cell_size));
    hasher.update(std.mem.asBytes(&settings.edit_revision));
    // Never 0: that is the "not a tile map" value in a body's signature.
    return hasher.final() | 1;
}

/// The boxes one tile map contributes, in its own local space. Answers how many
/// were written into `out`.
pub fn boxesOf(
    cache: *Cache,
    allocator: std.mem.Allocator,
    settings: Tilemap,
    out: []Box,
) usize {
    return boxesOfPatched(cache, allocator, settings, null, out);
}

/// `boxesOf` honoring optional runtime `TilePatch` overrides.
pub fn boxesOfPatched(
    cache: *Cache,
    allocator: std.mem.Allocator,
    settings: Tilemap,
    patch: ?*const tilemap_asset.TilePatch,
    out: []Box,
) usize {
    if (settings.solid == .none) return 0;
    const grid = cache.get(settings.getMap()) orelse return 0;
    const used = allocator.alloc(bool, grid.tiles.len) catch return 0;
    defer allocator.free(used);
    const runs = allocator.alloc(Run, max_boxes) catch return 0;
    defer allocator.free(runs);
    const merged = mergeCountingPatched(settings, grid, patch, used, runs);
    if (merged.found > merged.written) {
        log.warn("tilemap \"{s}\": {d} solid rectangles, only the first {d} collide (docs/PHYSICS.md -> \"Tile colliders\")", .{ settings.getMap(), merged.found, merged.written });
    }
    const count = merged.written;
    const cell_w = @max(settings.cell_size[0], 1e-4);
    const cell_h = @max(settings.cell_size[1], 1e-4);
    var written: usize = 0;
    for (runs[0..count]) |run| {
        if (written == out.len) break;
        out[written] = boxOf(run, cell_w, cell_h, settings.solid_depth);
        written += 1;
    }
    return written;
}

test "a solid block merges into one box, and a border into four" {
    const allocator = std.testing.allocator;
    var settings = Tilemap{};
    settings.solid = .filled;

    {
        var grid = try tilemap_asset.parse(allocator, "1,1,1\n1,1,1\n");
        defer grid.deinit(allocator);
        const used = try allocator.alloc(bool, grid.tiles.len);
        defer allocator.free(used);
        var runs: [max_boxes]Run = undefined;
        try std.testing.expectEqual(@as(usize, 1), merge(settings, &grid, used, &runs));
        try std.testing.expectEqual(Run{ .x = 0, .y = 0, .w = 3, .h = 2 }, runs[0]);
    }
    {
        // A hollow room: the top wall, the two sides and the bottom wall.
        var grid = try tilemap_asset.parse(allocator,
            \\1,1,1,1
            \\1,-1,-1,1
            \\1,-1,-1,1
            \\1,1,1,1
        );
        defer grid.deinit(allocator);
        const used = try allocator.alloc(bool, grid.tiles.len);
        defer allocator.free(used);
        var runs: [max_boxes]Run = undefined;
        const count = merge(settings, &grid, used, &runs);
        try std.testing.expectEqual(@as(usize, 4), count);
        // Every solid cell is covered exactly once.
        var covered: usize = 0;
        for (runs[0..count]) |run| covered += run.w * run.h;
        try std.testing.expectEqual(@as(usize, 12), covered);
    }
}

test "a range of tile indices is solid and the rest is not" {
    const allocator = std.testing.allocator;
    var settings = Tilemap{};
    settings.solid = .range;
    settings.solid_first = 4;
    settings.solid_last = 5;

    var grid = try tilemap_asset.parse(allocator, "4,5,9\n0,4,4\n");
    defer grid.deinit(allocator);
    const used = try allocator.alloc(bool, grid.tiles.len);
    defer allocator.free(used);
    var runs: [max_boxes]Run = undefined;
    const count = merge(settings, &grid, used, &runs);
    var covered: usize = 0;
    for (runs[0..count]) |run| covered += run.w * run.h;
    // Four solid cells: (0,0), (1,0), (1,1), (2,1). Tile 9 and tile 0 are not.
    try std.testing.expectEqual(@as(usize, 4), covered);
    try std.testing.expect(!isSolid(settings, 9));
    try std.testing.expect(isSolid(settings, 4));
}

test "solid: none means no colliders at all" {
    const allocator = std.testing.allocator;
    const settings = Tilemap{};
    try std.testing.expectEqual(components.TilemapSolid.none, settings.solid);
    var grid = try tilemap_asset.parse(allocator, "1,1\n1,1\n");
    defer grid.deinit(allocator);
    const used = try allocator.alloc(bool, grid.tiles.len);
    defer allocator.free(used);
    var runs: [max_boxes]Run = undefined;
    try std.testing.expectEqual(@as(usize, 0), merge(settings, &grid, used, &runs));
}

test "a run's box is centred on its cells, with rows running down" {
    const box = boxOf(.{ .x = 2, .y = 1, .w = 3, .h = 1 }, 1, 1, 1);
    // Three cells wide from x = 2, so the centre is at 3.5.
    try std.testing.expectEqual(@as(f32, 3.5), box.centre[0]);
    // Row 1 with rows running down: the centre is at −1.5.
    try std.testing.expectEqual(@as(f32, -1.5), box.centre[1]);
    try std.testing.expectEqual(@as(f32, 1.5), box.half[0]);
    try std.testing.expectEqual(@as(f32, 0.5), box.half[1]);
}

test {
    _ = @import("tile_colliders_tests.zig");
}
