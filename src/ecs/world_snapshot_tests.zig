//! A world captured as bytes comes back the same world: the same digest, the
//! same ids on the next spawn, the hidden stores too, and a bad capture
//! leaves a cleared world rather than a half-restored one.
const std = @import("std");
const world_mod = @import("world.zig");
const world_snapshot = @import("world_snapshot.zig");
const component_meta = @import("component_meta.zig");
const component_registry = @import("component_registry.zig");
const digest = @import("../harness/digest.zig");
const steady_memory = @import("../util/steady_memory.zig");

const World = world_mod.World;
const WorldSnapshot = world_snapshot.WorldSnapshot;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

const Position = struct { x: f32 = 0, y: f32 = 0 };
const position_fields = [_]component_meta.FieldDescriptor{
    .{ .name = "x", .field_type = .float },
    .{ .name = "y", .field_type = .float },
};
const position_meta = component_meta.describe(Position, .{ .name = "Position" }, &position_fields);

/// Never registered: what a particle pool is to the registry.
const Hidden = struct { counter: u64 = 0, scratch: [40]u8 = @splat(0) };

const Fixture = struct {
    world: World,
    registry: component_registry.ComponentRegistry,
    parent: u32,
    child: u32,
    loose: u32,

    fn init() !Fixture {
        var registry = component_registry.ComponentRegistry.init(allocator);
        errdefer registry.deinit();
        try registry.register(position_meta);
        var world = World.init(allocator);
        errdefer world.deinit();
        const parent = try world.createNamedEntity("Parent");
        const child = try world.createNamedEntity("Child");
        const loose = try world.createNamedEntity("Loose");
        try world.setParent(child, parent);
        try world.setComponent(parent, Position, .{ .x = 1, .y = 2 });
        try world.setComponent(child, Position, .{ .x = 3, .y = 4 });
        try world.setComponent(loose, Hidden, .{ .counter = 99 });
        // A hole in the ids: the free list is state too.
        const gone = try world.createEntity();
        world.destroyEntity(gone);
        try world.setRootOrder(&.{ loose, parent });
        return .{ .world = world, .registry = registry, .parent = parent, .child = child, .loose = loose };
    }

    fn deinit(self: *Fixture) void {
        self.world.deinit();
        self.registry.deinit();
    }

    fn digestOf(self: *Fixture) u64 {
        return digest.worldDigest(&self.world, &self.registry);
    }
};

test "a captured world restores to the same digest, ids, order and hidden bytes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const before = fixture.digestOf();
    const revision_before = fixture.world.write_revision;
    var snapshot = try WorldSnapshot.capture(allocator, &fixture.world);
    defer snapshot.deinit(allocator);
    try expect(snapshot.len() > 0);

    // The world moves on: a spawn takes the free id, a name changes, a
    // component changes, an entity dies, the hidden store changes.
    const spawned = try fixture.world.createNamedEntity("Later");
    try expectEqual(@as(u32, 3), spawned);
    try fixture.world.setName(fixture.child, "Renamed");
    fixture.world.getComponentMut(fixture.parent, Position).?.x = 100;
    fixture.world.destroyEntity(fixture.loose);
    try expect(fixture.digestOf() != before);

    try snapshot.restore(&fixture.world);
    try expectEqual(before, fixture.digestOf());
    try expect(fixture.world.write_revision != revision_before);
    try expect(!fixture.world.isAlive(spawned));
    try expect(fixture.world.isAlive(fixture.loose));
    try std.testing.expectEqualStrings("Child", fixture.world.getName(fixture.child).?);
    try expectEqual(fixture.parent, fixture.world.getParent(fixture.child).?);
    try expectEqual(@as(u64, 99), fixture.world.getComponent(fixture.loose, Hidden).?.counter);
    try std.testing.expectEqualSlices(u32, &.{ fixture.loose, fixture.parent }, fixture.world.rootOrder());
    // The next spawn on this timeline gets the id the first timeline gave.
    try expectEqual(@as(u32, 3), try fixture.world.createEntity());
    try expectEqual(@as(usize, 4), fixture.world.entityCount());
}

test "a restore is a whole write: captured twice, restored twice, always the same" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var first = try WorldSnapshot.capture(allocator, &fixture.world);
    defer first.deinit(allocator);
    fixture.world.getComponentMut(fixture.child, Position).?.y = -1;
    var second = try WorldSnapshot.capture(allocator, &fixture.world);
    defer second.deinit(allocator);
    const second_digest = fixture.digestOf();
    try first.restore(&fixture.world);
    try expectApprox(4, fixture.world.getComponent(fixture.child, Position).?.y);
    try second.restore(&fixture.world);
    try expectApprox(-1, fixture.world.getComponent(fixture.child, Position).?.y);
    try expectEqual(second_digest, fixture.digestOf());
    // Restoring into a fresh world works the same: the stores are made.
    var fresh = World.init(allocator);
    defer fresh.deinit();
    try second.restore(&fresh);
    try expectEqual(second_digest, digest.worldDigest(&fresh, &fixture.registry));
}

fn expectApprox(expected: f32, actual: f32) !void {
    try std.testing.expectApproxEqAbs(expected, actual, 1e-6);
}

test "room made for a capture is all the memory it takes, and where there is none the world stays as it was" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const source = &fixture.world;
    // A run of free ids, ids far apart, and enough of everything to need more
    // than the smallest arrays.
    var made: [48]u32 = undefined;
    for (&made, 0..) |*entity, index| {
        entity.* = try source.createEntity();
        try source.setComponent(entity.*, Position, .{ .x = @floatFromInt(index) });
        if (index > 0) try source.setParent(entity.*, made[index - 1]);
        if (index % 2 == 0) try source.setComponent(entity.*, Hidden, .{ .counter = index });
    }
    for (made[8..28]) |entity| source.destroyEntity(entity);
    try source.createEntityWithId(1_000_000);
    try source.setName(1_000_000, "Far");
    var snapshot = try WorldSnapshot.capture(allocator, source);
    defer snapshot.deinit(allocator);
    const captured = fixture.digestOf();

    // One request more is granted each time, until there is room.
    var granted: usize = 0;
    while (true) : (granted += 1) {
        var memory = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
        var world = World.init(memory.allocator());
        defer world.deinit();
        const here = try world.createNamedEntity("Here");
        try world.setComponent(here, Position, .{ .x = 7, .y = 8 });
        const before = digest.worldDigest(&world, &fixture.registry);
        memory.resize_fail_index = memory.resize_index;
        memory.fail_index = memory.alloc_index + granted;
        snapshot.makeRoom(&world) catch |err| {
            try expectEqual(error.OutOfMemory, err);
            try expectEqual(before, digest.worldDigest(&world, &fixture.registry));
            try std.testing.expectEqualStrings("Here", world.getName(here).?);
            continue;
        };
        try expectEqual(before, digest.worldDigest(&world, &fixture.registry));
        memory.fail_index = memory.alloc_index;
        try snapshot.restore(&world);
        try expectEqual(captured, digest.worldDigest(&world, &fixture.registry));
        try expectEqual(source.entities.freeCount(), world.entities.freeCount());
        break;
    }
    try expect(granted > 10);
}

test "bytes that are not a capture, or a capture cut short, are refused and leave the world cleared" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var snapshot = try WorldSnapshot.capture(allocator, &fixture.world);
    defer snapshot.deinit(allocator);
    const cut = WorldSnapshot{ .bytes = snapshot.bytes[0 .. snapshot.bytes.len - 5] };
    try expectError(error.Malformed, cut.restore(&fixture.world));
    try expectEqual(@as(usize, 0), fixture.world.entityCount());
    var wrong = try allocator.dupe(u8, snapshot.bytes);
    defer allocator.free(wrong);
    wrong[0] = 'X';
    try expectError(error.Malformed, (WorldSnapshot{ .bytes = wrong }).restore(&fixture.world));
    // The good one still restores after all that.
    try snapshot.restore(&fixture.world);
    try expectEqual(@as(usize, 3), fixture.world.entityCount());
    // Nobody is cleared for asking first.
    try expectError(error.Malformed, cut.makeRoom(&fixture.world));
    try expectError(error.Malformed, (WorldSnapshot{ .bytes = wrong }).makeRoom(&fixture.world));
    try expectEqual(@as(usize, 3), fixture.world.entityCount());
}

test "after a restore an id that another entity had since is a new one, and every other is who it was" {
    var world = World.init(allocator);
    defer world.deinit();
    const stays = try world.createEntity();
    const lost = try world.createEntity();
    const gone = try world.createEntity();
    // Past the flat ids, in a page of its own.
    const far = 20_000;
    try world.createEntityWithId(far);
    var snapshot = try WorldSnapshot.capture(allocator, &world);
    defer snapshot.deinit(allocator);

    // Two ids change hands and a third is free, and somebody looks at the world.
    for ([_]u32{ lost, far }) |entity| {
        world.destroyEntity(entity);
        try world.createEntityWithId(entity);
    }
    world.destroyEntity(gone);
    const looked = world.write_revision;
    try snapshot.restore(&world);
    try expectEqual(@as(usize, 4), world.entityCount());
    // What follows an entity by its id has the other one's sound and place there.
    try expect(world.bornAfter(lost, looked));
    try expect(world.bornAfter(far, looked));
    // Nobody else ever had these: whoever knows them still does.
    try expect(!world.bornAfter(stays, looked));
    try expect(!world.bornAfter(gone, looked));
    // Whoever looks from here on knows all four, over a rollback that changes nothing too.
    const settled = world.write_revision;
    var again = try WorldSnapshot.capture(allocator, &world);
    defer again.deinit(allocator);
    try again.restore(&world);
    for ([_]u32{ stays, lost, gone, far }) |entity| try expect(!world.bornAfter(entity, settled));

    // In another world everybody is new, on ids it handed out before and on others.
    var other = World.init(allocator);
    defer other.deinit();
    _ = try other.createEntity();
    const other_looked = other.write_revision;
    try snapshot.restore(&other);
    for ([_]u32{ stays, lost, gone, far }) |entity| try expect(other.bornAfter(entity, other_looked));
}
