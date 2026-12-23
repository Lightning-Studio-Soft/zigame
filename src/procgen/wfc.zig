//! **Structures by rule: wave-function collapse over a tile set declared as
//! data** (docs/PROCGEN.md → "Structures by rule"). A `.wfc.json` file names
//! tiles — each a weight, four edge sockets (north, east, south, west) and the
//! pieces it is built from — the grid the solver fills, and where on a world
//! the structures may stand. The solver fills the grid so every pair of
//! neighbours agrees on the socket between them, choosing by weight with a
//! seeded generator; `structures.zig` stands the result on the planet.
//!
//! **Deterministic and bounded.** The solver is integers only: socket
//! ids, 64-bit sets of the variants a cell may still be, integer weights, a
//! SplitMix64 stream from the seed. The same file and seed give the same grid
//! on every machine and target. Every attempt collapses at most one cell per
//! step and propagation only ever removes possibilities, so an attempt ends;
//! a contradiction (a cell with nothing left) restarts on the next stretch of
//! the stream, and after `attempts` it is REPORTED — the cell, the attempts —
//! never a hang and never a silent gap.
//!
//! ```json
//! {"version": 1, "size": [7, 7], "tile_size": 3, "border": "open",
//!  "placement": {"count": 5, "biomes": [0, 1], "slope_max": 0.3},
//!  "tiles": [
//!    {"name": "ground", "weight": 6, "sockets": ["open", "open", "open", "open"]},
//!    {"name": "wall", "weight": 2, "rotations": true, "sockets": ["open", "wall", "open", "wall"],
//!     "pieces": [{"mesh": "cube", "material": "#8a8174", "offset": [0, 1.2, 0], "scale": [3, 2.4, 0.6]}]}
//!  ]}
//! ```
const std = @import("std");
const formats = @import("../project/formats.zig");

/// Tiles a set may declare.
pub const max_tiles: usize = 24;
/// Variants (tiles and their turned copies) the solver tracks: one bit each.
pub const max_variants: usize = 64;
/// Distinct socket names.
pub const max_sockets: usize = 16;
/// Pieces one tile is built from.
pub const max_pieces: usize = 6;
/// The largest grid side.
pub const max_side: u32 = 24;
/// Largest file the reader accepts.
pub const max_json_bytes: usize = 128 * 1024;
/// A tile's or socket's longest name.
pub const max_name_len: usize = 24;
/// A piece material's longest name (a `MeshRenderer.material` string).
pub const max_material_len: usize = 96;
/// Attempts before a contradiction is reported.
pub const default_attempts: u8 = 12;

/// The meshes a piece may be: the renderer's primitives.
pub const primitive_names = [_][]const u8{ "cube", "sphere", "plane", "cylinder", "cone", "torus" };

/// North, east, south, west: the order of `sockets`.
pub const Direction = enum(u2) {
    north = 0,
    east = 1,
    south = 2,
    west = 3,

    pub fn opposite(self: Direction) Direction {
        return @fromBackingInt(@intCast((@as(u3, @backingInt(self)) + 2) % 4));
    }
};

/// One part of a tile: a primitive with a material, placed in the tile's own
/// frame — x east, y up, z south — and turned with it.
pub const Piece = struct {
    mesh: u8 = 0,
    material: [max_material_len]u8 = @splat(0),
    material_len: u8 = 0,
    offset: [3]f32 = .{ 0, 0, 0 },
    scale: [3]f32 = .{ 1, 1, 1 },
    /// Quarter turns clockwise seen from above.
    turns: u2 = 0,

    pub fn meshName(self: *const Piece) []const u8 {
        return primitive_names[self.mesh];
    }

    pub fn materialName(self: *const Piece) []const u8 {
        return self.material[0..self.material_len];
    }
};

pub const Tile = struct {
    name: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    /// Relative weight × 1000 (an integer, so the choice is exact).
    weight: u32 = 1000,
    sockets: [4]u8 = .{ 0, 0, 0, 0 },
    rotations: bool = false,
    pieces: [max_pieces]Piece = @splat(.{}),
    piece_count: u8 = 0,

    pub fn getName(self: *const Tile) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// A tile as the solver places it: turned `turns` quarter turns clockwise.
pub const Variant = struct {
    tile: u8,
    turns: u2,
    sockets: [4]u8,
    weight: u32,
};

/// Where structures stand on a world (`structures.zig`).
pub const Placement = struct {
    /// How many structures a world gets (fewer when too few places fit).
    count: u32 = 4,
    /// Biome ids a structure may stand on, as bits (0: any).
    biomes: u16 = 0,
    /// Steepest ground (height change per metre across the site).
    slope_max: f32 = 0.35,
    /// Added to the world's seed, so another rule places elsewhere.
    seed_offset: i32 = 0,
};

/// Why a tile set could not be read, with the tile it happened in.
pub const Diag = struct {
    message: [192]u8 = @splat(0),
    message_len: u8 = 0,
    tile: [max_name_len]u8 = @splat(0),
    tile_len: u8 = 0,

    pub fn text(self: *const Diag) []const u8 {
        return self.message[0..self.message_len];
    }

    pub fn tileName(self: *const Diag) []const u8 {
        return self.tile[0..self.tile_len];
    }

    fn set(self: *Diag, tile: []const u8, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.message, fmt, args) catch self.message[0..];
        self.message_len = @intCast(written.len);
        const len = @min(tile.len, max_name_len);
        @memcpy(self.tile[0..len], tile[0..len]);
        self.tile_len = @intCast(len);
    }
};

pub const ParseError = error{ OutOfMemory, InvalidTileSet };

/// A parsed, validated tile set with its variants and adjacency.
pub const TileSet = struct {
    tiles: [max_tiles]Tile = undefined,
    tile_count: u8 = 0,
    variants: [max_variants]Variant = undefined,
    variant_count: u8 = 0,
    socket_names: [max_sockets][max_name_len]u8 = undefined,
    socket_lens: [max_sockets]u8 = @splat(0),
    socket_count: u8 = 0,
    /// For each direction and variant: the variants that may stand next to
    /// it on that side.
    compatible: [4][max_variants]u64 = @splat(@splat(0)),
    width: u32 = 5,
    height: u32 = 5,
    /// Metres along a tile's side.
    tile_size: f32 = 3,
    /// The socket every edge of the grid must show, or null for any.
    border: ?u8 = null,
    placement: Placement = .{},
    /// A hash of the file's text.
    signature: u64 = 0,

    pub fn parse(json: []const u8, scratch: std.mem.Allocator) ParseError!TileSet {
        var diag: Diag = .{};
        return parseDiagnosed(json, scratch, &diag);
    }

    /// Read and validate `json` (`scratch` holds the JSON tree while
    /// reading; the result owns nothing). On failure `diag` says why.
    pub fn parseDiagnosed(json: []const u8, scratch: std.mem.Allocator, diag: *Diag) ParseError!TileSet {
        if (json.len > max_json_bytes) {
            diag.set("", "the tile set file is {d} bytes; the most is {d}", .{ json.len, max_json_bytes });
            return error.InvalidTileSet;
        }
        var parsed = std.json.parseFromSlice(std.json.Value, scratch, json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                diag.set("", "not valid JSON ({s})", .{@errorName(err)});
                return error.InvalidTileSet;
            },
        };
        defer parsed.deinit();
        const document = formats.today(parsed.arena.allocator(), .tiles, parsed.value) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            var words: [256]u8 = undefined;
            return fail(diag, "", "{s}", .{formats.why(&words, .tiles, parsed.value, err)});
        };
        var set = TileSet{};
        try read(&set, document, diag);
        set.signature = std.hash.Wyhash.hash(0x0057_FC00_0027, json);
        return set;
    }

    pub fn allVariants(self: *const TileSet) u64 {
        if (self.variant_count == 64) return std.math.maxInt(u64);
        return (@as(u64, 1) << @intCast(self.variant_count)) - 1;
    }

    pub fn socketName(self: *const TileSet, id: u8) []const u8 {
        return self.socket_names[id][0..self.socket_lens[id]];
    }

    /// The tile a variant is.
    pub fn tileOf(self: *const TileSet, variant: u8) *const Tile {
        return &self.tiles[self.variants[variant].tile];
    }

    /// Why a variant can never be placed: a side no variant fits. The
    /// first such side, or null (what `check` warns about).
    pub fn deadSide(self: *const TileSet, variant: u8) ?Direction {
        for (0..4) |side| {
            if (self.compatible[side][variant] == 0) {
                const direction: Direction = @fromBackingInt(@intCast(side));
                // A side on the border socket may face the edge of the grid.
                if (self.border) |border| {
                    if (self.variants[variant].sockets[side] == border) continue;
                }
                return direction;
            }
        }
        return null;
    }
};

// ─── The solver ────────────────────────────────────────────────────────────

/// A filled grid: the variant in every cell, row by row (row 0 is north).
pub const Layout = struct {
    width: u32,
    height: u32,
    cells: [max_side * max_side]u8 = @splat(0),
    /// Attempts it took (1 when the first one filled it).
    attempts: u8 = 1,

    pub fn at(self: *const Layout, column: u32, row: u32) u8 {
        return self.cells[row * self.width + column];
    }

    pub fn digest(self: *const Layout) u64 {
        var hasher: std.hash.Wyhash = .init(0x1A70_0000_0027);
        hasher.update(std.mem.asBytes(&self.width));
        hasher.update(std.mem.asBytes(&self.height));
        hasher.update(self.cells[0 .. self.width * self.height]);
        return hasher.final();
    }
};

/// Where the last attempt ran out of possibilities.
pub const Contradiction = struct {
    column: u32 = 0,
    row: u32 = 0,
    attempts: u8 = 0,
};

pub const SolveError = error{Contradiction};

/// SplitMix64: one integer stream from a seed, the same on every target.
pub const Stream = struct {
    state: u64,

    pub fn init(seed: u64) Stream {
        return .{ .state = seed };
    }

    pub fn next(self: *Stream) u64 {
        self.state +%= 0x9E37_79B9_7F4A_7C15;
        var value = self.state;
        value = (value ^ (value >> 30)) *% 0xBF58_476D_1CE4_E5B9;
        value = (value ^ (value >> 27)) *% 0x94D0_49BB_1331_11EB;
        return value ^ (value >> 31);
    }

    /// A number below `bound` (bound > 0).
    pub fn below(self: *Stream, bound: u64) u64 {
        return self.next() % bound;
    }
};

/// **Fill the tile set's grid from `seed`.** On `error.Contradiction` after
/// `attempts` tries, `report` (when given) names the cell the last attempt
/// died at.
pub fn solve(set: *const TileSet, seed: u64, attempts: u8, out: *Layout, report: ?*Contradiction) SolveError!void {
    var stream = Stream.init(seed);
    const cells = set.width * set.height;
    var possible: [max_side * max_side]u64 = undefined;
    var last: Contradiction = .{};
    var attempt: u8 = 0;
    while (attempt < @max(attempts, 1)) : (attempt += 1) {
        if (attemptOnce(set, &stream, possible[0..cells], &last)) {
            out.* = .{ .width = set.width, .height = set.height, .attempts = attempt + 1 };
            for (possible[0..cells], 0..) |bits, index| out.cells[index] = @intCast(@ctz(bits));
            return;
        }
    }
    last.attempts = @max(attempts, 1);
    if (report) |where| where.* = last;
    return error.Contradiction;
}

/// One attempt: true when every cell ended with exactly one variant.
fn attemptOnce(set: *const TileSet, stream: *Stream, possible: []u64, last: *Contradiction) bool {
    const all = set.allVariants();
    @memset(possible, all);
    var stack: [max_side * max_side]u16 = undefined;
    var stack_len: usize = 0;
    // The border: an edge cell shows the border socket outward.
    for (0..set.height) |row| {
        for (0..set.width) |column| {
            var allowed = all;
            if (set.border) |border| {
                if (row == 0) allowed &= socketMask(set, .north, border);
                if (row == set.height - 1) allowed &= socketMask(set, .south, border);
                if (column == 0) allowed &= socketMask(set, .west, border);
                if (column == set.width - 1) allowed &= socketMask(set, .east, border);
            }
            const index = row * set.width + column;
            possible[index] = allowed;
            if (allowed == 0) {
                last.* = .{ .column = @intCast(column), .row = @intCast(row) };
                return false;
            }
            // Every cell starts on the stack: a set whose variants cannot
            // stand beside each other at all is found before any choice
            // (one variant everywhere is "decided" from the start).
            stack[stack_len] = @intCast(index);
            stack_len += 1;
        }
    }
    if (!propagate(set, possible, &stack, &stack_len, last)) return false;
    while (true) {
        // The undecided cell with the fewest options; a tie is broken by
        // the stream, so a structure does not always grow from a corner.
        var fewest: u32 = std.math.maxInt(u32);
        var ties: u32 = 0;
        for (possible) |bits| {
            const count: u32 = @popCount(bits);
            if (count <= 1) continue;
            if (count < fewest) {
                fewest = count;
                ties = 1;
            } else if (count == fewest) {
                ties += 1;
            }
        }
        if (ties == 0) return true;
        var pick = stream.below(ties);
        var chosen: usize = 0;
        for (possible, 0..) |bits, index| {
            if (@popCount(bits) != fewest) continue;
            if (pick == 0) {
                chosen = index;
                break;
            }
            pick -= 1;
        }
        // A variant by weight.
        var total: u64 = 0;
        var remaining = possible[chosen];
        while (remaining != 0) : (remaining &= remaining - 1) total += set.variants[@ctz(remaining)].weight;
        var variant: u8 = @intCast(@ctz(possible[chosen]));
        if (total > 0) {
            var ticket = stream.below(total);
            remaining = possible[chosen];
            while (remaining != 0) : (remaining &= remaining - 1) {
                const candidate: u8 = @intCast(@ctz(remaining));
                const weight = set.variants[candidate].weight;
                if (ticket < weight) {
                    variant = candidate;
                    break;
                }
                ticket -= weight;
            }
        }
        possible[chosen] = @as(u64, 1) << @intCast(variant);
        stack[0] = @intCast(chosen);
        stack_len = 1;
        if (!propagate(set, possible, &stack, &stack_len, last)) return false;
    }
}

/// The variants whose `side` shows `socket`.
fn socketMask(set: *const TileSet, side: Direction, socket: u8) u64 {
    var mask: u64 = 0;
    for (set.variants[0..set.variant_count], 0..) |variant, index| {
        if (variant.sockets[@backingInt(side)] == socket) mask |= @as(u64, 1) << @intCast(index);
    }
    return mask;
}

/// Arc consistency from the cells on `stack`: a neighbour keeps only the
/// variants some remaining variant here allows on that side. False on a
/// cell left with nothing.
fn propagate(set: *const TileSet, possible: []u64, stack: *[max_side * max_side]u16, stack_len: *usize, last: *Contradiction) bool {
    var on_stack: [max_side * max_side]bool = @splat(false);
    for (stack[0..stack_len.*]) |index| on_stack[index] = true;
    while (stack_len.* > 0) {
        stack_len.* -= 1;
        const index: u32 = stack[stack_len.*];
        on_stack[index] = false;
        const column = index % set.width;
        const row = index / set.width;
        for (0..4) |side| {
            const neighbour = neighbourOf(set, column, row, @fromBackingInt(@intCast(side))) orelse continue;
            var allowed: u64 = 0;
            var remaining = possible[index];
            while (remaining != 0) : (remaining &= remaining - 1) allowed |= set.compatible[side][@ctz(remaining)];
            const narrowed = possible[neighbour] & allowed;
            if (narrowed == possible[neighbour]) continue;
            possible[neighbour] = narrowed;
            if (narrowed == 0) {
                last.* = .{ .column = neighbour % set.width, .row = neighbour / set.width };
                return false;
            }
            if (!on_stack[neighbour]) {
                stack[stack_len.*] = @intCast(neighbour);
                stack_len.* += 1;
                on_stack[neighbour] = true;
            }
        }
    }
    return true;
}

fn neighbourOf(set: *const TileSet, column: u32, row: u32, side: Direction) ?u32 {
    return switch (side) {
        .north => if (row == 0) null else (row - 1) * set.width + column,
        .south => if (row + 1 >= set.height) null else (row + 1) * set.width + column,
        .west => if (column == 0) null else row * set.width + column - 1,
        .east => if (column + 1 >= set.width) null else row * set.width + column + 1,
    };
}

// ─── The reader ────────────────────────────────────────────────────────────

fn read(set: *TileSet, root: std.json.Value, diag: *Diag) ParseError!void {
    const object = switch (root) {
        .object => |map| map,
        else => return fail(diag, "", "the tile set must be a JSON object", .{}),
    };
    var keys = object.iterator();
    while (keys.next()) |entry| {
        const allowed = [_][]const u8{ "version", "size", "tile_size", "border", "placement", "tiles", "comment" };
        if (!inList(&allowed, entry.key_ptr.*)) return fail(diag, "", "a tile set has no \"{s}\" (version, size, tile_size, border, placement, tiles)", .{entry.key_ptr.*});
    }
    if (object.get("size")) |size| {
        const pair = try numbers(diag, "", "size", size, 2);
        for (pair) |side| {
            if (side < 1 or side > @as(f32, @floatFromInt(max_side)) or side != @floor(side)) return fail(diag, "", "\"size\" is [columns, rows], each a whole number from 1 to {d}", .{max_side});
        }
        set.width = @intFromFloat(pair[0]);
        set.height = @intFromFloat(pair[1]);
    }
    if (object.get("tile_size")) |size| set.tile_size = try number(diag, "", "tile_size", size, 0.1, 100);

    const tiles_value = object.get("tiles") orelse return fail(diag, "", "the tile set has no \"tiles\" list", .{});
    const list = switch (tiles_value) {
        .array => |array| array.items,
        else => return fail(diag, "", "\"tiles\" must be a list of tile objects", .{}),
    };
    if (list.len == 0) return fail(diag, "", "the tile set has no tiles", .{});
    if (list.len > max_tiles) return fail(diag, "", "the tile set has {d} tiles; the most is {d}", .{ list.len, max_tiles });
    var any_weight = false;
    for (list, 0..) |value, index| {
        const tile_object = switch (value) {
            .object => |map| map,
            else => return fail(diag, "", "tiles[{d}] is not an object", .{index}),
        };
        var tile = Tile{};
        const name = switch (tile_object.get("name") orelse return fail(diag, "", "tiles[{d}] has no \"name\"", .{index})) {
            .string => |text| text,
            else => return fail(diag, "", "tiles[{d}].name must be a string", .{index}),
        };
        if (name.len == 0 or name.len > max_name_len) return fail(diag, name, "a tile name is 1 to {d} characters", .{max_name_len});
        for (set.tiles[0..set.tile_count]) |*seen| {
            if (std.mem.eql(u8, seen.getName(), name)) return fail(diag, name, "two tiles are called \"{s}\"", .{name});
        }
        @memcpy(tile.name[0..name.len], name);
        tile.name_len = @intCast(name.len);
        var tile_keys = tile_object.iterator();
        while (tile_keys.next()) |entry| {
            const allowed = [_][]const u8{ "name", "weight", "sockets", "rotations", "pieces", "comment" };
            if (!inList(&allowed, entry.key_ptr.*)) return fail(diag, name, "a tile has no \"{s}\" (name, weight, sockets, rotations, pieces)", .{entry.key_ptr.*});
        }
        if (tile_object.get("weight")) |weight| {
            const value_weight = try number(diag, name, "weight", weight, 0, 1000);
            tile.weight = @intFromFloat(@round(value_weight * 1000));
        }
        if (tile.weight > 0) any_weight = true;
        const sockets_value = tile_object.get("sockets") orelse return fail(diag, name, "a tile needs \"sockets\": four names, north, east, south, west", .{});
        const sockets = switch (sockets_value) {
            .array => |array| array.items,
            else => return fail(diag, name, "\"sockets\" must be four names, north, east, south, west", .{}),
        };
        if (sockets.len != 4) return fail(diag, name, "\"sockets\" lists {d} names; a tile has four sides, north, east, south, west", .{sockets.len});
        for (sockets, 0..) |socket, side| {
            const socket_name = switch (socket) {
                .string => |text| text,
                else => return fail(diag, name, "sockets[{d}] must be a name", .{side}),
            };
            tile.sockets[side] = try socketId(set, diag, name, socket_name);
        }
        if (tile_object.get("rotations")) |rotations| {
            tile.rotations = switch (rotations) {
                .bool => |flag| flag,
                else => return fail(diag, name, "\"rotations\" must be true or false", .{}),
            };
        }
        if (tile_object.get("pieces")) |pieces_value| {
            const pieces = switch (pieces_value) {
                .array => |array| array.items,
                else => return fail(diag, name, "\"pieces\" must be a list of piece objects", .{}),
            };
            if (pieces.len > max_pieces) return fail(diag, name, "a tile has {d} pieces; the most is {d}", .{ pieces.len, max_pieces });
            for (pieces, 0..) |piece_value, piece_index| {
                tile.pieces[piece_index] = try readPiece(diag, name, piece_value, piece_index);
            }
            tile.piece_count = @intCast(pieces.len);
        }
        set.tiles[set.tile_count] = tile;
        set.tile_count += 1;
    }
    if (!any_weight) return fail(diag, "", "every tile has weight 0: nothing could be placed", .{});
    if (object.get("border")) |border| {
        const border_name = switch (border) {
            .string => |text| text,
            .null => null,
            else => return fail(diag, "", "\"border\" must be a socket name", .{}),
        };
        if (border_name) |text| {
            set.border = findSocket(set, text) orelse return fail(diag, "", "\"border\" is \"{s}\", which no tile's side shows", .{text});
        }
    }
    if (object.get("placement")) |placement| set.placement = try readPlacement(diag, placement);
    try buildVariants(set, diag);
}

fn readPiece(diag: *Diag, tile: []const u8, value: std.json.Value, index: usize) ParseError!Piece {
    const object = switch (value) {
        .object => |map| map,
        else => return fail(diag, tile, "pieces[{d}] is not an object", .{index}),
    };
    var keys = object.iterator();
    while (keys.next()) |entry| {
        const allowed = [_][]const u8{ "mesh", "material", "offset", "scale", "turns", "comment" };
        if (!inList(&allowed, entry.key_ptr.*)) return fail(diag, tile, "pieces[{d}] has no \"{s}\" (mesh, material, offset, scale, turns)", .{ index, entry.key_ptr.* });
    }
    var piece = Piece{};
    const mesh = switch (object.get("mesh") orelse return fail(diag, tile, "pieces[{d}] needs a \"mesh\" (cube, sphere, plane, cylinder, cone, torus)", .{index})) {
        .string => |text| text,
        else => return fail(diag, tile, "pieces[{d}].mesh must be a name", .{index}),
    };
    piece.mesh = for (primitive_names, 0..) |known, position| {
        if (std.mem.eql(u8, known, mesh)) break @intCast(position);
    } else return fail(diag, tile, "pieces[{d}].mesh is \"{s}\"; a piece is a cube, sphere, plane, cylinder, cone or torus", .{ index, mesh });
    if (object.get("material")) |material| {
        const text = switch (material) {
            .string => |string| string,
            else => return fail(diag, tile, "pieces[{d}].material must be a material name", .{index}),
        };
        if (text.len >= max_material_len) return fail(diag, tile, "pieces[{d}].material is longer than {d} bytes", .{ index, max_material_len - 1 });
        @memcpy(piece.material[0..text.len], text);
        piece.material_len = @intCast(text.len);
    }
    if (object.get("offset")) |offset| piece.offset = try numbers(diag, tile, "offset", offset, 3);
    if (object.get("scale")) |scale| {
        piece.scale = try numbers(diag, tile, "scale", scale, 3);
        for (piece.scale) |axis| {
            if (!(axis > 0) or axis > 1000) return fail(diag, tile, "pieces[{d}].scale must be above 0 and at most 1000 on every axis", .{index});
        }
    }
    for (piece.offset) |axis| {
        if (@abs(axis) > 1000) return fail(diag, tile, "pieces[{d}].offset is more than 1000 m", .{index});
    }
    if (object.get("turns")) |turns| piece.turns = @intFromFloat(try number(diag, tile, "turns", turns, 0, 3));
    return piece;
}

fn readPlacement(diag: *Diag, value: std.json.Value) ParseError!Placement {
    const object = switch (value) {
        .object => |map| map,
        else => return fail(diag, "", "\"placement\" must be an object", .{}),
    };
    var keys = object.iterator();
    while (keys.next()) |entry| {
        const allowed = [_][]const u8{ "count", "biomes", "slope_max", "seed_offset", "comment" };
        if (!inList(&allowed, entry.key_ptr.*)) return fail(diag, "", "\"placement\" has no \"{s}\" (count, biomes, slope_max, seed_offset)", .{entry.key_ptr.*});
    }
    var placement = Placement{};
    if (object.get("count")) |count| placement.count = @intFromFloat(try number(diag, "", "count", count, 0, 64));
    if (object.get("slope_max")) |slope| placement.slope_max = try number(diag, "", "slope_max", slope, 0, 10);
    if (object.get("seed_offset")) |offset| placement.seed_offset = @intFromFloat(try number(diag, "", "seed_offset", offset, -1e9, 1e9));
    if (object.get("biomes")) |biomes| {
        const items = switch (biomes) {
            .array => |array| array.items,
            else => return fail(diag, "", "\"biomes\" must be a list of biome ids (0 to 15)", .{}),
        };
        for (items) |item| {
            const id = try number(diag, "", "biomes", item, 0, 15);
            placement.biomes |= @as(u16, 1) << @intFromFloat(id);
        }
    }
    return placement;
}

/// Every tile, and with `rotations` its distinct turned copies, as a
/// variant; then which variant may stand beside which.
fn buildVariants(set: *TileSet, diag: *Diag) ParseError!void {
    for (set.tiles[0..set.tile_count], 0..) |*tile, tile_index| {
        if (tile.weight == 0) continue;
        var copies: [4][4]u8 = undefined;
        var copy_count: usize = 0;
        const turns_max: u3 = if (tile.rotations) 4 else 1;
        var turns: u3 = 0;
        while (turns < turns_max) : (turns += 1) {
            var sockets: [4]u8 = undefined;
            // A clockwise quarter turn: what faced west now faces north.
            for (0..4) |side| sockets[side] = tile.sockets[(side + 4 - turns) % 4];
            const seen = for (copies[0..copy_count]) |copy| {
                if (std.mem.eql(u8, &copy, &sockets)) break true;
            } else false;
            if (seen) continue;
            copies[copy_count] = sockets;
            copy_count += 1;
            if (set.variant_count >= max_variants) return fail(diag, tile.getName(), "the tiles and their turned copies make more than {d} variants", .{max_variants});
            set.variants[set.variant_count] = .{ .tile = @intCast(tile_index), .turns = @intCast(turns), .sockets = sockets, .weight = 0 };
            set.variant_count += 1;
        }
        // The tile's weight is shared by its copies, so turning a tile on
        // does not make it commoner.
        const share = @max(tile.weight / @as(u32, @intCast(copy_count)), 1);
        for (set.variants[set.variant_count - copy_count .. set.variant_count]) |*variant| variant.weight = share;
    }
    for (0..4) |side| {
        const opposite = (side + 2) % 4;
        for (set.variants[0..set.variant_count], 0..) |here, here_index| {
            var mask: u64 = 0;
            for (set.variants[0..set.variant_count], 0..) |there, there_index| {
                if (here.sockets[side] == there.sockets[opposite]) mask |= @as(u64, 1) << @intCast(there_index);
            }
            set.compatible[side][here_index] = mask;
        }
    }
}

fn socketId(set: *TileSet, diag: *Diag, tile: []const u8, name: []const u8) ParseError!u8 {
    if (findSocket(set, name)) |id| return id;
    if (name.len == 0 or name.len > max_name_len) return fail(diag, tile, "a socket name is 1 to {d} characters", .{max_name_len});
    if (set.socket_count >= max_sockets) return fail(diag, tile, "more than {d} socket names", .{max_sockets});
    const id = set.socket_count;
    @memcpy(set.socket_names[id][0..name.len], name);
    set.socket_lens[id] = @intCast(name.len);
    set.socket_count += 1;
    return id;
}

fn findSocket(set: *const TileSet, name: []const u8) ?u8 {
    for (0..set.socket_count) |id| {
        if (std.mem.eql(u8, set.socket_names[id][0..set.socket_lens[id]], name)) return @intCast(id);
    }
    return null;
}

fn fail(diag: *Diag, tile: []const u8, comptime fmt: []const u8, args: anytype) ParseError {
    diag.set(tile, fmt, args);
    return error.InvalidTileSet;
}

fn inList(list: []const []const u8, key: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, key)) return true;
    }
    return false;
}

fn number(diag: *Diag, tile: []const u8, key: []const u8, value: std.json.Value, low: f32, high: f32) ParseError!f32 {
    const wide: f64 = switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        else => return fail(diag, tile, "\"{s}\" must be a number", .{key}),
    };
    if (!std.math.isFinite(wide)) return fail(diag, tile, "\"{s}\" is not a finite number", .{key});
    const narrow: f32 = @floatCast(wide);
    if (narrow < low or narrow > high) return fail(diag, tile, "\"{s}\" is {d}; it must be between {d} and {d}", .{ key, narrow, low, high });
    return narrow;
}

fn numbers(diag: *Diag, tile: []const u8, key: []const u8, value: std.json.Value, comptime count: usize) ParseError![count]f32 {
    const items = switch (value) {
        .array => |array| array.items,
        else => return fail(diag, tile, "\"{s}\" must be a list of {d} numbers", .{ key, count }),
    };
    if (items.len != count) return fail(diag, tile, "\"{s}\" must be a list of {d} numbers", .{ key, count });
    var out: [count]f32 = undefined;
    for (items, 0..) |item, index| out[index] = try number(diag, tile, key, item, -1e6, 1e6);
    return out;
}

test {
    _ = @import("wfc_tests.zig");
}
