//! `JoltWorld` — the 3D simulation: Jolt Physics 5.3.1 through the vendored
//! `zphysics` binding. `docs/PHYSICS.md` is the reference; this
//! file is the only place in the engine that knows Jolt exists.
//!
//! Units are metres, kilograms and seconds with **Y up**, matching the renderer
//! and `Transform`. The world is stepped at a fixed 1/60 s from
//! `ops.Session.tickSystems`.
//!
//! **Single-threaded on purpose.** Jolt's job system is created with zero worker
//! threads, so every contact callback runs on the thread that called `step` —
//! the same thread that owns the ECS, which `docs/ARCHITECTURE.md` requires to
//! stay "single-threaded and lock-free by construction". It also makes a step
//! reproducible; together with `JPH_CROSS_PLATFORM_DETERMINISTIC` (on by default
//! in the vendored package) the same scene produces the same floats on every
//! platform, which is what lets a test assert an exact resting height.
const std = @import("std");
const builtin = @import("builtin");
const zphy = @import("zphysics");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const types = @import("types.zig");
const ground_question = @import("ground_question.zig");
const CountedHeap = @import("counted_heap.zig").CountedHeap;
const layers = @import("layers.zig");
const mesh_shapes = @import("mesh_shapes.zig");
const tile_colliders = @import("tile_colliders.zig");
const jolt_glue = @import("jolt_glue.zig");
const jolt_height_field = @import("jolt_height_field.zig");
const jolt_ground_mesh = @import("jolt_ground_mesh.zig");
const jolt_hold = @import("jolt_hold.zig");
const Hold = jolt_hold.Hold;
const state_block = @import("../util/state_block.zig");
const StateBlock = state_block.StateBlock;
const jolt_joints = @import("jolt_joints.zig");
const jolt_ragdolls = @import("jolt_ragdolls.zig");
const jolt_skeletons = @import("jolt_skeletons.zig");
const jolt_touches = @import("jolt_touches.zig");
const part_queries = @import("jolt_part_queries.zig");
const skeleton_state = @import("jolt_skeleton_state.zig");
const jolt_trial = @import("jolt_trial.zig");
const water_mod = @import("water.zig");
const jolt_vehicles = @import("jolt_vehicles.zig");
const state_mod = @import("state.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_matrices = @import("../scene/world_matrices.zig");

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const RigidBody = components.RigidBody;
const Collider = components.Collider;
const CharacterBody = components.CharacterBody;
const Question = ground_question.Question;
const log = @import("../util/log.zig").scoped(.physics);

/// Shared with the 2D world (`types.zig`), so a listener never learns which
/// engine produced the event.
pub const CollisionEvent = types.CollisionEvent;
pub const RaycastHit = types.RaycastHit;
const keepLowest = types.keepLowest;
const closerHit = types.closerHit;

// ─── Layers ─────────────────────────────────────────────────────────────────
// Two object layers is all the engine needs today: things that never move and
// things that do. Two static bodies are then never tested against each other,
// which is the whole point of the split. A user-facing layer matrix would need
// a table in `project.json`; docs/PHYSICS.md → "What is left".

/// **How an object layer is put together.** Jolt gives us one 16-bit number per
/// body to decide collisions with, and we need two facts in it: what *kind* of
/// body this is (static, moving, or the sensor probe that stands in for a
/// character) and which of the project's **collision layers** it is on
/// (`Collider.layer`, `project.json` → `collision`).
///
/// So the number is `kind * max_user_layers + user`, and both filters below
/// decode it. `kind` keeps the rules that are structural — two static bodies
/// never collide, a character solver never sees a probe — and `user` is the
/// matrix a game author edits.
pub const ObjectLayer = struct {
    const non_moving: u32 = 0;
    const moving: u32 = 1;
    /// The kinematic sensor body that gives a `CharacterBody` presence in the
    /// world (see `CharacterRecord.probe`). Its own kind so the character
    /// solver can skip every one of them in one filter.
    const character: u32 = 2;
    /// A part of a character that fell (`jolt_skeletons.zig`): it meets the
    /// world, and no character is stopped by it or stands on it.
    pub const part: u32 = 3;
    /// A part that moves by itself while its character's clips play
    /// (`jolt_loose.zig`): it meets what a fallen one does, and no query meets
    /// it, for that meets the pose the character is drawn in.
    pub const live_part: u32 = 4;
    /// A part the clips move, there for its own character's `live_part`s to
    /// hang from and brush against. Nothing else meets it.
    pub const held_part: u32 = 5;
    /// A `live_part` of a limb that walks, on a character that stands by its
    /// strength: its clips put its feet on the ground, or through it, and that
    /// doesn't stop them.
    pub const walking_part: u32 = 6;
    const kind_count: u32 = 7;
    const count: u32 = kind_count * @as(u32, @intCast(layers.max_layers));

    /// Pack a kind and a user layer into the number Jolt stores.
    pub fn pack(kind: u32, user: u8) zphy.ObjectLayer {
        return @intCast(kind * @as(u32, @intCast(layers.max_layers)) + @min(user, layers.max_layers - 1));
    }

    /// Which of the kinds a packed layer is.
    fn kindOf(layer: zphy.ObjectLayer) u32 {
        return @as(u32, @intCast(layer)) / @as(u32, @intCast(layers.max_layers));
    }

    /// Which project layer a packed layer is on.
    fn userOf(layer: zphy.ObjectLayer) u8 {
        return @intCast(@as(u32, @intCast(layer)) % @as(u32, @intCast(layers.max_layers)));
    }
};

const BroadPhaseLayer = struct {
    const non_moving: zphy.BroadPhaseLayer = 0;
    const moving: zphy.BroadPhaseLayer = 1;
};

/// Maps each object layer onto its broad-phase layer.
const BroadPhaseLayerInterface = extern struct {
    interface: zphy.BroadPhaseLayerInterface = .init(@This()),
    object_to_broad_phase: [ObjectLayer.count]zphy.BroadPhaseLayer = undefined,

    fn init() BroadPhaseLayerInterface {
        var self: BroadPhaseLayerInterface = .{};
        for (0..ObjectLayer.count) |packed_layer| {
            // The user layer never changes the broad phase: only the kind does.
            // A character probe moves, so it lives in the moving one.
            self.object_to_broad_phase[packed_layer] = switch (ObjectLayer.kindOf(@intCast(packed_layer))) {
                ObjectLayer.non_moving => BroadPhaseLayer.non_moving,
                else => BroadPhaseLayer.moving,
            };
        }
        return self;
    }

    pub fn getNumBroadPhaseLayers(interface: *const zphy.BroadPhaseLayerInterface) callconv(.c) u32 {
        const self: *const BroadPhaseLayerInterface = @alignCast(@fieldParentPtr("interface", interface));
        return @intCast(self.object_to_broad_phase.len);
    }

    /// ⚠ ABI split. MSVC returns a small struct by value through a hidden output
    /// pointer; the SysV C ABI returns it in a register. Jolt's C wrapper
    /// declares this one callback both ways, so the Zig side has to match the
    /// target's convention or the arguments land in the wrong slots. Proven by
    /// building for `x86_64-windows-msvc` as well as the default gnu ABI.
    pub const getBroadPhaseLayer = if (@import("builtin").abi == .msvc)
        getBroadPhaseLayerMsvc
    else
        getBroadPhaseLayerSysV;

    fn getBroadPhaseLayerSysV(
        interface: *const zphy.BroadPhaseLayerInterface,
        layer: zphy.ObjectLayer,
    ) callconv(.c) zphy.BroadPhaseLayer {
        const self: *const BroadPhaseLayerInterface = @alignCast(@fieldParentPtr("interface", interface));
        return self.object_to_broad_phase[@intCast(layer)];
    }

    fn getBroadPhaseLayerMsvc(
        interface: *const zphy.BroadPhaseLayerInterface,
        out: *zphy.BroadPhaseLayer,
        layer: zphy.ObjectLayer,
    ) callconv(.c) *const zphy.BroadPhaseLayer {
        const self: *const BroadPhaseLayerInterface = @alignCast(@fieldParentPtr("interface", interface));
        out.* = self.object_to_broad_phase[@intCast(layer)];
        return out;
    }
};

/// Broad-phase cull: a non-moving object only needs testing against the moving
/// broad-phase layer.
const ObjectVsBroadPhaseLayerFilter = extern struct {
    filter: zphy.ObjectVsBroadPhaseLayerFilter = .init(@This()),

    pub fn shouldCollide(
        _: *const zphy.ObjectVsBroadPhaseLayerFilter,
        object_layer: zphy.ObjectLayer,
        broad_phase_layer: zphy.BroadPhaseLayer,
    ) callconv(.c) bool {
        return switch (ObjectLayer.kindOf(object_layer)) {
            ObjectLayer.non_moving => broad_phase_layer == BroadPhaseLayer.moving,
            else => true,
        };
    }
};

/// Narrow-phase pair rule: static never collides with static, and after that the
/// project's own layer matrix decides (`physics/layers.zig`).
const ObjectLayerPairFilter = extern struct {
    interface: zphy.ObjectLayerPairFilter = .init(@This()),
    /// The project's matrix, copied in at world creation so the callback needs
    /// no lock and no allocation.
    matrix: layers.Matrix = .init(),

    pub fn shouldCollide(
        interface: *const zphy.ObjectLayerPairFilter,
        first: zphy.ObjectLayer,
        second: zphy.ObjectLayer,
    ) callconv(.c) bool {
        const self: *const ObjectLayerPairFilter = @alignCast(@fieldParentPtr("interface", interface));
        // Static geometry is tested against everything that can move, which
        // includes the character probes (their own kind).
        const kinds = [2]u32{ ObjectLayer.kindOf(first), ObjectLayer.kindOf(second) };
        if (kinds[0] == ObjectLayer.non_moving and kinds[1] == ObjectLayer.non_moving) return false;
        // Nobody trips over who lies on the ground.
        if (kinds[0] >= ObjectLayer.part and kinds[1] == ObjectLayer.character) return false;
        if (kinds[1] >= ObjectLayer.part and kinds[0] == ObjectLayer.character) return false;
        if (kinds[0] == ObjectLayer.held_part and kinds[1] != ObjectLayer.live_part) return false;
        if (kinds[1] == ObjectLayer.held_part and kinds[0] != ObjectLayer.live_part) return false;
        if (kinds[0] == ObjectLayer.walking_part and kinds[1] == ObjectLayer.non_moving) return false;
        if (kinds[1] == ObjectLayer.walking_part and kinds[0] == ObjectLayer.non_moving) return false;
        return self.matrix.collide(ObjectLayer.userOf(first), ObjectLayer.userOf(second));
    }
};

/// What a `CharacterVirtual` is allowed to walk into. Two rules:
///
/// - **probes**: a probe is a sensor sitting exactly on top of its own
///   character, so a character that saw its own probe would collide with itself
///   and read as permanently grounded. `collide_characters` decides whether it
///   sees *other* characters' probes — that is character-vs-character — and the
///   body filter in `stepCharacter` is what excludes its own.
/// - **the project's matrix**, against the character's own layer, so "the ghost
///   walks through walls" works for a `CharacterBody` too.
///
/// One of these per character, because both rules need the character's own
/// state and Jolt hands the callback nothing else.
const CharacterCollisionFilter = extern struct {
    filter: zphy.ObjectLayerFilter = .init(@This()),
    matrix: *const layers.Matrix,
    layer: u8 = 0,
    collide_characters: bool = true,

    pub fn shouldCollide(
        filter: *const zphy.ObjectLayerFilter,
        object_layer: zphy.ObjectLayer,
    ) callconv(.c) bool {
        const self: *const CharacterCollisionFilter = @alignCast(@fieldParentPtr("filter", filter));
        const kind = ObjectLayer.kindOf(object_layer);
        if (kind >= ObjectLayer.part) return false;
        if (kind == ObjectLayer.character and !self.collide_characters) return false;
        return self.matrix.collide(self.layer, ObjectLayer.userOf(object_layer));
    }
};

/// What a character's ground probe may hit: the world, never a character —
/// including the one casting it, which sits exactly around the ray's origin.
const NoCharacterFilter = extern struct {
    filter: zphy.ObjectLayerFilter = .init(@This()),

    pub fn shouldCollide(
        _: *const zphy.ObjectLayerFilter,
        object_layer: zphy.ObjectLayer,
    ) callconv(.c) bool {
        return ObjectLayer.kindOf(object_layer) < ObjectLayer.character;
    }
};

/// The one body a character must never collide with: its own probe. And, for
/// one that stands by its own strength, what comes at it over its feet: that
/// is for its body to meet (`jolt_standing.zig`).
const OwnProbeFilter = extern struct {
    filter: zphy.BodyFilter = .init(@This()),
    probe: u32 = std.math.maxInt(u32),
    /// A moving body whose top is over this is let by.
    lets_by_over: f32 = std.math.inf(f32),

    pub fn shouldCollide(filter: *const zphy.BodyFilter, body_id: *const zphy.BodyId) callconv(.c) bool {
        const self: *const OwnProbeFilter = @alignCast(@fieldParentPtr("filter", filter));
        return @as(u32, @backingInt(body_id.*)) != self.probe;
    }

    pub fn shouldCollideLocked(filter: *const zphy.BodyFilter, body: *const zphy.Body) callconv(.c) bool {
        const self: *const OwnProbeFilter = @alignCast(@fieldParentPtr("filter", filter));
        if (@as(u32, @backingInt(body.getId())) == self.probe) return false;
        if (self.lets_by_over == std.math.inf(f32) or !body.isDynamic()) return true;
        return body.getWorldSpaceBounds().max[1] <= self.lets_by_over;
    }
};

/// What can keep a crouched character from standing up: everything its own step
/// collides with except itself, what only senses (a trigger, another
/// character's probe) and a one-way platform that lets it through from where
/// it is (a shelf it could jump up through it can stand up through).
const OverheadFilter = extern struct {
    filter: zphy.BodyFilter = .init(@This()),
    world: *const JoltWorld,
    position: [3]f32,

    pub fn shouldCollide(_: *const zphy.BodyFilter, _: *const zphy.BodyId) callconv(.c) bool {
        return true;
    }

    pub fn shouldCollideLocked(filter: *const zphy.BodyFilter, body: *const zphy.Body) callconv(.c) bool {
        const self: *const OverheadFilter = @alignCast(@fieldParentPtr("filter", filter));
        if (body.isSensor()) return false;
        const reference = self.world.body_to_entity.get(@backingInt(body.getId())) orelse return true;
        const record = self.world.bodies.getPtr(reference.entity) orelse return true;
        if (!record.one_way) return true;
        return !self.world.oneWayRejectsPoint(reference.body, record.one_way_normal, self.position, .{ 0, 0, 0 });
    }
};

/// What may stand between a listener and a sound (`JoltWorld.lineBlocked`):
/// anything solid, except the two entities the line joins. Sensors — triggers
/// and character probes — never block: they touch, they are not walls.
const LineOfSightFilter = extern struct {
    filter: zphy.BodyFilter = .init(@This()),
    world: *const JoltWorld,
    first: Entity,
    second: Entity,

    pub fn shouldCollide(_: *const zphy.BodyFilter, _: *const zphy.BodyId) callconv(.c) bool {
        // Decided with the body in hand, below.
        return true;
    }

    pub fn shouldCollideLocked(filter: *const zphy.BodyFilter, body: *const zphy.Body) callconv(.c) bool {
        const self: *const LineOfSightFilter = @alignCast(@fieldParentPtr("filter", filter));
        if (body.isSensor() or isLivePart(body)) return false;
        const entity = entityOf(body);
        if (entity == self.first or entity == self.second) return false;
        return !self.world.isPiece(@backingInt(body.getId()));
    }
};

/// What may stop a camera's line of sight (`JoltWorld.castStatic`): a
/// static, solid body, not one the caller names, not thinner than asked.
/// Extern, so the ignore list rides as a pointer and a length.
const StaticSightFilter = extern struct {
    filter: zphy.BodyFilter = .init(@This()),
    world: *const JoltWorld,
    ignore_ptr: [*]const Entity,
    ignore_len: usize,
    min_width: f32,

    pub fn shouldCollide(_: *const zphy.BodyFilter, _: *const zphy.BodyId) callconv(.c) bool {
        // Decided with the body in hand, below.
        return true;
    }

    pub fn shouldCollideLocked(filter: *const zphy.BodyFilter, body: *const zphy.Body) callconv(.c) bool {
        const self: *const StaticSightFilter = @alignCast(@fieldParentPtr("filter", filter));
        if (!body.isStatic() or body.isSensor()) return false;
        const entity = entityOf(body);
        for (self.ignore_ptr[0..self.ignore_len]) |skipped| {
            if (entity == skipped) return false;
        }
        if (self.world.isPiece(@backingInt(body.getId()))) return false;
        if (self.min_width > 0) {
            const bounds = body.getWorldSpaceBounds();
            if (bounds.max[0] - bounds.min[0] < self.min_width and bounds.max[2] - bounds.min[2] < self.min_width) return false;
        }
        return true;
    }
};

// ─── Events ─────────────────────────────────────────────────────────────────

/// Receives Jolt's contact callbacks and appends `CollisionEvent`s. Runs on the
/// stepping thread (zero worker threads), so it needs no locking.
const ContactSink = extern struct {
    listener: zphy.ContactListener = .init(@This()),
    owner: *JoltWorld,

    /// **One-way platforms.** Every contact is offered here before it is
    /// solved, which is the only place a platform can decline to be solid.
    ///
    /// The rule is the one a player expects and not the one a physicist would
    /// write: a one-way collider is solid only to something approaching from
    /// the side its `one_way_normal` points at *and* moving into it. Jumping up
    /// through a platform passes; falling onto it lands. Two one-way bodies
    /// never stop each other.
    pub fn onContactValidate(
        listener: *zphy.ContactListener,
        body1: *const zphy.Body,
        body2: *const zphy.Body,
        _: *const [3]zphy.Real,
        _: *const zphy.CollideShapeResult,
    ) callconv(.c) zphy.ValidateResult {
        const self: *ContactSink = @alignCast(@fieldParentPtr("listener", listener));
        // An arm that hangs loose is no reason for the body it is on to move.
        if (isLivePart(body1) != isLivePart(body2) and entityOf(body1) == entityOf(body2)) return .reject_all_contacts;
        // A lift is ground as well.
        if (walksOn(body1, body2) or walksOn(body2, body1)) return .reject_all_contacts;
        // Two bodies a joint holds together do not also collide, unless the
        // joint says `collide_connected` (docs/PHYSICS.md -> "Joints").
        if (jolt_joints.holdsApart(self.owner, entityOf(body1), entityOf(body2))) return .reject_all_contacts;
        if (self.owner.oneWayRejects(body1, body2)) return .reject_contact;
        if (self.owner.oneWayRejects(body2, body1)) return .reject_contact;
        // The last of the room is for the ground. A trigger takes none.
        if (jolt_glue.JPC_ZG_System_ContactCount(self.owner.system) < JoltWorld.max_contacts - JoltWorld.ground_contacts) return .accept_all_contacts;
        if (!body1.isDynamic() or !body2.isDynamic() or body1.isSensor() or body2.isSensor()) return .accept_all_contacts;
        self.owner.is_full = true;
        return .reject_all_contacts;
    }

    pub fn onContactAdded(
        listener: *zphy.ContactListener,
        body1: *const zphy.Body,
        body2: *const zphy.Body,
        manifold: *const zphy.ContactManifold,
        _: *zphy.ContactSettings,
    ) callconv(.c) void {
        const self: *ContactSink = @alignCast(@fieldParentPtr("listener", listener));
        // What a loose arm brushes is told to nobody.
        if (isLivePart(body1) or isLivePart(body2)) return;
        if (isPart(body1) or isPart(body2)) {
            // Sixteen parts on one floor are one body on it.
            if (!jolt_touches.begin(self.owner, entityOf(body1), entityOf(body2))) {
                self.owner.recordContactPoints(body1, body2, manifold);
                return;
            }
        } else if (jolt_touches.goesOn(self.owner, entityOf(body1), entityOf(body2))) {
            self.owner.recordContactPoints(body1, body2, manifold);
            return;
        }
        // The manifold stores contact points relative to `base_offset` to keep
        // precision at large coordinates; the first point is representative
        // enough for gameplay.
        var point = math.vec3_zero;
        if (manifold.shape1_relative_contact.num_points > 0) {
            const relative = manifold.shape1_relative_contact.points[0];
            point = math.vec3(
                @as(f32, @floatCast(manifold.base_offset[0])) + relative[0],
                @as(f32, @floatCast(manifold.base_offset[1])) + relative[1],
                @as(f32, @floatCast(manifold.base_offset[2])) + relative[2],
            );
        }
        self.owner.pushEvent(.{
            .a = entityOf(body1),
            .b = entityOf(body2),
            .began = true,
            .point = point,
            .normal = math.vec3(manifold.normal[0], manifold.normal[1], manifold.normal[2]),
            .impulse = approachImpulse(body1, body2, point, manifold.normal),
            .is_trigger = isTriggerBody(body1) or isTriggerBody(body2),
        });
        self.owner.recordContactPoints(body1, body2, manifold);
    }

    /// Fires every step while two bodies stay in contact. Only the first and the
    /// last are interesting to a script, so no event — but the points are this
    /// step's contacts, which is what the debug draw shows.
    pub fn onContactPersisted(
        listener: *zphy.ContactListener,
        body1: *const zphy.Body,
        body2: *const zphy.Body,
        manifold: *const zphy.ContactManifold,
        _: *zphy.ContactSettings,
    ) callconv(.c) void {
        const self: *ContactSink = @alignCast(@fieldParentPtr("listener", listener));
        if (isLivePart(body1) or isLivePart(body2)) return;
        self.owner.recordContactPoints(body1, body2, manifold);
    }

    pub fn onContactRemoved(
        listener: *zphy.ContactListener,
        pair: *const zphy.SubShapeIdPair,
    ) callconv(.c) void {
        const self: *ContactSink = @alignCast(@fieldParentPtr("listener", listener));
        // Only body ids survive here — the bodies themselves may already be
        // gone — so the entity comes from our own side table.
        const first_ref = self.owner.body_to_entity.get(@backingInt(pair.first.body_id)) orelse return;
        const second_ref = self.owner.body_to_entity.get(@backingInt(pair.second.body_id)) orelse return;
        if (first_ref.part != types.no_part or second_ref.part != types.no_part) {
            const asleep = !first_ref.body.isActive() and !second_ref.body.isActive();
            if (!jolt_touches.end(self.owner, first_ref.entity, second_ref.entity, asleep)) return;
        }
        self.owner.pushEvent(.{
            .a = first_ref.entity,
            .b = second_ref.entity,
            .began = false,
            .is_trigger = first_ref.is_trigger or second_ref.is_trigger,
        });
    }
};

/// Notes every body that wakes within a step as it was while it slept: a blow wakes a body
/// and moves it at once, and by then the list of what moves is made (`JoltWorld.keepOut`).
/// On the stepping thread too.
const WakeSink = extern struct {
    listener: zphy.BodyActivationListener = .init(@This()),
    owner: *JoltWorld,

    pub fn onBodyActivated(listener: *zphy.BodyActivationListener, body_id: *const zphy.BodyId, _: u64) callconv(.c) void {
        const self: *WakeSink = @alignCast(@fieldParentPtr("listener", listener));
        const world = self.owner;
        var mover: types.Mover = undefined;
        if (!jolt_glue.JPC_ZG_Body_Note(@ptrCast(world.system), @backingInt(body_id.*), &mover)) return;
        // Without memory for it nobody looks where the blow took it: the next step does.
        world.woken.append(world.allocator, mover) catch return;
    }

    pub fn onBodyDeactivated(_: *zphy.BodyActivationListener, _: *const zphy.BodyId, _: u64) callconv(.c) void {}
};

/// True for a `RigidBody.is_trigger` volume (a character's kinematic sensor
/// probe is NOT a trigger — it represents a solid character capsule).
fn isTriggerBody(body: *const zphy.Body) bool {
    return body.isSensor() and ObjectLayer.kindOf(body.getObjectLayer()) != ObjectLayer.character;
}

/// True for a part of a character that fell.
fn isPart(body: *const zphy.Body) bool {
    return ObjectLayer.kindOf(body.getObjectLayer()) == ObjectLayer.part;
}

/// True for a part of a character whose clips play.
fn isLivePart(body: *const zphy.Body) bool {
    return ObjectLayer.kindOf(body.getObjectLayer()) > ObjectLayer.part;
}

/// True for a part of a limb that walks, on something that moves by itself.
fn walksOn(body: *const zphy.Body, other: *const zphy.Body) bool {
    return ObjectLayer.kindOf(body.getObjectLayer()) == ObjectLayer.walking_part and !other.isDynamic();
}

/// The entity id rides in the body's user data, so a callback holding only a
/// `*const Body` can name it without a lookup.
fn entityOf(body: *const zphy.Body) Entity {
    return @truncate(body.user_data);
}

/// **How hard two bodies met** (`CollisionEvent.impulse`, docs/PHYSICS.md). Jolt reports a contact before it is solved, so the impulse
/// is what it would take to stop the approach: the closing speed along the
/// normal (which pushes body 2 out of body 1) times the pair's reduced mass.
/// Zero when a sensor is involved or neither body can move.
fn approachImpulse(body1: *const zphy.Body, body2: *const zphy.Body, point: math.Vec, normal: [4]f32) f32 {
    if (body1.isSensor() or body2.isSensor()) return 0;
    const inverse1 = inverseMassOf(body1);
    const inverse2 = inverseMassOf(body2);
    const total = inverse1 + inverse2;
    if (!(total > 0)) return 0;
    const first = pointVelocity(body1, point);
    const second = pointVelocity(body2, point);
    const closing = (second[0] - first[0]) * normal[0] + (second[1] - first[1]) * normal[1] + (second[2] - first[2]) * normal[2];
    return @max(0, -closing) / total;
}

fn inverseMassOf(body: *const zphy.Body) f32 {
    // Only a dynamic body has an inverse mass: Jolt asserts on a kinematic
    // one's `GetInverseMass` (it is driven, so it weighs infinitely much here).
    if (!body.isDynamic()) return 0;
    return body.getMotionProperties().getInverseMass();
}

/// The body's velocity at a world point: linear plus the spin's part.
fn pointVelocity(body: *const zphy.Body, point: math.Vec) math.Vec {
    if (body.isStatic()) return math.vec3_zero;
    const linear = body.getLinearVelocity();
    const angular = body.getAngularVelocity();
    const centre = body.getCenterOfMassPosition();
    const arm = math.vec3(
        point[0] - @as(f32, @floatCast(centre[0])),
        point[1] - @as(f32, @floatCast(centre[1])),
        point[2] - @as(f32, @floatCast(centre[2])),
    );
    return math.vec3(
        linear[0] + angular[1] * arm[2] - angular[2] * arm[1],
        linear[1] + angular[2] * arm[0] - angular[0] * arm[2],
        linear[2] + angular[0] * arm[1] - angular[1] * arm[0],
    );
}

// ─── Global Jolt state ──────────────────────────────────────────────────────
// `zphy.init` registers process-wide allocation hooks and the type factory, and
// asserts it is called exactly once. Tests open several sessions in a row, so it
// is reference counted here. Owner-thread only, like every other op.
//
// ⚠ **The allocation hook is process-global and is read on every Jolt
// allocation**, for as long as any world exists — so whatever backs it has to
// outlive every world in the process, not just the one that installed it. It
// used to be the allocator of whichever world happened to be created *first*,
// which is a trap the moment a caller's allocator is not process-lifetime:
// `ops.Session.allocator` is a counting wrapper that lives INSIDE the Session
// (docs/TESTING.md → "What is counted"), so a Session closed while a second one
// still simulated would have left Jolt writing through a freed wrapper. Today
// that is only avoided because the one nested Session (`replay`'s) opens and
// closes inside a single op call — an invariant nothing enforced.
//
// So the heap is **this module's**, for the lifetime of the process, and
// `globalAcquire` takes no allocator at all: there is no way to offer Jolt one
// that can die. Per-world Zig-side allocations still use the world's own
// allocator, so a Session's counter keeps seeing the engine's own bookkeeping.

/// Jolt's C++ heap, for the lifetime of the process. Never destroyed: `zphy.
/// init` hands its address to Jolt's C side, and the last `zphy.deinit` frees
/// the memory but says nothing about when the *allocator* may go away.
///
/// A general-purpose allocator rather than `std.heap.page_allocator` because
/// Jolt makes many small 16-byte-aligned allocations and the page allocator
/// rounds every one of them up to the OS allocation granularity (64 KB on
/// Windows). In a build with safety checks it is the one that finds leaks (see
/// `check_jolt_heap_leaks`). It keeps the sum of what it handed out
/// (`heapBytes`); its limit is no limit.
var checked_heap: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .init;

/// The heap `zphy.init` gets. The step runs on one thread, but the shapes of
/// streamed ground are made on several at once (`jolt_ground_mesh.zig`), each
/// with thousands of allocations: a release build takes the C library's heap,
/// which does not send them one by one through a lock, and counts what is out of it.
fn joltHeap() std.mem.Allocator {
    return if (heap_is_shared) shared_heap.allocator() else checked_heap.allocator();
}

const heap_is_shared = !check_jolt_heap_leaks and builtin.link_libc and !builtin.single_threaded and !builtin.cpu.arch.isWasm();
var shared_heap: CountedHeap = .{ .under = std.heap.c_allocator };

/// A shape of the engine's, for who keeps one (`Hold.keepPiece`).
pub const Shape = zphy.Shape;

/// Room Jolt works in during a step, taken once for every world.
const step_room_bytes = 24 * 1024 * 1024;

/// What Jolt holds now for every world of this process: bodies, shapes,
/// contacts. Not the room it works in. Null: it was given another heap than
/// `joltHeap`.
pub fn heapBytes() ?u64 {
    if (zphy.memAllocator() == null) return 0;
    if (!globalHeapIs(joltHeap())) return null;
    const out = if (heap_is_shared) shared_heap.bytes() else checked_heap.total_requested_bytes;
    return out -| step_room_bytes;
}

/// Whether the last `globalRelease` checks Jolt's heap for leaks.
///
/// Owning the heap costs us the leak check we used to get for free, because the
/// hook was `std.testing.allocator` (or the CLI's `init.gpa`) and those report
/// what is still held when they are torn down. This puts it back in exactly the
/// modes that had it: after the last world is destroyed and `zphy.deinit` has
/// run, nothing is left to hold Jolt memory, so anything still allocated is a
/// leak. `DebugAllocator.detectLeaks` logs each one through `std.log.err`,
/// which Zig's test runner counts as a failing test.
const check_jolt_heap_leaks = std.debug.runtime_safety;

var global_refs: usize = 0;

fn globalAcquire() !void {
    if (global_refs == 0) {
        // Zero worker threads: jobs run inline on the calling thread. See the
        // file header — that is the design, not a limitation to fix later.
        try zphy.init(joltHeap(), .{ .temp_allocator_size = step_room_bytes, .num_threads = 0 });
        jolt_glue.JPC_ZG_AllowMeshPairs();
        jolt_glue.JPC_ZG_GroundMesh_Init();
        // Every character counts itself on this one, and those of a world that
        // goes back come and go without counting (`jolt_hold.zig`).
        jolt_glue.JPC_ZG_DefaultMaterial_SetRefCount(jolt_hold.plenty);
    }
    // The invariant the whole arrangement above exists for, checked on every
    // acquire because it costs one pointer compare: the hook is ours, so it can
    // never be a caller's — and can never be outlived by a world.
    std.debug.assert(globalHeapIs(joltHeap()));
    global_refs += 1;
}

fn globalRelease() void {
    std.debug.assert(global_refs > 0);
    global_refs -= 1;
    if (global_refs == 0) {
        warm = false;
        // No character is left: Jolt's own reference is the last.
        jolt_glue.JPC_ZG_DefaultMaterial_SetRefCount(1);
        zphy.deinit();
        if (check_jolt_heap_leaks) {
            const leaked = checked_heap.detectLeaks();
            if (leaked != 0) log.err(
                "Jolt heap: {d} allocation(s) still held after the last physics world was destroyed",
                .{leaked},
            );
        }
    }
}

/// **A world's block of memory, as Jolt asks for it** (docs/PHYSICS.md → "Going
/// back a few ticks"). Between `enterMemory` with it and with null, everything
/// Jolt allocates and frees on this thread is in the block.
pub const MemoryHook = zphy.MemoryBlock;

pub fn memoryHook(block: *StateBlock) MemoryHook {
    const calls = struct {
        fn of(context: *anyopaque) *StateBlock {
            return @ptrCast(@alignCast(context));
        }

        fn take(context: *anyopaque, size: usize, alignment: usize) ?[*]u8 {
            return of(context).take(size, alignment) orelse {
                of(context).spilled = true;
                return null;
            };
        }

        fn give(context: *anyopaque, piece: [*]u8) void {
            of(context).give(piece);
        }

        fn owns(context: *anyopaque, piece: [*]const u8) bool {
            return of(context).owns(piece);
        }

        fn roomOf(context: *anyopaque, piece: [*]const u8) usize {
            return of(context).roomOf(piece);
        }
    };
    return .{ .context = block, .take = calls.take, .give = calls.give, .owns = calls.owns, .roomOf = calls.roomOf };
}

pub fn enterMemory(hook: ?*const MemoryHook) void {
    zphy.memory_block = hook;
}

/// Have Jolt allocate what it allocates at the first step of any world and
/// keeps for all of them (its page of jobs), so that no block gets it.
pub fn warmUp() JoltWorld.InitError!void {
    if (warm) return;
    const world = try JoltWorld.create(joltHeap());
    defer world.destroy();
    const settings = zphy.SphereShapeSettings.create(1) catch return error.PhysicsInitFailed;
    defer settings.asShapeSettings().release();
    const shape = settings.asShapeSettings().createShape() catch return error.PhysicsInitFailed;
    defer shape.release();
    const bodies = world.system.getBodyInterfaceMut();
    const body = bodies.createAndAddBody(.{ .shape = shape, .object_layer = ObjectLayer.pack(ObjectLayer.moving, 0) }, .activate) catch return error.PhysicsInitFailed;
    world.step(1.0 / 60.0);
    bodies.removeAndDestroyBody(body);
    warm = true;
}

/// `warmUp` has run since the last `zphy.init`.
var warm: bool = false;

/// Keep Jolt itself for work around a world's end (`PhysicsWorld.destroy`).
pub fn holdJolt() JoltWorld.InitError!void {
    globalAcquire() catch return error.PhysicsInitFailed;
}

pub fn letJoltGo() void {
    globalRelease();
}

/// Whether Jolt's process-global allocation hook is `candidate`.
///
/// The answer must be "yes" for this module's `joltHeap` and "no" for every
/// allocator a caller could hand `JoltWorld.create`; `physics_tests.zig` asserts
/// both. Exposed because that invariant is the only interesting thing about the
/// hook, and reading it out of the binding is otherwise destructive
/// (`zphy.preReload` takes the state away).
pub fn globalHeapIs(candidate: std.mem.Allocator) bool {
    const hook = zphy.memAllocator() orelse return false;
    return std.meta.eql(hook, candidate);
}

// ─── The world ──────────────────────────────────────────────────────────────

/// What forces a body to be rebuilt rather than retuned. Shape and motion type
/// are baked into the Jolt body when it is created; mass, friction, restitution,
/// damping and gravity are re-applied on every `sync` instead, so editing those
/// mid-play just works.
const BodyShapeSignature = struct {
    motion: components.MotionType,
    shape: components.ColliderShape,
    size: [3]f32,
    radius: f32,
    height: f32,
    offset: [3]f32,
    is_trigger: bool,
    lock_rotation: bool,
    /// The whole `mesh` buffer, so changing the file rebuilds the shape.
    mesh: [components.collider_mod.max_mesh_len + 1]u8,
    mesh_len: u8,
    /// The scale actually baked into the shape (`[1,1,1]` when `scaled` is off).
    scale: [3]f32,
    /// The packed object layer, so a change of `Collider.layer` rebuilds the
    /// body — Jolt fixes a body's layer when it is created.
    object_layer: u16,
    /// One-way platforms are decided in the contact callback, from the body's
    /// own record, so a change has to rebuild nothing but is part of the
    /// signature for clarity.
    one_way: bool,
    /// Everything a `Tilemap`'s colliders depend on, in one number; 0 when the
    /// body is an ordinary `Collider` (`tile_colliders.signature`).
    tiles: u64 = 0,
    /// Whether a thin box is a body (`JoltWorld.thin_boxes`).
    thin_boxes: bool,

    fn of(rigid: RigidBody, collider: Collider, scale: [3]f32, object_layer: u16, thin_boxes: bool) BodyShapeSignature {
        return .{
            .thin_boxes = thin_boxes,
            .motion = rigid.motion,
            .shape = collider.shape,
            .size = .{ collider.size[0], collider.size[1], collider.size[2] },
            .radius = collider.radius,
            .height = collider.height,
            .offset = .{ collider.offset[0], collider.offset[1], collider.offset[2] },
            .is_trigger = rigid.is_trigger,
            .lock_rotation = rigid.lock_rotation,
            .mesh = collider.mesh,
            .mesh_len = collider.mesh_len,
            .scale = scale,
            .object_layer = object_layer,
            .one_way = collider.one_way,
        };
    }
};

/// One streamed chunk's static body (`setStaticMesh`).
pub const StaticMeshRecord = struct {
    id: zphy.BodyId,
    body: *zphy.Body,
    shape: *zphy.Shape,
    /// It stands only under what moves (`setGroundMesh`).
    piece: bool = false,
};

pub const BodyRecord = struct {
    /// Solid from one side only (`Collider.one_way`), read by the contact
    /// validation callback.
    one_way: bool = false,
    /// Which side that is, in world space.
    one_way_normal: [3]f32 = .{ 0, 1, 0 },
    id: zphy.BodyId,
    /// Stable for the body's lifetime; direct access is safe because nothing
    /// else touches the physics system between steps.
    body: *zphy.Body,
    shape: *zphy.Shape,
    signature: BodyShapeSignature,
    motion: components.MotionType,
    /// The `RigidBody` values last pushed into Jolt, so `sync` can tell a real
    /// edit from an unchanged frame (and wake the body only for a real one).
    tuning: RigidBody,
    /// The parent entity's world-space origin at the last `sync`, so a
    /// **moving** parent under a dynamic body can be reported once
    /// (docs/PHYSICS.md -> "Parented bodies"). Zero when there is no parent,
    /// which is also what `parentOrigin` answers, so an unparented body never
    /// trips the check.
    parent_origin: math.Vec = math.vec3_zero,
    /// The world's `write_revision` when a piece of a broken thing got its
    /// body between two syncs (`jolt_trial.exchange`); 0 for one `sync` made.
    /// The entity was born after the last `sync`, but this body is its own.
    made_at: u64 = 0,
    /// Marks bodies still present in the ECS during a `sync` sweep.
    seen: bool = false,
};

// ─── Characters ─────────────────────────────────────────────────────────────

/// ⚠ The vendored zphysics binding's `CharacterVirtualSettings` is **stale for
/// Jolt 5.3.1** and cannot be used to write these fields: 5.3 added a
/// `CharacterID mID` in front of `mMass`, so the binding's `mass` lands on the
/// id and its `max_strength` lands on the mass. (It is also missing
/// `mInnerBodyIDOverride`, which shifts `inner_body_layer`.) Everything from
/// `mShapeOffset` on is correct again because that field is 16-byte aligned.
///
/// The binding's `create`/`release` are unusable for a second reason: they
/// `@ptrCast` between the translated (8-aligned) and the hand-written
/// (16-aligned) struct without an `@alignCast`, which is a compile error on this
/// pin. So the two C entry points are declared here directly, exactly as
/// `assertJoltLayout` declares `JPC_BodyCreationSettings_SetDefault`.
///
/// So this is the hand-written mirror the repo's own rule asks for
/// (`vendor/zphysics/PORTING.md`: "never let translate-c own the layout of a
/// struct that crosses the ABI"), used as a `@ptrCast` view over the object
/// `JPC_CharacterVirtualSettings_Create` returns. `assertCharacterLayout`
/// checks it against the C++ constructor's own defaults at startup, so a Jolt
/// bump that moves a field fails loudly instead of writing into the wrong one.
extern fn JPC_CharacterVirtualSettings_Create() ?*anyopaque;
extern fn JPC_CharacterVirtualSettings_Release(settings: *anyopaque) void;

const CharacterVirtualSettingsAbi = extern struct {
    // `JPH::CharacterBaseSettings`, spelled out field by field rather than
    // embedded as a `zphy.CharacterBaseSettings`. The C++ class is not POD (a
    // virtual destructor), so the C++ ABI lays the derived class's first member
    // into the base's TAIL PADDING: with 4-byte pointers (wasm32, the web build)
    // `mShape` ends at 60 and `mID` sits at 60, inside the 64-byte base, where an
    // embedded extern struct would have put `id` at 64 — `assertCharacterLayout`
    // caught it as a mass of 100 and an id of 70.0f. Flat, the natural layout is
    // the C++ one on every target (64-bit: `mShape` ends at 64, `id` at 64).
    header: zphy.RefTargetHeader(16),
    up: [4]f32 align(16), // 4th element ignored
    supporting_volume: [4]f32 align(16), // JPH::Plane, 4th element used
    max_slope_angle: f32,
    enhanced_internal_edge_removal: bool,
    shape: *zphy.Shape,
    /// `JPH::CharacterID`, assigned by the C++ constructor. Never written here.
    id: u32,
    mass: f32,
    max_strength: f32,
    shape_offset: [4]f32 align(16), // 4th element ignored
    back_face_mode: zphy.BackFaceMode,
    predictive_contact_distance: f32,
    max_collision_iterations: u32,
    max_constraint_iterations: u32,
    min_time_remaining: f32,
    collision_tolerance: f32,
    character_padding: f32,
    max_num_hits: u32,
    hit_reduction_cos_max_angle: f32,
    penetration_recovery_speed: f32,
    // The tail (inner body shape / id override / layer) is deliberately not
    // mirrored: nothing here writes it, and Jolt's own default-constructed
    // values are correct.
};

/// What forces a character to be rebuilt rather than retuned: only the standing
/// capsule (crouching swaps the shape in place, `applyCrouch`).
/// Slope, step height, gravity, mass and `lock_2d` are read fresh every step, so
/// editing them mid-play takes effect on the next frame.
const CharacterShapeSignature = struct {
    radius: f32,
    height: f32,

    fn of(body: CharacterBody) CharacterShapeSignature {
        return .{ .radius = body.radius, .height = body.height };
    }
};

/// `sparse_set.null_entity` under a shorter name, for the record above.
const sparse_set_null: Entity = @import("../ecs/sparse_set.zig").null_entity;

const CharacterRecord = struct {
    character: *zphy.CharacterVirtual,
    /// The standing capsule, shared by the character and its probe (see
    /// `createCharacter` for the reference accounting).
    shape: *zphy.Shape,
    /// The crouched one, made the first time it crouches and kept (a blocked
    /// character is asked every step whether it fits standing), and the height
    /// it was made for.
    low_shape: ?*zphy.Shape = null,
    low_height: f32 = 0,
    /// The height of the capsule it has NOW, metres: `height` standing. Differs
    /// from what the component asks for while something is overhead.
    /// Simulation state: saved with the character (`saveState`).
    stature: f32,
    /// A kinematic **sensor** body that follows the character, so the rest of
    /// the world can see it: triggers report it, rays hit it, contact events
    /// name its entity. It is a sensor so it pushes nothing (the character
    /// solver does the pushing, with `CharacterBody.mass`) and it lives in its
    /// own object layer so no character ever collides with a probe — including
    /// its own, which would otherwise read as permanent ground.
    ///
    /// Jolt never lets a sensor sleep ("they would stop detecting collisions
    /// with sleeping bodies"), so a character standing still on a coin keeps
    /// overlapping it.
    probe_id: zphy.BodyId,
    signature: CharacterShapeSignature,
    tuning: CharacterBody,
    /// Horizontal velocity the game asked for, m/s. Sticky: it holds until the
    /// next `move`, so a script sets it from input every frame.
    desired: math.Vec = math.vec3_zero,
    /// Vertical speed to take on the next step (`jump`, `setVelocity`).
    pending_vertical: ?f32 = null,
    /// The solver's own verdict after the last step.
    grounded: bool = false,
    /// Which entity it is standing on, or `null_entity` when it is in the air
    /// or standing on something with no entity (a raw Jolt body). See
    /// `findGround`.
    ground_entity: Entity = sparse_set_null,
    /// The surface normal under its feet; up when there is nothing there.
    ground_normal: math.Vec = math.vec3(0, 1, 0),
    /// Whether the character is pressing against a steep wall after the last step.
    wall_touching: bool = false,
    /// Which entity that wall belongs to, or `null_entity`.
    wall_entity: Entity = sparse_set_null,
    /// Outward surface normal of that wall.
    wall_normal: math.Vec = math.vec3_zero,
    /// C++ `CharacterContactListener` enforcing one-way platforms for this character.
    contact_listener: ?*anyopaque = null,
    /// **The frame it moves in**, m/s (docs/PHYSICS.md -> "Moving
    /// platforms"): the ground's own motion where it stands while it stands on
    /// something, and the motion it left its last ground with while it is in
    /// the air — so a jump off a moving platform keeps the platform's speed
    /// until it lands. `move` and `jump` are relative to it. Simulation state:
    /// saved with the character (`saveState`).
    frame: math.Vec = math.vec3_zero,
    /// Metres it still owes a floor that went DOWN this step: the character
    /// solver sweeps against the platform where it was, so a rider of a
    /// descending lift would hang one step above it. Paid after the rigid-body
    /// solver has moved the platform (`settleCharacters`); zero between steps.
    settle: f32 = 0,
    /// Radians the ground turned the character about up this step (a
    /// turntable), applied to its facing by `writeBack` and then cleared.
    turn: f32 = 0,
    /// The project collision layer the character is on.
    layer: u8 = 0,
    /// Where `writeBack` last put the character, in **world** space, so a game
    /// writing a *different* position is understood as a teleport instead of
    /// being fought. World space because `sync` compares it against the
    /// entity's world transform.
    last_written: math.Vec = math.vec3_zero,
    /// See `BodyRecord.parent_origin`.
    parent_origin: math.Vec = math.vec3_zero,
    seen: bool = false,
    /// It stays where it is through this step (`types.Mover.held`).
    held: bool = false,
};

pub const JoltWorld = struct {
    allocator: std.mem.Allocator,
    system: *zphy.PhysicsSystem,
    broad_phase_layers: *BroadPhaseLayerInterface,
    object_vs_broad_phase: *ObjectVsBroadPhaseLayerFilter,
    object_layer_pairs: *ObjectLayerPairFilter,
    contacts: *ContactSink,
    /// The project's collision layers, and which pairs ignore each other. The
    /// pair filter holds its own copy (it is called from C with nothing but
    /// itself); this is the authority the character filters point at.
    layer_matrix: layers.Matrix = .init(),
    /// Collision geometry loaded from glTF files, one entry per path.
    meshes: mesh_shapes.Cache,
    /// The mesh and convex shapes built from `meshes`, one per (kind, file):
    /// a level of eight islands from one model builds its hull once, and a
    /// Stop, a Retry or a level change builds nothing again.
    built_shapes: BuiltShapes = .{},
    /// `World.thin_boxes_are_solid`, as the last `sync` read it.
    thin_boxes: bool = true,
    /// Tile maps loaded for their solid cells, one entry per path.
    tiles: tile_colliders.Cache,
    bodies: std.AutoHashMapUnmanaged(Entity, BodyRecord) = .empty,
    characters: std.AutoHashMapUnmanaged(Entity, CharacterRecord) = .empty,
    /// The characters by entity id, the order they step in (`sortCharacters`).
    step_order: std.ArrayList(Entity) = .empty,
    /// Raw body id → the entity and body behind it, for `onContactRemoved`
    /// (which has no bodies) and for `raycast` (which has only an id).
    body_to_entity: std.AutoHashMapUnmanaged(u32, BodyRef) = .empty,
    collisions: std.ArrayList(CollisionEvent) = .empty,
    /// Everything currently touching, so `overlaps` is a lookup.
    touching: types.OverlapSet = .{},
    /// **This step's contact points**, for the debug draw: every manifold point
    /// the listener saw added or persisted during the last `step`, cleared at
    /// the start of the next. A fixed buffer, so a step records them with no
    /// allocation (docs/PHYSICS.md → "Seeing it: the debug draw").
    contact_points: [types.max_contact_points]types.ContactPoint = undefined,
    contact_point_count: usize = 0,
    /// Steps since the last `reset` that had more contacts than there is room
    /// for (`max_contacts`, `max_pairs`).
    left_out: u32 = 0,
    /// Room for the pairs of two people that touch, full again before each step.
    crowd: jolt_glue.Crowd = .{},
    /// Whether this step passed over a contact of two that move.
    is_full: bool = false,
    /// World gravity, kept here because a character integrates it itself.
    gravity: math.Vec = math.vec3(0, -9.81, 0),
    /// Cleared whenever the body set changes, so the next step re-optimises.
    broad_phase_ready: bool = false,
    /// One warning per world for a dynamic body under a moving parent
    /// (`noteParentMotion`).
    warned_moving_parent: bool = false,
    /// Every `Joint` built as a Jolt constraint, by the entity that carries
    /// it (`jolt_joints.zig`, docs/PHYSICS.md -> "Joints").
    joints: std.AutoHashMapUnmanaged(Entity, jolt_joints.Record) = .empty,
    /// Entity pairs a joint holds together without letting them collide,
    /// with how many joints do (`OverlapSet.key` order).
    jointed: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// One warning per world for a joint between two bodies that never move.
    warned_static_joint: bool = false,
    /// Every enabled `Buoyancy` pool, in world space, as the last `sync` read
    /// them (`water.zig`, docs/PHYSICS.md -> "Buoyancy").
    water: std.ArrayList(water_mod.Water) = .empty,
    /// The scene's clock, which says where those with waves have them.
    scene_time: f32 = 0,
    /// Every `Vehicle` as a Jolt `VehicleConstraint`, by the chassis entity
    /// (`jolt_vehicles.zig`, docs/PHYSICS.md -> "Vehicles").
    vehicles: std.AutoHashMapUnmanaged(Entity, jolt_vehicles.Record) = .empty,
    /// One warning per world for a Vehicle on a body that is not dynamic.
    warned_static_vehicle: bool = false,
    warned_vehicle_wheels: bool = false,
    /// The same for a `mesh` collider on a body that moves.
    warned_moving_mesh: bool = false,
    /// One warning a play for a speed, and one for a spin, past what Jolt moves a body at (`setSpeed`).
    warned_speed: bool = false,
    warned_spin: bool = false,
    /// One more for a `Transform` that is no place at all (`placeOf`).
    warned_place: bool = false,
    /// And for a character there is no room for (`jolt_skeletons.sayNoBodies`).
    warned_full: bool = false,
    /// **Streamed terrain chunks** (docs/PROCGEN.md -> "Collision"): one
    /// static mesh body per chunk, keyed by the caller (a `Planet` entity and
    /// a chunk key), outside the entity map — `sync` never touches them, and
    /// a raycast hit on one names the entity it was given.
    static_meshes: std.AutoHashMapUnmanaged(u64, StaticMeshRecord) = .empty,
    /// The entities whose height map is ground, one of those bodies each
    /// (`setHeightField`). While there is one, every body that moves by itself
    /// is swept through its step (`sweepsEvery`).
    height_fields: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    /// Who keeps the ground that stands only under what moves (`setGroundHook`).
    ground_hook: ?types.GroundHook = null,
    /// What woke within the step, and who notes it (`noteWaking`).
    woken: std.ArrayList(types.Mover) = .empty,
    wakes: WakeSink,
    /// Every `ActiveRagdoll` by its root, and every `Grab` by its hand
    /// (`jolt_ragdolls.zig`, docs/PHYSICS.md -> "Active ragdolls").
    ragdolls: std.AutoHashMapUnmanaged(Entity, jolt_ragdolls.Record) = .empty,
    grabs: std.AutoHashMapUnmanaged(Entity, jolt_ragdolls.GrabRecord) = .empty,
    /// Every `Ragdoll`, and the bodies of the ones that fell
    /// (`jolt_skeletons.zig`, docs/PHYSICS.md -> "A character that falls").
    skeletons: jolt_skeletons.Table = .{},
    /// Set while a chunk of the agent's runs that may be taken back: the
    /// bodies it made and the ones it took away (`jolt_trial.zig`).
    trial: ?jolt_trial.Trial = null,

    /// What a body id resolves to. A character's part names what carries it as
    /// its entity, and the one that has the `Ragdoll` as its `owner`.
    pub const BodyRef = struct { entity: Entity, body: *zphy.Body, is_trigger: bool = false, piece: bool = false, part: u8 = types.no_part, owner: Entity = sparse_set_null };

    /// Bodies one scene may have at once. Jolt pre-allocates from this, so it is
    /// a ceiling, not a target; a scene that exceeds it logs and skips the rest.
    pub const max_bodies: u32 = 4096;
    /// Contacts that one step has room for. A heap of people has more of them
    /// than bodies: each is sixteen, and every one of those meets three others.
    /// Jolt keeps each contact in 864 bytes of what a step may use
    /// (`step_room_bytes`), and stops the program when those run out.
    /// Below it nothing depends on it, not even the order of the events.
    pub const max_contacts: u32 = 4 * max_bodies;
    /// The part of that room which only what stands still gets, floors and
    /// walls and lifts: past the rest of it, two that both move pass through
    /// each other for a step, and nobody falls through the ground.
    pub const ground_contacts: u32 = max_bodies;
    /// Pairs of bodies near enough to touch that one step looks at. In a heap
    /// most of them don't, and one of them costs 40 bytes.
    pub const max_pairs: u32 = 8 * max_bodies;
    /// How many of those may be parts of two people: the others are for the ground.
    pub const max_crowd_pairs: u32 = max_pairs - max_bodies;
    /// Collision events kept per frame; beyond this the oldest are dropped so a
    /// pathological pile-up cannot exhaust memory.
    pub const max_events: usize = 4096;
    /// Gravity in m/s², Y up.
    pub const default_gravity = math.vec3(0, -9.81, 0);
    /// Half-extent of a `plane` collider, i.e. how far the ground reaches.
    pub const plane_half_extent: f32 = 500.0;
    /// Half-thickness of a `plane` collider; its top face sits at the entity's Y.
    pub const plane_half_thickness: f32 = 0.5;

    pub const InitError = error{ OutOfMemory, PhysicsInitFailed };

    /// Create the simulation. Heap-allocated because the Jolt callbacks hold
    /// pointers back into it. Release with `destroy`.
    ///
    /// `allocator` owns **this world's Zig side only** — the world struct, the
    /// filter objects, the entity/body maps and the event queues — and may be
    /// anything with the world's lifetime, including a per-Session counting
    /// wrapper. Jolt's own C++ heap is *not* on it: that hook is process-global
    /// and belongs to this module (see "Global Jolt state").
    pub fn create(allocator: std.mem.Allocator) InitError!*JoltWorld {
        return createIn(allocator, allocator);
    }

    /// `create`, with what is read from files (the glTF geometry, the shapes
    /// built from it, the tile maps) on an allocator of its own: a world that
    /// can go back has the rest in one block of memory (`memoryHook`), and
    /// those stay out of it.
    pub fn createIn(allocator: std.mem.Allocator, content_allocator: std.mem.Allocator) InitError!*JoltWorld {
        try assertJoltLayout();
        try jolt_glue.assertLayout();

        // `allocator` is this world's, and stays this world's: Jolt's own heap
        // is the module's process-lifetime one (see "Global Jolt state").
        globalAcquire() catch return error.PhysicsInitFailed;
        errdefer globalRelease();
        // Needs the Jolt globals, so it runs after `globalAcquire`.
        try assertCharacterLayout();

        const self = try allocator.create(JoltWorld);
        errdefer allocator.destroy(self);

        // The three filter objects must outlive the physics system, which keeps
        // raw pointers to them, so they are heap-allocated alongside it.
        const broad_phase_layers = try allocator.create(BroadPhaseLayerInterface);
        errdefer allocator.destroy(broad_phase_layers);
        broad_phase_layers.* = BroadPhaseLayerInterface.init();

        const object_vs_broad_phase = try allocator.create(ObjectVsBroadPhaseLayerFilter);
        errdefer allocator.destroy(object_vs_broad_phase);
        object_vs_broad_phase.* = .{};

        const object_layer_pairs = try allocator.create(ObjectLayerPairFilter);
        errdefer allocator.destroy(object_layer_pairs);
        object_layer_pairs.* = .{};

        const contacts = try allocator.create(ContactSink);
        errdefer allocator.destroy(contacts);
        contacts.* = .{ .owner = self };

        const system = try newSystem(broad_phase_layers, object_vs_broad_phase, object_layer_pairs);

        self.* = .{
            .allocator = allocator,
            .system = system,
            .broad_phase_layers = broad_phase_layers,
            .object_vs_broad_phase = object_vs_broad_phase,
            .object_layer_pairs = object_layer_pairs,
            .contacts = contacts,
            .wakes = .{ .owner = self },
            .meshes = mesh_shapes.Cache.init(content_allocator),
            .tiles = tile_colliders.Cache.init(content_allocator),
            .gravity = default_gravity,
        };
        self.attachSystem();
        return self;
    }

    /// **The rest of the tables Jolt keeps its contacts in**, which are made for
    /// `max_contacts` and nearly empty in most games: what a save leaves out
    /// (`StateBlock.saveWithout`). Jolt fills them from the front and writes an
    /// entry whole before it reads it, so nothing depends on what stands there;
    /// the ends of the lists of buckets it expects to be empty, and they are again
    /// after going back.
    pub fn idleRoom(self: *const JoltWorld, out: *[state_block.max_idle]state_block.Idle) []const state_block.Idle {
        var starts: [jolt_glue.idle_stretches][*]const u8 = undefined;
        var lens: [jolt_glue.idle_stretches]u32 = undefined;
        jolt_glue.JPC_ZG_System_IdleRoom(self.system, &starts, &lens);
        for (starts, lens, out[0..jolt_glue.idle_stretches], 0..) |start, len, *stretch, index| {
            stretch.* = .{ .bytes = start[0..len], .blank = if (jolt_glue.idleIsBuckets(index)) 0xff else null };
        }
        return out[0..jolt_glue.idle_stretches];
    }

    /// Take over what `other` was configured with and what it has read from
    /// files, before `other` is destroyed. This world is new, with nothing of
    /// its own.
    pub fn takeOver(self: *JoltWorld, other: *JoltWorld) void {
        self.gravity = other.gravity;
        self.layer_matrix = other.layer_matrix;
        self.object_layer_pairs.matrix = other.object_layer_pairs.matrix;
        self.ground_hook = other.ground_hook;
        const own = self.content();
        self.putContent(other.content());
        other.putContent(own);
        self.attachSystem();
    }

    /// **What was read from files, and what was built from it**: the same in
    /// every state this world can be in. A world that goes back keeps it.
    pub const Content = struct {
        meshes: mesh_shapes.Cache,
        built_shapes: BuiltShapes,
        tiles: tile_colliders.Cache,

        pub fn init(allocator: std.mem.Allocator) Content {
            return .{ .meshes = .init(allocator), .built_shapes = .{}, .tiles = .init(allocator) };
        }

        pub fn deinit(self: *Content) void {
            self.built_shapes.deinit(self.meshes.allocator);
            self.meshes.deinit();
            self.tiles.deinit();
        }
    };

    pub fn content(self: *const JoltWorld) Content {
        return .{ .meshes = self.meshes, .built_shapes = self.built_shapes, .tiles = self.tiles };
    }

    pub fn putContent(self: *JoltWorld, kept: Content) void {
        self.meshes = kept.meshes;
        self.built_shapes = kept.built_shapes;
        self.tiles = kept.tiles;
    }

    /// A Jolt `PhysicsSystem` over this world's three filter objects, empty.
    /// `create` makes the first one and every `reset` a new one.
    fn newSystem(
        broad_phase_layers: *BroadPhaseLayerInterface,
        object_vs_broad_phase: *ObjectVsBroadPhaseLayerFilter,
        object_layer_pairs: *ObjectLayerPairFilter,
    ) error{PhysicsInitFailed}!*zphy.PhysicsSystem {
        return zphy.PhysicsSystem.create(
            @ptrCast(broad_phase_layers),
            @ptrCast(object_vs_broad_phase),
            @ptrCast(object_layer_pairs),
            .{
                .max_bodies = max_bodies,
                .num_body_mutexes = 0,
                .max_body_pairs = max_pairs,
                .max_contact_constraints = max_contacts,
            },
        ) catch return error.PhysicsInitFailed;
    }

    /// What the world sets on a system it has just made: its gravity (the
    /// project's, once `setGravity` has run) and the contact listener.
    fn attachSystem(self: *JoltWorld) void {
        self.system.setGravity(.{ self.gravity[0], self.gravity[1], self.gravity[2] });
        self.system.setContactListener(@ptrCast(&self.contacts.listener));
    }

    /// Point the world at a project: where `mesh` and `convex` colliders load
    /// their glTF from, and which collision layers the matrix has. Called once,
    /// right after `create`, by `PhysicsWorld.createForProject`.
    pub fn configure(self: *JoltWorld, root: []const u8, matrix: layers.Matrix) void {
        self.meshes.setRoot(root);
        self.tiles.setRoot(root);
        self.layer_matrix = matrix;
        self.object_layer_pairs.matrix = matrix;
    }

    /// Whose models the characters are, for the bodies they fall with
    /// (`Ragdoll`). The same library the animation plays from.
    pub fn useModels(self: *JoltWorld, library: *@import("../animation/library.zig").Library) void {
        self.skeletons.library = library;
    }

    /// `PhysicsWorld.partCounts`.
    pub const partCounts = jolt_skeletons.partCounts;
    /// `PhysicsWorld.pushPart`.
    pub const pushPart = jolt_skeletons.pushPart;
    /// `PhysicsWorld.knocksOver`.
    pub const knocksOver = jolt_skeletons.knocksOver;
    /// `PhysicsWorld.lacksRoom`.
    pub const lacksRoom = jolt_skeletons.lacksRoom;
    /// `PhysicsWorld.meetsParts`.
    pub const meetsParts = part_queries.meetsParts;
    /// `PhysicsWorld.castPosed`.
    pub const castPosed = part_queries.posed;
    /// `PhysicsWorld.keepFallen` and `restoreFallen`.
    pub const keepFallen = jolt_skeletons.keepSpeeds;
    pub const restoreFallen = jolt_skeletons.restoreSpeeds;
    /// `PhysicsWorld.heldOf`, `putHeld`, `earlyPushes` and `forgetAsked`.
    pub const heldOf = jolt_skeletons.heldOf;
    pub const putHeld = jolt_skeletons.putHeld;
    pub const earlyPushes = jolt_skeletons.earlyPushes;
    pub const forgetAsked = jolt_skeletons.forgetAsked;
    /// Whether what is pushed is a character that lies.
    pub const isLimp = jolt_skeletons.isLimp;

    pub fn destroy(self: *JoltWorld) void {
        const allocator = self.allocator;
        self.dropEverything();
        self.collisions.deinit(allocator);
        self.touching.deinit(allocator);
        self.static_meshes.deinit(allocator);
        self.height_fields.deinit(allocator);
        self.bodies.deinit(allocator);
        self.characters.deinit(allocator);
        self.step_order.deinit(allocator);
        self.body_to_entity.deinit(allocator);
        self.joints.deinit(allocator);
        self.jointed.deinit(allocator);
        self.water.deinit(allocator);
        self.vehicles.deinit(allocator);
        self.ragdolls.deinit(allocator);
        self.grabs.deinit(allocator);
        self.skeletons.deinit(allocator);
        self.woken.deinit(allocator);
        self.system.setContactListener(null);
        self.system.destroy();
        var read = self.content();
        read.deinit();
        allocator.destroy(self.contacts);
        allocator.destroy(self.object_layer_pairs);
        allocator.destroy(self.object_vs_broad_phase);
        allocator.destroy(self.broad_phase_layers);
        allocator.destroy(self);
        globalRelease();
    }

    /// Drop every body and queued event and start again from a world exactly
    /// as `create` made it. Stop and every scene load call this; the next
    /// `sync` rebuilds from whatever the world holds then.
    ///
    /// **Exactly as fresh, not merely empty** (docs/PHYSICS.md → "A reset
    /// world is a fresh world"). The Play after a Stop has to step to the same
    /// floats as the first one — an editor recording is made after a
    /// Stop-then-Play and `replay` reproduces it in a second Session with a
    /// new world — and an emptied `PhysicsSystem` is not a new one: Jolt hands
    /// a destroyed body's index out again last-in first-out with its sequence
    /// number bumped, so the same scene rebuilt gets different `BodyID`s, and
    /// Jolt breaks ties by them (contact constraints are sorted by a hash of
    /// the two ids, a character's contacts by id). The broad phase's node
    /// pool, the contact cache and the last step's `dt` (the warm-start ratio)
    /// survive too. So the system is replaced by a new one, and the Zig side's
    /// maps are freed rather than cleared, because a map's iteration order
    /// depends on its capacity and several passes (the characters' step, the
    /// sweep that removes bodies, joints breaking) walk them in that order.
    /// Measured (`reset_tests.zig`): with the old system kept, the scene
    /// parted from a fresh world at frame 8; with only the maps kept, a run
    /// after a bigger scene (three bodies removed in one frame, two characters
    /// pushing one crate) parted at frame 79.
    ///
    /// What is kept is configuration and content: the gravity, the layer
    /// matrix, the three filter objects and the contact sink (the new system
    /// is given the same ones), and the glTF and tile-map caches (the shapes
    /// they give are the same bytes either way).
    pub fn reset(self: *JoltWorld) void {
        self.dropEverything();
        const allocator = self.allocator;
        self.bodies.clearAndFree(allocator);
        self.static_meshes.clearAndFree(allocator);
        self.height_fields.clearAndFree(allocator);
        self.characters.clearAndFree(allocator);
        self.body_to_entity.clearAndFree(allocator);
        self.joints.clearAndFree(allocator);
        self.jointed.clearAndFree(allocator);
        self.vehicles.clearAndFree(allocator);
        self.ragdolls.clearAndFree(allocator);
        self.grabs.clearAndFree(allocator);
        self.skeletons.deinit(allocator);
        self.skeletons = .{ .library = self.skeletons.library };
        self.touching.deinit(allocator);
        self.touching = .{};
        self.collisions.clearAndFree(allocator);
        self.water.clearAndFree(allocator);
        self.left_out = 0;
        self.warned_speed = false;
        self.warned_spin = false;
        self.warned_place = false;
        self.warned_full = false;
        self.renewSystem();
    }

    /// Swap the `PhysicsSystem` for a new, empty one over the same filters.
    /// The new one is made BEFORE the old one goes, so a failure (Jolt out of
    /// memory) leaves the world simulating on the emptied old system — one
    /// warning, and only replay-exactness is lost.
    fn renewSystem(self: *JoltWorld) void {
        const fresh = newSystem(self.broad_phase_layers, self.object_vs_broad_phase, self.object_layer_pairs) catch {
            log.warn("the physics world could not be rebuilt on reset; the next Play may not step exactly like the first", .{});
            return;
        };
        self.system.setContactListener(null);
        self.system.destroy();
        self.system = fresh;
        self.attachSystem();
    }

    /// Take every constraint, body and character out of the system and drop
    /// the queued events: what both `reset` and `destroy` start with.
    fn dropEverything(self: *JoltWorld) void {
        jolt_trial.keep(self);
        // Constraints hold raw body pointers: they go first.
        jolt_ragdolls.dropAll(self);
        jolt_skeletons.dropAll(self);
        jolt_joints.dropAll(self);
        jolt_vehicles.dropAll(self);
        var iterator = self.bodies.valueIterator();
        while (iterator.next()) |record| self.destroyBody(record);
        self.bodies.clearRetainingCapacity();
        var characters = self.characters.valueIterator();
        while (characters.next()) |record| self.destroyCharacter(record);
        self.characters.clearRetainingCapacity();
        var static_meshes = self.static_meshes.valueIterator();
        while (static_meshes.next()) |record| self.destroyStaticMesh(record);
        self.static_meshes.clearRetainingCapacity();
        self.height_fields.clearRetainingCapacity();
        self.body_to_entity.clearRetainingCapacity();
        self.collisions.clearRetainingCapacity();
        self.touching.clear();
        self.water.clearRetainingCapacity();
        self.contact_point_count = 0;
        self.broad_phase_ready = false;
    }

    /// Whether there is no place for one more body. Jolt's own count: the ground,
    /// the characters' and what a trial has set aside have places too, and asked
    /// for one more than there are, a Debug build of it stops the program.
    fn isFull(self: *const JoltWorld) bool {
        return self.system.getNumBodies() >= max_bodies;
    }

    /// Destroy a body that is in no table any more, or is about to leave it.
    pub fn destroyBody(self: *JoltWorld, record: *BodyRecord) void {
        const body_interface = self.system.getBodyInterfaceMut();
        if (body_interface.isAdded(record.id)) body_interface.removeBody(record.id);
        body_interface.destroyBody(record.id);
        record.shape.release();
    }

    // ─── Streamed terrain chunks (docs/PROCGEN.md -> "Collision") ──────

    /// Make (or replace) the static mesh body `key` from `positions` and
    /// `indices` in the body's own space, placed at `position` with
    /// `rotation`, and let a raycast hit on it name `entity`. Layer 0 of the
    /// non-moving kind, like a static `Collider` with no layer of its own.
    pub fn setStaticMesh(self: *JoltWorld, key: u64, entity: Entity, positions: []const [3]f32, indices: []const u32, position: [3]f32, rotation: [4]f32) !void {
        if (positions.len < 3 or indices.len < 3) return error.EmptyMesh;
        if (self.bodies.count() + self.static_meshes.count() >= max_bodies) return error.TooManyBodies;
        try jolt_trial.reserve(self, 2);
        self.removeStaticMesh(key);
        const mesh = try jolt_ground_mesh.GroundMesh.build([3]f32, positions, indices, null);
        defer mesh.release();
        if (self.built_shapes.hold) |hold| try hold.keep(mesh.shape, .none);
        try self.standMesh(key, entity, mesh, position, rotation, false);
        self.broad_phase_ready = false;
    }

    /// `setStaticMesh` for a piece of the ground that stands only under what moves,
    /// from a shape that is made already, on whatever thread: the body takes a
    /// reference of its own, so `mesh` may go first. While somebody keeps such ground
    /// (`setGroundHook`), what a query finds of it is that one's answer, and the piece
    /// is a body for the step alone.
    pub fn setGroundMesh(self: *JoltWorld, key: u64, entity: Entity, mesh: jolt_ground_mesh.GroundMesh, position: [3]f32, rotation: [4]f32) !void {
        // Those come and go a few at a time: the step's own update of the tree takes
        // them in, where a whole new tree is for a level that opened.
        try self.standMesh(key, entity, mesh, position, rotation, true);
    }

    fn standMesh(self: *JoltWorld, key: u64, entity: Entity, mesh: jolt_ground_mesh.GroundMesh, position: [3]f32, rotation: [4]f32, piece: bool) !void {
        try jolt_trial.reserve(self, 2);
        self.removeStaticMesh(key);
        if (self.bodies.count() + self.static_meshes.count() >= max_bodies) return error.TooManyBodies;
        try self.static_meshes.ensureUnusedCapacity(self.allocator, 1);
        try self.body_to_entity.ensureUnusedCapacity(self.allocator, 1);

        const is_noted = jolt_trial.makeAgain(self, key);
        if (!is_noted) jolt_trial.makeRoom(self, 1);
        if (self.isFull()) return error.TooManyBodies;
        const body_interface = self.system.getBodyInterfaceMut();
        const body = try body_interface.createBody(.{
            .position = .{ position[0], position[1], position[2], 1 },
            .rotation = rotation,
            .shape = mesh.shape,
            .motion_type = .static,
            .object_layer = ObjectLayer.pack(ObjectLayer.non_moving, 0),
            .user_data = entity,
            .enhanced_internal_edge_removal = mesh.smooth,
        });
        const body_id = body.getId();
        body_interface.addBody(body_id, .dont_activate);
        mesh.shape.addRef();
        self.static_meshes.putAssumeCapacity(key, .{ .id = body_id, .body = body, .shape = mesh.shape, .piece = piece });
        self.body_to_entity.putAssumeCapacity(@backingInt(body_id), .{ .entity = entity, .body = body, .piece = piece });
        if (!is_noted) jolt_trial.noteGround(self, key);
    }

    /// The shapes the pieces of ground stand on now, one for every body; the caller's.
    pub fn pieceShapes(self: *const JoltWorld, allocator: std.mem.Allocator) error{OutOfMemory}![]*zphy.Shape {
        var count: usize = 0;
        var records = self.static_meshes.valueIterator();
        while (records.next()) |record| count += @intFromBool(record.piece);
        const shapes = try allocator.alloc(*zphy.Shape, count);
        count = 0;
        records = self.static_meshes.valueIterator();
        while (records.next()) |record| if (record.piece) {
            shapes[count] = record.shape;
            count += 1;
        };
        return shapes;
    }

    /// The memory these bodies are in is about to be put back (`false`), or has been
    /// (`true`): nobody else tells the shapes of the ground's pieces, outside of it, that the
    /// bodies on them went or came.
    pub fn tellPieceShapes(self: *const JoltWorld, came: bool) void {
        var records = self.static_meshes.valueIterator();
        while (records.next()) |record| if (record.piece) {
            // The body's reference and the record's.
            for (0..2) |_| if (came) record.shape.addRef() else record.shape.release();
        };
    }

    /// Put the static mesh body `key` somewhere else, if there is one.
    pub fn moveStaticMesh(self: *JoltWorld, key: u64, position: [3]f32, rotation: [4]f32) void {
        const record = self.static_meshes.getPtr(key) orelse return;
        const body_interface = self.system.getBodyInterfaceMut();
        body_interface.setPosition(record.id, position, .dont_activate);
        body_interface.setRotation(record.id, rotation, .dont_activate);
    }

    /// Have `hook` keep the ground that stands only under what moves: before a step it
    /// has it stand there, and every query is put to it too (docs/PHYSICS.md →
    /// "Streamed terrain chunks"). Null for nobody.
    pub fn setGroundHook(self: *JoltWorld, hook: ?types.GroundHook) void {
        const every = self.sweepsEvery();
        self.ground_hook = hook;
        if (self.sweepsEvery() != every) self.sweepBodies(!every);
    }

    fn lengthOf(vector: math.Vec) f32 {
        return @sqrt(vector[0] * vector[0] + vector[1] * vector[1] + vector[2] * vector[2]);
    }

    fn dotOf(one: [3]f32, other: [3]f32) f32 {
        return one[0] * other[0] + one[1] * other[1] + one[2] * other[2];
    }

    /// Whether a query leaves a body out: who keeps the ground answers for it, whether
    /// it stands or not.
    fn isPiece(self: *const JoltWorld, body_id: u32) bool {
        if (self.ground_hook == null) return false;
        const reference = self.body_to_entity.get(body_id) orelse return false;
        return reference.piece;
    }

    /// Put `question` to that one. Answers what it finds nearer than `hit`, which the
    /// bodies had, or that. Whether what is asked is standing changes nothing, and
    /// nothing stands up for it, so it may come from inside a step.
    fn askGround(self: *JoltWorld, question: *Question, hit: ?RaycastHit) ?RaycastHit {
        const hook = self.ground_hook orelse return hit;
        if (!question.makesSense()) return hit;
        if (hit) |nearest| switch (question.kind) {
            .ray => question.left = nearest.distance / question.length,
            // They said it themselves.
            .rays, .ball, .region => {},
        };
        hook.ask(hook.ctx, question);
        return question.answer() orelse hit;
    }

    /// Ground is on the first collision layer.
    fn seesGround(filter: types.QueryFilter) bool {
        return filter.layer_mask & 1 != 0;
    }

    /// Whether anything that moves may touch the box within the next `dt`
    /// seconds: a body by its bounds carried along by its own velocity, a
    /// character by its capsule and the speed it is asked for. `margin` metres
    /// to spare on every side, for what reaches past those (a wheel, a step
    /// down).
    pub fn movingNear(self: *JoltWorld, min: [3]f32, max: [3]f32, dt: f32, margin: f32) bool {
        if (jolt_glue.JPC_ZG_System_MovingInBox(@ptrCast(self.system), BroadPhaseLayer.moving, &min, &max, dt, margin)) return true;
        var characters = self.characters.valueIterator();
        while (characters.next()) |record| {
            const around = self.characterReach(record, dt);
            var near = true;
            for (0..3) |axis| {
                if (around.max[axis] < min[axis] - margin or around.min[axis] > max[axis] + margin) near = false;
            }
            if (near) return true;
        }
        return false;
    }

    /// Where a character may be over the next `dt` seconds, whichever way it is up, at the
    /// speed it has and the one it is asked for.
    fn characterBox(self: *const JoltWorld, record: *const CharacterRecord, dt: f32) types.Box {
        return boxAround(record, @splat(record.tuning.radius + record.tuning.height + self.characterWay(record, dt)));
    }

    /// What a character's next step of `dt` seconds may touch (`stepCharacter`): its
    /// standing capsule wherever it goes, a step up and a step down.
    fn characterReach(self: *const JoltWorld, record: *const CharacterRecord, dt: f32) types.Box {
        const tuning = &record.tuning;
        const way = self.characterWay(record, dt) + character_feel;
        const along = tuning.height * 0.5 + tuning.step_height + way;
        return boxAround(record, .{ tuning.radius + way, along, tuning.radius + way });
    }

    /// How far around itself a character's step looks, metres: Jolt's padding (0.02) and
    /// predictive distance (0.1), and the stair it feels for ahead of it (0.15).
    const character_feel: f32 = 0.3;

    /// How far a character goes in `dt` seconds at the most.
    fn characterWay(self: *const JoltWorld, record: *const CharacterRecord, dt: f32) f32 {
        const velocity = record.character.getLinearVelocity();
        const falls = lengthOf(self.gravity) * @max(1, @abs(record.tuning.gravity_scale)) * dt;
        const speed = @abs(record.pending_vertical orelse 0) + falls + lengthOf(record.desired) + frameSpeed(record) + lengthOf(math.vec3(velocity[0], velocity[1], velocity[2]));
        return speed * dt;
    }

    /// How fast a character's next step is carried along (`stepCharacter`): by the floor as
    /// it moves now, which something may have knocked away since the last one.
    fn frameSpeed(record: *const CharacterRecord) f32 {
        const kept = lengthOf(record.frame);
        if (record.character.getGroundState() != .on_ground) return kept;
        record.character.updateGroundVelocity();
        const floor = record.character.getGroundVelocity();
        return @max(kept, lengthOf(math.vec3(floor[0], floor[1], floor[2])));
    }

    fn boxAround(record: *const CharacterRecord, reach: [3]f32) types.Box {
        const position = record.character.getPosition();
        var box: types.Box = undefined;
        for (&box.min, &box.max, reach, 0..) |*low, *high, aside, axis| {
            const at: f32 = @floatCast(position[axis]);
            low.* = at - aside;
            high.* = at + aside;
        }
        return box;
    }

    /// Append to `out` everything that is awake and moves, with where it is over the next
    /// `dt` seconds: the characters in the order of their entities, then the bodies in that
    /// of their numbers, what is driven among them.
    pub fn movers(self: *JoltWorld, allocator: std.mem.Allocator, dt: f32, out: *std.ArrayList(types.Mover)) error{OutOfMemory}!void {
        if (!self.sortCharacters()) return error.OutOfMemory;
        try out.ensureUnusedCapacity(allocator, self.step_order.items.len + self.bodies.count());
        for (self.step_order.items) |entity| {
            const record = self.characters.getPtr(entity) orelse continue;
            var mover: types.Mover = .{ .box = self.characterReach(record, dt), .who = entity, .character = true, .middle = footOf(record) };
            for (mover.kept[0..3], record.character.getPosition()) |*lane, at| lane.* = @floatCast(at);
            out.appendAssumeCapacity(mover);
        }
        const first = out.items.len;
        while (true) {
            const free = out.unusedCapacitySlice();
            const count = jolt_glue.JPC_ZG_System_Movers(@ptrCast(self.system), dt, free.ptr, @intCast(free.len));
            if (count <= free.len) {
                out.items.len += count;
                break;
            }
            try out.ensureUnusedCapacity(allocator, count);
        }
        // A wheel is no body: it feels for the ground from the chassis it is on.
        var vehicles = self.vehicles.iterator();
        while (vehicles.next()) |entry| {
            const record = self.bodies.getPtr(entry.key_ptr.*) orelse continue;
            const index = std.sort.binarySearch(types.Mover, out.items[first..], @as(u32, @backingInt(record.id)), byNumber) orelse continue;
            const box = &out.items[first + index].box;
            const reach = jolt_vehicles.reachOf(&entry.value_ptr.signature.desc);
            const position = record.body.getPosition();
            const velocity = record.body.getLinearVelocity();
            for (&box.min, &box.max, 0..) |*low, *high, axis| {
                const here: f32 = @floatCast(position[axis]);
                const there = here + velocity[axis] * dt;
                low.* = @min(low.*, @min(here, there) - reach);
                high.* = @max(high.*, @max(here, there) + reach);
            }
        }
    }

    fn byNumber(number: u32, mover: types.Mover) std.math.Order {
        return std.math.order(number, mover.who);
    }

    /// Have what is `held` of `held` stay as it is through the step (`true`), and have it
    /// be so again after it (`false`).
    fn holdMovers(self: *JoltWorld, held: []types.Mover, before: bool) void {
        for (held) |*mover| {
            if (!mover.held) continue;
            if (mover.character) {
                if (self.characters.getPtr(mover.who)) |record| record.held = before;
            } else if (before) jolt_glue.JPC_ZG_Body_Hold(@ptrCast(self.system), mover) else jolt_glue.JPC_ZG_Body_PutBack(@ptrCast(self.system), mover);
        }
    }

    /// **Nothing goes through the ground** (docs/PHYSICS.md → "Streamed terrain chunks").
    /// Ground is a surface with one side: a light crate under somebody's feet is free of it as
    /// soon as its middle is under, and so is somebody whose floor is knocked away. A body that
    /// went in within the step goes along the ground instead (`slideAlong`). One that can't, or
    /// that a joint holds in its place, is where it was before the step, on its way in no
    /// longer, and so is somebody: for them it is the ball they stand on that must not go in
    /// (`footOf`).
    fn keepOut(self: *JoltWorld, moved: []types.Mover) void {
        const hook = self.ground_hook orelse return;
        for (moved) |*mover| {
            if (mover.driven or mover.held) continue;
            if (mover.character) {
                const record = self.characters.getPtr(mover.who) orelse continue;
                if (!self.layer_matrix.collide(record.layer, 0)) continue;
                if (self.wentIn(hook, mover, mover.who, footOf(record)) == null) continue;
                self.putCharacter(record, .{ mover.kept[0], mover.kept[1], mover.kept[2] });
                continue;
            }
            const reference = self.body_to_entity.get(mover.who) orelse continue;
            if (reference.part != types.no_part) {
                self.keepPartOut(hook, mover, reference);
                continue;
            }
            const record = self.bodies.getPtr(reference.entity) orelse continue;
            // Every other collider that moves has its middle inside it. Triangles have no
            // inside: a body of them falls through every mesh.
            if (record.signature.is_trigger or record.signature.shape == .mesh) continue;
            if (!self.layer_matrix.collide(ObjectLayer.userOf(record.signature.object_layer), 0)) continue;
            var middle: [3]f32 = undefined;
            for (&middle, record.body.getCenterOfMassPosition()) |*lane, at| lane.* = @floatCast(at);
            const normal = self.wentIn(hook, mover, reference.entity, middle) orelse continue;
            // Set aside, what turns about a hinge would be pulled in again by that in the next
            // step, and never rest: the ground stops it where it is.
            if (jolt_joints.holdsInPlace(self, reference.entity)) {
                mover.kept[7..13].* = @splat(0);
            } else {
                if (self.slideAlong(reference.entity, record, mover.middle, middle, normal)) continue;
                mover.kept[7..10].* = outOf(mover.kept[7..10].*, normal);
            }
            jolt_glue.JPC_ZG_Body_PutBack(@ptrCast(self.system), mover);
        }
    }

    /// The same for a part of a character that lies: its joints hold it, so it is where it
    /// was.
    fn keepPartOut(self: *JoltWorld, hook: types.GroundHook, mover: *types.Mover, reference: BodyRef) void {
        const record = self.skeletons.find(reference.owner) orelse return;
        if (record.mode != .limp or reference.part >= record.count) return;
        if (!self.layer_matrix.collide(record.layer, 0)) return;
        var middle: [3]f32 = undefined;
        for (&middle, record.parts[reference.part].body.getCenterOfMassPosition()) |*lane, at| lane.* = @floatCast(at);
        const normal = self.wentIn(hook, mover, reference.entity, middle) orelse return;
        mover.kept[7..10].* = outOf(mover.kept[7..10].*, normal);
        jolt_glue.JPC_ZG_Body_PutBack(@ptrCast(self.system), mover);
    }

    /// Have a body whose middle went from `before` into ground that faces along `normal` go
    /// along it instead, a millimetre off it, and be on its way in no longer. Put back whole, a
    /// crate half in the ground would stay there for good: what parts the two pushes it aside.
    /// False where the ground or another body is in its way.
    fn slideAlong(self: *JoltWorld, entity: Entity, record: *const BodyRecord, before: [3]f32, middle: [3]f32, normal: [3]f32) bool {
        var way: [3]f32 = undefined;
        for (&way, middle, before) |*lane, now, then| lane.* = now - then;
        const along = outOf(way, normal);
        var from: [3]f32 = undefined;
        for (&from, before, normal) |*lane, then, outward| lane.* = then + ground_skin * outward;
        const length = @sqrt(dotOf(along, along));
        const blocked = self.raycastFiltered(math.vec3(from[0], from[1], from[2]), math.vec3(along[0], along[1], along[2]), length, .{ .ignore = &.{entity} });
        if (blocked != null) return false;
        var position = record.body.getPosition();
        for (&position, middle, from, along) |*lane, now, start, aside| lane.* += start + aside - now;
        self.system.getBodyInterfaceMut().setPosition(record.id, position, .dont_activate);
        record.body.setLinearVelocity(outOf(record.body.getLinearVelocity(), normal));
        return true;
    }

    /// `vector` without what of it goes into a surface that faces along `normal`.
    fn outOf(vector: [3]f32, normal: [3]f32) [3]f32 {
        const inward = @min(0, dotOf(vector, normal));
        var rest = vector;
        for (&rest, normal) |*lane, outward| lane.* -= inward * outward;
        return rest;
    }

    /// Have what wakes from here on noted as it was (`true`), while somebody keeps such
    /// ground, until the step is done (`false`).
    fn noteWaking(self: *JoltWorld, on: bool) void {
        if (self.ground_hook == null) return;
        if (on) self.woken.clearRetainingCapacity();
        self.system.setBodyActivationListener(if (on) @ptrCast(&self.wakes.listener) else null);
    }

    /// Whether the middle of the `mover` went into ground on its straight way to `middle`,
    /// and which way that ground faces there. What comes out of ground did not, and none is
    /// ground to what a joint ties to it.
    fn wentIn(self: *const JoltWorld, hook: types.GroundHook, mover: *const types.Mover, entity: Entity, middle: [3]f32) ?[3]f32 {
        var way: [3]f32 = undefined;
        for (&way, middle, mover.middle) |*lane, now, before| lane.* = now - before;
        const length = @sqrt(dotOf(way, way));
        if (!(length > 0)) return null;
        // A little more at either end: a middle that comes to lie on the surface is in it,
        // and one that began there was not.
        const more = ground_skin / length;
        var line: types.Sweep = .{ .from = mover.middle };
        for (&line.from, &line.along, way) |*from, *along, lane| {
            from.* -= lane * more;
            along.* = lane * (1 + 2 * more);
        }
        var question: Question = .of(.ray, line, length + 2 * ground_skin, .{});
        question.growth = null;
        if (!question.makesSense()) return null;
        hook.ask(hook.ctx, &question);
        const met = question.nearest orelse return null;
        if (dotOf(way, met.hit.normal) >= 0 or jolt_joints.holdsApart(self, entity, met.entity)) return null;
        return met.hit.normal;
    }

    /// The middle of the ball a character stands on, crouched or not: what touches a capsule
    /// above that pushes it aside, never up, so with that in the ground it would be stuck there
    /// to the waist.
    fn footOf(record: *const CharacterRecord) [3]f32 {
        const position = record.character.getPosition();
        const tuning = &record.tuning;
        const lower = @max(tuning.height * 0.5 - tuning.radius, (tuning.height - record.stature) * 0.5);
        return .{ @floatCast(position[0]), @as(f32, @floatCast(position[1])) - lower, @floatCast(position[2]) };
    }

    /// Append to `out` where everything that moves by itself may be over the next
    /// `dt` seconds: every dynamic body, asleep or not, and every character.
    pub fn movingBoxes(self: *JoltWorld, allocator: std.mem.Allocator, dt: f32, out: *std.ArrayList(types.Box)) error{OutOfMemory}!void {
        comptime std.debug.assert(@sizeOf(types.Box) == @sizeOf([6]f32) and @offsetOf(types.Box, "max") == @sizeOf([3]f32));
        try out.ensureUnusedCapacity(allocator, self.bodies.count() + self.characters.count());
        while (true) {
            const free = out.unusedCapacitySlice();
            const count = jolt_glue.JPC_ZG_System_MovingBoxes(@ptrCast(self.system), dt, @ptrCast(free.ptr), @intCast(free.len));
            if (count <= free.len) {
                out.items.len += count;
                break;
            }
            try out.ensureUnusedCapacity(allocator, count);
        }
        try out.ensureUnusedCapacity(allocator, self.characters.count());
        var characters = self.characters.valueIterator();
        while (characters.next()) |record| out.appendAssumeCapacity(self.characterBox(record, dt));
    }

    /// Wake whatever sleeps in the box from `min` to `max`: a static body it may
    /// have leant on is another one or gone, and nothing else tells it.
    pub fn wakeIn(self: *JoltWorld, min: [3]f32, max: [3]f32) void {
        jolt_glue.JPC_ZG_System_WakeInBox(@ptrCast(self.system), BroadPhaseLayer.moving, &min, &max);
    }

    /// Drop the static mesh body `key`, if there is one.
    pub fn removeStaticMesh(self: *JoltWorld, key: u64) void {
        const gone = self.static_meshes.fetchRemove(key) orelse return;
        const ref = self.body_to_entity.fetchRemove(@backingInt(gone.value.id)).?.value;
        if (!gone.value.piece) self.broad_phase_ready = false;
        var record = gone.value;
        if (!jolt_trial.setGroundAside(self, key, record, ref)) self.destroyStaticMesh(&record);
    }

    /// Make (or replace) the ground of `entity`: one static body of its height
    /// map's shape, placed at `position` with `rotation` (docs/PHYSICS.md →
    /// "Height maps"). Takes a reference to the shape, so `field` may go first.
    pub fn setHeightField(self: *JoltWorld, entity: Entity, field: *const jolt_height_field.HeightField, position: [3]f32, rotation: [4]f32) !void {
        jolt_trial.keep(self);
        self.removeHeightField(entity);
        if (self.isFull()) return error.TooManyBodies;
        try self.height_fields.ensureUnusedCapacity(self.allocator, 1);
        try self.static_meshes.ensureUnusedCapacity(self.allocator, 1);
        try self.body_to_entity.ensureUnusedCapacity(self.allocator, 1);
        if (self.built_shapes.hold) |hold| try hold.keep(field.shape, .field);

        const body_interface = self.system.getBodyInterfaceMut();
        const body = try body_interface.createBody(.{
            .position = .{ position[0], position[1], position[2], 1 },
            .rotation = rotation,
            .shape = field.shape,
            .motion_type = .static,
            .object_layer = ObjectLayer.pack(ObjectLayer.non_moving, 0),
            .user_data = entity,
            // For every body that touches it: a contact just past a
            // triangle's edge takes the triangle's own normal, so a rolling
            // ball does not hop there.
            .enhanced_internal_edge_removal = true,
        });
        const body_id = body.getId();
        body_interface.addBody(body_id, .dont_activate);
        field.shape.addRef();
        self.height_fields.putAssumeCapacity(entity, {});
        self.static_meshes.putAssumeCapacity(heightBodyKey(entity), .{ .id = body_id, .body = body, .shape = field.shape });
        self.body_to_entity.putAssumeCapacity(@backingInt(body_id), .{ .entity = entity, .body = body });
        self.broad_phase_ready = false;
        // The bodies that were here first.
        self.sweepBodies(true);
    }

    /// Drop the ground of `entity`, if it has any.
    pub fn removeHeightField(self: *JoltWorld, entity: Entity) void {
        if (!self.height_fields.remove(entity)) return;
        jolt_trial.keep(self);
        self.removeStaticMesh(heightBodyKey(entity));
        if (!self.sweepsEvery()) self.sweepBodies(false);
    }

    /// Whether every dynamic body is swept along its step, as `ccd` has it for one: the
    /// ground of a height map or of a voxel world is a surface with no thickness, and a
    /// small body that fell far would be over it one step and under it the next.
    fn sweepsEvery(self: *const JoltWorld) bool {
        return self.height_fields.count() > 0 or self.ground_hook != null;
    }

    /// Every dynamic body swept along its step, or only those that ask for it.
    fn sweepBodies(self: *JoltWorld, every: bool) void {
        var records = self.bodies.valueIterator();
        while (records.next()) |record| {
            if (record.body.getMotionType() != .dynamic) continue;
            jolt_glue.JPC_ZG_Body_SetMotionQuality(@ptrCast(self.system), @backingInt(record.id), every or record.tuning.ccd);
        }
    }

    /// How many height maps are ground in this world.
    pub fn heightFieldCount(self: *const JoltWorld) usize {
        return self.height_fields.count();
    }

    fn heightBodyKey(entity: Entity) u64 {
        var hasher: std.hash.Wyhash = .init(0x7E22_A200);
        hasher.update(std.mem.asBytes(&entity));
        return hasher.final();
    }

    /// How many static mesh bodies stand in the world.
    pub fn staticMeshCount(self: *const JoltWorld) usize {
        return self.static_meshes.count();
    }

    /// Destroy a static mesh body that is in no table any more, or is about
    /// to leave it.
    pub fn destroyStaticMesh(self: *JoltWorld, record: *StaticMeshRecord) void {
        const body_interface = self.system.getBodyInterfaceMut();
        if (body_interface.isAdded(record.id)) body_interface.removeBody(record.id);
        body_interface.destroyBody(record.id);
        record.shape.release();
    }

    // ─── Sync: the ECS is the truth ─────────────────────────────────────

    /// Drop the body and the character of every entity born after
    /// `revision` (`World.bornAfter`): its id was destroyed and handed out
    /// again since then, so what this world holds for it is the old
    /// entity's (`PhysicsWorld.sync`).
    pub fn forgetReborn(self: *JoltWorld, world: *const World, revision: u64) void {
        jolt_skeletons.forgetReborn(self, world, revision);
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

    /// Bring the simulation in line with the world: create bodies for entities
    /// that gained `RigidBody` + `Collider` + `Transform`, re-apply the tunable
    /// values, move static and kinematic bodies onto their `Transform`, and drop
    /// bodies whose entity or components are gone.
    pub fn sync(self: *JoltWorld, world: *World) void {
        self.thin_boxes = world.thin_boxes_are_solid;
        // Who falls and who gets up, first: it says which capsules are there.
        jolt_skeletons.prepare(self, world);
        var iterator = self.bodies.valueIterator();
        while (iterator.next()) |record| record.seen = false;
        var characters = self.characters.valueIterator();
        while (characters.next()) |record| record.seen = false;

        for (world.entitiesWith(RigidBody)) |entity| self.syncBody(world, entity);

        // A `Tilemap` with solid cells is static level geometry: one body per
        // map, its shape the merged runs of solid tiles (docs/PHYSICS.md ->
        // "Tile colliders"). An entity that has an ordinary `Collider` too keeps
        // that one — the collider is what the author asked for.
        for (world.entitiesWith(components.Tilemap)) |entity| {
            const tilemap = (world.getComponent(entity, components.Tilemap) orelse continue).*;
            if (tilemap.solid == .none) continue;
            if (world.getComponent(entity, Collider) != null) continue;
            if (world.getComponent(entity, Transform) == null) continue;
            const transform = self.placeOf(world, entity) orelse continue;
            self.syncTilemap(world, entity, tilemap, transform);
        }

        for (world.entitiesWith(CharacterBody)) |entity| {
            if (self.skeletons.isOff(entity)) continue;
            const character = (world.getComponent(entity, CharacterBody) orelse continue).*;
            if (world.getComponent(entity, Transform) == null) continue;
            const transform = self.placeOf(world, entity) orelse continue;
            self.syncCharacter(entity, character, transform, parentOrigin(world, entity));
        }

        // Anything the sweep did not touch lost a component or its entity.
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
        jolt_joints.sync(self, world);
        // The pools the next step floats bodies in.
        water_mod.gather(world, self.allocator, &self.water, self.scene_time);
        // Vehicles, and this frame's driver.
        jolt_vehicles.sync(self, world);
        // Active ragdolls over their joints, and the hands' grips over what
        // the last step said they touch.
        jolt_ragdolls.sync(self, world);
        jolt_ragdolls.syncGrabs(self, world);
    }

    /// One entity's body, brought in line with its components: made, retuned
    /// or moved. `sync` does it for all of them and drops what lost its own.
    pub fn syncBody(self: *JoltWorld, world: *World, entity: Entity) void {
        // One entity cannot be both driven and simulated; the character
        // wins and its RigidBody is ignored (docs/PHYSICS.md).
        if (world.getComponent(entity, CharacterBody) != null) return;
        const rigid = (world.getComponent(entity, RigidBody) orelse return).*;
        // A `mesh` or `convex` collider that names no file is the model its
        // entity draws (docs/PHYSICS.md).
        const collider = (world.getComponent(entity, Collider) orelse return).withOwnModel(world.getComponent(entity, components.MeshRenderer));
        // Its character lies: the parts of that are what is there.
        if (self.skeletons.isOff(entity)) return;
        // A collider switched off is out of the simulation entirely: an
        // open door, a platform that is not there yet. The sweep at the end
        // of `sync` removes whatever body it had.
        if (!collider.enabled) return;
        // An entity with no `Transform` still has no body; one WITH a
        // parent is placed at its **world** transform, so a static crate
        // inside a grouping entity collides where it is drawn
        // (docs/PHYSICS.md -> "Parented bodies").
        if (world.getComponent(entity, Transform) == null) return;
        const transform = self.placeOf(world, entity) orelse return;
        self.syncOne(entity, rigid, collider, transform, parentOrigin(world, entity));
    }

    /// Where `entity` stands, or null while its `Transform` is no place (`types.bodyPlace`): the
    /// body it has stays as it is, and a new one waits for a place.
    fn placeOf(self: *JoltWorld, world: *const World, entity: Entity) ?Transform {
        if (types.bodyPlace(world_matrices.transformOf(world, entity))) |place| return place;
        if (self.bodies.getPtr(entity)) |record| record.seen = true;
        if (self.characters.getPtr(entity)) |record| record.seen = true;
        if (!self.warned_place) types.warnNoPlace(entity);
        self.warned_place = true;
        return null;
    }

    fn syncOne(
        self: *JoltWorld,
        entity: Entity,
        rigid: RigidBody,
        collider: Collider,
        transform: Transform,
        parent_origin: ?math.Vec,
    ) void {
        const scale = shapeScale(collider, transform);
        const kind: u32 = if (rigid.motion == .static) ObjectLayer.non_moving else ObjectLayer.moving;
        const user_layer = self.layer_matrix.indexOrDefault(collider.getLayer());
        const object_layer = ObjectLayer.pack(kind, user_layer);
        const signature = BodyShapeSignature.of(rigid, collider, scale, object_layer, self.thin_boxes);
        if (self.bodies.getPtr(entity)) |record| {
            if (std.meta.eql(record.signature, signature)) {
                record.seen = true;
                if (rigid.motion == .dynamic) self.noteParentMotion(entity, record.parent_origin, parent_origin);
                record.parent_origin = parent_origin orelse math.vec3_zero;
                self.applyTuning(record, rigid);
                // A dynamic body owns its own position; anything else follows
                // its Transform, which is how a script drives a platform.
                if (rigid.motion != .dynamic) self.moveTo(record, collider, transform);
                return;
            }
            // The shape or the motion type changed: rebuild from scratch.
            self.removeEntity(entity);
        }
        self.createBody(entity, rigid, collider, transform, parent_origin) catch |err| {
            log.warn("entity {d}: no physics body ({s})", .{ entity, @errorName(err) });
        };
    }

    /// One static body per tile map, rebuilt only when the map, the rule, runtime
    /// tile edits (`edit_revision`), or the cell size changed.
    fn syncTilemap(self: *JoltWorld, world: *const World, entity: Entity, tilemap: components.Tilemap, transform: Transform) void {
        var signature = BodyShapeSignature.of(.{ .motion = .static }, .{}, .{ 1, 1, 1 }, ObjectLayer.pack(ObjectLayer.non_moving, 0), self.thin_boxes);
        signature.tiles = tile_colliders.signature(tilemap);
        if (self.bodies.getPtr(entity)) |record| {
            if (std.meta.eql(record.signature, signature)) {
                record.seen = true;
                self.moveTo(record, .{}, transform);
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
        self: *JoltWorld,
        entity: Entity,
        tilemap: components.Tilemap,
        patch: ?*const @import("../assets/tilemap.zig").TilePatch,
        transform: Transform,
        signature: BodyShapeSignature,
    ) !void {
        if (self.isFull()) return error.TooManyBodies;
        var boxes: [tile_colliders.max_boxes]tile_colliders.Box = undefined;
        const count = tile_colliders.boxesOfPatched(&self.tiles, self.allocator, tilemap, patch, &boxes);
        if (count == 0) return;
        try self.bodies.ensureUnusedCapacity(self.allocator, 1);
        try self.body_to_entity.ensureUnusedCapacity(self.allocator, 1);

        // One compound shape, not one body per run: a wall is one thing to the
        // broad phase, however many cells drew it.
        const compound = try zphy.CompoundShapeSettings.createStatic();
        defer compound.asShapeSettings().release();
        for (boxes[0..count]) |box| {
            const settings = try boxSettings(box.half, self.thin_boxes);
            defer settings.asShapeSettings().release();
            compound.addShape(box.centre, .{ 0, 0, 0, 1 }, settings.asShapeSettings(), 0);
        }
        const shape = try compound.asShapeSettings().createShape();
        errdefer shape.release();

        const body_interface = self.system.getBodyInterfaceMut();
        const body = try body_interface.createBody(.{
            .position = .{ transform.position[0], transform.position[1], transform.position[2], 1 },
            .rotation = .{ transform.rotation[0], transform.rotation[1], transform.rotation[2], transform.rotation[3] },
            .shape = shape,
            .motion_type = .static,
            .object_layer = signature.object_layer,
            .user_data = entity,
        });
        const body_id = body.getId();
        body_interface.addBody(body_id, .dont_activate);
        self.bodies.putAssumeCapacity(entity, .{
            .id = body_id,
            .body = body,
            .shape = shape,
            .signature = signature,
            .motion = .static,
            .tuning = .{ .motion = .static },
            .parent_origin = math.vec3_zero,
            .seen = true,
        });
        self.body_to_entity.putAssumeCapacity(@backingInt(body_id), .{ .entity = entity, .body = body });
        self.broad_phase_ready = false;
        log.info("entity {d}: {d} tile collider box(es)", .{ entity, count });
    }

    /// A **dynamic** body owns its own world position, so a parent that MOVES
    /// under it is the one configuration this engine cannot honour: the solver
    /// and the parent would each be authoritative. Say so once per world and
    /// keep simulating (docs/PHYSICS.md -> "Parented bodies"); refusing to
    /// build the body would silently drop it out of a scene that otherwise
    /// works.
    fn noteParentMotion(self: *JoltWorld, entity: Entity, was: math.Vec, now: ?math.Vec) void {
        if (self.warned_moving_parent) return;
        const current = now orelse return;
        const moved = @abs(current[0] - was[0]) > position_epsilon or
            @abs(current[1] - was[1]) > position_epsilon or
            @abs(current[2] - was[2]) > position_epsilon;
        if (!moved) return;
        self.warned_moving_parent = true;
        log.warn("entity {d}: a dynamic body under a MOVING parent is undefined; the solver owns its world position and the parent motion is ignored (docs/PHYSICS.md)", .{entity});
    }

    fn createBody(
        self: *JoltWorld,
        entity: Entity,
        rigid: RigidBody,
        collider: Collider,
        transform: Transform,
        parent_origin: ?math.Vec,
    ) !void {
        if (self.isFull()) return error.TooManyBodies;

        // Both side tables get their room before the body exists, so there is no
        // window where Jolt owns a body no map can name (which would leave it
        // simulating forever, invisible to `reset`).
        try self.bodies.ensureUnusedCapacity(self.allocator, 1);
        try self.body_to_entity.ensureUnusedCapacity(self.allocator, 1);

        const scale = shapeScale(collider, transform);
        const kind: u32 = if (rigid.motion == .static) ObjectLayer.non_moving else ObjectLayer.moving;
        const object_layer = ObjectLayer.pack(kind, self.layer_matrix.indexOrDefault(collider.getLayer()));
        // Said once per build, never a silent 1 m box under a big model.
        if (collider.needsModel()) log.warn("entity {d}: a {s} collider with no mesh, on an entity that draws no model, is the box its size describes", .{ entity, @tagName(collider.shape) });
        const shape = try makeShapeScaled(&self.meshes, &self.built_shapes, collider, scale, self.thin_boxes);
        errdefer shape.release();

        const centre = bodyCentre(collider, transform);
        if (collider.shape == .mesh and rigid.motion == .dynamic and !self.warned_moving_mesh) {
            self.warned_moving_mesh = true;
            log.warn("entity {d}: a mesh collider on a body that moves rests on boxes and other simple shapes but passes through another mesh; convex rests on both (docs/PHYSICS.md -> \"Collider\")", .{entity});
        }
        const motion: zphy.MotionType = switch (rigid.motion) {
            .static => .static,
            .kinematic => .kinematic,
            .dynamic => .dynamic,
        };
        var settings = zphy.BodyCreationSettings{
            .position = .{ centre[0], centre[1], centre[2], 1 },
            .rotation = .{
                transform.rotation[0],
                transform.rotation[1],
                transform.rotation[2],
                transform.rotation[3],
            },
            .shape = shape,
            .motion_type = motion,
            .object_layer = object_layer,
            .is_sensor = rigid.is_trigger,
            .user_data = entity,
            .friction = rigid.friction,
            .restitution = rigid.restitution,
            .linear_damping = rigid.linear_damping,
            .angular_damping = rigid.angular_damping,
            .gravity_factor = rigid.gravity_scale,
        };
        if (rigid.motion == .dynamic) {
            // Keep Jolt's inertia (computed from the shape) but take the mass
            // from the component, which is what "mass in kilograms" has to mean.
            settings.override_mass_properties = .calc_inertia;
            settings.mass_properties_override = .{ .mass = @max(rigid.mass, 0.001) };
            if (rigid.lock_rotation) settings.allowed_DOFs = translation_only;
            if (rigid.ccd or self.sweepsEvery()) settings.motion_quality = .linear_cast;
        } else if (rigid.motion == .kinematic and collider.shape == .mesh) {
            // Nothing pushes a kinematic body, so its mass means nothing, but
            // Jolt insists on one and a triangle soup has none to work out.
            settings.override_mass_properties = .calc_inertia;
            settings.mass_properties_override = .{ .mass = @max(rigid.mass, 0.001) };
        }

        const body_interface = self.system.getBodyInterfaceMut();
        const body = try body_interface.createBody(settings);
        const body_id = body.getId();
        body_interface.addBody(body_id, .activate);

        // The one-way normal is rotated into world space with the body, so a
        // tilted platform is one-way along its own up.
        const one_way_normal = rotateOffset(transform.rotation, collider.one_way_normal);
        self.bodies.putAssumeCapacity(entity, .{
            .one_way = collider.one_way,
            .one_way_normal = .{ one_way_normal[0], one_way_normal[1], one_way_normal[2] },
            .id = body_id,
            .body = body,
            .shape = shape,
            .signature = BodyShapeSignature.of(rigid, collider, scale, object_layer, self.thin_boxes),
            .motion = rigid.motion,
            .tuning = rigid,
            .parent_origin = parent_origin orelse math.vec3_zero,
            .seen = true,
        });
        self.body_to_entity.putAssumeCapacity(@backingInt(body_id), .{ .entity = entity, .body = body, .is_trigger = rigid.is_trigger });
        self.broad_phase_ready = false;
    }

    /// Every degree of freedom except rotation: `RigidBody.lock_rotation`.
    const translation_only: zphy.AllowedDOFs = @fromBackingInt(@intCast(
        @backingInt(zphy.AllowedDOFs.translation_x) |
            @backingInt(zphy.AllowedDOFs.translation_y) |
            @backingInt(zphy.AllowedDOFs.translation_z),
    ));

    /// Re-apply the values that can change without rebuilding the body, so an
    /// edit through `set_component`, the inspector or a script lands on the next
    /// frame with no plumbing.
    ///
    /// Only on a real change, because of the sleep rule: Jolt puts a body that
    /// has not moved to sleep, and none of these setters wakes it — a body that
    /// fell asleep under `gravity_scale = 0` would ignore gravity being turned
    /// back on, forever. So a change is applied *and* wakes the body, while an
    /// unchanged frame costs one comparison and leaves sleeping bodies asleep.
    fn applyTuning(self: *JoltWorld, record: *BodyRecord, rigid: RigidBody) void {
        if (std.meta.eql(record.tuning, rigid)) return;
        const previous = record.tuning;
        record.tuning = rigid;
        record.body.setFriction(rigid.friction);
        record.body.setRestitution(rigid.restitution);
        if (record.motion != .dynamic) return;
        const motion_properties = record.body.getMotionPropertiesMut();
        motion_properties.setLinearDamping(rigid.linear_damping);
        motion_properties.setAngularDamping(rigid.angular_damping);
        motion_properties.setGravityFactor(rigid.gravity_scale);
        if (previous.mass != rigid.mass) {
            jolt_glue.JPC_ZG_Body_SetMass(@ptrCast(self.system), @backingInt(record.id), rigid.mass);
        }
        if (previous.ccd != rigid.ccd) {
            jolt_glue.JPC_ZG_Body_SetMotionQuality(@ptrCast(self.system), @backingInt(record.id), rigid.ccd or self.sweepsEvery());
        }
        self.system.getBodyInterfaceMut().activate(record.id);
    }

    /// Teleport a static or kinematic body onto its `Transform`.
    fn moveTo(self: *JoltWorld, record: *BodyRecord, collider: Collider, transform: Transform) void {
        const centre = bodyCentre(collider, transform);
        const body_interface = self.system.getBodyInterfaceMut();
        const current = body_interface.getPosition(record.id);
        const rotation = body_interface.getRotation(record.id);
        const moved = @abs(@as(f32, @floatCast(current[0])) - centre[0]) > position_epsilon or
            @abs(@as(f32, @floatCast(current[1])) - centre[1]) > position_epsilon or
            @abs(@as(f32, @floatCast(current[2])) - centre[2]) > position_epsilon or
            @abs(rotation[0] - transform.rotation[0]) > position_epsilon or
            @abs(rotation[1] - transform.rotation[1]) > position_epsilon or
            @abs(rotation[2] - transform.rotation[2]) > position_epsilon or
            @abs(rotation[3] - transform.rotation[3]) > position_epsilon;
        if (!moved) {
            // A kinematic body KEEPS the velocity `MoveKinematic` gave it, so
            // a lift whose Mover stopped at a floor would sail on one step past
            // it, be pulled back the next, and rock ±3 cm (at 2 m/s) for as long
            // as it waited — its rider with it. Still means still.
            if (record.motion == .kinematic) holdStill(body_interface, record.id);
            return;
        }
        // **Moving platforms.** A KINEMATIC body driven from the ECS — a
        // `Mover` carrying a lift, a script sliding a door — is moved with
        // `MoveKinematic` rather than teleported: that gives the body the
        // velocity that takes it there in one step, which is what a character
        // standing on it inherits as ground velocity and what friction carries
        // to a crate riding it. A teleport has no velocity at all, so anything
        // on top would be left behind.
        const stride = @sqrt((@as(f32, @floatCast(current[0])) - centre[0]) * (@as(f32, @floatCast(current[0])) - centre[0]) +
            (@as(f32, @floatCast(current[1])) - centre[1]) * (@as(f32, @floatCast(current[1])) - centre[1]) +
            (@as(f32, @floatCast(current[2])) - centre[2]) * (@as(f32, @floatCast(current[2])) - centre[2]));
        if (record.motion == .kinematic and stride <= max_kinematic_stride) {
            record.body.moveKinematic(
                .{ centre[0], centre[1], centre[2] },
                .{
                    transform.rotation[0],
                    transform.rotation[1],
                    transform.rotation[2],
                    transform.rotation[3],
                },
                physics_step,
            );
            body_interface.activate(record.id);
            self.broad_phase_ready = false;
            return;
        }
        body_interface.setPosition(record.id, .{ centre[0], centre[1], centre[2] }, .activate);
        body_interface.setRotation(
            record.id,
            .{
                transform.rotation[0],
                transform.rotation[1],
                transform.rotation[2],
                transform.rotation[3],
            },
            .activate,
        );
        // A teleport is not motion: nothing on it is carried by it.
        if (record.motion == .kinematic) holdStill(body_interface, record.id);
        self.broad_phase_ready = false;
    }

    /// Zero a kinematic body's velocities (only when they are not already).
    fn holdStill(body_interface: *zphy.BodyInterface, id: zphy.BodyId) void {
        const linear = body_interface.getLinearVelocity(id);
        const angular = body_interface.getAngularVelocity(id);
        if (linear[0] == 0 and linear[1] == 0 and linear[2] == 0 and
            angular[0] == 0 and angular[1] == 0 and angular[2] == 0) return;
        body_interface.setLinearVelocity(id, .{ 0, 0, 0 });
        body_interface.setAngularVelocity(id, .{ 0, 0, 0 });
    }

    /// Below this a Transform is treated as unchanged, so a static body is not
    /// re-inserted into the broad phase every single frame.
    const position_epsilon: f32 = 1e-5;

    /// The step `MoveKinematic` is told to arrive in. The engine runs at a fixed
    /// step (`physics.fixed_dt`) and `sync` happens once per one of them, so
    /// this is exactly the interval the velocity should cover.
    const physics_step: f32 = 1.0 / 60.0;

    /// How far a kinematic body may move in one frame and still be *moving*
    /// rather than *teleporting*, in metres. A platform that travels further
    /// than this in a sixtieth of a second is not a lift someone can stand on
    /// (60 m/s), so it is put there outright — which is also what a script that
    /// drops a platform somewhere else entirely means, and what keeps "the ECS
    /// is the truth, immediately" true for that case.
    const max_kinematic_stride: f32 = 1.0;

    fn removeEntity(self: *JoltWorld, entity: Entity) void {
        if (!self.bodies.contains(entity)) return;
        // A joint holding this body — or a vehicle built on it, or a grip on
        // or by it — must go before the body does.
        jolt_ragdolls.dropTouching(self, entity);
        jolt_joints.dropTouching(self, entity);
        jolt_vehicles.drop(self, entity);
        const record = self.bodies.getPtr(entity) orelse return;
        _ = self.body_to_entity.remove(@backingInt(record.id));
        self.destroyBody(record);
        _ = self.bodies.remove(entity);
        self.forgetBody(entity);
    }

    /// What `entity` was in the simulation is gone. Jolt does not always
    /// deliver a contact-removed callback for a body that is destroyed, so what
    /// it touched is cleaned up by hand; one that fell touches on, with the
    /// body it lies with.
    fn forgetBody(self: *JoltWorld, entity: Entity) void {
        if (self.skeletons.isOff(entity)) jolt_touches.handOver(self, entity) else jolt_touches.forget(self, entity);
        self.broad_phase_ready = false;
    }

    // ─── Characters (docs/PHYSICS.md → "CharacterBody") ─────────────────

    fn syncCharacter(
        self: *JoltWorld,
        entity: Entity,
        body: CharacterBody,
        transform: Transform,
        parent_origin: ?math.Vec,
    ) void {
        const signature = CharacterShapeSignature.of(body);
        if (self.characters.getPtr(entity)) |record| {
            if (std.meta.eql(record.signature, signature)) {
                record.seen = true;
                record.tuning = body;
                jolt_glue.JPC_ZG_Character_SetTuning(@ptrCast(record.character), std.math.degreesToRadians(body.max_slope_deg), @max(body.mass, 0.001));
                // A character is driven, like a dynamic body: same rule.
                self.noteParentMotion(entity, record.parent_origin, parent_origin);
                record.parent_origin = parent_origin orelse math.vec3_zero;
                // A position the game wrote that is not the one we wrote back is
                // a teleport (a respawn, the inspector, a checkpoint) and wins.
                // The character's own motion is not, or it would fight itself.
                const teleported =
                    @abs(transform.position[0] - record.last_written[0]) > position_epsilon or
                    @abs(transform.position[1] - record.last_written[1]) > position_epsilon or
                    @abs(transform.position[2] - record.last_written[2]) > position_epsilon;
                if (teleported) {
                    self.placeCharacter(record, transform.position);
                    // Put somewhere new, it carries no platform's motion with it.
                    record.frame = math.vec3_zero;
                }
                return;
            }
            // A different capsule: rebuild it where it stands.
            self.removeCharacter(entity);
        }
        self.createCharacter(entity, body, transform, parent_origin) catch |err| {
            log.warn("entity {d}: no character ({s})", .{ entity, @errorName(err) });
        };
    }

    fn createCharacter(
        self: *JoltWorld,
        entity: Entity,
        body: CharacterBody,
        transform: Transform,
        parent_origin: ?math.Vec,
    ) !void {
        if (self.isFull()) return error.TooManyBodies;
        try self.characters.ensureUnusedCapacity(self.allocator, 1);
        try self.body_to_entity.ensureUnusedCapacity(self.allocator, 1);

        const shape = try makeCharacterShape(body, body.height);
        errdefer shape.release();
        // One shape, two owners. `CharacterVirtualSettings` releases whatever is
        // in `shape` when it dies and the character add-refs it when it is
        // built, so this extra reference is the one the record owns and gives
        // back in `destroyCharacter`.
        shape.addRef();

        const raw = JPC_CharacterVirtualSettings_Create() orelse return error.CharacterCreateFailed;
        defer JPC_CharacterVirtualSettings_Release(raw);
        const abi: *CharacterVirtualSettingsAbi = @ptrCast(@alignCast(raw));
        abi.up = .{ 0, 1, 0, 0 };
        // Which contacts may support the character: everything at or below the
        // bottom hemisphere. The capsule is centred on the entity, so that cut
        // is `height / 2 - radius` below it (Jolt's own default, `-radius`, is
        // for a capsule whose origin is at the feet).
        abi.supporting_volume = .{ 0, 1, 0, body.height * 0.5 - body.radius };
        abi.max_slope_angle = std.math.degreesToRadians(body.max_slope_deg);
        // Boxes and meshes have internal edges a capsule catches on otherwise.
        abi.enhanced_internal_edge_removal = true;
        abi.shape = shape;
        abi.mass = @max(body.mass, 0.001);

        const character = zphy.CharacterVirtual.create(
            @ptrCast(abi),
            .{ transform.position[0], transform.position[1], transform.position[2] },
            upright,
            self.system,
        ) catch return error.CharacterCreateFailed;
        errdefer character.destroy();

        // The probe: what the rest of the world collides with. Kinematic so it
        // is never simulated, a sensor so it pushes nothing and never sleeps,
        // and in the character layer so no character solver ever sees it.
        const body_interface = self.system.getBodyInterfaceMut();
        const probe = try body_interface.createBody(.{
            .position = .{ transform.position[0], transform.position[1], transform.position[2], 1 },
            .rotation = upright,
            .shape = shape,
            .motion_type = .kinematic,
            .object_layer = ObjectLayer.pack(ObjectLayer.character, self.layer_matrix.indexOrDefault(body.getLayer())),
            .is_sensor = true,
            .user_data = entity,
        });
        const probe_id = probe.getId();
        body_interface.addBody(probe_id, .activate);

        const contact_listener = jolt_glue.JPC_ZG_Character_SetValidateCallback(
            @ptrCast(character),
            validateCharacterContact,
            self,
        );

        self.characters.putAssumeCapacity(entity, .{
            .character = character,
            .shape = shape,
            .stature = body.height,
            .probe_id = probe_id,
            .signature = CharacterShapeSignature.of(body),
            .tuning = body,
            .contact_listener = contact_listener,
            .layer = self.layer_matrix.indexOrDefault(body.getLayer()),
            .last_written = transform.position,
            .parent_origin = parent_origin orelse math.vec3_zero,
            .seen = true,
        });
        self.body_to_entity.putAssumeCapacity(@backingInt(probe_id), .{ .entity = entity, .body = probe });
        self.broad_phase_ready = false;
        // One that starts down (a scene saved in a crawlway), or that was down
        // when its capsule was rebuilt, is down from the first step: standing
        // it up first would put its head in the ceiling.
        if (body.crouch or body.isCrouched()) {
            self.setStature(self.characters.getPtr(entity).?, body.crouchedHeight());
        }
    }

    /// **Crouching** (docs/PHYSICS.md → "Crouching"): bring the capsule to the
    /// height the component asks for. Its feet stay — the shorter capsule hangs
    /// lower on the same position — so going down always fits; growing is tried
    /// against the world first and, refused, tried again next step.
    fn applyCrouch(self: *JoltWorld, record: *CharacterRecord) void {
        const wanted = record.tuning.askedHeight();
        if (wanted == record.stature) return;
        if (wanted > record.stature) {
            const shape = self.statureShape(record, wanted) orelse return;
            const position = record.character.getPosition();
            var object_filter = CharacterCollisionFilter{
                .matrix = &self.layer_matrix,
                .layer = record.layer,
                .collide_characters = false,
            };
            var body_filter = OverheadFilter{
                .world = self,
                .position = .{ @floatCast(position[0]), @floatCast(position[1]), @floatCast(position[2]) },
            };
            if (!jolt_glue.JPC_ZG_Character_SetShape(@ptrCast(record.character), @ptrCast(shape), overhead_slop, &object_filter.filter, &body_filter.filter)) return;
        }
        self.setStature(record, wanted);
    }

    /// How far into a ceiling a character may be and still count as fitting
    /// under it, metres: Jolt's own sample's number (1.5 penetration slops).
    const overhead_slop: f32 = 0.03;

    /// Give the character and its probe the capsule for `height`, without
    /// looking.
    fn setStature(self: *JoltWorld, record: *CharacterRecord, height: f32) void {
        const shape = self.statureShape(record, height) orelse return;
        _ = jolt_glue.JPC_ZG_Character_SetShape(@ptrCast(record.character), @ptrCast(shape), -1, null, null);
        self.system.getBodyInterfaceMut().setShape(record.probe_id, shape, false, .activate);
        record.stature = height;
        self.broad_phase_ready = false;
    }

    /// The capsule for `height`: the standing one, or the crouched one, made
    /// when the record has none of that height.
    fn statureShape(self: *JoltWorld, record: *CharacterRecord, height: f32) ?*zphy.Shape {
        _ = self;
        if (height == record.tuning.height) return record.shape;
        if (record.low_shape) |low| {
            if (record.low_height == height) return low;
        }
        const made = makeCharacterShape(record.tuning, height) catch return null;
        // The character and the probe hold references of their own.
        if (record.low_shape) |low| low.release();
        record.low_shape = made;
        record.low_height = height;
        return made;
    }

    fn validateCharacterContact(ctx: ?*anyopaque, body_id: u32, char_pos: *const [3]f32, char_vel: *const [3]f32) callconv(.c) bool {
        const self: *const JoltWorld = @ptrCast(@alignCast(ctx orelse return true));
        const reference = self.body_to_entity.get(body_id) orelse return true;
        const record = self.bodies.getPtr(reference.entity) orelse return true;
        if (!record.one_way) return true;
        return !self.oneWayRejectsPoint(reference.body, record.one_way_normal, char_pos.*, char_vel.*);
    }

    fn destroyCharacter(self: *JoltWorld, record: *CharacterRecord) void {
        if (record.contact_listener) |listener| {
            jolt_glue.JPC_ZG_Character_DestroyListener(@ptrCast(record.character), listener);
            record.contact_listener = null;
        }
        const body_interface = self.system.getBodyInterfaceMut();
        if (body_interface.isAdded(record.probe_id)) body_interface.removeBody(record.probe_id);
        body_interface.destroyBody(record.probe_id);
        record.character.destroy();
        record.shape.release();
        if (record.low_shape) |low| low.release();
    }

    fn removeCharacter(self: *JoltWorld, entity: Entity) void {
        const record = self.characters.getPtr(entity) orelse return;
        _ = self.body_to_entity.remove(@backingInt(record.probe_id));
        self.destroyCharacter(record);
        _ = self.characters.remove(entity);
        self.forgetBody(entity);
    }

    /// Move the character solver and probe without touching `last_written` (used
    /// by `teleport`/`shiftBody` before `sync`, so `syncCharacter` does not think
    /// the unchanged `Transform` teleported the body back).
    fn moveCharacterBody(self: *JoltWorld, record: *CharacterRecord, position: math.Vec) void {
        record.character.setPosition(.{ position[0], position[1], position[2] });
        self.system.getBodyInterfaceMut().setPosition(
            record.probe_id,
            .{ position[0], position[1], position[2] },
            .activate,
        );
        self.broad_phase_ready = false;
    }

    /// Teleport: move the solver and the probe together and record `last_written`.
    fn placeCharacter(self: *JoltWorld, record: *CharacterRecord, position: math.Vec) void {
        self.moveCharacterBody(record, position);
        record.last_written = position;
    }

    /// Advance every character. This runs **before** the rigid-body solver so
    /// the probes are already where the characters ended up when the broad phase
    /// looks for pairs, which is what makes a coin fire in the same frame it is
    /// touched.
    ///
    /// In entity order (docs/PHYSICS.md → "Determinism"): two characters
    /// pushing one crate push it in the order they step, and the map's own
    /// order hangs on its history (which characters came and went, how far it
    /// grew), so a replay could end somewhere else.
    fn stepCharacters(self: *JoltWorld, dt: f32) void {
        if (self.sortCharacters()) {
            for (self.step_order.items) |entity| {
                if (self.characters.getPtr(entity)) |record| if (!record.held) self.stepCharacter(entity, record, dt);
            }
        } else {
            // No memory for the list: map order this frame rather than none.
            var entries = self.characters.iterator();
            while (entries.next()) |entry| if (!entry.value_ptr.held) self.stepCharacter(entry.key_ptr.*, entry.value_ptr, dt);
        }
        self.separateCharacters();
    }

    /// Fill `step_order` with every character, lowest entity first; false
    /// when it cannot grow.
    fn sortCharacters(self: *JoltWorld) bool {
        self.step_order.clearRetainingCapacity();
        self.step_order.ensureTotalCapacity(self.allocator, self.characters.count()) catch return false;
        var keys = self.characters.keyIterator();
        while (keys.next()) |key| self.step_order.appendAssumeCapacity(key.*);
        std.mem.sort(Entity, self.step_order.items, {}, std.sort.asc(Entity));
        return true;
    }

    /// **Character versus character.** `CharacterVirtual` never sees another
    /// character: the body that gives one presence in the world is a *sensor*
    /// (so it can never sleep and pushes nothing), and Jolt's character solver
    /// skips sensors by design. The one rule a crowd needs is therefore written
    /// here rather than asked of the solver: two capsules that overlap are
    /// pushed apart along the flat line between them, half the overlap each.
    ///
    /// Both have to want it (`CharacterBody.collide_characters`), so a ghost
    /// still walks through, and the pass runs in entity order so two runs of
    /// the same game separate them identically. O(n²) over characters, which is
    /// the right shape for the tens of them a game of this size has.
    fn separateCharacters(self: *JoltWorld) void {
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
    fn orderedCharacters(self: *JoltWorld, out: []Entity) usize {
        var count: usize = 0;
        var keys = self.characters.keyIterator();
        while (keys.next()) |key| count = keepLowest(out, count, key.*);
        std.mem.sort(Entity, out[0..count], {}, std.sort.asc(Entity));
        return count;
    }

    fn separatePair(self: *JoltWorld, first: Entity, second: Entity) void {
        const left = self.characters.getPtr(first) orelse return;
        const right = self.characters.getPtr(second) orelse return;
        if (!left.tuning.collide_characters or !right.tuning.collide_characters) return;
        if (left.held or right.held) return;
        const here = left.character.getPosition();
        const there = right.character.getPosition();
        // Flat: two people standing on different floors do not push each other.
        const lift = (left.tuning.height - left.stature) * 0.5 - (right.tuning.height - right.stature) * 0.5;
        const vertical = @abs(@as(f32, @floatCast(there[1] - here[1])) + lift);
        if (vertical > (left.stature + right.stature) * 0.5) return;
        var dx: f32 = @floatCast(there[0] - here[0]);
        var dz: f32 = @floatCast(there[2] - here[2]);
        const gap = left.tuning.radius + right.tuning.radius;
        var distance = @sqrt(dx * dx + dz * dz);
        if (distance >= gap) return;
        if (distance < 1.0e-4) {
            dx = if (first < second) -1 else 1;
            dz = 0;
            distance = 1;
        }
        const push = (gap - distance) * 0.5 / distance;
        self.placeCharacter(left, math.vec3(
            @as(f32, @floatCast(here[0])) - dx * push,
            @floatCast(here[1]),
            @as(f32, @floatCast(here[2])) - dz * push,
        ));
        self.placeCharacter(right, math.vec3(
            @as(f32, @floatCast(there[0])) + dx * push,
            @floatCast(there[1]),
            @as(f32, @floatCast(there[2])) + dz * push,
        ));
    }

    /// Most characters one separation pass considers.
    const max_separated: usize = 64;

    fn stepCharacter(self: *JoltWorld, entity: Entity, record: *CharacterRecord, dt: f32) void {
        self.applyCrouch(record);
        const character = record.character;
        const tuning = record.tuning;

        // **The frame it moves in** (docs/PHYSICS.md -> "Moving platforms").
        // Standing on something, that is the ground's own motion where the
        // character stands, fresh from this step's `sync`: a lift's, a
        // turntable's (Jolt carries the point round the body's axis), a crate's
        // sliding under it. In the air it is the motion it left its last ground
        // with, kept until it lands. Everything the game asks for is relative
        // to it: `move` walks across the platform, `jump` leaves it at the same
        // speed whether it is still or rising, so a game never adds the
        // platform's motion itself (it would ride at twice the speed).
        const was_grounded = character.getGroundState() == .on_ground;
        const previous_frame = record.frame;
        var frame = previous_frame;
        var turn: f32 = 0;
        if (was_grounded) {
            character.updateGroundVelocity();
            const ground_velocity = character.getGroundVelocity();
            frame = math.vec3(ground_velocity[0], ground_velocity[1], ground_velocity[2]);
            turn = self.groundYawRate(record.ground_entity) * dt;
        }

        // Its own vertical speed, in that frame: what it was asked to move at
        // last step (the character's velocity is never changed by a contact)
        // less the frame it moved in. Standing, it is zero — unless it is
        // already leaving — and then gravity, unless a jump overrides it.
        const current = character.getLinearVelocity();
        var vertical: f32 = current[1] - previous_frame[1];
        if (was_grounded and vertical < ground_stick_speed) vertical = 0;
        const gravity = math.vec3(
            self.gravity[0] * tuning.gravity_scale,
            self.gravity[1] * tuning.gravity_scale,
            self.gravity[2] * tuning.gravity_scale,
        );
        vertical += gravity[1] * dt;
        var jumped = false;
        // One that gets up goes nowhere until it stands (`jolt_skeletons.zig`).
        const rising = self.skeletons.isRising(entity);
        const desired = if (rising) math.vec3_zero else record.desired;
        if (record.pending_vertical) |speed| {
            if (!rising) {
                vertical = speed;
                jumped = true;
            }
            record.pending_vertical = null;
        }
        record.frame = frame;
        record.turn = turn;

        const lateral_z = if (tuning.lock_2d) 0 else desired[2] + frame[2];
        character.setLinearVelocity(.{ desired[0] + frame[0], vertical + frame[1], lateral_z });
        const before = character.getPosition();

        const update_settings = zphy.CharacterVirtual.ExtendedUpdateSettings{
            // Climb this high without jumping, and stay glued to a drop the same
            // size instead of launching off every kerb.
            .walk_stairs_step_up = .{ 0, tuning.step_height, 0, 0 },
            .stick_to_floor_step_down = .{ 0, -tuning.step_height, 0, 0 },
        };
        // Both filters are built here, on the stack, because each needs this
        // character's own state and Jolt hands a callback nothing else. The
        // object filter carries the project's layer matrix and the
        // character-vs-character rule; the body filter excludes exactly one
        // body, this character's own probe, which sits on top of it and would
        // otherwise read as permanent ground.
        var object_filter = CharacterCollisionFilter{
            .matrix = &self.layer_matrix,
            .layer = record.layer,
            .collide_characters = tuning.collide_characters,
        };
        var body_filter = OwnProbeFilter{ .probe = @backingInt(record.probe_id) };
        if (self.skeletons.isStanding(entity)) body_filter.lets_by_over = @as(f32, @floatCast(before[1])) - record.stature * 0.5 + tuning.step_height;
        character.extendedUpdate(dt, .{ gravity[0], gravity[1], gravity[2] }, &update_settings, .{
            .object_layer_filter = &object_filter.filter,
            .body_filter = &body_filter.filter,
        });

        // Ground state is the solver's, not a raycast's: it already knows which
        // contact holds the capsule up and whether that slope is walkable.
        record.grounded = character.getGroundState() == .on_ground;
        const ground_before = record.ground_entity;
        self.findGround(record);

        var position = character.getPosition();
        // **A floor going down.** The character solver sweeps against the
        // platform where it is NOW — the rigid-body step that moves it comes
        // after — so a rider standing on a descending lift is stopped on its
        // old top and would hang a step above it (3 cm at 2 m/s). What it owes
        // is the floor's drop less what it managed itself, never more than the
        // drop (so a stair it climbed on the lift is kept), paid once the
        // platform has moved (`settleCharacters`).
        record.settle = 0;
        if (was_grounded and record.grounded and !jumped and frame[1] < 0 and record.ground_entity == ground_before) {
            const owed = frame[1] * dt;
            const moved: f32 = @floatCast(position[1] - before[1]);
            record.settle = std.math.clamp(owed - moved, owed, 0);
        }
        if (tuning.lock_2d and position[2] != record.last_written[2]) {
            // Nothing in the solver knows about the 2D plane, so a wall can push
            // the capsule off it; snap it back and tell the solver.
            position[2] = record.last_written[2];
            character.setPosition(position);
        }
        self.system.getBodyInterfaceMut().setPosition(
            record.probe_id,
            .{ position[0], position[1], position[2] },
            .activate,
        );
    }

    /// **What am I standing on.** The body the solver itself rests the
    /// character on (`JPC_ZG_Character_GetGround`); when it names none, a short
    /// ray straight down from the feet. It answers the two questions a game
    /// asks: which entity, and which way the surface faces.
    ///
    /// It runs only while the solver says the character is grounded, so a
    /// character in the air never pays for it and never reports a floor it is
    /// not on.
    fn findGround(self: *JoltWorld, record: *CharacterRecord) void {
        // Wall contact from the solver's active contact list.
        var wall_body: u32 = 0;
        var wall_normal: [3]f32 = .{ 0, 0, 0 };
        const max_slope_cos = @cos(std.math.degreesToRadians(@max(record.tuning.max_slope_deg, 0)));
        if (jolt_glue.JPC_ZG_Character_GetWall(@ptrCast(record.character), max_slope_cos, &wall_body, &wall_normal)) {
            if (self.body_to_entity.get(wall_body)) |reference| {
                record.wall_touching = true;
                record.wall_entity = reference.entity;
                record.wall_normal = math.vec3(wall_normal[0], wall_normal[1], wall_normal[2]);
            } else {
                record.wall_touching = false;
                record.wall_entity = sparse_set_null;
                record.wall_normal = math.vec3_zero;
            }
        } else {
            record.wall_touching = false;
            record.wall_entity = sparse_set_null;
            record.wall_normal = math.vec3_zero;
        }

        if (!record.grounded) {
            record.ground_entity = sparse_set_null;
            record.ground_normal = math.vec3(0, 1, 0);
            return;
        }
        // Ask the solver directly first: works even on thin ledges where a center
        // ray misses, and automatically respects triggers, layers and one-way rules.
        var ground_body: u32 = 0;
        var ground_normal: [3]f32 = .{ 0, 1, 0 };
        if (jolt_glue.JPC_ZG_Character_GetGround(@ptrCast(record.character), &ground_body, &ground_normal)) {
            if (self.body_to_entity.get(ground_body)) |reference| {
                record.ground_entity = reference.entity;
                record.ground_normal = math.vec3(ground_normal[0], ground_normal[1], ground_normal[2]);
                return;
            }
        }
        const position = record.character.getPosition();
        const feet = math.vec3(
            @floatCast(position[0]),
            @as(f32, @floatCast(position[1])) - record.tuning.height * 0.5 + record.tuning.radius,
            @floatCast(position[2]),
        );
        const reach = record.tuning.radius + ground_probe_reach;
        const hit = self.raycastFiltered(feet, math.vec3(0, -1, 0), reach, .{
            .layer_mask = self.layer_matrix.maskBits(record.layer),
            .include_triggers = false,
            .include_characters = false,
        }) orelse {
            record.ground_entity = sparse_set_null;
            record.ground_normal = math.vec3(0, 1, 0);
            return;
        };
        record.ground_entity = hit.entity;
        record.ground_normal = hit.normal;
    }

    /// How far past the bottom of the capsule the ground probe looks.
    const ground_probe_reach: f32 = 0.15;

    /// How fast the body under a character turns about up, rad/s: what turns
    /// a rider's facing on a turntable. Zero for anything that is not a body
    /// of this world (a chunk, the void) and for anything that does not spin.
    fn groundYawRate(self: *const JoltWorld, ground: Entity) f32 {
        if (ground == sparse_set_null) return 0;
        const record = self.bodies.getPtr(ground) orelse return 0;
        if (record.motion == .static) return 0;
        return record.body.getAngularVelocity()[1];
    }

    /// **Pay what each rider of a descending floor owes it** (the `settle`
    /// in `stepCharacter`), now that the rigid-body step has moved the floor
    /// down: the character and its probe follow by exactly that much.
    fn settleCharacters(self: *JoltWorld) void {
        var entries = self.characters.valueIterator();
        while (entries.next()) |record| {
            if (record.settle == 0) continue;
            var position = record.character.getPosition();
            position[1] += record.settle;
            record.settle = 0;
            self.putCharacter(record, position);
        }
    }

    /// Have a character and its probe be somewhere else within a step.
    fn putCharacter(self: *JoltWorld, record: *CharacterRecord, position: [3]zphy.Real) void {
        record.character.setPosition(position);
        self.system.getBodyInterfaceMut().setPosition(record.probe_id, position, .activate);
    }

    /// What a character is standing on: the entity and the surface normal, or
    /// null when it has no `CharacterBody`. `entity` is `null_entity` when it is
    /// in the air.
    pub fn groundInfo(self: *const JoltWorld, entity: Entity) ?types.GroundInfo {
        const record = self.characters.getPtr(entity) orelse return null;
        return .{
            .grounded = record.grounded,
            .entity = record.ground_entity,
            .normal = record.ground_normal,
            // The solver's own answer for the ground it now stands on (on the
            // step it lands, `frame` is still the motion it left the last with).
            .velocity = if (record.grounded) groundVelocityOf(record.character) else math.vec3_zero,
        };
    }

    /// What wall a character is pressing against, or null when the entity has no
    /// `CharacterBody`.
    pub fn wallInfo(self: *const JoltWorld, entity: Entity) ?types.WallInfo {
        const record = self.characters.getPtr(entity) orelse return null;
        return .{
            .touching = record.wall_touching,
            .entity = record.wall_entity,
            .normal = record.wall_normal,
        };
    }

    /// A character standing on ground that is moving up faster than this is
    /// jumping off it, not riding it.
    const ground_stick_speed: f32 = 0.1;

    /// Characters never tip over, so the solver and the probe are always built
    /// with the identity rotation; the entity's own rotation is the game's.
    const upright: [4]f32 = .{ 0, 0, 0, 1 };

    /// Ask a character to move horizontally at `velocity` metres per second,
    /// **relative to what it stands on** (a moving platform's motion is added
    /// by the step, never by the caller). The y component is ignored — vertical
    /// motion is gravity and `jump`. The value is **sticky**: it holds until
    /// the next `move`, so a script sets it from input every frame and a zero
    /// stops the character.
    ///
    /// False when the entity has no `CharacterBody`.
    pub fn move(self: *JoltWorld, entity: Entity, velocity: math.Vec) bool {
        const record = self.characters.getPtr(entity) orelse return false;
        record.desired = math.vec3(velocity[0], 0, velocity[2]);
        return true;
    }

    /// Leave the ground at `speed` metres per second on the next step,
    /// relative to the ground's own motion (a rising lift's speed is added). It
    /// **sets** the upward speed rather than adding to it, so a jump out of a
    /// fall is the same jump as one from standing. Whether jumping is allowed is
    /// the game's rule: gate it on `isGrounded` for a single jump, or do not for
    /// a double one.
    pub fn jump(self: *JoltWorld, entity: Entity, speed: f32) bool {
        const record = self.characters.getPtr(entity) orelse return false;
        record.pending_vertical = speed;
        return true;
    }

    /// Whether the character stands on something it can walk on, as the solver
    /// reported after the last step. A slope steeper than `max_slope_deg` is not
    /// ground. Null when the entity has no `CharacterBody`.
    pub fn isGrounded(self: *const JoltWorld, entity: Entity) ?bool {
        const record = self.characters.getPtr(entity) orelse return null;
        return record.grounded;
    }

    /// True while the two entities are touching. Contacts with a character count,
    /// because a character's probe is a real body.
    pub fn overlaps(self: *const JoltWorld, first: Entity, second: Entity) bool {
        return self.touching.contains(first, second);
    }

    /// Whether `platform` is a one-way collider that `other` is coming through
    /// from the wrong side, and so should not be solid this step.
    fn oneWayRejects(self: *const JoltWorld, platform: *const zphy.Body, other: *const zphy.Body) bool {
        const entity = entityOf(platform);
        const record = self.bodies.getPtr(entity) orelse return false;
        if (!record.one_way) return false;
        const pos = other.getPosition();
        const vel = other.getLinearVelocity();
        return self.oneWayRejectsPoint(
            platform,
            record.one_way_normal,
            .{ @floatCast(pos[0]), @floatCast(pos[1]), @floatCast(pos[2]) },
            .{ vel[0], vel[1], vel[2] },
        );
    }

    fn oneWayRejectsPoint(self: *const JoltWorld, platform: *const zphy.Body, normal: [3]f32, there: [3]f32, velocity: [3]f32) bool {
        _ = self;
        const length = @sqrt(normal[0] * normal[0] + normal[1] * normal[1] + normal[2] * normal[2]);
        if (length < 1e-4) return false;
        const here = platform.getPosition();
        const towards = ((there[0] - @as(f32, @floatCast(here[0]))) * normal[0] +
            (there[1] - @as(f32, @floatCast(here[1]))) * normal[1] +
            (there[2] - @as(f32, @floatCast(here[2]))) * normal[2]) / length;
        if (towards < 0) return true;
        const closing = (velocity[0] * normal[0] + velocity[1] * normal[1] + velocity[2] * normal[2]) / length;
        return closing > one_way_escape_speed;
    }

    /// A body on the solid side of a one-way platform moving away from it
    /// faster than this is leaving, and the platform lets it go.
    const one_way_escape_speed: f32 = 0.05;

    /// Live characters (tests and the status strip).
    pub fn characterCount(self: *const JoltWorld) usize {
        return self.characters.count();
    }

    /// True when the entity currently has a character in the simulation.
    pub fn hasCharacter(self: *const JoltWorld, entity: Entity) bool {
        return self.characters.contains(entity);
    }

    // ─── Step ───────────────────────────────────────────────────────────

    /// Advance the simulation by `dt` seconds. Collisions from this step are in
    /// `events()` afterwards; the next `step` clears them.
    pub fn step(self: *JoltWorld, dt: f32) void {
        if (dt <= 0) return;
        self.collisions.clearRetainingCapacity();
        self.contact_point_count = 0;
        // The ground under whatever is about to move. What has none yet stays where it
        // is, whatever pushes it.
        const held: types.Held = if (self.ground_hook) |hook| hook.beforeStep(hook.ctx, dt) else .{};
        if (held.everything) return;
        self.holdMovers(held.movers, true);
        if (!self.broad_phase_ready) {
            self.system.optimizeBroadPhase();
            self.broad_phase_ready = true;
        }
        // Characters first: they are solved by their own controller, and
        // moving their probes now means the broad phase below sees them where
        // they ended up, so a coin fires in the frame it was touched.
        self.noteWaking(true);
        self.stepCharacters(dt);
        // Water pushes before the solver runs, so this step's velocities carry it.
        self.applyWater(dt);
        // Active ragdolls: pose motors and the balance controller's forces,
        // consumed by the step below.
        jolt_ragdolls.beforeStep(self, dt);
        jolt_skeletons.beforeStep(self, dt);
        // One collision step per 1/60 s keeps contacts stable at the fixed rate;
        // a longer dt gets proportionally more, so a hitch cannot tunnel.
        const steps: i32 = @intFromFloat(@max(1, @ceil(dt * 60.0)));
        self.crowd = .{ .left = max_crowd_pairs };
        self.is_full = false;
        // All it can answer is that something had no room, one thing or more.
        self.system.update(dt, .{ .collision_steps = steps }) catch {
            self.is_full = true;
        };
        if (self.is_full or self.crowd.passed_over > 0) {
            if (self.left_out == 0) log.warn("more things touch in one place than the simulation has room for ({d} contacts): some of them sink into each other until they are fewer or lie apart", .{max_contacts});
            self.left_out +|= 1;
        }
        self.noteWaking(false);
        self.holdMovers(held.movers, false);
        jolt_touches.afterStep(self);
        // The floors have moved: a rider of one that went down follows it.
        self.settleCharacters();
        self.keepOut(held.movers);
        self.keepOut(self.woken.items);
        jolt_joints.afterStep(self, dt);
        jolt_ragdolls.afterStepGrabs(self, dt);
    }

    /// **Buoyancy** (docs/PHYSICS.md -> "Buoyancy"): every dynamic body whose
    /// bounds reach into a pool gets Jolt's own buoyancy and drag impulse for
    /// the step, from the first pool (in entity order) that holds it. Jolt
    /// works out the submerged volume and its centre from the shape against the
    /// pool's surface plane, which is what makes a tipped box right itself.
    /// Order-free: each impulse changes only its own body.
    fn applyWater(self: *JoltWorld, dt: f32) void {
        if (self.water.items.len == 0) return;
        var entries = self.bodies.valueIterator();
        while (entries.next()) |record| {
            if (record.motion != .dynamic or record.signature.is_trigger) continue;
            self.float(record.id, record.body, dt);
        }
        for (self.skeletons.order.items) |record| {
            for (record.parts[0..record.count]) |part| self.float(part.id, part.body, dt);
        }
    }

    /// One body in the first pool that holds it.
    fn float(self: *JoltWorld, id: zphy.BodyId, body: *const zphy.Body, dt: f32) void {
        const gravity = [3]f32{ self.gravity[0], self.gravity[1], self.gravity[2] };
        const bounds = body.getWorldSpaceBounds();
        for (self.water.items) |pool| {
            if (!pool.touches(bounds.min, bounds.max, 3)) continue;
            const bed = pool.bed(bounds.min, bounds.max) orelse continue;
            _ = jolt_glue.JPC_ZG_Body_ApplyBuoyancy(
                @ptrCast(self.system),
                @backingInt(id),
                &bed.point,
                &bed.normal,
                pool.buoyancy,
                pool.linear_drag,
                pool.angular_drag,
                &bed.flow,
                &gravity,
                dt,
            );
            return;
        }
    }

    /// Copy simulated positions and rotations back onto dynamic entities. Static
    /// and kinematic bodies are driven by their `Transform`, so they are skipped:
    /// writing to them would fight whatever moved them.
    ///
    /// The solver works in **world** space and the ECS stores **locals**, so
    /// every write goes through `world_matrices.localOf` — which hands an
    /// unparented entity its world transform back untouched, so the common case
    /// is byte-identical to writing it directly (docs/PHYSICS.md ->
    /// "Parented bodies").
    pub fn writeBack(self: *JoltWorld, world: *World) void {
        var characters = self.characters.iterator();
        while (characters.next()) |entry| {
            const entity = entry.key_ptr.*;
            const record = entry.value_ptr;
            if (world.getComponent(entity, Transform) == null) continue;
            const position = record.character.getPosition();
            // The capsule is centred on the entity, so the solver's position is
            // the entity's. The rotation is the game's to use for facing — a
            // character stays upright — and physics touches it for one reason
            // only: the ground turned under it (a turntable), which turns its
            // facing by the same yaw (docs/PHYSICS.md -> "Moving platforms").
            record.last_written = math.vec3(
                @floatCast(position[0]),
                @floatCast(position[1]),
                @floatCast(position[2]),
            );
            const local = world_matrices.localOf(world, entity, .{ .position = record.last_written });
            const transform = world.getComponentMut(entity, Transform) orelse continue;
            transform.position = local.position;
            const turn = record.turn;
            record.turn = 0;
            if (turn != 0) transform.rotation = turnedAboutUp(transform.rotation, turn);
            // **What am I standing on**, onto the component: the game reads it
            // from `CharacterBody` (and from Lua, and from the `landed` / `fell`
            // events) rather than having to ask physics anything
            // (docs/PHYSICS.md).
            if (world.getComponentMut(entity, CharacterBody)) |body| {
                body.grounded = record.grounded;
                body.ground_entity = record.ground_entity;
                body.ground_normal = record.ground_normal;
                body.ground_turn = turn;
                body.crouch_drop = @max(record.tuning.height - record.stature, 0);
            }
        }

        var entries = self.bodies.iterator();
        while (entries.next()) |entry| {
            const record = entry.value_ptr;
            if (record.motion != .dynamic) continue;
            const entity = entry.key_ptr.*;
            const collider = (world.getComponent(entity, Collider) orelse continue).*;
            if (world.getComponent(entity, Transform) == null) continue;
            const position = record.body.getPosition();
            const rotation = record.body.getRotation();
            const world_rotation: math.Quat = .{ rotation[0], rotation[1], rotation[2], rotation[3] };
            // The body sits at the collider's centre and the entity at its own
            // origin, so the offset comes back off.
            const offset = rotateOffset(world_rotation, collider.offset);
            const world_position = math.vec3(
                @as(f32, @floatCast(position[0])) - offset[0],
                @as(f32, @floatCast(position[1])) - offset[1],
                @as(f32, @floatCast(position[2])) - offset[2],
            );
            // The scale is the entity's own and is never touched: only the two
            // lanes the solver owns are written back.
            const local = world_matrices.localOf(world, entity, .{
                .position = world_position,
                .rotation = world_rotation,
            });
            const transform = world.getComponentMut(entity, Transform) orelse continue;
            transform.position = local.position;
            transform.rotation = local.rotation;
        }
        jolt_joints.writeBack(self, world);
        // After the chassis, so a wheel parented to it is placed under the
        // chassis's new transform.
        jolt_vehicles.writeBack(self, world);
        jolt_ragdolls.writeBack(self, world);
        jolt_skeletons.writeBack(self, world);
    }

    /// Collisions recorded during the last `step`, oldest first.
    /// Copy the last step's contact points into `out` and answer how many.
    pub fn contactPoints(self: *const JoltWorld, out: []types.ContactPoint) usize {
        const count = @min(self.contact_point_count, out.len);
        @memcpy(out[0..count], self.contact_points[0..count]);
        return count;
    }

    /// Keep the points of one manifold (the contact listener's two callbacks).
    /// Sensors are skipped — a trigger or a character probe touches, it does
    /// not push — and the pair is ordered so a static body is `a` and the
    /// normal points out of it.
    fn recordContactPoints(self: *JoltWorld, body1: *const zphy.Body, body2: *const zphy.Body, manifold: *const zphy.ContactManifold) void {
        if (body1.isSensor() or body2.isSensor()) return;
        // Jolt's normal pushes body 2 out of body 1.
        const flip = body2.isStatic() and !body1.isStatic();
        const sign: f32 = if (flip) -1 else 1;
        const normal = [3]f32{ manifold.normal[0] * sign, manifold.normal[1] * sign, manifold.normal[2] * sign };
        const first = if (flip) entityOf(body2) else entityOf(body1);
        const second = if (flip) entityOf(body1) else entityOf(body2);
        const points = @min(manifold.shape1_relative_contact.num_points, manifold.shape1_relative_contact.points.len);
        for (manifold.shape1_relative_contact.points[0..points]) |relative| {
            if (self.contact_point_count >= self.contact_points.len) return;
            self.contact_points[self.contact_point_count] = .{
                .point = .{
                    @as(f32, @floatCast(manifold.base_offset[0])) + relative[0],
                    @as(f32, @floatCast(manifold.base_offset[1])) + relative[1],
                    @as(f32, @floatCast(manifold.base_offset[2])) + relative[2],
                },
                .normal = normal,
                .a = first,
                .b = second,
            };
            self.contact_point_count += 1;
        }
    }

    pub fn events(self: *const JoltWorld) []const CollisionEvent {
        return self.collisions.items;
    }

    /// Tell of `event` in this step, and `overlaps` from here on.
    pub fn pushEvent(self: *JoltWorld, event: CollisionEvent) void {
        if (event.began) {
            self.touching.add(self.allocator, event.a, event.b);
        } else {
            self.touching.remove(event.a, event.b);
        }
        if (self.collisions.items.len >= max_events) _ = self.collisions.orderedRemove(0);
        self.collisions.append(self.allocator, event) catch {};
    }

    fn entityForBody(self: *const JoltWorld, body_id: zphy.BodyId) ?Entity {
        return (self.body_to_entity.get(@backingInt(body_id)) orelse return null).entity;
    }

    /// Number of live bodies (tests and the status strip).
    pub fn bodyCount(self: *const JoltWorld) usize {
        return self.bodies.count();
    }

    /// True when the entity currently has a simulated body.
    pub fn hasBody(self: *const JoltWorld, entity: Entity) bool {
        return self.bodies.contains(entity);
    }

    /// `PhysicsWorld.bodyBox`.
    pub fn bodyBox(self: *const JoltWorld, entity: Entity) ?types.BodyBox {
        const record = self.bodies.getPtr(entity) orelse return self.skeletons.boxOf(entity);
        if (record.signature.is_trigger) return null;
        const bounds = record.body.getWorldSpaceBounds();
        return .{ .min = bounds.min, .max = bounds.max };
    }

    /// Whether the entity's body is being simulated, not asleep or still.
    pub fn isAwake(self: *const JoltWorld, entity: Entity) bool {
        const record = self.bodies.get(entity) orelse return false;
        return record.motion != .static and record.body.isActive();
    }

    /// World gravity in m/s².
    pub fn setGravity(self: *JoltWorld, gravity: math.Vec) void {
        self.gravity = gravity;
        self.system.setGravity(.{ gravity[0], gravity[1], gravity[2] });
    }

    /// Current world gravity in m/s².
    pub fn getGravity(self: *const JoltWorld) math.Vec {
        return self.gravity;
    }

    // ─── Script-facing operations ───────────────────────────────────────

    /// One over the mass of a dynamic body (`PhysicsWorld.inverseMassOf`).
    pub fn inverseMassOf(self: *JoltWorld, entity: Entity) ?f32 {
        const record = self.dynamicRecord(entity) orelse return null;
        return (record.body.motion_properties orelse return null).getInverseMass();
    }

    /// Add a continuous force in newtons for the next step.
    pub fn applyForce(self: *JoltWorld, entity: Entity, force: math.Vec) bool {
        if (jolt_skeletons.isLimp(self, entity)) {
            // A force for the one step to come.
            jolt_skeletons.pushAll(self, entity, force * math.splat3(1.0 / 60.0));
            return true;
        }
        const record = self.dynamicRecord(entity) orelse return false;
        self.system.getBodyInterfaceMut().activate(record.id);
        record.body.addForce(.{ force[0], force[1], force[2] });
        return true;
    }

    /// Add a force in newtons at a world-space point (produces linear force + torque).
    pub fn applyForceAtPoint(self: *JoltWorld, entity: Entity, force: math.Vec, point: math.Vec) bool {
        if (jolt_skeletons.isLimp(self, entity)) {
            jolt_skeletons.pushNear(self, entity, force * math.splat3(1.0 / 60.0), point);
            return true;
        }
        const record = self.dynamicRecord(entity) orelse return false;
        self.system.getBodyInterfaceMut().activate(record.id);
        record.body.addForceAtPosition(.{ force[0], force[1], force[2] }, .{ point[0], point[1], point[2] });
        return true;
    }

    /// Add an instantaneous impulse in newton-seconds at a world-space point.
    pub fn applyImpulseAtPoint(self: *JoltWorld, entity: Entity, impulse: math.Vec, point: math.Vec) bool {
        if (jolt_skeletons.isLimp(self, entity)) {
            jolt_skeletons.pushNear(self, entity, impulse, point);
            return true;
        }
        const rocks = jolt_skeletons.rockNear(self, entity, impulse, point);
        const record = self.dynamicRecord(entity) orelse return rocks;
        self.system.getBodyInterfaceMut().activate(record.id);
        record.body.addImpulseAtPosition(.{ impulse[0], impulse[1], impulse[2] }, .{ point[0], point[1], point[2] });
        return true;
    }

    /// Add a continuous torque in newton-metres for the next step.
    pub fn applyTorque(self: *JoltWorld, entity: Entity, torque: math.Vec) bool {
        const record = self.dynamicRecord(entity) orelse return false;
        self.system.getBodyInterfaceMut().activate(record.id);
        record.body.addTorque(.{ torque[0], torque[1], torque[2] });
        return true;
    }

    /// Add an instantaneous angular impulse in newton-metre-seconds.
    pub fn applyAngularImpulse(self: *JoltWorld, entity: Entity, impulse: math.Vec) bool {
        const record = self.dynamicRecord(entity) orelse return false;
        self.system.getBodyInterfaceMut().activate(record.id);
        record.body.addAngularImpulse(.{ impulse[0], impulse[1], impulse[2] });
        return true;
    }

    /// Set angular velocity in rad/s.
    pub fn setAngularVelocity(self: *JoltWorld, entity: Entity, velocity: math.Vec) bool {
        const record = self.dynamicRecord(entity) orelse return false;
        self.system.getBodyInterfaceMut().activate(record.id);
        self.setSpeed(entity, record, .spin, velocity);
        return true;
    }

    /// Give a body a speed or a spin, one past the most Jolt moves a body at too. Jolt calls that a
    /// mistake (an assert, gone from a release) and brings it down at the next step. A script reads
    /// what it asked for until then, so the body's own limit is out of the way for this one call.
    fn setSpeed(self: *JoltWorld, entity: Entity, record: *BodyRecord, comptime kind: enum { speed, spin }, velocity: math.Vec) void {
        const motion = record.body.getMotionPropertiesMut();
        const most = if (kind == .speed) motion.getMaxLinearVelocity() else motion.getMaxAngularVelocity();
        const asked = math.length3(velocity)[0];
        // A little more than was measured: Jolt measures again, in its own way.
        const room = asked * 1.001;
        if (room > most) if (kind == .speed) motion.setMaxLinearVelocity(room) else motion.setMaxAngularVelocity(room);
        defer if (room > most) if (kind == .speed) motion.setMaxLinearVelocity(most) else motion.setMaxAngularVelocity(most);
        switch (kind) {
            .speed => record.body.setLinearVelocity(.{ velocity[0], velocity[1], velocity[2] }),
            .spin => record.body.setAngularVelocity(.{ velocity[0], velocity[1], velocity[2] }),
        }
        const warned = if (kind == .speed) &self.warned_speed else &self.warned_spin;
        if (asked <= most or warned.*) return;
        warned.* = true;
        switch (kind) {
            .speed => log.warn("entity {d}: its speed was set to {d:.0} m/s, and a 3D body moves at most {d:.0} m/s: the next step holds it to that (docs/PHYSICS.md -> \"Hostile numbers\")", .{ entity, asked, most }),
            .spin => log.warn("entity {d}: its spin was set to {d:.0} rad/s, and a 3D body turns at most {d:.1} rad/s: the next step holds it to that (docs/PHYSICS.md -> \"Hostile numbers\")", .{ entity, asked, most }),
        }
    }

    /// Angular velocity in rad/s, or null when the entity has no dynamic body.
    pub fn getAngularVelocity(self: *JoltWorld, entity: Entity) ?math.Vec {
        const record = self.dynamicRecord(entity) orelse return null;
        const velocity = record.body.getAngularVelocity();
        return math.vec3(velocity[0], velocity[1], velocity[2]);
    }

    /// Immediately move a simulated body or character to `position` (and optional `rotation`),
    /// clearing accumulated platform frame on characters.
    pub fn teleport(self: *JoltWorld, entity: Entity, position: math.Vec, rotation: ?math.Quat) bool {
        // A limp body goes with what carries it (`jolt_skeletons.carryAlong`).
        if (jolt_skeletons.isLimp(self, entity)) return true;
        if (self.characters.getPtr(entity)) |character| {
            self.moveCharacterBody(character, position);
            character.frame = math.vec3_zero;
            return true;
        }
        const record = self.bodies.getPtr(entity) orelse return false;
        const body_interface = self.system.getBodyInterfaceMut();
        const rot = rotation orelse blk: {
            const current = body_interface.getRotation(record.id);
            break :blk math.Quat{ current[0], current[1], current[2], current[3] };
        };
        const offset = rotateOffset(rot, math.vec3(record.signature.offset[0], record.signature.offset[1], record.signature.offset[2]));
        const centre = position + offset;
        body_interface.setPosition(
            record.id,
            .{ centre[0], centre[1], centre[2] },
            .activate,
        );
        body_interface.setRotation(
            record.id,
            .{ rot[0], rot[1], rot[2], rot[3] },
            .activate,
        );
        self.broad_phase_ready = false;
        return true;
    }

    /// Add an instantaneous impulse in newton-seconds. False when the entity has
    /// no dynamic body: a static wall cannot be pushed.
    pub fn applyImpulse(self: *JoltWorld, entity: Entity, impulse: math.Vec) bool {
        if (self.characters.getPtr(entity)) |character| {
            // A character has no solver to hand an impulse to, so it becomes the
            // velocity change the impulse would have produced: knockback. Its
            // own velocity, in the frame it moves in (a platform's): the frame
            // is added back by the step.
            const mass = @max(character.tuning.mass, 0.001);
            const velocity = character.character.getLinearVelocity();
            const frame = character.frame;
            character.desired = math.vec3(
                velocity[0] - frame[0] + impulse[0] / mass,
                0,
                velocity[2] - frame[2] + impulse[2] / mass,
            );
            character.pending_vertical = velocity[1] - frame[1] + impulse[1] / mass;
            return true;
        }
        if (jolt_skeletons.isLimp(self, entity)) {
            jolt_skeletons.pushAll(self, entity, impulse);
            return true;
        }
        const record = self.dynamicRecord(entity) orelse return false;
        // A sleeping body ignores impulses, so wake it first.
        self.system.getBodyInterfaceMut().activate(record.id);
        record.body.addImpulse(.{ impulse[0], impulse[1], impulse[2] });
        return true;
    }

    /// How `entity` moves now, null for one with no body (`PhysicsWorld.motionOf`).
    pub fn motionOf(self: *JoltWorld, entity: Entity) ?types.Motion {
        if (self.characters.getPtr(entity)) |character| {
            const at = character.character.getPosition();
            return .{
                .position = math.vec3(@floatCast(at[0]), @floatCast(at[1]), @floatCast(at[2])),
                .rotation = math.qidentity,
                .velocity = math.vec3_zero,
                .spin = math.vec3_zero,
                .desired = character.desired,
                .pending_vertical = character.pending_vertical,
                .frame = character.frame,
            };
        }
        const record = self.bodies.getPtr(entity) orelse return null;
        const body_interface = self.system.getBodyInterface();
        const at = body_interface.getPosition(record.id);
        const turn = body_interface.getRotation(record.id);
        const dynamic = record.motion == .dynamic;
        const velocity = if (dynamic) record.body.getLinearVelocity() else .{ 0, 0, 0 };
        const spin = if (dynamic) record.body.getAngularVelocity() else .{ 0, 0, 0 };
        return .{
            .position = math.vec3(@floatCast(at[0]), @floatCast(at[1]), @floatCast(at[2])),
            .rotation = .{ turn[0], turn[1], turn[2], turn[3] },
            .velocity = math.vec3(velocity[0], velocity[1], velocity[2]),
            .spin = math.vec3(spin[0], spin[1], spin[2]),
        };
    }

    /// Make it move as it did (`PhysicsWorld.putMotion`).
    pub fn putMotion(self: *JoltWorld, entity: Entity, motion: types.Motion) void {
        const now = self.motionOf(entity) orelse return;
        const moved = @reduce(.Or, now.position != motion.position) or @reduce(.Or, now.rotation != motion.rotation);
        if (self.characters.getPtr(entity)) |character| {
            if (moved) self.moveCharacterBody(character, motion.position);
            character.desired = motion.desired;
            character.pending_vertical = motion.pending_vertical;
            character.frame = motion.frame;
            return;
        }
        const record = self.bodies.getPtr(entity) orelse return;
        if (moved) {
            const body_interface = self.system.getBodyInterfaceMut();
            body_interface.setPosition(record.id, .{ motion.position[0], motion.position[1], motion.position[2] }, .activate);
            body_interface.setRotation(record.id, .{ motion.rotation[0], motion.rotation[1], motion.rotation[2], motion.rotation[3] }, .activate);
            self.broad_phase_ready = false;
        }
        if (record.motion != .dynamic) return;
        self.setSpeed(entity, record, .speed, motion.velocity);
        self.setSpeed(entity, record, .spin, motion.spin);
    }

    /// Set linear velocity in m/s. False when the entity has no dynamic body.
    pub fn setVelocity(self: *JoltWorld, entity: Entity, velocity: math.Vec) bool {
        if (self.characters.getPtr(entity)) |character| {
            // The horizontal part is what `move` sets and the vertical part what
            // `jump` sets, so setting the whole velocity is both at once —
            // relative to what it stands on, like both of them.
            character.desired = math.vec3(velocity[0], 0, velocity[2]);
            character.pending_vertical = velocity[1];
            return true;
        }
        if (jolt_skeletons.isLimp(self, entity)) {
            jolt_skeletons.setSpeed(self, entity, velocity);
            return true;
        }
        const record = self.dynamicRecord(entity) orelse return false;
        self.system.getBodyInterfaceMut().activate(record.id);
        self.setSpeed(entity, record, .speed, velocity);
        return true;
    }

    /// Add to a linear velocity, m/s; a character keeps its `move` and its
    /// `jump` (`PhysicsWorld.addVelocity`).
    pub fn addVelocity(self: *JoltWorld, entity: Entity, change: math.Vec) bool {
        if (self.characters.getPtr(entity)) |record| {
            record.desired += math.vec3(change[0], 0, change[2]);
            if (record.pending_vertical) |*speed| {
                speed.* += change[1];
            } else {
                const now = record.character.getLinearVelocity();
                record.character.setLinearVelocity(.{ now[0], now[1] + change[1], now[2] });
            }
            return true;
        }
        const record = self.dynamicRecord(entity) orelse return false;
        const now = record.body.getLinearVelocity();
        self.system.getBodyInterfaceMut().activate(record.id);
        self.setSpeed(entity, record, .speed, math.vec3(now[0], now[1], now[2]) + change);
        return true;
    }

    /// Move a dynamic body or character by `delta`, keeping rotation and velocity
    /// (`PhysicsWorld.shiftBody`). False without a moving body or character.
    pub fn shiftBody(self: *JoltWorld, entity: Entity, delta: math.Vec) bool {
        if (self.characters.getPtr(entity)) |character| {
            const at = character.character.getPosition();
            const moved = math.vec3(
                @as(f32, @floatCast(at[0])) + delta[0],
                @as(f32, @floatCast(at[1])) + delta[1],
                @as(f32, @floatCast(at[2])) + delta[2],
            );
            self.moveCharacterBody(character, moved);
            return true;
        }
        if (jolt_skeletons.isLimp(self, entity)) {
            jolt_skeletons.shift(self, entity, delta);
            return true;
        }
        const record = self.dynamicRecord(entity) orelse return false;
        const body_interface = self.system.getBodyInterfaceMut();
        const at = body_interface.getPosition(record.id);
        const x: f32 = @floatCast(at[0]);
        const y: f32 = @floatCast(at[1]);
        const z: f32 = @floatCast(at[2]);
        body_interface.setPosition(record.id, .{ x + delta[0], y + delta[1], z + delta[2] }, .activate);
        self.broad_phase_ready = false;
        return true;
    }

    /// Linear velocity in m/s, or null when the entity has no dynamic body.
    pub fn getVelocity(self: *JoltWorld, entity: Entity) ?math.Vec {
        if (self.characters.getPtr(entity)) |character| {
            const velocity = character.character.getLinearVelocity();
            return math.vec3(velocity[0], velocity[1], velocity[2]);
        }
        if (jolt_skeletons.speedOf(self, entity)) |speed| return speed;
        const record = self.dynamicRecord(entity) orelse return null;
        const velocity = record.body.getLinearVelocity();
        return math.vec3(velocity[0], velocity[1], velocity[2]);
    }

    pub fn dynamicRecord(self: *JoltWorld, entity: Entity) ?*BodyRecord {
        const record = self.bodies.getPtr(entity) orelse return null;
        return if (record.motion == .dynamic) record else null;
    }

    /// Cast a ray and return the closest solid hit (skips triggers by default).
    pub fn raycast(
        self: *JoltWorld,
        origin: math.Vec,
        direction: math.Vec,
        max_distance: f32,
    ) ?RaycastHit {
        return self.raycastFiltered(origin, direction, max_distance, .{});
    }

    const QueryContext = struct {
        world: *const JoltWorld,
        filter: types.QueryFilter,
        /// Whether a part of a character that fell counts.
        parts: bool = true,
        /// A ray or a sphere's sweep: it meets the parts of a character that
        /// has them, in place of its capsule (`jolt_part_queries.zig`).
        precise: bool = false,

        fn accept(ctx: ?*anyopaque, body_id: u32, object_layer: u16, is_sensor: bool) callconv(.c) bool {
            const self: *const QueryContext = @ptrCast(@alignCast(ctx orelse return true));
            const kind = ObjectLayer.kindOf(object_layer);
            const is_character = kind == ObjectLayer.character;
            if (kind == ObjectLayer.part and !self.parts) return false;
            if (kind > ObjectLayer.part) return false;
            if (self.precise and part_queries.covers(self.world, body_id)) return false;
            if (is_character) {
                if (!self.filter.include_characters) return false;
            } else if (is_sensor) {
                if (!self.filter.include_triggers) return false;
            }
            if (self.filter.walls_only) {
                const reference = self.world.body_to_entity.get(body_id) orelse return false;
                if (is_character or reference.body.getMotionType() == .dynamic) return false;
            }
            const user_layer = ObjectLayer.userOf(object_layer);
            if ((self.filter.layer_mask & (@as(u32, 1) << @intCast(user_layer))) == 0) return false;
            if (self.world.isPiece(body_id)) return false;
            if (self.filter.ignore.len != 0) {
                if (self.world.body_to_entity.get(body_id)) |reference| {
                    for (self.filter.ignore) |skipped| {
                        if (reference.entity == skipped) return false;
                        if (reference.part != types.no_part and reference.owner == skipped) return false;
                    }
                }
            }
            return true;
        }
    };

    const QueryBodyFilter = extern struct {
        filter: zphy.BodyFilter = .init(@This()),
        ctx: *const QueryContext,

        pub fn shouldCollide(_: *const zphy.BodyFilter, _: *const zphy.BodyId) callconv(.c) bool {
            return true;
        }

        pub fn shouldCollideLocked(filter: *const zphy.BodyFilter, body: *const zphy.Body) callconv(.c) bool {
            const self: *const QueryBodyFilter = @alignCast(@fieldParentPtr("filter", filter));
            return QueryContext.accept(@constCast(self.ctx), @backingInt(body.getId()), body.getObjectLayer(), body.isSensor());
        }
    };

    /// Cast a ray with explicit layer/trigger/character/ignore filtering.
    pub fn raycastFiltered(
        self: *JoltWorld,
        origin: math.Vec,
        direction: math.Vec,
        max_distance: f32,
        filter: types.QueryFilter,
    ) ?RaycastHit {
        const query_ctx = QueryContext{ .world = self, .filter = filter, .precise = true };
        var body_filter = QueryBodyFilter{ .ctx = &query_ctx };
        const of_bodies = self.castRayFiltered(origin, direction, max_distance, .{ .body_filter = &body_filter.filter });
        const hit = part_queries.nearer(self, of_bodies, origin, direction, max_distance, 0, filter);
        if (!seesGround(filter)) return hit;
        var question: Question = .of(.ray, .ray(origin, direction, max_distance, 0), max_distance, filter);
        return self.askGround(&question, hit);
    }

    /// `raycastFiltered` through every character, whether it stands or lies:
    /// what the ground beside a body is asked with.
    pub fn raycastPast(self: *JoltWorld, origin: math.Vec, direction: math.Vec, max_distance: f32, filter: types.QueryFilter) ?RaycastHit {
        const query_ctx = QueryContext{ .world = self, .filter = filter, .parts = false };
        var body_filter = QueryBodyFilter{ .ctx = &query_ctx };
        const hit = self.castRayFiltered(origin, direction, max_distance, .{ .body_filter = &body_filter.filter });
        if (!seesGround(filter)) return hit;
        var question: Question = .of(.ray, .ray(origin, direction, max_distance, 0), max_distance, filter);
        return self.askGround(&question, hit);
    }

    /// Whether anything but a character is in a level box.
    pub fn boxMeets(self: *JoltWorld, center: math.Vec, half_extents: math.Vec, filter: types.QueryFilter) bool {
        var raw_ids: [1]u32 = undefined;
        var query_ctx = QueryContext{ .world = self, .filter = filter, .parts = false };
        const center3 = [3]f32{ center[0], center[1], center[2] };
        const half3 = [3]f32{ half_extents[0], half_extents[1], half_extents[2] };
        const level = [4]f32{ 0, 0, 0, 1 };
        if (jolt_glue.JPC_ZG_Query_OverlapBox(@ptrCast(self.system), &center3, &half3, &level, QueryContext.accept, &query_ctx, &raw_ids, raw_ids.len) > 0) return true;
        var ground: [1]Entity = undefined;
        const around = types.Sweep.around(center, lengthOf(half_extents) + 0.002);
        return self.withGround(around, .{ .half = half3, .turn = level }, filter, 0, &ground) > 0;
    }

    /// Cast a ray and collect up to `out.len` hits sorted closest-first.
    pub fn raycastAll(
        self: *JoltWorld,
        origin: math.Vec,
        direction: math.Vec,
        max_distance: f32,
        filter: types.QueryFilter,
        out: []RaycastHit,
    ) usize {
        if (out.len == 0) return 0;
        // The glue answers the closest 64 (body id breaks a tie); the hits are
        // then put in `closerHit` order, as Box2D's are, before the cap.
        var raw_hits: [Question.Hits.most]jolt_glue.QueryHit = undefined;
        var query_ctx = QueryContext{ .world = self, .filter = filter, .precise = true };
        const origin3 = [3]f32{ origin[0], origin[1], origin[2] };
        const dir3 = [3]f32{ direction[0], direction[1], direction[2] };
        const found = jolt_glue.JPC_ZG_Query_RaycastAll(
            @ptrCast(self.system),
            &origin3,
            &dir3,
            max_distance,
            QueryContext.accept,
            &query_ctx,
            &raw_hits,
            raw_hits.len,
        );
        var hits: Question.Hits = .{};
        for (raw_hits[0..found]) |hit| {
            const reference = self.body_to_entity.get(hit.body_id) orelse continue;
            hits.add(.{
                .entity = reference.entity,
                .point = math.vec3(hit.point[0], hit.point[1], hit.point[2]),
                .normal = math.vec3(hit.normal[0], hit.normal[1], hit.normal[2]),
                .distance = hit.distance,
                .part = reference.part,
                .owner = reference.owner,
            });
        }
        var parts: [part_queries.most_hits]RaycastHit = undefined;
        for (parts[0..part_queries.all(self, origin, direction, max_distance, filter, &parts)]) |met| hits.add(met);
        if (seesGround(filter)) {
            var question: Question = .of(.{ .rays = &hits }, .ray(origin, direction, max_distance, 0), max_distance, filter);
            if (hits.count == hits.items.len) question.left = hits.items[hits.count - 1].distance / max_distance;
            _ = self.askGround(&question, null);
        }
        const kept = @min(part_queries.onePerBody(hits.items[0..hits.count]), out.len);
        @memcpy(out[0..kept], hits.items[0..kept]);
        return kept;
    }

    /// Sweep a sphere of `radius` along `direction` up to `max_distance`.
    pub fn sphereCast(
        self: *JoltWorld,
        origin: math.Vec,
        radius: f32,
        direction: math.Vec,
        max_distance: f32,
        filter: types.QueryFilter,
    ) ?RaycastHit {
        var query_ctx = QueryContext{ .world = self, .filter = filter, .precise = true };
        const origin3 = [3]f32{ origin[0], origin[1], origin[2] };
        const dir3 = [3]f32{ direction[0], direction[1], direction[2] };
        var hit = jolt_glue.QueryHit{};
        var left: f32 = Question.whole_way;
        var nearest: ?RaycastHit = null;
        if (jolt_glue.JPC_ZG_Query_SphereCast(
            @ptrCast(self.system),
            &origin3,
            radius,
            &dir3,
            max_distance,
            QueryContext.accept,
            &query_ctx,
            &hit,
            &left,
        )) {
            const reference = self.body_to_entity.get(hit.body_id) orelse return null;
            nearest = .{
                .entity = reference.entity,
                .point = math.vec3(hit.point[0], hit.point[1], hit.point[2]),
                .normal = math.vec3(hit.normal[0], hit.normal[1], hit.normal[2]),
                .distance = hit.distance,
                .part = reference.part,
                .owner = reference.owner,
            };
        }
        const of_bodies = nearest;
        nearest = part_queries.nearer(self, nearest, origin, direction, max_distance, radius, filter);
        if (!seesGround(filter)) return nearest;
        if (nearest) |found| if (of_bodies == null or found.distance < of_bodies.?.distance) {
            left = @min(left, found.distance / max_distance);
        };
        var question: Question = .of(.ball, .ray(origin, direction, max_distance, radius), max_distance, filter);
        question.left = left;
        return self.askGround(&question, nearest);
    }

    /// Collect all unique entities overlapping a sphere at `center` with `radius`, sorted by entity id.
    pub fn overlapSphere(
        self: *JoltWorld,
        center: math.Vec,
        radius: f32,
        filter: types.QueryFilter,
        out: []Entity,
    ) usize {
        if (out.len == 0) return 0;
        var raw_ids: [max_bodies]u32 = undefined;
        var query_ctx = QueryContext{ .world = self, .filter = filter };
        const center3 = [3]f32{ center[0], center[1], center[2] };
        const found = jolt_glue.JPC_ZG_Query_OverlapSphere(
            @ptrCast(self.system),
            &center3,
            radius,
            QueryContext.accept,
            &query_ctx,
            &raw_ids,
            raw_ids.len,
        );
        return self.withGround(.around(center, radius), null, filter, self.resolveUniqueEntities(raw_ids[0..found], filter.finds_all, out), out);
    }

    /// Collect all unique entities overlapping an oriented box, sorted by entity id.
    pub fn overlapBox(
        self: *JoltWorld,
        center: math.Vec,
        half_extents: math.Vec,
        rotation: math.Quat,
        filter: types.QueryFilter,
        out: []Entity,
    ) usize {
        if (out.len == 0) return 0;
        var raw_ids: [max_bodies]u32 = undefined;
        var query_ctx = QueryContext{ .world = self, .filter = filter };
        const center3 = [3]f32{ center[0], center[1], center[2] };
        const half3 = [3]f32{ half_extents[0], half_extents[1], half_extents[2] };
        const rot4 = [4]f32{ rotation[0], rotation[1], rotation[2], rotation[3] };
        const found = jolt_glue.JPC_ZG_Query_OverlapBox(
            @ptrCast(self.system),
            &center3,
            &half3,
            &rot4,
            QueryContext.accept,
            &query_ctx,
            &raw_ids,
            raw_ids.len,
        );
        // However it is turned, the box is inside this sphere; a side has at least a
        // millimetre.
        const around = types.Sweep.around(center, lengthOf(half_extents) + 0.002);
        return self.withGround(around, .{ .half = half3, .turn = rot4 }, filter, self.resolveUniqueEntities(raw_ids[0..found], filter.finds_all, out), out);
    }

    /// The `count` entities found in a region, with those whose ground reaches into it.
    fn withGround(self: *JoltWorld, sweep: types.Sweep, box: ?ground_question.TurnedBox, filter: types.QueryFilter, count: usize, out: []Entity) usize {
        if (self.ground_hook == null or !seesGround(filter)) return count;
        var region = Question.Region{ .box = box, .found = out, .count = count };
        var question: Question = .of(.{ .region = &region }, sweep, 0, filter);
        _ = self.askGround(&question, null);
        std.mem.sort(Entity, out[0..region.count], {}, std.sort.asc(Entity));
        return region.count;
    }

    /// How many bodies one overlap considered in 1.0.
    const old_overlap_bodies = 256;

    /// Whose the bodies `raw_ids` are, each once: the lowest entities when
    /// there are more than `out` holds. An overlap takes every body there may
    /// be, since one who lies is sixteen of them. In a game of 1.0 it stops after
    /// `old_overlap_bodies` (`QueryFilter.finds_all`); the parts of one who lies,
    /// which 1.0 did not have, don't count.
    fn resolveUniqueEntities(self: *const JoltWorld, raw_ids: []const u32, finds_all: bool, out: []Entity) usize {
        var written: usize = 0;
        var looked_at: usize = 0;
        for (raw_ids) |body_id| {
            const reference = self.body_to_entity.get(body_id);
            const is_part = if (reference) |known| known.part != types.no_part else false;
            if (!finds_all and !is_part) {
                if (looked_at == old_overlap_bodies) continue;
                looked_at += 1;
            }
            written = keepLowest(out, written, (reference orelse continue).entity);
        }
        std.mem.sort(Entity, out[0..written], {}, std.sort.asc(Entity));
        return written;
    }

    /// **Is anything solid on the line from `from` to `to`** — other than
    /// `first` and `second` and any sensor (docs/AUDIO.md → "Occlusion"): the
    /// one question occlusion asks. A hit within 5 cm of `to` does not count,
    /// so a sound resting on a floor is not blocked by it.
    pub fn lineBlocked(self: *JoltWorld, from: math.Vec, to: math.Vec, first: Entity, second: Entity) bool {
        const delta = to - from;
        const length = @sqrt(delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2]);
        if (length < line_tolerance) return false;
        var filter = LineOfSightFilter{ .world = self, .first = first, .second = second };
        const hit = self.castRayFiltered(from, delta, length, .{ .body_filter = &filter.filter });
        if (hit) |nearest| if (nearest.distance < length - line_tolerance) return true;
        var question: Question = .of(.ray, .ray(from, delta, length, 0), length, .{ .ignore = &.{ first, second } });
        // What grows shuts out no sound.
        question.growth = null;
        const nearest = self.askGround(&question, hit) orelse return false;
        return nearest.distance < length - line_tolerance;
    }

    /// How close to either end of a line of sight a hit may be and not count.
    const line_tolerance: f32 = 0.05;

    /// The first static, solid body on the line from `from` to `to` that
    /// `options` lets stop it, as the share of the way (`PhysicsWorld.castStatic`).
    pub fn castStatic(self: *JoltWorld, from: math.Vec, to: math.Vec, options: types.StaticCast) ?f32 {
        const delta = to - from;
        const length = @sqrt(delta[0] * delta[0] + delta[1] * delta[1] + delta[2] * delta[2]);
        if (!(length > 1e-6)) return null;
        var filter = StaticSightFilter{ .world = self, .ignore_ptr = options.ignore.ptr, .ignore_len = options.ignore.len, .min_width = options.min_width };
        const hit = self.castRayFiltered(from, delta, length, .{ .body_filter = &filter.filter });
        var question: Question = .of(.ray, .ray(from, delta, length, 0), length, .{ .ignore = options.ignore });
        // What grows is one body for many things: a trunk is looked past, the rock
        // beside it is not.
        question.growth = @max(options.min_width, 0);
        const nearest = self.askGround(&question, hit) orelse return null;
        return std.math.clamp(nearest.distance / length, 0, 1);
    }

    /// `raycast` that never hits a character (or a character's probe) or a trigger.
    pub fn raycastWorld(
        self: *JoltWorld,
        origin: math.Vec,
        direction: math.Vec,
        max_distance: f32,
    ) ?RaycastHit {
        return self.raycastFiltered(origin, direction, max_distance, .{
            .include_characters = false,
            .include_triggers = false,
        });
    }

    fn castRayFiltered(
        self: *JoltWorld,
        origin: math.Vec,
        direction: math.Vec,
        max_distance: f32,
        args: zphy.NarrowPhaseQuery.CastRayArgs,
    ) ?RaycastHit {
        const length = @sqrt(direction[0] * direction[0] +
            direction[1] * direction[1] +
            direction[2] * direction[2]);
        if (length < 1e-6 or max_distance <= 0) return null;
        const scale = max_distance / length;
        const ray = zphy.RRayCast{
            .origin = .{ origin[0], origin[1], origin[2], 1 },
            .direction = .{
                direction[0] * scale,
                direction[1] * scale,
                direction[2] * scale,
                0,
            },
        };
        const result = self.system.getNarrowPhaseQuery().castRay(ray, args);
        if (!result.has_hit) return null;
        const reference = self.body_to_entity.get(@backingInt(result.hit.body_id)) orelse return null;
        const point = math.vec3(
            @as(f32, @floatCast(ray.origin[0])) + ray.direction[0] * result.hit.fraction,
            @as(f32, @floatCast(ray.origin[1])) + ray.direction[1] * result.hit.fraction,
            @as(f32, @floatCast(ray.origin[2])) + ray.direction[2] * result.hit.fraction,
        );
        const normal = reference.body.getWorldSpaceSurfaceNormal(
            result.hit.sub_shape_id,
            .{ point[0], point[1], point[2] },
        );
        return .{
            .entity = reference.entity,
            .point = point,
            .normal = math.vec3(normal[0], normal[1], normal[2]),
            .distance = max_distance * result.hit.fraction,
            .part = reference.part,
            .owner = reference.owner,
        };
    }

    // ─── State (docs/PHYSICS.md → "Saving and restoring the simulation") ─

    pub const StateError = state_mod.Error || error{OutOfMemory};

    /// **The whole simulation as bytes**, for a rollback or a state sync:
    /// Jolt's own `SaveState` (every body, the contact cache, every
    /// constraint's impulses, the step's warm-start ratio) plus what this
    /// file keeps beside it — each character's controller and requests, each
    /// joint's value and whether it snapped, the pairs touching — and, first,
    /// the body set (entity → Jolt id, sorted, and the ids of the ground's
    /// chunks) that a restore must find unchanged. A save and a restore later
    /// step to the same floats the original run did (`gate26a_tests.zig`).
    pub fn saveState(self: *JoltWorld, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var out = try state_mod.Writer.init(allocator, .three_d);
        errdefer out.deinit();
        const scratch = self.allocator;

        const bodies = try state_mod.sortedKeys(BodyRecord, scratch, &self.bodies);
        defer scratch.free(bodies);
        try out.word(@intCast(bodies.len));
        for (bodies) |entity| {
            const record = self.bodies.getPtr(entity).?;
            try out.word(entity);
            try out.word(@backingInt(record.id));
        }

        const grounds = try scratch.alloc(u32, self.static_meshes.count());
        defer scratch.free(grounds);
        var ground_records = self.static_meshes.valueIterator();
        for (grounds) |*id| id.* = @backingInt(ground_records.next().?.id);
        std.mem.sort(u32, grounds, {}, std.sort.asc(u32));
        try out.word(@intCast(grounds.len));
        for (grounds) |id| try out.word(id);

        const characters = try state_mod.sortedKeys(CharacterRecord, scratch, &self.characters);
        defer scratch.free(characters);
        try out.word(@intCast(characters.len));
        for (characters) |entity| {
            const record = self.characters.getPtr(entity).?;
            try out.word(entity);
            try out.word(@backingInt(record.probe_id));
            try out.vec3(record.desired);
            try out.boolean(record.pending_vertical != null);
            try out.float(record.pending_vertical orelse 0);
            try out.boolean(record.grounded);
            try out.word(record.ground_entity);
            try out.vec3(record.ground_normal);
            try out.boolean(record.wall_touching);
            try out.word(record.wall_entity);
            try out.vec3(record.wall_normal);
            try out.vec3(record.last_written);
            try out.vec3(record.frame);
            try out.float(record.stature);
            const size = jolt_glue.JPC_ZG_Character_SaveState(@ptrCast(record.character), null, 0);
            const blob = try scratch.alloc(u8, size);
            defer scratch.free(blob);
            _ = jolt_glue.JPC_ZG_Character_SaveState(@ptrCast(record.character), blob.ptr, size);
            try out.blob(blob);
        }

        const joints = try state_mod.sortedKeys(jolt_joints.Record, scratch, &self.joints);
        defer scratch.free(joints);
        try out.word(@intCast(joints.len));
        for (joints) |entity| {
            const record = self.joints.getPtr(entity).?;
            try out.word(entity);
            try out.boolean(record.constraint != null);
            try out.boolean(record.broken);
            try out.float(record.value);
        }

        const vehicles = try state_mod.sortedKeys(jolt_vehicles.Record, scratch, &self.vehicles);
        defer scratch.free(vehicles);
        try out.word(@intCast(vehicles.len));
        for (vehicles) |entity| {
            const record = self.vehicles.getPtr(entity).?;
            try out.word(entity);
            try out.float(record.committed);
        }

        const pairs = try scratch.alloc(u64, self.touching.pairs.count());
        defer scratch.free(pairs);
        var pair_index: usize = 0;
        var pair_keys = self.touching.pairs.keyIterator();
        while (pair_keys.next()) |key| : (pair_index += 1) pairs[pair_index] = key.*;
        std.mem.sort(u64, pairs, {}, std.sort.asc(u64));
        try out.word(@intCast(pairs.len));
        for (pairs) |pair| try out.long(pair);
        try skeleton_state.save(self, &out);

        const size = jolt_glue.JPC_ZG_System_SaveState(@ptrCast(self.system), null, 0);
        const blob = try scratch.alloc(u8, size);
        defer scratch.free(blob);
        _ = jolt_glue.JPC_ZG_System_SaveState(@ptrCast(self.system), blob.ptr, size);
        try out.blob(blob);
        return out.finish();
    }

    /// Put the simulation back to `bytes`. `StateMismatch` when they were
    /// saved from another body set (a body, a chunk of the ground or a joint
    /// came or went since, or a joint snapped) or the other engine,
    /// `StateCorrupt` when they
    /// are not a state at all — and either way nothing has been touched:
    /// every check runs before the first write.
    pub fn restoreState(self: *JoltWorld, bytes: []const u8) StateError!void {
        // Pass one: is this ours?
        var check = try state_mod.Reader.init(bytes, .three_d);
        const body_count = try check.word();
        if (body_count != self.bodies.count()) return error.StateMismatch;
        for (0..body_count) |_| {
            const entity = try check.word();
            const id = try check.word();
            const record = self.bodies.getPtr(entity) orelse return error.StateMismatch;
            if (@as(u32, @backingInt(record.id)) != id) return error.StateMismatch;
        }
        const ground_count = try check.word();
        if (ground_count != self.static_meshes.count()) return error.StateMismatch;
        for (0..ground_count) |_| {
            if (!self.body_to_entity.contains(try check.word())) return error.StateMismatch;
        }
        const character_count = try check.word();
        if (character_count != self.characters.count()) return error.StateMismatch;
        for (0..character_count) |_| {
            const entity = try check.word();
            const probe = try check.word();
            const record = self.characters.getPtr(entity) orelse return error.StateMismatch;
            if (@as(u32, @backingInt(record.probe_id)) != probe) return error.StateMismatch;
            _ = try check.vec3();
            _ = try check.boolean();
            _ = try check.float();
            _ = try check.boolean();
            _ = try check.word();
            _ = try check.vec3();
            _ = try check.boolean();
            _ = try check.word();
            _ = try check.vec3();
            _ = try check.vec3();
            _ = try check.vec3();
            _ = try check.float();
            _ = try check.blob();
        }
        const joint_count = try check.word();
        if (joint_count != self.joints.count()) return error.StateMismatch;
        for (0..joint_count) |_| {
            const entity = try check.word();
            const has_constraint = try check.boolean();
            const record = self.joints.getPtr(entity) orelse return error.StateMismatch;
            if (has_constraint != (record.constraint != null)) return error.StateMismatch;
            _ = try check.boolean();
            _ = try check.float();
        }
        const vehicle_count = try check.word();
        if (vehicle_count != self.vehicles.count()) return error.StateMismatch;
        for (0..vehicle_count) |_| {
            if (!self.vehicles.contains(try check.word())) return error.StateMismatch;
            _ = try check.float();
        }
        const pair_count = try check.word();
        for (0..pair_count) |_| _ = try check.long();
        try skeleton_state.restore(self, &check, false);
        _ = try check.blob();
        try check.finish();

        // Pass two: apply.
        var in = try state_mod.Reader.init(bytes, .three_d);
        _ = try in.word();
        for (0..body_count) |_| {
            _ = try in.word();
            _ = try in.word();
        }
        _ = try in.word();
        for (0..ground_count) |_| _ = try in.word();
        _ = try in.word();
        for (0..character_count) |_| {
            const entity = try in.word();
            _ = try in.word();
            const record = self.characters.getPtr(entity).?;
            record.desired = try in.vec3();
            const has_pending = try in.boolean();
            const pending = try in.float();
            record.pending_vertical = if (has_pending) pending else null;
            record.grounded = try in.boolean();
            record.ground_entity = try in.word();
            record.ground_normal = try in.vec3();
            record.wall_touching = try in.boolean();
            record.wall_entity = try in.word();
            record.wall_normal = try in.vec3();
            record.last_written = try in.vec3();
            record.frame = try in.vec3();
            // The capsule first: the probe's state below is written for it.
            const stature = try in.float();
            if (stature != record.stature) self.setStature(record, stature);
            record.settle = 0;
            record.turn = 0;
            const blob = try in.blob();
            if (!jolt_glue.JPC_ZG_Character_RestoreState(@ptrCast(record.character), blob.ptr, @intCast(blob.len))) return error.StateCorrupt;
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
        }
        self.touching.clear();
        _ = try in.word();
        for (0..pair_count) |_| {
            const pair = try in.long();
            const low: Entity = @truncate(pair & 0xFFFF_FFFF);
            const high: Entity = @truncate(pair >> 32);
            self.touching.add(self.allocator, low, high);
        }
        try skeleton_state.restore(self, &in, true);
        const blob = try in.blob();
        if (!jolt_glue.JPC_ZG_System_RestoreState(@ptrCast(self.system), blob.ptr, @intCast(blob.len))) return error.StateMismatch;
        self.collisions.clearRetainingCapacity();
        self.contact_point_count = 0;
    }
};

// ─── Shapes ─────────────────────────────────────────────────────────────────

/// Build the Jolt shape a `Collider` describes, scaled by `scale` when the
/// collider asked for it. The caller owns one reference and releases it when the
/// body goes away.
///
/// `meshes` is the world's glTF cache; a `mesh` or `convex` collider whose file
/// cannot be had warns once and comes back as a box, because a level with one
/// bad asset should still be playable.
/// **The shapes built from glTF geometry, kept.** A convex hull or a mesh BVH
/// of a few thousand triangles costs tens of milliseconds, and Sunset Isles
/// built one per island instance, again on every level load, Retry and Stop:
/// 1.2–2.3 s frames. Jolt's `ShapeSettings` keeps the shape it made
/// (`mCachedResult`), so holding the settings per (kind, file) makes every
/// later body — and a `ScaledShape` wrapped round it — reuse that one shape.
///
/// Kept across `reset` for the reason `meshes` is (the same bytes either way;
/// a shape is immutable and body ids do not depend on it); dropped by
/// `invalidate` when the file or its import sidecar changes.
pub const BuiltShapes = struct {
    /// `"c:" ++ spec` (convex) or `"m:" ++ spec` (mesh) → one held reference.
    entries: std.StringHashMapUnmanaged(*zphy.ShapeSettings) = .empty,
    /// How many were built from geometry (the test seam).
    builds: u64 = 0,
    /// Set in a world that can go back: keeps the shapes for the bodies that
    /// may come back to them.
    hold: ?*Hold = null,

    fn deinit(self: *BuiltShapes, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.entries.deinit(allocator);
    }

    /// Forget every shape: what `invalidate` falls back to when it cannot
    /// tell which ones the file built. A shape built again costs a moment; a
    /// stale one would keep the old collider for as long as the editor runs.
    fn clear(self: *BuiltShapes, allocator: std.mem.Allocator) void {
        var entries = self.entries.iterator();
        while (entries.next()) |entry| {
            self.letGo(entry.value_ptr.*);
            allocator.free(entry.key_ptr.*);
        }
        self.entries.clearRetainingCapacity();
    }

    fn letGo(self: *BuiltShapes, settings: *zphy.ShapeSettings) void {
        if (self.hold) |hold| hold.retire(settings) else settings.release();
    }

    /// From here on `hold`, which has room for them, keeps the shapes, those
    /// built so far too.
    pub fn holdWith(self: *BuiltShapes, hold: *Hold) void {
        self.hold = hold;
        var settings = self.entries.valueIterator();
        while (settings.next()) |each| keepShapeOf(hold, each.*) catch unreachable;
    }

    /// Settings make their shape once and keep it: this has them do it now,
    /// outside the block.
    fn keepShapeOf(hold: *Hold, settings: *zphy.ShapeSettings) error{OutOfMemory}!void {
        const outside = Outside.enter(hold);
        defer outside.leave();
        // One Jolt refuses gives no body either (`createBody` says so).
        const shape = settings.createShape() catch return;
        try hold.keep(shape, .settings);
        shape.release();
    }

    /// Forget every shape built from the file `path` names (any `#Node` of
    /// it, either kind); a sidecar path drops the file it describes. A path
    /// that does not normalize, or no memory for the list, forgets them all.
    pub fn invalidate(self: *BuiltShapes, allocator: std.mem.Allocator, path: []const u8) void {
        const import_settings = @import("../assets/import_settings.zig");
        const asset_path = @import("../assets/asset_path.zig");
        const described = import_settings.assetOfSidecar(path) orelse path;
        var target_buffer: [asset_path.max_path_len]u8 = undefined;
        const target = asset_path.normalize(&target_buffer, described) orelse return self.clear(allocator);
        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(allocator);
        var keys = self.entries.keyIterator();
        while (keys.next()) |key| {
            var buffer: [asset_path.max_path_len]u8 = undefined;
            const file = asset_path.normalize(&buffer, asset_path.parseRef(key.*[2..]).path) orelse continue;
            if (!std.mem.eql(u8, file, target)) continue;
            doomed.append(allocator, key.*) catch return self.clear(allocator);
        }
        for (doomed.items) |key| {
            const removed = self.entries.fetchRemove(key) orelse continue;
            self.letGo(removed.value);
            allocator.free(removed.key);
        }
    }
};

/// A stretch of work whose Jolt memory comes from the ordinary heap in a world
/// that has everything else in a block: what `Hold` keeps.
const Outside = struct {
    block: ?*const zphy.MemoryBlock,

    fn enter(hold: ?*Hold) Outside {
        const self = Outside{ .block = zphy.memory_block };
        if (hold != null) zphy.memory_block = null;
        return self;
    }

    fn leave(self: Outside) void {
        zphy.memory_block = self.block;
    }
};

fn makeShapeScaled(meshes: *mesh_shapes.Cache, built: *BuiltShapes, collider: Collider, scale: [3]f32, thin_boxes: bool) !*zphy.Shape {
    const settings = try makeSettings(meshes, built, collider, thin_boxes);
    defer settings.release();
    const uniform = @abs(scale[0] - 1) < shape_scale_epsilon and
        @abs(scale[1] - 1) < shape_scale_epsilon and
        @abs(scale[2] - 1) < shape_scale_epsilon;
    if (uniform) return settings.createShape();
    // Jolt scales a SHAPE, never a body, so `Transform.scale` becomes a wrapper
    // around whatever shape the collider described.
    const scaled = try zphy.DecoratedShapeSettings.createScaled(settings, scale);
    defer scaled.asShapeSettings().release();
    return scaled.asShapeSettings().createShape();
}

/// A box of these half extents. The caller owns one reference.
///
/// ⚠ Jolt rounds a box by 5 cm and refuses one that is thinner than that to a
/// side: no body, and all falls through the door or the table top it was. So a
/// thin one is rounded by as much as it is thick, and every other as ever: a
/// recorded game stands on that. `thin_boxes` off leaves a thin one refused, as
/// in 1.0 (`thin_boxes_are_solid` in `project/behaviour.zig`).
pub fn boxSettings(half: [3]f32, thin_boxes: bool) !*zphy.BoxShapeSettings {
    const kept = [3]f32{ @max(half[0], min_extent), @max(half[1], min_extent), @max(half[2], min_extent) };
    const settings = try zphy.BoxShapeSettings.create(kept);
    const thinnest = @min(kept[0], kept[1], kept[2]);
    if (thin_boxes and thinnest < settings.getConvexRadius()) settings.setConvexRadius(thinnest);
    return settings;
}

/// The settings object for one collider. The caller owns one reference.
fn makeSettings(meshes: *mesh_shapes.Cache, built: *BuiltShapes, collider: Collider, thin_boxes: bool) !*zphy.ShapeSettings {
    switch (collider.shape) {
        .box => return (try boxSettings(.{ collider.size[0], collider.size[1], collider.size[2] }, thin_boxes)).asShapeSettings(),
        .sphere => {
            const settings = try zphy.SphereShapeSettings.create(@max(collider.radius, min_extent));
            return settings.asShapeSettings();
        },
        .capsule => {
            // Jolt takes the half-height of the cylindrical section, so the two
            // hemispherical caps come out of the total height asked for.
            const radius = @max(collider.radius, min_extent);
            const half_height = @max((collider.height - 2 * radius) * 0.5, min_extent);
            const settings = try zphy.CapsuleShapeSettings.create(half_height, radius);
            return settings.asShapeSettings();
        },
        .plane => {
            const settings = try zphy.BoxShapeSettings.create(.{
                JoltWorld.plane_half_extent,
                JoltWorld.plane_half_thickness,
                JoltWorld.plane_half_extent,
            });
            return settings.asShapeSettings();
        },
        .mesh, .convex => {
            // A file that cannot be had is one warning and a box, so a level
            // with one bad asset is still playable and still solid.
            const geometry = meshes.get(collider.getMesh()) orelse return makeSettings(meshes, built, boxFallback(collider), thin_boxes);
            var key_buffer: [2 + 256]u8 = undefined;
            const spec = collider.getMesh();
            const key: ?[]const u8 = if (spec.len + 2 <= key_buffer.len) blk: {
                key_buffer[0] = if (collider.shape == .convex) 'c' else 'm';
                key_buffer[1] = ':';
                @memcpy(key_buffer[2..][0..spec.len], spec);
                break :blk key_buffer[0 .. spec.len + 2];
            } else null;
            if (key) |lookup| {
                if (built.entries.get(lookup)) |held| {
                    held.addRef();
                    return held;
                }
            }
            const made = made: {
                const outside = Outside.enter(built.hold);
                defer outside.leave();
                break :made try buildGeometrySettings(geometry, collider.shape);
            };
            built.builds += 1;
            if (built.hold) |hold| BuiltShapes.keepShapeOf(hold, made) catch |err| {
                made.release();
                return err;
            };
            // Keep one reference in the cache (best effort: out of memory
            // only costs the next body a rebuild) and hand the caller its own.
            if (key) |lookup| keep: {
                const allocator = meshes.allocator;
                const owned = allocator.dupe(u8, lookup) catch break :keep;
                built.entries.put(allocator, owned, made) catch {
                    allocator.free(owned);
                    break :keep;
                };
                made.addRef();
            }
            return made;
        },
    }
}

/// A fresh convex hull or mesh settings object over `geometry`. The caller
/// owns one reference.
fn buildGeometrySettings(geometry: *const mesh_shapes.Geometry, shape: components.ColliderShape) !*zphy.ShapeSettings {
    switch (shape) {
        .convex => {
            const settings = try zphy.ConvexHullShapeSettings.create(
                geometry.positions.ptr,
                @intCast(geometry.positions.len),
                @sizeOf([3]f32),
            );
            return settings.asShapeSettings();
        },
        else => {
            const settings = try zphy.MeshShapeSettings.create(
                geometry.positions.ptr,
                @intCast(geometry.positions.len),
                @sizeOf([3]f32),
                geometry.indices,
            );
            // Drops degenerate triangles, which a modelling package leaves
            // behind more often than anyone would like.
            settings.sanitize();
            return settings.asShapeSettings();
        },
    }
}

/// What a `mesh` or `convex` collider becomes when its file cannot be had: the
/// box its `size` describes.
fn boxFallback(collider: Collider) Collider {
    var copy = collider;
    copy.shape = .box;
    return copy;
}

/// Closer to 1 than this and a scale is not worth a wrapper shape.
const shape_scale_epsilon: f32 = 1e-4;

/// The scale actually baked into a collider's shape: the entity's, when the
/// collider opted in with `scaled`, and `[1, 1, 1]` otherwise. Physics is
/// independent of how big the model looks unless the author says otherwise
/// (docs/PHYSICS.md).
fn shapeScale(collider: Collider, transform: Transform) [3]f32 {
    if (!collider.scaled) return .{ 1, 1, 1 };
    return .{
        @max(@abs(transform.scale[0]), min_extent),
        @max(@abs(transform.scale[1]), min_extent),
        @max(@abs(transform.scale[2]), min_extent),
    };
}

/// The velocity of the ground under a character, as Jolt last worked it out.
fn groundVelocityOf(character: *const zphy.CharacterVirtual) math.Vec {
    const velocity = character.getGroundVelocity();
    return math.vec3(velocity[0], velocity[1], velocity[2]);
}

/// `rotation` turned by `radians` about world up, after itself — the yaw a
/// turntable gives its rider — and renormalised so a long ride never drifts.
fn turnedAboutUp(rotation: math.Quat, radians: f32) math.Quat {
    // zmath's qmul(a, b) applies `a` first: the facing, then the world turn.
    const turned = math.qmul(rotation, math.quatFromAxisAngle(math.vec3_up, radians));
    const length_sq = turned[0] * turned[0] + turned[1] * turned[1] + turned[2] * turned[2] + turned[3] * turned[3];
    if (length_sq <= 0) return rotation;
    return turned / math.splat(@sqrt(length_sq));
}

/// The capsule a `CharacterBody` walks around in when it is `stature` tall.
/// Standing, it is centred on its own origin, so the entity's position is the
/// middle of the character — the same convention a `Collider` capsule uses.
/// Crouched, it hangs lower on that origin, so the feet do not move.
fn makeCharacterShape(body: CharacterBody, stature: f32) !*zphy.Shape {
    const radius = @max(body.radius, min_extent);
    // Jolt takes the half-height of the cylindrical section; the two caps come
    // out of the total height asked for, exactly as for a `Collider` capsule.
    const half_height = @max((stature - 2 * radius) * 0.5, min_extent);
    const settings = try zphy.CapsuleShapeSettings.create(half_height, radius);
    defer settings.asShapeSettings().release();
    if (stature == body.height) return settings.asShapeSettings().createShape();
    const lowered = try zphy.DecoratedShapeSettings.createRotatedTranslated(
        settings.asShapeSettings(),
        .{ 0, 0, 0, 1 },
        .{ 0, (stature - body.height) * 0.5, 0 },
    );
    defer lowered.asShapeSettings().release();
    return lowered.asShapeSettings().createShape();
}

/// Jolt rejects degenerate shapes, so every dimension is clamped to this.
const min_extent: f32 = 0.001;

/// What lies as near to the surface of the ground as this lies on it, in metres
/// (`JoltWorld.keepOut`).
const ground_skin: f32 = 0.001;

/// Where the Jolt body sits: the entity's position plus the collider offset
/// rotated into world space, and — for a plane — half its thickness lower, so
/// the top face lands exactly on the entity's Y.
/// The parent entity world-space origin, or null when the entity has no
/// parent - the number `noteParentMotion` watches for movement.
fn parentOrigin(world: *const World, entity: Entity) ?math.Vec {
    const parent = world.getParent(entity) orelse return null;
    return world_matrices.positionOf(world, parent);
}

fn bodyCentre(collider: Collider, transform: Transform) math.Vec {
    const offset = rotateOffset(transform.rotation, collider.offset);
    var centre = transform.position + offset;
    if (collider.shape == .plane) centre[1] -= JoltWorld.plane_half_thickness;
    return types.withinReach(centre);
}

/// Rotate a local offset into world space by a quaternion (x, y, z, w):
/// `v + 2 * cross(q.xyz, cross(q.xyz, v) + q.w * v)`.
fn rotateOffset(rotation: math.Quat, offset: math.Vec) math.Vec {
    if (offset[0] == 0 and offset[1] == 0 and offset[2] == 0) return math.vec3_zero;
    const qx = rotation[0];
    const qy = rotation[1];
    const qz = rotation[2];
    const qw = rotation[3];
    const tx = 2 * (qy * offset[2] - qz * offset[1]);
    const ty = 2 * (qz * offset[0] - qx * offset[2]);
    const tz = 2 * (qx * offset[1] - qy * offset[0]);
    return math.vec3(
        offset[0] + qw * tx + (qy * tz - qz * ty),
        offset[1] + qw * ty + (qz * tx - qx * tz),
        offset[2] + qw * tz + (qx * ty - qy * tx),
    );
}

// ─── The layout check D12 asks for ──────────────────────────────────────────

/// Jolt's C wrapper writes a whole `JPC_BodyCreationSettings` here. Declared
/// directly rather than reached through zphysics's private `c` module: the
/// symbol is in the `joltc` library every consumer already links, and going
/// around the translated header is the entire point of this check.
extern fn JPC_BodyCreationSettings_SetDefault(out_settings: *anyopaque) void;

/// The vendored zphysics carries 103 disabled `@sizeOf`/`@offsetOf` asserts,
/// because translate-c silently drops `alignas` and its `JPC_*` twins are the
/// wrong size (vendor/zphysics/PORTING.md). Those asserts cannot come back while
/// that is true, so this is the runtime check D12 asks for in their place: let
/// the **C side** fill in a `BodyCreationSettings` and confirm it wrote exactly
/// as far as our hand-written Zig struct says, and put each value where we
/// expect it. A Jolt bump that resizes or reorders the struct fails here, loudly,
/// at startup — instead of corrupting memory quietly.
///
/// Jolt's C API has no size query, so this uses the one function that populates
/// a whole layout-critical struct.
fn assertJoltLayout() error{PhysicsInitFailed}!void {
    // Poison a buffer larger than the struct: the C side must fill exactly the
    // first `@sizeOf(BodyCreationSettings)` bytes and touch nothing after them.
    const guard_bytes = 64;
    const size = @sizeOf(zphy.BodyCreationSettings);
    var storage: [size + guard_bytes]u8 align(@alignOf(zphy.BodyCreationSettings)) = @splat(0xAA);
    JPC_BodyCreationSettings_SetDefault(@ptrCast(&storage));

    for (storage[size..]) |byte| {
        if (byte == 0xAA) continue;
        log.err(
            "Jolt wrote past the end of BodyCreationSettings ({d} bytes in Zig): the vendored binding's layout no longer matches the C++ struct (vendor/zphysics/PORTING.md)",
            .{size},
        );
        return error.PhysicsInitFailed;
    }

    // Spot-check the fields whose C++ defaults are known, so a reordering that
    // happens to preserve the size is caught as well.
    const settings: *const zphy.BodyCreationSettings = @ptrCast(&storage);
    const laid_out = settings.motion_type == .dynamic and
        settings.object_layer == 0 and
        settings.friction == 0.2 and
        settings.restitution == 0.0 and
        settings.gravity_factor == 1.0 and
        settings.linear_damping == 0.05 and
        settings.allow_sleeping and
        !settings.is_sensor and
        settings.rotation[3] == 1.0;
    if (!laid_out) {
        log.err(
            "Jolt's BodyCreationSettings defaults landed in the wrong fields: the vendored binding's layout is stale (vendor/zphysics/PORTING.md)",
            .{},
        );
        return error.PhysicsInitFailed;
    }
}

/// The same check as `assertJoltLayout`, for the struct the character path
/// writes through. It cannot use the poisoned-buffer trick — the settings object
/// is heap-allocated by Jolt — so instead it lets the **C++ constructor** fill in
/// its own documented defaults and confirms each one landed in the field
/// `CharacterVirtualSettingsAbi` says it should.
///
/// This is not theoretical: the vendored binding's own
/// `CharacterVirtualSettings` fails this check, because Jolt 5.3 inserted a
/// `CharacterID` in front of `mMass` (see `CharacterVirtualSettingsAbi`). Writing
/// `mass` through it would have set the character's id and left the mass at 70
/// forever — silently.
fn assertCharacterLayout() error{PhysicsInitFailed}!void {
    const raw = JPC_CharacterVirtualSettings_Create() orelse return error.PhysicsInitFailed;
    defer JPC_CharacterVirtualSettings_Release(raw);
    const abi: *const CharacterVirtualSettingsAbi = @ptrCast(@alignCast(raw));

    const laid_out = abi.up[0] == 0 and abi.up[1] == 1 and abi.up[2] == 0 and
        abi.supporting_volume[1] == 1 and abi.supporting_volume[3] < -1.0e9 and
        @abs(abi.max_slope_angle - std.math.degreesToRadians(@as(f32, 50))) < 1.0e-4 and
        !abi.enhanced_internal_edge_removal and
        abi.mass == 70.0 and
        abi.max_strength == 100.0 and
        abi.back_face_mode == .collide_with_back_faces and
        abi.predictive_contact_distance == 0.1 and
        abi.max_collision_iterations == 5 and
        abi.max_constraint_iterations == 15 and
        abi.character_padding == 0.02 and
        abi.max_num_hits == 256 and
        abi.penetration_recovery_speed == 1.0;
    if (!laid_out) {
        log.err(
            "Jolt's CharacterVirtualSettings defaults landed in the wrong fields: the layout in jolt_world.zig is stale for this Jolt (vendor/zphysics/PORTING.md)",
            .{},
        );
        return error.PhysicsInitFailed;
    }
}

test {
    std.testing.refAllDecls(@This());
}
