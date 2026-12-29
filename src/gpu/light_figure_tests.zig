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
