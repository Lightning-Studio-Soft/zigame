//! **The rooms of the level, as the host asks who is told of what**
//! (docs/NETWORKING.md → "Who is told"): every `Room` with its box and the
//! rooms seen from it, gathered once a snapshot.
//!
//! A thing is in the smallest room that holds it, or in none. A player is told
//! of what is in no room, of what is in the rooms it stands in or beside
//! (`Room.margin`), and of what is in the rooms those open to.
//!
//! Pure decisions over the world, no I/O.
const std = @import("std");
const components = @import("../components/mod.zig");
const room_mod = @import("../components/room.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const math = @import("../math/vec.zig");
const volume = @import("../components/volume.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;

/// The most rooms whose things are kept from who does not see in: a scene's
/// first ones, by their ids. What stands in the rest is told to everyone.
pub const max_rooms: usize = 256;
/// A player leaves a room this much farther out than they came in, metres, and
/// a thing a client has stays until it is this far inside a room not told: one
/// that stands in a doorway does not come and go.
pub const leave_margin: f32 = 1;

/// Which of the first `max_rooms`, and where no room is.
pub const Set = std.StaticBitSet(max_rooms + 2);
/// The place in a `Set` of where no room is.
const outdoors = max_rooms;
/// The one place of all the rooms past `max_rooms`, for who stands in one.
const beyond = max_rooms + 1;

const Room = struct {
    entity: Entity,
    box: volume.Box,
    margin: f32,
    /// The rooms seen from it.
    sees: Set,
};

/// The rooms a player stands in or beside, and what is seen from there.
pub const View = struct {
    standing: Set = .empty,
    seen: Set = .empty,

    fn stand(self: *View, room: *const Room, place: usize, anchor: math.Vec, before: *const Set) void {
        const reach = room.margin + if (before.isSet(place)) leave_margin else 0;
        if (!grown(room.box, reach).holds(anchor)) return;
        self.standing.set(place);
        self.seen.setUnion(room.sees);
    }
};

pub const Rooms = struct {
    /// The first `max_rooms`, each at its place in a `Set`.
    list: []const Room = &.{},
    /// Those past them: who stands in one sees what it opens to, and what
    /// stands in one everybody is told of.
    rest: []const Room = &.{},
    /// What is seen from where no room is.
    outdoors_sees: Set = .empty,

    /// The scene's, into `arena`.
    pub fn gather(arena: std.mem.Allocator, world: *const World) error{OutOfMemory}!Rooms {
        const holders = world.entitiesWith(components.Room);
        if (holders.len == 0) return .{};
        const entities = try arena.dupe(Entity, holders);
        std.mem.sort(Entity, entities, {}, std.sort.asc(Entity));
        const all = try arena.alloc(Room, entities.len);
        // The last room of each name, and before each room the one before it.
        var named: std.StringHashMapUnmanaged(usize) = .empty;
        const before = try arena.alloc(?usize, entities.len);
        for (all, before, entities, 0..) |*room, *same, entity, index| {
            const component = world.getComponent(entity, components.Room).?;
            room.* = .{
                .entity = entity,
                .box = .{ .centre = world_matrices.positionOf(world, entity) + component.offset, .half = component.size },
                .margin = @max(component.margin, 0),
                .sees = .empty,
            };
            const place = try named.getOrPut(arena, world.getName(entity) orelse "");
            same.* = if (place.found_existing) place.value_ptr.* else null;
            place.value_ptr.* = index;
        }
        const count = @min(all.len, max_rooms);
        var self = Rooms{ .list = all[0..count], .rest = all[count..] };
        self.outdoors_sees.set(outdoors);
        for (all, 0..) |*room, index| {
            if (index < count) room.sees.set(index);
            room.sees.set(outdoors);
            var names = world.getComponent(room.entity, components.Room).?.neighbours();
            while (names.next()) |name| {
                if (std.mem.eql(u8, name, room_mod.outside)) {
                    if (index < count) self.outdoors_sees.set(index);
                    continue;
                }
                var there = named.get(name);
                while (there) |other| : (there = before[other]) {
                    if (other < count) room.sees.set(other);
                    if (index < count) all[other].sees.set(index);
                }
            }
        }
        return self;
    }

    /// Where a thing at `position` is: the smallest room that holds it.
    pub fn at(self: *const Rooms, position: math.Vec) ?usize {
        var found: ?usize = null;
        var smallest: f32 = std.math.inf(f32);
        for (self.list, 0..) |*room, index| {
            if (!room.box.holds(position)) continue;
            const half: [4]f32 = @abs(room.box.half);
            const size = half[0] * half[1] * half[2];
            if (size >= smallest) continue;
            smallest = size;
            found = index;
        }
        return found;
    }

    /// Where a player at `anchor` stands and what is seen from there; `before`
    /// is where they stood when this was asked last.
    pub fn from(self: *const Rooms, anchor: math.Vec, before: *const Set) View {
        var view = View{};
        for (self.list, 0..) |*room, index| view.stand(room, index, anchor, before);
        for (self.rest) |*room| view.stand(room, beyond, anchor, before);
        if (view.standing.count() == 0) view.seen = self.outdoors_sees;
        return view;
    }

    /// Whether who sees `seen` is told of a thing at `position`; `was_told`: it
    /// is now.
    pub fn tells(self: *const Rooms, seen: *const Set, position: math.Vec, was_told: bool) bool {
        const inside = self.at(position) orelse return true;
        if (seen.isSet(inside)) return true;
        return was_told and !wellInside(self.list[inside].box, position);
    }

    /// The name of the room there, for a person.
    pub fn nameAt(self: *const Rooms, world: *const World, position: math.Vec) ?[]const u8 {
        return world.getName(self.list[self.at(position) orelse return null].entity) orelse "a room";
    }
};

fn grown(box: volume.Box, by: f32) volume.Box {
    return .{ .centre = box.centre, .half = @abs(box.half) + math.vec3(by, by, by) };
}

/// `leave_margin` from every wall, in a small room half way to its middle. A
/// thing on the floor is as far inside as it gets.
fn wellInside(box: volume.Box, position: math.Vec) bool {
    const half = @abs(box.half);
    const wall = @min(half * math.vec3(0.5, 0, 0.5), math.vec3(leave_margin, 0, leave_margin));
    return (volume.Box{ .centre = box.centre, .half = half - wall }).holds(position);
}

test {
    _ = @import("rooms_tests.zig");
}
