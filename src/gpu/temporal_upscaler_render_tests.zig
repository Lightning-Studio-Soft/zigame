//! The picture rebuilt over time, on a device (docs/RENDERING.md → "Render
//! scale" → "Over time"): how near the truth it comes, standing and walking,
//! what something fast leaves behind it, and which frames it takes for its
//! past. The scene is `yard_scene.zig`'s, the truth the same yard with 16
//! samples a pixel.
const std = @import("std");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const world_renderer = @import("world_renderer.zig");
const yard_scene = @import("yard_scene.zig");
const components = @import("../components/mod.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const picture_error = @import("picture_error.zig");
const support = @import("render_test_support.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const rotationToward = @import("../environment/presets.zig").rotationToward;

const allocator = std.testing.allocator;
const Yard = yard_scene.Yard;
const Settings = rendering_settings.Settings;

const width: u32 = 384;
const height: u32 = 216;
const pixel_count = width * height;

fn scaled(scale: f32, upscaler: rendering_settings.Resolution.Upscaler) Settings {
    return .{ .resolution = .{ .scale = scale, .upscaler = upscaler } };
}

/// The last of `frames` frames of a yard, through a renderer of its own.
fn last(options: yard_scene.Options, settings: Settings, frames: u32) ![]u8 {
    const device = try headless.sharedDevice();
    var yard = try Yard.init(options);
    defer yard.deinit();
    var renderer = yard.renderer(device);
    defer renderer.deinit();
    return yard.run(&renderer, device, width, height, settings, frames);
}

/// The same when the last `changed` of them are drawn in another way than those before.
fn lastSince(options: yard_scene.Options, before: Settings, changed: u32, settings: Settings, frames: u32) ![]u8 {
    if (changed == 0) return last(options, settings, frames);
    const device = try headless.sharedDevice();
    var yard = try Yard.init(options);
    defer yard.deinit();
    var renderer = yard.renderer(device);
    defer renderer.deinit();
    allocator.free(try yard.run(&renderer, device, width, height, before, frames - changed));
    yard.step();
    return yard.run(&renderer, device, width, height, settings, changed);
}

/// The last of `frames` frames alone, by a renderer that saw none before.
fn pictureOf(options: yard_scene.Options, settings: Settings, frames: u32) ![]u8 {
    const device = try headless.sharedDevice();
    var yard = try Yard.init(options);
    defer yard.deinit();
    for (1..frames) |_| yard.step();
    var renderer = yard.renderer(device);
    defer renderer.deinit();
    return yard.draw(&renderer, device, width, height, settings);
}

/// The truth of the last of `frames` frames.
fn truthOf(options: yard_scene.Options, frames: u32) ![]u8 {
    const device = try headless.sharedDevice();
    var yard = try Yard.init(options);
    defer yard.deinit();
    for (1..frames) |_| yard.step();
    var renderer = yard.renderer(device);
    defer renderer.deinit();
    return yard.reference(&renderer, device, width, height, 4);
}

test "temporal: a picture rebuilt over time is nearer the truth than one drawn with every pixel" {
    const Rebuilt = struct {
        scale: f32,
        /// How many times as fast as a slow walk the camera got there.
        pace: f32 = 1,
        /// The most of the error of a picture with every pixel it may have.
        most: f64,
    };
    const Case = struct { name: []const u8, options: yard_scene.Options, rebuilt: []const Rebuilt };
    const cases = [_]Case{
        .{ .name = "still", .options = .{ .alive = false }, .rebuilt = &.{.{ .scale = 0.5, .most = 0.65 }} },
        .{ .name = "walk", .options = .{ .view = .walk }, .rebuilt = &.{
            .{ .scale = 0.5, .most = 0.88 },
            .{ .scale = 0.5, .pace = 5, .most = 0.92 },
            .{ .scale = 1, .most = 0.75 },
        } },
        .{ .name = "walk-straight", .options = .{ .view = .walk, .post = null }, .rebuilt = &.{.{ .scale = 0.5, .most = 0.88 }} },
    };
    for (cases) |case| {
        const truth = try truthOf(case.options, yard_scene.walk_frames);
        defer allocator.free(truth);
        // One frame says it all: it has no past.
        const native = try pictureOf(case.options, .{}, yard_scene.walk_frames);
        defer allocator.free(native);
        try dump(case.name, "truth", 1, truth);
        try dump(case.name, "native", 1, native);
        const every_pixel = picture_error.rms(truth, native);
        for (case.rebuilt) |how| {
            var options = case.options;
            options.pace = how.pace;
            const rebuilt = try last(options, scaled(how.scale, .temporal), yard_scene.walk_frames);
            defer allocator.free(rebuilt);
            try dump(case.name, "rebuilt", how.scale * how.pace, rebuilt);
            const over_time = picture_error.rms(truth, rebuilt);
            errdefer std.debug.print("\n[{s}] {d:.2} of 255 off with every pixel, {d:.2} rebuilt at {d}, pace {d}\n", .{ case.name, every_pixel, over_time, how.scale, how.pace });
            if (support.printMode()) std.debug.print("temporal {s}: {d:.2} of 255 off with every pixel, {d:.2} rebuilt at {d}, pace {d}\n", .{ case.name, every_pixel, over_time, how.scale, how.pace });
            try std.testing.expect(over_time < every_pixel * how.most);
        }
    }
}

test "temporal: drawn with every pixel it is nearer the truth than TAA" {
    for ([_]yard_scene.View{ .still, .walk }) |view| {
        const options = yard_scene.Options{ .view = view, .alive = view == .walk };
        const truth = try truthOf(options, yard_scene.walk_frames);
        defer allocator.free(truth);
        var with_taa = options;
        with_taa.post = .{ .taa = true };
        const smoothed = try last(with_taa, .{}, yard_scene.walk_frames);
        defer allocator.free(smoothed);
        const rebuilt = try last(options, scaled(1, .temporal), yard_scene.walk_frames);
        defer allocator.free(rebuilt);
        try dump(@tagName(view), "taa", 1, smoothed);
        const off = [2]f64{ picture_error.rms(truth, smoothed), picture_error.rms(truth, rebuilt) };
        errdefer std.debug.print("\n[{t}] {d:.2} of 255 off through TAA, {d:.2} rebuilt at 1\n", .{ view, off[0], off[1] });
        if (support.printMode()) std.debug.print("temporal {t}: {d:.2} of 255 off through TAA, {d:.2} rebuilt at 1\n", .{ view, off[0], off[1] });
        try std.testing.expect(off[1] < off[0] * 0.9);
        // The other rows of the table in docs/RENDERING.md.
        if (support.printMode()) for ([_]f32{ 0.33, 0.67 }) |scale| {
            const row = try last(options, scaled(scale, .temporal), yard_scene.walk_frames);
            defer allocator.free(row);
            std.debug.print("temporal {t}: {d:.2} of 255 off rebuilt at {d}\n", .{ view, picture_error.rms(truth, row), scale });
        };
    }
}

fn dump(name: []const u8, kind: []const u8, which: f32, picture: []const u8) !void {
    var buffer: [64]u8 = undefined;
    try picture_error.dump(try std.fmt.bufPrint(&buffer, "temporal-{s}-{s}-{d}", .{ name, kind, which }), picture, width, height);
}

test "temporal: a picture somebody asks for is of its moment alone, whatever was drawn before it" {
    // Two screenshots are there to be compared: what is different between them is
    // different in the game.
    const device = try headless.sharedDevice();
    const looks = [_]struct { name: []const u8, post: components.PostProcess, settings: Settings, alone: Settings }{
        // It has no past to be rebuilt from, so it is the spatial upscaler's.
        .{ .name = "rebuilt", .post = .{}, .settings = scaled(0.5, .temporal), .alone = scaled(0.5, .spatial) },
        .{ .name = "motion blur", .post = .{ .motion_blur = 0.5 }, .settings = scaled(1, .temporal), .alone = scaled(1, .temporal) },
        .{ .name = "TAA", .post = .{ .taa = true }, .settings = scaled(1, .spatial), .alone = scaled(1, .spatial) },
    };
    for (looks) |look| {
        var yard = try Yard.init(.{ .view = .walk, .post = look.post });
        defer yard.deinit();
        var renderer = yard.renderer(device);
        defer renderer.deinit();
        renderer.film = false;
        for ([_]u32{ 0, 0, 1, 4, 10, 120 }) |ticks| {
            for (0..ticks) |_| yard.step();
            const asked = try yard.draw(&renderer, device, width, height, look.settings);
            defer allocator.free(asked);
            var other = yard.renderer(device);
            defer other.deinit();
            other.film = false;
            const alone = try yard.draw(&other, device, width, height, look.alone);
            defer allocator.free(alone);
            errdefer std.debug.print("\n[{s}] {d} ticks after the last picture a new one is {d:.2} of 255 off the same alone\n", .{ look.name, ticks, picture_error.rms(alone, asked) });
            try reference_picture.expectExact(device.repeats, alone, asked);
        }
    }
}

test "temporal: a cut to another camera shows nothing of the one before" {
    const device = try headless.sharedDevice();
    var yard = try Yard.init(.{ .view = .walk });
    defer yard.deinit();
    var renderer = yard.renderer(device);
    defer renderer.deinit();
    // The sun's maps may stay where the first camera had them, which is no past of a picture's
    // (docs/RENDERING.md → "Kept shadow maps", "Not to the last pixel").
    renderer.keep_shadow_maps = false;
    allocator.free(try yard.run(&renderer, device, width, height, scaled(0.5, .temporal), 12));
    yard.step();
    const cut = try yard.drawFrom(Yard.otherCamera(), &renderer, device, width, height, scaled(0.5, .temporal));
    defer allocator.free(cut);
    var other = yard.renderer(device);
    defer other.deinit();
    other.keep_shadow_maps = false;
    const alone = try yard.drawFrom(Yard.otherCamera(), &other, device, width, height, scaled(0.5, .spatial));
    defer allocator.free(alone);
    try reference_picture.expectExact(device.repeats, alone, cut);
}

/// One frame the way a window draws it, right after its last one.
fn windowFrame(renderer: *world_renderer.WorldRenderer, yard: *const Yard, settings: Settings) ![]u8 {
    const device = try headless.sharedDevice();
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    const loading = renderer.assets.resolveEverything();
    defer renderer.assets.restoreLoading(loading);
    try renderer.renderWithSettings(&yard.world, yard.camera().camera(), &target, yard.seconds(), settings);
    return headless.readback(allocator, device.instance, device.device, device.queue, &target);
}

test "temporal: a picture asked for between two of a window's frames changes neither" {
    const device = try headless.sharedDevice();
    const looks = [_]struct { name: []const u8, post: components.PostProcess, settings: Settings }{
        .{ .name = "TAA and motion blur", .post = .{ .taa = true, .motion_blur = 0.5 }, .settings = scaled(1, .spatial) },
        .{ .name = "rebuilt, and motion blur", .post = .{ .motion_blur = 0.5 }, .settings = scaled(0.5, .temporal) },
        .{ .name = "rebuilt, and a ball that mirrors the ground", .post = .{ .ssr = 1 }, .settings = scaled(0.5, .temporal) },
    };
    for (looks) |look| {
        errdefer std.debug.print("\n[{s}]\n", .{look.name});
        var windows: [2][]u8 = .{ &.{}, &.{} };
        defer for (windows) |picture| allocator.free(picture);
        for (&windows, [_]bool{ false, true }) |*picture, disturbed| {
            var yard = try Yard.init(.{ .view = .walk, .post = look.post });
            defer yard.deinit();
            var renderer = yard.renderer(device);
            defer renderer.deinit();
            renderer.film = false;
            for (0..12) |frame| {
                if (frame > 0) yard.step();
                // Twice, and the second has the window's frames behind it as well.
                if (disturbed and (frame == 4 or frame == 10)) {
                    const asked = try yard.drawFrom(Yard.otherCamera(), &renderer, device, 200, 150, look.settings);
                    defer allocator.free(asked);
                    var other = yard.renderer(device);
                    defer other.deinit();
                    other.film = false;
                    const alone = try yard.drawFrom(Yard.otherCamera(), &other, device, 200, 150, look.settings);
                    defer allocator.free(alone);
                    try reference_picture.expectExact(device.repeats, alone, asked);
                }
                // A film goes on from its own last picture, and never from the window's.
                if (disturbed and frame > 6 and frame < 10) {
                    renderer.film = true;
                    defer renderer.film = false;
                    allocator.free(try yard.drawFrom(Yard.otherCamera(), &renderer, device, width, height, look.settings));
                }
                allocator.free(picture.*);
                picture.* = &.{};
                picture.* = try windowFrame(&renderer, &yard, look.settings);
            }
        }
        try reference_picture.expectExact(device.repeats, windows[0], windows[1]);
    }
}

/// Where the fox and its shadow were on one of the last frames, and are not
/// any more.
const Trail = struct {
    options: yard_scene.Options,
    /// What they changed there, a colour a pixel, on the last frame they did;
    /// nothing within three pixels of where they are now.
    change: []f32,

    const frames = 24;

    /// `lately`: how many frames they must have been gone, besides this one.
    fn init(options: yard_scene.Options, lately: usize) !Trail {
        const device = try headless.sharedDevice();
        var empty = options;
        empty.fox = false;
        var yards = [2]Yard{ try Yard.init(options), try Yard.init(empty) };
        defer for (&yards) |*yard| yard.deinit();
        var renderer = yards[0].renderer(device);
        defer renderer.deinit();
        const change = try allocator.alloc(f32, pixel_count * 3);
        errdefer allocator.free(change);
        @memset(change, 0);
        const here = try allocator.alloc(bool, pixel_count);
        defer allocator.free(here);
        @memset(here, false);
        for (0..frames) |frame| {
            if (frame > 0) for (&yards) |*yard| yard.step();
            if (frame + 12 < frames) continue;
            const with = try yards[0].draw(&renderer, device, width, height, .{});
            defer allocator.free(with);
            const without = try yards[1].draw(&renderer, device, width, height, .{});
            defer allocator.free(without);
            for (here, 0..) |*is, pixel| {
                var by: [3]f32 = undefined;
                for (&by, with[pixel * 4 ..][0..3], without[pixel * 4 ..][0..3]) |*channel, one, two| channel.* = @as(f32, @floatFromInt(one)) - @as(f32, @floatFromInt(two));
                const most = @max(@abs(by[0]), @abs(by[1]), @abs(by[2]));
                if (most > 1 and frame + 1 + lately >= frames) is.* = true;
                if (most > 24) change[pixel * 3 ..][0..3].* = by;
            }
        }
        for (0..height) |row| for (0..width) |column| {
            for (row -| 3..@min(row + 4, height)) |near_row| for (column -| 3..@min(column + 4, width)) |near_column| {
                if (here[near_row * width + near_column]) change[(row * width + column) * 3 ..][0..3].* = @splat(0);
            };
        };
        return .{ .options = options, .change = change };
    }

    fn deinit(self: Trail) void {
        allocator.free(self.change);
    }

    fn pixels(self: Trail) usize {
        var count: usize = 0;
        for (0..pixel_count) |pixel| count += @intFromBool(self.change[pixel * 3] != 0 or self.change[pixel * 3 + 1] != 0);
        return count;
    }

    const Left = struct {
        /// How much of the fox and its shadow is still seen there (0 nothing, 1
        /// all of them): the part of what is different from the same frames
        /// without them that looks like them. That the ground they uncovered is
        /// rougher than the rest does not count.
        alike: f64,
        /// How different a colour there is, 0 to 255: the root of the mean
        /// square, and the most.
        off: f64,
        most: f64,
    };

    fn left(self: Trail, post: components.PostProcess, settings: Settings) !Left {
        return self.leftSince(post, settings, 0, settings);
    }

    /// The same when the last `changed` frames are drawn in another way than those before.
    fn leftSince(self: Trail, post: components.PostProcess, before: Settings, changed: u32, settings: Settings) !Left {
        var with_options = self.options;
        with_options.post = post;
        var without_options = with_options;
        without_options.fox = false;
        const with = try lastSince(with_options, before, changed, settings, frames);
        defer allocator.free(with);
        const without = try lastSince(without_options, before, changed, settings, frames);
        defer allocator.free(without);
        if (settings.resolution != null) {
            var buffer: [64]u8 = undefined;
            try picture_error.dump(try std.fmt.bufPrint(&buffer, "temporal-{s}-with", .{if (self.options.bare) "bare" else "ghost"}), with, width, height);
            try picture_error.dump(try std.fmt.bufPrint(&buffer, "temporal-{s}-without", .{if (self.options.bare) "bare" else "ghost"}), without, width, height);
        }
        var alike: f64 = 0;
        var whole: f64 = 0;
        var squares: f64 = 0;
        var most: f64 = 0;
        for (self.change, 0..) |change, index| {
            const at = index / 3 * 4 + index % 3;
            const by = @as(f64, @floatFromInt(with[at])) - @as(f64, @floatFromInt(without[at]));
            alike += change * by;
            whole += change * change;
            if (change == 0) continue;
            squares += by * by;
            most = @max(most, @abs(by));
        }
        return .{ .alike = alike / whole, .off = @sqrt(squares / @as(f64, @floatFromInt(self.pixels() * 3))), .most = most };
    }
};

test "temporal: a fast character leaves no ghost behind it" {
    const trail = try Trail.init(.{ .view = .still }, 0);
    defer trail.deinit();
    try std.testing.expect(trail.pixels() > 400);
    const with_taa = (try trail.left(.{ .taa = true }, .{})).alike;
    const rebuilt = (try trail.left(.{}, scaled(0.5, .temporal))).alike;
    errdefer std.debug.print("\n[ghost] of the fox and its shadow {d:.1} % is still seen where they were in the last 12 frames with TAA, {d:.1} % in the rebuilt picture\n", .{ with_taa * 100, rebuilt * 100 });
    if (support.printMode()) std.debug.print("temporal ghost: over {d} pixels {d:.1} % of the fox and its shadow is still seen with TAA, {d:.1} % in the rebuilt picture\n", .{ trail.pixels(), with_taa * 100, rebuilt * 100 });
    try std.testing.expect(@abs(rebuilt) < 0.07);
    // Nor when the scene has just been drawn at another size.
    for ([_][2]f32{ .{ 0.92, 0.52 }, .{ 0.52, 0.67 } }) |scales| for (1..6) |changed| {
        const after = (try trail.leftSince(.{}, scaled(scales[0], .temporal), @intCast(changed), scaled(scales[1], .temporal))).alike;
        errdefer std.debug.print("\n[ghost] {d} frames after {d} became {d}, {d:.1} %\n", .{ changed, scales[0], scales[1], after * 100 });
        if (support.printMode()) std.debug.print("temporal ghost: {d} frames after {d} became {d}, {d:.1} %\n", .{ changed, scales[0], scales[1], after * 100 });
        try std.testing.expect(@abs(after) < with_taa);
    };
}

test "temporal: stripes as fine as the drawn pixels hold still in a picture that does" {
    // On every frame all the samples of a place fall on the same part of its stripes:
    // it is all dark on one and all light on the next, and nothing around says that the
    // past was right.
    const device = try headless.sharedDevice();
    for ([_]f32{ 1, 0.67, 0.5 }) |scale| {
        // So many of the screen's pixels a metre is, where the boards are.
        const metre = 38.1;
        var yard = try Yard.init(.{ .alive = false, .stripes = 1 / (metre * scale) });
        defer yard.deinit();
        var renderer = yard.renderer(device);
        defer renderer.deinit();
        const settings = scaled(scale, .temporal);
        const boards = try allocator.alloc(bool, pixel_count);
        defer allocator.free(boards);
        for (boards, 0..) |*on, index| {
            const column = index % width;
            const row = index / width;
            on.* = row >= 75 and row < 135 and (column >= 110 and column < 180 or column >= 226 and column < 296);
        }
        var before = try yard.run(&renderer, device, width, height, settings, 40);
        defer allocator.free(before);
        var most: f64 = 0;
        var sum: f64 = 0;
        const frames = 64;
        for (0..frames) |_| {
            yard.step();
            const now = try yard.draw(&renderer, device, width, height, settings);
            const swing = picture_error.rmsWhere(boards, before, now);
            most = @max(most, swing);
            sum += swing;
            allocator.free(before);
            before = now;
        }
        const truth = try yard.reference(&renderer, device, width, height, 4);
        defer allocator.free(truth);
        const off = picture_error.rmsWhere(boards, truth, before);
        try dump("stripes", "truth", scale, truth);
        try dump("stripes", "rebuilt", scale, before);
        errdefer std.debug.print("\n[stripes] at {d} two frames of a still picture differ by {d:.2} of 255 on the mean and {d:.2} at the most, and it is {d:.2} off the truth\n", .{ scale, sum / frames, most, off });
        if (support.printMode()) std.debug.print("temporal stripes: at {d} two frames differ by {d:.2} of 255 on the mean and {d:.2} at the most, off the truth {d:.2}\n", .{ scale, sum / frames, most, off });
        try std.testing.expect(sum / frames < 5 and most < 12);
    }
}

test "temporal: a shadow that has moved on leaves plain ground plain" {
    // The soft edge of a shadow is nothing thin, and what is thin of it is gone
    // for good: held like a wire they stay behind as a trail of small squares.
    const trail = try Trail.init(.{ .view = .still, .bare = true }, 3);
    defer trail.deinit();
    try std.testing.expect(trail.pixels() > 200);
    for ([_]f32{ 0.33, 0.5, 1 }) |scale| {
        const left = try trail.left(.{}, scaled(scale, .temporal));
        errdefer std.debug.print("\n[plain ground] at {d} a colour is still {d:.2} of 255 off where the fox and its shadow were, {d:.0} at the most\n", .{ scale, left.off, left.most });
        if (support.printMode()) std.debug.print("temporal plain ground: at {d} over {d} pixels a colour is {d:.2} of 255 off, {d:.0} at the most, {d:.1} % of the fox and its shadow is still seen\n", .{ scale, trail.pixels(), left.off, left.most, left.alike * 100 });
        try std.testing.expect(left.most <= 4);
    }
}

test "temporal: ground that a shadow made dark, light, dark and light is plain again right after" {
    // A running animal's feet do that to it, on four frames in a row. So do stripes as
    // fine as the drawn pixels, and a place taken for those keeps its past for a second.
    const device = try headless.sharedDevice();
    const way = math.normalize3(math.vec3(0.3, -1, -0.2));
    const place = math.vec3(0, 0, 1.5);
    // High above the picture, only its shadow is seen.
    const above = place - way * math.splat3(6);
    for ([_]f32{ 0.5, 1 }) |scale| {
        var pictures: [2][]u8 = undefined;
        var darkest: u8 = 0;
        for (&pictures, [_]bool{ false, true }) |*picture, shaded| {
            var yard = try Yard.init(.{ .bare = true, .fox = false, .alive = false });
            defer yard.deinit();
            yard.world.getComponentMut(yard.sun, Transform).?.rotation = rotationToward(way);
            const foot = try yard.world.createNamedEntity("Foot");
            var mesh = components.MeshRenderer{};
            mesh.setMesh("cube");
            try yard.world.setComponent(foot, components.MeshRenderer, mesh);
            try yard.world.setComponent(foot, Transform, .{ .position = math.vec3(0, -9, 0), .scale = math.splat3(0.4) });
            var renderer = yard.renderer(device);
            defer renderer.deinit();
            picture.* = try yard.run(&renderer, device, width, height, scaled(scale, .temporal), 24);
            // Dark, light, dark, light, and three frames more that are light.
            for (0..7) |frame| {
                yard.step();
                const dark = shaded and (frame == 0 or frame == 2);
                yard.world.getComponentMut(foot, Transform).?.position = if (dark) above else math.vec3(0, -9, 0);
                const next = try yard.draw(&renderer, device, width, height, scaled(scale, .temporal));
                if (dark) darkest = @max(darkest, mostApart(picture.*, next));
                allocator.free(picture.*);
                picture.* = next;
            }
        }
        defer for (pictures) |picture| allocator.free(picture);
        const left = mostApart(pictures[0], pictures[1]);
        errdefer std.debug.print("\n[after a shadow] at {d} it was {d} of 255 dark, and {d} are left\n", .{ scale, darkest, left });
        // The premise: the shadow was seen.
        try std.testing.expect(darkest > 40);
        try std.testing.expect(left <= 1);
    }
}

/// How far two pictures are apart where they are the furthest, in levels of a colour.
fn mostApart(one: []const u8, other: []const u8) u8 {
    var most: u8 = 0;
    for (one, other) |a, b| most = @max(most, @max(a, b) - @min(a, b));
    return most;
}

test "temporal: a cable thinner than a drawn pixel is whole on every frame, close to a wall as well" {
    const device = try headless.sharedDevice();
    for ([_]f32{ 1, 0.05 }) |before| {
        const options = yard_scene.Options{ .alive = false, .cables = .{ .before = before } };
        var wall_alone = options;
        wall_alone.cables.?.there = false;
        const wall = try truthOf(wall_alone, 1);
        defer allocator.free(wall);
        const truth = try truthOf(options, 1);
        defer allocator.free(truth);
        var yard = try Yard.init(options);
        defer yard.deinit();
        var renderer = yard.renderer(device);
        defer renderer.deinit();
        // Every sample there is at half the side falls within 32 frames.
        allocator.free(try yard.run(&renderer, device, width, height, scaled(0.5, .temporal), 32));
        var least: f64 = 1000;
        var most: f64 = 0;
        for (0..32) |_| {
            yard.step();
            const picture = try yard.draw(&renderer, device, width, height, scaled(0.5, .temporal));
            defer allocator.free(picture);
            const seen = darknessOf(wall, picture) / darknessOf(wall, truth);
            least = @min(least, seen);
            most = @max(most, seen);
        }
        errdefer std.debug.print("\n[cables] {d} m before the wall {d:.0} to {d:.0} % of them is seen\n", .{ before, least * 100, most * 100 });
        if (support.printMode()) std.debug.print("temporal cables: {d} m before the wall {d:.1} to {d:.1} % of them is seen\n", .{ before, least * 100, most * 100 });
        try std.testing.expect(least > 0.8);
        try std.testing.expect(most < 1.2);
    }
}

test "temporal: what is in front of a thin thing takes nothing of it along" {
    // The camera walks, so what is near parts from what is far with every frame:
    // held at the distance of what was in front of it, a cable is drawn once more
    // beside itself on each frame after.
    const options = yard_scene.Options{ .view = .walk, .pace = 5, .alive = false, .cables = .{ .before = 0.05, .thick = 0.02, .passed = true } };
    var wall_alone = options;
    wall_alone.cables.?.there = false;
    const truth = try truthOf(options, yard_scene.walk_frames);
    defer allocator.free(truth);
    const wall = try truthOf(wall_alone, yard_scene.walk_frames);
    defer allocator.free(wall);
    try dump("passed", "truth", 1, truth);
    for ([_]f32{ 0.33, 0.5, 1 }) |scale| {
        const with = try last(options, scaled(scale, .temporal), yard_scene.walk_frames);
        defer allocator.free(with);
        const without = try last(wall_alone, scaled(scale, .temporal), yard_scene.walk_frames);
        defer allocator.free(without);
        try dump("passed", "rebuilt", scale, with);
        // A cable may be soft; four pixels from it there is only wall.
        var darker: u32 = 0;
        var most: i32 = 0;
        for (0..height) |row| for (4..width - 4) |column| {
            const beside_one = for (column - 4..column + 5) |beside| {
                const at = (row * width + beside) * 4;
                if (@as(i32, wall[at]) - truth[at] > 1) break true;
            } else false;
            if (beside_one) continue;
            const at = (row * width + column) * 4;
            const by = @as(i32, without[at]) - with[at];
            most = @max(most, by);
            if (by > 2) darker += 1;
        };
        errdefer std.debug.print("\n[passed] at {d} the cables darken {d} pixels of the plain wall beside them, by {d} of 255 at the most\n", .{ scale, darker, most });
        if (support.printMode()) std.debug.print("temporal passed: at {d} the cables darken {d} pixels of the plain wall beside them, by {d} of 255 at the most\n", .{ scale, darker, most });
        try std.testing.expect(darker < 30);
    }
}

test "temporal: a cable stays while the camera walks, before a wall and before the sky" {
    const cases = [_]struct { wall: bool, pace: f32, scale: f32 }{
        .{ .wall = false, .pace = 5, .scale = 0.5 },
        .{ .wall = false, .pace = 1, .scale = 0.33 },
        .{ .wall = true, .pace = 5, .scale = 0.5 },
    };
    for (cases) |case| {
        const options = yard_scene.Options{ .view = .walk, .pace = case.pace, .alive = false, .cables = .{ .before = 0.05, .thick = 0.02, .passed = true, .wall = case.wall } };
        const seen = try darkenedBy(options, scaled(case.scale, .temporal)) / try darkenedBy(options, .{});
        const before = if (case.wall) "a wall" else "the sky";
        errdefer std.debug.print("\n[walked past] at {d} and pace {d} before {s} {d:.0} % of the cables is seen\n", .{ case.scale, case.pace, before, seen * 100 });
        if (support.printMode()) std.debug.print("temporal walked past: at {d} and pace {d} before {s} {d:.1} % of the cables is seen\n", .{ case.scale, case.pace, before, seen * 100 });
        // Nine tenths of it is seen from where the camera stands; a picture read between
        // its pixels on every frame is softer, and what is soft is clipped.
        try std.testing.expect(seen > 0.6);
    }
}

test "temporal: a cable stays while it goes down the picture in step with the samples" {
    // By 0.65 of a drawn pixel a frame (0.192 at pace 1), and it is a quarter of one thick:
    // in Halton's own order the samples keep falling beside it (`taa_jitter.turned`).
    const options = yard_scene.Options{ .view = .rise, .pace = 0.65 / 0.192, .alive = false, .cables = .{ .before = 0.05, .thick = 0.02 } };
    const seen = try darkenedBy(options, scaled(0.5, .temporal)) / try darkenedBy(options, .{});
    errdefer std.debug.print("\n[down] {d:.0} % of the cables is seen\n", .{seen * 100});
    if (support.printMode()) std.debug.print("temporal down: {d:.1} % of the cables is seen\n", .{seen * 100});
    try std.testing.expect(seen > 0.7);
}

/// How much less light the picture has with the cables than without, on the mean of
/// the last frames of a walk. In light, not in what a screen is sent: a pixel a cable
/// covers half of has half of its light, and looks far less than half as dark.
fn darkenedBy(options: yard_scene.Options, settings: Settings) !f64 {
    var wall_alone = options;
    wall_alone.cables.?.there = false;
    return lightBetween(options, wall_alone, settings);
}

/// How much more light one yard's picture has than another's, on the mean of the last
/// frames of a walk.
fn lightBetween(darker: yard_scene.Options, lighter: yard_scene.Options, settings: Settings) !f64 {
    // One sample a pixel is as right as sixteen on the mean of so many frames.
    const measured = 8;
    // Only a picture with a past needs the frames before those.
    const first: usize = if (settings.resolution == null) yard_scene.walk_frames - measured else 0;
    const device = try headless.sharedDevice();
    var yards = [2]Yard{ try Yard.init(darker), try Yard.init(lighter) };
    defer for (&yards) |*yard| yard.deinit();
    var renderers = [2]world_renderer.WorldRenderer{ yards[0].renderer(device), yards[1].renderer(device) };
    defer for (&renderers) |*renderer| renderer.deinit();
    var sum: f64 = 0;
    for (0..yard_scene.walk_frames) |frame| {
        for (&yards, &renderers, [2]f64{ -1, 1 }) |*yard, *renderer, sign| {
            if (frame > 0) yard.step();
            if (frame < first) continue;
            const picture = try yard.draw(renderer, device, width, height, settings);
            defer allocator.free(picture);
            if (frame + measured >= yard_scene.walk_frames) sum += sign * lightOf(picture);
        }
    }
    return sum / measured;
}

/// How much light a picture has on the whole, 0 to 1.
fn lightOf(picture: []const u8) f64 {
    var light: [256]f64 = undefined;
    for (&light, 0..) |*value, code| value.* = std.math.pow(f64, @as(f64, @floatFromInt(code)) / 255.0, 2.2);
    var sum: f64 = 0;
    for (picture, 0..) |value, index| if (index % 4 != 3) {
        sum += light[value];
    };
    return sum / @as(f64, @floatFromInt(pixel_count * 3));
}

/// How much darker a picture is than another, on the whole.
fn darknessOf(plain: []const u8, picture: []const u8) f64 {
    return brightnessOf(plain) - brightnessOf(picture);
}

/// How bright a picture is on the whole, 0 to 255.
fn brightnessOf(picture: []const u8) f64 {
    var sum: f64 = 0;
    for (picture, 0..) |value, index| if (index % 4 != 3) {
        sum += @floatFromInt(value);
    };
    return sum / @as(f64, @floatFromInt(pixel_count * 3));
}

test "temporal: a lamp glows as it does in one frame alone" {
    const device = try headless.sharedDevice();
    for ([_]f32{ 0.5, 1 }) |scale| {
        var yards: [2]Yard = undefined;
        for (&yards) |*yard| yard.* = try Yard.init(.{ .view = .walk, .bulbs = true, .post = .{ .bloom = 0.25 } });
        defer for (&yards) |*yard| yard.deinit();
        var renderers = [2]world_renderer.WorldRenderer{ yards[0].renderer(device), yards[1].renderer(device) };
        defer for (&renderers) |*renderer| renderer.deinit();
        var most: f64 = 0;
        var at: usize = 0;
        for (0..yard_scene.walk_frames) |frame| {
            if (frame > 0) for (&yards) |*yard| yard.step();
            const alone = try yards[0].draw(&renderers[0], device, width, height, scaled(scale, .spatial));
            defer allocator.free(alone);
            const rebuilt = try yards[1].draw(&renderers[1], device, width, height, scaled(scale, .temporal));
            defer allocator.free(rebuilt);
            const by = @abs(brightnessOf(rebuilt) - brightnessOf(alone));
            if (by > most) {
                most = by;
                at = frame;
                var buffer: [64]u8 = undefined;
                try picture_error.dump(try std.fmt.bufPrint(&buffer, "temporal-lamp-{d}-rebuilt", .{scale}), rebuilt, width, height);
                try picture_error.dump(try std.fmt.bufPrint(&buffer, "temporal-lamp-{d}-alone", .{scale}), alone, width, height);
            }
        }
        errdefer std.debug.print("\n[lamps] at {d} frame {d} is {d:.2} of 255 brighter or darker than the same frame alone\n", .{ scale, at, most });
        if (support.printMode()) std.debug.print("temporal lamps: at {d} the picture is at most {d:.2} of 255 brighter or darker than one frame alone (frame {d})\n", .{ scale, most, at });
        try std.testing.expect(most < 1);
    }
}

test "temporal: small lamps give the picture the light they have with every pixel" {
    // What such a lamp lights is its glow, and that is made of the light of its few
    // pixels: two of the screen's across, and four. Of one drawn pixel, the first at half
    // the side, half is left.
    for ([_]struct { scale: f32, bulb: f32 }{
        .{ .scale = 1, .bulb = 0.05 },
        .{ .scale = 1, .bulb = 0.1 },
        .{ .scale = 0.5, .bulb = 0.1 },
    }) |case| {
        const lit = yard_scene.Options{ .view = .walk, .alive = false, .bulbs = true, .bulb = case.bulb, .post = .{ .bloom = 0.25 } };
        var unlit = lit;
        unlit.bulbs = false;
        const light = try lightBetween(unlit, lit, scaled(case.scale, .temporal)) / try lightBetween(unlit, lit, .{});
        errdefer std.debug.print("\n[small lamps] at {d} lamps {d} m thick give {d:.1} % of their light\n", .{ case.scale, case.bulb, light * 100 });
        if (support.printMode()) std.debug.print("temporal small lamps: at {d} lamps {d} m thick give {d:.1} % of their light\n", .{ case.scale, case.bulb, light * 100 });
        try std.testing.expect(light > 0.85 and light < 1.05);
    }
}

/// A fast character over a few frames in a row: what it makes a picture draw
/// anew is itself, with its shadow, and the ground they were on just before.
const Passage = struct {
    view: yard_scene.View,
    moments: [count]Moment,

    /// The frames compared, after the ones that build the picture up. Where a
    /// frame's samples fall is luck; over eight frames it evens out.
    const first = 14;
    const count = 8;
    /// How many frames the ground is still being drawn anew.
    const behind = 6;

    const Moment = struct { here: []bool, left: []bool, truth: []u8 };

    fn init(view: yard_scene.View) !Passage {
        const device = try headless.sharedDevice();
        var yards = [2]Yard{ try Yard.init(.{ .view = view }), try Yard.init(.{ .view = view, .fox = false }) };
        defer for (&yards) |*yard| yard.deinit();
        var renderer = yards[0].renderer(device);
        defer renderer.deinit();
        // Where the fox and its shadow are on each of the frames.
        var seen: [behind + count][]bool = undefined;
        for (&seen) |*mask| mask.* = try allocator.alloc(bool, pixel_count);
        defer for (seen) |mask| allocator.free(mask);
        var self = Passage{ .view = view, .moments = undefined };
        for (0..first + count) |frame| {
            if (frame > 0) for (&yards) |*yard| yard.step();
            if (frame + behind < first) continue;
            const with = try yards[0].draw(&renderer, device, width, height, .{});
            defer allocator.free(with);
            const without = try yards[1].draw(&renderer, device, width, height, .{});
            defer allocator.free(without);
            const mask = seen[frame + behind - first];
            for (mask, 0..) |*is, pixel| {
                var most: u8 = 0;
                for (with[pixel * 4 ..][0..3], without[pixel * 4 ..][0..3]) |one, two| most = @max(most, @max(one, two) - @min(one, two));
                is.* = most > 12;
            }
            if (frame < first) continue;
            const moment = &self.moments[frame - first];
            moment.* = .{ .here = try allocator.alloc(bool, pixel_count), .left = try allocator.alloc(bool, pixel_count), .truth = try yards[0].reference(&renderer, device, width, height, 4) };
            // Two pixels around it belong to it: that is where its edge is.
            @memset(moment.here, false);
            for (0..height) |row| for (0..width) |column| {
                for (row -| 2..@min(row + 3, height)) |near_row| for (column -| 2..@min(column + 3, width)) |near_column| {
                    if (mask[near_row * width + near_column]) moment.here[row * width + column] = true;
                };
            };
            for (moment.left, moment.here, 0..) |*was, is, pixel| {
                was.* = false;
                if (!is) for (seen[frame - first ..][0..behind]) |before| {
                    if (before[pixel]) was.* = true;
                };
            }
        }
        return self;
    }

    fn deinit(self: Passage) void {
        for (self.moments) |moment| {
            allocator.free(moment.here);
            allocator.free(moment.left);
            allocator.free(moment.truth);
        }
    }

    /// How far a picture is from the truth, and how far in what differs from one
    /// pixel to the next: dots are seen long before a colour that is a little off.
    const Off = struct {
        here: f64 = 0,
        here_dots: f64 = 0,
        left: f64 = 0,
        left_dots: f64 = 0,
    };

    /// The mean over the frames, of the character and of the ground it left.
    fn off(self: Passage, name: []const u8, post: components.PostProcess, settings: Settings) !Off {
        const device = try headless.sharedDevice();
        var yard = try Yard.init(.{ .view = self.view, .post = post });
        defer yard.deinit();
        var renderer = yard.renderer(device);
        defer renderer.deinit();
        var sum: Off = .{};
        for (0..first + count) |frame| {
            if (frame > 0) yard.step();
            const picture = try yard.draw(&renderer, device, width, height, settings);
            defer allocator.free(picture);
            if (frame < first) continue;
            const moment = self.moments[frame - first];
            const dots = try dotsOf(moment.truth, picture);
            defer allocator.free(dots.picture);
            defer allocator.free(dots.none);
            sum.here += picture_error.rmsWhere(moment.here, moment.truth, picture) / count;
            sum.here_dots += picture_error.rmsWhere(moment.here, dots.none, dots.picture) / count;
            sum.left += picture_error.rmsWhere(moment.left, moment.truth, picture) / count;
            sum.left_dots += picture_error.rmsWhere(moment.left, dots.none, dots.picture) / count;
            if (frame + 1 == first + count) {
                var buffer: [64]u8 = undefined;
                try picture_error.dump(try std.fmt.bufPrint(&buffer, "temporal-fox-{t}-{s}", .{ self.view, name }), picture, width, height);
                try picture_error.dump(try std.fmt.bufPrint(&buffer, "temporal-fox-{t}-truth", .{self.view}), moment.truth, width, height);
            }
        }
        if (support.printMode()) std.debug.print("temporal fox, {t}, {s}: {d:.2} of 255 off, {d:.2} of it dots; the ground it left {d:.2} and {d:.2}\n", .{ self.view, name, sum.here, sum.here_dots, sum.left, sum.left_dots });
        return sum;
    }

    /// What is left of a picture's error once the mean of the four neighbours'
    /// is taken away, around the grey of `none`.
    fn dotsOf(truth: []const u8, picture: []const u8) !struct { picture: []u8, none: []u8 } {
        const dots = try allocator.alloc(u8, picture.len);
        errdefer allocator.free(dots);
        const none = try allocator.alloc(u8, picture.len);
        @memset(none, 128);
        @memset(dots, 128);
        for (1..height - 1) |row| for (1..width - 1) |column| for (0..3) |channel| {
            const at = (row * width + column) * 4 + channel;
            var by: f32 = 0;
            for ([_]usize{ at, at - 4, at + 4, at - width * 4, at + width * 4 }, [_]f32{ 1, -0.25, -0.25, -0.25, -0.25 }) |place, share| {
                by += share * (@as(f32, @floatFromInt(picture[place])) - @as(f32, @floatFromInt(truth[place])));
            }
            dots[at] = @round(std.math.clamp(128 + by, 0, 255));
        };
        return .{ .picture = dots, .none = none };
    }
};

test "temporal: a fast character is drawn whole, and so is the ground it leaves" {
    for ([_]yard_scene.View{ .walk, .still }) |view| {
        const passage = try Passage.init(view);
        defer passage.deinit();
        if (support.printMode()) {
            _ = try passage.off("every pixel", .{}, .{});
            _ = try passage.off("TAA", .{ .taa = true }, .{});
            _ = try passage.off("TAA that follows", .{ .taa = true }, scaled(1, .spatial));
            _ = try passage.off("0.67 rebuilt", .{}, scaled(0.67, .temporal));
            _ = try passage.off("1 rebuilt", .{}, scaled(1, .temporal));
        }
        const alone = try passage.off("0.5 alone", .{}, scaled(0.5, .spatial));
        const rebuilt = try passage.off("0.5 rebuilt", .{}, scaled(0.5, .temporal));
        errdefer std.debug.print("\n[{t}] from the truth, one frame alone against rebuilt: {any} {any}\n", .{ view, alone, rebuilt });
        // What moves fast has little past to build on; that must not make it
        // worse than a picture without any.
        try std.testing.expect(rebuilt.here < alone.here * 1.02);
        try std.testing.expect(rebuilt.here_dots < alone.here_dots);
        try std.testing.expect(rebuilt.left < alone.left * 0.93);
        try std.testing.expect(rebuilt.left_dots < alone.left_dots * 0.97);
    }
}

/// The ground of a walk ahead: its cross lines are about as thin as a pixel, and come
/// down the picture by parts of one.
const Ground = struct {
    options: yard_scene.Options,
    truths: [count][]u8,

    /// The frames compared, the last ones. Where their samples fall evens out.
    const count = 6;
    /// The first row where there is nothing but ground.
    const top = 130;

    fn init(options: yard_scene.Options) !Ground {
        const device = try headless.sharedDevice();
        var yard = try Yard.init(options);
        defer yard.deinit();
        var renderer = yard.renderer(device);
        defer renderer.deinit();
        var self = Ground{ .options = options, .truths = undefined };
        for (0..yard_scene.walk_frames) |frame| {
            if (frame > 0) yard.step();
            if (frame + count >= yard_scene.walk_frames) self.truths[frame + count - yard_scene.walk_frames] = try yard.reference(&renderer, device, width, height, 4);
        }
        return self;
    }

    fn deinit(self: Ground) void {
        for (self.truths) |truth| allocator.free(truth);
    }

    /// How far the ground is from the truth, and how dotted its rows are, on the mean
    /// of the frames; and how much of its joints is missing, on the worst of them.
    const Seen = struct { off: f64 = 0, dots: f64 = 0, missing: f64 = 0 };

    fn seen(self: Ground, name: []const u8, post: components.PostProcess, settings: Settings) !Seen {
        const device = try headless.sharedDevice();
        var options = self.options;
        options.post = post;
        var yard = try Yard.init(options);
        defer yard.deinit();
        var renderer = yard.renderer(device);
        defer renderer.deinit();
        var sum: Seen = .{};
        for (0..yard_scene.walk_frames) |frame| {
            if (frame > 0) yard.step();
            const picture = try yard.draw(&renderer, device, width, height, settings);
            defer allocator.free(picture);
            if (frame + count < yard_scene.walk_frames) continue;
            const truth = self.truths[frame + count - yard_scene.walk_frames];
            sum.off += picture_error.rms(truth[top * width * 4 ..], picture[top * width * 4 ..]) / count;
            sum.dots += dotted(picture) / count;
            sum.missing = @max(sum.missing, missing(truth, picture));
            if (frame + 1 < yard_scene.walk_frames) continue;
            var buffer: [64]u8 = undefined;
            try picture_error.dump(try std.fmt.bufPrint(&buffer, "temporal-ahead-{d}-{s}", .{ options.pace, name }), picture, width, height);
            try picture_error.dump(try std.fmt.bufPrint(&buffer, "temporal-ahead-{d}-truth", .{options.pace}), truth, width, height);
        }
        if (support.printMode()) std.debug.print("temporal ahead, pace {d}, {s}: the ground is {d:.2} of 255 off, its rows go up and down by {d:.2}, {d:.1} % of its joints is missing\n", .{ options.pace, name, sum.off, sum.dots, sum.missing * 100 });
        return sum;
    }

    /// The share of the joints between the stones, where the truth has them, that a
    /// picture shows less than a quarter as dark, half a pixel off or not.
    fn missing(truth: []const u8, picture: []const u8) f64 {
        var joints: usize = 0;
        var gone: usize = 0;
        for (height - 50..height - 4) |row| for (0..width) |column| {
            const there = darkness(truth, row, column);
            if (there < 24) continue;
            joints += 1;
            const here = @max(darkness(picture, row, column), @max(darkness(picture, row - 1, column), darkness(picture, row + 1, column)));
            if (here < there * 0.25) gone += 1;
        };
        return @as(f64, @floatFromInt(gone)) / @as(f64, @floatFromInt(joints));
    }

    /// How much darker a pixel is than the darker one of those three rows above and below.
    fn darkness(picture: []const u8, row: usize, column: usize) f64 {
        const green = struct {
            fn of(pixels: []const u8, at: usize, along: usize) f64 {
                return @floatFromInt(pixels[(at * width + along) * 4 + 1]);
            }
        }.of;
        return @min(green(picture, row - 3, column), green(picture, row + 3, column)) - green(picture, row, column);
    }

    /// How far the rows of the ground go up and down from one pixel to the next over
    /// sixteen in a row, the root of the mean square. Dots do; edges and grain even out.
    fn dotted(picture: []const u8) f64 {
        const long = 16;
        var sum: f64 = 0;
        for (top..height) |row| for (0..width - long) |column| {
            var by: f64 = 0;
            for (0..long) |along| {
                const green: f64 = @floatFromInt(picture[(row * width + column + along) * 4 + 1]);
                by += if (along % 2 == 0) green else -green;
            }
            sum += by * by / (long * long);
        };
        return @sqrt(sum / ((height - top) * (width - long)));
    }
};

test "temporal: the cross lines of the ground stay lines while the camera walks ahead" {
    for ([_]f32{ 1, 3 }) |pace| {
        const ground = try Ground.init(.{ .view = .ahead, .pace = pace, .alive = false });
        defer ground.deinit();
        if (support.printMode()) {
            _ = try ground.seen("TAA", .{ .taa = true }, .{});
            _ = try ground.seen("0.5 alone", .{}, scaled(0.5, .spatial));
            _ = try ground.seen("0.33 rebuilt", .{}, scaled(0.33, .temporal));
            _ = try ground.seen("0.67 rebuilt", .{}, scaled(0.67, .temporal));
        }
        const every_pixel = try ground.seen("every pixel", .{}, .{});
        const whole = try ground.seen("1 rebuilt", .{}, scaled(1, .temporal));
        const half = try ground.seen("0.5 rebuilt", .{}, scaled(0.5, .temporal));
        errdefer std.debug.print("\n[ahead] pace {d}: every pixel {any}, rebuilt at 1 {any}, at 0.5 {any}\n", .{ pace, every_pixel, whole, half });
        // At half the side a sample falls on every other pixel of a line. That must
        // not be seen.
        try std.testing.expect(half.dots < whole.dots * 1.15);
        try std.testing.expect(half.off < every_pixel.off * 1.02);
    }
}

test "temporal: another scale on the way keeps the picture so far" {
    const device = try headless.sharedDevice();
    var yard = try Yard.init(.{ .alive = false });
    defer yard.deinit();
    var renderer = yard.renderer(device);
    defer renderer.deinit();
    const before = try yard.run(&renderer, device, width, height, scaled(0.55, .temporal), 24);
    defer allocator.free(before);
    yard.step();
    const after = try yard.draw(&renderer, device, width, height, scaled(0.5, .temporal));
    defer allocator.free(after);
    const step = picture_error.rms(before, after);
    errdefer std.debug.print("\n[scale] the frame after the change is {d:.2} of 255 from the one before\n", .{step});
    if (support.printMode()) std.debug.print("temporal: 0.55 to 0.5 changes the picture by {d:.2} of 255\n", .{step});
    try std.testing.expect(step < 2);
}

test "temporal: motion blur streaks the rebuilt picture as it does one with every pixel" {
    const options = yard_scene.Options{ .view = .walk, .pace = 12, .post = .{ .motion_blur = 1 } };
    var sharp_options = options;
    sharp_options.post = .{};
    const frames = 10;
    const blurred = try last(options, .{}, frames);
    defer allocator.free(blurred);
    const sharp = try pictureOf(sharp_options, .{}, frames);
    defer allocator.free(sharp);
    const rebuilt_blurred = try last(options, scaled(0.5, .temporal), frames);
    defer allocator.free(rebuilt_blurred);
    const rebuilt_sharp = try last(sharp_options, scaled(0.5, .temporal), frames);
    defer allocator.free(rebuilt_sharp);
    try picture_error.dump("temporal-blur-native", blurred, width, height);
    try picture_error.dump("temporal-blur-rebuilt", rebuilt_blurred, width, height);
    const by_blur = picture_error.rms(sharp, blurred);
    const apart = [2]f64{ picture_error.rms(sharp, rebuilt_sharp), picture_error.rms(blurred, rebuilt_blurred) };
    errdefer std.debug.print("\n[blur] motion blur changes {d:.2} of 255; the rebuilt picture is {d:.2} away without it, {d:.2} with it\n", .{ by_blur, apart[0], apart[1] });
    if (support.printMode()) std.debug.print("temporal: motion blur changes {d:.2} of 255; the rebuilt picture is {d:.2} away without it, {d:.2} with it\n", .{ by_blur, apart[0], apart[1] });
    // Streaks hide what is different in the pixels; without them it would be further away.
    try std.testing.expect(by_blur > 5);
    try std.testing.expect(apart[1] < apart[0] * 0.9);
}

test "temporal: what it keeps is given back" {
    const device = try headless.sharedDevice();
    var yard = try Yard.init(.{ .view = .walk, .post = .{ .motion_blur = 0.5 } });
    defer yard.deinit();
    const Work = struct {
        fn go(from: *headless.HeadlessDevice, in: *Yard) !void {
            var renderer = in.renderer(from);
            defer renderer.deinit();
            allocator.free(try in.run(&renderer, from, width, height, scaled(0.5, .temporal), 3));
            const steady = headless.CensusGuard.take(from.instance);
            allocator.free(try in.run(&renderer, from, width, height, scaled(0.5, .temporal), 4));
            try steady.expectFlat("four more frames rebuilt over time");
        }
    };
    // Whatever the device keeps for good is made by the first renderer.
    try Work.go(device, &yard);
    const before = headless.CensusGuard.take(device.instance);
    try Work.go(device, &yard);
    try before.expectFlat("a renderer that rebuilt its picture over time");
}

test "temporal: a film's pictures so far are given back when the window goes on, and a window's when it rebuilds no more" {
    // At 3840x2160 they are a quarter of a gigabyte.
    const device = try headless.sharedDevice();
    var yard = try Yard.init(.{ .view = .walk, .post = .{ .ssr = 1 } });
    defer yard.deinit();
    var renderer = yard.renderer(device);
    defer renderer.deinit();
    const rebuilt = scaled(0.5, .temporal);
    const Textures = struct {
        window: usize,
        film: usize,
        window_again: usize,
        without: usize,
    };
    var held: Textures = undefined;
    // What is made once and kept for good is there from the second round on.
    for (0..2) |_| {
        for (0..3) |_| {
            allocator.free(try windowFrame(&renderer, &yard, rebuilt));
            yard.step();
        }
        held.window = headless.census(device.instance).textures;
        allocator.free(try yard.run(&renderer, device, width, height, rebuilt, 3));
        held.film = headless.census(device.instance).textures;
        yard.step();
        allocator.free(try windowFrame(&renderer, &yard, rebuilt));
        held.window_again = headless.census(device.instance).textures;
        yard.step();
        allocator.free(try windowFrame(&renderer, &yard, .{}));
        held.without = headless.census(device.instance).textures;
    }
    errdefer std.debug.print("\n[temporal] {d} textures with the window's past, {d} with a film's beside it, {d} when the window went on, {d} when it rebuilt no more\n", held);
    if (support.printMode()) std.debug.print("temporal: {d} textures with the window's past, {d} with a film's beside it, {d} when the window went on, {d} when it rebuilt no more\n", held);
    // Two pictures so far and what each keeps of its drawn pixels, at the least.
    try std.testing.expect(held.film >= held.window + 4);
    try std.testing.expectEqual(held.window, held.window_again);
    try std.testing.expect(held.without + 4 <= held.window);
}
