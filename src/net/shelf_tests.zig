//! The shelf (`shelf.zig`): what a client puts away is there while a handler
//! runs, and only then.
const std = @import("std");
const core = @import("../core.zig");
const components = @import("../components/mod.zig");
const replication = @import("replication.zig");
const sync = @import("state_sync.zig");
const Shelf = @import("shelf.zig").Shelf;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const World = core.ecs.World;
const Entity = core.ecs.Entity;

/// A client's world with one replicated thing in it.
const Fixture = struct {
    registry: core.ecs.ComponentRegistry,
    world: World,
    shelf: Shelf,
    crate: Entity,
    layout: ?replication.Layout = null,

    fn init() !Fixture {
        const allocator = std.testing.allocator;
        var registry = core.ecs.ComponentRegistry.init(allocator);
        errdefer registry.deinit();
        try components.registerBuiltins(&registry);
        var world = World.init(allocator);
        errdefer world.deinit();
        const crate = try world.createEntity();
        try world.setComponent(crate, components.Transform, .{});
        try world.setComponent(crate, components.Health, .{ .current = 40, .max = 40 });
        try world.setComponent(crate, components.Lifetime, .{ .seconds = 3 });
        return .{ .registry = registry, .world = world, .shelf = Shelf.init(allocator), .crate = crate };
    }

    fn deinit(self: *Fixture) void {
        if (self.layout) |*layout| layout.deinit(std.testing.allocator);
        self.shelf.deinit();
        self.world.deinit();
        self.registry.deinit();
    }

    fn sends(self: *Fixture, fields: []const u8) !void {
        var spec = components.Replicated{};
        @memcpy(spec.fields[0..fields.len], fields);
        spec.fields_len = @intCast(fields.len);
        self.layout = try replication.buildLayout(std.testing.allocator, &self.registry, &spec, null);
    }

    fn layoutOf(ctx: *anyopaque, entity: Entity) ?*const replication.Layout {
        const self: *Fixture = @ptrCast(@alignCast(ctx));
        if (entity != self.crate) return null;
        return if (self.layout) |*layout| layout else null;
    }

    fn layouts(self: *Fixture) Shelf.Layouts {
        return .{ .ctx = self, .call = layoutOf };
    }

    fn healthMeta(self: *Fixture) *const core.ecs.ComponentMeta {
        return self.registry.getMetaByName("Health").?;
    }
};

test "the shelf: who gets the id of one that is gone gets nothing that was kept of it" {
    for ([_]bool{ false, true }) |is_put_away| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const world = &fixture.world;
        sync.stripForClient(world, &fixture.registry, fixture.crate, true, &fixture.shelf);
        // Gone, and another in its place at once: nobody looked in between.
        world.destroyEntity(fixture.crate);
        const spark = try world.createEntity();
        try expectEqual(fixture.crate, spark);
        try world.setComponent(spark, components.Lifetime, .{ .seconds = 1 });
        if (is_put_away) sync.stripForClient(world, &fixture.registry, spark, false, &fixture.shelf);

        fixture.shelf.wake(world, fixture.layouts());
        try expect(world.getComponent(spark, components.Health) == null);
        try expectEqual(@as(f32, 1), (world.getComponent(spark, components.Lifetime) orelse return error.Lost).seconds);
        fixture.shelf.sleep(world, fixture.layouts(), null);
        try expectEqual(@intFromBool(is_put_away), fixture.shelf.entities.count());
    }
}

test "the shelf: a handler finds the host's half, and what it writes is kept" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    sync.stripForClient(world, &fixture.registry, fixture.crate, true, &fixture.shelf);
    try expect(world.getComponent(fixture.crate, components.Health) == null);
    try expect(world.getComponent(fixture.crate, components.Lifetime) == null);

    fixture.shelf.wake(world, fixture.layouts());
    world.getComponentMut(fixture.crate, components.Health).?.current = 25;
    world.removeComponent(fixture.crate, components.Lifetime);
    fixture.shelf.sleep(world, fixture.layouts(), null);
    try expect(world.getComponent(fixture.crate, components.Health) == null);

    // As it was left, and what was taken off stays off.
    fixture.shelf.wake(world, fixture.layouts());
    try expectEqual(@as(f32, 25), world.getComponent(fixture.crate, components.Health).?.current);
    try expectEqual(@as(f32, 40), world.getComponent(fixture.crate, components.Health).?.max);
    try expect(world.getComponent(fixture.crate, components.Lifetime) == null);
    fixture.shelf.sleep(world, fixture.layouts(), null);
}

test "the shelf: a component the snapshots name reads the scene's own values with the host's word on top" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    try fixture.sends("Transform, Health.current");
    sync.stripForClient(world, &fixture.registry, fixture.crate, true, &fixture.shelf);
    try world.setComponent(fixture.crate, components.Health, .{ .current = 12 });

    fixture.shelf.wake(world, fixture.layouts());
    const awake = world.getComponentMut(fixture.crate, components.Health).?;
    try expectEqual(@as(f32, 12), awake.current);
    try expectEqual(@as(f32, 40), awake.max);
    awake.current = 7;
    fixture.shelf.sleep(world, fixture.layouts(), null);

    // The world has what it had, and the sent field as the handler left it.
    const shown = world.getComponent(fixture.crate, components.Health).?;
    try expectEqual(@as(f32, 7), shown.current);
    try expectEqual((components.Health{}).max, shown.max);
    // The host's next word reaches the shelf.
    world.getComponentMut(fixture.crate, components.Health).?.current = 31;
    fixture.shelf.refresh(world, fixture.crate, &fixture.layout.?);
    const kept: *const components.Health = @ptrCast(@alignCast(fixture.shelf.get(world, fixture.crate, fixture.healthMeta()).?.ptr));
    try expectEqual(@as(f32, 31), kept.current);
    try expectEqual(@as(f32, 40), kept.max);
}

test "the shelf: a component the snapshots bring begins as the scene has it, without its reactions" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    const allocator = std.testing.allocator;
    try fixture.sends("Transform, Health.current");
    const layout = &fixture.layout.?;
    var boss = components.Health{ .current = 1000, .max = 1000, .reaction_count = 1 };
    boss.reactions[0].on = .death;
    try world.setComponent(fixture.crate, components.Health, boss);
    // The host's word, taken when it had lost some.
    world.getComponentMut(fixture.crate, components.Health).?.current = 640;
    var record = try replication.capture(allocator, layout, world, fixture.crate, null, .{});
    defer record.deinit(allocator);
    world.getComponentMut(fixture.crate, components.Health).?.current = 1000;
    sync.stripForClient(world, &fixture.registry, fixture.crate, true, &fixture.shelf);

    // At its defaults its bar was a hundred long, and full.
    try replication.apply(world, layout, fixture.crate, &record, .{ .start = .{ .ctx = &fixture.shelf, .call = Shelf.startOf } });
    const shown = world.getComponent(fixture.crate, components.Health).?;
    try expectEqual(@as(f32, 640), shown.current);
    try expectEqual(@as(f32, 1000), shown.max);
    try expectEqual(@as(u8, 0), shown.reaction_count);
    // A handler has them all the same.
    fixture.shelf.wake(world, fixture.layouts());
    try expectEqual(@as(u8, 1), world.getComponent(fixture.crate, components.Health).?.reaction_count);
    fixture.shelf.sleep(world, fixture.layouts(), null);
    try expectEqual(@as(u8, 0), world.getComponent(fixture.crate, components.Health).?.reaction_count);
}

test "the shelf: what the host took off is not put back, and an entity's things go with it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    try fixture.sends("Transform, Health.current");
    sync.stripForClient(world, &fixture.registry, fixture.crate, true, &fixture.shelf);

    // No `Health` in the world: the snapshots say it has none.
    fixture.shelf.wake(world, fixture.layouts());
    try expect(world.getComponent(fixture.crate, components.Health) == null);
    try expect(world.getComponent(fixture.crate, components.Lifetime) != null);
    fixture.shelf.sleep(world, fixture.layouts(), null);
    try expect(fixture.shelf.get(world, fixture.crate, fixture.healthMeta()) != null);

    world.destroyEntity(fixture.crate);
    fixture.shelf.wake(world, fixture.layouts());
    fixture.shelf.sleep(world, fixture.layouts(), null);
    try expect(fixture.shelf.get(world, fixture.crate, fixture.healthMeta()) == null);
}

test "the shelf: one component stays in the world until it is put away again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    sync.stripForClient(world, &fixture.registry, fixture.crate, true, &fixture.shelf);
    const Only = struct {
        fn health(_: *anyopaque, _: Entity, meta: *const core.ecs.ComponentMeta) bool {
            return std.mem.eql(u8, meta.name, "Health");
        }
    };
    fixture.shelf.wake(world, fixture.layouts());
    fixture.shelf.sleep(world, fixture.layouts(), .{ .ctx = &fixture, .call = Only.health });
    // It is the world's now: a later handler finds what became of it there.
    world.getComponentMut(fixture.crate, components.Health).?.current = 3;
    fixture.shelf.wake(world, fixture.layouts());
    try expectEqual(@as(f32, 3), world.getComponent(fixture.crate, components.Health).?.current);
    fixture.shelf.sleep(world, fixture.layouts(), .{ .ctx = &fixture, .call = Only.health });
    fixture.shelf.put(world, &fixture.registry, fixture.crate);
    try expect(world.getComponent(fixture.crate, components.Health) == null);
    fixture.shelf.wake(world, fixture.layouts());
    try expectEqual(@as(f32, 3), world.getComponent(fixture.crate, components.Health).?.current);
    fixture.shelf.sleep(world, fixture.layouts(), null);
}

test "the shelf: what is kept already is not put away a second time, so it stays whole, and the world has what the snapshots say" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    try fixture.sends("Transform, Health.current");
    world.getComponentMut(fixture.crate, components.Health).?.reaction_count = 1;
    sync.stripForClient(world, &fixture.registry, fixture.crate, true, &fixture.shelf);
    // The snapshots bring their part of it, and the rule is said again.
    try world.setComponent(fixture.crate, components.Health, .{ .current = 12 });
    sync.stripForClient(world, &fixture.registry, fixture.crate, true, &fixture.shelf);
    try expectEqual(@as(f32, 12), (world.getComponent(fixture.crate, components.Health) orelse return error.PutAway).current);
    const kept: *const components.Health = @ptrCast(@alignCast(fixture.shelf.get(world, fixture.crate, fixture.healthMeta()).?.ptr));
    try expectEqual(@as(f32, 40), kept.max);
    try expectEqual(@as(u8, 1), kept.reaction_count);
}

test "the shelf: one component of an entity is put away by itself, and what was kept of the one before on its id is not its" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    const lifetime = fixture.registry.getMetaByName("Lifetime").?;
    fixture.shelf.putOne(world, fixture.crate, lifetime);
    try expect(world.getComponent(fixture.crate, components.Lifetime) == null);
    try expect(world.getComponent(fixture.crate, components.Health) != null);
    // It has none any more: nothing happens.
    fixture.shelf.putOne(world, fixture.crate, lifetime);
    fixture.shelf.wake(world, fixture.layouts());
    try expectEqual(@as(f32, 3), world.getComponent(fixture.crate, components.Lifetime).?.seconds);
    fixture.shelf.sleep(world, fixture.layouts(), null);

    world.destroyEntity(fixture.crate);
    const next = try world.createEntity();
    try expectEqual(fixture.crate, next);
    try world.setComponent(next, components.Health, .{ .current = 5, .max = 5 });
    fixture.shelf.putOne(world, next, fixture.healthMeta());
    fixture.shelf.wake(world, fixture.layouts());
    try expectEqual(@as(f32, 5), world.getComponent(next, components.Health).?.max);
    try expect(world.getComponent(next, components.Lifetime) == null);
    fixture.shelf.sleep(world, fixture.layouts(), null);
}

test "the shelf: what it holds can be read as the component, wherever its memory lies" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.world;
    try world.setComponent(fixture.crate, components.Door, .{ .open = true });
    var room: [8192]u8 align(16) = undefined;
    var memory: std.heap.FixedBufferAllocator = .init(&room);
    // Everything after this one byte that asks for no alignment lies askew.
    _ = try memory.allocator().alloc(u8, 1);
    var shelf = Shelf.init(memory.allocator());
    defer shelf.deinit();
    shelf.put(world, &fixture.registry, fixture.crate);
    for ([_][]const u8{ "Health", "Lifetime", "Door" }) |name| {
        const bytes = shelf.get(world, fixture.crate, fixture.registry.getMetaByName(name).?).?;
        try expectEqual(@as(usize, 0), @intFromPtr(bytes.ptr) % 16);
    }
    const door: *const components.Door = @ptrCast(@alignCast(shelf.get(world, fixture.crate, fixture.registry.getMetaByName("Door").?).?.ptr));
    try expect(door.open);
}
