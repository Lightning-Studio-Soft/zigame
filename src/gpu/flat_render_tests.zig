//! A flat game through the render scale, on a device (docs/RENDERING.md →
//! "Render scale"): pixel art that scrolls by is as sharp as pixel art that
//! stands, pixel art that stands does not shimmer, a hero and hills with a way of
//! their own are followed like the level, and another size on the way is not seen.
//! The scene is `flat_scene.zig`'s, the truth the same frame with 16 samples a
//! pixel.
const std = @import("std");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const flat_scene = @import("flat_scene.zig");
const picture_error = @import("picture_error.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const support = @import("render_test_support.zig");

const allocator = std.testing.allocator;
const Flat = flat_scene.Flat;
const Settings = rendering_settings.Settings;
const width = flat_scene.width;
const height = flat_scene.height;
const pixel_count = flat_scene.pixel_count;

fn scaled(scale: f32, upscaler: rendering_settings.Resolution.Upscaler) Settings {
    return .{ .resolution = .{ .scale = scale, .upscaler = upscaler } };
}

/// The last frames of a game.
const Film = struct {
    pictures: [kept][]u8 = @splat(&.{}),

    const kept = 8;
    const frames = 40;

    fn shoot(options: flat_scene.Options, settings: Settings) !Film {
        const device = try headless.sharedDevice();
        var flat = try Flat.init(options);
        defer flat.deinit();
        var renderer = flat.renderer(device);
        defer renderer.deinit();
        var film = Film{};
        errdefer film.deinit();
        for (0..frames) |frame| {
            if (frame > 0) flat.step();
            const picture = try flat.draw(&renderer, device, settings);
            if (frame + kept < frames) allocator.free(picture) else film.pictures[frame + kept - frames] = picture;
        }
        return film;
    }

    /// What its frames should be.
    fn ideal(options: flat_scene.Options) !Film {
        const device = try headless.sharedDevice();
        var flat = try Flat.init(options);
        defer flat.deinit();
        var renderer = flat.renderer(device);
        defer renderer.deinit();
        var film = Film{};
        errdefer film.deinit();
        for (0..frames) |frame| {
            if (frame > 0) flat.step();
            if (frame + kept >= frames) film.pictures[frame + kept - frames] = try flat.truth(&renderer, device, 4);
        }
        return film;
    }

    fn deinit(self: Film) void {
        for (self.pictures) |picture| allocator.free(picture);
    }

    /// How far it is from `truth`, 0 to 255, over all its frames.
    fn off(self: *const Film, truth: *const Film) f64 {
        var sum: f64 = 0;
        for (self.pictures, truth.pictures) |picture, clear| sum += picture_error.rms(clear, picture) / kept;
        return sum;
    }

    /// The pixels that go up and down by more than `by` of 255 on frames that
    /// should all be the same.
    fn swinging(self: *const Film, by: u8) usize {
        var count: usize = 0;
        for (0..pixel_count) |pixel| {
            var low: u8 = 255;
            var high: u8 = 0;
            for (self.pictures) |picture| {
                low = @min(low, picture[pixel * 4 + 1]);
                high = @max(high, picture[pixel * 4 + 1]);
            }
            count += @intFromBool(high - low > by);
        }
        return count;
    }

    fn dump(self: *const Film, name: []const u8, scale: f32, speed: f32) !void {
        var buffer: [64]u8 = undefined;
        for (self.pictures[kept - 2 ..], 0..) |picture, which| {
            try picture_error.dump(try std.fmt.bufPrint(&buffer, "flat-{s}-{d}-at{d}-{d}", .{ name, scale, speed, which }), picture, width, height);
        }
    }
};

/// The same at a rate a window would hold: rebuilt over time at every size.
fn held(scale: f32) Settings {
    return .{ .resolution = .{ .scale = scale, .frame_rate = 60 } };
}

test "flat: drawn with every pixel, a flat game is as it always was" {
    const device = try headless.sharedDevice();
    for ([_]f32{ 0, 1.7 }) |speed| {
        var games = [2]Flat{ try Flat.init(.{ .speed = speed, .alive = true }), try Flat.init(.{ .speed = speed, .alive = true }) };
        defer for (&games) |*game| game.deinit();
        var renderers = [2]@import("world_renderer.zig").WorldRenderer{ games[0].renderer(device), games[1].renderer(device) };
        defer for (&renderers) |*renderer| renderer.deinit();
        for (0..5) |frame| {
            if (frame > 0) for (&games) |*game| game.step();
            const before = try games[0].draw(&renderers[0], device, .{});
            defer allocator.free(before);
            const now = try games[1].draw(&renderers[1], device, scaled(1, .temporal));
            defer allocator.free(now);
            try reference_picture.expectExact(device.repeats, before, now);
        }
        try std.testing.expect(renderers[1].temporal == null);
        // A rate is held by another size at any moment, and a thing with a surface
        // has edges to smooth.
        allocator.free(try games[1].draw(&renderers[1], device, held(1)));
        try std.testing.expect(renderers[1].temporal != null);
    }
}

test "flat: a level that scrolls by is as sharp as one that stands" {
    // Sprites leave no depth, and what has none was taken for the sky: far away,
    // so a camera that only slides does not move it. Every frame was then added
    // to the last one's place.
    for ([_]f32{ 1, 0.5 }) |scale| {
        var off: [3]f64 = undefined;
        for ([_]f32{ 0, 1.7, 3 }, &off) |speed, *how_far| {
            const options = flat_scene.Options{ .speed = speed };
            const truth = try Film.ideal(options);
            defer truth.deinit();
            const rebuilt = try Film.shoot(options, held(scale));
            defer rebuilt.deinit();
            how_far.* = rebuilt.off(&truth);
            try truth.dump("truth", 1, speed);
            try rebuilt.dump("temporal", scale, speed);
        }
        errdefer std.debug.print("\n[flat] at {d}: {d:.2} of 255 off standing, {d:.2} at 1.7 pixels a frame, {d:.2} at 3\n", .{ scale, off[0], off[1], off[2] });
        if (support.printMode()) std.debug.print("flat, at {d}: {d:.2} of 255 off standing, {d:.2} at 1.7 pixels a frame, {d:.2} at 3\n", .{ scale, off[0], off[1], off[2] });
        for (off[1..]) |moving| try std.testing.expect(moving < off[0] + 4);
    }
}

test "flat: pixel art that stands still does not shimmer" {
    for ([_]f32{ 0.8, 0.67, 0.5 }) |scale| {
        const film = try Film.shoot(.{}, scaled(scale, .temporal));
        defer film.deinit();
        const count = film.swinging(16);
        errdefer std.debug.print("\n[flat] at {d}, {d} of {d} pixels swing by more than 16 of 255 in eight frames\n", .{ scale, count, pixel_count });
        if (support.printMode()) std.debug.print("flat, at {d}: {d} of {d} pixels swing by more than 16 of 255 in eight frames, {d} by more than 32\n", .{ scale, count, pixel_count, film.swinging(32) });
        try std.testing.expect(count < pixel_count / 100);
    }
}

test "flat: a hero who walks and hills that scroll slower are followed like the level" {
    const device = try headless.sharedDevice();
    // The hero turns a page every few frames and has no past then: at half the side
    // that is a frame of 26 of 255 off, and nothing is left of it on the next page.
    for ([_]f32{ 0, 2 }, [_]f64{ 26, 32 }) |speed, most| {
        const options = flat_scene.Options{ .speed = speed, .alive = true, .pace = 2 + speed * 0.5 };
        var games = [2]Flat{ try Flat.init(options), try Flat.init(options) };
        defer for (&games) |*game| game.deinit();
        var renderers = [2]@import("world_renderer.zig").WorldRenderer{ games[0].renderer(device), games[1].renderer(device) };
        defer for (&renderers) |*renderer| renderer.deinit();
        var hero: f64 = 0;
        var level: f64 = 0;
        for (0..Film.frames) |frame| {
            if (frame > 0) for (&games) |*game| game.step();
            const rebuilt = try games[1].draw(&renderers[1], device, scaled(0.5, .temporal));
            defer allocator.free(rebuilt);
            if (frame + Film.kept < Film.frames) continue;
            const truth = try games[0].truth(&renderers[0], device, 4);
            defer allocator.free(truth);
            const mask = try games[0].heroMask();
            defer allocator.free(mask);
            hero += picture_error.rmsWhere(mask, truth, rebuilt) / Film.kept;
            for (mask) |*is| is.* = !is.*;
            level += picture_error.rmsWhere(mask, truth, rebuilt) / Film.kept;
            if (frame + 1 < Film.frames) continue;
            var buffer: [64]u8 = undefined;
            try picture_error.dump(try std.fmt.bufPrint(&buffer, "flat-alive-truth-at{d}", .{speed}), truth, width, height);
            try picture_error.dump(try std.fmt.bufPrint(&buffer, "flat-alive-temporal-at{d}", .{speed}), rebuilt, width, height);
        }
        errdefer std.debug.print("\n[flat] level at {d} pixels a frame: the hero is {d:.2} of 255 off, the rest {d:.2}\n", .{ speed, hero, level });
        if (support.printMode()) std.debug.print("flat, alive, level at {d} pixels a frame: the hero is {d:.2} of 255 off, the rest {d:.2}\n", .{ speed, hero, level });
        try std.testing.expect(hero < most);
        try std.testing.expect(level < 16);
    }
}

test "flat: a picture asked for between two of a window's frames changes neither" {
    // What each sprite showed on the last frame is the window's own: a hero who turned
    // a page since is not the one of the picture, who has turned it already.
    const device = try headless.sharedDevice();
    var windows: [2][]u8 = .{ &.{}, &.{} };
    defer for (windows) |picture| allocator.free(picture);
    for (&windows, [_]bool{ false, true }) |*picture, disturbed| {
        var game = try Flat.init(.{ .alive = true });
        defer game.deinit();
        var renderer = game.renderer(device);
        defer renderer.deinit();
        renderer.film = false;
        var target = try @import("world_renderer.zig").ColorTarget.create(device.device, width, height);
        defer target.deinit();
        for (0..24) |frame| {
            if (frame > 0) game.step();
            if (disturbed and frame >= 4) allocator.free(try game.draw(&renderer, device, scaled(0.5, .temporal)));
            const loading = renderer.assets.resolveEverything();
            defer renderer.assets.restoreLoading(loading);
            try renderer.renderWithSettings(&game.world, game.camera().camera(), &target, @as(f32, @floatFromInt(frame)) / 60.0, scaled(0.5, .temporal));
        }
        picture.* = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    }
    errdefer std.debug.print("\n[flat] after pictures asked for the window's is {d:.2} of 255 off the same without\n", .{picture_error.rms(windows[0], windows[1])});
    try reference_picture.expectExact(device.repeats, windows[0], windows[1]);
}

test "flat: another size on the way is not seen" {
    // A held frame rate changes the size as it goes. What compares this frame's
    // sprites with the last one's forgot them each time, and all their past with
    // them: the picture popped, and took six frames to come back.
    const device = try headless.sharedDevice();
    var after: [2]f64 = undefined;
    for (&after, [_]bool{ false, true }) |*how_far, steps| {
        var flat = try Flat.init(.{});
        defer flat.deinit();
        var renderer = flat.renderer(device);
        defer renderer.deinit();
        var settled: []u8 = &.{};
        defer allocator.free(settled);
        for (0..41) |frame| {
            if (frame > 0) flat.step();
            const picture = try flat.draw(&renderer, device, scaled(if (steps and frame == 40) 0.6 else 0.66, .temporal));
            if (frame == 40) {
                how_far.* = picture_error.rms(settled, picture);
            }
            if (frame == 39) settled = picture else allocator.free(picture);
        }
    }
    errdefer std.debug.print("\n[flat] a frame after another size is {d:.2} of 255 from the one before, {d:.2} without a step\n", .{ after[1], after[0] });
    if (support.printMode()) std.debug.print("flat: a frame after another size is {d:.2} of 255 from the one before, {d:.2} without a step\n", .{ after[1], after[0] });
    try std.testing.expect(after[1] < after[0] + 3);
}

test "flat: every size, standing and scrolling" {
    // The table behind "a flat game" in docs/RENDERING.md, when asked for.
    if (!support.printMode()) return;
    for ([_]f32{ 0, 1, 1.7, 3 }) |speed| {
        const options = flat_scene.Options{ .speed = speed };
        const truth = try Film.ideal(options);
        defer truth.deinit();
        const every_pixel = try Film.shoot(options, .{});
        defer every_pixel.deinit();
        try every_pixel.dump("native", 1, speed);
        std.debug.print("flat table, every pixel, {d} pixels a frame: {d:.2} of 255 off\n", .{ speed, every_pixel.off(&truth) });
        for ([_]rendering_settings.Resolution.Upscaler{ .temporal, .spatial }) |upscaler| for ([_]f32{ 1, 0.8, 0.67, 0.5, 0.33 }) |scale| {
            const film = try Film.shoot(options, scaled(scale, upscaler));
            defer film.deinit();
            try film.dump(@tagName(upscaler), scale, speed);
            std.debug.print("flat table, {t} at {d}, {d} pixels a frame: {d:.2} of 255 off, {d} pixels swing\n", .{ upscaler, scale, speed, film.off(&truth), if (speed == 0) film.swinging(16) else 0 });
        };
    }
}
