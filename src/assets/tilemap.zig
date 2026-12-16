//! The tile-index text format a `Tilemap.map` names (`docs/PROJECT_FORMAT.md`
//! → "Assets" has the authoritative copy): one row per line, top row first,
//! comma-separated tile indices into the sheet (0-based, row-major over the
//! sheet's own `columns`); `-1` marks an empty cell. Every non-blank line must
//! hold the same number of values — a ragged file is a parse error, not a
//! best-effort guess. Pure Zig, no C deps, so it stays in the fast `zig build
//! test` tier alongside `gltf.zig`; the GPU-side cache (`cache.zig`) reads a
//! file through this and hot-reloads it exactly like a texture.
//!
//! **Every number in the file is a number the file chose**, and the renderer
//! turns each one into geometry (one instanced quad per non-empty cell) and
//! into a UV offset it never range-checks. So the parser is where the limits
//! live, not the draw loop: a map may not exceed `max_dimension` cells on
//! either axis (`error.MapTooLarge`), and a tile index must be `-1` (empty) or
//! `0..max_tile_index` (`error.TileIndexOutOfRange` — never wrapped or
//! clamped into some other tile). Whether an in-range index actually exists in
//! the *sheet* depends on the tileset's pixel size, which only the renderer
//! knows; `gpu/world_renderer.zig` drops those cells and warns once.
const std = @import("std");

pub const ParseError = error{ EmptyMap, RaggedRow, InvalidTile, MapTooLarge, TileIndexOutOfRange, OutOfMemory };

/// Largest map this parser accepts, in cells, on either axis. 4096 x 4096 is
/// sixteen million cells: the renderer draws a map this big by streaming only
/// the chunks near the camera (`assets/tilemap_chunks.zig`, docs/RENDERING.md
/// → "Streaming big tile maps"), and the grid itself is 64 MB of indices. A
/// file bigger than this is a mistake or an attack, not a level.
pub const max_dimension: u32 = 4096;

/// Largest tile index a cell may name. A tileset is a PNG, so 65,535 tiles is
/// far past any real sheet; the cap exists so `index / columns` can never
/// produce a UV row that overflows a float or lands absurdly outside the sheet.
pub const max_tile_index: i32 = 65535;

/// Why a parse failed, in words, for the log line `cache.zig` writes.
pub const Diag = struct {
    buffer: [256]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.buffer, fmt, args) catch &self.buffer;
        self.len = text.len;
    }

    pub fn message(self: *const Diag) []const u8 {
        return self.buffer[0..self.len];
    }
};

/// A parsed grid: `width * height` tile indices, row-major, row 0 first (the
/// file's first non-blank line).
pub const TileGrid = struct {
    width: u32,
    height: u32,
    tiles: []i32,

    pub fn deinit(self: *TileGrid, allocator: std.mem.Allocator) void {
        allocator.free(self.tiles);
        self.* = undefined;
    }

    /// The tile index at `(col, row)`, or `-1` for "empty" — never a crash for
    /// an in-range read; callers stay in `0..width` / `0..height`.
    pub fn at(self: *const TileGrid, col: u32, row: u32) i32 {
        return self.tiles[@as(usize, row) * self.width + col];
    }
};

/// One runtime tile edit (`zigame.tilemap.set`). Plain POD bytes so it lives
/// in `World` as a hidden component and survives Play/Stop & rollback snapshots.
pub const TilePatchEntry = struct {
    col: u16 = 0,
    row: u16 = 0,
    tile: i32 = -1,
};

/// Maximum runtime tile overrides per `Tilemap` entity (plain POD, 4 KiB).
pub const max_tile_patches: usize = 512;

/// Hidden per-entity runtime tile overrides created lazily by `zigame.tilemap.set`.
pub const TilePatch = struct {
    entries: [max_tile_patches]TilePatchEntry = @splat(.{}),
    count: u16 = 0,

    /// Look up an overridden tile index at `(col, row)`, or null if unpatched.
    pub fn get(self: *const TilePatch, col: u32, row: u32) ?i32 {
        if (col > std.math.maxInt(u16) or row > std.math.maxInt(u16)) return null;
        const c: u16 = @intCast(col);
        const r: u16 = @intCast(row);
        for (self.entries[0..self.count]) |entry| {
            if (entry.col == c and entry.row == r) return entry.tile;
        }
        return null;
    }

    /// Record or update an override at `(col, row)`. Returns false if full.
    pub fn set(self: *TilePatch, col: u32, row: u32, tile: i32) bool {
        if (col > std.math.maxInt(u16) or row > std.math.maxInt(u16)) return false;
        const c: u16 = @intCast(col);
        const r: u16 = @intCast(row);
        for (self.entries[0..self.count]) |*entry| {
            if (entry.col == c and entry.row == r) {
                entry.tile = tile;
                return true;
            }
        }
        if (self.count >= max_tile_patches) return false;
        self.entries[self.count] = .{ .col = c, .row = r, .tile = tile };
        self.count += 1;
        return true;
    }
};

/// The key `PatchLookup` sorts by: row-major, like the grid.
fn cellKey(col: u16, row: u16) u32 {
    return (@as(u32, row) << 16) | col;
}

/// **`TilePatch.get` for a loop over many cells.** `get` scans every entry (up
/// to 512) on each call, so a loop over a 4096 x 4096 map through it made
/// billions of comparisons each time a path, a sprite mesh or a collider was
/// built (pre-release review, 2026-12). This sorts the entries once by cell
/// and finds one in nine steps. A cell named twice (only a stranger's bytes
/// do that; `set` updates in place) answers as `get` does: the first entry.
pub const PatchLookup = struct {
    keys: [max_tile_patches]u32 = undefined,
    tiles: [max_tile_patches]i32 = undefined,
    count: usize = 0,

    pub fn init(patch: ?*const TilePatch) PatchLookup {
        var self: PatchLookup = .{};
        const live = patch orelse return self;
        const Item = struct {
            key: u32,
            order: u16,
            tile: i32,
            fn less(_: void, a: @This(), b: @This()) bool {
                return a.key < b.key or (a.key == b.key and a.order < b.order);
            }
        };
        var items: [max_tile_patches]Item = undefined;
        const entries = live.entries[0..@min(live.count, max_tile_patches)];
        for (entries, items[0..entries.len], 0..) |entry, *item, order| {
            item.* = .{ .key = cellKey(entry.col, entry.row), .order = @intCast(order), .tile = entry.tile };
        }
        std.sort.pdq(Item, items[0..entries.len], {}, Item.less);
        for (items[0..entries.len]) |item| {
            if (self.count > 0 and self.keys[self.count - 1] == item.key) continue;
            self.keys[self.count] = item.key;
            self.tiles[self.count] = item.tile;
            self.count += 1;
        }
        return self;
    }

    /// The overridden tile index at `(col, row)`, or null if unpatched.
    pub fn get(self: *const PatchLookup, col: u32, row: u32) ?i32 {
        if (col > std.math.maxInt(u16) or row > std.math.maxInt(u16)) return null;
        const key = cellKey(@intCast(col), @intCast(row));
        var lo: usize = 0;
        var hi: usize = self.count;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.keys[mid] < key) lo = mid + 1 else hi = mid;
        }
        if (lo < self.count and self.keys[lo] == key) return self.tiles[lo];
        return null;
    }

    /// `tileAt` through the sorted patch.
    pub fn tileAt(self: *const PatchLookup, grid: *const TileGrid, col: u32, row: u32) i32 {
        return self.get(col, row) orelse grid.at(col, row);
    }

    /// `autoTileIndex` through the sorted patch.
    pub fn autoTileIndex(self: *const PatchLookup, grid: *const TileGrid, col: u32, row: u32, auto_base: u32) u32 {
        var mask: u32 = 0;
        if (row > 0 and self.tileAt(grid, col, row - 1) >= 0) mask |= 1;
        if (col + 1 < grid.width and self.tileAt(grid, col + 1, row) >= 0) mask |= 2;
        if (row + 1 < grid.height and self.tileAt(grid, col, row + 1) >= 0) mask |= 4;
        if (col > 0 and self.tileAt(grid, col - 1, row) >= 0) mask |= 8;
        return auto_base + mask;
    }
};

/// Effective tile index at `(col, row)`, checking runtime `patch` before `grid`.
pub fn tileAt(grid: *const TileGrid, patch: ?*const TilePatch, col: u32, row: u32) i32 {
    if (patch) |live| {
        if (live.get(col, row)) |overridden| return overridden;
    }
    return grid.at(col, row);
}

/// 4-bit cardinal auto-tile index (`auto_base + mask`) for a filled cell at
/// `(col, row)`: bit 0 = North (`row - 1`), bit 1 = East (`col + 1`),
/// bit 2 = South (`row + 1`), bit 3 = West (`col - 1`).
pub fn autoTileIndex(grid: *const TileGrid, patch: ?*const TilePatch, col: u32, row: u32, auto_base: u32) u32 {
    var mask: u32 = 0;
    if (row > 0 and tileAt(grid, patch, col, row - 1) >= 0) mask |= 1;
    if (col + 1 < grid.width and tileAt(grid, patch, col + 1, row) >= 0) mask |= 2;
    if (row + 1 < grid.height and tileAt(grid, patch, col, row + 1) >= 0) mask |= 4;
    if (col > 0 and tileAt(grid, patch, col - 1, row) >= 0) mask |= 8;
    return auto_base + mask;
}

/// Parse the text format. Caller owns the result (`TileGrid.deinit`). Blank
/// lines (after trimming surrounding whitespace and a trailing `\r`) are
/// skipped entirely — including in the middle of the file — so a trailing
/// newline from any editor never turns into a phantom empty row.
pub fn parse(allocator: std.mem.Allocator, text: []const u8) ParseError!TileGrid {
    var diag: Diag = .{};
    return parseDiag(allocator, text, &diag);
}

/// `parse` with the offending row/column/value written into `diag`.
pub fn parseDiag(allocator: std.mem.Allocator, text: []const u8, diag: *Diag) ParseError!TileGrid {
    var tiles: std.ArrayList(i32) = .empty;
    errdefer tiles.deinit(allocator);
    // One allocation for a big map instead of a doubling chain (a 4096 x 4096
    // grid is 64 MB; growing into it peaks at twice that). The estimate is
    // the separators, capped at the largest grid a file may hold.
    const separators = std.mem.count(u8, text, ",") + std.mem.count(u8, text, "\n") + 1;
    try tiles.ensureTotalCapacity(allocator, @min(separators, @as(usize, max_dimension) * max_dimension));
    var width: ?u32 = null;
    var height: u32 = 0;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;

        if (height == max_dimension) {
            diag.set("more than {d} rows (the limit)", .{max_dimension});
            return error.MapTooLarge;
        }
        var count: u32 = 0;
        var tokens = std.mem.splitScalar(u8, line, ',');
        while (tokens.next()) |raw_token| {
            const value = plainTile(raw_token) orelse checked: {
                const token = std.mem.trim(u8, raw_token, " \t");
                const parsed = std.fmt.parseInt(i32, token, 10) catch {
                    diag.set("row {d}, column {d}: '{s}' is not a whole number", .{ height, count, token });
                    return error.InvalidTile;
                };
                if (parsed < -1 or parsed > max_tile_index) {
                    diag.set("row {d}, column {d}: tile index {d} is outside -1..{d}", .{ height, count, parsed, max_tile_index });
                    return error.TileIndexOutOfRange;
                }
                break :checked parsed;
            };
            if (count == max_dimension) {
                diag.set("row {d}: more than {d} columns (the limit)", .{ height, max_dimension });
                return error.MapTooLarge;
            }
            try tiles.append(allocator, value);
            count += 1;
        }
        if (width) |expected| {
            if (count != expected) {
                diag.set("row {d} has {d} values, row 0 has {d}", .{ height, count, expected });
                return error.RaggedRow;
            }
        } else {
            width = count;
        }
        height += 1;
    }

    const grid_width = width orelse {
        diag.set("no rows: the file is empty or all blank", .{});
        return error.EmptyMap;
    };
    if (grid_width == 0) {
        diag.set("no columns in row 0", .{});
        return error.EmptyMap;
    }
    return .{ .width = grid_width, .height = height, .tiles = try tiles.toOwnedSlice(allocator) };
}

/// The value of a token that is exactly `-1` or one to five decimal digits
/// naming `0..max_tile_index` — what nearly every cell of a real map is — or
/// null, and `parseDiag` takes its general path (whitespace, a sign, an
/// underscore, anything out of range or not a number, each with its own
/// message). Only a shortcut: every token it answers is one `parseInt` and the
/// range check accept with the same value, so a grid never depends on it — it
/// is what makes a 4096 x 4096 map (16.7 million cells) parse several times
/// faster in Debug, where the renderer's loader and the physics both read it.
fn plainTile(token: []const u8) ?i32 {
    if (token.len == 2 and token[0] == '-' and token[1] == '1') return -1;
    if (token.len == 0 or token.len > 5) return null;
    var value: i32 = 0;
    for (token) |byte| {
        if (byte < '0' or byte > '9') return null;
        value = value * 10 + (byte - '0');
    }
    if (value > max_tile_index) return null;
    return value;
}

// ─── Auto-tiling, and what is solid ────────────────────────────────────────

/// How many tiles a bitmask layout takes: one per combination of the four
/// edge neighbours (north, east, south, west), in that bit order.
pub const auto_tile_count: u32 = 16;

/// Whether the cell at `(col, row)` holds a tile at all. Out of bounds is
/// **empty**, so a map's edge auto-tiles as an edge rather than as an interior.
pub fn filled(grid: *const TileGrid, col: i64, row: i64) bool {
    if (col < 0 or row < 0) return false;
    if (col >= grid.width or row >= grid.height) return false;
    return grid.at(@intCast(col), @intCast(row)) >= 0;
}

/// The 4-bit neighbour mask of a cell: bit 0 north, bit 1 east, bit 2 south,
/// bit 3 west, set when that neighbour is filled.
///
/// North is **row − 1**, because row 0 is the file's first line and the grid
/// is laid out top row first — the same convention the renderer draws with.
pub fn neighbourMask(grid: *const TileGrid, col: u32, row: u32) u4 {
    var mask: u4 = 0;
    const x: i64 = col;
    const y: i64 = row;
    if (filled(grid, x, y - 1)) mask |= 0b0001;
    if (filled(grid, x + 1, y)) mask |= 0b0010;
    if (filled(grid, x, y + 1)) mask |= 0b0100;
    if (filled(grid, x - 1, y)) mask |= 0b1000;
    return mask;
}

/// **Auto-tiling by bitmask**: rewrite every filled cell's index to
/// `base + mask`, so a map drawn as "wall or not" picks its own corners, edges
/// and ends out of a 16-tile block of the sheet.
///
/// It is a rewrite of the parsed grid, not of the file: the map a person edits
/// stays "1 means wall", and the sheet layout is the tileset's business. An
/// empty cell (`-1`) is left empty — auto-tiling decides which wall a wall is,
/// never whether there is one.
///
/// The neighbours are read from the grid BEFORE any of it is rewritten, so the
/// result does not depend on the order the cells are walked.
pub fn autoTile(allocator: std.mem.Allocator, grid: *TileGrid, base: u32) error{OutOfMemory}!void {
    if (grid.tiles.len == 0) return;
    const before = try allocator.dupe(i32, grid.tiles);
    defer allocator.free(before);
    const source = TileGrid{ .width = grid.width, .height = grid.height, .tiles = before };
    for (0..grid.height) |row| {
        for (0..grid.width) |col| {
            const index = row * grid.width + col;
            if (before[index] < 0) continue;
            const mask = neighbourMask(&source, @intCast(col), @intCast(row));
            grid.tiles[index] = @intCast(base + @as(u32, mask));
        }
    }
}

test "the neighbour mask reads the four edges, and off the map is empty" {
    const allocator = std.testing.allocator;
    var grid = try parse(allocator, "1,1,1\n1,1,-1\n-1,1,1\n");
    defer grid.deinit(allocator);
    // The middle cell has north, south and west; its east neighbour is a hole.
    try std.testing.expectEqual(@as(u4, 0b1101), neighbourMask(&grid, 1, 1));
    // The top-left has east and south only: north and west are off the map.
    try std.testing.expectEqual(@as(u4, 0b0110), neighbourMask(&grid, 0, 0));
    // The top-right has south (empty below-right) — west is filled, south is not.
    try std.testing.expectEqual(@as(u4, 0b1000), neighbourMask(&grid, 2, 0));
}

test "auto-tiling rewrites filled cells to base + mask and leaves holes alone" {
    const allocator = std.testing.allocator;
    var grid = try parse(allocator, "1,1\n1,-1\n");
    defer grid.deinit(allocator);
    try autoTile(allocator, &grid, 32);
    // (0,0): east and south filled -> 0b0110 = 6.
    try std.testing.expectEqual(@as(i32, 32 + 6), grid.at(0, 0));
    // (1,0): west filled -> 0b1000 = 8.
    try std.testing.expectEqual(@as(i32, 32 + 8), grid.at(1, 0));
    // (0,1): north filled -> 0b0001 = 1.
    try std.testing.expectEqual(@as(i32, 32 + 1), grid.at(0, 1));
    // ...and the hole is still a hole.
    try std.testing.expectEqual(@as(i32, -1), grid.at(1, 1));
}

test "auto-tiling reads the grid as it was, not as it is being rewritten" {
    const allocator = std.testing.allocator;
    var grid = try parse(allocator, "1,1,1\n");
    defer grid.deinit(allocator);
    try autoTile(allocator, &grid, 0);
    // Every cell's mask comes from the ORIGINAL fill, so the middle one still
    // sees both its neighbours even though the first was already rewritten.
    try std.testing.expectEqual(@as(i32, 0b0010), grid.at(0, 0));
    try std.testing.expectEqual(@as(i32, 0b1010), grid.at(1, 0));
    try std.testing.expectEqual(@as(i32, 0b1000), grid.at(2, 0));
}

test "TilePatch overrides tileAt and autoTileIndex updates cardinal neighbours" {
    const allocator = std.testing.allocator;
    var grid = try parse(allocator, "1,-1,1\n-1,1,-1\n");
    defer grid.deinit(allocator);
    var patch = TilePatch{};
    try std.testing.expectEqual(@as(i32, -1), tileAt(&grid, &patch, 1, 0));
    try std.testing.expectEqual(@as(u32, 16), autoTileIndex(&grid, &patch, 1, 1, 16));
    // Fill north neighbour (1, 0): center (1, 1) now sees North (bit 0 = 1).
    try std.testing.expect(patch.set(1, 0, 5));
    try std.testing.expectEqual(@as(i32, 5), tileAt(&grid, &patch, 1, 0));
    try std.testing.expectEqual(@as(u32, 16 + 1), autoTileIndex(&grid, &patch, 1, 1, 16));
    // (1, 0) itself sees East (bit 1 = 2), South (bit 2 = 4), West (bit 3 = 8) => 14.
    try std.testing.expectEqual(@as(u32, 16 + 14), autoTileIndex(&grid, &patch, 1, 0, 16));
}

test {
    _ = @import("tilemap_tests.zig");
}
