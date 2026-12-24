//! **A break or a dig that can be taken back** (docs/PHYSICS.md → "A trial";
//! `ops/lua_take_back.zig`).
//!
//! A chunk of the agent's Lua that fails leaves the game as it was. The places
//! and the speeds it changed are `JoltWorld.restoreState`'s to put back, onto
//! the bodies that were there. Two calls change which bodies those are:
//! `break_now` gives the pieces bodies and takes the broken thing's, and a dig in
//! a stopped game does the same with the ground. A body once destroyed cannot be made again as
//! it was: its joints are gone with it, and so is what the solver knew of the
//! things resting on it.
//!
//! So during a **trial** no body is destroyed. One that goes is set aside: out
//! of the simulation and out of every query, but whole, its joints still on
//! it. When the chunk ends well, `keep` destroys what was set aside. When it
//! fails, `undo` goes back over the changes, last one first: a body that was
//! made goes as if it had never been, one that was set aside is back in its
//! place. The run then goes on bit for bit, and the next body made has the id
//! it would have had.
//!
//! What is set aside keeps its place in the simulation, which has
//! `JoltWorld.max_bodies` of them. So the ground a chunk digs a second time
//! takes the place of the ground its first dig made (`makeAgain`), and a chunk
//! may dig a thousand times. Where there is no place left all the same, the
//! trial ends (`makeRoom`): a game without its ground would be worse.
//!
//! What else a chunk changes waits for the next `sync`, as it does without a
//! trial. A `sync` ends one, and so does a `reset`: its changes stand.
const std = @import("std");
const zphy = @import("zphysics");
const glue = @import("jolt_glue.zig");
const jolt_world = @import("jolt_world.zig");
const jolt_joints = @import("jolt_joints.zig");
const jolt_ragdolls = @import("jolt_ragdolls.zig");
const jolt_vehicles = @import("jolt_vehicles.zig");
const World = @import("../ecs/world.zig").World;

const Entity = @import("../ecs/sparse_set.zig").Entity;
const BodyRecord = jolt_world.BodyRecord;
const BodyRef = JoltWorld.BodyRef;
const JoltWorld = jolt_world.JoltWorld;
const StaticMeshRecord = jolt_world.StaticMeshRecord;

/// What a trial changed in the set of bodies, first change first.
pub const Trial = struct {
    changes: std.ArrayList(Change) = .empty,

    const Change = union(enum) {
        /// This entity got a body.
        made: Entity,
        /// This entity's body was set aside.
        went: struct { entity: Entity, record: BodyRecord, ref: BodyRef },
        /// This static mesh got a body.
        ground_made: u64,
        /// This static mesh's body was set aside.
        ground_went: struct { key: u64, record: StaticMeshRecord, ref: BodyRef },
    };
};

/// From here to `keep` or `undo` no body is destroyed.
pub fn begin(owner: *JoltWorld) void {
    keep(owner);
    owner.trial = .{};
}

/// The changes stand: what was set aside is destroyed. Nothing without a trial.
pub fn keep(owner: *JoltWorld) void {
    var trial = owner.trial orelse return;
    owner.trial = null;
    defer trial.changes.deinit(owner.allocator);
    for (trial.changes.items) |*change| switch (change.*) {
        .made, .ground_made => {},
        .went => |*gone| {
            // With what was built on it, as `JoltWorld.removeEntity` does.
            jolt_ragdolls.dropTouching(owner, gone.entity);
            jolt_joints.dropTouching(owner, gone.entity);
            jolt_vehicles.drop(owner, gone.entity);
            owner.destroyBody(&gone.record);
            owner.touching.removeEntity(owner.allocator, gone.entity);
        },
        .ground_went => |*gone| owner.destroyStaticMesh(&gone.record),
    };
}

/// As if nothing had been made or had gone since `begin`. `restoreState` then
/// puts the places and the speeds back. False when the trial has ended before,
/// and what it changed stands.
pub fn undo(owner: *JoltWorld) bool {
    var trial = owner.trial orelse return false;
    owner.trial = null;
    defer trial.changes.deinit(owner.allocator);
    if (trial.changes.items.len == 0) return true;
    const bodies = owner.system.getBodyInterfaceMut();
    // A body that comes back finds room: every one that came after it is gone
    // again by then, and a table never gets smaller.
    while (trial.changes.pop()) |change| switch (change) {
        .made => |entity| {
            const made = owner.bodies.fetchRemove(entity) orelse continue;
            unmake(owner, made.value.id, made.value.shape);
        },
        .went => |gone| {
            owner.bodies.putAssumeCapacity(gone.entity, gone.record);
            owner.body_to_entity.putAssumeCapacity(@backingInt(gone.record.id), gone.ref);
            bodies.addBody(gone.record.id, .dont_activate);
        },
        .ground_made => |key| {
            const made = owner.static_meshes.fetchRemove(key) orelse continue;
            unmake(owner, made.value.id, made.value.shape);
        },
        .ground_went => |gone| {
            owner.static_meshes.putAssumeCapacity(gone.key, gone.record);
            owner.body_to_entity.putAssumeCapacity(@backingInt(gone.record.id), gone.ref);
            bodies.addBody(gone.record.id, .dont_activate);
        },
    };
    owner.broad_phase_ready = false;
    return true;
}

fn unmake(owner: *JoltWorld, id: zphy.BodyId, shape: *zphy.Shape) void {
    _ = owner.body_to_entity.remove(@backingInt(id));
    glue.JPC_ZG_Body_Unmake(@ptrCast(owner.system), @backingInt(id));
    shape.release();
}

/// Room to write `count` more changes down, asked for before the first is
/// made. Nothing without a trial.
pub fn reserve(owner: *JoltWorld, count: usize) error{OutOfMemory}!void {
    if (owner.trial) |*trial| try trial.changes.ensureUnusedCapacity(owner.allocator, count);
}

/// Before `count` bodies are made: with no place left for them the trial ends,
/// and what it changed stands. Nothing without a trial.
pub fn makeRoom(owner: *JoltWorld, count: usize) void {
    if (owner.trial != null and owner.system.getNumBodies() + count > JoltWorld.max_bodies) keep(owner);
}

/// **`break_now` during a trial**: `broken` has no body from here on, and each
/// of `pieces` has its own. Everything else waits for the next `sync`.
pub fn exchange(owner: *JoltWorld, world: *World, broken: Entity, pieces: []const Entity) error{OutOfMemory}!void {
    // For each piece its own body, and the one its id may still have from an
    // entity that went since the last `sync`.
    try reserve(owner, 1 + 2 * pieces.len);
    setAside(owner, broken);
    for (pieces) |piece| {
        setAside(owner, piece);
        owner.syncBody(world, piece);
        const record = owner.bodies.getPtr(piece) orelse continue;
        record.made_at = world.write_revision;
        owner.trial.?.changes.appendAssumeCapacity(.{ .made = piece });
    }
}

fn setAside(owner: *JoltWorld, entity: Entity) void {
    const gone = owner.bodies.fetchRemove(entity) orelse return;
    const record = gone.value;
    const ref = owner.body_to_entity.fetchRemove(@backingInt(record.id)).?.value;
    owner.system.getBodyInterfaceMut().removeBody(record.id);
    owner.broad_phase_ready = false;
    owner.trial.?.changes.appendAssumeCapacity(.{ .went = .{ .entity = entity, .record = record, .ref = ref } });
}

/// The static mesh `key`, just taken out of the tables, is set aside; false
/// when it is the caller's to destroy (no trial, or no memory to keep it in).
pub fn setGroundAside(owner: *JoltWorld, key: u64, record: StaticMeshRecord, ref: BodyRef) bool {
    if (owner.trial == null) return false;
    reserve(owner, 1) catch return false;
    owner.system.getBodyInterfaceMut().removeBody(record.id);
    owner.trial.?.changes.appendAssumeCapacity(.{ .ground_went = .{ .key = key, .record = record, .ref = ref } });
    return true;
}

/// Before the static mesh `key` gets a body: the one that this very trial made
/// for it, and has set aside, goes as if it had never been. The next body made
/// has its place, its id and its line in the list of changes. False when there
/// is none like that, and the body that comes is one more.
pub fn makeAgain(owner: *JoltWorld, key: u64) bool {
    const trial = if (owner.trial) |*trial| trial else return false;
    const last = lastOfGround(trial.changes.items, key) orelse return false;
    if (trial.changes.items[last] != .ground_went) return false;
    // What went first was there before the trial.
    if (lastOfGround(trial.changes.items[0..last], key) == null) return false;
    const gone = trial.changes.orderedRemove(last).ground_went;
    unmake(owner, gone.record.id, gone.record.shape);
    return true;
}

/// Where the last change of the static mesh `key` stands.
fn lastOfGround(changes: []const Trial.Change, key: u64) ?usize {
    var at = changes.len;
    while (at != 0) {
        at -= 1;
        switch (changes[at]) {
            .ground_made => |made| if (made == key) return at,
            .ground_went => |*gone| if (gone.key == key) return at,
            .made, .went => {},
        }
    }
    return null;
}

/// The static mesh `key` has just got its body, room for that `reserve`d.
pub fn noteGround(owner: *JoltWorld, key: u64) void {
    if (owner.trial) |*trial| trial.changes.appendAssumeCapacity(.{ .ground_made = key });
}
