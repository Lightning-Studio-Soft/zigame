//! **A break that can be taken back, in 2D** (docs/PHYSICS.md → "A trial").
//! `jolt_trial.zig` tells the whole of it: while a chunk of the agent's Lua
//! runs, the body of a thing that breaks is set aside, never destroyed.
//!
//! Aside is a body without a name here (`box2d_world.nameBody`), a car with
//! its wheels: no query finds it. Box2D itself is not told. It ends the
//! contacts of a body it switches off (`b2Body_Disable`), and what had rested on
//! a thing that is put back would land on it anew: a ball was metres away ninety
//! steps later. No step is taken in a trial, for a `sync` ends it, so nothing
//! bumps into what is aside. There is no ground to dig in 2D.
const std = @import("std");
const box2d = @import("box2d");
const box2d_world = @import("box2d_world.zig");
const box2d_joints = @import("box2d_joints.zig");
const box2d_vehicles = @import("box2d_vehicles.zig");
const World = @import("../ecs/world.zig").World;

const Entity = @import("../ecs/sparse_set.zig").Entity;
const BodyRecord = box2d_world.BodyRecord;
const Box2dWorld = box2d_world.Box2dWorld;

/// What a trial changed in the set of bodies, first change first.
pub const Trial = struct {
    changes: std.ArrayList(Change) = .empty,

    const Change = union(enum) {
        /// This entity got a body.
        made: Entity,
        /// This entity's body was set aside.
        went: struct { entity: Entity, record: BodyRecord },
    };
};

/// From here to `keep` or `undo` no body is destroyed.
pub fn begin(owner: *Box2dWorld) void {
    keep(owner);
    owner.trial = .{};
}

/// The changes stand: what was set aside is destroyed. Nothing without a trial.
pub fn keep(owner: *Box2dWorld) void {
    var trial = owner.trial orelse return;
    owner.trial = null;
    defer trial.changes.deinit(owner.allocator);
    for (trial.changes.items) |change| switch (change) {
        .made => {},
        .went => |gone| {
            // With what was built on it, as `Box2dWorld.removeEntity` does.
            box2d_joints.dropTouching(owner, gone.entity);
            box2d_vehicles.drop(owner, gone.entity);
            box2d.b2DestroyBody(gone.record.id);
            owner.touching.removeEntity(owner.allocator, gone.entity);
        },
    };
}

/// As if nothing had been made or had gone since `begin`. `restoreState` then
/// puts the places and the speeds back. False when the trial has ended before,
/// and what it changed stands.
pub fn undo(owner: *Box2dWorld) bool {
    var trial = owner.trial orelse return false;
    owner.trial = null;
    defer trial.changes.deinit(owner.allocator);
    // A body that comes back finds room: every one that came after it is gone
    // again by then, and a table never gets smaller.
    while (trial.changes.pop()) |change| switch (change) {
        .made => |entity| {
            const made = owner.bodies.fetchRemove(entity) orelse continue;
            box2d.b2DestroyBody(made.value.id);
        },
        .went => |gone| {
            owner.bodies.putAssumeCapacity(gone.entity, gone.record);
            nameAll(owner, gone.entity, gone.record.id, gone.entity);
        },
    };
    return true;
}

/// **`break_now` during a trial**: `broken` has no body from here on, and each
/// of `pieces` has its own. Everything else waits for the next `sync`.
pub fn exchange(owner: *Box2dWorld, world: *World, broken: Entity, pieces: []const Entity) error{OutOfMemory}!void {
    // For each piece its own body, and the one its id may still have from an
    // entity that went since the last `sync`.
    try owner.trial.?.changes.ensureUnusedCapacity(owner.allocator, 1 + 2 * pieces.len);
    setAside(owner, broken);
    for (pieces) |piece| {
        setAside(owner, piece);
        owner.syncBody(world, piece);
        const record = owner.bodies.getPtr(piece) orelse continue;
        record.made_at = world.write_revision;
        owner.trial.?.changes.appendAssumeCapacity(.{ .made = piece });
    }
}

fn setAside(owner: *Box2dWorld, entity: Entity) void {
    const gone = owner.bodies.fetchRemove(entity) orelse return;
    nameAll(owner, entity, gone.value.id, null);
    owner.trial.?.changes.appendAssumeCapacity(.{ .went = .{ .entity = entity, .record = gone.value } });
}

/// Give the body of `entity`, and its wheels when it is a car, a name or none.
fn nameAll(owner: *Box2dWorld, entity: Entity, body: box2d.b2BodyId, name: ?Entity) void {
    box2d_world.nameBody(body, name);
    const car = owner.vehicles.getPtr(entity) orelse return;
    for (car.wheels()) |wheel| box2d_world.nameBody(wheel, name);
}
