const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const rooms_mod = @import("rooms.zig");
const World = @import("../ecs/world.zig").World;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Rooms = rooms_mod.Rooms;
const Set = rooms_mod.Set;

/// A hall of 10 m, a vault behind it, a closet inside the hall, a yard shed.
const House = struct {
    world: World,
    arena: std.heap.ArenaAllocator,

    fn start() !House {
        var self = House{ .world = World.init(std.testing.allocator), .arena = .init(std.testing.allocator) };
        try self.add("Hall", math.vec3(0, 0, 0), math.vec3(5, 3, 5), "Vault");
        try self.add("Vault", math.vec3(10, 0, 0), math.vec3(5, 3, 5), "");
        try self.add("Closet", math.vec3(-4, 0, -4), math.vec3(1, 3, 1), "Hall");
        try self.add("Shed", math.vec3(0, 0, 40), math.vec3(3, 3, 3), "outside");
        return self;
    }

    fn add(self: *House, name: []const u8, at: math.Vec, size: math.Vec, opens_to: []const u8) !void {
        const entity = try self.world.createNamedEntity(name);
        try self.world.setComponent(entity, components.Transform, .{ .position = at });
        var room = components.Room{ .size = size };
        room.setOpensTo(opens_to);
        try self.world.setComponent(entity, components.Room, room);
    }

    fn deinit(self: *House) void {
        self.world.deinit();
        self.arena.deinit();
    }

    fn gather(self: *House) !Rooms {
        return Rooms.gather(self.arena.allocator(), &self.world);
    }
};

/// Whether a player at `anchor` is told of a thing at `thing`.
fn told(rooms: *const Rooms, anchor: math.Vec, thing: math.Vec) bool {
    return rooms.tells(&rooms.from(anchor, &Set.empty).seen, thing, false);
}

test "a player is told of the room they are in, of what it opens to, and of what is in no room" {
    var house = try House.start();
    defer house.deinit();
    const rooms = try house.gather();
    const hall = math.vec3(0, 0, 0);
    const vault = math.vec3(12, 0, 0);
    const closet = math.vec3(-4, 0, -4);
    const shed = math.vec3(0, 0, 40);
    const field = math.vec3(0, 0, 20);

    try std.testing.expectEqualStrings("Hall", rooms.nameAt(&house.world, hall).?);
    // The closet is in the hall's box as well: the smaller one counts.
    try std.testing.expectEqualStrings("Closet", rooms.nameAt(&house.world, closet).?);
    try expectEqual(@as(?[]const u8, null), rooms.nameAt(&house.world, field));

    try expect(told(&rooms, hall, hall));
    // The hall says it opens to the vault, the closet that it opens to the hall:
    // either end is enough. From the vault nothing opens to the closet.
    try expect(told(&rooms, hall, vault) and told(&rooms, vault, hall));
    try expect(told(&rooms, hall, closet) and told(&rooms, closet, hall));
    try expect(!told(&rooms, vault, closet));
    // What is out in the field, everyone has; of the rooms only the open shed.
    for ([_]math.Vec{ hall, vault, closet, shed, field }) |anchor| try expect(told(&rooms, anchor, field));
    try expect(told(&rooms, field, shed) and !told(&rooms, field, hall));
    try expect(!told(&rooms, hall, shed));
    // At the door, two metres out, what is inside is there already.
    try expect(told(&rooms, math.vec3(0, 0, 6.5), hall));
}

/// How far from the middle of a room of five metres a player is, step by step,
/// and whether they see what is in it.
const at_a_door = [_]struct { f32, bool }{ .{ 7.5, false }, .{ 6.9, true }, .{ 7.5, true }, .{ 7.9, true }, .{ 8.1, false }, .{ 7.5, false } };

test "one that stands in the doorway does not come and go" {
    var house = try House.start();
    defer house.deinit();
    const rooms = try house.gather();
    // The player: in at two metres from the wall, out at three.
    var view = rooms_mod.View{};
    for (at_a_door) |step| {
        view = rooms.from(math.vec3(0, 0, step[0]), &view.standing);
        try expectEqual(step[1], rooms.tells(&view.seen, math.vec3(0, 0, 0), false));
    }
    // A thing a client in the shed has, on its way from the field into the hall.
    const seen = rooms.from(math.vec3(0, 0, 40), &Set.empty).seen;
    try expect(rooms.tells(&seen, math.vec3(0, -2.5, 5.1), false));
    try expect(!rooms.tells(&seen, math.vec3(0, -2.5, 4.9), false));
    try expect(rooms.tells(&seen, math.vec3(0, -2.5, 4.1), true));
    try expect(!rooms.tells(&seen, math.vec3(0, -2.5, 3.9), true));
}

test "a level with no room tells everyone, and one with too many says how many tell everyone too" {
    var empty = World.init(std.testing.allocator);
    defer empty.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const none = try Rooms.gather(arena.allocator(), &empty);
    try expect(told(&none, math.vec3(0, 0, 0), math.vec3(500, 0, 0)));

    for (0..rooms_mod.max_rooms + 3) |index| {
        const entity = try empty.createEntity();
        try empty.setComponent(entity, components.Transform, .{ .position = math.vec3(@floatFromInt(index * 20), 0, 0) });
        try empty.setComponent(entity, components.Room, .{});
    }
    const many = try Rooms.gather(arena.allocator(), &empty);
    try expectEqual(@as(usize, 3), many.rest.len);
    try expect(told(&many, math.vec3(20, 0, 0), math.vec3(21, 0, 0)));
    try expect(!told(&many, math.vec3(20, 0, 0), math.vec3(60, 0, 0)));
}

test "who stands in a room past the first 256 sees what it opens to, and everybody what stands in it" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // A row of them, and the last two of the row are past what counts.
    const count = rooms_mod.max_rooms + 2;
    for (0..count) |index| {
        var name: [16]u8 = undefined;
        const entity = try world.createNamedEntity(try std.fmt.bufPrint(&name, "Room{d}", .{index}));
        try world.setComponent(entity, components.Transform, .{ .position = middleOf(index) });
        var room = components.Room{ .size = math.vec3(5, 3, 5) };
        if (index == 5) room.setOpensTo("Room256");
        if (index == 9) room.setOpensTo("outside");
        if (index == 256) room.setOpensTo("Room3");
        if (index == 257) room.setOpensTo("Room3, Room4, outside");
        try world.setComponent(entity, components.Room, room);
    }
    const rooms = try Rooms.gather(arena.allocator(), &world);
    const field = math.vec3(0, 0, 60);

    // What it opens to, what opens to it, and where no room is.
    for ([_]usize{ 3, 5 }) |seen| try expect(told(&rooms, middleOf(256), middleOf(seen)));
    try expect(told(&rooms, middleOf(256), field));
    // They are not outside: what is open to there is not seen from here.
    for ([_]usize{ 4, 7, 9 }) |hidden| try expect(!told(&rooms, middleOf(256), middleOf(hidden)));
    try expect(told(&rooms, middleOf(257), middleOf(4)) and !told(&rooms, middleOf(257), middleOf(5)));
    // What stands in one of these two, everybody has.
    for ([_]math.Vec{ middleOf(3), middleOf(7), middleOf(257), field }) |anchor| try expect(told(&rooms, anchor, middleOf(256)));
    // The door of one of these is a door as well.
    var view = rooms_mod.View{};
    for (at_a_door) |step| {
        view = rooms.from(middleOf(256) + math.vec3(0, 0, step[0]), &view.standing);
        try expectEqual(step[1], rooms.tells(&view.seen, middleOf(3), false));
    }
}

fn middleOf(room: usize) math.Vec {
    return math.vec3(@floatFromInt(room * 20), 0, 0);
}
