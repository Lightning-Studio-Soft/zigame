//! **Smooth motion: the world drawn between its last two steps**
//! (docs/RENDERING.md -> "Smooth motion").
//!
//! The game simulates in fixed 1/60 s steps (`ops.Session.advance`), and the
//! display shows frames at its own rate: 60 Hz panels drift against the
//! steps, a 59.94 Hz one drops a step every 16 seconds, a 144 Hz one shows a
//! new step every 2.4 frames, and a slow frame makes the next one run two.
//! Drawn as the last step left it, the world moves in uneven jumps while the
//! counter reads 60 fps — what a person played as "laggy at times".
//!
//! The fix is the standard one ("fix your timestep"): keep each entity's
//! local `Transform` from the START of the last step (`before`) and from its
//! END (`after`), and draw every entity that moved at `before + alpha ×
//! (after − before)`, where `alpha` is how much of the NEXT step real time
//! has already paid for (`Session.steps_owed`). The picture is one step
//! behind the simulation, always by the same amount, so motion is as even as
//! the clock. Nothing here writes the world: the simulation, the state digest,
//! replays and lockstep never see it.
//!
//! **What snaps instead of sliding** (drawn exactly as the world is now):
//!
//! 1. everything, after a scene load, a Stop, a fresh Play, a resume from a
//!    pause or a world swapped for another (`reset`, and a world whose epoch
//!    changed);
//! 2. an entity that appeared during the step, or whose parent changed
//!    (a recycled id is a new entity, a reparent a new frame of reference);
//! 3. an entity whose `Transform` was written OUTSIDE the step — the gizmo,
//!    an op, `set_component`, a network correction — found by comparing it
//!    with the step's `after`: the write is the truth, at once;
//! 4. an entity that jumped: moved further in one step than `teleport_floor`
//!    plus `teleport_ratio` times what it moved the step before — a respawn,
//!    a checkpoint, a script setting a position. Relative to the entity's own
//!    speed, so a bullet at 100 m/s is still smooth and a fox at rest that
//!    reappears 3 m away is not dragged across the gap.
//!
//! Interpolation is on the LOCAL transform, then composed: a child turning
//! with its parent sweeps an arc, not a chord. Rotation is a normalised lerp
//! on the shorter arc (one step is a small angle), position and scale lerp.
//!
//! **Skinned animation** is drawn at the same moment: every `Animator`'s
//! clock (its time, and a cross-fade's time and progress) is recorded at the
//! step's start and end, and the renderer samples the pose between them
//! (`Presentation.animator`), so a fox's legs move as evenly as its body on a
//! 144 Hz panel. A new clip, a restart, a jump of the clock or a write since
//! the step draws the animator as it is. An `AnimationLayers` row's clock is
//! recorded and drawn the same way, each row by itself (`Presentation.layers`).
//! **A body that falls** (`Ragdoll`) is drawn between the two poses the step
//! gave it, each where it was in the world: its entity may be put somewhere
//! else in the same step, as it is when it gets up (`Presentation.body`).
//! **Billboard particles** are shown
//! where they were at that moment too: moved back along their velocity by
//! the part of the step not yet shown, a particle born after it not yet
//! drawn (`particleAt`). A `BlendTree`'s own phase, ribbons, mesh particles
//! and GPU particles are drawn as the step left them (docs/RENDERING.md ->
//! "Smooth motion" says why).
//!
//! **What a step costs** is what it wrote: the record keeps both ends of the
//! step for every entity, but a step looks again only at the ones written
//! since the record last did (`World.changesSince`), so a street of still
//! houses costs a step nothing.
//!
//! Pure (no GPU, no session), so it is in the fast tier: `world_matrices.zig`
//! composes through it for the renderer, `worldOf`/`transformOf` below are the
//! stateless door for the camera.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const world_matrices = @import("world_matrices.zig");
const hierarchy = @import("hierarchy.zig");
const component_meta = @import("../ecs/component_meta.zig");
const Transform = @import("../math/transform.zig").Transform;
const Animator = @import("../components/animator.zig").Animator;
const animation_layers = @import("../components/animation_layers.zig");
const body_pose = @import("../animation/body_pose.zig");
const AnimationLayers = animation_layers.AnimationLayers;
const BodyPose = body_pose.BodyPose;
const Particle = @import("../particles/pool.zig").Particle;

const World = world_mod.World;
const Entity = world_mod.Entity;
const Mat = math.Mat;

/// One entity's local transform, parent and liveness: `world_matrices`' own
/// padding-free row, so a row compares with one `std.mem.eql`.
pub const Pose = world_matrices.Input;

/// A step's jump is a teleport when it is longer than this…
pub const teleport_floor: f32 = 0.5;
/// …plus this many times what the entity moved the step before.
pub const teleport_ratio: f32 = 4;

/// **The teleport rule** (4. above): `distance` moved in the last step,
/// `previous` in the one before. A NaN either way snaps (draws the truth).
pub fn isTeleport(distance: f32, previous: f32) bool {
    return !(distance <= teleport_floor + teleport_ratio * previous);
}

/// `before` and `after` blended at `alpha` (0 is `before`, 1 is `after`):
/// position and scale lerp, rotation is a normalised lerp on the shorter
/// arc. The parent and liveness are `after`'s.
pub fn blend(before: Pose, after: Pose, alpha: f32) Pose {
    const weight = std.math.clamp(alpha, 0, 1);
    var result = after;
    for (0..3) |axis| {
        result.position[axis] = before.position[axis] + (after.position[axis] - before.position[axis]) * weight;
        result.scale[axis] = before.scale[axis] + (after.scale[axis] - before.scale[axis]) * weight;
    }
    var dot: f32 = 0;
    for (0..4) |lane| dot += before.rotation[lane] * after.rotation[lane];
    const sign: f32 = if (dot < 0) -1 else 1;
    var length_squared: f32 = 0;
    for (0..4) |lane| {
        const value = before.rotation[lane] + (sign * after.rotation[lane] - before.rotation[lane]) * weight;
        result.rotation[lane] = value;
        length_squared += value * value;
    }
    if (length_squared > 1e-12) {
        const inverse = 1 / @sqrt(length_squared);
        for (&result.rotation) |*lane| lane.* *= inverse;
    } else {
        result.rotation = after.rotation;
    }
    return result;
}

/// **An animator's clock**: what its pose is sampled from, at one end of a
/// step.
pub const Clock = struct {
    time: f32 = 0,
    from_time: f32 = 0,
    fade_elapsed: f32 = 0,
    /// The clip and the clip fading out, hashed: another clip is another
    /// motion, never a later moment of this one. (Not the speed: a run cycle
    /// a script speeds up with the runner every step is still one motion.)
    motion: u64 = 0,
    /// The step this row was written in (`Motion.stamp`); a row from any
    /// other step belongs to whoever had the id then.
    stamp: u32 = 0,
};

/// `animator`'s clock, stamped `stamp`.
pub fn clockOf(animator: *const Animator, stamp: u32) Clock {
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(animator.getClip());
    hasher.update(&.{0});
    hasher.update(animator.getFromClip());
    return .{
        .time = animator.time,
        .from_time = animator.from_time,
        .fade_elapsed = animator.fade_elapsed,
        .motion = hasher.final(),
        .stamp = stamp,
    };
}

/// Every row's clock of one `AnimationLayers`, in row order. Their `stamp` is
/// unused: the maps that hold these are emptied every step.
pub const LayerClocks = struct {
    rows: [animation_layers.max_layers]Clock = @splat(.{}),
    count: u8 = 0,

    /// The clocks of `layers` now.
    pub fn of(layers: *const AnimationLayers) LayerClocks {
        var out = LayerClocks{ .count = @intCast(layers.list().len) };
        for (layers.list(), out.rows[0..out.count]) |*layer, *row| {
            var hasher = std.hash.Wyhash.init(0);
            hasher.update(layer.getClip());
            hasher.update(&.{0});
            hasher.update(layer.getFromClip());
            row.* = .{ .time = layer.time, .from_time = layer.from_time, .fade_elapsed = layer.fade_left, .motion = hasher.final() };
        }
        return out;
    }
};

/// How far an animator's clock may move in one step and still be drawn
/// between its two ends, in steps of its own speed: further is a restart or
/// a script setting the time, drawn as it is.
pub const clock_jump_steps: f32 = 2;

/// The pose as a `Transform`.
pub fn transformOfPose(pose: Pose) Transform {
    return .{
        .position = math.vec3(pose.position[0], pose.position[1], pose.position[2]),
        .rotation = math.vec4(pose.rotation[0], pose.rotation[1], pose.rotation[2], pose.rotation[3]),
        .scale = math.vec3(pose.scale[0], pose.scale[1], pose.scale[2]),
    };
}

/// Whether two rows describe the same local transform and parent.
pub fn samePose(a: Pose, b: Pose) bool {
    return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
}

/// **The last step, as the host's frame should draw it.** Owned by the
/// session (`Session.motion`), filled by `beginStep`/`endStep` around every
/// step while a window host draws, and read through a `Presentation`.
pub const Motion = struct {
    allocator: std.mem.Allocator,
    /// Every entity's row at the start of the last step, by entity id.
    before: []Pose = &.{},
    /// …and at its end.
    after: []Pose = &.{},
    /// How far each entity moved in the last completed step (the teleport
    /// rule's "the step before"); 0 for one that stood, snapped or is new.
    distance: []f32 = &.{},
    /// 1 for an entity drawn between `before` and `after`.
    smooth: []u8 = &.{},
    /// The step (`stamp`) whose end last decided about the entity.
    decided: []u32 = &.{},
    /// The `World.write_revision` that `before` and `after` stood at when they
    /// were last brought up to the world; null before the first time.
    before_seen: ?u64 = null,
    after_seen: ?u64 = null,
    /// Every `Animator`'s clock at the start and the end of the last step,
    /// by entity id; a row is this step's when its stamp is `stamp`.
    clock_before: []Clock = &.{},
    clock_after: []Clock = &.{},
    /// The same for every `AnimationLayers`, by entity; empty in a world
    /// without any.
    layers_before: std.AutoHashMapUnmanaged(Entity, LayerClocks) = .empty,
    layers_after: std.AutoHashMapUnmanaged(Entity, LayerClocks) = .empty,
    /// The pose the physics gave each character that has one, and where its
    /// entity stood; empty in a world where nobody falls.
    bodies_before: std.AutoHashMapUnmanaged(Entity, body_pose.Laid) = .empty,
    bodies_after: std.AutoHashMapUnmanaged(Entity, body_pose.Laid) = .empty,
    /// Moves on every `beginStep` (0 is never a step's).
    stamp: u32 = 0,
    /// The step's length, seconds (what `clock_jump_steps` counts in).
    step_seconds: f32 = 1.0 / 60.0,
    /// The entities with `smooth` set, in id order: a frame blends these and
    /// nothing else, so a still world costs nothing to present.
    moving: std.ArrayList(Entity) = .empty,
    /// `moving` of the step before.
    moved_before: std.ArrayList(Entity) = .empty,
    /// The rows are filled up to here (`World.idLimit()` at the step's end).
    limit: usize = 0,
    phase: Phase = .empty,
    /// Which world the rows describe: its `write_revision`'s epoch.
    epoch: u64 = 0,
    /// Moves on every `beginStep`, `endStep` and `reset`: what the matrix
    /// pass keys its cache on (`Presentation.key`).
    generation: u64 = 0,

    pub const Phase = enum {
        /// Nothing to interpolate: draw the world as it is.
        empty,
        /// `beginStep` ran and its step has not ended.
        begun,
        /// A whole step is recorded.
        stepped,
    };

    pub fn init(allocator: std.mem.Allocator) Motion {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Motion) void {
        self.allocator.free(self.before);
        self.allocator.free(self.after);
        self.allocator.free(self.distance);
        self.allocator.free(self.smooth);
        self.allocator.free(self.decided);
        self.allocator.free(self.clock_before);
        self.allocator.free(self.clock_after);
        self.layers_before.deinit(self.allocator);
        self.layers_after.deinit(self.allocator);
        self.bodies_before.deinit(self.allocator);
        self.bodies_after.deinit(self.allocator);
        self.moving.deinit(self.allocator);
        self.moved_before.deinit(self.allocator);
        self.* = undefined;
    }

    /// Forget the last step: the next frames draw the world as it is, until a
    /// whole step has been recorded again. Every scene load, Stop, Play and
    /// resume from a pause.
    pub fn reset(self: *Motion) void {
        if (self.phase == .empty and self.moving.items.len == 0) return;
        self.phase = .empty;
        self.moving.clearRetainingCapacity();
        @memset(self.smooth, 0);
        @memset(self.distance, 0);
        self.generation +%= 1;
    }

    /// Inside a step: `entity` comes from nowhere, and is drawn where the step
    /// leaves it. For one that is put somewhere for another reason than moving
    /// there, however near that is: a camera that takes over the picture.
    pub fn forget(self: *Motion, entity: Entity) void {
        if (self.phase == .begun and entity < self.before.len) self.before[entity] = .{};
    }

    /// Record the world as a step is about to change it. On running out of
    /// memory the record is reset and the frames draw the world as it is.
    pub fn beginStep(self: *Motion, world: *const World) void {
        const limit = world.idLimit();
        self.grow(limit) catch {
            self.reset();
            return;
        };
        follow(world, self.before, &self.before_seen);
        self.stamp +%= 1;
        if (self.stamp == 0) self.stamp = 1;
        snapshotClocks(world, self.clock_before[0..limit], self.stamp);
        snapshotLayers(self.allocator, world, &self.layers_before);
        snapshotBodies(self.allocator, world, &self.bodies_before);
        self.epoch = epochOf(world);
        self.phase = .begun;
        self.generation +%= 1;
    }

    /// Record the world as the step left it and decide, entity by entity,
    /// what a frame draws smoothly (the rules in the file comment). Does
    /// nothing after a `reset` that happened inside the step.
    pub fn endStep(self: *Motion, world: *const World) void {
        if (self.phase != .begun) return;
        if (epochOf(world) != self.epoch) {
            self.reset();
            return;
        }
        const limit = world.idLimit();
        self.grow(limit) catch {
            self.reset();
            return;
        };
        follow(world, self.after, &self.after_seen);
        snapshotClocks(world, self.clock_after[0..limit], self.stamp);
        snapshotLayers(self.allocator, world, &self.layers_after);
        snapshotBodies(self.allocator, world, &self.bodies_after);
        firstBodies(self.allocator, world, &self.bodies_before);
        std.mem.swap(std.ArrayList(Entity), &self.moving, &self.moved_before);
        self.moving.clearRetainingCapacity();
        for (self.moved_before.items) |entity| self.smooth[entity] = 0;
        // Only a transform written during the step can differ between its two
        // ends, so nobody else is looked at. In id order either way.
        self.decide(world) catch {
            self.reset();
            return;
        };
        // Whoever moved in the step before and was not written in this one stood.
        for (self.moved_before.items) |entity| {
            if (self.decided[entity] != self.stamp) self.distance[entity] = 0;
        }
        self.limit = limit;
        self.phase = .stepped;
        self.generation +%= 1;
    }

    fn decide(self: *Motion, world: *const World) error{OutOfMemory}!void {
        switch (world.changesSince(Transform, self.before_seen.?)) {
            .none => {},
            .all => for (0..self.before.len) |index| try self.decideOne(@intCast(index)),
            .some => |some| {
                var written = some;
                while (written.next()) |entity| try self.decideOne(entity);
            },
        }
    }

    /// Whether a frame draws `entity` between its two ends of this step.
    fn decideOne(self: *Motion, entity: Entity) error{OutOfMemory}!void {
        // Made and destroyed within the step, past every id it began or ended with.
        if (entity >= self.before.len) return;
        const before = self.before[entity];
        const after = self.after[entity];
        var moved: f32 = 0;
        const keep = keep: {
            if (after.alive == 0 or before.alive == 0) break :keep false;
            if (before.parent != after.parent) break :keep false;
            if (samePose(before, after)) break :keep false;
            moved = distanceBetween(before, after);
            if (isTeleport(moved, self.distance[entity])) {
                moved = 0;
                break :keep false;
            }
            break :keep true;
        };
        self.distance[entity] = moved;
        self.decided[entity] = self.stamp;
        if (!keep) return;
        try self.moving.append(self.allocator, entity);
        self.smooth[entity] = 1;
    }

    /// How a host's frame draws the world `alpha` of the way into the next
    /// step (0 ≤ alpha < 1, `Session.steps_owed`): null while no whole step
    /// is recorded, which draws the world as it is.
    pub fn presentation(self: *const Motion, alpha: f32) ?Presentation {
        if (self.phase != .stepped) return null;
        return .{ .motion = self, .alpha = if (std.math.isFinite(alpha)) std.math.clamp(alpha, 0, 1) else 1 };
    }

    fn grow(self: *Motion, limit: usize) error{OutOfMemory}!void {
        if (limit <= self.before.len) return;
        const size = @max(limit, self.before.len * 2, 64);
        const old = self.before.len;
        self.before = try self.allocator.realloc(self.before, size);
        self.after = try self.allocator.realloc(self.after, size);
        self.distance = try self.allocator.realloc(self.distance, size);
        self.smooth = try self.allocator.realloc(self.smooth, size);
        self.decided = try self.allocator.realloc(self.decided, size);
        self.clock_before = try self.allocator.realloc(self.clock_before, size);
        self.clock_after = try self.allocator.realloc(self.clock_after, size);
        @memset(self.before[old..], .{});
        @memset(self.after[old..], .{});
        @memset(self.distance[old..], 0);
        @memset(self.smooth[old..], 0);
        @memset(self.decided[old..], 0);
        @memset(self.clock_before[old..], .{});
        @memset(self.clock_after[old..], .{});
    }
};

/// Bring `rows` (by entity id, covering every one alive) up to the world: the
/// rows written since `seen`, or every one when the world cannot name them.
fn follow(world: *const World, rows: []Pose, seen: *?u64) void {
    defer seen.* = world.write_revision;
    const since = seen.* orelse return world_matrices.snapshotRows(world, rows);
    const selves = world.entityChangesSince(since);
    const locals = world.changesSince(Transform, since);
    if (selves == .all or locals == .all) return world_matrices.snapshotRows(world, rows);
    for ([_]world_mod.Changes{ selves, locals }) |changes| {
        if (changes == .none) continue;
        var written = changes.some;
        while (written.next()) |entity| {
            if (entity < rows.len) rows[entity] = currentPose(world, entity);
        }
    }
}

/// Every animator's clock into `rows` (by entity id), stamped `stamp`:
/// one sweep of the `Animator` store, never a lookup per entity.
fn snapshotClocks(world: *const World, rows: []Clock, stamp: u32) void {
    const store = world.getStore(component_meta.typeId(Animator)) orelse return;
    for (store.entities(), 0..) |entity, index| {
        const slot: usize = entity;
        if (slot >= rows.len) continue;
        const animator: *const Animator = @ptrCast(@alignCast(store.dataAt(index)));
        rows[slot] = clockOf(animator, stamp);
    }
}

/// Every `AnimationLayers`' clocks into `map`. One there is no memory for is
/// left out, and drawn as it stands.
fn snapshotLayers(allocator: std.mem.Allocator, world: *const World, map: *std.AutoHashMapUnmanaged(Entity, LayerClocks)) void {
    map.clearRetainingCapacity();
    const store = world.getStore(component_meta.typeId(AnimationLayers)) orelse return;
    for (store.entities(), 0..) |entity, index| {
        const layers: *const AnimationLayers = @ptrCast(@alignCast(store.dataAt(index)));
        map.put(allocator, entity, LayerClocks.of(layers)) catch {};
    }
}

/// Every pose the physics gave a character, with where its entity stands.
fn snapshotBodies(allocator: std.mem.Allocator, world: *const World, map: *std.AutoHashMapUnmanaged(Entity, body_pose.Laid)) void {
    map.clearRetainingCapacity();
    const store = body_pose.storeOf(world) orelse return;
    for (store.entities(), 0..) |entity, index| {
        const body: *const BodyPose = @ptrCast(@alignCast(store.dataAt(index)));
        if (!body.any()) continue;
        map.put(allocator, entity, .{ .body = body.*, .matrix = hierarchy.worldMatrix(world, entity) }) catch {};
    }
}

/// A character that fell in this very step had no such pose as it began: how
/// the clips had it is the pose it began in.
fn firstBodies(allocator: std.mem.Allocator, world: *const World, map: *std.AutoHashMapUnmanaged(Entity, body_pose.Laid)) void {
    const store = world.getStore(component_meta.typeId(body_pose.Began)) orelse return;
    for (store.entities(), 0..) |entity, index| {
        const began: *const body_pose.Began = @ptrCast(@alignCast(store.dataAt(index)));
        map.put(allocator, entity, began.laid) catch {};
    }
}

/// The world's epoch: which `World.init` its revisions count from.
fn epochOf(world: *const World) u64 {
    return world.write_revision >> world_mod.world_epoch_shift;
}

fn distanceBetween(before: Pose, after: Pose) f32 {
    var sum: f32 = 0;
    for (0..3) |axis| {
        const delta = after.position[axis] - before.position[axis];
        sum += delta * delta;
    }
    return @sqrt(sum);
}

/// **One frame's view of the last step**: the record and how far into the
/// next step the frame is. A value the host hands the renderer for one
/// render and never keeps.
pub const Presentation = struct {
    motion: *const Motion,
    alpha: f32,

    /// What the matrix pass compares to know a frame needs a new compose.
    pub const Key = struct { motion: usize, generation: u64, alpha_bits: u32 };

    pub fn key(self: Presentation) Key {
        return .{ .motion = @intFromPtr(self.motion), .generation = self.motion.generation, .alpha_bits = @bitCast(self.alpha) };
    }

    /// The row `entity` is drawn with, given the row the world holds now:
    /// blended when it moved smoothly in the last step and nobody has written
    /// it since, `current` otherwise.
    pub fn pose(self: Presentation, entity: Entity, current: Pose) Pose {
        const motion = self.motion;
        const index: usize = entity;
        if (index >= motion.limit or motion.smooth[index] == 0) return current;
        if (!samePose(current, motion.after[index])) return current;
        return blend(motion.before[index], motion.after[index], self.alpha);
    }

    /// How far between the two ends of the last step `entity` is drawn: 1, the step's own
    /// end, for one that `pose` leaves where it is. What belongs to a place and is kept
    /// beside it (`story/film_lens.zig`) is blended by this.
    pub fn alphaOf(self: Presentation, world: *const World, entity: Entity) f32 {
        const motion = self.motion;
        const index: usize = entity;
        if (index >= motion.limit or motion.smooth[index] == 0) return 1;
        return if (samePose(currentPose(world, entity), motion.after[index])) self.alpha else 1;
    }

    /// **`live` as this frame samples its pose**: its clocks between the
    /// step's two ends, or null to sample it as it is — no record of it in
    /// the last step, another clip (or a cross-fade begun), a clock that
    /// jumped (a restart, a script setting the time) or a write since.
    pub fn animator(self: Presentation, entity: Entity, live: *const Animator) ?Animator {
        const motion = self.motion;
        const index: usize = entity;
        if (index >= motion.limit) return null;
        const before = motion.clock_before[index];
        const after = motion.clock_after[index];
        if (before.stamp != motion.stamp or after.stamp != motion.stamp) return null;
        if (before.motion != after.motion) return null;
        const now = clockOf(live, motion.stamp);
        if (!std.meta.eql(now, after)) return null;
        const reach = clock_jump_steps * motion.step_seconds * (@abs(live.speed) + 1);
        if (!(@abs(after.time - before.time) <= reach) or !(@abs(after.from_time - before.from_time) <= reach)) return null;
        var shown = live.*;
        shown.time = before.time + (after.time - before.time) * self.alpha;
        shown.from_time = before.from_time + (after.from_time - before.from_time) * self.alpha;
        shown.fade_elapsed = before.fade_elapsed + (after.fade_elapsed - before.fade_elapsed) * self.alpha;
        return shown;
    }

    /// **`live` as this frame samples its layers**, into `shown`: each row's
    /// clock between the step's two ends by the animator's rules, a row that
    /// breaks one as it stands. False when no row is drawn between: use `live`.
    pub fn layers(self: Presentation, entity: Entity, live: *const AnimationLayers, shown: *AnimationLayers) bool {
        const before = self.motion.layers_before.getPtr(entity) orelse return false;
        const after = self.motion.layers_after.getPtr(entity) orelse return false;
        const now = LayerClocks.of(live);
        if (before.count != after.count or after.count != now.count) return false;
        var any = false;
        for (live.list(), 0..) |*row, index| {
            const first = before.rows[index];
            const last = after.rows[index];
            if (first.motion != last.motion or !std.meta.eql(now.rows[index], last)) continue;
            const speed = @max(@abs(row.speed), @abs(row.from_speed));
            const reach = clock_jump_steps * self.motion.step_seconds * (speed + 1);
            if (!(@abs(last.time - first.time) <= reach) or !(@abs(last.from_time - first.from_time) <= reach)) continue;
            if (!any) shown.* = live.*;
            any = true;
            const drawn = &shown.layers[index];
            drawn.time = first.time + (last.time - first.time) * self.alpha;
            drawn.from_time = first.from_time + (last.from_time - first.from_time) * self.alpha;
            drawn.fade_left = first.fade_elapsed + (last.fade_elapsed - first.fade_elapsed) * self.alpha;
        }
        return any;
    }

    /// **`live`, the pose the physics gives `entity`, as this frame draws it**,
    /// into `shown`: between the step's two, each where it was in the world for
    /// an entity this frame draws at `drawn` (its world matrix). One that was
    /// put elsewhere is drawn there at once. False when the step knows nothing
    /// of it, or it was written since: use `live`.
    pub fn body(self: Presentation, entity: Entity, live: *const BodyPose, drawn: Mat, shown: *BodyPose) bool {
        const after = self.motion.bodies_after.getPtr(entity) orelse return false;
        if (!live.eql(&after.body)) return false;
        const last = after.body.carried(after.matrix, drawn);
        const before = self.motion.bodies_before.getPtr(entity) orelse {
            // A push began to rock it in this step: it swings from its clips.
            shown.* = if (after.body.hold == .none) last.atEase().toward(&last, self.alpha) else last;
            return true;
        };
        if (!(math.length3(after.pelvisAt() - before.pelvisAt())[0] < body_pose.teleport_distance)) {
            shown.* = last;
            return true;
        }
        const first = before.body.carried(before.matrix, drawn);
        shown.* = first.toward(&last, self.alpha);
        return true;
    }

    /// How long before the last step's end this frame is drawn, seconds:
    /// the part of the step not yet shown.
    pub fn lag(self: Presentation) f32 {
        return (1 - self.alpha) * self.motion.step_seconds;
    }

    /// Blend every moving entity's row in `rows` (indexed by entity id, as
    /// `world_matrices` snapshots them) in place.
    pub fn apply(self: Presentation, rows: []Pose) void {
        for (self.motion.moving.items) |entity| {
            const index: usize = entity;
            if (index >= rows.len or rows[index].alive == 0) continue;
            rows[index] = self.pose(entity, rows[index]);
        }
    }
};

/// **A particle as a frame drawn `lag` seconds before the step's end shows
/// it**: moved back along its velocity and that much younger, or null when
/// it was born after that moment (it is not on screen yet). Within one step
/// gravity and drag are a hair's difference; its velocity is the step's own.
pub fn particleAt(particle: Particle, lag: f32) ?Particle {
    if (!(lag > 0)) return particle;
    if (particle.age < lag) return null;
    var shown = particle;
    shown.age -= lag;
    shown.position -= particle.velocity * math.splat(lag);
    shown.rotation -= particle.spin * lag;
    return shown;
}

/// The row the world holds for `entity` now (its local transform, parent and
/// liveness), as `world_matrices` snapshots it.
pub fn currentPose(world: *const World, entity: Entity) Pose {
    return world_matrices.rowOf(world, entity);
}

/// The local transform `entity` is drawn with this frame.
pub fn localOf(world: *const World, presentation: ?Presentation, entity: Entity) Transform {
    const current = currentPose(world, entity);
    const shown = if (presentation) |view| view.pose(entity, current) else current;
    return transformOfPose(shown);
}

/// **The stateless door, presented**: `entity`'s local→world matrix with
/// every link of its chain drawn as this frame draws it — what the camera
/// takes, so the view moves as evenly as what it looks at. With no
/// presentation it is `hierarchy.worldMatrix` exactly.
pub fn worldOf(world: *const World, presentation: ?Presentation, entity: Entity) Mat {
    if (presentation == null) return hierarchy.worldMatrix(world, entity);
    var matrix = localOf(world, presentation, entity).toMat4();
    var ancestor = world.getParent(entity);
    var depth: usize = 0;
    while (ancestor) |current| : (depth += 1) {
        if (depth >= hierarchy.max_depth) break;
        matrix = math.mul(matrix, localOf(world, presentation, current).toMat4());
        ancestor = world.getParent(current);
    }
    return matrix;
}

/// `worldOf`, decomposed.
pub fn transformOf(world: *const World, presentation: ?Presentation, entity: Entity) Transform {
    if (presentation == null) return hierarchy.worldTransform(world, entity);
    return hierarchy.decompose(worldOf(world, presentation, entity));
}

test {
    _ = @import("smooth_motion_tests.zig");
}
