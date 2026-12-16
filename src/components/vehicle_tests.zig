//! Tests for the `Vehicle` component's data, metadata and its driver (the
//! behaviour-phase `tick` that writes the pedals from the input map). How the
//! car DRIVES is `src/physics/vehicle_tests.zig`, in both engines.
const std = @import("std");
const components = @import("mod.zig");
const support = @import("behaviour_test_support.zig");
const math = @import("../math/vec.zig");
const null_entity = @import("../ecs/sparse_set.zig").null_entity;

test "Vehicle defaults are a rear-drive car driven from the standard actions" {
    const car = components.Vehicle{};
    try std.testing.expectEqualStrings("Vertical", car.getThrottleAction());
    try std.testing.expectEqualStrings("Horizontal", car.getSteerAction());
    try std.testing.expectEqualStrings("", car.getBrakeAction());
    try std.testing.expectEqualStrings("jump", car.getHandbrakeAction());
    try std.testing.expectEqual(components.VehicleDrive.rear, car.drive);
    for (car.wheelEntities()) |wheel| try std.testing.expectEqual(null_entity, wheel);
    try std.testing.expect(car.front_axle < 0 and car.rear_axle > 0);
}

test "Vehicle metadata describes every authored field and none of the gauges" {
    try std.testing.expectEqualStrings("Vehicle", components.vehicle_meta.name);
    try std.testing.expectEqual(@as(usize, 33), components.vehicle_meta.fields.len);
    for ([_][]const u8{ "speed", "rpm", "gear", "wheels_down" }) |runtime| {
        try std.testing.expect(components.vehicle_meta.field(runtime) == null);
    }
    for (components.vehicle_meta.fields) |field| try std.testing.expect(field.tooltip.len > 0);
}

test "the behaviour phase writes the pedals from the input map" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const car = try fixture.spawnAt("Car", math.vec3(0, 1, 0));
    try fixture.world.setComponent(car, components.Vehicle, .{ .brake = 0.3 });
    fixture.actions.hold("Vertical", 1);
    fixture.actions.hold("Horizontal", -0.5);
    fixture.actions.press("jump");
    fixture.run(1);
    const driven = fixture.world.getComponent(car, components.Vehicle).?.*;
    try std.testing.expectEqual(@as(f32, 1), driven.throttle);
    try std.testing.expectEqual(@as(f32, -0.5), driven.steering);
    try std.testing.expectEqual(@as(f32, 1), driven.handbrake);
    // No brake action: the brake is the game's, and stays where it was set.
    try std.testing.expectEqual(@as(f32, 0.3), driven.brake);

    fixture.actions.release();
    fixture.run(1);
    try std.testing.expectEqual(@as(f32, 0), fixture.world.getComponent(car, components.Vehicle).?.throttle);
}

test "an empty action leaves its pedal to a script" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const car = try fixture.spawnAt("Car", math.vec3(0, 1, 0));
    var scripted = components.Vehicle{ .throttle = 0.75 };
    scripted.throttle_action_len = 0;
    try fixture.world.setComponent(car, components.Vehicle, scripted);
    fixture.actions.hold("Vertical", -1);
    fixture.run(3);
    try std.testing.expectEqual(@as(f32, 0.75), fixture.world.getComponent(car, components.Vehicle).?.throttle);
}

const vehicle_mod = @import("vehicle.zig");
const Vehicle = vehicle_mod.Vehicle;
const Row = vehicle_mod.WheelRow;

fn rowsOf(base: Vehicle, rows: []const Row) Vehicle {
    var out = base;
    for (rows, 0..) |row, index| out.wheels[index] = row;
    out.wheel_count = @intCast(rows.len);
    return out;
}

test "the plan of a car with no rows is the four wheels it always had" {
    for ([_]vehicle_mod.Drive{ .front, .rear, .all }, [_][2]bool{ .{ true, false }, .{ false, true }, .{ true, true } }) |drive, driven| {
        const car = Vehicle{ .drive = drive, .wheel_front_left = 11, .wheel_rear_right = 14 };
        const plan = car.plan();
        try std.testing.expectEqual(@as(usize, 4), plan.wheels().len);
        try std.testing.expectEqual([3]f32{ -car.half_track, car.wheel_height, car.front_axle }, plan.wheels()[0].position);
        try std.testing.expectEqual([3]f32{ car.half_track, car.wheel_height, car.rear_axle }, plan.wheels()[3].position);
        try std.testing.expectEqual([2]f32{ 1, 0 }, [2]f32{ plan.wheels()[1].steer, plan.wheels()[2].steer });
        try std.testing.expectEqual(@as(u32, 11), plan.wheels()[0].entity);
        try std.testing.expectEqual(@as(u32, 14), plan.wheels()[3].entity);
        try std.testing.expectEqual(@as(usize, 2), plan.axles().len);
        for (plan.axles(), driven, [_]bool{ false, true }) |axle, turns, held| {
            try std.testing.expectEqual(turns, plan.drives(axle));
            try std.testing.expectEqual(held, plan.holds(axle));
        }
    }
}

test "rows pair into axles by where they are, in their own order" {
    const car = rowsOf(.{ .wheel_radius = 0.5 }, &.{
        .{ .position = .{ 0, 0, -2, 0 }, .steer = 1, .radius = 0.3 },
        .{ .position = .{ 0.7, 0, 1, 0 }, .driven = true },
        .{ .position = .{ -0.7, 0, 1, 0 } },
        // A twin on the same axle's left has an axle to itself: one side of a
        // differential is one wheel.
        .{ .position = .{ -0.9, 0, 1, 0 } },
    });
    const plan = car.plan();
    try std.testing.expect(!plan.rows_ignored);
    try std.testing.expectEqual(@as(usize, 3), plan.axles().len);
    try std.testing.expectEqual(vehicle_mod.Axle{ .left = 0 }, plan.axles()[0]);
    try std.testing.expectEqual(vehicle_mod.Axle{ .left = 2, .right = 1 }, plan.axles()[1]);
    try std.testing.expectEqual(vehicle_mod.Axle{ .left = 3 }, plan.axles()[2]);
    try std.testing.expectEqual(@as(u8, 1), plan.drivenAxles());
    try std.testing.expectEqual(@as(f32, 0.3), plan.wheels()[0].radius);
    try std.testing.expectEqual(@as(f32, 0.5), plan.wheels()[1].radius);
}

test "one row, and tracks with nothing on one side, are the layout's own wheels, said" {
    const one = rowsOf(.{}, &.{.{}}).plan();
    try std.testing.expect(one.rows_ignored);
    try std.testing.expectEqual(@as(usize, 4), one.wheels().len);
    const lopsided = rowsOf(.{ .layout = .tracked }, &.{ .{ .position = .{ 1, 0, -1, 0 } }, .{ .position = .{ 1, 0, 1, 0 } } }).plan();
    try std.testing.expect(lopsided.rows_ignored);
    try std.testing.expectEqual(@as(usize, 8), lopsided.wheels().len);
}

test "a motorcycle is two wheels in line and tracks are four a side, all driven" {
    const bike = (Vehicle{ .layout = .motorcycle, .wheel_front_left = 5, .wheel_rear_left = 6 }).plan();
    try std.testing.expectEqual(@as(usize, 2), bike.wheels().len);
    for (bike.wheels(), [_]u32{ 5, 6 }) |wheel, entity| {
        try std.testing.expectEqual(@as(f32, 0), wheel.position[0]);
        try std.testing.expectEqual(entity, wheel.entity);
    }
    try std.testing.expectEqual(@as(usize, 2), bike.axles().len);

    const tank = Vehicle{ .layout = .tracked, .wheel_front_left = 1, .wheel_front_right = 2, .wheel_rear_left = 3, .wheel_rear_right = 4 };
    const tracks = tank.plan();
    try std.testing.expectEqual(@as(usize, 8), tracks.wheels().len);
    try std.testing.expectEqual(@as(u8, 4), tracks.drivenAxles());
    try std.testing.expectEqual([4]u32{ 1, 2, 3, 4 }, [4]u32{ tracks.wheels()[0].entity, tracks.wheels()[1].entity, tracks.wheels()[6].entity, tracks.wheels()[7].entity });
    try std.testing.expectEqual(tank.rear_axle, tracks.wheels()[7].position[2]);
}
