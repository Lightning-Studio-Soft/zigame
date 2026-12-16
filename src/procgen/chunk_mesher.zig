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
        const global = @as(f32, @floatFromInt(self.lattice_min[axis] + @as(i32, @intCast(i))));
        return self.base[axis] + (global + fraction) * self.cell;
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

/// Sample `field` (with `edits`) over `resolution` cells of `cell` metres
/// whose first cell is at global lattice index `chunk_lattice` (the apron
/// starts one before), on a lattice anchored at `base`.
pub fn sampleGrid(allocator: std.mem.Allocator, field: *const Field, edits: []const Edit, base: [3]f32, chunk_lattice: [3]i32, cell: f32, resolution: u32) error{OutOfMemory}!Grid {
    const Sampler = struct {
        field: *const Field,
        edits: []const Edit,
        cell: f32,
        pub fn density(self: @This(), p: [3]f32) f32 {
            return self.field.density(p, self.edits, self.cell);
        }
    };
    return sampleGridWith(allocator, Sampler{ .field = field, .edits = edits, .cell = cell }, base, chunk_lattice, cell, resolution);
}

/// A grid from any density function (`context.density(p)`), for tests, tools
/// and `sampleGrid`.
pub fn sampleGridWith(allocator: std.mem.Allocator, context: anytype, base: [3]f32, chunk_lattice: [3]i32, cell: f32, resolution: u32) error{OutOfMemory}!Grid {
    const n = resolution + 3;
    const samples = try allocator.alloc(f32, @as(usize, n) * n * n);
    var grid = Grid{
        .allocator = allocator,
        .base = base,
        .lattice_min = .{ chunk_lattice[0] - 1, chunk_lattice[1] - 1, chunk_lattice[2] - 1 },
        .cell = cell,
        .n = n,
        .samples = samples,
    };
    var index: usize = 0;
    for (0..n) |z| {
        const pz = grid.coordinate(2, @intCast(z), 0);
        for (0..n) |y| {
            const py = grid.coordinate(1, @intCast(y), 0);
            for (0..n) |x| {
                const px = grid.coordinate(0, @intCast(x), 0);
                samples[index] = context.density(.{ px, py, pz });
                index += 1;
            }
        }
    }
    return grid;
}

const corner_offsets = [8][3]u32{
    .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 1, 1, 0 },
    .{ 0, 0, 1 }, .{ 1, 0, 1 }, .{ 0, 1, 1 }, .{ 1, 1, 1 },
};

const cell_edges = [12][2]u3{
    .{ 0, 1 }, .{ 2, 3 }, .{ 4, 5 }, .{ 6, 7 },
    .{ 0, 2 }, .{ 1, 3 }, .{ 4, 6 }, .{ 5, 7 },
    .{ 0, 4 }, .{ 1, 5 }, .{ 2, 6 }, .{ 3, 7 },
};

/// Mesh `grid`. Null when no lattice edge crosses the surface. `field`
/// names each vertex's biome; null makes every vertex biome 0.
pub fn extract(allocator: std.mem.Allocator, grid: *const Grid, field: ?*const Field) error{OutOfMemory}!?ChunkMesh {
    if (!grid.hasSurface()) return null;
    const n = grid.n;
    const cells = n - 1;
    const cell_count = @as(usize, cells) * cells * cells;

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
                const first_inside = corners[0] < 0;
                var crosses = false;
                for (corners[1..]) |value| {
                    if ((value < 0) != first_inside) {
                        crosses = true;
                        break;
                    }
                }
                if (!crosses) continue;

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
                const local = [3]f32{ sum[0] * inv, sum[1] * inv, sum[2] * inv };
                const position = [3]f32{
                    grid.coordinate(0, @intCast(cx), local[0]),
                    grid.coordinate(1, @intCast(cy), local[1]),
                    grid.coordinate(2, @intCast(cz), local[2]),
                };
                // The gradient over the cell: each axis is the sum of the
                // four corner differences along it.
                var normal = [3]f32{
                    (corners[1] + corners[3] + corners[5] + corners[7]) - (corners[0] + corners[2] + corners[4] + corners[6]),
                    (corners[2] + corners[3] + corners[6] + corners[7]) - (corners[0] + corners[1] + corners[4] + corners[5]),
                    (corners[4] + corners[5] + corners[6] + corners[7]) - (corners[0] + corners[1] + corners[2] + corners[3]),
                };
                const len = @sqrt(normal[0] * normal[0] + normal[1] * normal[1] + normal[2] * normal[2]);
                if (len > 1e-12) {
                    normal = .{ normal[0] / len, normal[1] / len, normal[2] / len };
                } else {
                    normal = .{ 0, 1, 0 };
                }
                const cell_index = (cz * cells + cy) * cells + cx;
                cell_vertex[cell_index] = @intCast(vertices.items.len);
                try vertices.append(allocator, .{
                    .px = position[0],
                    .py = position[1],
                    .pz = position[2],
                    .nx = normal[0],
                    .ny = normal[1],
                    .nz = normal[2],
                    .u = position[0] / uv_metres,
                    .v = position[2] / uv_metres,
                });
                try biomes.append(allocator, if (field) |live| live.biomeAt(position) else 0);
            }
        }
    }
    if (vertices.items.len == 0) return null;

    // Phase 2: a quad around every lattice edge with a sign change, when at
    // least one of its four cells is the chunk's own (not all apron).
    var triangles: std.ArrayList([3]u32) = .empty;
    defer triangles.deinit(allocator);
    const own_low: u32 = 1;
    const own_high: u32 = cells - 2;

    for (0..n) |zi| {
        for (0..n) |yi| {
            for (0..n) |xi| {
                const x: u32 = @intCast(xi);
                const y: u32 = @intCast(yi);
                const z: u32 = @intCast(zi);
                const here = grid.at(x, y, z);
                // The edge along +X.
                if (x + 1 < n and y >= 1 and z >= 1 and y < cells and z < cells) {
                    const there = grid.at(x + 1, y, z);
                    if ((here < 0) != (there < 0)) {
                        const quad = [4]usize{
                            cellIndex(cells, x, y - 1, z - 1),
                            cellIndex(cells, x, y, z - 1),
                            cellIndex(cells, x, y, z),
                            cellIndex(cells, x, y - 1, z),
                        };
                        const own = inRange(x, own_low, own_high) and (inRange(y - 1, own_low, own_high) or inRange(y, own_low, own_high)) and (inRange(z - 1, own_low, own_high) or inRange(z, own_low, own_high));
                        if (own) try emitQuad(allocator, &triangles, cell_vertex, vertices.items, quad, here < 0);
                    }
                }
                // The edge along +Y.
                if (y + 1 < n and x >= 1 and z >= 1 and x < cells and z < cells) {
                    const there = grid.at(x, y + 1, z);
                    if ((here < 0) != (there < 0)) {
                        const quad = [4]usize{
                            cellIndex(cells, x - 1, y, z - 1),
                            cellIndex(cells, x - 1, y, z),
                            cellIndex(cells, x, y, z),
                            cellIndex(cells, x, y, z - 1),
                        };
                        const own = inRange(y, own_low, own_high) and (inRange(x - 1, own_low, own_high) or inRange(x, own_low, own_high)) and (inRange(z - 1, own_low, own_high) or inRange(z, own_low, own_high));
                        if (own) try emitQuad(allocator, &triangles, cell_vertex, vertices.items, quad, here < 0);
                    }
                }
                // The edge along +Z.
                if (z + 1 < n and x >= 1 and y >= 1 and x < cells and y < cells) {
                    const there = grid.at(x, y, z + 1);
                    if ((here < 0) != (there < 0)) {
                        const quad = [4]usize{
                            cellIndex(cells, x - 1, y - 1, z),
                            cellIndex(cells, x, y - 1, z),
                            cellIndex(cells, x, y, z),
                            cellIndex(cells, x - 1, y, z),
                        };
                        const own = inRange(z, own_low, own_high) and (inRange(x - 1, own_low, own_high) or inRange(x, own_low, own_high)) and (inRange(y - 1, own_low, own_high) or inRange(y, own_low, own_high));
                        if (own) try emitQuad(allocator, &triangles, cell_vertex, vertices.items, quad, here < 0);
                    }
                }
            }
        }
    }
    if (triangles.items.len == 0) return null;

    // Phase 3: group the triangles by material (the commonest biome of the
    // three corners), a stable counting sort so the order is fixed.
    var counts: [256]u32 = @splat(0);
    const materials = try allocator.alloc(u8, triangles.items.len);
    defer allocator.free(materials);
    for (triangles.items, 0..) |triangle, index| {
        const material = triangleMaterial(biomes.items, triangle);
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
    const indices = try allocator.alloc(u32, triangles.items.len * 3);
    errdefer allocator.free(indices);
    for (triangles.items, materials) |triangle, material| {
        const slot = starts[material];
        starts[material] += 1;
        indices[slot * 3] = triangle[0];
        indices[slot * 3 + 1] = triangle[1];
        indices[slot * 3 + 2] = triangle[2];
    }

    var min = [3]f32{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) };
    var max = [3]f32{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
    for (vertices.items) |vertex| {
        min = .{ @min(min[0], vertex.px), @min(min[1], vertex.py), @min(min[2], vertex.pz) };
        max = .{ @max(max[0], vertex.px), @max(max[1], vertex.py), @max(max[2], vertex.pz) };
    }
    const owned_vertices = try vertices.toOwnedSlice(allocator);
    errdefer allocator.free(owned_vertices);
    const owned_biomes = try biomes.toOwnedSlice(allocator);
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

/// Two triangles for the quad of cells `quad` (listed counter-clockwise as
/// seen from the edge's + end). `solid_low`: the edge's low end is rock, so
/// the surface faces +axis and the listed order is the front. A triangle
/// whose geometric normal still disagrees with its corners' gradient normals
/// (a fold the lattice cannot resolve) is flipped to agree, or the back-face
/// cull would open a hole where the shading says there is surface.
fn emitQuad(allocator: std.mem.Allocator, triangles: *std.ArrayList([3]u32), cell_vertex: []const u32, vertices: []const Vertex, quad: [4]usize, solid_low: bool) error{OutOfMemory}!void {
    var corners: [4]u32 = undefined;
    for (quad, 0..) |cell, index| {
        const vertex = cell_vertex[cell];
        // Every cell around a crossing edge crosses too; a missing vertex
        // would be a broken grid, and the quad is simply skipped.
        if (vertex == no_vertex) return;
        corners[index] = vertex;
    }
    const first: [3]u32 = if (solid_low) .{ corners[0], corners[1], corners[2] } else .{ corners[0], corners[2], corners[1] };
    const second: [3]u32 = if (solid_low) .{ corners[0], corners[2], corners[3] } else .{ corners[0], corners[3], corners[2] };
    try triangles.append(allocator, facingNormals(vertices, first));
    try triangles.append(allocator, facingNormals(vertices, second));
}

/// `triangle`, or its mirror when its geometric normal points against the
/// sum of its corners' normals.
fn facingNormals(vertices: []const Vertex, triangle: [3]u32) [3]u32 {
    const a = vertices[triangle[0]];
    const b = vertices[triangle[1]];
    const c = vertices[triangle[2]];
    const ab = [3]f32{ b.px - a.px, b.py - a.py, b.pz - a.pz };
    const ac = [3]f32{ c.px - a.px, c.py - a.py, c.pz - a.pz };
    const geometric = [3]f32{ ab[1] * ac[2] - ab[2] * ac[1], ab[2] * ac[0] - ab[0] * ac[2], ab[0] * ac[1] - ab[1] * ac[0] };
    const shading = [3]f32{ a.nx + b.nx + c.nx, a.ny + b.ny + c.ny, a.nz + b.nz + c.nz };
    const agreement = geometric[0] * shading[0] + geometric[1] * shading[1] + geometric[2] * shading[2];
    if (agreement < 0) return .{ triangle[0], triangle[2], triangle[1] };
    return triangle;
}

/// The commonest biome of a triangle's corners; the first corner's on a
/// three-way tie.
fn triangleMaterial(biomes: []const u8, triangle: [3]u32) u8 {
    const a = biomes[triangle[0]];
    const b = biomes[triangle[1]];
    const c = biomes[triangle[2]];
    if (b == c) return b;
    return a;
}

test {
    _ = @import("chunk_mesher_tests.zig");
}
