//! `Vehicle` layouts (docs/PHYSICS.md → "Vehicles"): the wheels are the
//! person's (a car with 2 to 8 of them), a motorcycle that leans and stays up,
//! and tracks that turn on the spot — and the four-wheeled car every scene
//! already has, pinned to the floats it drove to before there were layouts.
const std = @import("std");
const physics = @import("physics.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;

const PhysicsWorld = physics.PhysicsWorld;
const RigidBody = components.RigidBody;
const Collider = components.Collider;
const Vehicle = components.Vehicle;
const allocator = std.testing.allocator;

fn run(simulation: *PhysicsWorld, world: *World, frames: usize) void {
    for (0..frames) |_| {
        simulation.sync(world);
        simulation.step(physics.fixed_dt);
        simulation.writeBack(world);
    }
}

fn addGround(world: *World) !void {
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, Transform, .{});
    try world.setComponent(ground, RigidBody, .{ .motion = .static, .friction = 1 });
    try world.setComponent(ground, Collider, .{ .shape = .plane });
}

// ─── The car every scene already has ────────────────────────────────────────

/// What the classic car (no `wheels` rows) hashed to on 6c7dca1a, the last
/// commit before layouts: three drives (front, rear, all), a steer, a brake,
/// a handbrake and a reverse, every position, rotation and gauge.
const classic_three_d: u64 = 0x539bd96b7a8a62e8;
const classic_two_d: u64 = 0xb07a7eb8bc680c6f;

fn classicHash(engine: physics.Engine) !u64 {
    var hasher = std.hash.Wyhash.init(0);
    for ([_]components.VehicleDrive{ .front, .rear, .all }) |drive| {
        var world = World.init(allocator);
        defer world.deinit();
        try addGround(&world);
        const chassis = try world.createNamedEntity("Car");
        try world.setComponent(chassis, Transform, .{ .position = math.vec3(0, 1, 0) });
        try world.setComponent(chassis, RigidBody, .{ .mass = 1200 });
        try world.setComponent(chassis, Collider, .{ .shape = .box, .size = math.vec3(0.9, 0.3, 2.0), .offset = math.vec3(0, 0.1, 0) });
        const wheel = try world.createNamedEntity("Wheel");
        try world.setComponent(wheel, Transform, .{});
        try world.setComponent(chassis, Vehicle, .{ .drive = drive, .wheel_height = -0.05, .wheel_rear_right = wheel });
        const simulation = try PhysicsWorld.createWith(allocator, engine);
        defer simulation.destroy();
        const script = [_]struct { throttle: f32 = 0, steering: f32 = 0, brake: f32 = 0, handbrake: f32 = 0 }{
            .{}, .{ .throttle = 1 }, .{ .throttle = 0.7, .steering = 0.4 }, .{ .brake = 0.5 }, .{ .throttle = 1, .steering = -0.6 }, .{ .handbrake = 1 }, .{ .throttle = -1 },
        };
        for (script) |input| {
            const car = world.getComponentMut(chassis, Vehicle).?;
            car.throttle = input.throttle;
            car.steering = input.steering;
            car.brake = input.brake;
            car.handbrake = input.handbrake;
            run(simulation, &world, 60);
            for ([_]u32{ chassis, wheel }) |entity| {
                const transform = world.getComponent(entity, Transform).?;
                const position: [4]f32 = transform.position;
                const rotation: [4]f32 = transform.rotation;
                for (position[0..3]) |lane| hasher.update(std.mem.asBytes(&@as(u32, @bitCast(lane))));
                for (rotation) |lane| hasher.update(std.mem.asBytes(&@as(u32, @bitCast(lane))));
            }
            const gauges = world.getComponent(chassis, Vehicle).?;
            hasher.update(std.mem.asBytes(&@as(u32, @bitCast(gauges.speed))));
            hasher.update(std.mem.asBytes(&@as(u32, @bitCast(gauges.rpm))));
            hasher.update(std.mem.asBytes(&gauges.gear));
            hasher.update(std.mem.asBytes(&gauges.wheels_down));
        }
    }
    return hasher.final();
}

test "a four-wheeled car with no rows drives to the floats it did before layouts (3D)" {
    const got = try classicHash(.three_d);
    if (got != classic_three_d) std.debug.print("classic car, 3D: hash 0x{x} (pinned 0x{x})\n", .{ got, classic_three_d });
    try std.testing.expectEqual(classic_three_d, got);
}

test "a four-wheeled car with no rows drives to the floats it did before layouts (2D)" {
    const got = try classicHash(.two_d);
    if (got != classic_two_d) std.debug.print("classic car, 2D: hash 0x{x} (pinned 0x{x})\n", .{ got, classic_two_d });
    try std.testing.expectEqual(classic_two_d, got);
}

// ─── The wheels are the person's ────────────────────────────────────────────

const Row = components.vehicle_mod.WheelRow;

const Pedals = struct { throttle: f32 = 0, steering: f32 = 0, brake: f32 = 0, handbrake: f32 = 0 };

/// A vehicle on flat ground.
const Scene = struct {
    world: World,
    simulation: *PhysicsWorld,
    id: u32,

    const Chassis = struct {
        mass: f32 = 1200,
        half: math.Vec = math.vec3(0.9, 0.3, 2.0),
        offset: math.Vec = math.vec3(0, 0.1, 0),
        height: f32 = 1,
        engine: physics.Engine = .three_d,
    };

    fn init(self: *Scene, chassis: Chassis, vehicle: Vehicle) !void {
        self.world = World.init(allocator);
        errdefer self.world.deinit();
        try addGround(&self.world);
        self.id = try self.world.createNamedEntity("Vehicle");
        try self.world.setComponent(self.id, Transform, .{ .position = math.vec3(0, chassis.height, 0) });
        try self.world.setComponent(self.id, RigidBody, .{ .mass = chassis.mass });
        try self.world.setComponent(self.id, Collider, .{ .shape = .box, .size = chassis.half, .offset = chassis.offset });
        try self.world.setComponent(self.id, Vehicle, vehicle);
        self.simulation = try PhysicsWorld.createWith(allocator, chassis.engine);
    }

    fn deinit(self: *Scene) void {
        self.simulation.destroy();
        self.world.deinit();
    }

    fn hold(self: *Scene, pedals: Pedals, frames: usize) void {
        const it = self.car();
        it.throttle = pedals.throttle;
        it.steering = pedals.steering;
        it.brake = pedals.brake;
        it.handbrake = pedals.handbrake;
        run(self.simulation, &self.world, frames);
    }

    fn car(self: *Scene) *Vehicle {
        return self.world.getComponentMut(self.id, Vehicle).?;
    }

    fn at(self: *Scene) math.Vec {
        return self.world.getComponent(self.id, Transform).?.position;
    }

    fn along(self: *Scene, direction: math.Vec) math.Vec {
        return math.rotate(self.world.getComponent(self.id, Transform).?.rotation, direction);
    }

    /// How far the vehicle's up axis is from straight up, degrees.
    fn tilt(self: *Scene) f32 {
        return std.math.radiansToDegrees(std.math.acos(std.math.clamp(self.along(math.vec3(0, 1, 0))[1], -1, 1)));
    }

    /// Degrees to the right of −Z its nose points.
    fn heading(self: *Scene) f32 {
        const nose = self.along(math.vec3(0, 0, -1));
        return std.math.radiansToDegrees(std.math.atan2(nose[0], -nose[2]));
    }
};

fn withRows(base: Vehicle, rows: []const Row) Vehicle {
    var out = base;
    for (rows, 0..) |row, index| out.wheels[index] = row;
    out.wheel_count = @intCast(rows.len);
    return out;
}

/// Three axles, 1.6 m apart.
const truck_rows = [_]Row{
    .{ .position = math.vec3(-0.8, -0.05, -1.6), .steer = 1 },
    .{ .position = math.vec3(0.8, -0.05, -1.6), .steer = 1 },
    .{ .position = math.vec3(-0.8, -0.05, 0), .driven = true },
    .{ .position = math.vec3(0.8, -0.05, 0), .driven = true },
    .{ .position = math.vec3(-0.8, -0.05, 1.6), .driven = true, .handbrake = true },
    .{ .position = math.vec3(0.8, -0.05, 1.6), .driven = true, .handbrake = true },
};

test "a car's own rows are its wheels: six of them carry it, drive it and steer it" {
    var scene: Scene = undefined;
    try scene.init(.{}, withRows(.{}, &truck_rows));
    defer scene.deinit();
    scene.hold(.{}, 180);
    try std.testing.expectEqual(@as(u32, 6), scene.car().wheels_down);
    try std.testing.expect(scene.tilt() < 1);
    scene.hold(.{ .throttle = 1 }, 180);
    try std.testing.expect(scene.at()[2] < -5);
    try std.testing.expect(scene.car().speed > 5);
    try std.testing.expect(scene.car().gear >= 1 and scene.car().rpm > 500);
    scene.hold(.{ .throttle = 0.3, .steering = 1 }, 60);
    try std.testing.expect(scene.heading() > 8);
}

test "a three-wheeler stands and steers on one front wheel, and a row's entity and radius are its own" {
    var scene: Scene = undefined;
    try scene.init(.{}, .{});
    defer scene.deinit();
    const drawn = try scene.world.createNamedEntity("Front");
    try scene.world.setComponent(drawn, Transform, .{});
    scene.car().* = withRows(.{}, &.{
        .{ .position = math.vec3(0, -0.05, -1.5), .steer = 1, .radius = 0.3, .entity = drawn },
        .{ .position = math.vec3(-0.8, -0.05, 1.3), .driven = true },
        .{ .position = math.vec3(0.8, -0.05, 1.3), .driven = true },
    });
    scene.hold(.{}, 240);
    try std.testing.expectEqual(@as(u32, 3), scene.car().wheels_down);
    const wheel = scene.world.getComponent(drawn, Transform).?.position;
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), wheel[1], 0.02);
    try std.testing.expect(wheel[2] < -1.3);
    // Into first, then round to the right.
    scene.hold(.{ .throttle = 0.4 }, 120);
    scene.hold(.{ .throttle = 0.2, .steering = 0.5 }, 60);
    try std.testing.expect(scene.heading() > 10);
}

test "a rear wheel that steers the other way tightens the turn" {
    var headings: [2]f32 = undefined;
    for ([_]f32{ 0, -0.5 }, &headings) |rear, *heading| {
        var scene: Scene = undefined;
        try scene.init(.{}, withRows(.{}, &.{
            .{ .position = math.vec3(-0.8, -0.05, -1.3), .steer = 1, .driven = true },
            .{ .position = math.vec3(0.8, -0.05, -1.3), .steer = 1, .driven = true },
            .{ .position = math.vec3(-0.8, -0.05, 1.3), .steer = rear },
            .{ .position = math.vec3(0.8, -0.05, 1.3), .steer = rear },
        }));
        defer scene.deinit();
        scene.hold(.{}, 120);
        scene.hold(.{ .throttle = 0.4 }, 90);
        scene.hold(.{ .throttle = 0.1, .steering = 0.5 }, 45);
        heading.* = scene.heading();
    }
    try std.testing.expect(headings[0] > 5);
    try std.testing.expect(headings[1] > headings[0] * 1.2);
}

test "a wheel added while it runs is built at the next step" {
    var scene: Scene = undefined;
    try scene.init(.{}, withRows(.{}, truck_rows[0..4]));
    defer scene.deinit();
    scene.hold(.{}, 30);
    try std.testing.expect(scene.car().wheels_down <= 4);
    scene.car().* = withRows(scene.car().*, &truck_rows);
    scene.hold(.{}, 180);
    try std.testing.expectEqual(@as(u32, 6), scene.car().wheels_down);
}

test "an engine that revs no higher than 4000 changes up like any other" {
    var scene: Scene = undefined;
    try scene.init(.{}, .{ .max_rpm = 3500 });
    defer scene.deinit();
    scene.hold(.{}, 120);
    scene.hold(.{ .throttle = 1 }, 300);
    try std.testing.expect(scene.car().gear >= 2);
}

// ─── Motorcycle ─────────────────────────────────────────────────────────────

/// The recipe in docs/PHYSICS.md → "Motorcycle".
const bike = Vehicle{
    .layout = .motorcycle,
    .wheel_radius = 0.31,
    .wheel_width = 0.05,
    .front_axle = -0.75,
    .rear_axle = 0.75,
    .wheel_height = -0.1,
    .engine_torque = 150,
    .max_rpm = 10000,
    .brake_torque = 300,
    .handbrake_torque = 300,
    .max_steer_deg = 30,
};
const bike_chassis = Scene.Chassis{ .mass = 240, .half = math.vec3(0.2, 0.3, 0.4), .offset = math.vec3(0, 0.1, 0), .height = 0.8 };

test "a motorcycle stands up by itself, and the same two wheels on a car fall over (the control)" {
    for ([_]components.vehicle_mod.Layout{ .motorcycle, .car }) |layout| {
        var scene: Scene = undefined;
        var vehicle = withRows(bike, &.{
            .{ .position = math.vec3(0, -0.1, -0.75), .steer = 1 },
            .{ .position = math.vec3(0, -0.1, 0.75), .driven = true, .handbrake = true },
        });
        vehicle.layout = layout;
        try scene.init(bike_chassis, vehicle);
        defer scene.deinit();
        // Not quite upright to begin with, as nothing ever is.
        scene.world.getComponentMut(scene.id, Transform).?.rotation = math.quatFromAxisAngle(math.vec3(0, 0, 1), 0.05);
        scene.hold(.{}, 600);
        if (layout == .motorcycle) {
            try std.testing.expect(scene.tilt() < 2);
            try std.testing.expectEqual(@as(u32, 2), scene.car().wheels_down);
        } else try std.testing.expect(scene.tilt() > 45);
    }
}

test "a motorcycle rides off, leans into a turn and comes back up" {
    var scene: Scene = undefined;
    try scene.init(bike_chassis, bike);
    defer scene.deinit();
    scene.hold(.{}, 120);
    scene.hold(.{ .throttle = 0.6 }, 180);
    try std.testing.expect(scene.car().speed > 6);
    try std.testing.expect(scene.tilt() < 3);
    scene.hold(.{ .throttle = 0.2, .steering = 0.3 }, 60);
    // Right is +X from here: the top of the bike goes that way, and so does it.
    const right = math.cross3(scene.along(math.vec3(0, 0, -1)), math.vec3(0, 1, 0));
    try std.testing.expect(math.dot3(scene.along(math.vec3(0, 1, 0)), right)[0] > 0.15);
    try std.testing.expect(scene.heading() > 10);
    scene.hold(.{ .throttle = 0.2 }, 120);
    try std.testing.expect(scene.tilt() < 4);
    try std.testing.expectEqual(@as(u32, 2), scene.car().wheels_down);
}

test "max_lean_deg is how far a motorcycle goes over" {
    var tilts: [2]f32 = undefined;
    for ([_]f32{ 45, 8 }, &tilts) |most, *tilt| {
        var scene: Scene = undefined;
        var vehicle = bike;
        vehicle.max_lean_deg = most;
        try scene.init(bike_chassis, vehicle);
        defer scene.deinit();
        scene.hold(.{}, 120);
        scene.hold(.{ .throttle = 0.6 }, 180);
        scene.hold(.{ .throttle = 0.2, .steering = 0.5 }, 180);
        tilt.* = scene.tilt();
    }
    try std.testing.expect(tilts[0] > 15);
    try std.testing.expect(tilts[1] < 12);
}

test "a motorcycle flat out, thrown from side to side, stays on its wheels" {
    var scene: Scene = undefined;
    try scene.init(bike_chassis, bike);
    defer scene.deinit();
    scene.hold(.{}, 120);
    scene.hold(.{ .throttle = 1 }, 300);
    for (0..6) |turn| {
        scene.hold(.{ .throttle = 1, .steering = if (turn % 2 == 0) 1 else -1 }, 60);
        try std.testing.expect(scene.tilt() < 50);
        try std.testing.expect(@abs(scene.at()[1] - 0.7) < 0.2);
    }
    scene.hold(.{ .throttle = 0.2 }, 180);
    try std.testing.expect(scene.tilt() < 4);
}

test "a motorcycle brakes to a stop and is still up" {
    var scene: Scene = undefined;
    try scene.init(bike_chassis, bike);
    defer scene.deinit();
    scene.hold(.{}, 120);
    scene.hold(.{ .throttle = 0.6 }, 180);
    scene.hold(.{ .brake = 0.6 }, 240);
    try std.testing.expect(@abs(scene.car().speed) < 0.2);
    try std.testing.expect(scene.tilt() < 3);
}

// ─── Tracked ────────────────────────────────────────────────────────────────

/// The recipe in docs/PHYSICS.md → "Tracked".
const tank = Vehicle{ .layout = .tracked, .engine_torque = 500, .max_rpm = 4000, .brake_torque = 3000, .wheel_height = -0.05, .half_track = 1.1, .front_axle = -1.6, .rear_axle = 1.6 };
const tank_chassis = Scene.Chassis{ .mass = 4000, .half = math.vec3(0.9, 0.3, 2.0) };

test "a tracked vehicle turns on the spot, both ways, and a car asked the same does not (the control)" {
    for ([_]struct { layout: components.vehicle_mod.Layout, steering: f32 }{
        .{ .layout = .tracked, .steering = 1 },
        .{ .layout = .tracked, .steering = -1 },
        .{ .layout = .car, .steering = 1 },
    }) |case| {
        var scene: Scene = undefined;
        var vehicle = tank;
        vehicle.layout = case.layout;
        try scene.init(tank_chassis, vehicle);
        defer scene.deinit();
        scene.hold(.{}, 120);
        const from = scene.at();
        // A second and a half: about 50 degrees round.
        scene.hold(.{ .steering = case.steering }, 90);
        const moved = math.length3(scene.at() - from)[0];
        if (case.layout == .tracked) {
            try std.testing.expect(scene.heading() * case.steering > 20);
            try std.testing.expect(moved < 0.5);
            try std.testing.expectEqual(@as(u32, 8), scene.car().wheels_down);
        } else try std.testing.expect(@abs(scene.heading()) < 1);
    }
}

test "tracks drive it forward, steer it on the move, stop it, and back it up after braking" {
    var scene: Scene = undefined;
    try scene.init(tank_chassis, tank);
    defer scene.deinit();
    scene.hold(.{}, 120);
    scene.hold(.{ .throttle = 1 }, 240);
    try std.testing.expect(scene.at()[2] < -5);
    try std.testing.expect(@abs(scene.heading()) < 2);
    try std.testing.expect(scene.car().speed > 3);
    try std.testing.expect(scene.car().gear >= 1 and scene.car().rpm > 400);
    scene.hold(.{ .throttle = 1, .steering = 1 }, 60);
    try std.testing.expect(scene.heading() > 5);
    // The handbrake is the brake: a track has one.
    scene.hold(.{ .handbrake = 1 }, 240);
    try std.testing.expect(@abs(scene.car().speed) < 0.2);
    scene.hold(.{ .throttle = 1 }, 120);
    scene.hold(.{ .throttle = -1 }, 5);
    // Still rolling forward: braking, not yet in reverse.
    try std.testing.expect(scene.car().speed > 0);
    scene.hold(.{ .throttle = -1 }, 240);
    try std.testing.expect(scene.car().speed < -1);
    try std.testing.expect(scene.car().gear == -1);
}

test "tracks with every wheel on one side are the layout's own eight" {
    var scene: Scene = undefined;
    try scene.init(tank_chassis, withRows(tank, &.{
        .{ .position = math.vec3(-1.1, 0, -1) },
        .{ .position = math.vec3(-1.1, 0, 1) },
    }));
    defer scene.deinit();
    scene.hold(.{}, 180);
    try std.testing.expectEqual(@as(u32, 8), scene.car().wheels_down);
}

// ─── In 2D ──────────────────────────────────────────────────────────────────

test "in 2D every axle is a wheel, whatever the layout, and each drives towards +X" {
    const Case = struct { vehicle: Vehicle, chassis: Scene.Chassis, down: u32 };
    for ([_]Case{
        .{ .vehicle = withRows(.{}, &truck_rows), .chassis = .{}, .down = 3 },
        .{ .vehicle = bike, .chassis = bike_chassis, .down = 2 },
        .{ .vehicle = tank, .chassis = tank_chassis, .down = 4 },
    }) |case| {
        var scene: Scene = undefined;
        var chassis = case.chassis;
        // The side view: the length is across the screen.
        chassis.half = math.vec3(chassis.half[2], chassis.half[1], 0.5);
        chassis.engine = .two_d;
        try scene.init(chassis, case.vehicle);
        defer scene.deinit();
        scene.hold(.{}, 180);
        try std.testing.expectEqual(case.down, scene.car().wheels_down);
        scene.hold(.{ .steering = 1 }, 60);
        try std.testing.expect(@abs(scene.at()[0]) < 0.2);
        scene.hold(.{ .throttle = 0.5 }, 120);
        try std.testing.expect(scene.at()[0] > 1.5);
        try std.testing.expect(scene.car().speed > 1 and scene.car().gear == 1);
    }
}

// ─── Saved and put back ─────────────────────────────────────────────────────

test "a saved simulation remembers the way each driver was going, and in 2D where the wheels were" {
    for ([_]physics.Engine{ .three_d, .two_d }) |engine| {
        var scene: Scene = undefined;
        var vehicle = withRows(.{}, &truck_rows);
        vehicle.max_steer_deg = 20;
        try scene.init(.{ .engine = engine, .half = if (engine == .two_d) math.vec3(2, 0.3, 0.5) else math.vec3(0.9, 0.3, 2.0) }, vehicle);
        defer scene.deinit();
        scene.hold(.{}, 120);
        scene.hold(.{ .throttle = 1 }, 90);
        const saved = try scene.simulation.saveState(allocator);
        defer allocator.free(saved);
        // Asked to go back while it rolls forward: it brakes first.
        scene.hold(.{ .throttle = -1 }, 20);
        const first = scene.at();
        // Far enough on to be going backwards for good.
        scene.hold(.{ .throttle = -1 }, 400);
        try std.testing.expect(scene.car().speed < -1);
        try scene.simulation.restoreState(saved);
        scene.hold(.{ .throttle = -1 }, 20);
        const again = scene.at();
        // 3D comes back to the bit; 2D without its solver's warm start.
        const within: f32 = if (engine == .three_d) 0 else 0.02;
        inline for (0..3) |axis| try std.testing.expectApproxEqAbs(first[axis], again[axis], within);
    }
}
