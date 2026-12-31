//! A shelf has places the probes don't stand in: its boards are closer to each other than they are. Each compartment has the light of
//! the room before it all the same, and none stands out (docs/RENDERING.md → "What a surface asks").
const std = @import("std");
const headless = @import("headless.zig");
const support = @import("trace_test_support.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");
const zm = @import("zmath");
const Transform = @import("../math/transform.zig").Transform;
const Live = @import("light_follow_tests.zig").Live;
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const Quality = components.EnvironmentBouncedLight;
const width = 480;
const height = 270;

/// Compartments of a shelf, and how high each is.
const compartments = 5;
const board_every = 0.35;

/// A room of 5 by 6.5 metres with a window, and in each corner a shelf as people build them: 1.2 metres wide, 2 high and 28 centimetres
/// deep, with 35 centimetres from board to board. Two stand on the window's side and two across from it; one of each has a back.
const Room = struct {
    live: *Live,
    sky: @import("../ecs/sparse_set.zig").Entity,
    /// How the whole room is turned from how its measures are given.
    turned: math.Quat = math.qidentity,

    const Shelf = struct { x: f32, wall: f32, backed: bool, seen_from: [3]f32 };
    const shelves = [_]Shelf{
        .{ .x = -1.6, .wall = 2.5, .backed = false, .seen_from = .{ -1.2, 1.5, -0.1 } },
        .{ .x = 1.6, .wall = 2.5, .backed = true, .seen_from = .{ 1.2, 1.5, -0.1 } },
        .{ .x = -1.2, .wall = -4, .backed = false, .seen_from = .{ -0.9, 1.5, -1.5 } },
        .{ .x = 1.2, .wall = -4, .backed = true, .seen_from = .{ 0.9, 1.5, -1.5 } },
    };

    fn init(by_day: bool) !Room {
        const live = try Live.init();
        errdefer live.deinit();
        const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 };
        const wood: components.MaterialComponent = .{ .base_color = .{ 0.55, 0.42, 0.3, 1 }, .roughness = 0.95 };
        _ = try live.build(.{ -2.7, -0.3, -4.2 }, .{ 2.7, 0, 2.7 }, .{ .base_color = .{ 0.5, 0.42, 0.34, 1 }, .roughness = 0.95 });
        for ([_][2][3]f32{
            .{ .{ -2.7, 2.6, -4.2 }, .{ 2.7, 2.9, 2.7 } }, .{ .{ -2.7, 0, -4.2 }, .{ -2.5, 2.6, 2.7 } },
            .{ .{ 2.5, 0, -4.2 }, .{ 2.7, 2.6, 2.7 } },    .{ .{ -2.5, 0, -4.2 }, .{ 2.5, 2.6, -4 } },
            .{ .{ -2.5, 0, 2.5 }, .{ -0.6, 2.6, 2.7 } },   .{ .{ 0.6, 0, 2.5 }, .{ 2.5, 2.6, 2.7 } },
            .{ .{ -0.6, 0, 2.5 }, .{ 0.6, 0.9, 2.7 } },    .{ .{ -0.6, 2.1, 2.5 }, .{ 0.6, 2.6, 2.7 } },
        }) |box| _ = try live.build(box[0], box[1], plaster);
        for (shelves) |shelf| {
            const near = if (shelf.wall > 0) shelf.wall - 0.29 else shelf.wall + 0.01;
            for (0..compartments + 1) |board| {
                const up = 0.1 + board_every * @as(f32, @floatFromInt(board));
                _ = try live.build(.{ shelf.x - 0.6, up - 0.0125, near }, .{ shelf.x + 0.6, up + 0.0125, near + 0.28 }, wood);
            }
            for ([_]f32{ -0.6, 0.6 }) |side| _ = try live.build(.{ shelf.x + side - 0.0125, 0, near }, .{ shelf.x + side + 0.0125, 2, near + 0.28 }, wood);
            const back = if (shelf.wall > 0) shelf.wall - 0.01 else shelf.wall + 0.002;
            if (shelf.backed) _ = try live.build(.{ shelf.x - 0.6, 0, back }, .{ shelf.x + 0.6, 2, back + 0.008 }, wood);
        }
        const sun = try live.world.createEntity();
        try live.world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-40)));
        try live.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.78, 1 }, .intensity = if (by_day) 20 else 0, .shadow_distance = 40 });
        if (by_day) {
            _ = try live.build(.{ -30, -0.5, -30 }, .{ 30, -0.3, 30 }, .{ .base_color = .{ 0.3, 0.45, 0.2, 1 }, .roughness = 0.95 });
        } else {
            _ = try live.build(.{ 0, 2.58, -1.1 }, .{ 0.6, 2.6, -0.5 }, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95, .emissive = .{ 1, 0.9, 0.75, 1 }, .emissive_strength = 10 });
        }
        const eye = try live.world.createEntity();
        try live.world.setComponent(eye, Transform, Transform.ident);
        try live.world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try live.world.setComponent(eye, components.PostProcess, .{ .exposure = 1.1, .fxaa = true });
        const sky = try live.world.createEntity();
        try live.world.setComponent(sky, components.Environment, if (by_day)
            .{ .sky = .gradient, .zenith_color = .{ 0.55, 0.85, 1.7, 1 }, .horizon_color = .{ 1.5, 1.7, 2, 1 }, .ground_color = .{ 0.45, 0.42, 0.36, 1 } }
        else
            .{ .sky = .gradient, .zenith_color = .{ 0, 0, 0, 1 }, .horizon_color = .{ 0, 0, 0, 1 }, .ground_color = .{ 0, 0, 0, 1 } });
        const device = try headless.sharedDevice();
        live.target.deinit();
        live.target = try .create(device.device, width, height);
        return .{ .live = live, .sky = sky };
    }

    fn setQuality(self: Room, quality: Quality) !void {
        var environment = self.live.world.getComponent(self.sky, components.Environment).?.*;
        environment.bounced_light = quality;
        try self.live.world.setComponent(self.sky, components.Environment, environment);
    }

    /// Turns the room and all in it about the vertical through its middle, by so many degrees.
    fn turn(self: *Room, degrees: f32) !void {
        const world = &self.live.world;
        self.turned = math.quatFromAxisAngle(math.vec3_up, math.toRadians(degrees));
        for (world.entitiesWith(Transform)) |entity| {
            var transform = world.getComponent(entity, Transform).?.*;
            transform.position = math.rotate(self.turned, transform.position);
            transform.rotation = zm.qmul(transform.rotation, self.turned);
            try world.setComponent(entity, Transform, transform);
        }
    }

    /// From a place in the room, given as if it weren't turned, to where the picture has it.
    fn toPicture(self: Room) math.Mat {
        const camera = self.live.from;
        return zm.mul(math.quatToMat(self.turned), zm.mul(camera.viewMatrix(), camera.projectionMatrix(@as(f32, width) / height)));
    }

    fn look(self: Room, shelf: Shelf) void {
        const from = shelf.seen_from;
        self.live.from = .lookingAt(math.rotate(self.turned, math.vec3(from[0], from[1], from[2])), math.rotate(self.turned, math.vec3(shelf.x, 1, shelf.wall)));
        self.live.from.fov_y = math.toRadians(60);
    }

    /// How light each compartment's back is, the lowest first.
    fn lightOf(self: Room, shelf: Shelf, picture: []const u8) [compartments]f64 {
        const seen = self.toPicture();
        const back = if (!shelf.backed) shelf.wall else if (shelf.wall > 0) shelf.wall - 0.01 else shelf.wall + 0.01;
        var light: [compartments]f64 = @splat(0);
        for (&light, 0..) |*one, number| for ([_]f32{ -0.3, 0, 0.3 }) |beside| {
            const at = zm.mul(math.vec4(shelf.x + beside, 0.23 + board_every * @as(f32, @floatFromInt(number)), back, 1), seen);
            const left: usize = @intFromFloat((at[0] / at[3] * 0.5 + 0.5) * width - 5);
            const top: usize = @intFromFloat((0.5 - at[1] / at[3] * 0.5) * height - 3);
            for (top..top + 6) |row| for (left..left + 11) |column| for (picture[(row * width + column) * 4 ..][0..3]) |lane| {
                one.* += @as(f64, @floatFromInt(lane)) / (3 * 6 * 11 * 3);
            };
        };
        return light;
    }
};

fn whole(light: [compartments]f64) [compartments]i32 {
    var rounded: [compartments]i32 = undefined;
    for (&rounded, light) |*one, exact| one.* = @intFromFloat(@round(exact));
    return rounded;
}

/// How much lighter than both beside it a compartment is, or darker; 0 where it lies between them.
fn standsOut(light: [compartments]f64, number: usize) f64 {
    if (number == 0) return light[0] - light[1];
    if (number == compartments - 1) return light[number] - light[number - 1];
    const under = light[number] - light[number - 1];
    const over = light[number] - light[number + 1];
    if (under * over <= 0) return 0;
    return if (@abs(under) < @abs(over)) under else over;
}

/// Whether at every quality each compartment of each shelf goes with those beside it, or stands out from them as it does traced.
fn compartmentsAreEven(by_day: bool) !bool {
    const device = try headless.sharedDevice();
    var bad: usize = 0;
    const room: Room = try .init(by_day);
    const live = room.live;
    defer live.deinit();
    var traced: [Room.shelves.len][compartments]f64 = undefined;
    for (Room.shelves, &traced) |shelf, *light| {
        room.look(shelf);
        live.renderer.path_traced = .{ .samples = 1024, .jitter = false };
        defer live.renderer.path_traced = null;
        const right = try headless.renderToPixels(allocator, &live.renderer, device.instance, &live.world, live.from.camera(), width, height, 0, null);
        defer allocator.free(right);
        light.* = room.lightOf(shelf, right);
    }
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        try room.setQuality(quality);
        for (Room.shelves, traced, 'A'..) |shelf, right, name| {
            room.look(shelf);
            try live.frames(400);
            const picture = try live.shown();
            defer allocator.free(picture);
            const light = room.lightOf(shelf, picture);
            // The traced picture is made as bright as ours before the two are held against each other.
            var shares: [compartments]f64 = undefined;
            for (&shares, light, right) |*share, ours, true_light| share.* = ours / @max(true_light, 1);
            std.mem.sort(f64, &shares, {}, std.sort.asc(f64));
            lab.say("shelf {c} {s} {t}: {any}, traced {any}\n", .{ @as(u8, @intCast(name)), if (by_day) "by day" else "by lamp", quality, whole(light), whole(right) });
            // 'A' at `low` has a probe of its own in the lowest compartment and in the fourth, and the others only what those out in the
            // room see: by lamplight they are lighter than the fourth by as much as 15, softly, and by day the lowest is 15 darker than it
            // should be beside the second. Neither may get worse.
            const most: f64 = if (name == 'A' and quality == .low) 17 else 12;
            for (0..compartments) |number| {
                const off = standsOut(light, number);
                const may = shares[compartments / 2] * standsOut(right, number);
                if (@abs(off) < most or @abs(off - may) < most) continue;
                bad += 1;
                std.debug.print("shelf {c} {s} at {t}: compartment {d} from below is {d:.0} of 255 off both beside it, traced {d:.0}\n", .{ @as(u8, @intCast(name)), if (by_day) "by day" else "by lamp", quality, number + 1, off, may });
            }
        }
    }
    return bad == 0;
}

/// How light twelve cells of nine centimetres are, of 255, from left to right along a shelf: on what lies level `up` high, from `before` the wall
/// twelve centimetres on.
fn alongShelf(room: Room, shelf: Room.Shelf, up: f32, before: f32, picture: []const u8) [12]f64 {
    const camera = room.live.from;
    const seen = zm.mul(camera.viewMatrix(), camera.projectionMatrix(@as(f32, width) / height));
    var light: [12]f64 = @splat(0);
    for (&light, 0..) |*one, cell| for (0..9) |beside| for (0..6) |deep| {
        const at = zm.mul(math.vec4(
            shelf.x - 0.54 + 0.09 * @as(f32, @floatFromInt(cell)) + 0.01 * (@as(f32, @floatFromInt(beside)) + 0.5),
            up,
            shelf.wall + before + 0.02 * (@as(f32, @floatFromInt(deep)) + 0.5),
            1,
        ), seen);
        const x: usize = @intFromFloat((at[0] / at[3] * 0.5 + 0.5) * width);
        const y: usize = @intFromFloat((0.5 - at[1] / at[3] * 0.5) * height);
        for (picture[(y * width + x) * 4 ..][0..3]) |lane| one.* += @as(f64, @floatFromInt(lane)) / (9 * 6 * 3);
    };
    return light;
}

/// How deep the darkest spot along a board of a shelf is, of 255: how much darker a cell is than some on both sides of it. `up` is the board's
/// middle.
fn darkSpot(room: Room, shelf: Room.Shelf, up: f32, picture: []const u8) f64 {
    const light = alongShelf(room, shelf, up + 0.0125, 0.13, picture);
    var deepest: f64 = 0;
    var rounded: [light.len]i32 = undefined;
    for (light, &rounded, 0..) |here, *one, cell| {
        deepest = @max(deepest, @min(std.mem.max(f64, light[0 .. cell + 1]), std.mem.max(f64, light[cell..])) - here);
        one.* = @intFromFloat(@round(here));
    }
    lab.say("the board at {d:.2} m: {any}, the darkest spot {d:.1}\n", .{ up, rounded, deepest });
    return deepest;
}

/// How much lighter than some on both sides of it one of these is at most.
fn lightPatch(what: []const u8, light: []const f64) f64 {
    var lightest: f64 = 0;
    lab.say("{s}:", .{what});
    for (light, 0..) |here, cell| {
        lightest = @max(lightest, here - @max(std.mem.min(f64, light[0 .. cell + 1]), std.mem.min(f64, light[cell..])));
        lab.say(" {d:.0}", .{here});
    }
    lab.say(", the lightest patch {d:.1}\n", .{lightest});
    return lightest;
}

/// How much darker than some on both sides of it one of these is at most.
fn darkDrip(what: []const u8, light: []const f64) f64 {
    var darkest: f64 = 0;
    lab.say("{s}:", .{what});
    for (light, 0..) |here, cell| {
        darkest = @max(darkest, @min(std.mem.max(f64, light[0 .. cell + 1]), std.mem.max(f64, light[cell..])) - here);
        lab.say(" {d:.0}", .{here});
    }
    lab.say(", the darkest drip {d:.1}\n", .{darkest});
    return darkest;
}

/// A bedroom of 4.4 by 5 metres at night, with a lamp under its ceiling and a window in the wall on the right. It stands so far aside of
/// where the probes do.
fn bedroom(aside: f32) !*Live {
    const live = try Live.init();
    errdefer live.deinit();
    const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 };
    const boards: components.MaterialComponent = .{ .base_color = .{ 0.5, 0.42, 0.34, 1 }, .roughness = 0.95 };
    for ([_]struct { [3]f32, [3]f32, components.MaterialComponent }{
        .{ .{ -2.4, -0.3, -2.7 }, .{ 2.4, 0, 2.7 }, boards },  .{ .{ -2.4, 2.6, -2.7 }, .{ 2.4, 2.9, 2.7 }, plaster },
        .{ .{ -2.4, 0, -2.7 }, .{ -2.2, 2.6, 2.7 }, plaster }, .{ .{ -2.2, 0, -2.7 }, .{ 2.2, 2.6, -2.5 }, plaster },
        .{ .{ -2.2, 0, 2.5 }, .{ 2.2, 2.6, 2.7 }, plaster },   .{ .{ 2.2, 0, -2.7 }, .{ 2.4, 2.6, -0.7 }, plaster },
        .{ .{ 2.2, 0, 1.1 }, .{ 2.4, 2.6, 2.7 }, plaster },    .{ .{ 2.2, 0, -0.7 }, .{ 2.4, 0.9, 1.1 }, plaster },
        .{ .{ 2.2, 2.1, -0.7 }, .{ 2.4, 2.6, 1.1 }, plaster }, .{ .{ -0.25, 2.58, -0.05 }, .{ 0.25, 2.6, 0.45 }, panel },
    }) |box| _ = try live.build(.{ box[0][0] + aside, box[0][1], box[0][2] + aside }, .{ box[1][0] + aside, box[1][1], box[1][2] + aside }, box[2]);
    try nightIn(live, .medium);
    return live;
}

/// What glows in these ceilings.
const panel: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95, .emissive = .{ 1, 0.9, 0.75, 1 }, .emissive_strength = 12 };

/// Somebody to look with, a black sky, and a picture of `width` by `height`.
pub fn nightIn(live: *Live, quality: Quality) !void {
    const eye = try live.world.createEntity();
    try live.world.setComponent(eye, Transform, Transform.ident);
    try live.world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try live.world.setComponent(eye, components.PostProcess, .{ .exposure = 1.1, .fxaa = true });
    const sky = try live.world.createEntity();
    try live.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0, 0, 0, 1 }, .horizon_color = .{ 0, 0, 0, 1 }, .ground_color = .{ 0, 0, 0, 1 }, .bounced_light = quality });
    const device = try headless.sharedDevice();
    live.target.deinit();
    live.target = try .create(device.device, width, height);
}

test "light_shelf: by lamplight no board has dark spots between the probes over it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // At `high` a row of probes half a metre apart stands in the second compartment from below, nine centimetres under its upper board. Between
    // two of them the lower board had nothing but the light of that board's dark underside, and not what comes in at the shelf's front as well:
    // two spots, one of them 10 of 255 darker in these cells than what is on both sides of it. Traced the board is even to within 5, and 8 darker.
    const room: Room = try .init(false);
    const live = room.live;
    defer live.deinit();
    const shelf = Room.shelves[3];
    live.from = .lookingAt(math.vec3(2.2, 1.5, -2.6), math.vec3(1.1, 0.47, -3.82));
    live.from.fov_y = math.toRadians(34);
    try room.setQuality(.high);
    try live.frames(400);
    const picture = try live.shown();
    defer allocator.free(picture);
    for ([_]f32{ 0.45, 0.8 }) |up| {
        const spot = darkSpot(room, shelf, up, picture);
        errdefer std.debug.print("the board of a shelf {d:.2} m up has a spot {d:.1} of 255 darker than what is around it\n", .{ up, spot });
        try testing.expect(spot < 6);
    }
}

test "light_shelf: by lamplight the floor before a shelf has no light patches" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // With 25 centimetres from board to board a row of probes stands right before the edge of one. To the floor half a metre from the wall their
    // narrow cone went past the shelf's end and brought the light of the wall there: round patches, one 5 of 255 lighter than the floor on both
    // sides of it. Traced it falls off evenly.
    const room: Room = try .init(false);
    const live = room.live;
    defer live.deinit();
    for (live.world.entitiesWith(Transform)) |entity| {
        const transform = live.world.getComponent(entity, Transform).?;
        if (transform.position[2] > -3.5 or @abs(transform.scale[1] - 0.025) > 0.001) continue;
        const board = @round((transform.position[1] - 0.1) / board_every);
        var closer = transform.*;
        closer.position[1] = 0.05 + 0.25 * board;
        try live.world.setComponent(entity, Transform, closer);
    }
    const shelf = Room.shelves[3];
    live.from = .lookingAt(math.vec3(1.2, 2.3, -2.9), math.vec3(1.2, 0, -3.3));
    live.from.fov_y = math.toRadians(60);
    try room.setQuality(.high);
    try live.frames(400);
    const picture = try live.shown();
    defer allocator.free(picture);
    const patch = lightPatch("the floor before a shelf", &alongShelf(room, shelf, 0, 0.44, picture));
    errdefer std.debug.print("the floor before a shelf has a patch {d:.1} of 255 lighter than what is around it\n", .{patch});
    try testing.expect(patch < 2.5);
}

test "light_shelf: by lamplight the wall beside a bed's headboard has no light patch" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // As on the floor before a shelf, at `medium`: past the headboard's end the cone saw the wall across the room, and the wall beside the bed
    // had a patch 14 of 255 lighter than what is on both sides of it.
    const live = try bedroom(0.37);
    defer live.deinit();
    const wood: components.MaterialComponent = .{ .base_color = .{ 0.55, 0.42, 0.3, 1 }, .roughness = 0.95 };
    _ = try live.build(.{ -1.28, 0.22, -2.08 }, .{ 0.22, 0.34, -0.08 }, wood);
    _ = try live.build(.{ -1.23, 0.34, -2.055 }, .{ 0.17, 0.54, -0.105 }, .{ .base_color = .{ 0.82, 0.8, 0.76, 1 }, .roughness = 0.95 });
    _ = try live.build(.{ -1.28, 0.15, -2.125 }, .{ 0.22, 1.05, -2.075 }, wood);
    live.from = .lookingAt(math.vec3(0.07, 0.95, -1.13), math.vec3(-0.53, 0.6, -1.83));
    live.from.fov_y = math.toRadians(60);
    try live.frames(300);
    const picture = try live.shown();
    defer allocator.free(picture);

    const seen = zm.mul(live.from.viewMatrix(), live.from.projectionMatrix(@as(f32, width) / height));
    var light: [10]f64 = @splat(0);
    for (&light, 0..) |*one, cell| for (0..6) |beside| for (0..6) |up| {
        const back = -1.3 - 0.075 * (@as(f32, @floatFromInt(cell)) + (@as(f32, @floatFromInt(beside)) + 0.5) / 6);
        const at = zm.mul(math.vec4(-1.83, 0.62 + 0.015 * (@as(f32, @floatFromInt(up)) + 0.5), back, 1), seen);
        const x: usize = @intFromFloat((at[0] / at[3] * 0.5 + 0.5) * width);
        const y: usize = @intFromFloat((0.5 - at[1] / at[3] * 0.5) * height);
        for (picture[(y * width + x) * 4 ..][0..3]) |lane| one.* += @as(f64, @floatFromInt(lane)) / (6 * 6 * 3);
    };
    const patch = lightPatch("the wall beside a headboard", &light);
    errdefer std.debug.print("the wall beside a headboard has a patch {d:.1} of 255 lighter than what is around it\n", .{patch});
    try testing.expect(patch < 4);
}

test "light_shelf: by day the wall beside a window has no light patch at the end of its sill" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The sun lies on the sill. At `medium` a probe stands 11 centimetres from its end, and the light it has from there was given to a whole step
    // of the wall behind it: a round patch 18 of 255 lighter than the wall on both sides. Traced there is none.
    const live = try Live.init();
    defer live.deinit();
    const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 };
    _ = try live.build(.{ -3.2, -0.3, -3.9 }, .{ 3.2, 0, 5.9 }, .{ .base_color = .{ 0.5, 0.42, 0.34, 1 }, .roughness = 0.95 });
    for ([_][2][3]f32{
        .{ .{ -3.2, 2.6, -3.9 }, .{ 3.2, 2.9, 5.9 } }, .{ .{ 3, 0, -3.9 }, .{ 3.2, 2.6, 5.9 } },
        .{ .{ -3, 0, -3.7 }, .{ 3, 2.6, -3.5 } },      .{ .{ -3, 0, 5.7 }, .{ 3, 2.6, 5.9 } },
        .{ .{ -3.2, 0, -3.5 }, .{ -3, 2.6, -1.2 } },   .{ .{ -3.2, 0, 0.7 }, .{ -3, 2.6, 5.9 } },
        .{ .{ -3.2, 0, -1.2 }, .{ -3, 0.9, 0.7 } },    .{ .{ -3.2, 2.1, -1.2 }, .{ -3, 2.6, 0.7 } },
    }) |box| _ = try live.build(box[0], box[1], plaster);
    _ = try live.build(.{ -3.1, 0.9, -1.25 }, .{ -2.8, 0.94, 0.75 }, .{ .base_color = .{ 0.82, 0.8, 0.76, 1 }, .roughness = 0.95 });
    const eye = try live.world.createEntity();
    try live.world.setComponent(eye, Transform, Transform.ident);
    try live.world.setComponent(eye, components.CameraComponent, .{ .active = true });
    try live.world.setComponent(eye, components.PostProcess, .{ .exposure = 1.1, .fxaa = true });
    const sun = try live.world.createEntity();
    var from: Transform = .ident;
    from.rotation = zm.normalize4(.{ -0.23, -0.64, -0.22, 0.7 });
    try live.world.setComponent(sun, Transform, from);
    try live.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.78, 1 }, .intensity = 6, .shadow_distance = 40, .shadow_softness = 0.5 });
    const sky = try live.world.createEntity();
    try live.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.55, 0.85, 1.7, 1 }, .horizon_color = .{ 1.5, 1.7, 2, 1 }, .ground_color = .{ 0.45, 0.42, 0.36, 1 }, .bounced_light = .medium });
    const device = try headless.sharedDevice();
    live.target.deinit();
    live.target = try .create(device.device, width, height);
    live.from = .lookingAt(math.vec3(-0.6, 1.65, -0.6), math.vec3(-3, 1, -0.2));
    live.from.fov_y = math.toRadians(60);
    try live.frames(300);
    const picture = try live.shown();
    defer allocator.free(picture);
    try lab.showPictures("window-sill", width, height, &.{picture});

    const seen = zm.mul(live.from.viewMatrix(), live.from.projectionMatrix(@as(f32, width) / height));
    var light: [14]f64 = @splat(0);
    for (&light, 0..) |*one, cell| for (0..6) |beside| for (0..6) |up| {
        const back = -0.4 - 0.1 * (@as(f32, @floatFromInt(cell)) + (@as(f32, @floatFromInt(beside)) + 0.5) / 6);
        const at = zm.mul(math.vec4(-3, 0.68 + 0.02 * (@as(f32, @floatFromInt(up)) + 0.5), back, 1), seen);
        const x: usize = @intFromFloat((at[0] / at[3] * 0.5 + 0.5) * width);
        const y: usize = @intFromFloat((0.5 - at[1] / at[3] * 0.5) * height);
        for (picture[(y * width + x) * 4 ..][0..3]) |lane| one.* += @as(f64, @floatFromInt(lane)) / (6 * 6 * 3);
    };
    const patch = lightPatch("the wall below a window's corner", &light);
    errdefer std.debug.print("the wall below a window's corner has a patch {d:.1} of 255 lighter than what is around it\n", .{patch});
    try testing.expect(patch < 12);
}

test "light_shelf: by lamplight the wall under a window's sill has no dark drips" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // One texel of what the probes over the sill know holds the sill and the night outside, and together those are as far off as the wall
    // under the sill. Where a texel held the sill alone they didn't count as seeing that wall, and those in the shade of the desk had the
    // say there: a row of drips, the deepest of them 6 of 255 darker in these cells than the wall on both sides of it.
    const live = try bedroom(0);
    defer live.deinit();
    _ = try live.build(.{ 2, 0.9, -0.75 }, .{ 2.3, 0.94, 1.15 }, .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 });
    _ = try live.build(.{ 1.2, 0.72, -0.5 }, .{ 1.9, 0.76, 0.9 }, .{ .base_color = .{ 0.55, 0.42, 0.3, 1 }, .roughness = 0.95 });
    live.from = .lookingAt(math.vec3(1.2, 0.95, 0.9), math.vec3(2.2, 0.75, 0.3));
    live.from.fov_y = math.toRadians(60);
    try live.frames(400);
    const picture = try live.shown();
    defer allocator.free(picture);
    const seen = zm.mul(live.from.viewMatrix(), live.from.projectionMatrix(@as(f32, width) / height));
    for ([_]f32{ 0.86, 0.82, 0.78 }) |up| {
        var light: [30]f64 = @splat(0);
        for (&light, 0..) |*one, cell| for (0..6) |beside| for (0..4) |over| {
            const along = -0.5 + 0.05 * (@as(f32, @floatFromInt(cell)) + (@as(f32, @floatFromInt(beside)) + 0.5) / 6);
            const at = zm.mul(math.vec4(2.2, up + 0.006 * @as(f32, @floatFromInt(over)), along, 1), seen);
            const x: usize = @intFromFloat((at[0] / at[3] * 0.5 + 0.5) * width);
            const y: usize = @intFromFloat((0.5 - at[1] / at[3] * 0.5) * height);
            for (picture[(y * width + x) * 4 ..][0..3]) |lane| one.* += @as(f64, @floatFromInt(lane)) / (6 * 4 * 3);
        };
        try testing.expect(std.mem.min(f64, &light) > 90);
        const drip = darkDrip("the wall under a sill", &light);
        errdefer std.debug.print("{d} cm up the wall under a sill has a drip {d:.1} of 255 darker than what is around it\n", .{ up * 100, drip });
        try testing.expect(drip < 2.5);
    }
}

/// How light the wall with the window is, `up` and `along` it, of 255, in a bedroom that stands so far `aside`.
fn wallLight(live: *Live, picture: []const u8, aside: f32, up: f32, along: f32) f64 {
    return placeLight(live, picture, .{ 2.2 + aside, up, along }, .{ 0, 0, 1 });
}

/// How light a wall is from `place` on, four centimetres along `across` and two up.
fn placeLight(live: *Live, picture: []const u8, place: [3]f32, across: [3]f32) f64 {
    const columns: f32 = @floatFromInt(live.target.width);
    const rows: f32 = @floatFromInt(live.target.height);
    const seen = zm.mul(live.from.viewMatrix(), live.from.projectionMatrix(columns / rows));
    var light: f64 = 0;
    for (0..4) |beside| for (0..4) |over| {
        const along = 0.01 * @as(f32, @floatFromInt(beside));
        const at = zm.mul(math.vec4(place[0] + across[0] * along, place[1] + 0.006 * @as(f32, @floatFromInt(over)), place[2] + across[2] * along, 1), seen);
        const x: usize = @intFromFloat((at[0] / at[3] * 0.5 + 0.5) * columns);
        const y: usize = @intFromFloat((0.5 - at[1] / at[3] * 0.5) * rows);
        for (picture[(y * live.target.width + x) * 4 ..][0..3]) |lane| light += @as(f64, @floatFromInt(lane)) / (4 * 4 * 3);
    };
    return light;
}

/// Somebody walks through the bedroom past a desk at its window, and nobody else moves: how much lighter or darker a square of 8 pixels gets from one picture to the next.
fn walksPast(aside: f32, quality: Quality) !f64 {
    const live = try bedroom(aside);
    defer live.deinit();
    const wood: components.MaterialComponent = .{ .base_color = .{ 0.55, 0.42, 0.3, 1 }, .roughness = 0.95 };
    _ = try live.build(.{ 2 + aside, 0.9, aside - 0.75 }, .{ 2.3 + aside, 0.94, 1.15 + aside }, .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 });
    _ = try live.build(.{ 1.2 + aside, 0.72, aside - 0.5 }, .{ 1.9 + aside, 0.76, 0.9 + aside }, wood);
    const walker = try live.build(.{ aside - 0.225, 0.01, 1.75 + aside }, .{ 0.225 + aside, 1.71, 2.05 + aside }, .{ .base_color = .{ 0.4, 0.42, 0.5, 1 }, .roughness = 0.95 });
    live.world.getComponentMut(live.world.entitiesWith(components.Environment)[0], components.Environment).?.bounced_light = quality;
    live.from = .lookingAt(math.vec3(1.5 + aside, 0.95, 1.2 + aside), math.vec3(2.2 + aside, 0.6, 0.9 + aside));
    live.from.fov_y = math.toRadians(60);
    try live.frames(400);
    const side = 8;
    const Squares = [(width / side) * (height / side)]f64;
    var before: Squares = undefined;
    var most: f64 = 0;
    for (0..132) |step| {
        live.world.getComponentMut(walker, Transform).?.position = math.vec3(0.35 + aside, 0.86, 1.6 + aside - 0.02 * @as(f32, @floatFromInt(step)));
        try live.frames(1);
        const picture = try live.shown();
        defer allocator.free(picture);
        var now: Squares = @splat(0);
        for (0..height / side * side) |row| for (0..width) |column| {
            for (picture[(row * width + column) * 4 ..][0..3]) |lane| now[row / side * (width / side) + column / side] += @as(f64, @floatFromInt(lane)) / (3 * side * side);
        };
        if (step > 0) for (now, before) |light, was| {
            most = @max(most, @abs(light - was));
        };
        before = now;
    }
    return most;
}

test "light_shelf: walks_past: while somebody walks past a desk at a window the light behind it doesn't jump" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Beside who walks the probes measure anew how far they see. What decides by that who sees the wall under the sill has to do so bit by bit: a
    // rule that turned from no to yes made that wall 10 of 255 darker within one picture.
    var good = true;
    for ([_]Quality{ .low, .high }) |quality| for ([_]f32{ 0, 0.37 }) |aside| {
        const most = try walksPast(aside, quality);
        lab.say("somebody walks past, {t}, {d:.2} aside: {d:.2} at most from one picture to the next\n", .{ quality, aside, most });
        if (most < 3) continue;
        std.debug.print("{t}: while somebody walks past a desk, {d:.2} aside, the light jumps by {d:.2} of 255 from one picture to the next\n", .{ quality, aside, most });
        good = false;
    };
    try testing.expect(good);
}

test "light_shelf: desk_gap: between a window's sill and a desk that stands off the wall there is no dark patch" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // In this placing the probes in the wall step out of it on the other side, and the nearest ones in the room stand under the desk. The ones over
    // that know the lamp, but the sill hides the wall from them: at `high` the strip had down to half of the light of the wall beside it.
    const live = try bedroom(0.37);
    defer live.deinit();
    const wood: components.MaterialComponent = .{ .base_color = .{ 0.55, 0.42, 0.3, 1 }, .roughness = 0.95 };
    _ = try live.build(.{ 2.37, 0.9, -0.38 }, .{ 2.67, 0.94, 1.52 }, .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 });
    _ = try live.build(.{ 1.57, 0.72, -0.13 }, .{ 2.27, 0.76, 1.27 }, wood);
    live.world.getComponentMut(live.world.entitiesWith(components.Environment)[0], components.Environment).?.bounced_light = .high;
    live.from = .lookingAt(math.vec3(1.87, 0.95, 1.57), math.vec3(2.57, 0.6, 1.27));
    live.from.fov_y = math.toRadians(60);
    try live.frames(400);
    const picture = try live.shown();
    defer allocator.free(picture);
    const beside = wallLight(live, picture, 0.37, 0.8, 1.7);
    var good = true;
    for ([_]f32{ 0.86, 0.82, 0.78, 0.74, 0.7 }) |up| for (0..10) |cell| {
        const along = 0.1 + 0.1 * @as(f32, @floatFromInt(cell));
        const has = wallLight(live, picture, 0.37, up, along);
        lab.say("{d:.2} m up, {d:.1} along: {d:.0}, the wall beside it {d:.0}\n", .{ up, along, has, beside });
        if (has > 0.85 * beside) continue;
        std.debug.print("the wall under the sill, {d:.2} m up and {d:.1} along, has {d:.0} of 255, and the open wall beside it {d:.0}\n", .{ up, along, has, beside });
        good = false;
    };
    // And what the desk keeps from the lamp stays in its shade.
    for ([_]f32{ 0.36, 0.3 }) |up| for ([_]f32{ 1, 1.1 }) |along| {
        const has = wallLight(live, picture, 0.37, up, along);
        lab.say("under the desk {d:.2} m up, {d:.1} along: {d:.0}\n", .{ up, along, has });
        if (has < 0.75 * beside) continue;
        std.debug.print("the wall in the shade of the desk, {d:.2} m up and {d:.1} along, has {d:.0} of 255, and the open wall beside it {d:.0}\n", .{ up, along, has, beside });
        good = false;
    };
    try testing.expect(good);
}

test "light_shelf: low_sill: at `low` the wall between a window's sill and a desk has no ragged pale patch" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // A metre apart one probe stands over the desk and one under it. The upper one seemed to see the wall under the sill, for the sill and the
    // night over it are together as far off as that, and it had all the say: the strip had up to 1.4 times the light of the wall beside it.
    const live = try bedroom(0);
    defer live.deinit();
    _ = try live.build(.{ 2, 0.9, -0.75 }, .{ 2.3, 0.94, 1.15 }, .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 });
    _ = try live.build(.{ 1.2, 0.72, -0.5 }, .{ 1.9, 0.76, 0.9 }, .{ .base_color = .{ 0.55, 0.42, 0.3, 1 }, .roughness = 0.95 });
    live.world.getComponentMut(live.world.entitiesWith(components.Environment)[0], components.Environment).?.bounced_light = .low;
    live.from = .lookingAt(math.vec3(1.5, 0.95, 1.2), math.vec3(2.2, 0.6, 0.9));
    live.from.fov_y = math.toRadians(60);
    try live.frames(400);
    const picture = try live.shown();
    defer allocator.free(picture);
    const beside = wallLight(live, picture, 0, 0.8, 1.33);
    var most: f64 = 0;
    var mean: f64 = 0;
    for ([_]f32{ 0.86, 0.82, 0.78, 0.74, 0.7 }) |up| for (0..10) |cell| {
        const has = wallLight(live, picture, 0, up, -0.27 + 0.1 * @as(f32, @floatFromInt(cell)));
        most = @max(most, has);
        mean += has / 50;
    };
    lab.say("under the sill at `low`: {d:.0} on average, {d:.0} at most, the wall beside it {d:.0}\n", .{ mean, most, beside });
    errdefer std.debug.print("at `low` the wall under the sill has {d:.0} of 255 on average and {d:.0} at most, and the open wall beside it {d:.0}\n", .{ mean, most, beside });
    try testing.expect(beside > 90);
    try testing.expect(mean < 1.2 * beside);
    try testing.expect(most < 1.3 * beside);
}

/// How much the light of a few places on a wall changes at most while somebody walks, of 255.
const Changes = struct {
    /// From one picture to the next, and within a tenth of a second: what comes in that time an eye takes for one change.
    picture: f64 = 0,
    tenth: f64 = 0,
    /// How far they had gone then.
    where: f32 = 0,
    darkest: f64 = 255,
    lightest: f64 = 0,
};

/// Somebody rests at `begins` and then walks straight on to `ends`, at 1.4 metres a second. They look at the middle of `places`, which lie
/// along `across` on one wall, and it is as large in the picture from everywhere. The first `hidden` metres of the way something is before it.
pub fn walks(live: *Live, begins: [3]f32, ends: [3]f32, hidden: f32, places: [6][3]f32, across: [3]f32) !Changes {
    var changes: Changes = .{};
    var were: [6][places.len]f64 = undefined;
    const from = math.vec3(begins[0], begins[1], begins[2]);
    const way = math.vec3(ends[0], ends[1], ends[2]) - from;
    const looked_at = (math.vec3(places[0][0], places[0][1], places[0][2]) + math.vec3(places[5][0], places[5][1], places[5][2])) * zm.f32x4s(0.5);
    const long = zm.length3(way)[0];
    const pictures: usize = @trunc(long * 60 / 1.4);
    var seen: usize = 0;
    for (0..pictures + 1) |step| {
        const gone = @as(f32, @floatFromInt(step)) * 1.4 / 60;
        const eye = from + way * zm.f32x4s(gone / long);
        live.from = .lookingAt(eye, looked_at);
        live.from.fov_y = 2 * std.math.atan(0.55 / zm.length3(looked_at - eye)[0]);
        try live.frames(if (step == 0) 400 else 1);
        if (gone < hidden) continue;
        const picture = try live.shown();
        defer allocator.free(picture);
        var now: [places.len]f64 = undefined;
        for (&now, places, 0..) |*light, place, index| {
            light.* = placeLight(live, picture, place, across);
            for (1..@min(seen, were.len) + 1) |back| {
                const change = @abs(light.* - were[(seen - back) % were.len][index]);
                if (back == 1) changes.picture = @max(changes.picture, change);
                if (change <= changes.tenth) continue;
                changes.tenth = change;
                changes.where = gone;
            }
            changes.darkest = @min(changes.darkest, light.*);
            changes.lightest = @max(changes.lightest, light.*);
        }
        were[seen % were.len] = now;
        seen += 1;
    }
    return changes;
}

/// A room twenty metres long with a window at its end, dark outside, a desk under its sill, and a lamp in the ceiling every four metres.
fn longRoom(quality: Quality) !*Live {
    const live = try Live.init();
    errdefer live.deinit();
    const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 };
    const wood: components.MaterialComponent = .{ .base_color = .{ 0.55, 0.42, 0.3, 1 }, .roughness = 0.95 };
    for ([_]struct { [3]f32, [3]f32, components.MaterialComponent }{
        .{ .{ -18, -0.3, -2.7 }, .{ 2.4, 0, 2.7 }, wood },     .{ .{ -18, 2.6, -2.7 }, .{ 2.4, 2.9, 2.7 }, plaster },
        .{ .{ -18.2, 0, -2.7 }, .{ -18, 2.6, 2.7 }, plaster }, .{ .{ -18, 0, -2.7 }, .{ 2.2, 2.6, -2.5 }, plaster },
        .{ .{ -18, 0, 2.5 }, .{ 2.2, 2.6, 2.7 }, plaster },    .{ .{ 2.2, 0, -2.7 }, .{ 2.4, 2.6, -0.7 }, plaster },
        .{ .{ 2.2, 0, 1.1 }, .{ 2.4, 2.6, 2.7 }, plaster },    .{ .{ 2.2, 0, -0.7 }, .{ 2.4, 0.9, 1.1 }, plaster },
        .{ .{ 2.2, 2.1, -0.7 }, .{ 2.4, 2.6, 1.1 }, plaster }, .{ .{ 2, 0.9, -0.75 }, .{ 2.3, 0.94, 1.15 }, plaster },
        .{ .{ 1.2, 0.72, -0.5 }, .{ 1.9, 0.76, 0.9 }, wood },
    }) |box| _ = try live.build(box[0], box[1], box[2]);
    for (0..5) |number| {
        const at = -4 * @as(f32, @floatFromInt(number));
        _ = try live.build(.{ at - 0.25, 2.58, -0.05 }, .{ at + 0.25, 2.6, 0.45 }, panel);
    }
    try nightIn(live, quality);
    return live;
}

test "light_shelf: takes_over: where finer probes take over no wall gets lighter or darker at a stroke for who walks up to it or away" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Before that each of these had half of all it changes by in a fifth of a second or less, one of them in a single picture.
    var good = true;
    const sill = comptime places: {
        var all: [6][3]f32 = undefined;
        for (&all, 0..) |*place, index| place.* = .{ 2.2, 0.82, -0.3 + 0.18 * @as(f32, @floatFromInt(index)) };
        break :places all;
    };
    const beside_sofa = comptime places: {
        var all: [6][3]f32 = undefined;
        for (&all, 0..) |*place, index| place.* = .{ 2.4 + 0.1 * @as(f32, @floatFromInt(index)), 0.45, -3.5 };
        break :places all;
    };
    for ([_]struct { []const u8, Quality, bool, [3]f32, [3]f32, f32 }{
        .{ "up to a window, the wall under its sill", .low, true, .{ -5.8, 1.5, 0.2 }, .{ -0.8, 1.5, 0.2 }, 0 },
        // The sill hides that wall from who stands close by.
        .{ "away from a window, the wall under its sill", .low, true, .{ 1, 1.5, 0.2 }, .{ -5.8, 1.5, 0.2 }, 1.5 },
        // Whoever stands sees farther with the finest probes, and that wall is where they end.
        .{ "setting off away from a window, 5 m from it", .low, true, .{ -2.8, 1.5, 0.2 }, .{ -4, 1.5, 0.2 }, 0 },
        .{ "setting off away from a window, 5.5 m from it", .low, true, .{ -3.3, 1.5, 0.2 }, .{ -4.5, 1.5, 0.2 }, 0 },
        .{ "setting off away from a window, 6 m from it", .low, true, .{ -3.8, 1.5, 0.2 }, .{ -5, 1.5, 0.2 }, 0 },
        .{ "setting off away from a window, 6.5 m from it", .low, true, .{ -4.3, 1.5, 0.2 }, .{ -5.5, 1.5, 0.2 }, 0 },
        .{ "setting off towards a window, 5 m from it", .low, true, .{ -2.8, 1.5, 0.2 }, .{ -1.6, 1.5, 0.2 }, 0 },
        .{ "setting off towards a window, 5.5 m from it", .low, true, .{ -3.3, 1.5, 0.2 }, .{ -2.1, 1.5, 0.2 }, 0 },
        .{ "setting off towards a window, 6 m from it", .low, true, .{ -3.8, 1.5, 0.2 }, .{ -2.6, 1.5, 0.2 }, 0 },
        .{ "setting off towards a window, 6.5 m from it", .low, true, .{ -4.3, 1.5, 0.2 }, .{ -3.1, 1.5, 0.2 }, 0 },
        .{ "setting off away from a sofa, 5.5 m from it", .medium, false, .{ 0.8, 1.65, 2 }, .{ 0.8, 1.65, 3.2 }, 0 },
        .{ "setting off away from a sofa, 5.8 m from it", .medium, false, .{ 0.8, 1.65, 2.3 }, .{ 0.8, 1.65, 3.4 }, 0 },
        .{ "setting off away from a sofa, 6.2 m from it", .medium, false, .{ 0.8, 1.65, 2.7 }, .{ 0.8, 1.65, 3.6 }, 0 },
        .{ "up to a sofa, the wall beside its arm", .medium, false, .{ 0.8, 1.65, 3.4 }, .{ 0.97, 1.65, 0.4 }, 0 },
    }) |walk| {
        const words, const quality, const in_long, const begins, const ends, const hidden = walk;
        const live = try if (in_long) longRoom(quality) else livingRoom(quality);
        defer live.deinit();
        const has = try walks(live, begins, ends, hidden, if (in_long) sill else beside_sofa, if (in_long) .{ 0, 0, 1 } else .{ 1, 0, 0 });
        const said = "`{t}`, {s}: changes by {d:.1} of 255 at most in a picture and {d:.1} within a tenth of a second, {d:.2} m on the way; {d:.0} to {d:.0}\n";
        const told = .{ quality, words, has.picture, has.tenth, has.where, has.darkest, has.lightest };
        lab.say(said, told);
        if (has.tenth < 12 and has.darkest > 30) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_shelf: goes_back: who walks backwards from a wall and then stands sees its light stay as it was" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Whoever walked had less of the finest probes than whoever stood. So a wall that far away changed on their way there, and back within a
    // second and a half while they stood.
    const sill = comptime places: {
        var all: [6][3]f32 = undefined;
        for (&all, 0..) |*place, index| place.* = .{ 2.2, 0.82, -0.3 + 0.18 * @as(f32, @floatFromInt(index)) };
        break :places all;
    };
    var good = true;
    for ([_]struct { Quality, f32 }{ .{ .low, 6.1 }, .{ .medium, 5.8 }, .{ .high, 4.8 } }) |walk| {
        const quality, const far = walk;
        const live = try longRoom(quality);
        defer live.deinit();
        const has = try walks(live, .{ 2.2 - 3.2, 1.5, 0.2 }, .{ 2.2 - far, 1.5, 0.2 }, 0, sill, .{ 0, 0, 1 });
        var first: [sill.len]f64 = undefined;
        var stands: f64 = 0;
        for (0..150) |picture| {
            if (picture != 0) try live.frames(1);
            const shown = try live.shown();
            defer allocator.free(shown);
            for (&first, sill) |*was, place| {
                const light = placeLight(live, shown, place, .{ 0, 0, 1 });
                if (picture == 0) was.* = light;
                stands = @max(stands, @abs(light - was.*));
            }
        }
        const said = "`{t}`, {d:.1} m backwards from a window's wall: {d:.0} to {d:.0} of 255 on the way, and {d:.1} more or less while they stand\n";
        const told = .{ quality, far, has.darkest, has.lightest, stands };
        lab.say(said, told);
        if (stands < 5) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_shelf: by day no compartment of a shelf stands out from those beside it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    try testing.expect(try compartmentsAreEven(true));
}

test "light_shelf: by lamplight no compartment of a shelf stands out from those beside it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    try testing.expect(try compartmentsAreEven(false));
}

/// How light the three compartments of a shelf on the end wall of a ten metre room are and the wall beside them, seen from the other end.
const Across = struct {
    live: *Live,
    sky: @import("../ecs/sparse_set.zig").Entity,

    const end = -7.0;

    fn init() !Across {
        const live = try Live.init();
        errdefer live.deinit();
        const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 };
        const wood: components.MaterialComponent = .{ .base_color = .{ 0.45, 0.33, 0.22, 1 }, .roughness = 0.95 };
        _ = try live.build(.{ -3.2, -0.3, end - 0.2 }, .{ 3.2, 0, 3.2 }, .{ .base_color = .{ 0.5, 0.42, 0.34, 1 }, .roughness = 0.95 });
        for ([_][2][3]f32{
            .{ .{ -3.2, 2.7, end - 0.2 }, .{ 3.2, 3, 3.2 } },
            .{ .{ -3.2, 0, end - 0.2 }, .{ -3, 2.7, 3.2 } },
            .{ .{ 3, 0, end - 0.2 }, .{ 3.2, 2.7, 3.2 } },
            .{ .{ -3, 0, end - 0.2 }, .{ 3, 2.7, end } },
            .{ .{ -3, 0, 3 }, .{ 3, 2.7, 3.2 } },
        }) |box| _ = try live.build(box[0], box[1], plaster);
        for ([_]f32{ 0.8, 1.2, 1.6 }) |up| _ = try live.build(.{ 0.3, up - 0.015, end }, .{ 1.7, up + 0.015, end + 0.3 }, wood);
        for ([_]f32{ 0.3, 1.7 }) |side| _ = try live.build(.{ side - 0.015, 0.15, end }, .{ side + 0.015, 1.85, end + 0.3 }, wood);
        _ = try live.build(.{ 0.95, 2.04, -2.75 }, .{ 1.45, 2.16, -2.25 }, .{ .base_color = .{ 0, 0, 0, 1 }, .emissive = .{ 1, 0.85, 0.65, 1 }, .emissive_strength = 12 });
        const eye = try live.world.createEntity();
        try live.world.setComponent(eye, Transform, Transform.ident);
        try live.world.setComponent(eye, components.CameraComponent, .{ .active = true });
        try live.world.setComponent(eye, components.PostProcess, .{ .exposure = 1.2, .fxaa = true });
        const sky = try live.world.createEntity();
        try live.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0, 0, 0, 1 }, .horizon_color = .{ 0, 0, 0, 1 }, .ground_color = .{ 0, 0, 0, 1 } });
        const device = try headless.sharedDevice();
        live.target.deinit();
        live.target = try .create(device.device, width, height);
        live.from = .lookingAt(math.vec3(0.5, 1.65, 2.2), math.vec3(-0.8, 1.1, -6));
        live.from.fov_y = math.toRadians(60);
        return .{ .live = live, .sky = sky };
    }

    /// The compartments from the lowest up, then the wall beside them.
    fn lightOf(self: Across, picture: []const u8) [4]f64 {
        const camera = self.live.from;
        const seen = zm.mul(camera.viewMatrix(), camera.projectionMatrix(@as(f32, width) / height));
        var light: [4]f64 = @splat(0);
        for (&light, [_][2]f32{ .{ 1, 0.5 }, .{ 1, 1 }, .{ 1, 1.4 }, .{ 2.3, 1 } }) |*one, place| for ([_]f32{ -0.3, 0, 0.3 }) |beside| {
            const at = zm.mul(math.vec4(place[0] + beside, place[1], end, 1), seen);
            const left: usize = @intFromFloat((at[0] / at[3] * 0.5 + 0.5) * width - 3);
            const top: usize = @intFromFloat((0.5 - at[1] / at[3] * 0.5) * height - 2);
            for (top..top + 4) |row| for (left..left + 7) |column| for (picture[(row * width + column) * 4 ..][0..3]) |lane| {
                one.* += @as(f64, @floatFromInt(lane)) / (3 * 4 * 7 * 3);
            };
        };
        return light;
    }
};

test "light_shelf: a shelf across a long room is no lighter than the wall beside it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // At `medium` the probes there stand a metre and a half apart: the boards hide two compartments from the row right before the
    // wall, and with the light of the row out in the room, nearer to the lamp, they were up to 20 of 255 lighter than the wall.
    const room: Across = try .init();
    const live = room.live;
    defer live.deinit();
    var environment = live.world.getComponent(room.sky, components.Environment).?.*;
    environment.bounced_light = .medium;
    try live.world.setComponent(room.sky, components.Environment, environment);
    try live.frames(400);
    const picture = try live.shown();
    defer allocator.free(picture);
    const light = room.lightOf(picture);
    lab.say("shelf across at medium: {d:.0} {d:.0} {d:.0}, wall {d:.0}\n", .{ light[0], light[1], light[2], light[3] });
    errdefer std.debug.print("a shelf across the room at medium: {d:.0} {d:.0} {d:.0} of 255 from below, the wall {d:.0}\n", .{ light[0], light[1], light[2], light[3] });
    // Traced they are 3 to 14 darker than this part of the wall, and at most 11 off each other.
    for (light[0..3], 0..) |one, number| {
        try testing.expect(one - light[3] < 10 and light[3] - one < 25);
        if (number > 0) try testing.expect(@abs(one - light[number - 1]) < 14);
    }
}

/// The largest step between two places on the back of a compartment at most ten centimetres from each other, of what is in sight between
/// `left` and `right`: the mean of five by three centimetres each.
fn stepInside(room: Room, wall: f32, picture: []const u8, sides: [2]f32, heights: [2]f32) f64 {
    const seen = room.toPicture();
    const cell = [2]f32{ 0.05, 0.03 };
    var light: [32][16]f64 = undefined;
    const columns: usize = @intFromFloat((sides[1] - sides[0]) / cell[0]);
    const rows: usize = @intFromFloat((heights[1] - heights[0]) / cell[1]);
    for (light[0..columns], 0..) |*column, across| for (column[0..rows], 0..) |*one, up| {
        var sum: f64 = 0;
        for (0..5) |beside| for (0..3) |over| {
            const at = zm.mul(math.vec4(
                sides[0] + cell[0] * (@as(f32, @floatFromInt(across)) + (@as(f32, @floatFromInt(beside)) + 0.5) / 5),
                heights[0] + cell[1] * (@as(f32, @floatFromInt(up)) + (@as(f32, @floatFromInt(over)) + 0.5) / 3),
                wall,
                1,
            ), seen);
            const x: usize = @intFromFloat((at[0] / at[3] * 0.5 + 0.5) * width);
            const y: usize = @intFromFloat((0.5 - at[1] / at[3] * 0.5) * height);
            for (picture[(y * width + x) * 4 ..][0..3]) |lane| sum += @floatFromInt(lane);
        };
        one.* = sum / (5 * 3 * 3);
    };
    var most: f64 = 0;
    for (light[0..columns], 0..) |one, across| for (one[0..rows], 0..) |here, up| for (light[across..@min(across + 3, columns)]) |other| for (other[0..rows], 0..) |there, high| {
        if (@max(up, high) - @min(up, high) <= 3) most = @max(most, @abs(here - there));
    };
    return most;
}

test "light_shelf: seen from the side no compartment has a lighter band along its board" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The third compartment of a shelf two metres to the side at `high`: no probe stands in it, and past the front edge of its board the
    // rows over and under it saw no more than a part. The probes out in the room, nearer to the lamp, came in along the board, up to 15 of
    // 255 lighter, with tongues as wide as the probes stand apart.
    const room: Room = try .init(false);
    const live = room.live;
    defer live.deinit();
    const shelf = Room.shelves[2];
    // Only that compartment fills the picture.
    const from = Room.shelves[3].seen_from;
    live.from = .lookingAt(math.vec3(from[0], from[1], from[2]), math.vec3(-1.3, 0.95, shelf.wall));
    live.from.fov_y = math.toRadians(16);
    try room.setQuality(.high);
    try live.frames(400);
    const picture = try live.shown();
    defer allocator.free(picture);
    const step = stepInside(room, shelf.wall, picture, .{ -1.7, -0.9 }, .{ 0.82, 1.06 });
    lab.say("shelf C from the side at high: the largest step inside the third compartment {d:.1}\n", .{step});
    errdefer std.debug.print("a shelf seen from the side: {d:.1} of 255 between two places of a compartment ten centimetres apart\n", .{step});
    try testing.expect(step <= 7);
}

test "light_shelf: in a room that stands askew to the probes no compartment has an edge across it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The probes stand in rows, and the wall of a turned room goes from one row to the next in the middle of a shelf. Two compartments
    // no probe of the row right before the wall sees: left of there they had the light from nearer to the eye, and right of there, all
    // at once, that of the next row out in the room, 20 of 255 lighter.
    var room: Room = try .init(false);
    const live = room.live;
    defer live.deinit();
    try room.turn(25);
    try room.setQuality(.medium);
    const shelf = Room.shelves[2];
    room.look(shelf);
    try live.frames(400);
    const picture = try live.shown();
    defer allocator.free(picture);
    var steps: [compartments]f64 = undefined;
    for (&steps, 0..) |*step, number| {
        const board = 0.1 + board_every * @as(f32, @floatFromInt(number));
        // The front edge of the board over it hides the upper part of the back from an eye that is higher.
        const over = board + board_every;
        const top = over - 0.13 * @max(shelf.seen_from[1] - over, 0) - 0.03;
        step.* = stepInside(room, shelf.wall, picture, .{ shelf.x - 0.5, shelf.x + 0.5 }, .{ board + 0.04, top });
    }
    lab.say("shelf C in a turned room at medium: the largest step inside each compartment from below {any}\n", .{whole(steps)});
    errdefer std.debug.print("a shelf in a turned room: {any} of 255 between two places of a compartment ten centimetres apart, from below\n", .{whole(steps)});
    for (steps) |step| try testing.expect(step <= 7);
}

/// How light a place in the room is, given as if it weren't turned: the mean of four by four centimetres across and up.
fn lightAt(room: Room, picture: []const u8, place: [3]f32) f64 {
    const seen = room.toPicture();
    var sum: f64 = 0;
    for (0..5) |beside| for (0..5) |over| {
        const at = zm.mul(math.vec4(place[0] + 0.01 * (@as(f32, @floatFromInt(beside)) - 2), place[1] + 0.01 * (@as(f32, @floatFromInt(over)) - 2), place[2], 1), seen);
        const x: usize = @intFromFloat((at[0] / at[3] * 0.5 + 0.5) * width);
        const y: usize = @intFromFloat((0.5 - at[1] / at[3] * 0.5) * height);
        for (picture[(y * width + x) * 4 ..][0..3]) |lane| sum += @floatFromInt(lane);
    };
    return sum / (5 * 5 * 3);
}

test "light_shelf: behind a shelf a normal map leans no more light than there is" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Beside the left upright of the second compartment from above, by day, the light from nearer to the eye keeps only a part of what it
    // is. It has to keep as small a part of the way it leans: else a map that leans to one side was more than a quarter lighter there
    // than one that leans to the other, and in the middle of the compartment a sixth.
    var files = testing.tmpDir(.{});
    defer files.cleanup();
    try files.dir.createDirPath(testing.io, "assets");
    for ([_][]const u8{ "assets/left.png", "assets/right.png" }, [_]u8{ 51, 204 }) |path, aside| {
        const lean: [4 * 4][4]u8 = @splat(.{ aside, 128, 230, 255 });
        const bytes = try png.encodeRgba(allocator, 4, 4, std.mem.sliceAsBytes(&lean));
        defer allocator.free(bytes);
        try files.dir.writeFile(testing.io, .{ .sub_path = path, .data = bytes });
    }
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const shelf = Room.shelves[0];
    var light: [2][2]f64 = undefined;
    for ([_][]const u8{ "assets/left.png", "assets/right.png" }, &light) |map, *places| {
        var room: Room = try .init(true);
        const live = room.live;
        defer live.deinit();
        live.renderer.setAssetRoot(root[0..try files.dir.realPath(testing.io, &root)]);
        for (live.world.entitiesWith(components.MaterialComponent)) |entity| {
            const material = live.world.getComponentMut(entity, components.MaterialComponent).?;
            if (material.base_color[0] == 0.75) material.setNormalTexture(map);
        }
        try room.turn(25);
        try room.setQuality(.medium);
        room.look(shelf);
        try live.frames(300);
        const picture = try live.shown();
        defer allocator.free(picture);
        for (places, [_]f32{ -1.13, -1.71 }) |*place, across| place.* = lightAt(room, picture, .{ across, 1.47, shelf.wall });
    }
    const beside = light[0][0] / light[1][0];
    const middle = light[0][1] / light[1][1];
    lab.say("a normal map behind a shelf: leaning left to leaning right {d:.3} beside the upright, {d:.3} in the middle\n", .{ beside, middle });
    errdefer std.debug.print("a map that leans to one side has {d:.3} times the light of one that leans to the other beside the upright, and {d:.3} in the middle\n", .{ beside, middle });
    try testing.expect(beside < 1.23);
}

test "light_shelf: a slot between two crates has no dark streak along the row of probes that stands in them" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The slot lies halfway between the probes at `medium`, and of those in the crates a row stands 18 centimetres in from the front, a
    // metre over the floor. Beside it the eight around the place saw it from nearer to the eye, so nobody farther out was asked, but
    // none of them had been of the eight for long enough to say that it is open there: up to a third of the light went.
    const room: Room = try .init(false);
    const live = room.live;
    defer live.deinit();
    const step = 0.75;
    const shift = @import("light_probes.zig").shift;
    const middle = (shift[0] - 0.5) * step;
    const row = [2]f32{ (1 + shift[1]) * step, (1 + shift[2]) * step };
    const front = row[1] - 0.185;
    for ([_]f32{ -0.57, 0.57 }) |aside| _ = try live.build(.{ middle + aside - 0.45, 0, front }, .{ middle + aside + 0.45, 1.2, front + 1 }, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.9 });
    try room.setQuality(.medium);
    live.from = .lookingAt(math.vec3(middle, 0.95, front - 0.25), math.vec3(middle, 0.9, front + 1));
    live.from.fov_y = math.toRadians(80);
    try live.frames(400);
    const picture = try live.shown();
    defer allocator.free(picture);
    try lab.showPictures("slot in the crates", width, height, &.{picture});
    const seen = room.toPicture();
    var bad: usize = 0;
    for ([_]f32{ -0.12, 0.12 }) |side| {
        // From 45 centimetres under the row up to it, every nine.
        var light: [6]f64 = @splat(0);
        for (&light, 0..) |*one, number| for (0..5) |over| for (0..5) |beside| {
            const at = zm.mul(math.vec4(
                middle + side,
                row[0] - 0.45 + 0.09 * @as(f32, @floatFromInt(number)) + 0.01 * (@as(f32, @floatFromInt(over)) - 2),
                row[1] + 0.01 * (@as(f32, @floatFromInt(beside)) - 2),
                1,
            ), seen);
            const x: usize = @intFromFloat((at[0] / at[3] * 0.5 + 0.5) * width);
            const y: usize = @intFromFloat((0.5 - at[1] / at[3] * 0.5) * height);
            for (picture[(y * width + x) * 4 ..][0..3]) |lane| one.* += @as(f64, @floatFromInt(lane)) / (5 * 5 * 3);
        };
        lab.say("the slot's side at {d:.2} at medium, from under the row of probes up to it: {any}\n", .{ side, @as([6]i32, .{ @intFromFloat(light[0]), @intFromFloat(light[1]), @intFromFloat(light[2]), @intFromFloat(light[3]), @intFromFloat(light[4]), @intFromFloat(light[5]) }) });
        if (light[5] > 0.8 * light[2]) continue;
        bad += 1;
        std.debug.print("the slot's side at {d:.2}: {d:.0} of 255 beside the row of probes in the crate, {d:.0} a quarter of a metre under it\n", .{ side, light[5], light[2] });
    }
    try testing.expectEqual(0, bad);
}

/// A living room at night: a sofa before the wall at its end, one of its arms 70 centimetres from the wall beside it, and a panel in the ceiling.
fn livingRoom(quality: Quality) !*Live {
    const live = try Live.init();
    errdefer live.deinit();
    const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 };
    const cloth: components.MaterialComponent = .{ .base_color = .{ 0.45, 0.47, 0.5, 1 }, .roughness = 0.95 };
    // At `high` a row of probes lies right on the underside of this floor.
    _ = try live.build(.{ -3.2, -0.3, -3.7 }, .{ 3.2, 0, 5.9 }, .{ .base_color = .{ 0.5, 0.42, 0.34, 1 }, .roughness = 0.95 });
    for ([_][2][3]f32{
        .{ .{ -3.2, 2.6, -3.7 }, .{ 3.2, 2.9, 5.9 } }, .{ .{ -3.2, 0, -3.7 }, .{ -3, 2.6, 5.9 } }, .{ .{ 3, 0, -3.7 }, .{ 3.2, 2.6, 5.9 } },
        .{ .{ -3, 0, -3.7 }, .{ 3, 2.6, -3.5 } },      .{ .{ -3, 0, 5.7 }, .{ 3, 2.6, 5.9 } },
    }) |box| _ = try live.build(box[0], box[1], plaster);
    for ([_][2][3]f32{
        .{ .{ -0.1, 0.1, -3.15 }, .{ 2.1, 0.4, -2.25 } },    .{ .{ -0.1, 0.2, -3.3 }, .{ 2.1, 0.9, -3.1 } },
        .{ .{ -0.3, 0.05, -3.25 }, .{ -0.1, 0.65, -2.25 } }, .{ .{ 2.1, 0.05, -3.25 }, .{ 2.3, 0.65, -2.25 } },
    }) |box| _ = try live.build(box[0], box[1], cloth);
    _ = try live.build(.{ -0.1, 2.58, -0.9 }, .{ 0.5, 2.6, -0.3 }, panel);
    try nightIn(live, quality);
    return live;
}

/// Cells of the floor under a sofa's front edge, from its left end to its right arm.
const cells = 18;

/// How light the floor is 15 centimetres behind the front edge of a sofa that stands on arms, 10 centimetres above it: straight from the first
/// picture on, or by way of the far end of the room.
fn underSofa(quality: Quality, by_the_far_end: bool) ![cells]f64 {
    const live = try livingRoom(quality);
    defer live.deinit();
    if (by_the_far_end) {
        // From there the sofa lies outside the finest probes: those around it come anew.
        live.from = .lookingAt(math.vec3(0.4, 1.65, 4.9), math.vec3(0.2, 0.8, 0));
        try live.frames(200);
        live.from = .lookingAt(math.vec3(-0.8, 1.65, 2.8), math.vec3(-2.7, 0.4, 1.5));
        try live.frames(200);
    }
    live.from = .lookingAt(math.vec3(1.7, 0.7, -1.2), math.vec3(1.4, 0.05, -2.45));
    live.from.fov_y = math.toRadians(60);
    try live.frames(400);
    const picture = try live.shown();
    defer allocator.free(picture);
    try lab.showPictures(if (by_the_far_end) "sofa by the far end" else "sofa straight", width, height, &.{picture});
    const seen = zm.mul(live.from.viewMatrix(), live.from.projectionMatrix(@as(f32, width) / height));
    var light: [cells]f64 = @splat(0);
    for (&light, 0..) |*one, cell| for (0..6) |beside| for (0..4) |over| {
        const x = 0.3 + 0.1 * (@as(f32, @floatFromInt(cell)) + (@as(f32, @floatFromInt(beside)) + 0.5) / 6);
        const at = zm.mul(math.vec4(x, 0, -2.42 + 0.01 * @as(f32, @floatFromInt(over)), 1), seen);
        const column: usize = @intFromFloat((at[0] / at[3] * 0.5 + 0.5) * width);
        const row: usize = @intFromFloat((0.5 - at[1] / at[3] * 0.5) * height);
        for (picture[(row * width + column) * 4 ..][0..3]) |lane| one.* += @as(f64, @floatFromInt(lane)) / (6 * 4 * 3);
    };
    return light;
}

test "light_shelf: under a sofa's edge it is as dark whichever way somebody came there" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // A probe of the finest level begins in the sofa's right arm. Which ray showed it the way out was chance: it came to stand on the seat for who
    // came there straight and under it for who came from the far end of the room, and stayed there. One time the floor behind the edge had a
    // light hole 34 of 255 lighter than the other time. And none stood under the edge, so there were two more holes either way.
    for ([_]Quality{ .high, .medium, .low }) |quality| {
        const straight = try underSofa(quality, false);
        const around = try underSofa(quality, true);
        var apart: f64 = 0;
        for (straight, around) |one, other| apart = @max(apart, @abs(one - other));
        const hole = @max(lightPatch("under a sofa, straight there", &straight), lightPatch("under a sofa, by the far end", &around));
        lab.say("under a sofa at {t}: {d:.1} apart, a hole of {d:.1}\n", .{ quality, apart, hole });
        errdefer std.debug.print("under a sofa at {t}: {d:.1} of 255 apart by two ways, a light hole of {d:.1}\n", .{ quality, apart, hole });
        // A black picture is even as well.
        try testing.expect(std.mem.min(f64, &.{ std.mem.max(f64, &straight), std.mem.max(f64, &around) }) > 40);
        try testing.expect(apart < 5);
        // Farther apart, the probes leave the floor uneven by 4 either way at `medium`.
        try testing.expect(hole < @as(f64, if (quality == .high) 4 else 8));
    }
}

/// A hall ten metres across under a row of lamps, with a board along one wall and a ledge over it: right under that the probes of the finest
/// grid and those of the next say something else.
fn ledgeHall() !*Live {
    const live = try Live.init();
    errdefer live.deinit();
    const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 };
    const wood: components.MaterialComponent = .{ .base_color = .{ 0.55, 0.42, 0.3, 1 }, .roughness = 0.95 };
    for ([_]struct { [3]f32, [3]f32, components.MaterialComponent }{
        .{ .{ -18, -0.3, -5.2 }, .{ 18, 0, 5.2 }, wood },      .{ .{ -18, 2.6, -5.2 }, .{ 18, 2.9, 5.2 }, plaster },
        .{ .{ -18.2, 0, -5.2 }, .{ -18, 2.6, 5.2 }, plaster }, .{ .{ 18, 0, -5.2 }, .{ 18.2, 2.6, 5.2 }, plaster },
        .{ .{ -18, 0, -5.2 }, .{ 18, 2.6, -5 }, plaster },     .{ .{ -18, 0, 5 }, .{ 18, 2.6, 5.2 }, plaster },
        .{ .{ -18, 0.9, 4.7 }, .{ 18, 0.94, 5 }, plaster },    .{ .{ -18, 0.72, 4.1 }, .{ 18, 0.76, 4.8 }, wood },
    }) |box| _ = try live.build(box[0], box[1], box[2]);
    for (0..9) |number| {
        const at = -16 + 4 * @as(f32, @floatFromInt(number));
        _ = try live.build(.{ at - 0.25, 2.58, 1.95 }, .{ at + 0.25, 2.6, 2.45 }, panel);
    }
    try nightIn(live, .low);
    return live;
}

/// What somebody does in the middle of that hall, but for walking up to a wall.
const Moves = enum {
    back_slowly,
    aside,
    turning,

    /// How many seconds of it.
    fn long(self: Moves) f32 {
        return if (self == .back_slowly) 28 else 2.8;
    }

    /// Where they are along the hall after so many seconds, and which way they look, from along it towards the wall.
    fn after(self: Moves, seconds: f32) [2]f32 {
        const turned = 0.5 + std.math.clamp((seconds - 1.6) / 0.6, 0, 1) * std.math.degreesToRadians(100);
        return switch (self) {
            .back_slowly => .{ -0.13 * seconds, 0.5 },
            .aside => .{ -1.4 * seconds, std.math.degreesToRadians(73) },
            .turning => .{ @max(-1.4 * seconds, -1.6), turned },
        };
    }
};

/// How much the light of the wall under the ledge changes at most within a tenth of a second while somebody does that, of 255, wherever it is
/// in the picture.
fn changesFor(moves: Moves) !f64 {
    const live = try ledgeHall();
    defer live.deinit();
    var were: [7][12]f64 = undefined;
    var seen: [7][12]bool = undefined;
    var most: f64 = 0;
    var most_at: f32 = 0;
    const rest = 300;
    for (0..rest + @as(usize, @trunc(moves.long() * 60))) |picture| {
        const seconds = @as(f32, @floatFromInt(picture -| rest)) / 60;
        const along, const angle = moves.after(seconds);
        const from = math.vec3(along, 1.7, 0);
        live.from = .lookingAt(from, from + math.vec3(@cos(angle), -0.05, @sin(angle)));
        live.from.fov_y = std.math.degreesToRadians(60);
        try live.frames(1);
        if (picture + were.len < rest) continue;
        const shown = try live.shown();
        defer allocator.free(shown);
        const matrix = zm.mul(live.from.viewMatrix(), live.from.projectionMatrix(@as(f32, width) / height));
        for (&were[picture % were.len], &seen[picture % were.len], 0..) |*light, *is_seen, index| {
            const middle = 2.5 + 0.5 * @as(f32, @floatFromInt(index));
            const at = zm.mul(math.vec4(middle, 0.82, 5, 1), matrix);
            is_seen.* = at[3] > 0.1 and @abs(at[0]) < 0.92 * at[3] and @abs(at[1]) < 0.95 * at[3];
            if (!is_seen.*) continue;
            // Over a third of a metre: a texel of the light's picture more or less has little say in that.
            light.* = 0;
            for (0..8) |number| light.* += placeLight(live, shown, .{ middle + 0.04 * (@as(f32, @floatFromInt(number)) - 3.5), 0.82, 5 }, .{ 1, 0, 0 }) / 8;
            if (picture < rest) continue;
            for (1..were.len) |back| {
                const before = (picture - back) % were.len;
                if (!seen[before][index]) break;
                if (@abs(light.* - were[before][index]) <= most) continue;
                most = @abs(light.* - were[before][index]);
                most_at = seconds;
            }
        }
    }
    lab.say("`low`, {t} in a hall: a wall changes by {d:.1} of 255 at most within a tenth of a second, after {d:.1} s\n", .{ moves, most, most_at });
    return most;
}

test "light_shelf: moves: no wall gets lighter or darker at a stroke for who goes back slowly, aside, or turns" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The grid moved while the end of its part for who stands was still seen: that end jumped by up to four metres, and the wall changed by
    // 20 of 255 for who went back slowly and by 14 for who turned.
    try testing.expect(try changesFor(.back_slowly) < 10);
    try testing.expect(try changesFor(.aside) < 10);
    // Somebody who only looks round changes it as much, for what stands close by hides less of a wall that has just come into the picture: by 8
    // to 13, as chance has it, from eight places in that hall.
    try testing.expect(try changesFor(.turning) < 14);
}

test "light_shelf: rests: in a dark corner where nothing moves the light stands still" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // A texel goes half the way to what it finds in the picture it asks in. Of the same light twice that was another number by rounding, and some
    // 180 of these went up or down by one of 255 in every picture.
    for ([_]Quality{ .low, .high }) |quality| {
        const live = try livingRoom(quality);
        defer live.deinit();
        live.from = .lookingAt(math.vec3(1.2, 1.1, 0.2), math.vec3(2.6, 0.5, 3.4));
        try live.frames(500);
        const first = try live.shown();
        defer allocator.free(first);
        for (0..8) |_| {
            try live.frames(1);
            const next = try live.shown();
            defer allocator.free(next);
            try testing.expectEqualSlices(u8, first, next);
        }
    }
}
