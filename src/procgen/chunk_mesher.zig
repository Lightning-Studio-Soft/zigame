//! **One chunk, sampled and meshed** (docs/PROCGEN.md → "Chunks and meshing").
//!
//! `sampleGrid` reads the field at the corners of `resolution` cells a side
//! plus a one-cell apron all round, so the quads that cross a chunk's
//! boundary are made by BOTH neighbours from the same samples — bit-identical
//! and coincident, which is what closes the seam between chunks of one level
//! (a coarser neighbour's apron overlaps a finer chunk by a band instead of
//! leaving a hole).
//!
//! `extract` is naive surface nets: one vertex per cell with a sign change,
//! at the mean of its edge crossings; one quad per lattice edge with a sign
//! change, between the four cells around it, wound counter-clockwise as seen
//! from the air (docs/RENDERING.md → "The winding contract"); the normal is
//! the density gradient over the cell's corners. Every vertex carries the
//! biome id at its position, and the triangles are grouped into `parts` by
//! material so the renderer draws each biome with its own material.
//!
//! Pure over its inputs: the same grid gives the same mesh, and the digest
//! covers every byte of it.
const std = @import("std");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const field_mod = @import("field.zig");
const edits_mod = @import("edits.zig");
const terrain_window = @import("terrain_window.zig");

const Window = terrain_window.Window;
const map_biome = terrain_window.map_biome;
pub const Vertex = mesh_mod.Vertex;
const Field = field_mod.Field;
const Edit = edits_mod.Edit;

/// Metres of surface one texture repeat covers.
const uv_metres: f32 = 4;

/// A run of triangles drawn with one material (a biome id).
pub const Part = struct {
    material: u8,
    /// First index and count in `ChunkMesh.indices`.
    first: u32,
    count: u32,
};

/// The mesh of one chunk.
pub const ChunkMesh = struct {
    allocator: std.mem.Allocator,
    vertices: []Vertex,
    /// The biome id per vertex.
    biomes: []u8,
    /// Triangles, grouped so each part is one contiguous range.
    indices: []u32,
    parts: []Part,
    min: [3]f32,
    max: [3]f32,
    /// How many of the last indices are the ground's edge under the map around a
    /// window (`chunk_join.zig`), and how many after those are more than a quad
    /// from the window: a wider edge, for the eye alone.
    lip: u32 = 0,
    fringe: u32 = 0,

    pub fn deinit(self: *ChunkMesh) void {
        self.allocator.free(self.vertices);
        self.allocator.free(self.biomes);
        self.allocator.free(self.indices);
        self.allocator.free(self.parts);
        self.* = undefined;
    }

    pub fn triangleCount(self: *const ChunkMesh) usize {
        return self.indices.len / 3;
    }

    /// The triangles that are solid.
    pub fn solid(self: *const ChunkMesh) []const u32 {
        return self.indices[0 .. self.indices.len - self.fringe];
    }

    /// The chunk's part of the ground, which is one surface, without what goes on
    /// under a map.
    pub fn surface(self: *const ChunkMesh) []const u32 {
        return self.indices[0 .. self.indices.len - self.fringe - self.lip];
    }

    /// Hash of every byte: positions, normals, uvs, biomes, indices, parts.
    pub fn digest(self: *const ChunkMesh) u64 {
        var hasher: std.hash.Wyhash = .init(0xC4A2_0000_0000_0007);
        hasher.update(std.mem.sliceAsBytes(self.vertices));
        hasher.update(self.biomes);
        hasher.update(std.mem.sliceAsBytes(self.indices));
        for (self.parts) |part| {
            hasher.update(&.{part.material});
            hasher.update(std.mem.asBytes(&part.first));
            hasher.update(std.mem.asBytes(&part.count));
        }
        if (self.lip > 0) hasher.update(std.mem.asBytes(&[_]u32{ self.lip, self.fringe }));
        return hasher.final();
    }

    /// `part`'s triangles as the two slices a mesh upload takes.
    pub fn partView(self: *const ChunkMesh, part: Part) PartView {
        return .{ .vertices = self.vertices, .indices = self.indices[part.first..][0..part.count] };
    }
};

/// What `ForwardPipeline.uploadMesh` reads of a part.
pub const PartView = struct {
    vertices: []const Vertex,
    indices: []const u32,
};

/// What a chunk has where another begins, kept from its build so that it can be
/// joined to whichever chunks are drawn beside it (`chunk_join.zig`).
pub const Rim = struct {
    allocator: std.mem.Allocator,
    /// The triangles between cells that touch none of the chunk's faces.
    inner: [][3]u32,
    /// The chunk's other lattice edges that cross the surface.
    edges: []RimEdge,
    /// The grid's cells against the chunk's faces, on both sides of them, that
    /// have a vertex, by cell.
    cells: []RimCell,
    /// Which corners of the grid are rock.
    rock: std.DynamicBitSetUnmanaged,
    /// The neighbours that a cell around one of `edges` touches, a bit a side
    /// (`sideOf`).
    sides: u32,

    pub fn deinit(self: *Rim) void {
        self.allocator.free(self.inner);
        self.allocator.free(self.edges);
        self.allocator.free(self.cells);
        self.rock.deinit(self.allocator);
        self.* = undefined;
    }

    /// The vertex of the grid's cell `cell`, or null.
    pub fn vertexOf(self: *const Rim, cell: [3]u32) ?u32 {
        const number = RimCell.numberOf(cell);
        const found = std.sort.binarySearch(RimCell, self.cells, number, RimCell.order) orelse return null;
        return self.cells[found].vertex;
    }
};

/// The sides of a chunk, its corners' and edges' neighbours among them, and
/// which of the 27 is the chunk itself.
pub const side_count: usize = 27;
pub const own_side: usize = 13;

/// The side a cell of the grid is on: one of a chunk of `resolution` cells and
/// their apron. Sides below `own_side` are the neighbours with lower keys.
pub fn sideOf(cell: [3]u32, resolution: u32) usize {
    var side: usize = 0;
    for (cell) |at| side = side * 3 + @as(usize, if (at < 1) 0 else if (at > resolution) 2 else 1);
    return side;
}

/// The sides that the grid's cell `cell` touches, a bit each.
pub fn sidesOfCell(cell: [3]u32, resolution: u32) u32 {
    var from: [3]usize = undefined;
    var to: [3]usize = undefined;
    for (cell, &from, &to) |at, *low, *high| {
        low.* = if (at <= 1) 0 else 1;
        high.* = if (at >= resolution) 2 else 1;
    }
    return sidesBetween(from, to);
}

/// The sides that the grid's corner `corner` is in or on, a bit each.
pub fn sidesOfCorner(corner: [3]u32, resolution: u32) u32 {
    var from: [3]usize = undefined;
    var to: [3]usize = undefined;
    for (corner, &from, &to) |at, *low, *high| {
        low.* = if (at <= 1) 0 else if (at <= resolution + 1) 1 else 2;
        high.* = if (at < 1) 0 else if (at <= resolution) 1 else 2;
    }
    return sidesBetween(from, to);
}

inline fn sidesBetween(from: [3]usize, to: [3]usize) u32 {
    var sides: u32 = 0;
    for (from[0]..to[0] + 1) |x| {
        for (from[1]..to[1] + 1) |y| {
            for (from[2]..to[2] + 1) |z| sides |= @as(u32, 1) << @intCast((x * 3 + y) * 3 + z);
        }
    }
    return sides;
}

/// A lattice edge near a chunk's face, and the quad around it.
pub const RimEdge = struct {
    /// The four cells around it as vertices of the chunk's mesh, its apron's
    /// among them, in the order `quadCells` gives the cells.
    corners: [4]u32,
    /// The edge's low end in the grid: 1 is the chunk's own first corner.
    at: [3]u8,
    axis: u8,
    /// The low end is rock, so the surface looks along the axis.
    solid_low: bool,
};

/// One of the grid's cells against a chunk's faces.
pub const RimCell = struct {
    number: u32,
    vertex: u32,

    fn numberOf(cell: [3]u32) u32 {
        return (cell[2] << 16) | (cell[1] << 8) | cell[0];
    }

    fn order(number: u32, item: RimCell) std.math.Order {
        return std.math.order(number, item.number);
    }
};

/// The grid cells around the lattice edge from `at` along `axis`, counter-
/// clockwise as seen from its + end.
pub fn quadCells(axis: u8, at: [3]u32) [4][3]u32 {
    const x = at[0];
    const y = at[1];
    const z = at[2];
    return switch (axis) {
        0 => .{ .{ x, y - 1, z - 1 }, .{ x, y, z - 1 }, .{ x, y, z }, .{ x, y - 1, z } },
        1 => .{ .{ x - 1, y, z - 1 }, .{ x - 1, y, z }, .{ x, y, z }, .{ x, y, z - 1 } },
        else => .{ .{ x - 1, y - 1, z }, .{ x, y - 1, z }, .{ x, y, z }, .{ x - 1, y, z } },
    };
}

/// A lattice of cells: where its corners are, by a global index.
pub const Lattice = struct {
    /// Where index 0 is on each axis.
    base: [3]f32,
    cell: f32,

    /// The coordinate of corner `index` plus a fraction of a cell.
    pub inline fn coordinate(self: Lattice, axis: usize, index: i32, fraction: f32) f32 {
        return self.base[axis] + (@as(f32, @floatFromInt(index)) + fraction) * self.cell;
    }
};

/// The density at the lattice points of a chunk and its apron.
///
/// Positions are computed from a GLOBAL lattice index — `base + (lattice_min
/// + i) * cell` — never from the chunk's own corner: `-1 + 8.3` and `7 + 0.3`
/// are different f32s, and two chunks that placed a shared vertex from their
/// own origins disagreed in the last bits (the seam test caught it).
pub const Grid = struct {
    allocator: std.mem.Allocator,
    /// World position of lattice index 0 on each axis — the same for every
    /// chunk of one world.
    base: [3]f32,
    /// Global lattice index of sample (0, 0, 0): the chunk's first cell
    /// minus one (the apron).
    lattice_min: [3]i32,
    cell: f32,
    /// Samples per axis: `resolution + 3`.
    n: u32,
    samples: []f32,

    pub fn deinit(self: *Grid) void {
        self.allocator.free(self.samples);
        self.* = undefined;
    }

    pub inline fn at(self: *const Grid, x: u32, y: u32, z: u32) f32 {
        return self.samples[(@as(usize, z) * self.n + y) * self.n + x];
    }

    /// World coordinate of lattice index `lattice_min[axis] + i` plus a
    /// fraction of a cell.
    pub inline fn coordinate(self: *const Grid, axis: usize, i: u32, fraction: f32) f32 {
        return self.lattice().coordinate(axis, self.lattice_min[axis] + @as(i32, @intCast(i)), fraction);
    }

    pub inline fn lattice(self: *const Grid) Lattice {
        return .{ .base = self.base, .cell = self.cell };
    }

    /// World position of a sample.
    pub fn position(self: *const Grid, x: u32, y: u32, z: u32) [3]f32 {
        return .{ self.coordinate(0, x, 0), self.coordinate(1, y, 0), self.coordinate(2, z, 0) };
    }

    /// Whether any lattice edge crosses the surface at all.
    pub fn hasSurface(self: *const Grid) bool {
        const first = self.samples[0] >= 0;
        for (self.samples[1..]) |value| {
            if ((value >= 0) != first) return true;
        }
        return false;
    }
};

/// Most samples along a side of a grid: the finest chunk a spec allows and its
/// apron (`Spec.clamped`).
const max_samples: usize = 32 + 3;

/// Sample `field` (with `edits`) over `resolution` cells of `cell` metres
/// whose first cell is at global lattice index `chunk_lattice` (the apron
/// starts one before), on a lattice anchored at `base`.
pub fn sampleGrid(allocator: std.mem.Allocator, field: *const Field, edits: []const Edit, base: [3]f32, chunk_lattice: [3]i32, cell: f32, resolution: u32) error{OutOfMemory}!Grid {
    return sampleGridAs(allocator, field, edits, .of(cell), base, chunk_lattice, cell, resolution);
}

/// `sampleGrid`, the density read as `reading` says.
pub fn sampleGridAs(allocator: std.mem.Allocator, field: *const Field, edits: []const Edit, reading: field_mod.Reading, base: [3]f32, chunk_lattice: [3]i32, cell: f32, resolution: u32) error{OutOfMemory}!Grid {
    const Sampler = struct {
        field: *const Field,
        edits: []const Edit,
        reading: field_mod.Reading,
        /// A volume's surface height over each column of the lattice, NaN
        /// until a sample needs it (`Field.densityOver`).
        columns: [max_samples * max_samples]f32 = @splat(std.math.nan(f32)),

        fn sample(self: *@This(), p: [3]f32, x: usize, z: usize) f32 {
            return self.field.densityOver(p, self.edits, self.reading, &self.columns[z * max_samples + x]);
        }
    };
    std.debug.assert(resolution + 3 <= max_samples);
    var sampler = Sampler{ .field = field, .edits = edits, .reading = reading };
    const grid = try makeGrid(allocator, base, chunk_lattice, cell, resolution);
    fill(&grid, &sampler);
    return grid;
}

/// A grid from any density function (`context.density(p)`), for tests and tools.
pub fn sampleGridWith(allocator: std.mem.Allocator, context: anytype, base: [3]f32, chunk_lattice: [3]i32, cell: f32, resolution: u32) error{OutOfMemory}!Grid {
    const Sampler = struct {
        context: @TypeOf(context),

        fn sample(self: *@This(), p: [3]f32, _: usize, _: usize) f32 {
            return self.context.density(p);
        }
    };
    var sampler = Sampler{ .context = context };
    const grid = try makeGrid(allocator, base, chunk_lattice, cell, resolution);
    fill(&grid, &sampler);
    return grid;
}

fn makeGrid(allocator: std.mem.Allocator, base: [3]f32, chunk_lattice: [3]i32, cell: f32, resolution: u32) error{OutOfMemory}!Grid {
    const n = resolution + 3;
    return .{
        .allocator = allocator,
        .base = base,
        .lattice_min = .{ chunk_lattice[0] - 1, chunk_lattice[1] - 1, chunk_lattice[2] - 1 },
        .cell = cell,
        .n = n,
        .samples = try allocator.alloc(f32, @as(usize, n) * n * n),
    };
}

fn fill(grid: *const Grid, sampler: anytype) void {
    var index: usize = 0;
    for (0..grid.n) |z| {
        const pz = grid.coordinate(2, @intCast(z), 0);
        for (0..grid.n) |y| {
            const py = grid.coordinate(1, @intCast(y), 0);
            for (0..grid.n) |x| {
                const px = grid.coordinate(0, @intCast(x), 0);
                grid.samples[index] = sampler.sample(.{ px, py, pz }, x, z);
                index += 1;
            }
        }
    }
}

/// A cell's corners, x first.
pub const corner_offsets = [8][3]u32{
    .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 },
    .{ 0, 0, 1 }, .{ 1, 0, 1 }, .{ 0, 1, 1 }, .{ 1, 1, 1 },
};

const cell_edges = [12][2]u3{
    .{ 0, 1 }, .{ 2, 3 }, .{ 4, 5 }, .{ 6, 7 },
    .{ 0, 2 }, .{ 1, 3 }, .{ 4, 6 }, .{ 5, 7 },
    .{ 0, 4 }, .{ 1, 5 }, .{ 2, 6 }, .{ 3, 7 },
};

/// The vertex of the cell `index` of `lattice` with the density `corners` at its
/// corners: at the mean of its edges' crossings, its normal the gradient. Null
/// when the surface does not pass between its corners.
pub inline fn crossingVertex(lattice: Lattice, index: [3]i32, corners: *const [8]f32) ?Vertex {
    const first_inside = corners[0] < 0;
    var crosses = false;
    for (corners[1..]) |value| {
        if ((value < 0) != first_inside) {
            crosses = true;
            break;
        }
    }
    if (!crosses) return null;
    var sum = [3]f32{ 0, 0, 0 };
    var crossings: f32 = 0;
    for (cell_edges) |edge| {
        const a = corners[edge[0]];
        const b = corners[edge[1]];
        if ((a < 0) == (b < 0)) continue;
        const t = a / (a - b);
        const from = corner_offsets[edge[0]];
        const to = corner_offsets[edge[1]];
        for (0..3) |axis| {
            const start = @as(f32, @floatFromInt(from[axis]));
            const end = @as(f32, @floatFromInt(to[axis]));
            sum[axis] += start + (end - start) * t;
        }
        crossings += 1;
    }
    const inv = 1.0 / crossings;
    return vertexAt(lattice, index, .{ sum[0] * inv, sum[1] * inv, sum[2] * inv }, corners);
}

/// The gradient over a cell: each axis is the sum of the four corner
/// differences along it.
pub inline fn gradientOf(corners: *const [8]f32) [3]f32 {
    return .{
        (corners[1] + corners[3] + corners[5] + corners[7]) - (corners[0] + corners[2] + corners[4] + corners[6]),
        (corners[2] + corners[3] + corners[6] + corners[7]) - (corners[0] + corners[1] + corners[4] + corners[5]),
        (corners[4] + corners[5] + corners[6] + corners[7]) - (corners[0] + corners[1] + corners[2] + corners[3]),
    };
}

inline fn vertexAt(lattice: Lattice, index: [3]i32, fraction: [3]f32, corners: *const [8]f32) Vertex {
    const position = [3]f32{
        lattice.coordinate(0, index[0], fraction[0]),
        lattice.coordinate(1, index[1], fraction[1]),
        lattice.coordinate(2, index[2], fraction[2]),
    };
    return vertexWith(position, normalOf(corners));
}

/// A vertex of the ground at `position`, lit as `normal` says.
pub inline fn vertexWith(position: [3]f32, normal: [3]f32) Vertex {
    return .{
        .px = position[0],
        .py = position[1],
        .pz = position[2],
        .nx = normal[0],
        .ny = normal[1],
        .nz = normal[2],
        .u = position[0] / uv_metres,
        .v = position[2] / uv_metres,
    };
}

/// What changed the ground a chunk is made from, and how the chunk reads it.
pub const Changed = struct {
    /// Those that reach the chunk (`ChunkWorld.editsTouching`).
    edits: []const Edit = &.{},
    reading: field_mod.Reading,
};

/// The biome of the vertex that a cell of a chunk came to, `corners` being the
/// densities its own level has at the cell's corners. In a window of a height
/// map a cell that nothing changed is the map's ground: its vertex goes onto the
/// map's own triangle, with the map's light.
pub fn settle(field: *const Field, lattice: Lattice, index: [3]i32, corners: *const [8]f32, changed: Changed, vertex: *Vertex) u8 {
    if (field.spec.window) |window| {
        const untouched = isMap(window, lattice, index, corners);
        if (untouched) {
            const low = lattice.coordinate(1, index[1], 0);
            vertex.py = std.math.clamp(window.heightAt(vertex.px, vertex.pz), low, low + lattice.cell);
        }
        const at = [3]f32{ vertex.px, vertex.py, vertex.pz };
        const light: ?[3]f32 = edgeLight(field, window, lattice.cell, changed, at) orelse if (untouched) window.normalAt(at[0], at[2]) else null;
        if (light) |normal| {
            vertex.nx = normal[0];
            vertex.ny = normal[1];
            vertex.nz = normal[2];
        }
        if (untouched) return map_biome;
    }
    return field.biomeAt(.{ vertex.px, vertex.py, vertex.pz });
}

/// **The light by the edge of what was dug or filled**, for a vertex close to the
/// map's ground: the map's own, turned by how much the change in the density
/// differs a cell to either side. The edge runs through the lattice as it likes,
/// and a light taken from the cells it runs through steps along with them. Null
/// where nothing that near was changed.
fn edgeLight(field: *const Field, window: *const Window, cell: f32, changed: Changed, at: [3]f32) ?[3]f32 {
    if (@abs(at[1] - window.heightAt(at[0], at[2])) > 1.5 * cell) return null;
    if (field.graph.caveDepth() == 0) {
        // Beyond these no edit counts (`Reading.limit`), from any of the points below.
        for (changed.edits) |edit| {
            if (edit.shapeDistance(at) < 3 * cell) break;
        } else return null;
    }
    var turn: [3]f32 = undefined;
    var any = false;
    for (&turn, 0..) |*lane, axis| {
        var sides: [2]f32 = undefined;
        for (&sides, [2]f32{ -cell, cell }) |*side, along| {
            var beside = at;
            beside[axis] += along;
            side.* = field.densityOver(beside, changed.edits, changed.reading, null) - (beside[1] - window.heightAt(beside[0], beside[2]));
            if (side.* != 0) any = true;
        }
        lane.* = (sides[1] - sides[0]) / (2 * cell);
    }
    if (!any) return null;
    const own = window.normalAt(at[0], at[2]);
    const light = [3]f32{ own[0] / own[1] + turn[0], 1 + turn[1], own[2] / own[1] + turn[2] };
    const length = @sqrt(light[0] * light[0] + light[1] * light[1] + light[2] * light[2]);
    if (!(length > 1e-3)) return null;
    return .{ light[0] / length, light[1] / length, light[2] / length };
}

/// Whether every corner of a cell is as the map alone has it, to the last bit.
fn isMap(window: *const Window, lattice: Lattice, index: [3]i32, corners: *const [8]f32) bool {
    for (0..4) |column| {
        const right = column & 1;
        const front = column >> 1;
        const height = window.heightAt(lattice.coordinate(0, index[0] + @as(i32, @intCast(right)), 0), lattice.coordinate(2, index[2] + @as(i32, @intCast(front)), 0));
        for (0..2) |up| {
            if (corners[right + up * 2 + front * 4] != lattice.coordinate(1, index[1] + @as(i32, @intCast(up)), 0) - height) return false;
        }
    }
    return true;
}

/// Which way the ground looks in a cell.
pub inline fn normalOf(corners: *const [8]f32) [3]f32 {
    const slope = gradientOf(corners);
    const len = @sqrt(slope[0] * slope[0] + slope[1] * slope[1] + slope[2] * slope[2]);
    if (len > 1e-12) return .{ slope[0] / len, slope[1] / len, slope[2] / len };
    return .{ 0, 1, 0 };
}

/// Mesh `grid`. Null when no lattice edge crosses the surface. `field`
/// names each vertex's biome; null makes every vertex biome 0.
pub fn extract(allocator: std.mem.Allocator, grid: *const Grid, field: ?*const Field) error{OutOfMemory}!?ChunkMesh {
    return extractWith(allocator, grid, field, .{ .reading = .of(grid.cell) }, null);
}

/// `extract` of ground that was `changed`, with what a join needs of the chunk put
/// in `rim` when there is a mesh.
pub fn extractWith(allocator: std.mem.Allocator, grid: *const Grid, field: ?*const Field, changed: Changed, rim: ?*Rim) error{OutOfMemory}!?ChunkMesh {
    if (!grid.hasSurface()) return null;
    const n = grid.n;
    const cells = n - 1;
    const cell_count = @as(usize, cells) * cells * cells;
    const lattice = grid.lattice();

    // Phase 1: one vertex per surface cell.
    const cell_vertex = try allocator.alloc(u32, cell_count);
    defer allocator.free(cell_vertex);
    @memset(cell_vertex, no_vertex);
    var vertices: std.ArrayList(Vertex) = .empty;
    defer vertices.deinit(allocator);
    var biomes: std.ArrayList(u8) = .empty;
    defer biomes.deinit(allocator);

    for (0..cells) |cz| {
        for (0..cells) |cy| {
            for (0..cells) |cx| {
                var corners: [8]f32 = undefined;
                for (corner_offsets, 0..) |offset, corner| {
                    corners[corner] = grid.at(@as(u32, @intCast(cx)) + offset[0], @as(u32, @intCast(cy)) + offset[1], @as(u32, @intCast(cz)) + offset[2]);
                }
                const index = [3]i32{
                    grid.lattice_min[0] + @as(i32, @intCast(cx)),
                    grid.lattice_min[1] + @as(i32, @intCast(cy)),
                    grid.lattice_min[2] + @as(i32, @intCast(cz)),
                };
                var vertex = crossingVertex(lattice, index, &corners) orelse continue;
                const biome = if (field) |live| settle(live, lattice, index, &corners, changed, &vertex) else 0;
                const cell_index = (cz * cells + cy) * cells + cx;
                cell_vertex[cell_index] = @intCast(vertices.items.len);
                try vertices.append(allocator, vertex);
                try biomes.append(allocator, biome);
            }
        }
    }
    if (vertices.items.len == 0) return null;

    // Phase 2: a quad around every lattice edge with a sign change, when at
    // least one of its four cells is the chunk's own (not all apron).
    var triangles: std.ArrayList([3]u32) = .empty;
    defer triangles.deinit(allocator);
    var inner: std.ArrayList([3]u32) = .empty;
    defer inner.deinit(allocator);
    var edges: std.ArrayList(RimEdge) = .empty;
    defer edges.deinit(allocator);
    var sides: u32 = 0;
    const own_low: u32 = 1;
    const own_high: u32 = cells - 2;

    for (0..n) |zi| {
        for (0..n) |yi| {
            for (0..n) |xi| {
                const at = [3]u32{ @intCast(xi), @intCast(yi), @intCast(zi) };
                const here = grid.at(at[0], at[1], at[2]);
                inline for (0..3) |axis| {
                    const side = (axis + 1) % 3;
                    const other = (axis + 2) % 3;
                    if (at[axis] + 1 < n and at[side] >= 1 and at[other] >= 1 and at[side] < cells and at[other] < cells) {
                        var ahead = at;
                        ahead[axis] += 1;
                        const there = grid.at(ahead[0], ahead[1], ahead[2]);
                        if ((here < 0) != (there < 0)) {
                            const near_side = inRange(at[side] - 1, own_low, own_high);
                            const far_side = inRange(at[side], own_low, own_high);
                            const near_other = inRange(at[other] - 1, own_low, own_high);
                            const far_other = inRange(at[other], own_low, own_high);
                            if (inRange(at[axis], own_low, own_high) and (near_side or far_side) and (near_other or far_other)) {
                                var corners: [4]u32 = undefined;
                                for (quadCells(axis, at), &corners) |cell, *corner| corner.* = cell_vertex[cellIndex(cells, cell[0], cell[1], cell[2])];
                                try emitQuad(allocator, &triangles, vertices.items, corners, here < 0);
                                if (rim != null) {
                                    const low = own_low + 1;
                                    const high = own_high - 1;
                                    if (inRange(at[axis], low, high) and inRange(at[side], low + 1, high) and inRange(at[other], low + 1, high)) {
                                        try inner.appendSlice(allocator, &closedQuad(vertices.items, corners, here < 0));
                                    } else {
                                        try edges.append(allocator, .{ .corners = corners, .at = .{ @intCast(at[0]), @intCast(at[1]), @intCast(at[2]) }, .axis = axis, .solid_low = here < 0 });
                                        for (quadCells(axis, at)) |cell| sides |= sidesOfCell(cell, own_high);
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    if (triangles.items.len == 0) return null;

    var mesh = try grouped(allocator, vertices.items, biomes.items, triangles.items);
    errdefer mesh.deinit();
    if (rim) |out| {
        const kept_inner = try allocator.dupe([3]u32, inner.items);
        errdefer allocator.free(kept_inner);
        const kept_edges = try allocator.dupe(RimEdge, edges.items);
        errdefer allocator.free(kept_edges);
        const kept_cells = try rimCells(allocator, cell_vertex, cells);
        errdefer allocator.free(kept_cells);
        var rock = try std.DynamicBitSetUnmanaged.initEmpty(allocator, grid.samples.len);
        for (grid.samples, 0..) |value, corner| {
            if (value < 0) rock.set(corner);
        }
        out.* = .{ .allocator = allocator, .inner = kept_inner, .edges = kept_edges, .cells = kept_cells, .rock = rock, .sides = sides };
    }
    return mesh;
}

/// The grid's cells against the chunk's faces that have a vertex, in cell order.
fn rimCells(allocator: std.mem.Allocator, cell_vertex: []const u32, cells: u32) error{OutOfMemory}![]RimCell {
    var out: std.ArrayList(RimCell) = .empty;
    errdefer out.deinit(allocator);
    for (0..cells) |z| {
        for (0..cells) |y| {
            const against = z < 2 or z + 2 >= cells or y < 2 or y + 2 >= cells;
            var x: u32 = 0;
            while (x < cells) : (x = if (!against and x == 1) cells - 2 else x + 1) {
                const vertex = cell_vertex[cellIndex(cells, x, @intCast(y), @intCast(z))];
                if (vertex == no_vertex) continue;
                try out.append(allocator, .{ .number = RimCell.numberOf(.{ x, @intCast(y), @intCast(z) }), .vertex = vertex });
            }
        }
    }
    return out.toOwnedSlice(allocator);
}

/// A mesh of `triangles`, one part a material.
pub fn grouped(allocator: std.mem.Allocator, vertices: []const Vertex, biomes: []const u8, triangles: []const [3]u32) error{OutOfMemory}!ChunkMesh {
    // Phase 3: group the triangles by material (the commonest biome of the
    // three corners), a stable counting sort so the order is fixed.
    var counts: [256]u32 = @splat(0);
    const materials = try allocator.alloc(u8, triangles.len);
    defer allocator.free(materials);
    for (triangles, 0..) |triangle, index| {
        const material = triangleMaterial(biomes, triangle);
        materials[index] = material;
        counts[material] += 1;
    }
    var part_count: usize = 0;
    for (counts) |count| {
        if (count > 0) part_count += 1;
    }
    const parts = try allocator.alloc(Part, part_count);
    errdefer allocator.free(parts);
    var starts: [256]u32 = undefined;
    var running: u32 = 0;
    var part_index: usize = 0;
    for (counts, 0..) |count, material| {
        starts[material] = running;
        if (count > 0) {
            parts[part_index] = .{ .material = @intCast(material), .first = running * 3, .count = count * 3 };
            part_index += 1;
        }
        running += count;
    }
    const indices = try allocator.alloc(u32, triangles.len * 3);
    errdefer allocator.free(indices);
    for (triangles, materials) |triangle, material| {
        const slot = starts[material];
        starts[material] += 1;
        indices[slot * 3] = triangle[0];
        indices[slot * 3 + 1] = triangle[1];
        indices[slot * 3 + 2] = triangle[2];
    }

    var min = [3]f32{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) };
    var max = [3]f32{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
    for (vertices) |vertex| {
        min = .{ @min(min[0], vertex.px), @min(min[1], vertex.py), @min(min[2], vertex.pz) };
        max = .{ @max(max[0], vertex.px), @max(max[1], vertex.py), @max(max[2], vertex.pz) };
    }
    const owned_vertices = try allocator.dupe(Vertex, vertices);
    errdefer allocator.free(owned_vertices);
    const owned_biomes = try allocator.dupe(u8, biomes);
    return .{
        .allocator = allocator,
        .vertices = owned_vertices,
        .biomes = owned_biomes,
        .indices = indices,
        .parts = parts,
        .min = min,
        .max = max,
    };
}

const no_vertex: u32 = std.math.maxInt(u32);

inline fn cellIndex(cells: u32, x: u32, y: u32, z: u32) usize {
    return (@as(usize, z) * cells + y) * cells + x;
}

inline fn inRange(value: u32, low: u32, high: u32) bool {
    return value >= low and value <= high;
}

/// Two triangles for the quad between the vertices `corners` (listed counter-
/// clockwise as seen from the edge's + end). `solid_low`: the edge's low end is
/// rock, so the surface faces +axis and the listed order is the front. A
/// triangle whose geometric normal still disagrees with its corners' gradient
/// normals (a fold the lattice cannot resolve) is flipped to agree, or the
/// back-face cull would open a hole where the shading says there is surface.
fn emitQuad(allocator: std.mem.Allocator, triangles: *std.ArrayList([3]u32), vertices: []const Vertex, corners: [4]u32, solid_low: bool) error{OutOfMemory}!void {
    // Every cell around a crossing edge crosses too; a missing vertex would be
    // a broken grid, and the quad is simply skipped.
    for (corners) |vertex| if (vertex == no_vertex) return;
    try triangles.append(allocator, triangleOf(vertices, .{ corners[0], corners[1], corners[2] }, solid_low));
    try triangles.append(allocator, triangleOf(vertices, .{ corners[0], corners[2], corners[3] }, solid_low));
}

/// The triangle between three vertices listed counter-clockwise as seen from
/// the edge's + end, with its front to the air.
fn triangleOf(vertices: []const Vertex, listed: [3]u32, solid_low: bool) [3]u32 {
    return facingNormals(vertices, wound(listed, solid_low));
}

/// `listed`, counter-clockwise as seen from the edge's + end, with its front to
/// the air.
pub fn wound(listed: [3]u32, solid_low: bool) [3]u32 {
    return if (solid_low) listed else .{ listed[0], listed[2], listed[1] };
}

/// Two triangles for the quad between `corners`, in a surface that is closed
/// (`chunk_join.zig`): wound alike whatever their normals say. A ray from the
/// air into the rock then crosses one more front than backs, so it always meets
/// a front, where a triangle turned to agree with its normals may be the only
/// one it meets. Of the two ways to split the quad it takes one that folds none
/// of it, if there is one.
pub fn closedQuad(vertices: []const Vertex, corners: [4]u32, solid_low: bool) [2][3]u32 {
    const usual = [2][3]u32{ wound(.{ corners[0], corners[1], corners[2] }, solid_low), wound(.{ corners[0], corners[2], corners[3] }, solid_low) };
    if (agreement(vertices, usual[0]) >= 0 and agreement(vertices, usual[1]) >= 0) return usual;
    const other = [2][3]u32{ wound(.{ corners[0], corners[1], corners[3] }, solid_low), wound(.{ corners[1], corners[2], corners[3] }, solid_low) };
    if (agreement(vertices, other[0]) >= 0 and agreement(vertices, other[1]) >= 0) return other;
    return usual;
}

/// `triangle`, or its mirror when its geometric normal points against the
/// sum of its corners' normals.
fn facingNormals(vertices: []const Vertex, triangle: [3]u32) [3]u32 {
    if (agreement(vertices, triangle) < 0) return .{ triangle[0], triangle[2], triangle[1] };
    return triangle;
}

/// How far a triangle looks the way its corners' normals do: below 0 it looks
/// the other way.
fn agreement(vertices: []const Vertex, triangle: [3]u32) f32 {
    const a = vertices[triangle[0]];
    const b = vertices[triangle[1]];
    const c = vertices[triangle[2]];
    const ab = [3]f32{ b.px - a.px, b.py - a.py, b.pz - a.pz };
    const ac = [3]f32{ c.px - a.px, c.py - a.py, c.pz - a.pz };
    const geometric = [3]f32{ ab[1] * ac[2] - ab[2] * ac[1], ab[2] * ac[0] - ab[0] * ac[2], ab[0] * ac[1] - ab[1] * ac[0] };
    const shading = [3]f32{ a.nx + b.nx + c.nx, a.ny + b.ny + c.ny, a.nz + b.nz + c.nz };
    return geometric[0] * shading[0] + geometric[1] * shading[1] + geometric[2] * shading[2];
}

/// The commonest biome of a triangle's corners; the first corner's on a
/// three-way tie. A triangle is a height map's (`terrain_window.map_biome`) only
/// when all of it is: where one corner is dug, it is what was dug.
fn triangleMaterial(biomes: []const u8, triangle: [3]u32) u8 {
    const a = biomes[triangle[0]];
    const b = biomes[triangle[1]];
    const c = biomes[triangle[2]];
    if (a == map_biome) return if (b == map_biome) c else b;
    if (b == c and b != map_biome) return b;
    return a;
}

test {
    _ = @import("chunk_mesher_tests.zig");
}
