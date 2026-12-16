//! Tests for `Lifetime`: it dies at its time, its death rows run before it is
//! removed, and `destroy_on_end` off leaves it in the world.
const std = @import("std");
const lifetime_mod = @import("lifetime.zig");
const behaviours = @import("behaviours.zig");
const event_bus = @import("event_bus.zig");
const reactions = @import("reactions.zig");
const variables = @import("variables.zig");
const components = @import("mod.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

const Lifetime = lifetime_mod.Lifetime;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const Fixture = struct {
    world: World,
    registry: ComponentRegistry,
    bus: event_bus.Bus,

    fn init() !Fixture {
        var self = Fixture{
            .world = World.init(allocator),
            .registry = ComponentRegistry.init(allocator),
            .bus = event_bus.Bus.init(allocator),
        };
        try components.registerBuiltins(&self.registry);
        const game = try self.world.createNamedEntity("Game");
        var table = components.Variables{};
        table.declare("coins").?.number = 0;
        try self.world.setComponent(game, components.Variables, table);
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.bus.deinit();
        self.registry.deinit();
        self.world.deinit();
    }

    fn step(self: *Fixture, dt: f32) void {
        var ctx = reactions.Context{ .world = &self.world, .registry = &self.registry, .bus = &self.bus };
        behaviours.tick(&ctx, dt);
    }
};

test "Lifetime defaults and metadata" {
    const value = Lifetime{};
    try expectEqual(@as(f32, 1), value.seconds);
    try expect(value.destroy_on_end);
    try expectEqual(@as(usize, 2), lifetime_mod.meta.fields.len);
    try expect(lifetime_mod.meta.field("elapsed") == null);
    try expect(lifetime_mod.meta.description.len > 0);
}

test "it lives its seconds and then is gone" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const spark = try fixture.world.createNamedEntity("Spark");
    try fixture.world.setComponent(spark, Lifetime, .{ .seconds = 0.25 });

    fixture.step(0.2);
    try expect(fixture.world.isAlive(spark));
    fixture.step(0.1);
    try expect(!fixture.world.isAlive(spark));
}

test "the death rows run while the entity is still there" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const spark = try fixture.world.createNamedEntity("Spark");
    var lifetime = Lifetime{ .seconds = 0.1 };
    lifetime.reactions[0] = .{ .on = .death, .do = .add_to_variable };
    @memcpy(lifetime.reactions[0].target[0.."coins".len], "coins");
    lifetime.reactions[0].target_len = 5;
    @memcpy(lifetime.reactions[0].value[0.."3".len], "3");
    lifetime.reactions[0].value_len = 1;
    lifetime.reaction_count = 1;
    try fixture.world.setComponent(spark, Lifetime, lifetime);

    fixture.step(0.2);
    try expect(!fixture.world.isAlive(spark));
    try expectEqual(@as(?f64, 3), variables.getNumber(&fixture.world, "coins"));
}

test "destroy_on_end off leaves the entity, and it dies only once" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const fading = try fixture.world.createNamedEntity("Fading");
    try fixture.world.setComponent(fading, Lifetime, .{ .seconds = 0.1, .destroy_on_end = false });

    fixture.step(0.2);
    try expect(fixture.world.isAlive(fading));
    try expect(fixture.world.getComponent(fading, Lifetime).?.expired);

    var deaths: usize = 0;
    for (fixture.bus.events()) |event| {
        if (event.kind == .death) deaths += 1;
    }
    try expectEqual(@as(usize, 1), deaths);

    fixture.step(1.0);
    var later: usize = 0;
    for (fixture.bus.events()) |event| {
        if (event.kind == .death) later += 1;
    }
    try expectEqual(@as(usize, 0), later);
}
