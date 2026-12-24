//! A journal takes back exactly what was written while it was attached: at
//! once, the world as it was, whatever the code did to it; later, by what the
//! code added, with everything that happened since kept.
const std = @import("std");
const world_mod = @import("world.zig");
const world_journal = @import("world_journal.zig");
const component_meta = @import("component_meta.zig");
const component_registry = @import("component_registry.zig");
const components = @import("../components/mod.zig");
const digest = @import("../harness/digest.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const WorldJournal = world_journal.WorldJournal;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// Random runs of code to take back.
const rounds = 1_000;

const Kind = enum { idle, attack };

const Row = struct { name: [8]u8 = @splat(0), name_len: u8 = 0, number: f64 = 0 };
const row_fields = [_]component_meta.FieldDescriptor{
    .{ .name = "name", .field_type = .string, .len_field = "name_len" },
    .{ .name = "number", .field_type = .float },
};

const Gun = struct {
    ammo: i32 = 10,
    heat: f32 = 0,
    open: bool = false,
    kind: Kind = .idle,
    label: [8]u8 = @splat(0),
    label_len: u8 = 0,
    /// Another, in one word with fields that have one.
    jammed: bool = false,
    place: @Vector(4, f32) = .{ 0, 0, 0, 0 },
    turn: @Vector(4, f32) = .{ 0, 0, 0, 1 },
    rows: [4]Row = @splat(.{}),
    row_count: u8 = 0,
    /// No descriptor names it: a component's runtime field.
    cooldown: f32 = 0,
};
const gun_fields = [_]component_meta.FieldDescriptor{
    .{ .name = "ammo", .field_type = .int },
    .{ .name = "heat", .field_type = .float },
    .{ .name = "open", .field_type = .bool },
    .{ .name = "kind", .field_type = .enum_field },
    .{ .name = "label", .field_type = .string, .len_field = "label_len" },
    .{ .name = "place", .field_type = .vec3 },
    .{ .name = "turn", .field_type = .vec4, .quaternion = true },
};
const gun_rows = [_]component_meta.RowsDescriptor{
    .{ .name = "rows", .fields = &row_fields, .count_field = "row_count" },
};
const gun_meta = component_meta.describeWithRows(Gun, .{ .name = "Gun" }, &gun_fields, &gun_rows);

const Fixture = struct {
    registry: component_registry.ComponentRegistry,
    world: World,
    parent: Entity,
    first: Entity,
    second: Entity,
    loose: Entity,

    fn init() !Fixture {
        var registry = component_registry.ComponentRegistry.init(allocator);
        errdefer registry.deinit();
        try registry.register(gun_meta);
        var world = World.init(allocator);
        errdefer world.deinit();
        const parent = try world.createNamedEntity("Parent");
        const first = try world.createNamedEntity("First");
        const second = try world.createNamedEntity("Second");
        const loose = try world.createEntity();
        try world.setParent(first, parent);
        try world.setParent(second, parent);
        try world.setComponent(first, Gun, .{ .ammo = 10, .heat = 0.5 });
        try world.setComponent(parent, Gun, .{ .ammo = 3 });
        return .{ .registry = registry, .world = world, .parent = parent, .first = first, .second = second, .loose = loose };
    }

    fn deinit(self: *Fixture) void {
        self.world.deinit();
        self.registry.deinit();
    }

    fn state(self: *const Fixture) u64 {
        return digest.worldDigest(&self.world, &self.registry);
    }
};

test "a journal: taken back at once, the world reads as if the code never ran" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    const before = fixture.state();
    const synced = world.write_revision;

    var journal = WorldJournal.init(allocator);
    defer journal.deinit();
    world.journal = &journal;
    // A bit of everything a handler does.
    world.getComponentMut(fixture.first, Gun).?.ammo -= 1;
    world.getComponentMut(fixture.first, Gun).?.heat += 1;
    try world.setComponent(fixture.loose, Gun, .{});
    world.removeComponent(fixture.parent, Gun);
    try world.setName(fixture.loose, "Named");
    try world.setName(fixture.second, "Renamed");
    try world.setParent(fixture.loose, fixture.second);
    try world.setParentAt(fixture.second, fixture.parent, 0);
    const shot = try world.createNamedEntity("Shot");
    try world.setComponent(shot, Gun, .{ .ammo = 1 });
    try world.setParent(shot, fixture.first);
    // The parent goes with everything it had, its children orphaned; and one
    // it made and took away again itself leaves nothing to undo.
    world.destroyEntity(fixture.parent);
    const brief = try world.createEntity();
    world.destroyEntity(brief);
    world.journal = null;

    try expect(fixture.state() != before);
    try expect(journal.takeBackNow(world));
    try expectEqual(before, fixture.state());
    try expectEqualStrings("Parent", world.getName(fixture.parent).?);
    try std.testing.expectEqualSlices(Entity, &.{ fixture.first, fixture.second }, world.getChildren(fixture.parent).?);
    try expect(!world.isAlive(shot));
    try expect(world.getName(fixture.loose) == null);
    // Not a new entity on its old id: its body and its sound stay its own.
    try expect(!world.bornAfter(fixture.parent, synced));
}

test "a journal: what the code makes is never on the id of what it destroyed, and both go back" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    // Three ids to hand out, in this order: 5, 3, 7.
    for (0..4) |_| _ = try world.createEntity();
    for ([_]Entity{ 7, 3, 5 }) |entity| world.destroyEntity(entity);
    const before = fixture.state();
    var journal = WorldJournal.init(allocator);
    defer journal.deinit();
    world.journal = &journal;
    world.getComponentMut(fixture.first, Gun).?.ammo = 2;
    world.destroyEntity(fixture.first);
    const debris = try world.createEntity();
    try expectEqual(@as(Entity, 5), debris);
    try world.setComponent(debris, Gun, .{ .ammo = 77 });
    world.destroyEntity(fixture.second);
    try expectEqual(@as(Entity, 3), try world.createEntity());
    // One it made and took away again itself.
    world.destroyEntity(debris);
    try expectEqual(@as(Entity, 7), try world.createEntity());
    world.journal = null;
    try expect(journal.takeBackNow(world));
    try expectEqual(before, fixture.state());
    try expectEqual(@as(i32, 10), world.getComponent(fixture.first, Gun).?.ammo);
    // And the world goes on as if nothing had been.
    for ([_]Entity{ 5, 3, 7, 8 }) |next| try expectEqual(next, try world.createEntity());
}

test "a journal: once the code is over, the ids of what it destroyed are the world's again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    var journal = WorldJournal.init(allocator);
    defer journal.deinit();
    world.journal = &journal;
    world.destroyEntity(fixture.first);
    world.destroyEntity(fixture.second);
    try expectEqual(@as(Entity, 4), try world.createEntity());
    world.journal = null;
    journal.close(world);
    try expectEqual(fixture.second, try world.createEntity());
    try expectEqual(fixture.first, try world.createEntity());
    try expectEqual(@as(Entity, 5), try world.createEntity());
}

test "a journal: taken back later, a number loses what the code added and keeps what happened since" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    var journal = WorldJournal.init(allocator);
    defer journal.deinit();
    world.journal = &journal;
    {
        const gun = world.getComponentMut(fixture.first, Gun).?;
        gun.ammo -= 1;
        gun.heat += 2;
        gun.open = true;
        gun.kind = .attack;
        gun.cooldown = 0.25;
        gun.place[1] += 3;
        // Half a turn about y.
        gun.turn = .{ 0, 1, 0, 0 };
        gun.rows[0] = .{ .name = "gold\x00\x00\x00\x00".*, .name_len = 4, .number = 5 };
        gun.row_count = 1;
    }
    world.journal = null;
    journal.close(world);
    try expectEqual(@as(usize, 1), journal.changeCount());

    // Since then: a second shot, some cooling, a step, a quarter turn, more gold.
    {
        const gun = world.getComponentMut(fixture.first, Gun).?;
        gun.ammo -= 1;
        gun.heat -= 0.25;
        gun.cooldown = 0.1;
        gun.place += .{ 1, 0, 0, 0 };
        const quarter = @sqrt(@as(f32, 0.5));
        // The half turn followed by a quarter about y.
        gun.turn = .{ 0, quarter, 0, -quarter };
        gun.rows[0].number += 2;
    }
    journal.takeBackLater(world, &fixture.registry, null);
    const gun = world.getComponent(fixture.first, Gun).?;
    try expectEqual(@as(i32, 9), gun.ammo);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), gun.heat, 1e-5);
    try expect(!gun.open);
    try expectEqual(Kind.idle, gun.kind);
    // A runtime field that moved on is left where it went.
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), gun.cooldown, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), gun.place[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), gun.place[1], 1e-6);
    // Only the quarter turn is left.
    try std.testing.expectApproxEqAbs(@sqrt(@as(f32, 0.5)), @abs(gun.turn[1]), 1e-5);
    try std.testing.expectApproxEqAbs(@sqrt(@as(f32, 0.5)), @abs(gun.turn[3]), 1e-5);
    // The row it added stays while somebody else's gold is in it.
    try expectEqual(@as(u8, 1), gun.row_count);
    try std.testing.expectApproxEqAbs(@as(f64, 2), gun.rows[0].number, 1e-9);
}

test "a journal: what nobody touched since goes back whole, and what somebody else set stays" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    const before = fixture.state();
    var journal = WorldJournal.init(allocator);
    defer journal.deinit();
    world.journal = &journal;
    {
        const gun = world.getComponentMut(fixture.first, Gun).?;
        gun.kind = .attack;
        gun.cooldown = 0.25;
        gun.jammed = true;
        gun.rows[0] = .{ .name = "gold\x00\x00\x00\x00".*, .name_len = 4, .number = 5 };
        gun.row_count = 1;
    }
    try world.setComponent(fixture.loose, Gun, .{});
    world.removeComponent(fixture.parent, Gun);
    try world.setName(fixture.loose, "Named");
    try world.setName(fixture.loose, "Named again");
    try world.setParent(fixture.second, fixture.loose);
    world.journal = null;
    journal.close(world);
    journal.takeBackLater(world, &fixture.registry, null);
    try expect(world.getName(fixture.loose) == null);
    try expectEqual(@as(?Entity, fixture.parent), world.getParent(fixture.second));
    try expectEqual(@as(f32, 0), world.getComponent(fixture.first, Gun).?.cooldown);
    try expect(!world.getComponent(fixture.first, Gun).?.jammed);
    // The row it added holds nothing any more, so it is gone.
    try expectEqual(@as(u8, 0), world.getComponent(fixture.first, Gun).?.row_count);
    try expect(world.getComponent(fixture.loose, Gun) == null);
    try expectEqual(@as(i32, 3), world.getComponent(fixture.parent, Gun).?.ammo);
    try expectEqual(before, fixture.state());
}

test "a journal: what the code did to one thing goes back alone, and once, over what came in its place" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    try world.setComponent(fixture.second, Gun, .{ .ammo = 7, .heat = 1 });
    var journal = WorldJournal.init(allocator);
    defer journal.deinit();
    world.journal = &journal;
    world.getComponentMut(fixture.first, Gun).?.ammo -= 1;
    world.removeComponent(fixture.second, Gun);
    world.removeComponent(fixture.parent, Gun);
    world.journal = null;
    journal.close(world);
    // One with nothing but its ammunition, as a snapshot brings it.
    try world.setComponent(fixture.second, Gun, .{ .ammo = 7 });
    for (0..2) |_| journal.takeBackOf(world, &fixture.registry, .of(world, fixture.second), null);
    try expectEqual(@as(f32, 1), world.getComponent(fixture.second, Gun).?.heat);
    try expectEqual(@as(i32, 9), world.getComponent(fixture.first, Gun).?.ammo);
    for (0..2) |_| journal.takeBackOf(world, &fixture.registry, .of(world, fixture.first), null);
    try expectEqual(@as(i32, 10), world.getComponent(fixture.first, Gun).?.ammo);
    try expect(world.getComponent(fixture.parent, Gun) == null);
}

test "a journal: taken back later, an id that was handed out again is somebody else's" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    var journal = WorldJournal.init(allocator);
    defer journal.deinit();
    world.journal = &journal;
    world.getComponentMut(fixture.first, Gun).?.ammo -= 4;
    try world.setComponent(fixture.loose, Gun, .{});
    try world.setName(fixture.second, "Named");
    const spark = try world.createEntity();
    world.journal = null;
    journal.close(world);

    for ([_]Entity{ fixture.first, fixture.loose, fixture.second, spark }) |entity| world.destroyEntity(entity);
    for (0..4) |_| try world.setComponent(try world.createNamedEntity("Named"), Gun, .{});
    try expect(world.isAlive(fixture.first) and world.isAlive(spark));
    const theirs = fixture.state();
    journal.takeBackLater(world, &fixture.registry, null);
    try expectEqual(theirs, fixture.state());
    try expectEqual(@as(?Entity, null), journal.spawned(0).?.get(world));
}

test "a journal: what the code did to a thing before it destroyed it does not come back with it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    const before = fixture.state();
    var journal = WorldJournal.init(allocator);
    defer journal.deinit();
    world.journal = &journal;
    // One that had a gun, one that had none, and one whose gun it took.
    world.getComponentMut(fixture.first, Gun).?.* = .{ .ammo = 777, .kind = .attack };
    try world.setName(fixture.first, "Broken");
    try world.setParent(fixture.first, fixture.loose);
    try world.setComponent(fixture.second, Gun, .{});
    world.removeComponent(fixture.parent, Gun);
    for ([_]Entity{ fixture.first, fixture.second, fixture.parent }) |entity| world.destroyEntity(entity);
    world.journal = null;
    journal.close(world);
    try expectEqual(@as(usize, 3), journal.removed().len);
    journal.reviveRemoved(world);
    try expectEqual(before, fixture.state());
    try expectEqual(@as(?Entity, fixture.parent), world.getParent(fixture.first));
}

test "a journal: a thing that came back is the one another journal knows" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    const before = fixture.state();
    var shot = WorldJournal.init(allocator);
    defer shot.deinit();
    world.journal = &shot;
    world.getComponentMut(fixture.first, Gun).?.ammo -= 1;
    world.journal = null;
    shot.close(world);
    var smash = WorldJournal.init(allocator);
    defer smash.deinit();
    world.journal = &smash;
    world.destroyEntity(fixture.first);
    world.journal = null;
    smash.close(world);

    smash.reviveRemoved(world);
    shot.takeBackLater(world, &fixture.registry, null);
    try expectEqual(before, fixture.state());
}

/// Pieces of code that ran one after the other and are refused one after the
/// other, as a client has them: while one may be, an empty entity keeps the id
/// of each it destroyed.
const Refused = struct {
    fixture: *Fixture,
    journals: [3]WorldJournal = @splat(.init(allocator)),
    empty: [3]std.ArrayList(Entity) = @splat(.empty),
    ran: usize = 0,

    fn deinit(self: *Refused) void {
        for (&self.journals, &self.empty) |*journal, *list| {
            journal.deinit();
            list.deinit(allocator);
        }
    }

    fn open(self: *Refused) void {
        self.fixture.world.journal = &self.journals[self.ran];
    }

    fn close(self: *Refused) !void {
        const world = &self.fixture.world;
        const journal = &self.journals[self.ran];
        world.journal = null;
        journal.close(world);
        for (journal.removed()) |*was| {
            try world.createEntityWithId(was.who.entity);
            try self.empty[self.ran].append(allocator, was.who.entity);
        }
        self.ran += 1;
    }

    fn isEmpty(self: *const Refused, entity: Entity) bool {
        for (&self.empty) |*list| {
            if (std.mem.indexOfScalar(Entity, list.items, entity) != null) return true;
        }
        return false;
    }

    fn takeBack(self: *Refused) void {
        const world = &self.fixture.world;
        for (self.journals[0..self.ran], self.empty[0..self.ran], 1..) |*journal, *list, next| {
            for (self.journals[next..self.ran]) |*later| later.forgetEarlier(world, journal, &self.fixture.registry);
            var ordinal: usize = 0;
            while (journal.spawned(ordinal)) |who| : (ordinal += 1) {
                if (who.get(world)) |entity| world.destroyEntity(entity);
            }
            journal.takeBackLater(world, &self.fixture.registry, null);
            // The last to go is the first to come.
            var left = journal.removed().len;
            while (left > 0) : (left -= 1) {
                world.destroyEntity(list.items[left - 1]);
                _ = journal.reviveOne(world, &journal.removed()[left - 1]);
            }
            list.clearRetainingCapacity();
        }
    }
};

test "journals: whatever two or three pieces of code did one after the other, refused they leave nothing" {
    var prng = std.Random.DefaultPrng.init(0x6a6f75);
    const random = prng.random();
    for (0..rounds) |round| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const before = fixture.state();
        var refused = Refused{ .fixture = &fixture };
        defer refused.deinit();
        var said: std.Io.Writer.Allocating = .init(allocator);
        defer said.deinit();
        for (0..2 + random.uintLessThan(usize, 2)) |_| {
            refused.open();
            for (0..1 + random.uintLessThan(usize, 4)) |_| try anything(&refused, random, &said.writer);
            try refused.close();
            try said.writer.writeAll("| ");
        }
        refused.takeBack();
        std.testing.expectEqual(before, fixture.state()) catch |err| {
            std.debug.print("round {d}: {s}\n", .{ round, said.written() });
            return err;
        };
    }
}

/// What one of them did to a gun, in one line: a number by how much, anything
/// else to what.
const Effect = struct {
    before: ?Gun,
    after: ?Gun,

    fn of(change: WorldJournal.Change) Effect {
        return .{ .before = gunOf(change.before), .after = gunOf(change.after) };
    }

    fn gunOf(bytes: ?[]const u8) ?Gun {
        return std.mem.bytesToValue(Gun, (bytes orelse return null)[0..@sizeOf(Gun)]);
    }

    fn on(self: Effect, gun: ?Gun) ?Gun {
        const after = self.after orelse return null;
        const before = self.before orelse return after;
        var out = gun orelse return null;
        out.ammo += after.ammo - before.ammo;
        out.heat += after.heat - before.heat;
        if (before.open != after.open) out.open = after.open;
        if (before.jammed != after.jammed) out.jammed = after.jammed;
        return out;
    }
};

test "journals: with some of them done and others refused, there is what the done ones did" {
    var prng = std.Random.DefaultPrng.init(0x646f6e65);
    const random = prng.random();
    for (0..rounds) |round| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const world = &fixture.world;
        var journals: [5]WorldJournal = @splat(.init(allocator));
        defer for (&journals) |*journal| journal.deinit();
        var effects: [5]?Effect = @splat(null);
        var said: std.Io.Writer.Allocating = .init(allocator);
        defer said.deinit();
        for (&journals, &effects) |*journal, *effect| {
            world.journal = journal;
            for (0..1 + random.uintLessThan(usize, 3)) |_| switch (random.uintLessThan(u8, 5)) {
                0, 1 => if (world.getComponentMut(fixture.first, Gun)) |gun| {
                    gun.ammo += random.intRangeAtMost(i32, 1, 9);
                    try said.writer.writeAll("load, ");
                },
                2 => if (world.getComponentMut(fixture.first, Gun)) |gun| {
                    if (random.boolean()) gun.open = !gun.open else gun.jammed = !gun.jammed;
                    try said.writer.writeAll("switch, ");
                },
                3 => {
                    world.removeComponent(fixture.first, Gun);
                    try said.writer.writeAll("take, ");
                },
                else => {
                    try world.setComponent(fixture.first, Gun, .{ .ammo = random.intRangeAtMost(i32, 100, 900) });
                    try said.writer.writeAll("give, ");
                },
            };
            world.journal = null;
            journal.close(world);
            if (journal.changeCount() > 0) effect.* = .of(journal.change(0));
            try said.writer.writeAll("| ");
        }
        var expected: ?Gun = .{ .ammo = 10, .heat = 0.5 };
        for (&journals, &effects, 1..) |*journal, *effect, next| {
            const done = random.boolean();
            try said.writer.writeAll(if (done) "done " else "refused ");
            if (done) {
                if (effect.*) |one| expected = one.on(expected);
                continue;
            }
            for (journals[next..]) |*later| later.forgetEarlier(world, journal, &fixture.registry);
            journal.takeBackLater(world, &fixture.registry, null);
        }
        const found: ?Gun = if (world.getComponent(fixture.first, Gun)) |gun| gun.* else null;
        std.testing.expectEqual(expected, found) catch |err| {
            std.debug.print("round {d}: {s}\n", .{ round, said.written() });
            return err;
        };
    }
}

/// One thing a handler may do, to entities picked at random.
fn anything(refused: *const Refused, random: std.Random, said: *std.Io.Writer) !void {
    const world = &refused.fixture.world;
    var all: [16]Entity = undefined;
    var count: usize = 0;
    var entities = world.entityIterator();
    while (entities.next()) |entity| {
        if (count == all.len) break;
        if (refused.isEmpty(entity)) continue;
        all[count] = entity;
        count += 1;
    }
    if (count == 0) return;
    const one = all[random.uintLessThan(usize, count)];
    const other = all[random.uintLessThan(usize, count)];
    switch (random.uintLessThan(u8, 9)) {
        0, 1 => if (world.getComponentMut(one, Gun)) |gun| {
            gun.ammo += random.intRangeAtMost(i32, -5, 5);
            gun.open = random.boolean();
            gun.jammed = random.boolean();
            try said.print("gun {d}, ", .{one});
        },
        2 => {
            try world.setComponent(one, Gun, .{ .ammo = random.intRangeAtMost(i32, 0, 50) });
            try said.print("give {d}, ", .{one});
        },
        3 => {
            world.removeComponent(one, Gun);
            try said.print("take {d}, ", .{one});
        },
        4 => {
            try world.setName(one, &.{'a' + random.uintLessThan(u8, 26)});
            try said.print("name {d}, ", .{one});
        },
        5 => {
            world.setParent(one, other) catch return;
            try said.print("hang {d} under {d}, ", .{ one, other });
        },
        6 => {
            world.clearParent(one);
            try said.print("let go {d}, ", .{one});
        },
        7 => {
            world.destroyEntity(one);
            try said.print("destroy {d}, ", .{one});
        },
        else => {
            const made = try world.createNamedEntity("Spark");
            if (random.boolean()) world.setParent(made, other) catch {};
            if (random.boolean()) try world.setComponent(made, Gun, .{});
            try said.print("make {d} by {d}, ", .{ made, other });
        },
    }
}

test "two journals: what both switched goes back to what it was before the first" {
    const Lamp = struct {
        fn on(fixture: *Fixture) anyerror!void {
            const lamp = fixture.world.getComponentMut(fixture.first, Gun).?;
            lamp.open = true;
            lamp.kind = .attack;
            lamp.jammed = true;
            lamp.label = "on\x00\x00\x00\x00\x00\x00".*;
            lamp.label_len = 2;
            lamp.ammo -= 1;
            try fixture.world.setName(fixture.loose, "On");
            try fixture.world.setParent(fixture.loose, fixture.first);
        }
        fn off(fixture: *Fixture) anyerror!void {
            const lamp = fixture.world.getComponentMut(fixture.first, Gun).?;
            lamp.open = false;
            lamp.kind = .idle;
            lamp.jammed = false;
            lamp.label = "off\x00\x00\x00\x00\x00".*;
            lamp.label_len = 3;
            lamp.ammo -= 2;
            try fixture.world.setName(fixture.loose, "Off");
            try fixture.world.setParent(fixture.loose, fixture.second);
        }
        fn smash(fixture: *Fixture) anyerror!void {
            fixture.world.destroyEntity(fixture.first);
            fixture.world.destroyEntity(fixture.loose);
        }
        fn hang(fixture: *Fixture) anyerror!void {
            try fixture.world.setParent(fixture.loose, fixture.first);
            try fixture.world.setParent(fixture.second, fixture.first);
        }
        fn smashFirst(fixture: *Fixture) anyerror!void {
            fixture.world.destroyEntity(fixture.first);
        }
        fn swap(fixture: *Fixture) anyerror!void {
            try fixture.world.setParent(fixture.second, fixture.loose);
            fixture.world.destroyEntity(fixture.parent);
        }
        fn take(fixture: *Fixture) anyerror!void {
            fixture.world.removeComponent(fixture.first, Gun);
            try fixture.world.setComponent(fixture.loose, Gun, .{ .ammo = 4 });
        }
        fn give(fixture: *Fixture) anyerror!void {
            try fixture.world.setComponent(fixture.first, Gun, .{ .ammo = 50 });
            fixture.world.getComponentMut(fixture.loose, Gun).?.ammo = 5;
        }
        fn make(fixture: *Fixture) anyerror!void {
            _ = try fixture.world.createNamedEntity("Spark");
        }
        fn sweep(fixture: *Fixture) anyerror!void {
            var entities = fixture.world.entityIterator();
            while (entities.next()) |entity| {
                const name = fixture.world.getName(entity) orelse continue;
                if (std.mem.eql(u8, name, "Spark")) return fixture.world.destroyEntity(entity);
            }
        }
    };
    inline for (.{
        .{ Lamp.on, Lamp.off },
        .{ Lamp.on, Lamp.smash },
        .{ Lamp.on, Lamp.smashFirst },
        .{ Lamp.hang, Lamp.smash },
        .{ Lamp.hang, Lamp.smashFirst },
        .{ Lamp.hang, Lamp.swap },
        .{ Lamp.swap, Lamp.smash },
        .{ Lamp.take, Lamp.give },
        .{ Lamp.take, Lamp.smash },
        .{ Lamp.make, Lamp.sweep },
    }, 0..) |pair, index| {
        errdefer std.debug.print("pair {d}\n", .{index});
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const before = fixture.state();
        const jammed = fixture.world.getComponent(fixture.first, Gun).?.jammed;
        var refused = Refused{ .fixture = &fixture };
        defer refused.deinit();
        inline for (pair) |code| {
            refused.open();
            defer fixture.world.journal = null;
            try code(&fixture);
            try refused.close();
        }
        refused.takeBack();
        try expectEqual(before, fixture.state());
        try expectEqual(jammed, fixture.world.getComponent(fixture.first, Gun).?.jammed);
    }
}

test "a journal: every byte of a component that no field names goes back, whatever stands beside it" {
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var hidden: usize = 0;
    for (registry.allMetas()) |*meta| {
        const before = meta.default_bytes orelse continue;
        const after = try allocator.dupe(u8, before);
        defer allocator.free(after);
        for (after, 0..) |*byte, offset| {
            const named = for (meta.fields) |*field| {
                if (offset >= field.offset and offset < field.offset + field.size) break true;
                if (field.len_offset == offset) break true;
            } else for (meta.rows) |*rows| {
                if (offset >= rows.offset and offset < rows.offset + rows.stride * rows.capacity) break true;
                if (rows.count_offset == offset) break true;
            } else false;
            if (named) continue;
            byte.* ^= 0x5a;
            hidden += 1;
        }
        const live = try allocator.dupe(u8, after);
        defer allocator.free(live);
        world_journal.shiftComponent(meta, live.ptr, after, before, .if_unchanged);
        std.testing.expectEqualSlices(u8, before, live) catch |err| {
            std.debug.print("{s} does not go back whole\n", .{meta.name});
            return err;
        };
    }
    try expect(hidden > 100);
}

test "a journal: a hidden switch goes back by itself, whatever the one beside it has done since" {
    const meta = &components.breakable_meta;
    var live = components.Breakable{ .broken = true, .reported = true, .impulse = 12 };
    // The code broke it; the engine said so afterwards, and something else hit it.
    const after = components.Breakable{ .broken = true, .impulse = 9 };
    const before = components.Breakable{};
    world_journal.shiftComponent(meta, std.mem.asBytes(&live), std.mem.asBytes(&after), std.mem.asBytes(&before), .if_unchanged);
    try expectEqual([3]f32{ 0, 1, 12 }, [3]f32{ @floatFromInt(@intFromBool(live.broken)), @floatFromInt(@intFromBool(live.reported)), live.impulse });
}

test "a journal: the change goes on top of the host's older value" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    var journal = WorldJournal.init(allocator);
    defer journal.deinit();
    world.journal = &journal;
    {
        const gun = world.getComponentMut(fixture.first, Gun).?;
        gun.ammo -= 1;
        gun.open = true;
    }
    world.journal = null;
    journal.close(world);
    // The host says 7 (somebody else took three) and still shut.
    var host = Gun{ .ammo = 7, .heat = 0.75 };
    journal.change(0).forward(&gun_meta, @ptrCast(&host));
    try expectEqual(@as(i32, 6), host.ammo);
    try expect(host.open);
    try expectEqual(@as(f32, 0.75), host.heat);
}

test "a journal: what the code made and what it destroyed are listed in order" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    var journal = WorldJournal.init(allocator);
    defer journal.deinit();
    world.journal = &journal;
    const one = try world.createEntity();
    const brief = try world.createEntity();
    const two = try world.createEntity();
    world.destroyEntity(brief);
    world.destroyEntity(fixture.second);
    world.journal = null;
    journal.close(world);
    try expectEqual(one, journal.spawned(0).?.entity);
    try expectEqual(two, journal.spawned(1).?.entity);
    try expect(journal.spawned(2) == null);
    try expectEqual(@as(usize, 1), journal.removed().len);
    journal.reviveRemoved(world);
    try expectEqualStrings("Second", world.getName(fixture.second).?);
    try expectEqual(@as(?Entity, fixture.parent), world.getParent(fixture.second));
}

test "a journal: a cleared world is nothing to go back to" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var journal = WorldJournal.init(allocator);
    defer journal.deinit();
    fixture.world.journal = &journal;
    fixture.world.clear();
    fixture.world.journal = null;
    try expect(!journal.takeBackNow(&fixture.world));
}
