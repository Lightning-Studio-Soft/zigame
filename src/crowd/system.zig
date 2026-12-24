//! **The crowds of a World** (docs/SCALE.md): the Session's
//! side table over every entity with a `Crowd` component, keyed by entity —
//! the pattern AGENTS.md gives for runtime state too big for a component. Each
//! entry is one `Simulation` plus the bookkeeping that keeps it in step with
//! the scene:
//!
//! - **made on demand** (`sync`), in any play state, so the stopped preview
//!   draws the starting units; **rebuilt** when a field that sizes the rows or
//!   the field changes (capacity, region, cell, seed, where the entity stands);
//!   **dropped** when the component or its entity goes;
//! - **obstacles** from every static `Collider` in the region (a box, a sphere
//!   or a capsule on a static `RigidBody`, or with no body at all and no
//!   `CharacterBody`; on `avoid_layers` when the crowd names any), rasterised
//!   into the flow field's cost with the obstacle's top, and **ground** from a
//!   `Terrain`'s own noise — both rescanned only when the world's write
//!   revision moved, and re-laid only when their signature changed;
//! - **targets** from every entity tagged `target_tag`, as areas: the cells
//!   under its collider, or the one cell it stands in;
//! - **attackables** from every `Health` tagged one of `attack_tags` (or the
//!   target tag), with its footprint;
//! - **waves** from every `CrowdWaves` spawn point, ticked on the crowd's own
//!   clock right before each step, in entity order;
//! - **the tick** at the component's `tick_rate` through an accumulator over
//!   the Session's fixed step, on the job system, with the deaths each tick
//!   made queued for the Session to turn into `crowd_death` trace rows and the
//!   attacks for it to turn into damage.
//!
//! The renderer and the debug draw never see this table: they read the hidden
//! `Handle` component `sync` puts on the entity, which points at the entry.
//! Stop and every scene load call `reset` and replace the World, so the
//! handles vanish with the world the way a particle pool does.
const std = @import("std");
const builtin = @import("builtin");
const jobs = @import("../util/jobs.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const math = @import("../math/vec.zig");
const noise = @import("../procgen/noise.zig");
const simulation = @import("simulation.zig");
const flow_field = @import("flow_field.zig");
const footprint_mod = @import("footprint.zig");
const Trial = @import("trial.zig").Trial;

const World = world_mod.World;
const Entity = sparse_set.Entity;
const Vec = math.Vec;
const Simulation = simulation.Simulation;
const Settings = simulation.Settings;
const Region = simulation.Region;
const Death = simulation.Death;
const Crowd = components.Crowd;
const Footprint = footprint_mod.Footprint;

/// Most `crowd_death` trace rows one crowd writes per tick; the last one
/// carries how many more there were.
pub const max_death_rows: u32 = 16;
/// Most fixed steps one frame runs for a crowd, so a stall never spirals.
pub const max_steps_per_frame: u32 = 4;
/// A collider lower than this above the ground is a floor, not a wall.
pub const step_height: f32 = 0.3;
/// A collider higher than this above the ground is overhead, not a wall.
pub const unit_reach: f32 = 2.0;
/// The seed of the crowds' digest.
const digest_seed: u64 = 0x25_C0_0D_5;

/// The hidden component the renderer and the debug draw find a crowd by.
pub const Handle = struct {
    instance: *Instance,
};

/// One crowd entity's runtime.
pub const Instance = struct {
    entity: Entity,
    sim: Simulation,
    /// The fields the rows and the field are built for.
    structural: u64,
    /// The world's write revision at the last obstacle and target scan.
    seen_revision: u64,
    /// Which of all the crowds that were ever made this is, from 1. One made anew on
    /// the same entity numbers its units as the old one did.
    serial: u64 = 0,
    ground_signature: u64 = 0,
    obstacle_signature: u64 = 0,
    /// Optional script-assigned XZ flow target (`zigame.crowd.set_target`).
    manual_target: ?[2]f32 = null,
    /// Set when `manual_target` changes so `sync` refreshes targets even if `world.write_revision` did not move.
    dirty_target: bool = false,
    /// Seconds owed to the crowd's own tick rate.
    accumulator: f32 = 0,
    ticks: u64 = 0,
    /// It was here when a trial began (`Crowds.beginTrial`).
    before_trial: bool = false,
};

/// Optional host ground height sampler (e.g. `Planet` / `TerrainVolume` surface).
pub const GroundHook = struct {
    ctx: *anyopaque,
    signature: *const fn (ctx: *anyopaque) u64,
    heightAt: *const fn (ctx: *anyopaque, x: f32, z: f32, ref_y: f32) ?f32,
};

/// One step's attack of a crowd on an attackable, for the Session to apply
/// through the target's `Health`.
pub const AttackRecord = struct {
    /// The crowd whose units attacked.
    crowd: Entity,
    /// What they attacked.
    entity: Entity,
    units: u32,
    damage: f32,
};

/// The footprint an attackable with no collider has: a disc this wide.
pub const bare_attackable_radius: f32 = 0.5;

/// One unit's death, with the crowd it belonged to.
pub const DeathRecord = struct {
    entity: Entity,
    death: Death,
    /// Deaths of the same tick past `max_death_rows`, on the last row only.
    more: u32 = 0,
};

/// What `crowd_stats` answers for one crowd.
pub const CrowdStat = struct {
    entity: Entity,
    name: []const u8,
    alive: u32,
    capacity: u32,
    spawned: u64,
    deaths: u64,
    ticks: u64,
    field_cells: u32,
    field_rebuilds: u32,
    /// Mean milliseconds per tick of each `simulation.Phase`.
    phase_ms: [simulation.Stats.phase_count]f64,
    /// The last tick's milliseconds.
    last_tick_ms: f64,
};

pub const Crowds = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    instances: std.AutoArrayHashMapUnmanaged(Entity, *Instance) = .empty,
    /// How many were ever made (`Instance.serial`).
    made: u64 = 0,
    pool: ?jobs.Pool = null,
    /// Threads the pool is made with on the first tick (the caller counted);
    /// a host or a test sets it before that.
    threads: u32,
    /// Deaths since the host last took them.
    deaths: std.ArrayList(DeathRecord) = .empty,
    /// Attacks since the host last took them, in step order.
    attacks: std.ArrayList(AttackRecord) = .empty,
    /// Scratch for the ground heights of one field.
    heights: std.ArrayList(f32) = .empty,
    /// Scratch for the host ground at a large field's lattice nodes.
    ground_nodes: std.ArrayList(f32) = .empty,
    /// Scratch for the target points of one crowd.
    points: std.ArrayList([2]f32) = .empty,
    /// Scratch for the target cells of one crowd.
    cells: std.ArrayList(u32) = .empty,
    /// Scratch for the entities to drop in one sync.
    dropped: std.ArrayList(Entity) = .empty,
    /// Scratch for the attackables of one crowd.
    attackables: std.ArrayList(simulation.Attackable) = .empty,
    /// Scratch for the spawn points of one step, in entity order.
    spawners: std.ArrayList(Entity) = .empty,
    /// Optional external ground height hook (`Planet` / `TerrainVolume`).
    ground_hook: ?GroundHook = null,
    /// Every crowd as it was when a trial began (`beginTrial`).
    trial: ?Trial = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Crowds {
        return .{ .allocator = allocator, .io = io, .threads = jobs.defaultThreadCount() };
    }

    pub fn deinit(self: *Crowds) void {
        self.keepTrial();
        self.destroyAll();
        self.instances.deinit(self.allocator);
        if (self.pool) |*pool| pool.deinit();
        self.deaths.deinit(self.allocator);
        self.attacks.deinit(self.allocator);
        self.attackables.deinit(self.allocator);
        self.spawners.deinit(self.allocator);
        self.heights.deinit(self.allocator);
        self.ground_nodes.deinit(self.allocator);
        self.points.deinit(self.allocator);
        self.cells.deinit(self.allocator);
        self.dropped.deinit(self.allocator);
        self.* = undefined;
    }

    /// Forget every crowd. The World is about to be replaced (Stop, a scene
    /// load), which takes the handles with it.
    pub fn reset(self: *Crowds) void {
        self.keepTrial();
        self.destroyAll();
        self.deaths.clearRetainingCapacity();
        self.attacks.clearRetainingCapacity();
    }

    fn destroyAll(self: *Crowds) void {
        for (self.instances.values()) |instance| self.destroyInstance(instance);
        self.instances.clearRetainingCapacity();
    }

    fn destroyInstance(self: *Crowds, instance: *Instance) void {
        // Set aside: the trial has it (`beginTrial`).
        if (instance.before_trial) return;
        instance.sim.deinit();
        self.allocator.destroy(instance);
    }

    /// How many crowds there are.
    pub fn count(self: *const Crowds) usize {
        return self.instances.count();
    }

    pub fn instanceOf(self: *const Crowds, entity: Entity) ?*Instance {
        return self.instances.get(entity);
    }

    /// The pool, made on first use with `threads`.
    pub fn ensurePool(self: *Crowds) !*jobs.Pool {
        if (self.pool == null) self.pool = try jobs.Pool.init(self.allocator, self.io, self.threads);
        return &self.pool.?;
    }

    /// Threads the pool works with (1 until it exists on a single-threaded build).
    pub fn threadCount(self: *const Crowds) u32 {
        if (self.pool) |*pool| return pool.threadCount();
        return if (builtin.single_threaded) 1 else @max(self.threads, 1);
    }

    /// **From now on a crowd that goes is set aside**, not destroyed, until
    /// `undoTrial` or `keepTrial` (`trial.zig`).
    pub fn beginTrial(self: *Crowds) error{OutOfMemory}!void {
        self.keepTrial();
        self.trial = try .begin(self.allocator, self.instances.values());
    }

    /// What was set aside is gone for good.
    pub fn keepTrial(self: *Crowds) void {
        const trial = self.trial orelse return;
        defer trial.deinit(self.allocator);
        self.trial = null;
        for (trial.crowds) |*was| {
            was.instance.before_trial = false;
            if (self.instances.get(was.instance.entity) != was.instance) self.destroyInstance(was.instance);
        }
    }

    /// The crowds are the ones there were when the trial began, in their order,
    /// each as it was. The `Handle`s are the world's, for the caller to put back
    /// with it. True when a `sync` ran since: `layAgain` next.
    pub fn undoTrial(self: *Crowds) RestoreError!bool {
        const trial = self.trial orelse return false;
        defer trial.deinit(self.allocator);
        self.trial = null;
        // All that were made since.
        self.destroyAll();
        var failed: ?RestoreError = null;
        for (trial.crowds) |*was| {
            was.instance.before_trial = false;
            // The table held them all, so there is room.
            self.instances.putAssumeCapacity(was.instance.entity, was.instance);
            was.putBack() catch |err| {
                failed = err;
            };
        }
        if (failed) |err| return err;
        return trial.synced;
    }

    /// Bring the table in step with the world: make, rebuild and drop
    /// instances, lay obstacles, ground and targets. Cheap when nothing moved.
    pub fn sync(self: *Crowds, world: *World) !void {
        if (self.trial) |*trial| trial.synced = true;
        // Drop what is gone.
        self.dropped.clearRetainingCapacity();
        for (self.instances.keys()) |entity| {
            if (!world.isAlive(entity) or !world.hasComponent(entity, Crowd)) try self.dropped.append(self.allocator, entity);
        }
        for (self.dropped.items) |entity| {
            const instance = self.instances.get(entity) orelse continue;
            if (world.isAlive(entity)) world.removeComponent(entity, Handle);
            self.destroyInstance(instance);
            _ = self.instances.swapRemove(entity);
        }
        // Make and update the rest.
        for (world.entitiesWith(Crowd)) |entity| {
            const settings = world.getComponent(entity, Crowd) orelse continue;
            const origin = world_matrices.positionOf(world, entity);
            const structural = structuralSignature(settings, origin);
            var instance = self.instances.get(entity);
            if (instance) |existing| {
                if (existing.structural != structural) {
                    self.destroyInstance(existing);
                    _ = self.instances.swapRemove(entity);
                    world.removeComponent(entity, Handle);
                    instance = null;
                }
            }
            const live = instance orelse try self.makeInstance(world, entity, settings, origin, structural);
            // An entity made anew on the same id has none, and one that a rollback put back has
            // the one of that time, whose crowd may be gone.
            const held = world.getComponent(entity, Handle);
            if (held == null or held.?.instance != live) try world.setComponent(entity, Handle, .{ .instance = live });
            try self.layWorld(world, live, settings, origin);
        }
    }

    /// Lay the world around the crowds again, as a `sync` does: another world
    /// was laid around them in a trial. One that the world has no more, or has
    /// in another size or place, stays as it is until the next `sync`.
    pub fn layAgain(self: *Crowds, world: *const World) !void {
        for (self.instances.values()) |live| {
            const settings = world.getComponent(live.entity, Crowd) orelse continue;
            const origin = world_matrices.positionOf(world, live.entity);
            if (live.structural == structuralSignature(settings, origin)) try self.layWorld(world, live, settings, origin);
        }
    }

    /// Give a crowd its live settings, and the ground, the walls, the targets
    /// and the attackables that `world` has now.
    fn layWorld(self: *Crowds, world: *const World, live: *Instance, settings: *const Crowd, origin: Vec) !void {
        live.sim.applySettings(liveSettings(settings));
        const world_changed = live.seen_revision != world.write_revision;
        var ground_changed = false;
        if (world_changed or self.ground_hook != null) {
            const prev_ground = live.ground_signature;
            try self.layGround(world, live, settings, origin);
            ground_changed = live.ground_signature != prev_ground;
        }
        if (world_changed or ground_changed or live.dirty_target) {
            if (world_changed or ground_changed) {
                try self.layObstacles(world, live, settings);
                try self.layAttackables(world, live, settings);
            }
            try self.layTargets(world, live, settings);
            live.seen_revision = world.write_revision;
            live.dirty_target = false;
            // Integrated here, not on the first step: the stopped preview
            // and the `flow_field` layer show where the units will go
            // before Play, and the first step pays nothing for it.
            _ = try live.sim.field.rebuildIfDirty();
        }
    }

    fn makeInstance(self: *Crowds, world: *World, entity: Entity, settings: *const Crowd, origin: Vec, structural: u64) !*Instance {
        const instance = try self.allocator.create(Instance);
        errdefer self.allocator.destroy(instance);
        const region = regionOf(settings, origin);
        var sim = try Simulation.init(self.allocator, region, fullSettings(settings));
        errdefer sim.deinit();
        self.made += 1;
        instance.* = .{
            .entity = entity,
            .sim = sim,
            .structural = structural,
            // Everything is laid on the first sync.
            .seen_revision = world.write_revision -% 1,
            .serial = self.made,
        };
        try self.instances.put(self.allocator, entity, instance);
        errdefer _ = self.instances.swapRemove(entity);
        try world.setComponent(entity, Handle, .{ .instance = instance });
        if (settings.spawn_at_start > 0) {
            _ = instance.sim.spawn(settings.spawn_at_start, .{ origin[0], origin[1], origin[2] }, settings.spawn_radius);
        }
        return instance;
    }

    /// The square the crowd lives on, centred on the entity.
    pub fn regionOf(settings: *const Crowd, origin: Vec) Region {
        const size = if (std.math.isFinite(settings.region_size)) std.math.clamp(settings.region_size, 1, 8192) else 64;
        const requested_cell = if (std.math.isFinite(settings.cell_size)) @max(settings.cell_size, 0.25) else 1.0;
        const cell_size = @max(requested_cell, size / 1024.0);
        return .{
            .min_x = origin[0] - size / 2,
            .min_z = origin[2] - size / 2,
            .size_x = size,
            .size_z = size,
            .cell_size = cell_size,
        };
    }

    fn fullSettings(settings: *const Crowd) Settings {
        var result = liveSettings(settings);
        result.capacity = @max(1, @min(settings.capacity, components.crowd_mod.max_capacity));
        result.seed = settings.seed;
        return result;
    }

    fn liveSettings(settings: *const Crowd) Settings {
        return .{
            .speed = settings.speed,
            .radius = settings.radius,
            .separation = settings.separation,
            .climb_density = settings.climb_density,
            .climb_height = settings.climb_height,
            .climb_speed = settings.climb_speed,
            .max_slope = settings.max_slope,
            .health = settings.health,
            .attack_damage = settings.attack_damage,
            .attack_range = settings.attack_range,
        };
    }

    /// The fields the rows and the grid are sized by, plus where the entity
    /// stands: any change makes the crowd anew.
    fn structuralSignature(settings: *const Crowd, origin: Vec) u64 {
        var hasher: std.hash.Wyhash = .init(digest_seed);
        hasher.update(std.mem.asBytes(&settings.capacity));
        hasher.update(std.mem.asBytes(&settings.spawn_at_start));
        hashFloat(&hasher, settings.spawn_radius);
        hashFloat(&hasher, settings.region_size);
        hashFloat(&hasher, settings.cell_size);
        hashFloat(&hasher, settings.radius);
        hasher.update(std.mem.asBytes(&settings.seed));
        hashFloat(&hasher, origin[0]);
        hashFloat(&hasher, origin[1]);
        hashFloat(&hasher, origin[2]);
        return hasher.final();
    }

    /// The most a ground rebuild asks the host's `GroundHook` (a Planet's
    /// `groundAlong`: up to 1,024 density samples through its graph each):
    /// a 128 x 128 lattice. A larger field is asked at every `stride`-th cell
    /// each way and the cells between are blended from the four nodes around
    /// them, so a stranger's 1024 x 1024 crowd over a costly world costs about
    /// what the default 100 x 100 crowd does (which is still asked at every cell).
    pub const max_ground_samples: usize = 128 * 128;

    /// Nodes a lattice of every `stride`-th cell has along a side of `cells`
    /// (the last cell is always one).
    fn latticeSide(cells: usize, stride: usize) usize {
        return (cells - 1 + stride - 1) / stride + 1;
    }

    /// The cell lattice node `node` sits on.
    fn latticeCell(node: usize, stride: usize, cells: usize) usize {
        return @min(node * stride, cells - 1);
    }

    /// The host's ground under every cell of `field` into `heights`, asking
    /// the hook at most `max_ground_samples` times; a cell the hook has no
    /// ground for keeps `ref_y`.
    fn sampleGround(self: *Crowds, hook: GroundHook, field: *const flow_field.FlowField, ref_y: f32) !void {
        const width: usize = field.width;
        const depth: usize = field.height;
        var stride: usize = 1;
        while (latticeSide(width, stride) * latticeSide(depth, stride) > max_ground_samples) stride += 1;
        const nodes_x = latticeSide(width, stride);
        const nodes_z = latticeSide(depth, stride);
        try self.ground_nodes.resize(self.allocator, nodes_x * nodes_z);
        for (0..nodes_z) |j| {
            for (0..nodes_x) |i| {
                const cell: u32 = @intCast(latticeCell(j, stride, depth) * width + latticeCell(i, stride, width));
                const centre = field.cellCentre(cell);
                // NaN marks a node with no ground.
                self.ground_nodes.items[j * nodes_x + i] = hook.heightAt(hook.ctx, centre[0], centre[1], ref_y) orelse std.math.nan(f32);
            }
        }
        for (0..depth) |z| {
            const near = z / stride;
            const far = @min(near + 1, nodes_z - 1);
            const tz = latticeFraction(z, latticeCell(near, stride, depth), latticeCell(far, stride, depth));
            for (0..width) |x| {
                const left = x / stride;
                const right = @min(left + 1, nodes_x - 1);
                const tx = latticeFraction(x, latticeCell(left, stride, width), latticeCell(right, stride, width));
                const corners = [4]f32{
                    self.ground_nodes.items[near * nodes_x + left], self.ground_nodes.items[near * nodes_x + right],
                    self.ground_nodes.items[far * nodes_x + left],  self.ground_nodes.items[far * nodes_x + right],
                };
                const weights = [4]f32{ (1 - tx) * (1 - tz), tx * (1 - tz), (1 - tx) * tz, tx * tz };
                var sum: f32 = 0;
                var total: f32 = 0;
                for (corners, weights) |corner, weight| {
                    if (weight <= 0 or std.math.isNan(corner)) continue;
                    sum += corner * weight;
                    total += weight;
                }
                if (total > 0) self.heights.items[z * width + x] = sum / total;
            }
        }
    }

    /// Where `cell` lies between lattice cells `low` and `high`, 0 … 1.
    fn latticeFraction(cell: usize, low: usize, high: usize) f32 {
        if (high <= low) return 0;
        return @as(f32, @floatFromInt(cell - low)) / @as(f32, @floatFromInt(high - low));
    }

    /// The ground under the field: a `Terrain`'s noise where one covers a
    /// cell, the host's `GroundHook` (`sampleGround`), flat at the entity's
    /// height elsewhere. Re-laid (obstacles and all) only when a terrain, the
    /// host's ground or the crowd's own placement changed.
    fn layGround(self: *Crowds, world: *const World, instance: *Instance, settings: *const Crowd, origin: Vec) !void {
        var hasher: std.hash.Wyhash = .init(digest_seed);
        hashFloat(&hasher, origin[1]);
        hashFloat(&hasher, settings.max_slope);
        for (world.entitiesWith(components.Terrain)) |entity| {
            const terrain = world.getComponent(entity, components.Terrain) orelse continue;
            const transform = world_matrices.transformOf(world, entity);
            // A height map is the host's to answer for (`ground_hook`).
            if (terrain.getHeightmap().len > 0) continue;
            hasher.update(std.mem.asBytes(&entity));
            hashFloat(&hasher, terrain.size);
            hashFloat(&hasher, terrain.height);
            hashFloat(&hasher, terrain.frequency);
            hasher.update(std.mem.asBytes(&terrain.octaves));
            hasher.update(std.mem.asBytes(&terrain.seed));
            inline for (0..3) |lane| {
                hashFloat(&hasher, transform.position[lane]);
                hashFloat(&hasher, transform.scale[lane]);
            }
        }
        if (self.ground_hook) |hook| {
            const ext_sig = hook.signature(hook.ctx);
            hasher.update(std.mem.asBytes(&ext_sig));
        }
        const signature = hasher.final();
        if (signature == instance.ground_signature) return;
        instance.ground_signature = signature;
        // Obstacles are laid over the ground: make sure they are laid again.
        instance.obstacle_signature = 0;

        const field = &instance.sim.field;
        try self.heights.resize(self.allocator, field.cellCount());
        @memset(self.heights.items, origin[1]);
        if (self.ground_hook) |hook| try self.sampleGround(hook, field, origin[1]);
        for (world.entitiesWith(components.Terrain)) |entity| {
            const terrain = world.getComponent(entity, components.Terrain) orelse continue;
            if (terrain.getHeightmap().len > 0) continue;
            const transform = world_matrices.transformOf(world, entity);
            const scale_x = if (@abs(transform.scale[0]) > 1e-6) transform.scale[0] else 1;
            const scale_z = if (@abs(transform.scale[2]) > 1e-6) transform.scale[2] else 1;
            const half = terrain.size / 2;
            for (0..field.cellCount()) |index| {
                const cell: u32 = @intCast(index);
                const centre = field.cellCentre(cell);
                const local_x = (centre[0] - transform.position[0]) / scale_x;
                const local_z = (centre[1] - transform.position[2]) / scale_z;
                if (local_x < -half or local_x > half or local_z < -half or local_z > half) continue;
                // The renderer's own recipe (`world_renderer.zig`'s terrain
                // key): `fbm2d` spans -1..1, so half the height each way.
                const sample = noise.fbm2d(
                    terrain.seed,
                    (local_x + half) * terrain.frequency,
                    (local_z + half) * terrain.frequency,
                    terrain.octaves,
                    2.0,
                    0.5,
                ) * terrain.height * 0.5;
                self.heights.items[cell] = transform.position[1] + sample * transform.scale[1];
            }
        }
        field.setGround(self.heights.items, @max(settings.max_slope, 0.05));
    }

    /// Whether an entity's collider is a wall to the crowd.
    fn blocksCrowd(world: *const World, entity: Entity, collider: *const components.Collider, settings: *const Crowd) bool {
        if (!collider.enabled) return false;
        if (collider.shape == .plane or collider.shape.fromMesh()) return false;
        if (world.hasComponent(entity, components.CharacterBody)) return false;
        if (world.getComponent(entity, components.RigidBody)) |body| {
            if (body.motion != .static or body.is_trigger) return false;
        }
        const layers = settings.getAvoidLayers();
        if (layers.len == 0) return true;
        const own = if (collider.getLayer().len == 0) "default" else collider.getLayer();
        var names = std.mem.splitScalar(u8, layers, ',');
        while (names.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t");
            if (name.len > 0 and std.mem.eql(u8, name, own)) return true;
        }
        return false;
    }

    /// Every blocking collider's footprint into the field, with its top, when
    /// the set of them changed.
    fn layObstacles(self: *Crowds, world: *const World, instance: *Instance, settings: *const Crowd) !void {
        _ = self;
        var hasher: std.hash.Wyhash = .init(digest_seed);
        hasher.update(settings.getAvoidLayers());
        for (world.entitiesWith(components.Collider)) |entity| {
            const collider = world.getComponent(entity, components.Collider) orelse continue;
            if (!blocksCrowd(world, entity, collider, settings)) continue;
            const transform = world_matrices.transformOf(world, entity);
            hasher.update(std.mem.asBytes(&entity));
            hasher.update(std.mem.asBytes(&collider.shape));
            hasher.update(std.mem.asBytes(&collider.scaled));
            hashFloat(&hasher, collider.radius);
            hashFloat(&hasher, collider.height);
            inline for (0..3) |lane| {
                hashFloat(&hasher, collider.size[lane]);
                hashFloat(&hasher, collider.offset[lane]);
                hashFloat(&hasher, transform.position[lane]);
                hashFloat(&hasher, transform.scale[lane]);
            }
            inline for (0..4) |lane| hashFloat(&hasher, transform.rotation[lane]);
        }
        const signature = hasher.final();
        if (signature == instance.obstacle_signature) return;
        instance.obstacle_signature = signature;

        const field = &instance.sim.field;
        field.clearObstacles();
        for (world.entitiesWith(components.Collider)) |entity| {
            const collider = world.getComponent(entity, components.Collider) orelse continue;
            if (!blocksCrowd(world, entity, collider, settings)) continue;
            const transform = world_matrices.transformOf(world, entity);
            layCollider(field, collider, transform.position, transform.rotation, transform.scale);
        }
    }

    /// One collider's footprint: every cell whose centre is inside the shape
    /// on the ground plane, when the shape stands in the band a unit walks
    /// in (`step_height` … `unit_reach` above the cell's ground).
    pub fn layCollider(field: *flow_field.FlowField, collider: *const components.Collider, position: Vec, rotation: math.Quat, scale: Vec) void {
        const shape = Footprint.of(collider, position, rotation, scale) orelse return;
        const box = shape.bounds();
        const bottom = shape.bottom();
        const top = shape.top();
        for (0..field.cellCount()) |index| {
            const cell: u32 = @intCast(index);
            const cell_centre = field.cellCentre(cell);
            if (cell_centre[0] < box[0] or cell_centre[0] > box[2] or cell_centre[1] < box[1] or cell_centre[1] > box[3]) continue;
            const ground = field.ground[cell];
            if (top <= ground + step_height or bottom >= ground + unit_reach) continue;
            if (shape.contains(cell_centre[0], cell_centre[1])) field.block(cell, top);
        }
    }

    /// Every entity tagged the crowd's `target_tag` as an AREA: the cells
    /// under its collider's footprint (a base is arrived at from every side
    /// of it), or the one cell it stands in when it has no collider or one
    /// too small to cover a cell centre. Its position is also a target point,
    /// for a unit the field sends nowhere.
    fn layTargets(self: *Crowds, world: *const World, instance: *Instance, settings: *const Crowd) !void {
        self.points.clearRetainingCapacity();
        self.cells.clearRetainingCapacity();
        const field = &instance.sim.field;
        if (instance.manual_target) |pt| {
            try self.points.append(self.allocator, pt);
            try self.cells.append(self.allocator, field.clampedCellOf(pt[0], pt[1]));
            try instance.sim.setTargetArea(self.cells.items, self.points.items);
            return;
        }
        const wanted = settings.getTargetTag();
        if (wanted.len > 0) {
            for (world.entitiesWith(components.Tag)) |entity| {
                const tag = world.getComponent(entity, components.Tag) orelse continue;
                if (!std.mem.eql(u8, tag.slice(), wanted)) continue;
                const transform = world_matrices.transformOf(world, entity);
                try self.points.append(self.allocator, .{ transform.position[0], transform.position[2] });
                const before = self.cells.items.len;
                if (footprintOf(world, entity, transform)) |shape| try self.appendCellsUnder(field, &shape);
                if (self.cells.items.len == before) {
                    if (field.cellOf(transform.position[0], transform.position[2])) |cell| try self.cells.append(self.allocator, cell);
                }
            }
        }
        try instance.sim.setTargetArea(self.cells.items, self.points.items);
    }

    /// Override (or clear with `null`) the flow-field target of `entity` directly
    /// from a script (`zigame.crowd.set_target`).
    pub fn setManualTarget(self: *Crowds, entity: Entity, target: ?[2]f32) bool {
        const instance = self.instanceOf(entity) orelse return false;
        instance.manual_target = target;
        instance.dirty_target = true;
        if (target) |pt| {
            const cell = instance.sim.field.clampedCellOf(pt[0], pt[1]);
            const cells = [_]u32{cell};
            const pts = [_][2]f32{pt};
            instance.sim.setTargetArea(&cells, &pts) catch {};
            _ = instance.sim.field.rebuildIfDirty() catch {};
        }
        return true;
    }

    /// The ground footprint of an entity's enabled collider (placed by its
    /// world `transform`), or null.
    pub fn footprintOf(world: *const World, entity: Entity, transform: anytype) ?Footprint {
        const collider = world.getComponent(entity, components.Collider) orelse return null;
        if (!collider.enabled) return null;
        return Footprint.of(collider, transform.position, transform.rotation, transform.scale);
    }

    /// Every cell of `field` whose centre is inside `shape`, onto `cells`.
    fn appendCellsUnder(self: *Crowds, field: *const flow_field.FlowField, shape: *const Footprint) !void {
        const box = shape.bounds();
        const first = field.clampedCellOf(box[0], box[1]);
        const last = field.clampedCellOf(box[2], box[3]);
        var cz = field.cellZ(first);
        while (cz <= field.cellZ(last)) : (cz += 1) {
            var cx = field.cellX(first);
            while (cx <= field.cellX(last)) : (cx += 1) {
                const cell = cz * field.width + cx;
                const centre = field.cellCentre(cell);
                if (shape.contains(centre[0], centre[1])) try self.cells.append(self.allocator, cell);
            }
        }
    }

    /// Every entity the crowd attacks: a `Health` not yet dead whose Tag is
    /// one of `attack_tags` (or `target_tag` when that is empty), with its
    /// collider's footprint or a small disc, in entity order.
    fn layAttackables(self: *Crowds, world: *const World, instance: *Instance, settings: *const Crowd) !void {
        self.attackables.clearRetainingCapacity();
        const named = settings.getAttackTags();
        const tags = if (named.len > 0) named else settings.getTargetTag();
        if (tags.len > 0) {
            for (world.entitiesWith(components.Health)) |entity| {
                const health = world.getComponent(entity, components.Health) orelse continue;
                if (health.dead) continue;
                const tag = world.getComponent(entity, components.Tag) orelse continue;
                if (!listed(tags, tag.slice())) continue;
                const transform = world_matrices.transformOf(world, entity);
                const shape = footprintOf(world, entity, transform) orelse Footprint.disc(transform.position, bare_attackable_radius);
                try self.attackables.append(self.allocator, .{ .entity = entity, .shape = shape });
            }
        }
        std.mem.sort(simulation.Attackable, self.attackables.items, {}, attackableOrder);
        try instance.sim.setAttackables(self.attackables.items);
    }

    fn attackableOrder(_: void, a: simulation.Attackable, b: simulation.Attackable) bool {
        return a.entity < b.entity;
    }

    /// Whether `word` is one of the comma-separated `list`.
    fn listed(list: []const u8, word: []const u8) bool {
        var names = std.mem.splitScalar(u8, list, ',');
        while (names.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t");
            if (name.len > 0 and std.mem.eql(u8, name, word)) return true;
        }
        return false;
    }

    /// The crowd a spawn point's waves join: the one it names, or with none
    /// named the lowest-id crowd; null when that is not a crowd.
    fn wavesCrowd(self: *const Crowds, world: *const World, waves: *const components.CrowdWaves) ?Entity {
        if (waves.crowd != sparse_set.null_entity) {
            if (!world.isAlive(waves.crowd) or !world.hasComponent(waves.crowd, Crowd)) return null;
            return waves.crowd;
        }
        var lowest: ?Entity = null;
        for (self.instances.keys()) |entity| {
            if (lowest == null or entity < lowest.?) lowest = entity;
        }
        return lowest;
    }

    /// Every spawn point feeding `instance`, one crowd step of `step`
    /// seconds on, in entity order: the countdown runs, and a wave that is
    /// due spawns round the spawn point before the step that moves it.
    fn tickWaves(self: *Crowds, world: *World, instance: *Instance, step: f32) !void {
        self.spawners.clearRetainingCapacity();
        for (world.entitiesWith(components.CrowdWaves)) |entity| try self.spawners.append(self.allocator, entity);
        if (self.spawners.items.len == 0) return;
        std.mem.sort(Entity, self.spawners.items, {}, std.sort.asc(Entity));
        for (self.spawners.items) |entity| {
            const waves = world.getComponent(entity, components.CrowdWaves) orelse continue;
            if (!waves.enabled or waves.finished()) continue;
            if (self.wavesCrowd(world, waves) != instance.entity) continue;
            const live = world.getComponentMut(entity, components.CrowdWaves) orelse continue;
            live.next_in -= step;
            if (live.next_in > accumulator_slack) continue;
            const origin = world_matrices.positionOf(world, entity);
            _ = instance.sim.spawn(live.nextSize(), .{ origin[0], origin[1], origin[2] }, @max(live.radius, 0));
            live.wave += 1;
            // Past the due time by a sliver of a step is not a lost step.
            live.next_in = @max(live.next_in + @max(live.interval, 0.1), 0);
        }
    }

    /// One frame of the Session: sync, then every crowd's owed steps.
    pub fn tick(self: *Crowds, world: *World, dt: f32) !void {
        try self.sync(world);
        if (self.instances.count() == 0) return;
        const pool = try self.ensurePool();
        for (self.instances.values()) |instance| {
            const settings = world.getComponent(instance.entity, Crowd) orelse continue;
            const rate = @max(@min(settings.tick_rate, 120), 1);
            const step: f32 = 1.0 / rate;
            instance.accumulator += dt;
            var steps: u32 = 0;
            while (instance.accumulator >= step - accumulator_slack and steps < max_steps_per_frame) : (steps += 1) {
                instance.accumulator -= step;
                // A step's worth is spent exactly, so 1/60 twice is 1/30 once
                // forever rather than drifting into a skipped step.
                if (@abs(instance.accumulator) < accumulator_slack) instance.accumulator = 0;
                try self.tickWaves(world, instance, step);
                try instance.sim.tick(pool, step);
                // Restored from a save as it was: wraps, never panics.
                instance.ticks +%= 1;
                try self.takeDeaths(instance);
                try self.takeAttacks(instance);
            }
        }
    }

    const accumulator_slack: f32 = 1e-5;

    /// Move a crowd's attacks onto the shared list.
    pub fn takeAttacks(self: *Crowds, instance: *Instance) !void {
        for (instance.sim.attacks.items) |attack| {
            try self.attacks.append(self.allocator, .{ .crowd = instance.entity, .entity = attack.entity, .units = attack.units, .damage = attack.damage });
        }
        instance.sim.attacks.clearRetainingCapacity();
    }

    /// Move a crowd's deaths onto the shared list, capped per tick.
    pub fn takeDeaths(self: *Crowds, instance: *Instance) !void {
        const deaths = instance.sim.deaths.items;
        if (deaths.len == 0) return;
        const shown = @min(deaths.len, max_death_rows);
        for (deaths[0..shown], 0..) |death, index| {
            try self.deaths.append(self.allocator, .{
                .entity = instance.entity,
                .death = death,
                .more = if (index + 1 == shown) @intCast(deaths.len - shown) else 0,
            });
        }
        instance.sim.deaths.clearRetainingCapacity();
    }

    /// The crowds' part of the state digest: order-independent over crowds,
    /// exact over every row (`units.zig`).
    pub fn digest(self: *const Crowds) u64 {
        var total: u64 = 0;
        for (self.instances.values()) |instance| {
            var hasher: std.hash.Wyhash = .init(digest_seed);
            hasher.update(std.mem.asBytes(&instance.entity));
            const rows = instance.sim.digest();
            hasher.update(std.mem.asBytes(&rows));
            hashFloat(&hasher, instance.accumulator);
            total +%= hasher.final();
        }
        return total;
    }

    /// `crowd_stats`: one line per crowd, in entity order. Free with `freeStats`.
    pub fn stats(self: *const Crowds, world: *const World, allocator: std.mem.Allocator) ![]CrowdStat {
        const list = try allocator.alloc(CrowdStat, self.instances.count());
        errdefer allocator.free(list);
        var made: usize = 0;
        errdefer for (list[0..made]) |stat| allocator.free(stat.name);
        for (self.instances.values()) |instance| {
            const sim = &instance.sim;
            var phase_ms: [simulation.Stats.phase_count]f64 = undefined;
            for (&phase_ms, 0..) |*slot, index| slot.* = sim.stats.meanMs(@fromBackingInt(@intCast(index)));
            list[made] = .{
                .entity = instance.entity,
                .name = try allocator.dupe(u8, world.getName(instance.entity) orelse ""),
                .alive = sim.aliveCount(),
                .capacity = sim.settings.capacity,
                .spawned = sim.spawned_total,
                .deaths = sim.deaths_total,
                .ticks = instance.ticks,
                .field_cells = @intCast(sim.field.cellCount()),
                .field_rebuilds = sim.field.rebuilds,
                .phase_ms = phase_ms,
                .last_tick_ms = sim.stats.lastMs(.total),
            };
            made += 1;
        }
        std.mem.sort(CrowdStat, list, {}, byEntity);
        return list;
    }

    fn byEntity(_: void, a: CrowdStat, b: CrowdStat) bool {
        return a.entity < b.entity;
    }

    pub fn freeStats(allocator: std.mem.Allocator, list: []const CrowdStat) void {
        for (list) |stat| allocator.free(stat.name);
        allocator.free(list);
    }

    /// Every crowd's rows and clock as bytes, for a lockstep save:
    /// `restore` puts them back into the same scene's crowds.
    pub fn serialize(self: *const Crowds, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const writer = &out.writer;
        try writer.writeAll(save_magic);
        try writer.writeInt(u32, save_version, .little);
        try writer.writeInt(u32, @intCast(self.instances.count()), .little);
        for (self.instances.values()) |instance| {
            const bytes = try instance.sim.serialize(allocator);
            defer allocator.free(bytes);
            try writer.writeInt(u32, instance.entity, .little);
            try writer.writeInt(u32, @bitCast(instance.accumulator), .little);
            try writer.writeInt(u64, instance.ticks, .little);
            try writer.writeInt(u32, @intCast(bytes.len), .little);
            try writer.writeAll(bytes);
        }
        return out.toOwnedSlice();
    }

    pub const RestoreError = error{ WrongFormat, Malformed, TooMany, NotFound, OutOfMemory };

    /// Put back what `serialize` wrote, onto the crowds `sync` made for this
    /// world (call `sync` first). A crowd the bytes name that the world has
    /// not got is `NotFound`.
    pub fn restore(self: *Crowds, bytes: []const u8) RestoreError!void {
        return self.restoreMapped(bytes, SameIds{});
    }

    /// `restore`, each crowd's saved entity id put through
    /// `mapping.resolve(saved) Entity` first: a load can give a crowd another
    /// id (matched by its `Persist.key`), and a save's `RestoredExtras` says
    /// which. All or nothing: every crowd is checked before any is written,
    /// so bytes that fail anywhere (a save's, a peer's) leave every crowd as
    /// it was.
    pub fn restoreMapped(self: *Crowds, bytes: []const u8, mapping: anytype) RestoreError!void {
        if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], save_magic)) return error.WrongFormat;
        if (std.mem.readInt(u32, bytes[4..8], .little) != save_version) return error.WrongFormat;
        const crowds = std.mem.readInt(u32, bytes[8..12], .little);
        for ([_]bool{ false, true }) |write| {
            var cursor: usize = 12;
            for (0..crowds) |_| {
                if (bytes.len - cursor < 20) return error.Malformed;
                const entity = std.mem.readInt(u32, bytes[cursor..][0..4], .little);
                const accumulator: f32 = @bitCast(std.mem.readInt(u32, bytes[cursor + 4 ..][0..4], .little));
                const ticks = std.mem.readInt(u64, bytes[cursor + 8 ..][0..8], .little);
                const length = std.mem.readInt(u32, bytes[cursor + 16 ..][0..4], .little);
                cursor += 20;
                if (bytes.len - cursor < length) return error.Malformed;
                // Seconds owed to the next step: never negative past the
                // slack a spent step leaves, never infinite or not a number.
                if (!std.math.isFinite(accumulator) or accumulator < -1e-3) return error.Malformed;
                const instance = self.instances.get(mapping.resolve(entity)) orelse return error.NotFound;
                const rows = bytes[cursor..][0..length];
                cursor += length;
                if (!write) {
                    try instance.sim.check(rows);
                    continue;
                }
                try instance.sim.restore(rows);
                instance.accumulator = accumulator;
                instance.ticks = ticks;
            }
        }
        self.deaths.clearRetainingCapacity();
        self.attacks.clearRetainingCapacity();
    }

    /// The mapping `restore` uses: every id stays.
    const SameIds = struct {
        fn resolve(_: SameIds, entity: Entity) Entity {
            return entity;
        }
    };

    const save_magic = "ZGCS";
    const save_version: u32 = 1;
};

/// The bit pattern every NaN is folded to.
const nan_pattern: u32 = 0x7fc0_0001;

fn hashFloat(hasher: *std.hash.Wyhash, value: f32) void {
    const bits: u32 = if (std.math.isNan(value)) nan_pattern else if (value == 0) 0 else @bitCast(value);
    hasher.update(std.mem.asBytes(&bits));
}

test {
    _ = @import("system_tests.zig");
}
