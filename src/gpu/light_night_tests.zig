//! Who runs along a street at night sees it in the light it has. What a probe knows after its first few rays is chance
//! for the most part, and one of them that met a lit room lights no post and no patch of the dark ground
//! (docs/RENDERING.md → "How the probes learn").
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const compute = @import("compute.zig");
const headless = @import("headless.zig");
const light_picture = @import("light_picture.zig");
const support = @import("trace_test_support.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const zm = @import("zmath");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;
const Live = @import("light_follow_tests.zig").Live;
const probes_tests = @import("light_probes_tests.zig");
const lab = support.lab;
const light_probes = @import("light_probes.zig");
const shelf = @import("light_shelf_tests.zig");
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");
const trace_pass = @import("trace_pass.zig");

const testing = std.testing;
const allocator = testing.allocator;
const Quality = components.EnvironmentBouncedLight;
const width = 192;
const height = 128;

/// A place at night that somebody runs through.
const Night = struct {
    live: *Live,
    /// Metres in a second.
    speed: f32,
    /// One that can be carried.
    torch: ?Entity = null,

    /// Houses on both sides of a street, posts and masts before them, and two garages where somebody left the light on.
    fn street(quality: Quality) !Night {
        const live = try Live.init();
        errdefer live.deinit();
        const white: components.MaterialComponent = .{ .base_color = .{ 0.82, 0.8, 0.76, 1 }, .roughness = 0.95 };
        const plaster: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.73, 0.7, 1 }, .roughness = 0.95 };
        const stone: components.MaterialComponent = .{ .base_color = .{ 0.42, 0.4, 0.34, 1 }, .roughness = 0.95 };
        const panel: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95, .emissive = .{ 1, 0.85, 0.6, 1 }, .emissive_strength = 18 };
        _ = try live.build(.{ -40, -0.3, -80 }, .{ 40, 0, 20 }, stone);
        for ([_][2]f32{ .{ -9, -29.5 }, .{ 9, -19.5 } }) |middle| {
            const x, const z = middle;
            const back: f32 = if (x < 0) -2.9 else 2.9;
            _ = try live.build(.{ x - 3, 0, z - 3.5 }, .{ x + 3, 0.1, z + 3.5 }, plaster);
            _ = try live.build(.{ x - 3, 3, z - 3.5 }, .{ x + 3, 3.2, z + 3.5 }, plaster);
            _ = try live.build(.{ x + back - 0.1, 0, z - 3.5 }, .{ x + back + 0.1, 3, z + 3.5 }, plaster);
            _ = try live.build(.{ x - 3, 0, z - 3.5 }, .{ x + 3, 3, z - 3.3 }, plaster);
            _ = try live.build(.{ x - 3, 0, z + 3.3 }, .{ x + 3, 3, z + 3.5 }, plaster);
            _ = try live.build(.{ x - 0.75, 2.92, z - 0.75 }, .{ x + 0.75, 2.97, z + 0.75 }, panel);
        }
        for (0..7) |row| for ([_]f32{ -9, 9 }) |x| {
            const z = -9.5 - 10 * @as(f32, @floatFromInt(row));
            if ((x < 0 and row == 2) or (x > 0 and row == 1)) continue;
            _ = try live.build(.{ x - 3, 0, z - 3.5 }, .{ x + 3, 6, z + 3.5 }, white);
        };
        for (0..34) |number| {
            const z = -6 - 2 * @as(f32, @floatFromInt(number));
            _ = try live.build(.{ -3.05, 0, z - 0.05 }, .{ -2.95, 3, z + 0.05 }, white);
            _ = try live.build(.{ 2.97, 0, z - 0.03 }, .{ 3.03, 4, z + 0.03 }, plaster);
        }
        try darkness(live, quality);
        return .{ .live = live, .speed = 8 };
    }

    /// A corridor without a lamp, rooms on both sides of it with their doors open, and in every third of them a light.
    fn corridor(quality: Quality) !Night {
        return corridorLit(quality, 14);
    }

    /// The same with lamps as bright as this.
    fn corridorLit(quality: Quality, strength: f32) !Night {
        const live = try Live.init();
        errdefer live.deinit();
        const white: components.MaterialComponent = .{ .base_color = .{ 0.82, 0.8, 0.76, 1 }, .roughness = 0.95 };
        const wood: components.MaterialComponent = .{ .base_color = .{ 0.5, 0.42, 0.34, 1 }, .roughness = 0.95 };
        const panel: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.9, .emissive = .{ 1, 0.95, 0.85, 1 }, .emissive_strength = strength };
        const rooms = 12;
        const ends = 4 - 4 * @as(f32, rooms);
        _ = try live.build(.{ -5.4, -0.3, ends }, .{ 5.4, 0, 4 }, wood);
        _ = try live.build(.{ -5.4, 2.7, ends }, .{ 5.4, 2.9, 4 }, white);
        _ = try live.build(.{ -5.4, 0, ends - 0.2 }, .{ 5.4, 2.7, ends }, white);
        _ = try live.build(.{ -5.4, 0, 4 }, .{ 5.4, 2.7, 4.2 }, white);
        for ([_]f32{ -1, 1 }) |side| {
            _ = try live.build(.{ side * 5.3 - 0.1, 0, ends }, .{ side * 5.3 + 0.1, 2.7, 4 }, white);
            for (0..rooms) |number| {
                const z = 4 - 4 * @as(f32, @floatFromInt(number));
                const wall = side * 1.15;
                _ = try live.build(.{ wall - 0.05, 0, z - 1.5 }, .{ wall + 0.05, 2.7, z }, white);
                _ = try live.build(.{ wall - 0.05, 0, z - 4 }, .{ wall + 0.05, 2.7, z - 2.5 }, white);
                _ = try live.build(.{ wall - 0.05, 2.1, z - 2.5 }, .{ wall + 0.05, 2.7, z - 1.5 }, white);
                if (number > 0) _ = try live.build(.{ side * 3.2 - 2, 0, z - 0.05 }, .{ side * 3.2 + 2, 2.7, z + 0.05 }, white);
                if ((number + @intFromBool(side > 0)) % 3 == 1) _ = try live.build(.{ side * 3.2 - 0.5, 2.64, z - 2.5 }, .{ side * 3.2 + 0.5, 2.68, z - 1.5 }, panel);
            }
        }
        try darkness(live, quality);
        return .{ .live = live, .speed = 6 };
    }

    /// A hall with a row of pillars along both walls and three torches that burn steadily: hardly a ray meets one of them.
    fn hall(quality: Quality) !Night {
        const live = try Live.init();
        errdefer live.deinit();
        const stone: components.MaterialComponent = .{ .base_color = .{ 0.42, 0.4, 0.37, 1 }, .roughness = 0.95 };
        const floor: components.MaterialComponent = .{ .base_color = .{ 0.34, 0.32, 0.3, 1 }, .roughness = 0.95 };
        const wood: components.MaterialComponent = .{ .base_color = .{ 0.4, 0.26, 0.14, 1 }, .roughness = 0.95 };
        const flame: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95, .emissive = .{ 1, 0.5, 0.16, 1 }, .emissive_strength = 40 };
        _ = try live.build(.{ -3, -0.3, -12 }, .{ 3, 0, 8 }, floor);
        _ = try live.build(.{ -3.3, 4, -12.3 }, .{ 3.3, 4.3, 8.3 }, stone);
        _ = try live.build(.{ -3.3, 0, -12.3 }, .{ -3, 4, 8.3 }, stone);
        _ = try live.build(.{ 3, 0, -12.3 }, .{ 3.3, 4, 8.3 }, stone);
        _ = try live.build(.{ -3, 0, -12.3 }, .{ 3, 4, -12 }, stone);
        _ = try live.build(.{ -3, 0, 8 }, .{ 3, 4, 8.3 }, stone);
        for ([_]f32{ -8, -4, 0, 4 }) |z| for ([_]f32{ -2.2, 2.2 }) |x| {
            _ = try live.build(.{ x - 0.2, 0, z - 0.2 }, .{ x + 0.2, 4, z + 0.2 }, stone);
        };
        _ = try live.build(.{ 1.2, 0, -7 }, .{ 2.1, 0.6, -6.4 }, wood);
        var torches: [3]Entity = undefined;
        for ([_][2]f32{ .{ -2.75, -2 }, .{ 2.75, -6 }, .{ -2.75, -10 } }, &torches) |at, *torch| {
            torch.* = try live.build(.{ at[0] - 0.15, 2, at[1] - 0.15 }, .{ at[0] + 0.15, 2.45, at[1] + 0.15 }, flame);
        }
        try darkness(live, quality);
        live.from = .lookingAt(math.vec3(0.6, 1.65, 5.5), math.vec3(-0.5, 1.7, -6));
        live.from.fov_y = math.toRadians(50);
        return .{ .live = live, .speed = 5, .torch = torches[0] };
    }

    /// A tunnel of white rocks with a small lamp every four metres.
    fn cave(quality: Quality) !Night {
        const live = try Live.init();
        errdefer live.deinit();
        const rock: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95 };
        const floor: components.MaterialComponent = .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 0.95 };
        const lamp: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95, .emissive = .{ 1, 1, 1, 1 }, .emissive_strength = 10 };
        _ = try live.build(.{ -3.4, -0.4, -33.4 }, .{ 3.4, 0, 3.4 }, floor);
        _ = try live.build(.{ -3.4, 3.6, -33.4 }, .{ 3.4, 4, 3.4 }, rock);
        _ = try live.build(.{ -3.4, 0, -33.4 }, .{ -3, 3.6, 3.4 }, rock);
        _ = try live.build(.{ 3, 0, -33.4 }, .{ 3.4, 3.6, 3.4 }, rock);
        _ = try live.build(.{ -3, 0, -33.4 }, .{ 3, 3.6, -33 }, rock);
        _ = try live.build(.{ -3, 0, 3 }, .{ 3, 3.6, 3.4 }, rock);
        for (0..18) |row| {
            const number: f32 = @floatFromInt(row);
            const z = 2.5 - 2 * number;
            // No two of them alike.
            const uneven = [_]f32{ @sin(number * 2.3), @sin(number * 3.7 + 1), @sin(number * 5.1 + 2) };
            for ([_]f32{ -3, 3 }, uneven[0..2]) |x, by| {
                _ = try live.stand("sphere", .{ .position = math.vec3(x, 1.6 + 0.5 * by, z + 0.4 * uneven[2]), .rotation = Transform.ident.rotation, .scale = math.vec3(2.6 + 0.4 * by, 2.9 + 0.5 * uneven[2], 3 + 0.3 * by) }, rock);
            }
            _ = try live.stand("sphere", .{ .position = math.vec3(0.5 * uneven[0], 3.9, z), .rotation = Transform.ident.rotation, .scale = math.vec3(3.4, 1.5 + 0.3 * uneven[1], 2.6) }, rock);
            if (row % 2 == 0) _ = try live.build(.{ -0.25, 2.69, z - 1.75 }, .{ 0.25, 2.71, z - 1.25 }, lamp);
        }
        try darkness(live, quality);
        live.from = .lookingAt(math.vec3(0.2, 1.65, 2), math.vec3(0, 1.4, -33));
        live.from.fov_y = math.toRadians(60);
        return .{ .live = live, .speed = 0 };
    }

    /// A room by day, with a window, a table and a cupboard.
    fn room(quality: Quality) !Night {
        const live = try Live.init();
        errdefer live.deinit();
        const wall: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.78, 0.74, 1 }, .roughness = 0.95 };
        const wood: components.MaterialComponent = .{ .base_color = .{ 0.5, 0.36, 0.24, 1 }, .roughness = 0.95 };
        _ = try live.build(.{ -0.2, -0.2, -0.2 }, .{ 6.2, 0, 5.2 }, wood);
        _ = try live.build(.{ -0.2, 2.7, -0.2 }, .{ 6.2, 2.9, 5.2 }, wall);
        _ = try live.build(.{ -0.2, 0, -0.2 }, .{ 0, 2.7, 5.2 }, wall);
        _ = try live.build(.{ 6, 0, -0.2 }, .{ 6.2, 2.7, 5.2 }, wall);
        _ = try live.build(.{ 0, 0, -0.2 }, .{ 6, 2.7, 0 }, wall);
        _ = try live.build(.{ 0, 0, 5 }, .{ 2, 2.7, 5.2 }, wall);
        _ = try live.build(.{ 4, 0, 5 }, .{ 6, 2.7, 5.2 }, wall);
        _ = try live.build(.{ 2, 0, 5 }, .{ 4, 0.9, 5.2 }, wall);
        _ = try live.build(.{ 2, 2.2, 5 }, .{ 4, 2.7, 5.2 }, wall);
        _ = try live.build(.{ 2, 0.7, 1.6 }, .{ 3.6, 0.75, 2.4 }, wood);
        _ = try live.build(.{ 0, 0, 0.2 }, .{ 0.5, 2, 1.6 }, wood);
        try live.daylightFrom(quality, 200);
        live.from = .lookingAt(math.vec3(5.4, 1.65, 4.4), math.vec3(1.2, 1, 0.6));
        live.from.fov_y = math.toRadians(60);
        return .{ .live = live, .speed = 0 };
    }

    /// A closed room with a lamp under its ceiling, 6 metres wide, and what stands in it.
    fn closed(quality: Quality, wood: []const [2][3]f32, plaster: []const [2][3]f32, lamp: [2][3]f32) !Night {
        const live = try Live.init();
        errdefer live.deinit();
        const wall: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.72, 0.68, 1 }, .roughness = 0.95 };
        const brown: components.MaterialComponent = .{ .base_color = .{ 0.35, 0.28, 0.2, 1 }, .roughness = 0.95 };
        const panel: components.MaterialComponent = .{ .base_color = .{ 0, 0, 0, 1 }, .roughness = 0.95, .emissive = .{ 1, 0.85, 0.65, 1 }, .emissive_strength = 12 };
        for ([_][2][3]f32{
            .{ .{ -3.2, -0.3, -8.2 }, .{ 3.2, 0, 3.4 } }, .{ .{ -3.2, 2.7, -8.2 }, .{ 3.2, 3, 3.4 } },
            .{ .{ -3.2, 0, -8.2 }, .{ -3, 2.7, 3.4 } },   .{ .{ 3, 0, -8.2 }, .{ 3.2, 2.7, 3.4 } },
            .{ .{ -3, 0, 3.2 }, .{ 3, 2.7, 3.4 } },
        }) |box| _ = try live.build(box[0], box[1], wall);
        for (plaster) |box| _ = try live.build(box[0], box[1], wall);
        for (wood) |box| _ = try live.build(box[0], box[1], brown);
        _ = try live.build(lamp[0], lamp[1], panel);
        try darkness(live, quality);
        return .{ .live = live, .speed = 0 };
    }

    /// Whether squares of 8 pixels in a row are as light as traced, `most[0]` of 255 off it in the mean, and no two of them farther
    /// apart than traced ones by more than `most[1]`.
    fn asTraced(self: Night, name: []const u8, quality: Quality, across: u32, down: u32, squares: []const [2]usize, most: [2]f64) !bool {
        const device = try headless.sharedDevice();
        const live = self.live;
        live.target.deinit();
        live.target = try .create(device.device, across, down);
        live.renderer.path_traced = .{ .samples = 1024, .jitter = false };
        const right = blk: {
            defer live.renderer.path_traced = null;
            break :blk try headless.renderToPixels(allocator, &live.renderer, device.instance, &live.world, live.from.camera(), across, down, 0, null);
        };
        defer allocator.free(right);
        try live.frames(400);
        const picture = try live.shown();
        defer allocator.free(picture);
        var title: [80]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&title, "{s} {t}", .{ name, quality }), across, down, &.{ picture, right });
        var off: f64 = 0;
        var range: [2]f64 = undefined;
        for ([_][]const u8{ picture, right }, &range) |one, *spread| {
            var least: f64 = 255;
            var highest: f64 = 0;
            for (squares) |at| {
                const light = squareAt(one, across, at[0], at[1]);
                least = @min(least, light);
                highest = @max(highest, light);
                off += (if (one.ptr == picture.ptr) light else -light) / @as(f64, @floatFromInt(squares.len));
            }
            spread.* = highest - least;
        }
        const said = "{s}, {t}: {d:.1} of 255 off the traced picture ({d} may), its lightest and darkest place {d:.1} apart, traced {d:.1} ({d} more may)\n";
        const values = .{ name, quality, off, most[0], range[0], range[1], most[1] };
        lab.say(said, values);
        if (@abs(off) <= most[0] and range[0] <= range[1] + most[1]) return true;
        std.debug.print(said, values);
        return false;
    }

    /// How much the light of a square of 16 pixels goes up and down within a second in which nothing moves, at most, on a whole screen.
    fn restless(self: Night) !Off {
        const device = try headless.sharedDevice();
        const live = self.live;
        const wide, const high, const side = .{ 1920, 1080, 16 };
        live.target.deinit();
        live.target = try .create(device.device, wide, high);
        // What rays found lasts for eight seconds: after twenty they are all there.
        try live.frames(1200);
        const columns = wide / side;
        const Range = struct { least: u64 = std.math.maxInt(u64), most: u64 = 0 };
        const ranges = try allocator.alloc(Range, columns * (high / side));
        defer allocator.free(ranges);
        @memset(ranges, .{});
        for (0..30) |_| {
            try live.frames(2);
            const picture = try live.shown();
            defer allocator.free(picture);
            for (ranges, 0..) |*range, number| {
                var sum: u64 = 0;
                for (0..side) |down| for (0..side) |across| {
                    const pixel = ((number / columns * side + down) * wide + number % columns * side + across) * 4;
                    for (picture[pixel..][0..3]) |lane| sum += lane;
                };
                range.* = .{ .least = @min(range.least, sum), .most = @max(range.most, sum) };
            }
        }
        var off: Off = .{};
        for (ranges, 0..) |range, number| {
            const by = @as(f64, @floatFromInt(range.most - range.least)) / (side * side * 3);
            if (by > 4) off.darker += 1;
            if (by > off.lighter) off = .{ .lighter = by, .darker = off.darker, .column = number % columns * side, .row = number / columns * side };
        }
        return off;
    }

    fn darkness(live: *Live, quality: Quality) !void {
        const moon = try live.world.createEntity();
        try live.world.setComponent(moon, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-42)));
        try live.world.setComponent(moon, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.78, 1 }, .intensity = 0.03, .range = 14 });
        const sky = try live.world.createEntity();
        try live.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.0006, 0.0009, 0.0018, 1 }, .horizon_color = .{ 0.0015, 0.0018, 0.0021, 1 }, .ground_color = .{ 0.00045, 0.00045, 0.0004, 1 }, .bounced_light = quality });
    }

    /// Who runs, so many metres along the way.
    fn from(at: f32) world_renderer.EntityCamera {
        return turned(at, 0);
    }

    /// The same, turned to the right by so many degrees.
    fn turned(at: f32, degrees: f32) world_renderer.EntityCamera {
        const way = math.toRadians(degrees);
        var view: world_renderer.EntityCamera = .lookingAt(math.vec3(0, 1.65, at), math.vec3(64 * @sin(way), 1.5, at - 64 * @cos(way)));
        view.fov_y = math.toRadians(50);
        view.far = 200;
        return view;
    }

    /// How much lighter than for who stands there the worst place on the ground before the runner is, where it is, and how many
    /// squares of the whole picture are darker by more than 15 of 255.
    const Off = struct { lighter: f64 = 0, darker: f64 = 0, picture: usize = 0, column: usize = 0, row: usize = 0 };

    /// The worst of the last pictures of a second's run, with the darker squares of all of them in the mean. With `both` too light is
    /// what is lighter than a still picture and than for who stands there too.
    fn run(self: Night, starts: f32, both: bool) !Off {
        const live = self.live;
        live.from = from(starts);
        try live.frames(400);
        var seen: std.ArrayList([]u8) = .empty;
        defer {
            for (seen.items) |picture| allocator.free(picture);
            seen.deinit(allocator);
        }
        const first = 36;
        for (1..61) |number| {
            live.from = from(self.place(starts, number));
            try live.frames(1);
            if (number >= first and number % 6 == 0) try seen.append(allocator, try live.shown());
        }
        var result: Off = .{};
        for (seen.items, 0..) |picture, number| {
            live.from = from(self.place(starts, first + 6 * number));
            const right = try live.right();
            defer allocator.free(right);
            var off = apart(picture, right, right);
            if (both and off.lighter > 10) {
                try live.frames(120);
                const stood = try live.shown();
                defer allocator.free(stood);
                off = apart(picture, right, stood);
            }
            off.picture = first + 6 * number;
            const darker = result.darker + off.darker / @as(f64, @floatFromInt(seen.items.len));
            if (off.lighter > result.lighter) result = off;
            result.darker = darker;
        }
        return result;
    }

    /// How light a patch of 30 by 40 centimetres around `spot` is: of the floor, or higher up of the wall across the corridor.
    fn patchOf(view: world_renderer.EntityCamera, picture: []const u8, spot: [3]f32) f64 {
        const seen = zm.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, width) / height));
        var light: f64 = 0;
        for (0..5) |along| for (0..7) |beside| {
            const by = 0.1 * (@as(f32, @floatFromInt(along)) - 2);
            const stands_up = spot[1] > 0;
            const place_there = math.vec4(spot[0] + 0.05 * (@as(f32, @floatFromInt(beside)) - 3), spot[1] + if (stands_up) by else 0, spot[2] + if (stands_up) 0 else by, 1);
            const there = zm.mul(place_there, seen);
            const column: usize = @trunc((there[0] / there[3] * 0.5 + 0.5) * width);
            const row: usize = @trunc((0.5 - there[1] / there[3] * 0.5) * height);
            for (picture[(row * width + column) * 4 ..][0..3]) |lane| light += @floatFromInt(lane);
        };
        return light / (5 * 7 * 3);
    }

    /// The last pictures of a second's run are half a metre of the way apart. Runs from 2 and from 0 pass the same places, so one picture of who stands
    /// at each and one traced serve both, and who stands is looked at from as many places before the first as `comes_within` says.
    const run_first = 35;
    const run_pictures = 6;
    const comes_within = 3;
    const run_places = comes_within + 4 + run_pictures;

    /// Where the runner is at one of those places.
    fn runPlace(index: usize) f32 {
        return -0.5 * @as(f32, @floatFromInt(index));
    }

    /// What somebody who stands sees at each of them, or with `traced` a path-traced picture.
    fn standAt(self: Night, first: usize, traced: bool) ![run_places][]u8 {
        var all: [run_places][]u8 = @splat(&.{});
        errdefer for (all) |picture| allocator.free(picture);
        self.live.renderer.path_traced = if (traced) .{ .samples = 1024, .jitter = false } else null;
        defer self.live.renderer.path_traced = null;
        for (first..run_places) |index| {
            self.live.from = from(runPlace(index));
            all[index] = try self.live.right();
        }
        return all;
    }

    /// The place on the floor four to ten metres before a runner where their picture is farther from the traced one, too dark or too light, than the
    /// picture of who stands there, or of who stands 1.5 metres before that if it is the farther off: `off`, and how light the place is in each.
    const Late = struct { off: f64 = -255, run: f64 = 0, stands: f64 = 0, traced: f64 = 0, ahead: f32 = 0, across: f32 = 0, picture: usize = 0 };

    fn runLate(self: Night, starts: f32, later: usize, stands: *const [run_places][]u8, traced: *const [run_places][]u8) !Late {
        const live = self.live;
        live.from = from(starts);
        try live.frames(400 + later);
        var late: Late = .{};
        for (1..run_first + 5 * (run_pictures - 1) + 1) |number| {
            live.from = from(self.place(starts, number));
            try live.frames(1);
            if (number < run_first or number % 5 != 0) continue;
            const picture = try live.shown();
            defer allocator.free(picture);
            const index: usize = @intFromFloat(@round(-2 * self.place(starts, number)));
            const here = stands[index];
            for (0..13) |further| for (0..5) |aside| {
                const ahead = 4 + 0.5 * @as(f32, @floatFromInt(further));
                const across = 0.4 * (@as(f32, @floatFromInt(aside)) - 2);
                const right = floorAt(traced[index], ahead, across);
                const runs = floorAt(picture, ahead, across);
                const near = floorAt(here, ahead, across);
                const before = floorAt(stands[index - comes_within], ahead + 0.5 * comes_within, across);
                const stood = if (@abs(near - right) > @abs(before - right)) near else before;
                const off = @abs(runs - right) - @abs(stood - right);
                if (off > late.off) late = .{ .off = off, .run = runs, .stands = stood, .traced = right, .ahead = ahead, .across = across, .picture = number };
            };
        }
        return late;
    }

    /// How light 30 by 40 centimetres of the floor are in a picture, as a screen shows it, of 255: so many metres ahead and beside the middle.
    /// ⚠ The mean of the light itself: a traced picture is grainy there, and the mean of what a screen gets for grain is darker than the light.
    fn floorAt(picture: []const u8, ahead: f32, across: f32) f64 {
        var light: f64 = 0;
        for (0..5) |along| for (0..7) |aside| {
            const far = ahead + 0.1 * (@as(f32, @floatFromInt(along)) - 2);
            const beside = across + 0.05 * (@as(f32, @floatFromInt(aside)) - 3);
            // As `from` looks: 50 degrees high, from 1.65 metres, and down by 0.15 in 64.
            const scale = height / 2 / @tan(math.toRadians(25.0));
            const column: usize = @intFromFloat(width / 2 + scale * beside / far);
            const row: usize = @min(@as(usize, @intFromFloat(height / 2 + scale * (1.65 / far - 0.15 / 64.0))), height - 1);
            for (picture[(row * width + column) * 4 ..][0..3]) |lane| light += linear(lane);
        };
        light /= 5 * 7 * 3;
        return 255 * if (light <= 0.0031308) light * 12.92 else 1.055 * std.math.pow(f64, light, 1.0 / 2.4) - 0.055;
    }

    fn linear(lane: u8) f64 {
        const value = @as(f64, @floatFromInt(lane)) / 255;
        return if (value <= 0.04045) value / 12.92 else std.math.pow(f64, (value + 0.055) / 1.055, 2.4);
    }

    fn place(self: Night, starts: f32, number: usize) f32 {
        return starts - self.speed * @as(f32, @floatFromInt(number)) / 60;
    }

    /// The most a square of 8 pixels on the ground up to ten metres before the runner is lighter than it should be, and how
    /// many of 4 pixels in the whole picture are darker by more than 15. Farther off the light comes from coarser grids.
    ///
    /// Where the still picture and the one of who stands there differ there isn't one right light, and as much as they do is allowed on top:
    /// the edge of the light that bounces out of a garage lies a pixel or two elsewhere in a still picture, for who runs and for who stands. At a
    /// square where it lies that alone is up to 17 of 255, and at 1920 by 1080 nobody sees it. So this lets more through
    /// at such an edge: at 7 to 11 of the 517 squares more than 8 of 255, and at half of them 0.3 or less.
    fn apart(picture: []const u8, right: []const u8, stood: []const u8) Off {
        var off: Off = .{};
        for (0..height / 4 - 1) |row| for (0..width / 4 - 1) |column| {
            const should = @max(square(right, column, row, 8), square(stood, column, row, 8)) + between(right, stood, column, row, 8);
            const lighter = square(picture, column, row, 8) - should;
            if (row * 4 >= height * 5 / 8 and lighter > off.lighter) off = .{ .lighter = lighter, .darker = off.darker, .column = column * 4, .row = row * 4 };
            if (square(picture, column, row, 4) - square(right, column, row, 4) < -15) off.darker += 1;
        };
        return off;
    }

    fn square(picture: []const u8, column: usize, row: usize, side: usize) f64 {
        var sum: f64 = 0;
        for (row * 4..row * 4 + side) |down| for (column * 4..column * 4 + side) |across| {
            for (picture[(down * width + across) * 4 ..][0..3]) |lane| sum += @floatFromInt(lane);
        };
        return sum / @as(f64, @floatFromInt(side * side * 3));
    }

    /// How far two pictures are from each other in a square, pixel by pixel.
    fn between(one: []const u8, other: []const u8, column: usize, row: usize, side: usize) f64 {
        var sum: f64 = 0;
        for (row * 4..row * 4 + side) |down| for (column * 4..column * 4 + side) |across| {
            const at = (down * width + across) * 4;
            for (one[at..][0..3], other[at..][0..3]) |here, there| sum += @floatFromInt(@max(here, there) - @min(here, there));
        };
        return sum / @as(f64, @floatFromInt(side * side * 3));
    }

    /// Of a corridor seen with a view of 14 degrees, what is thirteen metres away and more.
    const far_end = .{ .left = 56, .right = 136, .top = 24, .bottom = 112 };

    /// How far the worst square of 24 pixels there is from what it should be, in `lighter` whichever way.
    fn worst(picture: []const u8, right: []const u8) Off {
        var off: Off = .{};
        for (far_end.top / 4..(far_end.bottom - 24) / 4 + 1) |row| for (far_end.left / 4..(far_end.right - 24) / 4 + 1) |column| {
            const by = @abs(square(picture, column, row, 24) - square(right, column, row, 24));
            if (by > off.lighter) off = .{ .lighter = by, .column = column * 4, .row = row * 4 };
        };
        return off;
    }

    /// The largest step from one square of 8 pixels there to the next.
    fn harshest(picture: []const u8) f64 {
        var most: f64 = 0;
        for (far_end.top / 8..far_end.bottom / 8) |row| for (far_end.left / 8..far_end.right / 8) |column| {
            const here = square(picture, column * 2, row * 2, 8);
            if (column + 1 < far_end.right / 8) most = @max(most, @abs(here - square(picture, column * 2 + 2, row * 2, 8)));
            if (row + 1 < far_end.bottom / 8) most = @max(most, @abs(here - square(picture, column * 2, row * 2 + 2, 8)));
        };
        return most;
    }
};

test "light_night: who runs along a dark street sees no patch and no post glow that isn't lit" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // At `low` the worst place is another one from every start of the probes' rays, by some of 255. And everywhere a strip between a mast and the
    // edge of the picture has a handful of rays, and how light it is goes by chance. So the mean of several starts counts, and each begins a
    // picture later: `turned` turns the probes' rays alone, not the far ones, and without that the starts were one throw counted several times.
    // ⚠ With one start at `medium` and `high` this test had 12.2 from 0 at `medium`, where 11.5 may, and was changed after that: the mean of two
    // may be as much as one was before, and one of them up to 16. From there, begun 0, 1, 2, 3 and 5 pictures later, it was 11.3, 2.2, 1.0, 4.8
    // and 2.0 too light (4.3 on average). While all that lamps lit had rays it was 3.6, 4.2, 5.6, 9.8 and 10.2 (6.7), and one start passed.
    const turns = [_]u16{ 0, 83, 166, 249, 332 };
    var good = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| for ([_]f32{ 2, -3, 0, -9 }) |starts| {
        const several = turns[0..if (quality == .low) turns.len else 2];
        var mean: f64 = 0;
        var most: f64 = 0;
        for (several, 0..) |turned, later| {
            const street: Night = try .street(quality);
            defer street.live.deinit();
            street.live.renderer.bounced.turned = turned;
            street.live.from = Night.from(starts);
            if (later > 0) try street.live.frames(later);
            const off = try street.run(starts, true);
            lab.say("a run at night from {d:.0}, {t}, start {d}: {d:.1} too light at {d}, {d} in picture {d}, {d:.1} squares too dark\n", .{ starts, quality, turned, off.lighter, off.column, off.row, off.picture, off.darker });
            mean += off.lighter / @as(f64, @floatFromInt(several.len));
            most = @max(most, off.lighter);
        }
        // Before a lit garage it was 69 while one ran, 52 in a still picture, 56 for who stood there and 61 path-traced: so both count.
        // Without what holds a new probe back it is up to 16.9 from the last of these places at `low`, and 11.1 with it. Other graphics cards
        // round otherwise, so there is room.
        if (mean < 11.5 and most < 16) continue;
        std.debug.print("a run at night from {d:.0}, {t}: {d:.1} too light on average, {d:.1} at most\n", .{ starts, quality, mean, most });
        good = false;
    };
    try testing.expect(good);
}

test "light_night: the far end of a dark corridor has no black and white frames" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var good = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const corridor: Night = try .corridor(quality);
        defer corridor.live.deinit();
        const live = corridor.live;
        live.from = Night.from(2);
        // So what is thirteen metres away, where only the wide grids reach, is as large as what is near.
        live.from.fov_y = math.toRadians(14);
        try live.frames(400);
        const picture = try live.shown();
        defer allocator.free(picture);
        live.renderer.path_traced = .{ .samples = 1024, .jitter = false };
        const right = try live.right();
        defer allocator.free(right);
        live.renderer.path_traced = null;
        var name: [32]u8 = undefined;
        try lab.showPictures(try std.fmt.bufPrint(&name, "corridor-{t}", .{quality}), width, height, &.{ picture, right });
        const off = Night.worst(picture, right);
        const step, const right_step = .{ Night.harshest(picture), Night.harshest(right) };
        const said = "the far end of a corridor, {t}: {d:.1} off at {d}, {d}; the harshest step is {d:.1}, traced {d:.1}\n";
        const values = .{ quality, off.lighter, off.column, off.row, step, right_step };
        lab.say(said, values);
        // Without the rays it is 25, 20 and 42 off, and with them 16, 13 and 12: at `low` the lit edges of doors a pixel wide are missing.
        if (off.lighter < 17 and step < right_step + 8) continue;
        std.debug.print(said, values);
        good = false;
    }
    try testing.expect(good);
}

test "light_night: where nothing moves the light doesn't either, in a hall by torches, a corridor, a cave and a room" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var good = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        inline for (.{ "hall", "corridor", "cave", "room" }) |name| {
            const place: Night = try @field(Night, name)(quality);
            defer place.live.deinit();
            if (comptime std.mem.eql(u8, name, "corridor")) place.live.from = Night.from(2);
            const off = try place.restless();
            const said = "a {s} at rest, {t}: {d:.1} up and down at {d}, {d} within a second, {d:.0} squares more than 4\n";
            const values = .{ name, quality, off.lighter, off.column, off.row, off.darker };
            lab.say(said, values);
            // How much of a place is hidden from its probes was known from half a second of looks, and a pillar in the hall went up and
            // down by 34: where that share was near the least that counts its light came and went.
            if (off.lighter > 4) {
                std.debug.print(said, values);
                good = false;
            }
        }
    }
    try testing.expect(good);
}

fn askedOnceMore(counted: wgpu.WGPUBuffer) !u32 {
    const lists = try support.readBuffer(allocator, u32, try headless.sharedDevice(), counted, 2);
    defer allocator.free(lists);
    return lists[1];
}

/// Something else for the card to do, on a device of its own, as another program would have it. Few long dispatches brought the loss hardly ever, many short ones do.
const Company = struct {
    device: headless.HeadlessDevice,
    turns: compute.ComputePipeline,
    sums: wgpu.WGPUBuffer,
    group: wgpu.WGPUBindGroup,

    const groups = 1024;
    const dispatches = 400;

    fn begin() !Company {
        var device = try headless.HeadlessDevice.init();
        errdefer device.deinit();
        var turns: compute.ComputePipeline = .init(device.device, "company",
            \\@group(0) @binding(0) var<storage, read_write> sums: array<u32>;
            \\@compute @workgroup_size(64)
            \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
            \\    var sum = id.x;
            \\    for (var turn = 0u; turn < 50u; turn += 1u) {
            \\        sum = sum * 1664525u + 1013904223u;
            \\    }
            \\    sums[id.x] = sum;
            \\}
        , "main", &.{compute.storageBufferEntry(0, false)});
        errdefer turns.deinit();
        const sums = compute.createStorageBuffer(device.device, "company", groups * 64 * 4) orelse return error.OutOfMemory;
        return .{ .device = device, .turns = turns, .sums = sums, .group = turns.createBindGroup(&.{compute.bufferBindGroupEntry(0, sums, groups * 64 * 4)}) };
    }

    fn work(self: *const Company) void {
        for (0..dispatches) |_| compute.ComputePass.dispatch(self.device.device, self.device.queue, &self.turns, self.group, groups, 1, 1);
    }

    fn ends(self: *const Company) void {
        _ = wgpu.wgpuDevicePoll(self.device.device, 1, null);
    }

    fn deinit(self: *Company) void {
        wgpu.wgpuBindGroupRelease(self.group);
        wgpu.wgpuBufferRelease(self.sums);
        self.turns.deinit();
        self.device.deinit();
    }
};

test "light_night: at_rest: a room where nothing moves is the same picture to the last bit, hundreds of times over" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const place: Night = try .room(.high);
    defer place.live.deinit();
    const live = place.live;
    const wide, const high = .{ 1920, 1080 };
    live.target.deinit();
    live.target = try .create(device.device, wide, high);
    try live.frames(600);
    const calm = try live.shown();
    defer allocator.free(calm);
    // How many texels ask once more with all looks, in each of the four pictures after which they all have asked.
    const counted = compute.createStorageBuffer(device.device, "light_counted", light_picture.counted_bytes) orelse return error.OutOfMemory;
    defer wgpu.wgpuBufferRelease(counted);
    live.renderer.light_picture.?.counted = counted;
    defer live.renderer.light_picture.?.counted = null;
    var usual: u32 = 0;
    for (0..4) |_| {
        try live.frames(1);
        usual = @max(usual, try askedOnceMore(counted));
    }
    // ⚠ While other programs use the card an Apple M5 lost a number for thirty-two texels at once (`clear` in light_probes.wgsl), in about one picture of two
    // hundred, and up to four dark dots stood in the room for it. Alone it lost none in a thousand pictures, so the card gets company here: 6 to 11
    // such groups were lost in each of nine runs, and so many pictures miss it less than once in a thousand times. But only if nothing else draws: beside
    // two more tests they were 5 at most in 1500 pictures, and one run of six lost none. So a Mac has to run this one alone as well
    // (`-Dtest-filter=at_rest`). Nobody has seen it on another card.
    var company: Company = try .begin();
    defer company.deinit();
    const pictures: usize = if (builtin.os.tag == .macos) 1000 else 60;
    var odd: usize = 0;
    var most: u8 = 0;
    var caught: usize = 0;
    for (0..pictures) |number| {
        company.work();
        try live.frames(1);
        caught += @intFromBool(try askedOnceMore(counted) > usual);
        const picture = try live.shown();
        defer allocator.free(picture);
        company.ends();
        if (std.mem.eql(u8, picture, calm)) continue;
        odd += 1;
        var at: usize = 0;
        var by: u8 = 0;
        for (picture, calm, 0..) |is, was, lane| {
            const off = @max(is, was) - @min(is, was);
            if (off <= by) continue;
            by = off;
            at = lane / 4;
        }
        most = @max(most, by);
        if (odd <= 4) std.debug.print("a room at rest: picture {d} is {d} off at {d}, {d}\n", .{ number, by, at % wide, at / wide });
    }
    // Told in every run there: a number above none says that a card loses it again, and that the texels which did were asked once more.
    if (builtin.os.tag == .macos or odd > 0) std.debug.print("a room at rest: {d} of {d} pictures aren't the same, by {d} at most, and in {d} a place that had lost its light asked once more\n", .{ odd, pictures, most, caught });
    try testing.expectEqual(0, odd);
}

test "light_night: moves_on: who stands in a dark corridor sees nothing jump when the finest probes move on" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Seven to eight metres before them at `low`, where the finest end, lies the light of a door. In a room lit all over nobody would see them end.
    const stands = -3;
    var good = true;
    for ([_]u16{ 0, 83, 166 }) |turned| {
        const corridor: Night = try .corridor(.low);
        defer corridor.live.deinit();
        const live = corridor.live;
        live.renderer.bounced.turned = turned;
        live.from = Night.from(stands);
        try live.frames(300);
        const probes = &live.renderer.bounced.live.?.probes;
        const low = probes.levels[0].low;
        // Where they lie as far behind as they may for who goes where they look: a step ahead, and half a millimetre later they move.
        const line = stands + (@as(f32, @floatFromInt(low[2])) - light_probes.behind * light_probes.sway[2] - probes.wantedLow(0)[2]) * probes.shape.spacing;
        try testing.expect(line < stands - 0.1);
        live.from = Night.from(line + 0.0005);
        try live.frames(12);
        try testing.expectEqual(low, probes.levels[0].low);
        live.from = Night.from(line - 0.0005);
        var before = try live.shown();
        defer allocator.free(before);
        var most: f64 = 0;
        var where: [2]usize = .{ 0, 0 };
        for (0..30) |_| {
            try live.frames(1);
            const now = try live.shown();
            // The ground alone: at the far end the rays' own grain comes and goes.
            for (height / 8..height / 4 - 1) |row| for (0..width / 4 - 1) |column| {
                const by = @abs(Night.square(now, column, row, 8) - Night.square(before, column, row, 8));
                if (by <= most) continue;
                most = by;
                where = .{ column * 4, row * 4 };
            };
            allocator.free(before);
            before = now;
        }
        const said = "who stands in a dark corridor while the finest probes move on, turned {d}: {d:.1} of 255 from one picture to the next at {d}, {d}\n";
        const values = .{ turned, most, where[0], where[1] };
        lab.say(said, values);
        try testing.expect(!std.meta.eql(low, probes.levels[0].low));
        // It is 4 with the rays' own grain, and 13 where their end goes along with them.
        if (most < 6) continue;
        std.debug.print(said, values);
        good = false;
    }
    try testing.expect(good);
}

test "light_night: stops: who runs up to a lit door and stops has the light of who stands there" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The finest probes had all of their say only three metres and more nearer than they reach, and what a runner hadn't got when they stopped
    // came over seconds: the light before a door spread over the floor while they stood, and where it was too light it stayed so.
    const ran = 90;
    // A fifth of a second later nobody sees it come any more.
    const after = 12;
    var good = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| for ([_]f32{ 0, 0, 1.5 }, [_]u16{ 0, 83, 0 }) |starts, turned| {
        const corridor: Night = try .corridor(quality);
        defer corridor.live.deinit();
        const live = corridor.live;
        live.renderer.bounced.turned = turned;
        live.from = Night.from(starts);
        try live.frames(400);
        for (1..ran + after + 1) |number| {
            live.from = Night.from(corridor.place(starts, @min(number, ran)));
            try live.frames(1);
        }
        const stopped = try live.shown();
        defer allocator.free(stopped);
        const right = try live.right();
        defer allocator.free(right);
        // Before two lit doors, and at the edge of the light of one.
        for ([_][2]f32{ .{ -0.8, -13.3 }, .{ 0.3, -14 } }) |spot| {
            const at = corridor.place(starts, ran);
            const has, const should = .{ Night.patchOf(live.from, stopped, .{ spot[0], 0, spot[1] }), Night.patchOf(live.from, right, .{ spot[0], 0, spot[1] }) };
            const said = "who ran up to a lit door from {d:.1}, {t}, turned {d}: a fifth of a second after they stop the floor {d:.1} m ahead has {d:.0} of 255, and {d:.0} for who stands there\n";
            const values = .{ starts, quality, turned, at - spot[1], has, should };
            lab.say(said, values);
            // `main` without ends of their own had up to 4. With a share that began slowly and probes that lay behind it was 17 at `high`, 19 at `medium` and 28 at `low`.
            if (@abs(has - should) < 9) continue;
            std.debug.print(said, values);
            good = false;
        }
    };
    try testing.expect(good);
}

test "light_night: turns: who runs, stops and turns right round has the light of who stands there" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The finest probes lay ahead of the run and waited three seconds before they came along: the floor before a lit door stayed 23 to 32 too dark. And
    // beside a flame the light of the wide grids was held down until they had no say any more: the end wall was dark for a second, and then a
    // third lighter at a stroke.
    const ran = 90;
    const turns = 12;
    const after = 12;
    var good = true;
    for ([_]Quality{ .low, .low, .medium, .medium, .high }, [_]f32{ 0, -0.4, 0, -0.4, 0 }, [_]u16{ 0, 83, 166, 0, 83 }) |quality, starts, begun| {
        const corridor: Night = try .corridor(quality);
        defer corridor.live.deinit();
        const live = corridor.live;
        live.renderer.bounced.turned = begun;
        live.from = Night.from(starts);
        try live.frames(400);
        const stands = corridor.place(starts, ran);
        const wall = [3]f32{ -0.8, 2.4, 4 };
        var walls: [60 - after]f64 = undefined;
        var soon: ?[]u8 = null;
        defer if (soon) |picture| allocator.free(picture);
        for (1..ran + turns + 60 + 1) |number| {
            const turned: f32 = 180 * @as(f32, @floatFromInt(std.math.clamp(number, ran, ran + turns) - ran)) / turns;
            live.from = Night.turned(corridor.place(starts, @min(number, ran)), turned);
            try live.frames(1);
            if (number == ran + turns + after) soon = try live.shown();
            if (number <= ran + turns + after) continue;
            const picture = try live.shown();
            defer allocator.free(picture);
            walls[number - (ran + turns + after + 1)] = Night.patchOf(live.from, picture, wall);
        }
        const right = try live.right();
        defer allocator.free(right);
        // The floor from four metres before them on, where the picture begins.
        var off: [2]f64 = .{ 0, 0 };
        for (0..13) |step| for ([_]f32{ -0.6, 0, 0.6 }) |x| {
            const spot = [3]f32{ x, 0, stands + 4 + 0.25 * @as(f32, @floatFromInt(step)) };
            const by = Night.patchOf(live.from, soon.?, spot) - Night.patchOf(live.from, right, spot);
            off = .{ @min(off[0], by), @max(off[1], by) };
        };
        var leaps: f64 = 0;
        for (walls[0 .. walls.len - 6], walls[6..]) |was, is| leaps = @max(leaps, @abs(is - was));
        const said = "who ran, stopped at {d:.1} and turned right round, {t}: a fifth of a second later the floor is {d:.0} to {d:.0} of 255 off, and then the end wall changes by {d:.1} in a tenth of a second at most\n";
        const values = .{ stands, quality, off[0], off[1], leaps };
        lab.say(said, values);
        if (off[0] > -12 and off[1] < 12 and leaps < 10) continue;
        std.debug.print(said, values);
        good = false;
    }
    try testing.expect(good);
}

test "light_night: who runs through a dark corridor sees the light that the rooms before them have" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const traced = traced: {
        const corridor: Night = try .corridor(.low);
        defer corridor.live.deinit();
        break :traced try corridor.standAt(Night.comes_within, true);
    };
    defer for (traced) |picture| allocator.free(picture);
    // Which rays find a lit room first is chance, so the middle of several starts counts, and each begins a picture later (the street above).
    const turns = [_]u16{ 0, 332, 1986, 83, 166 };
    var good = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        // `medium` and `high` run once and from 0 alone: the pictures of who stands take the longest there, and no start came near what may be.
        const all = quality == .low;
        const stands = stands: {
            const corridor: Night = try .corridor(quality);
            defer corridor.live.deinit();
            break :stands try corridor.standAt(if (all) 0 else Night.run_places - Night.run_pictures - Night.comes_within, false);
        };
        defer for (stands) |picture| allocator.free(picture);
        const several = turns[0..if (all) turns.len else 1];
        const ways = [_]f32{ 0, 2 };
        for (ways[0..if (all) ways.len else 1]) |starts| {
            var offs: [turns.len]f64 = undefined;
            for (several, offs[0..several.len], 0..) |turned, *off, later| {
                const corridor: Night = try .corridor(quality);
                defer corridor.live.deinit();
                corridor.live.renderer.bounced.turned = turned;
                const late = try corridor.runLate(starts, later, &stands, &traced);
                off.* = late.off;
                lab.say("late in a corridor, {t} from {d:.0}, rays {d}: {d:.1} ({d:.0}, {d:.0} standing, {d:.0} traced) {d:.1} m ahead, {d:.1} across, picture {d}\n", .{ quality, starts, turned, late.off, late.run, late.stands, late.traced, late.ahead, late.across, late.picture });
            }
            std.mem.sort(f64, offs[0..several.len], {}, std.sort.asc(f64));
            const middle = offs[several.len / 2];
            // On an AMD and an Apple card the middle start is 11.7 to 17.8 farther off at `low` (single ones 10.5 to 18.4), and 29.4 to 32.8 (28.1 to 33.0)
            // while what rays had found from afar was kept for as long as for who stands (`PROBE_FAR_WITHIN_NEARER` of light_picture.wgsl at 0).
            // ⚠ That fault shows at `low` alone. At `medium` and `high` no start was above 10.0, with it or without.
            // What becomes of the light once the runner stops or turns is in the tests named "stops" and "turns".
            const most: f64 = if (all) 24 else 12;
            if (middle < most) continue;
            std.debug.print("a run through a corridor from {d:.0}, {t}: {d:.1} of 255 farther from traced than for who stands, {d:.0} may\n", .{ starts, quality, middle, most });
            good = false;
        }
    }
    try testing.expect(good);
}

test "light_night: a door that opens and shuts far away leaves the light in the dark rooms close by as it is" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var good = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        // Whether a ray meets a lit room is chance: lamps as bright as these, and brighter ones.
        for ([_]f32{ 8, 14 }) |strength| {
            if (!try doorFarAway(quality, strength)) good = false;
        }
    }
    try testing.expect(good);
}

/// Whether every probe in the dark rooms goes on knowing the light it knew while a door 18 metres away swings open and shut in half
/// a second each, is gone at once and stands there again. A single one that takes the ray of one round for its light is a pale patch
/// on a dark wall.
fn doorFarAway(quality: Quality, strength: f32) !bool {
    const corridor: Night = try .corridorLit(quality, strength);
    defer corridor.live.deinit();
    const live = corridor.live;
    const door = try live.build(.{ 1.11, 0, -22.5 }, .{ 1.19, 2.1, -21.5 }, .{ .base_color = .{ 0.82, 0.8, 0.76, 1 }, .roughness = 0.95 });
    live.from = Night.from(-4);
    try live.frames(400);
    var worst: struct { rises: f32 = 0, before: f32 = 0, now: f32 = 0, stands: [3]f32 = @splat(0), picture: usize = 0, happens: []const u8 = "" } = .{};
    for ([_][]const u8{ "swings open", "swings shut", "vanishes", "is back" }, 0..) |happens, time| {
        const before = try probes_tests.placesOf(&live.renderer.bounced.live.?.probes);
        defer allocator.free(before);
        const gone = math.vec3(1.15, -60, -22);
        const shut = math.vec3(1.15, 1.05, -22);
        if (time >= 2) live.world.getComponentMut(door, Transform).?.position = if (time == 2) gone else shut;
        // It came up to three seconds after the door had moved.
        for (1..221) |number| {
            if (time < 2 and number <= 30) {
                const part = @as(f32, @floatFromInt(number)) / 30;
                const angle = math.toRadians(90 * if (time == 0) part else 1 - part);
                const leaf = live.world.getComponentMut(door, Transform).?;
                leaf.position = math.vec3(1.15 + 0.5 * @sin(angle), 1.05, -22.5 + 0.5 * @cos(angle));
                leaf.rotation = math.quatFromAxisAngle(math.vec3_up, angle);
            }
            try live.frames(1);
            if (number % 4 != 0) continue;
            const probes = &live.renderer.bounced.live.?.probes;
            const places = try probes_tests.placesOf(probes);
            defer allocator.free(places);
            for (places, before, 0..) |place, was, index| {
                const stands = probes_tests.standsAt(probes, index, place.offset);
                if (!inDarkRoom(stands) or was.sights <= 0 or place.sights <= 0) continue;
                const knew = was.color[0] + was.color[1] + was.color[2];
                const knows = place.color[0] + place.color[1] + place.color[2];
                const rises = knows / @max(knew, 1.0e-3);
                if (rises > worst.rises) worst = .{ .rises = rises, .before = knew, .now = knows, .stands = stands, .picture = number, .happens = happens };
            }
        }
    }
    const said = "a door 18 metres away, {t}, lamps of strength {d}: the probe at {d:.2} {d:.2} {d:.2} in a dark room knew {d:.4} and knows {d:.4}, {d:.2} times as much, {d} pictures after it {s}\n";
    const values = .{ quality, strength, worst.stands[0], worst.stands[1], worst.stands[2], worst.before, worst.now, worst.rises, worst.picture, worst.happens };
    lab.say(said, values);
    if (worst.rises < 2) return true;
    std.debug.print(said, values);
    return false;
}

/// Whether that is in one of the rooms of the corridor that have no lamp.
fn inDarkRoom(stands: [3]f32) bool {
    if (@abs(stands[0]) < 1.2 or @abs(stands[0]) > 5.2 or stands[1] < 0 or stands[1] > 2.7 or stands[2] > 4) return false;
    const number: usize = @intFromFloat((4 - stands[2]) / 4);
    return (number + @intFromBool(stands[0] > 0)) % 3 != 1;
}

/// A street at night, seen across it: the wall of a house with a sign on it and a fire before it. Three lamps stand there whose
/// heads are 40 cm wide: few rays meet one by chance.
const Lamps = struct {
    live: *Live,
    size: [2]u32,
    /// How many pixels wide and high the squares are that are held against a traced picture.
    side: u32 = 8,
    heads: [3]Entity,
    sign: Entity,
    fire: Entity,

    fn init(quality: Quality, size: [2]u32) !Lamps {
        return street(quality, size, false);
    }

    /// With `lined` ninety lamps stand in two rows instead, one on each side of who looks.
    fn street(quality: Quality, size: [2]u32, lined: bool) !Lamps {
        const live = try begin(size);
        errdefer live.deinit();
        const wall: components.MaterialComponent = .{ .base_color = .{ 0.75, 0.7, 0.62, 1 }, .roughness = 0.95 };
        const stone: components.MaterialComponent = .{ .base_color = .{ 0.4, 0.39, 0.37, 1 }, .roughness = 0.95 };
        const iron: components.MaterialComponent = .{ .base_color = .{ 0.2, 0.2, 0.2, 1 }, .roughness = 0.95 };
        _ = try live.build(.{ -40, -0.3, -60 }, .{ 40, 0, 40 }, stone);
        _ = try live.build(.{ -9, 0, -9 }, .{ 7, 7, -5 }, wall);
        _ = try live.build(.{ -1.6, 3.05, -5 }, .{ 0.4, 3.15, -4.5 }, stone);
        _ = try live.build(.{ -20, 0, 14 }, .{ 20, 8, 18 }, wall);
        var self: Lamps = .{ .live = live, .size = size, .heads = undefined, .sign = undefined, .fire = undefined };
        for (0..if (lined) 90 else self.heads.len) |number| {
            const x = if (lined) @as(f32, @floatFromInt(number / 2)) * 3 - 66 else ([_]f32{ -13, 5, 14 })[number];
            const z: f32 = if (number % 2 == 1 and lined) 9 else -1;
            _ = try live.build(.{ x - 0.05, 0, z - 0.05 }, .{ x + 0.05, 4.4, z + 0.05 }, iron);
            self.heads[number % self.heads.len] = try live.build(.{ x - 0.2, 4.4, z - 0.2 }, .{ x + 0.2, 4.5, z + 0.2 }, glowing(.{ 1, 0.85, 0.6 }, 20));
        }
        self.sign = try live.build(.{ -1.2, 2.45, -4.98 }, .{ 0, 2.75, -4.9 }, glowing(.{ 1, 0.3, 0.25 }, 0));
        self.fire = try live.build(.{ -1.45, 0.05, -3.35 }, .{ -1.15, 0.55, -3.05 }, glowing(.{ 1, 0.55, 0.2 }, 0));
        try self.dark(quality, .lookingAt(math.vec3(3.2, 1.65, 4.5), math.vec3(-0.4, 2.2, -5)));
        return self;
    }

    /// A dungeon that three flames light and nothing else: a hall of 6 x 20 metres with posts along its walls, which keep the flames from
    /// much of what is between them.
    fn dungeon(quality: Quality, size: [2]u32) !Lamps {
        const live = try begin(size);
        errdefer live.deinit();
        const rock: components.MaterialComponent = .{ .base_color = .{ 0.42, 0.4, 0.37, 1 }, .roughness = 0.95 };
        _ = try live.build(.{ -3, -0.3, -12 }, .{ 3, 0, 8 }, rock);
        _ = try live.build(.{ -3.3, 4, -12.3 }, .{ 3.3, 4.3, 8.3 }, rock);
        _ = try live.build(.{ -3.3, 0, -12.3 }, .{ -3, 4, 8.3 }, rock);
        _ = try live.build(.{ 3, 0, -12.3 }, .{ 3.3, 4, 8.3 }, rock);
        _ = try live.build(.{ -3, 0, -12.3 }, .{ 3, 4, -12 }, rock);
        _ = try live.build(.{ -3, 0, 8 }, .{ 3, 4, 8.3 }, rock);
        for ([_]f32{ -8, -4, 0, 4 }) |z| for ([_]f32{ -2.2, 2.2 }) |x| {
            _ = try live.build(.{ x - 0.2, 0, z - 0.2 }, .{ x + 0.2, 4, z + 0.2 }, rock);
        };
        var self: Lamps = .{ .live = live, .size = size, .heads = undefined, .sign = undefined, .fire = undefined };
        for (&self.heads, [_][2]f32{ .{ -2.75, -2 }, .{ 2.75, -6 }, .{ -2.75, -10 } }) |*flame, at| {
            flame.* = try live.build(.{ at[0] - 0.15, 2, at[1] - 0.15 }, .{ at[0] + 0.15, 2.45, at[1] + 0.15 }, glowing(.{ 1, 0.5, 0.16 }, 24));
        }
        try self.dark(quality, .lookingAt(math.vec3(0, 1.65, 6), math.vec3(-1.2, 1.5, -2)));
        return self;
    }

    /// By day, the shaded side of a house with a sign on it. The sun shines along it, and the ground before it, in the sun, lights the wall.
    fn shade(quality: Quality, size: [2]u32) !Lamps {
        const live = try begin(size);
        errdefer live.deinit();
        _ = try live.build(.{ -15, -0.3, -15 }, .{ 15, 0, 15 }, .{ .base_color = .{ 0.45, 0.44, 0.42, 1 }, .roughness = 0.95 });
        _ = try live.build(.{ -6, 0, -6 }, .{ 6, 5, -5 }, .{ .base_color = .{ 0.6, 0.58, 0.55, 1 }, .roughness = 0.95 });
        const sign = try live.build(.{ -1.2, 2.45, -4.98 }, .{ 0, 2.75, -4.9 }, glowing(.{ 1, 0.3, 0.25 }, 10));
        try live.daylightFrom(quality, 105);
        live.from = .lookingAt(math.vec3(3.2, 1.65, 4.5), math.vec3(-0.4, 2.2, -5));
        live.from.fov_y = math.toRadians(50.0);
        try live.rest();
        return .{ .live = live, .size = size, .heads = undefined, .sign = sign, .fire = undefined };
    }

    fn begin(size: [2]u32) !*Live {
        const live = try Live.init();
        errdefer live.deinit();
        const device = try headless.sharedDevice();
        const large = try world_renderer.ColorTarget.create(device.device, size[0], size[1]);
        live.target.deinit();
        live.target = large;
        return live;
    }

    /// Night falls over it, and all of it settles, seen from there.
    fn dark(self: *const Lamps, quality: Quality, from: world_renderer.EntityCamera) !void {
        const world = &self.live.world;
        const sky = try world.createEntity();
        try world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.0022, 0.0034, 0.0068, 1 }, .horizon_color = .{ 0.006, 0.0068, 0.008, 1 }, .ground_color = .{ 0.002, 0.002, 0.002, 1 }, .bounced_light = quality });
        const sun = try world.createEntity();
        try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 0 });
        self.live.from = from;
        self.live.from.fov_y = math.toRadians(50.0);
        try self.live.rest();
    }

    fn glowing(colour: [3]f32, strength: f32) components.MaterialComponent {
        return .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95, .emissive = .{ colour[0], colour[1], colour[2], 1 }, .emissive_strength = strength };
    }

    fn glow(self: *const Lamps, thing: Entity, strength: f32) void {
        self.live.world.getComponentMut(thing, components.MaterialComponent).?.emissive_strength = strength;
    }

    /// How much a fire has of its light in a picture.
    fn flicker(number: usize) f32 {
        const at: f32 = @floatFromInt(number);
        return 1 + 0.12 * @sin(at * 0.71) + 0.08 * @sin(at * 1.93);
    }

    /// How light the picture is, eight by eight pixels together.
    fn squares(self: *const Lamps) ![]f32 {
        const picture = try self.live.shown();
        defer allocator.free(picture);
        return self.squaresOf(picture);
    }

    /// And how light a traced picture of the same is, no number beside what glows.
    fn traced(self: *const Lamps, samples: u32) ![]f32 {
        const device = try headless.sharedDevice();
        // Unsmoothed, as the live one is: an edge of what glows would lighten the pixels beside it.
        self.live.renderer.path_traced = .{ .samples = samples, .jitter = false };
        defer self.live.renderer.path_traced = null;
        const picture = try headless.renderToPixels(allocator, &self.live.renderer, device.instance, &self.live.world, self.live.from.camera(), self.size[0], self.size[1], 0, null);
        defer allocator.free(picture);
        const light = try self.squaresOf(picture);
        // But for the squares that touch what glows: eight by eight texels have their light together, and it is too steep there.
        const across = self.size[0] / self.side;
        for (0..self.size[0] * self.size[1]) |pixel| {
            if (@min(picture[pixel * 4], picture[pixel * 4 + 1]) < 240) continue;
            const column = pixel % self.size[0] / self.side;
            const row = pixel / self.size[0] / self.side;
            for (row -| 1..@min(row + 2, self.size[1] / self.side)) |down| for (column -| 1..@min(column + 2, across)) |beside| {
                light[down * across + beside] = std.math.nan(f32);
            };
        }
        return light;
    }

    /// The same of a picture of another size, in squares of eight by eight of its pixels.
    fn tracedAs(self: *const Lamps, size: [2]u32, samples: u32) ![]f32 {
        var other = self.*;
        other.size = size;
        other.side = 8;
        return other.traced(samples);
    }

    /// Whether a square is ever this far from a traced picture of the same.
    fn wrong(self: *const Lamps, quality: Quality, what: []const u8, right: []const f32, may: [2]f32) !bool {
        const are = try self.squares();
        defer allocator.free(are);
        var most: [2]f32 = @splat(0);
        var where: [2]usize = @splat(0);
        for (are, right, 0..) |is, should, at| for (&most, &where, [2]f32{ is - should, should - is }) |*far, *place, off| {
            if (off > far.*) {
                far.* = off;
                place.* = at;
            }
        };
        const across = self.size[0] / self.side;
        const said = "at rest, {t}, {s}: {d:.1} of 255 too light at {d},{d} at most ({d} may), {d:.1} too dark at {d},{d} ({d} may)\n";
        const told = .{ quality, what, most[0], where[0] % across * self.side, where[0] / across * self.side, may[0], most[1], where[1] % across * self.side, where[1] / across * self.side, may[1] };
        lab.say(said, told);
        const bad = most[0] > may[0] or most[1] > may[1];
        if (bad) std.debug.print(said, told);
        return bad;
    }

    fn squaresOf(self: *const Lamps, picture: []const u8) ![]f32 {
        const side = self.side;
        const across = self.size[0] / side;
        const light = try allocator.alloc(f32, across * (self.size[1] / side));
        for (light, 0..) |*square, number| {
            var sum: u32 = 0;
            for (0..side * side) |pixel| {
                const at = ((number / across * side + pixel / side) * self.size[0] + number % across * side + pixel % side) * 4;
                for (picture[at..][0..3]) |lane| sum += lane;
            }
            square.* = @as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(side * side * 3));
        }
        return light;
    }

    /// Whether the wall around the sign has next to nothing of its light left 20 and 30 pictures after that went down to `strength`,
    /// and no part of it is lighter than with the sign on or darker than with it off while that comes back: blotches are.
    fn blinks(self: *const Lamps, quality: Quality, strength: f32) !bool {
        self.glow(self.sign, 10);
        try self.live.frames(300);
        const on = try self.squares();
        defer allocator.free(on);
        self.glow(self.sign, strength);
        try self.live.frames(20);
        const soon = try self.squares();
        defer allocator.free(soon);
        try self.live.frames(10);
        const later = try self.squares();
        defer allocator.free(later);
        try self.live.frames(300);
        const off = try self.squares();
        defer allocator.free(off);
        var lit: f32 = 0;
        var left: [2]f32 = @splat(0);
        for (on, soon, later, off) |was, first, second, is| {
            if (was - is < 20) continue;
            lit += was - is;
            left[0] += first - is;
            left[1] += second - is;
        }
        for (&left) |*part| part.* /= lit;
        self.glow(self.sign, 10);
        var blotch: f32 = 0;
        for (0..4) |_| {
            try self.live.frames(2);
            const back = try self.squares();
            defer allocator.free(back);
            for (back, on, off) |now, lit_up, gone| blotch = @max(blotch, now - @max(lit_up, gone), @min(lit_up, gone) - now);
        }
        const said = "a sign that goes from 10 to {d}, {t}: after 20 pictures {d:.3} of its light is left (0.1 may), after 30 {d:.3} (0.03 may); while it comes back eight by eight pixels are {d:.1} of 255 past what they are with it on or off (8 may)\n";
        const told = .{ strength, quality, left[0], left[1], blotch };
        lab.say(said, told);
        const good = left[0] <= 0.1 and left[1] <= 0.03 and blotch < 8;
        if (!good) std.debug.print(said, told);
        return good;
    }

    /// Whether eight by eight pixels are ever much lighter than once all has settled, after a change or while these flicker.
    fn patches(self: *const Lamps, quality: Quality, what: []const u8, flames: []const Entity, strength: f32, may: f32) !bool {
        var pictures: [20][]f32 = undefined;
        var held: usize = 0;
        defer for (pictures[0..held]) |one| allocator.free(one);
        for (1..121) |number| {
            for (flames, 0..) |flame, which| self.glow(flame, strength * flicker(number + which * 17));
            try self.live.frames(1);
            if (number % 6 != 0) continue;
            pictures[held] = try self.squares();
            held += 1;
        }
        for (flames) |flame| self.glow(flame, strength);
        try self.live.frames(300);
        const settled = try self.squares();
        defer allocator.free(settled);
        var most: f32 = 0;
        var when: usize = 0;
        for (pictures, 1..) |one, number| for (one, settled) |is, ends| {
            if (is - ends <= most) continue;
            most = is - ends;
            when = number * 6;
        };
        const said = "at night, {t}, {s}: eight by eight pixels are {d:.1} of 255 too light at most, in picture {d}; {d} may\n";
        lab.say(said, .{ quality, what, most, when, may });
        if (most > may) std.debug.print(said, .{ quality, what, most, when, may });
        return most > may;
    }
};

test "light_night: no patch of a street lamp's light comes and goes when a sign comes on, or beside a fire" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Whatever changes, the probes around it begin anew, and beside a fire they never get far. A ray that met a lamp's head then
    // counted for hundreds that had missed it: patches a metre or two wide, up to 171 of 255 too light, each for half a second.
    var bad = false;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const street: Lamps = try .init(quality, .{ 640, 360 });
        defer street.live.deinit();
        street.glow(street.sign, 10);
        if (try street.patches(quality, "a sign comes on", &.{}, 0, 25)) bad = true;
        if (try street.patches(quality, "a fire flickers", &.{street.fire}, 25, 25)) bad = true;
    }
    try testing.expect(!bad);
}

test "light_night: a wall under street lamps stays even when a sign on it comes on" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The probes know its light well, and few rays find much of ninety lamps. When whatever lamps lit in the open had its light from its own
    // rays, dark patches a metre wide wandered over the wall for seconds, up to 55 of 255 too dark. And what already had rays before the sign
    // came on, under its little roof, kept the light of before.
    // Along its upper edge the probes have unlike light, and it has rays. Those looked for a third of the lamps and met the others by chance, too
    // rare and too bright to count for much: 121 squares at `low` and 84 at `medium` were too dark after two seconds. So `low` may have 75: the
    // half that is left there is soft mottling on the wall between two lamps' heads, for about two seconds after the sign came on and gone at
    // rest. Every ray looked for all lamps there before, right beside them, and few rays are known so soon.
    var bad = false;
    for ([_]bool{ true, false }, [_][3]usize{ .{ 75, 20, 20 }, @splat(40) }) |lined, most| for ([_]Quality{ .low, .medium, .high }, most) |quality, may| {
        const street: Lamps = try .street(quality, .{ 1280, 720 }, lined);
        defer street.live.deinit();
        street.glow(street.sign, 10);
        var soon: [2][]f32 = undefined;
        for (&soon, [_]usize{ 24, 96 }) |*squares, pictures| {
            try street.live.frames(pictures);
            squares.* = try street.squares();
        }
        defer for (soon) |squares| allocator.free(squares);
        try street.live.frames(500);
        const settled = try street.squares();
        defer allocator.free(settled);
        var dark: [2]usize = @splat(0);
        for (soon, &dark) |squares, *count| for (squares, settled) |is, ends| {
            count.* += @intFromBool(ends - is > 10);
        };
        const said = "a wall under {s} lamps, {t}: {d} and {d} squares of eight by eight pixels are too dark by more than 10 of 255 after 24 and 120 pictures, and {d} may\n";
        const told = .{ if (lined) "ninety" else "three", quality, dark[0], dark[1], may };
        lab.say(said, told);
        if (@max(dark[0], dark[1]) <= may) continue;
        std.debug.print(said, told);
        bad = true;
    };
    try testing.expect(!bad);
}

test "light_night: flames that flicker throw no patches of their light on the walls of a dungeon" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // They are all the light there is: what changes is itself the small thing that few rays meet.
    var bad = false;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const dungeon: Lamps = try .dungeon(quality, .{ 640, 360 });
        defer dungeon.live.deinit();
        if (try dungeon.patches(quality, "flames in a dungeon", &dungeon.heads, 24, 10)) bad = true;
    }
    try testing.expect(!bad);
}

test "light_night: beside_torch: a pillar two steps from a torch changes evenly for who walks up to it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Its face looks at the torch, 1.8 metres away. That is close by the steps of the wider level and not by those of the finest: while one takes
    // over from the other the rays did too little for it, and what the wider one has too much of so near to a flame ran over the stone as a pale band.
    const face = comptime places: {
        var all: [6][3]f32 = undefined;
        for (&all, 0..) |*place, index| place.* = .{ -2.34 + 0.05 * @as(f32, @floatFromInt(index)), 1.3 + 0.15 * @as(f32, @floatFromInt(index)), -3.8 };
        break :places all;
    };
    var good = true;
    for ([_]Quality{ .low, .medium }) |quality| {
        const hall: Night = try .hall(quality);
        defer hall.live.deinit();
        const has = try shelf.walks(hall.live, .{ -0.4, 1.65, 7.5 }, .{ -0.4, 1.65, 0 }, 0, face, .{ 1, 0, 0 });
        const said = "`{t}`, up to a pillar beside a torch: changes by {d:.1} of 255 at most in a picture and {d:.1} within a tenth of a second, {d:.2} m on the way; {d:.0} to {d:.0}\n";
        const told = .{ quality, has.picture, has.tenth, has.where, has.darkest, has.lightest };
        lab.say(said, told);
        if (has.tenth < 12 and has.darkest > 20) continue;
        std.debug.print(said, told);
        good = false;
    }
    try testing.expect(good);
}

test "light_night: who walks through a hall by torches sees the light that who stands there sees" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var good = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const hall: Night = try .hall(quality);
        defer hall.live.deinit();
        const off = try hall.run(5.5, false);
        const said = "a walk through a hall by torches, {t}: {d:.1} squares too dark, {d:.1} too light at {d}, {d} in picture {d}\n";
        const values = .{ quality, off.darker, off.lighter, off.column, off.row, off.picture };
        lab.say(said, values);
        // While what is close to a flame remembered the light it had from afar for as long as for who stands, 30 to 60 squares were too dark.
        if (off.darker < 15 and off.lighter < 25) continue;
        std.debug.print(said, values);
        good = false;
    }
    try testing.expect(good);
}

test "light_night: a flame carried past a pillar and a sign that blinks leave no light behind, and no blotches" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var good = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const hall: Night = try .hall(quality);
        defer hall.live.deinit();
        const live = hall.live;
        // The pillar's side, as large as on a whole screen: it is narrow, and few rays leave from it.
        live.from = .lookingAt(live.from.pos, math.vec3(-2, 1.7, 0));
        live.from.fov_y = math.toRadians(6.33);
        live.world.getComponentMut(hall.torch.?, Transform).?.position = math.vec3(-1.5, 1.7, 2);
        try live.frames(400);
        // At a walk, and it stops a metre and a half past the pillar.
        for (1..151) |number| {
            live.world.getComponentMut(hall.torch.?, Transform).?.position = math.vec3(-1.5, 1.7, 2 - 1.4 * @as(f32, @floatFromInt(number)) / 60);
            try live.frames(1);
        }
        try live.frames(24);
        const picture = try live.shown();
        defer allocator.free(picture);
        const right = try live.right();
        defer allocator.free(right);
        var off: Night.Off = .{};
        for (0..height / 4 - 3) |row| for (0..width / 4 - 3) |column| {
            const lighter = Night.square(picture, column, row, 16) - Night.square(right, column, row, 16);
            if (lighter > off.lighter) off = .{ .lighter = lighter, .column = column * 4, .row = row * 4 };
        };
        const said = "a flame that was carried past a pillar, {t}: {d:.1} too light at {d}, {d} after 0.4 seconds\n";
        const values = .{ quality, off.lighter, off.column, off.row };
        lab.say(said, values);
        // It was forgotten as slowly as where nothing changes, and a spot 44 to 86 too light stayed there for seconds.
        if (off.lighter < 20) continue;
        std.debug.print(said, values);
        good = false;
    }
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const street: Lamps = try .init(quality, .{ 640, 360 });
        defer street.live.deinit();
        // At nothing, or as a game may leave it.
        if (!try street.blinks(quality, if (quality == .medium) 0.0001 else 0)) good = false;
    }
    try testing.expect(good);
}

test "light_night: a wall close to a flame or a sign at rest has the light a traced picture has" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // A probe right beside a flame has its light as strong as it is there. A pillar a step away took that for its own: it had an
    // almost white band as if it were a lamp, and at `low`, where no probe stood so close, the wall behind a flame was dark.
    // ⚠ Drawn as large as a small window. In a picture 320 wide the glow beside a pillar lost its top, 61 to 63 of 255 where traced it has 82, and
    // which card it was decided whether that was more than the 20 allowed. At 1280 it has 72, and nothing is more than 12 too dark. With the fault
    // above the wall beside the sign is 42 too dark at every quality, but the one behind the flames 17 at `high`: 20 would let that through.
    // Traced in few pixels with many samples each: grain is darkness once it is shown, and with 64 all was too dark.
    const drawn: [2]u32, const seen: [2]u32 = .{ .{ 1280, 736 }, .{ 320, 184 } };
    var bad = false;
    var right: [2]?[]f32 = @splat(null);
    defer for (right) |one| if (one) |light| allocator.free(light);
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        var dungeon: Lamps = try .dungeon(quality, drawn);
        defer dungeon.live.deinit();
        dungeon.side = drawn[0] / seen[0] * 8;
        if (try dungeon.wrong(quality, "flames in a dungeon", right[0] orelse blk: {
            right[0] = try dungeon.tracedAs(seen, 1024);
            break :blk right[0].?;
        }, .{ 20, 15 })) bad = true;
        var street: Lamps = try .init(quality, drawn);
        defer street.live.deinit();
        street.side = drawn[0] / seen[0] * 8;
        street.glow(street.sign, 10);
        try street.live.rest();
        if (try street.wrong(quality, "a sign in the street", right[1] orelse blk: {
            right[1] = try street.tracedAs(seen, 1024);
            break :blk right[1].?;
        }, .{ 20, 15 })) bad = true;
    }
    try testing.expect(!bad);
}

/// How light a wall of the hall by torches is in a picture, from `place` up, by `rows` of four centimetres and an eighth of a metre wide. Null where a
/// pillar stands before it or the picture ends.
fn hallWall(camera: world_renderer.EntityCamera, picture: []const u8, across: usize, down: usize, place: [3]f32, rows: usize) ?f64 {
    const x, const low, const z = place;
    for (0..41) |step| {
        const part = @as(f32, @floatFromInt(step)) / 40;
        const aside = @abs(x * part);
        const along = camera.pos[2] + (z - camera.pos[2]) * part;
        for ([_]f32{ -8, -4, 0, 4 }) |pillar| if (@abs(aside - 2.2) < 0.27 and @abs(along - pillar) < 0.27) return null;
    }
    const wide: f32 = @floatFromInt(across);
    const high: f32 = @floatFromInt(down);
    const seen = zm.mul(camera.viewMatrix(), camera.projectionMatrix(wide / high));
    var light: f64 = 0;
    for (0..rows) |up| for ([_]f32{ -0.06, 0, 0.06 }) |beside| {
        const at = zm.mul(math.vec4(x, low + 0.04 * @as(f32, @floatFromInt(up)), z + beside, 1), seen);
        const column = (at[0] / at[3] * 0.5 + 0.5) * wide;
        const row = (0.5 - at[1] / at[3] * 0.5) * high;
        if (at[3] <= 0 or column < 0 or column >= wide or row < 0 or row >= high) return null;
        for (picture[(@as(usize, @intFromFloat(row)) * across + @as(usize, @intFromFloat(column))) * 4 ..][0..3]) |lane| light += @floatFromInt(lane);
    };
    return light / @as(f64, @floatFromInt(rows * 3 * 3));
}

test "light_night: stands: the walls beside the torches of a hall are as light as traced for who stops there, without a dark strip" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Tests that walk see only what changes. Where the finest probes and the next share a wall two metres from a torch, one had an upright strip 15
    // of 255 darker than it should be, and it stayed for who stood before it.
    const across, const down = .{ 480, 272 };
    // Lighter it may be by more: the narrow shadow of a pillar is lost on all probes. At the second stop a pillar has just uncovered a strip beside the
    // next torch. It had its brighter neighbour's light, and was up to 52 too light.
    const stops = [_]struct { at: f32, lighter: f64 }{ .{ .at = 4.5, .lighter = 20 }, .{ .at = 3, .lighter = 32 }, .{ .at = 2, .lighter = 27 }, .{ .at = 1, .lighter = 23 }, .{ .at = 0, .lighter = 29 }, .{ .at = -1.5, .lighter = 24 } };
    var traced: [stops.len][]u8 = undefined;
    var known: usize = 0;
    defer for (traced[0..known]) |right| allocator.free(right);
    {
        const hall: Night = try .hall(.low);
        defer hall.live.deinit();
        const device = try headless.sharedDevice();
        for (stops) |stop| {
            hall.live.renderer.path_traced = .{ .samples = 2048 };
            traced[known] = try headless.renderToPixels(allocator, &hall.live.renderer, device.instance, &hall.live.world, Night.from(stop.at).camera(), across / 2, down / 2, 0, null);
            known += 1;
        }
    }
    var bad = false;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const hall: Night = try .hall(quality);
        defer hall.live.deinit();
        const live = hall.live;
        const device = try headless.sharedDevice();
        live.target.deinit();
        live.target = try .create(device.device, across, down);
        var at: f32 = 7.5;
        live.from = Night.from(at);
        try live.frames(400);
        for (stops, traced) |stop, right| {
            // At a run up to there, then a second on the spot.
            while (at > stop.at) {
                at = @max(at - hall.speed / 60, stop.at);
                live.from = Night.from(at);
                try live.frames(1);
            }
            try live.frames(60);
            const picture = try live.shown();
            defer allocator.free(picture);
            var darker: f64 = 0;
            var lighter: f64 = 0;
            var where: f32 = 0;
            var places: usize = 0;
            for ([_][2]f32{ .{ -3, -2 }, .{ 3, -6 }, .{ -3, -10 } }) |torch| for ([_]f32{ -1, 1 }) |side| for (12..25) |step| {
                const off = 0.125 * @as(f32, @floatFromInt(step));
                const z = torch[1] + side * off;
                if (z < -11.7) continue;
                const is = hallWall(live.from, picture, across, down, .{ torch[0], 1.1, z }, 31) orelse continue;
                const should = hallWall(live.from, right, across / 2, down / 2, .{ torch[0], 1.1, z }, 31) orelse continue;
                places += 1;
                lighter = @max(lighter, is - should);
                if (should - is <= darker) continue;
                darker = should - is;
                where = off;
            };
            const said = "who stops in a hall by torches, `{t}`, {d:.1} m along: a wall is {d:.1} of 255 darker than traced at most, {d:.2} m from a torch, and {d:.1} lighter ({d} places)\n";
            const told = .{ quality, 7.5 - stop.at, darker, where, lighter, places };
            lab.say(said, told);
            if (darker < 11.5 and lighter < stop.lighter and places >= 20) continue;
            std.debug.print(said, told);
            bad = true;
        }
    }
    try testing.expect(!bad);
}

/// The light on the wall of the hall from 1 to 1.4 m before its right torch, 1.9 to 2.3 m up, of what the test below keeps of a picture.
fn glowBeside(walls: *const [2][88][15]?f64) ?f64 {
    var light: f64 = 0;
    for (walls[1][53..56]) |column| for (column[7..10]) |has| {
        light += has orelse return null;
    };
    return light / 9;
}

test "light_night: stray: nobody who runs through a hall by torches sees a bright dot come and go on a wall" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Close to a torch a place at a run knows ten rays, and one that met the bright stone beside the flame made a dot, 40 of 255
    // lighter than before, and gone after a third of a second.
    const across, const down = .{ 1280, 720 };
    // Every third picture of two seconds, and what lasts for less than two times six of them.
    const lasts = 6;
    const eye = math.vec3(0.6, 1.65, 5.5);
    const way = zm.normalize3(math.vec3(-1.1, 0.05, -11.5));
    var bad = false;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const hall: Night = try .hall(quality);
        defer hall.live.deinit();
        const live = hall.live;
        const device = try headless.sharedDevice();
        live.target.deinit();
        live.target = try .create(device.device, across, down);
        var lights: [40][2][88][15]?f64 = undefined;
        for (0..121) |number| {
            const at = eye + way * zm.f32x4s(hall.speed * @as(f32, @floatFromInt(number)) / 60);
            live.from = .lookingAt(at, at + way);
            live.from.fov_y = math.toRadians(50);
            try live.frames(if (number == 0) 320 else 1);
            if (number == 0 or number % 3 != 0) continue;
            const picture = try live.shown();
            defer allocator.free(picture);
            for (&lights[number / 3 - 1], [_]f32{ -3, 3 }) |*wall, x| for (wall, 0..) |*column, along| for (column, 0..) |*light, up| {
                const place = [3]f32{ x, 0.5 + 0.2 * @as(f32, @floatFromInt(up)), 6 - 0.2 * @as(f32, @floatFromInt(along)) };
                light.* = hallWall(live.from, picture, across, down, place, 4);
            };
        }
        var most: f64 = 0;
        var where: [4]f32 = @splat(0);
        var places: usize = 0;
        for (lasts..lights.len - lasts) |picture| for (0..2) |wall| for (0..88) |along| for (0..15) |up| {
            const now = lights[picture][wall][along][up] orelse continue;
            const before = lights[picture - lasts][wall][along][up] orelse continue;
            const after = lights[picture + lasts][wall][along][up] orelse continue;
            places += 1;
            const dot = now - @max(before, after);
            if (dot <= most) continue;
            most = dot;
            where = .{ if (wall == 0) -3 else 3, 0.5 + 0.2 * @as(f32, @floatFromInt(up)), 6 - 0.2 * @as(f32, @floatFromInt(along)), @floatFromInt(3 * picture + 3) };
        };
        const said = "a run through a hall by torches, `{t}`: a dot of {d:.1} of 255 at {d:.1}, {d:.1}, {d:.1} in picture {d} ({d} places)\n";
        const told = .{ quality, most, where[0], where[1], where[2], where[3], places };
        lab.say(said, told);
        // And the glow of a torch stays as wide as it is. Read straight between two texels of the picture before, in every picture again, it grew
        // while somebody ran up to it: a metre before the right torch the wall got up to 27 of 255 lighter. Traced it gets 4 lighter.
        const first = glowBeside(&lights[0]);
        var rises: f64 = 0;
        var seen: usize = 0;
        for (lights[1..16]) |*picture| {
            const now = glowBeside(picture) orelse continue;
            seen += 1;
            rises = @max(rises, now - (first orelse continue));
        }
        const glow = "a run through a hall by torches, `{t}`: the wall beside a torch gets {d:.1} of 255 lighter ({d} pictures)\n";
        lab.say(glow, .{ quality, rises, seen });
        if (most < 25 and places > 1000 and rises < 12 and seen > 10 and first != null) continue;
        std.debug.print(said, told);
        std.debug.print(glow, .{ quality, rises, seen });
        bad = true;
    }
    try testing.expect(!bad);
}

test "light_night: the wall beside a pillar in a hall by torches is as light as traced, without a dark band or beads" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // A probe a hand's breadth off a slim pillar said only what lies straight before the wall: the pillar's dark side, or past it whatever
    // was there at its height. At `medium`, whose probes stand there, a dark band ran up the wall beside a light one with beads in it.
    const across, const down = .{ 480, 272 };
    // From before the pillar and from behind it, with the pixels where the bands ran, and how far apart the beads were in them.
    const places = [_]struct { name: []const u8, from: world_renderer.EntityCamera, fov_y: f32, left: [2]usize, apart: usize }{
        .{ .name = "from before it", .from = .lookingAt(math.vec3(-0.133, 1.65, -2.165), math.vec3(-1.085, 1.6, -12.12)), .fov_y = math.toRadians(50), .left = .{ 426, 446 }, .apart = 5 },
        .{ .name = "from behind it", .from = .lookingAt(math.vec3(1.2, 1.65, -9.6), math.vec3(3, 1.6, -7.4)), .fov_y = math.toRadians(60), .left = .{ 200, 222 }, .apart = 8 },
    };
    var bad = false;
    var traced: [2]?[]u8 = @splat(null);
    defer for (traced) |right| if (right) |picture| allocator.free(picture);
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const night: Night = try .hall(quality);
        defer night.live.deinit();
        const live = night.live;
        const device = try headless.sharedDevice();
        live.target.deinit();
        live.target = try .create(device.device, across, down);
        for (places, &traced) |place, *right| {
            live.from = place.from;
            live.from.fov_y = place.fov_y;
            if (right.* == null) {
                live.renderer.path_traced = .{ .samples = 1024, .jitter = false };
                defer live.renderer.path_traced = null;
                right.* = try headless.renderToPixels(allocator, &live.renderer, device.instance, &live.world, live.from.camera(), across, down, 0, null);
            }
            try live.frames(400);
            const picture = try live.shown();
            defer allocator.free(picture);
            var name: [48]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&name, "a pillar {s} {t}", .{ place.name, quality }), across, down, &.{ picture, right.*.? });
            for (place.left) |left| {
                // Squares of 8 pixels up the wall, 4 pixels apart: how far off they are in the mean, and how far the worst is from those around it.
                var light: [40]f64 = undefined;
                var off: f64 = 0;
                for (&light, 0..) |*is, number| {
                    is.* = squareAt(picture, across, left, 32 + 4 * number);
                    off += (is.* - squareAt(right.*.?, across, left, 32 + 4 * number)) / light.len;
                }
                var bead: f64 = 0;
                for (place.apart..light.len - place.apart) |number| bead = @max(bead, @abs(light[number] - (light[number - place.apart] + light[number + place.apart]) / 2));
                const said = "the wall by a pillar, {t}, {s}, at {d}: {d:.1} of 255 off the traced picture (19 may), {d:.1} between a place and those around it (4 may)\n";
                lab.say(said, .{ quality, place.name, left, off, bead });
                // `low` has no probe close to the pillar and is 16 off, with the rule for slim things or without. The bands were up to 26.
                if (@abs(off) < 19 and bead < 4) continue;
                std.debug.print(said, .{ quality, place.name, left, off, bead });
                bad = true;
            }
        }
    }
    try testing.expect(!bad);
}

test "light_night: a trunk behind a thin one close to a wall has no bars" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const across, const down = .{ 480, 272 };
    var bad = false;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        // At `low` a probe stands a hand's breadth before the thin trunk and 38 centimetres from the wall. It took that for the thin trunk
        // going on, and said only what lies straight before the other one: light bars at the heights of the probes.
        const trunks: Night = try .closed(quality, &.{
            .{ .{ -2.7, 0, -4.46 }, .{ -2.58, 2.7, -4.34 } },
            .{ .{ -2.5, 0, -5.7 }, .{ -2.3, 2.7, -5.5 } },
        }, &.{.{ .{ -3, 0, -7.2 }, .{ 3, 2.7, -7 } }}, .{ .{ 0.95, 2.04, -2.75 }, .{ 1.45, 2.16, -2.25 } });
        defer trunks.live.deinit();
        trunks.live.from = .lookingAt(math.vec3(-0.8, 1.65, -4), math.vec3(-2.9, 1.4, -4.9));
        trunks.live.from.fov_y = math.toRadians(60);
        // Down its left side, which leans in the picture.
        var side: [22][2]usize = undefined;
        for (&side, 0..) |*at, number| at.* = .{ 322 - number * 11 / 21, 26 + 10 * number };
        if (!try trunks.asTraced("a trunk behind a thin one", quality, across, down, &side, .{ 10, 7 })) bad = true;
    }
    try testing.expect(!bad);
}

test "light_night: a narrow piece of wall beside a door lights what faces it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const across, const down = .{ 480, 272 };
    var bad = false;
    for ([_]Quality{ .low, .medium, .high }, [_]f32{ -3.75, -3.6, -3.45 }) |quality, face| {
        // Here a probe stands right before the piece of wall between the corner and the door, and a chest a metre from it faces that. With the
        // corner's wall beside it that counts as slim as well, and its light stays right.
        const piece: Night = try .closed(quality, &.{.{ .{ -2.9, 0, face + 1.15 }, .{ -2.3, 1.8, face + 1.35 } }}, &.{
            .{ .{ -3, 0, -8.2 }, .{ 3, 2.7, -8 } },
            .{ .{ -3, 0, face - 0.2 }, .{ -2.6, 2.7, face } },
            .{ .{ -1.4, 0, face - 0.2 }, .{ 3, 2.7, face } },
            .{ .{ -2.6, 2.1, face - 0.2 }, .{ -1.4, 2.7, face } },
        }, .{ .{ 0.6, 2, -1.6 }, .{ 1.1, 2.12, -1.1 } });
        defer piece.live.deinit();
        piece.live.from = .lookingAt(math.vec3(-1.3, 1.5, face + 0.15), math.vec3(-2.65, 0.95, face + 1.15));
        piece.live.from.fov_y = math.toRadians(60);
        var chest: [12][2]usize = undefined;
        for (&chest, 0..) |*at, number| at.* = .{ 236, 70 + 12 * number };
        if (!try piece.asTraced("a chest before a piece of wall by a door", quality, across, down, &chest, .{ 10, 7 })) bad = true;
    }
    try testing.expect(!bad);
}

test "light_night: the end of a narrow corridor lights the post before it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const across, const down = .{ 480, 272 };
    var bad = false;
    for ([_]Quality{ .low, .medium, .high }, [_]f32{ -3.75, -3.6, -3.45 }) |quality, face| {
        // A post faces the end of a corridor 120 centimetres wide: walls beside a probe on both sides are no sign of anything slim.
        const corridor: Night = try .closed(quality, &.{.{ .{ 0.05, 0, face + 1.15 }, .{ 0.5, 1.8, face + 1.35 } }}, &.{
            .{ .{ -0.6, 0, face - 0.2 }, .{ 0.6, 2.7, face } },
            .{ .{ -0.8, 0, face - 0.2 }, .{ -0.6, 2.7, 3.2 } },
            .{ .{ 0.6, 0, face - 0.2 }, .{ 0.8, 2.7, 3.2 } },
        }, .{ .{ -0.25, 2.3, face + 2.6 }, .{ 0.25, 2.42, face + 3.1 } });
        defer corridor.live.deinit();
        corridor.live.from = .lookingAt(math.vec3(-0.45, 1.5, face + 0.2), math.vec3(0.3, 0.95, face + 1.15));
        corridor.live.from.fov_y = math.toRadians(60);
        var post: [12][2]usize = undefined;
        for (&post, 0..) |*at, number| at.* = .{ 236, 70 + 12 * number };
        if (!try corridor.asTraced("a post at the end of a corridor", quality, across, down, &post, .{ 10, 7 })) bad = true;
    }
    try testing.expect(!bad);
}

test "light_night: the wall behind a low one is even down to its edge" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const across, const down = .{ 480, 272 };
    var bad = false;
    for ([_]Quality{ .low, .medium, .high }, [_]f32{ -3.42, -3.265, -3.61 }) |quality, face| {
        // A probe stands 20 centimetres before a wall as high as the back of a sofa, which ends above it and has the floor close below, as a
        // post has a wall beside it. By its narrow cone alone the wall behind had dark patches along the low one: 19 of 255 too dark at `low`.
        const room: Night = try .closed(quality, &.{.{ .{ -3, 0, face }, .{ 3, 0.75, face + 0.4 } }}, &.{
            .{ .{ -3, 0, face - 1.2 }, .{ 3, 2.7, face - 1 } },
        }, .{ .{ -0.25, 2.3, face - 0.65 }, .{ 0.25, 2.42, face - 0.15 } });
        defer room.live.deinit();
        room.live.from = .lookingAt(math.vec3(0, 1.65, face + 1.9), math.vec3(0, 0.9, face - 1));
        room.live.from.fov_y = math.toRadians(60);
        // Along the wall behind it, half a metre up.
        var along: [12][2]usize = undefined;
        for (&along, 0..) |*at, number| at.* = .{ 100 + 24 * number, 161 };
        if (!try room.asTraced("the wall behind a low one", quality, across, down, &along, .{ 10, 7 })) bad = true;
    }
    try testing.expect(!bad);
}

test "light_night: the floor under the edge of a sofa is as dark as traced" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The probes farther in have what comes in at the sofa's front, where the lamp is, and little of that gets to the floor under its back. With
    // all of it that floor was far too light: beside a fire 62 of 255, traced 37. What comes in at a shelf's front does light the board
    // below (light_shelf_tests.zig).
    const across, const down = .{ 480, 272 };
    const room: Night = try .closed(.high, &.{ .{ .{ -1, 0.15, -2.2 }, .{ 1, 0.42, -1.4 } }, .{ .{ -1, 0.42, -1.6 }, .{ 1, 0.85, -1.4 } } }, &.{
        .{ .{ -3, 0, -5.2 }, .{ 3, 2.7, -5 } },
    }, .{ .{ -0.35, 0.05, -4.8 }, .{ 0.35, 0.65, -4.6 } });
    defer room.live.deinit();
    room.live.from = .lookingAt(math.vec3(0.2, 0.9, 0.6), math.vec3(0.2, 0, -1.6));
    room.live.from.fov_y = math.toRadians(30);
    var along: [12][2]usize = undefined;
    for (&along, 0..) |*at, number| at.* = .{ 148 + 16 * number, 132 };
    try testing.expect(try room.asTraced("the floor under a sofa", .high, across, down, &along, .{ 6, 20 }));
}

/// How light eight by eight pixels are.
fn squareAt(picture: []const u8, across: usize, left: usize, top: usize) f64 {
    var sum: f64 = 0;
    for (top..top + 8) |row| for (left..left + 8) |column| {
        for (picture[(row * across + column) * 4 ..][0..3]) |lane| sum += @floatFromInt(lane);
    };
    return sum / (8 * 8 * 3);
}

test "light_night: the wall around a sign in the shade has the light of the sunny ground before it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // A place that asks the sign has the rest of its light from the probes, and what its rays meet is the ground with the sun on it. The
    // probes have only the light that bounced to that, and there was a darker disc around the sign.
    const shade: Lamps = try .shade(.medium, .{ 320, 184 });
    defer shade.live.deinit();
    const right = try shade.traced(512);
    defer allocator.free(right);
    try testing.expect(!try shade.wrong(.medium, "a sign on a shaded wall by day", right, .{ 20, 20 }));
}

test "light_night: a closed room by day is as grey as its walls, up to the gap between a cupboard and the ceiling" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var good = true;
    var right: [Closed.views.len]?[]u8 = @splat(null);
    defer for (right) |one| if (one) |picture| allocator.free(picture);
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const live = try Closed.room(quality);
        defer live.deinit();
        for (Closed.views, &right, 0..) |view, *traced, number| {
            live.from = .lookingAt(math.vec3(view[0], 1.65, view[1]), math.vec3(view[2], 3.4, view[3]));
            live.from.fov_y = math.toRadians(60);
            try live.rest();
            const is = try live.shown();
            defer allocator.free(is);
            if (traced.* == null) {
                const device = try headless.sharedDevice();
                live.renderer.path_traced = .{ .samples = 1024, .jitter = false };
                defer live.renderer.path_traced = null;
                traced.* = try headless.renderToPixels(allocator, &live.renderer, device.instance, &live.world, live.from.camera(), width, height, 0, null);
            }
            var bluer: Closed.Worst = .{};
            var lighter: Closed.Worst = .{};
            for (0..height / 8) |row| for (0..width / 8) |column| {
                const are = Closed.colour(is, column * 8, row * 8);
                const were = Closed.colour(traced.*.?, column * 8, row * 8);
                bluer.of((are[2] - are[0]) - (were[2] - were[0]), column * 8, row * 8);
                // Not beside a lamp: its light is too steep there for eight by eight pixels.
                if (were[1] < 225) lighter.of(are[1] - were[1], column * 8, row * 8);
            };
            const said = "a closed room by day, {t}, view {d}: bluer than traced by {d:.1} of 255 at {d},{d}, and lighter by {d:.1} at {d},{d}\n";
            const values = .{ quality, number, bluer.off, bluer.column, bluer.row, lighter.off, lighter.column, lighter.row };
            lab.say(said, values);
            // The gap itself is a wide dark band when traced and a narrow one here: up to 39 lighter, no more than that.
            if (bluer.off <= 2 and lighter.off <= 42) continue;
            std.debug.print(said, values);
            good = false;
        }
    }
    try testing.expect(good);
}

test "light_night: a closed corridor by day has no ring of daylight far ahead, and none of it anywhere" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // At `medium` it passes without the look too, by a hair: there the ring shows in larger pictures only, 40 of 255 at 1280 by 720.
    var good = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        var shown: [2][Closed.along.len][]u8 = undefined;
        var made: usize = 0;
        defer for (0..made) |number| allocator.free(shown[number / Closed.along.len][number % Closed.along.len]);
        for (&shown, [_]f32{ 1, 0 }) |*pictures, sky| {
            const live = try Closed.corridor(quality, sky);
            defer live.deinit();
            for (pictures, Closed.along) |*picture, z| {
                live.from = .lookingAt(math.vec3(0.3, 1.6, z), math.vec3(0, 1.2, z - 28));
                live.from.fov_y = math.toRadians(65);
                try live.rest();
                picture.* = try live.shown();
                made += 1;
            }
        }
        for (shown[0], shown[1], Closed.along) |by_day, without, z| {
            var lighter: Closed.Worst = .{};
            for (0..height / 8) |row| for (0..width / 8) |column| {
                const is = Closed.colour(by_day, column * 8, row * 8);
                const dark = Closed.colour(without, column * 8, row * 8);
                for (is, dark) |one, other| lighter.of(one - other, column * 8, row * 8);
            };
            const said = "a closed corridor by day, {t}, from {d}: lighter than without a sky by {d:.1} of 255 at {d},{d}\n";
            const values = .{ quality, z, lighter.off, lighter.column, lighter.row };
            lab.say(said, values);
            if (lighter.off <= 3) continue;
            std.debug.print(said, values);
            good = false;
        }
    }
    try testing.expect(good);
}

/// A closed room under a bright sky, with a row of cupboards along both long walls that leave 15 to 45 cm under the ceiling, and lamps
/// between them. The probes over the roof have daylight, and none of those inside sees what is in such a gap.
const Closed = struct {
    /// Where one stands, and where one looks: x and z of each.
    const views = [_][4]f32{ .{ -1, -0.6, 1.6, -5 }, .{ 1, -0.6, -1.6, -5 }, .{ -1, -11.4, 1.6, -7 }, .{ 1, -11.4, -1.6, -7 } };

    fn room(quality: Quality) !*Live {
        const live = try Live.init();
        errdefer live.deinit();
        const white: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95 };
        const floor: components.MaterialComponent = .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 0.95 };
        const lamp: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95, .emissive = .{ 1, 1, 1, 1 }, .emissive_strength = 10 };
        _ = try live.build(.{ -3.4, -0.4, -12.4 }, .{ 3.4, 0, 0.4 }, floor);
        _ = try live.build(.{ -3.4, 3.6, -12.4 }, .{ 3.4, 4, 0.4 }, white);
        _ = try live.build(.{ -3.4, 0, -12.4 }, .{ -3, 3.6, 0.4 }, white);
        _ = try live.build(.{ 3, 0, -12.4 }, .{ 3.4, 3.6, 0.4 }, white);
        _ = try live.build(.{ -3, 0, -12.4 }, .{ 3, 3.6, -12 }, white);
        _ = try live.build(.{ -3, 0, 0 }, .{ 3, 3.6, 0.4 }, white);
        const gaps = [_]f32{ 0.15, 0.25, 0.35, 0.45 };
        for (gaps, 0..) |gap, number| {
            const z = -0.1 - 3 * @as(f32, @floatFromInt(number));
            _ = try live.build(.{ 1.6, 0, z - 2.8 }, .{ 2.95, 3.6 - gap, z }, white);
            _ = try live.build(.{ -2.95, 0, z - 2.8 }, .{ -1.9, 3.6 - gaps[gaps.len - 1 - number], z }, white);
            _ = try live.build(.{ -0.25, 2.69, z - 1.75 }, .{ 0.25, 2.71, z - 1.25 }, lamp);
        }
        const sun = try live.world.createEntity();
        try live.world.setComponent(sun, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-40)));
        try live.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.78, 1 }, .intensity = 12, .range = 14 });
        const sky = try live.world.createEntity();
        try live.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.55, 0.85, 1.7, 1 }, .horizon_color = .{ 1.5, 1.7, 2, 1 }, .ground_color = .{ 0.45, 0.42, 0.36, 1 }, .bounced_light = quality });
        return live;
    }

    /// Where one stands in the corridor, in the dark first: who had come from the lamp saw less of what daylight lay at its far end.
    const along = [_]f32{ -15, 2.5 };

    /// A corridor of 46 metres, 2.4 wide and shut at both ends, with one lamp where it begins, under a sky so many times as bright as one by
    /// day. No probe four metres from the next stands in it, and one row of them right outside its wall.
    fn corridor(quality: Quality, sky: f32) !*Live {
        const live = try Live.init();
        errdefer live.deinit();
        const white: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.95 };
        const floor: components.MaterialComponent = .{ .base_color = .{ 0.4, 0.4, 0.4, 1 }, .roughness = 0.95 };
        const lamp: components.MaterialComponent = .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.9, .emissive = .{ 1, 1, 1, 1 }, .emissive_strength = 10 };
        _ = try live.build(.{ -1.5, -0.3, -43.3 }, .{ 1.5, 0, 3.3 }, floor);
        _ = try live.build(.{ -1.5, 2.6, -43.3 }, .{ 1.5, 2.9, 3.3 }, white);
        _ = try live.build(.{ -1.5, 0, -43.3 }, .{ -1.2, 2.6, 3.3 }, white);
        _ = try live.build(.{ 1.2, 0, -43.3 }, .{ 1.5, 2.6, 3.3 }, white);
        _ = try live.build(.{ -1.2, 0, -43.3 }, .{ 1.2, 2.6, -43 }, white);
        _ = try live.build(.{ -1.2, 0, 3 }, .{ 1.2, 2.6, 3.3 }, white);
        _ = try live.build(.{ -0.3, 2.58, 1.2 }, .{ 0.3, 2.6, 1.8 }, lamp);
        const above = try live.world.createEntity();
        try live.world.setComponent(above, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.55 * sky, 0.85 * sky, 1.7 * sky, 1 }, .horizon_color = .{ 1.5 * sky, 1.7 * sky, 2 * sky, 1 }, .ground_color = .{ 0.45 * sky, 0.42 * sky, 0.36 * sky, 1 }, .bounced_light = quality });
        return live;
    }

    const Worst = struct {
        off: f32 = 0,
        column: usize = 0,
        row: usize = 0,

        fn of(self: *Worst, off: f32, column: usize, row: usize) void {
            if (off > self.off) self.* = .{ .off = off, .column = column, .row = row };
        }
    };

    /// The colour of eight by eight pixels of a picture.
    fn colour(picture: []const u8, column: usize, row: usize) [3]f32 {
        var sum: [3]f32 = @splat(0);
        for (row..row + 8) |y| for (column..column + 8) |x| {
            for (&sum, picture[(y * width + x) * 4 ..][0..3]) |*lane, one| lane.* += @as(f32, @floatFromInt(one)) / 64;
        };
        return sum;
    }
};

/// What the rays of each texel that asks have found, as the last picture left it: the light, and in the fourth lane with how many rays and how
/// long ago (`probe_far_said` in light_far_view.wgsl). The caller owns it.
fn findsOf(live: *Live, sides: *[2]u32) ![][4]f32 {
    const device = try headless.sharedDevice();
    const known = &live.renderer.light_picture.?.known[0];
    const kept = known.kept[known.turn].?;
    sides.* = kept.sides;
    const layout = trace_pass.bindGroupLayout(device.device, "night_finds", &.{
        trace_pass.textureEntry(0, wgpu.WGPUTextureViewDimension_2D, wgpu.WGPUTextureSampleType_UnfilterableFloat),
        compute.storageBufferEntry(1, false),
    });
    defer pipeline_share.releaseBindGroupLayout(layout);
    const reader = trace_pass.pipeline(device.device, "night_finds",
        \\@group(0) @binding(0) var finds: texture_2d<f32>;
        \\@group(0) @binding(1) var<storage, read_write> told: array<vec4<f32>>;
        \\@compute @workgroup_size(8, 8)
        \\fn cs_finds(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    let sides = textureDimensions(finds);
        \\    if (all(id.xy < sides)) { told[id.y * sides.x + id.x] = textureLoad(finds, id.xy, 0); }
        \\}
    , "cs_finds", &.{layout}, &.{});
    defer pipeline_share.releaseComputePipeline(reader);
    const count: usize = kept.sides[0] * kept.sides[1];
    const told = compute.createStorageBuffer(device.device, "night_finds", count * 16);
    defer trace_pass.dropBuffer(told);
    const group = trace_pass.bindGroup(device.device, "night_finds", layout, &.{ trace_pass.viewEntry(0, kept.made.view), trace_pass.bufferEntry(1, told, 0, count * 16) });
    defer wgpu.wgpuBindGroupRelease(group);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, &.{ .nextInChain = null, .label = trace_pass.text("night_finds") });
    const pass = trace_pass.begin(encoder, "night_finds");
    wgpu.wgpuComputePassEncoderSetPipeline(pass, reader);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (kept.sides[0] + 7) / 8, (kept.sides[1] + 7) / 8, 1);
    trace_pass.end(pass);
    submit.submitEncoder(device.queue, encoder, "night_finds");
    return support.readBuffer(allocator, [4]f32, device, told, count);
}

test "light_night: what a ray has found goes on in one texel alone while somebody runs" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Two beside each other had the same finds, to the last bit: 481 pairs of 27,992 at `low`, and a lucky find counted twice by that. What is left is
    // no copy: two rays that end on one wall in the moonlight bring the same, a few pairs in all these pictures.
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const street: Night = try .street(quality);
        defer street.live.deinit();
        const live = street.live;
        live.from = Night.from(-3);
        try live.frames(40);
        var have: usize = 0;
        var shared: usize = 0;
        for (1..25) |number| {
            live.from = Night.from(street.place(-3, number));
            try live.frames(1);
            var sides: [2]u32 = undefined;
            const finds = try findsOf(live, &sides);
            defer allocator.free(finds);
            for (finds, 0..) |find, at| {
                // With 33 it is no find of a ray, but what the probes say (`PROBE_FAR_PROBES`).
                const rays = @floor(find[3] / 32);
                if (rays < 1 or rays > 32 or find[0] + find[1] + find[2] <= 0) continue;
                have += 1;
                const column = at % sides[0];
                const below = at + sides[0];
                if (column + 1 < sides[0] and std.meta.eql(find, finds[at + 1])) shared += 1;
                if (below >= finds.len) continue;
                for (finds[below - @intFromBool(column > 0) .. below + 1 + @intFromBool(column + 1 < sides[0])]) |other| shared += @intFromBool(std.meta.eql(find, other));
            }
        }
        lab.say("finds that two texels have while somebody runs, {t}: {d} of {d}\n", .{ quality, shared, have });
        errdefer std.debug.print("finds that two texels have while somebody runs, {t}: {d} of {d}\n", .{ quality, shared, have });
        try testing.expect(have > 5000);
        try testing.expect(shared * 1000 < have);
    }
}

test "light_night: the outer wall of a lit garage stays dark all the time somebody runs towards it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // One ray in very many gets into the gap between the lamp of the garage across the street and its ceiling. Counted twice it made the strip
    // under the eaves as light as the garage's inside for a tenth of a second: 191 and 146 from the first two of these starts. For who stands
    // there the wall has 16 and a post before it 33, and no start without such a find had more than 36.
    // Which starts have such a find hangs on every ray before it, so after another change to the rays these three may be dark with the fault
    // there as well. What guards against it is the count of shared finds above; this is how it looks.
    var good = true;
    for (0..3) |later| {
        const street: Night = try .street(.low);
        defer street.live.deinit();
        const live = street.live;
        live.renderer.bounced.turned = @intCast(83 * later);
        live.from = Night.from(-3);
        // ⚠ Not a picture more or less: which ray goes where follows from how many there were.
        if (later > 0) try live.frames(later);
        try live.frames(400);
        for (1..61) |number| {
            live.from = Night.from(street.place(-3, number));
            try live.frames(1);
            if (number < 30) continue;
            const picture = try live.shown();
            defer allocator.free(picture);
            for ([_][3]f32{ .{ -6.9, 2.95, -26 }, .{ -6.4, 2.95, -26 }, .{ -6.9, 2.4, -26 }, .{ -6.4, 2.4, -26 }, .{ -6.9, 1.6, -26 }, .{ -6.4, 1.6, -26 } }) |spot| {
                const light = Night.patchOf(live.from, picture, spot);
                if (number % 10 == 0 or light >= 50) lab.say("the garage's wall at {d:.1} {d:.1}, start {d}, picture {d}: {d:.1}\n", .{ spot[0], spot[1], later, number, light });
                if (light < 50) continue;
                std.debug.print("the garage's wall at {d:.1} {d:.1}, start {d}, picture {d}: {d:.1} of 255\n", .{ spot[0], spot[1], later, number, light });
                good = false;
            }
        }
    }
    try testing.expect(good);
}

/// A place at night in a window as large as most have it. What is far away is a few texels wide in a small one, and nothing of this is seen there.
const window = [2]u32{ 1920, 1080 };

fn inWindow(night: Night) !Night {
    errdefer night.live.deinit();
    const device = try headless.sharedDevice();
    const target = try world_renderer.ColorTarget.create(device.device, window[0], window[1]);
    night.live.target.deinit();
    night.live.target = target;
    return night;
}

/// How light a part of such a picture is on average, of 255: from the first two of these columns and rows to before the others.
fn lightIn(picture: []const u8, across: usize, columns: [2]usize, rows: [2]usize) f64 {
    var light: f64 = 0;
    for (rows[0]..rows[1]) |row| for (picture[(row * across + columns[0]) * 4 .. (row * across + columns[1]) * 4], 0..) |lane, at| {
        if (at % 4 != 3) light += @floatFromInt(lane);
    };
    return light / @as(f64, @floatFromInt((columns[1] - columns[0]) * (rows[1] - rows[0]) * 3));
}

/// How much darker than the eight pixels before and after it a place along a lit edge is, the most of 255: for the edges that stand, for the ones that
/// lie, and how many doors that is of. Somebody looks down the dark corridor from `from`. The lamp of a room lights the edge of its door that faces
/// whoever comes, a hand's breadth wide, and the front of its sill, which is as high.
fn edgesIn(picture: []const u8, from: f32) struct { f64, f64, usize } {
    const focal = @as(f32, window[1]) / 2 / @tan(math.toRadians(30));
    const middle = [2]f32{ window[0] / 2, window[1] / 2 };
    var stands: f64 = 0;
    var lies: f64 = 0;
    var doors: usize = 0;
    for ([_]f32{ -1, 1 }) |side| for (0..12) |room| {
        if (!lampBehind(side, room)) continue;
        const away = from - doorEnds(room);
        if (away < 4 or away > 30) continue;
        doors += 1;
        const columns = pixelsOf(middle[0] + focal * (side * 1.15 - 0.03) / away, middle[0] + focal * (side * 1.15 + 0.03) / away);
        const upright = pixelsOf(middle[1] - focal * 0.35 / away, @min(middle[1] + focal * 1.5 / away, window[1] - 1));
        for (upright[0] + 8..upright[1] - 8) |row| {
            const around = lightIn(picture, window[0], columns, .{ row - 8, row + 9 });
            stands = @max(stands, around - lightIn(picture, window[0], columns, .{ row, row + 1 }));
        }
        const rows = pixelsOf(middle[1] + focal * 1.57 / away, middle[1] + focal * 1.63 / away);
        if (rows[1] >= window[1]) continue;
        const across = pixelsOf(middle[0] - focal * 0.9 / away, middle[0] + focal * 0.9 / away);
        for (across[0] + 8..across[1] - 8) |column| {
            const around = lightIn(picture, window[0], .{ column - 8, column + 9 }, rows);
            lies = @max(lies, around - lightIn(picture, window[0], .{ column, column + 1 }, rows));
        }
    };
    return .{ stands, lies, doors };
}

fn pixelsOf(begins: f32, ends: f32) [2]usize {
    const first: usize = @intFromFloat(@round(begins));
    return .{ first, @max(first + 1, @as(usize, @intFromFloat(@round(ends)))) };
}

/// Whether a lamp burns in this room of the corridor, and where its door ends for who comes.
fn lampBehind(side: f32, room: usize) bool {
    return (room + @intFromBool(side > 0)) % 3 == 1;
}

fn doorEnds(room: usize) f32 {
    return 1.5 - 4 * @as(f32, @floatFromInt(room));
}

test "light_night: who runs down a dark corridor sees the lit edges of the doors far ahead whole" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Twenty metres away an edge is a texel of the light wide, and half of that is out of sight in every picture. While it kept no more than six rays for
    // that, single rows of it were up to 22 of 255 darker than those around them at `medium`, and it fell into light and dark pieces. At `low` such an
    // edge is narrower than a texel, and never even.
    var good = true;
    for ([_]Quality{ .medium, .high }) |quality| {
        const corridor: Night = try inWindow(try .corridor(quality));
        defer corridor.live.deinit();
        const live = corridor.live;
        for ([_]f32{ -1, 1 }) |side| for (0..12) |room| {
            if (!lampBehind(side, room)) continue;
            const ends = doorEnds(room);
            _ = try live.build(.{ -1.1, 0, ends - 0.1 }, .{ 1.1, 0.1, ends }, .{ .base_color = .{ 0.82, 0.8, 0.76, 1 }, .roughness = 0.95 });
        };
        for (0..41) |number| {
            const from = 1 - 0.05 * @as(f32, @floatFromInt(number));
            live.from = .lookingAt(math.vec3(0, 1.65, from), math.vec3(0, 1.65, from - 64));
            live.from.fov_y = math.toRadians(60);
            try live.frames(if (number == 0) 300 else 1);
            if (number == 0 or number % 5 != 0) continue;
            const picture = try live.shown();
            defer allocator.free(picture);
            const stands, const lies, const doors = edgesIn(picture, from);
            const told = "the lit edges of {d} doors down a corridor, `{t}`, picture {d}: {d:.1} of 255 darker in one place than around it where they stand, {d:.1} where they lie\n";
            lab.say(told, .{ doors, quality, number, stands, lies });
            if (@max(stands, lies) < 10 and doors >= 4) continue;
            std.debug.print(told, .{ doors, quality, number, stands, lies });
            good = false;
        }
    }
    try testing.expect(good);
}

/// Somebody who runs down the dark corridor, and in 24 pictures from the 50th on turns round the edge of a lit room's door into it.
fn turnsIn(number: usize) world_renderer.EntityCamera {
    const before = 50;
    const turns = 24;
    const at: f32 = @floatFromInt(number);
    const reach = turns * 0.05 / (std.math.pi / 2.0);
    const along = std.math.clamp((at - before) / turns, 0, 1) * std.math.pi / 2.0;
    const x = -0.4 * reach * (1 - @cos(along));
    const z = @max(1 - 0.05 * at, -1.5) - 0.65 * reach * @sin(along);
    var view: world_renderer.EntityCamera = .lookingAt(math.vec3(x, 1.65, z), math.vec3(x - 64 * @sin(along), 1.5, z - 64 * @cos(along)));
    view.fov_y = math.toRadians(60);
    view.far = 200;
    return view;
}

test "light_night: who turns into a lit room sees the lit edges of the doors behind come back whole" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // While one turns an edge three pixels wide falls between two texels of `low` in one picture and is back in the next. It knows a ray or two then, and
    // when the first that found less than the probes say had it all, up to four tenths of them were dark for five pictures.
    const watched = [_]usize{ 57, 59, 60 };
    const stands: Night = try inWindow(try .corridor(.low));
    defer stands.live.deinit();
    stands.live.from = turnsIn(watched[0]);
    try stands.live.frames(300);
    var right: [watched.len][]u8 = @splat(&.{});
    defer for (right) |picture| allocator.free(picture);
    for (watched, &right) |number, *picture| {
        stands.live.from = turnsIn(number);
        try stands.live.frames(120);
        picture.* = try stands.live.shown();
    }
    const corridor: Night = try inWindow(try .corridor(.low));
    defer corridor.live.deinit();
    const live = corridor.live;
    var good = true;
    for (0..watched[watched.len - 1] + 1) |number| {
        live.from = turnsIn(number);
        try live.frames(if (number == 0) 320 else 1);
        const which = std.mem.indexOfScalar(usize, &watched, number) orelse continue;
        const picture = try live.shown();
        defer allocator.free(picture);
        const dark, const all = darkOfEdges(right[which], picture);
        const told = "the lit edges behind who turns into a room, picture {d}: {d:.1} % of {d} pixels are much darker than for who stands\n";
        const percent = 100 * @as(f64, @floatFromInt(dark)) / @as(f64, @floatFromInt(@max(all, 1)));
        lab.say(told, .{ number, percent, all });
        if (percent < 20 and all > 500) continue;
        std.debug.print(told, .{ number, percent, all });
        good = false;
    }
    try testing.expect(good);
}

/// How many pixels of the thin light edges in `right` are less than six tenths as light in `picture`, and how many they are: what is light in a row for
/// eight pixels at most.
fn darkOfEdges(right: []const u8, picture: []const u8) [2]usize {
    var dark: usize = 0;
    var all: usize = 0;
    for (200..window[1] - 180) |row| {
        var begins: usize = 0;
        for (0..window[0]) |column| {
            const pixel = [2][2]usize{ .{ column, column + 1 }, .{ row, row + 1 } };
            if (lightIn(right, window[0], pixel[0], pixel[1]) > 90) continue;
            const wide = column - begins;
            if (wide > 0 and wide <= 8 and begins > 0) for (begins..column) |one| {
                all += 1;
                const is = lightIn(picture, window[0], .{ one, one + 1 }, pixel[1]);
                if (is < 0.6 * lightIn(right, window[0], .{ one, one + 1 }, pixel[1])) dark += 1;
            };
            begins = column + 1;
        }
    }
    return .{ dark, all };
}

test "light_night: what a post uncovers of the dark wall behind a lit garage is dark at once" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // The probes have the garage's light on the other side of its back wall too. Believed until enough rays said something else, they had the strip
    // beside the post as light as the garage for a picture, and then light dabs on it for eight more: 83 to 116 of 255 over what is there.
    const watched = [_]usize{ 55, 56, 57, 58 };
    const stands: Night = try inWindow(try .street(.low));
    defer stands.live.deinit();
    stands.live.from = Night.from(stands.place(-3, watched[0]));
    try stands.live.frames(300);
    var right: [watched.len][]u8 = @splat(&.{});
    defer for (right) |picture| allocator.free(picture);
    for (watched, &right) |number, *picture| {
        stands.live.from = Night.from(stands.place(-3, number));
        try stands.live.frames(120);
        picture.* = try stands.live.shown();
    }
    var good = true;
    for ([_]u16{ 0, 83, 166 }) |turned| {
        const street: Night = try inWindow(try .street(.low));
        defer street.live.deinit();
        const live = street.live;
        live.renderer.bounced.turned = turned;
        live.from = Night.from(-3);
        try live.frames(400);
        for (1..watched[watched.len - 1] + 1) |number| {
            live.from = Night.from(street.place(-3, number));
            try live.frames(1);
            const index = std.mem.indexOfScalar(usize, &watched, number) orelse continue;
            const picture = try live.shown();
            defer allocator.free(picture);
            // From the corner of the house before it to the post, in the picture's columns: it gets wider by four pixels in each.
            const scale = window[1] / 2 / @tan(math.toRadians(25.0));
            const at = -street.place(-3, number);
            const strip = [2]usize{ @ceil(window[0] / 2 + scale * 6 / (26 - at)), @floor(window[0] / 2 + scale * 2.97 / (18.03 - at)) };
            var most: f64 = -255;
            var where: usize = 0;
            for (0..50) |step| {
                const rows = [2]usize{ 240 + step * 8, 248 + step * 8 };
                const over = lightIn(picture, window[0], strip, rows) - lightIn(right[index], window[0], strip, rows);
                if (over > most) where = rows[0];
                most = @max(most, over);
            }
            const said = "the dark wall beside a post, columns {d} to {d}, picture {d}, turned {d}: {d:.0} of 255 too light at row {d}\n";
            const values = .{ strip[0], strip[1], number, turned, most, where };
            lab.say(said, values);
            if (most < 50) continue;
            std.debug.print(said, values);
            good = false;
        }
    }
    try testing.expect(good);
}

test "light_night: round the corner of a lit room the dark corridor comes into view without the light of the rooms beside it" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // Rays told its light, a few for each row of the floor, and where they hadn't yet the probes did, which stand in the lit rooms: for a tenth of
    // a second it was full of stripes and white spots, 167 or 168 squares in these four pictures.
    const way = struct {
        /// Out of the room, and in 24 pictures round the corner of its door.
        fn from(number: usize) world_renderer.EntityCamera {
            const before = 58;
            const turns = 24;
            const at: f32 = @floatFromInt(number);
            const reach = turns * 0.05 / (std.math.pi / 2.0);
            const along = std.math.clamp((at - before) / turns, 0, 1) * std.math.pi / 2.0;
            const x = if (number <= before) -3.2 + 0.05 * at else -0.3 + 0.4 * reach * @sin(along);
            const z = -2 - reach * (1 - @cos(along));
            const looks = std.math.pi / 2.0 - along;
            var view: world_renderer.EntityCamera = .lookingAt(math.vec3(x, 1.65, z), math.vec3(x + 64 * @sin(looks), 1.5, z - 64 * @cos(looks)));
            view.fov_y = math.toRadians(60);
            view.far = 200;
            return view;
        }
    };
    const begins = 40;
    const watched = [_]usize{ 70, 71, 72, 73 };
    const stands: Night = try inWindow(try .corridor(.low));
    defer stands.live.deinit();
    stands.live.from = way.from(watched[0]);
    try stands.live.frames(300);
    var right: [watched.len][]u8 = @splat(&.{});
    defer for (right) |picture| allocator.free(picture);
    for (watched, &right) |number, *picture| {
        stands.live.from = way.from(number);
        try stands.live.frames(120);
        picture.* = try stands.live.shown();
    }
    var good = true;
    for ([_]u16{ 0, 83, 166 }) |turned| {
        const corridor: Night = try inWindow(try .corridor(.low));
        defer corridor.live.deinit();
        const live = corridor.live;
        live.renderer.bounced.turned = turned;
        live.from = way.from(begins);
        try live.frames(400);
        var light: usize = 0;
        for (begins + 1..watched[watched.len - 1] + 1) |number| {
            live.from = way.from(number);
            try live.frames(1);
            const index = std.mem.indexOfScalar(usize, &watched, number) orelse continue;
            const picture = try live.shown();
            defer allocator.free(picture);
            var here: usize = 0;
            for (0..window[1] / 8) |row| for (0..window[0] / 8) |column| {
                const has, const should = .{ lightIn(picture, window[0], .{ column * 8, column * 8 + 8 }, .{ row * 8, row * 8 + 8 }), lightIn(right[index], window[0], .{ column * 8, column * 8 + 8 }, .{ row * 8, row * 8 + 8 }) };
                here += @intFromBool(should <= 60 and has - should > 30);
            };
            lab.say("round the corner into a dark corridor, picture {d}, turned {d}: {d} dark squares are too light\n", .{ number, turned, here });
            light += here;
        }
        if (light <= 100) continue;
        std.debug.print("round the corner into a dark corridor, turned {d}: {d} dark squares are more than 30 of 255 too light in four pictures, 100 may\n", .{ turned, light });
        good = false;
    }
    try testing.expect(good);
}

/// How much darker a row of something lit is than the ones above and below it, the most of 255. A texel of the light is two pixels high.
fn barsIn(picture: []const u8, across: usize, columns: [2]usize, rows: [2]usize) f64 {
    var most: f64 = 0;
    for (columns[0]..columns[1]) |column| for (rows[0] + 2..rows[1] - 2) |row| {
        var light: [3]f64 = undefined;
        for (&light, [_]usize{ row - 2, row, row + 2 }) |*has, at| has.* = lightIn(picture, across, .{ column, column + 1 }, .{ at, at + 1 });
        // Else a post stands before it, or the edge of the roof.
        if (@min(light[0], light[2]) >= 100) most = @max(most, @min(light[0], light[2]) - light[1]);
    };
    return most;
}

test "light_night: what a post uncovers of a wall that a garage lights is as light at once as where somebody stands" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    // What has just come into view is no lighter than the same surface right beside it. Said by others that were new as well it left a lit strip of a
    // house black, half as light as it should be. And with its rays shared farther around the edge of a garage's lit floor was too dark by a quarter.
    // Nor has it bars: where the ones right beside it were not believed every second row of a garage between two posts was dark, by up to 134 of 255.
    const Spot = struct { number: usize, columns: [2]usize, rows: [2]usize, most: f64 };
    const spots = [_]Spot{ .{ .number = 36, .columns = .{ 128, 132 }, .rows = .{ 56, 72 }, .most = 17 }, .{ .number = 60, .columns = .{ 172, 176 }, .rows = .{ 80, 84 }, .most = 32 } };
    const stands: Night = try .street(.low);
    defer stands.live.deinit();
    stands.live.from = Night.from(stands.place(2, spots[0].number));
    try stands.live.frames(300);
    var right: [spots.len]f64 = undefined;
    for (spots, &right) |spot, *light| {
        stands.live.from = Night.from(stands.place(2, spot.number));
        try stands.live.frames(120);
        const picture = try stands.live.shown();
        defer allocator.free(picture);
        light.* = lightIn(picture, width, spot.columns, spot.rows);
    }
    var good = true;
    for ([_]u16{ 0, 1, 83, 166 }) |turned| {
        const street: Night = try .street(.low);
        defer street.live.deinit();
        const live = street.live;
        live.renderer.bounced.turned = turned;
        live.from = Night.from(2);
        try live.frames(400);
        for (1..spots[spots.len - 1].number + 1) |number| {
            live.from = Night.from(street.place(2, number));
            try live.frames(1);
            if (number >= 48) {
                const picture = try live.shown();
                defer allocator.free(picture);
                const bars = barsIn(picture, width, .{ 50, 90 }, .{ 50, 81 });
                const told = "what a post uncovers of a lit garage, picture {d}, turned {d}: a row is {d:.0} of 255 darker than those beside it\n";
                lab.say(told, .{ number, turned, bars });
                if (bars > 30) {
                    std.debug.print(told, .{ number, turned, bars });
                    good = false;
                }
            }
            for (spots, right) |spot, light| {
                if (spot.number != number) continue;
                const picture = try live.shown();
                defer allocator.free(picture);
                const has = lightIn(picture, width, spot.columns, spot.rows);
                const said = "what a post uncovers of something lit, picture {d}, turned {d}: {d:.0} of 255, and {d:.0} where somebody stands\n";
                lab.say(said, .{ number, turned, has, light });
                if (light - has <= spot.most) continue;
                std.debug.print(said, .{ number, turned, has, light });
                good = false;
            }
        }
    }
    try testing.expect(good);
}
