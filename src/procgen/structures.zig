//! **Structures stood on a world** (docs/PROCGEN.md → "Structures by rule"):
//! where a tile set's ruins go on a planet or a volume, and every piece of
//! them as a placed primitive.
//!
//! From the world's seed (plus the tile set's `seed_offset`) a stream of
//! candidate sites is drawn — uniform directions on a planet (by rejection
//! from the cube, so no trigonometry and no libm), uniform points on a
//! volume's ground — and a site is kept when its biome is one the placement
//! names, its ground is no steeper than `slope_max`, and it is clear of every
//! site already kept. Each kept site solves the tile set's grid with its own
//! seed (`wfc.solve`) and lays it on the ground: the grid's rows and columns
//! run along the site's tangents, each tile stands on the unedited surface
//! below its centre with its own up (so a ruin follows the curve of a small
//! planet), and each tile's pieces are placed in that tile's frame, turned
//! with it.
//!
//! **Deterministic.** Integers pick the sites and the tiles; placing is
//! `f32` arithmetic and `@sqrt` in a fixed order over the field's own pure
//! functions. The same seed, graph and tile set give the same pieces, bit for
//! bit, everywhere — `digest` is the number the golden test pins. A site whose
//! grid will not solve is counted (`contradictions`) and left empty, never
//! retried forever.
const std = @import("std");
const field_mod = @import("field.zig");
const wfc = @import("wfc.zig");

const Field = field_mod.Field;

/// One structure: where it stands and which pieces are its.
pub const Site = struct {
    /// On the surface, in the world's local space.
    center: [3]f32,
    /// The site's up (a planet's radial direction), east and south.
    up: [3]f32,
    east: [3]f32,
    south: [3]f32,
    /// The grid's own seed.
    seed: u64,
    first_piece: u32,
    piece_count: u32,
    /// The solve's grid digest (0 when it contradicted).
    layout_digest: u64,
};

/// One primitive of one structure, placed: its three axes already scaled
/// (`axis_x × scale.x`, …) and its position, in the world's local space —
/// the rows of the matrix the renderer multiplies by the entity's.
pub const PlacedPiece = struct {
    axis_x: [3]f32,
    axis_y: [3]f32,
    axis_z: [3]f32,
    position: [3]f32,
    /// Which tile and which of its pieces (the mesh and material).
    tile: u8,
    piece: u8,
    site: u16,
};

pub const Structures = struct {
    allocator: std.mem.Allocator,
    sites: []Site,
    pieces: []PlacedPiece,
    /// Sites whose grid contradicted on every attempt (left empty).
    contradictions: u32,
    /// Candidates drawn to find the sites.
    candidates: u32,

    pub fn deinit(self: *Structures) void {
        self.allocator.free(self.sites);
        self.allocator.free(self.pieces);
        self.* = undefined;
    }

    /// Hash of every site and piece, byte for byte.
    pub fn digest(self: *const Structures) u64 {
        var hasher: std.hash.Wyhash = .init(0x5780_C000_0027);
        for (self.sites) |site| {
            hasher.update(std.mem.asBytes(&site.center));
            hasher.update(std.mem.asBytes(&site.up));
            hasher.update(std.mem.asBytes(&site.layout_digest));
            hasher.update(std.mem.asBytes(&site.piece_count));
        }
        for (self.pieces) |piece| {
            hasher.update(std.mem.asBytes(&piece.axis_x));
            hasher.update(std.mem.asBytes(&piece.axis_y));
            hasher.update(std.mem.asBytes(&piece.axis_z));
            hasher.update(std.mem.asBytes(&piece.position));
            hasher.update(&.{ piece.tile, piece.piece });
        }
        hasher.update(std.mem.asBytes(&self.contradictions));
        return hasher.final();
    }

    /// The site nearest `point` (local space) and its distance, or null.
    pub fn nearest(self: *const Structures, point: [3]f32) ?struct { index: usize, distance: f32 } {
        var best: ?usize = null;
        var best_distance: f32 = std.math.inf(f32);
        for (self.sites, 0..) |site, index| {
            const distance = length(sub(site.center, point));
            if (distance < best_distance) {
                best_distance = distance;
                best = index;
            }
        }
        return .{ .index = best orelse return null, .distance = best_distance };
    }
};

/// Candidates drawn per structure asked for, before giving up on the rest.
const candidates_per_site: u32 = 24;

/// **Stand `set`'s structures on the world `field` describes**, from `seed`.
pub fn place(allocator: std.mem.Allocator, field: *const Field, set: *const wfc.TileSet, seed: i32) error{OutOfMemory}!Structures {
    var sites: std.ArrayList(Site) = .empty;
    errdefer sites.deinit(allocator);
    var pieces: std.ArrayList(PlacedPiece) = .empty;
    errdefer pieces.deinit(allocator);
    const placement = set.placement;
    const stream_seed = mix(@as(u64, @bitCast(@as(i64, seed +% placement.seed_offset))), 0x5178_0000_0027);
    var stream = wfc.Stream.init(stream_seed);
    const footprint = set.tile_size * @as(f32, @floatFromInt(@max(set.width, set.height)));
    // Two structures never overlap: their centres are a footprint's
    // diagonal apart at least.
    const spacing = footprint * 1.5;
    var candidates: u32 = 0;
    var contradictions: u32 = 0;
    const budget = placement.count * candidates_per_site;
    while (sites.items.len < placement.count and candidates < budget) {
        candidates += 1;
        const candidate = drawSite(field, &stream) orelse continue;
        if (!acceptable(field, set, candidate)) continue;
        var clear = true;
        for (sites.items) |kept| {
            if (length(sub(kept.center, candidate.center)) < spacing) {
                clear = false;
                break;
            }
        }
        if (!clear) continue;
        var site = candidate;
        site.seed = stream.next();
        site.first_piece = @intCast(pieces.items.len);
        var layout: wfc.Layout = undefined;
        if (wfc.solve(set, site.seed, wfc.default_attempts, &layout, null)) {
            site.layout_digest = layout.digest();
            try standGrid(allocator, field, set, &site, &layout, @intCast(sites.items.len), &pieces);
        } else |_| {
            contradictions += 1;
            site.layout_digest = 0;
        }
        site.piece_count = @as(u32, @intCast(pieces.items.len)) - site.first_piece;
        try sites.append(allocator, site);
    }
    return .{
        .allocator = allocator,
        .sites = try sites.toOwnedSlice(allocator),
        .pieces = try pieces.toOwnedSlice(allocator),
        .contradictions = contradictions,
        .candidates = candidates,
    };
}

/// A point on the unedited surface with its frame, or null for a draw the
/// rejection throws away.
fn drawSite(field: *const Field, stream: *wfc.Stream) ?Site {
    const a = unit(stream.next());
    const b = unit(stream.next());
    const c = unit(stream.next());
    switch (field.spec.kind) {
        .planet => {
            // Uniform on the sphere: a point in the cube, kept inside the
            // ball and away from its centre, then pushed out to the surface.
            const p = [3]f32{ a * 2 - 1, b * 2 - 1, c * 2 - 1 };
            const len_sq = p[0] * p[0] + p[1] * p[1] + p[2] * p[2];
            if (len_sq > 1 or len_sq < 0.01) return null;
            const up = scale(p, 1 / @sqrt(len_sq));
            const center = field.surfacePoint(up);
            const tangents = tangentsOf(up);
            return .{ .center = center, .up = up, .east = tangents[0], .south = cross(tangents[0], up), .seed = 0, .first_piece = 0, .piece_count = 0, .layout_digest = 0 };
        },
        .volume => {
            // Uniform over the middle 80 % of the ground, clear of the walls.
            const x = (a - 0.5) * field.spec.size[0] * 0.8;
            const z = (b - 0.5) * field.spec.size[2] * 0.8;
            const center = field.surfacePoint(.{ x, 0, z });
            return .{ .center = center, .up = .{ 0, 1, 0 }, .east = .{ 1, 0, 0 }, .south = .{ 0, 0, 1 }, .seed = 0, .first_piece = 0, .piece_count = 0, .layout_digest = 0 };
        },
    }
}

/// The biome and the slope a placement asks for.
fn acceptable(field: *const Field, set: *const wfc.TileSet, site: Site) bool {
    const placement = set.placement;
    if (placement.biomes != 0) {
        const biome = field.biomeAt(site.center);
        if (biome > 15 or (placement.biomes & (@as(u16, 1) << @intCast(biome))) == 0) return false;
    }
    // The ground's steepest rise across the footprint's half-width.
    const reach = set.tile_size * @as(f32, @floatFromInt(@max(set.width, set.height))) * 0.5;
    const here = heightAbove(field, site.center, site.up);
    const probes = [4][3]f32{ site.east, scale(site.east, -1), site.south, scale(site.south, -1) };
    for (probes) |direction| {
        const there = groundAt(field, add(site.center, scale(direction, reach)));
        const rise = @abs(heightAbove(field, there, site.up) - here);
        if (rise / reach > placement.slope_max) return false;
    }
    return true;
}

/// Lay a solved grid on the ground: one frame per tile, every piece in it.
fn standGrid(allocator: std.mem.Allocator, field: *const Field, set: *const wfc.TileSet, site: *const Site, layout: *const wfc.Layout, site_index: u16, pieces: *std.ArrayList(PlacedPiece)) error{OutOfMemory}!void {
    const half_width = @as(f32, @floatFromInt(layout.width - 1)) * 0.5;
    const half_height = @as(f32, @floatFromInt(layout.height - 1)) * 0.5;
    for (0..layout.height) |row| {
        for (0..layout.width) |column| {
            const variant = set.variants[layout.at(@intCast(column), @intCast(row))];
            const tile = &set.tiles[variant.tile];
            if (tile.piece_count == 0) continue;
            const across = (@as(f32, @floatFromInt(column)) - half_width) * set.tile_size;
            const down = (@as(f32, @floatFromInt(row)) - half_height) * set.tile_size;
            const flat = add(site.center, add(scale(site.east, across), scale(site.south, down)));
            const ground = groundAt(field, flat);
            // The tile's own up, and its east/south kept square to it.
            const up = upAt(field, ground, site.up);
            const east = normalize(sub(site.east, scale(up, dot(site.east, up)))) orelse site.east;
            const south = cross(east, up);
            for (tile.pieces[0..tile.piece_count], 0..) |piece, piece_index| {
                const turns: u3 = @as(u3, variant.turns) + piece.turns;
                const axes = turned(east, south, turns);
                const offset = piece.offset;
                const position = add(ground, add(add(scale(axes[0], offset[0]), scale(up, offset[1])), scale(axes[1], offset[2])));
                try pieces.append(allocator, .{
                    .axis_x = scale(axes[0], piece.scale[0]),
                    .axis_y = scale(up, piece.scale[1]),
                    .axis_z = scale(axes[1], piece.scale[2]),
                    .position = position,
                    .tile = variant.tile,
                    .piece = @intCast(piece_index),
                    .site = site_index,
                });
            }
        }
    }
}

/// East and south after `turns` clockwise quarter turns seen from above:
/// east goes to south, south to west.
fn turned(east: [3]f32, south: [3]f32, turns: u3) [2][3]f32 {
    var x = east;
    var z = south;
    var remaining = turns % 4;
    while (remaining > 0) : (remaining -= 1) {
        const next_x = z;
        const next_z = scale(x, -1);
        x = next_x;
        z = next_z;
    }
    return .{ x, z };
}

/// The unedited surface under (or over) `point`: along the radius on a
/// planet, straight down on a volume.
fn groundAt(field: *const Field, point: [3]f32) [3]f32 {
    return switch (field.spec.kind) {
        .planet => field.surfacePoint(point),
        .volume => field.surfacePoint(.{ point[0], 0, point[2] }),
    };
}

fn upAt(field: *const Field, point: [3]f32, fallback: [3]f32) [3]f32 {
    return switch (field.spec.kind) {
        .planet => normalize(point) orelse fallback,
        .volume => .{ 0, 1, 0 },
    };
}

/// Height of `point` along `up` (a planet: the distance from its centre).
fn heightAbove(field: *const Field, point: [3]f32, up: [3]f32) f32 {
    return switch (field.spec.kind) {
        .planet => length(point),
        .volume => dot(point, up),
    };
}

/// A 64-bit draw as a number in [0, 1), from its top 24 bits.
fn unit(bits: u64) f32 {
    return @as(f32, @floatFromInt(bits >> 40)) * (1.0 / 16777216.0);
}

/// Two numbers into one seed.
pub fn mix(a: u64, b: u64) u64 {
    var stream = wfc.Stream.init(a ^ (b *% 0x9E37_79B9_7F4A_7C15));
    return stream.next();
}

/// Two unit tangents perpendicular to a unit normal, from the axis least
/// aligned with it — the field's own rule, so a site's frame is fixed.
pub fn tangentsOf(normal: [3]f32) [2][3]f32 {
    const ax = @abs(normal[0]);
    const ay = @abs(normal[1]);
    const az = @abs(normal[2]);
    const helper: [3]f32 = if (ax <= ay and ax <= az) .{ 1, 0, 0 } else if (ay <= az) .{ 0, 1, 0 } else .{ 0, 0, 1 };
    const t1 = normalize(cross(helper, normal)) orelse [3]f32{ 1, 0, 0 };
    const t2 = cross(normal, t1);
    return .{ t1, t2 };
}

fn add(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn sub(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn scale(a: [3]f32, factor: f32) [3]f32 {
    return .{ a[0] * factor, a[1] * factor, a[2] * factor };
}

fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn length(a: [3]f32) f32 {
    return @sqrt(dot(a, a));
}

fn normalize(a: [3]f32) ?[3]f32 {
    const len = length(a);
    if (!(len > 1e-6)) return null;
    return scale(a, 1 / len);
}

test {
    _ = @import("structures_tests.zig");
}
