//! Garment mesh construction, UV-seam welding, and XPBD constraint topology
//! extraction for the cloth engine.
//!
//! Any garment — whether one of the procedural presets (`sheet`, `tube`,
//! `skirt`, `pants`) or an arbitrary glTF/GLB mesh (`fromMesh`) — is lowered
//! into a single `GarmentTopology`:
//!
//! - **UV-seam welding**: duplicate render vertices sharing a position within
//!   `weld_epsilon` become ONE simulation particle, while `render_to_sim` maps
//!   each render vertex back to its particle so seams never rip open and
//!   original texture coordinates stay untouched.
//! - **Area-weighted inverse masses**: each particle's mass is one-third the
//!   rest area of its incident triangles (times `density`), so uneven meshes
//!   keep realistic inertia instead of sagging where triangles are finer.
//! - **Structural stretch + cross-quad shear edges**: every unique mesh edge
//!   plus opposite-corner diagonals across shared interior edges (when quad-
//!   like), resisting in-plane shear realistically while buckling cleanly into
//!   compression folds around bent knees and hips.
//! - **Signed dihedral bending quads**: every interior edge shared by two
//!   triangles produces a `(p0, p1, p2, p3, rest_angle)` quadruple for exact,
//!   singularity-free XPBD dihedral bending.
//! - **Long-Range Attachments (LRA)**: shortest-path (Dijkstra over rest edge
//!   lengths) distance from each dynamic particle to its nearest pinned anchor,
//!   preventing rubbery over-stretch on long garments at minimal cost.
const std = @import("std");
const math3 = @import("math3.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const gltf = @import("../assets/gltf.zig");

const Allocator = std.mem.Allocator;
const Vec3 = math3.Vec3;
const Vertex = mesh_mod.Vertex;

/// Position weld tolerance in metres (0.1 mm): merges UV-seam duplicates while
/// preserving fine garment pleats and seams.
pub const weld_epsilon: f32 = 1e-4;

/// Particles one garment may weld to. The procedural presets stop near 17,000
/// (128 x 128 cells); a glTF garment past the cap is refused with
/// `error.TooManyParticles` (the system falls back to a sheet), because every
/// frame's solve and broadphase grow with it.
pub const max_particles: usize = 65536;
/// Raw vertices or triangles a garment may hand the welder (seams and flat
/// shading duplicate positions), refused before any work.
const max_raw_elements: usize = max_particles * 8;

/// Built-in procedural garment shapes (plus `.mesh` for arbitrary glTF/GLB).
pub const Preset = enum(u8) {
    /// Custom mesh loaded from a glTF/GLB asset (`Cloth.mesh`).
    mesh,
    /// Flat rectangular cloth panel (banner, curtain, tablecloth, cape).
    sheet,
    /// Tapered open cylinder (sleeve, single legging, scarf tube).
    tube,
    /// Flared waist-to-hem garment with subtle drape (skirt, dress lower, cape).
    skirt,
    /// Continuous manifold bifurcated two-leg garment (tights, leggings, pants).
    pants,
};

/// Which vertices start pinned (kinematic) when no vertex-colour pin map is supplied.
pub const PinMode = enum(u8) {
    /// Top row / waist ring (default for skirts, pants, curtains, capes).
    top,
    /// Only the two upper corners (flags, banners, hanging sheets).
    top_corners,
    /// Leftmost vertical edge (side-mounted flag).
    left,
    /// Both top and bottom boundary rings (sleeves/cuffs/ankles anchored).
    top_and_bottom,
    /// No automatic pins (free-falling / fully dynamic cloth).
    none,
};

/// Parameters describing a procedural garment mesh.
pub const PresetSpec = struct {
    preset: Preset = .sheet,
    cols: u32 = 20,
    rows: u32 = 20,
    width: f32 = 1.0,
    height: f32 = 1.0,
    top_radius: f32 = 0.16,
    bottom_radius: f32 = 0.055,
    pin_mode: PinMode = .top,
    /// Fabric areal mass density in kg/m² (spandex ~0.22, cotton ~0.18, denim ~0.42).
    density: f32 = 0.22,
    /// Max tether radius (metres) when reading `COLOR_0` red channel on a glTF mesh;
    /// 0 disables tethers on non-zero red vertices (binary pin only).
    max_tether: f32 = 0.0,
    /// Extra slack allowed by automatic Long-Range Attachment tethers (`0.05` = +5%).
    lra_slack: f32 = 0.08,
};

/// One distance constraint (structural mesh edge or cross-quad shear diagonal).
pub const StretchEdge = struct {
    p0: u32,
    p1: u32,
    rest_len: f32,
    is_shear: bool = false,
};

/// One interior-edge dihedral bending quadruple: shared edge `(p0, p1)` with
/// opposite vertex `p2` in triangle `(p0, p1, p2)` and `p3` in `(p1, p0, p3)`.
pub const BendQuad = struct {
    p0: u32,
    p1: u32,
    p2: u32,
    p3: u32,
    rest_angle: f32,
};

/// Long-Range Attachment tether from a dynamic particle to its closest pinned anchor.
pub const LraTether = struct {
    particle: u32,
    anchor: u32,
    max_dist: f32,
};

/// Complete CPU topology and render/sim mapping for one garment.
pub const GarmentTopology = struct {
    allocator: Allocator,
    /// Initial render vertices (local space); positions and normals are overwritten
    /// each frame by the solver while UVs stay intact.
    render_vertices: []Vertex,
    /// Triangle index buffer (`3 * tri_count`), CCW outward winding.
    indices: []u32,
    /// Maps each render vertex index -> welded simulation particle index.
    render_to_sim: []u32,
    /// Unique welded simulation particle rest positions (local space).
    rest_positions: []Vec3,
    /// Per-particle inverse mass (`0.0` = pinned/kinematic, `> 0` = dynamic).
    inv_masses: []f32,
    /// Original rest inverse mass (so `unpin` can restore dynamic mass cleanly).
    base_inv_masses: []f32,
    /// Max allowed distance from animated skinned reference position (`inf` = unconstrained).
    tether_radii: []f32,
    /// Optional per-particle skin joint indices (present on skinned glTF garments).
    skin_joints: ?[][4]u16 = null,
    /// Optional per-particle skin weights (present on skinned glTF garments).
    skin_weights: ?[][4]f32 = null,
    /// Unique welded non-degenerate simulation triangles (`[3]u32`).
    sim_triangles: [][3]u32,
    /// Structural stretch edges (mesh edges) and diagonal shear edges.
    stretch_edges: []StretchEdge,
    /// Count of structural edges at the front of `stretch_edges` (rest are shear).
    structural_edge_count: u32,
    /// Interior dihedral bending quadruples.
    bend_quads: []BendQuad,
    /// Long-Range Attachment tethers to pinned vertices.
    lra_tethers: []LraTether,
    /// Mean structural edge length in rest pose (guides spatial hash cell sizing).
    mean_edge_len: f32,

    /// Release every buffer owned by this topology.
    pub fn deinit(self: *GarmentTopology) void {
        self.allocator.free(self.render_vertices);
        self.allocator.free(self.indices);
        self.allocator.free(self.render_to_sim);
        self.allocator.free(self.rest_positions);
        self.allocator.free(self.inv_masses);
        self.allocator.free(self.base_inv_masses);
        self.allocator.free(self.tether_radii);
        if (self.skin_joints) |joints| self.allocator.free(joints);
        if (self.skin_weights) |weights| self.allocator.free(weights);
        self.allocator.free(self.sim_triangles);
        self.allocator.free(self.stretch_edges);
        self.allocator.free(self.bend_quads);
        self.allocator.free(self.lra_tethers);
        self.* = undefined;
    }

    /// **Put the edges in an order that runs nowhere**, the same one for every garment of as many:
    /// the mesh gives them row by row and round and round, and constraints that are solved in that
    /// order, one after the other and never quite, drag a skirt round the waist it hangs from.
    pub fn mixEdges(self: *GarmentTopology) void {
        // A generator of its own: another version of the standard library may not move a digest.
        var state: u32 = 0x9E37_79B9;
        for ([2][]StretchEdge{ self.stretch_edges[0..self.structural_edge_count], self.stretch_edges[self.structural_edge_count..] }) |edges| {
            var left = edges.len;
            while (left > 1) : (left -= 1) {
                state ^= state << 13;
                state ^= state >> 17;
                state ^= state << 5;
                const other: usize = @intCast((@as(u64, state) * left) >> 32);
                std.mem.swap(StretchEdge, &edges[left - 1], &edges[other]);
            }
        }
    }

    /// Number of welded simulation particles.
    pub fn particleCount(self: *const GarmentTopology) u32 {
        return @intCast(self.rest_positions.len);
    }
};

/// Build a procedural garment matching `spec`.
pub fn buildPreset(allocator: Allocator, spec: PresetSpec) !GarmentTopology {
    return switch (spec.preset) {
        .sheet => buildSheet(allocator, spec),
        .tube => buildTube(allocator, spec),
        .skirt => buildSkirt(allocator, spec),
        .pants => buildPants(allocator, spec),
        .mesh => buildSheet(allocator, spec),
    };
}

/// The primitive of `model` that a garment called `fragment` is: its first when it has none of that
/// name, and null when it has none at all.
pub fn primitiveOf(model: *const gltf.Model, fragment: ?[]const u8) ?*const gltf.Primitive {
    if (model.primitives.len == 0) return null;
    if (fragment) |name| for (model.primitives) |*primitive| {
        if (std.mem.eql(u8, primitive.name, name)) return primitive;
    };
    return &model.primitives[0];
}

/// Build a garment topology from any glTF `Primitive`, welding UV seams and
/// reading optional `COLOR_0` pin/tether weights and skinning data.
///
/// `COLOR_0` convention (standard Blender / Marvelous Designer cloth weight paint):
/// - Red channel `R == 0` -> rigidly pinned (`inv_mass = 0`, follows skeleton/entity)
/// - `0 < R < 255` -> dynamic particle tethered within `max_tether * (R / 255)`
///   of its animated skinned/rest position (when `max_tether > 0`)
/// - `R == 255` -> fully free dynamic cloth (or `max_tether` if `max_tether > 0`).
pub fn fromGltfPrimitive(
    allocator: Allocator,
    primitive: *const gltf.Primitive,
    spec: PresetSpec,
) !GarmentTopology {
    const src_verts = primitive.mesh.vertices;
    const src_indices = primitive.mesh.indices;
    if (src_verts.len < 3 or src_indices.len < 3) return error.EmptyMesh;

    const vertices = try allocator.alloc(Vertex, src_verts.len);
    errdefer allocator.free(vertices);
    for (src_verts, 0..) |vert, vert_idx| {
        const local_pos = math3.transformPoint(primitive.transform, .{ vert.px, vert.py, vert.pz });
        vertices[vert_idx] = .{
            .px = local_pos[0],
            .py = local_pos[1],
            .pz = local_pos[2],
            .nx = vert.nx,
            .ny = vert.ny,
            .nz = vert.nz,
            .u = vert.u,
            .v = vert.v,
        };
    }

    const indices = try allocator.dupe(u32, src_indices);
    errdefer allocator.free(indices);

    var pin_mask: ?[]bool = null;
    defer if (pin_mask) |mask| allocator.free(mask);
    var tether_per_vert: ?[]f32 = null;
    defer if (tether_per_vert) |tethers| allocator.free(tethers);

    if (primitive.colors) |colors| {
        const mask = try allocator.alloc(bool, src_verts.len);
        pin_mask = mask;
        const tethers = try allocator.alloc(f32, src_verts.len);
        tether_per_vert = tethers;
        for (0..src_verts.len) |vert_idx| {
            const red = if (vert_idx < colors.len) colors[vert_idx][0] else 255;
            if (red == 0) {
                mask[vert_idx] = true;
                tethers[vert_idx] = 0.0;
            } else {
                mask[vert_idx] = false;
                if (spec.max_tether > 0.0 and red < 255) {
                    tethers[vert_idx] = spec.max_tether * (@as(f32, @floatFromInt(red)) / 255.0);
                } else {
                    tethers[vert_idx] = std.math.inf(f32);
                }
            }
        }
    }

    var skin_joints_raw: ?[][4]u16 = null;
    defer if (skin_joints_raw) |joints| allocator.free(joints);
    var skin_weights_raw: ?[][4]f32 = null;
    defer if (skin_weights_raw) |weights| allocator.free(weights);
    if (primitive.skin_vertices) |skin_verts| {
        const joints = try allocator.alloc([4]u16, src_verts.len);
        skin_joints_raw = joints;
        const weights = try allocator.alloc([4]f32, src_verts.len);
        skin_weights_raw = weights;
        for (0..src_verts.len) |vert_idx| {
            if (vert_idx < skin_verts.len) {
                joints[vert_idx] = skin_verts[vert_idx].joints;
                weights[vert_idx] = skin_verts[vert_idx].weights;
            } else {
                joints[vert_idx] = .{ 0, 0, 0, 0 };
                weights[vert_idx] = .{ 1, 0, 0, 0 };
            }
        }
    }

    return buildFromRawBuffers(
        allocator,
        vertices,
        indices,
        pin_mask,
        tether_per_vert,
        skin_joints_raw,
        skin_weights_raw,
        spec,
    );
}

/// Build a garment topology from owned raw vertex and index slices (copies them),
/// welding duplicate positions and automatically applying `spec.pin_mode` if
/// `pin_mask` is null.
pub fn fromMesh(
    allocator: Allocator,
    src_vertices: []const Vertex,
    src_indices: []const u32,
    pin_mask: ?[]const bool,
    spec: PresetSpec,
) !GarmentTopology {
    if (src_vertices.len < 3 or src_indices.len < 3) return error.EmptyMesh;
    const vertices = try allocator.dupe(Vertex, src_vertices);
    errdefer allocator.free(vertices);
    const indices = try allocator.dupe(u32, src_indices);
    errdefer allocator.free(indices);
    return buildFromRawBuffers(allocator, vertices, indices, pin_mask, null, null, null, spec);
}

// ─── Procedural Garment Generators ──────────────────────────────────────────

fn buildSheet(allocator: Allocator, spec: PresetSpec) !GarmentTopology {
    const cols = std.math.clamp(spec.cols, 2, 128);
    const rows = std.math.clamp(spec.rows, 2, 128);
    const width = if (std.math.isFinite(spec.width) and spec.width > 0.02) spec.width else 1.0;
    const height = if (std.math.isFinite(spec.height) and spec.height > 0.02) spec.height else 1.0;

    const vert_count: usize = @as(usize, cols + 1) * (rows + 1);
    const tri_count: usize = @as(usize, cols) * rows * 2;
    const vertices = try allocator.alloc(Vertex, vert_count);
    errdefer allocator.free(vertices);
    const indices = try allocator.alloc(u32, tri_count * 3);
    errdefer allocator.free(indices);
    const pin_mask = try allocator.alloc(bool, vert_count);
    defer allocator.free(pin_mask);

    for (0..rows + 1) |row| {
        const v_coord = @as(f32, @floatFromInt(row)) / @as(f32, @floatFromInt(rows));
        const pos_y = -v_coord * height;
        for (0..cols + 1) |col| {
            const u_coord = @as(f32, @floatFromInt(col)) / @as(f32, @floatFromInt(cols));
            const pos_x = (u_coord - 0.5) * width;
            const vert_idx = row * (cols + 1) + col;
            vertices[vert_idx] = .{
                .px = pos_x,
                .py = pos_y,
                .pz = 0.0,
                .nx = 0.0,
                .ny = 0.0,
                .nz = 1.0,
                .u = u_coord,
                .v = v_coord,
            };
            pin_mask[vert_idx] = switch (spec.pin_mode) {
                .top => row == 0,
                .top_corners => row == 0 and (col == 0 or col == cols),
                .left => col == 0,
                .top_and_bottom => row == 0 or row == rows,
                .none => false,
            };
        }
    }

    var cursor: usize = 0;
    for (0..rows) |row| {
        for (0..cols) |col| {
            const top_left: u32 = @intCast(row * (cols + 1) + col);
            const top_right = top_left + 1;
            const bot_left: u32 = @intCast((row + 1) * (cols + 1) + col);
            const bot_right = bot_left + 1;
            // Alternating diagonals eliminate diagonal shear/fold anisotropy.
            if ((row + col) % 2 == 0) {
                indices[cursor..][0..6].* = .{ top_left, bot_left, top_right, top_right, bot_left, bot_right };
            } else {
                indices[cursor..][0..6].* = .{ top_left, bot_left, bot_right, top_left, bot_right, top_right };
            }
            cursor += 6;
        }
    }

    return buildFromRawBuffers(allocator, vertices, indices, pin_mask, null, null, null, spec);
}

fn buildTube(allocator: Allocator, spec: PresetSpec) !GarmentTopology {
    const radial_segs = std.math.clamp(spec.cols, 8, 96);
    const height_segs = std.math.clamp(spec.rows, 2, 128);
    const height = if (std.math.isFinite(spec.height) and spec.height > 0.02) spec.height else 0.7;
    const top_r = if (std.math.isFinite(spec.top_radius) and spec.top_radius > 0.01) spec.top_radius else 0.12;
    const bot_r = if (std.math.isFinite(spec.bottom_radius) and spec.bottom_radius > 0.01) spec.bottom_radius else top_r * 0.75;

    const ring_verts = radial_segs + 1; // +1 for clean UV wrap seam (welded into sim particle 0)
    const vert_count: usize = @as(usize, ring_verts) * (height_segs + 1);
    const tri_count: usize = @as(usize, radial_segs) * height_segs * 2;
    const vertices = try allocator.alloc(Vertex, vert_count);
    errdefer allocator.free(vertices);
    const indices = try allocator.alloc(u32, tri_count * 3);
    errdefer allocator.free(indices);
    const pin_mask = try allocator.alloc(bool, vert_count);
    defer allocator.free(pin_mask);

    for (0..height_segs + 1) |row| {
        const frac = @as(f32, @floatFromInt(row)) / @as(f32, @floatFromInt(height_segs));
        const pos_y = -frac * height;
        const radius = top_r + (bot_r - top_r) * frac;
        for (0..ring_verts) |col| {
            const u_coord = @as(f32, @floatFromInt(col)) / @as(f32, @floatFromInt(radial_segs));
            const wrap_col = col % radial_segs;
            const angle = (@as(f32, @floatFromInt(wrap_col)) / @as(f32, @floatFromInt(radial_segs))) * (2.0 * std.math.pi);
            const sin_a = @sin(angle);
            const cos_a = @cos(angle);
            const vert_idx = row * ring_verts + col;
            vertices[vert_idx] = .{
                .px = radius * sin_a,
                .py = pos_y,
                .pz = radius * cos_a,
                .nx = sin_a,
                .ny = 0.0,
                .nz = cos_a,
                .u = u_coord,
                .v = frac,
            };
            pin_mask[vert_idx] = switch (spec.pin_mode) {
                .top => row == 0,
                .top_corners => row == 0 and (wrap_col == 0 or wrap_col == radial_segs / 2),
                .left => wrap_col == 0,
                .top_and_bottom => row == 0 or row == height_segs,
                .none => false,
            };
        }
    }

    var cursor: usize = 0;
    for (0..height_segs) |row| {
        for (0..radial_segs) |col| {
            const top_left: u32 = @intCast(row * ring_verts + col);
            const top_right = top_left + 1;
            const bot_left: u32 = @intCast((row + 1) * ring_verts + col);
            const bot_right = bot_left + 1;
            // Outward CCW winding: (bot_left - top_left) x (top_right - top_left) points outward!
            if ((row + col) % 2 == 0) {
                indices[cursor..][0..6].* = .{ top_left, bot_left, top_right, top_right, bot_left, bot_right };
            } else {
                indices[cursor..][0..6].* = .{ top_left, bot_left, bot_right, top_left, bot_right, top_right };
            }
            cursor += 6;
        }
    }

    return buildFromRawBuffers(allocator, vertices, indices, pin_mask, null, null, null, spec);
}

fn buildSkirt(allocator: Allocator, spec: PresetSpec) !GarmentTopology {
    const radial_segs = std.math.clamp(spec.cols, 12, 96);
    const height_segs = std.math.clamp(spec.rows, 4, 128);
    const height = if (std.math.isFinite(spec.height) and spec.height > 0.05) spec.height else 0.55;
    const waist_r = if (std.math.isFinite(spec.top_radius) and spec.top_radius > 0.02) spec.top_radius else 0.16;
    const hem_r = if (std.math.isFinite(spec.bottom_radius) and spec.bottom_radius > waist_r)
        spec.bottom_radius
    else
        waist_r * 1.95;

    const ring_verts = radial_segs + 1;
    const vert_count: usize = @as(usize, ring_verts) * (height_segs + 1);
    const tri_count: usize = @as(usize, radial_segs) * height_segs * 2;
    const vertices = try allocator.alloc(Vertex, vert_count);
    errdefer allocator.free(vertices);
    const indices = try allocator.alloc(u32, tri_count * 3);
    errdefer allocator.free(indices);
    const pin_mask = try allocator.alloc(bool, vert_count);
    defer allocator.free(pin_mask);

    for (0..height_segs + 1) |row| {
        const frac = @as(f32, @floatFromInt(row)) / @as(f32, @floatFromInt(height_segs));
        const pos_y = -frac * height;
        // Smooth bell flare with subtle pleated wave near the hem.
        const flare = waist_r + (hem_r - waist_r) * std.math.pow(f32, frac, 1.15);
        const pleat_amp = (hem_r - waist_r) * 0.06 * frac * frac;
        for (0..ring_verts) |col| {
            const u_coord = @as(f32, @floatFromInt(col)) / @as(f32, @floatFromInt(radial_segs));
            const wrap_col = col % radial_segs;
            const angle = (@as(f32, @floatFromInt(wrap_col)) / @as(f32, @floatFromInt(radial_segs))) * (2.0 * std.math.pi);
            const pleat = @sin(angle * 8.0) * pleat_amp;
            const radius = flare + pleat;
            const sin_a = @sin(angle);
            const cos_a = @cos(angle);
            const vert_idx = row * ring_verts + col;
            vertices[vert_idx] = .{
                .px = radius * sin_a * 1.06,
                .py = pos_y,
                .pz = radius * cos_a * 0.94,
                .nx = sin_a,
                .ny = 0.0,
                .nz = cos_a,
                .u = u_coord,
                .v = frac,
            };
            pin_mask[vert_idx] = switch (spec.pin_mode) {
                .top => row == 0,
                .top_corners => row == 0 and (wrap_col == 0 or wrap_col == radial_segs / 2),
                .left => wrap_col == 0,
                .top_and_bottom => row == 0 or row == height_segs,
                .none => false,
            };
        }
    }

    var cursor: usize = 0;
    for (0..height_segs) |row| {
        for (0..radial_segs) |col| {
            const top_left: u32 = @intCast(row * ring_verts + col);
            const top_right = top_left + 1;
            const bot_left: u32 = @intCast((row + 1) * ring_verts + col);
            const bot_right = bot_left + 1;
            if ((row + col) % 2 == 0) {
                indices[cursor..][0..6].* = .{ top_left, bot_left, top_right, top_right, bot_left, bot_right };
            } else {
                indices[cursor..][0..6].* = .{ top_left, bot_left, bot_right, top_left, bot_right, top_right };
            }
            cursor += 6;
        }
    }

    return buildFromRawBuffers(allocator, vertices, indices, pin_mask, null, null, null, spec);
}

/// Build a continuous, manifold, zero-hole bifurcated pair of pants / tights /
/// leggings (`y = 0` at waist down to `y = -height` at ankles).
///
/// Every interior edge on the pelvis, crotch gusset, and both legs has exact
/// valence 2 and consistent outward CCW winding.
fn buildPants(allocator: Allocator, spec: PresetSpec) !GarmentTopology {
    const half_loop = std.math.clamp(spec.cols / 2, 6, 48);
    const waist_segs = half_loop * 2;
    const total_rows = std.math.clamp(spec.rows, 8, 128);
    const pelvis_rows = @max(@as(u32, 3), total_rows / 4);
    const leg_rows = total_rows - pelvis_rows;
    // Match crotch gusset subdivision density to the leg circumference so triangles stay uniform.
    const gusset_inner: u32 = @max(@as(u32, 2), half_loop / 2);
    const leg_ring_segs = half_loop + 1 + gusset_inner;

    const height = if (std.math.isFinite(spec.height) and spec.height > 0.2) spec.height else 0.94;
    const waist_r = if (std.math.isFinite(spec.top_radius) and spec.top_radius > 0.05) spec.top_radius else 0.165;
    const ankle_r = if (std.math.isFinite(spec.bottom_radius) and spec.bottom_radius > 0.015) spec.bottom_radius else 0.052;

    const rise = height * 0.23;
    const leg_len = height - rise;
    // Tailored human waist-to-hip proportions: smooth fitted contour without baggy hip overhangs.
    const pelvis_rx = waist_r * 1.06;
    const pelvis_rz = waist_r * 0.78;
    const hip_offset = waist_r * 0.56;
    const thigh_r = waist_r * 0.52;

    var verts: std.ArrayList(Vertex) = .empty;
    defer verts.deinit(allocator);
    var tris: std.ArrayList(u32) = .empty;
    defer tris.deinit(allocator);
    var pins: std.ArrayList(bool) = .empty;
    defer pins.deinit(allocator);

    // 1. Pelvis / waist rings: rows 0 .. pelvis_rows (inclusive).
    // Row `row` has `waist_segs` vertices (angle 0 = front +Z, pi/2 = right +X, pi = back -Z, 3pi/2 = left -X).
    for (0..pelvis_rows + 1) |row| {
        const frac = @as(f32, @floatFromInt(row)) / @as(f32, @floatFromInt(pelvis_rows));
        const pos_y = -frac * rise;
        // Natural waist-to-hip contour: tapers softly from waist out over iliac/glutes.
        const hip_curve = 1.0 + 0.08 * @sin(frac * std.math.pi * 0.85);
        const rx = pelvis_rx * hip_curve;
        const rz = pelvis_rz * hip_curve;
        for (0..waist_segs) |col| {
            const angle = (@as(f32, @floatFromInt(col)) / @as(f32, @floatFromInt(waist_segs))) * (2.0 * std.math.pi);
            const sin_a = @sin(angle);
            const cos_a = @cos(angle);
            // Pinch front (col == 0) and back (col == half_loop) slightly inward at the crotch split.
            const center_pinch = if (row == pelvis_rows) (1.0 - 0.18 * (cos_a * cos_a)) else 1.0;
            const pos_x = rx * sin_a;
            const pos_z = rz * cos_a * center_pinch;
            const normal = math3.normalizeOr(.{ sin_a / rx, 0.0, cos_a / rz }, .{ sin_a, 0.0, cos_a });
            try verts.append(allocator, .{
                .px = pos_x,
                .py = pos_y,
                .pz = pos_z,
                .nx = normal[0],
                .ny = normal[1],
                .nz = normal[2],
                .u = @as(f32, @floatFromInt(col)) / @as(f32, @floatFromInt(waist_segs)),
                .v = frac * 0.24,
            });
            try pins.append(allocator, switch (spec.pin_mode) {
                .top, .top_and_bottom => row == 0,
                .top_corners => row == 0 and (col == 0 or col == half_loop),
                .left => col == 0,
                .none => false,
            });
        }
    }

    // Connect pelvis bands (outward CCW winding).
    for (0..pelvis_rows) |row| {
        for (0..waist_segs) |col| {
            const next_col = (col + 1) % waist_segs;
            const top_l: u32 = @intCast(row * waist_segs + col);
            const top_r: u32 = @intCast(row * waist_segs + next_col);
            const bot_l: u32 = @intCast((row + 1) * waist_segs + col);
            const bot_r: u32 = @intCast((row + 1) * waist_segs + next_col);
            if ((row + col) % 2 == 0) {
                try tris.appendSlice(allocator, &.{ top_l, bot_l, top_r, top_r, bot_l, bot_r });
            } else {
                try tris.appendSlice(allocator, &.{ top_l, bot_l, bot_r, top_l, bot_r, top_r });
            }
        }
    }

    // 2. Shared interior crotch gusset vertices (`gusset_inner` vertices from back -Z toward front +Z at x = 0).
    const pelvis_bot_base: u32 = pelvis_rows * waist_segs;
    const front_crotch_idx = pelvis_bot_base + 0;
    const back_crotch_idx = pelvis_bot_base + half_loop;
    const front_z = verts.items[front_crotch_idx].pz;
    const back_z = verts.items[back_crotch_idx].pz;

    const gusset_indices = try allocator.alloc(u32, gusset_inner);
    defer allocator.free(gusset_indices);
    for (0..gusset_inner) |gus_idx| {
        const gus_frac = @as(f32, @floatFromInt(gus_idx + 1)) / @as(f32, @floatFromInt(gusset_inner + 1));
        const pos_z = back_z + (front_z - back_z) * gus_frac;
        const arch = @sin(gus_frac * std.math.pi);
        const pos_y = -rise - 0.018 * arch;
        gusset_indices[gus_idx] = @intCast(verts.items.len);
        try verts.append(allocator, .{
            .px = 0.0,
            .py = pos_y,
            .pz = pos_z,
            .nx = 0.0,
            .ny = -1.0,
            .nz = 0.0,
            .u = 0.5,
            .v = 0.25,
        });
        try pins.append(allocator, false);
    }

    // 3. Build right leg (side = +1) and left leg (side = -1) sharing the exact crotch seam!
    var prev_ring = try allocator.alloc(u32, leg_ring_segs);
    defer allocator.free(prev_ring);
    var curr_ring = try allocator.alloc(u32, leg_ring_segs);
    defer allocator.free(curr_ring);
    var top_ring_angles = try allocator.alloc(f32, leg_ring_segs);
    defer allocator.free(top_ring_angles);

    inline for (.{ @as(f32, 1.0), @as(f32, -1.0) }) |side| {
        const leg_cx = side * hip_offset;
        if (side > 0.0) {
            // Right leg (+X): front(0) -> outer right(1..half_loop-1) -> back(half_loop) -> gusset(0..gusset_inner-1) -> front(0).
            for (0..half_loop + 1) |idx| {
                prev_ring[idx] = pelvis_bot_base + @as(u32, @intCast(idx));
            }
            for (0..gusset_inner) |gus_idx| {
                prev_ring[half_loop + 1 + gus_idx] = gusset_indices[gus_idx];
            }
        } else {
            // Left leg (-X): back(half_loop) -> outer left(half_loop+1..waist_segs-1) -> front(0) -> gusset(reverse) -> back(half_loop).
            for (0..half_loop) |idx| {
                prev_ring[idx] = pelvis_bot_base + @as(u32, @intCast(half_loop + idx));
            }
            prev_ring[half_loop] = front_crotch_idx;
            for (0..gusset_inner) |gus_idx| {
                prev_ring[half_loop + 1 + gus_idx] = gusset_indices[gusset_inner - 1 - gus_idx];
            }
        }

        // Compute the angular coordinate of every vertex on the top ring relative to `leg_cx`,
        // unwrapped monotonically so blending to uniform leg-ring spacing never twists.
        for (0..leg_ring_segs) |idx| {
            const top_v = verts.items[prev_ring[idx]];
            var ang = std.math.atan2(top_v.px - leg_cx, top_v.pz);
            if (idx > 0) {
                while (ang < top_ring_angles[idx - 1]) ang += 2.0 * std.math.pi;
            }
            top_ring_angles[idx] = ang;
        }
        const base_angle = top_ring_angles[0];

        for (1..leg_rows + 1) |lrow| {
            const leg_frac = @as(f32, @floatFromInt(lrow)) / @as(f32, @floatFromInt(leg_rows));
            const pos_y = -rise - leg_frac * leg_len;
            const leg_r = anatomicalLegRadius(thigh_r, ankle_r, leg_frac);
            // Resolution-independent smooth transition from hip/crotch loop into circular thigh tube.
            const blend_raw = @min(1.0, leg_frac / 0.14);
            const blend = blend_raw * blend_raw * (3.0 - 2.0 * blend_raw);
            const target_cx = side * (hip_offset * (1.0 - 0.06 * leg_frac));

            for (0..leg_ring_segs) |idx| {
                const uniform_ang = base_angle + (@as(f32, @floatFromInt(idx)) / @as(f32, @floatFromInt(leg_ring_segs))) * (2.0 * std.math.pi);
                const angle = top_ring_angles[idx] + (uniform_ang - top_ring_angles[idx]) * blend;
                const sin_a = @sin(angle);
                const cos_a = @cos(angle);
                const circle_x = target_cx + leg_r * sin_a;
                const circle_z = leg_r * cos_a;
                const top_v = verts.items[prev_ring[idx]];
                const pos_x = top_v.px + (circle_x - top_v.px) * blend;
                const pos_z = top_v.pz + (circle_z - top_v.pz) * blend;
                const radial = math3.normalizeOr(.{ pos_x - target_cx, 0.0, pos_z }, .{ sin_a, 0.0, cos_a });

                curr_ring[idx] = @intCast(verts.items.len);
                try verts.append(allocator, .{
                    .px = pos_x,
                    .py = pos_y,
                    .pz = pos_z,
                    .nx = radial[0],
                    .ny = radial[1],
                    .nz = radial[2],
                    .u = @as(f32, @floatFromInt(idx)) / @as(f32, @floatFromInt(leg_ring_segs)),
                    .v = 0.24 + leg_frac * 0.76,
                });
                try pins.append(allocator, spec.pin_mode == .top_and_bottom and lrow == leg_rows);
            }

            // Connect prev_ring -> curr_ring (outward CCW).
            for (0..leg_ring_segs) |idx| {
                const next_idx = (idx + 1) % leg_ring_segs;
                const top_l = prev_ring[idx];
                const top_r = prev_ring[next_idx];
                const bot_l = curr_ring[idx];
                const bot_r = curr_ring[next_idx];
                if ((lrow + idx) % 2 == 0) {
                    try tris.appendSlice(allocator, &.{ top_l, bot_l, top_r, top_r, bot_l, bot_r });
                } else {
                    try tris.appendSlice(allocator, &.{ top_l, bot_l, bot_r, top_l, bot_r, top_r });
                }
            }

            @memcpy(prev_ring, curr_ring);
        }
    }

    const owned_verts = try verts.toOwnedSlice(allocator);
    errdefer allocator.free(owned_verts);
    const owned_tris = try tris.toOwnedSlice(allocator);
    errdefer allocator.free(owned_tris);

    return buildFromRawBuffers(allocator, owned_verts, owned_tris, pins.items, null, null, null, spec);
}

/// Smooth anatomical leg radius from upper thigh (`frac = 0`) through knee (`0.46`)
/// and calf (`0.68`) to ankle (`1.0`).
fn anatomicalLegRadius(thigh_r: f32, ankle_r: f32, frac: f32) f32 {
    const base = thigh_r + (ankle_r - thigh_r) * std.math.pow(f32, frac, 0.85);
    // Subtle calf fullness around frac = 0.66 and slight knee contour around 0.45.
    const calf_bump = (thigh_r - ankle_r) * 0.14 * @exp(-std.math.pow(f32, (frac - 0.66) / 0.16, 2.0));
    return @max(ankle_r * 0.85, base + calf_bump);
}

// ─── Core Topology Builder (Welding + Constraints + LRA) ────────────────────

const EdgeKey = packed struct(u64) {
    lo: u32,
    hi: u32,

    fn make(first: u32, second: u32) EdgeKey {
        return if (first < second) .{ .lo = first, .hi = second } else .{ .lo = second, .hi = first };
    }
};

const EdgeAdjacency = struct {
    /// Opposite vertex of triangle 0 (`(p0, p1, opp0)` in edge orientation `(e0, e1)`).
    tri0_e0: u32,
    tri0_e1: u32,
    tri0_opp: u32,
    /// Opposite vertex of triangle 1 if this is an interior edge.
    tri1_opp: ?u32 = null,
};

/// Weld and build a topology. On success it owns `vertices` and `indices`; on
/// an error the caller still owns them (every caller frees them in its own
/// `errdefer`, so freeing them here too was a double free on any refusal).
fn buildFromRawBuffers(
    allocator: Allocator,
    vertices: []Vertex,
    indices: []u32,
    pin_mask_opt: ?[]const bool,
    tether_opt: ?[]const f32,
    skin_joints_opt: ?[]const [4]u16,
    skin_weights_opt: ?[]const [4]f32,
    spec: PresetSpec,
) !GarmentTopology {
    if (vertices.len > max_raw_elements or indices.len / 3 > max_raw_elements) return error.TooManyParticles;
    // 1. Weld coincident positions into unique simulation particles so UV seams never rip.
    const render_to_sim = try allocator.alloc(u32, vertices.len);
    errdefer allocator.free(render_to_sim);

    var rest_positions_list: std.ArrayList(Vec3) = .empty;
    defer rest_positions_list.deinit(allocator);
    var sim_pinned_list: std.ArrayList(bool) = .empty;
    defer sim_pinned_list.deinit(allocator);
    var sim_tether_list: std.ArrayList(f32) = .empty;
    defer sim_tether_list.deinit(allocator);
    var sim_joints_list: std.ArrayList([4]u16) = .empty;
    defer sim_joints_list.deinit(allocator);
    var sim_weights_list: std.ArrayList([4]f32) = .empty;
    defer sim_weights_list.deinit(allocator);

    var weld_buckets: std.AutoHashMapUnmanaged(math3.WeldCell, std.ArrayListUnmanaged(u32)) = .empty;
    defer {
        var iter = weld_buckets.valueIterator();
        while (iter.next()) |bucket| bucket.deinit(allocator);
        weld_buckets.deinit(allocator);
    }

    const inv_cell = 1.0 / (weld_epsilon * 2.0);
    const weld_eps_sq = weld_epsilon * weld_epsilon;

    for (vertices, 0..) |vert, vert_idx| {
        const pos: Vec3 = .{ vert.px, vert.py, vert.pz };
        // NaN or infinity in a stranger's glTF (or a node scale that overflows it)
        // has no weld cell, and no garment can be simulated from it.
        const base = math3.weldCell(pos, inv_cell) orelse return error.InvalidMesh;

        var found: ?u32 = null;
        var dz: i64 = -1;
        outer: while (dz <= 1) : (dz += 1) {
            var dy: i64 = -1;
            while (dy <= 1) : (dy += 1) {
                var dx: i64 = -1;
                while (dx <= 1) : (dx += 1) {
                    const key: math3.WeldCell = .{ base[0] + dx, base[1] + dy, base[2] + dz };
                    if (weld_buckets.getPtr(key)) |bucket| {
                        for (bucket.items) |sim_idx| {
                            if (math3.distSq(rest_positions_list.items[sim_idx], pos) <= weld_eps_sq) {
                                found = sim_idx;
                                break :outer;
                            }
                        }
                    }
                }
            }
        }

        const vert_pinned = if (pin_mask_opt) |mask| (vert_idx < mask.len and mask[vert_idx]) else false;
        const vert_tether = if (tether_opt) |tethers| (if (vert_idx < tethers.len) tethers[vert_idx] else std.math.inf(f32)) else std.math.inf(f32);

        if (found) |sim_idx| {
            render_to_sim[vert_idx] = sim_idx;
            if (vert_pinned) sim_pinned_list.items[sim_idx] = true;
            sim_tether_list.items[sim_idx] = @min(sim_tether_list.items[sim_idx], vert_tether);
        } else {
            const sim_idx: u32 = @intCast(rest_positions_list.items.len);
            try rest_positions_list.append(allocator, pos);
            try sim_pinned_list.append(allocator, vert_pinned);
            try sim_tether_list.append(allocator, vert_tether);
            if (skin_joints_opt) |joints| {
                try sim_joints_list.append(allocator, joints[vert_idx]);
                try sim_weights_list.append(allocator, skin_weights_opt.?[vert_idx]);
            }
            const cell_key = base;
            const entry = try weld_buckets.getOrPut(allocator, cell_key);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(allocator, sim_idx);
            render_to_sim[vert_idx] = sim_idx;
        }
    }

    const particle_count = rest_positions_list.items.len;
    if (particle_count > max_particles) return error.TooManyParticles;

    // Fallback pin selection for arbitrary uncoloured meshes based on `spec.pin_mode`.
    if (pin_mask_opt == null and spec.pin_mode != .none and particle_count > 0) {
        var min_y: f32 = std.math.inf(f32);
        var max_y: f32 = -std.math.inf(f32);
        var min_x: f32 = std.math.inf(f32);
        var max_x: f32 = -std.math.inf(f32);
        for (rest_positions_list.items) |pos| {
            min_y = @min(min_y, pos[1]);
            max_y = @max(max_y, pos[1]);
            min_x = @min(min_x, pos[0]);
            max_x = @max(max_x, pos[0]);
        }
        const span_y = @max(max_y - min_y, 1e-4);
        const span_x = @max(max_x - min_x, 1e-4);
        const tol_y = span_y * 0.015;
        const tol_x = span_x * 0.015;
        for (rest_positions_list.items, 0..) |pos, sim_idx| {
            const is_pinned = switch (spec.pin_mode) {
                .top => pos[1] >= max_y - tol_y,
                .top_corners => pos[1] >= max_y - tol_y and (pos[0] <= min_x + tol_x or pos[0] >= max_x - tol_x),
                .left => pos[0] <= min_x + tol_x,
                .top_and_bottom => pos[1] >= max_y - tol_y or pos[1] <= min_y + tol_y,
                .none => false,
            };
            if (is_pinned) sim_pinned_list.items[sim_idx] = true;
        }
    }

    // 2. Build welded triangles, compute area-weighted masses, and record edge adjacency.
    var sim_tris_list: std.ArrayList([3]u32) = .empty;
    defer sim_tris_list.deinit(allocator);
    const area_masses = try allocator.alloc(f32, particle_count);
    defer allocator.free(area_masses);
    @memset(area_masses, 0.0);

    var edge_map: std.AutoArrayHashMapUnmanaged(EdgeKey, EdgeAdjacency) = .empty;
    defer edge_map.deinit(allocator);

    const density = if (std.math.isFinite(spec.density) and spec.density > 1e-4) spec.density else 0.22;
    var tri_cursor: usize = 0;
    while (tri_cursor + 2 < indices.len) : (tri_cursor += 3) {
        const r0 = indices[tri_cursor + 0];
        const r1 = indices[tri_cursor + 1];
        const r2 = indices[tri_cursor + 2];
        if (r0 >= vertices.len or r1 >= vertices.len or r2 >= vertices.len) continue;
        const p0 = render_to_sim[r0];
        const p1 = render_to_sim[r1];
        const p2 = render_to_sim[r2];
        if (p0 == p1 or p1 == p2 or p2 == p0) continue;

        const pos0 = rest_positions_list.items[p0];
        const pos1 = rest_positions_list.items[p1];
        const pos2 = rest_positions_list.items[p2];
        const tri_area = 0.5 * math3.len(math3.cross(math3.sub(pos1, pos0), math3.sub(pos2, pos0)));
        if (!(tri_area > 1e-10)) continue;

        try sim_tris_list.append(allocator, .{ p0, p1, p2 });
        const vertex_mass = (tri_area * density) / 3.0;
        area_masses[p0] += vertex_mass;
        area_masses[p1] += vertex_mass;
        area_masses[p2] += vertex_mass;

        const tri_edges = [3][3]u32{
            .{ p0, p1, p2 },
            .{ p1, p2, p0 },
            .{ p2, p0, p1 },
        };
        for (tri_edges) |edge_tri| {
            const key = EdgeKey.make(edge_tri[0], edge_tri[1]);
            const entry = try edge_map.getOrPut(allocator, key);
            if (!entry.found_existing) {
                entry.value_ptr.* = .{
                    .tri0_e0 = edge_tri[0],
                    .tri0_e1 = edge_tri[1],
                    .tri0_opp = edge_tri[2],
                };
            } else if (entry.value_ptr.tri1_opp == null and edge_tri[2] != entry.value_ptr.tri0_opp) {
                entry.value_ptr.tri1_opp = edge_tri[2];
            }
        }
    }

    // 3. Convert areal masses to inverse masses (pinned -> 0).
    const inv_masses = try allocator.alloc(f32, particle_count);
    errdefer allocator.free(inv_masses);
    const base_inv_masses = try allocator.alloc(f32, particle_count);
    errdefer allocator.free(base_inv_masses);

    var avg_mass: f32 = 0.0;
    var mass_count: usize = 0;
    for (area_masses) |mass| {
        if (mass > 0.0) {
            avg_mass += mass;
            mass_count += 1;
        }
    }
    const fallback_mass = if (mass_count > 0) avg_mass / @as(f32, @floatFromInt(mass_count)) else 0.005;

    for (0..particle_count) |sim_idx| {
        const mass = @max(if (area_masses[sim_idx] > 0.0) area_masses[sim_idx] else fallback_mass, 1e-5);
        base_inv_masses[sim_idx] = 1.0 / mass;
        inv_masses[sim_idx] = if (sim_pinned_list.items[sim_idx]) 0.0 else base_inv_masses[sim_idx];
    }

    // 4. Extract structural stretch edges, shear diagonal edges, and signed dihedral bend quads.
    var stretch_list: std.ArrayList(StretchEdge) = .empty;
    defer stretch_list.deinit(allocator);
    var bend_list: std.ArrayList(BendQuad) = .empty;
    defer bend_list.deinit(allocator);

    var edge_len_sum: f64 = 0.0;
    for (edge_map.keys()) |key| {
        const rest_len = math3.dist(rest_positions_list.items[key.lo], rest_positions_list.items[key.hi]);
        if (!(rest_len > 1e-6)) continue;
        try stretch_list.append(allocator, .{
            .p0 = key.lo,
            .p1 = key.hi,
            .rest_len = rest_len,
            .is_shear = false,
        });
        edge_len_sum += rest_len;
    }
    const structural_edge_count: u32 = @intCast(stretch_list.items.len);
    const mean_edge_len: f32 = if (structural_edge_count > 0)
        @floatCast(edge_len_sum / @as(f64, @floatFromInt(structural_edge_count)))
    else
        0.05;

    // Cross-quad shear diagonals + dihedral bending quads on every interior edge.
    var shear_seen: std.AutoHashMapUnmanaged(EdgeKey, void) = .empty;
    defer shear_seen.deinit(allocator);

    for (edge_map.values()) |adj| {
        const opp1 = adj.tri1_opp orelse continue;
        const e0 = adj.tri0_e0;
        const e1 = adj.tri0_e1;
        const opp0 = adj.tri0_opp;
        if (opp0 == opp1 or opp0 == e0 or opp0 == e1 or opp1 == e0 or opp1 == e1) continue;

        const angle = computeDihedralAngle(
            rest_positions_list.items[e0],
            rest_positions_list.items[e1],
            rest_positions_list.items[opp0],
            rest_positions_list.items[opp1],
        );
        try bend_list.append(allocator, .{
            .p0 = e0,
            .p1 = e1,
            .p2 = opp0,
            .p3 = opp1,
            .rest_angle = angle,
        });

        // Add opposite-vertex diagonal as a soft shear edge (if not already a structural edge).
        const shear_key = EdgeKey.make(opp0, opp1);
        if (!edge_map.contains(shear_key) and !shear_seen.contains(shear_key)) {
            const diag_len = math3.dist(rest_positions_list.items[opp0], rest_positions_list.items[opp1]);
            if (diag_len > 1e-6 and diag_len <= mean_edge_len * 2.6) {
                try shear_seen.put(allocator, shear_key, {});
                try stretch_list.append(allocator, .{
                    .p0 = shear_key.lo,
                    .p1 = shear_key.hi,
                    .rest_len = diag_len,
                    .is_shear = true,
                });
            }
        }
    }

    // 5. Compute Long-Range Attachment (LRA) tethers via Dijkstra over structural edges.
    const lra_tethers = try buildLraTethers(
        allocator,
        particle_count,
        stretch_list.items[0..structural_edge_count],
        inv_masses,
        spec.lra_slack,
    );
    errdefer allocator.free(lra_tethers);

    // 6. Recompute smooth welded initial normals on `vertices`.
    recomputeWeldedNormals(vertices, indices, render_to_sim, rest_positions_list.items, sim_tris_list.items, allocator);

    const rest_positions = try rest_positions_list.toOwnedSlice(allocator);
    errdefer allocator.free(rest_positions);
    const tether_radii = try sim_tether_list.toOwnedSlice(allocator);
    errdefer allocator.free(tether_radii);
    const sim_triangles = try sim_tris_list.toOwnedSlice(allocator);
    errdefer allocator.free(sim_triangles);
    const stretch_edges = try stretch_list.toOwnedSlice(allocator);
    errdefer allocator.free(stretch_edges);
    const bend_quads = try bend_list.toOwnedSlice(allocator);
    errdefer allocator.free(bend_quads);

    const skin_joints: ?[][4]u16 = if (skin_joints_opt != null) try sim_joints_list.toOwnedSlice(allocator) else null;
    errdefer if (skin_joints) |joints| allocator.free(joints);
    const skin_weights: ?[][4]f32 = if (skin_weights_opt != null) try sim_weights_list.toOwnedSlice(allocator) else null;

    return .{
        .allocator = allocator,
        .render_vertices = vertices,
        .indices = indices,
        .render_to_sim = render_to_sim,
        .rest_positions = rest_positions,
        .inv_masses = inv_masses,
        .base_inv_masses = base_inv_masses,
        .tether_radii = tether_radii,
        .skin_joints = skin_joints,
        .skin_weights = skin_weights,
        .sim_triangles = sim_triangles,
        .stretch_edges = stretch_edges,
        .structural_edge_count = structural_edge_count,
        .bend_quads = bend_quads,
        .lra_tethers = lra_tethers,
        .mean_edge_len = mean_edge_len,
    };
}

/// Signed dihedral angle in `[-pi, pi]` between triangle `(p0, p1, p2)` and
/// triangle `(p1, p0, p3)` across shared edge `(p0, p1)`. Zero when coplanar
/// with matching normals; positive when folding toward the normals' side.
pub fn computeDihedralAngle(p0: Vec3, p1: Vec3, p2: Vec3, p3: Vec3) f32 {
    const edge = math3.sub(p1, p0);
    const edge_len = math3.len(edge);
    if (!(edge_len > 1e-7)) return 0.0;
    const edge_hat = math3.scale(edge, 1.0 / edge_len);
    const n1 = math3.normalizeOr(math3.cross(edge, math3.sub(p2, p0)), .{ 0, 1, 0 });
    const n2 = math3.normalizeOr(math3.cross(math3.sub(p3, p0), edge), .{ 0, 1, 0 });
    const cos_phi = std.math.clamp(math3.dot(n1, n2), -1.0, 1.0);
    const sin_phi = math3.dot(math3.cross(n2, n1), edge_hat);
    return std.math.atan2(sin_phi, cos_phi);
}

fn buildLraTethers(
    allocator: Allocator,
    particle_count: usize,
    structural_edges: []const StretchEdge,
    inv_masses: []const f32,
    slack: f32,
) ![]LraTether {
    // Check if there are any pinned anchors at all.
    var pin_count: usize = 0;
    for (inv_masses) |inv_mass| {
        if (inv_mass == 0.0) pin_count += 1;
    }
    if (pin_count == 0 or particle_count == 0) return try allocator.alloc(LraTether, 0);

    // Build CSR adjacency list for deterministic multi-source Dijkstra.
    const deg = try allocator.alloc(u32, particle_count + 1);
    defer allocator.free(deg);
    @memset(deg, 0);
    for (structural_edges) |edge| {
        deg[edge.p0 + 1] += 1;
        deg[edge.p1 + 1] += 1;
    }
    for (1..particle_count + 1) |idx| deg[idx] += deg[idx - 1];

    const AdjEntry = struct { neighbor: u32, length: f32 };
    const adj_buf = try allocator.alloc(AdjEntry, deg[particle_count]);
    defer allocator.free(adj_buf);
    const cursor = try allocator.alloc(u32, particle_count);
    defer allocator.free(cursor);
    @memcpy(cursor, deg[0..particle_count]);
    for (structural_edges) |edge| {
        adj_buf[cursor[edge.p0]] = .{ .neighbor = edge.p1, .length = edge.rest_len };
        cursor[edge.p0] += 1;
        adj_buf[cursor[edge.p1]] = .{ .neighbor = edge.p0, .length = edge.rest_len };
        cursor[edge.p1] += 1;
    }

    const best_dist = try allocator.alloc(f32, particle_count);
    defer allocator.free(best_dist);
    const nearest_anchor = try allocator.alloc(u32, particle_count);
    defer allocator.free(nearest_anchor);
    @memset(best_dist, std.math.inf(f32));
    @memset(nearest_anchor, std.math.maxInt(u32));

    const HeapNode = struct {
        dist: f32,
        node: u32,
        fn less(_: void, left: @This(), right: @This()) std.math.Order {
            if (left.dist < right.dist) return .lt;
            if (left.dist > right.dist) return .gt;
            return std.math.order(left.node, right.node);
        }
    };
    var queue: std.PriorityQueue(HeapNode, void, HeapNode.less) = .empty;
    defer queue.deinit(allocator);

    for (inv_masses, 0..) |inv_mass, idx| {
        if (inv_mass == 0.0) {
            best_dist[idx] = 0.0;
            nearest_anchor[idx] = @intCast(idx);
            try queue.push(allocator, .{ .dist = 0.0, .node = @intCast(idx) });
        }
    }

    while (queue.pop()) |top| {
        if (top.dist > best_dist[top.node]) continue;
        const start = deg[top.node];
        const end = deg[top.node + 1];
        for (adj_buf[start..end]) |edge| {
            const candidate = top.dist + edge.length;
            if (candidate < best_dist[edge.neighbor]) {
                best_dist[edge.neighbor] = candidate;
                nearest_anchor[edge.neighbor] = nearest_anchor[top.node];
                try queue.push(allocator, .{ .dist = candidate, .node = edge.neighbor });
            }
        }
    }

    const slack_scale = 1.0 + std.math.clamp(if (std.math.isFinite(slack)) slack else 0.08, 0.0, 0.5);
    var tethers: std.ArrayList(LraTether) = .empty;
    defer tethers.deinit(allocator);
    for (0..particle_count) |idx| {
        if (inv_masses[idx] == 0.0) continue;
        const anchor = nearest_anchor[idx];
        if (anchor == std.math.maxInt(u32)) continue;
        const geo_dist = best_dist[idx];
        if (!std.math.isFinite(geo_dist) or !(geo_dist > 1e-5)) continue;
        try tethers.append(allocator, .{
            .particle = @intCast(idx),
            .anchor = anchor,
            .max_dist = geo_dist * slack_scale,
        });
    }
    return tethers.toOwnedSlice(allocator);
}

fn recomputeWeldedNormals(
    vertices: []Vertex,
    _: []const u32,
    render_to_sim: []const u32,
    sim_positions: []const Vec3,
    sim_triangles: []const [3]u32,
    allocator: Allocator,
) void {
    const accum = allocator.alloc(Vec3, sim_positions.len) catch return;
    defer allocator.free(accum);
    @memset(accum, math3.zero);
    for (sim_triangles) |tri| {
        const pos0 = sim_positions[tri[0]];
        const pos1 = sim_positions[tri[1]];
        const pos2 = sim_positions[tri[2]];
        const area_normal = math3.cross(math3.sub(pos1, pos0), math3.sub(pos2, pos0));
        accum[tri[0]] = math3.add(accum[tri[0]], area_normal);
        accum[tri[1]] = math3.add(accum[tri[1]], area_normal);
        accum[tri[2]] = math3.add(accum[tri[2]], area_normal);
    }
    for (accum) |*norm| {
        norm.* = math3.normalizeOr(norm.*, .{ 0, 1, 0 });
    }
    for (vertices, 0..) |*vert, vert_idx| {
        const norm = accum[render_to_sim[vert_idx]];
        vert.nx = norm[0];
        vert.ny = norm[1];
        vert.nz = norm[2];
    }
}
