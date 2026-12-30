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
const components = @import("../components/mod.zig");
const body_plan = @import("body_plan.zig");
const types = @import("types.zig");
const jolt_world = @import("jolt_world.zig");
const jolt_trial = @import("jolt_trial.zig");
const box2d_world = @import("box2d_world.zig");
const box2d_trial = @import("box2d_trial.zig");
const layers = @import("layers.zig");
const mesh_shapes = @import("mesh_shapes.zig");
const jolt_height_field = @import("jolt_height_field.zig");
const jolt_ground_mesh = @import("jolt_ground_mesh.zig");
const jolt_growth = @import("jolt_growth.zig");
const growth = @import("growth.zig");
const ground_border = @import("ground_border.zig");
const ground_question = @import("ground_question.zig");
const Hold = @import("jolt_hold.zig").Hold;
const state_block = @import("../util/state_block.zig");
const StateBlock = state_block.StateBlock;
const height_map = @import("../terrain/height_map.zig");
const Opening = @import("../terrain/opening.zig").Opening;
const tile_colliders = @import("tile_colliders.zig");
const TilePatch = @import("../assets/tilemap.zig").TilePatch;
const state_mod = @import("state.zig");

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const log = @import("../util/log.zig").scoped(.physics);

pub const CollisionEvent = types.CollisionEvent;
pub const ContactPoint = types.ContactPoint;
pub const max_contact_points = types.max_contact_points;
pub const RaycastHit = types.RaycastHit;
pub const BodyBox = types.BodyBox;
pub const QueryFilter = types.QueryFilter;
pub const StaticCast = types.StaticCast;
pub const GroundInfo = types.GroundInfo;
pub const WallInfo = types.WallInfo;
pub const Motion = types.Motion;
pub const Push = types.Push;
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

    pub fn castRay(_: GroundMesh, _: [3]f32, _: [4]f32, _: [3]f32, _: [3]f32, _: f32, _: f32) ?ground_question.MeshHit {
        return null;
    }

    pub fn castRayAll(_: GroundMesh, _: [3]f32, _: [4]f32, _: [3]f32, _: [3]f32, _: []ground_question.MeshHit) usize {
        return 0;
    }

    pub fn castBall(_: GroundMesh, _: [3]f32, _: [4]f32, _: [3]f32, _: f32, _: [3]f32, _: f32) ?ground_question.MeshHit {
        return null;
    }

    pub fn touches(_: GroundMesh, _: [3]f32, _: [4]f32, _: [3]f32, _: f32, _: ?ground_question.TurnedBox) bool {
        return false;
    }
};
/// The shapes what grows is made of (docs/PHYSICS.md -> "What grows, solid"). A
/// build without Jolt has none to make.
pub const GrowthForms = if (has_jolt) jolt_growth.Forms else struct {
    pub fn init(_: std.mem.Allocator) error{ OutOfMemory, GrowthFailed }!GrowthForms {
        return error.GrowthFailed;
    }

    pub fn deinit(_: *GrowthForms) void {}

    pub fn hold(_: *GrowthForms, _: *const growth.Model) error{OutOfMemory}!bool {
        return false;
    }

    pub fn has(_: *const GrowthForms, _: *const growth.Model) bool {
        return false;
    }

    pub fn build(_: *const GrowthForms, _: []const growth.Thing) error{GrowthFailed}!GroundMesh {
        return error.GrowthFailed;
    }
};
pub const GroundHook = types.GroundHook;
pub const Question = ground_question.Question;
pub const Piece = ground_question.Piece;
pub const Mover = types.Mover;
pub const Held = types.Held;
pub const Sweep = types.Sweep;
pub const Box = types.Box;

/// The most memory a world that can go back may have: what a save copies is
/// the part of it in use.
pub const rewind_capacity = state_block.default_capacity;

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
    /// The scene's clock (`Session.elapsed`), handed over before each `sync`: the
    /// waves a body floats on are where it says.
    scene_time: f32 = 0,
    /// **Told before a call below changes how a body or a character moves**
    /// (a velocity, an impulse, a jump, a teleport), for whoever may have to
    /// put it back (`ops/action_undo.zig`), and handed the pushes for the next
    /// step: no engine says what it was given, so one that may not count waits
    /// with them. Null: nobody.
    watch: ?Watch = null,
    /// Set by `startRewinding`: the memory this world goes back in.
    rewind: ?*Rewind = null,

    pub const Watch = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque, simulation: *PhysicsWorld, entity: Entity) void,
        /// False: it is not kept, and the body has it at once.
        hold: *const fn (ctx: *anyopaque, push: types.Push) bool,
    };

    fn note(self: *PhysicsWorld, entity: Entity) void {
        if (self.watch) |watch| watch.call(watch.ctx, self, entity);
    }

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
        switch (self.use()) {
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
        return switch (self.use()) {
            inline else => |backend| backend.saveState(allocator),
        };
    }

    /// Back to a saved state. `StateMismatch` when the bytes were saved from
    /// a different body set (or the other engine): nothing is touched then.
    pub fn restoreState(self: *PhysicsWorld, bytes: []const u8) StateError!void {
        return switch (self.use()) {
            inline else => |backend| backend.restoreState(bytes),
        };
    }

    // ─── A trial (docs/PHYSICS.md → "A trial") ──────────────────────────

    /// **From here a break and a dig can be taken back**: until `keepTrial`
    /// or `undoTrial` no body is destroyed, what goes is set aside. Between a
    /// `saveState` and the `restoreState` that may follow. A `sync` or a
    /// `reset` ends the trial, and so does a simulation with no place left for
    /// one more body: what it changed stands then.
    pub fn beginTrial(self: *PhysicsWorld) void {
        switch (self.use()) {
            .three_d => |backend| jolt_trial.begin(backend),
            .two_d => |backend| box2d_trial.begin(backend),
        }
    }

    /// What the trial changed stands. Nothing without one.
    pub fn keepTrial(self: *PhysicsWorld) void {
        switch (self.use()) {
            .three_d => |backend| jolt_trial.keep(backend),
            .two_d => |backend| box2d_trial.keep(backend),
        }
    }

    /// The bodies are the ones there were when the trial began, so that
    /// `restoreState` fits them again. False, and they are not, when it has
    /// ended before.
    pub fn undoTrial(self: *PhysicsWorld) bool {
        return switch (self.use()) {
            .three_d => |backend| jolt_trial.undo(backend),
            .two_d => |backend| box2d_trial.undo(backend),
        };
    }

    /// **`broken` came apart into `pieces`** (`destruction.shatter`): they have
    /// bodies from here on, and it has none. In a trial those are the only
    /// bodies touched; in a game it is a whole `sync`.
    pub fn exchange(self: *PhysicsWorld, world: *World, broken: Entity, pieces: []const Entity) error{OutOfMemory}!void {
        switch (self.use()) {
            .three_d => |backend| {
                jolt_trial.makeRoom(backend, pieces.len);
                if (backend.trial != null) return jolt_trial.exchange(backend, world, broken, pieces);
            },
            .two_d => |backend| if (backend.trial != null) return box2d_trial.exchange(backend, world, broken, pieces),
        }
        self.sync(world);
    }

    /// A file under `assets/` changed on disk (or its import sidecar did):
    /// forget the collision geometry built from it, so the next body that
    /// names it is built from the file as it is now. Bodies already in the
    /// simulation keep their shape until the next Stop rebuilds them. Only the
    /// 3D engine builds shapes from files; the 2D one has nothing to drop.
    pub fn invalidateAsset(self: *PhysicsWorld, path: []const u8) void {
        switch (self.use()) {
            .three_d => |backend| {
                backend.meshes.invalidate(path);
                backend.built_shapes.invalidate(backend.meshes.allocator, path);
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
        switch (self.use()) {
            .three_d => |backend| try backend.setStaticMesh(key, entity, positions, indices, position, rotation),
            .two_d => return error.NotSupported,
        }
    }

    /// `setStaticMesh` from a shape made already, on whatever thread
    /// (`GroundMesh.build`); the body keeps a reference of its own.
    pub fn setGroundMesh(self: *PhysicsWorld, key: u64, entity: Entity, mesh: GroundMesh, position: [3]f32, rotation: [4]f32) !void {
        switch (self.use()) {
            .three_d => |backend| try backend.setGroundMesh(key, entity, mesh, position, rotation),
            .two_d => return error.NotSupported,
        }
    }

    /// Put the static mesh body `key` somewhere else, if there is one.
    pub fn moveStaticMesh(self: *PhysicsWorld, key: u64, position: [3]f32, rotation: [4]f32) void {
        switch (self.use()) {
            .three_d => |backend| backend.moveStaticMesh(key, position, rotation),
            .two_d => {},
        }
    }

    /// Have `hook` keep the ground that stands only under what moves: it stands it up
    /// before a step, and answers every query about it; null for nobody. The 2D engine
    /// has no such ground and tells no one.
    pub fn setGroundHook(self: *PhysicsWorld, hook: ?GroundHook) void {
        switch (self.use()) {
            .three_d => |backend| backend.setGroundHook(hook),
            .two_d => {},
        }
    }

    /// Whether anything that moves may touch the box from `min` to `max`, with
    /// `margin` metres to spare, within the next `dt` seconds.
    pub fn movingNear(self: *PhysicsWorld, min: [3]f32, max: [3]f32, dt: f32, margin: f32) bool {
        return switch (self.use()) {
            .three_d => |backend| backend.movingNear(min, max, dt, margin),
            .two_d => false,
        };
    }

    /// Everything that is awake and moves, for the step of `dt` seconds that is about to
    /// begin: the characters in the order of their entities, then the bodies in that of
    /// their numbers, what is driven among them (nothing in 2D).
    pub fn movers(self: *PhysicsWorld, allocator: std.mem.Allocator, dt: f32, out: *std.ArrayList(Mover)) error{OutOfMemory}!void {
        out.clearRetainingCapacity();
        switch (self.use()) {
            .three_d => |backend| try backend.movers(allocator, dt, out),
            .two_d => {},
        }
    }

    /// Append to `out` where everything that moves by itself, asleep or not, may be
    /// over the next `dt` seconds (nothing in 2D).
    pub fn movingBoxes(self: *PhysicsWorld, allocator: std.mem.Allocator, dt: f32, out: *std.ArrayList(Box)) error{OutOfMemory}!void {
        switch (self.use()) {
            .three_d => |backend| try backend.movingBoxes(allocator, dt, out),
            .two_d => {},
        }
    }

    /// Wake whatever sleeps in the box from `min` to `max`: a static body it may
    /// have leant on is another one or gone.
    pub fn wakeIn(self: *PhysicsWorld, min: [3]f32, max: [3]f32) void {
        switch (self.use()) {
            .three_d => |backend| backend.wakeIn(min, max),
            .two_d => {},
        }
    }

    /// Drop the static mesh body `key`, if there is one.
    pub fn removeStaticMesh(self: *PhysicsWorld, key: u64) void {
        switch (self.use()) {
            .three_d => |backend| backend.removeStaticMesh(key),
            .two_d => {},
        }
    }

    /// How many static mesh bodies stand in the world (0 in 2D).
    pub fn staticMeshCount(self: *const PhysicsWorld) usize {
        return switch (self.use()) {
            .three_d => |backend| backend.staticMeshCount(),
            .two_d => 0,
        };
    }

    // ─── Height maps (docs/PHYSICS.md -> "Height maps") ─────────────────

    /// The collision shape of a height map at a size, for `setHeightField`:
    /// built once, on the calling thread, and kept by the caller, who destroys
    /// it before the last physics world goes.
    pub fn buildHeightField(self: *PhysicsWorld, map: *const height_map.HeightMap, scale: height_map.Scale, stretch: [3]f32) !*HeightField {
        switch (self.use()) {
            .three_d => return HeightField.build(self.allocator, map, scale, stretch, &.{}),
            .two_d => return error.NotSupported,
        }
    }

    /// Make (or replace) the ground of `entity`: the whole map, every sample,
    /// from this step on. A raycast hit on it names `entity`.
    pub fn setHeightField(self: *PhysicsWorld, entity: Entity, field: *const HeightField, position: [3]f32, rotation: [4]f32) !void {
        switch (self.use()) {
            .three_d => |backend| try backend.setHeightField(entity, field, position, rotation),
            .two_d => return error.NotSupported,
        }
    }

    /// Drop the ground of `entity`, if it has any.
    pub fn removeHeightField(self: *PhysicsWorld, entity: Entity) void {
        switch (self.use()) {
            .three_d => |backend| backend.removeHeightField(entity),
            .two_d => {},
        }
    }

    /// How many height maps are ground in this world (0 in 2D).
    pub fn heightFieldCount(self: *const PhysicsWorld) usize {
        return switch (self.use()) {
            .three_d => |backend| backend.heightFieldCount(),
            .two_d => 0,
        };
    }

    /// The layer matrix this world is filtering with.
    pub fn layerMatrix(self: *const PhysicsWorld) layers.Matrix {
        return switch (self.use()) {
            inline else => |backend| backend.layer_matrix,
        };
    }

    /// What a character is standing on, or null when the entity has no
    /// `CharacterBody` (docs/PHYSICS.md -> "What am I standing on").
    pub fn groundInfo(self: *const PhysicsWorld, entity: Entity) ?GroundInfo {
        return switch (self.use()) {
            inline else => |backend| backend.groundInfo(entity),
        };
    }

    /// What wall a character is pressing against, or null when the entity has no
    /// `CharacterBody`.
    pub fn wallInfo(self: *const PhysicsWorld, entity: Entity) ?WallInfo {
        return switch (self.use()) {
            inline else => |backend| backend.wallInfo(entity),
        };
    }

    /// **The last step's contact points**, copied into `out`; answers how
    /// many (the debug draw's `contacts` layer, docs/PHYSICS.md → "Seeing it:
    /// the debug draw"). Allocation-free in both engines. Jolt drops the
    /// contacts of a body that falls asleep; Box2D keeps them.
    pub fn contactPoints(self: *const PhysicsWorld, out: []ContactPoint) usize {
        return switch (self.use()) {
            inline else => |backend| backend.contactPoints(out),
        };
    }

    /// How many mesh or convex `ShapeSettings` this world has built from
    /// geometry so far (0 in 2D).
    pub fn shapeBuildCount(self: *const PhysicsWorld) u64 {
        return switch (self.use()) {
            .three_d => |backend| backend.built_shapes.builds,
            .two_d => 0,
        };
    }

    /// The triangles a `mesh` or `convex` collider naming `spec` is built
    /// from, loading the file the first time, or null when this world builds
    /// no shape from files (2D) or the file cannot be had — in which case the
    /// collider is its `size` as a box, exactly as the body is.
    pub fn meshGeometry(self: *PhysicsWorld, spec: []const u8) ?*const mesh_shapes.Geometry {
        return switch (self.use()) {
            .three_d => |backend| backend.meshes.get(spec),
            .two_d => null,
        };
    }

    /// The parsed grid of a `Tilemap.map`, from the same cache the tile
    /// colliders are built from.
    pub fn tileGrid(self: *PhysicsWorld, path: []const u8) ?*const tile_colliders.TileGrid {
        return switch (self.use()) {
            inline else => |backend| backend.tiles.get(path),
        };
    }

    /// The solid cells of a tile map as the boxes its body is made of, in the
    /// entity's own space, written into `out`. Answers how many.
    pub fn tileBoxes(self: *PhysicsWorld, map: tile_colliders.Tilemap, patch: ?*const TilePatch, out: []tile_colliders.Box) usize {
        return switch (self.use()) {
            inline else => |backend| tile_colliders.boxesOfPatched(&backend.tiles, self.allocator, map, patch, out),
        };
    }

    /// The named engine, for tests and for hosts that already know.
    pub fn createWith(allocator: std.mem.Allocator, choice: Engine) InitError!*PhysicsWorld {
        // The last call may have been into a world that can go back.
        if (comptime has_jolt) jolt_world.enterMemory(null);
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
        if (self.rewind) |rewind| self.destroyRewinding(rewind) else switch (self.use()) {
            inline else => |backend| backend.destroy(),
        }
        if (self.root.len != 0) allocator.free(self.root);
        allocator.destroy(self);
    }

    /// The engine, for a call into it: from here to the next one, what Jolt
    /// allocates is this world's.
    inline fn use(self: *const PhysicsWorld) Backend {
        if (comptime has_jolt) jolt_world.enterMemory(if (self.rewind) |rewind| &rewind.hook else null);
        return self.backend;
    }

    // ─── Going back (docs/PHYSICS.md → "Going back a few ticks") ────────

    /// What a world that can go back has beside its engine. All of it outlives
    /// a `goBack`.
    const Rewind = struct {
        /// Which world this is: a moment of another one is none of its.
        number: u64,
        /// Something stands in it, or did since it was new.
        touched: bool = false,
        /// The match is over: an ordinary world again from the next `reset` on.
        over: bool = false,
        /// The Jolt world whole, or the 2D world's tables.
        block: *StateBlock,
        hook: if (has_jolt) jolt_world.MemoryHook else void = undefined,
        hold: if (has_jolt) Hold else void,
        /// Buffers of saves that are done with (2D).
        images: std.ArrayList([]u8) = .empty,
    };

    /// **A world as it was**, whole: every body, joint, character, vehicle and
    /// contact, bit for bit. Give it back with `forget`.
    pub const Moment = struct {
        of: u64,
        gravity: math.Vec,
        /// Null while nothing has stood in the world yet: a scene without
        /// physics copies nothing.
        memory: ?state_block.Save = null,
        /// 2D: Box2D's own copy of its world.
        image: []u8 = &.{},
        image_len: usize = 0,
        /// 3D: what the bodies of the ground that comes and goes stand on in it
        /// (`Hold.keepPiece`).
        pieces: if (has_jolt) []const *jolt_world.Shape else void = if (has_jolt) &.{} else {},

        /// Bytes it holds.
        pub fn bytes(self: *const Moment) usize {
            const saved = self.memory orelse return 0;
            return saved.len + self.image_len;
        }
    };

    /// The number the next world that can go back gets. (A browser has no
    /// atomic of 64 bits.)
    var next_number: std.atomic.Value(usize) = .init(1);

    /// **Make this a world that can go back**, empty as `reset` leaves it: the
    /// next `sync` makes its bodies, at rest where they stand. It steps to the
    /// same floats as any other; what changes is where its memory comes from.
    /// It stays one until `stopRewinding`.
    pub fn startRewinding(self: *PhysicsWorld) InitError!void {
        return self.startRewindingIn(rewind_capacity);
    }

    /// `startRewinding` with `capacity` bytes for the whole of it.
    pub fn startRewindingIn(self: *PhysicsWorld, capacity: usize) InitError!void {
        if (self.rewind) |rewind| {
            if (!rewind.over) return self.reset();
            try self.becomeOrdinary(rewind);
        }
        const allocator = self.allocator;
        const rewind = try allocator.create(Rewind);
        errdefer allocator.destroy(rewind);
        rewind.* = .{
            .number = next_number.fetchAdd(1, .monotonic),
            .block = try StateBlock.create(allocator, capacity),
            .hold = if (has_jolt) .{ .allocator = allocator } else {},
        };
        errdefer rewind.block.destroy();
        switch (self.use()) {
            .three_d => |old| if (comptime has_jolt) {
                try jolt_world.warmUp();
                try rewind.hold.shapes.ensureUnusedCapacity(allocator, old.built_shapes.entries.count());
                rewind.hook = jolt_world.memoryHook(rewind.block);
                jolt_world.enterMemory(&rewind.hook);
                defer jolt_world.enterMemory(null);
                const fresh = try jolt_world.JoltWorld.createIn(rewind.block.allocator(), allocator);
                jolt_world.enterMemory(null);
                fresh.takeOver(old);
                fresh.built_shapes.holdWith(&rewind.hold);
                old.destroy();
                self.backend = .{ .three_d = fresh };
            },
            .two_d => |old| {
                const fresh = try box2d_world.Box2dWorld.createIn(rewind.block.allocator(), allocator);
                errdefer fresh.destroy();
                try fresh.startRewinding();
                fresh.takeOver(old);
                old.destroy();
                self.backend = .{ .two_d = fresh };
            },
        }
        self.rewind = rewind;
    }

    /// **Nobody goes back any more**: the match is over and its moments are
    /// forgotten, and nothing is kept in `memory` now. What moves goes on as it
    /// was. A shape made from here on goes with its body, and the next `reset`
    /// (at once, when nothing stands here) gives the memory back.
    pub fn stopRewinding(self: *PhysicsWorld) void {
        const rewind = self.rewind orelse return;
        rewind.over = true;
        if (comptime has_jolt) rewind.hold.over = true;
        self.noteTouched(rewind);
        if (!rewind.touched) self.reset();
    }

    /// An ordinary world again, empty as `reset` leaves it. What was read from
    /// files stays read.
    fn becomeOrdinary(self: *PhysicsWorld, rewind: *Rewind) InitError!void {
        switch (self.use()) {
            .three_d => |old| if (comptime has_jolt) {
                jolt_world.enterMemory(null);
                const fresh = try jolt_world.JoltWorld.create(self.allocator);
                fresh.takeOver(old);
                self.destroyRewinding(rewind);
                fresh.built_shapes.hold = null;
                self.backend = .{ .three_d = fresh };
            },
            .two_d => |old| {
                const fresh = try box2d_world.Box2dWorld.create(self.allocator);
                fresh.takeOver(old);
                self.destroyRewinding(rewind);
                self.backend = .{ .two_d = fresh };
            },
        }
    }

    fn destroyRewinding(self: *PhysicsWorld, rewind: *Rewind) void {
        const allocator = self.allocator;
        switch (self.use()) {
            .three_d => |backend| if (comptime has_jolt) {
                // Jolt stays until the shapes it made are freed too.
                jolt_world.holdJolt() catch {};
                defer jolt_world.letJoltGo();
                var read = backend.content();
                backend.putContent(.init(allocator));
                backend.destroy();
                jolt_world.enterMemory(null);
                rewind.hold.deinit();
                read.built_shapes.hold = null;
                read.deinit();
            },
            .two_d => |backend| {
                var read = backend.tiles;
                backend.tiles = .init(allocator);
                backend.destroy();
                read.deinit();
            },
        }
        // What is left was made in the block and never given back to it.
        const left = rewind.block.liveCount();
        if (builtin.is_test and left != 0) std.debug.panic("physics: {d} allocation(s) still held in the memory of a world that was destroyed", .{left});
        for (rewind.images.items) |image| allocator.free(image);
        rewind.images.deinit(allocator);
        rewind.block.destroy();
        allocator.destroy(rewind);
        self.rewind = null;
    }

    /// Whether `startRewinding` has run, and `stopRewinding` not since.
    pub fn canGoBack(self: *const PhysicsWorld) bool {
        return if (self.rewind) |rewind| !rewind.over else false;
    }

    /// Where a table that has to go back with this world is kept (the
    /// physics kit's), or null in a world that only goes forward.
    pub fn memory(self: *const PhysicsWorld) ?std.mem.Allocator {
        return if (self.rewind) |rewind| rewind.block.allocator() else null;
    }

    /// What stands in that memory, which no engine counts as its own; 0 in a
    /// world that only goes forward.
    pub fn rewindBytes(self: *const PhysicsWorld) u64 {
        return if (self.rewind) |rewind| rewind.block.used() else 0;
    }

    /// The world outgrew the memory that goes back with it: a `save` would
    /// miss a part of it.
    pub fn outgrown(self: *const PhysicsWorld) bool {
        return if (self.rewind) |rewind| !rewind.over and rewind.block.spilled else false;
    }

    /// Remember the simulation as it is. Between two ticks, after
    /// `startRewinding`, and not when it has `outgrown` its memory.
    pub fn save(self: *PhysicsWorld, world: *const World) error{OutOfMemory}!Moment {
        const rewind = self.rewind.?;
        // A body whose entity died and whose id lives again is dropped now: a
        // world that is put back no longer knows who was born when.
        switch (self.use()) {
            inline else => |backend| backend.forgetReborn(world, self.synced_revision),
        }
        self.synced_revision = world.write_revision;
        var moment = Moment{ .of = rewind.number, .gravity = self.getGravity() };
        self.noteTouched(rewind);
        if (!rewind.touched) return moment;
        var stretches: [state_block.max_idle]state_block.Idle = undefined;
        const memory_now = try rewind.block.saveWithout(switch (self.use()) {
            .three_d => |backend| if (comptime has_jolt) backend.idleRoom(&stretches) else &.{},
            .two_d => &.{},
        });
        errdefer rewind.block.drop(memory_now);
        moment.memory = memory_now;
        switch (self.backend) {
            .three_d => |backend| if (comptime has_jolt) {
                const pieces = try backend.pieceShapes(self.allocator);
                errdefer self.allocator.free(pieces);
                for (pieces, 0..) |shape, count| {
                    errdefer for (pieces[0..count]) |kept| rewind.hold.letPieceGo(kept);
                    try rewind.hold.keepPiece(shape);
                }
                moment.pieces = pieces;
            },
            .two_d => |backend| {
                moment.image = rewind.images.pop() orelse &.{};
                errdefer self.allocator.free(moment.image);
                moment.image_len = backend.takeImage(moment.image);
                if (moment.image_len > moment.image.len) {
                    const roomy = moment.image_len + moment.image_len / 4;
                    self.allocator.free(moment.image);
                    moment.image = &.{};
                    moment.image = try self.allocator.alloc(u8, roomy);
                    moment.image_len = backend.takeImage(moment.image);
                }
            },
        }
        return moment;
    }

    /// Whether something stands in the world now, or did in a step before.
    fn noteTouched(self: *const PhysicsWorld, rewind: *Rewind) void {
        if (rewind.touched) return;
        rewind.touched = self.bodyCount() + self.characterCount() + self.staticMeshCount() + self.heightFieldCount() > 0;
    }

    /// **The simulation as it was at `moment`**, bit for bit; `world` has been
    /// put back already. What was read from files since stays read. False when
    /// the moment held no memory: this is an empty world now, and what others
    /// keep in `memory` is as it was before the call, theirs to empty.
    pub fn goBack(self: *PhysicsWorld, moment: *const Moment, world: *const World) bool {
        const rewind = self.rewind orelse return false;
        self.synced_revision = world.write_revision;
        const saved = if (moment.of == rewind.number) moment.memory else null;
        if (saved == null) {
            // Empty then, or another world's (the project's engine changed).
            self.noteTouched(rewind);
            if (rewind.touched) self.reset();
            self.setGravity(moment.gravity);
            return false;
        }
        switch (self.use()) {
            .three_d => |backend| if (comptime has_jolt) {
                const read = backend.content();
                backend.tellPieceShapes(false);
                rewind.block.restore(&saved.?);
                backend.tellPieceShapes(true);
                backend.putContent(read);
                rewind.hold.level();
            },
            .two_d => |backend| {
                const read = backend.tiles;
                rewind.block.restore(&saved.?);
                backend.tiles = read;
                backend.putImage(moment.image[0..moment.image_len]);
            },
        }
        rewind.touched = true;
        return true;
    }

    /// Nobody goes back to `moment` any more.
    pub fn forget(self: *PhysicsWorld, moment: Moment) void {
        if (comptime has_jolt) {
            // What a world that is gone kept went with it.
            if (self.rewind) |rewind| if (moment.of == rewind.number) {
                for (moment.pieces) |shape| rewind.hold.letPieceGo(shape);
            };
            self.allocator.free(moment.pieces);
        }
        const saved = moment.memory orelse return;
        const rewind = self.rewind orelse {
            // The world it was a moment of is gone, its buffers are not.
            self.allocator.free(saved.buffer);
            return self.allocator.free(moment.image);
        };
        rewind.block.drop(saved);
        if (moment.image.len > 0) rewind.images.append(self.allocator, moment.image) catch self.allocator.free(moment.image);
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
        if (self.rewind) |rewind| if (rewind.over) {
            // Without room for another one it stays the one it is.
            if (self.becomeOrdinary(rewind)) |_| return else |_| {}
        };
        switch (self.use()) {
            inline else => |backend| backend.reset(),
        }
        const rewind = self.rewind orelse return;
        rewind.touched = false;
        if (!rewind.block.spilled) return;
        // It had outgrown its memory, and the new simulation was made while
        // the old one still filled that: once more, in the room there is now.
        rewind.block.spilled = false;
        switch (self.use()) {
            inline else => |backend| backend.reset(),
        }
    }

    /// The models the animation plays, for the bodies characters fall with
    /// (`Ragdoll`, docs/PHYSICS.md → "A character that falls"). Only the 3D
    /// engine makes any.
    pub fn useModels(self: *PhysicsWorld, library: *@import("../animation/library.zig").Library) void {
        switch (self.use()) {
            .three_d => |backend| backend.useModels(library),
            .two_d => {},
        }
    }

    /// How fast every part of every fallen character goes, and every joint of
    /// it into its component: what `restoreFallen` puts back after the world
    /// was made again (`reset`, then `sync`). Caller frees.
    pub fn keepFallen(self: *PhysicsWorld, allocator: std.mem.Allocator, world: *World) error{OutOfMemory}![]types.FallenSpeeds {
        return switch (self.use()) {
            .three_d => |backend| backend.keepFallen(allocator, world),
            .two_d => &.{},
        };
    }

    pub fn restoreFallen(self: *PhysicsWorld, kept: []const types.FallenSpeeds) void {
        switch (self.use()) {
            .three_d => |backend| backend.restoreFallen(kept),
            .two_d => {},
        }
    }

    /// Bring the simulation in line with the ECS. A body or a character whose
    /// id was destroyed and handed out again since the last sync is dropped
    /// first (its joints, vehicle and contacts with it), so the new entity on
    /// that id gets a body of its own where its `Transform` says, at rest,
    /// never the old one's place and speed (docs/PHYSICS.md -> "Where physics
    /// runs in a frame").
    pub fn sync(self: *PhysicsWorld, world: *World) void {
        self.keepTrial();
        const now = world.write_revision;
        switch (self.use()) {
            inline else => |backend| {
                backend.forgetReborn(world, self.synced_revision);
                backend.scene_time = self.scene_time;
                backend.sync(world);
            },
        }
        self.synced_revision = now;
    }

    /// Advance the simulation by `dt` seconds.
    pub fn step(self: *PhysicsWorld, dt: f32) void {
        if (self.rewind) |rewind| self.noteTouched(rewind);
        switch (self.use()) {
            inline else => |backend| backend.step(dt),
        }
    }

    /// Copy simulated transforms back onto entities.
    pub fn writeBack(self: *PhysicsWorld, world: *World) void {
        switch (self.use()) {
            inline else => |backend| backend.writeBack(world),
        }
    }

    /// Collisions from the last `step`, oldest first.
    pub fn events(self: *const PhysicsWorld) []const CollisionEvent {
        return switch (self.use()) {
            inline else => |backend| backend.events(),
        };
    }

    /// Live rigid bodies (characters are counted by `characterCount`).
    pub fn bodyCount(self: *const PhysicsWorld) usize {
        return switch (self.use()) {
            inline else => |backend| backend.bodyCount(),
        };
    }

    /// True when the entity currently has a simulated body.
    pub fn hasBody(self: *const PhysicsWorld, entity: Entity) bool {
        return switch (self.use()) {
            inline else => |backend| backend.hasBody(entity),
        };
    }

    /// The box around the entity's solid body, or around all the parts of a
    /// character that lies; null when it has none (a trigger is not solid, and
    /// the size of one that stands is its `CharacterBody`'s).
    pub fn bodyBox(self: *const PhysicsWorld, entity: Entity) ?BodyBox {
        return switch (self.use()) {
            inline else => |backend| backend.bodyBox(entity),
        };
    }

    /// Whether the entity's body moves this step and costs its share of it: one
    /// at rest sleeps, and one that never moves is never awake.
    pub fn isAwake(self: *const PhysicsWorld, entity: Entity) bool {
        return switch (self.use()) {
            inline else => |backend| backend.isAwake(entity),
        };
    }

    /// Live characters.
    pub fn characterCount(self: *const PhysicsWorld) usize {
        return switch (self.use()) {
            inline else => |backend| backend.characterCount(),
        };
    }

    /// True when the entity currently has a character.
    pub fn hasCharacter(self: *const PhysicsWorld, entity: Entity) bool {
        return switch (self.use()) {
            inline else => |backend| backend.hasCharacter(entity),
        };
    }

    /// World gravity in m/s². One that is not finite, or past `input_limit`,
    /// is ignored.
    pub fn setGravity(self: *PhysicsWorld, gravity: math.Vec) void {
        if (!door.sane(gravity)) return;
        switch (self.use()) {
            inline else => |backend| backend.setGravity(gravity),
        }
    }

    /// Current world gravity in m/s².
    pub fn getGravity(self: *const PhysicsWorld) math.Vec {
        return switch (self.use()) {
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
        return self.push(.{ .entity = entity, .how = .{ .force = force } });
    }

    /// Add a force in newtons at a world-space point.
    pub fn applyForceAtPoint(self: *PhysicsWorld, entity: Entity, force: math.Vec, point: math.Vec) bool {
        if (!door.sane(force) or !door.sane(point)) return false;
        return self.push(.{ .entity = entity, .how = .{ .force_at = .{ .force = force, .point = point } } });
    }

    fn push(self: *PhysicsWorld, one: types.Push) bool {
        const watch = self.watch orelse return self.give(one);
        if (!self.takes(one)) return false;
        self.note(one.entity);
        return watch.hold(watch.ctx, one) or self.give(one);
    }

    /// Whether `give` has something to push: a dynamic body, or a character that
    /// lies, which no torque turns.
    fn takes(self: *PhysicsWorld, one: types.Push) bool {
        if (self.inverseMassOf(one.entity) != null) return true;
        return one.how != .torque and switch (self.use()) {
            .three_d => |backend| backend.isLimp(one.entity),
            .two_d => false,
        };
    }

    /// Give a body a push, one that waited (`Watch.hold`) or not. False when
    /// the entity has no dynamic body.
    pub fn give(self: *PhysicsWorld, one: types.Push) bool {
        return switch (self.use()) {
            inline else => |backend| switch (one.how) {
                .force => |force| backend.applyForce(one.entity, force),
                .force_at => |at| backend.applyForceAtPoint(one.entity, at.force, at.point),
                .torque => |torque| backend.applyTorque(one.entity, torque),
            },
        };
    }

    /// One over the mass of a dynamic body, or null for an entity with none.
    pub fn inverseMassOf(self: *PhysicsWorld, entity: Entity) ?f32 {
        return switch (self.use()) {
            inline else => |backend| backend.inverseMassOf(entity),
        };
    }

    /// Add an instantaneous impulse in newton-seconds.
    pub fn applyImpulse(self: *PhysicsWorld, entity: Entity, impulse: math.Vec) bool {
        if (!door.sane(impulse)) return false;
        self.note(entity);
        return switch (self.use()) {
            inline else => |backend| backend.applyImpulse(entity, impulse),
        };
    }

    /// Add an instantaneous impulse in newton-seconds at a world-space point.
    pub fn applyImpulseAtPoint(self: *PhysicsWorld, entity: Entity, impulse: math.Vec, point: math.Vec) bool {
        if (!door.sane(impulse) or !door.sane(point)) return false;
        self.note(entity);
        return switch (self.use()) {
            inline else => |backend| backend.applyImpulseAtPoint(entity, impulse, point),
        };
    }

    /// How many parts of characters are in the simulation, and how many of
    /// those move.
    pub fn partCounts(self: *const PhysicsWorld) struct { u32, u32 } {
        return switch (self.use()) {
            .three_d => |backend| backend.partCounts(),
            .two_d => .{ 0, 0 },
        };
    }

    /// Whether a character falls in this simulation (`Ragdoll`): the 3D one.
    pub fn canFall(self: *const PhysicsWorld) bool {
        return self.backend == .three_d;
    }

    /// Push part `part` of the character `entity` has or carries by `impulse`
    /// newton-seconds, at `point` in the world or, with none, its middle. One
    /// that lies is moved at once; the next step rocks one that stands by it,
    /// or knocks it over, and one told to fall takes it along as it does.
    /// False when there is no such character or part.
    pub fn pushPart(self: *PhysicsWorld, entity: Entity, part: u8, impulse: math.Vec, point: ?math.Vec) bool {
        if (!door.sane(impulse)) return false;
        if (point) |at| if (!door.sane(at)) return false;
        self.note(entity);
        return switch (self.use()) {
            .three_d => |backend| backend.pushPart(entity, part, impulse, point),
            .two_d => false,
        };
    }

    /// Whether a ray meets the parts of the character `entity` is or carries,
    /// and not its capsule (`Ragdoll.hit_shapes`).
    pub fn meetsParts(self: *const PhysicsWorld, entity: Entity) bool {
        return switch (self.use()) {
            .three_d => |backend| backend.meetsParts(entity),
            .two_d => false,
        };
    }

    /// Where a ray, or a sphere of `radius`, first meets a part of the character
    /// `entity`, were it drawn at `matrix` in `pose`, each part in the model's
    /// frame: one as it was some ticks ago (docs/NETWORKING.md → "Lag
    /// compensation").
    pub fn castPosed(self: *PhysicsWorld, entity: Entity, matrix: math.Mat, pose: *const [body_plan.max_parts]body_plan.Place, origin: math.Vec, direction: math.Vec, max_distance: f32, radius: f32) ?RaycastHit {
        if (!door.sane(origin) or !door.sane(direction)) return null;
        const distance = door.length(max_distance) orelse return null;
        return switch (self.use()) {
            .three_d => |backend| backend.castPosed(entity, matrix, pose, origin, direction, distance, if (radius > 0) door.length(radius) orelse return null else 0),
            .two_d => null,
        };
    }

    /// Whether what lately pushed the standing character `entity` is or carries
    /// knocks it over: `Ragdoll.knock_down`, or more than its own strength can
    /// take. Null when the simulation doesn't know it yet.
    pub fn knocksOver(self: *const PhysicsWorld, entity: Entity, ragdoll: *const components.Ragdoll) ?bool {
        return switch (self.use()) {
            .three_d => |backend| backend.knocksOver(entity, ragdoll),
            .two_d => null,
        };
    }

    /// Whether the character `entity` is should be on its way up, and lies on
    /// for want of room to stand.
    pub fn lacksRoom(self: *const PhysicsWorld, entity: Entity) bool {
        return switch (self.use()) {
            .three_d => |backend| backend.lacksRoom(entity),
            .two_d => false,
        };
    }

    /// Add a continuous torque in newton-metres for the next step.
    pub fn applyTorque(self: *PhysicsWorld, entity: Entity, torque: math.Vec) bool {
        if (!door.sane(torque)) return false;
        return self.push(.{ .entity = entity, .how = .{ .torque = torque } });
    }

    /// Add an instantaneous angular impulse in newton-metre-seconds.
    pub fn applyAngularImpulse(self: *PhysicsWorld, entity: Entity, impulse: math.Vec) bool {
        if (!door.sane(impulse)) return false;
        self.note(entity);
        return switch (self.use()) {
            inline else => |backend| backend.applyAngularImpulse(entity, impulse),
        };
    }

    /// Set angular velocity in rad/s.
    pub fn setAngularVelocity(self: *PhysicsWorld, entity: Entity, velocity: math.Vec) bool {
        if (!door.sane(velocity)) return false;
        self.note(entity);
        return switch (self.use()) {
            inline else => |backend| backend.setAngularVelocity(entity, velocity),
        };
    }

    /// Angular velocity in rad/s, or null when the entity has no dynamic body.
    pub fn getAngularVelocity(self: *PhysicsWorld, entity: Entity) ?math.Vec {
        return switch (self.use()) {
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
        self.note(entity);
        return switch (self.use()) {
            inline else => |backend| backend.teleport(entity, position, unit),
        };
    }

    /// Set linear velocity in m/s.
    pub fn setVelocity(self: *PhysicsWorld, entity: Entity, velocity: math.Vec) bool {
        if (!door.sane(velocity)) return false;
        self.note(entity);
        return switch (self.use()) {
            inline else => |backend| backend.setVelocity(entity, velocity),
        };
    }

    /// **Add to how `entity` moves**, m/s: a correction, as `shiftBody` is. A
    /// character still does what the game asked of it for the next step
    /// (`move`, `jump`), which `setVelocity` would put aside. False when
    /// nothing moving answers to `entity`.
    pub fn addVelocity(self: *PhysicsWorld, entity: Entity, change: math.Vec) bool {
        if (!door.sane(change)) return false;
        return switch (self.use()) {
            inline else => |backend| backend.addVelocity(entity, change),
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
        return switch (self.use()) {
            inline else => |backend| backend.shiftBody(entity, delta),
        };
    }

    /// **How `entity` moves now**, null for one with no body: what `putMotion`
    /// makes it do again after a call that turned out not to count.
    pub fn motionOf(self: *PhysicsWorld, entity: Entity) ?types.Motion {
        return switch (self.use()) {
            inline else => |backend| backend.motionOf(entity),
        };
    }

    /// Make `entity` move as `motionOf` found it, right after.
    pub fn putMotion(self: *PhysicsWorld, entity: Entity, motion: types.Motion) void {
        switch (self.use()) {
            inline else => |backend| backend.putMotion(entity, motion),
        }
    }

    /// How the character that `entity` is or carries is, which has no body of
    /// its own to say `motionOf`: the pushes that wait for its next step and,
    /// when it lies, how its parts go. Null when none is there.
    pub fn heldOf(self: *const PhysicsWorld, entity: Entity) ?types.HeldCharacter {
        return switch (self.use()) {
            .three_d => |backend| backend.heldOf(entity),
            .two_d => null,
        };
    }

    /// Make a character be as `heldOf` found it, right after.
    pub fn putHeld(self: *PhysicsWorld, held: *const types.HeldCharacter) void {
        switch (self.use()) {
            .three_d => |backend| backend.putHeld(held),
            .two_d => {},
        }
    }

    /// How many pushes wait for characters it doesn't know before its next step.
    pub fn earlyPushes(self: *const PhysicsWorld) u8 {
        return switch (self.use()) {
            .three_d => |backend| backend.earlyPushes(),
            .two_d => 0,
        };
    }

    /// Of the pushes on characters it doesn't know yet only the first `early`
    /// wait, and a query reads every pose anew: what was asked and posed since
    /// `earlyPushes` said so turned out not to count.
    pub fn forgetAsked(self: *PhysicsWorld, early: u8) void {
        switch (self.use()) {
            .three_d => |backend| backend.forgetAsked(early),
            .two_d => {},
        }
    }

    /// Linear velocity in m/s, or null when nothing moving answers to `entity`.
    pub fn getVelocity(self: *PhysicsWorld, entity: Entity) ?math.Vec {
        return switch (self.use()) {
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
        return switch (self.use()) {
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
        return switch (self.use()) {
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
        return switch (self.use()) {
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
        return switch (self.use()) {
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
        return switch (self.use()) {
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
        return switch (self.use()) {
            inline else => |backend| backend.overlapBox(center, half, unit, filter, out),
        };
    }

    /// Whether anything solid stands on the line from `from` to `to`, other
    /// than `first`, `second` and sensors: what audio occlusion asks
    /// (docs/AUDIO.md -> "Occlusion"). 2D looks in the XY plane.
    pub fn lineBlocked(self: *PhysicsWorld, from: math.Vec, to: math.Vec, first: Entity, second: Entity) bool {
        if (!door.sane(from) or !door.sane(to)) return false;
        return switch (self.use()) {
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
        return switch (self.use()) {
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
        return switch (self.use()) {
            inline else => |backend| backend.raycastWorld(origin, direction, distance),
        };
    }

    /// Ask a character to move horizontally at `velocity` m/s.
    pub fn move(self: *PhysicsWorld, entity: Entity, velocity: math.Vec) bool {
        if (!door.sane(velocity)) return false;
        self.note(entity);
        return switch (self.use()) {
            inline else => |backend| backend.move(entity, velocity),
        };
    }

    /// Leave the ground at `speed` m/s on the next step.
    pub fn jump(self: *PhysicsWorld, entity: Entity, speed: f32) bool {
        if (!door.saneScalar(speed)) return false;
        self.note(entity);
        return switch (self.use()) {
            inline else => |backend| backend.jump(entity, speed),
        };
    }

    /// Whether the character is standing on walkable ground.
    pub fn isGrounded(self: *const PhysicsWorld, entity: Entity) ?bool {
        return switch (self.use()) {
            inline else => |backend| backend.isGrounded(entity),
        };
    }

    /// True while the two entities are touching.
    pub fn overlaps(self: *const PhysicsWorld, first: Entity, second: Entity) bool {
        return switch (self.use()) {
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
    const bytes = std.Io.Dir.cwd().readFileAlloc(
        blocking_io.io(),
        path,
        allocator,
        .limited(max_manifest_bytes),
    ) catch return null;
    return @import("../project/manifest.zig").ownedToday(allocator, bytes) catch null;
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
