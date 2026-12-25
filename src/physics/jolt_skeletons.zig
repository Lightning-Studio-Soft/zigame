//! **Characters that fall, in Jolt** (docs/PHYSICS.md → "A character that
//! falls"): the `Ragdoll` component driven through the solver.
//!
//! A character that plays its clips has no bodies here: a record per `Ragdoll`
//! says which body it would have (`body_cache.zig`), which entity carries it
//! and how that stood at the last step, and a ray that comes near reads the
//! pose itself (`jolt_part_queries.zig`). So a hundred of them cost a lookup
//! each.
//!
//! **Falling.** Told to (`Ragdoll.state` is `limp`), it gets one body a part
//! where the bones are drawn, each with the speed its bone had, held together
//! by joints that are never made narrower than the pose they start in. The
//! capsule (or body) that carried it leaves the simulation, and its entity
//! follows the pelvis instead. Every step the parts go back to the animation
//! as a `BodyPose`, and into the component's own fields as state.
//!
//! **A push** on one that stands is `jolt_rocking.zig`'s: it rocks a limb of
//! it, or makes it fall. What hangs from it while its clips play is
//! `jolt_loose.zig`'s, one that stands by its own strength
//! `jolt_standing.zig`'s, and one that another machine moves `jolt_told.zig`'s.
//!
//! **Getting up.** The capsule comes back where the body lies, the parts go,
//! and what is left is a pose: how it lay, laid over the clip that gets it up
//! (or the way up `getting_up.zig` works out) and fading.
//!
//! Every loop walks the characters in the order the world keeps them, never a
//! map's, so two machines make the same bodies in the same order.
const std = @import("std");
const zphy = @import("zphysics");
const math = @import("../math/vec.zig");
const steady = @import("../math/steady.zig");
const zm = @import("zmath");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const body_pose = @import("../animation/body_pose.zig");
const body_sample = @import("../animation/body_sample.zig");
const foot_ik = @import("../animation/foot_ik.zig");
const library_mod = @import("../animation/library.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const body_cache = @import("body_cache.zig");
const body_plan = @import("body_plan.zig");
const getting_up = @import("getting_up.zig");
const glue = @import("jolt_glue.zig");
const jolt_loose = @import("jolt_loose.zig");
const jolt_standing = @import("jolt_standing.zig");
const jolt_rocking = @import("jolt_rocking.zig");
const jolt_touches = @import("jolt_touches.zig");
const jolt_told = @import("jolt_told.zig");
const jolt_world = @import("jolt_world.zig");
const part_queries = @import("jolt_part_queries.zig");
const rocking = @import("ragdoll_rocking.zig");
const types = @import("types.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Vec = math.Vec;
const Quat = math.Quat;
const JoltWorld = jolt_world.JoltWorld;
const Ragdoll = components.Ragdoll;
const CharacterBody = components.CharacterBody;
const Transform = components.Transform;
const BodyPose = body_pose.BodyPose;
const Entry = body_cache.Entry;
const Frame = body_plan.Frame;
const Place = body_plan.Place;
const PartSet = body_plan.PartSet;
const max_parts = body_plan.max_parts;
const no_part = body_plan.no_part;
const log = @import("../util/log.zig").scoped(.physics);

/// One step, seconds: what the two poses before a fall are apart.
pub const step_seconds: f32 = 1.0 / 60.0;

/// Turned by more than this in one step, radians, a character was turned, and
/// did not turn: what hangs from it is not swung round by it.
const snap_turn: f32 = 0.6;
/// A bone's speed is taken up to here, m/s: a clip that snaps is not a throw.
const most_speed: f32 = 25;
const most_spin: f32 = 30;
/// What slows a falling body, a share a second.
const base_linear_damping: f32 = 0.05;
const base_angular_damping: f32 = 0.6;
const part_friction: f32 = 0.7;
/// One that walks on them slides on its feet where its clip does.
const standing_friction: f32 = 0.3;
/// Parts slower than this against the pelvis lie still, m/s…
const still_speed: f32 = 0.12;
/// …when the pelvis gains less than this a second, m/s²: a body in the air
/// falls as one, too.
const still_gain: f32 = 3;
/// Seconds it lies still before it comes to rest, and how long that takes: its
/// joints hold more of what hangs from them, up to all of it, and it is slowed.
const calm_after: f32 = 0.2;
const calm_takes: f32 = 0.4;
const calm_holds: f32 = 1.5;
const most_damping: f32 = 4;
/// Solver steps for a part's joint: a chain of light parts needs more than a
/// pile of crates.
const joint_velocity_steps: u32 = 16;
const joint_position_steps: u32 = 4;
/// How far past the pose it starts in a joint may bend, radians, and how fast
/// one that started past its end is brought back, radians a second.
const pose_room: f32 = 0.02;
const closing_speed: f32 = 1.5;
const widest: f32 = 3.05;
/// A joint folds one way only when it bends less than this the other way and
/// more than that this way, radians; a leg is straight when its knee is bent
/// less than `straight_leg`.
const one_way: f32 = 0.3;
const folds_far: f32 = 1;
const straight_leg: f32 = 0.3;
/// How fast a knee starts to give way, a share of what falling the length of
/// the thigh would give it.
const give_way: f32 = 0.35;
/// The other knee is slower: nobody goes down on both at once, and a body that
/// does stays up on its folded legs.
const second_knee: f32 = 0.4;
/// The game has put a body elsewhere that it moved this far in one step, metres: less
/// is a way it goes, on a lift or a belt, and other machines see it go there.
pub const put_distance: f32 = 0.25;
/// A pelvis faster than this, m/s, was thrown: each limb flies its own way then, so
/// other machines are told of them all.
const thrown_speed: f32 = 7;
/// Most pushes kept for the step that takes them.
pub const max_pushes = 8;
/// Steps between two tries to get up where there was no room.
const retry_steps: u8 = 15;

/// What has a character now. `loose` is its clips, with some of it hanging in
/// the simulation (`jolt_loose.zig`); `standing` the simulation, which follows
/// its clips (`jolt_standing.zig`).
pub const Mode = enum(u8) { animated, limp, rising, loose, standing };

/// One part's body in the simulation.
pub const PartBody = struct {
    id: zphy.BodyId,
    body: *zphy.Body,
};

/// A push that waits for the next step.
pub const Push = struct {
    part: u8 = 0,
    /// Newton-seconds, in the world.
    impulse: Vec = math.vec3_zero,
    /// Where, in the character's own frame; null for the part's middle.
    point: ?Vec = null,
};

/// One character.
pub const Record = struct {
    entity: Entity,
    /// What moves it: the `CharacterBody` above it (or on it), a body it
    /// stands on, or itself.
    carrier: Entity,
    entry: *const Entry,
    /// What `entry` was made from (`sourceOf`), and all of what this record
    /// was (`signatureOf`).
    source: u64,
    signature: u64,
    scale: f32,
    /// What its parts weigh beside what the file says.
    heavier: f32 = 1,
    layer: u8 = 0,
    hits: bool = true,
    mode: Mode = .animated,
    /// Made in this very step: nothing is known of how it stood.
    fresh: bool = true,
    seen: bool = true,
    /// Another machine says what it does (`components.ragdoll_mod.Led`).
    led: bool = false,
    told: jolt_told.Told = .{},
    /// How its entity stood at the last step, and at the one before.
    frame: Frame = .{},
    last_frame: Frame = .{},
    /// Its parts' shapes, made when something first asks for them.
    shapes: [max_parts]?*zphy.Shape = @splat(null),
    /// The pose a query read (`jolt_part_queries.zig`), and the tick of the
    /// animation it is of.
    posed: ?Posed = null,
    /// Pushes since the last step.
    pushes: [max_pushes]Push = undefined,
    push_count: u8 = 0,

    // ── Standing ──
    /// How pushes have its joints turned from its clips.
    rock: rocking.Rock = .{},
    /// What lately pushed it, as the speed it gives the whole body, m/s.
    shove: Vec = math.vec3_zero,
    /// `Ragdoll.pushes` as of the last push that was taken here.
    heard: u8 = 0,
    /// Steps until it asks for its bodies again: there was no room for them.
    crowded: u8 = 0,
    /// What hangs loose of it.
    loose: jolt_loose.Loose = .{},
    /// Where its parts are drawn, in the world, and where they were a step
    /// ago: how fast they go, while not all of that is the clips'. `looks`
    /// says how many of the two are known.
    drawn: [max_parts]Place = @splat(.{}),
    earlier: [max_parts]Place = @splat(.{}),
    looks: u8 = 0,
    /// How it stands by its own strength, and whether `ActiveRagdoll.limp` is
    /// what keeps it down.
    standing: jolt_standing.Standing = .{},
    held_down: bool = false,

    // ── With bodies ──
    parts: [max_parts]PartBody = undefined,
    /// How many bodies it has; 0 while its clips move all of it.
    count: u8 = 0,
    /// The parts the simulation moves; the clips move the others' bodies.
    free: PartSet = .empty,
    joints: [max_parts]?*anyopaque = @splat(null),
    group: ?*zphy.GroupFilter = null,
    /// The joints still held wider than the body says, for the pose they
    /// started in, and how far each of them bends now.
    wide: PartSet = .empty,
    ranges: [max_parts]Range = @splat(.{}),
    /// The parts that overlapped when it fell, until they come apart.
    apart: [max_parts]PartSet = @splat(.empty),
    /// Seconds it has lain still.
    still: f32 = 0,
    /// How far it has come to rest, 0 to 1.
    calm: f32 = 0,
    /// What hangs from each joint: its mass times how far out that is, kg m; the
    /// torque that holds it up, level; and how hard it is to turn, kg m².
    levers: [max_parts]f32 = @splat(0),
    weights: [max_parts]f32 = @splat(0),
    inertias: [max_parts]f32 = @splat(0),
    pelvis_speed: Vec = math.vec3_zero,
    /// How its entity and its carrier stood when it fell.
    stood: Frame = .{},
    carrier_turn: Quat = math.qidentity,
    /// From the carrier to the entity, then.
    carrier_reach: Vec = math.vec3_zero,
    /// How high the carrier stands over the lowest of the body.
    feet: f32 = 0,
    /// What is left of where the carrier was beside where the body puts it.
    offset: Vec = math.vec3_zero,
    /// Where the game's last word on the carrier is told from ours.
    written: Vec = math.vec3_zero,
    /// It fell in this step: how it lay before it is told once.
    began: bool = false,
    /// It was asked to get up and had no room.
    asked: bool = false,
    retry: u8 = 0,
    /// `Ragdoll.time` as the last step left it: one that is told to get up and
    /// has no room lies on as if nobody had asked.
    lain: f32 = 0,

    // ── Limp and rising ──
    /// Where each part is, in the world: as it lies, or as it lay.
    places: [max_parts]Place = @splat(.{}),
    clip: ?u32 = null,
    clip_seconds: f32 = 0,
    /// Seconds from the pose it lay in into that clip's.
    blend: f32 = 0,
};

pub const Posed = struct { tick: u32, places: [max_parts]Place };

/// Every character of one simulation.
pub const Table = struct {
    /// The models and the bodies made for them. Null until the session hands
    /// it over, and nothing falls without it.
    library: ?*library_mod.Library = null,
    /// What the last `prepare` read: a query reads a pose out of it.
    world: ?*World = null,
    records: std.AutoHashMapUnmanaged(Entity, *Record) = .empty,
    /// The records in the order the world keeps their entities.
    order: std.ArrayList(*Record) = .empty,
    /// What carries a character, and which.
    carriers: std.AutoHashMapUnmanaged(Entity, Carried) = .empty,
    /// What those who fell touch, and with how many of their parts.
    touches: jolt_touches.Pairs = .empty,
    /// Bodies in the simulation.
    body_count: usize = 0,
    /// The library's `bodies_revision` as of the last `prepare`: past it, a
    /// record's body may be gone until the next one.
    revision: u32 = 0,
    /// How long the last step was; 0 once `writeBack` has told of it.
    stepped: f32 = 0,
    /// Carriers that are out of it.
    off: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    /// Pushes on a character made since the last `prepare`, which knows it
    /// next: one that is spawned to fall.
    early: [max_pushes]Early = undefined,
    early_count: u8 = 0,

    pub const Early = struct { entity: Entity, part: u8, impulse: Vec, point: ?Vec };
    pub const Carried = struct { entity: Entity, steps: u32 };

    pub fn deinit(self: *Table, allocator: std.mem.Allocator) void {
        self.records.deinit(allocator);
        self.order.deinit(allocator);
        self.carriers.deinit(allocator);
        self.touches.deinit(allocator);
        self.off.deinit(allocator);
    }

    /// The record of `entity`, which has the `Ragdoll` or carries it.
    pub fn find(self: *const Table, entity: Entity) ?*Record {
        if (self.records.get(entity)) |record| return record;
        const carried = self.carriers.get(entity) orelse return null;
        return self.records.get(carried.entity);
    }

    /// The box round the parts of the character `entity`, or null while it
    /// stands.
    pub fn boxOf(self: *const Table, entity: Entity) ?types.BodyBox {
        const record = self.records.get(entity) orelse return null;
        if (record.mode != .limp or record.count == 0) return null;
        var box = types.BodyBox{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) };
        for (record.parts[0..record.count]) |part| {
            const bounds = part.body.getWorldSpaceBounds();
            for (&box.min, bounds.min) |*lane, value| lane.* = @min(lane.*, value);
            for (&box.max, bounds.max) |*lane, value| lane.* = @max(lane.*, value);
        }
        return box;
    }

    /// Whether a file changed since the last `prepare`: no record's body is
    /// read until the next one.
    pub fn isStale(self: *const Table) bool {
        const library = self.library orelse return true;
        return library.bodies_revision != self.revision;
    }

    /// Whether what `carrier` carries is getting up.
    pub fn isRising(self: *const Table, carrier: Entity) bool {
        if (self.records.count() == 0) return false;
        const record = self.find(carrier) orelse return false;
        return record.mode == .rising;
    }

    /// Whether what `carrier` carries stands by its own strength: a crate that
    /// comes flying meets its body, not its capsule.
    pub fn isStanding(self: *const Table, carrier: Entity) bool {
        if (self.body_count == 0) return false;
        const record = self.find(carrier) orelse return false;
        return record.mode == .standing;
    }

    /// Whether what carries a character is out of the simulation: it lies.
    pub fn isOff(self: *const Table, carrier: Entity) bool {
        return self.off.count() > 0 and self.off.contains(carrier);
    }
};

// ─── Before the step ────────────────────────────────────────────────────────

/// The first thing of every `JoltWorld.sync`: who has a body, who falls now
/// and who gets up. It runs before the capsules, because it says which of
/// them are there.
pub fn prepare(self: *JoltWorld, world: *World) void {
    const table = &self.skeletons;
    // Before anything else: the last character may be gone, its record freed,
    // and its number a crate's by now.
    table.carriers.clearRetainingCapacity();
    table.off.clearRetainingCapacity();
    table.order.clearRetainingCapacity();
    defer table.early_count = 0;
    const found = world.entitiesWith(Ragdoll);
    if (found.len == 0 and table.records.count() == 0) return;
    const library = table.library orelse return;
    table.world = world;
    var records = table.records.valueIterator();
    while (records.next()) |record| {
        record.*.seen = false;
        // What a question from outside the game read since the last step is
        // not what the game's own queries find in this one.
        record.*.posed = null;
    }

    for (found) |entity| nameCarrier(self, world, entity);
    const any_led = world.entitiesWith(components.ragdoll_mod.Led).len > 0;
    for (found) |entity| {
        const record = recordOf(self, world, library, entity) orelse continue;
        table.order.append(self.allocator, record) catch continue;
        if (record.fresh) for (table.early[0..table.early_count]) |early| {
            if (early.entity == entity) keepPush(record, early.part, early.impulse, early.point);
        };
        const ragdoll = world.getComponentMut(entity, Ragdoll) orelse continue;
        // Its simulation began anew, and nothing moves the pose it left there.
        if (record.fresh and ragdoll.state == .animated) dropPose(world, entity);
        const led = if (any_led) world.getComponent(entity, components.ragdoll_mod.Led) else null;
        if (record.led != (led != null)) jolt_told.changeHands(self, world, record, ragdoll, led != null);
        record.led = led != null;
        if (led) |told| {
            record.push_count = 0;
            jolt_told.prepare(self, world, library, record, ragdoll, told);
        } else {
            jolt_standing.mindLimp(world, record, ragdoll);
            switch (ragdoll.state) {
                .limp => if (record.mode != .limp) startFalling(self, world, library, record, ragdoll) else {
                    carryAlong(self, world, record, ragdoll);
                    if (isDue(record, ragdoll)) stand(self, world, library, record, ragdoll);
                },
                .getting_up => switch (record.mode) {
                    // Put elsewhere in the same frame, it gets up there.
                    .limp => {
                        carryAlong(self, world, record, ragdoll);
                        stand(self, world, library, record, ragdoll);
                    },
                    .animated, .loose, .standing => riseFromFields(self, world, library, record, ragdoll),
                    .rising => {
                        carryRise(self, world, record, ragdoll);
                        jolt_rocking.takePushes(self, world, library, record, ragdoll);
                    },
                },
                .animated => if (record.mode == .limp or record.mode == .rising) letGo(self, world, record, ragdoll),
            }
        }
        if (ragdoll.state == .animated and record.mode != .rising) {
            jolt_rocking.takePushes(self, world, library, record, ragdoll);
            look(world, library, record, ragdoll, null);
            if (record.crowded > 0) {
                record.crowded -= 1;
            } else if (ragdoll.state == .animated and !jolt_standing.prepare(self, world, library, record, ragdoll)) {
                jolt_loose.prepare(self, world, library, record, ragdoll);
            }
        }
        record.fresh = false;
        record.last_frame = record.frame;
        record.frame = Frame.of(world_matrices.worldOf(world, entity));
        if (record.mode == .limp) table.off.put(self.allocator, record.carrier, {}) catch {};
    }
    sweep(self, world);
    table.revision = library.bodies_revision;
}

/// Who carries `entity`: the nearest of the ones it and what is above it ask
/// for wins a carrier two of them would share (a rider on a horse).
fn nameCarrier(self: *JoltWorld, world: *const World, entity: Entity) void {
    const table = &self.skeletons;
    var steps: u32 = 0;
    var at: ?Entity = entity;
    while (at) |candidate| : ({
        at = world.getParent(candidate);
        steps += 1;
    }) {
        if (steps > 64) return;
        if (!components.ragdoll_mod.carries(world, candidate, steps)) continue;
        const held = table.carriers.getOrPut(self.allocator, candidate) catch return;
        if (!held.found_existing or steps < held.value_ptr.steps) held.value_ptr.* = .{ .entity = entity, .steps = steps };
        return;
    }
}

fn carrierOf(self: *const JoltWorld, world: *const World, entity: Entity) Entity {
    var at: ?Entity = entity;
    var steps: u32 = 0;
    while (at) |candidate| : ({
        at = world.getParent(candidate);
        steps += 1;
    }) {
        if (steps > 64) break;
        const carried = self.skeletons.carriers.get(candidate) orelse continue;
        if (carried.entity == entity) return candidate;
    }
    return entity;
}

/// The record of `entity`, made or made again when its model, its body's file
/// or its size is another; one whose weight, layer or carrier is another is
/// changed over. Null when it has no skeleton to fall with, or is drawn as no
/// body can be (`Entry.unfit`): then it plays its clips.
fn recordOf(self: *JoltWorld, world: *World, library: *library_mod.Library, entity: Entity) ?*Record {
    const table = &self.skeletons;
    const ragdoll = world.getComponent(entity, Ragdoll) orelse return null;
    const mesh = body_sample.meshOf(world, entity) orelse return null;
    const stands = world_matrices.worldOf(world, entity);
    if (Frame.unfit(stands) != null) return null;
    const frame = Frame.of(stands);
    const scale = frame.scale;
    const carrier = carrierOf(self, world, entity);
    const source = sourceOf(mesh, ragdoll.getBody(), library.bodies_revision);
    const signature = signatureOf(source, ragdoll, carrier);
    if (table.records.get(entity)) |record| {
        const same_size = @abs(record.scale - scale) <= 1e-3 * scale;
        const same_body = record.source == source and same_size;
        if (same_body and (record.signature == signature or changeOver(self, world, record, ragdoll, carrier))) {
            record.signature = signature;
            record.seen = true;
            record.hits = ragdoll.hit_shapes;
            return record;
        }
        drop(self, world, record);
    }
    const entry = library.body(mesh, ragdoll.getBody()) orelse return null;
    if (entry.unfit(stands) != null) return null;
    const record = self.allocator.create(Record) catch return null;
    record.* = .{
        .entity = entity,
        .carrier = carrier,
        .entry = entry,
        .source = source,
        .signature = signature,
        .scale = scale,
        .frame = frame,
        .last_frame = frame,
        .heavier = entry.heavier(ragdoll.mass, scale),
        .hits = ragdoll.hit_shapes,
        .heard = ragdoll.pushes,
        .layer = layerOf(self, world, ragdoll, carrier),
    };
    table.records.put(self.allocator, entity, record) catch {
        self.allocator.destroy(record);
        return null;
    };
    return record;
}

/// What a game changes about a body that stays the one it is: what it weighs,
/// its layer, what carries it. One in the air falls on as it went, and one
/// that has come to rest sleeps on, unless its new layer may let through what
/// it lies on. False when the simulation has no room for it.
fn changeOver(self: *JoltWorld, world: *World, record: *Record, ragdoll: *const Ragdoll, carrier: Entity) bool {
    const lies = record.mode == .limp and record.count > 0;
    const free = record.free;
    var speeds: [max_parts][2]Vec = undefined;
    if (lies) for (record.parts[0..record.count], speeds[0..record.count]) |part, *speed| {
        speed.* = .{ vecOf(part.body.getLinearVelocity()), vecOf(part.body.getAngularVelocity()) };
    };
    // Under what carried it until now, which touches with it no more.
    dropBodies(self, record);
    const layer = layerOf(self, world, ragdoll, carrier);
    const others = layer != record.layer;
    const carried = carrier != record.carrier;
    record.layer = layer;
    record.carrier = carrier;
    record.heavier = record.entry.heavier(ragdoll.mass, record.scale);
    if (!lies) {
        // What hangs, and one that stands by its strength, start again from
        // where they are drawn, as fast as that goes.
        if (record.mode == .loose or record.mode == .standing) record.mode = .animated;
        record.loose.made = false;
        return true;
    }
    if (carried) takeCarrier(self, world, record);
    makeBodies(self, record, ragdoll, &record.places, null, free, .fallen) catch |err| {
        dropBodies(self, record);
        sayNoBodies(self, record, "its body is made anew", err);
        return false;
    };
    if (ragdoll.settled and !others) return true;
    const bodies = self.system.getBodyInterfaceMut();
    for (record.parts[0..record.count], speeds[0..record.count]) |part, speed| {
        bodies.activate(part.id);
        giveSpeeds(part.body, speed[0], speed[1]);
    }
    return true;
}

/// What a body is made from: a model and the body's `file`, as they were when
/// the library's `bodies_revision` was `revision`.
fn sourceOf(mesh: []const u8, file: []const u8, revision: u32) u64 {
    var hasher = std.hash.Wyhash.init(revision);
    hasher.update(mesh);
    hasher.update(&.{0});
    hasher.update(file);
    return hasher.final();
}

/// Whether the model `record`'s entity draws is another than its body was made
/// from: a script, or the inspector of a paused game, changed it after the last
/// step. Its body knows bones that this model may not have, and nothing is
/// asked of the two together until the next one.
pub fn isAnother(library: *const library_mod.Library, world: *const World, record: *const Record) bool {
    const mesh = body_sample.meshOf(world, record.entity) orelse return false;
    const ragdoll = world.getComponent(record.entity, Ragdoll) orelse return false;
    return record.source != sourceOf(mesh, ragdoll.getBody(), library.bodies_revision);
}

fn signatureOf(source: u64, ragdoll: *const Ragdoll, carrier: Entity) u64 {
    var hasher = std.hash.Wyhash.init(source);
    hasher.update(ragdoll.getLayer());
    hasher.update(std.mem.asBytes(&ragdoll.mass));
    hasher.update(std.mem.asBytes(&carrier));
    return hasher.final();
}

fn layerOf(self: *const JoltWorld, world: *const World, ragdoll: *const Ragdoll, carrier: Entity) u8 {
    if (ragdoll.getLayer().len > 0) return self.layer_matrix.indexOrDefault(ragdoll.getLayer());
    if (world.getComponent(carrier, CharacterBody)) |character| return self.layer_matrix.indexOrDefault(character.getLayer());
    if (world.getComponent(carrier, components.Collider)) |collider| return self.layer_matrix.indexOrDefault(collider.getLayer());
    return self.layer_matrix.indexOrDefault("");
}

/// Drop every record whose character is gone.
fn sweep(self: *JoltWorld, world: *World) void {
    const table = &self.skeletons;
    if (table.records.count() == table.order.items.len) return;
    var gone: std.ArrayList(*Record) = .empty;
    defer gone.deinit(self.allocator);
    var records = table.records.valueIterator();
    while (records.next()) |record| {
        if (!record.*.seen) gone.append(self.allocator, record.*) catch continue;
    }
    // The map's order is not the world's.
    std.mem.sort(*Record, gone.items, {}, lowerEntity);
    for (gone.items) |record| drop(self, world, record);
}

fn lowerEntity(_: void, first: *Record, second: *Record) bool {
    return first.entity < second.entity;
}

/// Take a character out: its bodies, its shapes and what they made of its pose.
fn drop(self: *JoltWorld, world: ?*World, record: *Record) void {
    dropBodies(self, record);
    if (world) |live| dropPose(live, record.entity);
    for (record.shapes) |shape| if (shape) |held| held.release();
    _ = self.skeletons.records.remove(record.entity);
    self.allocator.destroy(record);
}

/// Take off a character what the simulation made of its pose.
fn dropPose(world: *World, entity: Entity) void {
    world.removeComponent(entity, BodyPose);
    world.removeComponent(entity, body_pose.Began);
    world.removeComponent(entity, body_sample.BodyStart);
}

/// Take a character's bodies out of the simulation.
pub fn dropBodies(self: *JoltWorld, record: *Record) void {
    // A joint holds its bodies by pointer: it goes first.
    if (record.standing.pull) |pull| glue.JPC_ZG_Joint_Destroy(@ptrCast(self.system), pull);
    record.standing.pull = null;
    for (&record.joints) |*joint| {
        if (joint.*) |held| glue.JPC_ZG_Joint_Destroy(@ptrCast(self.system), held);
        joint.* = null;
    }
    if (record.count > 0) {
        const bodies = self.system.getBodyInterfaceMut();
        for (record.parts[0..record.count]) |part| {
            _ = self.body_to_entity.remove(@backingInt(part.id));
            if (bodies.isAdded(part.id)) bodies.removeBody(part.id);
            bodies.destroyBody(part.id);
        }
        self.skeletons.body_count -= record.count;
        record.count = 0;
        record.free = .empty;
        if (record.mode == .limp) jolt_touches.handOver(self, record.carrier);
        self.broad_phase_ready = false;
    }
    if (record.group) |group| glue.JPC_ZG_PartGroup_Release(group);
    record.group = null;
    record.wide = .empty;
    record.apart = @splat(.empty);
}

/// Every record out, for a reset (the world itself is replaced after it).
pub fn dropAll(self: *JoltWorld) void {
    const table = &self.skeletons;
    var records = table.records.valueIterator();
    while (records.next()) |entry| {
        const record = entry.*;
        dropBodies(self, record);
        for (record.shapes) |shape| if (shape) |held| held.release();
        self.allocator.destroy(record);
    }
    table.records.clearRetainingCapacity();
    table.order.clearRetainingCapacity();
    table.carriers.clearRetainingCapacity();
    table.off.clearRetainingCapacity();
    table.touches.clearRetainingCapacity();
    table.world = null;
}

/// Drop the record of every entity born after `revision` (`JoltWorld.forgetReborn`).
pub fn forgetReborn(self: *JoltWorld, world: *const World, revision: u64) void {
    const table = &self.skeletons;
    if (table.records.count() == 0) return;
    var reborn: std.ArrayList(*Record) = .empty;
    defer reborn.deinit(self.allocator);
    var records = table.records.valueIterator();
    while (records.next()) |record| {
        // The pose the last ray read: a world that is put back has none, and
        // finds what one that went on finds.
        record.*.posed = null;
        if (world.bornAfter(record.*.entity, revision) or world.bornAfter(record.*.carrier, revision)) reborn.append(self.allocator, record.*) catch continue;
    }
    for (reborn.items) |record| {
        const carrier = record.carrier;
        drop(self, null, record);
        jolt_touches.forget(self, carrier);
    }
}

// ─── Falling ────────────────────────────────────────────────────────────────

/// Keep how a character is drawn while a push rocks it or a limb hangs from
/// it: the animation's own two poses (`body_sample.begin`) know the clips'
/// speed only. Its model stands in `frame`, or where its entity is now.
pub fn look(world: *const World, library: *library_mod.Library, record: *Record, ragdoll: *const Ragdoll, frame: ?Frame) void {
    const ours = record.rock.any() or record.loose.any() or ragdoll.getLoose().len > 0 or jolt_standing.strengthOf(world, record) != null;
    const pose = (if (ours) posedNow(library, world, record) else null) orelse {
        record.looks = 0;
        return;
    };
    const stands = frame orelse Frame.of(world_matrices.worldOf(world, record.entity));
    record.earlier = record.drawn;
    for (0..record.entry.plan.count) |index| record.drawn[index] = stands.place(pose[index]);
    record.looks = @min(record.looks + 1, 2);
}

/// Whether what is drawn now stands somewhere else than what was a step ago,
/// and did not go there.
pub fn leapt(record: *const Record) bool {
    if (record.looks < 2) return true;
    const moved = math.length3(record.drawn[0].at - record.earlier[0].at)[0];
    return moved >= body_pose.teleport_distance or math.length3(rocking.turnBetween(record.earlier[0].turn, record.drawn[0].turn))[0] > snap_turn;
}

/// Give `record` its bodies where it is drawn, with the speed its bones had.
/// Told to fall since the animation last looked, it waits for the next step:
/// one pose has no speed.
fn startFalling(self: *JoltWorld, world: *World, library: *library_mod.Library, record: *Record, ragdoll: *Ragdoll) void {
    const entity = record.entity;
    const frame = Frame.of(world_matrices.worldOf(world, entity));
    var now: [max_parts]Place = @splat(.{});
    var before: ?[max_parts]Place = null;
    look(world, library, record, ragdoll, frame);
    if (record.fresh and ragdoll.time > 0) {
        // Found lying: a save, a player who came late.
        const pose = posedNow(library, world, record) orelse return;
        now = fromFields(record, ragdoll, frame, &pose);
    } else if (!lastDrawn(world, library, record, frame, record.frame, &now, &before)) return;
    world.removeComponent(entity, body_sample.BodyStart);

    keepStance(self, world, record, frame);
    // What hung loose falls with the rest, from where it hung.
    dropBodies(self, record);
    record.loose = .{};
    record.standing = .{};
    makeBodies(self, record, ragdoll, &now, if (before) |*earlier| earlier else null, record.entry.plan.every(), .fallen) catch |err| {
        dropBodies(self, record);
        sayNoBodies(self, record, "it can't fall and stands as it stood", err);
        ragdoll.clearState();
        return;
    };
    record.places = now;
    record.asked = false;
    record.retry = 0;
    record.lain = ragdoll.time;
    const wanted = underBody(record);
    record.written = carrierAt(world, record);
    record.offset = if (before == null and ragdoll.time > 0) math.vec3_zero else record.written - wanted;
    layDown(world, record);
    if (before != null) giveWay(self, record, &now);
    for (record.pushes[0..record.push_count]) |push| _ = applyPush(self, record, push, frame);
    record.push_count = 0;
}

/// The bodies have it from here on: its clips let go of the pose it was drawn
/// in, which is where the bodies are.
pub fn layDown(world: *World, record: *Record) void {
    const entity = record.entity;
    record.mode = .limp;
    record.looks = 0;
    record.rock = .{};
    record.shove = math.vec3_zero;
    record.still = 0;
    record.clip = null;
    // Its feet are its own again.
    if (world.getComponent(entity, foot_ik.Targets) != null) world.setComponent(entity, foot_ik.Targets, .{}) catch {};
    const matrix = world_matrices.worldOf(world, entity);
    const lies = poseOf(record, matrix);
    world.setComponent(entity, BodyPose, lies) catch {};
    world.setComponent(entity, body_pose.Began, .{ .laid = .{ .body = lies, .matrix = matrix } }) catch {};
    record.began = true;
}

/// Where the parts of a character are drawn, and where they were a step ago,
/// unless it was put somewhere else since: its model stands in `frame`, and
/// stood in `earlier_frame` then. False while that isn't known: the animation
/// looks when it is told to fall.
pub fn lastDrawn(world: *const World, library: *library_mod.Library, record: *const Record, frame: Frame, earlier_frame: Frame, now: *[max_parts]Place, before: *?[max_parts]Place) bool {
    if (record.looks == 2) {
        now.* = record.drawn;
        if (!leapt(record)) before.* = record.earlier;
        return true;
    }
    const start = world.getComponent(record.entity, body_sample.BodyStart) orelse return false;
    const pose = posedNow(library, world, record) orelse return false;
    var earlier: [max_parts]Place = @splat(.{});
    for (0..record.entry.plan.count) |index| {
        now[index] = frame.place(pose[index]);
        earlier[index] = earlier_frame.place(start.places[index]);
    }
    const moved = math.length3(now[0].at - earlier[0].at)[0];
    if (moved < body_pose.teleport_distance) before.* = earlier;
    return true;
}

/// The pose `record` is drawn in now, in the model's frame at rest.
pub fn posedNow(library: *library_mod.Library, world: *const World, record: *const Record) ?[max_parts]Place {
    if (isAnother(library, world, record)) return null;
    const mesh = body_sample.meshOf(world, record.entity) orelse return null;
    const loaded = library.get(mesh) orelse return null;
    return body_sample.placesOf(library.frameAllocator(), world, record.entity, loaded, record.entry, .shown);
}

/// How a body the component says is lying lies: the pelvis where it is, the
/// joints it knows bent as they are, the others as `pose` has them. Each turn
/// is made whole again: a hand is ten joints down, and Jolt takes only so much.
pub fn fromFields(record: *const Record, ragdoll: *const Ragdoll, frame: Frame, pose: []const Place) [max_parts]Place {
    const plan = &record.entry.plan;
    var out: [max_parts]Place = @splat(.{});
    var known: [max_parts]?Quat = @splat(null);
    for (ragdoll.list()) |joint| {
        if (joint.part < plan.count) known[joint.part] = turnFrom(joint.turn);
    }
    for (plan.list(), 0..) |*part, index| {
        if (part.above == no_part) {
            out[index] = .{ .at = body_plan.held(ragdoll.position), .turn = turnFrom(ragdoll.rotation) };
            continue;
        }
        const above = part.above;
        const back = limb_ik.conjugate(pose[above].turn);
        const turn = known[index] orelse math.qmul(pose[index].turn, back);
        const reach = math.rotate(back, pose[index].at - pose[above].at) * math.splat3(frame.scale);
        out[index] = .{ .at = out[above].at + math.rotate(out[above].turn, reach), .turn = zm.normalize4(math.qmul(turn, out[above].turn)) };
    }
    return out;
}

/// A turn out of a component: a hand or a stranger may have written it.
pub fn turnFrom(lanes: [4]f32) Quat {
    const turn: Quat = lanes;
    const length = zm.length4(turn)[0];
    if (!(length > 0.01) or !std.math.isFinite(length)) return math.qidentity;
    return turn / math.splat3(length);
}

/// Where what carries `record` stands.
pub fn carrierAt(world: *const World, record: *const Record) Vec {
    return body_plan.held(world_matrices.positionOf(world, record.carrier));
}

/// From here on what carries a limp body goes where the body goes, from where
/// it is now.
pub fn takeCarrier(self: *JoltWorld, world: *const World, record: *Record) void {
    keepStance(self, world, record, Frame.of(world_matrices.worldOf(world, record.entity)));
    record.written = carrierAt(world, record);
    record.offset = record.written - underBody(record);
}

/// Remember how the character and what carries it stand as it falls.
fn keepStance(self: *JoltWorld, world: *const World, record: *Record, frame: Frame) void {
    const at = carrierAt(world, record);
    record.stood = frame;
    record.carrier_turn = zm.normalize4(world_matrices.transformOf(world, record.carrier).rotation);
    record.carrier_reach = frame.at - at;
    record.feet = if (world.getComponent(record.carrier, CharacterBody)) |character|
        character.height * 0.5
    else
        heightOver(self, record, frame, at);
}

/// How high a carrier with no capsule stands: as it does over the ground that
/// is there. In the air, or on a step, it is what its body says, which has a
/// sole or a paw a little higher or lower than the model.
fn heightOver(self: *JoltWorld, record: *const Record, frame: Frame, at: Vec) f32 {
    const legs = record.entry.height * record.scale;
    const pelvis = frame.point(record.entry.plan.parts[0].origin);
    const by_body = at[1] - (pelvis[1] - legs);
    const ground = groundUnder(self, record, pelvis, 1.5 * legs) orelse return by_body;
    const stands = at[1] - ground;
    return if (@abs(stands - by_body) < 0.1 * legs) stands else by_body;
}

/// Where the carrier stands over the body: over the pelvis, its feet at the
/// lowest of the body.
fn underBody(record: *const Record) Vec {
    const pelvis = record.places[0].at;
    return math.vec3(pelvis[0], getting_up.lowest(record.entry, record.places[0..record.entry.plan.count], record.scale) + record.feet, pelvis[2]);
}

/// The shape of part `index`, made the first time. The record owns it.
pub fn shapeOf(record: *Record, index: usize) !*zphy.Shape {
    if (record.shapes[index]) |shape| return shape;
    const part = &record.entry.plan.parts[index];
    const scale = record.scale;
    const inner = switch (part.shape) {
        .capsule => (try zphy.CapsuleShapeSettings.create(@max(part.half[1] * scale, least_size), @max(part.radius * scale, least_size))).asShapeSettings(),
        .sphere => (try zphy.SphereShapeSettings.create(@max(part.radius * scale, least_size))).asShapeSettings(),
        .box => box: {
            const half = [3]f32{ @max(part.half[0] * scale, least_size), @max(part.half[1] * scale, least_size), @max(part.half[2] * scale, least_size) };
            const settings = try zphy.BoxShapeSettings.create(half);
            settings.setConvexRadius(@min(0.02, 0.25 * @min(half[0], half[1], half[2])));
            break :box settings.asShapeSettings();
        },
    };
    defer inner.release();
    const middle = part.middle * math.splat3(scale);
    const placed = try zphy.DecoratedShapeSettings.createRotatedTranslated(inner, part.turn, .{ middle[0], middle[1], middle[2] });
    defer placed.asShapeSettings().release();
    record.shapes[index] = try placed.asShapeSettings().createShape();
    return record.shapes[index].?;
}

const least_size: f32 = 0.002;

/// Steps a character that stands waits before it asks the simulation for its
/// bodies again, when there was no room for them.
pub const crowded_steps: u8 = 60;

/// What a character's bodies are to the rest of the world.
pub const Kind = enum {
    /// It fell: the parts are met, and told of.
    fallen,
    /// Its clips play, and what they have not is there on its own account.
    live,
    /// It stands by its own strength: all of it is live, and walks.
    standing,
};

/// Say what `record` does now that it has no bodies. That the simulation has no room
/// for them it says of the first alone, until the world begins anew.
pub fn sayNoBodies(self: *JoltWorld, record: *const Record, does: []const u8, err: anyerror) void {
    if (err != error.TooManyBodies) return log.warn("entity {d}: {s} ({s})", .{ record.entity, does, @errorName(err) });
    if (self.warned_full) return;
    self.warned_full = true;
    const parts = @max(record.entry.plan.count, 1);
    log.warn("entity {d}: {s}: the simulation is full. It has room for {d} bodies, and every part of a character that falls is one: {d} here, so {d} like this one can lie at once, less what else there is. Take away some that lie before more fall; the others this happens to are not named", .{
        record.entity, does, JoltWorld.max_bodies, parts, JoltWorld.max_bodies / (parts + 1),
    });
}

/// Put a character in the simulation where `now` has its parts, moving as they
/// moved since `before`, a step ago. It moves the parts of `free`; the others
/// go where the clips take them.
pub fn makeBodies(self: *JoltWorld, record: *Record, ragdoll: *const Ragdoll, now: *const [max_parts]Place, before: ?*const [max_parts]Place, free: PartSet, kind: Kind) !void {
    const plan = &record.entry.plan;
    const table = &self.skeletons;
    if (self.bodies.count() + self.characters.count() + self.static_meshes.count() + table.body_count + plan.count > JoltWorld.max_bodies) return error.TooManyBodies;
    try self.body_to_entity.ensureUnusedCapacity(self.allocator, plan.count);

    const group = glue.JPC_ZG_PartGroup_Create(plan.count, &self.crowd);
    record.group = group;
    keepApart(record, now, if (kind == .standing) record.loose.wanted else plan.every());

    const bodies = self.system.getBodyInterfaceMut();
    const asleep = ragdoll.settled;
    record.free = free;
    for (plan.list(), 0..) |*part, index| {
        const moves = free.isSet(index);
        const layer = switch (kind) {
            .fallen => jolt_world.ObjectLayer.part,
            .live => if (moves) jolt_world.ObjectLayer.live_part else jolt_world.ObjectLayer.held_part,
            .standing => standingLayer(record, index),
        };
        const shape = try shapeOf(record, index);
        const middle = part.middle * math.splat3(record.scale);
        var linear = math.vec3_zero;
        var spin = math.vec3_zero;
        if (before) |earlier| {
            linear = atMost((now[index].point(middle) - earlier[index].point(middle)) / math.splat3(step_seconds), most_speed);
            spin = atMost(rocking.turnBetween(earlier[index].turn, now[index].turn) / math.splat3(step_seconds), most_spin);
        }
        const at = now[index].at;
        const body = try bodies.createBody(.{
            .position = .{ at[0], at[1], at[2], 1 },
            .rotation = now[index].turn,
            .linear_velocity = .{ linear[0], linear[1], linear[2], 0 },
            .angular_velocity = .{ spin[0], spin[1], spin[2], 0 },
            .shape = shape,
            .motion_type = if (moves) .dynamic else .kinematic,
            .object_layer = jolt_world.ObjectLayer.pack(layer, record.layer),
            .collision_group = .{ .filter = group, .group_id = record.entity, .sub_group_id = @intCast(index) },
            .user_data = record.carrier,
            .friction = if (kind == .standing) standing_friction else part_friction,
            .linear_damping = base_linear_damping,
            .angular_damping = base_angular_damping,
            // A hand is small, and a floor may be one triangle thick.
            .motion_quality = .linear_cast,
            .override_mass_properties = .calc_inertia,
            .mass_properties_override = .{ .mass = @max(part.mass * record.heavier, 0.001) },
            .inertia_multiplier = slowerToTurn(part, record.scale),
        });
        const id = body.getId();
        bodies.addBody(id, if (asleep) .dont_activate else .activate);
        record.parts[index] = .{ .id = id, .body = body };
        record.count = @intCast(index + 1);
        table.body_count += 1;
        // What a live part touches is told to nobody, so nobody looks it up.
        if (kind == .fallen) self.body_to_entity.putAssumeCapacity(@backingInt(id), .{ .entity = record.carrier, .body = body, .part = @intCast(index), .owner = record.entity });
    }
    self.broad_phase_ready = false;
    record.calm = 0;
    weightUnder(record, math.length3(self.gravity)[0]);
    for (plan.list(), 0..) |*part, index| {
        // Of one that fell any part may come to be free, or to be told.
        if (part.above == no_part or !(free.isSet(index) or kind == .fallen)) continue;
        const range = widened(record, index, now);
        if (range.wide) record.wide.set(index);
        record.ranges[index] = range;
        const desc = limbOf(part, now[part.above], now[index], range, ragdoll.stiffness * record.weights[index]);
        record.joints[index] = glue.JPC_ZG_Limb_Create(@ptrCast(self.system), @ptrCast(record.parts[part.above].body), @ptrCast(record.parts[index].body), &desc) orelse return error.OutOfMemory;
    }
}

/// What a part of one that stands by its strength is to the world.
pub fn standingLayer(record: *const Record, index: usize) u32 {
    const walks = record.entry.walks.isSet(index) and !record.loose.wanted.isSet(index);
    return if (walks) jolt_world.ObjectLayer.walking_part else jolt_world.ObjectLayer.live_part;
}

fn atMost(value: Vec, most: f32) Vec {
    const length = math.length3(value)[0];
    if (!std.math.isFinite(length)) return math.vec3_zero;
    return if (length > most) value * math.splat3(most / length) else value;
}

/// A thin part spins up at the least touch, and shakes the heavier one it
/// hangs from: it turns as one with some bulk would.
fn slowerToTurn(part: *const body_plan.Placed, scale: f32) f32 {
    const across = scale * switch (part.shape) {
        .capsule, .sphere => part.radius,
        .box => @min(part.half[0], part.half[1], part.half[2]),
    };
    return std.math.clamp(0.09 / @max(across, 1e-3), 1, 4);
}

/// Which parts pass through each other: what the body says, what overlaps in
/// `now` until that has come apart, and any two that are not of `meets`.
pub fn keepApart(record: *Record, now: *const [max_parts]Place, meets: PartSet) void {
    const group = record.group orelse return;
    const plan = &record.entry.plan;
    var local: [max_parts]Place = @splat(.{});
    const frame = Frame{ .scale = record.scale };
    for (0..plan.count) |index| local[index] = frame.within(now[index]);
    const over = plan.overlaps(&local, 0.004);
    for (0..plan.count) |index| {
        record.apart[index] = .empty;
        for (0..index) |other| {
            const never = plan.through[index].isSet(other) or !(meets.isSet(index) or meets.isSet(other));
            const later = !never and over[index].isSet(other);
            glue.JPC_ZG_PartGroup_SetCollide(group, @intCast(index), @intCast(other), !(never or later));
            if (later) record.apart[index].set(other);
        }
    }
}

/// How far a joint may bend from the middle of its range, radians.
pub const Range = struct { bend: f32 = 0, side: f32 = 0, twist: [2]f32 = .{ 0, 0 }, wide: bool = false };

fn rangeOf(joint: *const body_plan.Joint) Range {
    return .{
        .bend = @max((joint.bend[1] - joint.bend[0]) * 0.5, 0),
        .side = @max((joint.side[1] - joint.side[0]) * 0.5, 0),
        .twist = joint.twist,
    };
}

/// The range of part `index`'s joint, wide enough for how it is bent in
/// `places`: a joint that starts past its end would be thrown back by it.
fn widened(record: *const Record, index: usize, places: []const Place) Range {
    const part = &record.entry.plan.parts[index];
    var range = rangeOf(&part.joint);
    const bent = fromMiddle(&part.joint, math.qmul(places[index].turn, limb_ik.conjugate(places[part.above].turn)));
    const bend = @abs(bent.bend) + pose_room;
    const side = @abs(bent.side) + pose_room;
    // The two are one oval: inside both is not enough.
    const inside = square(bend / @max(range.bend, 1e-3)) + square(side / @max(range.side, 1e-3)) <= 1;
    if (!inside) {
        range.side = @min(@max(range.side, side * 1.5), widest);
        range.bend = @min(@max(range.bend, bend / @sqrt(1 - square(side / range.side))), widest);
        range.wide = true;
    }
    if (bent.twist - pose_room < range.twist[0]) {
        range.twist[0] = @max(bent.twist - pose_room, -widest);
        range.wide = true;
    }
    if (bent.twist + pose_room > range.twist[1]) {
        range.twist[1] = @min(bent.twist + pose_room, widest);
        range.wide = true;
    }
    return range;
}

fn square(value: f32) f32 {
    return value * value;
}

/// How far a joint turned by `turn` from rest is bent from the middle of its range.
fn fromMiddle(joint: *const body_plan.Joint, turn: Quat) body_plan.Bent {
    const middle = joint.middle();
    const there = body_plan.Joint{
        .along = math.rotate(middle, joint.along),
        .across = math.rotate(middle, joint.across),
        .square = math.rotate(middle, joint.square),
    };
    return there.bentBy(math.qmul(limb_ik.conjugate(middle), turn));
}

fn limbOf(part: *const body_plan.Placed, above: Place, own: Place, range: Range, holds: f32) glue.LimbDesc {
    const joint = &part.joint;
    const middle = joint.middle();
    return .{
        .point = limb_ik.lanesOf(own.at),
        .along1 = limb_ik.lanesOf(math.rotate(above.turn, math.rotate(middle, joint.along))),
        .across1 = limb_ik.lanesOf(math.rotate(above.turn, math.rotate(middle, joint.across))),
        .along2 = limb_ik.lanesOf(math.rotate(own.turn, joint.along)),
        .across2 = limb_ik.lanesOf(math.rotate(own.turn, joint.across)),
        .bend = range.bend,
        .side = range.side,
        .twist_min = range.twist[0],
        .twist_max = range.twist[1],
        .friction = holds,
        .velocity_steps = joint_velocity_steps,
        .position_steps = joint_position_steps,
    };
}

/// A leg that is straight holds up what stands on it, limp or not, and the
/// character would bow over its legs before it went down. The knee gives way
/// first: a leg's joint that folds one way only, and is straight with the
/// weight over it, starts to fold.
pub fn giveWay(self: *JoltWorld, record: *const Record, now: *const [max_parts]Place) void {
    const plan = &record.entry.plan;
    for (plan.list(), 0..) |*lower, index| {
        if (lower.above == no_part or plan.parts[lower.above].above == no_part) continue;
        const region = record.entry.regions[index];
        if (region != .left_leg and region != .right_leg) continue;
        const folds: f32 = if (lower.joint.bend[0] > -one_way and lower.joint.bend[1] > folds_far)
            1
        else if (lower.joint.bend[1] < one_way and lower.joint.bend[0] < -folds_far)
            -1
        else
            continue;
        const upper_turn = now[lower.above].turn;
        const bent = lower.joint.bentBy(math.qmul(now[index].turn, limb_ik.conjugate(upper_turn)));
        if (bent.bend * folds > straight_leg) continue;

        const hip = now[lower.above].at;
        const knee = now[index].at;
        const ankle = for (plan.list(), 0..) |*part, below| {
            if (part.above == index) break now[below].at;
        } else now[index].point(lower.joint.along * math.splat3(lower.farthest() * record.scale));
        const upper_length = math.length3(knee - hip)[0];
        const lower_length = math.length3(ankle - knee)[0];
        if (!(@min(upper_length, lower_length) > 1e-3)) continue;
        if (hip[1] - ankle[1] < 0.8 * (upper_length + lower_length)) continue;

        // The knee goes forward: the upper half turns about the hip, the lower
        // one about the ankle.
        const share: f32 = if (region == .left_leg) 1 else second_knee;
        const speed = give_way * share * @sqrt(math.length3(self.gravity)[0] * upper_length);
        const across = math.rotate(upper_turn, lower.joint.across) * math.splat3(folds * speed);
        turnMore(record, lower.above, -across / math.splat3(upper_length), hip, now);
        turnMore(record, index, across / math.splat3(lower_length), ankle, now);
    }
}

/// Add `spin` to part `index`, about `pivot`.
fn turnMore(record: *const Record, index: usize, spin: Vec, pivot: Vec, now: *const [max_parts]Place) void {
    const body = record.parts[index].body;
    const middle = now[index].point(record.entry.plan.parts[index].middle * math.splat3(record.scale));
    const linear = vecOf(body.getLinearVelocity()) + math.cross3(spin, middle - pivot);
    giveSpeeds(body, linear, vecOf(body.getAngularVelocity()) + spin);
}

/// Give a part these speeds, as far as the simulation lets a body go: a light
/// bone hit at its end would turn faster than that.
pub fn giveSpeeds(body: *zphy.Body, linear: Vec, angular: Vec) void {
    body.setLinearVelocityClamped(.{ linear[0], linear[1], linear[2] });
    body.setAngularVelocityClamped(.{ angular[0], angular[1], angular[2] });
}

pub fn vecOf(lanes: [3]f32) Vec {
    return math.vec3(lanes[0], lanes[1], lanes[2]);
}

/// What hangs from each joint: the torque its weight has on it at rest, level
/// (what a joint that holds it all would need), and how it resists being turned.
fn weightUnder(record: *Record, gravity: f32) void {
    const plan = &record.entry.plan;
    var masses: [max_parts]f32 = @splat(0);
    var moments: [max_parts]Vec = @splat(math.vec3_zero);
    var squares: [max_parts]f32 = @splat(0);
    var index: usize = plan.count;
    while (index > 0) {
        index -= 1;
        const part = &plan.parts[index];
        const mass = part.mass * record.heavier;
        const middle = part.origin + part.middle;
        const wide = part.farthest() - math.length3(part.middle)[0];
        masses[index] += mass;
        moments[index] += middle * math.splat3(mass);
        // Its own spread, as a rod's as long as it is.
        squares[index] += mass * (math.dot3(middle, middle)[0] + wide * wide / 3 * slowerToTurn(part, record.scale));
        const reach = math.length3(moments[index] / math.splat3(@max(masses[index], 1e-6)) - part.origin)[0];
        record.levers[index] = masses[index] * reach * record.scale;
        record.weights[index] = record.levers[index] * gravity;
        const about = squares[index] - 2 * math.dot3(part.origin, moments[index])[0] + masses[index] * math.dot3(part.origin, part.origin)[0];
        record.inertias[index] = @max(about, 0) * record.scale * record.scale;
        if (part.above != no_part) {
            masses[part.above] += masses[index];
            moments[part.above] += moments[index];
            squares[part.above] += squares[index];
        }
    }
}

// ─── Pushes ─────────────────────────────────────────────────────────────────

/// Push part `part` of a limp body, or keep the push for the next step, which
/// rocks one that stands and takes one that falls along
/// (`PhysicsWorld.pushPart`). False when no character is there.
pub fn pushPart(self: *JoltWorld, entity: Entity, part: u8, impulse: Vec, point: ?Vec) bool {
    const table = &self.skeletons;
    // Not known yet, or about to be made again of a file that changed.
    const record = (if (table.isStale()) null else table.find(entity)) orelse {
        if (table.early_count == max_pushes) return false;
        table.early[table.early_count] = .{ .entity = entity, .part = part, .impulse = impulse, .point = point };
        table.early_count += 1;
        return true;
    };
    if (part >= record.entry.plan.count) return false;
    // What is said elsewhere isn't pushed here.
    if (record.led) return true;
    if (record.mode == .limp) {
        _ = applyPush(self, record, pushOn(record, part, impulse, point), record.frame);
    } else keepPush(record, part, impulse, point);
    return true;
}

/// Push the part of a standing character nearest `point`, in the world. False
/// when none stands there with a body.
pub fn rockNear(self: *JoltWorld, entity: Entity, impulse: Vec, point: Vec) bool {
    if (self.skeletons.records.count() == 0 or self.skeletons.isStale()) return false;
    const record = self.skeletons.find(entity) orelse return false;
    if (record.led) return true;
    const places = part_queries.placesNow(self, record) orelse return false;
    keepPush(record, @intCast(nearestPart(record, &places, point)), impulse, point);
    return true;
}

/// Whether what lately pushed the standing character `entity` is or carries
/// knocks it over. Null for one that isn't known yet.
pub fn knocksOver(self: *const JoltWorld, entity: Entity, ragdoll: *const Ragdoll) ?bool {
    if (self.skeletons.isStale()) return null;
    const record = self.skeletons.find(entity) orelse return null;
    return !record.led and jolt_rocking.knocks(self, record, ragdoll);
}

/// Whether `entity` was asked to get up and lies on for want of room.
pub fn lacksRoom(self: *const JoltWorld, entity: Entity) bool {
    const record = self.skeletons.find(entity) orelse return false;
    return record.mode == .limp and record.asked;
}

fn pushOn(record: *const Record, part: u8, impulse: Vec, point: ?Vec) Push {
    return .{ .part = part, .impulse = impulse, .point = if (point) |at| record.frame.pointWithin(at) else null };
}

/// A push for the next step. Past the most, what one more adds is only how
/// hard it was pushed: it is one too many to tell apart.
fn keepPush(record: *Record, part: u8, impulse: Vec, point: ?Vec) void {
    record.shove += impulse / math.splat3(@max(record.entry.mass * record.heavier, 1e-3));
    if (record.push_count == max_pushes) return;
    record.pushes[record.push_count] = pushOn(record, part, impulse, point);
    record.push_count += 1;
}

/// The most a push changes the speed of the part it meets, m/s. What is left of
/// a harder one goes on into the part that one hangs from, and from the pelvis
/// into all of it: a shot in the arm throws the body and doesn't whip the arm
/// about it.
const part_gains: f32 = 4;

/// Push a part that has a body. `frame` is the character's. A part the clips
/// hold is moved by no push: what is left of one that comes to it is handed back.
pub fn applyPush(self: *JoltWorld, record: *const Record, push: Push, frame: Frame) ?Push {
    if (push.part >= record.count) return null;
    var index: usize = push.part;
    var point = pushedAt(record, index, placeOf(record, index), push, frame);
    var left = push.impulse;
    while (record.free.isSet(index)) {
        const part = record.parts[index];
        const planned = &record.entry.plan.parts[index];
        const hard = math.length3(left)[0];
        const most = part_gains * planned.mass * record.heavier;
        const share = if (hard > most) most / hard else 1;
        const taken = left * math.splat3(share);
        self.system.getBodyInterfaceMut().activate(part.id);
        part.body.addImpulseAtPosition(.{ taken[0], taken[1], taken[2] }, .{ point[0], point[1], point[2] });
        if (share == 1) return null;
        left -= taken;
        if (planned.above == body_plan.no_part) {
            gainAll(self, record, left);
            return null;
        }
        point = placeOf(record, index).at;
        index = planned.above;
    }
    return .{ .part = @intCast(index), .impulse = left, .point = frame.pointWithin(point) };
}

/// Where in the world `push` meets part `index`, which is at `place`: no farther
/// from its middle than the part reaches. A shot that was seen some ticks ago
/// met it where it was then (docs/NETWORKING.md → "Lag compensation").
pub fn pushedAt(record: *const Record, index: usize, place: Place, push: Push, frame: Frame) Vec {
    const part = &record.entry.plan.parts[index];
    const middle = place.point(part.middle * math.splat3(record.scale));
    const off = frame.point(push.point orelse return middle) - middle;
    const reach = (part.farthest() - math.length3(part.middle)[0]) * record.scale;
    return middle + off * math.splat3(@min(reach / @max(math.length3(off)[0], 1e-6), 1));
}

/// Where the simulation has the body of part `index`.
fn placeOf(record: *const Record, index: usize) Place {
    const position = record.parts[index].body.getPosition();
    return .{ .at = math.vec3(@floatCast(position[0]), @floatCast(position[1]), @floatCast(position[2])), .turn = record.parts[index].body.getRotation() };
}

/// Every part of a limp body gains the same speed of `impulse`.
fn gainAll(self: *JoltWorld, record: *const Record, impulse: Vec) void {
    var mass: f32 = 0;
    for (record.entry.plan.list()) |*part| mass += part.mass * record.heavier;
    const gained = impulse / math.splat3(@max(mass, 1e-3));
    for (record.parts[0..record.count]) |part| {
        self.system.getBodyInterfaceMut().activate(part.id);
        giveSpeeds(part.body, vecOf(part.body.getLinearVelocity()) + gained, vecOf(part.body.getAngularVelocity()));
    }
}

/// The record of the character that `entity` is or carries, while its body has
/// it.
fn limpRecord(self: *const JoltWorld, entity: Entity) ?*Record {
    if (self.skeletons.body_count == 0) return null;
    const record = self.skeletons.find(entity) orelse return null;
    return if (record.mode == .limp and record.count > 0) record else null;
}

/// `PhysicsWorld.partCounts`.
pub fn partCounts(self: *const JoltWorld) struct { u32, u32 } {
    var moving: u32 = 0;
    for (self.skeletons.order.items) |record| {
        for (record.parts[0..record.count]) |part| moving += @intFromBool(part.body.isActive());
    }
    return .{ @intCast(self.skeletons.body_count), moving };
}

/// Whether `entity`'s body is what a push on it moves.
pub fn isLimp(self: *const JoltWorld, entity: Entity) bool {
    return limpRecord(self, entity) != null;
}

/// The record of a limp body that is moved from here.
fn ownRecord(self: *const JoltWorld, entity: Entity) ?*Record {
    const record = limpRecord(self, entity) orelse return null;
    return if (record.led) null else record;
}

/// Add `impulse` to a limp body as a whole: every part gains the same speed.
pub fn pushAll(self: *JoltWorld, entity: Entity, impulse: Vec) void {
    gainAll(self, ownRecord(self, entity) orelse return, impulse);
}

/// Add `impulse` at a point in the world to the part of a limp body nearest it.
pub fn pushNear(self: *JoltWorld, entity: Entity, impulse: Vec, point: Vec) void {
    const record = ownRecord(self, entity) orelse return;
    _ = applyPush(self, record, pushOn(record, @intCast(nearestPart(record, &record.places, point)), impulse, point), record.frame);
}

/// The part whose middle is nearest `point`, both in the world.
fn nearestPart(record: *const Record, places: []const Place, point: Vec) usize {
    var nearest: usize = 0;
    var least: f32 = std.math.inf(f32);
    for (record.entry.plan.list(), 0..) |*part, index| {
        const middle = places[index].point(part.middle * math.splat3(record.scale));
        const distance = math.length3(middle - point)[0] - part.farthest() * record.scale * 0.5;
        if (distance < least) {
            least = distance;
            nearest = index;
        }
    }
    return nearest;
}

/// Give every part of a limp body the same speed, m/s, and no spin.
pub fn setSpeed(self: *JoltWorld, entity: Entity, speed: Vec) void {
    const record = ownRecord(self, entity) orelse return;
    for (record.parts[0..record.count]) |part| {
        self.system.getBodyInterfaceMut().activate(part.id);
        giveSpeeds(part.body, speed, math.vec3_zero);
    }
}

/// How fast a limp body goes as a whole, m/s, or null while it isn't one.
pub fn speedOf(self: *const JoltWorld, entity: Entity) ?Vec {
    const record = limpRecord(self, entity) orelse return null;
    var moved = math.vec3_zero;
    var mass: f32 = 0;
    for (record.parts[0..record.count], record.entry.plan.list()) |part, *placed| {
        const speed = part.body.getLinearVelocity();
        moved += math.vec3(speed[0], speed[1], speed[2]) * math.splat3(placed.mass);
        mass += placed.mass;
    }
    return moved / math.splat3(@max(mass, 1e-6));
}

/// Move a limp body by `delta` as it is, its speeds kept.
pub fn shift(self: *JoltWorld, entity: Entity, delta: Vec) void {
    const record = ownRecord(self, entity) orelse return;
    // What carries it follows at the write-back, as with any other body.
    shiftParts(self, record, delta);
}

pub fn shiftParts(self: *JoltWorld, record: *Record, delta: Vec) void {
    const bodies = self.system.getBodyInterfaceMut();
    for (record.parts[0..record.count]) |part| {
        const at = part.body.getPosition();
        const x: f32 = @floatCast(at[0]);
        const y: f32 = @floatCast(at[1]);
        const z: f32 = @floatCast(at[2]);
        bodies.setPosition(part.id, .{ x + delta[0], y + delta[1], z + delta[2] }, .activate);
        self.broad_phase_ready = false;
    }
    for (record.places[0..record.entry.plan.count]) |*held| held.at += delta;
}

/// Before the simulation is made again out of the world (the floating origin
/// moved): every joint of every limp body into its component, and how fast its
/// parts go, for `restoreSpeeds` after. Caller frees.
pub fn keepSpeeds(self: *JoltWorld, allocator: std.mem.Allocator, world: *World) error{OutOfMemory}![]types.FallenSpeeds {
    var out: std.ArrayList(types.FallenSpeeds) = .empty;
    errdefer out.deinit(allocator);
    for (self.skeletons.order.items) |record| {
        if (record.mode != .limp or record.count == 0 or record.led) continue;
        const ragdoll = world.getComponentMut(record.entity, Ragdoll) orelse continue;
        keepJoints(record, ragdoll, .all);
        var speeds = types.FallenSpeeds{ .entity = record.entity, .count = record.count };
        for (record.parts[0..record.count], 0..) |part, index| {
            speeds.linear[index] = part.body.getLinearVelocity();
            speeds.angular[index] = part.body.getAngularVelocity();
        }
        try out.append(allocator, speeds);
    }
    return out.toOwnedSlice(allocator);
}

/// The speeds `keepSpeeds` took, onto the bodies made since.
pub fn restoreSpeeds(self: *JoltWorld, kept: []const types.FallenSpeeds) void {
    for (kept) |*speeds| {
        const record = ownRecord(self, speeds.entity) orelse continue;
        if (record.count != speeds.count) continue;
        for (record.parts[0..record.count], 0..) |part, index| giveSpeeds(part.body, vecOf(speeds.linear[index]), vecOf(speeds.angular[index]));
    }
}

/// How the character that `entity` is or carries is, before a call that may push
/// it (`PhysicsWorld.heldOf`). Null when none is known there, or its word comes
/// from elsewhere.
pub fn heldOf(self: *const JoltWorld, entity: Entity) ?types.HeldCharacter {
    const record = self.skeletons.find(entity) orelse return null;
    if (record.led) return null;
    var held = types.HeldCharacter{
        .entity = record.entity,
        .shove = record.shove,
        .push_count = record.push_count,
        .count = if (record.mode == .limp) record.count else 0,
    };
    for (record.parts[0..held.count], held.parts[0..held.count], held.awake[0..held.count]) |part, *state, *awake| {
        const size = glue.JPC_ZG_Body_SaveState(part.body, &state.bytes, state.bytes.len);
        std.debug.assert(size <= state.bytes.len);
        state.len = @intCast(size);
        awake.* = part.body.isActive();
    }
    return held;
}

/// Make it be as `heldOf` found it, with no step in between.
pub fn putHeld(self: *JoltWorld, held: *const types.HeldCharacter) void {
    const record = self.skeletons.records.get(held.entity) orelse return;
    // Only a step takes a push away, so those that came since are the last.
    record.push_count = @min(record.push_count, held.push_count);
    record.shove = held.shove;
    if (record.mode != .limp or record.count != held.count) return;
    const bodies = self.system.getBodyInterfaceMut();
    // The last one that was woken sleeps first: the others stay in their order.
    var index: usize = record.count;
    while (index > 0) {
        index -= 1;
        const part = record.parts[index];
        if (!held.awake[index]) bodies.deactivate(part.id);
        // Its speeds to the bit, and how long it has lain still: waking a body
        // begins that anew.
        const state = &held.parts[index];
        std.debug.assert(glue.JPC_ZG_Body_RestoreState(part.body, &state.bytes, state.len));
    }
}

/// How many pushes wait for characters that aren't known yet.
pub fn earlyPushes(self: *const JoltWorld) u8 {
    return self.skeletons.early_count;
}

/// Nothing was asked since `earlyPushes` said `early`: later pushes on characters
/// that aren't known yet go, and so does every pose a query read.
pub fn forgetAsked(self: *JoltWorld, early: u8) void {
    const table = &self.skeletons;
    table.early_count = @min(table.early_count, early);
    var records = table.records.valueIterator();
    while (records.next()) |record| record.*.posed = null;
}

/// A place the game gave what carries a limp body since the last step moves
/// the body there: a script that puts it back at the start, a gizmo.
fn carryAlong(self: *JoltWorld, world: *const World, record: *Record, ragdoll: *Ragdoll) void {
    const at = carrierAt(world, record);
    const delta = at - record.written;
    const distance = math.length3(delta)[0];
    if (!std.math.isFinite(distance) or distance < 1e-4) return;
    shiftParts(self, record, delta);
    record.written = at;
    if (distance > put_distance) ragdoll.puts +%= 1;
}

/// And one put elsewhere on its way up goes on there: it comes out of the pose it
/// lay in, which is in the world.
fn carryRise(self: *JoltWorld, world: *const World, record: *Record, ragdoll: *Ragdoll) void {
    const before = record.written;
    carryAlong(self, world, record, ragdoll);
    ragdoll.position += record.written - before;
}

/// Before the solver: a body that lies still comes to rest, so it sleeps.
pub fn beforeStep(self: *JoltWorld, dt: f32) void {
    self.skeletons.stepped = dt;
    for (self.skeletons.order.items) |record| {
        if (record.mode == .loose) jolt_loose.beforeStep(self, record, dt);
        if (record.mode == .standing) jolt_standing.beforeStep(self, record, dt);
        if (record.mode != .limp) continue;
        // What it is told goes there, and what hangs from it follows.
        if (record.led) jolt_loose.beforeStep(self, record, dt);
        const calm = std.math.clamp((record.still - calm_after) / calm_takes, 0, 1);
        if (calm == record.calm) continue;
        record.calm = calm;
        const world = self.skeletons.world orelse continue;
        const ragdoll = world.getComponent(record.entity, Ragdoll) orelse continue;
        setCalm(record, ragdoll.stiffness);
    }
}

/// Hold and slow the body as far as it has come to rest (`Record.calm`), over
/// what its limp joints hold.
pub fn setCalm(record: *const Record, stiffness: f32) void {
    const damping = std.math.lerp(base_angular_damping, most_damping, record.calm);
    for (record.parts[0..record.count], 0..) |part, index| {
        const motion = part.body.getMotionPropertiesMut();
        motion.setAngularDamping(damping);
        motion.setLinearDamping(base_linear_damping + (damping - base_angular_damping) * 0.5);
        const joint = record.joints[index] orelse continue;
        glue.JPC_ZG_Limb_SetFriction(joint, std.math.lerp(stiffness, @max(stiffness, calm_holds), record.calm) * record.weights[index]);
    }
}

// ─── After the step ─────────────────────────────────────────────────────────

/// The last thing of `JoltWorld.writeBack`: what the step made of every
/// character goes to its component, its carrier and its pose.
pub fn writeBack(self: *JoltWorld, world: *World) void {
    const dt = self.skeletons.stepped;
    self.skeletons.stepped = 0;
    if (!(dt > 0)) return;
    for (self.skeletons.order.items) |record| {
        switch (record.mode) {
            .animated, .loose => afterClipsStep(self, world, record, dt),
            .standing => {
                const ragdoll = world.getComponentMut(record.entity, Ragdoll) orelse continue;
                jolt_standing.afterStep(self, world, record, ragdoll, dt);
            },
            .limp => if (record.led) jolt_told.afterStep(self, world, record, dt) else afterFallingStep(world, record, dt),
            .rising => {
                afterRisingStep(self, world, record, dt);
                record.written = carrierAt(world, record);
            },
        }
    }
}

/// Its clips play, and over them goes what a push rocks and what hangs loose.
fn afterClipsStep(self: *JoltWorld, world: *World, record: *Record, dt: f32) void {
    const had = record.rock.any() or record.loose.any();
    jolt_rocking.forget(record, dt);
    if (!had) return;
    const ragdoll = world.getComponent(record.entity, Ragdoll) orelse return;
    const root = &record.entry.import_root;
    var pose = BodyPose{ .count = record.entry.plan.count, .root = .{ root[0], root[1], root[2], root[3] } };
    for (record.entry.plan.list(), 0..) |*part, index| pose.bones[index] = part.bone;
    const rocks = jolt_rocking.afterStep(self, world, record, dt, &pose);
    const hangs = jolt_loose.afterStep(self, record, ragdoll, dt, &pose);
    record.posed = null;
    // One that is about to hang stays as it is until it does.
    if (!rocks and !hangs and record.loose.any()) return;
    if (rocks or hangs) world.setComponent(record.entity, BodyPose, pose) catch {} else world.removeComponent(record.entity, BodyPose);
}

fn afterFallingStep(world: *World, record: *Record, dt: f32) void {
    const ragdoll = world.getComponentMut(record.entity, Ragdoll) orelse return;
    if (record.began) record.began = false else world.removeComponent(record.entity, body_pose.Began);
    var awake = false;
    for (record.parts[0..record.count]) |part| awake = awake or part.body.isActive();
    if (!awake and ragdoll.settled and followed(world, record)) {
        // Nothing moved: nothing is written, so nothing is sent either.
        waitToRise(record, ragdoll, dt);
        return;
    }
    readPlaces(record);
    measureStillness(record, dt);
    letJointsIn(record, dt);
    comeApart(record);

    ragdoll.time += dt;
    record.lain = ragdoll.time;
    ragdoll.position = record.places[0].at;
    ragdoll.rotation = record.places[0].turn;
    ragdoll.settled = !awake;
    ragdoll.side = getting_up.sideOf(record.entry, record.places[0].turn);
    // All of them as it comes to rest: another machine has its last moments to
    // lay the others as they lie here. And of one that was thrown.
    const is_thrown = math.length3(record.pelvis_speed)[0] > thrown_speed;
    keepJoints(record, ragdoll, if (ragdoll.settled or record.still >= calm_after or is_thrown) .all else .carrying);

    follow(world, record, dt);
    world.setComponent(record.entity, BodyPose, poseOf(record, world_matrices.worldOf(world, record.entity))) catch {};
    waitToRise(record, ragdoll, dt);
}

/// Whether the carrier is still where the body put it.
fn followed(world: *const World, record: *const Record) bool {
    return math.length3(carrierAt(world, record) - record.written)[0] < 1e-5;
}

fn waitToRise(record: *Record, ragdoll: *const Ragdoll, dt: f32) void {
    if (ragdoll.settled) record.still += dt;
    record.retry -|= 1;
}

/// Whether it looks for room to stand in this step: it was asked to get up, or
/// has lain still for as long as it should. One a film has waits for its word.
fn isDue(record: *const Record, ragdoll: *const Ragdoll) bool {
    if (record.held_down or record.retry > 0 or ragdoll.heldAs() != .free) return false;
    return record.asked or (ragdoll.get_up_after > 0 and record.still >= ragdoll.get_up_after);
}

/// Where the simulation has the parts it moves.
pub fn readPlaces(record: *Record) void {
    for (record.parts[0..record.count], record.places[0..record.count], 0..) |part, *place, index| {
        if (!record.free.isSet(index)) continue;
        const position = part.body.getPosition();
        place.* = .{
            .at = math.vec3(@floatCast(position[0]), @floatCast(position[1]), @floatCast(position[2])),
            .turn = part.body.getRotation(),
        };
    }
}

/// How long it has lain still: its parts against each other, and the pelvis
/// not falling.
pub fn measureStillness(record: *Record, dt: f32) void {
    const first = record.parts[0].body.getLinearVelocity();
    const pelvis = math.vec3(first[0], first[1], first[2]);
    const gained = math.length3(pelvis - record.pelvis_speed)[0] / @max(dt, 1e-4);
    record.pelvis_speed = pelvis;
    var fastest: f32 = 0;
    for (record.parts[1..record.count]) |part| {
        const speed = part.body.getLinearVelocity();
        fastest = @max(fastest, math.length3(math.vec3(speed[0], speed[1], speed[2]) - pelvis)[0]);
    }
    if (fastest < still_speed and gained < still_gain) record.still += dt else record.still = 0;
}

/// A joint made wider for the pose it started in closes behind the part as it
/// comes back, and slowly brings it back when it doesn't. It never opens again.
pub fn letJointsIn(record: *Record, dt: f32) void {
    const step = closing_speed * dt;
    var joints = record.wide.iterator(.{});
    while (joints.next()) |index| {
        const plain = rangeOf(&record.entry.plan.parts[index].joint);
        const now = widened(record, index, &record.places);
        const held = &record.ranges[index];
        held.bend = @max(plain.bend, @min(held.bend, now.bend) - step);
        held.side = @max(plain.side, @min(held.side, now.side) - step);
        held.twist[0] = @min(plain.twist[0], @max(held.twist[0], now.twist[0]) + step);
        held.twist[1] = @max(plain.twist[1], @min(held.twist[1], now.twist[1]) - step);
        held.wide = held.bend > plain.bend or held.side > plain.side or held.twist[0] < plain.twist[0] or held.twist[1] > plain.twist[1];
        if (!held.wide) record.wide.unset(index);
        setRange(record, index);
    }
}

/// Let part `index`'s joint bend as far as `Record.ranges` says.
pub fn setRange(record: *const Record, index: usize) void {
    const range = &record.ranges[index];
    glue.JPC_ZG_Limb_SetRange(record.joints[index] orelse return, range.bend, range.side, range.twist[0], range.twist[1]);
}

/// Parts that overlapped as it fell meet again once they have come apart.
pub fn comeApart(record: *Record) void {
    const group = record.group orelse return;
    const plan = &record.entry.plan;
    const frame = Frame{ .scale = record.scale };
    for (0..plan.count) |index| {
        var others = record.apart[index].iterator(.{});
        while (others.next()) |other| {
            const gap = body_plan.gapBetween(&plan.parts[index], frame.within(record.places[index]), &plan.parts[other], frame.within(record.places[other]));
            if (gap < 0.006) continue;
            record.apart[index].unset(other);
            glue.JPC_ZG_PartGroup_SetCollide(group, @intCast(index), @intCast(other), true);
        }
    }
}

/// How the joints are bent, into the component: the ones that carry the body,
/// then with `all` the others. So a row is the same joint from the fall to the
/// rise, and another machine can blend two of them.
fn keepJoints(record: *const Record, ragdoll: *Ragdoll, which: enum { carrying, all }) void {
    const carrying = record.entry.carrying[0..record.entry.carrying_count];
    var count: usize = 0;
    for (carrying) |part| keepJoint(record, ragdoll, &count, part);
    if (which == .all) for (1..record.entry.plan.count) |index| {
        const part: u8 = @intCast(index);
        if (std.mem.indexOfScalar(u8, carrying, part) == null) keepJoint(record, ragdoll, &count, part);
    };
    for (ragdoll.joints[count..]) |*joint| joint.* = .{};
    ragdoll.joint_count = @intCast(count);
}

fn keepJoint(record: *const Record, ragdoll: *Ragdoll, count: *usize, part: u8) void {
    const above = record.entry.plan.parts[part].above;
    const turn = zm.normalize4(math.qmul(record.places[part].turn, limb_ik.conjugate(record.places[above].turn)));
    ragdoll.joints[count.*] = .{ .part = part, .turn = turn };
    count.* += 1;
}

/// The carrier goes where the body goes. A place the game put it since the
/// last step moves the body there instead.
fn follow(world: *World, record: *Record, dt: f32) void {
    record.offset *= math.splat3(steady.fading(dt / 0.12));
    if (math.length3(record.offset)[0] < 1e-4) record.offset = math.vec3_zero;
    putCarrier(world, record, underBody(record) + record.offset, null);
}

fn putCarrier(world: *World, record: *Record, at: Vec, turn: ?Quat) void {
    const live = world_matrices.transformOf(world, record.carrier);
    const local = world_matrices.localOf(world, record.carrier, .{ .position = at, .rotation = turn orelse live.rotation, .scale = live.scale });
    const transform = world.getComponentMut(record.carrier, Transform) orelse return;
    transform.position = local.position;
    if (turn != null) transform.rotation = local.rotation;
    record.written = carrierAt(world, record);
}

/// The pose the parts make, for an entity whose world matrix is `matrix`.
pub fn poseOf(record: *const Record, matrix: math.Mat) BodyPose {
    var out = BodyPose{ .count = record.entry.plan.count, .hold = .limp, .placed = 1 };
    fillPose(record, matrix, &record.places, 1, &out);
    return out;
}

pub fn fillPose(record: *const Record, matrix: math.Mat, places: []const Place, share: f32, out: *BodyPose) void {
    const plan = &record.entry.plan;
    const from_file = math.mul(record.entry.import_root, matrix);
    const pelvis = zm.mul(math.vec4(places[0].at[0], places[0].at[1], places[0].at[2], 1), zm.inverse(from_file));
    out.pelvis = .{ pelvis[0], pelvis[1], pelvis[2] };
    out.root = .{ record.entry.import_root[0], record.entry.import_root[1], record.entry.import_root[2], record.entry.import_root[3] };
    out.count = plan.count;
    fillTurns(record, limb_ik.rotationOf(matrix), places, out);
    for (plan.list(), 0..) |*part, index| {
        out.bones[index] = part.bone;
        out.shares[index] = share;
    }
}

/// The turn of every part's bone in the file's space, for an entity turned by
/// `frame_turn` in the world.
pub fn fillTurns(record: *const Record, frame_turn: Quat, places: []const Place, out: *BodyPose) void {
    const back = limb_ik.conjugate(frame_turn);
    const to_file = limb_ik.conjugate(limb_ik.rotationOf(record.entry.import_root));
    for (record.entry.plan.list(), 0..) |*part, index| {
        const turned = math.qmul(places[index].turn, back);
        const node = math.qmul(math.qmul(limb_ik.rotationOf(record.entry.rest[part.bone]), turned), to_file);
        out.turns[index] = zm.normalize4(node);
    }
}

// ─── Getting up ─────────────────────────────────────────────────────────────

/// It gets up, or lies on as if nobody had asked and tries again: nobody is
/// told of a try that finds no room to stand.
fn stand(self: *JoltWorld, world: *World, library: *library_mod.Library, record: *Record, ragdoll: *Ragdoll) void {
    if (putOnFeet(self, world, library, record, ragdoll)) return;
    if (ragdoll.state != .limp) {
        ragdoll.state = .limp;
        ragdoll.time = record.lain;
    }
    record.asked = true;
    record.retry = retry_steps;
}

/// Put the character on its feet where its body lies, and leave the body as a
/// pose that fades. False without room to stand.
fn putOnFeet(self: *JoltWorld, world: *World, library: *library_mod.Library, record: *Record, ragdoll: *Ragdoll) bool {
    readPlaces(record);
    const entry = record.entry;
    const lying = record.places[0..entry.plan.count];
    const mesh = body_sample.meshOf(world, record.entity) orelse return false;
    const loaded = library.get(mesh) orelse return false;
    const side = getting_up.sideOf(entry, lying[0].turn);
    const clip = getting_up.clipFor(ragdoll, &loaded.model, entry, side, lying[0].turn);
    const scratch = library.frameAllocator();
    const spot = spot: {
        if (clip) |index| {
            if (body_sample.clipPlaces(scratch, loaded, entry, index, 0)) |begins| break :spot getting_up.overClip(entry, lying, begins[0..entry.plan.count], record.stood);
        }
        const standing = body_sample.placesOf(scratch, world, record.entity, loaded, entry, .underneath) orelse return false;
        break :spot getting_up.upFrom(entry, lying, standing[0..entry.plan.count], record.stood);
    };
    const yaw = getting_up.yawTurn(spot.yaw);
    const reach = math.rotate(yaw, record.carrier_reach);
    const wanted = math.vec3(spot.at[0] - reach[0], 0, spot.at[2] - reach[2]);
    const free = findRoom(self, world, record, wanted) orelse return false;

    keepJoints(record, ragdoll, .all);
    ragdoll.state = .getting_up;
    ragdoll.position = lying[0].at;
    ragdoll.rotation = lying[0].turn;
    ragdoll.side = side;
    ragdoll.time = 0;
    ragdoll.settled = false;
    dropBodies(self, record);
    putCarrier(world, record, free, math.qmul(record.carrier_turn, yaw));
    beginRise(world, library, record, loaded, clip);
    return true;
}

pub fn beginRise(world: *World, library: *library_mod.Library, record: *Record, loaded: *const library_mod.Entry, clip: ?u32) void {
    if (world.getComponentMut(record.carrier, CharacterBody)) |character| {
        // It stands where it lay: that is no landing.
        character.grounded = true;
        character.was_grounded = true;
    }
    record.mode = .rising;
    record.asked = false;
    record.clip = clip;
    record.clip_seconds = if (clip) |index| loaded.model.animations[index].duration else riseSeconds(world, library, record, loaded, .by_itself, null);
    record.blend = if (clip) |index| blendInto(world, library, record, loaded, index) else 0;
}

/// Seconds from the pose it lies in into the clip's: `Ragdoll.blend`, and more
/// when an arm or a leg has far to go to where the clip begins.
fn blendInto(world: *const World, library: *library_mod.Library, record: *const Record, loaded: *const library_mod.Entry, clip: u32) f32 {
    const least = (world.getComponent(record.entity, Ragdoll) orelse return 0).blend;
    return if (least > 0) @max(least, riseSeconds(world, library, record, loaded, .into_clip, clip)) else 0;
}

/// Seconds the way up from the pose it lies in takes (`getting_up.secondsOf`):
/// into the first moment of `clip`, or to how its clips have it now.
fn riseSeconds(world: *const World, library: *library_mod.Library, record: *const Record, loaded: *const library_mod.Entry, way: getting_up.Way, clip: ?u32) f32 {
    const entry = record.entry;
    const scratch = library.frameAllocator();
    const wanted = if (clip) |index| body_sample.clipPlaces(scratch, loaded, entry, index, 0) else body_sample.placesOf(scratch, world, record.entity, loaded, entry, .underneath);
    var ends = wanted orelse return if (way == .by_itself) getting_up.seconds(entry, record.scale) else 0;
    const frame = Frame.of(world_matrices.worldOf(world, record.entity));
    for (ends[0..entry.plan.count]) |*place| place.* = frame.place(place.*);
    return getting_up.secondsOf(entry, record.places[0..entry.plan.count], ends[0..entry.plan.count], frame.turn, record.scale, way);
}

/// A character found getting up (a save, a player who came late): it lies as
/// its component says, and its entity already stands.
fn riseFromFields(self: *JoltWorld, world: *World, library: *library_mod.Library, record: *Record, ragdoll: *Ragdoll) void {
    _ = self;
    if (ragdoll.joint_count == 0) {
        ragdoll.clearState();
        return;
    }
    const mesh = body_sample.meshOf(world, record.entity) orelse return;
    const loaded = library.get(mesh) orelse return;
    const pose = posedNow(library, world, record) orelse return;
    record.places = fromFields(record, ragdoll, Frame.of(world_matrices.worldOf(world, record.entity)), &pose);
    ragdoll.settled = false;
    beginRise(world, library, record, loaded, getting_up.clipFor(ragdoll, &loaded.model, record.entry, ragdoll.side, record.places[0].turn));
}

fn afterRisingStep(self: *JoltWorld, world: *World, record: *Record, dt: f32) void {
    const library = self.skeletons.library orelse return;
    const ragdoll = world.getComponentMut(record.entity, Ragdoll) orelse return;
    if (!record.led) ragdoll.time += dt;
    const time = if (record.led) jolt_told.clockAfter(world, record, ragdoll, dt) else ragdoll.time;
    const entry = record.entry;
    const matrix = world_matrices.worldOf(world, record.entity);
    var pose = BodyPose{ .count = entry.plan.count, .hold = .rising };
    if (record.clip) |clip| {
        const length = record.clip_seconds;
        const blend = @min(record.blend, length);
        const last = @min(@max(ragdoll.blend, 0), length * 0.5);
        if (time >= length) return finishRise(world, record, ragdoll);
        // One that comes up with another machine's plays its clip faster, but
        // leaves the pose it lay in no sooner than it has to.
        const into = if (record.led) record.told.into else if (blend > 0) time / blend else 1;
        const body_share = 1 - getting_up.smooth(into);
        const out_share = if (last > 0) 1 - getting_up.smooth((time - (length - last)) / last) else 1;
        fillPose(record, matrix, &record.places, body_share, &pose);
        pose.placed = body_share;
        pose.clip = clip;
        pose.clip_time = time;
        pose.clip_share = out_share;
        pose.clip_rest = @min(out_share, 1 - body_share);
    } else {
        const share = time / @max(record.clip_seconds, 1e-3);
        if (share >= 1) return finishRise(world, record, ragdoll);
        const mesh = body_sample.meshOf(world, record.entity) orelse return;
        const loaded = library.get(mesh) orelse return;
        const under = body_sample.placesOf(library.frameAllocator(), world, record.entity, loaded, entry, .underneath) orelse return;
        const frame = Frame.of(matrix);
        var standing: [max_parts]Place = @splat(.{});
        for (0..entry.plan.count) |index| standing[index] = frame.place(under[index]);
        const now = getting_up.between(entry, record.places[0..entry.plan.count], standing[0..entry.plan.count], frame.turn, record.scale, share);
        fillPose(record, matrix, &now, 1, &pose);
        pose.placed = 1;
    }
    world.setComponent(record.entity, BodyPose, pose) catch {};
}

fn finishRise(world: *World, record: *Record, ragdoll: *Ragdoll) void {
    world.removeComponent(record.entity, BodyPose);
    record.mode = .animated;
    ragdoll.clearState();
}

/// Told to play its clips again while it lay or got up: it does, where its
/// entity is.
pub fn letGo(self: *JoltWorld, world: *World, record: *Record, ragdoll: *Ragdoll) void {
    dropBodies(self, record);
    world.removeComponent(record.entity, BodyPose);
    world.removeComponent(record.entity, body_pose.Began);
    record.mode = .animated;
    record.push_count = 0;
    ragdoll.clearState();
}

/// Where near `wanted` (its height is not read) the carrier has room to stand
/// on the ground beside the body, nearest first. Null for nowhere.
fn findRoom(self: *JoltWorld, world: *const World, record: *Record, wanted: Vec) ?Vec {
    const character = world.getComponent(record.carrier, CharacterBody);
    // With no capsule its own legs say how deep the ground can be, and how wide
    // it stands: what carries it may be at its feet.
    const legs = record.entry.height * record.scale;
    const width = if (character) |capsule| capsule.radius else legs * 0.3;
    const reach = if (character != null) record.feet else legs;
    const pelvis = record.places[0].at;
    const from = pelvis[1] + 0.3 * reach;
    const depth = 1.6 * reach;
    for ([_]f32{ 0, 0.6, 1.2, 2 }) |ring| {
        const ways: usize = if (ring == 0) 1 else 8;
        for (0..ways) |way| {
            const angle = std.math.tau * @as(f32, @floatFromInt(way)) / 8;
            const sine, const cosine = zm.sincos(angle);
            const x = wanted[0] + sine * ring * width;
            const z = wanted[2] + cosine * ring * width;
            if (!inSight(self, record, math.vec3(pelvis[0], from, pelvis[2]), math.vec3(x, from, z))) continue;
            const ground = groundUnder(self, record, math.vec3(x, from, z), depth) orelse continue;
            const at = math.vec3(x, ground + record.feet, z);
            if (character) |capsule| if (!hasRoom(self, record, capsule, at)) continue;
            return at;
        }
    }
    return null;
}

fn solidOnly(record: *const Record) types.QueryFilter {
    return .{ .ignore = @as(*const [1]Entity, &record.carrier), .include_characters = false };
}

/// Whether nothing solid stands between two points beside the body.
fn inSight(self: *JoltWorld, record: *const Record, from: Vec, to: Vec) bool {
    const way = to - from;
    const length = math.length3(way)[0];
    if (length < 1e-3) return true;
    return self.raycastPast(from, way, length, solidOnly(record)) == null;
}

fn groundUnder(self: *JoltWorld, record: *const Record, from: Vec, depth: f32) ?f32 {
    const hit = self.raycastPast(from, math.vec3(0, -1, 0), depth, solidOnly(record)) orelse return null;
    // A ray that starts inside something found no ground.
    return if (hit.distance > 1e-3) hit.point[1] else null;
}

/// Whether the standing capsule fits at `at`, over what it could step on.
fn hasRoom(self: *JoltWorld, record: *const Record, capsule: *const CharacterBody, at: Vec) bool {
    const step = @min(@max(capsule.step_height, 0.1), capsule.height * 0.4);
    const half = math.vec3(capsule.radius * 0.7, (capsule.height - step) * 0.5 - 0.02, capsule.radius * 0.7);
    return !self.boxMeets(at + math.vec3(0, step * 0.5, 0), half, solidOnly(record));
}

test {
    _ = @import("jolt_skeletons_tests.zig");
    _ = @import("jolt_touches.zig");
    _ = @import("ragdoll_hostile_tests.zig");
    _ = @import("ragdoll_rough_tests.zig");
    _ = @import("ragdoll_change_tests.zig");
    _ = @import("ragdoll_crowd_tests.zig");
    _ = @import("matrix_bones_tests.zig");
    _ = @import("mirrored_bones_tests.zig");
}
