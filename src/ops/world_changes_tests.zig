//! `world_changes`: a console line's writes, read back as the partial updates
//! `play_changes` records — only the fields that moved, a removal as a removal,
//! and the entities a line made or destroyed named as such.
const std = @import("std");
const world_changes = @import("world_changes.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const components = @import("../components/mod.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    world: World,
    registry: ComponentRegistry,

    fn init() !Fixture {
        var registry = ComponentRegistry.init(allocator);
        errdefer registry.deinit();
        try components.registerBuiltins(&registry);
        return .{ .world = World.init(allocator), .registry = registry };
    }

    fn deinit(self: *Fixture) void {
        self.world.deinit();
        self.registry.deinit();
    }

    fn snapshot(self: *Fixture) !world_changes.Snapshot {
        return world_changes.Snapshot.take(allocator, &self.world, &self.registry);
    }
};

test "a moved field is one set carrying only that field" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const crate = try fixture.world.createNamedEntity("Crate");
    try fixture.world.setComponent(crate, components.Transform, .{ .position = .{ 1, 2, 3, 0 } });
    try fixture.world.setComponent(crate, components.Tag, .{});

    var before = try fixture.snapshot();
    defer before.deinit();
    fixture.world.getComponentMut(crate, components.Transform).?.position[1] = 5;

    var changes = try before.diff(allocator, &fixture.world, &fixture.registry);
    defer changes.deinit();
    try expectEqual(@as(usize, 1), changes.items.len);
    const change = changes.items[0];
    try expectEqual(crate, change.entity);
    try expectEqual(world_changes.Kind.set, change.kind);
    try expectEqualStrings("Transform", change.component);
    try expectEqualStrings("{\"position\":[1,5,3]}", change.fields_json);
}

test "nothing changed is no change at all" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const crate = try fixture.world.createNamedEntity("Crate");
    try fixture.world.setComponent(crate, components.Transform, .{});
    var before = try fixture.snapshot();
    defer before.deinit();
    var changes = try before.diff(allocator, &fixture.world, &fixture.registry);
    defer changes.deinit();
    try expectEqual(@as(usize, 0), changes.items.len);
}

test "an added component is the whole component, a removed one a removal, and entities are named when made or gone" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const crate = try fixture.world.createNamedEntity("Crate");
    try fixture.world.setComponent(crate, components.Transform, .{});
    try fixture.world.setComponent(crate, components.Tag, .{});
    const doomed = try fixture.world.createNamedEntity("Doomed");

    var before = try fixture.snapshot();
    defer before.deinit();
    try fixture.world.setComponent(crate, components.Spinner, .{});
    fixture.world.removeComponent(crate, components.Tag);
    fixture.world.destroyEntity(doomed);
    const fresh = try fixture.world.createNamedEntity("Fresh");

    var changes = try before.diff(allocator, &fixture.world, &fixture.registry);
    defer changes.deinit();
    var added = false;
    var removed = false;
    var destroyed = false;
    var spawned = false;
    for (changes.items) |change| switch (change.kind) {
        .set => if (change.entity == crate and std.mem.eql(u8, change.component, "Spinner")) {
            added = true;
            try expect(std.mem.indexOf(u8, change.fields_json, "degrees_per_second") != null);
        },
        .remove => if (change.entity == crate and std.mem.eql(u8, change.component, "Tag")) {
            removed = true;
        },
        .destroyed => if (change.entity == doomed) {
            destroyed = true;
        },
        .spawned => if (change.entity == fresh) {
            spawned = true;
        },
    };
    try expect(added and removed and destroyed and spawned);
}
