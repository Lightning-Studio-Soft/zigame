//! Real-time XPBD cloth simulation solver (`Simulation`):
//!
//! - Substepped Extended Position Based Dynamics (XPBD, Macklin et al. 2016)
//!   for unconditionally stable, stiffness-independent stretch, shear, and
//!   exact singularity-free signed dihedral-angle bending (Bridson / Grinspun).
//! - Long-Range Attachments (LRA) and skinned max-distance tethers.
//! - Per-triangle aerodynamic wind, lift, drag, and deterministic spatial gusts.
//! - Rest-space distance-filtered self-collision (vertex-vertex, vertex-triangle,
//!   and edge-edge) accelerated by a deterministic 3D counting-sort spatial hash
//!   rebuilt at broadphase intervals and resolved in every substep.
//! - Multi-garment layered cross-collision (`layer: 0..7`) so outer garments
//!   (skirts, jackets) glide strictly outside inner garments (tights, shirts).
//! - Swept substep-interpolated body collision against analytical colliders
//!   (tapered capsules, capsules, spheres, OBBs, planes) and dynamic/skinned
//!   triangle-mesh BVHs with angle-weighted pseudonormals, Coulomb friction,
//!   edge-midpoint chordal poke-through guards, and a final hard body projection
//!   pass guaranteeing zero mesh interpenetration.
const std = @import("std");
const math3 = @import("math3.zig");
const garment = @import("garment.zig");
const colliders_mod = @import("colliders.zig");
const spatial_hash = @import("spatial_hash.zig");
const Carry = @import("carry.zig").Carry;
const mesh_mod = @import("../scene/mesh/mesh.zig");

const Allocator = std.mem.Allocator;
const Vec3 = math3.Vec3;
const Aabb = math3.Aabb;
const GarmentTopology = garment.GarmentTopology;
const AnalyticalCollider = colliders_mod.AnalyticalCollider;
const MeshCollider = colliders_mod.MeshCollider;
const SpatialHash3D = spatial_hash.SpatialHash3D;
const Vertex = mesh_mod.Vertex;

/// Physical and solver settings for one cloth simulation.
pub const SimSettings = struct {
    gravity: Vec3 = .{ 0, -9.81, 0 },
    wind: Vec3 = .{ 0, 0, 0 },
    turbulence: f32 = 0.0,
    drag: f32 = 0.025,
    /// Stretch compliance (m²/N); smaller is stiffer (`1e-6` woven, `5e-5` stretchy spandex).
    stretch_compliance: f32 = 5e-6,
    /// Diagonal shear compliance; resists shearing while allowing natural compression folds.
    shear_compliance: f32 = 4e-5,
    /// Dihedral bending compliance (`5e-3` silk, `6e-4` knit/tights, `1e-5` heavy denim).
    bend_compliance: f32 = 6e-4,
    /// Rest-length scale (`0.95` snug compression fit, `1.0` tailored, `1.05` loose).
    shrink: f32 = 1.0,
    /// Collision envelope thickness in metres (body clearance = `0.5 * thickness`).
    thickness: f32 = 0.008,
    /// Exponential velocity damping per second.
    damping: f32 = 0.85,
    /// Coulomb friction coefficient against body surfaces and cloth layers.
    friction: f32 = 0.45,
    /// XPBD substeps per frame (default 8 -> 480 Hz at 60 FPS).
    substeps: u32 = 8,
    /// Enable cloth-against-self collision.
    self_collision: bool = true,
    /// Layer ordering (`0..7`): higher layers stay strictly outside lower layers.
    layer: u8 = 0,
    /// Maximum particle speed in m/s (numerical guard against teleports).
    max_speed: f32 = 18.0,
    /// Enable edge-midpoint chordal poke-through guard against curved limbs.
    chord_guard: bool = true,
    /// Whether the diagonal edges pull in every small step (`World.cloth_settles`). In every
    /// second one, as zigame 1.0 had it, each pull makes good two steps at once: a jerk that a
    /// skirt on a figure that stands never came to rest from. And whether a fast turn carries it along (`carry.zig`).
    settles: bool = true,

    /// These settings with every number a frame can step with: what is not
    /// finite takes its default, and each value is held to a range wider than
    /// the inspector's, so an authored value passes unchanged. Wind of 1e20 m/s
    /// (a script, a stranger's scene) filled the positions with NaN.
    pub fn sanitized(self: SimSettings) SimSettings {
        const defaults: SimSettings = .{};
        var out = self;
        out.gravity = clampedVec(self.gravity, defaults.gravity, max_wind_speed);
        out.wind = clampedVec(self.wind, defaults.wind, max_wind_speed);
        out.turbulence = clampedFloat(self.turbulence, defaults.turbulence, 0.0, max_wind_speed);
        out.drag = clampedFloat(self.drag, defaults.drag, 0.0, 10.0);
        out.stretch_compliance = clampedFloat(self.stretch_compliance, defaults.stretch_compliance, 0.0, 1.0);
        out.shear_compliance = clampedFloat(self.shear_compliance, defaults.shear_compliance, 0.0, 1.0);
        out.bend_compliance = clampedFloat(self.bend_compliance, defaults.bend_compliance, 0.0, 1.0);
        out.shrink = clampedFloat(self.shrink, defaults.shrink, 0.1, 10.0);
        out.thickness = clampedFloat(self.thickness, defaults.thickness, 0.0, 1.0);
        out.damping = clampedFloat(self.damping, defaults.damping, 0.0, 100.0);
        out.friction = clampedFloat(self.friction, defaults.friction, 0.0, 1.0);
        out.max_speed = clampedFloat(self.max_speed, defaults.max_speed, 1.0, 1000.0);
        return out;
    }
};

/// The fastest wind, turbulence or gravity a cloth steps with, in m/s (or m/s²).
pub const max_wind_speed: f32 = 100.0;
/// How far from the origin a pin, a grab or an impulse may reach, in metres:
/// past it a constraint's squared distance leaves `f32`.
pub const max_coordinate: f32 = 1.0e9;

fn clampedFloat(value: f32, default: f32, min: f32, max: f32) f32 {
    if (!std.math.isFinite(value)) return default;
    return std.math.clamp(value, min, max);
}

fn clampedVec(value: Vec3, default: Vec3, max_len: f32) Vec3 {
    if (!math3.isFinite(value)) return default;
    const biggest = @max(@abs(value[0]), @max(@abs(value[1]), @abs(value[2])));
    // Shorter than `max_len` whatever its direction: unchanged, to the bit.
    if (biggest <= max_len * 0.5) return value;
    // Divided by its largest lane first, so the length of 1e20 does not overflow.
    const unit_scaled = math3.scale(value, 1.0 / biggest);
    const unit_len = math3.len(unit_scaled);
    if (biggest * unit_len <= max_len) return value;
    return math3.scale(unit_scaled, max_len / unit_len);
}

fn withinReach(point: Vec3) bool {
    return math3.isFinite(point) and @abs(point[0]) <= max_coordinate and
        @abs(point[1]) <= max_coordinate and @abs(point[2]) <= max_coordinate;
}

/// Live diagnostics for one garment simulation.
pub const Stats = struct {
    particles: u32 = 0,
    triangles: u32 = 0,
    substeps: u32 = 0,
    body_contacts: u32 = 0,
    self_contacts: u32 = 0,
    layer_contacts: u32 = 0,
    /// Worst vertex penetration strictly inside raw body geometry at end of frame (metres, `0` = zero clipping).
    max_body_penetration: f32 = 0.0,
    /// Worst edge-midpoint penetration strictly inside raw body geometry at end of frame (metres).
    max_chord_penetration: f32 = 0.0,
    /// Worst self-collision overlap (metres below `thickness`).
    max_self_penetration: f32 = 0.0,
    /// Mean bend angle magnitude across interior edges (radians) — measures fold/wrinkle richness.
    mean_fold_angle: f32 = 0.0,
    /// Last frame simulation wall time in milliseconds.
    last_tick_ms: f64 = 0.0,
    /// Candidates the self-collision broadphase examined this frame (bounded by
    /// `max_broadphase_checks_per_particle` per gather pass).
    broadphase_checks: u64 = 0,
};

/// Self-collision pairs one gather pass may keep per particle. A normal cloth
/// keeps a few; a cloth collapsed into a few hash cells (a zero scale, a
/// teleport, a stranger's numbers) would otherwise keep n^2.
pub const max_self_pairs_per_particle: usize = 16;
/// Candidates one gather pass may examine per particle before it stops for
/// the frame: bounds the time the same collapse costs.
pub const max_broadphase_checks_per_particle: usize = 256;

/// One gathered particle-particle self-collision candidate.
const ParticlePair = struct {
    first: u32,
    second: u32,
};

/// One gathered particle-triangle self-collision candidate.
const ParticleTriPair = struct {
    particle: u32,
    tri_idx: u32,
};

/// One gathered non-adjacent edge-edge self-collision candidate.
const EdgeEdgePair = struct {
    edge_a: u32,
    edge_b: u32,
};

/// One gathered cross-garment particle-triangle contact (`outer` particle vs `inner` triangle).
pub const CrossTriPair = struct {
    outer_particle: u32,
    inner_tri: u32,
};

/// One gathered symmetric cross-garment contact (`inner` particle vs `outer` triangle).
/// Stops sharp inner creases/knees from poking through coarser outer garment faces.
pub const InnerTriPair = struct {
    inner_particle: u32,
    outer_tri: u32,
};

/// One gathered cross-garment particle-particle contact.
pub const CrossPointPair = struct {
    outer_particle: u32,
    inner_particle: u32,
};

/// Reusable scratch buffers for cross-garment layer collision (zero per-frame allocations).
pub const CrossScratch = struct {
    tri_pairs: std.ArrayList(CrossTriPair) = .empty,
    inner_tri_pairs: std.ArrayList(InnerTriPair) = .empty,
    point_pairs: std.ArrayList(CrossPointPair) = .empty,
    /// Where the points of both were before a push (`pushLayers`), as long as they have points.
    outer_before: std.ArrayList(Vec3) = .empty,
    inner_before: std.ArrayList(Vec3) = .empty,
    /// 1, or -1 where the mesh of the outer one faces against that of the inner one (`facingOf`).
    facing: f32 = 1,
    /// 1, or -1 where the outer one belongs on the side that the inner one faces away from (`sideOf`).
    side: f32 = 1,

    pub fn deinit(self: *CrossScratch, allocator: Allocator) void {
        self.tri_pairs.deinit(allocator);
        self.inner_tri_pairs.deinit(allocator);
        self.point_pairs.deinit(allocator);
        self.outer_before.deinit(allocator);
        self.inner_before.deinit(allocator);
    }

    pub fn clear(self: *CrossScratch) void {
        self.tri_pairs.clearRetainingCapacity();
        self.inner_tri_pairs.clearRetainingCapacity();
        self.point_pairs.clearRetainingCapacity();
    }
};

/// Complete live runtime state of one simulated cloth garment.
pub const Simulation = struct {
    allocator: Allocator,
    topology: GarmentTopology,
    settings: SimSettings,
    /// Current world-space particle positions.
    positions: []Vec3,
    /// Previous substep positions (XPBD velocity derivation).
    prev_positions: []Vec3,
    /// Current world-space particle velocities.
    velocities: []Vec3,
    /// Pinned/skinned reference position at start of frame (`alpha = 0`).
    pin_prev: []Vec3,
    /// Pinned/skinned reference position at end of frame (`alpha = 1`).
    pin_curr: []Vec3,
    /// Per-particle manual pin overrides (`true` keeps `pin_curr` locked even when entity moves).
    manual_pins: []bool,
    /// Particles the garment pins itself (its pin mode or `COLOR_0`), as built:
    /// a reset restores exactly these and releases every manual pin.
    rest_pinned: []bool,
    /// Per-particle aerodynamic acceleration computed once per frame.
    aero_accel: []Vec3,
    /// Smooth welded particle normals (scratch for normal rebuild & layer collision).
    sim_normals: []Vec3,
    /// Scratch buffer for 1-pass crease-preserving normal smoothing (presentation only).
    smooth_normals: []Vec3,
    /// Current triangle face normals (recomputed for self/layer collision orientation).
    tri_normals: []Vec3,
    /// Current triangle AABBs for spatial hashing.
    tri_aabbs: []Aabb,
    /// Per-particle active analytical collider bitmask (bits 0..63), rebuilt once per frame.
    particle_col_mask: []u64,
    /// Per-particle flag: did this particle touch a body collider recently (accelerates chord guard).
    near_body: []bool,
    /// Per-particle flag: did this particle appear in a self-collision proximity pair (accelerates edge-edge gathering).
    near_self: []bool,
    /// Per-particle body contact normal from this substep (for zero-bounce inelastic velocity clamping).
    contact_normal: []Vec3,
    /// Per-particle body surface velocity from this substep.
    contact_vel: []Vec3,
    /// True when this particle hit a body collider during the current substep.
    contact_hit: []bool,
    /// What of this frame's turn it does not feel (`SimSettings.settles`).
    carry: Carry = .{},
    /// Live render vertices in world space (read directly by `WorldRenderer`).
    render_vertices: []Vertex,
    /// Render vertices from the start of the most recent fixed step (`alpha = 0`)
    /// so `WorldRenderer` interpolates cloth in lockstep with `smooth_motion` limbs
    /// (presentation only; never affects simulation or `digest()`).
    prev_render_vertices: []Vertex,
    /// Current world-space AABB of the garment.
    bounds: Aabb = Aabb.empty,
    /// Monotonic version incremented whenever `render_vertices` changes (drives GPU upload).
    version: u64 = 1,
    /// Total simulation time elapsed (seconds, drives deterministic wind turbulence).
    sim_time: f32 = 0.0,
    /// Whether `pin_prev` has been initialized to a valid world pose.
    pose_initialized: bool = false,
    /// Spatial hashes for self-collision & cross-garment broadphase.
    point_hash: SpatialHash3D,
    tri_hash: SpatialHash3D,
    /// Gathered self-collision candidates reused across substeps.
    pp_pairs: std.ArrayList(ParticlePair) = .empty,
    pt_pairs: std.ArrayList(ParticleTriPair) = .empty,
    ee_pairs: std.ArrayList(EdgeEdgePair) = .empty,
    /// Live diagnostics from the most recent frame.
    stats: Stats = .{},

    /// Create a simulation taking ownership of `topology` (released on `deinit`,
    /// or here when `init` itself fails, so no caller leaks or frees it twice).
    pub fn init(allocator: Allocator, topology: GarmentTopology, settings: SimSettings) !Simulation {
        errdefer {
            var owned = topology;
            owned.deinit();
        }
        const count = topology.rest_positions.len;
        const tri_count = topology.sim_triangles.len;

        const positions = try allocator.dupe(Vec3, topology.rest_positions);
        errdefer allocator.free(positions);
        const prev_positions = try allocator.dupe(Vec3, topology.rest_positions);
        errdefer allocator.free(prev_positions);
        const velocities = try allocator.alloc(Vec3, count);
        errdefer allocator.free(velocities);
        @memset(velocities, math3.zero);
        const pin_prev = try allocator.dupe(Vec3, topology.rest_positions);
        errdefer allocator.free(pin_prev);
        const pin_curr = try allocator.dupe(Vec3, topology.rest_positions);
        errdefer allocator.free(pin_curr);
        const manual_pins = try allocator.alloc(bool, count);
        errdefer allocator.free(manual_pins);
        @memset(manual_pins, false);
        const rest_pinned = try allocator.alloc(bool, count);
        errdefer allocator.free(rest_pinned);
        for (rest_pinned, topology.inv_masses) |*pinned, inv_mass| pinned.* = inv_mass == 0.0;
        const aero_accel = try allocator.alloc(Vec3, count);
        errdefer allocator.free(aero_accel);
        @memset(aero_accel, math3.zero);
        const sim_normals = try allocator.alloc(Vec3, count);
        errdefer allocator.free(sim_normals);
        @memset(sim_normals, .{ 0, 1, 0 });
        const smooth_normals = try allocator.alloc(Vec3, count);
        errdefer allocator.free(smooth_normals);
        @memset(smooth_normals, .{ 0, 1, 0 });
        const tri_normals = try allocator.alloc(Vec3, tri_count);
        errdefer allocator.free(tri_normals);
        @memset(tri_normals, .{ 0, 1, 0 });
        const tri_aabbs = try allocator.alloc(Aabb, tri_count);
        errdefer allocator.free(tri_aabbs);
        const particle_col_mask = try allocator.alloc(u64, count);
        errdefer allocator.free(particle_col_mask);
        @memset(particle_col_mask, 0);
        const near_body = try allocator.alloc(bool, count);
        errdefer allocator.free(near_body);
        @memset(near_body, false);
        const near_self = try allocator.alloc(bool, count);
        errdefer allocator.free(near_self);
        @memset(near_self, false);
        const contact_normal = try allocator.alloc(Vec3, count);
        errdefer allocator.free(contact_normal);
        @memset(contact_normal, math3.zero);
        const contact_vel = try allocator.alloc(Vec3, count);
        errdefer allocator.free(contact_vel);
        @memset(contact_vel, math3.zero);
        const contact_hit = try allocator.alloc(bool, count);
        errdefer allocator.free(contact_hit);
        @memset(contact_hit, false);
        const render_vertices = try allocator.dupe(Vertex, topology.render_vertices);
        errdefer allocator.free(render_vertices);
        const prev_render_vertices = try allocator.dupe(Vertex, topology.render_vertices);
        errdefer allocator.free(prev_render_vertices);

        var sim = Simulation{
            .allocator = allocator,
            .topology = topology,
            .settings = settings,
            .positions = positions,
            .prev_positions = prev_positions,
            .velocities = velocities,
            .pin_prev = pin_prev,
            .pin_curr = pin_curr,
            .manual_pins = manual_pins,
            .rest_pinned = rest_pinned,
            .aero_accel = aero_accel,
            .sim_normals = sim_normals,
            .smooth_normals = smooth_normals,
            .tri_normals = tri_normals,
            .tri_aabbs = tri_aabbs,
            .particle_col_mask = particle_col_mask,
            .near_body = near_body,
            .near_self = near_self,
            .contact_normal = contact_normal,
            .contact_vel = contact_vel,
            .contact_hit = contact_hit,
            .render_vertices = render_vertices,
            .prev_render_vertices = prev_render_vertices,
            .point_hash = .{ .allocator = allocator },
            .tri_hash = .{ .allocator = allocator },
        };
        sim.rebuildRenderMesh();
        @memcpy(sim.prev_render_vertices, sim.render_vertices);
        sim.stats.particles = @intCast(count);
        sim.stats.triangles = @intCast(tri_count);
        sim.stats.substeps = clampedSubsteps(settings.substeps);
        return sim;
    }

    /// Release all memory owned by this simulation.
    pub fn deinit(self: *Simulation) void {
        self.allocator.free(self.positions);
        self.allocator.free(self.prev_positions);
        self.allocator.free(self.velocities);
        self.allocator.free(self.pin_prev);
        self.allocator.free(self.pin_curr);
        self.allocator.free(self.manual_pins);
        self.allocator.free(self.rest_pinned);
        self.allocator.free(self.aero_accel);
        self.allocator.free(self.sim_normals);
        self.allocator.free(self.smooth_normals);
        self.allocator.free(self.tri_normals);
        self.allocator.free(self.tri_aabbs);
        self.allocator.free(self.particle_col_mask);
        self.allocator.free(self.near_body);
        self.allocator.free(self.near_self);
        self.allocator.free(self.contact_normal);
        self.allocator.free(self.contact_vel);
        self.allocator.free(self.contact_hit);
        self.allocator.free(self.render_vertices);
        self.allocator.free(self.prev_render_vertices);
        self.point_hash.deinit();
        self.tri_hash.deinit();
        self.pp_pairs.deinit(self.allocator);
        self.pt_pairs.deinit(self.allocator);
        self.ee_pairs.deinit(self.allocator);
        self.topology.deinit();
        self.* = undefined;
    }

    /// Snap the entire garment immediately to its rest pose transformed by `world_matrix`
    /// (zero velocity). Used on reset, scene load, and stopped preview updates.
    pub fn resetToTransform(self: *Simulation, world_matrix: [4]@Vector(4, f32)) void {
        for (self.topology.rest_positions, 0..) |rest_pos, idx| {
            const world_pos = math3.transformPoint(world_matrix, rest_pos);
            self.positions[idx] = world_pos;
            self.prev_positions[idx] = world_pos;
            self.pin_prev[idx] = world_pos;
            self.pin_curr[idx] = world_pos;
            self.velocities[idx] = math3.zero;
            self.manual_pins[idx] = false;
            // Back to the pins the garment was built with: a manual pin (`setPin`)
            // is released and an authored one `unpin` let go of comes back.
            self.topology.inv_masses[idx] = if (self.rest_pinned[idx] or self.topology.tether_radii[idx] == 0.0)
                0.0
            else
                self.topology.base_inv_masses[idx];
        }
        self.pose_initialized = true;
        self.sim_time = 0.0;
        self.rebuildRenderMesh();
        @memcpy(self.prev_render_vertices, self.render_vertices);
    }

    /// Update pinned/skinned reference targets for this frame from `world_matrix`
    /// (and optional evaluated `joint_matrices` when the garment is skinned).
    pub fn updateReferencePose(
        self: *Simulation,
        world_matrix: [4]@Vector(4, f32),
        joint_matrices: ?[]const [4]@Vector(4, f32),
    ) void {
        const has_skin = joint_matrices != null and self.topology.skin_joints != null and self.topology.skin_weights != null;
        for (self.topology.rest_positions, 0..) |rest_pos, idx| {
            if (self.manual_pins[idx]) {
                self.pin_prev[idx] = self.pin_curr[idx];
                continue;
            }
            var local_pos = rest_pos;
            if (has_skin) {
                local_pos = skinPoint(
                    rest_pos,
                    self.topology.skin_joints.?[idx],
                    self.topology.skin_weights.?[idx],
                    joint_matrices.?,
                );
            }
            const world_pos = math3.transformPoint(world_matrix, local_pos);
            if (!self.pose_initialized) {
                self.positions[idx] = world_pos;
                self.prev_positions[idx] = world_pos;
                self.pin_prev[idx] = world_pos;
                self.pin_curr[idx] = world_pos;
            } else {
                self.pin_prev[idx] = self.pin_curr[idx];
                self.pin_curr[idx] = world_pos;
            }
        }
        if (!self.pose_initialized) {
            self.pose_initialized = true;
            self.rebuildRenderMesh();
        }
    }

    /// Apply a radial velocity impulse to dynamic particles within `radius` of `center`.
    pub fn applyImpulse(self: *Simulation, center: Vec3, radius: f32, impulse: Vec3) u32 {
        if (!(radius > 0.0) or !withinReach(center) or !math3.isFinite(impulse)) return 0;
        const max_spd = @max(self.settings.sanitized().max_speed, 1.0);
        const rad_sq = radius * radius;
        var affected: u32 = 0;
        for (0..self.positions.len) |idx| {
            if (self.topology.inv_masses[idx] == 0.0) continue;
            const d_sq = math3.distSq(self.positions[idx], center);
            if (d_sq >= rad_sq) continue;
            const falloff = 1.0 - @sqrt(d_sq) / radius;
            // Held to the speed every substep holds a particle to: 1e38 m/s used
            // to step the garment into NaN before the first clamp.
            self.velocities[idx] = clampedVec(math3.addScaled(self.velocities[idx], impulse, falloff), math3.zero, max_spd);
            affected += 1;
        }
        return affected;
    }

    /// Smoothly pull dynamic particles within `radius` of `grab_pos` toward `target_pos`
    /// (for interactive clothing try-on adjustment / tugging).
    pub fn grab(self: *Simulation, grab_pos: Vec3, radius: f32, target_pos: Vec3, strength: f32) u32 {
        if (!(radius > 0.0) or !withinReach(grab_pos) or !withinReach(target_pos)) return 0;
        const delta = math3.sub(target_pos, grab_pos);
        const rad_sq = radius * radius;
        const clamped_strength = std.math.clamp(strength, 0.0, 1.0);
        var affected: u32 = 0;
        for (0..self.positions.len) |idx| {
            if (self.topology.inv_masses[idx] == 0.0) continue;
            const d_sq = math3.distSq(self.positions[idx], grab_pos);
            if (d_sq >= rad_sq) continue;
            const falloff = (1.0 - @sqrt(d_sq) / radius) * clamped_strength;
            self.positions[idx] = math3.addScaled(self.positions[idx], delta, falloff);
            affected += 1;
        }
        if (affected > 0) self.rebuildRenderMesh();
        return affected;
    }

    /// Pin particle `index` to `world_pos`.
    pub fn setPin(self: *Simulation, index: u32, world_pos: Vec3) bool {
        if (index >= self.positions.len or !withinReach(world_pos)) return false;
        self.topology.inv_masses[index] = 0.0;
        self.manual_pins[index] = true;
        self.positions[index] = world_pos;
        self.prev_positions[index] = world_pos;
        self.pin_prev[index] = world_pos;
        self.pin_curr[index] = world_pos;
        self.velocities[index] = math3.zero;
        return true;
    }

    /// Release particle `index` back to dynamic simulation.
    pub fn unpin(self: *Simulation, index: u32) bool {
        if (index >= self.positions.len) return false;
        self.manual_pins[index] = false;
        self.topology.inv_masses[index] = self.topology.base_inv_masses[index];
        return true;
    }

    /// Translate the entire cloth simulation by `offset` (for floating-origin recentering).
    pub fn shiftOrigin(self: *Simulation, offset: Vec3) void {
        for (0..self.positions.len) |idx| {
            self.positions[idx] = math3.add(self.positions[idx], offset);
            self.prev_positions[idx] = math3.add(self.prev_positions[idx], offset);
            self.pin_prev[idx] = math3.add(self.pin_prev[idx], offset);
            self.pin_curr[idx] = math3.add(self.pin_curr[idx], offset);
        }
        for (self.prev_render_vertices) |*vert| {
            vert.px += offset[0];
            vert.py += offset[1];
            vert.pz += offset[2];
        }
        self.rebuildRenderMesh();
    }

    /// Interpolate render vertices between the start (`alpha = 0`) and end (`alpha = 1`)
    /// of the last fixed simulation step for smooth sub-frame presentation locked in phase
    /// with `smooth_motion` limbs and skeletons.
    pub fn interpolateRenderVertices(self: *const Simulation, alpha: f32, out: []Vertex) void {
        const weight = std.math.clamp(alpha, 0.0, 1.0);
        const inv_w = 1.0 - weight;
        for (self.prev_render_vertices, self.render_vertices, out) |prev_v, curr_v, *dst| {
            var vert = curr_v;
            vert.px = prev_v.px * inv_w + curr_v.px * weight;
            vert.py = prev_v.py * inv_w + curr_v.py * weight;
            vert.pz = prev_v.pz * inv_w + curr_v.pz * weight;
            const nx = prev_v.nx * inv_w + curr_v.nx * weight;
            const ny = prev_v.ny * inv_w + curr_v.ny * weight;
            const nz = prev_v.nz * inv_w + curr_v.nz * weight;
            const nlen = @sqrt(nx * nx + ny * ny + nz * nz);
            if (nlen > 1e-6) {
                const inv_n = 1.0 / nlen;
                vert.nx = nx * inv_n;
                vert.ny = ny * inv_n;
                vert.nz = nz * inv_n;
            }
            dst.* = vert;
        }
    }

    /// Single-garment convenience step: runs `beginFrame`, all substeps, and `endFrame`.
    pub fn step(
        self: *Simulation,
        dt: f32,
        analytical: []const AnalyticalCollider,
        meshes: []MeshCollider,
    ) !void {
        if (!(dt > 0.0) or !std.math.isFinite(dt)) return;
        const substeps = clampedSubsteps(self.settings.substeps);
        const substep_dt = dt / @as(f32, @floatFromInt(substeps));
        const inv_frame_dt = 1.0 / dt;

        try self.beginFrame(dt);
        self.prepareBodyMask(analytical);
        for (0..substeps) |sub| {
            const alpha = @as(f32, @floatFromInt(sub + 1)) / @as(f32, @floatFromInt(substeps));
            for (meshes) |*mesh_col| mesh_col.prepareSubstep(alpha);
            const bend_stride: f32 = if (substeps <= 4) 1.0 else 2.0;
            const solve_bend = (sub % 2 == 0) or (substeps <= 4);
            self.stepSubstepPredictAndConstraints(substep_dt, alpha, solve_bend, bend_stride);
            if (solve_bend) self.resolveSelfCollisions();
            self.resolveBodyCollisions(analytical, meshes, alpha, inv_frame_dt, substep_dt, false, sub + 1 == substeps);
            self.stepSubstepDeriveVelocity(substep_dt, solve_bend, bend_stride);
        }
        self.finalHardBodyProjection(analytical, meshes, inv_frame_dt);
        self.endFrame(analytical, meshes);
    }

    /// Prepare one frame: snapshot previous render mesh for smooth-motion presentation,
    /// reset counters, compute aerodynamic forces, and gather self-collision candidates.
    pub fn beginFrame(self: *Simulation, dt: f32) !void {
        self.settings = self.settings.sanitized();
        @memcpy(self.prev_render_vertices, self.render_vertices);
        self.stats.particles = @intCast(self.positions.len);
        self.stats.triangles = @intCast(self.topology.sim_triangles.len);
        self.stats.substeps = clampedSubsteps(self.settings.substeps);
        self.stats.body_contacts = 0;
        self.stats.self_contacts = 0;
        self.stats.layer_contacts = 0;
        self.stats.max_body_penetration = 0.0;
        self.stats.max_chord_penetration = 0.0;
        self.stats.max_self_penetration = 0.0;

        self.sim_time += dt;
        self.carry = if (self.settings.settles) .of(self.topology.inv_masses, self.pin_prev, self.pin_curr, self.velocities, dt) else .{};
        self.computeAerodynamicForces();
        @memset(self.near_body, false);

        if (self.settings.self_collision) {
            try self.refreshSelfBroadphase(dt);
        } else {
            self.pp_pairs.clearRetainingCapacity();
            self.pt_pairs.clearRetainingCapacity();
            self.ee_pairs.clearRetainingCapacity();
        }
    }

    /// The bits of `particle_col_mask` that name a collider in a list of
    /// `count`. Every mask walk ands with it: a caller may hand a later pass a
    /// shorter list than `prepareBodyMask` saw (turning `collide_world` off
    /// mid-play hands `endFrame` none), and a stale bit must not index past it.
    inline fn colliderMaskLimit(count: usize) u64 {
        return if (count >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(count)) - 1;
    }

    /// Precompute per-particle active analytical collider bitmask once per frame
    /// so body SDF queries across all substeps skip non-overlapping limbs cleanly.
    pub fn prepareBodyMask(self: *Simulation, analytical: []const AnalyticalCollider) void {
        const capped = @min(analytical.len, 64);
        const pad = @max(self.settings.thickness * 2.0, 0.015) + 0.075;
        for (self.positions, 0..) |pos, idx| {
            var mask: u64 = 0;
            for (analytical[0..capped], 0..) |*col, ci| {
                if (col.kind == .plane or col.swept_aabb.containsPadded(pos, pad + self.carry.reach(pos))) {
                    mask |= (@as(u64, 1) << @intCast(ci));
                }
            }
            self.particle_col_mask[idx] = mask;
        }
    }

    /// Refresh 3D spatial hashes and world AABB (used both for self-collision and cross-garment layer collision).
    pub fn rebuildSpatialHashes(self: *Simulation, pad: f32) !void {
        const thickness = @max(self.settings.thickness, 0.001);
        const cell_size = @max(thickness * 2.5, @max(self.topology.mean_edge_len * 0.9, pad * 1.5));
        try self.point_hash.buildPoints(self.positions, cell_size);

        var mesh_box = Aabb.empty;
        for (self.topology.sim_triangles, 0..) |tri, tri_idx| {
            const p0 = self.positions[tri[0]];
            const p1 = self.positions[tri[1]];
            const p2 = self.positions[tri[2]];
            var box = Aabb.empty;
            box.include(p0);
            box.include(p1);
            box.include(p2);
            mesh_box.include(p0);
            mesh_box.include(p1);
            mesh_box.include(p2);
            self.tri_aabbs[tri_idx] = box.expanded(pad);
            self.tri_normals[tri_idx] = math3.normalizeOr(
                math3.cross(math3.sub(p1, p0), math3.sub(p2, p0)),
                .{ 0, 1, 0 },
            );
        }
        self.bounds = mesh_box;
        try self.tri_hash.buildAabbs(self.tri_aabbs, cell_size);
    }

    /// Rebuild spatial hashes and gather self-collision candidate pairs using a
    /// padded search envelope and rest-space distance filtering.
    pub fn refreshSelfBroadphase(self: *Simulation, lookahead_dt: f32) !void {
        self.pp_pairs.clearRetainingCapacity();
        self.stats.broadphase_checks = 0;
        self.pt_pairs.clearRetainingCapacity();
        self.ee_pairs.clearRetainingCapacity();

        const thickness = @max(self.settings.thickness, 0.001);
        // Estimate maximum relative displacement over the lookahead window (bounded tightly).
        var max_v_sq: f32 = 0.0;
        for (self.velocities) |vel| {
            max_v_sq = @max(max_v_sq, math3.lenSq(vel));
        }
        const max_disp = @min(@sqrt(max_v_sq) * lookahead_dt, 0.03);
        const query_radius = thickness * 1.4 + max_disp * 0.5;
        try self.rebuildSpatialHashes(query_radius);

        // Rest-space filter radius: guarantees 1-ring and 2-ring mesh neighbors
        // never fight dihedral bending inside tight knee/hip folds.
        const rest_filter = @max(thickness * 2.5, self.topology.mean_edge_len * 2.15);
        const rest_filter_sq = rest_filter * rest_filter;
        const query_sq = query_radius * query_radius;
        @memset(self.near_self, false);

        // A cloth collapsed into a few hash cells (a zero scale, a teleport, a
        // stranger's numbers) would keep n^2 pairs and examine as many: each
        // pass stops at a pair cap and a check budget, both per particle.
        const pair_cap = self.positions.len * max_self_pairs_per_particle;
        const check_budget = self.positions.len * max_broadphase_checks_per_particle;
        var checks: usize = 0;

        // 1. Gather particle-particle pairs (only i < j, exact cell check + rest-space filtered).
        pp: for (self.positions, 0..) |pos, idx| {
            const cx = self.point_hash.coordOf(pos[0]);
            const cy = self.point_hash.coordOf(pos[1]);
            const cz = self.point_hash.coordOf(pos[2]);
            var dz: i32 = -1;
            while (dz <= 1) : (dz += 1) {
                const nz = cz + dz;
                var dy: i32 = -1;
                while (dy <= 1) : (dy += 1) {
                    const ny = cy + dy;
                    var dx: i32 = -1;
                    while (dx <= 1) : (dx += 1) {
                        const nx = cx + dx;
                        for (self.point_hash.bucketItems(nx, ny, nz)) |other| {
                            if (checks >= check_budget or self.pp_pairs.items.len >= pair_cap) break :pp;
                            checks += 1;
                            if (other <= idx) continue;
                            const opos = self.positions[other];
                            if (self.point_hash.coordOf(opos[0]) != nx or
                                self.point_hash.coordOf(opos[1]) != ny or
                                self.point_hash.coordOf(opos[2]) != nz) continue;
                            if (self.topology.inv_masses[idx] == 0.0 and self.topology.inv_masses[other] == 0.0) continue;
                            if (math3.distSq(self.topology.rest_positions[idx], self.topology.rest_positions[other]) <= rest_filter_sq) continue;
                            if (math3.distSq(pos, opos) <= query_sq) {
                                try self.pp_pairs.append(self.allocator, .{ .first = @intCast(idx), .second = other });
                                self.near_self[idx] = true;
                                self.near_self[other] = true;
                            }
                        }
                    }
                }
            }
        }

        // 2. Gather particle-triangle pairs (AABB + fast plane-distance filter + rest-space filter).
        self.stats.broadphase_checks += checks;
        checks = 0;
        pt: for (self.positions, 0..) |pos, idx| {
            const cx = self.tri_hash.coordOf(pos[0]);
            const cy = self.tri_hash.coordOf(pos[1]);
            const cz = self.tri_hash.coordOf(pos[2]);
            for (self.tri_hash.bucketItems(cx, cy, cz)) |tri_idx| {
                if (checks >= check_budget or self.pt_pairs.items.len >= pair_cap) break :pt;
                checks += 1;
                if (!self.tri_aabbs[tri_idx].containsPadded(pos, 0.0)) continue;
                const tri = self.topology.sim_triangles[tri_idx];
                if (idx == tri[0] or idx == tri[1] or idx == tri[2]) continue;
                if (self.topology.inv_masses[idx] == 0.0 and
                    self.topology.inv_masses[tri[0]] == 0.0 and
                    self.topology.inv_masses[tri[1]] == 0.0 and
                    self.topology.inv_masses[tri[2]] == 0.0) continue;
                // Cheap plane-distance rejection eliminates ~90% of false AABB overlaps.
                const plane_d = @abs(math3.dot(math3.sub(pos, self.positions[tri[0]]), self.tri_normals[tri_idx]));
                if (plane_d > query_radius) continue;
                const rest_p = self.topology.rest_positions[idx];
                if (math3.distSq(rest_p, self.topology.rest_positions[tri[0]]) <= rest_filter_sq) continue;
                if (math3.distSq(rest_p, self.topology.rest_positions[tri[1]]) <= rest_filter_sq) continue;
                if (math3.distSq(rest_p, self.topology.rest_positions[tri[2]]) <= rest_filter_sq) continue;
                try self.pt_pairs.append(self.allocator, .{ .particle = @intCast(idx), .tri_idx = tri_idx });
                self.near_self[idx] = true;
            }
        }

        // 3. Gather edge-edge candidates ONLY on edges touching active self-proximity folds.
        self.stats.broadphase_checks += checks;
        checks = 0;
        defer self.stats.broadphase_checks += checks;
        if (self.pt_pairs.items.len > 0) {
            const struct_edges = self.topology.stretch_edges[0..self.topology.structural_edge_count];
            const max_ee_pairs: usize = 256;
            ee: for (struct_edges, 0..) |edge_a, idx_a| {
                if (!self.near_self[edge_a.p0] and !self.near_self[edge_a.p1]) continue;
                if (self.ee_pairs.items.len >= max_ee_pairs) break;
                const mid_a = math3.scale(math3.add(self.positions[edge_a.p0], self.positions[edge_a.p1]), 0.5);
                const cx = self.tri_hash.coordOf(mid_a[0]);
                const cy = self.tri_hash.coordOf(mid_a[1]);
                const cz = self.tri_hash.coordOf(mid_a[2]);
                const rest_mid_a = math3.scale(math3.add(self.topology.rest_positions[edge_a.p0], self.topology.rest_positions[edge_a.p1]), 0.5);
                for (self.tri_hash.bucketItems(cx, cy, cz)) |tri_idx| {
                    if (checks >= check_budget) break :ee;
                    checks += 1;
                    if (self.ee_pairs.items.len >= max_ee_pairs) break;
                    if (!self.tri_aabbs[tri_idx].containsPadded(mid_a, query_radius)) continue;
                    const tri = self.topology.sim_triangles[tri_idx];
                    if (tri[0] == edge_a.p0 or tri[0] == edge_a.p1 or
                        tri[1] == edge_a.p0 or tri[1] == edge_a.p1 or
                        tri[2] == edge_a.p0 or tri[2] == edge_a.p1) continue;
                    const rest_mid_b = math3.scale(math3.add(self.topology.rest_positions[tri[0]], self.topology.rest_positions[tri[1]]), 0.5);
                    if (math3.distSq(rest_mid_a, rest_mid_b) <= rest_filter_sq) continue;
                    const seg = math3.closestPointsOnSegments(
                        self.positions[edge_a.p0],
                        self.positions[edge_a.p1],
                        self.positions[tri[0]],
                        self.positions[tri[1]],
                    );
                    if (seg.dist_sq < query_sq) {
                        try self.ee_pairs.append(self.allocator, .{
                            .edge_a = @intCast(idx_a),
                            .edge_b = tri_idx,
                        });
                    }
                }
            }
        }
    }

    /// Substep phase 1: predict positions, then project stretch, shear, dihedral
    /// bending (evaluated every `bend_stride` substeps when `solve_bend` is true), LRA, and skinned tether constraints.
    pub fn stepSubstepPredictAndConstraints(
        self: *Simulation,
        substep_dt: f32,
        alpha: f32,
        solve_bend: bool,
        bend_stride: f32,
    ) void {
        const damp_factor = 1.0 / (1.0 + @max(self.settings.damping, 0.0) * substep_dt);
        const gravity = self.settings.gravity;
        self.carry.move(self.topology.inv_masses, self.positions, self.velocities, substep_dt, alpha);
        const pose = self.carry.pose(alpha);

        for (0..self.positions.len) |idx| {
            self.prev_positions[idx] = self.positions[idx];
            if (self.topology.inv_masses[idx] == 0.0) {
                self.positions[idx] = pose.at(self.pin_prev[idx], self.pin_curr[idx]);
                continue;
            }
            var vel = self.velocities[idx];
            vel = math3.addScaled(vel, math3.add(gravity, self.aero_accel[idx]), substep_dt);
            vel = math3.scale(vel, damp_factor);
            self.velocities[idx] = vel;
            self.positions[idx] = math3.addScaled(self.positions[idx], vel, substep_dt);
        }

        // XPBD structural stretch constraints (every substep) + diagonal shear constraints (`SimSettings.settles`).
        const inv_dt2 = 1.0 / @max(substep_dt * substep_dt, 1e-10);
        const stretch_alpha = @max(self.settings.stretch_compliance, 0.0) * inv_dt2;
        const shrink = std.math.clamp(if (std.math.isFinite(self.settings.shrink)) self.settings.shrink else 1.0, 0.65, 1.35);
        const struct_count = self.topology.structural_edge_count;

        for (self.topology.stretch_edges[0..struct_count]) |edge| {
            const w0 = self.topology.inv_masses[edge.p0];
            const w1 = self.topology.inv_masses[edge.p1];
            const w_sum = w0 + w1;
            if (w_sum == 0.0) continue;

            const diff = math3.sub(self.positions[edge.p1], self.positions[edge.p0]);
            const curr_len = math3.len(diff);
            if (!(curr_len > 1e-7)) continue;

            const target_len = edge.rest_len * shrink;
            var corr = (curr_len - target_len) / (w_sum + stretch_alpha);

            // Hard strain limiter on structural edges: fabric cannot over-stretch past 1.30x rest length.
            const max_len = target_len * 1.30;
            if (curr_len > max_len) {
                const hard_corr = (curr_len - max_len) / w_sum;
                if (hard_corr > corr) corr = hard_corr;
            }

            const dir = math3.scale(diff, corr / curr_len);
            if (w0 > 0.0) self.positions[edge.p0] = math3.addScaled(self.positions[edge.p0], dir, w0);
            if (w1 > 0.0) self.positions[edge.p1] = math3.addScaled(self.positions[edge.p1], dir, -w1);
        }

        if (solve_bend or self.settings.settles) {
            const shear_stride: f32 = if (self.settings.settles) 1.0 else bend_stride;
            const shear_alpha = @max(self.settings.shear_compliance, 0.0) * (inv_dt2 / @max(shear_stride, 1.0));
            for (self.topology.stretch_edges[struct_count..]) |edge| {
                const w0 = self.topology.inv_masses[edge.p0];
                const w1 = self.topology.inv_masses[edge.p1];
                const w_sum = w0 + w1;
                if (w_sum == 0.0) continue;

                const diff = math3.sub(self.positions[edge.p1], self.positions[edge.p0]);
                const curr_len = math3.len(diff);
                if (!(curr_len > 1e-7)) continue;

                const corr = (curr_len - edge.rest_len * shrink) / (w_sum + shear_alpha);
                const dir = math3.scale(diff, corr / curr_len);
                if (w0 > 0.0) self.positions[edge.p0] = math3.addScaled(self.positions[edge.p0], dir, w0);
                if (w1 > 0.0) self.positions[edge.p1] = math3.addScaled(self.positions[edge.p1], dir, -w1);
            }
        }

        // XPBD exact signed dihedral-angle bending (Bridson / Grinspun Discrete Shells).
        // `bend_compliance` is exposed in normalized fabric units (`5e-3` silk, `6e-4` knit/tights,
        // `1e-5` heavy denim) and scaled by `1e8` to physical SI inverse bending modulus `(N·m)^-1`
        // so real fabric bending stiffnesses (`1e-6 .. 1e-3 N·m`) match areal particle inertia.
        if (solve_bend) {
            const si_bend_compliance = @max(self.settings.bend_compliance, 0.0) * 1.0e8;
            const bend_alpha = si_bend_compliance * (inv_dt2 / @max(bend_stride, 1.0));
            for (self.topology.bend_quads) |quad| {
                self.solveDihedralQuad(quad, bend_alpha);
            }
        }

        // Long-Range Attachment (LRA) tethers: prevent runaway gravity sag without
        // fighting hip/knee flexion arcs over bending limbs.
        const lra_scale = @max(shrink, 1.0) * 1.12;
        for (self.topology.lra_tethers) |tether| {
            const inv_mass = self.topology.inv_masses[tether.particle];
            if (inv_mass == 0.0) continue;
            const anchor_pos = self.positions[tether.anchor];
            const diff = math3.sub(self.positions[tether.particle], anchor_pos);
            const max_d = tether.max_dist * lra_scale;
            const dist_sq = math3.lenSq(diff);
            if (dist_sq > max_d * max_d) {
                const dist = @sqrt(dist_sq);
                self.positions[tether.particle] = math3.addScaled(anchor_pos, diff, max_d / dist);
            }
        }

        // Per-particle skinned max-tether constraint (when `COLOR_0` painted tethers exist).
        for (self.topology.tether_radii, 0..) |radius, idx| {
            if (!std.math.isFinite(radius) or self.topology.inv_masses[idx] == 0.0) continue;
            const ref_pos = pose.at(self.pin_prev[idx], self.pin_curr[idx]);
            const diff = math3.sub(self.positions[idx], ref_pos);
            const dist_sq = math3.lenSq(diff);
            if (dist_sq > radius * radius) {
                const dist = @sqrt(dist_sq);
                self.positions[idx] = math3.addScaled(ref_pos, diff, radius / dist);
            }
        }
    }

    /// Resolve gathered self-collision pairs (particle-particle, particle-triangle, edge-edge)
    /// with inelastic XPBD velocity damping so tightly folded fabric never slingshots.
    pub fn resolveSelfCollisions(self: *Simulation) void {
        if (!self.settings.self_collision) return;
        const thickness = @max(self.settings.thickness, 0.001);
        const thick_sq = thickness * thickness;
        const friction = std.math.clamp(self.settings.friction, 0.0, 1.0);
        // Zero-bounce inelastic contact transfer into `prev_positions` prevents `pen / substep_dt`
        // velocity spikes when many triangles fold tightly behind a bent joint.
        const inelastic: f32 = 0.88;

        // 1. Particle-particle separation + friction.
        for (self.pp_pairs.items) |pair| {
            const w0 = self.topology.inv_masses[pair.first];
            const w1 = self.topology.inv_masses[pair.second];
            const w_sum = w0 + w1;
            if (w_sum == 0.0) continue;

            const diff = math3.sub(self.positions[pair.second], self.positions[pair.first]);
            const dist_sq = math3.lenSq(diff);
            if (dist_sq >= thick_sq or !(dist_sq > 1e-12)) continue;

            const dist = @sqrt(dist_sq);
            const pen = thickness - dist;
            const normal = math3.scale(diff, 1.0 / dist);
            const corr = (pen * 0.5) / w_sum;

            if (w0 > 0.0) {
                const dp0 = math3.scale(normal, -corr * w0);
                self.positions[pair.first] = math3.add(self.positions[pair.first], dp0);
                self.prev_positions[pair.first] = math3.addScaled(self.prev_positions[pair.first], dp0, inelastic);
            }
            if (w1 > 0.0) {
                const dp1 = math3.scale(normal, corr * w1);
                self.positions[pair.second] = math3.add(self.positions[pair.second], dp1);
                self.prev_positions[pair.second] = math3.addScaled(self.prev_positions[pair.second], dp1, inelastic);
            }

            if (friction > 0.0) {
                const disp0 = math3.sub(self.positions[pair.first], self.prev_positions[pair.first]);
                const disp1 = math3.sub(self.positions[pair.second], self.prev_positions[pair.second]);
                const rel = math3.sub(disp1, disp0);
                const tang = math3.sub(rel, math3.scale(normal, math3.dot(rel, normal)));
                const tang_len = math3.len(tang);
                if (tang_len > 1e-7) {
                    const max_fric = @min(tang_len, pen * friction);
                    const fric_vec = math3.scale(tang, (max_fric / tang_len) / w_sum);
                    if (w0 > 0.0) self.positions[pair.first] = math3.addScaled(self.positions[pair.first], fric_vec, w0);
                    if (w1 > 0.0) self.positions[pair.second] = math3.addScaled(self.positions[pair.second], fric_vec, -w1);
                }
            }

            self.stats.self_contacts +|= 1;
            self.stats.max_self_penetration = @max(self.stats.max_self_penetration, pen);
        }

        // 2. Particle-triangle separation (exact closest point on triangle, symmetric barycentric push).
        for (self.pt_pairs.items) |pair| {
            const tri = self.topology.sim_triangles[pair.tri_idx];
            const wp = self.topology.inv_masses[pair.particle];
            const w0 = self.topology.inv_masses[tri[0]];
            const w1 = self.topology.inv_masses[tri[1]];
            const w2 = self.topology.inv_masses[tri[2]];

            const closest = math3.closestPointOnTriangle(
                self.positions[pair.particle],
                self.positions[tri[0]],
                self.positions[tri[1]],
                self.positions[tri[2]],
            );
            if (closest.dist_sq >= thick_sq) continue;

            const dist = @sqrt(closest.dist_sq);
            const pen = thickness - dist;
            const diff = math3.sub(self.positions[pair.particle], closest.point);
            const normal = if (dist > 1e-6)
                math3.scale(diff, 1.0 / dist)
            else
                self.tri_normals[pair.tri_idx];

            const b0 = closest.bary[0];
            const b1 = closest.bary[1];
            const b2 = closest.bary[2];
            const denom = wp + w0 * b0 * b0 + w1 * b1 * b1 + w2 * b2 * b2;
            if (!(denom > 1e-12)) continue;
            const lambda = (pen * 0.5) / denom;

            if (wp > 0.0) {
                const dp = math3.scale(normal, lambda * wp);
                self.positions[pair.particle] = math3.add(self.positions[pair.particle], dp);
                self.prev_positions[pair.particle] = math3.addScaled(self.prev_positions[pair.particle], dp, inelastic);
            }
            if (w0 > 0.0) {
                const d0 = math3.scale(normal, -lambda * w0 * b0);
                self.positions[tri[0]] = math3.add(self.positions[tri[0]], d0);
                self.prev_positions[tri[0]] = math3.addScaled(self.prev_positions[tri[0]], d0, inelastic);
            }
            if (w1 > 0.0) {
                const d1 = math3.scale(normal, -lambda * w1 * b1);
                self.positions[tri[1]] = math3.add(self.positions[tri[1]], d1);
                self.prev_positions[tri[1]] = math3.addScaled(self.prev_positions[tri[1]], d1, inelastic);
            }
            if (w2 > 0.0) {
                const d2 = math3.scale(normal, -lambda * w2 * b2);
                self.positions[tri[2]] = math3.add(self.positions[tri[2]], d2);
                self.prev_positions[tri[2]] = math3.addScaled(self.prev_positions[tri[2]], d2, inelastic);
            }

            self.stats.self_contacts +|= 1;
            self.stats.max_self_penetration = @max(self.stats.max_self_penetration, pen);
        }

        // 3. Edge-edge separation (blocks folded crease edges from slicing across one another).
        for (self.ee_pairs.items) |pair| {
            const edge_a = self.topology.stretch_edges[pair.edge_a];
            const tri_b = self.topology.sim_triangles[pair.edge_b];
            const a0 = edge_a.p0;
            const a1 = edge_a.p1;
            const b0 = tri_b[0];
            const b1 = tri_b[1];

            const seg = math3.closestPointsOnSegments(
                self.positions[a0],
                self.positions[a1],
                self.positions[b0],
                self.positions[b1],
            );
            if (seg.dist_sq >= thick_sq or !(seg.dist_sq > 1e-12)) continue;

            const dist = @sqrt(seg.dist_sq);
            const pen = thickness - dist;
            const normal = math3.scale(math3.sub(seg.point_first, seg.point_second), 1.0 / dist);

            const wa0 = self.topology.inv_masses[a0];
            const wa1 = self.topology.inv_masses[a1];
            const wb0 = self.topology.inv_masses[b0];
            const wb1 = self.topology.inv_masses[b1];
            const s = seg.param_first;
            const t = seg.param_second;
            const s0 = 1.0 - s;
            const t0 = 1.0 - t;
            const denom = wa0 * s0 * s0 + wa1 * s * s + wb0 * t0 * t0 + wb1 * t * t;
            if (!(denom > 1e-12)) continue;
            const lambda = (pen * 0.5) / denom;

            if (wa0 > 0.0) {
                const da0 = math3.scale(normal, lambda * wa0 * s0);
                self.positions[a0] = math3.add(self.positions[a0], da0);
                self.prev_positions[a0] = math3.addScaled(self.prev_positions[a0], da0, inelastic);
            }
            if (wa1 > 0.0) {
                const da1 = math3.scale(normal, lambda * wa1 * s);
                self.positions[a1] = math3.add(self.positions[a1], da1);
                self.prev_positions[a1] = math3.addScaled(self.prev_positions[a1], da1, inelastic);
            }
            if (wb0 > 0.0) {
                const db0 = math3.scale(normal, -lambda * wb0 * t0);
                self.positions[b0] = math3.add(self.positions[b0], db0);
                self.prev_positions[b0] = math3.addScaled(self.prev_positions[b0], db0, inelastic);
            }
            if (wb1 > 0.0) {
                const db1 = math3.scale(normal, -lambda * wb1 * t);
                self.positions[b1] = math3.add(self.positions[b1], db1);
                self.prev_positions[b1] = math3.addScaled(self.prev_positions[b1], db1, inelastic);
            }

            self.stats.self_contacts +|= 1;
            self.stats.max_self_penetration = @max(self.stats.max_self_penetration, pen);
        }
    }

    /// Resolve body collisions against all analytical colliders and triangle-mesh
    /// BVHs at substep `alpha`, with Coulomb friction, per-particle collider bitmask
    /// culling, and edge-midpoint + triangle-centroid chordal poke-through guard.
    pub fn resolveBodyCollisions(
        self: *Simulation,
        analytical: []const AnalyticalCollider,
        meshes: []const MeshCollider,
        alpha: f32,
        inv_frame_dt: f32,
        substep_dt: f32,
        is_hard_pass: bool,
        run_chord_guard: bool,
    ) void {
        const cloth_margin = @max(self.settings.thickness * 0.5, 0.001);
        const cloth_friction = std.math.clamp(self.settings.friction, 0.0, 1.0);
        const max_mesh_search = @max(cloth_margin * 8.0, 0.06);
        const overflow_start = @min(analytical.len, 64);
        const valid_bits = colliderMaskLimit(analytical.len);
        if (!is_hard_pass) @memset(self.contact_hit, false);
        var any_body_hit = false;

        // 1. Vertex vs body colliders (accelerated by per-particle active collider bitmask).
        for (0..self.positions.len) |idx| {
            if (self.topology.inv_masses[idx] == 0.0) continue;
            var pos = self.positions[idx];
            var hit_any = false;
            var last_norm = math3.zero;
            var last_svel = math3.zero;

            var mask = self.particle_col_mask[idx] & valid_bits;
            while (mask != 0) {
                const ci: usize = @ctz(mask);
                mask &= mask - 1;
                const col = &analytical[ci];
                if (col.query(pos, alpha, inv_frame_dt, cloth_margin)) |contact| {
                    pos = contact.target;
                    if (!is_hard_pass) {
                        const eff_fric = @min(1.0, 0.5 * (cloth_friction + col.friction));
                        pos = applyCoulombFriction(pos, self.prev_positions[idx], contact.normal, contact.surface_velocity, substep_dt, contact.penetration, eff_fric);
                    }
                    last_norm = contact.normal;
                    last_svel = contact.surface_velocity;
                    hit_any = true;
                    self.stats.body_contacts +|= 1;
                }
            }
            for (analytical[overflow_start..]) |*col| {
                if (col.query(pos, alpha, inv_frame_dt, cloth_margin)) |contact| {
                    pos = contact.target;
                    if (!is_hard_pass) {
                        const eff_fric = @min(1.0, 0.5 * (cloth_friction + col.friction));
                        pos = applyCoulombFriction(pos, self.prev_positions[idx], contact.normal, contact.surface_velocity, substep_dt, contact.penetration, eff_fric);
                    }
                    last_norm = contact.normal;
                    last_svel = contact.surface_velocity;
                    hit_any = true;
                    self.stats.body_contacts +|= 1;
                }
            }

            for (meshes) |*mesh_col| {
                if (mesh_col.query(pos, inv_frame_dt, cloth_margin, max_mesh_search)) |contact| {
                    pos = contact.target;
                    if (!is_hard_pass) {
                        const eff_fric = @min(1.0, 0.5 * (cloth_friction + mesh_col.friction));
                        pos = applyCoulombFriction(pos, self.prev_positions[idx], contact.normal, contact.surface_velocity, substep_dt, contact.penetration, eff_fric);
                    }
                    last_norm = contact.normal;
                    last_svel = contact.surface_velocity;
                    hit_any = true;
                    self.stats.body_contacts +|= 1;
                }
            }

            if (hit_any) {
                any_body_hit = true;
                self.positions[idx] = pos;
                self.near_body[idx] = true;
                if (!is_hard_pass) {
                    self.contact_hit[idx] = true;
                    self.contact_normal[idx] = last_norm;
                    self.contact_vel[idx] = last_svel;
                }
            }
        }

        // 2. Structural stretch coherence pass after body projection: keeps sleeve/leg tubes
        //    coherent around moving limbs so adjacent vertices never snag on opposite sides.
        if (!is_hard_pass and any_body_hit) {
            const shrink = std.math.clamp(if (std.math.isFinite(self.settings.shrink)) self.settings.shrink else 1.0, 0.65, 1.35);
            const struct_edges = self.topology.stretch_edges[0..self.topology.structural_edge_count];
            for (struct_edges) |edge| {
                if (!self.near_body[edge.p0] and !self.near_body[edge.p1]) continue;
                const w0 = self.topology.inv_masses[edge.p0];
                const w1 = self.topology.inv_masses[edge.p1];
                const w_sum = w0 + w1;
                if (w_sum == 0.0) continue;
                const diff = math3.sub(self.positions[edge.p1], self.positions[edge.p0]);
                const curr_len = math3.len(diff);
                const max_len = edge.rest_len * shrink * 1.18;
                if (curr_len <= max_len or !(curr_len > 1e-7)) continue;
                const corr = (curr_len - max_len) / w_sum;
                const dir = math3.scale(diff, corr / curr_len);
                if (w0 > 0.0) self.positions[edge.p0] = math3.addScaled(self.positions[edge.p0], dir, w0);
                if (w1 > 0.0) self.positions[edge.p1] = math3.addScaled(self.positions[edge.p1], dir, -w1);
            }
            // Re-project any vertex pulled slightly back toward skin by the coherence pass.
            for (0..self.positions.len) |idx| {
                if (!self.near_body[idx] or self.topology.inv_masses[idx] == 0.0) continue;
                var pos = self.positions[idx];
                var mask = self.particle_col_mask[idx] & valid_bits;
                while (mask != 0) {
                    const ci: usize = @ctz(mask);
                    mask &= mask - 1;
                    if (analytical[ci].query(pos, alpha, inv_frame_dt, cloth_margin)) |contact| pos = contact.target;
                }
                for (analytical[overflow_start..]) |*col| {
                    if (col.query(pos, alpha, inv_frame_dt, cloth_margin)) |contact| pos = contact.target;
                }
                for (meshes) |*mesh_col| {
                    if (mesh_col.query(pos, inv_frame_dt, cloth_margin, max_mesh_search)) |contact| pos = contact.target;
                }
                self.positions[idx] = pos;
            }
        }

        // 3. Edge-midpoint AND triangle-centroid chordal poke-through guard: lifts curved
        //    edges and stretched triangle interiors cleanly over knees, hips, and shoulders.
        if (self.settings.chord_guard and run_chord_guard) {
            const struct_edges = self.topology.stretch_edges[0..self.topology.structural_edge_count];
            const max_chord_step = @max(self.settings.thickness * 1.5, 0.012);
            const edge_relax: f32 = if (is_hard_pass) 1.0 else 0.75;
            for (struct_edges) |edge| {
                if (!is_hard_pass and !self.near_body[edge.p0] and !self.near_body[edge.p1]) continue;
                const w0 = self.topology.inv_masses[edge.p0];
                const w1 = self.topology.inv_masses[edge.p1];
                const w_sum = w0 + w1;
                if (w_sum == 0.0) continue;

                const mid = math3.scale(math3.add(self.positions[edge.p0], self.positions[edge.p1]), 0.5);
                var best_pen: f32 = 0.0;
                var best_norm = math3.zero;
                var best_svel = math3.zero;

                var mask = (self.particle_col_mask[edge.p0] | self.particle_col_mask[edge.p1]) & valid_bits;
                while (mask != 0) {
                    const ci: usize = @ctz(mask);
                    mask &= mask - 1;
                    if (analytical[ci].query(mid, alpha, inv_frame_dt, cloth_margin)) |contact| {
                        if (contact.penetration > best_pen) {
                            best_pen = contact.penetration;
                            best_norm = contact.normal;
                            best_svel = contact.surface_velocity;
                        }
                    }
                }
                for (analytical[overflow_start..]) |*col| {
                    if (col.query(mid, alpha, inv_frame_dt, cloth_margin)) |contact| {
                        if (contact.penetration > best_pen) {
                            best_pen = contact.penetration;
                            best_norm = contact.normal;
                            best_svel = contact.surface_velocity;
                        }
                    }
                }
                for (meshes) |*mesh_col| {
                    if (mesh_col.query(mid, inv_frame_dt, cloth_margin, max_mesh_search)) |contact| {
                        if (contact.penetration > best_pen) {
                            best_pen = contact.penetration;
                            best_norm = contact.normal;
                            best_svel = contact.surface_velocity;
                        }
                    }
                }
                if (best_pen > 0.0) {
                    const clamped_pen = @min(best_pen, max_chord_step) * edge_relax;
                    const best_push = math3.scale(best_norm, clamped_pen);
                    const factor = 2.0 / w_sum;
                    if (w0 > 0.0) {
                        self.positions[edge.p0] = math3.addScaled(self.positions[edge.p0], best_push, w0 * factor);
                        self.near_body[edge.p0] = true;
                        if (!is_hard_pass and !self.contact_hit[edge.p0]) {
                            self.contact_hit[edge.p0] = true;
                            self.contact_normal[edge.p0] = best_norm;
                            self.contact_vel[edge.p0] = best_svel;
                        }
                    }
                    if (w1 > 0.0) {
                        self.positions[edge.p1] = math3.addScaled(self.positions[edge.p1], best_push, w1 * factor);
                        self.near_body[edge.p1] = true;
                        if (!is_hard_pass and !self.contact_hit[edge.p1]) {
                            self.contact_hit[edge.p1] = true;
                            self.contact_normal[edge.p1] = best_norm;
                            self.contact_vel[edge.p1] = best_svel;
                        }
                    }
                }
            }

            // Triangle-face centroid guard on the final hard pass: lifts stretched
            // triangle interiors that cut across curved knee/hip caps.
            if (is_hard_pass) {
                for (self.topology.sim_triangles) |tri| {
                    if (!self.near_body[tri[0]] and !self.near_body[tri[1]] and !self.near_body[tri[2]]) continue;
                    const w0 = self.topology.inv_masses[tri[0]];
                    const w1 = self.topology.inv_masses[tri[1]];
                    const w2 = self.topology.inv_masses[tri[2]];
                    const w_sum = w0 + w1 + w2;
                    if (w_sum == 0.0) continue;

                    const centroid = math3.scale(
                        math3.add(math3.add(self.positions[tri[0]], self.positions[tri[1]]), self.positions[tri[2]]),
                        1.0 / 3.0,
                    );
                    var best_pen: f32 = 0.0;
                    var best_norm = math3.zero;

                    var mask = (self.particle_col_mask[tri[0]] | self.particle_col_mask[tri[1]] | self.particle_col_mask[tri[2]]) & valid_bits;
                    while (mask != 0) {
                        const ci: usize = @ctz(mask);
                        mask &= mask - 1;
                        if (analytical[ci].query(centroid, alpha, inv_frame_dt, cloth_margin)) |contact| {
                            if (contact.penetration > best_pen) {
                                best_pen = contact.penetration;
                                best_norm = contact.normal;
                            }
                        }
                    }
                    for (analytical[overflow_start..]) |*col| {
                        if (col.query(centroid, alpha, inv_frame_dt, cloth_margin)) |contact| {
                            if (contact.penetration > best_pen) {
                                best_pen = contact.penetration;
                                best_norm = contact.normal;
                            }
                        }
                    }
                    for (meshes) |*mesh_col| {
                        if (mesh_col.query(centroid, inv_frame_dt, cloth_margin, max_mesh_search)) |contact| {
                            if (contact.penetration > best_pen) {
                                best_pen = contact.penetration;
                                best_norm = contact.normal;
                            }
                        }
                    }
                    if (best_pen > 0.0) {
                        const clamped_pen = @min(best_pen, max_chord_step);
                        const factor = 3.0 / w_sum;
                        const push = math3.scale(best_norm, clamped_pen * factor);
                        if (w0 > 0.0) self.positions[tri[0]] = math3.addScaled(self.positions[tri[0]], push, w0);
                        if (w1 > 0.0) self.positions[tri[1]] = math3.addScaled(self.positions[tri[1]], push, w1);
                        if (w2 > 0.0) self.positions[tri[2]] = math3.addScaled(self.positions[tri[2]], push, w2);
                    }
                }
            }
        }
    }

    /// Vertex-only zero-compliance projection pass (used at the very end of `finalHardBodyProjection`
    /// so no chord push or multi-collider wedge can leave any vertex inside any body collider).
    pub fn resolveBodyVerticesOnly(
        self: *Simulation,
        analytical: []const AnalyticalCollider,
        meshes: []const MeshCollider,
        inv_frame_dt: f32,
    ) void {
        const cloth_margin = @max(self.settings.thickness * 0.5, 0.001);
        const max_mesh_search = @max(cloth_margin * 8.0, 0.06);
        const overflow_start = @min(analytical.len, 64);
        const valid_bits = colliderMaskLimit(analytical.len);
        for (0..self.positions.len) |idx| {
            if (self.topology.inv_masses[idx] == 0.0) continue;
            var pos = self.positions[idx];
            var hit_any = false;
            var mask = self.particle_col_mask[idx] & valid_bits;
            while (mask != 0) {
                const ci: usize = @ctz(mask);
                mask &= mask - 1;
                if (analytical[ci].query(pos, 1.0, inv_frame_dt, cloth_margin)) |contact| {
                    pos = contact.target;
                    hit_any = true;
                }
            }
            for (analytical[overflow_start..]) |*col| {
                if (col.query(pos, 1.0, inv_frame_dt, cloth_margin)) |contact| {
                    pos = contact.target;
                    hit_any = true;
                }
            }
            for (meshes) |*mesh_col| {
                if (mesh_col.query(pos, inv_frame_dt, cloth_margin, max_mesh_search)) |contact| {
                    pos = contact.target;
                    hit_any = true;
                }
            }
            if (hit_any) {
                self.positions[idx] = pos;
                self.near_body[idx] = true;
            }
        }
    }

    /// Substep phase 4: derive velocities from `(x - x_prev) / substep_dt` with speed clamp
    /// and optional 240 Hz momentum-conserving Rayleigh internal edge damping.
    pub fn stepSubstepDeriveVelocity(self: *Simulation, substep_dt: f32, apply_edge_damp: bool, damp_stride: f32) void {
        const inv_dt = 1.0 / @max(substep_dt, 1e-6);
        const max_spd = @max(self.settings.max_speed, 1.0);
        const max_spd_sq = max_spd * max_spd;

        for (0..self.positions.len) |idx| {
            if (self.topology.inv_masses[idx] == 0.0) {
                self.velocities[idx] = math3.scale(math3.sub(self.positions[idx], self.prev_positions[idx]), inv_dt);
                continue;
            }
            var vel = math3.scale(math3.sub(self.positions[idx], self.prev_positions[idx]), inv_dt);
            // Inelastic contact velocity damping: prevents hard collision projections from
            // injecting artificial elastic slingshot velocity (`pen / substep_dt`).
            if (self.contact_hit[idx]) {
                const normal = self.contact_normal[idx];
                const body_vel = self.contact_vel[idx];
                const rel_vel = math3.sub(vel, body_vel);
                const vn = math3.dot(rel_vel, normal);
                // Remove excess rebound velocity along the surface normal (zero bounce)
                // and gently damp tangential sliding spikes.
                const tang = math3.sub(rel_vel, math3.scale(normal, vn));
                const damped_vn = @min(vn, 0.15) * 0.2;
                vel = math3.add(body_vel, math3.add(math3.scale(tang, 0.75), math3.scale(normal, @max(damped_vn, 0.0))));
            }
            const spd_sq = math3.lenSq(vel);
            if (spd_sq > max_spd_sq) {
                vel = math3.scale(vel, max_spd / @sqrt(spd_sq));
            }
            self.velocities[idx] = vel;
        }

        // Momentum-conserving internal Rayleigh edge velocity damping (evaluated at 240 Hz):
        // damps relative stretch chatter along structural edges without slowing global swing/drape.
        if (apply_edge_damp) {
            const edge_damp = std.math.clamp(@max(self.settings.damping, 0.0) * substep_dt * damp_stride * 1.6, 0.0, 0.22);
            if (edge_damp > 1e-5) {
                const struct_edges = self.topology.stretch_edges[0..self.topology.structural_edge_count];
                for (struct_edges) |edge| {
                    const w0 = self.topology.inv_masses[edge.p0];
                    const w1 = self.topology.inv_masses[edge.p1];
                    const w_sum = w0 + w1;
                    if (w_sum == 0.0) continue;
                    const diff = math3.sub(self.positions[edge.p1], self.positions[edge.p0]);
                    const len_sq = math3.lenSq(diff);
                    if (!(len_sq > 1e-10)) continue;
                    const rel_v = math3.sub(self.velocities[edge.p1], self.velocities[edge.p0]);
                    const proj = math3.dot(rel_v, diff) / len_sq;
                    const impulse_scale = (proj * edge_damp) / w_sum;
                    if (w0 > 0.0) self.velocities[edge.p0] = math3.addScaled(self.velocities[edge.p0], diff, impulse_scale * w0);
                    if (w1 > 0.0) self.velocities[edge.p1] = math3.addScaled(self.velocities[edge.p1], diff, -impulse_scale * w1);
                }
            }
        }
    }

    /// Final zero-compliance body projection at `alpha = 1.0` after all XPBD iterations
    /// so internal stretch/bend springs can never pull cloth back inside the body mesh.
    pub fn finalHardBodyProjection(
        self: *Simulation,
        analytical: []const AnalyticalCollider,
        meshes: []const MeshCollider,
        inv_frame_dt: f32,
    ) void {
        // Lift penetrating chords, triangle centroids, and vertices, then run two
        // bitmask vertex passes to settle multi-collider wedges strictly onto skin.
        self.resolveBodyCollisions(analytical, meshes, 1.0, inv_frame_dt, 0.0, true, true);
        self.resolveBodyVerticesOnly(analytical, meshes, inv_frame_dt);
        self.resolveBodyVerticesOnly(analytical, meshes, inv_frame_dt);
    }

    /// The last door of a frame: when anything left a particle not finite
    /// (numbers the settings and the API doors did not catch), the whole garment
    /// goes back to its reference pose (`pin_curr`, else its rest pose) at rest,
    /// rather than hand NaN to the renderer, the digest and every later frame.
    fn recoverNonFinite(self: *Simulation) void {
        for (self.positions, self.velocities) |pos, vel| {
            if (!math3.isFinite(pos) or !math3.isFinite(vel)) break;
        } else return;
        for (self.positions, self.prev_positions, self.velocities, self.pin_curr, self.topology.rest_positions) |*pos, *prev, *vel, pin, rest| {
            pos.* = if (math3.isFinite(pin)) pin else rest;
            prev.* = pos.*;
            vel.* = math3.zero;
        }
    }

    /// Recompute normals, world AABB, fold metrics, and exact raw penetration telemetry.
    pub fn endFrame(
        self: *Simulation,
        analytical: []const AnalyticalCollider,
        meshes: []const MeshCollider,
    ) void {
        self.recoverNonFinite();
        self.rebuildRenderMesh();

        // Measure exact raw body penetration at end of frame (`0.0` = strictly zero clipping!).
        var max_vert_pen: f32 = 0.0;
        var max_chord_pen: f32 = 0.0;
        const probe_search = @max(self.settings.thickness * 4.0, 0.04);
        const overflow_start = @min(analytical.len, 64);
        const valid_bits = colliderMaskLimit(analytical.len);

        for (0..self.positions.len) |idx| {
            if (self.topology.inv_masses[idx] == 0.0) continue;
            const pos = self.positions[idx];
            var mask = self.particle_col_mask[idx] & valid_bits;
            while (mask != 0) {
                const ci: usize = @ctz(mask);
                mask &= mask - 1;
                const col = &analytical[ci];
                if (col.kind != .plane and !col.swept_aabb.containsPadded(pos, 0.002)) continue;
                const sd = col.signedDistanceAtEnd(pos);
                if (sd < 0.0) max_vert_pen = @max(max_vert_pen, -sd);
            }
            for (analytical[overflow_start..]) |*col| {
                if (col.kind != .plane and !col.swept_aabb.containsPadded(pos, 0.002)) continue;
                const sd = col.signedDistanceAtEnd(pos);
                if (sd < 0.0) max_vert_pen = @max(max_vert_pen, -sd);
            }
            for (meshes) |*mesh_col| {
                const sd = mesh_col.signedDistancePrepared(pos, probe_search);
                if (sd < 0.0) max_vert_pen = @max(max_vert_pen, -sd);
            }
        }

        if (self.settings.chord_guard) {
            const struct_edges = self.topology.stretch_edges[0..self.topology.structural_edge_count];
            for (struct_edges) |edge| {
                if (!self.near_body[edge.p0] and !self.near_body[edge.p1]) continue;
                if (self.topology.inv_masses[edge.p0] == 0.0 and self.topology.inv_masses[edge.p1] == 0.0) continue;
                const mid = math3.scale(math3.add(self.positions[edge.p0], self.positions[edge.p1]), 0.5);
                var mask = (self.particle_col_mask[edge.p0] | self.particle_col_mask[edge.p1]) & valid_bits;
                while (mask != 0) {
                    const ci: usize = @ctz(mask);
                    mask &= mask - 1;
                    const col = &analytical[ci];
                    if (col.kind != .plane and !col.swept_aabb.containsPadded(mid, 0.002)) continue;
                    const sd = col.signedDistanceAtEnd(mid);
                    if (sd < 0.0) max_chord_pen = @max(max_chord_pen, -sd);
                }
                for (analytical[overflow_start..]) |*col| {
                    if (col.kind != .plane and !col.swept_aabb.containsPadded(mid, 0.002)) continue;
                    const sd = col.signedDistanceAtEnd(mid);
                    if (sd < 0.0) max_chord_pen = @max(max_chord_pen, -sd);
                }
                for (meshes) |*mesh_col| {
                    const sd = mesh_col.signedDistancePrepared(mid, probe_search);
                    if (sd < 0.0) max_chord_pen = @max(max_chord_pen, -sd);
                }
            }
            for (self.topology.sim_triangles) |tri| {
                if (!self.near_body[tri[0]] and !self.near_body[tri[1]] and !self.near_body[tri[2]]) continue;
                if (self.topology.inv_masses[tri[0]] == 0.0 and
                    self.topology.inv_masses[tri[1]] == 0.0 and
                    self.topology.inv_masses[tri[2]] == 0.0) continue;
                const centroid = math3.scale(
                    math3.add(math3.add(self.positions[tri[0]], self.positions[tri[1]]), self.positions[tri[2]]),
                    1.0 / 3.0,
                );
                var mask = (self.particle_col_mask[tri[0]] | self.particle_col_mask[tri[1]] | self.particle_col_mask[tri[2]]) & valid_bits;
                while (mask != 0) {
                    const ci: usize = @ctz(mask);
                    mask &= mask - 1;
                    const col = &analytical[ci];
                    if (col.kind != .plane and !col.swept_aabb.containsPadded(centroid, 0.002)) continue;
                    const sd = col.signedDistanceAtEnd(centroid);
                    if (sd < 0.0) max_chord_pen = @max(max_chord_pen, -sd);
                }
                for (analytical[overflow_start..]) |*col| {
                    if (col.kind != .plane and !col.swept_aabb.containsPadded(centroid, 0.002)) continue;
                    const sd = col.signedDistanceAtEnd(centroid);
                    if (sd < 0.0) max_chord_pen = @max(max_chord_pen, -sd);
                }
                for (meshes) |*mesh_col| {
                    const sd = mesh_col.signedDistancePrepared(centroid, probe_search);
                    if (sd < 0.0) max_chord_pen = @max(max_chord_pen, -sd);
                }
            }
        }

        self.stats.max_body_penetration = max_vert_pen;
        self.stats.max_chord_penetration = max_chord_pen;

        // Sample dihedral fold deviation from rest angle (strided for speed on large meshes).
        const quad_count = self.topology.bend_quads.len;
        const stride: usize = @max(1, quad_count / 512);
        var fold_sum: f64 = 0.0;
        var fold_samples: usize = 0;
        var q_idx: usize = 0;
        while (q_idx < quad_count) : (q_idx += stride) {
            const quad = self.topology.bend_quads[q_idx];
            const phi = garment.computeDihedralAngle(
                self.positions[quad.p0],
                self.positions[quad.p1],
                self.positions[quad.p2],
                self.positions[quad.p3],
            );
            fold_sum += @abs(phi - quad.rest_angle);
            fold_samples += 1;
        }
        self.stats.mean_fold_angle = if (fold_samples > 0)
            @floatCast(fold_sum / @as(f64, @floatFromInt(fold_samples)))
        else
            0.0;
    }

    /// Recompute smooth area-weighted vertex normals, scatter positions + normals
    /// to `render_vertices`, update `bounds`, and bump `version`.
    pub fn rebuildRenderMesh(self: *Simulation) void {
        @memset(self.sim_normals, math3.zero);
        for (self.topology.sim_triangles, 0..) |tri, tri_idx| {
            const p0 = self.positions[tri[0]];
            const p1 = self.positions[tri[1]];
            const p2 = self.positions[tri[2]];
            const area_norm = math3.cross(math3.sub(p1, p0), math3.sub(p2, p0));
            self.tri_normals[tri_idx] = math3.normalizeOr(area_norm, .{ 0, 1, 0 });
            self.sim_normals[tri[0]] = math3.add(self.sim_normals[tri[0]], area_norm);
            self.sim_normals[tri[1]] = math3.add(self.sim_normals[tri[1]], area_norm);
            self.sim_normals[tri[2]] = math3.add(self.sim_normals[tri[2]], area_norm);
        }

        var box = Aabb.empty;
        for (0..self.positions.len) |idx| {
            self.sim_normals[idx] = math3.normalizeOr(self.sim_normals[idx], .{ 0, 1, 0 });
            // Seed presentation-smoothed normal accumulator with self weight 4.0 (~22% neighbor blend).
            self.smooth_normals[idx] = math3.scale(self.sim_normals[idx], 4.0);
            box.include(self.positions[idx]);
        }
        self.bounds = box;

        // Single-pass crease-preserving normal smoothing (presentation only): removes
        // low-poly triangular shading facets without blurring genuine cloth creases.
        const struct_edges = self.topology.stretch_edges[0..self.topology.structural_edge_count];
        for (struct_edges) |edge| {
            const n0 = self.sim_normals[edge.p0];
            const n1 = self.sim_normals[edge.p1];
            const align_dot = math3.dot(n0, n1);
            if (align_dot > 0.35) {
                const w = align_dot * 0.32;
                self.smooth_normals[edge.p0] = math3.addScaled(self.smooth_normals[edge.p0], n1, w);
                self.smooth_normals[edge.p1] = math3.addScaled(self.smooth_normals[edge.p1], n0, w);
            }
        }
        for (0..self.positions.len) |idx| {
            self.smooth_normals[idx] = math3.normalizeOr(self.smooth_normals[idx], self.sim_normals[idx]);
        }

        for (self.render_vertices, 0..) |*vert, vert_idx| {
            const sim_idx = self.topology.render_to_sim[vert_idx];
            const pos = self.positions[sim_idx];
            const norm = self.smooth_normals[sim_idx];
            vert.px = pos[0];
            vert.py = pos[1];
            vert.pz = pos[2];
            vert.nx = norm[0];
            vert.ny = norm[1];
            vert.nz = norm[2];
        }
        self.version +%= 1;
    }

    /// Deterministic 64-bit state digest covering all particle positions and velocities.
    pub fn digest(self: *const Simulation) u64 {
        var hasher = std.hash.Wyhash.init(0xC107_D19E_5700_0001);
        for (self.positions) |pos| {
            const bits: [3]u32 = .{ canonicalFloatBits(pos[0]), canonicalFloatBits(pos[1]), canonicalFloatBits(pos[2]) };
            hasher.update(std.mem.asBytes(&bits));
        }
        for (self.velocities) |vel| {
            const bits: [3]u32 = .{ canonicalFloatBits(vel[0]), canonicalFloatBits(vel[1]), canonicalFloatBits(vel[2]) };
            hasher.update(std.mem.asBytes(&bits));
        }
        return hasher.final();
    }

    // ─── Internal Physics Passes ─────────────────────────────────────────────

    fn computeAerodynamicForces(self: *Simulation) void {
        @memset(self.aero_accel, math3.zero);
        const drag = @max(self.settings.drag, 0.0);
        const base_wind = self.settings.wind;
        const turb = @max(self.settings.turbulence, 0.0);
        if (drag <= 1e-6 and math3.lenSq(base_wind) <= 1e-8 and turb <= 1e-6) return;

        const sim_time = self.sim_time;
        for (self.topology.sim_triangles) |tri| {
            const p0 = self.positions[tri[0]];
            const p1 = self.positions[tri[1]];
            const p2 = self.positions[tri[2]];
            const cross_vec = math3.cross(math3.sub(p1, p0), math3.sub(p2, p0));
            const twice_area = math3.len(cross_vec);
            if (!(twice_area > 1e-8)) continue;
            const area = 0.5 * twice_area;
            const tri_normal = math3.scale(cross_vec, 1.0 / twice_area);

            const centroid = math3.scale(math3.add(math3.add(p0, p1), p2), 1.0 / 3.0);
            const tri_vel = math3.scale(math3.add(math3.add(self.velocities[tri[0]], self.velocities[tri[1]]), self.velocities[tri[2]]), 1.0 / 3.0);

            var local_wind = base_wind;
            if (turb > 0.0) {
                const gust_x = @sin(centroid[1] * 3.1 + sim_time * 4.3 + centroid[2] * 1.7);
                const gust_y = @cos(centroid[0] * 2.7 + sim_time * 3.1);
                const gust_z = @sin(centroid[0] * 3.7 - sim_time * 5.1 + centroid[1] * 2.3);
                local_wind = math3.add(local_wind, .{ gust_x * turb, gust_y * turb * 0.4, gust_z * turb });
            }

            const rel_vel = math3.sub(local_wind, tri_vel);
            const normal_spd = math3.dot(rel_vel, tri_normal);
            // Aerodynamic pressure normal to triangle + gentle tangential skin drag.
            const normal_force = math3.scale(tri_normal, drag * area * normal_spd * (@abs(normal_spd) + 0.8));
            const tang_vel = math3.sub(rel_vel, math3.scale(tri_normal, normal_spd));
            const tang_force = math3.scale(tang_vel, drag * 0.2 * area);
            const force_third = math3.scale(math3.add(normal_force, tang_force), 1.0 / 3.0);

            inline for (0..3) |corner| {
                const pid = tri[corner];
                const inv_m = self.topology.inv_masses[pid];
                if (inv_m > 0.0) {
                    self.aero_accel[pid] = math3.addScaled(self.aero_accel[pid], force_third, inv_m);
                }
            }
        }
    }

    /// Exact singularity-free XPBD dihedral bending step (Bridson / Grinspun gradients).
    /// Conserves linear and angular momentum identically across all dihedral angles `(-pi, pi)`.
    fn solveDihedralQuad(self: *Simulation, quad: garment.BendQuad, bend_alpha: f32) void {
        const w0 = self.topology.inv_masses[quad.p0];
        const w1 = self.topology.inv_masses[quad.p1];
        const w2 = self.topology.inv_masses[quad.p2];
        const w3 = self.topology.inv_masses[quad.p3];
        if (w0 + w1 + w2 + w3 == 0.0) return;

        const p0 = self.positions[quad.p0];
        const p1 = self.positions[quad.p1];
        const p2 = self.positions[quad.p2];
        const p3 = self.positions[quad.p3];

        const edge = math3.sub(p1, p0);
        const edge_len = math3.len(edge);
        if (!(edge_len > 1e-6)) return;
        const inv_edge_len = 1.0 / edge_len;
        const edge_hat = math3.scale(edge, inv_edge_len);

        const r2 = math3.sub(p2, p0);
        const r3 = math3.sub(p3, p0);
        const c1 = math3.cross(edge, r2);
        const c2 = math3.cross(r3, edge);
        const len_c1 = math3.len(c1);
        const len_c2 = math3.len(c2);
        if (!(len_c1 > 1e-7) or !(len_c2 > 1e-7)) return;

        const n1 = math3.scale(c1, 1.0 / len_c1);
        const n2 = math3.scale(c2, 1.0 / len_c2);
        const cos_phi = std.math.clamp(math3.dot(n1, n2), -1.0, 1.0);
        // Fast early-out for nearly flat quads (skips `atan2` and gradient computation).
        if (cos_phi > 0.99998 and @abs(quad.rest_angle) < 1e-4) return;
        const sin_phi = math3.dot(math3.cross(n2, n1), edge_hat);
        const phi = std.math.atan2(sin_phi, cos_phi);
        // Shortest signed angular difference in [-pi, pi].
        var constraint = phi - quad.rest_angle;
        if (constraint > std.math.pi) constraint -= 2.0 * std.math.pi;
        if (constraint < -std.math.pi) constraint += 2.0 * std.math.pi;
        if (@abs(constraint) < 1e-5) return;
        // Clamp per-substep linearized angular correction to prevent tangent-step triangle
        // inflation on sharp 180° knee/elbow folds (0.30 rad/substep = 137°/frame at 8 substeps).
        const clamped_c = std.math.clamp(constraint, -0.30, 0.30);

        // Exact geometric gradients: `grad_p2 = (|e| / |c1|) * n1`, `grad_p3 = (|e| / |c2|) * n2`.
        const grad2 = math3.scale(n1, edge_len / len_c1);
        const grad3 = math3.scale(n2, edge_len / len_c2);
        const proj2 = math3.dot(r2, edge_hat) * inv_edge_len;
        const proj3 = math3.dot(r3, edge_hat) * inv_edge_len;
        const grad1 = math3.add(math3.scale(grad2, -proj2), math3.scale(grad3, -proj3));
        const grad0 = math3.add(math3.scale(grad2, -(1.0 - proj2)), math3.scale(grad3, -(1.0 - proj3)));

        // Discrete Shells aspect-ratio factor `A_e / |e|^2` makes bending stiffness
        // invariant to triangle aspect ratio (`len_c1 + len_c2 = 2 * (A1 + A2)`).
        const shell_area_factor = (0.5 * (len_c1 + len_c2)) * inv_edge_len * inv_edge_len;
        const denom = w0 * math3.lenSq(grad0) +
            w1 * math3.lenSq(grad1) +
            w2 * math3.lenSq(grad2) +
            w3 * math3.lenSq(grad3) +
            bend_alpha * shell_area_factor;
        if (!(denom > 1e-12)) return;

        const delta_lambda = -clamped_c / denom;
        if (w0 > 0.0) self.positions[quad.p0] = math3.addScaled(self.positions[quad.p0], grad0, delta_lambda * w0);
        if (w1 > 0.0) self.positions[quad.p1] = math3.addScaled(self.positions[quad.p1], grad1, delta_lambda * w1);
        if (w2 > 0.0) self.positions[quad.p2] = math3.addScaled(self.positions[quad.p2], grad2, delta_lambda * w2);
        if (w3 > 0.0) self.positions[quad.p3] = math3.addScaled(self.positions[quad.p3], grad3, delta_lambda * w3);
    }
};

// ─── Multi-Garment Layer Collision ──────────────────────────────────────────

/// Gather symmetric candidate cross-garment contacts between `outer` (higher or equal `layer`)
/// and `inner` (lower or equal `layer`), populating `scratch`:
/// - `tri_pairs`: `outer` dynamic vertices vs nearest `inner` triangle
/// - `inner_tri_pairs`: `inner` vertices vs nearest `outer` triangle (blocks protruding
///   inner knees/elbows from poking through coarser outer skirt/sleeve faces)
pub fn gatherLayerPair(
    allocator: Allocator,
    outer: *const Simulation,
    inner: *const Simulation,
    pad: f32,
    scratch: *CrossScratch,
) !void {
    scratch.clear();
    try scratch.outer_before.resize(allocator, outer.positions.len);
    try scratch.inner_before.resize(allocator, inner.positions.len);
    const min_sep = 0.5 * (@max(outer.settings.thickness, 0.001) + @max(inner.settings.thickness, 0.001));
    const query_r = min_sep + @min(pad, 0.022);
    const query_r_sq = query_r * query_r;
    if (!outer.bounds.expanded(query_r).overlaps(inner.bounds)) return;
    // The same check budget as the self-collision gather: two garments
    // collapsed into one hash cell would otherwise examine n x m candidates.
    const check_budget = (outer.positions.len + inner.positions.len) * max_broadphase_checks_per_particle;
    var checks: usize = 0;

    // 1. Outer dynamic particles vs inner triangles.
    outer_pass: for (outer.positions, 0..) |pos, idx| {
        if (outer.topology.inv_masses[idx] == 0.0) continue;
        if (!inner.bounds.containsPadded(pos, query_r)) continue;
        const cx = inner.tri_hash.coordOf(pos[0]);
        const cy = inner.tri_hash.coordOf(pos[1]);
        const cz = inner.tri_hash.coordOf(pos[2]);
        var best_tri: u32 = std.math.maxInt(u32);
        var best_dist_sq: f32 = query_r_sq;
        for (inner.tri_hash.bucketItems(cx, cy, cz)) |tri_idx| {
            if (checks >= check_budget) break :outer_pass;
            checks += 1;
            if (!inner.tri_aabbs[tri_idx].containsPadded(pos, query_r)) continue;
            const tri = inner.topology.sim_triangles[tri_idx];
            const v0 = inner.positions[tri[0]];
            const plane_d = @abs(math3.dot(math3.sub(pos, v0), inner.tri_normals[tri_idx]));
            if (plane_d > query_r) continue;
            const closest = math3.closestPointOnTriangle(pos, v0, inner.positions[tri[1]], inner.positions[tri[2]]);
            if (closest.dist_sq < best_dist_sq) {
                best_dist_sq = closest.dist_sq;
                best_tri = tri_idx;
            }
        }
        if (best_tri != std.math.maxInt(u32)) {
            try scratch.tri_pairs.append(allocator, .{
                .outer_particle = @intCast(idx),
                .inner_tri = best_tri,
            });
        }
    }

    scratch.facing = if (outer.settings.settles) facingOf(outer, inner, scratch.tri_pairs.items) else 1;
    scratch.side = if (outer.settings.settles) sideOf(outer, inner, scratch.facing) else 1;

    // 2. Inner particles vs outer triangles (prevents finer inner garments poking through
    //    the interior of coarser outer triangles, e.g., bent tights knee vs pleated skirt).
    checks = 0;
    inner_pass: for (inner.positions, 0..) |pos, idx| {
        if (!outer.bounds.containsPadded(pos, query_r)) continue;
        const cx = outer.tri_hash.coordOf(pos[0]);
        const cy = outer.tri_hash.coordOf(pos[1]);
        const cz = outer.tri_hash.coordOf(pos[2]);
        var best_tri: u32 = std.math.maxInt(u32);
        var best_dist_sq: f32 = query_r_sq;
        for (outer.tri_hash.bucketItems(cx, cy, cz)) |tri_idx| {
            if (checks >= check_budget) break :inner_pass;
            checks += 1;
            if (!outer.tri_aabbs[tri_idx].containsPadded(pos, query_r)) continue;
            const tri = outer.topology.sim_triangles[tri_idx];
            if (outer.topology.inv_masses[tri[0]] == 0.0 and
                outer.topology.inv_masses[tri[1]] == 0.0 and
                outer.topology.inv_masses[tri[2]] == 0.0) continue;
            const o0 = outer.positions[tri[0]];
            const plane_d = @abs(math3.dot(math3.sub(pos, o0), outer.tri_normals[tri_idx]));
            if (plane_d > query_r) continue;
            const closest = math3.closestPointOnTriangle(pos, o0, outer.positions[tri[1]], outer.positions[tri[2]]);
            if (closest.dist_sq < best_dist_sq) {
                best_dist_sq = closest.dist_sq;
                best_tri = tri_idx;
            }
        }
        if (best_tri != std.math.maxInt(u32)) {
            try scratch.inner_tri_pairs.append(allocator, .{
                .inner_particle = @intCast(idx),
                .outer_tri = best_tri,
            });
        }
    }
}

/// Whether the meshes of two cloths face the same way, 1, or against each other, -1. Nobody sees which
/// way a mesh faces, cloth is drawn on both sides, so a cape stays outside a skirt with either. Their
/// reference poses decide, and only where those lie across each other what most of the points of `outer`
/// that are near `inner` do: a cape that a turn had wrapped up voted itself turned around, and was pushed
/// inside the skirt for good.
fn facingOf(outer: *const Simulation, inner: *const Simulation, pairs: []const CrossTriPair) f32 {
    const in_pose = facingInPose(outer, inner);
    if (@abs(in_pose) > 0.3) return std.math.sign(in_pose);
    var sum = 0.25 * @as(f32, @floatFromInt(outer.positions.len)) * in_pose;
    for (pairs) |pair| sum += math3.dot(outer.sim_normals[pair.outer_particle], inner.tri_normals[pair.inner_tri]);
    return if (sum < 0) -1 else 1;
}

/// The side of `inner` that `outer` belongs on: 1 where the inner one faces, or -1 where that is the wrong one,
/// because its mesh is turned around. A cloth that is pinned all around, as at a waist, has an outside of its own
/// (`outwardOf`), however narrow the other one is pinned. Two sheets have none: there the pins tell, which never
/// leave the reference pose, but only where those of both say the same. Else it is 1, as in 1.0.
fn sideOf(outer: *const Simulation, inner: *const Simulation, facing: f32) f32 {
    const inner_out = outwardOf(inner);
    if (@abs(inner_out) > 0.5) return std.math.sign(inner_out);
    const outer_out = outwardOf(outer);
    if (@abs(outer_out) > 0.5) return facing * std.math.sign(outer_out);
    const outer_pins = pinsAbove(outer, inner);
    const inner_pins = pinsAbove(inner, outer);
    const is_behind = outer_pins.above < -0.3 * outer_pins.weight and facing * inner_pins.above > 0.3 * inner_pins.weight;
    return if (is_behind) -1 else 1;
}

/// Whether the reference pose of `sim` faces away from the middle of its pins, there where they are: 1 for a skirt,
/// however flared, -1 for one whose mesh is turned inside out, and 0 for a sheet that hangs from a line or a point.
fn outwardOf(sim: *const Simulation) f32 {
    var middle = math3.zero;
    var pins: usize = 0;
    for (sim.topology.inv_masses, sim.pin_curr) |inv_mass, pin| {
        if (inv_mass != 0) continue;
        middle = math3.add(middle, pin);
        pins += 1;
    }
    if (pins < 3) return 0;
    middle = math3.scale(middle, 1 / @as(f32, @floatFromInt(pins)));
    const pin_stride = pins / 12 + 1;
    const stride = sim.topology.sim_triangles.len / 128 + 1;
    var sum: f32 = 0;
    var most: f32 = 0;
    var looked_at: f32 = 0;
    var seen: usize = 0;
    for (sim.topology.inv_masses, sim.pin_curr) |inv_mass, pin| {
        if (inv_mass != 0) continue;
        seen += 1;
        if (seen % pin_stride != 0) continue;
        const nearest = nearestInPose(sim, stride, pin) orelse return 0;
        const away = math3.dot(math3.normalizeOr(math3.sub(pin, middle), math3.zero), normalInPose(sim, nearest.index));
        sum += away;
        most += @abs(away);
        looked_at += 1;
    }
    // A sheet's pins lie in its own plane; a very flared skirt faces mostly up, but all of it a little outward.
    return if (most > 0.15 * looked_at) sum / most else 0;
}

/// How far the pins of `sim` lie above the reference pose of `other`, on the side it faces, against its nearest
/// triangle: a dozen of them, and of its triangles a hundred or so. The nearer a pin, the more it counts, and
/// `above` goes from `weight` down to minus as much.
fn pinsAbove(sim: *const Simulation, other: *const Simulation) struct { above: f32, weight: f32 } {
    var pins: usize = 0;
    for (sim.topology.inv_masses) |inv_mass| pins += @intFromBool(inv_mass == 0);
    const pin_stride = pins / 12 + 1;
    const stride = other.topology.sim_triangles.len / 128 + 1;
    var above: f32 = 0;
    var weight: f32 = 0;
    var seen: usize = 0;
    for (sim.topology.inv_masses, sim.pin_curr) |inv_mass, pin| {
        if (inv_mass != 0) continue;
        seen += 1;
        if (seen % pin_stride != 0) continue;
        const nearest = nearestInPose(other, stride, pin) orelse break;
        const near = 1 / (nearest.dist_sq + 1e-4);
        above += near * math3.dot(math3.sub(pin, middleInPose(other, nearest.index)), normalInPose(other, nearest.index)) / @sqrt(nearest.dist_sq + 1e-12);
        weight += near;
    }
    return .{ .above = above, .weight = weight };
}

/// How far two reference poses face the same way, from -1 to 1. What lies near the other cloth counts, not the
/// far side of a skirt: all around it the directions cancel each other out, and a narrow sheet under it then
/// faced now this way, now that, from one frame to the next.
fn facingInPose(outer: *const Simulation, inner: *const Simulation) f32 {
    const from_outer = facingBeside(outer, inner);
    const from_inner = facingBeside(inner, outer);
    return (from_outer.alike + from_inner.alike) / @max(from_outer.weight + from_inner.weight, 1e-12);
}

/// The sum over some triangles of `sim`, each beside the nearest of some of `other`; the nearer, the more it counts.
fn facingBeside(sim: *const Simulation, other: *const Simulation) struct { alike: f32, weight: f32 } {
    const stride = sim.topology.sim_triangles.len / 24 + 1;
    const other_stride = other.topology.sim_triangles.len / 128 + 1;
    var sum: f32 = 0;
    var weight: f32 = 0;
    var index: usize = 0;
    while (index < sim.topology.sim_triangles.len) : (index += stride) {
        const nearest = nearestInPose(other, other_stride, middleInPose(sim, index)) orelse break;
        const near = 1 / (nearest.dist_sq + 4e-4);
        sum += near * math3.dot(normalInPose(sim, index), normalInPose(other, nearest.index));
        weight += near;
    }
    return .{ .alike = sum, .weight = weight };
}

/// Of every `stride`th triangle of the reference pose of `sim` the one nearest to `point`; null where it has none.
fn nearestInPose(sim: *const Simulation, stride: usize, point: Vec3) ?struct { index: usize, dist_sq: f32 } {
    if (sim.topology.sim_triangles.len == 0) return null;
    var nearest: usize = 0;
    var dist_sq: f32 = std.math.floatMax(f32);
    var index: usize = 0;
    while (index < sim.topology.sim_triangles.len) : (index += stride) {
        const far = math3.distSq(point, middleInPose(sim, index));
        if (far >= dist_sq) continue;
        dist_sq = far;
        nearest = index;
    }
    return .{ .index = nearest, .dist_sq = dist_sq };
}

fn cornersInPose(sim: *const Simulation, index: usize) [3]Vec3 {
    const corners = sim.topology.sim_triangles[index];
    return .{ sim.pin_curr[corners[0]], sim.pin_curr[corners[1]], sim.pin_curr[corners[2]] };
}

fn middleInPose(sim: *const Simulation, index: usize) Vec3 {
    const first, const second, const third = cornersInPose(sim, index);
    return math3.scale(math3.add(first, math3.add(second, third)), 1.0 / 3.0);
}

fn normalInPose(sim: *const Simulation, index: usize) Vec3 {
    const first, const second, const third = cornersInPose(sim, index);
    return math3.normalizeOr(math3.cross(math3.sub(second, first), math3.sub(third, first)), math3.zero);
}

/// How two layers push each other apart (`pushLayers`).
pub const LayerPush = struct {
    /// One small step, in seconds.
    substep_dt: f32,
    /// The last push of a frame: three passes that leave `inner` where it is.
    is_hard_pass: bool = false,
    /// `World.cloth_settles`: a pinned corner takes its share of a push, and a push stops
    /// what comes nearer without giving it any speed away again.
    settles: bool = true,
};

/// **The fastest a layer pushes a point of another**, in m/s: 12.5 cm in one of eight small steps.
/// Layers that hold push up to 7 cm in a turn of half around in 0.2 s; a point that was thrown
/// went 25 cm to 900 m in a single step.
pub const max_push_speed: f32 = 60;

/// How much of a push the point's velocity did not hear of in zigame 1.0: the rest of it was
/// speed away from the other layer, for ever where two layers press on each other.
const push_inelastic: f32 = 0.85;

/// **How much alike two layers must face to push each other**: the cosine of 45 degrees between the
/// normal of a point and that of the triangle. The outer one is kept on one side of the inner one,
/// and where one of them is folded over that is the wrong side: pushed there, a skirt rolled
/// itself up at the hip and never came down. A mesh that faces the other way as a whole counts
/// turned around (`facingOf`, `sideOf`).
const alike: f32 = 0.7;

/// **Or how little the inner one has turned away there** from its reference pose, the cosine of 73 degrees, for a
/// point that is through it. It lies on the body, so then the outer one is folded and the side is right: without
/// it one cape in five kept a patch inside a wide skirt after a fast turn. Points that are only near it caught
/// threads of their folds on it, and a wide outer one, that hangs nothing like its reference pose, pushed a
/// sheet under it about for ever.
const unfolded: f32 = 0.3;

/// Whether the triangle `index` of `sim`, that faces `normal` now, still faces as in its reference pose.
fn isUnfolded(sim: *const Simulation, index: u32, normal: Vec3) bool {
    return math3.dot(normalInPose(sim, index), normal) >= unfolded;
}

/// How much of a push of `gained` metres along `normal` a velocity does not hear of, for a point
/// and a triangle whose way in this step is `nearer`: all but what stops them.
fn unheard(push: LayerPush, nearer: Vec3, normal: Vec3, gained: f32) f32 {
    if (!push.settles) return push_inelastic;
    if (!(gained > 1e-9)) return 1;
    return 1 - std.math.clamp(-math3.dot(nearer, normal) / gained, 0, 1);
}

/// **Cloth rubs on cloth, as it does on a body**: how far the way `slid` that one has come along the
/// other in this step is taken back, for a push of `gained` metres along `normal`. Without it, as
/// in zigame 1.0, a skirt slides round the petticoat under it and back, for ever.
fn rubbed(push: LayerPush, friction: f32, slid: Vec3, normal: Vec3, gained: f32) Vec3 {
    if (!push.settles or push.is_hard_pass) return math3.zero;
    const along = math3.sub(slid, math3.scale(normal, math3.dot(slid, normal)));
    const far = math3.len(along);
    if (!(far > 1e-7)) return math3.zero;
    return math3.scale(along, -@min(1, gained * friction / far));
}

/// How much two cloths rub on each other: the mean of what each says.
fn frictionOf(outer: *const Simulation, inner: *const Simulation) f32 {
    return std.math.clamp(0.5 * (outer.settings.friction + inner.settings.friction), 0, 1);
}

/// How far the point of a triangle at `shares` has come in this step.
fn wayOf(sim: *const Simulation, corners: [3]u32, shares: [3]f32) Vec3 {
    var way = math3.zero;
    for (corners, shares) |corner, share| way = math3.addScaled(way, math3.sub(sim.positions[corner], sim.prev_positions[corner]), share);
    return way;
}

/// **Push the layers of a gathered pair apart, and throw no point.** What a contact asks for
/// can be any distance (a sliver of a triangle, or a pinned edge in a game that keeps to 1.0),
/// and the constraints cannot bring a point back from metres away, so no push moves one
/// farther than `max_push_speed`. It is measured as what the layers move, not as the point's own
/// speed: a figure that jumps or races never meets it.
pub fn pushLayers(outer: *Simulation, inner: *Simulation, scratch: *CrossScratch, push: LayerPush) void {
    @memcpy(scratch.outer_before.items, outer.positions);
    @memcpy(scratch.inner_before.items, inner.positions);
    for (0..if (push.is_hard_pass) 3 else 1) |_| resolveLayerPair(outer, inner, scratch, push);
    holdPushed(outer, scratch.outer_before.items, push);
    holdPushed(inner, scratch.inner_before.items, push);
}

fn holdPushed(sim: *Simulation, before: []const Vec3, push: LayerPush) void {
    const most = max_push_speed * push.substep_dt;
    for (sim.positions, sim.prev_positions, before) |*pos, *prev, from| {
        const moved = math3.sub(pos.*, from);
        const far_sq = math3.lenSq(moved);
        if (!(far_sq > most * most)) continue;
        const kept = most / @sqrt(far_sq);
        pos.* = math3.addScaled(from, moved, kept);
        if (!push.is_hard_pass) prev.* = math3.addScaled(prev.*, moved, (if (push.settles) 1 else push_inelastic) * (kept - 1));
    }
}

/// Resolve gathered contacts between `outer` (`layer >= inner.layer`) and `inner`.
///
/// When `outer.settings.layer > inner.settings.layer`, **one-sided outward layer
/// enforcement** keeps `outer` strictly on the positive outward-normal side of
/// `inner` across BOTH `outer` vertices and `outer` triangle faces. During the
/// end-of-frame hard pass (`is_hard_pass = true`), `inner` is held immobile
/// (`inner_mass_scale = 0.0`, `relax = 1.0`) so `outer` clears `inner` with zero
/// interpenetration without ever pushing `inner` back into the body.
fn resolveLayerPair(outer: *Simulation, inner: *Simulation, scratch: *const CrossScratch, push: LayerPush) void {
    const is_hard_pass = push.is_hard_pass;
    const min_sep = 0.5 * (@max(outer.settings.thickness, 0.001) + @max(inner.settings.thickness, 0.001));
    const ordered_layers = outer.settings.layer > inner.settings.layer;
    const inner_mass_scale: f32 = if (is_hard_pass and ordered_layers) 0.0 else if (ordered_layers) 0.08 else 1.0;
    const relax: f32 = if (is_hard_pass) 1.0 else 0.65;
    const friction = frictionOf(outer, inner);
    const facing: f32 = if (push.settles and ordered_layers) scratch.facing else 1;
    const side: f32 = if (push.settles and ordered_layers) scratch.side else 1;

    // 1. Outer particles vs inner triangles.
    for (scratch.tri_pairs.items) |pair| {
        const tri = inner.topology.sim_triangles[pair.inner_tri];
        const wp = outer.topology.inv_masses[pair.outer_particle];
        const w0 = inner.topology.inv_masses[tri[0]] * inner_mass_scale;
        const w1 = inner.topology.inv_masses[tri[1]] * inner_mass_scale;
        const w2 = inner.topology.inv_masses[tri[2]] * inner_mass_scale;
        if (wp + w0 + w1 + w2 == 0.0) continue;

        const p_out = outer.positions[pair.outer_particle];
        const v0 = inner.positions[tri[0]];
        const v1 = inner.positions[tri[1]];
        const v2 = inner.positions[tri[2]];
        const closest = math3.closestPointOnTriangle(p_out, v0, v1, v2);
        const faces = math3.normalizeOr(math3.cross(math3.sub(v1, v0), math3.sub(v2, v0)), inner.tri_normals[pair.inner_tri]);
        const face_norm = math3.scale(faces, side);

        const diff = math3.sub(p_out, closest.point);
        const unsigned_dist = @sqrt(closest.dist_sq);

        var normal = face_norm;
        var pen: f32 = 0.0;
        if (ordered_layers) {
            const signed_d = math3.dot(diff, face_norm);
            if (signed_d >= min_sep) continue;
            if (unsigned_dist > min_sep * 4.5) continue;
            if (push.settles and facing * math3.dot(outer.sim_normals[pair.outer_particle], faces) < alike and (signed_d > 0 or !isUnfolded(inner, pair.inner_tri, faces))) continue;
            pen = min_sep - signed_d;
            normal = if (signed_d > 1e-6 and unsigned_dist > 1e-6)
                math3.scale(diff, 1.0 / unsigned_dist)
            else
                face_norm;
        } else {
            if (unsigned_dist >= min_sep) continue;
            pen = min_sep - unsigned_dist;
            normal = if (unsigned_dist > 1e-6) math3.scale(diff, 1.0 / unsigned_dist) else face_norm;
        }

        const b0 = closest.bary[0];
        const b1 = closest.bary[1];
        const b2 = closest.bary[2];
        const denom = wp + w0 * b0 * b0 + w1 * b1 * b1 + w2 * b2 * b2;
        if (!(denom > 1e-12)) continue;
        const lambda = (pen * relax) / denom;
        const slid = math3.sub(math3.sub(p_out, outer.prev_positions[pair.outer_particle]), wayOf(inner, tri, closest.bary));
        const inelastic = unheard(push, slid, normal, pen * relax);
        const back = math3.scale(rubbed(push, friction, slid, normal, pen * relax), 1 / denom);

        if (wp > 0.0) {
            const dp = math3.scale(normal, lambda * wp);
            outer.positions[pair.outer_particle] = math3.add(outer.positions[pair.outer_particle], math3.addScaled(dp, back, wp));
            if (!is_hard_pass) outer.prev_positions[pair.outer_particle] = math3.addScaled(outer.prev_positions[pair.outer_particle], dp, inelastic);
        }
        if (w0 > 0.0) {
            const d0 = math3.scale(normal, -lambda * w0 * b0);
            inner.positions[tri[0]] = math3.add(inner.positions[tri[0]], math3.addScaled(d0, back, -w0 * b0));
            if (!is_hard_pass) inner.prev_positions[tri[0]] = math3.addScaled(inner.prev_positions[tri[0]], d0, inelastic);
        }
        if (w1 > 0.0) {
            const d1 = math3.scale(normal, -lambda * w1 * b1);
            inner.positions[tri[1]] = math3.add(inner.positions[tri[1]], math3.addScaled(d1, back, -w1 * b1));
            if (!is_hard_pass) inner.prev_positions[tri[1]] = math3.addScaled(inner.prev_positions[tri[1]], d1, inelastic);
        }
        if (w2 > 0.0) {
            const d2 = math3.scale(normal, -lambda * w2 * b2);
            inner.positions[tri[2]] = math3.add(inner.positions[tri[2]], math3.addScaled(d2, back, -w2 * b2));
            if (!is_hard_pass) inner.prev_positions[tri[2]] = math3.addScaled(inner.prev_positions[tri[2]], d2, inelastic);
        }

        outer.stats.layer_contacts +|= 1;
        inner.stats.layer_contacts +|= 1;
    }

    // 2. Inner particles vs outer triangles (lifts outer faces over protruding inner knees/folds).
    for (scratch.inner_tri_pairs.items) |pair| {
        const tri = outer.topology.sim_triangles[pair.outer_tri];
        const wp_in = inner.topology.inv_masses[pair.inner_particle] * inner_mass_scale;
        const w0 = outer.topology.inv_masses[tri[0]];
        const w1 = outer.topology.inv_masses[tri[1]];
        const w2 = outer.topology.inv_masses[tri[2]];
        if (wp_in + w0 + w1 + w2 == 0.0) continue;

        const p_in = inner.positions[pair.inner_particle];
        const o0 = outer.positions[tri[0]];
        const o1 = outer.positions[tri[1]];
        const o2 = outer.positions[tri[2]];
        const closest = math3.closestPointOnTriangle(p_in, o0, o1, o2);
        // The way that the inner one faces, as far as the outer one tells.
        const faces = math3.scale(math3.normalizeOr(math3.cross(math3.sub(o1, o0), math3.sub(o2, o0)), outer.tri_normals[pair.outer_tri]), facing);
        const face_norm = math3.scale(faces, side);

        // Vector pointing from inner vertex toward outer triangle surface.
        const diff_out = math3.sub(closest.point, p_in);
        const unsigned_dist = @sqrt(closest.dist_sq);

        var push_dir = face_norm;
        var pen: f32 = 0.0;
        if (ordered_layers) {
            // `outer` triangle must stay strictly at `+min_sep` along `+face_norm` outside `p_in`.
            const signed_out = math3.dot(diff_out, face_norm);
            if (signed_out >= min_sep) continue;
            if (unsigned_dist > min_sep * 4.5) continue;
            if (push.settles and math3.dot(inner.sim_normals[pair.inner_particle], faces) < alike) continue;
            pen = min_sep - signed_out;
            push_dir = if (signed_out > 1e-6 and unsigned_dist > 1e-6)
                math3.scale(diff_out, 1.0 / unsigned_dist)
            else
                face_norm;
        } else {
            if (unsigned_dist >= min_sep) continue;
            pen = min_sep - unsigned_dist;
            push_dir = if (unsigned_dist > 1e-6) math3.scale(diff_out, 1.0 / unsigned_dist) else face_norm;
        }

        const b0 = closest.bary[0];
        const b1 = closest.bary[1];
        const b2 = closest.bary[2];
        // **A pinned corner takes its share of the push, and stays where it is.** Left out of
        // the sum, as zigame 1.0 did, the whole push falls to the corners that move, and one with a
        // share of a thousandth, beside a waist, is thrown a thousand times as far as the layers are deep.
        const pinned: f32 = if (push.settles) @max(w0, @max(w1, w2)) else 0;
        const s0 = if (w0 == 0) pinned else w0;
        const s1 = if (w1 == 0) pinned else w1;
        const s2 = if (w2 == 0) pinned else w2;
        const denom = wp_in + s0 * b0 * b0 + s1 * b1 * b1 + s2 * b2 * b2;
        if (!(denom > 1e-12)) continue;
        const lambda = (pen * relax) / denom;
        const slid = math3.sub(wayOf(outer, tri, closest.bary), math3.sub(p_in, inner.prev_positions[pair.inner_particle]));
        const inelastic = unheard(push, slid, push_dir, pen * relax);
        const back = math3.scale(rubbed(push, friction, slid, push_dir, pen * relax), 1 / denom);

        if (w0 > 0.0) {
            const d0 = math3.scale(push_dir, lambda * w0 * b0);
            outer.positions[tri[0]] = math3.add(outer.positions[tri[0]], math3.addScaled(d0, back, w0 * b0));
            if (!is_hard_pass) outer.prev_positions[tri[0]] = math3.addScaled(outer.prev_positions[tri[0]], d0, inelastic);
        }
        if (w1 > 0.0) {
            const d1 = math3.scale(push_dir, lambda * w1 * b1);
            outer.positions[tri[1]] = math3.add(outer.positions[tri[1]], math3.addScaled(d1, back, w1 * b1));
            if (!is_hard_pass) outer.prev_positions[tri[1]] = math3.addScaled(outer.prev_positions[tri[1]], d1, inelastic);
        }
        if (w2 > 0.0) {
            const d2 = math3.scale(push_dir, lambda * w2 * b2);
            outer.positions[tri[2]] = math3.add(outer.positions[tri[2]], math3.addScaled(d2, back, w2 * b2));
            if (!is_hard_pass) outer.prev_positions[tri[2]] = math3.addScaled(outer.prev_positions[tri[2]], d2, inelastic);
        }
        if (wp_in > 0.0) {
            const din = math3.scale(push_dir, -lambda * wp_in);
            inner.positions[pair.inner_particle] = math3.add(inner.positions[pair.inner_particle], math3.addScaled(din, back, -wp_in));
            if (!is_hard_pass) inner.prev_positions[pair.inner_particle] = math3.addScaled(inner.prev_positions[pair.inner_particle], din, inelastic);
        }

        outer.stats.layer_contacts +|= 1;
        inner.stats.layer_contacts +|= 1;
    }

    // 3. Outer particles vs inner particles (if any gathered).
    const sep_sq = min_sep * min_sep;
    const inelastic = push_inelastic;
    for (scratch.point_pairs.items) |pair| {
        const w_out = outer.topology.inv_masses[pair.outer_particle];
        const w_in = inner.topology.inv_masses[pair.inner_particle] * inner_mass_scale;
        const w_sum = w_out + w_in;
        if (w_sum == 0.0) continue;

        const diff = math3.sub(outer.positions[pair.outer_particle], inner.positions[pair.inner_particle]);
        const dist_sq = math3.lenSq(diff);
        if (dist_sq >= sep_sq) continue;
        const dist = @sqrt(dist_sq);
        const pen = min_sep - dist;
        const normal = if (dist > 1e-6)
            math3.scale(diff, 1.0 / dist)
        else
            inner.sim_normals[pair.inner_particle];

        const corr = (pen * relax) / w_sum;
        if (w_out > 0.0) {
            const dout = math3.scale(normal, corr * w_out);
            outer.positions[pair.outer_particle] = math3.add(outer.positions[pair.outer_particle], dout);
            if (!is_hard_pass) outer.prev_positions[pair.outer_particle] = math3.addScaled(outer.prev_positions[pair.outer_particle], dout, inelastic);
        }
        if (w_in > 0.0) {
            const din = math3.scale(normal, -corr * w_in);
            inner.positions[pair.inner_particle] = math3.add(inner.positions[pair.inner_particle], din);
            if (!is_hard_pass) inner.prev_positions[pair.inner_particle] = math3.addScaled(inner.prev_positions[pair.inner_particle], din, inelastic);
        }

        outer.stats.layer_contacts +|= 1;
        inner.stats.layer_contacts +|= 1;
    }
}

// ─── Helpers ────────────────────────────────────────────────────────────────

fn applyCoulombFriction(
    projected_pos: Vec3,
    prev_pos: Vec3,
    normal: Vec3,
    surface_velocity: Vec3,
    substep_dt: f32,
    penetration: f32,
    friction: f32,
) Vec3 {
    if (!(friction > 0.0) or !(penetration > 0.0)) return projected_pos;
    // Relative displacement over this substep against the moving body surface.
    const body_disp = math3.scale(surface_velocity, substep_dt);
    const rel_disp = math3.sub(math3.sub(projected_pos, prev_pos), body_disp);
    const tang_disp = math3.sub(rel_disp, math3.scale(normal, math3.dot(rel_disp, normal)));
    const tang_len = math3.len(tang_disp);
    if (!(tang_len > 1e-7)) return projected_pos;

    // Static friction threshold: locks fabric smoothly onto moving thighs/knees;
    // dynamic friction slides smoothly with proportional drag.
    const static_limit = penetration * friction * 1.35;
    if (tang_len <= static_limit) {
        return math3.sub(projected_pos, tang_disp);
    }
    const dynamic_scale = @min(1.0, (penetration * friction) / tang_len);
    return math3.addScaled(projected_pos, tang_disp, -dynamic_scale);
}

fn skinPoint(
    rest_pos: Vec3,
    joints: [4]u16,
    weights: [4]f32,
    joint_matrices: []const [4]@Vector(4, f32),
) Vec3 {
    var accum = math3.zero;
    var weight_sum: f32 = 0.0;
    inline for (0..4) |slot| {
        const weight = weights[slot];
        const joint_idx = joints[slot];
        if (weight > 0.0 and joint_idx < joint_matrices.len) {
            const transformed = math3.transformPoint(joint_matrices[joint_idx], rest_pos);
            accum = math3.addScaled(accum, transformed, weight);
            weight_sum += weight;
        }
    }
    if (weight_sum > 1e-5) return math3.scale(accum, 1.0 / weight_sum);
    return rest_pos;
}

fn clampedSubsteps(substeps: u32) u32 {
    return std.math.clamp(if (substeps == 0) 8 else substeps, 1, 24);
}

fn canonicalFloatBits(value: f32) u32 {
    if (!std.math.isFinite(value) or value == 0.0) return 0;
    return @bitCast(value);
}
