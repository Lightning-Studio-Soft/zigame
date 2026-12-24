//! `Box2dWorld` — the 2D simulation, selected by
//! `"physics": "2d"` in `project.json`.
//!
//! Box2D v3.2 is the engine for side-view games: pure C11, deterministic across
//! platforms by design, and a tenth of Jolt's API surface for a game that only
//! needs one plane. It is compiled by `build.zig` on every build, so CI keeps it
//! honest whichever engine a project picks.
//!
//! **The plane is XY and z is carried, not simulated.** Every body remembers the
//! z its entity had when the body was built and `writeBack` puts it back, so a
//! 2D project can still place its sprites at different depths and its camera
//! anywhere. Rotation collapses to the angle about z.
//!
//! How the shared components map:
//!
//!   - `Collider.box` → `b2MakeOffsetBox`, `.sphere` → `b2Circle`,
//!     `.capsule` → `b2Capsule` standing on y, `.plane` → a 1 km wide thin box
//!     whose top face is at the entity's y, exactly as in 3D;
//!   - `RigidBody.motion` → `b2_staticBody` / `b2_kinematicBody` /
//!     `b2_dynamicBody`, and `mass` becomes a density over the shape's area
//!     because Box2D has no direct mass;
//!   - `RigidBody.is_trigger` → a **sensor** shape, and sensor overlaps arrive
//!     on their own event list rather than the contact one;
//!   - `CharacterBody` → a kinematic capsule this file moves itself, with ray
//!     probes for the ground and for walls (Box2D has no character controller).
//!
//! The one structural difference from Jolt: contacts are **polled after the
//! step** (`b2World_GetContactEvents`, `b2World_GetSensorEvents`) rather than
//! delivered through a callback. docs/PHYSICS.md → "The 2D switch" lists what
//! this engine does not do.
const std = @import("std");
const box2d = @import("box2d");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const types = @import("types.zig");
const layers = @import("layers.zig");
const tile_colliders = @import("tile_colliders.zig");
const box2d_joints = @import("box2d_joints.zig");
const water_mod = @import("water.zig");
const box2d_vehicles = @import("box2d_vehicles.zig");
const box2d_trial = @import("box2d_trial.zig");
const state_mod = @import("state.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_matrices = @import("../scene/world_matrices.zig");

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const RigidBody = components.RigidBody;
const Collider = components.Collider;
const CharacterBody = components.CharacterBody;
const log = @import("../util/log.zig").scoped(.physics);

/// The same event types the 3D world produces, so a listener never learns which
/// engine ran. A 2D contact reports `point`/`normal` with z = 0.
pub const CollisionEvent = types.CollisionEvent;
pub const RaycastHit = types.RaycastHit;

/// Gravity for a 2D world, m/s², Y up as in 3D.
pub const default_gravity = math.vec3(0, -9.81, 0);

// ─── Collision categories ───────────────────────────────────────────────────
// Two bits are enough: everything, and characters. Characters are their own
// category so the ground and wall probes a character casts cannot hit the
// character casting them (nor any other character), which is the 2D equivalent
// of the character layer in `jolt_world.zig`.

const category_world: u64 = 0x0001;
const category_character: u64 = 0x0002;
/// The first bit a project collision layer uses. The low byte is reserved for
/// the structural categories above, so a layer's bit is `layer_bit_base << L`
/// and a layer's mask is the matrix row shifted the same way
/// (`physics/layers.zig`).
const layer_bit_base: u64 = 0x0100;

/// A query filter that hits everything: `zigame.physics.raycast` asks the world
/// what is there, and the collision matrix is about what BODIES do to each
/// other, not about what a game may look at.
const everything_filter = box2d.b2QueryFilter{
    .categoryBits = ~@as(u64, 0),
    .maskBits = ~@as(u64, 0),
};

/// The single bit that means "on layer L".
fn layerBit(layer: u8) u64 {
    return layer_bit_base << @intCast(@min(layer, layers.max_layers - 1));
}

/// Every layer L still collides with, as bits.
fn layerMask(matrix: *const layers.Matrix, layer: u8) u64 {
    return @as(u64, matrix.maskBits(layer)) * layer_bit_base;
}

/// What forces a body to be rebuilt rather than retuned.
const ShapeSignature = struct {
    motion: components.MotionType,
    shape: components.ColliderShape,
    size: [3]f32,
    radius: f32,
    height: f32,
    offset: [3]f32,
    is_trigger: bool,
    layer: u8,
    one_way: bool,
    scale: [3]f32,
    /// Everything a `Tilemap`'s colliders depend on, in one number; 0 when the
    /// body is an ordinary `Collider` (`tile_colliders.signature`).
    tiles: u64 = 0,

    fn of(rigid: RigidBody, collider: Collider, layer: u8, scale: [3]f32) ShapeSignature {
        return .{
            .motion = rigid.motion,
            .shape = collider.shape,
            .size = .{ collider.size[0], collider.size[1], collider.size[2] },
            .radius = collider.radius,
            .height = collider.height,
            .offset = .{ collider.offset[0], collider.offset[1], collider.offset[2] },
            .is_trigger = rigid.is_trigger,
            .layer = layer,
            .one_way = collider.one_way,
            .scale = scale,
        };
    }
};

/// The forces a script gave a body since the last step. Box2D spends them in
/// the next one, and has no way to ask what waits (`saveState`).
const Push = struct {
    force: [2]f32 = .{ 0, 0 },
    torque: f32 = 0,
    /// The step they wait for (`Box2dWorld.next_step`); 0 is none.
    step: u64 = 0,
};

pub const BodyRecord = struct {
    /// Solid from one side only (`Collider.one_way`), read by the custom
    /// contact filter.
    one_way: bool = false,
    /// Which side that is, in world space (only x and y matter here).
    one_way_normal: [2]f32 = .{ 0, 1 },
    id: box2d.b2BodyId,
    shape: box2d.b2ShapeId,
    signature: ShapeSignature,
    motion: components.MotionType,
    tuning: RigidBody,
    /// The depth the entity had when the body was built; `writeBack` restores it
    /// so a 2D simulation never flattens a scene.
    depth: f32,
    /// The parent entity world-space origin at the last `sync`, so a MOVING
    /// parent under a dynamic body is reported once (`noteParentMotion`).
    parent_origin: math.Vec = math.vec3_zero,
    /// Forces waiting for the next step (`applyForce` and its like).
    push: Push = .{},
    /// As in 3D: the world's `write_revision` when a piece of a broken thing
    /// got its body between two syncs (`box2d_trial.exchange`), else 0.
    made_at: u64 = 0,
    seen: bool = false,
};

const CharacterSignature = struct {
    radius: f32,
    height: f32,
};

/// `sparse_set.null_entity`, for the record above.
const ground_none: Entity = @import("../ecs/sparse_set.zig").null_entity;

const CharacterRecord = struct {
    id: box2d.b2BodyId,
    shape: box2d.b2ShapeId,
    signature: CharacterSignature,
    tuning: CharacterBody,
    depth: f32,
    /// Horizontal velocity the game asked for, m/s. Sticky, as in 3D.
    desired: math.Vec = math.vec3_zero,
    /// Vertical speed to take on the next step (`jump`, `setVelocity`).
    pending_vertical: ?f32 = null,
    /// Vertical speed the character carries between steps: gravity accumulates
    /// here because a kinematic body is never integrated by the solver. Its
    /// OWN speed, in the frame below.
    vertical: f32 = 0,
    /// **The frame it moves in**, m/s, as in 3D (docs/PHYSICS.md -> "Moving
    /// platforms"): what it stands on moves it, and in the air it keeps the
    /// motion it left its last ground with until it lands. Simulation state.
    frame: [2]f32 = .{ 0, 0 },
    grounded: bool = false,
    /// What it is standing on, and which way that surface faces
    /// (docs/PHYSICS.md -> "What am I standing on").
    ground_entity: Entity = ground_none,
    ground_normal: math.Vec = math.vec3(0, 1, 0),
    /// Wall contact from the last step.
    wall_touching: bool = false,
    wall_entity: Entity = ground_none,
    wall_normal: math.Vec = math.vec3_zero,
    /// The project collision layer it is on.
    layer: u8 = 0,
    /// The height of the capsule it has now, as in 3D (`applyCrouch`).
    /// Simulation state.
    stature: f32,
    last_written: math.Vec = math.vec3_zero,
    /// See `BodyRecord.parent_origin`.
    parent_origin: math.Vec = math.vec3_zero,
    seen: bool = false,
};

pub const Box2dWorld = struct {
    allocator: std.mem.Allocator,
    world_id: box2d.b2WorldId,
    bodies: std.AutoHashMapUnmanaged(Entity, BodyRecord) = .empty,
    characters: std.AutoHashMapUnmanaged(Entity, CharacterRecord) = .empty,
    /// The characters by entity id, the order they step in (`sortCharacters`).
    step_order: std.ArrayList(Entity) = .empty,
    collisions: std.ArrayList(CollisionEvent) = .empty,
    touching: types.OverlapSet = .{},
    gravity: math.Vec = math.vec3(0, -9.81, 0),
    /// The project's collision layers, and which pairs ignore each other.
    layer_matrix: layers.Matrix = .init(),
    /// Tile maps loaded for their solid cells, one entry per path.
    tiles: tile_colliders.Cache,
    /// One warning per world for a dynamic body under a moving parent
    /// (`noteParentMotion`).
    warned_moving_parent: bool = false,
    /// Every `Joint` as a Box2D joint, by the entity that carries it
    /// (`box2d_joints.zig`, docs/PHYSICS.md -> "Joints").
    joints: std.AutoHashMapUnmanaged(Entity, box2d_joints.Record) = .empty,
    /// The static, shapeless body at the origin a joint to "the world" holds
    /// on to; made the first time one asks.
    ground: ?box2d.b2BodyId = null,
    /// One warning per world for a joint between two bodies that never move.
    warned_static_joint: bool = false,
    /// Every enabled `Buoyancy` pool, as the last `sync` read them.
    water: std.ArrayList(water_mod.Water) = .empty,
    /// Every `Vehicle` as two wheel bodies on wheel joints, by the chassis
    /// entity (`box2d_vehicles.zig`, docs/PHYSICS.md -> "Vehicles").
    vehicles: std.AutoHashMapUnmanaged(Entity, box2d_vehicles.Record) = .empty,
    /// One warning per world for a Vehicle on a body that is not dynamic.
    warned_static_vehicle: bool = false,
    warned_vehicle_wheels: bool = false,
    /// In a world that can go back, Box2D's own copy of it when it was empty:
    /// what `reset` puts back. The Box2D world stays the same one, so the ids
    /// in the saves stay good. Empty in any other.
    empty_image: []const u8 = &.{},
    /// The number of the step that comes next (`Push.step`).
    next_step: u64 = 1,
    /// Set while a chunk of the agent's runs that may be taken back: the
    /// bodies it made and the ones it took away (`box2d_trial.zig`).
    trial: ?box2d_trial.Trial = null,
    /// One warning a play for a `Transform` that is no place at all (`placeOf`).
    warned_place: bool = false,

    pub const InitError = error{ OutOfMemory, PhysicsInitFailed };

    /// Collision events kept per frame, as in 3D.
    pub const max_events: usize = 4096;
    /// Half-width of a `plane` collider, i.e. how far the ground reaches.
    pub const plane_half_extent: f32 = 500.0;
    /// Half-thickness of a `plane` collider; its top face sits at the entity's Y.
    pub const plane_half_thickness: f32 = 0.5;
    /// Box2D's solver iteration count. 4 is upstream's recommendation.
    pub const sub_steps: c_int = 4;
    /// How far a character probe looks past the shape it is testing for.
    const skin: f32 = 0.02;

    /// Create an empty 2D world.
    pub fn create(allocator: std.mem.Allocator) InitError!*Box2dWorld {
        return createIn(allocator, allocator);
    }

    /// `create`, with the tile maps it reads on an allocator of their own: a
    /// world that can go back has its tables in one block of memory, and what
    /// was read from a file stays out of it.
    pub fn createIn(allocator: std.mem.Allocator, content_allocator: std.mem.Allocator) InitError!*Box2dWorld {
        const self = try allocator.create(Box2dWorld);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .world_id = undefined,
            .gravity = default_gravity,
            .tiles = tile_colliders.Cache.init(content_allocator),
        };
        self.newWorld();
        return self;
    }

    /// Take over what `other` was configured with and the tile maps it has
    /// read, before `other` is destroyed. This world is new.
    pub fn takeOver(self: *Box2dWorld, other: *Box2dWorld) void {
        self.setGravity(other.gravity);
        self.layer_matrix = other.layer_matrix;
        std.mem.swap(tile_colliders.Cache, &self.tiles, &other.tiles);
    }

    // ─── Going back (docs/PHYSICS.md → "Going back a few ticks") ────────

    /// From here on this world can be saved and put back: it is empty now, and
    /// remembers how that is for `reset`.
    pub fn startRewinding(self: *Box2dWorld) error{OutOfMemory}!void {
        const image = try self.allocator.alloc(u8, self.imageSize());
        std.debug.assert(self.takeImage(image) == image.len);
        self.empty_image = image;
    }

    /// Bytes Box2D's copy of its world takes now.
    pub fn imageSize(self: *const Box2dWorld) usize {
        return @intCast(box2d.b2World_Snapshot(self.world_id, null, 0));
    }

    /// Box2D's copy of its world into `out`. Answers the bytes it needs: more
    /// than `out` has means nothing was written.
    pub fn takeImage(self: *const Box2dWorld, out: []u8) usize {
        return @intCast(box2d.b2World_Snapshot(self.world_id, out.ptr, @intCast(out.len)));
    }

    /// Box2D's own hash of all its next step starts from: two worlds with the
    /// same one step to the same floats.
    pub fn stateHash(self: *const Box2dWorld) u64 {
        return box2d.b2World_GetStateHash(self.world_id);
    }

    /// The Box2D world as `image` has it, this world's tables being those of
    /// that moment. Bodies come back without the entity they carry: it is
    /// written on each again.
    pub fn putImage(self: *Box2dWorld, image: []const u8) void {
        if (!box2d.b2World_Restore(self.world_id, image.ptr, @intCast(image.len))) {
            log.err("Box2D did not take its own copy of a world back; the simulation starts again", .{});
            box2d.b2DestroyWorld(self.world_id);
            self.newWorld();
            return;
        }
        var bodies = self.bodies.iterator();
        while (bodies.next()) |entry| box2d.b2Body_SetUserData(entry.value_ptr.id, userData(entry.key_ptr.*));
        var characters = self.characters.iterator();
        while (characters.next()) |entry| box2d.b2Body_SetUserData(entry.value_ptr.id, userData(entry.key_ptr.*));
        box2d_vehicles.nameWheels(self);
    }

    /// A Box2D world, empty, with this world's gravity and contact filter.
    /// `create` makes the first one and every `reset` a new one.
    fn newWorld(self: *Box2dWorld) void {
        var def = box2d.b2DefaultWorldDef();
        def.gravity = .{ .x = self.gravity[0], .y = self.gravity[1] };
        self.world_id = box2d.b2CreateWorld(&def);
        // One-way platforms: Box2D asks this about every contact whose shape
        // opted in, and the world itself is the context.
        box2d.b2World_SetCustomFilterCallback(self.world_id, customFilter, self);
    }

    pub fn destroy(self: *Box2dWorld) void {
        const allocator = self.allocator;
        box2d_trial.keep(self);
        self.collisions.deinit(allocator);
        self.touching.deinit(allocator);
        self.bodies.deinit(allocator);
        self.characters.deinit(allocator);
        self.step_order.deinit(allocator);
        self.joints.deinit(allocator);
        self.water.deinit(allocator);
        self.vehicles.deinit(allocator);
        self.tiles.deinit();
        if (self.empty_image.len > 0) allocator.free(self.empty_image);
        box2d.b2DestroyWorld(self.world_id);
        allocator.destroy(self);
    }

    /// Drop every body and queued event and start again from a world exactly
    /// as `create` made it; the next `sync` rebuilds from the ECS.
    ///
    /// **Exactly as fresh, not merely empty**, for the reason the 3D world
    /// gives (`JoltWorld.reset`, docs/PHYSICS.md → "A reset world is a fresh
    /// world"): the Play after a Stop must step like the first. An emptied
    /// Box2D world hands destroyed body ids out again from its free list, and
    /// it kept the joints' shapeless ground body, which a fresh world makes
    /// only when the first joint asks — so the rebuilt scene's bodies were
    /// numbered differently and the solver ordered them differently
    /// (`reset_tests.zig`: parted at frame 8). So the Box2D world is destroyed
    /// (which frees every body, shape and joint in it) and a new one made with
    /// the same gravity and filter; the Zig maps are freed rather than
    /// cleared, as in 3D (kept, the removal order after a bigger scene parted
    /// the run at frame 80).
    pub fn reset(self: *Box2dWorld) void {
        box2d_trial.keep(self);
        if (self.empty_image.len > 0 and box2d.b2World_Restore(self.world_id, self.empty_image.ptr, @intCast(self.empty_image.len))) {
            // The gravity may have changed since it was empty.
            self.setGravity(self.gravity);
        } else {
            box2d.b2DestroyWorld(self.world_id);
            self.newWorld();
        }
        self.ground = null;
        const allocator = self.allocator;
        self.bodies.clearAndFree(allocator);
        self.characters.clearAndFree(allocator);
        self.joints.clearAndFree(allocator);
        self.vehicles.clearAndFree(allocator);
        self.touching.deinit(allocator);
        self.touching = .{};
        self.collisions.clearAndFree(allocator);
        self.water.clearAndFree(allocator);
        self.warned_place = false;
    }

    // ─── Sync ───────────────────────────────────────────────────────────

    /// Drop the body and the character of every entity born after
    /// `revision` (`World.bornAfter`): its id was destroyed and handed out
    /// again since then, so what this world holds for it is the old
    /// entity's (`PhysicsWorld.sync`).
    pub fn forgetReborn(self: *Box2dWorld, world: *const World, revision: u64) void {
        var reborn: std.ArrayList(Entity) = .empty;
        defer reborn.deinit(self.allocator);
        var bodies = self.bodies.iterator();
        while (bodies.next()) |entry| {
            const entity = entry.key_ptr.*;
            if (world.bornAfter(entity, @max(revision, entry.value_ptr.made_at))) reborn.append(self.allocator, entity) catch continue;
        }
        for (reborn.items) |entity| self.removeEntity(entity);
        reborn.clearRetainingCapacity();
        var characters = self.characters.keyIterator();
        while (characters.next()) |entity| {
            if (world.bornAfter(entity.*, revision)) reborn.append(self.allocator, entity.*) catch continue;
        }
        for (reborn.items) |entity| self.removeCharacter(entity);
    }

    /// Bring the simulation in line with the world, exactly as the 3D world
    /// does: create, retune, move and drop.
    pub fn sync(self: *Box2dWorld, world: *World) void {
        var bodies = self.bodies.valueIterator();
        while (bodies.next()) |record| record.seen = false;
        var characters = self.characters.valueIterator();
        while (characters.next()) |record| record.seen = false;

        for (world.entitiesWith(RigidBody)) |entity| self.syncBody(world, entity);
        // A `Tilemap` with solid cells is static level geometry: one body per
        // map, one shape per merged run of solid tiles (docs/PHYSICS.md ->
        // "Tile colliders"). Box2D takes many shapes on one body, so there is
        // no compound to build here — the body IS the compound.
        for (world.entitiesWith(components.Tilemap)) |entity| {
            const tilemap = (world.getComponent(entity, components.Tilemap) orelse continue).*;
            if (tilemap.solid == .none) continue;
            if (world.getComponent(entity, Collider) != null) continue;
            if (world.getComponent(entity, Transform) == null) continue;
            const transform = self.placeOf(world, entity) orelse continue;
            self.syncTilemap(world, entity, tilemap, transform);
        }

        for (world.entitiesWith(CharacterBody)) |entity| {
            const character = (world.getComponent(entity, CharacterBody) orelse continue).*;
            if (world.getComponent(entity, Transform) == null) continue;
            const transform = self.placeOf(world, entity) orelse continue;
            self.syncCharacter(entity, character, transform, parentOrigin(world, entity));
        }

        var stale: std.ArrayList(Entity) = .empty;
        defer stale.deinit(self.allocator);
        var entries = self.bodies.iterator();
        while (entries.next()) |entry| {
            if (entry.value_ptr.seen) continue;
            stale.append(self.allocator, entry.key_ptr.*) catch continue;
        }
        for (stale.items) |entity| self.removeEntity(entity);

        stale.clearRetainingCapacity();
        var character_entries = self.characters.iterator();
        while (character_entries.next()) |entry| {
            if (entry.value_ptr.seen) continue;
            stale.append(self.allocator, entry.key_ptr.*) catch continue;
        }
        for (stale.items) |entity| self.removeCharacter(entity);

        // Joints last, once every body they could name exists.
        box2d_joints.sync(self, world);
        // The pools the next step floats bodies in.
        water_mod.gather(world, self.allocator, &self.water);
        // Cars, and this frame's driver.
        box2d_vehicles.sync(self, world);
    }

    /// The body a joint to "the world" holds on to: static, shapeless, at the
    /// origin, one per world.
    pub fn groundBody(self: *Box2dWorld) box2d.b2BodyId {
        if (self.ground) |id| return id;
        var def = box2d.b2DefaultBodyDef();
        def.type = box2d.b2_staticBody;
        const id = box2d.b2CreateBody(self.world_id, &def);
        self.ground = id;
        return id;
    }

    /// A **dynamic** body (or a character) owns its own world position, so a
    /// parent under it may hold it but must not move it; the solver and the
    /// parent would each be authoritative. Reported once per world, and the
    /// simulation carries on (docs/PHYSICS.md -> "Parented bodies").
    fn noteParentMotion(self: *Box2dWorld, entity: Entity, was: math.Vec, now: ?math.Vec) void {
        if (self.warned_moving_parent) return;
        const current = now orelse return;
        const moved = @abs(current[0] - was[0]) > position_epsilon or
            @abs(current[1] - was[1]) > position_epsilon or
            @abs(current[2] - was[2]) > position_epsilon;
        if (!moved) return;
        self.warned_moving_parent = true;
        log.warn("entity {d}: a dynamic body under a MOVING parent is undefined; the solver owns its world position and the parent motion is ignored (docs/PHYSICS.md)", .{entity});
    }

    /// The parent entity world-space origin, or null when there is no parent.
    fn parentOrigin(world: *const World, entity: Entity) ?math.Vec {
        const parent = world.getParent(entity) orelse return null;
        return world_matrices.positionOf(world, parent);
    }

    /// One entity's body, brought in line with its components, as in 3D: made,
    /// retuned or moved. `sync` does it for all of them and drops what lost
    /// its own.
    pub fn syncBody(self: *Box2dWorld, world: *World, entity: Entity) void {
        if (world.getComponent(entity, CharacterBody) != null) return;
        const rigid = (world.getComponent(entity, RigidBody) orelse return).*;
        const collider = (world.getComponent(entity, Collider) orelse return).*;
        // A collider switched off is out of the simulation entirely; the
        // sweep at the end of `sync` removes whatever body it had.
        if (!collider.enabled) return;
        // The body is placed at the entity WORLD transform, exactly as the
        // 3D world does (docs/PHYSICS.md -> "Parented bodies").
        if (world.getComponent(entity, Transform) == null) return;
        const transform = self.placeOf(world, entity) orelse return;
        self.syncOne(entity, rigid, collider, transform, parentOrigin(world, entity));
    }

    /// Where `entity` stands, or null while its `Transform` is no place (`types.bodyPlace`), as the
    /// 3D world does: the body it has stays as it is, and a new one waits for a place.
    fn placeOf(self: *Box2dWorld, world: *const World, entity: Entity) ?Transform {
        if (types.bodyPlace(world_matrices.transformOf(world, entity))) |place| return place;
        if (self.bodies.getPtr(entity)) |record| record.seen = true;
        if (self.characters.getPtr(entity)) |record| record.seen = true;
        if (!self.warned_place) types.warnNoPlace(entity);
        self.warned_place = true;
        return null;
    }

    fn syncOne(
        self: *Box2dWorld,
        entity: Entity,
        rigid: RigidBody,
        collider: Collider,
        transform: Transform,
        parent_origin: ?math.Vec,
    ) void {
        const layer = self.layer_matrix.indexOrDefault(collider.getLayer());
        const scale = shapeScale(collider, transform);
        const signature = ShapeSignature.of(rigid, collider, layer, scale);
        if (self.bodies.getPtr(entity)) |record| {
            if (std.meta.eql(record.signature, signature)) {
                record.seen = true;
                if (rigid.motion == .dynamic) self.noteParentMotion(entity, record.parent_origin, parent_origin);
                record.parent_origin = parent_origin orelse math.vec3_zero;
                if (!std.meta.eql(record.tuning, rigid)) {
                    const previous = record.tuning;
                    record.tuning = rigid;
                    box2d.b2Shape_SetFriction(record.shape, rigid.friction);
                    box2d.b2Shape_SetRestitution(record.shape, rigid.restitution);
                    box2d.b2Body_SetLinearDamping(record.id, dampingFor(rigid, rigid.linear_damping));
                    box2d.b2Body_SetAngularDamping(record.id, dampingFor(rigid, rigid.angular_damping));
                    box2d.b2Body_SetGravityScale(record.id, rigid.gravity_scale);
                    box2d.b2Body_SetBullet(record.id, rigid.ccd);
                    box2d.b2Body_SetMotionLocks(record.id, .{
                        .linearX = false,
                        .linearY = false,
                        .angularZ = rigid.lock_rotation,
                    });
                    if (rigid.motion == .dynamic and previous.mass != rigid.mass) {
                        const density = @max(rigid.mass, 0.001) / @max(areaOf(scaledCollider(collider, transform)), 1.0e-4);
                        box2d.b2Shape_SetDensity(record.shape, density, true);
                    }
                    if (rigid.motion == .dynamic) box2d.b2Body_SetAwake(record.id, true);
                }
                if (rigid.motion != .dynamic) self.moveTo(record, transform);
                return;
            }
            self.removeEntity(entity);
        }
        self.createBody(entity, rigid, collider, transform, parent_origin) catch |err| {
            log.warn("entity {d}: no physics body ({s})", .{ entity, @errorName(err) });
        };
    }

    /// One static body per tile map, rebuilt only when the map, the rule, runtime
    /// tile edits (`edit_revision`), or the cell size changed.
    fn syncTilemap(self: *Box2dWorld, world: *const World, entity: Entity, tilemap: components.Tilemap, transform: Transform) void {
        var signature = ShapeSignature.of(.{ .motion = .static }, .{}, 0, .{ 1, 1, 1 });
        signature.tiles = tile_colliders.signature(tilemap);
        if (self.bodies.getPtr(entity)) |record| {
            if (std.meta.eql(record.signature, signature)) {
                record.seen = true;
                self.moveTo(record, transform);
                return;
            }
            self.removeEntity(entity);
        }
        const patch = world.getComponent(entity, @import("../assets/tilemap.zig").TilePatch);
        self.createTileBody(entity, tilemap, patch, transform, signature) catch |err| {
            log.warn("entity {d}: no tile colliders ({s})", .{ entity, @errorName(err) });
        };
    }

    fn createTileBody(
        self: *Box2dWorld,
        entity: Entity,
        tilemap: components.Tilemap,
        patch: ?*const @import("../assets/tilemap.zig").TilePatch,
        transform: Transform,
        signature: ShapeSignature,
    ) !void {
        var boxes: [tile_colliders.max_boxes]tile_colliders.Box = undefined;
        const count = tile_colliders.boxesOfPatched(&self.tiles, self.allocator, tilemap, patch, &boxes);
        if (count == 0) return;
        try self.bodies.ensureUnusedCapacity(self.allocator, 1);

        var body_def = box2d.b2DefaultBodyDef();
        body_def.type = box2d.b2_staticBody;
        body_def.position = .{ .x = transform.position[0], .y = transform.position[1] };
        body_def.rotation = box2d.b2MakeRot(angleOf(transform.rotation));
        body_def.userData = userData(entity);
        const body_id = box2d.b2CreateBody(self.world_id, &body_def);
        errdefer box2d.b2DestroyBody(body_id);

        var shape_def = box2d.b2DefaultShapeDef();
        shape_def.enableSensorEvents = true;
        shape_def.enableContactEvents = true;
        const layer = self.layer_matrix.indexOrDefault(tilemap.getSolidLayer());
        shape_def.filter.categoryBits = category_world | layerBit(layer);
        shape_def.filter.maskBits = category_character | layerMask(&self.layer_matrix, layer);

        var first: ?box2d.b2ShapeId = null;
        for (boxes[0..count]) |box| {
            const polygon = box2d.b2MakeOffsetBox(
                @max(box.half[0], min_extent),
                @max(box.half[1], min_extent),
                .{ .x = box.centre[0], .y = box.centre[1] },
                box2d.b2Rot_identity,
            );
            const shape_id = box2d.b2CreatePolygonShape(body_id, &shape_def, &polygon);
            if (first == null) first = shape_id;
        }
        self.bodies.putAssumeCapacity(entity, .{
            .id = body_id,
            .shape = first.?,
            .signature = signature,
            .motion = .static,
            .tuning = .{ .motion = .static },
            .depth = transform.position[2],
            .parent_origin = math.vec3_zero,
            .seen = true,
        });
        log.info("entity {d}: {d} tile collider box(es)", .{ entity, count });
    }

    fn createBody(
        self: *Box2dWorld,
        entity: Entity,
        rigid: RigidBody,
        collider: Collider,
        transform: Transform,
        parent_origin: ?math.Vec,
    ) !void {
        try self.bodies.ensureUnusedCapacity(self.allocator, 1);

        var body_def = box2d.b2DefaultBodyDef();
        body_def.type = switch (rigid.motion) {
            .static => box2d.b2_staticBody,
            .kinematic => box2d.b2_kinematicBody,
            .dynamic => box2d.b2_dynamicBody,
        };
        body_def.position = .{ .x = transform.position[0], .y = transform.position[1] };
        body_def.rotation = box2d.b2MakeRot(angleOf(transform.rotation));
        // Box2D damps a KINEMATIC body's velocity too, which would leave a
        // platform short of its Transform every step while its riders, carried
        // at the velocity it was given, walked off it (1 mm a second at 2 m/s
        // with the default 0.05). Damping is a dynamic body's air.
        body_def.linearDamping = dampingFor(rigid, rigid.linear_damping);
        body_def.angularDamping = dampingFor(rigid, rigid.angular_damping);
        body_def.gravityScale = rigid.gravity_scale;
        body_def.isBullet = rigid.ccd;
        body_def.motionLocks = .{ .linearX = false, .linearY = false, .angularZ = rigid.lock_rotation };
        body_def.userData = userData(entity);
        const body_id = box2d.b2CreateBody(self.world_id, &body_def);
        errdefer box2d.b2DestroyBody(body_id);

        const scaled_shape = scaledCollider(collider, transform);
        var shape_def = box2d.b2DefaultShapeDef();
        shape_def.material.friction = rigid.friction;
        shape_def.material.restitution = rigid.restitution;
        // Box2D has no mass, only density; give the shape the density that makes
        // its scaled area weigh what the component says.
        shape_def.density = @max(rigid.mass, 0.001) / @max(areaOf(scaled_shape), 1.0e-4);
        shape_def.isSensor = rigid.is_trigger;
        // Both flags default to false, and a sensor pair needs the flag on
        // *both* shapes, so everything this engine builds opts in.
        shape_def.enableSensorEvents = true;
        shape_def.enableContactEvents = true;
        // Structural bit plus the project layer's, and a mask that is every
        // layer this one still collides with (`physics/layers.zig`).
        const layer = self.layer_matrix.indexOrDefault(collider.getLayer());
        shape_def.filter.categoryBits = category_world | layerBit(layer);
        shape_def.filter.maskBits = category_character | layerMask(&self.layer_matrix, layer);
        // One-way platforms are decided per contact, and Box2D only asks about
        // shapes that opted in.
        shape_def.enableCustomFiltering = collider.one_way;

        const shape_id = try makeShape(body_id, &shape_def, scaled_shape);
        const one_way_normal = rotateNormal(angleOf(transform.rotation), collider.one_way_normal);
        self.bodies.putAssumeCapacity(entity, .{
            .one_way = collider.one_way,
            .one_way_normal = one_way_normal,
            .id = body_id,
            .shape = shape_id,
            .signature = ShapeSignature.of(rigid, collider, layer, shapeScale(collider, transform)),
            .motion = rigid.motion,
            .tuning = rigid,
            .depth = transform.position[2],
            .parent_origin = parent_origin orelse math.vec3_zero,
            .seen = true,
        });
    }

    fn moveTo(self: *Box2dWorld, record: *BodyRecord, transform: Transform) void {
        _ = self;
        const current = box2d.b2Body_GetPosition(record.id);
        const angle = angleOf(transform.rotation);
        const dx = @as(f32, @floatCast(current.x)) - transform.position[0];
        const dy = @as(f32, @floatCast(current.y)) - transform.position[1];
        const moved = @abs(dx) > position_epsilon or
            @abs(dy) > position_epsilon or
            @abs(box2d.b2Rot_GetAngle(box2d.b2Body_GetRotation(record.id)) - angle) > position_epsilon;
        if (!moved) {
            // Still means still: a kinematic body keeps the velocity it was
            // moved with, and would sail one step past its stop and rock there.
            if (record.motion == .kinematic) holdStill(record.id);
            return;
        }
        record.depth = transform.position[2];
        // **Moving platforms**, as in 3D: a KINEMATIC body driven from the ECS
        // (a `Mover`, a script) is given the velocity that takes it to its
        // Transform in one step rather than teleported, so a character standing
        // on it is carried and friction carries a crate. A stride too long to
        // be motion is still a teleport.
        if (record.motion == .kinematic and @sqrt(dx * dx + dy * dy) <= max_kinematic_stride) {
            // Awake first: Box2D will not move a sleeping body that is asked
            // for a slow start (it reads as sleepy and returns).
            if (!box2d.b2Body_IsAwake(record.id)) box2d.b2Body_SetAwake(record.id, true);
            box2d.b2Body_SetTargetTransform(record.id, .{
                .p = .{ .x = transform.position[0], .y = transform.position[1] },
                .q = box2d.b2MakeRot(angle),
            }, physics_step, true);
            return;
        }
        box2d.b2Body_SetTransform(
            record.id,
            .{ .x = transform.position[0], .y = transform.position[1] },
            box2d.b2MakeRot(angle),
        );
        if (record.motion == .kinematic) holdStill(record.id);
    }

    /// The damping a body is built with: its own when the solver moves it,
    /// none when its Transform does (see `createBody`).
    fn dampingFor(rigid: RigidBody, damping: f32) f32 {
        return if (rigid.motion == .dynamic) damping else 0;
    }

    /// Zero a kinematic body's velocities (only when they are not already).
    fn holdStill(id: box2d.b2BodyId) void {
        const linear = box2d.b2Body_GetLinearVelocity(id);
        if (linear.x == 0 and linear.y == 0 and box2d.b2Body_GetAngularVelocity(id) == 0) return;
        box2d.b2Body_SetLinearVelocity(id, .{ .x = 0, .y = 0 });
        box2d.b2Body_SetAngularVelocity(id, 0);
    }

    /// The step a kinematic body is moved to its Transform in: one fixed step,
    /// the interval `sync` runs at (`physics.fixed_dt`).
    const physics_step: f32 = 1.0 / 60.0;

    /// Farther than this in one step and a kinematic body is put there, not
    /// moved there (60 m/s is not a platform anyone stands on) — the 3D rule.
    const max_kinematic_stride: f32 = 1.0;

    /// **Where a point riding `entity` goes this step**: the displacement over
    /// `dt` of a point fixed to that body, from its linear and angular velocity
    /// — exactly round the body's centre, not along the tangent, so a rider
    /// near the rim of a tilting platform stays on its spot. Zero for anything
    /// that does not move; null when the entity has no body here.
    fn carryAt(self: *const Box2dWorld, entity: Entity, x: f32, y: f32, dt: f32) ?[2]f32 {
        if (entity == ground_none) return null;
        const record = self.bodies.getPtr(entity) orelse return null;
        if (record.motion == .static) return .{ 0, 0 };
        const centre = box2d.b2Body_GetWorldCenter(record.id);
        const velocity = box2d.b2Body_GetLinearVelocity(record.id);
        const spin = box2d.b2Body_GetAngularVelocity(record.id);
        const arm_x = x - @as(f32, @floatCast(centre.x));
        const arm_y = y - @as(f32, @floatCast(centre.y));
        const cosine = @cos(spin * dt);
        const sine = @sin(spin * dt);
        return .{
            velocity.x * dt + (cosine * arm_x - sine * arm_y) - arm_x,
            velocity.y * dt + (sine * arm_x + cosine * arm_y) - arm_y,
        };
    }

    fn removeEntity(self: *Box2dWorld, entity: Entity) void {
        if (!self.bodies.contains(entity)) return;
        box2d_joints.dropTouching(self, entity);
        box2d_vehicles.drop(self, entity);
        const record = self.bodies.getPtr(entity) orelse return;
        box2d.b2DestroyBody(record.id);
        _ = self.bodies.remove(entity);
        self.touching.removeEntity(self.allocator, entity);
    }

    // ─── Characters ─────────────────────────────────────────────────────

    fn syncCharacter(
        self: *Box2dWorld,
        entity: Entity,
        body: CharacterBody,
        transform: Transform,
        parent_origin: ?math.Vec,
    ) void {
        const signature = CharacterSignature{ .radius = body.radius, .height = body.height };
        if (self.characters.getPtr(entity)) |record| {
            if (std.meta.eql(record.signature, signature)) {
                record.seen = true;
                record.tuning = body;
                // A character is driven, like a dynamic body: same rule.
                self.noteParentMotion(entity, record.parent_origin, parent_origin);
                record.parent_origin = parent_origin orelse math.vec3_zero;
                const teleported =
                    @abs(transform.position[0] - record.last_written[0]) > position_epsilon or
                    @abs(transform.position[1] - record.last_written[1]) > position_epsilon;
                if (teleported) {
                    box2d.b2Body_SetTransform(
                        record.id,
                        .{ .x = transform.position[0], .y = transform.position[1] },
                        box2d.b2Rot_identity,
                    );
                    record.last_written = transform.position;
                    record.vertical = 0;
                    record.frame = .{ 0, 0 };
                }
                return;
            }
            self.removeCharacter(entity);
        }
        self.createCharacter(entity, body, transform, parent_origin) catch |err| {
            log.warn("entity {d}: no character ({s})", .{ entity, @errorName(err) });
        };
    }

    fn createCharacter(
        self: *Box2dWorld,
        entity: Entity,
        body: CharacterBody,
        transform: Transform,
        parent_origin: ?math.Vec,
    ) !void {
        try self.characters.ensureUnusedCapacity(self.allocator, 1);

        var body_def = box2d.b2DefaultBodyDef();
        // Kinematic: this file decides where the character goes, so the solver
        // never fights it and nothing can push it.
        body_def.type = box2d.b2_kinematicBody;
        body_def.position = .{ .x = transform.position[0], .y = transform.position[1] };
        body_def.userData = userData(entity);
        const body_id = box2d.b2CreateBody(self.world_id, &body_def);
        errdefer box2d.b2DestroyBody(body_id);

        var shape_def = box2d.b2DefaultShapeDef();
        shape_def.density = 1.0;
        shape_def.enableSensorEvents = true;
        shape_def.enableContactEvents = true;
        // Its own category, so the character's own probes never hit it.
        const layer = self.layer_matrix.indexOrDefault(body.getLayer());
        shape_def.filter.categoryBits = category_character | layerBit(layer);
        shape_def.filter.maskBits = layerMask(&self.layer_matrix, layer) |
            (if (body.collide_characters) category_character else 0);

        // One that starts down, or was down when its capsule was rebuilt, is
        // down from the first step, as in 3D.
        const stature = if (body.crouch or body.isCrouched()) body.crouchedHeight() else body.height;
        const capsule = characterCapsule(body, stature);
        const shape_id = box2d.b2CreateCapsuleShape(body_id, &shape_def, &capsule);

        self.characters.putAssumeCapacity(entity, .{
            .id = body_id,
            .shape = shape_id,
            .signature = .{ .radius = body.radius, .height = body.height },
            .tuning = body,
            .layer = layer,
            .stature = stature,
            .depth = transform.position[2],
            .last_written = transform.position,
            .parent_origin = parent_origin orelse math.vec3_zero,
            .seen = true,
        });
    }

    /// The capsule of a character that is `stature` tall: centred on the body
    /// standing, and from the same feet crouched.
    fn characterCapsule(body: CharacterBody, stature: f32) box2d.b2Capsule {
        const radius = @max(body.radius, min_extent);
        const half = @max((stature - 2 * radius) * 0.5, min_extent);
        const centre = (stature - body.height) * 0.5;
        return .{
            .center1 = .{ .x = 0, .y = centre - half },
            .center2 = .{ .x = 0, .y = centre + half },
            .radius = radius,
        };
    }

    /// **Crouching**, the rule of the 3D side: down at once, up only where the
    /// taller capsule fits, asked again every step until it does.
    fn applyCrouch(self: *Box2dWorld, record: *CharacterRecord) void {
        const wanted = record.tuning.askedHeight();
        if (wanted == record.stature) return;
        if (wanted > record.stature and self.overhead(record, wanted)) return;
        setStature(record, wanted);
    }

    fn setStature(record: *CharacterRecord, height: f32) void {
        const capsule = characterCapsule(record.tuning, height);
        box2d.b2Shape_SetCapsule(record.shape, &capsule);
        record.stature = height;
    }

    /// Whether something solid is in what the capsule would take up above
    /// itself by growing to `height`: the same things a head probe stops at
    /// (no trigger, no other character, no ignored layer, no one-way
    /// platform). It starts above the step the character can climb and the
    /// slope it stands on, which the capsule of this ray-probed controller
    /// overlaps while nothing is wrong.
    fn overhead(self: *Box2dWorld, record: *const CharacterRecord, height: f32) bool {
        const tuning = record.tuning;
        const radius = @max(tuning.radius, min_extent);
        const feet = -@max(tuning.height * 0.5, radius);
        const top = @max(height - radius, radius);
        const slope = radius / @max(record.ground_normal[1], 0.1);
        const bottom = @min(@max(@max(record.stature - radius, radius + @max(tuning.step_height, 0)), slope), top);
        var proxy = std.mem.zeroes(box2d.b2ShapeProxy);
        proxy.points[0] = .{ .x = 0, .y = feet + bottom };
        proxy.points[1] = .{ .x = 0, .y = feet + top };
        proxy.count = 2;
        proxy.radius = @max(radius - skin, min_extent);
        const Context = struct {
            world: *const Box2dWorld,
            layer_mask: u32,
            found: bool = false,

            fn visit(shape: box2d.b2ShapeId, raw_ctx: ?*anyopaque) callconv(.c) bool {
                const ctx: *@This() = @ptrCast(@alignCast(raw_ctx orelse return false));
                const entity = ctx.world.solidToCharacter(shape, ctx.layer_mask) orelse return true;
                if (ctx.world.bodies.getPtr(entity)) |body| {
                    if (body.one_way) return true;
                }
                ctx.found = true;
                return false;
            }
        };
        var ctx = Context{ .world = self, .layer_mask = self.layer_matrix.maskBits(record.layer) };
        _ = box2d.b2World_OverlapShape(self.world_id, box2d.b2Body_GetPosition(record.id), &proxy, everything_filter, Context.visit, &ctx);
        return ctx.found;
    }

    /// The entity of a shape that can stop a character on a layer with this
    /// mask; null for a trigger, another character and an ignored layer.
    fn solidToCharacter(_: *const Box2dWorld, shape: box2d.b2ShapeId, layer_mask: u32) ?Entity {
        if (box2d.b2Shape_IsSensor(shape)) return null;
        const shape_filter = box2d.b2Shape_GetFilter(shape);
        if (shape_filter.categoryBits & category_character != 0) return null;
        const shape_layer_bits: u32 = @truncate(shape_filter.categoryBits >> 8);
        if (shape_layer_bits != 0 and (shape_layer_bits & layer_mask) == 0) return null;
        return entityOfShape(shape);
    }

    fn removeCharacter(self: *Box2dWorld, entity: Entity) void {
        const record = self.characters.getPtr(entity) orelse return;
        box2d.b2DestroyBody(record.id);
        _ = self.characters.remove(entity);
        self.touching.removeEntity(self.allocator, entity);
    }

    /// Move every character. Box2D has no character controller, so this is the
    /// classic kinematic recipe: integrate gravity by hand, probe downwards for
    /// the floor and forwards for a wall, then express the whole correction as
    /// the velocity the solver should carry it at for one step.
    ///
    /// In entity order (docs/PHYSICS.md → "Determinism"): two characters
    /// pushing one crate push it in the order they step, and the map's own
    /// order hangs on its history (which characters came and went, how far it
    /// grew), so a replay could end somewhere else.
    fn stepCharacters(self: *Box2dWorld, dt: f32) void {
        if (self.sortCharacters()) {
            for (self.step_order.items) |entity| {
                if (self.characters.getPtr(entity)) |record| self.stepCharacter(record, dt);
            }
        } else {
            // No memory for the list: map order this frame rather than none.
            var entries = self.characters.valueIterator();
            while (entries.next()) |record| self.stepCharacter(record, dt);
        }
        self.separateCharacters();
    }

    /// Fill `step_order` with every character, lowest entity first; false
    /// when it cannot grow.
    fn sortCharacters(self: *Box2dWorld) bool {
        self.step_order.clearRetainingCapacity();
        self.step_order.ensureTotalCapacity(self.allocator, self.characters.count()) catch return false;
        var keys = self.characters.keyIterator();
        while (keys.next()) |key| self.step_order.appendAssumeCapacity(key.*);
        std.mem.sort(Entity, self.step_order.items, {}, std.sort.asc(Entity));
        return true;
    }

    /// **Character versus character.** Neither engine's character controller
    /// sees another character — the body that gives one presence in the world
    /// is a sensor, and a sensor stops nothing — so the one rule a crowd needs
    /// is written here instead: two capsules that overlap are pushed apart
    /// along the line between them, half the overlap each.
    ///
    /// Both have to want it (`CharacterBody.collide_characters`), so a ghost
    /// still walks through. The pass is O(n²) over characters, which is the
    /// right shape for the tens of them a game of this size has, and it runs in
    /// entity order so two runs of the same game separate them identically.
    fn separateCharacters(self: *Box2dWorld) void {
        var ordered: [max_separated]Entity = undefined;
        const count = self.orderedCharacters(&ordered);
        for (0..count) |first| {
            for (first + 1..count) |second| {
                self.separatePair(ordered[first], ordered[second]);
            }
        }
    }

    /// The lowest `out.len` characters, by entity id, so the pass is stable
    /// (the first ones the map handed over would hang on its history).
    fn orderedCharacters(self: *Box2dWorld, out: []Entity) usize {
        var count: usize = 0;
        var keys = self.characters.keyIterator();
        while (keys.next()) |key| count = keepLowest(out, count, key.*);
        std.mem.sort(Entity, out[0..count], {}, std.sort.asc(Entity));
        return count;
    }

    fn separatePair(self: *Box2dWorld, first: Entity, second: Entity) void {
        const left = self.characters.getPtr(first) orelse return;
        const right = self.characters.getPtr(second) orelse return;
        if (!left.tuning.collide_characters or !right.tuning.collide_characters) return;
        const here = box2d.b2Body_GetPosition(left.id);
        const there = box2d.b2Body_GetPosition(right.id);
        var dx: f32 = @floatCast(there.x - here.x);
        var dy: f32 = @floatCast(there.y - here.y);
        const gap = left.tuning.radius + right.tuning.radius;
        var distance = @sqrt(dx * dx + dy * dy);
        if (distance >= gap) return;
        if (distance < 1.0e-4) {
            // Exactly on top of each other: pick a direction rather than
            // dividing by zero, and do it the same way every run.
            dx = if (first < second) -1 else 1;
            dy = 0;
            distance = 1;
        }
        const push = (gap - distance) * 0.5 / distance;
        box2d.b2Body_SetTransform(left.id, .{ .x = here.x - dx * push, .y = here.y - dy * push }, box2d.b2Body_GetRotation(left.id));
        box2d.b2Body_SetTransform(right.id, .{ .x = there.x + dx * push, .y = there.y + dy * push }, box2d.b2Body_GetRotation(right.id));
        left.last_written = math.vec3(@floatCast(here.x - dx * push), @floatCast(here.y - dy * push), left.last_written[2]);
        right.last_written = math.vec3(@floatCast(there.x + dx * push), @floatCast(there.y + dy * push), right.last_written[2]);
    }

    /// Most characters one separation pass considers.
    const max_separated: usize = 64;

    /// The fastest a character pushes a crate: Box2D's own speed limit
    /// (`b2DefaultWorldDef().maximumLinearSpeed`, 400 m/s), past which the
    /// solver would clamp the crate anyway.
    const max_push_speed: f32 = 400;

    fn stepCharacter(self: *Box2dWorld, record: *CharacterRecord, dt: f32) void {
        self.applyCrouch(record);
        const tuning = record.tuning;
        const radius = @max(tuning.radius, min_extent);
        const half_height = @max(tuning.height * 0.5, radius);
        // Crouched, the top is lower and the feet are where they were, so the
        // middle of the capsule is below the position. All zero standing.
        const drop = @max(tuning.height - record.stature, 0);
        const top_height = half_height - drop;
        const half_now = half_height - drop * 0.5;

        const start = box2d.b2Body_GetPosition(record.id);
        const from_x: f32 = @floatCast(start.x);
        const from_y: f32 = @floatCast(start.y);

        // **The frame it moves in** (docs/PHYSICS.md -> "Moving platforms").
        // Standing on something, the step carries it exactly as far as that
        // spot of the ground goes this step — a lift's, a sliding crate's,
        // round the centre of a platform that tilts — and in the air it keeps
        // the motion it left its last ground with until it lands. The game's
        // `move` and `jump` are its own motion on top.
        const was_grounded = record.grounded;
        var carry = [2]f32{ record.frame[0] * dt, record.frame[1] * dt };
        if (was_grounded) {
            carry = self.carryAt(record.ground_entity, from_x, from_y - half_height, dt) orelse .{ 0, 0 };
            record.frame = .{ carry[0] / dt, carry[1] / dt };
        }

        record.vertical += self.gravity[1] * tuning.gravity_scale * dt;
        if (record.pending_vertical) |speed| {
            record.vertical = speed;
            record.pending_vertical = null;
        }

        // Horizontal first, so the ground probe runs where the character is
        // going rather than where it was. Cast both at waist (clears `step_height`)
        // and near head height so overhangs cannot be walked through, skipping
        // triggers, ignored layers and one-way platforms.
        record.wall_touching = false;
        record.wall_entity = ground_none;
        record.wall_normal = math.vec3_zero;
        var to_x = from_x + record.desired[0] * dt + carry[0];
        const stride = to_x - from_x;
        if (@abs(stride) > 1.0e-6) {
            const direction: f32 = if (stride > 0) 1 else -1;
            const reach = radius + @abs(stride);
            const waist_y = from_y - half_height + @max(tuning.step_height, skin) + skin;
            const head_y = from_y + top_height - @min(radius * 0.5, half_now * 0.5);
            const waist_hit = self.probeCharacter(record.layer, from_x, waist_y, direction, 0, reach, false, from_y - half_height);
            const head_hit = if (head_y > waist_y + skin)
                self.probeCharacter(record.layer, from_x, head_y, direction, 0, reach, false, from_y - half_height)
            else
                null;
            const hit = if (waist_hit != null and head_hit != null)
                (if (waist_hit.?.distance <= head_hit.?.distance) waist_hit else head_hit)
            else
                (waist_hit orelse head_hit);
            if (hit) |wall_hit| {
                record.wall_touching = true;
                record.wall_entity = wall_hit.entity;
                record.wall_normal = wall_hit.normal;
                // Push dynamic crates so 2D characters interact with physics props.
                if (self.bodies.getPtr(wall_hit.entity)) |hit_body| {
                    if (hit_body.motion == .dynamic) {
                        // No faster than Box2D lets any body go: a speed past
                        // that (2e38 from a script) made an infinite impulse,
                        // and the next step's solver asserted on the crate.
                        const push_speed = @min(@abs(record.desired[0]), max_push_speed);
                        const push_impulse = @min(@max(tuning.mass, 1.0), 100.0) * push_speed * dt * 2.0;
                        box2d.b2Body_ApplyLinearImpulse(
                            hit_body.id,
                            .{ .x = direction * push_impulse, .y = 0 },
                            .{ .x = wall_hit.point[0], .y = wall_hit.point[1] },
                            true,
                        );
                    }
                }
                // Against where the wall will BE: one riding the platform too
                // moves on by its own carry.
                const wall = self.carryAt(wall_hit.entity, wall_hit.point[0], wall_hit.point[1], dt) orelse [2]f32{ 0, 0 };
                to_x = wall_hit.point[0] + wall[0] - direction * (radius + skin);
            }
        }

        // Vertical motion: ceiling probe when rising, floor probe when falling/standing.
        var to_y = from_y + record.vertical * dt + carry[1];
        record.grounded = false;
        record.ground_entity = ground_none;
        record.ground_normal = math.vec3(0, 1, 0);
        if (record.vertical > 0) {
            const rise = @max(to_y - from_y, 0);
            const ceiling_reach = half_now + rise + skin;
            if (self.probeCharacter(record.layer, to_x, from_y - drop * 0.5, 0, 1, ceiling_reach, false, from_y - half_height)) |hit| {
                if (hit.normal[1] < -0.5) {
                    const ceiling = self.carryAt(hit.entity, hit.point[0], hit.point[1], dt) orelse [2]f32{ 0, 0 };
                    const limit_y = hit.point[1] + ceiling[1] - top_height - skin;
                    if (to_y > limit_y) {
                        to_y = limit_y;
                        record.vertical = 0;
                    }
                }
            }
        } else {
            const fall = @max(from_y - to_y, 0);
            const reach = half_now + fall + skin;
            // On a platform, look where it stands ON it: the platform is still
            // where the step began, and the carry is about to move both.
            var look_x = if (was_grounded) to_x - carry[0] else to_x;
            // **Slopes.** A surface counts as ground only when it is
            // shallower than `max_slope_deg`; anything steeper is a wall
            // the character slides down. Same rule as the 3D solver's, and
            // the one that stops a player standing on a cliff face. (Flat is
            // ground whatever the limit.)
            const limit = @min(@cos(std.math.degreesToRadians(@max(tuning.max_slope_deg, 0))), 0.9998);
            var below = self.probeCharacter(record.layer, look_x, from_y - drop * 0.5, 0, -1, reach, true, from_y - half_height);
            if (below) |hit| {
                // Walking up one is no way at all: the step is not taken, and
                // what counts is what is under the character where it is.
                const own_stride = to_x - from_x - carry[0];
                if (hit.normal[1] < limit and hit.point[1] + half_height >= to_y and own_stride * hit.normal[0] < 0) {
                    to_x = from_x + carry[0];
                    look_x = if (was_grounded) from_x else to_x;
                    below = self.probeCharacter(record.layer, look_x, from_y - drop * 0.5, 0, -1, reach, true, from_y - half_height);
                }
            }
            if (below) |hit| {
                const surface = self.carryAt(hit.entity, hit.point[0], hit.point[1], dt) orelse [2]f32{ 0, 0 };
                const resting = hit.point[1] + surface[1] + half_height;
                if (hit.normal[1] <= 1.0e-3) {
                    // Nothing to stand on or slide down: the ray began inside
                    // a shape, which Box2D answers with no normal at all.
                } else if (resting >= to_y and hit.normal[1] < limit) {
                    const slid = self.slideCharacter(record, hit, .{ from_x, from_y }, .{ to_x, resting }, look_x, dt);
                    to_x = slid[0];
                    to_y = slid[1];
                } else if (resting >= to_y) {
                    to_y = resting;
                    record.vertical = 0;
                    record.grounded = true;
                    // **What am I standing on**: the probe already knows.
                    record.ground_entity = hit.entity;
                    record.ground_normal = hit.normal;
                    // …and how fast it moves, the frame from now on (a landing
                    // drops the motion it left its last ground with).
                    record.frame = .{ surface[0] / dt, surface[1] / dt };
                }
            }
        }

        // A kinematic body is moved by its velocity, not by `SetTransform`,
        // which would destroy and rebuild every contact it has.
        box2d.b2Body_SetLinearVelocity(record.id, .{
            .x = (to_x - from_x) / dt,
            .y = (to_y - from_y) / dt,
        });
    }

    /// One step down a surface too steep to stand on (`hit`, found under
    /// `look_x`), from where the character touches it (`contact`, its middle):
    /// gravity's share along the slope, so it goes faster as it goes, until
    /// something stops it. Answers where the step ends, its middle.
    fn slideCharacter(self: *const Box2dWorld, record: *CharacterRecord, hit: RaycastHit, from: [2]f32, contact: [2]f32, look_x: f32, dt: f32) [2]f32 {
        const tuning = record.tuning;
        const radius = @max(tuning.radius, min_extent);
        const half_height = @max(tuning.height * 0.5, radius);
        const drop = @max(tuning.height - record.stature, 0);
        const across = hit.normal[0];
        const up = hit.normal[1];
        // `vertical` had the whole of gravity added this step. One on the
        // surface already keeps its speed and only the part of the pull that
        // runs along the slope; one that lands keeps the part of its fall.
        const under = hit.point[1] - (from[0] - look_x) * across / up;
        if (from[1] - half_height - under < skin * 4) {
            record.vertical = @min(record.vertical - self.gravity[1] * tuning.gravity_scale * dt * up * up, 0);
        } else {
            record.vertical *= across * across;
        }
        var down = record.vertical * dt;
        var along = -down * up / across;
        const direction: f32 = if (across > 0) 1 else -1;
        const waist_y = contact[1] - half_height + @max(tuning.step_height, skin) + skin;
        if (self.probeCharacter(record.layer, contact[0], waist_y, direction, 0, radius + skin + @abs(along), false, contact[1] - half_height)) |wall| {
            const room = @max(wall.distance - radius - skin, 0);
            if (room < @abs(along)) {
                along = direction * room;
                down = -along * across / up;
                record.vertical = 0;
            }
        }
        var end = [2]f32{ contact[0] + along, contact[1] + down };
        // The foot of the slope, or another rising against it.
        const origin_y = from[1] - drop * 0.5;
        const reach = origin_y - (end[1] - half_height);
        if (self.probeCharacter(record.layer, end[0], origin_y, 0, -1, reach, true, from[1] - half_height)) |foot| {
            if (foot.point[1] + half_height > end[1] + skin) {
                end[1] = foot.point[1] + half_height;
                record.vertical = 0;
            }
        }
        return end;
    }

    /// Character-aware ray probe: skips sensors/triggers, characters, layers
    /// ignored by `layer`, and one-way platforms approached from the wrong side.
    fn probeCharacter(
        self: *const Box2dWorld,
        layer: u8,
        origin_x: f32,
        origin_y: f32,
        direction_x: f32,
        direction_y: f32,
        distance: f32,
        allow_one_way: bool,
        feet_y: f32,
    ) ?RaycastHit {
        if (distance <= 0) return null;
        const Context = struct {
            world: *const Box2dWorld,
            layer_mask: u32,
            allow_one_way: bool,
            feet_y: f32,
            distance: f32,
            best_fraction: f32 = 2.0,
            best_hit: ?RaycastHit = null,

            fn visit(shape: box2d.b2ShapeId, point: box2d.b2Vec2, normal: box2d.b2Vec2, fraction: f32, raw_ctx: ?*anyopaque) callconv(.c) f32 {
                const ctx: *@This() = @ptrCast(@alignCast(raw_ctx orelse return 0));
                const entity = ctx.world.solidToCharacter(shape, ctx.layer_mask) orelse return -1;
                if (ctx.world.bodies.getPtr(entity)) |record| {
                    if (record.one_way) {
                        if (!ctx.allow_one_way) return -1;
                        const alignment = normal.x * record.one_way_normal[0] + normal.y * record.one_way_normal[1];
                        if (alignment <= 0.1) return -1;
                        if (ctx.feet_y < @as(f32, @floatCast(point.y)) - skin * 2.0) return -1;
                    }
                }
                if (fraction < ctx.best_fraction) {
                    ctx.best_fraction = fraction;
                    ctx.best_hit = .{
                        .entity = entity,
                        .point = math.vec3(@floatCast(point.x), @floatCast(point.y), 0),
                        .normal = math.vec3(normal.x, normal.y, 0),
                        .distance = ctx.distance * fraction,
                    };
                }
                return fraction;
            }
        };
        var ctx = Context{
            .world = self,
            .layer_mask = self.layer_matrix.maskBits(layer),
            .allow_one_way = allow_one_way,
            .feet_y = feet_y,
            .distance = distance,
        };
        _ = box2d.b2World_CastRay(
            self.world_id,
            .{ .x = origin_x, .y = origin_y },
            .{ .x = direction_x * distance, .y = direction_y * distance },
            everything_filter,
            Context.visit,
            &ctx,
        );
        return ctx.best_hit;
    }

    // ─── State (docs/PHYSICS.md → "Saving and restoring the simulation") ─

    pub const StateError = state_mod.Error || error{OutOfMemory};

    /// **Box2D's answer**: v3 has no state recorder, so this is every body's
    /// transform, velocities, sleep and the forces waiting for its next step
    /// (and each character's controller, each joint's value, the pairs
    /// touching), restored through the public setters. What it cannot bring
    /// back is the solver's warm-start cache — the last step's contact
    /// impulses — so a restored run re-simulates to the same places within
    /// the solver's tolerance, not bit for bit (`gate26a_tests.zig` measures
    /// it). A restore with no step between it and the save does go on bit for
    /// bit: it calls no setter on a body that has nothing to put back. The
    /// body set must be the one saved, as in 3D.
    pub fn saveState(self: *Box2dWorld, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var out = try state_mod.Writer.init(allocator, .two_d);
        errdefer out.deinit();
        const scratch = self.allocator;

        const bodies = try state_mod.sortedKeys(BodyRecord, scratch, &self.bodies);
        defer scratch.free(bodies);
        try out.word(@intCast(bodies.len));
        for (bodies) |entity| {
            const record = self.bodies.getPtr(entity).?;
            try out.word(entity);
            try out.long(bodyKey(record.id));
            try writeBodyState(&out, record.id);
            const push: Push = if (self.isPushed(record)) record.push else .{};
            try out.boolean(push.step != 0);
            for (push.force) |axis| try out.float(axis);
            try out.float(push.torque);
        }

        const characters = try state_mod.sortedKeys(CharacterRecord, scratch, &self.characters);
        defer scratch.free(characters);
        try out.word(@intCast(characters.len));
        for (characters) |entity| {
            const record = self.characters.getPtr(entity).?;
            try out.word(entity);
            try out.long(bodyKey(record.id));
            try writeBodyState(&out, record.id);
            try out.vec3(record.desired);
            try out.boolean(record.pending_vertical != null);
            try out.float(record.pending_vertical orelse 0);
            try out.float(record.vertical);
            try out.boolean(record.grounded);
            try out.word(record.ground_entity);
            try out.vec3(record.ground_normal);
            try out.boolean(record.wall_touching);
            try out.word(record.wall_entity);
            try out.vec3(record.wall_normal);
            try out.vec3(record.last_written);
            try out.float(record.frame[0]);
            try out.float(record.frame[1]);
            try out.float(record.stature);
        }

        const joints = try state_mod.sortedKeys(box2d_joints.Record, scratch, &self.joints);
        defer scratch.free(joints);
        try out.word(@intCast(joints.len));
        for (joints) |entity| {
            const record = self.joints.getPtr(entity).?;
            try out.word(entity);
            try out.boolean(record.id != null);
            try out.boolean(record.broken);
            try out.float(record.value);
        }

        const vehicles = try state_mod.sortedKeys(box2d_vehicles.Record, scratch, &self.vehicles);
        defer scratch.free(vehicles);
        try out.word(@intCast(vehicles.len));
        for (vehicles) |entity| {
            const record = self.vehicles.getPtr(entity).?;
            try out.word(entity);
            try out.float(record.committed);
            try out.word(record.wheel_count);
            for (record.wheels()) |wheel| try writeBodyState(&out, wheel);
        }

        const pairs = try scratch.alloc(u64, self.touching.pairs.count());
        defer scratch.free(pairs);
        var pair_index: usize = 0;
        var pair_keys = self.touching.pairs.keyIterator();
        while (pair_keys.next()) |key| : (pair_index += 1) pairs[pair_index] = key.*;
        std.mem.sort(u64, pairs, {}, std.sort.asc(u64));
        try out.word(@intCast(pairs.len));
        for (pairs) |pair| try out.long(pair);
        return out.finish();
    }

    fn writeBodyState(out: *state_mod.Writer, id: box2d.b2BodyId) error{OutOfMemory}!void {
        const position = box2d.b2Body_GetPosition(id);
        const rotation = box2d.b2Body_GetRotation(id);
        const velocity = box2d.b2Body_GetLinearVelocity(id);
        try out.double(@floatCast(position.x));
        try out.double(@floatCast(position.y));
        try out.float(rotation.c);
        try out.float(rotation.s);
        try out.float(velocity.x);
        try out.float(velocity.y);
        try out.float(box2d.b2Body_GetAngularVelocity(id));
        try out.boolean(box2d.b2Body_IsAwake(id));
    }

    fn readBodyState(in: *state_mod.Reader, id: box2d.b2BodyId) state_mod.Error!void {
        const x = try in.double();
        const y = try in.double();
        const c = try in.float();
        const s = try in.float();
        const vx = try in.float();
        const vy = try in.float();
        const spin = try in.float();
        const awake = try in.boolean();
        // Only what differs: `SetTransform` works the centre of the body out
        // again, a rounding away from where the solver had it.
        const position = box2d.b2Body_GetPosition(id);
        const rotation = box2d.b2Body_GetRotation(id);
        if (position.x != @as(@TypeOf(position.x), @floatCast(x)) or position.y != @as(@TypeOf(position.y), @floatCast(y)) or rotation.c != c or rotation.s != s)
            box2d.b2Body_SetTransform(id, .{ .x = @floatCast(x), .y = @floatCast(y) }, .{ .c = c, .s = s });
        const velocity = box2d.b2Body_GetLinearVelocity(id);
        if (velocity.x != vx or velocity.y != vy) box2d.b2Body_SetLinearVelocity(id, .{ .x = vx, .y = vy });
        if (box2d.b2Body_GetAngularVelocity(id) != spin) box2d.b2Body_SetAngularVelocity(id, spin);
        if (box2d.b2Body_IsAwake(id) != awake) box2d.b2Body_SetAwake(id, awake);
    }

    /// Whether forces wait for this body's next step.
    fn isPushed(self: *const Box2dWorld, record: *const BodyRecord) bool {
        return record.push.step == self.next_step;
    }

    /// Note a force given to a body for its next step.
    fn notePush(self: *const Box2dWorld, record: *BodyRecord, force: [2]f32, torque: f32) void {
        if (!self.isPushed(record)) record.push = .{ .step = self.next_step };
        for (&record.push.force, force) |*sum, axis| sum.* += axis;
        record.push.torque += torque;
    }

    /// Back to a saved state; refused untouched when the body set differs.
    pub fn restoreState(self: *Box2dWorld, bytes: []const u8) StateError!void {
        var check = try state_mod.Reader.init(bytes, .two_d);
        const body_count = try check.word();
        if (body_count != self.bodies.count()) return error.StateMismatch;
        for (0..body_count) |_| {
            const entity = try check.word();
            const key = try check.long();
            const record = self.bodies.getPtr(entity) orelse return error.StateMismatch;
            if (bodyKey(record.id) != key) return error.StateMismatch;
            try skipBodyState(&check);
            _ = try check.boolean();
            for (0..3) |_| _ = try check.float();
        }
        const character_count = try check.word();
        if (character_count != self.characters.count()) return error.StateMismatch;
        for (0..character_count) |_| {
            const entity = try check.word();
            const key = try check.long();
            const record = self.characters.getPtr(entity) orelse return error.StateMismatch;
            if (bodyKey(record.id) != key) return error.StateMismatch;
            try skipBodyState(&check);
            _ = try check.vec3();
            _ = try check.boolean();
            _ = try check.float();
            _ = try check.float();
            _ = try check.boolean();
            _ = try check.word();
            _ = try check.vec3();
            _ = try check.boolean();
            _ = try check.word();
            _ = try check.vec3();
            _ = try check.vec3();
            _ = try check.float();
            _ = try check.float();
            _ = try check.float();
        }
        const joint_count = try check.word();
        if (joint_count != self.joints.count()) return error.StateMismatch;
        for (0..joint_count) |_| {
            const entity = try check.word();
            const has_joint = try check.boolean();
            const record = self.joints.getPtr(entity) orelse return error.StateMismatch;
            if (has_joint != (record.id != null)) return error.StateMismatch;
            _ = try check.boolean();
            _ = try check.float();
        }
        const vehicle_count = try check.word();
        if (vehicle_count != self.vehicles.count()) return error.StateMismatch;
        for (0..vehicle_count) |_| {
            const record = self.vehicles.getPtr(try check.word()) orelse return error.StateMismatch;
            _ = try check.float();
            if (try check.word() != record.wheel_count) return error.StateMismatch;
            for (record.wheels()) |_| try skipBodyState(&check);
        }
        const pair_count = try check.word();
        for (0..pair_count) |_| _ = try check.long();
        try check.finish();

        var in = try state_mod.Reader.init(bytes, .two_d);
        _ = try in.word();
        for (0..body_count) |_| {
            const entity = try in.word();
            _ = try in.long();
            const record = self.bodies.getPtr(entity).?;
            // Before it may go to sleep: one that sleeps keeps its forces and
            // spends them in the step it wakes.
            if (self.isPushed(record)) box2d.b2Body_ClearForces(record.id);
            record.push = .{};
            try readBodyState(&in, record.id);
            const pushed = try in.boolean();
            const force = [2]f32{ try in.float(), try in.float() };
            const torque = try in.float();
            if (!pushed) continue;
            box2d.b2Body_ApplyForceToCenter(record.id, .{ .x = force[0], .y = force[1] }, true);
            box2d.b2Body_ApplyTorque(record.id, torque, true);
            self.notePush(record, force, torque);
        }
        _ = try in.word();
        for (0..character_count) |_| {
            const entity = try in.word();
            _ = try in.long();
            const record = self.characters.getPtr(entity).?;
            try readBodyState(&in, record.id);
            record.desired = try in.vec3();
            const has_pending = try in.boolean();
            const pending = try in.float();
            record.pending_vertical = if (has_pending) pending else null;
            record.vertical = try in.float();
            record.grounded = try in.boolean();
            record.ground_entity = try in.word();
            record.ground_normal = try in.vec3();
            record.wall_touching = try in.boolean();
            record.wall_entity = try in.word();
            record.wall_normal = try in.vec3();
            record.last_written = try in.vec3();
            record.frame = .{ try in.float(), try in.float() };
            const stature = try in.float();
            if (stature != record.stature) setStature(record, stature);
        }
        _ = try in.word();
        for (0..joint_count) |_| {
            const entity = try in.word();
            _ = try in.boolean();
            const record = self.joints.getPtr(entity).?;
            record.broken = try in.boolean();
            record.value = try in.float();
        }
        _ = try in.word();
        for (0..vehicle_count) |_| {
            const record = self.vehicles.getPtr(try in.word()).?;
            record.committed = try in.float();
            _ = try in.word();
            for (record.wheels()) |wheel| try readBodyState(&in, wheel);
        }
        self.touching.clear();
        _ = try in.word();
        for (0..pair_count) |_| {
            const pair = try in.long();
            const low: Entity = @truncate(pair & 0xFFFF_FFFF);
            const high: Entity = @truncate(pair >> 32);
            self.touching.add(self.allocator, low, high);
        }
        self.collisions.clearRetainingCapacity();
    }

    fn skipBodyState(in: *state_mod.Reader) state_mod.Error!void {
        _ = try in.double();
        _ = try in.double();
        for (0..5) |_| _ = try in.float();
        _ = try in.boolean();
    }

    /// A body id as one number: its index and generation. Not which of Box2D's
    /// world slots it is in, which says nothing of the simulation: two worlds
    /// with the same bodies save the same bytes, as in 3D.
    fn bodyKey(id: box2d.b2BodyId) u64 {
        return (@as(u64, @intCast(id.index1)) << 32) | @as(u64, id.generation);
    }

    // ─── Step ───────────────────────────────────────────────────────────

    /// Advance the simulation and collect this step's contacts.
    pub fn step(self: *Box2dWorld, dt: f32) void {
        if (dt <= 0) return;
        self.collisions.clearRetainingCapacity();
        self.stepCharacters(dt);
        // Water pushes before the solver runs, as in 3D.
        self.applyWater(dt);
        box2d.b2World_Step(self.world_id, dt, sub_steps);
        self.next_step += 1;
        // Contacts are polled here, not delivered by callback; see the header.
        self.collectContacts();
        self.collectSensors();
        box2d_joints.afterStep(self);
    }

    /// **Buoyancy in 2D** (docs/PHYSICS.md -> "Buoyancy"): Box2D has no
    /// buoyancy call, so the submerged part of each dynamic body's polygon or
    /// circle is clipped here (`water.zig`) and the impulse is Jolt's own
    /// formula in the plane — the two engines agree on where a crate floats.
    /// A capsule floats as the box around it. Only x and y decide whether a
    /// body is in a pool; its carried depth does not.
    fn applyWater(self: *Box2dWorld, dt: f32) void {
        if (self.water.items.len == 0) return;
        const gravity = [2]f32{ self.gravity[0], self.gravity[1] };
        var entries = self.bodies.valueIterator();
        while (entries.next()) |record| {
            if (record.motion != .dynamic or record.tuning.is_trigger) continue;
            const aabb = box2d.b2Body_ComputeAABB(record.id);
            const lo = [3]f32{ @floatCast(aabb.lowerBound.x), @floatCast(aabb.lowerBound.y), record.depth };
            const hi = [3]f32{ @floatCast(aabb.upperBound.x), @floatCast(aabb.upperBound.y), record.depth };
            for (self.water.items) |pool| {
                if (!pool.touches(lo, hi, 2)) continue;
                const shape = shapeAreas(record.id, record.shape, pool.surface()) orelse break;
                const centre = box2d.b2Body_GetWorldCenter(record.id);
                const velocity = box2d.b2Body_GetLinearVelocity(record.id);
                const push = water_mod.impulse2d(.{
                    .mass = box2d.b2Body_GetMass(record.id),
                    .inertia = box2d.b2Body_GetRotationalInertia(record.id),
                    .gravity_scale = box2d.b2Body_GetGravityScale(record.id),
                    .centre = .{ @floatCast(centre.x), @floatCast(centre.y) },
                    .velocity = .{ velocity.x, velocity.y },
                    .angular_velocity = box2d.b2Body_GetAngularVelocity(record.id),
                    .size = .{ hi[0] - lo[0], hi[1] - lo[1] },
                    .total_area = shape.total,
                    .submerged = shape.submerged,
                }, pool, gravity, dt) orelse break;
                box2d.b2Body_ApplyLinearImpulse(record.id, .{ .x = push.linear[0], .y = push.linear[1] }, .{ .x = push.point[0], .y = push.point[1] }, true);
                box2d.b2Body_ApplyAngularImpulse(record.id, push.angular, true);
                break;
            }
        }
    }

    /// A body's whole area and the part of it under `surface`, world space.
    const ShapeAreas = struct { total: f32, submerged: water_mod.Area };

    fn shapeAreas(body: box2d.b2BodyId, shape: box2d.b2ShapeId, surface: f32) ?ShapeAreas {
        if (!box2d.b2Shape_IsValid(shape)) return null;
        var points: [water_mod.max_vertices][2]f32 = undefined;
        var count: usize = 0;
        switch (box2d.b2Shape_GetType(shape)) {
            box2d.b2_circleShape => {
                const circle = box2d.b2Shape_GetCircle(shape);
                const centre = box2d.b2Body_GetWorldPoint(body, circle.center);
                const radius = circle.radius;
                return .{
                    .total = std.math.pi * radius * radius,
                    .submerged = water_mod.submergedCircle(.{ @floatCast(centre.x), @floatCast(centre.y) }, radius, surface),
                };
            },
            box2d.b2_polygonShape => {
                const polygon = box2d.b2Shape_GetPolygon(shape);
                const vertices: usize = @intCast(@max(0, @min(polygon.count, @as(c_int, @intCast(water_mod.max_vertices - 2)))));
                for (polygon.vertices[0..vertices]) |vertex| {
                    const at = box2d.b2Body_GetWorldPoint(body, vertex);
                    points[count] = .{ @floatCast(at.x), @floatCast(at.y) };
                    count += 1;
                }
            },
            box2d.b2_capsuleShape => {
                const capsule = box2d.b2Shape_GetCapsule(shape);
                const r = capsule.radius;
                const low_x = @min(capsule.center1.x, capsule.center2.x) - r;
                const high_x = @max(capsule.center1.x, capsule.center2.x) + r;
                const low_y = @min(capsule.center1.y, capsule.center2.y) - r;
                const high_y = @max(capsule.center1.y, capsule.center2.y) + r;
                const corners = [_]box2d.b2Vec2{ .{ .x = low_x, .y = low_y }, .{ .x = high_x, .y = low_y }, .{ .x = high_x, .y = high_y }, .{ .x = low_x, .y = high_y } };
                for (corners) |corner| {
                    const at = box2d.b2Body_GetWorldPoint(body, corner);
                    points[count] = .{ @floatCast(at.x), @floatCast(at.y) };
                    count += 1;
                }
            },
            else => return null,
        }
        const total = water_mod.polygonArea(points[0..count]).area;
        return .{ .total = total, .submerged = water_mod.submergedPolygon(points[0..count], surface) };
    }

    fn collectContacts(self: *Box2dWorld) void {
        const contacts = box2d.b2World_GetContactEvents(self.world_id);
        var index: usize = 0;
        while (index < @as(usize, @intCast(contacts.beginCount))) : (index += 1) {
            const event = contacts.beginEvents[index];
            const first = entityOfShape(event.shapeIdA) orelse continue;
            const second = entityOfShape(event.shapeIdB) orelse continue;
            var point = math.vec3_zero;
            var normal = math.vec3_zero;
            var impulse: f32 = 0;
            if (box2d.b2Contact_IsValid(event.contactId)) {
                const data = box2d.b2Contact_GetData(event.contactId);
                if (data.manifold.pointCount > 0) {
                    const centre = box2d.b2Body_GetWorldCenter(box2d.b2Shape_GetBody(event.shapeIdA));
                    const anchor = data.manifold.points[0].anchorA;
                    point = math.vec3(
                        @as(f32, @floatCast(centre.x)) + anchor.x,
                        @as(f32, @floatCast(centre.y)) + anchor.y,
                        0,
                    );
                    normal = math.vec3(data.manifold.normal.x, data.manifold.normal.y, 0);
                }
                // Box2D has solved the step already: the impulse is its own,
                // summed over the manifold's points (`CollisionEvent.impulse`).
                const points: usize = @intCast(@max(0, @min(data.manifold.pointCount, @as(c_int, @intCast(data.manifold.points.len)))));
                for (data.manifold.points[0..points]) |manifold_point| impulse += @max(manifold_point.totalNormalImpulse, 0);
            }
            self.pushEvent(.{ .a = first, .b = second, .began = true, .point = point, .normal = normal, .impulse = impulse });
        }
        index = 0;
        while (index < @as(usize, @intCast(contacts.endCount))) : (index += 1) {
            const event = contacts.endEvents[index];
            const first = entityOfShape(event.shapeIdA) orelse continue;
            const second = entityOfShape(event.shapeIdB) orelse continue;
            self.pushEvent(.{ .a = first, .b = second, .began = false });
        }
    }

    fn collectSensors(self: *Box2dWorld) void {
        const sensors = box2d.b2World_GetSensorEvents(self.world_id);
        var index: usize = 0;
        while (index < @as(usize, @intCast(sensors.beginCount))) : (index += 1) {
            const event = sensors.beginEvents[index];
            const first = entityOfShape(event.sensorShapeId) orelse continue;
            const second = entityOfShape(event.visitorShapeId) orelse continue;
            self.pushEvent(.{ .a = first, .b = second, .began = true, .is_trigger = true });
        }
        index = 0;
        while (index < @as(usize, @intCast(sensors.endCount))) : (index += 1) {
            const event = sensors.endEvents[index];
            if (!box2d.b2Shape_IsValid(event.sensorShapeId)) continue;
            if (!box2d.b2Shape_IsValid(event.visitorShapeId)) continue;
            const first = entityOfShape(event.sensorShapeId) orelse continue;
            const second = entityOfShape(event.visitorShapeId) orelse continue;
            self.pushEvent(.{ .a = first, .b = second, .began = false, .is_trigger = true });
        }
    }

    fn pushEvent(self: *Box2dWorld, event: CollisionEvent) void {
        if (event.began) {
            self.touching.add(self.allocator, event.a, event.b);
        } else {
            self.touching.remove(event.a, event.b);
        }
        if (self.collisions.items.len >= max_events) _ = self.collisions.orderedRemove(0);
        self.collisions.append(self.allocator, event) catch {};
    }

    /// Copy simulated positions and rotations back onto entities. Only dynamic
    /// bodies and characters move; z is restored from the record.
    ///
    /// The solver works in **world** space and the ECS stores **locals**, so
    /// every write goes through `world_matrices.localOf`, which hands an
    /// unparented entity its world transform straight back (docs/PHYSICS.md ->
    /// "Parented bodies").
    pub fn writeBack(self: *Box2dWorld, world: *World) void {
        var characters = self.characters.iterator();
        while (characters.next()) |entry| {
            const entity = entry.key_ptr.*;
            const record = entry.value_ptr;
            if (world.getComponent(entity, Transform) == null) continue;
            const position = box2d.b2Body_GetPosition(record.id);
            record.last_written = math.vec3(
                @floatCast(position.x),
                @floatCast(position.y),
                record.depth,
            );
            const local = world_matrices.localOf(world, entity, .{ .position = record.last_written });
            const transform = world.getComponentMut(entity, Transform) orelse continue;
            transform.position = local.position;
            // **What am I standing on**, onto the component, exactly as in 3D.
            if (world.getComponentMut(entity, CharacterBody)) |body| {
                body.grounded = record.grounded;
                body.ground_entity = record.ground_entity;
                body.ground_normal = record.ground_normal;
                // A 2D character stays upright: a platform that tilts carries
                // it round but never turns it.
                body.ground_turn = 0;
                body.crouch_drop = @max(record.tuning.height - record.stature, 0);
            }
        }

        var entries = self.bodies.iterator();
        while (entries.next()) |entry| {
            const entity = entry.key_ptr.*;
            const record = entry.value_ptr;
            if (record.motion != .dynamic) continue;
            if (world.getComponent(entity, Transform) == null) continue;
            const position = box2d.b2Body_GetPosition(record.id);
            const angle = box2d.b2Rot_GetAngle(box2d.b2Body_GetRotation(record.id));
            const local = world_matrices.localOf(world, entity, .{
                .position = math.vec3(@floatCast(position.x), @floatCast(position.y), record.depth),
                .rotation = .{ 0, 0, @sin(angle * 0.5), @cos(angle * 0.5) },
            });
            const transform = world.getComponentMut(entity, Transform) orelse continue;
            transform.position = local.position;
            transform.rotation = local.rotation;
        }
        box2d_joints.writeBack(self, world);
        box2d_vehicles.writeBack(self, world);
    }

    /// Collisions from the last `step`, oldest first.
    /// **The touching contact points as the last step left them**, for the
    /// debug draw, copied into `out` (answers how many). Box2D keeps every
    /// contact on both of its bodies, so each body's list is read and a
    /// contact is taken once — from the body its first shape is on. A
    /// speculative point (Box2D predicts contacts a little before they touch)
    /// is left out, and a sleeping pile keeps its contacts, unlike Jolt's.
    /// No allocation: each body is read through a fixed buffer.
    pub fn contactPoints(self: *const Box2dWorld, out: []types.ContactPoint) usize {
        var count: usize = 0;
        var bodies = self.bodies.valueIterator();
        while (bodies.next()) |record| count = collectBodyContacts(record.id, record.depth, out, count);
        var characters = self.characters.valueIterator();
        while (characters.next()) |record| count = collectBodyContacts(record.id, record.depth, out, count);
        return count;
    }

    /// Farther apart than this and a manifold point is a prediction, not a
    /// touch (Box2D's own linear slop is 5 mm).
    const touching_separation: f32 = 0.01;

    /// `depth` is the body's z (a 2D world carries it, it does not simulate
    /// it), so a contact is drawn where the two sprites are.
    fn collectBodyContacts(body: box2d.b2BodyId, depth: f32, out: []types.ContactPoint, start: usize) usize {
        var count = start;
        var buffer: [32]box2d.b2ContactData = undefined;
        const found: usize = @intCast(@max(0, box2d.b2Body_GetContactData(body, &buffer, buffer.len)));
        for (buffer[0..found]) |contact| {
            const owner = box2d.b2Shape_GetBody(contact.shapeIdA);
            if (!sameBody(owner, body)) continue;
            const other = box2d.b2Shape_GetBody(contact.shapeIdB);
            const first = entityOfShape(contact.shapeIdA) orelse continue;
            const second = entityOfShape(contact.shapeIdB) orelse continue;
            // The manifold's normal points from shape A into body B; a static
            // body goes first, so the normal comes out of the floor.
            const flip = box2d.b2Body_GetType(other) == box2d.b2_staticBody and box2d.b2Body_GetType(owner) != box2d.b2_staticBody;
            const sign: f32 = if (flip) -1 else 1;
            const centre = box2d.b2Body_GetWorldCenter(owner);
            const points: usize = @intCast(@max(0, @min(contact.manifold.pointCount, 2)));
            for (contact.manifold.points[0..points]) |point| {
                if (point.separation > touching_separation) continue;
                if (count >= out.len) return count;
                out[count] = .{
                    .point = .{ @as(f32, @floatCast(centre.x)) + point.anchorA.x, @as(f32, @floatCast(centre.y)) + point.anchorA.y, depth },
                    .normal = .{ contact.manifold.normal.x * sign, contact.manifold.normal.y * sign, 0 },
                    .a = if (flip) second else first,
                    .b = if (flip) first else second,
                };
                count += 1;
            }
        }
        return count;
    }

    fn sameBody(first: box2d.b2BodyId, second: box2d.b2BodyId) bool {
        return first.index1 == second.index1 and first.world0 == second.world0 and first.generation == second.generation;
    }

    pub fn events(self: *const Box2dWorld) []const CollisionEvent {
        return self.collisions.items;
    }

    /// Rigid bodies in this world (characters are counted separately).
    pub fn bodyCount(self: *const Box2dWorld) usize {
        return self.bodies.count();
    }

    /// True when the entity currently has a simulated body.
    pub fn hasBody(self: *const Box2dWorld, entity: Entity) bool {
        return self.bodies.contains(entity);
    }

    /// `PhysicsWorld.bodyBox`: flat, at the body's own depth.
    pub fn bodyBox(self: *const Box2dWorld, entity: Entity) ?types.BodyBox {
        const record = self.bodies.getPtr(entity) orelse return null;
        if (record.tuning.is_trigger) return null;
        const bounds = box2d.b2Body_ComputeAABB(record.id);
        return .{
            .min = .{ @floatCast(bounds.lowerBound.x), @floatCast(bounds.lowerBound.y), record.depth },
            .max = .{ @floatCast(bounds.upperBound.x), @floatCast(bounds.upperBound.y), record.depth },
        };
    }

    /// Whether the entity's body is being simulated, not asleep or still.
    pub fn isAwake(self: *const Box2dWorld, entity: Entity) bool {
        const record = self.bodies.get(entity) orelse return false;
        return record.motion != .static and box2d.b2Body_IsAwake(record.id);
    }

    /// Live characters.
    pub fn characterCount(self: *const Box2dWorld) usize {
        return self.characters.count();
    }

    /// True when the entity currently has a character.
    pub fn hasCharacter(self: *const Box2dWorld, entity: Entity) bool {
        return self.characters.contains(entity);
    }

    /// World gravity in m/s². Only x and y reach Box2D.
    pub fn setGravity(self: *Box2dWorld, gravity: math.Vec) void {
        self.gravity = gravity;
        box2d.b2World_SetGravity(self.world_id, .{ .x = gravity[0], .y = gravity[1] });
    }

    /// Current world gravity in m/s².
    pub fn getGravity(self: *const Box2dWorld) math.Vec {
        return self.gravity;
    }

    // ─── Script-facing operations ───────────────────────────────────────

    /// One over the mass of a dynamic body (`PhysicsWorld.inverseMassOf`).
    pub fn inverseMassOf(self: *Box2dWorld, entity: Entity) ?f32 {
        const record = self.dynamicRecord(entity) orelse return null;
        const mass = box2d.b2Body_GetMass(record.id);
        return if (mass > 0) 1 / mass else 0;
    }

    /// Add a continuous force in newtons (x, y) for the next step.
    pub fn applyForce(self: *Box2dWorld, entity: Entity, force: math.Vec) bool {
        const record = self.dynamicRecord(entity) orelse return false;
        box2d.b2Body_ApplyForceToCenter(record.id, .{ .x = force[0], .y = force[1] }, true);
        self.notePush(record, .{ force[0], force[1] }, 0);
        return true;
    }

    /// Add a force in newtons at a world-space point (x, y).
    pub fn applyForceAtPoint(self: *Box2dWorld, entity: Entity, force: math.Vec, point: math.Vec) bool {
        const record = self.dynamicRecord(entity) orelse return false;
        box2d.b2Body_ApplyForce(record.id, .{ .x = force[0], .y = force[1] }, .{ .x = point[0], .y = point[1] }, true);
        const centre = box2d.b2Body_GetWorldCenter(record.id);
        const arm = [2]f32{ @floatCast(point[0] - centre.x), @floatCast(point[1] - centre.y) };
        self.notePush(record, .{ force[0], force[1] }, arm[0] * force[1] - arm[1] * force[0]);
        return true;
    }

    /// Add an instantaneous impulse in newton-seconds at a world-space point (x, y).
    pub fn applyImpulseAtPoint(self: *Box2dWorld, entity: Entity, impulse: math.Vec, point: math.Vec) bool {
        const record = self.dynamicRecord(entity) orelse return false;
        box2d.b2Body_ApplyLinearImpulse(record.id, .{ .x = impulse[0], .y = impulse[1] }, .{ .x = point[0], .y = point[1] }, true);
        return true;
    }

    /// Add a torque about Z in newton-metres for the next step.
    pub fn applyTorque(self: *Box2dWorld, entity: Entity, torque: math.Vec) bool {
        const record = self.dynamicRecord(entity) orelse return false;
        box2d.b2Body_ApplyTorque(record.id, torque[2], true);
        self.notePush(record, .{ 0, 0 }, torque[2]);
        return true;
    }

    /// Add an instantaneous angular impulse about Z.
    pub fn applyAngularImpulse(self: *Box2dWorld, entity: Entity, impulse: math.Vec) bool {
        const record = self.dynamicRecord(entity) orelse return false;
        box2d.b2Body_ApplyAngularImpulse(record.id, impulse[2], true);
        return true;
    }

    /// Set angular velocity about Z in rad/s.
    pub fn setAngularVelocity(self: *Box2dWorld, entity: Entity, velocity: math.Vec) bool {
        const record = self.dynamicRecord(entity) orelse return false;
        box2d.b2Body_SetAwake(record.id, true);
        box2d.b2Body_SetAngularVelocity(record.id, velocity[2]);
        return true;
    }

    /// Angular velocity in rad/s (about Z), or null without a dynamic body.
    pub fn getAngularVelocity(self: *Box2dWorld, entity: Entity) ?math.Vec {
        const record = self.dynamicRecord(entity) orelse return null;
        return math.vec3(0, 0, box2d.b2Body_GetAngularVelocity(record.id));
    }

    /// Immediately move a simulated body or character to `position` (and optional `rotation`).
    pub fn teleport(self: *Box2dWorld, entity: Entity, position: math.Vec, rotation: ?math.Quat) bool {
        if (self.characters.getPtr(entity)) |character| {
            box2d.b2Body_SetTransform(
                character.id,
                .{ .x = position[0], .y = position[1] },
                box2d.b2Rot_identity,
            );
            character.depth = position[2];
            character.frame = .{ 0, 0 };
            return true;
        }
        const record = self.bodies.getPtr(entity) orelse return false;
        const rot = if (rotation) |quat| box2d.b2MakeRot(angleOf(quat)) else box2d.b2Body_GetRotation(record.id);
        box2d.b2Body_SetTransform(record.id, .{ .x = position[0], .y = position[1] }, rot);
        record.depth = position[2];
        if (record.motion == .dynamic) box2d.b2Body_SetAwake(record.id, true);
        return true;
    }

    /// Add an impulse in newton-seconds. False when nothing can take it.
    pub fn applyImpulse(self: *Box2dWorld, entity: Entity, impulse: math.Vec) bool {
        if (self.characters.getPtr(entity)) |character| {
            const mass = @max(character.tuning.mass, 0.001);
            character.desired = math.vec3(character.desired[0] + impulse[0] / mass, 0, 0);
            character.pending_vertical = character.vertical + impulse[1] / mass;
            return true;
        }
        const record = self.dynamicRecord(entity) orelse return false;
        box2d.b2Body_ApplyLinearImpulseToCenter(record.id, .{ .x = impulse[0], .y = impulse[1] }, true);
        return true;
    }

    /// Set linear velocity in m/s. False when nothing can take it.
    pub fn setVelocity(self: *Box2dWorld, entity: Entity, velocity: math.Vec) bool {
        if (self.characters.getPtr(entity)) |character| {
            character.desired = math.vec3(velocity[0], 0, 0);
            character.pending_vertical = velocity[1];
            return true;
        }
        const record = self.dynamicRecord(entity) orelse return false;
        box2d.b2Body_SetLinearVelocity(record.id, .{ .x = velocity[0], .y = velocity[1] });
        return true;
    }

    /// Add to a linear velocity (x and y), m/s; a character keeps its `move`
    /// and its `jump` (`PhysicsWorld.addVelocity`).
    pub fn addVelocity(self: *Box2dWorld, entity: Entity, change: math.Vec) bool {
        if (self.characters.getPtr(entity)) |record| {
            record.desired[0] += change[0];
            if (record.pending_vertical) |*speed| speed.* += change[1] else record.vertical += change[1];
            return true;
        }
        const record = self.dynamicRecord(entity) orelse return false;
        const now = box2d.b2Body_GetLinearVelocity(record.id);
        box2d.b2Body_SetLinearVelocity(record.id, .{ .x = now.x + change[0], .y = now.y + change[1] });
        return true;
    }

    /// How `entity` moves now, null for one with no body (`PhysicsWorld.motionOf`).
    pub fn motionOf(self: *Box2dWorld, entity: Entity) ?types.Motion {
        if (self.characters.getPtr(entity)) |character| {
            const at = box2d.b2Body_GetPosition(character.id);
            return .{
                .position = math.vec3(@floatCast(at.x), @floatCast(at.y), character.depth),
                .rotation = math.qidentity,
                .velocity = math.vec3(0, character.vertical, 0),
                .spin = math.vec3_zero,
                .desired = character.desired,
                .pending_vertical = character.pending_vertical,
                .frame = math.vec3(character.frame[0], character.frame[1], 0),
            };
        }
        const record = self.bodies.getPtr(entity) orelse return null;
        const at = box2d.b2Body_GetPosition(record.id);
        const turn = box2d.b2Body_GetRotation(record.id);
        const velocity = box2d.b2Body_GetLinearVelocity(record.id);
        return .{
            .position = math.vec3(@floatCast(at.x), @floatCast(at.y), record.depth),
            .rotation = .{ turn.c, turn.s, 0, 0 },
            .velocity = math.vec3(velocity.x, velocity.y, 0),
            .spin = math.vec3(0, 0, box2d.b2Body_GetAngularVelocity(record.id)),
        };
    }

    /// Make it move as it did (`PhysicsWorld.putMotion`).
    pub fn putMotion(self: *Box2dWorld, entity: Entity, motion: types.Motion) void {
        const now = self.motionOf(entity) orelse return;
        const moved = @reduce(.Or, now.position != motion.position) or @reduce(.Or, now.rotation != motion.rotation);
        const place: box2d.b2Vec2 = .{ .x = motion.position[0], .y = motion.position[1] };
        if (self.characters.getPtr(entity)) |character| {
            if (moved) box2d.b2Body_SetTransform(character.id, place, box2d.b2Rot_identity);
            character.depth = motion.position[2];
            character.vertical = motion.velocity[1];
            character.desired = motion.desired;
            character.pending_vertical = motion.pending_vertical;
            character.frame = .{ motion.frame[0], motion.frame[1] };
            return;
        }
        const record = self.bodies.getPtr(entity) orelse return;
        if (moved) box2d.b2Body_SetTransform(record.id, place, .{ .c = motion.rotation[0], .s = motion.rotation[1] });
        record.depth = motion.position[2];
        if (record.motion != .dynamic) return;
        box2d.b2Body_SetLinearVelocity(record.id, .{ .x = motion.velocity[0], .y = motion.velocity[1] });
        box2d.b2Body_SetAngularVelocity(record.id, motion.spin[2]);
    }

    /// Move a dynamic body or character by `delta` (x and y), keeping rotation and velocity
    /// (`PhysicsWorld.shiftBody`). False without a dynamic body or character.
    pub fn shiftBody(self: *Box2dWorld, entity: Entity, delta: math.Vec) bool {
        if (self.characters.getPtr(entity)) |character| {
            const at = box2d.b2Body_GetPosition(character.id);
            const moved_x: f32 = @as(f32, @floatCast(at.x)) + delta[0];
            const moved_y: f32 = @as(f32, @floatCast(at.y)) + delta[1];
            box2d.b2Body_SetTransform(character.id, .{ .x = moved_x, .y = moved_y }, box2d.b2Body_GetRotation(character.id));
            return true;
        }
        const record = self.dynamicRecord(entity) orelse return false;
        const at = box2d.b2Body_GetPosition(record.id);
        box2d.b2Body_SetTransform(record.id, .{ .x = at.x + delta[0], .y = at.y + delta[1] }, box2d.b2Body_GetRotation(record.id));
        return true;
    }

    /// Linear velocity in m/s, or null when the entity has no moving body.
    pub fn getVelocity(self: *Box2dWorld, entity: Entity) ?math.Vec {
        if (self.characters.getPtr(entity)) |character| {
            // Its own motion plus the frame it moves in (a platform's).
            return math.vec3(character.desired[0] + character.frame[0], character.vertical + character.frame[1], 0);
        }
        const record = self.dynamicRecord(entity) orelse return null;
        const velocity = box2d.b2Body_GetLinearVelocity(record.id);
        return math.vec3(velocity.x, velocity.y, 0);
    }

    fn dynamicRecord(self: *Box2dWorld, entity: Entity) ?*BodyRecord {
        const record = self.bodies.getPtr(entity) orelse return null;
        return if (record.motion == .dynamic) record else null;
    }

    fn shapeMatchesFilter(shape: box2d.b2ShapeId, filter: types.QueryFilter) ?Entity {
        const shape_filter = box2d.b2Shape_GetFilter(shape);
        const is_character = (shape_filter.categoryBits & category_character) != 0;
        if (is_character) {
            if (!filter.include_characters) return null;
        } else if (box2d.b2Shape_IsSensor(shape)) {
            if (!filter.include_triggers) return null;
        }
        if (filter.walls_only and (is_character or box2d.b2Body_GetType(box2d.b2Shape_GetBody(shape)) == box2d.b2_dynamicBody)) return null;
        const shape_layer_bits: u32 = @truncate(shape_filter.categoryBits >> 8);
        if (shape_layer_bits != 0 and (shape_layer_bits & filter.layer_mask) == 0) return null;
        const entity = entityOfShape(shape) orelse return null;
        for (filter.ignore) |skipped| {
            if (entity == skipped) return null;
        }
        return entity;
    }

    /// Cast a ray in the XY plane and return the closest hit (skips triggers by default).
    pub fn raycast(
        self: *Box2dWorld,
        origin: math.Vec,
        direction: math.Vec,
        max_distance: f32,
    ) ?RaycastHit {
        return self.raycastFiltered(origin, direction, max_distance, .{});
    }

    /// Cast a ray in the XY plane with explicit layer/trigger/character/ignore filtering.
    pub fn raycastFiltered(
        self: *Box2dWorld,
        origin: math.Vec,
        direction: math.Vec,
        max_distance: f32,
        filter: types.QueryFilter,
    ) ?RaycastHit {
        const length = @sqrt(direction[0] * direction[0] + direction[1] * direction[1]);
        if (length < 1.0e-6 or max_distance <= 0) return null;
        const scale = max_distance / length;
        const Context = struct {
            filter: types.QueryFilter,
            max_distance: f32,
            best_fraction: f32 = 2.0,
            best_hit: ?RaycastHit = null,

            fn visit(shape: box2d.b2ShapeId, point: box2d.b2Vec2, normal: box2d.b2Vec2, fraction: f32, raw_ctx: ?*anyopaque) callconv(.c) f32 {
                const ctx: *@This() = @ptrCast(@alignCast(raw_ctx orelse return 0));
                const entity = shapeMatchesFilter(shape, ctx.filter) orelse return -1;
                if (fraction < ctx.best_fraction) {
                    ctx.best_fraction = fraction;
                    ctx.best_hit = .{
                        .entity = entity,
                        .point = math.vec3(@floatCast(point.x), @floatCast(point.y), 0),
                        .normal = math.vec3(normal.x, normal.y, 0),
                        .distance = ctx.max_distance * fraction,
                    };
                }
                return fraction;
            }
        };
        var ctx = Context{ .filter = filter, .max_distance = max_distance };
        _ = box2d.b2World_CastRay(
            self.world_id,
            .{ .x = origin[0], .y = origin[1] },
            .{ .x = direction[0] * scale, .y = direction[1] * scale },
            everything_filter,
            Context.visit,
            &ctx,
        );
        return ctx.best_hit;
    }

    /// Cast a ray in the XY plane collecting up to `out.len` hits sorted closest-first.
    pub fn raycastAll(
        self: *Box2dWorld,
        origin: math.Vec,
        direction: math.Vec,
        max_distance: f32,
        filter: types.QueryFilter,
        out: []RaycastHit,
    ) usize {
        if (out.len == 0) return 0;
        const length = @sqrt(direction[0] * direction[0] + direction[1] * direction[1]);
        if (length < 1.0e-6 or max_distance <= 0) return 0;
        const scale = max_distance / length;
        const Context = struct {
            filter: types.QueryFilter,
            max_distance: f32,
            hits: []RaycastHit,
            count: usize = 0,

            fn visit(shape: box2d.b2ShapeId, point: box2d.b2Vec2, normal: box2d.b2Vec2, fraction: f32, raw_ctx: ?*anyopaque) callconv(.c) f32 {
                const ctx: *@This() = @ptrCast(@alignCast(raw_ctx orelse return 0));
                const entity = shapeMatchesFilter(shape, ctx.filter) orelse return -1;
                const hit: RaycastHit = .{
                    .entity = entity,
                    .point = math.vec3(@floatCast(point.x), @floatCast(point.y), 0),
                    .normal = math.vec3(normal.x, normal.y, 0),
                    .distance = ctx.max_distance * fraction,
                };
                if (ctx.count < ctx.hits.len) {
                    ctx.hits[ctx.count] = hit;
                    ctx.count += 1;
                    return 1;
                }
                // Full: the hit takes the place of the farthest one kept when
                // it is closer. Box2D hands hits over tree by tree (static,
                // then kinematic, then dynamic), so keeping the first ones
                // kept a far wall over a near crate.
                var farthest: usize = 0;
                for (ctx.hits[1..], 1..) |kept, index| {
                    if (closerHit({}, ctx.hits[farthest], kept)) farthest = index;
                }
                if (closerHit({}, hit, ctx.hits[farthest])) ctx.hits[farthest] = hit;
                return 1;
            }
        };
        var ctx = Context{ .filter = filter, .max_distance = max_distance, .hits = out };
        _ = box2d.b2World_CastRay(
            self.world_id,
            .{ .x = origin[0], .y = origin[1] },
            .{ .x = direction[0] * scale, .y = direction[1] * scale },
            everything_filter,
            Context.visit,
            &ctx,
        );
        std.mem.sort(RaycastHit, out[0..ctx.count], {}, closerHit);
        return ctx.count;
    }

    /// Sweep a circle of `radius` along `direction` in the XY plane.
    pub fn sphereCast(
        self: *Box2dWorld,
        origin: math.Vec,
        radius: f32,
        direction: math.Vec,
        max_distance: f32,
        filter: types.QueryFilter,
    ) ?RaycastHit {
        if (radius <= 0 or max_distance <= 0) return null;
        const length = @sqrt(direction[0] * direction[0] + direction[1] * direction[1]);
        if (length < 1.0e-6) return null;
        const scale = max_distance / length;
        var proxy = std.mem.zeroes(box2d.b2ShapeProxy);
        proxy.points[0] = .{ .x = 0, .y = 0 };
        proxy.count = 1;
        proxy.radius = radius;
        const Context = struct {
            filter: types.QueryFilter,
            max_distance: f32,
            best_fraction: f32 = 2.0,
            best_hit: ?RaycastHit = null,

            fn visit(shape: box2d.b2ShapeId, point: box2d.b2Vec2, normal: box2d.b2Vec2, fraction: f32, raw_ctx: ?*anyopaque) callconv(.c) f32 {
                const ctx: *@This() = @ptrCast(@alignCast(raw_ctx orelse return 0));
                const entity = shapeMatchesFilter(shape, ctx.filter) orelse return -1;
                if (fraction < ctx.best_fraction) {
                    ctx.best_fraction = fraction;
                    ctx.best_hit = .{
                        .entity = entity,
                        .point = math.vec3(@floatCast(point.x), @floatCast(point.y), 0),
                        .normal = math.vec3(normal.x, normal.y, 0),
                        .distance = ctx.max_distance * fraction,
                    };
                }
                return fraction;
            }
        };
        var ctx = Context{ .filter = filter, .max_distance = max_distance };
        _ = box2d.b2World_CastShape(
            self.world_id,
            .{ .x = origin[0], .y = origin[1] },
            &proxy,
            .{ .x = direction[0] * scale, .y = direction[1] * scale },
            everything_filter,
            Context.visit,
            &ctx,
        );
        return ctx.best_hit;
    }

    /// Collect all unique entities overlapping a circle in the XY plane, sorted by entity id.
    pub fn overlapSphere(
        self: *Box2dWorld,
        center: math.Vec,
        radius: f32,
        filter: types.QueryFilter,
        out: []Entity,
    ) usize {
        if (radius <= 0 or out.len == 0) return 0;
        var proxy = std.mem.zeroes(box2d.b2ShapeProxy);
        proxy.points[0] = .{ .x = 0, .y = 0 };
        proxy.count = 1;
        proxy.radius = radius;
        return self.overlapProxy(center, &proxy, filter, out);
    }

    /// Collect all unique entities overlapping an oriented rectangle in the XY plane, sorted by entity id.
    pub fn overlapBox(
        self: *Box2dWorld,
        center: math.Vec,
        half_extents: math.Vec,
        rotation: math.Quat,
        filter: types.QueryFilter,
        out: []Entity,
    ) usize {
        if (out.len == 0) return 0;
        const hx = @max(half_extents[0], 0.001);
        const hy = @max(half_extents[1], 0.001);
        const angle = angleOf(rotation);
        const cos_a = @cos(angle);
        const sin_a = @sin(angle);
        const local_corners = [4][2]f32{
            .{ -hx, -hy },
            .{ hx, -hy },
            .{ hx, hy },
            .{ -hx, hy },
        };
        var proxy = std.mem.zeroes(box2d.b2ShapeProxy);
        for (local_corners, 0..) |corner, index| {
            proxy.points[index] = .{
                .x = corner[0] * cos_a - corner[1] * sin_a,
                .y = corner[0] * sin_a + corner[1] * cos_a,
            };
        }
        proxy.count = 4;
        proxy.radius = 0;
        return self.overlapProxy(center, &proxy, filter, out);
    }

    fn overlapProxy(
        self: *Box2dWorld,
        center: math.Vec,
        proxy: *const box2d.b2ShapeProxy,
        filter: types.QueryFilter,
        out: []Entity,
    ) usize {
        const Context = struct {
            filter: types.QueryFilter,
            out: []Entity,
            count: usize = 0,

            fn visit(shape: box2d.b2ShapeId, raw_ctx: ?*anyopaque) callconv(.c) bool {
                const ctx: *@This() = @ptrCast(@alignCast(raw_ctx orelse return false));
                const entity = shapeMatchesFilter(shape, ctx.filter) orelse return true;
                // Every overlap is seen, so a full answer is the lowest
                // entities rather than the first the tree visited.
                ctx.count = keepLowest(ctx.out, ctx.count, entity);
                return true;
            }
        };
        var ctx = Context{ .filter = filter, .out = out };
        _ = box2d.b2World_OverlapShape(
            self.world_id,
            .{ .x = center[0], .y = center[1] },
            proxy,
            everything_filter,
            Context.visit,
            &ctx,
        );
        std.mem.sort(Entity, out[0..ctx.count], {}, std.sort.asc(Entity));
        return ctx.count;
    }

    /// **Is anything solid on the line from `from` to `to`** in the plane,
    /// other than `first`, `second`, any sensor and any character (docs/AUDIO.md
    /// → "Occlusion"). A hit within 5 cm of `to` does not count. Characters are
    /// left out because in 3D a character's presence is a sensor probe: the
    /// same scene must block the same sounds in both engines.
    pub fn lineBlocked(self: *Box2dWorld, from: math.Vec, to: math.Vec, first: Entity, second: Entity) bool {
        const dx = to[0] - from[0];
        const dy = to[1] - from[1];
        const length = @sqrt(dx * dx + dy * dy);
        if (length < line_tolerance) return false;
        var search = LineSearch{ .first = first, .second = second, .limit = 1 - line_tolerance / length };
        _ = box2d.b2World_CastRay(
            self.world_id,
            .{ .x = from[0], .y = from[1] },
            .{ .x = dx, .y = dy },
            everything_filter,
            LineSearch.visit,
            &search,
        );
        return search.blocked;
    }

    const line_tolerance: f32 = 0.05;

    /// No camera line in a plane (`PhysicsWorld.castStatic`): always clear,
    /// so a `FollowCamera` over a 2D game never pulls in.
    pub fn castStatic(self: *Box2dWorld, from: math.Vec, to: math.Vec, options: types.StaticCast) ?f32 {
        _ = self;
        _ = from;
        _ = to;
        _ = options;
        return null;
    }

    /// Box2D's ray callback for `lineBlocked`: ignore sensors and the two
    /// ends, stop at the first real wall short of the far end.
    const LineSearch = struct {
        first: Entity,
        second: Entity,
        /// A hit past this fraction of the line is at the far end, not a wall.
        limit: f32,
        blocked: bool = false,

        fn visit(shape: box2d.b2ShapeId, point: box2d.b2Vec2, normal: box2d.b2Vec2, fraction: f32, context: ?*anyopaque) callconv(.c) f32 {
            _ = point;
            _ = normal;
            const self: *LineSearch = @ptrCast(@alignCast(context orelse return 0));
            if (box2d.b2Shape_IsSensor(shape)) return -1;
            if (box2d.b2Shape_GetFilter(shape).categoryBits & category_character != 0) return -1;
            const entity = entityOfShape(shape) orelse return -1;
            if (entity == self.first or entity == self.second) return -1;
            if (fraction >= self.limit) return -1;
            self.blocked = true;
            return 0;
        }
    };

    /// `raycast` that never hits a character or a trigger.
    pub fn raycastWorld(
        self: *Box2dWorld,
        origin: math.Vec,
        direction: math.Vec,
        max_distance: f32,
    ) ?RaycastHit {
        return self.raycastFiltered(origin, direction, max_distance, .{
            .include_characters = false,
            .include_triggers = false,
        });
    }

    /// Ask a character to move horizontally at `velocity` m/s, relative to what
    /// it stands on (the step adds a platform's motion). Only x is used —
    /// there is no z in a 2D world — and the value is sticky, as in 3D.
    pub fn move(self: *Box2dWorld, entity: Entity, velocity: math.Vec) bool {
        const record = self.characters.getPtr(entity) orelse return false;
        record.desired = math.vec3(velocity[0], 0, 0);
        return true;
    }

    /// Leave the ground at `speed` m/s on the next step, relative to the
    /// ground's own motion, as in 3D.
    pub fn jump(self: *Box2dWorld, entity: Entity, speed: f32) bool {
        const record = self.characters.getPtr(entity) orelse return false;
        record.pending_vertical = speed;
        return true;
    }

    /// Whether the character's ground probe found a floor under it last step.
    pub fn isGrounded(self: *const Box2dWorld, entity: Entity) ?bool {
        const record = self.characters.getPtr(entity) orelse return null;
        return record.grounded;
    }

    /// True while the two entities are touching.
    pub fn overlaps(self: *const Box2dWorld, first: Entity, second: Entity) bool {
        return self.touching.contains(first, second);
    }

    /// Tell the world what the project's collision layers are. The project
    /// directory is accepted for symmetry with the 3D engine and ignored: a
    /// glTF file is 3D geometry and has no meaning here.
    pub fn configure(self: *Box2dWorld, project_dir: []const u8, matrix: layers.Matrix) void {
        // A glTF collider has no meaning here, but a tile map is a 2D level's
        // natural geometry, so the map cache does get the project.
        self.tiles.setRoot(project_dir);
        self.layer_matrix = matrix;
    }

    /// What a character is standing on (docs/PHYSICS.md).
    pub fn groundInfo(self: *const Box2dWorld, entity: Entity) ?types.GroundInfo {
        const record = self.characters.getPtr(entity) orelse return null;
        return .{
            .grounded = record.grounded,
            .entity = record.ground_entity,
            .normal = record.ground_normal,
            .velocity = if (record.grounded) math.vec3(record.frame[0], record.frame[1], 0) else math.vec3_zero,
        };
    }

    /// What wall a character is pressing against, or null without a `CharacterBody`.
    pub fn wallInfo(self: *const Box2dWorld, entity: Entity) ?types.WallInfo {
        const record = self.characters.getPtr(entity) orelse return null;
        return .{
            .touching = record.wall_touching,
            .entity = record.wall_entity,
            .normal = record.wall_normal,
        };
    }

    /// **One-way platforms**, the 2D half. Box2D asks about every contact whose
    /// shape opted in with `enableCustomFiltering`, and the rule is the one a
    /// player expects: solid only to something on the side `one_way_normal`
    /// points at. Jumping up through a platform passes; landing on it lands.
    fn customFilter(
        shape_a: box2d.b2ShapeId,
        shape_b: box2d.b2ShapeId,
        context: ?*anyopaque,
    ) callconv(.c) bool {
        const self: *Box2dWorld = @ptrCast(@alignCast(context orelse return true));
        if (self.oneWayRejects(shape_a, shape_b)) return false;
        if (self.oneWayRejects(shape_b, shape_a)) return false;
        return true;
    }

    /// Whether `platform` is one-way and `other` is coming through it the wrong
    /// way.
    fn oneWayRejects(self: *Box2dWorld, platform: box2d.b2ShapeId, other: box2d.b2ShapeId) bool {
        const entity = entityOfShape(platform) orelse return false;
        const record = self.bodies.getPtr(entity) orelse return false;
        if (!record.one_way) return false;
        const normal = record.one_way_normal;
        const length = @sqrt(normal[0] * normal[0] + normal[1] * normal[1]);
        if (length < 1.0e-4) return false;

        const here = box2d.b2Body_GetPosition(box2d.b2Shape_GetBody(platform));
        const other_body = box2d.b2Shape_GetBody(other);
        const there = box2d.b2Body_GetPosition(other_body);
        const towards = (@as(f32, @floatCast(there.x - here.x)) * normal[0] +
            @as(f32, @floatCast(there.y - here.y)) * normal[1]) / length;
        if (towards < 0) return true;

        const velocity = box2d.b2Body_GetLinearVelocity(other_body);
        const closing = (velocity.x * normal[0] + velocity.y * normal[1]) / length;
        return closing > one_way_escape_speed;
    }

    /// A body on the solid side moving away faster than this is leaving, and
    /// the platform lets it go rather than catching it on the lip.
    const one_way_escape_speed: f32 = 0.05;
};

/// Below this a Transform is treated as unchanged.
const position_epsilon: f32 = 1e-5;
/// Box2D rejects degenerate shapes, so every dimension is clamped to this.
const min_extent: f32 = 0.001;

/// The entity rides in the body's user data, offset by one so entity 0 is not a
/// null pointer.
fn userData(entity: Entity) ?*anyopaque {
    return @ptrFromInt(@as(usize, entity) + 1);
}

/// Give a body the entity it answers with in every query, or none: then no
/// query finds it (`box2d_trial.zig`).
pub fn nameBody(body_id: box2d.b2BodyId, entity: ?Entity) void {
    box2d.b2Body_SetUserData(body_id, if (entity) |named| userData(named) else null);
}

/// The entity a shape belongs to, or null when the body carries no user data.
fn entityOfShape(shape: box2d.b2ShapeId) ?Entity {
    if (!box2d.b2Shape_IsValid(shape)) return null;
    const raw = box2d.b2Body_GetUserData(box2d.b2Shape_GetBody(shape));
    const value = @intFromPtr(raw);
    if (value == 0) return null;
    return @intCast(value - 1);
}

/// Build the Box2D shape a `Collider` describes and attach it to `body_id`.
fn makeShape(
    body_id: box2d.b2BodyId,
    shape_def: *const box2d.b2ShapeDef,
    collider: Collider,
) !box2d.b2ShapeId {
    const centre = box2d.b2Vec2{ .x = collider.offset[0], .y = collider.offset[1] };
    switch (collider.shape) {
        .box => {
            const polygon = box2d.b2MakeOffsetBox(
                @max(collider.size[0], min_extent),
                @max(collider.size[1], min_extent),
                centre,
                box2d.b2Rot_identity,
            );
            return box2d.b2CreatePolygonShape(body_id, shape_def, &polygon);
        },
        .sphere => {
            const circle = box2d.b2Circle{ .center = centre, .radius = @max(collider.radius, min_extent) };
            return box2d.b2CreateCircleShape(body_id, shape_def, &circle);
        },
        .capsule => {
            const radius = @max(collider.radius, min_extent);
            const half = @max((collider.height - 2 * radius) * 0.5, min_extent);
            const capsule = box2d.b2Capsule{
                .center1 = .{ .x = centre.x, .y = centre.y - half },
                .center2 = .{ .x = centre.x, .y = centre.y + half },
                .radius = radius,
            };
            return box2d.b2CreateCapsuleShape(body_id, shape_def, &capsule);
        },
        .plane => {
            // The same contract as in 3D: the top face is at the entity's Y.
            const polygon = box2d.b2MakeOffsetBox(
                Box2dWorld.plane_half_extent,
                Box2dWorld.plane_half_thickness,
                .{ .x = centre.x, .y = centre.y - Box2dWorld.plane_half_thickness },
                box2d.b2Rot_identity,
            );
            return box2d.b2CreatePolygonShape(body_id, shape_def, &polygon);
        },
        .mesh, .convex => {
            // A glTF file is three-dimensional geometry, and there is nothing
            // sensible to project it onto in a 2D world; the collider's own
            // `size` is the honest answer, and the warning names the entity's
            // shape so the author can pick a box on purpose.
            log.warn("a {s} collider is 3D geometry and has no meaning in a 2D project; using its Size as a box", .{@tagName(collider.shape)});
            const polygon = box2d.b2MakeOffsetBox(
                @max(collider.size[0], min_extent),
                @max(collider.size[1], min_extent),
                centre,
                box2d.b2Rot_identity,
            );
            return box2d.b2CreatePolygonShape(body_id, shape_def, &polygon);
        },
    }
}

/// The cross-section a collider presents in the plane, so `RigidBody.mass` can
/// become a density.
fn areaOf(collider: Collider) f32 {
    return switch (collider.shape) {
        .box => 4 * @max(collider.size[0], min_extent) * @max(collider.size[1], min_extent),
        .sphere => std.math.pi * collider.radius * collider.radius,
        .capsule => blk: {
            const radius = @max(collider.radius, min_extent);
            const body = @max(collider.height - 2 * radius, 0);
            break :blk std.math.pi * radius * radius + 2 * radius * body;
        },
        .plane => 4 * Box2dWorld.plane_half_extent * Box2dWorld.plane_half_thickness,
        .mesh, .convex => 4 * @max(collider.size[0], min_extent) * @max(collider.size[1], min_extent),
    };
}

/// The scale actually baked into a collider's shape: the entity's when the
/// collider opted in with `scaled`, and `[1, 1, 1]` otherwise (docs/PHYSICS.md).
fn shapeScale(collider: Collider, transform: Transform) [3]f32 {
    if (!collider.scaled) return .{ 1, 1, 1 };
    return .{
        @max(@abs(transform.scale[0]), min_extent),
        @max(@abs(transform.scale[1]), min_extent),
        @max(@abs(transform.scale[2]), min_extent),
    };
}

/// Box2D has no scaled-shape wrapper, so a scaled collider is built at its
/// scaled size instead — the same geometry, decided once when the body is made.
fn scaledCollider(collider: Collider, transform: Transform) Collider {
    if (!collider.scaled) return collider;
    const scale = shapeScale(collider, transform);
    var copy = collider;
    copy.size = .{ collider.size[0] * scale[0], collider.size[1] * scale[1], collider.size[2] * scale[2], 0 };
    const widest = @max(scale[0], scale[1]);
    copy.radius = collider.radius * widest;
    copy.height = collider.height * scale[1];
    copy.offset = .{ collider.offset[0] * scale[0], collider.offset[1] * scale[1], collider.offset[2] * scale[2], 0 };
    return copy;
}

/// A local normal turned by the body's own rotation, so a tilted platform is
/// one-way along its own up.
fn rotateNormal(angle: f32, normal: math.Vec) [2]f32 {
    const cosine = @cos(angle);
    const sine = @sin(angle);
    return .{ normal[0] * cosine - normal[1] * sine, normal[0] * sine + normal[1] * cosine };
}

/// **Keep the lowest entities** (docs/PHYSICS.md → "Queries"): add `entity`
/// to the `count` already kept in `out` unless it is there; once `out` is full
/// it takes the place of the highest one kept when it is lower. A full answer
/// is then the lowest entities that overlap, whatever order the engine found
/// them in. `out` is not empty.
fn keepLowest(out: []Entity, count: usize, entity: Entity) usize {
    var highest: usize = 0;
    for (out[0..count], 0..) |kept, index| {
        if (kept == entity) return count;
        if (kept > out[highest]) highest = index;
    }
    if (count < out.len) {
        out[count] = entity;
        return count + 1;
    }
    if (entity < out[highest]) out[highest] = entity;
    return count;
}

/// Closest first, the lower entity first at the same distance: the order a
/// `raycastAll` answer is in, and which hits it keeps when there are more.
fn closerHit(_: void, lhs: RaycastHit, rhs: RaycastHit) bool {
    if (lhs.distance != rhs.distance) return lhs.distance < rhs.distance;
    return lhs.entity < rhs.entity;
}

/// The rotation about z a quaternion carries, which is all a 2D world can keep.
fn angleOf(rotation: math.Quat) f32 {
    return std.math.atan2(
        2 * (rotation[3] * rotation[2] + rotation[0] * rotation[1]),
        1 - 2 * (rotation[1] * rotation[1] + rotation[2] * rotation[2]),
    );
}

test {
    std.testing.refAllDecls(@This());
}
