//! The `told` layer: each thing in the colour of the host's own answer about
//! it (`net/told_view.zig`), for the player the camera follows. The `shots`
//! layer: each judged blow with its target in both places.
const std = @import("std");
const builder_mod = @import("builder.zig");
const components = @import("../components/mod.zig");
const lag_comp = @import("../net/lag_comp.zig");
const math = @import("../math/vec.zig");
const net_layers = @import("net_layers.zig");
const overlay_batch = @import("../gpu/overlay_batch.zig");
const shot_log = @import("../net/shot_log.zig");
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A hall with player 1 and a chair in it, player 2 outside, a crate a long way
/// off, and the red team's plan.
const Level = struct {
    world: World,
    batch: overlay_batch.Batch,
    builder: builder_mod.Builder,
    one: u32 = 0,
    two: u32 = 0,
    camera: u32 = 0,

    fn start() !Level {
        var self = Level{ .world = World.init(allocator), .batch = .init(allocator), .builder = .init(allocator) };
        errdefer self.deinit();
        const hall = try self.world.createNamedEntity("Hall");
        try self.world.setComponent(hall, components.Transform, .{});
        try self.world.setComponent(hall, components.Room, .{});
        self.one = try self.thing("One", 0, .{});
        try self.world.setComponent(self.one, components.PlayerSlot, .{ .slot = 1 });
        self.two = try self.thing("Two", 20, .{});
        try self.world.setComponent(self.two, components.PlayerSlot, .{ .slot = 2 });
        _ = try self.thing("Chair", 3, .{});
        _ = try self.thing("Crate", 60, .{});
        const plan = try self.thing("Plan", 15, .{ .audience = .team });
        var red = components.Team{};
        red.setTeam("red");
        try self.world.setComponent(plan, components.Team, red);
        self.camera = try self.world.createNamedEntity("Camera");
        try self.world.setComponent(self.camera, components.Transform, .{});
        try self.world.setComponent(self.camera, components.CameraComponent, .{});
        return self;
    }

    fn thing(self: *Level, name: []const u8, x: f32, replicated: components.Replicated) !u32 {
        const entity = try self.world.createNamedEntity(name);
        try self.world.setComponent(entity, components.Transform, .{ .position = math.vec3(x, 0, 0) });
        try self.world.setComponent(entity, components.Replicated, replicated);
        return entity;
    }

    fn deinit(self: *Level) void {
        self.builder.deinit();
        self.batch.deinit();
        self.world.deinit();
    }

    /// Looking down from 50 m with a plain wide view.
    fn draw(self: *Level, view: ?net_layers.NetView) !builder_mod.Stats {
        return self.drawWith(.{ .told = true }, view);
    }

    fn drawWith(self: *Level, toggles: builder_mod.Toggles, view: ?net_layers.NetView) !builder_mod.Stats {
        self.batch.reset();
        const camera = builder_mod.View.init(math.lookAtRh(math.vec3(20, 50, 0), math.vec3(20, 0, 0), math.vec3(0, 0, -1)), math.orthographicOffCenterRh(-50, 50, 50, -50, 0.1, 100), 1000, 1000);
        return self.builder.build(&self.batch, .{ .world = &self.world, .toggles = toggles, .view = camera, .net = view });
    }

    /// Whether something at `x` is drawn in `color`.
    fn drawn(self: *const Level, x: f32, color: [4]f32) bool {
        for (self.batch.lines.items) |vertex| {
            if (@abs(vertex.position[0] - x) < 1 and std.meta.eql(vertex.color, color)) return true;
        }
        return false;
    }
};

test "a judged blow is drawn with its target where it was seen and where it stood, for three seconds" {
    var level = try Level.start();
    defer level.deinit();
    const seen = lag_comp.Pose{ .entity = level.two, .slot = 2, .centre = .{ 10, 0, 0 }, .rotation = .{ 0, 0, 0, 1 }, .shape = .{ .capsule = .{ .radius = 0.4, .half = 0.5 } }, .trigger = false };
    var stood = seen;
    stood.centre[0] = 16;
    var log: shot_log.Log = .{};
    log.note(.{ .tick = 100, .slot = 1, .verdict = .looked_back, .from = .{ 0, 0, 0 }, .to = .{ 9.6, 0, 0 }, .then = seen, .now = stood });
    for ([_]struct { now: u64, drawn: bool }{ .{ .now = 100, .drawn = true }, .{ .now = 280, .drawn = true }, .{ .now = 281, .drawn = false } }) |moment| {
        log.now = moment.now;
        _ = try level.drawWith(.{ .shots = true }, .{ .shots = &log });
        try expectEqual(moment.drawn, level.drawn(10, net_layers.hit_color));
        try expectEqual(moment.drawn, level.drawn(16, net_layers.stood_color));
        try expect(!level.drawn(16, net_layers.hit_color));
    }
    // What came of it is its colour, whatever the shape.
    for ([_]shot_log.Verdict{ .covered, .elsewhere }, [_]lag_comp.Shape{ .{ .box = .{ 0.5, 1, 0.5 } }, .{ .sphere = 0.5 } }, [_][4]f32{ net_layers.covered_color, net_layers.elsewhere_shot_color }) |verdict, shape, color| {
        log = .{};
        var pose = seen;
        pose.shape = shape;
        log.note(.{ .tick = 1, .slot = 1, .verdict = verdict, .to = .{ 9.6, 0, 0 }, .then = pose });
        _ = try level.drawWith(.{ .shots = true }, .{ .shots = &log });
        try expect(level.drawn(10, color) and !level.drawn(10, net_layers.hit_color));
    }
    try expectEqual(@as(u32, 0), (try level.drawWith(.{ .shots = true }, null)).shapes);
}

test "a thing is drawn in the colour of what keeps it from the player the camera follows" {
    var level = try Level.start();
    defer level.deinit();
    // Nobody is followed: the lowest slot, who stands in the hall.
    try expectEqual(@as(u8, 1), net_layers.viewedSlot(&level.world));
    _ = try level.draw(.{ .settings = .{ .relevance = 30 } });
    try expect(level.drawn(3, net_layers.told_color));
    try expect(level.drawn(20, net_layers.told_color));
    try expect(level.drawn(60, net_layers.far_color));
    try expect(level.drawn(15, net_layers.others_color));
    try expect(level.drawn(5, net_layers.room_color));
    // The camera follows the one outside: they do not see into the hall.
    try level.world.setComponent(level.camera, components.FollowCamera, .{ .target = level.two });
    try expectEqual(@as(u8, 2), net_layers.viewedSlot(&level.world));
    _ = try level.draw(.{ .settings = .{ .relevance = 30 } });
    try expect(level.drawn(3, net_layers.elsewhere_color) and !level.drawn(3, net_layers.told_color));
    try expect(level.drawn(5, net_layers.elsewhere_color));
    try expect(level.drawn(20, net_layers.told_color));
    try expect(level.drawn(60, net_layers.far_color));
}

test "while the game is stopped nobody looked for what is told when seen: it is drawn so, with no line to it" {
    var level = try Level.start();
    defer level.deinit();
    const known = try level.draw(.{});
    try expect(level.drawn(3, net_layers.told_color) and level.drawn(20, net_layers.told_color));
    const stopped = try level.draw(.{ .settings = .{ .sight = true }, .stopped = true });
    for ([_]f32{ 3, 20, 60 }) |x| try expect(level.drawn(x, net_layers.far_color) and !level.drawn(x, net_layers.told_color));
    try expectEqual(known.shapes, stopped.shapes);
    // Their own is theirs whatever stands where.
    try expect(level.drawn(0, net_layers.told_color));
}

test "with no network to speak of the layer draws nothing" {
    var level = try Level.start();
    defer level.deinit();
    const stats = try level.draw(null);
    try expectEqual(@as(u32, 0), stats.shapes);
    try expectEqual(@as(usize, 0), stats.vertices);
}
