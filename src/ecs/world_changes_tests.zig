//! `World.changesSince` and `World.entityChangesSince`: who was written since
//! a revision. Two readers of the record exist by design (the world-matrix
//! pass and the renderer's kept draws), so what matters is that NOTHING
//! which changed goes unsaid; saying one row too many only costs a compare.
//! `world_revision_tests.zig` runs every mutating call of the World's API
//! through the same question.
const std = @import("std");
const world_mod = @import("world.zig");
const world_snapshot = @import("world_snapshot.zig");
const component_meta = @import("component_meta.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Changes = world_mod.Changes;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Place = struct { x: f32 = 0, y: f32 = 0 };
const Health = struct { current: i32 = 10 };

/// `changes` must be exactly `wanted` (ascending), or `error.Everything`.
fn expectEntities(wanted: []const Entity, changes: Changes) !void {
    var found: std.ArrayList(Entity) = .empty;
    defer found.deinit(allocator);
    var asked = changes;
    switch (asked) {
        .none => {},
        .all => return error.Everything,
        .some => |*some| while (some.next()) |entity| try found.append(allocator, entity),
    }
    try std.testing.expectEqualSlices(Entity, wanted, found.items);
}

test "a write names its own row, once, and a read names nothing" {
    var world = World.init(allocator);
    defer world.deinit();
    var entities: [6]Entity = undefined;
    for (&entities) |*entity| {
        entity.* = try world.createEntity();
        try world.setComponent(entity.*, Place, .{});
    }
    var looked = world.write_revision;
    try expect(world.changesSince(Place, looked) == .none);
    try expect(world.entityChangesSince(looked) == .none);

    // Handed out for writing, twice, and set.
    world.getComponentMut(entities[4], Place).?.x = 1;
    world.getComponentMut(entities[4], Place).?.x = 2;
    try world.setComponent(entities[1], Place, .{ .x = 3 });
    _ = world.getComponent(entities[2], Place).?;
    try expectEntities(&.{ entities[1], entities[4] }, world.changesSince(Place, looked));
    // Another component's store, and the entities themselves, stand still.
    try expect(world.changesSince(Health, looked) == .none);
    try expect(world.entityChangesSince(looked) == .none);

    // A second look starts where the first ended.
    looked = world.write_revision;
    try expect(world.changesSince(Place, looked) == .none);
    try world.setComponent(entities[0], Health, .{});
    try expect(world.changesSince(Place, looked) == .none);
    try expectEntities(&.{entities[0]}, world.changesSince(Health, looked));
}

test "a removed row is named, and the row that moved into its gap is not" {
    var world = World.init(allocator);
    defer world.deinit();
    var entities: [4]Entity = undefined;
    for (&entities) |*entity| {
        entity.* = try world.createEntity();
        try world.setComponent(entity.*, Place, .{});
    }
    const looked = world.write_revision;
    world.removeComponent(entities[1], Place);
    try expectEntities(&.{entities[1]}, world.changesSince(Place, looked));
    // One removed and put back is one that changed.
    try world.setComponent(entities[1], Place, .{ .x = 9 });
    try expectEntities(&.{entities[1]}, world.changesSince(Place, looked));
    // Nothing to remove: nothing to say.
    const settled = world.write_revision;
    world.removeComponent(entities[1], Health);
    try expect(world.changesSince(Health, settled) == .none);
}

test "a destroyed entity is named by every store it was in, with the children it orphaned" {
    var world = World.init(allocator);
    defer world.deinit();
    const parent = try world.createEntity();
    const child = try world.createEntity();
    const other = try world.createEntity();
    try world.setParent(child, parent);
    try world.setComponent(parent, Place, .{});
    try world.setComponent(child, Place, .{});
    try world.setComponent(other, Health, .{});
    const looked = world.write_revision;
    world.destroyEntity(parent);
    try expectEntities(&.{parent}, world.changesSince(Place, looked));
    try expect(world.changesSince(Health, looked) == .none);
    try expectEntities(&.{ parent, child }, world.entityChangesSince(looked));

    // Its id handed out again is a change of the entity whatever it carries.
    const later = world.write_revision;
    try expectEqual(parent, try world.createEntity());
    try expectEntities(&.{parent}, world.entityChangesSince(later));
    try expect(world.changesSince(Place, later) == .none);
}

test "making, naming, parenting and reordering an entity are its own changes" {
    var world = World.init(allocator);
    defer world.deinit();
    const parent = try world.createEntity();
    const first = try world.createEntity();
    const second = try world.createEntity();
    var looked = world.write_revision;

    try world.setName(second, "Second");
    try expectEntities(&.{second}, world.entityChangesSince(looked));
    looked = world.write_revision;
    try world.setParent(first, parent);
    try expectEntities(&.{first}, world.entityChangesSince(looked));
    looked = world.write_revision;
    try world.setParentAt(second, parent, 0);
    try expectEntities(&.{second}, world.entityChangesSince(looked));
    looked = world.write_revision;
    try world.setChildOrder(parent, &.{ first, second });
    try expectEntities(&.{ first, second }, world.entityChangesSince(looked));
    looked = world.write_revision;
    world.clearParent(first);
    try expectEntities(&.{first}, world.entityChangesSince(looked));
    looked = world.write_revision;
    try world.setRootOrder(&.{ first, parent });
    try expectEntities(&.{ parent, first }, world.entityChangesSince(looked));
}

test "a store handed out whole, a cleared world, a restored one and another world's revision are all rows" {
    var world = World.init(allocator);
    defer world.deinit();
    const entity = try world.createEntity();
    try world.setComponent(entity, Place, .{});
    try world.setComponent(entity, Health, .{});

    // Whoever holds the store may write any row of it.
    var looked = world.write_revision;
    _ = try world.ensureStore(component_meta.typeId(Place), @sizeOf(Place), @alignOf(Place));
    try expect(world.changesSince(Place, looked) == .all);
    try expect(world.changesSince(Health, looked) == .none);

    var snapshot = try world_snapshot.WorldSnapshot.capture(allocator, &world);
    defer snapshot.deinit(allocator);
    looked = world.write_revision;
    try snapshot.restore(&world);
    try expect(world.changesSince(Place, looked) == .all);
    try expect(world.changesSince(Health, looked) == .all);
    try expect(world.entityChangesSince(looked) == .all);
    // And only once: the reader that started over is told of what follows.
    looked = world.write_revision;
    world.getComponentMut(entity, Place).?.y = 4;
    try expectEntities(&.{entity}, world.changesSince(Place, looked));

    looked = world.write_revision;
    world.clear();
    try expect(world.changesSince(Place, looked) == .all);
    try expect(world.entityChangesSince(looked) == .all);

    // A revision read from another world says nothing about this one,
    // whichever of the two is the older.
    var other = World.init(allocator);
    defer other.deinit();
    const theirs = try other.createEntity();
    try other.setComponent(theirs, Place, .{});
    try expect(other.changesSince(Place, world.write_revision) == .all);
    try expect(world.changesSince(Place, other.write_revision) == .all);
    try expect(world.entityChangesSince(other.write_revision) == .all);
    try expect(other.entityChangesSince(0) == .all);
}

/// What one entity was at a reader's last look.
const Seen = struct { alive: bool = false, born: u64 = 0, parent: ?Entity = null, place: ?Place = null, health: ?Health = null };

fn see(world: *const World, entity: Entity) Seen {
    return .{
        .alive = world.isAlive(entity),
        .born = if (world.isAlive(entity)) world.entity_table.birth(entity) else 0,
        .parent = world.getParent(entity),
        .place = if (world.getComponent(entity, Place)) |place| place.* else null,
        .health = if (world.getComponent(entity, Health)) |health| health.* else null,
    };
}

fn names(changes: Changes, set: *std.DynamicBitSetUnmanaged) !void {
    var asked = changes;
    switch (asked) {
        .none => {},
        .all => return error.Everything,
        .some => |*some| while (some.next()) |entity| set.set(entity),
    }
}

test "through a long random run, nothing that changed since a look goes unnamed" {
    const id_count = 3000;
    var world = World.init(allocator);
    defer world.deinit();
    var prng = std.Random.DefaultPrng.init(0xc4a9);
    const random = prng.random();
    var seen: [id_count]Seen = @splat(.{});
    var looked = world.write_revision;
    var places = try std.DynamicBitSetUnmanaged.initEmpty(allocator, id_count);
    defer places.deinit(allocator);
    var healths = try std.DynamicBitSetUnmanaged.initEmpty(allocator, id_count);
    defer healths.deinit(allocator);
    var selves = try std.DynamicBitSetUnmanaged.initEmpty(allocator, id_count);
    defer selves.deinit(allocator);
    for (0..120) |_| {
        for (0..random.uintLessThan(usize, 200)) |_| {
            const entity = random.uintLessThan(u32, id_count);
            if (!world.isAlive(entity)) {
                try world.createEntityWithId(entity);
                if (random.boolean()) try world.setComponent(entity, Place, .{ .x = random.float(f32) });
                continue;
            }
            switch (random.uintLessThan(u32, 9)) {
                0 => world.destroyEntity(entity),
                1 => try world.setComponent(entity, Place, .{ .x = random.float(f32) }),
                2 => try world.setComponent(entity, Health, .{ .current = random.int(i32) }),
                3 => world.removeComponent(entity, Place),
                4 => world.removeComponent(entity, Health),
                5, 6 => if (world.getComponentMut(entity, Place)) |place| {
                    place.y += 1;
                },
                7 => {
                    const parent = random.uintLessThan(u32, id_count);
                    world.setParent(entity, parent) catch |err| switch (err) {
                        error.EntityNotAlive, error.HierarchyCycle, error.TooManyChildren => {},
                        else => return err,
                    };
                },
                else => world.clearParent(entity),
            }
        }
        places.unsetAll();
        healths.unsetAll();
        selves.unsetAll();
        try names(world.changesSince(Place, looked), &places);
        try names(world.changesSince(Health, looked), &healths);
        try names(world.entityChangesSince(looked), &selves);
        looked = world.write_revision;
        for (&seen, 0..) |*was, index| {
            const entity: Entity = @intCast(index);
            const now = see(&world, entity);
            errdefer std.debug.print("entity {d}: was {any}, is {any}\n", .{ entity, was.*, now });
            if (!std.meta.eql(was.place, now.place)) try expect(places.isSet(index));
            if (!std.meta.eql(was.health, now.health)) try expect(healths.isSet(index));
            if (was.alive != now.alive or was.born != now.born or was.parent != now.parent) try expect(selves.isSet(index));
            was.* = now;
        }
    }
}
