//! `environment/sky_model.zig`: the tables hold what a long walk through the
//! air gives, light that bounced more than once brightens the horizon, the day
//! goes from blue through red to a night the moon lights by its phase, and a
//! small planet gets the same sky as an earth.
const std = @import("std");
const sky_model = @import("sky_model.zig");
const atmosphere = @import("atmosphere.zig");
const components = @import("../components/mod.zig");

const allocator = std.testing.allocator;
const Environment = components.Environment;
const Vec3 = [3]f32;

/// The tables of the earth's air and of a small planet's, built once.
const Fixture = struct {
    tables: *sky_model.Tables,

    fn init(planet: ?atmosphere.Planet) !Fixture {
        const tables = try allocator.create(sky_model.Tables);
        const frame = atmosphere.Frame.of(&.{ .sky = .atmosphere }, .{ 0, 2, 0 }, planet);
        tables.build(.of(&frame));
        return .{ .tables = tables };
    }

    fn deinit(self: Fixture) void {
        allocator.destroy(self.tables);
    }

    fn at(self: Fixture, environment: Environment, camera: Vec3, planet: ?atmosphere.Planet) sky_model.Sky {
        const frame = atmosphere.Frame.of(&environment, camera, planet);
        return .of(&environment, &frame, self.tables);
    }
};

fn sum(color: Vec3) f32 {
    return color[0] + color[1] + color[2];
}

test "the transmittance table answers what a long walk through the air gives" {
    const earth = try Fixture.init(null);
    defer earth.deinit();
    const air = &earth.tables.air;
    for ([_]f32{ 0, 150, 3000, 20_000 }) |height| for ([_]f32{ 1, 0.5, 0.1, 0.02 }) |cosine| {
        var depth: [3]f64 = @splat(0);
        // In doubles, two thousand steps.
        const radius = @as(f64, air.ground) + height;
        const along = radius * cosine;
        const top: f64 = air.top;
        const reach = @sqrt(along * along + (top - radius) * (top + radius)) - along;
        const steps = 2000;
        for (0..steps) |index| {
            const distance = (@as(f64, @floatFromInt(index)) + 0.5) * reach / steps;
            const there = @sqrt(radius * radius + 2 * along * distance + distance * distance) - @as(f64, air.ground);
            const medium = air.at(@floatCast(there));
            for (0..3) |channel| depth[channel] += medium.extinction[channel] * reach / steps;
        }
        const told = earth.tables.through(height, cosine);
        for (0..3) |channel| try std.testing.expectApproxEqAbs(@as(f32, @floatCast(@exp(-depth[channel]))), told[channel], 0.02);
    };
}

test "noon is blue overhead with a bright horizon, dusk is red at the sun and night is dark" {
    const earth = try Fixture.init(null);
    defer earth.deinit();
    const eye = Vec3{ 0, 2, 0 };
    const noon = earth.at(.{ .sky = .atmosphere, .time_of_day = 12 }, eye, null);
    const up = noon.radiance(.{ 0, 1, 0 });
    try std.testing.expect(up[2] > 2 * up[0]);
    const level = noon.radiance(.{ 0.995, 0.0998, 0 });
    try std.testing.expect(sum(level) > 2 * sum(up));

    const dusk = earth.at(.{ .sky = .atmosphere, .time_of_day = 18 }, eye, null);
    const toward = dusk.radiance(.{ -0.9992, 0.04, 0 });
    try std.testing.expect(toward[0] > 2 * toward[2]);
    // Overhead a dusk stays blue: the ozone's work.
    const over = dusk.radiance(.{ 0, 1, 0 });
    try std.testing.expect(over[2] > over[0]);

    // Dawn to night by the sun's height alone, never a step up on the way.
    var before: f32 = std.math.inf(f32);
    for ([_]f32{ 12, 15, 17, 18, 18.5, 19, 20 }) |hours| {
        const now = sum(earth.at(.{ .sky = .atmosphere, .time_of_day = hours, .moon_intensity = 0 }, eye, null).level());
        try std.testing.expect(now < before);
        before = now;
    }
    try std.testing.expect(before < sum(noon.level()) * 0.001);
}

test "light that bounced again makes a horizon the older sky did not have" {
    const earth = try Fixture.init(null);
    defer earth.deinit();
    const environment = Environment{ .sky = .atmosphere, .time_of_day = 12 };
    const frame = atmosphere.Frame.of(&environment, .{ 0, 2, 0 }, null);
    const single = frame.radiance(.{ 0.995, 0.0998, 0 });
    const full = earth.at(environment, .{ 0, 2, 0 }, null).radiance(.{ 0.995, 0.0998, 0 });
    try std.testing.expect(full[2] > single[2] * 1.15);
    // And less than three times: a series that ran away would show here.
    try std.testing.expect(full[2] < single[2] * 3);
}

test "the first directional light is the sun, reddens, goes out, and becomes the moon" {
    const earth = try Fixture.init(null);
    defer earth.deinit();
    const eye = Vec3{ 0, 2, 0 };
    const noon = earth.at(.{ .sky = .atmosphere, .time_of_day = 12 }, eye, null).directLight();
    try std.testing.expectApproxEqAbs(@as(f32, 1), noon.light[1], 0.02);
    const low = earth.at(.{ .sky = .atmosphere, .time_of_day = 17.8 }, eye, null).directLight();
    try std.testing.expect(low.light[0] > 2 * low.light[2]);

    const full_moon = earth.at(.{ .sky = .atmosphere, .time_of_day = 0, .moon_phase = 0.5 }, eye, null).directLight();
    try std.testing.expect(full_moon.toward[1] > 0.86);
    try std.testing.expect(sum(full_moon.light) > 0.01);
    const half_moon = earth.at(.{ .sky = .atmosphere, .time_of_day = 22, .moon_phase = 0.4 }, eye, null).directLight();
    try std.testing.expect(sum(half_moon.light) < sum(full_moon.light));
    const new_moon = earth.at(.{ .sky = .atmosphere, .time_of_day = 0, .moon_phase = 0 }, eye, null).directLight();
    try std.testing.expect(sum(new_moon.light) < 1e-4);

    // Through a whole evening nothing jumps: six seconds change the
    // light by little, and its direction only while it is dark.
    var before = earth.at(.{ .sky = .atmosphere, .time_of_day = 16 }, eye, null).directLight();
    for (1..4800) |step| {
        const hours = 16 + @as(f32, @floatFromInt(step)) / 600;
        const now = earth.at(.{ .sky = .atmosphere, .time_of_day = hours }, eye, null).directLight();
        for (0..3) |channel| try std.testing.expect(@abs(now.light[channel] - before.light[channel]) < 0.05);
        const turned = now.toward[0] * before.toward[0] + now.toward[1] * before.toward[1] + now.toward[2] * before.toward[2];
        if (turned < 0.99) try std.testing.expect(sum(now.light) + sum(before.light) < 0.002);
        before = now;
    }
}

test "a planet of 240 metres has the sky of an earth, and space over it is black" {
    const planet = atmosphere.Planet{ .center = .{ 0, 0, 0 }, .radius = 240 };
    const small = try Fixture.init(planet);
    defer small.deinit();
    const environment = Environment{ .sky = .atmosphere, .time_of_day = 12 };
    const ground = small.at(environment, .{ 0, 240.5, 0 }, planet);
    const up = ground.radiance(.{ 0, 1, 0 });
    try std.testing.expect(up[2] > 2 * up[0] and up[2] > 0.1);
    const space = small.at(environment, .{ 0, 900, 0 }, planet);
    try std.testing.expectEqual(@as(f32, 0), sum(space.radiance(.{ 0, 1, 0 })));
    // Down through the lit air.
    try std.testing.expect(sum(space.radiance(.{ 0, -1, 0 })) > 0.1);
}

test "numbers that are none, a sky without air and a camera in the ground stay finite" {
    const nan = std.math.nan(f32);
    const tables = try allocator.create(sky_model.Tables);
    defer allocator.destroy(tables);
    for ([_]Environment{
        .{ .sky = .atmosphere, .atmosphere_density = 0 },
        .{ .sky = .atmosphere, .atmosphere_density = 100, .atmosphere_height = 1 },
        .{ .sky = .atmosphere, .time_of_day = nan, .moon_phase = nan, .moon_intensity = nan, .sun_tilt = nan, .atmosphere_density = nan, .atmosphere_height = nan },
    }) |environment| {
        for ([_]Vec3{ .{ 0, 2, 0 }, .{ 0, -500, 0 }, .{ 0, 5e6, 0 }, .{ 0, -atmosphere.earth_ground_radius, 0 } }) |camera| {
            const frame = atmosphere.Frame.of(&environment, camera, null);
            tables.build(.of(&frame));
            const sky = sky_model.Sky.of(&environment, &frame, tables);
            for ([_]Vec3{ sky.level(), sky.directLight().light, sky.radiance(.{ 0, -1, 0 }) }) |color| {
                for (color) |value| try std.testing.expect(std.math.isFinite(value) and value >= 0);
            }
        }
    }
}
