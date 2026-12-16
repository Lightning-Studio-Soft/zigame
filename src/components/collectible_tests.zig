//! Tests for `Collectible`: who may take it, what it feeds, and when it goes.
const std = @import("std");
const collectible_mod = @import("collectible.zig");
const behaviours = @import("behaviours.zig");
const event_bus = @import("event_bus.zig");
const reactions = @import("reactions.zig");
const variables = @import("variables.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Transform = @import("../math/transform.zig").Transform;

const Collectible = collectible_mod.Collectible;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

const Fixture = struct {
    world: World,
    registry: ComponentRegistry,
    bus: event_bus.Bus,
    player: u32 = 0,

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
        self.player = try self.world.createNamedEntity("Player");
        try self.world.setComponent(self.player, Transform, .{ .position = math.vec3(-10, 0, 0) });
        try self.world.setComponent(self.player, components.Tag, components.Tag.init("player"));
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.bus.deinit();
        self.registry.deinit();
        self.world.deinit();
    }

    fn step(self: *Fixture) void {
        var ctx = reactions.Context{ .world = &self.world, .registry = &self.registry, .bus = &self.bus };
        behaviours.tick(&ctx, 1.0 / 60.0);
    }

    fn moveTo(self: *Fixture, x: f32) void {
        self.world.getComponentMut(self.player, Transform).?.position = math.vec3(x, 0, 0);
    }

    fn coin(self: *Fixture, x: f32, value: Collectible) !u32 {
        const entity = try self.world.createNamedEntity("Coin");
        try self.world.setComponent(entity, Transform, .{ .position = math.vec3(x, 0, 0) });
        try self.world.setComponent(entity, Collectible, value);
        return entity;
    }
};

test "Collectible defaults name the common case" {
    const value = Collectible{};
    try expectEqualStrings("player", value.getCollectorTag());
    try expectEqualStrings("coins", value.getVariable());
    try expectEqual(@as(f64, 1), value.amount);
    try expect(value.destroy_on_collect);
    try expectEqual(@as(usize, 7), collectible_mod.meta.fields.len);
    try expect(collectible_mod.meta.field("taken") == null);
    try expect(collectible_mod.meta.description.len > 0);
}

test "walking onto it takes it, adds to the variable and removes it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const coin = try fixture.coin(0, .{});

    fixture.step();
    try expect(fixture.world.isAlive(coin));
    try expectEqual(@as(?f64, 0), variables.getNumber(&fixture.world, "coins"));

    fixture.moveTo(0.5);
    fixture.step();
    try expect(!fixture.world.isAlive(coin));
    try expectEqual(@as(?f64, 1), variables.getNumber(&fixture.world, "coins"));
}

test "ten of them count to ten, once each" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    for (0..10) |index| _ = try fixture.coin(@floatFromInt(index), .{ .radius = 0.6 });

    // Walk the line, half a metre at a time.
    var position: f32 = 0;
    while (position <= 9.5) : (position += 0.5) {
        fixture.moveTo(position);
        fixture.step();
    }
    try expectEqual(@as(?f64, 10), variables.getNumber(&fixture.world, "coins"));
    var left: usize = 0;
    for (fixture.world.entitiesWith(Collectible)) |_| left += 1;
    try expectEqual(@as(usize, 0), left);
}

test "only the collector tag may take it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var only_enemy = Collectible{};
    @memcpy(only_enemy.collector_tag[0.."enemy".len], "enemy");
    only_enemy.collector_tag_len = 5;
    const coin = try fixture.coin(0, only_enemy);

    fixture.moveTo(0);
    fixture.step();
    try expect(fixture.world.isAlive(coin));
    try expectEqual(@as(?f64, 0), variables.getNumber(&fixture.world, "coins"));
}

test "amount, an empty variable name, and destroy off" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const worth_five = try fixture.coin(0, .{ .amount = 5, .destroy_on_collect = false });
    var feeds_nothing = Collectible{};
    feeds_nothing.variable_len = 0;
    const quiet = try fixture.coin(0.2, feeds_nothing);

    fixture.moveTo(0.1);
    fixture.step();
    try expectEqual(@as(?f64, 5), variables.getNumber(&fixture.world, "coins"));
    try expect(fixture.world.isAlive(worth_five));
    try expect(!fixture.world.isAlive(quiet));

    // Taken is taken: a second frame does not count it again.
    fixture.step();
    try expectEqual(@as(?f64, 5), variables.getNumber(&fixture.world, "coins"));
}

test "a collect reaction runs, and the collector is the event's other party" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var with_row = Collectible{ .destroy_on_collect = false };
    with_row.reactions[0] = .{ .on = .collect, .do = .add_to_variable };
    @memcpy(with_row.reactions[0].target[0.."coins".len], "coins");
    with_row.reactions[0].target_len = 5;
    @memcpy(with_row.reactions[0].value[0.."10".len], "10");
    with_row.reactions[0].value_len = 2;
    with_row.reaction_count = 1;
    _ = try fixture.coin(0, with_row);

    fixture.moveTo(0);
    fixture.step();
    // 1 from the component's own amount, 10 from the row.
    try expectEqual(@as(?f64, 11), variables.getNumber(&fixture.world, "coins"));

    var saw_collector = false;
    for (fixture.bus.events()) |event| {
        if (event.kind == .collect and event.other == fixture.player) saw_collector = true;
    }
    try expect(saw_collector);
}
