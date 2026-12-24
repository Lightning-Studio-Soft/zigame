//! **What one client has of the host's world** (docs/NETWORKING.md → "What
//! appears and what goes"): the things it was told of or loaded with the scene,
//! those it should have and was not told of yet, and those kept from it.
//! `roster.zig` is how it is told; `state_sync_host.zig` decides what.
const std = @import("std");
const description = @import("description.zig");
const replication = @import("replication.zig");
const roster = @import("roster.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;
const EntityRef = @import("../ecs/entity_ref.zig").EntityRef;
const Record = replication.Record;
const World = @import("../ecs/world.zig").World;

pub const HostRoster = struct {
    allocator: Allocator,
    teller: roster.Teller,
    /// What it was told of, or loaded with the scene.
    things: std.AutoHashMapUnmanaged(Entity, Thing) = .empty,
    /// What came with those told of: the parts under them.
    parts: std.AutoHashMapUnmanaged(Entity, Part) = .empty,
    /// Kept from it by relevance.
    out: std.AutoHashMapUnmanaged(Entity, void) = .empty,
    /// What it should have and was not told of yet.
    wanted: std.ArrayList(Wanted) = .empty,
    /// Told of and not said to be there yet, the oldest first.
    told: std.ArrayList(Told) = .empty,
    /// Bytes it may be told now. Below 0: a thing took more than there was,
    /// and the next ones wait for it.
    allowance: isize = 0,
    /// Bytes it was told since the last snapshot.
    spent: usize = 0,
    /// What it had and is gone, the last `went_len`: an action about one of
    /// them may be on its way.
    went: [went_len]Went = @splat(.{}),
    went_count: usize = 0,

    const went_len = 512;
    const Went = struct { who: EntityRef = .none, number: u32 = 0 };

    pub const Thing = struct {
        /// Its birth, which tells it from the next one on its id.
        born: u64,
        /// The entry that told of it; 0: it came with the scene.
        number: u32 = 0,
        /// The client has said that it has it.
        here: bool = true,
        /// Its state as it was told of, until the client acknowledged one in a
        /// snapshot: while it is still so, there is nothing to send.
        state: ?Record = null,
        /// The parts it came with. Of one told of its own copy; of the scene's
        /// (`number` 0) the host's list.
        parts: []const EntityRef = &.{},

        pub fn forgetState(self: *Thing, allocator: Allocator) void {
            if (self.state) |*state| state.deinit(allocator);
            self.state = null;
        }

        fn deinit(self: *Thing, allocator: Allocator) void {
            self.forgetState(allocator);
            if (self.number != 0) allocator.free(self.parts);
            self.* = undefined;
        }
    };

    /// `of`: the thing it came with; null once that went and left it behind.
    /// `number`: the entry that told of both.
    const Part = struct { of: ?Entity, born: u64, number: u32 };

    pub const Wanted = struct {
        entity: Entity,
        /// It was there before, kept from this client until now.
        back: bool,
        /// How far from the client's player (`own` for what is that player's),
        /// and how deep in its tree.
        distance: f32 = 0,
        depth: u32 = 0,

        pub fn nearest(_: void, a: Wanted, b: Wanted) bool {
            if (a.distance != b.distance) return a.distance < b.distance;
            if (a.depth != b.depth) return a.depth < b.depth;
            return a.entity < b.entity;
        }
    };

    const Told = struct { number: u32, entity: Entity };

    pub fn init(allocator: Allocator) HostRoster {
        return .{ .allocator = allocator, .teller = .init(allocator) };
    }

    pub fn deinit(self: *HostRoster) void {
        self.teller.deinit();
        var things = self.things.valueIterator();
        while (things.next()) |thing| thing.deinit(self.allocator);
        self.things.deinit(self.allocator);
        self.parts.deinit(self.allocator);
        self.out.deinit(self.allocator);
        self.wanted.deinit(self.allocator);
        self.told.deinit(self.allocator);
        self.* = undefined;
    }

    // ─── What it has ────────────────────────────────────────────────────────

    /// It has `entity`, or is on its way to having it.
    pub fn has(self: *const HostRoster, entity: Entity) bool {
        return self.things.contains(entity);
    }

    /// It said that it has `entity`.
    pub fn isHere(self: *const HostRoster, entity: Entity) bool {
        const thing = self.things.getPtr(entity) orelse return false;
        return thing.here;
    }

    /// It has the entity born `born` on this id as a part of something.
    pub fn hasPart(self: *const HostRoster, entity: Entity, born: u64) bool {
        const part = self.parts.get(entity) orelse return false;
        return part.born == born;
    }

    /// How many things it has.
    pub fn count(self: *const HostRoster) usize {
        return self.things.count();
    }

    /// **Which entity it means by `id`**, told of by the entry `told` (0: it
    /// came with the scene), whether that is there still or gone. Null when it
    /// was told of none: nothing of this id is its to know.
    pub fn meant(self: *const HostRoster, id: Entity, told: u32) ?EntityRef {
        if (self.things.get(id)) |thing| {
            if (thing.number == told) return .{ .entity = id, .born = thing.born };
        }
        if (self.parts.get(id)) |part| {
            if (part.number == told) return .{ .entity = id, .born = part.born };
        }
        for (&self.went) |*went| {
            if (went.who.entity == id and went.number == told) return went.who;
        }
        return null;
    }

    /// **Its game went to another scene**: nothing it had is there.
    pub fn startAgain(self: *HostRoster) void {
        var things = self.things.valueIterator();
        while (things.next()) |thing| thing.deinit(self.allocator);
        self.things.clearRetainingCapacity();
        self.parts.clearRetainingCapacity();
        self.out.clearRetainingCapacity();
        self.wanted.clearRetainingCapacity();
        self.told.clearRetainingCapacity();
        self.went = @splat(.{});
        self.went_count = 0;
    }

    // ─── What it is told ────────────────────────────────────────────────────

    /// What follows is about the scene its `load`th load brought it to.
    pub fn scene(self: *HostRoster, load: u32, tick: u64) error{OutOfMemory}!void {
        const before = self.teller.unsent();
        try self.teller.scene(load, tick);
        self.pay(self.teller.unsent() - before);
    }

    /// What follows is about another scene than the one it is in.
    pub fn away(self: *HostRoster, tick: u64) error{OutOfMemory}!void {
        const before = self.teller.unsent();
        try self.teller.away(tick);
        self.pay(self.teller.unsent() - before);
    }

    /// What follows is its own player's (`begins`), or that was all of it.
    pub fn together(self: *HostRoster, begins: bool, tick: u64) error{OutOfMemory}!void {
        const before = self.teller.unsent();
        try self.teller.together(begins, tick);
        self.pay(self.teller.unsent() - before);
    }

    /// A thing of the scene both loaded, with its `parts` (the caller's, there
    /// as long as this is).
    pub fn fromScene(self: *HostRoster, who: EntityRef, parts: []const EntityRef) error{OutOfMemory}!void {
        try self.things.put(self.allocator, who.entity, .{ .born = who.born, .parts = parts });
    }

    /// It should have `entity`.
    pub fn want(self: *HostRoster, entity: Entity, back: bool) error{OutOfMemory}!void {
        try self.wanted.append(self.allocator, .{ .entity = entity, .back = back });
        _ = self.out.remove(entity);
    }

    /// `entity` is kept from it.
    pub fn keepOut(self: *HostRoster, entity: Entity) error{OutOfMemory}!void {
        try self.out.put(self.allocator, entity, {});
    }

    /// Tell of `who`, there at `tick`; `back`: it was before too, kept from
    /// this client.
    pub fn spawn(self: *HostRoster, who: EntityRef, written: *const description.Written, tick: u64, back: bool) error{OutOfMemory}!void {
        const entity = who.entity;
        try self.things.ensureUnusedCapacity(self.allocator, 1);
        try self.told.ensureUnusedCapacity(self.allocator, 1);
        try self.parts.ensureUnusedCapacity(self.allocator, @intCast(written.parts.len));
        const parts = try self.allocator.dupe(EntityRef, written.parts);
        errdefer self.allocator.free(parts);
        self.pay(if (back) try self.teller.show(written.bytes, tick) else try self.teller.spawn(written.bytes, tick));
        const number = self.teller.count;
        self.things.putAssumeCapacity(entity, .{ .born = who.born, .number = number, .here = false, .parts = parts });
        self.told.appendAssumeCapacity(.{ .number = number, .entity = entity });
        for (written.parts) |part| self.parts.putAssumeCapacity(part.entity, .{ .of = entity, .born = part.born, .number = number });
    }

    /// `entity` is gone at `tick`: tell it, if it has it, and which of the
    /// parts it came with are in `world` still.
    pub fn gone(self: *HostRoster, world: *const World, entity: Entity, tick: u64) error{OutOfMemory}!void {
        if (self.things.getPtr(entity)) |thing| {
            var list: [roster.max_parts]Entity = undefined;
            var staying: usize = 0;
            for (thing.parts) |part| {
                const there = part.get(world) orelse continue;
                if (staying < list.len) list[staying] = there;
                staying += 1;
            }
            const stays: roster.Stays = if (staying == 0)
                .none
            else if (staying == thing.parts.len or staying > list.len)
                .all
            else
                .{ .these = list[0..staying] };
            const before = self.teller.unsent();
            try self.teller.gone(entity, stays, tick);
            self.pay(self.teller.unsent() - before);
            self.went[self.went_count % went_len] = .{ .who = .{ .entity = entity, .born = thing.born }, .number = thing.number };
            self.went_count += 1;
        }
        self.forget(entity, world);
    }

    /// `entity` is no longer its to see.
    pub fn left(self: *HostRoster, entity: Entity, tick: u64) error{OutOfMemory}!void {
        try self.out.ensureUnusedCapacity(self.allocator, 1);
        const before = self.teller.unsent();
        try self.teller.left(entity, tick);
        self.pay(self.teller.unsent() - before);
        self.forget(entity, null);
        self.out.putAssumeCapacity(entity, {});
    }

    fn pay(self: *HostRoster, bytes: usize) void {
        self.allowance -|= @intCast(bytes);
        self.spent += bytes;
    }

    /// It has `entity` no more, nor its parts, but for those that are in
    /// `world` still.
    fn forget(self: *HostRoster, entity: Entity, world: ?*const World) void {
        if (self.things.fetchRemove(entity)) |removed| {
            var thing = removed.value;
            for (thing.parts) |part| {
                const mine = self.parts.getPtr(part.entity) orelse continue;
                if (mine.of != entity or mine.born != part.born) continue;
                const stays = if (world) |there| part.isAlive(there) else false;
                if (stays) mine.of = null else _ = self.parts.remove(part.entity);
            }
            thing.deinit(self.allocator);
        }
        _ = self.out.remove(entity);
        for (self.wanted.items, 0..) |wanted, index| {
            if (wanted.entity != entity) continue;
            _ = self.wanted.orderedRemove(index);
            break;
        }
        for (self.told.items, 0..) |told, index| {
            if (told.entity != entity) continue;
            _ = self.told.orderedRemove(index);
            break;
        }
    }

    /// The client has read the first `number` entries: what they told of is
    /// there.
    pub fn heard(self: *HostRoster, number: u32) void {
        var done: usize = 0;
        for (self.told.items) |told| {
            if (@as(i32, @bitCast(number -% told.number)) < 0) break;
            if (self.things.getPtr(told.entity)) |thing| thing.here = true;
            done += 1;
        }
        self.told.replaceRangeAssumeCapacity(0, done, &.{});
    }
};

test {
    _ = @import("host_roster_tests.zig");
}
