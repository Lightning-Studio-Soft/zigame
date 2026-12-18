/// Tests for world.zig
const std = @import("std");
const world_mod = @import("world.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const null_entity = world_mod.null_entity;

const Position = struct { x: f32, y: f32, z: f32 };
const Velocity = struct { vx: f32, vy: f32, vz: f32 };
const Health = struct { current: i32, max: i32 };

test "create entity" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try std.testing.expectEqual(@as(Entity, 0), e);
    try std.testing.expectEqual(@as(usize, 1), world.entityCount());
    try std.testing.expect(world.isAlive(e));
}

test "create named entity" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.createNamedEntity("Player");
    try std.testing.expectEqualStrings("Player", world.getName(e).?);
}

test "destroy entity" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try std.testing.expect(world.isAlive(e));

    world.destroyEntity(e);
    try std.testing.expect(!world.isAlive(e));
    try std.testing.expectEqual(@as(usize, 0), world.entityCount());
}

test "set and get component" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.setComponent(e, Position, .{ .x = 1.0, .y = 2.0, .z = 3.0 });

    const pos = world.getComponent(e, Position);
    try std.testing.expect(pos != null);
    try std.testing.expectEqual(@as(f32, 1.0), pos.?.x);
    try std.testing.expectEqual(@as(f32, 2.0), pos.?.y);
    try std.testing.expectEqual(@as(f32, 3.0), pos.?.z);
}

test "get mutable component" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.setComponent(e, Position, .{ .x = 0, .y = 0, .z = 0 });

    if (world.getComponentMut(e, Position)) |pos| {
        pos.x = 42.0;
    }

    const pos = world.getComponent(e, Position);
    try std.testing.expectEqual(@as(f32, 42.0), pos.?.x);
}

test "multiple component types" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.setComponent(e, Position, .{ .x = 1, .y = 2, .z = 3 });
    try world.setComponent(e, Velocity, .{ .vx = 10, .vy = 0, .vz = -5 });
    try world.setComponent(e, Health, .{ .current = 100, .max = 100 });

    try std.testing.expect(world.hasComponent(e, Position));
    try std.testing.expect(world.hasComponent(e, Velocity));
    try std.testing.expect(world.hasComponent(e, Health));
}

test "remove component" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.setComponent(e, Position, .{ .x = 1, .y = 2, .z = 3 });
    try std.testing.expect(world.hasComponent(e, Position));

    world.removeComponent(e, Position);
    try std.testing.expect(!world.hasComponent(e, Position));
    try std.testing.expect(world.getComponent(e, Position) == null);
}

test "destroy entity removes all components" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try world.setComponent(e, Position, .{ .x = 1, .y = 2, .z = 3 });
    try world.setComponent(e, Health, .{ .current = 50, .max = 100 });

    world.destroyEntity(e);
    try std.testing.expect(!world.hasComponent(e, Position));
    try std.testing.expect(!world.hasComponent(e, Health));
}

test "parent-child hierarchy" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const parent = try world.createNamedEntity("Parent");
    const child1 = try world.createNamedEntity("Child1");
    const child2 = try world.createNamedEntity("Child2");

    try world.setParent(child1, parent);
    try world.setParent(child2, parent);

    try std.testing.expectEqual(parent, world.getParent(child1).?);
    try std.testing.expectEqual(parent, world.getParent(child2).?);

    const children = world.getChildren(parent).?;
    try std.testing.expectEqual(@as(usize, 2), children.len);
}

test "reparent entity" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const parent_a = try world.createNamedEntity("ParentA");
    const parent_b = try world.createNamedEntity("ParentB");
    const child = try world.createNamedEntity("Child");

    try world.setParent(child, parent_a);
    try std.testing.expectEqual(parent_a, world.getParent(child).?);

    // Reparent
    try world.setParent(child, parent_b);
    try std.testing.expectEqual(parent_b, world.getParent(child).?);

    // Old parent should have no children
    const old_children = world.getChildren(parent_a).?;
    try std.testing.expectEqual(@as(usize, 0), old_children.len);

    // New parent should have 1 child
    const new_children = world.getChildren(parent_b).?;
    try std.testing.expectEqual(@as(usize, 1), new_children.len);
}

test "destroy parent orphans children" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const parent = try world.createEntity();
    const child = try world.createEntity();
    try world.setParent(child, parent);

    world.destroyEntity(parent);

    // Child is still alive but has no parent
    try std.testing.expect(world.isAlive(child));
    try std.testing.expect(world.getParent(child) == null);
}

test "entity without components" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try std.testing.expect(!world.hasComponent(e, Position));
    try std.testing.expect(world.getComponent(e, Position) == null);
    try std.testing.expect(world.getName(e) == null);
}

test "set name after creation" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try std.testing.expect(world.getName(e) == null);

    try world.setName(e, "MyEntity");
    try std.testing.expectEqualStrings("MyEntity", world.getName(e).?);
}

// ─── Runtime (by-meta) API ──────────────────────────────────────────────────

const component_meta = @import("component_meta.zig");
const field_access = @import("field_access.zig");

const Speed = struct { value: f32 = 2.5, boost: bool = false };
const speed_specs = [_]component_meta.FieldDescriptor{
    .{ .name = "value", .field_type = .float },
    .{ .name = "boost", .field_type = .bool },
};
const speed_meta = component_meta.describe(Speed, .{ .name = "Speed" }, &speed_specs);

test "ensureComponentByMeta adds with defaults and shares storage with the typed API" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    const e = try world.createEntity();
    try std.testing.expect(!world.hasComponentByMeta(e, &speed_meta));

    const ptr = try world.ensureComponentByMeta(e, &speed_meta);
    try std.testing.expect(world.hasComponentByMeta(e, &speed_meta));
    try std.testing.expectApproxEqAbs(@as(f64, 2.5), field_access.readFloat(ptr, speed_meta.field("value").?), 1e-9);

    // Same store: the typed view sees the runtime write and vice versa.
    field_access.writeFloat(ptr, speed_meta.field("value").?, 9.0);
    try std.testing.expectEqual(@as(f32, 9.0), world.getComponent(e, Speed).?.value);

    world.getComponentMut(e, Speed).?.boost = true;
    try std.testing.expect(field_access.readBool(world.getComponentByMeta(e, &speed_meta).?, speed_meta.field("boost").?));

    // ensure on an existing component keeps its values.
    const again = try world.ensureComponentByMeta(e, &speed_meta);
    try std.testing.expectEqual(@as(f64, 9.0), field_access.readFloat(again, speed_meta.field("value").?));

    world.removeComponentByMeta(e, &speed_meta);
    try std.testing.expect(!world.hasComponent(e, Speed));
    try std.testing.expect(world.getComponentByMeta(e, &speed_meta) == null);
}

test "setComponentByMeta overwrites bytes" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const e = try world.createEntity();
    const value = Speed{ .value = 4.0, .boost = true };
    try world.setComponentByMeta(e, &speed_meta, std.mem.asBytes(&value));
    try std.testing.expectEqual(@as(f32, 4.0), world.getComponent(e, Speed).?.value);
    try std.testing.expect(world.getComponent(e, Speed).?.boost);
}

test "component access on a dead entity fails" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const e = try world.createEntity();
    world.destroyEntity(e);
    try std.testing.expectError(error.EntityNotAlive, world.ensureComponentByMeta(e, &speed_meta));
    try std.testing.expectError(error.EntityNotAlive, world.setComponent(e, Position, .{ .x = 0, .y = 0, .z = 0 }));
}

test "componentsOf lists type ids in store order" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const e = try world.createEntity();
    const other = try world.createEntity();
    try world.setComponent(e, Position, .{ .x = 0, .y = 0, .z = 0 });
    try world.setComponent(other, Velocity, .{ .vx = 0, .vy = 0, .vz = 0 });
    try world.setComponent(e, Health, .{ .current = 1, .max = 1 });

    var iter = world.componentsOf(e);
    try std.testing.expectEqual(component_meta.typeId(Position), iter.next().?);
    try std.testing.expectEqual(component_meta.typeId(Health), iter.next().?);
    try std.testing.expect(iter.next() == null);
}

test "entityIterator visits alive entities in ascending id order" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const a = try world.createEntity();
    const b = try world.createEntity();
    const c = try world.createEntity();
    world.destroyEntity(b);

    var iter = world.entityIterator();
    try std.testing.expectEqual(a, iter.next().?);
    try std.testing.expectEqual(c, iter.next().?);
    try std.testing.expect(iter.next() == null);
}

test "createEntityWithId keeps ids and never hands them out again" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    try world.createEntityWithId(7);
    try world.createEntityWithId(2);
    try std.testing.expect(world.isAlive(7));
    try std.testing.expect(world.isAlive(2));
    try std.testing.expect(!world.isAlive(3));
    try std.testing.expectError(error.EntityInUse, world.createEntityWithId(7));
    try std.testing.expectEqual(@as(usize, 2), world.entityCount());

    for (0..8) |_| {
        const fresh = try world.createEntity();
        try std.testing.expect(fresh != 7 and fresh != 2);
    }
    try std.testing.expectEqual(@as(usize, 10), world.entityCount());
}

test "clear empties the world but keeps it usable" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const e = try world.createNamedEntity("A");
    try world.setComponent(e, Position, .{ .x = 1, .y = 1, .z = 1 });
    world.clear();
    try std.testing.expectEqual(@as(usize, 0), world.entityCount());
    try std.testing.expect(!world.isAlive(e));
    const again = try world.createEntity();
    try std.testing.expectEqual(@as(Entity, 0), again);
    try std.testing.expect(world.getName(again) == null);
    try std.testing.expect(!world.hasComponent(again, Position));
}

test "entitiesWith lists the store's entities" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const a = try world.createEntity();
    _ = try world.createEntity();
    const c = try world.createEntity();
    try world.setComponent(a, Health, .{ .current = 1, .max = 2 });
    try world.setComponent(c, Health, .{ .current = 3, .max = 4 });
    const list = world.entitiesWith(Health);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqual(@as(usize, 0), world.entitiesWith(Velocity).len);
}

// ─── Sibling order ──────────────────────────────────────────────────────────

fn expectChildren(world: *const World, parent: Entity, expected: []const Entity) !void {
    try std.testing.expectEqualSlices(Entity, expected, world.getChildren(parent) orelse &.{});
}

test "taking a child out keeps its siblings in order" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const parent = try world.createEntity();
    var kids: [5]Entity = undefined;
    for (&kids) |*kid| {
        kid.* = try world.createEntity();
        try world.setParent(kid.*, parent);
    }
    // Unparenting the second child must not pull the LAST one into its gap
    // (the swap-remove did: [0, 4, 2, 3]).
    world.clearParent(kids[1]);
    try expectChildren(&world, parent, &.{ kids[0], kids[2], kids[3], kids[4] });
    // Destroying one is the same removal.
    world.destroyEntity(kids[2]);
    try expectChildren(&world, parent, &.{ kids[0], kids[3], kids[4] });
    // …and so is moving one to another parent.
    const other = try world.createEntity();
    try world.setParent(kids[0], other);
    try expectChildren(&world, parent, &.{ kids[3], kids[4] });
}

test "setParentAt reorders siblings and lands a reparent at an index" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const parent = try world.createEntity();
    var kids: [4]Entity = undefined;
    for (&kids) |*kid| {
        kid.* = try world.createEntity();
        try world.setParent(kid.*, parent);
    }
    // The last one first: the index is its position AFTER the move.
    try world.setParentAt(kids[3], parent, 0);
    try expectChildren(&world, parent, &.{ kids[3], kids[0], kids[1], kids[2] });
    try std.testing.expectEqual(@as(?usize, 0), world.siblingIndex(kids[3]));
    try std.testing.expectEqual(@as(?usize, 3), world.siblingIndex(kids[2]));
    // A first one to the middle, and an index past the end clamps to the end.
    try world.setParentAt(kids[3], parent, 2);
    try expectChildren(&world, parent, &.{ kids[0], kids[1], kids[3], kids[2] });
    try world.setParentAt(kids[0], parent, 99);
    try expectChildren(&world, parent, &.{ kids[1], kids[3], kids[2], kids[0] });

    // From another parent, straight into position 1.
    const stranger = try world.createEntity();
    try world.setParentAt(stranger, parent, 1);
    try expectChildren(&world, parent, &.{ kids[1], stranger, kids[3], kids[2], kids[0] });
    try std.testing.expectEqual(parent, world.getParent(stranger).?);

    // `setParent` to the parent it already has keeps its place, even when the
    // parent is full — it is not a second add.
    try world.setParent(kids[3], parent);
    try expectChildren(&world, parent, &.{ kids[1], stranger, kids[3], kids[2], kids[0] });

    // Refusals change nothing.
    try std.testing.expectError(error.HierarchyCycle, world.setParentAt(parent, kids[1], 0));
    try std.testing.expectError(error.HierarchyCycle, world.setParentAt(parent, parent, 0));
    const dead = try world.createEntity();
    world.destroyEntity(dead);
    try std.testing.expectError(error.EntityNotAlive, world.setParentAt(kids[1], dead, 0));
    try std.testing.expectError(error.EntityNotAlive, world.setParentAt(dead, parent, 0));
    try expectChildren(&world, parent, &.{ kids[1], stranger, kids[3], kids[2], kids[0] });
}

test "a full parent refuses setParentAt and the child stays where it was" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const full = try world.createEntity();
    for (0..world_mod.Children.max_children) |_| {
        const kid = try world.createEntity();
        try world.setParent(kid, full);
    }
    const home = try world.createEntity();
    const mover = try world.createEntity();
    try world.setParent(mover, home);
    try std.testing.expectError(error.TooManyChildren, world.setParentAt(mover, full, 3));
    try std.testing.expectEqual(home, world.getParent(mover).?);
    try expectChildren(&world, home, &.{mover});
    // Reordering inside a full parent is not an add, so it works.
    const first = world.getChildren(full).?[0];
    try world.setParentAt(first, full, 99);
    try std.testing.expectEqual(first, world.getChildren(full).?[world_mod.Children.max_children - 1]);
}

fn expectRoots(world: *const World, expected: []const Entity) !void {
    var list: std.ArrayList(Entity) = .empty;
    defer list.deinit(std.testing.allocator);
    try world.appendRoots(std.testing.allocator, &list);
    try std.testing.expectEqualSlices(Entity, expected, list.items);
}

test "roots are by id until someone orders them, then new roots join at the end" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const a = try world.createEntity();
    const b = try world.createEntity();
    const c = try world.createEntity();
    try expectRoots(&world, &.{ a, b, c });
    try std.testing.expect(world.rootsAscending());
    try std.testing.expectEqual(@as(usize, 0), world.rootOrder().len);
    try std.testing.expectEqual(@as(?usize, 2), world.siblingIndex(c));

    // Put C first: the order is explicit from here on.
    try world.setParentAt(c, null, 0);
    try expectRoots(&world, &.{ c, a, b });
    try std.testing.expect(!world.rootsAscending());
    try std.testing.expectEqual(@as(?usize, 0), world.siblingIndex(c));
    try std.testing.expectEqual(@as(?usize, 2), world.siblingIndex(b));

    // A new entity is a new root, at the end.
    const d = try world.createEntity();
    try expectRoots(&world, &.{ c, a, b, d });
    // Parenting takes a root out of the list; unparenting puts it at the end.
    try world.setParent(a, d);
    try expectRoots(&world, &.{ c, b, d });
    world.clearParent(a);
    try expectRoots(&world, &.{ c, b, d, a });
    // A root placed from under a parent lands where it is asked to.
    try world.setParent(a, d);
    try world.setParentAt(a, null, 1);
    try expectRoots(&world, &.{ c, a, b, d });

    // Destroying a root keeps the others in order, and its children become
    // roots at the end in their own order.
    const kid_one = try world.createEntity();
    const kid_two = try world.createEntity();
    try world.setParent(kid_one, b);
    try world.setParent(kid_two, b);
    try world.setParentAt(kid_two, b, 0);
    world.destroyEntity(b);
    try expectRoots(&world, &.{ c, a, d, kid_two, kid_one });

    // `clear` forgets the order with everything else.
    world.clear();
    const fresh = try world.createEntity();
    const second = try world.createEntity();
    try expectRoots(&world, &.{ fresh, second });
    try std.testing.expectEqual(@as(usize, 0), world.rootOrder().len);
}

test "an unordered world keeps today's root order when a child is unparented" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const a = try world.createEntity();
    const b = try world.createEntity();
    const c = try world.createEntity();
    try world.setParent(a, c);
    try expectRoots(&world, &.{ b, c });
    world.clearParent(a);
    // No explicit order yet, so it is back at its id's place, not the end.
    try expectRoots(&world, &.{ a, b, c });
    try std.testing.expectEqual(@as(usize, 0), world.rootOrder().len);
}

test "setChildOrder and setRootOrder put the listed entities first and refuse strangers" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const parent = try world.createEntity();
    var kids: [4]Entity = undefined;
    for (&kids) |*kid| {
        kid.* = try world.createEntity();
        try world.setParent(kid.*, parent);
    }
    try world.setChildOrder(parent, &.{ kids[2], kids[0] });
    try expectChildren(&world, parent, &.{ kids[2], kids[0], kids[1], kids[3] });
    try std.testing.expectError(error.NotASibling, world.setChildOrder(parent, &.{ kids[1], parent }));
    try std.testing.expectError(error.DuplicateEntity, world.setChildOrder(parent, &.{ kids[1], kids[1] }));
    try std.testing.expectError(error.NotASibling, world.setChildOrder(kids[0], &.{kids[1]}));
    try world.setChildOrder(kids[0], &.{});
    try expectChildren(&world, parent, &.{ kids[2], kids[0], kids[1], kids[3] });

    const other_root = try world.createEntity();
    const third_root = try world.createEntity();
    try world.setRootOrder(&.{third_root});
    try expectRoots(&world, &.{ third_root, parent, other_root });
    try std.testing.expectError(error.NotASibling, world.setRootOrder(&.{kids[0]}));
    try std.testing.expectError(error.DuplicateEntity, world.setRootOrder(&.{ parent, parent }));
    try expectRoots(&world, &.{ third_root, parent, other_root });
}

/// The hierarchy's bookkeeping agrees with itself: an explicit root order holds
/// exactly the roots, each once, with room for every entity; every child list
/// names each child once and only children whose parent says so.
fn expectHierarchyConsistent(world: *const World) !void {
    var roots: usize = 0;
    var iter = world.entityIterator();
    while (iter.next()) |entity| {
        if (world.getParent(entity)) |parent| {
            const list = world.getChildren(parent) orelse return error.ChildMissingFromParent;
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(Entity, list, &.{entity}));
        } else {
            roots += 1;
        }
        for (world.getChildren(entity) orelse &.{}) |child| {
            try std.testing.expect(world.isAlive(child));
            try std.testing.expectEqual(@as(?Entity, entity), world.getParent(child));
        }
    }
    const ordered = world.rootOrder();
    if (ordered.len == 0) return;
    try std.testing.expectEqual(roots, ordered.len);
    try std.testing.expect(world.root_order.capacity >= world.entityCount());
    for (ordered, 0..) |entity, index| {
        try std.testing.expect(world.isAlive(entity));
        try std.testing.expect(world.getParent(entity) == null);
        try std.testing.expect(std.mem.indexOfScalar(Entity, ordered[0..index], entity) == null);
    }
}

test "the hierarchy stays consistent through a long random mix of edits" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    var prng = std.Random.DefaultPrng.init(0x7ee_0de5);
    const random = prng.random();
    var alive: std.ArrayList(Entity) = .empty;
    defer alive.deinit(std.testing.allocator);

    for (0..4000) |_| {
        const pick = struct {
            fn one(list: []const Entity, rng: std.Random) ?Entity {
                if (list.len == 0) return null;
                return list[rng.uintLessThan(usize, list.len)];
            }
        }.one;
        switch (random.uintLessThan(u8, 7)) {
            0, 1 => try alive.append(std.testing.allocator, try world.createEntity()),
            2 => if (pick(alive.items, random)) |victim| {
                world.destroyEntity(victim);
                _ = alive.swapRemove(std.mem.indexOfScalar(Entity, alive.items, victim).?);
            },
            3 => if (pick(alive.items, random)) |child| {
                if (pick(alive.items, random)) |parent| world.setParent(child, parent) catch {};
            },
            4 => if (pick(alive.items, random)) |child| world.clearParent(child),
            5 => if (pick(alive.items, random)) |child| {
                world.setParentAt(child, null, random.uintLessThan(usize, 8)) catch {};
            },
            else => if (pick(alive.items, random)) |child| {
                if (pick(alive.items, random)) |parent| world.setParentAt(child, parent, random.uintLessThan(usize, 20)) catch {};
            },
        }
        try expectHierarchyConsistent(&world);
    }
}

test "isAscending is what a scene file leaves unsaid" {
    try std.testing.expect(world_mod.isAscending(&.{}));
    try std.testing.expect(world_mod.isAscending(&.{4}));
    try std.testing.expect(world_mod.isAscending(&.{ 1, 4, 9 }));
    try std.testing.expect(!world_mod.isAscending(&.{ 4, 1 }));
}

test "setParent rejects cycles" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const a = try world.createEntity();
    const b = try world.createEntity();
    const c = try world.createEntity();
    try world.setParent(b, a);
    try world.setParent(c, b);
    try std.testing.expectError(error.HierarchyCycle, world.setParent(a, c));
    try std.testing.expectError(error.HierarchyCycle, world.setParent(a, a));
    world.clearParent(c);
    try std.testing.expect(world.getParent(c) == null);
    try std.testing.expectEqual(@as(usize, 0), world.getChildren(b).?.len);
}

test "storageBytes counts every store by capacity, grows with the world and keeps it through clear" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const empty = world.storageBytes();
    for (0..1000) |index| {
        const entity = try world.createEntity();
        try world.setComponent(entity, Position, .{ .x = @floatFromInt(index), .y = 0, .z = 0 });
        try world.setComponent(entity, Health, .{ .current = 1, .max = 1 });
    }
    const grown = world.storageBytes();
    // At least the component bytes themselves, both stores.
    try std.testing.expect(grown >= empty + 1000 * (@sizeOf(Position) + @sizeOf(Health)));
    // `clear` keeps the capacity, and the number says so: it is what the
    // allocator handed out, not what is in use.
    world.clear();
    try std.testing.expectEqual(grown, world.storageBytes());
}

test "an entity at a far id costs its page, not a slot for every id below it" {
    // A scene or a save may name any id up to a million (`serialization.max_entity_id`): what the
    // world keeps by id is what is there, so a 500-byte file cannot make it hold megabytes.
    const buffer = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(buffer);
    var fixed = std.heap.FixedBufferAllocator.init(buffer);
    var world = World.init(fixed.allocator());
    defer world.deinit();

    const far: Entity = (1 << 20) - 1;
    try world.createEntityWithId(far);
    try world.setComponent(far, Position, .{ .x = 1, .y = 2, .z = 3 });
    try std.testing.expect(world.isAlive(far) and !world.isAlive(far - 1) and !world.isAlive(0));
    try std.testing.expectEqual(@as(usize, far) + 1, world.idLimit());
    try std.testing.expect(world.storageBytes() < 128 * 1024);

    // The ids below it are free and come back highest first, as they always have.
    try std.testing.expectEqual(far - 1, try world.createEntity());
    try std.testing.expectEqual(far - 2, try world.createEntity());
    world.destroyEntity(far);
    try std.testing.expectEqual(@as(usize, far), world.idLimit());
    world.destroyEntity(far - 1);
    world.destroyEntity(far - 2);
    try std.testing.expectEqual(@as(usize, 0), world.idLimit());
    var iterator = world.entityIterator();
    try std.testing.expectEqual(@as(?Entity, null), iterator.next());
    try std.testing.expectEqual(far - 2, try world.createEntity());
}
