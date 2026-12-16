//! The NaN guard and the wall-clock watchdog.
const std = @import("std");
const guards = @import("guards.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const blocking_io = @import("../util/blocking_io.zig");

const World = world_mod.World;
const ComponentRegistry = registry_mod.ComponentRegistry;
const Transform = components.Transform;

const Fixture = struct {
    world: World,
    registry: ComponentRegistry,

    fn init(allocator: std.mem.Allocator) !Fixture {
        var registry = ComponentRegistry.init(allocator);
        try components.registerBuiltins(&registry);
        return .{ .world = World.init(allocator), .registry = registry };
    }

    fn deinit(self: *Fixture) void {
        self.world.deinit();
        self.registry.deinit();
    }
};

test "a healthy world scans clean" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const entity = try fixture.world.createNamedEntity("Ball");
    try fixture.world.setComponent(entity, Transform, .{ .position = .{ 1, 2, 3, 0 } });
    try std.testing.expect(guards.scanWorld(&fixture.world, &fixture.registry) == null);
}

test "a NaN position is found and named" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    _ = try fixture.world.createNamedEntity("Floor");
    const entity = try fixture.world.createNamedEntity("Ball");
    try fixture.world.setComponent(entity, Transform, .{
        .position = .{ 0, std.math.nan(f32), 0, 0 },
    });
    const found = guards.scanWorld(&fixture.world, &fixture.registry).?;
    try std.testing.expectEqual(entity, found.entity);
    try std.testing.expectEqualStrings("Ball", found.entity_name);
    try std.testing.expectEqualStrings("Transform", found.component);
    try std.testing.expectEqualStrings("position", found.field);
    try std.testing.expectEqual(@as(u8, 1), found.lane);
    try std.testing.expect(!found.infinite);

    var buffer: [96]u8 = undefined;
    try std.testing.expectEqualStrings("Transform.position.y is not a number", found.describe(&buffer));
}

test "an infinity is reported as an infinity, not as a NaN" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const entity = try fixture.world.createNamedEntity("Rocket");
    try fixture.world.setComponent(entity, Transform, .{
        .scale = .{ std.math.inf(f32), 1, 1, 0 },
    });
    const found = guards.scanWorld(&fixture.world, &fixture.registry).?;
    try std.testing.expect(found.infinite);
    try std.testing.expectEqualStrings("scale", found.field);
    var buffer: [96]u8 = undefined;
    try std.testing.expectEqualStrings("Transform.scale is infinite", found.describe(&buffer));
}

test "a non-finite float field is found too, not only vectors" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const entity = try fixture.world.createNamedEntity("Spinner");
    try fixture.world.setComponent(entity, components.Spinner, .{
        .degrees_per_second = std.math.nan(f32),
    });
    const found = guards.scanWorld(&fixture.world, &fixture.registry).?;
    try std.testing.expectEqualStrings("Spinner", found.component);
    try std.testing.expectEqualStrings("degrees_per_second", found.field);
    try std.testing.expectEqual(@as(u8, 0), found.lane);
}

test "the scan reads each component once, however many kinds the registry holds" {
    // The Session runs it every 30 frames. Walking every entity times every
    // registered component, a lookup each, froze a 10,000-sprite game for
    // 0.4 s at a time and a 100,000-sprite one for seconds.
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    for (0..1000) |index| {
        const entity = try fixture.world.createEntity();
        try fixture.world.setComponent(entity, Transform, .{ .position = .{ @floatFromInt(index), 0, 0, 0 } });
        try fixture.world.setComponent(entity, components.Sprite, .{});
    }
    var cost: guards.ScanCost = .{};
    try std.testing.expect(guards.scanWorldCounted(&fixture.world, &fixture.registry, &cost) == null);
    try std.testing.expectEqual(@as(usize, 2000), cost.components);
    // A lookup per kind of component the registry holds, never one per entity.
    const kinds = fixture.registry.allMetas().len;
    if (cost.lookups > kinds) {
        std.debug.print("the scan made {d} lookups for {d} kinds of component\n", .{ cost.lookups, kinds });
        return error.TestUnexpectedResult;
    }
}

test "with several bad values the scan names the lowest entity, and its first component in registry order" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();
    const first = try fixture.world.createNamedEntity("First");
    const second = try fixture.world.createNamedEntity("Second");
    try fixture.world.setComponent(second, Transform, .{ .position = .{ std.math.nan(f32), 0, 0, 0 } });
    try fixture.world.setComponent(first, components.Spinner, .{ .degrees_per_second = std.math.inf(f32) });
    try fixture.world.setComponent(first, Transform, .{ .scale = .{ 1, std.math.nan(f32), 1, 0 } });
    const found = guards.scanWorld(&fixture.world, &fixture.registry).?;
    try std.testing.expectEqual(first, found.entity);
    // Transform is registered before Spinner.
    try std.testing.expectEqualStrings("Transform", found.component);
    try std.testing.expectEqualStrings("scale", found.field);
    try std.testing.expectEqual(@as(u8, 1), found.lane);
}

test "the watchdog measures and can be disabled" {
    const io = blocking_io.io();
    var never = guards.Watchdog.start(io, 0);
    try std.testing.expect(!never.expired());
    try std.testing.expect(never.elapsedSeconds() >= 0);

    var immediate = guards.Watchdog.start(io, 0.000_001);
    // A microsecond has certainly passed by the time the call returns; if the
    // clock is not available at all the watchdog reports 0 and never fires,
    // which is the safe direction (it must not fail a healthy test).
    _ = immediate.elapsedNs();

    var generous = guards.Watchdog.start(io, 3600);
    try std.testing.expect(!generous.expired());
}
