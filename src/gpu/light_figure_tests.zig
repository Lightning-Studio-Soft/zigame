//! The bounced light on somebody (docs/RENDERING.md → "Bounced light"). For rays a character is a ball around each of
//! their joints, thicker than what it stands for, so their skin lies inside of it: where a texel sends out rays of its own
//! those have to get out of there.
const std = @import("std");
const headless = @import("headless.zig");
const live_tests = @import("light_follow_tests.zig");
const support = @import("trace_test_support.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const lab = support.lab;

const testing = std.testing;
const allocator = testing.allocator;
const Live = live_tests.Live;
const Quality = components.EnvironmentBouncedLight;

const across: usize = 160;
const down: usize = 184;
const squares = across / 8 * (down / 8);

/// Who stands there, how far up their middle is, and from where one looks at them.
const Figure = struct {
    name: []const u8,
    mesh: []const u8,
    scale: f32,
    eye: math.Vec,
    middle: math.Vec,
};
const figures = [_]Figure{
    .{ .name = "a knight", .mesh = "assets/kai.glb", .scale = 1, .eye = math.vec3(-0.7, 1.4, 1.4), .middle = math.vec3(0.1, 0.9, -0.3) },
    .{ .name = "a fox", .mesh = "assets/fox.glb", .scale = 0.012, .eye = math.vec3(1.0, 1.0, 1.2), .middle = math.vec3(-0.1, 0.4, -0.1) },
};

/// A folder with the figures in it, for as long as a test runs.
const Files = struct {
    tmp: testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn init() !Files {
        var files = Files{ .tmp = testing.tmpDir(.{}) };
        errdefer files.tmp.cleanup();
        files.len = try files.tmp.dir.realPath(testing.io, &files.buffer);
        try files.tmp.dir.createDirPath(testing.io, "assets");
        try files.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/fox.glb", .data = @embedFile("../assets/fixtures/Fox.glb") });
        try files.tmp.dir.writeFile(testing.io, .{ .sub_path = "assets/kai.glb", .data = @embedFile("../templates/afterimage/assets/fighters/kai.glb") });
        return files;
    }

    fn root(self: *const Files) []const u8 {
        return self.buffer[0..self.len];
    }
};

/// Where somebody stands: in the room, with its window or without, or on the meadow; and how many times as far off as close by.
const Place = struct {
    name: []const u8,
    at: [2]f32,
    window: ?bool,
    /// ⚠ At seven the fox is still among the finer probes at `high`, and has no rays of its own.
    away: f32 = 1,
    /// How many times each pixel is traced: a room has little light and many bright dots, a meadow has neither.
    samples: u32 = 128,
    /// How much lighter than traced a square may be. ⚠ In the open more: between somebody's legs it is up to 33 of 255
    /// there.
    lighter: f64 = 20,
};
const places = [_]Place{
    .{ .name = "on a meadow, far away", .at = .{ 12, 0 }, .window = null, .away = 10, .samples = 24, .lighter = 45 },
    .{ .name = "beside a window and a board that glows", .at = .{ -1.0, -2.3 }, .window = true },
    .{ .name = "beside that board in a dark room with the sun outside", .at = .{ 0.15, -2.6 }, .window = false },
};

const Scene = struct {
    live: *Live,

    fn init(files: *const Files, figure: *const Figure, place: Place, quality: Quality, skin: components.MaterialComponent) !Scene {
        const live = try Live.init();
        errdefer live.deinit();
        const device = try headless.sharedDevice();
        const target = try world_renderer.ColorTarget.create(device.device, across, down);
        live.target.deinit();
        live.target = target;
        live.renderer.setAssetRoot(files.root());
        if (place.window) |window| try house(live, window);
        const ground: f32 = if (place.window == null) 0 else -0.3;
        _ = try live.build(.{ -150, ground - 0.3, -150 }, .{ 150, ground, 150 }, live_tests.painted(.{ 0.3, 0.42, 0.2 }, 0.95));
        const at = math.vec3(place.at[0], 0, place.at[1]);
        var stands = Transform.ident.withRotation(math.vec3_up, math.toRadians(20)).translate(at);
        stands.scale = @splat(figure.scale);
        _ = try live.stand(figure.mesh, stands, skin);
        try live.daylightFrom(quality, 115);
        // As large in the picture from everywhere, and from no higher up: around a camera high over a meadow there is nothing, so the
        // finest probes lie around the one it looks at, who then has their light and no rays of their own.
        live.from = .lookingAt(at + figure.middle + (figure.eye - figure.middle) * math.vec3(place.away, 1, place.away), at + figure.middle);
        live.from.fov_y = 2 * std.math.atan(@tan(math.toRadians(30.0)) / place.away);
        return .{ .live = live };
    }

    /// Six metres by seven, with one window or none, and a board that glows on the wall at -3.5.
    fn house(live: *Live, window: bool) !void {
        const wall = live_tests.painted(.{ 0.75, 0.72, 0.68 }, 0.95);
        _ = try live.build(.{ -3.2, -0.3, -3.7 }, .{ 3.2, 0, 3.7 }, wall);
        _ = try live.build(.{ -3.2, 2.6, -3.7 }, .{ 3.2, 2.9, 3.7 }, wall);
        _ = try live.build(.{ -3, 0, -3.7 }, .{ 3, 2.6, -3.5 }, wall);
        _ = try live.build(.{ -3, 0, 3.5 }, .{ 3, 2.6, 3.7 }, wall);
        _ = try live.build(.{ 3, 0, -3.7 }, .{ 3.2, 2.6, 3.7 }, wall);
        if (window) {
            _ = try live.build(.{ -3.2, 0, -3.7 }, .{ -3, 2.6, -1.2 }, wall);
            _ = try live.build(.{ -3.2, 0, 0.6 }, .{ -3, 2.6, 3.7 }, wall);
            _ = try live.build(.{ -3.2, 0, -1.2 }, .{ -3, 0.9, 0.6 }, wall);
            _ = try live.build(.{ -3.2, 2.1, -1.2 }, .{ -3, 2.6, 0.6 }, wall);
        } else _ = try live.build(.{ -3.2, 0, -3.7 }, .{ -3, 2.6, 3.7 }, wall);
        var board = live_tests.painted(.{ 0.05, 0.05, 0.05 }, 0.95);
        board.emissive = .{ 1, 1, 1, 1 };
        board.emissive_strength = 8;
        _ = try live.build(.{ -1.7, 1.4, -3.48 }, .{ -0.7, 2, -3.42 }, board);
    }

    fn deinit(self: Scene) void {
        self.live.deinit();
    }

    /// The same as a still picture, path traced with so many `samples`.
    fn still(self: Scene, samples: ?u32) ![]u8 {
        const device = try headless.sharedDevice();
        self.live.renderer.path_traced = if (samples) |count| .{ .samples = count, .jitter = false } else null;
        defer self.live.renderer.path_traced = null;
        return headless.renderToPixels(allocator, &self.live.renderer, device.instance, &self.live.world, self.live.from.camera(), across, down, 0, null);
    }
};

/// How bright each square of eight by eight pixels is, its light averaged: the few bright dots of a traced picture stand for all of it.
fn squaresOf(picture: []const u8) [squares]f64 {
    var means: [squares]f64 = @splat(0);
    for (0..across * down) |pixel| {
        const square = pixel / across / 8 * (across / 8) + pixel % across / 8;
        for (picture[pixel * 4 ..][0..3]) |lane| means[square] += std.math.pow(f64, @as(f64, @floatFromInt(lane)) / 255, 2.2) / (8 * 8 * 3);
    }
    for (&means) |*mean| mean.* = 255 * std.math.pow(f64, mean.*, 1.0 / 2.2);
    return means;
}

/// The squares that show nothing but the figure: painted black every pixel of them is another than in its own colours.
fn shows(files: *const Files, figure: *const Figure, place: Place) ![squares]bool {
    var drawn: [2][]u8 = undefined;
    for (&drawn, [_]f32{ 0, 1 }, 0..) |*picture, share, before| {
        errdefer if (before == 1) allocator.free(drawn[0]);
        var skin = live_tests.painted(@splat(share), 1);
        skin.unlit = true;
        const scene: Scene = try .init(files, figure, place, .off, skin);
        defer scene.deinit();
        picture.* = try scene.still(null);
    }
    defer for (drawn) |picture| allocator.free(picture);
    var only: [squares]bool = @splat(true);
    for (0..across * down) |pixel| {
        var apart: usize = 0;
        for (drawn[0][pixel * 4 ..][0..3], drawn[1][pixel * 4 ..][0..3]) |black, own| apart = @max(apart, @abs(@as(i32, own) - black));
        if (apart < 20) only[pixel / across / 8 * (across / 8) + pixel % across / 8] = false;
    }
    return only;
}

test "light_figure: a knight beside what glows, or far away, is as light as traced" {
    try asLightAsTraced(&figures[0]);
}

test "light_figure: a fox beside what glows, or far away, is as light as traced" {
    try asLightAsTraced(&figures[1]);
}

fn asLightAsTraced(figure: *const Figure) !void {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var files = try Files.init();
    defer files.tmp.cleanup();
    const skin = live_tests.painted(.{ 1, 1, 1 }, 0.95);
    var good = true;
    for (places) |place| {
        const only = try shows(&files, figure, place);
        try testing.expect(std.mem.countScalar(bool, &only, true) > 20);
        const reference: Scene = try .init(&files, figure, place, .off, skin);
        defer reference.deinit();
        const traced = try reference.still(place.samples);
        defer allocator.free(traced);
        const right = squaresOf(traced);
        for ([_]Quality{ .low, .medium, .high }) |quality| {
            // `high` takes the longest: once, where every texel asks for itself.
            if (quality == .high and place.window != null) continue;
            const scene: Scene = try .init(&files, figure, place, quality, skin);
            defer scene.deinit();
            try scene.live.rest();
            const picture = try scene.live.shown();
            defer allocator.free(picture);
            var darker: f64 = 0;
            var lighter: f64 = 0;
            for (only, squaresOf(picture), right) |counts, is, should| {
                if (!counts) continue;
                darker = @max(darker, should - is);
                lighter = @max(lighter, is - should);
            }
            var named: [128]u8 = undefined;
            try lab.showPictures(try std.fmt.bufPrint(&named, "{s} {s} {t}", .{ figure.name, place.name, quality }), across, down, &.{ picture, traced });
            const said = "{s} {s}, {t}: a square is {d:.1} of 255 darker than traced at most, and {d:.1} lighter\n";
            const told = .{ figure.name, place.name, quality, darker, lighter };
            lab.say(said, told);
            if (darker <= 25 and lighter <= place.lighter) continue;
            std.debug.print(said, told);
            good = false;
        }
    }
    try testing.expect(good);
}

/// A hall with windows in one of its long walls, and somebody who walks down its middle, with a camera that goes backwards before them:
/// in the picture they stay where they are.
const Walk = struct {
    live: *Live,
    body: [2]Entity,
    way: Way,

    /// Down the middle, close by the windows, or in the dark: along the thin wall between them and a bright street, towards
    /// it, seen from there, or away from it, seen from the other end of the hall, where wider grids light them.
    const Way = enum {
        middle,
        windows,
        dark_along,
        dark_towards,
        dark_away,

        fn isDark(self: Way) bool {
            return self != .middle and self != .windows;
        }
    };

    const long: f32 = 17;
    /// The middle between the long walls, as far from both as the finest grid needs nothing to light there.
    const middle: f32 = 2.8;
    /// How far ahead of them the camera is, and what they go in a picture, three metres a second.
    const ahead: f32 = 3;
    const pace: f32 = 0.05;
    const pictures = 130;
    /// The pixels around the middle of the picture that are their chest, and how it is told: in fours, each a mean.
    const chest = 12;
    const Colour = [4][3]f32;

    fn init(quality: Quality, way: Way) !Walk {
        const live = try Live.init();
        errdefer live.deinit();
        const wall = live_tests.painted(.{ 0.75, 0.68, 0.58 }, 0.95);
        const wide = 2 * middle;
        _ = try live.build(.{ -0.3, -0.3, -0.3 }, .{ long + 0.3, 0, wide + 0.3 }, live_tests.painted(.{ 0.42, 0.22, 0.12 }, 0.8));
        _ = try live.build(.{ -0.3, 2.7, -0.3 }, .{ long + 0.3, 3, wide + 0.3 }, wall);
        _ = try live.build(.{ -0.3, 0, -0.3 }, .{ 0, 2.7, wide + 0.3 }, wall);
        _ = try live.build(.{ long, 0, -0.3 }, .{ long + 0.3, 2.7, wide + 0.3 }, wall);
        _ = try live.build(.{ 0, 0, -0.3 }, .{ long, 2.7, 0 }, wall);
        if (way.isDark()) {
            // No window, and a wall as thin as a hand is wide between the dark and the bright street.
            _ = try live.build(.{ 0, 0, wide }, .{ long, 2.7, wide + 0.1 }, wall);
        } else {
            // A window every four metres.
            _ = try live.build(.{ 0, 0, wide }, .{ long, 0.8, wide + 0.3 }, wall);
            _ = try live.build(.{ 0, 2.2, wide }, .{ long, 2.7, wide + 0.3 }, wall);
            for (0..5) |number| {
                const from = 4 * @as(f32, @floatFromInt(number)) - 1.2;
                _ = try live.build(.{ @max(from, 0), 0.8, wide }, .{ @min(from + 2.4, long), 2.2, wide + 0.3 }, wall);
            }
        }
        _ = try live.build(.{ -60, -0.6, -60 }, .{ 80, -0.3, 60 }, live_tests.painted(.{ 0.16, 0.5, 0.2 }, 0.95));
        const cloth = live_tests.painted(.{ 0.6, 0.6, 0.6 }, 0.9);
        const turned = math.quatFromAxisAngle(math.vec3(0, 1, 0), math.toRadians(if (way == .dark_towards or way == .dark_away) 90.0 else 0));
        const body = [2]Entity{
            try live.stand("cube", .{ .position = math.vec3(0, 1.15, middle), .rotation = turned, .scale = math.vec3(0.26, 0.6, 0.42) }, cloth),
            try live.stand("cube", .{ .position = math.vec3(0, 0.42, middle), .rotation = turned, .scale = math.vec3(0.16, 0.84, 0.36) }, cloth),
        };
        // The sun comes in fifty degrees up: it lies on the floor beside the windows, and never reaches who walks in the middle. Close
        // by them it comes from behind the house.
        const sun = try live.world.createEntity();
        const high = math.quatFromAxisAngle(math.vec3(1, 0, 0), math.toRadians(if (way == .windows) -130.0 else -50.0));
        try live.world.setComponent(sun, Transform, .{ .position = math.vec3(0, 20, 0), .rotation = high, .scale = @splat(1) });
        try live.world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .color = .{ 1, 0.92, 0.8, 1 }, .intensity = 20, .range = 14 });
        const sky = try live.world.createEntity();
        try live.world.setComponent(sky, components.Environment, .{ .sky = .gradient, .zenith_color = .{ 0.55, 0.85, 1.7, 1 }, .horizon_color = .{ 1.5, 1.7, 2, 1 }, .ground_color = .{ 0.3, 0.3, 0.3, 1 }, .bounced_light = quality });
        const walk = Walk{ .live = live, .body = body, .way = way };
        walk.at(0);
        return walk;
    }

    fn deinit(self: Walk) void {
        self.live.deinit();
    }

    /// They are where they are after so many pictures. They set off within a fifth of a second.
    fn at(self: Walk, gone: usize) void {
        const wide = 2 * middle;
        const starts: f32 = 12;
        const number: f32 = @floatFromInt(gone);
        const along = 1.5 + pace * if (number < starts) number * number / (2 * starts) else number - starts / 2;
        const place: [2]f32 = switch (self.way) {
            .middle => .{ along, middle },
            .windows => .{ along, wide - 1 },
            // Half a metre from the wall, where the probes of the wide grids next to them stand in the street.
            .dark_along => .{ along, wide - 0.5 },
            .dark_towards => .{ 6, @min(along + 2.3, wide - 0.5) },
            // A row of those may stand in the street, and be the one behind their chest.
            .dark_away => .{ long - 1.5, wide + 1.3 - along },
        };
        for (self.body) |part| {
            const position = &self.live.world.getComponentMut(part, Transform).?.position;
            position[0] = place[0];
            position[2] = place[1];
        }
        self.live.from = switch (self.way) {
            // From the wall, a little to the side: their front is in the middle of the picture.
            .dark_towards => .lookingAt(math.vec3(place[0] + 0.5, 1.4, wide - 0.05), math.vec3(place[0], 1.15, place[1] + 0.13)),
            .dark_away => .lookingAt(math.vec3(1.5, 1.5, 0.5), math.vec3(place[0], 1.15, place[1] - 0.13)),
            else => .lookingAt(math.vec3(place[0] + ahead, 1.5, place[1]), math.vec3(place[0], 1.15, place[1])),
        };
        // Their chest is a hand wide from there, and fills the middle all the same.
        if (self.way == .dark_away) self.live.from.fov_y = math.toRadians(2.0);
    }

    fn colour(self: Walk) !Colour {
        const picture = try self.live.shown();
        defer allocator.free(picture);
        const wide = self.live.target.width;
        const left = wide / 2 - chest / 2;
        const top = self.live.target.height / 2 - chest / 2;
        var sums: Colour = @splat(@splat(0));
        for (0..chest) |y| for (0..chest) |x| {
            const quarter = 2 * (y / (chest / 2)) + x / (chest / 2);
            for (&sums[quarter], picture[((top + y) * wide + left + x) * 4 ..][0..3]) |*sum, lane| sum.* += @floatFromInt(lane);
        };
        for (&sums) |*sum| for (sum) |*lane| {
            lane.* /= chest * chest / 4;
        };
        return sums;
    }

    /// By how much their colour changes from one picture to the next at most.
    fn mostAtOnce(self: Walk, quality: Quality, named: []const u8) !f32 {
        try self.live.rest();
        var before = try self.colour();
        var most: f32 = 0;
        var when: usize = 0;
        var steps: [Walk.pictures]f32 = undefined;
        for (&steps, 1..) |*step, number| {
            self.at(number);
            try self.live.frames(1);
            const now = try self.colour();
            step.* = apart(now, before);
            if (lab.wants("figure-walk")) {
                lab.say("walk {s}, {t}, {d}: {d:.1} {d:.1} {d:.1}, at once {d:.1}\n", .{ named, quality, number, now[0][0], now[0][1], now[0][2], step.* });
                if (number % 44 == 0) {
                    const picture = try self.live.shown();
                    defer allocator.free(picture);
                    try lab.showPictures("figure walk", self.live.target.width, self.live.target.height, &.{picture});
                }
            }
            before = now;
            if (step.* > most) when = number;
            most = @max(most, step.*);
        }
        std.mem.sort(f32, &steps, {}, std.sort.desc(f32));
        lab.say("figure, a walk {s}, {t}: {d:.1} of 255 in one picture at most, in number {d}; the largest {any}\n", .{ named, quality, most, when, steps[0..8].* });
        return most;
    }

    /// They set off at once where they are after `from` pictures, and stop where they are after `to`. By how much their light changes in one
    /// picture at most as they go, and then, while it goes over to that of who has always stood there: in one picture, and in a fifth of a second.
    fn mostAround(self: Walk, quality: Quality, from: usize, to: usize) ![3]f32 {
        self.at(from);
        try self.live.rest();
        var most: [3]f32 = @splat(0);
        var before = try self.colour();
        for (from + 1..to + 1) |number| {
            self.at(number);
            try self.live.frames(1);
            const now = try self.colour();
            most[0] = @max(most[0], apart(before, now));
            lab.say("{s}{d:.0}", .{ if (number == from + 1) "figure, who sets off: " else " ", now[0][1] });
            before = now;
        }
        var colours: [200]Colour = undefined;
        for (&colours) |*now| {
            now.* = try self.colour();
            try self.live.frames(1);
        }
        for (most[1..], [_]usize{ 1, 12 }) |*one, later| {
            for (colours[0 .. colours.len - later], colours[later..]) |was, now| one.* = @max(one.*, apart(was, now));
        }
        lab.say("\nfigure, who sets off and stops, {t}, from {d} to {d}: {d:.1} of 255 in one picture at most, then {d:.1}, {d:.1} in a fifth of a second, {d:.1} in all; every tenth", .{ quality, from, to, most[0], most[1], most[2], apart(colours[0], colours[colours.len - 1]) });
        for (0..colours.len / 10) |ten| lab.say(" {d:.0}", .{colours[10 * ten][0][1]});
        lab.say("\n", .{});
        return most;
    }

    fn apart(one: Colour, other: Colour) f32 {
        var most: f32 = 0;
        for (one, other) |quarter, second| for (quarter, second) |lane, was| {
            most = @max(most, @abs(lane - was));
        };
        return most;
    }
};

test "light_figure: who walks through a hall has no other colour from one picture to the next" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var calm = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const walk = try Walk.init(quality, .middle);
        defer walk.deinit();
        const most = try walk.mostAtOnce(quality, "through a hall");
        if (most < 5) continue;
        std.debug.print("\nwho walks through a hall, {t}: {d:.1} of 255 in one picture\n", .{ quality, most });
        calm = false;
    }
    try testing.expect(calm);
}

test "light_figure: who walks past a window gets its light bit by bit" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var even = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| {
        const walk = try Walk.init(quality, .windows);
        defer walk.deinit();
        // Who stood right before a row of probes goes over to the light of who walks in their first pictures, and a little more changes then.
        const most = try walk.mostAtOnce(quality, "past the windows");
        if (most < 11) continue;
        std.debug.print("\nwho walks past a window, {t}: {d:.1} of 255 in one picture\n", .{ quality, most });
        even = false;
    }
    try testing.expect(even);
}

test "light_figure: who sets off and who stops goes over to their other light bit by bit" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    const Quick = struct { quality: Quality, walks: [2][2]usize };
    var even = true;
    // Each time they stop right past a row of probes, where the light of who walks and of who stands differ most, and then a third of the way
    // to the next, where the row behind them is left out before all is over. The second time they set off right before a row that brings
    // another light. Rows of `high` stand closer, and less changes from one to the next.
    for ([_]Quick{ .{ .quality = .low, .walks = .{ .{ 40, 62 }, .{ 60, 68 } } }, .{ .quality = .medium, .walks = .{ .{ 68, 85 }, .{ 83, 90 } } } }) |quick| {
        const walk = try Walk.init(quick.quality, .windows);
        defer walk.deinit();
        for (quick.walks) |ends| {
            const most = try walk.mostAround(quick.quality, ends[0], ends[1]);
            if (most[0] < 8 and most[1] < 1.5 and most[2] < 6) continue;
            std.debug.print("\nwho sets off and stops, {t}, from {d} to {d}: {d:.1} of 255 in one picture, then {d:.1}, {d:.1} in a fifth of a second\n", .{ quick.quality, ends[0], ends[1], most[0], most[1], most[2] });
            even = false;
        }
    }
    try testing.expect(even);
}

test "light_figure: who walks through a dark room beside the bright street has none of its light" {
    if (!try support.tracesFast()) return error.SkipZigTest;
    var dark = true;
    for ([_]Quality{ .low, .medium, .high }) |quality| for ([_]Walk.Way{ .dark_along, .dark_towards, .dark_away }) |way| {
        const walk = try Walk.init(quality, way);
        defer walk.deinit();
        try walk.live.rest();
        var most: f32 = 0;
        for (0..45) |number| {
            walk.at(number);
            try walk.live.frames(1);
            for (try walk.colour()) |quarter| for (quarter) |lane| {
                most = @max(most, lane);
            };
        }
        lab.say("figure, a walk through a dark room, {t}, {t}: {d:.2} of 255 at most\n", .{ quality, way, most });
        if (most < 2) continue;
        std.debug.print("\nwho walks through a dark room, {t}, {t}: {d:.2} of 255\n", .{ quality, way, most });
        dark = false;
    };
    try testing.expect(dark);
}
