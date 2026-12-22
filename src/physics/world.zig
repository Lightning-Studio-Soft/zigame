//! `PhysicsWorld` — the one simulation the engine talks to, over either engine.
//!
//! A project picks its engine once, in `project.json`:
//!
//! ```json
//! { "name": "MyGame", "physics": "2d" }
//! ```
//!
//! `"3d"` (the default, and what a missing key means) runs Jolt through
//! `jolt_world.JoltWorld`; `"2d"` runs Box2D through `box2d_world.Box2dWorld`.
//! Everything above this file — `ops.Session`, the Lua bindings, the tests — is
//! written against `PhysicsWorld` and never learns which one it got. The
//! components are engine-agnostic already, so the same scene runs on both;
//! docs/PHYSICS.md → "The 2D switch" lists where the two differ in practice.
//!
//! `createForProject` reads saved settings on open. Settings operations use
//! `createConfigured` to prepare a replacement before saving, then swap it into
//! the stopped Session. The manifest validates the full physics contract.
const std = @import("std");
const builtin = @import("builtin");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const types = @import("types.zig");
const jolt_world = @import("jolt_world.zig");
const box2d_world = @import("box2d_world.zig");
const layers = @import("layers.zig");
const mesh_shapes = @import("mesh_shapes.zig");
const jolt_height_field = @import("jolt_height_field.zig");
const jolt_ground_mesh = @import("jolt_ground_mesh.zig");
const jolt_growth = @import("jolt_growth.zig");
const growth = @import("growth.zig");
const ground_border = @import("ground_border.zig");
const height_map = @import("../terrain/height_map.zig");
const Opening = @import("../terrain/opening.zig").Opening;
const tile_colliders = @import("tile_colliders.zig");
const state_mod = @import("state.zig");

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const log = @import("../util/log.zig").scoped(.physics);

pub const CollisionEvent = types.CollisionEvent;
pub const ContactPoint = types.ContactPoint;
pub const max_contact_points = types.max_contact_points;
pub const RaycastHit = types.RaycastHit;
pub const QueryFilter = types.QueryFilter;
pub const StaticCast = types.StaticCast;
pub const GroundInfo = types.GroundInfo;
pub const WallInfo = types.WallInfo;
pub const Engine = types.Engine;
pub const LayerMatrix = layers.Matrix;
/// The ground of a height map as one collision shape (docs/PHYSICS.md ->
/// "Height maps"). A build without Jolt has none to make.
pub const HeightField = if (has_jolt) jolt_height_field.HeightField else struct {
    pub fn build(_: std.mem.Allocator, _: *const height_map.HeightMap, _: height_map.Scale, _: [3]f32, _: []const Opening) !*HeightField {
        return error.NotSupported;
    }

    pub fn bytes(_: *const HeightField) u64 {
        return 0;
    }

    pub fn destroy(_: *HeightField) void {}
};
/// One chunk of voxel ground as a collision shape (docs/PHYSICS.md ->
/// "Streamed terrain chunks"). A build without Jolt has none to make.
pub const GroundMesh = if (has_jolt) jolt_ground_mesh.GroundMesh else struct {
    grown: bool = false,
    smooth: bool = false,

    pub fn build(comptime Vertex: type, _: []const Vertex, _: []const u32, _: ?[]const ground_border.Mark) error{ EmptyMesh, GroundMeshFailed }!GroundMesh {
        return error.GroundMeshFailed;
    }

    pub fn release(_: GroundMesh) void {}
};
/// The shapes what grows is made of (docs/PHYSICS.md -> "What grows, solid"). A
/// build without Jolt has none to make.
pub const GrowthForms = if (has_jolt) jolt_growth.Forms else struct {
    pub fn init(_: std.mem.Allocator) error{ OutOfMemory, GrowthFailed }!GrowthForms {
        return error.GrowthFailed;
    }

    pub fn deinit(_: *GrowthForms) void {}

    pub fn build(_: *const GrowthForms, _: []const growth.Thing) error{GrowthFailed}!GroundMesh {
        return error.GrowthFailed;
    }
};
pub const GroundHook = types.GroundHook;
pub const Sweep = types.Sweep;
pub const Box = types.Box;

/// Largest `project.json` the engine switch will read. The manifest loader uses
/// the same ceiling.
pub const max_manifest_bytes: usize = 1024 * 1024;

/// **Whether this build has the 3D engine.** Natively always. The browser build
/// (docs/WEB.md -> "Jolt on the web") says so itself through its
/// `web_build` options module (`zig build web -Dweb-jolt`, on by default):
/// Jolt runs there single-threaded. Without it the 3D variant below is
/// `noreturn` — it cannot exist, so every `.three_d` prong is code the
/// compiler never analyses and `zphysics` is never imported — and asking for
/// the 3D engine fails with `error.PhysicsInitFailed` and one sentence in the
/// log (`jolt_unavailable`). (Not asked of `@import("root")`: in a test binary
/// the root is the test runner.)
pub const has_jolt = if (builtin.cpu.arch.isWasm()) @import("web_build").jolt else true;

/// What a build without Jolt says when a project asks for 3D physics. The web
/// host (`web/game_host.zig`) refuses such a project in the same words.
pub const jolt_unavailable = "3D physics (Jolt) is not in this browser build (built with -Dweb-jolt=false); a project that simulates bodies in 3D needs it, or \"physics\": \"2d\" (Box2D)";

/// **The door's limits** (docs/PHYSICS.md -> "Hostile numbers"). A script is a
/// stranger's code and runs even in an untrusted project, and Box2D's and
/// Jolt's own checks are asserts that abort a Debug build and are gone from a
/// release one, where a NaN body poisons the step. So every vector handed to a
/// `PhysicsWorld` call — a position, a velocity, a force — must be finite and
/// within `input_limit` on each axis, or the call is refused with its
/// "nothing" answer. A billion metres, newtons or metres a second is past
/// anything a game means, and its square (1e18) is far from where f32
/// overflows; 2e38 overflows inside the first product (a push impulse).
pub const input_limit: f32 = 1.0e9;
/// The longest distance, radius or half extent a query takes: a longer one —
/// `math.huge` from a script — is clamped to it, not refused.
pub const query_limit: f32 = 1.0e6;
/// How far from unit length (squared) a teleport's rotation may be and still
/// be read as a rotation, normalized on the way in. Farther, it is refused: a
/// length-2 quaternion draws the mesh four times bigger while the collider
/// stays its size, and Jolt asserts on any rotation that is not unit length.
pub const unit_tolerance: f32 = 1.0e-3;

/// The checks every `PhysicsWorld` call makes before an engine sees a number.
pub const door = struct {
    /// x, y and z finite and within `input_limit` (a NaN fails the comparison).
    pub fn sane(v: math.Vec) bool {
        inline for (0..3) |axis| {
            if (!(@abs(v[axis]) <= input_limit)) return false;
        }
        return true;
    }

    /// One finite number within `input_limit`.
    pub fn saneScalar(value: f32) bool {
        return @abs(value) <= input_limit;
    }

    /// A distance or radius: null for NaN, zero or less; clamped to `query_limit`.
    pub fn length(value: f32) ?f32 {
        if (!(value > 0)) return null;
        return @min(value, query_limit);
    }

    /// A box's half extents: null when one is NaN; each at least 1 mm and at
    /// most `query_limit`.
    pub fn halfExtents(v: math.Vec) ?math.Vec {
        var out = math.vec3_zero;
        inline for (0..3) |axis| {
            if (std.math.isNan(v[axis])) return null;
            out[axis] = std.math.clamp(v[axis], 0.001, query_limit);
        }
        return out;
    }

    /// A query's orientation: null when a lane is not finite, identity when it
    /// has no length (what both engines always made of a zero quaternion),
    /// otherwise `q` at unit length.
    pub fn orientation(q: math.Quat) ?math.Quat {
        const squared = lengthSquared(q) orelse return null;
        if (squared < 1.0e-6) return math.qidentity;
        return scaled(q, squared);
    }

    /// A rotation a teleport may set: finite and within `unit_tolerance` of
    /// unit length, then normalized; null otherwise.
    pub fn rotation(q: math.Quat) ?math.Quat {
        const squared = lengthSquared(q) orelse return null;
        if (@abs(squared - 1) > unit_tolerance) return null;
        return scaled(q, squared);
    }

    /// The squared length, in f64 so lanes of 1e30 do not overflow; null for a
    /// lane that is not finite.
    fn lengthSquared(q: math.Quat) ?f64 {
        var sum: f64 = 0;
        inline for (0..4) |lane| {
            if (!std.math.isFinite(q[lane])) return null;
            const wide: f64 = q[lane];
            sum += wide * wide;
        }
        return sum;
    }

    fn scaled(q: math.Quat, squared: f64) math.Quat {
        const inverse = 1 / @sqrt(squared);
        var out: math.Quat = undefined;
        inline for (0..4) |lane| out[lane] = @floatCast(@as(f64, q[lane]) * inverse);
        return out;
    }
};

pub const PhysicsWorld = struct {
    allocator: std.mem.Allocator,
    backend: Backend,
    /// The project folder `configure` was given (owned; empty before), for
    /// what reads a project file beside the simulation (the kit's pieces).
    root: []const u8 = "",
    /// The world's `write_revision` when `sync` last ran: an entity born
    /// after it whose id still has a body is a new entity on a reused id.
    synced_revision: u64 = 0,

    pub const StateError = state_mod.Error || error{OutOfMemory};

    /// Exactly one of the two engines, chosen at creation and never changed:
    /// swapping engines mid-session would mean rebuilding every body from a
    /// different set of rules.
    pub const Backend = union(Engine) {
        three_d: if (has_jolt) *jolt_world.JoltWorld else noreturn,
        two_d: *box2d_world.Box2dWorld,
    };

    pub const InitError = error{ OutOfMemory, PhysicsInitFailed, InvalidPhysicsSettings };

    /// The 3D simulation. This is what a host with no project (a test, a
    /// scratch world) gets.
    pub fn create(allocator: std.mem.Allocator) InitError!*PhysicsWorld {
        return createWith(allocator, .three_d);
    }

    /// The simulation `project_dir`'s manifest asks for. A missing file, a
    /// missing key or a spelling neither engine answers to all mean 3D — a
    /// project should never fail to open over a physics preference — but an
    /// unknown spelling is logged, because it is a typo the author wants to see.
    pub fn createForProject(
        allocator: std.mem.Allocator,
        project_dir: []const u8,
    ) InitError!*PhysicsWorld {
        const manifest = readManifest(allocator, project_dir);
        defer if (manifest) |bytes| allocator.free(bytes);
        const choice = if (manifest) |bytes| engineFromManifest(allocator, bytes) else Engine.three_d;
        const matrix = if (manifest) |bytes| layers.fromManifest(allocator, bytes) else layers.Matrix.init();
        const self = try createWith(allocator, choice);
        self.configure(project_dir, matrix);
        const gravity = if (manifest) |bytes| gravityFromManifest(allocator, bytes) else @import("../project/physics_settings.zig").default_gravity;
        self.setGravity(math.vec3(gravity[0], gravity[1], gravity[2]));
        return self;
    }

    /// Prepare a replacement before saving an editor settings draft. The
    /// owner swaps this world only after the manifest write succeeds.
    pub fn createConfigured(allocator: std.mem.Allocator, project_dir: []const u8, settings: @import("../project/physics_settings.zig").Settings) InitError!*PhysicsWorld {
        try settings.validate();
        const matrix = try layers.fromSettings(settings.collision);
        const self = try createWith(allocator, if (settings.mode == .@"2d") .two_d else .three_d);
        self.configure(project_dir, matrix);
        self.setGravity(math.vec3(settings.gravity[0], settings.gravity[1], settings.gravity[2]));
        return self;
    }

    /// Tell the engine where the project is and what its collision layers are:
    /// the glTF a `mesh` collider loads, and the matrix both engines filter
    /// with. Idempotent, and safe to call on a world with bodies in it (the
    /// layers of existing bodies are re-read on the next `sync`).
    pub fn configure(self: *PhysicsWorld, project_dir: []const u8, matrix: layers.Matrix) void {
        switch (self.backend) {
            inline else => |backend| backend.configure(project_dir, matrix),
        }
        if (self.root.len != 0) self.allocator.free(self.root);
        self.root = self.allocator.dupe(u8, project_dir) catch "";
    }

    /// The project folder this world was configured with (empty for none).
    pub fn projectRoot(self: *const PhysicsWorld) []const u8 {
        return self.root;
    }

    /// **The simulation's state as bytes** (docs/PHYSICS.md → "Saving and
    /// restoring the simulation"), for a rollback or a state sync. In 3D it
    /// is Jolt's own state recorder — restored, the run re-simulates to the
    /// same floats; in 2D it is every body's transform and velocities, which
    /// re-simulates to the same places within the solver's tolerance. The
    /// caller frees it.
    pub fn saveState(self: *PhysicsWorld, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        return switch (self.backend) {
            inline else => |backend| backend.saveState(allocator),
        };
    }

    /// Back to a saved state. `StateMismatch` when the bytes were saved from
    /// a different body set (or the other engine): nothing is touched then.
    pub fn restoreState(self: *PhysicsWorld, bytes: []const u8) StateError!void {
        return switch (self.backend) {
            inline else => |backend| backend.restoreState(bytes),
        };
    }

    /// A file under `assets/` changed on disk (or its import sidecar did):
    /// forget the collision geometry built from it, so the next body that
    /// names it is built from the file as it is now. Bodies already in the
    /// simulation keep their shape until the next Stop rebuilds them. Only the
    /// 3D engine builds shapes from files; the 2D one has nothing to drop.
    pub fn invalidateAsset(self: *PhysicsWorld, path: []const u8) void {
        switch (self.backend) {
            .three_d => |backend| {
                backend.meshes.invalidate(path);
                backend.built_shapes.invalidate(backend.allocator, path);
            },
            .two_d => {},
        }
    }

    // ─── Streamed terrain chunks (docs/PROCGEN.md -> "Collision") ──────

    /// Make (or replace) the static mesh body `key` — a streamed chunk of a
    /// `Planet` or `TerrainVolume` — from triangles in the body's own space,
    /// placed at `position` with `rotation`; a raycast hit on it names
    /// `entity`. The 2D engine has no mesh bodies: `error.NotSupported`, and
    /// the caller says so once.
    pub fn setStaticMesh(self: *PhysicsWorld, key: u64, entity: Entity, positions: []const [3]f32, indices: []const u32, position: [3]f32, rotation: [4]f32) !void {
        switch (self.backend) {
            .three_d => |backend| try backend.setStaticMesh(key, entity, positions, indices, position, rotation),
            .two_d => return error.NotSupported,
        }
    }

    /// `setStaticMesh` from a shape made already, on whatever thread
    /// (`GroundMesh.build`); the body keeps a reference of its own.
    pub fn setGroundMesh(self: *PhysicsWorld, key: u64, entity: Entity, mesh: GroundMesh, position: [3]f32, rotation: [4]f32) !void {
        switch (self.backend) {
            .three_d => |backend| try backend.setGroundMesh(key, entity, mesh, position, rotation),
            .two_d => return error.NotSupported,
        }
    }

    /// Put the static mesh body `key` somewhere else, if there is one.
    pub fn moveStaticMesh(self: *PhysicsWorld, key: u64, position: [3]f32, rotation: [4]f32) void {
        switch (self.backend) {
            .three_d => |backend| backend.moveStaticMesh(key, position, rotation),
            .two_d => {},
        }
    }

    /// Have `hook` told where every query is about to look and that a step is
    /// about to begin, so ground it keeps back can stand there first; null for
    /// nobody. The 2D engine has no such ground and tells no one.
    pub fn setGroundHook(self: *PhysicsWorld, hook: ?GroundHook) void {
        switch (self.backend) {
            .three_d => |backend| backend.setGroundHook(hook),
            .two_d => {},
        }
    }

    /// Whether anything that moves may touch the box from `min` to `max`, with
    /// `margin` metres to spare, within the next `dt` seconds.
    pub fn movingNear(self: *PhysicsWorld, min: [3]f32, max: [3]f32, dt: f32, margin: f32) bool {
        return switch (self.backend) {
            .three_d => |backend| backend.movingNear(min, max, dt, margin),
            .two_d => false,
        };
    }

    /// Append to `out` where everything that moves by itself, asleep or not, may be
    /// over the next `dt` seconds (nothing in 2D).
    pub fn movingBoxes(self: *PhysicsWorld, allocator: std.mem.Allocator, dt: f32, out: *std.ArrayList(Box)) error{OutOfMemory}!void {
        switch (self.backend) {
            .three_d => |backend| try backend.movingBoxes(allocator, dt, out),
            .two_d => {},
        }
    }

    /// Wake whatever sleeps in the box from `min` to `max`: a static body it may
    /// have leant on is another one or gone.
    pub fn wakeIn(self: *PhysicsWorld, min: [3]f32, max: [3]f32) void {
        switch (self.backend) {
            .three_d => |backend| backend.wakeIn(min, max),
            .two_d => {},
        }
    }

    /// Drop the static mesh body `key`, if there is one.
    pub fn removeStaticMesh(self: *PhysicsWorld, key: u64) void {
        switch (self.backend) {
            .three_d => |backend| backend.removeStaticMesh(key),
            .two_d => {},
        }
    }

    /// How many static mesh bodies stand in the world (0 in 2D).
    pub fn staticMeshCount(self: *const PhysicsWorld) usize {
        return switch (self.backend) {
            .three_d => |backend| backend.staticMeshCount(),
            .two_d => 0,
        };
    }

    // ─── Height maps (docs/PHYSICS.md -> "Height maps") ─────────────────

    /// The collision shape of a height map at a size, for `setHeightField`:
    /// built once, on the calling thread, and kept by the caller, who destroys
    /// it before the last physics world goes.
    pub fn buildHeightField(self: *PhysicsWorld, map: *const height_map.HeightMap, scale: height_map.Scale, stretch: [3]f32) !*HeightField {
        switch (self.backend) {
            .three_d => return HeightField.build(self.allocator, map, scale, stretch, &.{}),
            .two_d => return error.NotSupported,
        }
    }

    /// Make (or replace) the ground of `entity`: the whole map, every sample,
    /// from this step on. A raycast hit on it names `entity`.
    pub fn setHeightField(self: *PhysicsWorld, entity: Entity, field: *const HeightField, position: [3]f32, rotation: [4]f32) !void {
        switch (self.backend) {
            .three_d => |backend| try backend.setHeightField(entity, field, position, rotation),
            .two_d => return error.NotSupported,
        }
    }

    /// Drop the ground of `entity`, if it has any.
    pub fn removeHeightField(self: *PhysicsWorld, entity: Entity) void {
        switch (self.backend) {
            .three_d => |backend| backend.removeHeightField(entity),
            .two_d => {},
        }
    }

    /// How many height maps are ground in this world (0 in 2D).
    pub fn heightFieldCount(self: *const PhysicsWorld) usize {
        return switch (self.backend) {
            .three_d => |backend| backend.heightFieldCount(),
            .two_d => 0,
        };
    }

    /// The layer matrix this world is filtering with.
    pub fn layerMatrix(self: *const PhysicsWorld) layers.Matrix {
        return switch (self.backend) {
            inline else => |backend| backend.layer_matrix,
        };
    }

    /// What a character is standing on, or null when the entity has no
    /// `CharacterBody` (docs/PHYSICS.md -> "What am I standing on").
    pub fn groundInfo(self: *const PhysicsWorld, entity: Entity) ?GroundInfo {
        return switch (self.backend) {
            inline else => |backend| backend.groundInfo(entity),
        };
    }

    /// What wall a character is pressing against, or null when the entity has no
    /// `CharacterBody`.
    pub fn wallInfo(self: *const PhysicsWorld, entity: Entity) ?WallInfo {
        return switch (self.backend) {
            inline else => |backend| backend.wallInfo(entity),
        };
    }

    /// **The last step's contact points**, copied into `out`; answers how
    /// many (the debug draw's `contacts` layer, docs/PHYSICS.md → "Seeing it:
    /// the debug draw"). Allocation-free in both engines. Jolt drops the
    /// contacts of a body that falls asleep; Box2D keeps them.
    pub fn contactPoints(self: *const PhysicsWorld, out: []ContactPoint) usize {
        return switch (self.backend) {
            inline else => |backend| backend.contactPoints(out),
        };
    }

    /// How many mesh or convex `ShapeSettings` this world has built from
    /// geometry so far (0 in 2D).
    pub fn shapeBuildCount(self: *const PhysicsWorld) u64 {
        return switch (self.backend) {
            .three_d => |backend| backend.built_shapes.builds,
            .two_d => 0,
        };
    }

    /// The triangles a `mesh` or `convex` collider naming `spec` is built
    /// from, loading the file the first time, or null when this world builds
    /// no shape from files (2D) or the file cannot be had — in which case the
    /// collider is its `size` as a box, exactly as the body is.
    pub fn meshGeometry(self: *PhysicsWorld, spec: []const u8) ?*const mesh_shapes.Geometry {
        return switch (self.backend) {
            .three_d => |backend| backend.meshes.get(spec),
            .two_d => null,
        };
    }

    /// The parsed grid of a `Tilemap.map`, from the same cache the tile
    /// colliders are built from.
    pub fn tileGrid(self: *PhysicsWorld, path: []const u8) ?*const tile_colliders.TileGrid {
        return switch (self.backend) {
            inline else => |backend| backend.tiles.get(path),
        };
    }

    /// The named engine, for tests and for hosts that already know.
    pub fn createWith(allocator: std.mem.Allocator, choice: Engine) InitError!*PhysicsWorld {
        const self = try allocator.create(PhysicsWorld);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .backend = switch (choice) {
                .three_d => if (comptime has_jolt) .{ .three_d = try jolt_world.JoltWorld.create(allocator) } else {
                    log.err("{s}", .{jolt_unavailable});
                    return error.PhysicsInitFailed;
                },
                .two_d => .{ .two_d = try box2d_world.Box2dWorld.create(allocator) },
            },
        };
        return self;
    }

    pub fn destroy(self: *PhysicsWorld) void {
        const allocator = self.allocator;
        switch (self.backend) {
            inline else => |backend| backend.destroy(),
        }
        if (self.root.len != 0) allocator.free(self.root);
        allocator.destroy(self);
    }

    /// Which engine this world runs, for tests, the status strip and docs.
    pub fn engine(self: *const PhysicsWorld) Engine {
        return self.backend;
    }

    // ─── The simulation, as `ops.Session.tickSystems` drives it ─────────

    /// Drop every body and queued event and make the engine's simulation new
    /// (Stop and every scene load): the next Play steps exactly like a fresh
    /// world's, which is what lets a recording of it replay in a second
    /// Session (docs/PHYSICS.md -> "A reset world is a fresh world").
    pub fn reset(self: *PhysicsWorld) void {
        switch (self.backend) {
            inline else => |backend| backend.reset(),
        }
    }

    /// Bring the simulation in line with the ECS. A body or a character whose
    /// id was destroyed and handed out again since the last sync is dropped
    /// first (its joints, vehicle and contacts with it), so the new entity on
    /// that id gets a body of its own where its `Transform` says, at rest,
    /// never the old one's place and speed (docs/PHYSICS.md -> "Where physics
    /// runs in a frame").
    pub fn sync(self: *PhysicsWorld, world: *World) void {
        const now = world.write_revision;
        switch (self.backend) {
            inline else => |backend| {
                backend.forgetReborn(world, self.synced_revision);
                backend.sync(world);
            },
        }
        self.synced_revision = now;
    }

    /// Advance the simulation by `dt` seconds.
    pub fn step(self: *PhysicsWorld, dt: f32) void {
        switch (self.backend) {
            inline else => |backend| backend.step(dt),
        }
    }

    /// Copy simulated transforms back onto entities.
    pub fn writeBack(self: *PhysicsWorld, world: *World) void {
        switch (self.backend) {
            inline else => |backend| backend.writeBack(world),
        }
    }

    /// Collisions from the last `step`, oldest first.
    pub fn events(self: *const PhysicsWorld) []const CollisionEvent {
        return switch (self.backend) {
            inline else => |backend| backend.events(),
        };
    }

    /// Live rigid bodies (characters are counted by `characterCount`).
    pub fn bodyCount(self: *const PhysicsWorld) usize {
        return switch (self.backend) {
            inline else => |backend| backend.bodyCount(),
        };
    }

    /// True when the entity currently has a simulated body.
    pub fn hasBody(self: *const PhysicsWorld, entity: Entity) bool {
        return switch (self.backend) {
            inline else => |backend| backend.hasBody(entity),
        };
    }

    /// Live characters.
    pub fn characterCount(self: *const PhysicsWorld) usize {
        return switch (self.backend) {
            inline else => |backend| backend.characterCount(),
        };
    }

    /// True when the entity currently has a character.
    pub fn hasCharacter(self: *const PhysicsWorld, entity: Entity) bool {
        return switch (self.backend) {
            inline else => |backend| backend.hasCharacter(entity),
        };
    }

    /// World gravity in m/s². One that is not finite, or past `input_limit`,
    /// is ignored.
    pub fn setGravity(self: *PhysicsWorld, gravity: math.Vec) void {
        if (!door.sane(gravity)) return;
        switch (self.backend) {
            inline else => |backend| backend.setGravity(gravity),
        }
    }

    /// Current world gravity in m/s².
    pub fn getGravity(self: *const PhysicsWorld) math.Vec {
        return switch (self.backend) {
            inline else => |backend| backend.getGravity(),
        };
    }

    // ─── What `zigame.physics.*` calls ──────────────────────────────────
    //
    // Each call passes its numbers through `door` first (docs/PHYSICS.md ->
    // "Hostile numbers"): a refused call answers what it answers for an
    // entity with no body — false, null, no hits — and the engine never sees it.

    /// Add a continuous force in newtons for the next step.
    pub fn applyForce(self: *PhysicsWorld, entity: Entity, force: math.Vec) bool {
        if (!door.sane(force)) return false;
        return switch (self.backend) {
            inline else => |backend| backend.applyForce(entity, force),
        };
    }

    /// Add a force in newtons at a world-space point.
    pub fn applyForceAtPoint(self: *PhysicsWorld, entity: Entity, force: math.Vec, point: math.Vec) bool {
        if (!door.sane(force) or !door.sane(point)) return false;
        return switch (self.backend) {
            inline else => |backend| backend.applyForceAtPoint(entity, force, point),
        };
    }

    /// Add an instantaneous impulse in newton-seconds.
    pub fn applyImpulse(self: *PhysicsWorld, entity: Entity, impulse: math.Vec) bool {
        if (!door.sane(impulse)) return false;
        return switch (self.backend) {
            inline else => |backend| backend.applyImpulse(entity, impulse),
        };
    }

    /// Add an instantaneous impulse in newton-seconds at a world-space point.
    pub fn applyImpulseAtPoint(self: *PhysicsWorld, entity: Entity, impulse: math.Vec, point: math.Vec) bool {
        if (!door.sane(impulse) or !door.sane(point)) return false;
        return switch (self.backend) {
            inline else => |backend| backend.applyImpulseAtPoint(entity, impulse, point),
        };
    }

    /// Add a continuous torque in newton-metres for the next step.
    pub fn applyTorque(self: *PhysicsWorld, entity: Entity, torque: math.Vec) bool {
        if (!door.sane(torque)) return false;
        return switch (self.backend) {
            inline else => |backend| backend.applyTorque(entity, torque),
        };
    }

    /// Add an instantaneous angular impulse in newton-metre-seconds.
    pub fn applyAngularImpulse(self: *PhysicsWorld, entity: Entity, impulse: math.Vec) bool {
        if (!door.sane(impulse)) return false;
        return switch (self.backend) {
            inline else => |backend| backend.applyAngularImpulse(entity, impulse),
        };
    }

    /// Set angular velocity in rad/s.
    pub fn setAngularVelocity(self: *PhysicsWorld, entity: Entity, velocity: math.Vec) bool {
        if (!door.sane(velocity)) return false;
        return switch (self.backend) {
            inline else => |backend| backend.setAngularVelocity(entity, velocity),
        };
    }

    /// Angular velocity in rad/s, or null when the entity has no dynamic body.
    pub fn getAngularVelocity(self: *PhysicsWorld, entity: Entity) ?math.Vec {
        return switch (self.backend) {
            inline else => |backend| backend.getAngularVelocity(entity),
        };
    }

    /// Immediately move a simulated body or character to `position` (and
    /// optional `rotation`). False, and nothing moves, for a rotation that is
    /// not a unit quaternion (`door.rotation`); one within rounding of unit
    /// length reaches the engine normalized.
    pub fn teleport(self: *PhysicsWorld, entity: Entity, position: math.Vec, rotation: ?math.Quat) bool {
        if (!door.sane(position)) return false;
        const unit: ?math.Quat = if (rotation) |quat| door.rotation(quat) orelse return false else null;
        return switch (self.backend) {
            inline else => |backend| backend.teleport(entity, position, unit),
        };
    }

    /// Set linear velocity in m/s.
    pub fn setVelocity(self: *PhysicsWorld, entity: Entity, velocity: math.Vec) bool {
        if (!door.sane(velocity)) return false;
        return switch (self.backend) {
            inline else => |backend| backend.setVelocity(entity, velocity),
        };
    }

    /// **Move a dynamic body by `delta` metres**, keeping its rotation and its
    /// velocity: a correction, never a push (how a state-sync client pays in
    /// the difference between its prediction and the host's word —
    /// docs/NETWORKING.md -> "State sync"). False when the entity has no
    /// dynamic body. A velocity nudge would do it only on ice: friction takes
    /// part of it during the step and the doll is left moving wrong.
    pub fn shiftBody(self: *PhysicsWorld, entity: Entity, delta: math.Vec) bool {
        if (!door.sane(delta)) return false;
        return switch (self.backend) {
            inline else => |backend| backend.shiftBody(entity, delta),
        };
    }

    /// Linear velocity in m/s, or null when nothing moving answers to `entity`.
    pub fn getVelocity(self: *PhysicsWorld, entity: Entity) ?math.Vec {
        return switch (self.backend) {
            inline else => |backend| backend.getVelocity(entity),
        };
    }

    /// Cast a ray and return the closest solid hit (skips triggers by default).
    pub fn raycast(
        self: *PhysicsWorld,
        origin: math.Vec,
        direction: math.Vec,
        max_distance: f32,
    ) ?RaycastHit {
        if (!door.sane(origin) or !door.sane(direction)) return null;
        const distance = door.length(max_distance) orelse return null;
        return switch (self.backend) {
            inline else => |backend| backend.raycast(origin, direction, distance),
        };
    }

    /// Cast a ray with explicit layer/trigger/character/ignore filtering.
    pub fn raycastFiltered(
        self: *PhysicsWorld,
        origin: math.Vec,
        direction: math.Vec,
        max_distance: f32,
        filter: QueryFilter,
    ) ?RaycastHit {
        if (!door.sane(origin) or !door.sane(direction)) return null;
        const distance = door.length(max_distance) orelse return null;
        return switch (self.backend) {
            inline else => |backend| backend.raycastFiltered(origin, direction, distance, filter),
        };
    }

    /// Cast a ray and collect up to `out.len` hits sorted closest-first.
    pub fn raycastAll(
        self: *PhysicsWorld,
        origin: math.Vec,
        direction: math.Vec,
        max_distance: f32,
        filter: QueryFilter,
        out: []RaycastHit,
    ) usize {
        if (!door.sane(origin) or !door.sane(direction)) return 0;
        const distance = door.length(max_distance) orelse return 0;
        return switch (self.backend) {
            inline else => |backend| backend.raycastAll(origin, direction, distance, filter, out),
        };
    }

    /// Sweep a sphere of `radius` along `direction` up to `max_distance`.
    pub fn sphereCast(
        self: *PhysicsWorld,
        origin: math.Vec,
        radius: f32,
        direction: math.Vec,
        max_distance: f32,
        filter: QueryFilter,
    ) ?RaycastHit {
        if (!door.sane(origin) or !door.sane(direction)) return null;
        const size = door.length(radius) orelse return null;
        const distance = door.length(max_distance) orelse return null;
        return switch (self.backend) {
            inline else => |backend| backend.sphereCast(origin, size, direction, distance, filter),
        };
    }

    /// Collect all unique entities overlapping a sphere, sorted by entity id.
    pub fn overlapSphere(
        self: *PhysicsWorld,
        center: math.Vec,
        radius: f32,
        filter: QueryFilter,
        out: []Entity,
    ) usize {
        if (!door.sane(center)) return 0;
        const size = door.length(radius) orelse return 0;
        return switch (self.backend) {
            inline else => |backend| backend.overlapSphere(center, size, filter, out),
        };
    }

    /// Collect all unique entities overlapping an oriented box, sorted by entity id.
    pub fn overlapBox(
        self: *PhysicsWorld,
        center: math.Vec,
        half_extents: math.Vec,
        rotation: math.Quat,
        filter: QueryFilter,
        out: []Entity,
    ) usize {
        if (!door.sane(center)) return 0;
        const half = door.halfExtents(half_extents) orelse return 0;
        const unit = door.orientation(rotation) orelse return 0;
        return switch (self.backend) {
            inline else => |backend| backend.overlapBox(center, half, unit, filter, out),
        };
    }

    /// Whether anything solid stands on the line from `from` to `to`, other
    /// than `first`, `second` and sensors: what audio occlusion asks
    /// (docs/AUDIO.md -> "Occlusion"). 2D looks in the XY plane.
    pub fn lineBlocked(self: *PhysicsWorld, from: math.Vec, to: math.Vec, first: Entity, second: Entity) bool {
        if (!door.sane(from) or !door.sane(to)) return false;
        return switch (self.backend) {
            inline else => |backend| backend.lineBlocked(from, to, first, second),
        };
    }

    /// **The first static wall on the line from `from` to `to`**, as the
    /// share of the way along it (0 … 1), or null when nothing stands there:
    /// what `FollowCamera.pull_in` moves the camera in front of
    /// (docs/PHYSICS.md → "Queries"). Only static, solid bodies count — a
    /// trigger, a character's probe and anything that moves never do — and
    /// `options` passes through the entities it names and every body thinner
    /// than its `min_width` (of what grows on a terrain, every thing that is).
    /// 2D answers null: Box2D's plane has no camera line to stand in.
    pub fn castStatic(self: *PhysicsWorld, from: math.Vec, to: math.Vec, options: StaticCast) ?f32 {
        if (!door.sane(from) or !door.sane(to)) return null;
        return switch (self.backend) {
            inline else => |backend| backend.castStatic(from, to, options),
        };
    }

    /// Cast a ray against the world and never a character — what a
    /// character's own probes see (foot IK's ground cast starts inside the
    /// capsule of the character it belongs to).
    pub fn raycastWorld(
        self: *PhysicsWorld,
        origin: math.Vec,
        direction: math.Vec,
        max_distance: f32,
    ) ?RaycastHit {
        if (!door.sane(origin) or !door.sane(direction)) return null;
        const distance = door.length(max_distance) orelse return null;
        return switch (self.backend) {
            inline else => |backend| backend.raycastWorld(origin, direction, distance),
        };
    }

    /// Ask a character to move horizontally at `velocity` m/s.
    pub fn move(self: *PhysicsWorld, entity: Entity, velocity: math.Vec) bool {
        if (!door.sane(velocity)) return false;
        return switch (self.backend) {
            inline else => |backend| backend.move(entity, velocity),
        };
    }

    /// Leave the ground at `speed` m/s on the next step.
    pub fn jump(self: *PhysicsWorld, entity: Entity, speed: f32) bool {
        if (!door.saneScalar(speed)) return false;
        return switch (self.backend) {
            inline else => |backend| backend.jump(entity, speed),
        };
    }

    /// Whether the character is standing on walkable ground.
    pub fn isGrounded(self: *const PhysicsWorld, entity: Entity) ?bool {
        return switch (self.backend) {
            inline else => |backend| backend.isGrounded(entity),
        };
    }

    /// True while the two entities are touching.
    pub fn overlaps(self: *const PhysicsWorld, first: Entity, second: Entity) bool {
        return switch (self.backend) {
            inline else => |backend| backend.overlaps(first, second),
        };
    }
};

/// Read `<project_dir>/project.json`, or null when there is not one to read.
///
/// This low-level reader also supports minimal backend fixtures. Normal project
/// opening validates the typed manifest first. Here a read failure answers null
/// and the caller gets 3D, default gravity and the default layer matrix.
fn readManifest(allocator: std.mem.Allocator, project_dir: []const u8) ?[]u8 {
    const path = std.fs.path.join(allocator, &.{ project_dir, "project.json" }) catch return null;
    defer allocator.free(path);
    return std.Io.Dir.cwd().readFileAlloc(
        blocking_io.io(),
        path,
        allocator,
        .limited(max_manifest_bytes),
    ) catch null;
}

/// The engine `project_dir`'s manifest asks for (tests read it directly).
pub fn engineFor(allocator: std.mem.Allocator, project_dir: []const u8) Engine {
    const bytes = readManifest(allocator, project_dir) orelse return .three_d;
    defer allocator.free(bytes);
    return engineFromManifest(allocator, bytes);
}

/// The engine a manifest's JSON names. Split out so it can be tested without a
/// project on disk.
pub fn engineFromManifest(allocator: std.mem.Allocator, json: []const u8) Engine {
    const parsed = std.json.parseFromSlice(PhysicsKey, allocator, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return .three_d;
    defer parsed.deinit();
    const name = parsed.value.physics orelse return .three_d;
    return Engine.parse(name) orelse {
        log.warn("project.json: unknown \"physics\": \"{s}\" (expected \"3d\" or \"2d\"); running 3D", .{name});
        return .three_d;
    };
}

/// The single key this file cares about. Everything else in the manifest is the
/// project layer's business.
const PhysicsKey = struct { physics: ?[]const u8 = null };

fn gravityFromManifest(allocator: std.mem.Allocator, json: []const u8) [3]f32 {
    const fallback = @import("../project/physics_settings.zig").default_gravity;
    const GravityKey = struct { gravity: ?[3]f32 = null };
    const parsed = std.json.parseFromSlice(GravityKey, allocator, json, .{ .ignore_unknown_fields = true }) catch return fallback;
    defer parsed.deinit();
    const gravity = parsed.value.gravity orelse return fallback;
    for (gravity) |value| if (!std.math.isFinite(value)) return fallback;
    return gravity;
}

const blocking_io = @import("../util/blocking_io.zig");

test {
    std.testing.refAllDecls(@This());
}
