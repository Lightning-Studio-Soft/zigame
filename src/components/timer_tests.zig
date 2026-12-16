//! Tests for `Timer`: once vs repeat, pausing, and a long frame.
const std = @import("std");
const timer_mod = @import("timer.zig");
const event_bus = @import("event_bus.zig");
const reactions = @import("reactions.zig");
const components = @import("mod.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

const Timer = timer_mod.Timer;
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
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.bus.deinit();
        self.registry.deinit();
        self.world.deinit();
    }

    fn context(self: *Fixture) reactions.Context {
        return .{ .world = &self.world, .registry = &self.registry, .bus = &self.bus };
    }

    /// Tick the timers alone and count the `timer` events of one frame.
    fn tick(self: *Fixture, dt: f32) usize {
        var ctx = self.context();
        self.bus.beginFrame();
        timer_mod.tick(&ctx, dt);
        var count: usize = 0;
        for (self.bus.events()) |event| {
            if (event.kind == .timer) count += 1;
        }
        return count;
    }
};

test "Timer defaults and metadata" {
    const value = Timer{};
    try expectEqual(@as(f32, 1), value.duration);
    try expectEqual(timer_mod.Mode.once, value.mode);
    try expect(value.running);
    try expectEqual(@as(usize, 3), timer_mod.meta.fields.len);
    try expect(timer_mod.meta.description.len > 0);
    // `elapsed` and `fires` are runtime state: no descriptor, no scene file.
    try expect(timer_mod.meta.field("elapsed") == null);
    try expect(timer_mod.meta.field("fires") == null);
}

test "a once timer fires exactly once, at its duration" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const entity = try fixture.world.createEntity();
    try fixture.world.setComponent(entity, Timer, .{ .duration = 0.5, .mode = .once });

    try expectEqual(@as(usize, 0), fixture.tick(0.3));
    try expectEqual(@as(usize, 1), fixture.tick(0.3));
    try expectEqual(@as(usize, 0), fixture.tick(1.0));
    // And it stopped itself, so the drawer shows why nothing else happens.
    try expect(!fixture.world.getComponent(entity, Timer).?.running);
    try expectEqual(@as(u32, 1), fixture.world.getComponent(entity, Timer).?.fires);
}

test "a repeating timer keeps its remainder, so it does not drift" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const entity = try fixture.world.createEntity();
    try fixture.world.setComponent(entity, Timer, .{ .duration = 0.1, .mode = .repeat });

    var fired: usize = 0;
    for (0..12) |_| fired += fixture.tick(0.06);
    // 0.72 s at 0.1 s apart is seven, however the frames fell. (Twelve frames,
    // not ten: ten 0.06 s frames add up to a hair UNDER 0.6 in f32, and a test
    // that lands exactly on an interval boundary tests the float, not the timer.)
    try expectEqual(@as(usize, 7), fired);
}

test "a long frame fires once per interval it covered, up to the cap" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const entity = try fixture.world.createEntity();
    try fixture.world.setComponent(entity, Timer, .{ .duration = 0.1, .mode = .repeat });

    try expectEqual(@as(usize, 3), fixture.tick(0.35));
    // A hitch a hundred intervals long does not queue a hundred events.
    try expectEqual(@as(usize, timer_mod.max_fires_per_frame), fixture.tick(10.0));
}

test "a paused timer keeps its place" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const entity = try fixture.world.createEntity();
    try fixture.world.setComponent(entity, Timer, .{ .duration = 1, .mode = .once });

    _ = fixture.tick(0.9);
    fixture.world.getComponentMut(entity, Timer).?.running = false;
    try expectEqual(@as(usize, 0), fixture.tick(5.0));
    fixture.world.getComponentMut(entity, Timer).?.running = true;
    try expectEqual(@as(usize, 1), fixture.tick(0.2));
}
