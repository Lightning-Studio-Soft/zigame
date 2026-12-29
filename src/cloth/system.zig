//! **The cloths of a World**: the Session's side table over every entity with a
//! `Cloth` component, keyed by entity (mirroring `crowd/system.zig`).
//!
//! Responsibilities:
//! - **On-demand build & rebuild (`sync`)**: creates a `Simulation` for every
//!   enabled `Cloth` entity (in any play state, so stopped previews draw the
//!   garment immediately), rebuilds when structural parameters change, updates
//!   live physical settings without resetting particle positions, and drops
//!   stale instances.
//! - **Hidden `Handle` component**: attached to each `Cloth` entity so
//!   `WorldRenderer` (`gpu/world_cloth.zig`) and `debug_draw/builder.zig` read
//!   live deformed meshes and colliders directly without reaching into `Session`.
//! - **Body collider collection**: gathers every `ClothCollider` (including
//!   bone-attached tapered limb capsules), `CharacterBody` capsules, static
//!   `Collider`s, and direct deformed/skinned triangle meshes (`Cloth.body` or
//!   `ClothCollider.kind == .mesh`), tracking previous poses for smooth
//!   substep-interpolated collision.
//! - **Coordinated multi-garment lockstep (`tick`)**: steps all garments in
//!   deterministic `(layer, entity)` substep lockstep so outer garments
//!   (skirts, jackets) stay strictly outside inner garments (tights, shirts)
//!   while neither penetrates the body.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const weather_rules = @import("../environment/weather.zig");
const math = @import("../math/vec.zig");
const bench = @import("../harness/bench.zig");
const animation = @import("../animation/animation.zig");
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const cube_mesh = @import("../scene/mesh/cube.zig");
const sphere_mesh = @import("../scene/mesh/sphere.zig");
const cylinder_mesh = @import("../scene/mesh/cylinder.zig");
const cone_mesh = @import("../scene/mesh/cone.zig");
const torus_mesh = @import("../scene/mesh/torus.zig");
const math3 = @import("math3.zig");
const garment = @import("garment.zig");
const colliders_mod = @import("colliders.zig");
const solver = @import("solver.zig");
const log = @import("../util/log.zig").scoped(.cloth);

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = sparse_set.Entity;
const Cloth = components.Cloth;
const ClothCollider = components.ClothCollider;
const Vec3 = math3.Vec3;
const AnalyticalCollider = colliders_mod.AnalyticalCollider;
const MeshCollider = colliders_mod.MeshCollider;
const Simulation = solver.Simulation;
const SimSettings = solver.SimSettings;
const CrossScratch = solver.CrossScratch;

/// Hidden component placed on each simulated `Cloth` entity so the renderer
/// and debug draw can access the live mesh without reaching into `Session`.
pub const Handle = struct {
    instance: *Instance,
};

/// One cloth entity's live runtime entry.
pub const Instance = struct {
    entity: Entity,
    sim: Simulation,
    /// Hash of fields that require regenerating topology (`preset`, `mesh`, `cols`, `rows`, etc.).
    structural: u64,
    /// Last entity world matrix applied while stopped (triggers immediate preview update on move).
    last_stopped_transform: u64 = 0,
    /// Topology generation incremented whenever `sim` is rebuilt (tells renderer to re-upload indices).
    topology_version: u64 = 1,
    /// Optional index of the glTF skin driving this garment (`preset == .mesh` + skinned primitive).
    gltf_skin: ?u32 = null,
    /// Frames stepped since the garment was built or reset. A stepped garment
    /// is live state: a stopped sync (a pause, `cloth_stats` while paused) no
    /// longer snaps it to its entity.
    ticks: u64 = 0,
};

/// Summary row reported by `cloth_stats`.
pub const ClothStat = struct {
    entity: Entity,
    name: []const u8,
    preset: garment.Preset,
    layer: u8,
    particles: u32,
    triangles: u32,
    substeps: u32,
    body_contacts: u32,
    self_contacts: u32,
    layer_contacts: u32,
    max_body_penetration: f32,
    max_chord_penetration: f32,
    max_self_penetration: f32,
    mean_fold_angle: f32,
    last_tick_ms: f64,
    ticks: u64,
};

/// Stable key for tracking a collider's previous-frame pose across frames.
const ColliderKey = struct {
    entity: Entity,
    source: u8,
};

const PrevAnalytical = struct {
    pos_a: Vec3,
    pos_b: Vec3,
    rot: [4]f32,
};

/// Cached triangle-mesh BVH collider for one body entity.
const CachedMeshCollider = struct {
    entity: Entity,
    signature: u64,
    collider: MeshCollider,
    seen_frame: u64,
};

/// Pair of garments whose world AABBs overlap during a frame.
const LayerPair = struct {
    outer_idx: usize,
    inner_idx: usize,
    scratch: CrossScratch = .{},
};

const digest_seed: u64 = 0xC107_5EED_2026_0001;

/// Session side table owning every live `Cloth` simulation in a `World`.
pub const Cloths = struct {
    allocator: Allocator,
    io: std.Io,
    instances: std.AutoArrayHashMapUnmanaged(Entity, *Instance) = .empty,
    /// Previous-frame analytical collider poses keyed by `(entity, source)`.
    prev_analytical: std.AutoHashMapUnmanaged(ColliderKey, PrevAnalytical) = .empty,
    /// Active analytical colliders gathered for the current frame.
    analytical: std.ArrayList(AnalyticalCollider) = .empty,
    /// Cached deformed/static body mesh BVH colliders keyed by body entity.
    mesh_colliders: std.AutoArrayHashMapUnmanaged(Entity, CachedMeshCollider) = .empty,
    /// Active mesh collider copies/pointers for the current frame.
    active_meshes: std.ArrayList(MeshCollider) = .empty,
    /// Scratch vertex buffer for transforming / skinning body meshes into world space.
    body_vert_scratch: std.ArrayList(Vec3) = .empty,
    /// Scratch sorted active cloth instances per tick (ordered by `(layer, entity)`).
    active_instances: std.ArrayList(*Instance) = .empty,
    /// Scratch cross-garment layer collision pairs.
    layer_pairs: std.ArrayList(LayerPair) = .empty,
    /// Scratch entity list for pruning removed instances.
    dropped: std.ArrayList(Entity) = .empty,
    /// Scratch body entity deduplication set per tick.
    body_entities: std.ArrayList(Entity) = .empty,
    /// Monotonic frame counter for pruning stale cached mesh colliders.
    frame_counter: u64 = 0,
    /// A rollback match (docs/NETWORKING.md → "Rollback"): every machine moves
    /// its own garments, for the eye. They are in no digest and no save, and a
    /// rule that asks where one is gets no answer (`answers`).
    for_show: bool = false,
    /// This tick is run again: whatever touches a garment in it already did.
    again: bool = false,
    warned_for_show: bool = false,

    pub fn init(allocator: Allocator, io: std.Io) Cloths {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *Cloths) void {
        self.destroyAll();
        self.instances.deinit(self.allocator);
        self.prev_analytical.deinit(self.allocator);
        self.analytical.deinit(self.allocator);
        self.dropAllMeshColliders();
        self.mesh_colliders.deinit(self.allocator);
        self.active_meshes.deinit(self.allocator);
        self.body_vert_scratch.deinit(self.allocator);
        self.active_instances.deinit(self.allocator);
        self.clearLayerPairs();
        self.layer_pairs.deinit(self.allocator);
        self.dropped.deinit(self.allocator);
        self.body_entities.deinit(self.allocator);
        self.* = undefined;
    }

    /// Forget every cloth simulation and collider history (Stop or scene load).
    /// The world's hidden `Handle` components still point at the freed
    /// instances: every caller replaces the world right after (Stop restores
    /// it, a scene load swaps it), which takes them with it.
    pub fn reset(self: *Cloths) void {
        self.destroyAll();
        self.prev_analytical.clearRetainingCapacity();
        self.analytical.clearRetainingCapacity();
        self.dropAllMeshColliders();
        self.clearLayerPairs();
        self.frame_counter = 0;
    }

    /// The world went back a few ticks and the garments did not: every handle
    /// names the garment its entity wears now, or goes.
    pub fn wentBack(self: *Cloths, world: *World) void {
        self.dropped.clearRetainingCapacity();
        for (world.entitiesWith(Handle)) |entity| {
            if (self.instances.get(entity)) |instance| {
                const handle = world.getComponentMut(entity, Handle) orelse continue;
                handle.instance = instance;
            } else self.dropped.append(self.allocator, entity) catch break;
        }
        for (self.dropped.items) |entity| world.removeComponent(entity, Handle);
    }

    /// Whether a rule may be told how a garment is. Says once why not.
    pub fn answers(self: *Cloths, asked: []const u8) bool {
        if (!self.for_show) return true;
        if (!self.warned_for_show) log.warn("{s} has no answer in a rollback match: each machine moves its own cloth, so a rule that reads one would part them", .{asked});
        self.warned_for_show = true;
        return false;
    }

    /// Look up the live `Instance` for `entity`, if present.
    pub fn instanceOf(self: *const Cloths, entity: Entity) ?*Instance {
        return self.instances.get(entity);
    }

    /// Point every hidden `Handle` of a world put back from its bytes
    /// (`ecs/world_snapshot.zig`) at the instance its entity has now: the one
    /// the bytes name may be gone. A sync next.
    pub fn rebind(self: *Cloths, world: *World) void {
        const holders = world.entitiesWith(Handle);
        // Backwards: a handle removed shortens the list from its end.
        var index = holders.len;
        while (index > 0) {
            index -= 1;
            const entity = holders[index];
            const instance = self.instances.get(entity) orelse {
                world.removeComponent(entity, Handle);
                continue;
            };
            if (world.getComponentMut(entity, Handle)) |handle| handle.instance = instance;
        }
    }

    /// Synchronise all `Cloth` components while the scene is stopped (builds
    /// preview garments and keeps them snapped to their entity's transform).
    pub fn syncStopped(self: *Cloths, world: *World, library: ?*animation.Library) !void {
        try self.syncInternal(world, library, true);
    }

    /// Synchronise all `Cloth` components without resetting live playing state.
    pub fn sync(self: *Cloths, world: *World, library: ?*animation.Library) !void {
        try self.syncInternal(world, library, false);
    }

    /// Reset one garment back to its current entity transform with zero velocity.
    pub fn resetEntity(self: *Cloths, world: *World, entity: Entity) bool {
        const instance = self.instances.get(entity) orelse return false;
        const model_mat = world_matrices.worldOf(world, entity);
        instance.sim.resetToTransform(model_mat);
        instance.ticks = 0;
        return true;
    }

    /// Shift every live cloth simulation by `offset` (floating-origin recentering).
    pub fn shiftOrigin(self: *Cloths, offset: Vec3) void {
        for (self.instances.values()) |instance| {
            instance.sim.shiftOrigin(offset);
        }
        var prev_iter = self.prev_analytical.valueIterator();
        while (prev_iter.next()) |pose| {
            pose.pos_a = math3.add(pose.pos_a, offset);
            pose.pos_b = math3.add(pose.pos_b, offset);
        }
        // The cached body meshes too: left behind, the next frame swept every
        // body from its old place to its new one through the cloth.
        for (self.mesh_colliders.values()) |*cached| {
            cached.collider.shiftOrigin(offset);
        }
    }

    /// Step every enabled `Cloth` entity in `world` by `dt` seconds in coordinated
    /// multi-garment substep lockstep with full body and layer collision.
    pub fn tick(self: *Cloths, world: *World, library: ?*animation.Library, dt: f32) !void {
        if (!(dt > 0.0) or !std.math.isFinite(dt)) return;
        try self.syncInternal(world, library, false);
        if (self.instances.count() == 0) return;

        var frame_watch = bench.Stopwatch.start(self.io);
        self.frame_counter += 1;

        // 1. Collect and sort active garments deterministically by `(layer, entity)`.
        self.active_instances.clearRetainingCapacity();
        for (self.instances.values()) |instance| {
            if (!world.isAlive(instance.entity)) continue;
            const cloth_comp = world.getComponent(instance.entity, Cloth) orelse continue;
            if (!cloth_comp.enabled) continue;
            try self.active_instances.append(self.allocator, instance);
        }
        if (self.active_instances.items.len == 0) return;

        std.mem.sort(*Instance, self.active_instances.items, {}, struct {
            fn less(_: void, left: *Instance, right: *Instance) bool {
                if (left.sim.settings.layer != right.sim.settings.layer) {
                    return left.sim.settings.layer < right.sim.settings.layer;
                }
                return left.entity < right.entity;
            }
        }.less);

        // 2. Gather all scene analytical & triangle-mesh body colliders.
        try self.collectColliders(world, library);

        // 3. Update every garment's pinned/skinned reference pose, begin frame, and
        //    precompute per-particle active body collider bitmasks once per frame.
        var max_substeps: u32 = 1;
        for (self.active_instances.items) |instance| {
            const cloth_comp = world.getComponent(instance.entity, Cloth) orelse continue;
            const model_mat = world_matrices.worldOf(world, instance.entity);
            const joints = evaluateGarmentSkin(world, library, instance, cloth_comp);
            instance.sim.updateReferencePose(model_mat, joints);
            try instance.sim.beginFrame(dt);
            if (cloth_comp.collide_world) instance.sim.prepareBodyMask(self.analytical.items);
            max_substeps = @max(max_substeps, std.math.clamp(if (cloth_comp.substeps == 0) 8 else cloth_comp.substeps, 1, solver.most_substeps));
        }

        if (world.cloth_settles) max_substeps = self.stepsFor(max_substeps, dt);
        for (self.active_instances.items) |instance| instance.sim.stats.substeps = max_substeps;

        // 4. Prepare cross-garment overlapping layer pairs (outer.layer >= inner.layer).
        try self.prepareLayerPairs(dt);

        // 5. Coordinated substep lockstep across all active garments.
        const substep_dt = dt / @as(f32, @floatFromInt(max_substeps));
        const inv_frame_dt = 1.0 / dt;

        for (0..max_substeps) |sub| {
            const alpha = @as(f32, @floatFromInt(sub + 1)) / @as(f32, @floatFromInt(max_substeps));
            for (self.mesh_colliders.values()) |*cached| cached.collider.prepareSubstep(alpha);

            const bend_stride: f32 = if (max_substeps <= 4) 1.0 else 2.0;
            const solve_bend = (sub % 2 == 0) or (max_substeps <= 4);

            // Predict + stretch/shear/bend/LRA + 240 Hz self-collision for every garment.
            for (self.active_instances.items) |instance| {
                instance.sim.stepSubstepPredictAndConstraints(substep_dt, alpha, solve_bend, bend_stride);
                if (solve_bend) instance.sim.resolveSelfCollisions();
            }

            // Multi-garment layered cross-collision (inner-to-outer order).
            for (self.layer_pairs.items) |*pair| {
                solver.pushLayers(
                    &self.active_instances.items[pair.outer_idx].sim,
                    &self.active_instances.items[pair.inner_idx].sim,
                    &pair.scratch,
                    .{ .substep_dt = substep_dt, .settles = world.cloth_settles },
                );
            }

            // Swept body collision + chord guard (on final substep) + velocity derivation.
            const is_last_sub = (sub + 1 == max_substeps);
            for (self.active_instances.items) |instance| {
                const cloth_comp = world.getComponent(instance.entity, Cloth) orelse continue;
                if (cloth_comp.collide_world) {
                    self.resolveBodyWithCachedMeshes(&instance.sim, alpha, inv_frame_dt, substep_dt, false, is_last_sub);
                }
                instance.sim.stepSubstepDeriveVelocity(substep_dt, solve_bend, bend_stride);
            }
        }

        // 6. Layer-ordered final hard projection at `alpha = 1.0`:
        //    Each layer finishes its hard body projection BEFORE higher layers project
        //    strictly outside it (both outer vertices vs inner faces AND inner vertices
        //    vs outer faces), guaranteeing zero body clipping AND zero layer poke-through.
        for (self.mesh_colliders.values()) |*cached| cached.collider.prepareSubstep(1.0);
        const has_layers = self.layer_pairs.items.len > 0;

        for (self.active_instances.items, 0..) |instance, inst_idx| {
            const cloth_comp = world.getComponent(instance.entity, Cloth) orelse continue;
            if (cloth_comp.collide_world) {
                self.finalHardBodyWithCachedMeshes(&instance.sim, inv_frame_dt);
            }
            if (has_layers) {
                // Keep spatial hash current for this layer before any outer layer queries it.
                const hash_pad = @max(instance.sim.settings.thickness * 1.6, 0.012);
                try instance.sim.rebuildSpatialHashes(hash_pad);

                var touched_layer = false;
                for (self.layer_pairs.items) |*pair| {
                    if (pair.outer_idx != inst_idx) continue;
                    const inner_sim = &self.active_instances.items[pair.inner_idx].sim;
                    const pad = @max(instance.sim.settings.thickness + inner_sim.settings.thickness, 0.014);
                    try solver.gatherLayerPair(self.allocator, &instance.sim, inner_sim, pad, &pair.scratch);
                    // Three zero-compliance Gauss-Seidel passes settle outer vertices & faces strictly outside inner.
                    solver.pushLayers(&instance.sim, inner_sim, &pair.scratch, .{
                        .substep_dt = substep_dt,
                        .is_hard_pass = true,
                        .settles = world.cloth_settles,
                    });
                    touched_layer = true;
                }
                if (touched_layer and cloth_comp.collide_world) {
                    // Re-verify body clearance on outer garment after layer lift.
                    self.finalHardBodyWithCachedMeshes(&instance.sim, inv_frame_dt);
                }
            }
        }

        const total_ms = @as(f64, @floatFromInt(frame_watch.lap())) / @as(f64, @floatFromInt(std.time.ns_per_ms));
        const share_ms = total_ms / @as(f64, @floatFromInt(self.active_instances.items.len));

        for (self.active_instances.items) |instance| {
            const cloth_comp = world.getComponent(instance.entity, Cloth) orelse continue;
            if (cloth_comp.collide_world) {
                self.endFrameWithCachedMeshes(&instance.sim);
            } else {
                instance.sim.endFrame(&.{}, &.{});
            }
            instance.sim.stats.last_tick_ms = share_ms;
            instance.ticks += 1;
        }
    }

    /// Deterministic 64-bit state digest over every active cloth simulation.
    pub fn digest(self: *const Cloths) u64 {
        if (self.instances.count() == 0) return 0;
        // Every cloth in ascending entity order (it stopped after the first 64
        // inserted, so a difference in the 65th never showed). A selection
        // needs no allocation, and the order (so the value) is the same.
        var hasher = std.hash.Wyhash.init(digest_seed);
        var previous: ?Entity = null;
        for (0..self.instances.count()) |_| {
            var next: ?Entity = null;
            for (self.instances.keys()) |entity| {
                if (previous) |prev| if (entity <= prev) continue;
                if (next == null or entity < next.?) next = entity;
            }
            const entity = next orelse break;
            previous = entity;
            const instance = self.instances.get(entity).?;
            hasher.update(std.mem.asBytes(&entity));
            const sim_digest = instance.sim.digest();
            hasher.update(std.mem.asBytes(&sim_digest));
        }
        return hasher.final();
    }

    /// Snapshot live stats for every active cloth entity (caller frees via `freeStats`).
    pub fn stats(self: *const Cloths, world: *const World, allocator: Allocator) ![]ClothStat {
        var rows: std.ArrayList(ClothStat) = .empty;
        errdefer {
            for (rows.items) |row| allocator.free(row.name);
            rows.deinit(allocator);
        }
        for (self.instances.keys(), self.instances.values()) |entity, instance| {
            if (!world.isAlive(entity)) continue;
            const cloth_comp = world.getComponent(entity, Cloth) orelse continue;
            const name = world.getName(entity) orelse "";
            const st = instance.sim.stats;
            try rows.append(allocator, .{
                .entity = entity,
                .name = try allocator.dupe(u8, name),
                .preset = cloth_comp.preset,
                .layer = cloth_comp.layer,
                .particles = st.particles,
                .triangles = st.triangles,
                .substeps = st.substeps,
                .body_contacts = st.body_contacts,
                .self_contacts = st.self_contacts,
                .layer_contacts = st.layer_contacts,
                .max_body_penetration = st.max_body_penetration,
                .max_chord_penetration = st.max_chord_penetration,
                .max_self_penetration = st.max_self_penetration,
                .mean_fold_angle = st.mean_fold_angle,
                .last_tick_ms = st.last_tick_ms,
                .ticks = instance.ticks,
            });
        }
        std.mem.sort(ClothStat, rows.items, {}, struct {
            fn less(_: void, left: ClothStat, right: ClothStat) bool {
                return left.entity < right.entity;
            }
        }.less);
        return rows.toOwnedSlice(allocator);
    }

    /// Free stats slice returned by `stats`.
    pub fn freeStats(allocator: Allocator, rows: []ClothStat) void {
        for (rows) |row| allocator.free(row.name);
        allocator.free(rows);
    }

    // ─── Internal Sync & Collider Collection ─────────────────────────────────

    fn syncInternal(self: *Cloths, world: *World, library: ?*animation.Library, is_stopped: bool) !void {
        // 1. Prune removed / disabled entities.
        self.dropped.clearRetainingCapacity();
        for (self.instances.keys()) |entity| {
            const keep = world.isAlive(entity) and blk: {
                const cloth_comp = world.getComponent(entity, Cloth) orelse break :blk false;
                break :blk cloth_comp.enabled;
            };
            if (!keep) try self.dropped.append(self.allocator, entity);
        }
        for (self.dropped.items) |entity| {
            if (world.isAlive(entity)) world.removeComponent(entity, Handle);
            if (self.instances.fetchSwapRemove(entity)) |removed| {
                self.destroyInstance(removed.value);
            }
        }

        // 2. Create / rebuild / update every enabled `Cloth` entity.
        for (world.entitiesWith(Cloth)) |entity| {
            const cloth_comp = world.getComponent(entity, Cloth) orelse continue;
            if (!cloth_comp.enabled) continue;

            const sig = structuralHash(cloth_comp, world.cloth_settles);
            var settings = settingsOf(cloth_comp);
            settings.settles = world.cloth_settles;
            const model_mat = world_matrices.worldOf(world, entity);
            // The weather's wind where it hangs, on top of its own.
            const blown = weather_rules.windOn(world, .{ model_mat[3][0], model_mat[3][1], model_mat[3][2] }, cloth_comp.weather_wind);
            for (&settings.wind, blown) |*lane, more| lane.* += more;
            const mat_hash = matrixHash(model_mat);

            if (self.instances.get(entity)) |existing| {
                if (existing.structural != sig) {
                    const built = try buildTopology(self.allocator, cloth_comp, library, world.cloth_settles);
                    var new_sim = try Simulation.init(self.allocator, built.topology, settings);
                    new_sim.resetToTransform(model_mat);
                    existing.sim.deinit();
                    existing.sim = new_sim;
                    existing.structural = sig;
                    existing.gltf_skin = built.gltf_skin;
                    existing.topology_version +%= 1;
                    existing.last_stopped_transform = mat_hash;
                    existing.ticks = 0;
                } else {
                    existing.sim.settings = settings;
                    // A stopped preview follows its entity; a garment that has
                    // stepped is live state, which a pause (or `cloth_stats`
                    // while paused) must leave where it is.
                    if (is_stopped and existing.ticks == 0 and existing.last_stopped_transform != mat_hash) {
                        existing.sim.resetToTransform(model_mat);
                        existing.last_stopped_transform = mat_hash;
                    }
                }
                if (world.getComponent(entity, Handle) == null) {
                    try world.setComponent(entity, Handle, .{ .instance = existing });
                }
            } else {
                const built = try buildTopology(self.allocator, cloth_comp, library, world.cloth_settles);
                var sim = try Simulation.init(self.allocator, built.topology, settings);
                errdefer sim.deinit();
                sim.resetToTransform(model_mat);
                const instance = try self.allocator.create(Instance);
                errdefer self.allocator.destroy(instance);
                instance.* = .{
                    .entity = entity,
                    .sim = sim,
                    .structural = sig,
                    .last_stopped_transform = mat_hash,
                    .gltf_skin = built.gltf_skin,
                };
                // Every step that can fail comes before the map takes the
                // pointer: a failed `setComponent` used to leave the map holding
                // the instance its `errdefer`s had just freed.
                try self.instances.ensureUnusedCapacity(self.allocator, 1);
                try world.setComponent(entity, Handle, .{ .instance = instance });
                self.instances.putAssumeCapacity(entity, instance);
            }
        }
    }

    fn collectColliders(self: *Cloths, world: *const World, library: ?*animation.Library) !void {
        self.analytical.clearRetainingCapacity();
        self.body_entities.clearRetainingCapacity();

        // A. Explicit `ClothCollider` components (analytical + mesh targets).
        for (world.entitiesWith(ClothCollider)) |entity| {
            const col = world.getComponent(entity, ClothCollider) orelse continue;
            if (!col.enabled) continue;

            if (col.kind == .mesh) {
                const target = if (col.target != sparse_set.null_entity and world.isAlive(col.target)) col.target else entity;
                try self.noteBodyMeshEntity(target);
                continue;
            }

            // Compute collider world frame (either bone-attached or entity world transform).
            var world_a: Vec3 = undefined;
            var world_b: Vec3 = undefined;
            var world_rot: [4]f32 = .{ 0, 0, 0, 1 };
            var scale_max: f32 = 1.0;

            const bone_name = col.getBone();
            if (bone_name.len > 0 and library != null) {
                const skel_entity = if (col.target != sparse_set.null_entity and world.isAlive(col.target))
                    col.target
                else if (world.getParent(entity)) |parent|
                    parent
                else
                    entity;
                if (animation.system.boneWorldTransform(world, library.?, skel_entity, bone_name)) |bone_pose| {
                    const bpos: Vec3 = .{ bone_pose.position[0], bone_pose.position[1], bone_pose.position[2] };
                    const brot: [4]f32 = .{ bone_pose.rotation[0], bone_pose.rotation[1], bone_pose.rotation[2], bone_pose.rotation[3] };
                    world_rot = brot;
                    world_a = math3.add(bpos, math3.rotateByQuat(brot, .{ col.offset_a[0], col.offset_a[1], col.offset_a[2] }));
                    world_b = if (col.kind == .plane)
                        math3.normalizeOr(math3.rotateByQuat(brot, .{ col.offset_b[0], col.offset_b[1], col.offset_b[2] }), .{ 0, 1, 0 })
                    else
                        math3.add(bpos, math3.rotateByQuat(brot, .{ col.offset_b[0], col.offset_b[1], col.offset_b[2] }));
                } else {
                    const mat = world_matrices.worldOf(world, entity);
                    world_a = math3.transformPoint(mat, .{ col.offset_a[0], col.offset_a[1], col.offset_a[2] });
                    world_b = if (col.kind == .plane)
                        transformDirection(mat, .{ col.offset_b[0], col.offset_b[1], col.offset_b[2] })
                    else
                        math3.transformPoint(mat, .{ col.offset_b[0], col.offset_b[1], col.offset_b[2] });
                    world_rot = extractQuat(world, entity);
                    scale_max = maxAxisScale(mat);
                }
            } else {
                const mat = world_matrices.worldOf(world, entity);
                world_a = math3.transformPoint(mat, .{ col.offset_a[0], col.offset_a[1], col.offset_a[2] });
                world_b = if (col.kind == .plane)
                    transformDirection(mat, .{ col.offset_b[0], col.offset_b[1], col.offset_b[2] })
                else
                    math3.transformPoint(mat, .{ col.offset_b[0], col.offset_b[1], col.offset_b[2] });
                world_rot = extractQuat(world, entity);
                scale_max = maxAxisScale(mat);
            }

            const key = ColliderKey{ .entity = entity, .source = 0 };
            const prev = self.getOrStorePrev(key, world_a, world_b, world_rot);
            const a_kind: colliders_mod.AnalyticalKind = switch (col.kind) {
                .sphere => .sphere,
                .capsule => .capsule,
                .tapered_capsule => .tapered_capsule,
                .box => .box,
                .plane => .plane,
                .mesh => unreachable,
            };

            var item = AnalyticalCollider{
                .kind = a_kind,
                .prev_a = prev.pos_a,
                .prev_b = prev.pos_b,
                .curr_a = world_a,
                .curr_b = world_b,
                .prev_rot = prev.rot,
                .curr_rot = world_rot,
                .radius_a = if (a_kind == .box) @max(col.size[0] * 0.5 * scale_max, 0.005) else @max(col.radius_a * scale_max, 0.002),
                .radius_b = if (a_kind == .box) @max(col.size[1] * 0.5 * scale_max, 0.005) else @max(col.radius_b * scale_max, 0.002),
                .extent_z = @max(col.size[2] * 0.5 * scale_max, 0.005),
                .margin = @max(col.margin, 0.0),
                .friction = std.math.clamp(col.friction, 0.0, 1.0),
            };
            item.finalize();
            try self.analytical.append(self.allocator, item);
        }

        // B. `CharacterBody` capsules (so characters automatically push curtains/banners/garments).
        for (world.entitiesWith(components.CharacterBody)) |entity| {
            const body = world.getComponent(entity, components.CharacterBody) orelse continue;
            const pos = world_matrices.positionOf(world, entity);
            const radius = @max(body.radius, 0.05);
            const half_seg = @max((body.height - 2.0 * radius) * 0.5, 0.01);
            const world_a: Vec3 = .{ pos[0], pos[1] + radius, pos[2] };
            const world_b: Vec3 = .{ pos[0], pos[1] + radius + half_seg * 2.0, pos[2] };
            const key = ColliderKey{ .entity = entity, .source = 1 };
            const prev = self.getOrStorePrev(key, world_a, world_b, .{ 0, 0, 0, 1 });
            var item = AnalyticalCollider{
                .kind = .capsule,
                .prev_a = prev.pos_a,
                .prev_b = prev.pos_b,
                .curr_a = world_a,
                .curr_b = world_b,
                .radius_a = radius,
                .radius_b = radius,
                .friction = 0.4,
            };
            item.finalize();
            try self.analytical.append(self.allocator, item);
        }

        // C. Static / kinematic scene `Collider`s (floors, tables, pedestals — skips triggers & cloth entities).
        for (world.entitiesWith(components.Collider)) |entity| {
            if (world.getComponent(entity, Cloth) != null) continue;
            if (world.getComponent(entity, components.CharacterBody) != null) continue;
            const col = world.getComponent(entity, components.Collider) orelse continue;
            if (!col.enabled) continue;
            var col_friction: f32 = 0.45;
            if (world.getComponent(entity, components.RigidBody)) |rb| {
                if (rb.is_trigger) continue;
                col_friction = std.math.clamp(rb.friction, 0.0, 1.0);
            }
            const mat = world_matrices.worldOf(world, entity);
            const center = math3.transformPoint(mat, .{ col.offset[0], col.offset[1], col.offset[2] });
            const rot = extractQuat(world, entity);
            const scale_max = maxAxisScale(mat);
            const key = ColliderKey{ .entity = entity, .source = 2 };

            var item: ?AnalyticalCollider = null;
            switch (col.shape) {
                .sphere => {
                    const prev = self.getOrStorePrev(key, center, center, rot);
                    item = .{
                        .kind = .sphere,
                        .prev_a = prev.pos_a,
                        .prev_b = prev.pos_b,
                        .curr_a = center,
                        .curr_b = center,
                        .radius_a = @max(col.radius * scale_max, 0.01),
                        .friction = col_friction,
                    };
                },
                .box => {
                    const prev = self.getOrStorePrev(key, center, center, rot);
                    item = .{
                        .kind = .box,
                        .prev_a = prev.pos_a,
                        .prev_b = prev.pos_b,
                        .curr_a = center,
                        .curr_b = center,
                        .prev_rot = prev.rot,
                        .curr_rot = rot,
                        .radius_a = @max(col.size[0] * 0.5 * scale_max, 0.01),
                        .radius_b = @max(col.size[1] * 0.5 * scale_max, 0.01),
                        .extent_z = @max(col.size[2] * 0.5 * scale_max, 0.01),
                        .friction = col_friction,
                    };
                },
                .capsule => {
                    const half_seg = @max((col.height - 2.0 * col.radius) * 0.5, 0.01);
                    const up = math3.rotateByQuat(rot, .{ 0, half_seg * scale_max, 0 });
                    const pa = math3.sub(center, up);
                    const pb = math3.add(center, up);
                    const prev = self.getOrStorePrev(key, pa, pb, rot);
                    item = .{
                        .kind = .capsule,
                        .prev_a = prev.pos_a,
                        .prev_b = prev.pos_b,
                        .curr_a = pa,
                        .curr_b = pb,
                        .radius_a = @max(col.radius * scale_max, 0.01),
                        .radius_b = @max(col.radius * scale_max, 0.01),
                        .friction = col_friction,
                    };
                },
                .plane => {
                    const normal = math3.normalizeOr(math3.rotateByQuat(rot, .{ 0, 1, 0 }), .{ 0, 1, 0 });
                    const prev = self.getOrStorePrev(key, center, normal, rot);
                    item = .{
                        .kind = .plane,
                        .prev_a = prev.pos_a,
                        .prev_b = prev.pos_b,
                        .curr_a = center,
                        .curr_b = normal,
                        .friction = col_friction,
                    };
                },
                .mesh, .convex => {},
            }
            if (item) |*ready| {
                ready.finalize();
                try self.analytical.append(self.allocator, ready.*);
            }
        }

        // D. Direct triangle-mesh BVH colliders requested by `Cloth.body` or `ClothCollider.mesh`.
        for (self.active_instances.items) |instance| {
            const cloth_comp = world.getComponent(instance.entity, Cloth) orelse continue;
            if (cloth_comp.body != sparse_set.null_entity and world.isAlive(cloth_comp.body)) {
                try self.noteBodyMeshEntity(cloth_comp.body);
            }
        }

        for (self.body_entities.items) |body_ent| {
            try self.updateBodyMeshCollider(world, library, body_ent);
        }

        // Prune stale cached body mesh colliders not used this frame.
        self.dropped.clearRetainingCapacity();
        for (self.mesh_colliders.keys(), self.mesh_colliders.values()) |ent, cached| {
            if (cached.seen_frame != self.frame_counter) {
                try self.dropped.append(self.allocator, ent);
            }
        }
        for (self.dropped.items) |ent| {
            if (self.mesh_colliders.fetchSwapRemove(ent)) |removed| {
                var value = removed.value;
                value.collider.deinit();
            }
        }
    }

    fn noteBodyMeshEntity(self: *Cloths, entity: Entity) !void {
        for (self.body_entities.items) |existing| {
            if (existing == entity) return;
        }
        try self.body_entities.append(self.allocator, entity);
    }

    fn updateBodyMeshCollider(self: *Cloths, world: *const World, library: ?*animation.Library, entity: Entity) !void {
        const mr = world.getComponent(entity, components.MeshRenderer) orelse return;
        const mesh_name = mr.getMesh();
        if (mesh_name.len == 0) return;

        const col_comp = world.getComponent(entity, ClothCollider);
        const margin: f32 = if (col_comp) |cc| @max(cc.margin, 0.0) else 0.0;
        const friction: f32 = if (col_comp) |cc| std.math.clamp(cc.friction, 0.0, 1.0) else 0.45;
        const world_mat = world_matrices.worldOf(world, entity);

        self.body_vert_scratch.clearRetainingCapacity();
        var temp_mesh: ?mesh_mod.Mesh = null;
        defer if (temp_mesh) |*m| m.deinit();
        var temp_indices: ?[]const u32 = null;
        var sig = std.hash.Wyhash.hash(0xB0D1_1E54, mesh_name);

        if (asset_path.isAssetRef(mesh_name)) {
            const lib = library orelse return;
            const entry = lib.get(mesh_name) orelse return;
            const prim = garment.primitiveOf(&entry.model, asset_path.parseRef(mesh_name).fragment) orelse return;

            var joints: ?[]math.Mat = null;
            const scratch_alloc = lib.frameAllocator();
            if (prim.skin) |skin_idx| {
                if (skin_idx < entry.model.skins.len) {
                    const skin = &entry.model.skins[skin_idx];
                    if (animation.layers.planOf(scratch_alloc, world, entity, &entry.model)) |plan| {
                        joints = animation.motion.evaluateSkinLayered(scratch_alloc, &entry.model, &plan, skin, null) catch null;
                    }
                }
            }

            try self.body_vert_scratch.ensureTotalCapacity(self.allocator, prim.mesh.vertices.len);
            const has_skin = joints != null and prim.skin_vertices != null;
            for (prim.mesh.vertices, 0..) |vert, idx| {
                const raw: Vec3 = .{ vert.px, vert.py, vert.pz };
                const posed = if (has_skin)
                    skinBodyPoint(raw, prim.skin_vertices.?[idx], joints.?)
                else
                    math3.transformPoint(prim.transform, raw);
                self.body_vert_scratch.appendAssumeCapacity(math3.transformPoint(world_mat, posed));
            }
            temp_indices = prim.mesh.indices;
            sig ^= @as(u64, prim.mesh.vertices.len) *% 0x9E3779B97F4A7C15;
        } else {
            const prim_mesh = try generatePrimitiveMesh(self.allocator, mesh_name) orelse return;
            temp_mesh = prim_mesh;
            try self.body_vert_scratch.ensureTotalCapacity(self.allocator, prim_mesh.vertices.len);
            for (prim_mesh.vertices) |vert| {
                self.body_vert_scratch.appendAssumeCapacity(math3.transformPoint(world_mat, .{ vert.px, vert.py, vert.pz }));
            }
            temp_indices = prim_mesh.indices;
        }

        const indices = temp_indices orelse return;
        if (self.body_vert_scratch.items.len < 3 or indices.len < 3) return;
        // A body whose world vertices are not finite (its parents' scales
        // multiplied past f32) collides with nothing this frame: left unseen,
        // its cached collider is pruned at the end of the gather.
        for (self.body_vert_scratch.items) |vert| {
            if (!math3.isFinite(vert)) return;
        }

        if (self.mesh_colliders.getPtr(entity)) |cached| {
            if (cached.signature == sig and cached.collider.curr_verts.len == self.body_vert_scratch.items.len) {
                cached.collider.margin = margin;
                cached.collider.friction = friction;
                cached.collider.updateVertices(self.body_vert_scratch.items, false);
                cached.seen_frame = self.frame_counter;
                return;
            }
            // Build the replacement before freeing the old collider, so a
            // failure leaves a whole collider in the map for the prune (or
            // `deinit`) to free once.
            const rebuilt = try bodyCollider(self.allocator, self.body_vert_scratch.items, indices, margin, friction) orelse return;
            cached.collider.deinit();
            cached.collider = rebuilt;
            cached.signature = sig;
            cached.seen_frame = self.frame_counter;
        } else {
            var mc = try bodyCollider(self.allocator, self.body_vert_scratch.items, indices, margin, friction) orelse return;
            errdefer mc.deinit();
            try self.mesh_colliders.put(self.allocator, entity, .{
                .entity = entity,
                .signature = sig,
                .collider = mc,
                .seen_frame = self.frame_counter,
            });
        }
    }

    /// **The small steps of this frame**: the ones the cloths ask for, and two or three times as
    /// many, up to `solver.most_substeps`, while one of them is in a rush. A skirt whose figure
    /// turns half around in 0.1 s winds up on itself with 8 steps, and hangs as before with 24. All
    /// cloths step together, so ten figures that turn take no more steps than one does.
    fn stepsFor(self: *const Cloths, asked: u32, dt: f32) u32 {
        const step_dt = dt / @as(f32, @floatFromInt(asked));
        var times: u32 = 1;
        for (self.active_instances.items) |instance| times = @max(times, instance.sim.stepsTimes(step_dt, dt));
        return @min(asked * times, solver.most_substeps);
    }

    fn prepareLayerPairs(self: *Cloths, dt: f32) !void {
        self.clearLayerPairs();
        const count = self.active_instances.items.len;
        if (count < 2) return;

        // Ensure spatial hashes are up to date for garments even if self_collision is off.
        for (self.active_instances.items) |instance| {
            if (!instance.sim.settings.self_collision) {
                try instance.sim.rebuildSpatialHashes(@max(instance.sim.settings.thickness * 1.5, 0.01));
            }
        }

        // Active instances are sorted ascending by `(layer, entity)`, so `outer_idx > inner_idx`
        // guarantees `outer.layer >= inner.layer`!
        for (0..count) |inner_idx| {
            const inner = self.active_instances.items[inner_idx];
            for (inner_idx + 1..count) |outer_idx| {
                const outer = self.active_instances.items[outer_idx];
                const query_pad = @max(outer.sim.settings.thickness + inner.sim.settings.thickness, 0.012) + @min(dt * 0.6, 0.018);
                if (!outer.sim.bounds.expanded(query_pad + 0.02).overlaps(inner.sim.bounds)) continue;
                var scratch = CrossScratch{};
                try solver.gatherLayerPair(self.allocator, &outer.sim, &inner.sim, query_pad, &scratch);
                if (scratch.tri_pairs.items.len > 0 or scratch.inner_tri_pairs.items.len > 0 or scratch.point_pairs.items.len > 0) {
                    try self.layer_pairs.append(self.allocator, .{
                        .outer_idx = outer_idx,
                        .inner_idx = inner_idx,
                        .scratch = scratch,
                    });
                } else {
                    scratch.deinit(self.allocator);
                }
            }
        }
    }

    fn clearLayerPairs(self: *Cloths) void {
        for (self.layer_pairs.items) |*pair| pair.scratch.deinit(self.allocator);
        self.layer_pairs.clearRetainingCapacity();
    }

    fn getOrStorePrev(self: *Cloths, key: ColliderKey, curr_a: Vec3, curr_b: Vec3, curr_rot: [4]f32) PrevAnalytical {
        const entry = self.prev_analytical.getOrPut(self.allocator, key) catch {
            return .{ .pos_a = curr_a, .pos_b = curr_b, .rot = curr_rot };
        };
        if (entry.found_existing) {
            const old = entry.value_ptr.*;
            entry.value_ptr.* = .{ .pos_a = curr_a, .pos_b = curr_b, .rot = curr_rot };
            return old;
        }
        entry.value_ptr.* = .{ .pos_a = curr_a, .pos_b = curr_b, .rot = curr_rot };
        return .{ .pos_a = curr_a, .pos_b = curr_b, .rot = curr_rot };
    }

    fn destroyAll(self: *Cloths) void {
        for (self.instances.values()) |instance| self.destroyInstance(instance);
        self.instances.clearRetainingCapacity();
    }

    fn destroyInstance(self: *Cloths, instance: *Instance) void {
        instance.sim.deinit();
        self.allocator.destroy(instance);
    }

    fn dropAllMeshColliders(self: *Cloths) void {
        for (self.mesh_colliders.values()) |*cached| cached.collider.deinit();
        self.mesh_colliders.clearRetainingCapacity();
    }

    fn resolveBodyWithCachedMeshes(
        self: *Cloths,
        sim: *Simulation,
        alpha: f32,
        inv_frame_dt: f32,
        substep_dt: f32,
        is_hard_pass: bool,
        run_chord_guard: bool,
    ) void {
        const count = self.mesh_colliders.count();
        if (count == 0) {
            sim.resolveBodyCollisions(self.analytical.items, &.{}, alpha, inv_frame_dt, substep_dt, is_hard_pass, run_chord_guard);
            return;
        }
        // Build temporary contiguous view into `active_meshes` (shallow copy of `MeshCollider` header,
        // no allocations after first frame!).
        self.active_meshes.clearRetainingCapacity();
        for (self.mesh_colliders.values()) |cached| {
            self.active_meshes.append(self.allocator, cached.collider) catch break;
        }
        sim.resolveBodyCollisions(self.analytical.items, self.active_meshes.items, alpha, inv_frame_dt, substep_dt, is_hard_pass, run_chord_guard);
    }

    fn finalHardBodyWithCachedMeshes(self: *Cloths, sim: *Simulation, inv_frame_dt: f32) void {
        self.active_meshes.clearRetainingCapacity();
        for (self.mesh_colliders.values()) |cached| {
            self.active_meshes.append(self.allocator, cached.collider) catch break;
        }
        sim.finalHardBodyProjection(self.analytical.items, self.active_meshes.items, inv_frame_dt);
    }

    fn endFrameWithCachedMeshes(self: *Cloths, sim: *Simulation) void {
        self.active_meshes.clearRetainingCapacity();
        for (self.mesh_colliders.values()) |cached| {
            self.active_meshes.append(self.allocator, cached.collider) catch break;
        }
        sim.endFrame(self.analytical.items, self.active_meshes.items);
    }
};

// ─── Topology & Component Helpers ───────────────────────────────────────────

const BuiltTopology = struct {
    topology: garment.GarmentTopology,
    gltf_skin: ?u32 = null,
};

fn buildTopology(allocator: Allocator, cloth_comp: *const Cloth, library: ?*animation.Library, settles: bool) !BuiltTopology {
    var built = try buildTopologyInOrder(allocator, cloth_comp, library);
    if (settles) built.topology.mixEdges();
    return built;
}

/// The garment with its edges in the order of its mesh, which is how zigame 1.0 solved them.
fn buildTopologyInOrder(allocator: Allocator, cloth_comp: *const Cloth, library: ?*animation.Library) !BuiltTopology {
    const spec = cloth_comp.garmentSpec();

    if (cloth_comp.preset == .mesh and cloth_comp.getMesh().len > 0) {
        if (library) |lib| {
            const ref = asset_path.parseRef(cloth_comp.getMesh());
            if (lib.get(cloth_comp.getMesh())) |entry| {
                if (garment.primitiveOf(&entry.model, ref.fragment)) |prim| {
                    if (garment.fromGltfPrimitive(allocator, prim, spec)) |topology| {
                        return .{ .topology = topology, .gltf_skin = prim.skin };
                    } else |err| switch (err) {
                        error.OutOfMemory => return err,
                        // A garment that cannot be simulated (a position that is
                        // not finite, past the particle cap, no triangle) falls
                        // back to the sheet, as a missing asset does: one bad file
                        // never stops every other cloth's tick.
                        else => log.warn("cloth: '{s}' is not a garment ({s}); a sheet stands in", .{ cloth_comp.getMesh(), @errorName(err) }),
                    }
                }
            }
        }
    }

    return .{
        .topology = try garment.buildPreset(allocator, spec),
        .gltf_skin = null,
    };
}

/// A body's mesh collider, or null when the mesh cannot be one (no triangle
/// left, a vertex that is not finite): that body collides with nothing rather
/// than stop the cloth tick for every cloth. Only running out of memory fails.
fn bodyCollider(allocator: Allocator, verts: []const Vec3, indices: []const u32, margin: f32, friction: f32) !?MeshCollider {
    return MeshCollider.init(allocator, verts, indices, margin, friction) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => null,
    };
}

fn evaluateGarmentSkin(
    world: *const World,
    library: ?*animation.Library,
    instance: *const Instance,
    cloth_comp: *const Cloth,
) ?[]const math.Mat {
    const skin_idx = instance.gltf_skin orelse return null;
    const lib = library orelse return null;
    if (cloth_comp.getMesh().len == 0) return null;
    const entry = lib.get(cloth_comp.getMesh()) orelse return null;
    if (skin_idx >= entry.model.skins.len) return null;

    const skel_entity = if (cloth_comp.skeleton != sparse_set.null_entity and world.isAlive(cloth_comp.skeleton))
        cloth_comp.skeleton
    else
        instance.entity;
    const scratch = lib.frameAllocator();
    const plan = animation.layers.planOf(scratch, world, skel_entity, &entry.model) orelse return null;
    return animation.motion.evaluateSkinLayered(scratch, &entry.model, &plan, &entry.model.skins[skin_idx], null) catch null;
}

fn settingsOf(cloth_comp: *const Cloth) SimSettings {
    return .{
        .wind = .{ cloth_comp.wind[0], cloth_comp.wind[1], cloth_comp.wind[2] },
        .turbulence = cloth_comp.turbulence,
        .drag = cloth_comp.drag,
        .stretch_compliance = cloth_comp.stretch_compliance,
        .shear_compliance = cloth_comp.shear_compliance,
        .bend_compliance = cloth_comp.bend_compliance,
        .shrink = cloth_comp.shrink,
        .thickness = cloth_comp.thickness,
        .damping = cloth_comp.damping,
        .friction = cloth_comp.friction,
        .substeps = cloth_comp.substeps,
        .self_collision = cloth_comp.self_collision,
        .layer = cloth_comp.layer,
    };
}

fn structuralHash(cloth_comp: *const Cloth, settles: bool) u64 {
    var hasher = std.hash.Wyhash.init(0x5720_C107);
    const preset_u8: u8 = @backingInt(cloth_comp.preset);
    const pin_u8: u8 = @backingInt(cloth_comp.pin_mode);
    hasher.update(&.{ preset_u8, pin_u8, @intFromBool(settles) });
    hasher.update(cloth_comp.getMesh());
    hasher.update(std.mem.asBytes(&cloth_comp.cols));
    hasher.update(std.mem.asBytes(&cloth_comp.rows));
    hasher.update(std.mem.asBytes(&cloth_comp.width));
    hasher.update(std.mem.asBytes(&cloth_comp.height));
    hasher.update(std.mem.asBytes(&cloth_comp.top_radius));
    hasher.update(std.mem.asBytes(&cloth_comp.bottom_radius));
    hasher.update(std.mem.asBytes(&cloth_comp.density));
    hasher.update(std.mem.asBytes(&cloth_comp.max_tether));
    return hasher.final();
}

fn matrixHash(mat: math.Mat) u64 {
    return std.hash.Wyhash.hash(0x1A72_14C5, std.mem.asBytes(&mat));
}

fn skinBodyPoint(raw: Vec3, skin_vert: gltf.SkinVertex, joints: []const math.Mat) Vec3 {
    var accum = math3.zero;
    var wsum: f32 = 0.0;
    inline for (0..4) |slot| {
        const weight = skin_vert.weights[slot];
        const jidx = skin_vert.joints[slot];
        if (weight > 0.0 and jidx < joints.len) {
            accum = math3.addScaled(accum, math3.transformPoint(joints[jidx], raw), weight);
            wsum += weight;
        }
    }
    if (wsum > 1e-5) return math3.scale(accum, 1.0 / wsum);
    return raw;
}

fn generatePrimitiveMesh(allocator: Allocator, name: []const u8) !?mesh_mod.Mesh {
    if (std.mem.eql(u8, name, "sphere")) return try sphere_mesh.sphere(allocator, 0.5, 24, 16);
    if (std.mem.eql(u8, name, "cube")) return try cube_mesh.cube(allocator);
    if (std.mem.eql(u8, name, "cylinder")) return try cylinder_mesh.cylinder(allocator, 0.5, 1.0, 24);
    if (std.mem.eql(u8, name, "cone")) return try cone_mesh.cone(allocator, 0.5, 1.0, 24);
    if (std.mem.eql(u8, name, "torus")) return try torus_mesh.torus(allocator, 0.35, 0.15, 24, 12);
    return null;
}

fn transformDirection(mat: math.Mat, dir: Vec3) Vec3 {
    const out: Vec3 = .{
        dir[0] * mat[0][0] + dir[1] * mat[1][0] + dir[2] * mat[2][0],
        dir[0] * mat[0][1] + dir[1] * mat[1][1] + dir[2] * mat[2][1],
        dir[0] * mat[0][2] + dir[1] * mat[1][2] + dir[2] * mat[2][2],
    };
    return math3.normalizeOr(out, .{ 0, 1, 0 });
}

fn extractQuat(world: *const World, entity: Entity) [4]f32 {
    // Compose rotations along parent chain (handles hierarchical rigs cleanly).
    var rot = math.qidentity;
    var chain: [32]Entity = undefined;
    var depth: usize = 0;
    var cur: ?Entity = entity;
    while (cur) |ent| : (cur = world.getParent(ent)) {
        if (depth >= chain.len) break;
        chain[depth] = ent;
        depth += 1;
    }
    while (depth > 0) {
        depth -= 1;
        if (world.getComponent(chain[depth], components.Transform)) |tf| {
            rot = math.qmul(rot, tf.rotation);
        }
    }
    return .{ rot[0], rot[1], rot[2], rot[3] };
}

fn maxAxisScale(mat: math.Mat) f32 {
    const sx = math3.len(.{ mat[0][0], mat[0][1], mat[0][2] });
    const sy = math3.len(.{ mat[1][0], mat[1][1], mat[1][2] });
    const sz = math3.len(.{ mat[2][0], mat[2][1], mat[2][2] });
    const best = @max(sx, @max(sy, sz));
    return if (std.math.isFinite(best) and best > 1e-4) best else 1.0;
}
