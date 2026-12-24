//! The rays of a snapshot shared between players with much to look at: a row of
//! them before a long wall, and a crowd of things behind it.
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const physics_mod = @import("../physics/physics.zig");
const relevance = @import("relevance.zig");
const rooms_mod = @import("rooms.zig");
const sight = @import("sight.zig");
const sight_turns = @import("sight_turns.zig");
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Entity = u32;
const Kept = relevance.Kept;

const Field = struct {
    world: World,
    simulation: *physics_mod.PhysicsWorld,
    rooms: rooms_mod.Rooms = .{},
    turns: sight_turns.Turns,
    players: [16]Entity = undefined,
    /// The clients': everybody's but the first, who is the host's own.
    viewers: [15]relevance.Viewer = undefined,
    clients: usize,
    things: std.ArrayList(Entity) = .empty,
    spacing: f32,
    tick: u64 = 100,

    fn start(players: u8, spacing: f32, hidden: usize) !*Field {
        const self = try allocator.create(Field);
        errdefer allocator.destroy(self);
        const simulation = try physics_mod.PhysicsWorld.createWith(allocator, .three_d);
        self.* = .{ .world = World.init(allocator), .simulation = simulation, .turns = .init(allocator), .clients = players - 1, .spacing = spacing };
        for (self.players[0..players], 0..) |*player, index| {
            player.* = try self.make(self.inTheRow(index));
            try self.world.setComponent(player.*, components.CharacterBody, .{});
            try self.world.setComponent(player.*, components.PlayerSlot, .{ .slot = @intCast(index + 1) });
        }
        for (self.viewers[0..self.clients], 2..) |*viewer, slot| viewer.* = .{ .slot = @intCast(slot) };
        const wall = try self.world.createNamedEntity("Wall");
        try self.world.setComponent(wall, components.Transform, .{ .position = math.vec3(0, 10, -6) });
        var look = components.MeshRenderer{};
        look.setMesh("cube");
        try self.world.setComponent(wall, components.MeshRenderer, look);
        try self.world.setComponent(wall, components.RigidBody, .{ .motion = .static });
        try self.world.setComponent(wall, components.Collider, .{ .size = math.vec3(60, 10, 0.2) });
        for (0..hidden) |index| {
            const column: f32 = @floatFromInt(index % 40);
            const row: f32 = @floatFromInt(index / 40);
            try self.things.append(allocator, try self.make(.{ column - 20, 1, -12 - row }));
        }
        simulation.sync(&self.world);
        return self;
    }

    fn deinit(self: *Field) void {
        for (self.viewers[0..self.clients]) |*viewer| viewer.deinit(allocator);
        self.turns.deinit();
        self.things.deinit(allocator);
        self.simulation.destroy();
        self.world.deinit();
        allocator.destroy(self);
    }

    fn make(self: *Field, at: [3]f32) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, components.Transform, .{ .position = math.vec3(at[0], at[1], at[2]) });
        try self.world.setComponent(entity, components.Replicated, .{});
        return entity;
    }

    fn inTheRow(self: *const Field, index: usize) [3]f32 {
        return .{ (@as(f32, @floatFromInt(index)) - 7.5) * self.spacing, 0.9, 0 };
    }

    fn put(self: *Field, entity: Entity, at: [3]f32) void {
        self.world.getComponentMut(entity, components.Transform).?.position = math.vec3(at[0], at[1], at[2]);
        self.simulation.sync(&self.world);
    }

    fn scene(self: *Field) relevance.Scene {
        return .{ .allocator = allocator, .world = &self.world, .physics = self.simulation, .rooms = &self.rooms, .sight = true, .tick = self.tick };
    }

    /// Two ticks later, one snapshot with `budget` rays.
    fn snapshot(self: *Field, budget: u32) !void {
        self.tick += 2;
        const now = self.scene();
        var viewers: [15]*relevance.Viewer = undefined;
        for (self.viewers[0..self.clients], viewers[0..self.clients]) |*viewer, *pointer| {
            viewer.look(&now);
            pointer.* = viewer;
        }
        try self.turns.take(&now, viewers[0..self.clients], budget);
    }

    fn kept(self: *Field, client: usize, thing: Entity) ?Kept {
        return relevance.decide(&self.scene(), &self.viewers[client], thing, false);
    }

    /// Whether `thing` is kept for the same reason from every client whose
    /// player stands in the row, its own left out.
    fn all(self: *Field, thing: Entity, why: ?Kept) bool {
        for (self.players[1..][0..self.clients], 0..) |player, client| {
            if (player == thing or self.world.getComponent(player, components.Transform).?.position[2] != 0) continue;
            if (self.kept(client, thing) != why) return false;
        }
        return true;
    }
};

const plenty = sight_turns.rays_a_snapshot;

test "sixteen players and two hundred hidden things: who steps into plain view is seen by everyone within a tenth of a second, and a crate within half a one" {
    const field = try Field.start(16, 3, 200);
    defer field.deinit();
    const runner = field.players[15];
    const crate = field.things.items[0];
    field.put(runner, .{ 15, 0.9, -14 });
    // From nothing: how long until every player has all they see, and until
    // whatever is hidden is known to be.
    const began = field.tick;
    var met: ?u64 = null;
    var known: ?u64 = null;
    while (known == null) {
        try field.snapshot(plenty);
        if (field.tick > began + 300) return error.TestUnexpectedResult;
        if (met == null) {
            for (field.players[0..15]) |player| {
                if (!field.all(player, null)) break;
            } else met = field.tick - began;
        }
        for (field.things.items) |thing| {
            if (!field.all(thing, .sight)) break;
        } else known = field.tick - began;
    }
    try expect(field.all(runner, .sight));
    // A while later, both come out at once.
    for (0..100) |_| try field.snapshot(plenty);
    try expect(field.all(runner, .sight) and field.all(crate, .sight));
    field.put(runner, field.inTheRow(15));
    field.put(crate, .{ 0, 1, -3 });
    const out = field.tick;
    var runner_seen: ?u64 = null;
    var crate_seen: ?u64 = null;
    while (runner_seen == null or crate_seen == null) {
        try field.snapshot(plenty);
        if (field.tick > out + 300) return error.TestUnexpectedResult;
        if (runner_seen == null and field.all(runner, null)) runner_seen = field.tick - out;
        if (crate_seen == null and field.all(crate, null)) crate_seen = field.tick - out;
    }
    std.debug.print("16 players, 200 hidden things: from nothing everybody has the others after {d} ticks and all that is hidden is known after {d}; one who steps out is seen by all after {d} ticks, a crate after {d}\n", .{ met.?, known.?, runner_seen.?, crate_seen.? });
    try expect(met.? <= 12);
    try expect(known.? <= 90);
    try expect(runner_seen.? <= 8);
    try expect(crate_seen.? <= 28);
}

test "the players take turns, and a snapshot goes on after the one who had the last" {
    // All of them side by side, so that they have nobody to look for.
    const field = try Field.start(4, 1, 100);
    defer field.deinit();
    for (1..9) |count| {
        // Rays for seven things: never the same for each of three.
        try field.snapshot(7 * sight.rays_a_turn);
        var had: [3]usize = @splat(0);
        for (&had, field.viewers[0..3]) |*mine, *viewer| {
            for (field.things.items) |thing| {
                const look = viewer.sight.looks.getPtr(thing) orelse continue;
                if (look.tried > 0 or look.hidden) mine.* += 1;
            }
        }
        const sum = had[0] + had[1] + had[2];
        try expectEqual(count * 7, sum);
        if (std.mem.max(usize, &had) - std.mem.min(usize, &had) > 1) {
            std.debug.print("after {d} snapshots: {any}\n", .{ count, had });
            return error.TestUnexpectedResult;
        }
    }
}

test "what stands right before a player takes no ray, and of what nobody looked at yet nothing is said" {
    const field = try Field.start(3, 1.5, 30);
    defer field.deinit();
    // Not a ray for anyone.
    try field.snapshot(0);
    for (field.players[0..3]) |player| try expect(field.all(player, null));
    for (field.things.items) |thing| try expect(field.all(thing, .unasked));
    // One turn is not enough to know that a thing is hidden.
    try field.snapshot(2 * sight.rays_a_turn);
    for (field.things.items) |thing| try expect(!field.all(thing, .sight));
    for (0..40) |_| try field.snapshot(plenty / 8);
    for (field.things.items) |thing| try expect(field.all(thing, .sight));
}

test "of what is there for its parts each part is looked for, and it is told with the first that is seen" {
    const field = try Field.start(2, 3, 0);
    defer field.deinit();
    // It stands in plain view itself, and has nothing to show there.
    const root = try field.make(.{ 0, 1, 0 });
    field.world.getComponentMut(root, components.Replicated).?.audience = .parts;
    const parts = [_]Entity{ try field.make(.{ -5, 0, -12 }), try field.make(.{ 5, 0, -12 }) };
    for (parts) |part| try field.world.setParent(part, root);
    for (0..10) |_| try field.snapshot(plenty);
    for ([_]Entity{ root, parts[0], parts[1] }) |thing| try expectEqual(@as(?Kept, .sight), field.kept(0, thing));
    // One steps out before the wall.
    field.put(parts[1], .{ 5, 0, -4 });
    for (0..10) |_| try field.snapshot(plenty);
    for ([_]Entity{ root, parts[1] }) |thing| try expectEqual(@as(?Kept, null), field.kept(0, thing));
    try expectEqual(@as(?Kept, .sight), field.kept(0, parts[0]));
    try expect(!field.viewers[0].sight.looks.contains(root));
}

test "a thing that shows on one side only is found when its turn comes, however few the rays" {
    const field = try Field.start(2, 3, 41);
    defer field.deinit();
    // The wall ends at 60. A player right before its end has forty things
    // hidden behind it, and farther off a box of which half a metre sticks out.
    field.put(field.players[1], .{ 60, 0.9, 0 });
    for (field.things.items[1..], 0..) |thing, index| {
        const column: f32 = @floatFromInt(index % 20);
        const row: f32 = @floatFromInt(index / 20);
        field.put(thing, .{ 58 - column, 1, -8 - row });
    }
    const box = field.things.items[0];
    try field.world.setComponent(box, components.RigidBody, .{ .motion = .kinematic });
    try field.world.setComponent(box, components.Collider, .{ .size = math.vec3(1.5, 0.5, 0.5) });
    field.put(box, .{ 59.2, 1, -30 });
    // Rays for two things a snapshot.
    try field.snapshot(2 * sight.rays_a_turn);
    var snapshots: usize = 1;
    while (field.kept(0, box)) |why| : (snapshots += 1) {
        try expectEqual(Kept.unasked, why);
        if (snapshots > 60) return error.TestUnexpectedResult;
        try field.snapshot(2 * sight.rays_a_turn);
    }
    try expect(snapshots > 10);
}
