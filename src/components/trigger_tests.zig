//! Tests for `Trigger`: enter once, stay while inside, exit on the way out,
//! the tag filter, and `once`.
const std = @import("std");
const trigger_mod = @import("trigger.zig");
const behaviours = @import("behaviours.zig");
const event_bus = @import("event_bus.zig");
const reactions = @import("reactions.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Transform = @import("../math/transform.zig").Transform;

const Trigger = trigger_mod.Trigger;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

const Fixture = struct {
    world: World,
    registry: ComponentRegistry,
    bus: event_bus.Bus,
    walker: u32 = 0,

    fn init() !Fixture {
        var self = Fixture{
            .world = World.init(allocator),
            .registry = ComponentRegistry.init(allocator),
            .bus = event_bus.Bus.init(allocator),
        };
        try components.registerBuiltins(&self.registry);
        self.walker = try self.world.createNamedEntity("Player");
        try self.world.setComponent(self.walker, Transform, .{ .position = math.vec3(-5, 0, 0) });
        try self.world.setComponent(self.walker, components.Tag, components.Tag.init("player"));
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
        self.world.getComponentMut(self.walker, Transform).?.position = math.vec3(x, 0, 0);
    }

    fn kinds(self: *Fixture) [4]usize {
        var out: [4]usize = @splat(0);
        for (self.bus.events()) |event| {
            switch (event.kind) {
                .enter => out[0] += 1,
                .exit => out[1] += 1,
                .stay => out[2] += 1,
                else => out[3] += 1,
            }
        }
        return out;
    }
};

test "Trigger defaults and metadata" {
    const value = Trigger{};
    try expectEqual(@as(f32, 0.5), value.size[0]);
    try expect(value.enabled);
    try expect(!value.once);
    try expectEqual(@as(usize, 5), trigger_mod.meta.fields.len);
    try expect(trigger_mod.meta.field("inside") == null);
    try expect(trigger_mod.meta.description.len > 0);
}

test "enter once, stay while inside, exit on the way out" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const gate = try fixture.world.createNamedEntity("Gate");
    try fixture.world.setComponent(gate, Transform, .{ .position = math.vec3(0, 0, 0) });
    try fixture.world.setComponent(gate, Trigger, .{});

    fixture.step();
    try expectEqual(@as(usize, 0), fixture.kinds()[0]);

    fixture.moveTo(0.2);
    fixture.step();
    try expectEqual(@as(usize, 1), fixture.kinds()[0]);
    try expectEqual(@as(usize, 0), fixture.kinds()[2]);

    fixture.step();
    try expectEqual(@as(usize, 0), fixture.kinds()[0]);
    try expectEqual(@as(usize, 1), fixture.kinds()[2]);

    fixture.moveTo(5);
    fixture.step();
    try expectEqual(@as(usize, 1), fixture.kinds()[1]);
    try expectEqual(@as(usize, 0), fixture.kinds()[2]);
}

test "the box is half-extents around the entity, plus its offset" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const gate = try fixture.world.createNamedEntity("Gate");
    try fixture.world.setComponent(gate, Transform, .{ .position = math.vec3(0, 0, 0) });
    try fixture.world.setComponent(gate, Trigger, .{ .size = math.vec3(2, 0.5, 0.5), .offset = math.vec3(3, 0, 0) });

    // The box now spans x 1..5: the walker at 0.2 is outside it.
    fixture.moveTo(0.2);
    fixture.step();
    try expectEqual(@as(usize, 0), fixture.kinds()[0]);
    fixture.moveTo(4.5);
    fixture.step();
    try expectEqual(@as(usize, 1), fixture.kinds()[0]);
}

test "the tag filter ignores everything else" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const gate = try fixture.world.createNamedEntity("Gate");
    try fixture.world.setComponent(gate, Transform, .{ .position = math.vec3(0, 0, 0) });
    var trigger = Trigger{};
    @memcpy(trigger.filter_tag[0.."enemy".len], "enemy");
    trigger.filter_tag_len = 5;
    try fixture.world.setComponent(gate, Trigger, trigger);

    fixture.moveTo(0);
    fixture.step();
    try expectEqual(@as(usize, 0), fixture.kinds()[0]);

    const enemy = try fixture.world.createNamedEntity("Enemy");
    try fixture.world.setComponent(enemy, Transform, .{ .position = math.vec3(0, 0, 0) });
    try fixture.world.setComponent(enemy, components.Tag, components.Tag.init("enemy"));
    fixture.step();
    try expectEqual(@as(usize, 1), fixture.kinds()[0]);
}

test "a once trigger is a one-shot door" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const gate = try fixture.world.createNamedEntity("Gate");
    try fixture.world.setComponent(gate, Transform, .{ .position = math.vec3(0, 0, 0) });
    try fixture.world.setComponent(gate, Trigger, .{ .once = true });

    fixture.moveTo(0);
    fixture.step();
    try expectEqual(@as(usize, 1), fixture.kinds()[0]);
    fixture.moveTo(5);
    fixture.step();
    fixture.moveTo(0);
    fixture.step();
    try expectEqual(@as(usize, 0), fixture.kinds()[0]);
}

test "a disabled trigger sees nothing, and lets go of what was inside" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const gate = try fixture.world.createNamedEntity("Gate");
    try fixture.world.setComponent(gate, Transform, .{ .position = math.vec3(0, 0, 0) });
    try fixture.world.setComponent(gate, Trigger, .{});

    fixture.moveTo(0);
    fixture.step();
    try expectEqual(@as(usize, 1), fixture.kinds()[0]);

    fixture.world.getComponentMut(gate, Trigger).?.enabled = false;
    fixture.step();
    try expectEqual(@as(usize, 1), fixture.kinds()[1]);
    try expectEqual(@as(u8, 0), fixture.world.getComponent(gate, Trigger).?.inside_count);
}
