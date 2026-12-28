//! Thin boxes: a door, a shelf, a table top, a sign (docs/PHYSICS.md →
//! "Components"). Jolt refuses a box thinner than its rounding, 5 cm to a side,
//! so for a long time such a `Collider` had no body and all went through it.
//! Here a ball comes to rest on boxes of every thickness, in both engines.
const std = @import("std");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const jolt_world = @import("jolt_world.zig");
const layers = @import("layers.zig");
const math = @import("../math/vec.zig");
const physics = @import("physics.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const PhysicsWorld = physics.PhysicsWorld;

const radius: f32 = 0.25;
/// Half of 2 cm, of 8 cm, of the 10 cm that Jolt always took, and of 1 m.
const halves = [_]f32{ 0.01, 0.04, 0.05, 0.5 };

const Slab = struct {
    motion: components.MotionType = .static,
    /// Half its thickness: what `size` says, and what `Transform.scale` makes of it
    /// where `Collider.scaled` lets it.
    size: f32,
    scale: f32 = 1,

    fn half(self: Slab) f32 {
        return self.size * self.scale;
    }
};

/// A slab at a height of 0, or, one that falls, on the ground there, and a ball
/// let go half a metre over it: how high over the slab's upper side the ball is
/// two seconds later, and the slab over where it began.
fn drop(engine: physics.Engine, slab: Slab, thin_boxes: bool) ![2]f32 {
    var world = World.init(allocator);
    defer world.deinit();
    world.thin_boxes_are_solid = thin_boxes;
    const simulation = try PhysicsWorld.createWith(allocator, engine);
    defer simulation.destroy();
    if (slab.motion == .dynamic) {
        const ground = try world.createNamedEntity("Ground");
        try world.setComponent(ground, Transform, .{ .position = math.vec3(0, -1 - slab.half(), 0) });
        try world.setComponent(ground, components.RigidBody, .{ .motion = .static });
        try world.setComponent(ground, components.Collider, .{ .size = math.vec3(10, 1, 10) });
    }
    const board = try world.createNamedEntity("Board");
    try world.setComponent(board, Transform, .{ .scale = math.vec3(1, slab.scale, 1) });
    try world.setComponent(board, components.RigidBody, .{ .motion = slab.motion, .mass = 20, .restitution = 0 });
    try world.setComponent(board, components.Collider, .{ .size = math.vec3(2, slab.size, 2), .scaled = slab.scale != 1 });
    const ball = try world.createNamedEntity("Ball");
    try world.setComponent(ball, Transform, .{ .position = math.vec3(0, slab.half() + radius + 0.5, 0) });
    try world.setComponent(ball, components.RigidBody, .{ .restitution = 0 });
    try world.setComponent(ball, components.Collider, .{ .shape = .sphere, .radius = radius });
    for (0..120) |_| {
        simulation.sync(&world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(&world);
    }
    const at = world.getComponent(board, Transform).?.position[1];
    return .{ world.getComponent(ball, Transform).?.position[1] - radius - slab.half() - at, at };
}

fn holds(engine: physics.Engine, slab: Slab) !void {
    const over = try drop(engine, slab, true);
    errdefer std.debug.print("\n{s}, {s}, {d} m thick ({d} by its scale {d}): the ball is {d} m over it, and it {d} m over its place\n", .{ @tagName(engine), @tagName(slab.motion), 2 * slab.half(), 2 * slab.size, slab.scale, over[0], over[1] });
    try expect(@abs(over[0]) < 0.03);
    try expect(@abs(over[1]) < 0.03);
}

test "thin boxes: a ball lies on one of 2 cm, 8 cm, 10 cm and 1 m, that stands, is moved by the game or falls" {
    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        for ([_]components.MotionType{ .static, .kinematic, .dynamic }) |motion| {
            for (halves) |half| try holds(engine, .{ .motion = motion, .size = half });
        }
    }
}

test "thin boxes: it is the same for one that only its scale makes thin, and for a thin one that its scale makes thick" {
    for ([_]components.MotionType{ .static, .dynamic }) |motion| {
        for ([_]f32{ 0.02, 0.08, 0.1 }) |scale| try holds(.three_d, .{ .motion = motion, .size = 0.5, .scale = scale });
        for ([_]f32{ 0.5, 1.5, 10 }) |scale| try holds(.three_d, .{ .motion = motion, .size = 0.04, .scale = scale });
    }
}

test "thin boxes: only a thin one is rounded less, so what has always been a body moves as it always has" {
    // Jolt has its memory for as long as there is a world.
    const simulation = try PhysicsWorld.createWith(allocator, .three_d);
    defer simulation.destroy();
    for ([_][2]f32{ .{ 0.5, 0.05 }, .{ 0.05, 0.05 }, .{ 0.04, 0.04 }, .{ 0.01, 0.01 }, .{ 0, 0.001 } }) |pair| {
        for ([_][3]f32{ .{ pair[0], 1, 1 }, .{ 1, pair[0], 1 }, .{ 1, 1, pair[0] } }) |half| {
            const settings = try jolt_world.boxSettings(half, true);
            defer settings.asShapeSettings().release();
            try expectEqual(pair[1], settings.getConvexRadius());
            const shape = try settings.asShapeSettings().createShape();
            shape.release();
        }
    }
}

test "thin boxes: in a game of 1.0 a ball still falls through a thin one, and lies on all others" {
    for (halves) |half| {
        const over = try drop(.three_d, .{ .size = half }, false);
        errdefer std.debug.print("\n{d} m thick: the ball is {d} m over it\n", .{ 2 * half, over[0] });
        if (half < 0.05) try expect(over[0] < -5) else try expect(@abs(over[0]) < 0.03);
        // To the last bit where nothing changed.
        if (half >= 0.05) try expectEqual(over, try drop(.three_d, .{ .size = half }, true));
    }
}

test "thin boxes: switched on or off while nothing runs, a thin one comes and goes" {
    var world = World.init(allocator);
    defer world.deinit();
    const simulation = try PhysicsWorld.createWith(allocator, .three_d);
    defer simulation.destroy();
    const door = try world.createNamedEntity("Door");
    try world.setComponent(door, Transform, .{});
    try world.setComponent(door, components.RigidBody, .{ .motion = .static });
    try world.setComponent(door, components.Collider, .{ .size = math.vec3(1, 2, 0.02) });
    for ([_]bool{ true, false, true }) |solid| {
        world.thin_boxes_are_solid = solid;
        simulation.sync(&world);
        const hit = simulation.raycastFiltered(math.vec3(0, 0, -5), math.vec3(0, 0, 1), 10, .{});
        try expectEqual(solid, hit != null);
        if (hit) |one| try std.testing.expectApproxEqAbs(@as(f32, 4.98), one.distance, 1e-3);
    }
}

test "thin boxes: a tile map a centimetre deep is solid, all of it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = blocking_io.io();
    try tmp.dir.createDirPath(io, "assets");
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/thin.csv", .data = "0,0,-1\n-1,-1,0\n" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    for ([_]bool{ true, false }) |solid| {
        var world = World.init(allocator);
        defer world.deinit();
        world.thin_boxes_are_solid = solid;
        const simulation = try PhysicsWorld.createWith(allocator, .three_d);
        defer simulation.destroy();
        simulation.configure(root, layers.Matrix.init());
        const level = try world.createNamedEntity("Level");
        try world.setComponent(level, Transform, .{});
        var tilemap = components.Tilemap{ .solid = .filled, .cell_size = math.vec2(1, 1), .solid_depth = 0.01 };
        tilemap.setMap("assets/thin.csv");
        try world.setComponent(level, components.Tilemap, tilemap);
        simulation.sync(&world);
        // Two cells in the upper row, one in the lower.
        for ([_][2]f32{ .{ 0.5, -0.5 }, .{ 1.5, -0.5 }, .{ 2.5, -1.5 } }) |cell| {
            try expectEqual(solid, simulation.raycastFiltered(math.vec3(cell[0], cell[1], -5), math.vec3(0, 0, 1), 10, .{}) != null);
        }
        try expect(simulation.raycastFiltered(math.vec3(2.5, -0.5, -5), math.vec3(0, 0, 1), 10, .{}) == null);
    }
}
