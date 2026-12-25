//! **What touches one who falls** (docs/PHYSICS.md → "Collision events"): a
//! character is a capsule while it stands and sixteen bodies while it lies, and
//! a game hears of it as one thing. What touches it is told once as it begins
//! and once as it ends, whichever of those bodies does the touching and whether
//! they are awake or asleep.
const std = @import("std");
const types = @import("types.zig");
const world_mod = @import("../ecs/world.zig");
const JoltWorld = @import("jolt_world.zig").JoltWorld;

const Entity = world_mod.Entity;
const pairOf = types.OverlapSet.key;
const names = types.OverlapSet.names;

/// How two that touch do it.
pub const Touch = packed struct(u32) {
    /// How many parts of a body. None: the two were told of, and their bodies
    /// went for others or fell asleep. The step says whether they still do.
    parts: u24 = 0,
    /// Steps something of the two was awake, and none of it met.
    missed: u8 = 0,
};

/// Steps something may be awake and meet nothing before it touches no more: a
/// part that wakes through its joints is first looked at in the step after.
const patience: u8 = 1;

/// Every pair with a body that fell in it (`jolt_skeletons.Table.touches`).
pub const Pairs = std.AutoHashMapUnmanaged(u64, Touch);

/// One more part touches: whether the two only now begin to. A body that
/// touches itself tells nobody.
pub fn begin(self: *JoltWorld, first: Entity, second: Entity) bool {
    if (first == second) return false;
    const held = self.skeletons.touches.getOrPut(self.allocator, pairOf(first, second)) catch return true;
    const parts = if (held.found_existing) held.value_ptr.parts else 0;
    held.value_ptr.* = .{ .parts = parts +| 1 };
    return !held.found_existing;
}

/// One part less: whether that was the last, and the two touch no more. While
/// both are `asleep` they still do.
pub fn end(self: *JoltWorld, first: Entity, second: Entity, asleep: bool) bool {
    if (first == second) return false;
    const pair = pairOf(first, second);
    const touch = self.skeletons.touches.getPtr(pair) orelse return false;
    touch.parts -|= 1;
    if (touch.parts > 0 or asleep) return false;
    _ = self.skeletons.touches.remove(pair);
    return true;
}

/// Whether two that touch now, neither with a part of a body, did so before:
/// the one that lay in it stands in it again.
pub fn goesOn(self: *JoltWorld, first: Entity, second: Entity) bool {
    return self.skeletons.touches.count() > 0 and self.skeletons.touches.remove(pairOf(first, second));
}

/// The bodies `carrier` touches with are gone, and others of it may have come
/// for them: nobody is told anything until the step has said whether those
/// touch the same.
pub fn handOver(self: *JoltWorld, carrier: Entity) void {
    forgetParts(self, carrier);
    var pairs = self.touching.pairs.keyIterator();
    while (pairs.next()) |pair| {
        if (names(pair.*, carrier)) self.skeletons.touches.put(self.allocator, pair.*, .{}) catch continue;
    }
}

/// `entity` is gone, or its number is another thing's: nothing that is known
/// of what it touches holds any more, and nobody is told.
pub fn forget(self: *JoltWorld, entity: Entity) void {
    self.touching.removeEntity(self.allocator, entity);
    forgetParts(self, entity);
}

fn forgetParts(self: *JoltWorld, entity: Entity) void {
    const touches = &self.skeletons.touches;
    if (touches.count() == 0) return;
    var gone: std.ArrayList(u64) = .empty;
    defer gone.deinit(self.allocator);
    var pairs = touches.keyIterator();
    while (pairs.next()) |pair| {
        if (names(pair.*, entity)) gone.append(self.allocator, pair.*) catch continue;
    }
    for (gone.items) |pair| _ = touches.remove(pair);
}

/// After the step: tell of those that waited for it and touch no more. Of what
/// is gone altogether nobody is told, as of any other body.
pub fn afterStep(self: *JoltWorld) void {
    const touches = &self.skeletons.touches;
    if (touches.count() == 0) return;
    const world = self.skeletons.world orelse return;
    var ended: std.ArrayList(u64) = .empty;
    defer ended.deinit(self.allocator);
    var pairs = touches.iterator();
    while (pairs.next()) |pair| {
        const touch = pair.value_ptr;
        if (touch.parts > 0) continue;
        const first, const second = types.OverlapSet.both(pair.key_ptr.*);
        if (world.isAlive(first) and world.isAlive(second)) {
            if (rests(self, first, second)) {
                touch.missed = 0;
                continue;
            }
            touch.missed += 1;
            if (touch.missed <= patience) continue;
        }
        ended.append(self.allocator, pair.key_ptr.*) catch continue;
    }
    // By their numbers: a map has an order of its own.
    std.mem.sort(u64, ended.items, {}, std.sort.asc(u64));
    for (ended.items) |pair| {
        _ = touches.remove(pair);
        const first, const second = types.OverlapSet.both(pair);
        if (world.isAlive(first) and world.isAlive(second)) {
            self.pushEvent(.{ .a = first, .b = second, .began = false, .is_trigger = isTrigger(self, first) or isTrigger(self, second) });
        } else self.touching.remove(first, second);
    }
}

fn isTrigger(self: *const JoltWorld, entity: Entity) bool {
    const record = self.bodies.getPtr(entity) orelse return false;
    return record.signature.is_trigger;
}

/// Whether two that touched do so still, with nothing awake to say it: one of
/// them lies asleep, and the other goes nowhere either.
fn rests(self: *const JoltWorld, first: Entity, second: Entity) bool {
    const one = howStill(self, first);
    const other = howStill(self, second);
    return one != .awake and other != .awake and (one == .asleep or other == .asleep);
}

/// `asleep` is said of one who fell only.
fn howStill(self: *const JoltWorld, entity: Entity) enum { awake, asleep, still } {
    if (self.characters.contains(entity)) return .awake;
    if (self.skeletons.find(entity)) |record| if (record.carrier == entity and record.mode == .limp) {
        for (record.parts[0..record.count]) |part| if (part.body.isActive()) return .awake;
        return .asleep;
    };
    // The ground is made of bodies that are not in this table.
    const record = self.bodies.getPtr(entity) orelse return .still;
    return if (record.body.isActive()) .awake else .still;
}

test {
    _ = @import("ragdoll_touch_tests.zig");
}
