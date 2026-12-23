//! Which frames the temporal upscaler takes for one view going on, and where
//! their samples fall. The pictures are `temporal_upscaler_render_tests.zig`'s.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const temporal_upscaler = @import("temporal_upscaler.zig");
const FrameSize = @import("render_scale.zig").FrameSize;
const math = @import("../math/vec.zig");

const Temporal = temporal_upscaler.TemporalUpscaler;

test "temporal: the samples start in the middle, stay inside their pixels, and take eight places for every shown pixel" {
    for ([_]struct { scale: f32, places: u32 }{ .{ .scale = 1, .places = 8 }, .{ .scale = 0.5, .places = 32 }, .{ .scale = 0.33, .places = 76 } }) |case| {
        const size = FrameSize.of(.{ .scale = case.scale }, 1920, 1080);
        const places = Temporal.turn(size);
        try std.testing.expectEqual(case.places, places);
        try std.testing.expectEqual([2]f32{ 0, 0 }, Temporal.jitter(0, size));
        var sum = [2]f32{ 0, 0 };
        for (1..places + 1) |age| {
            const place = Temporal.jitter(@intCast(age), size);
            for (place, &sum) |along, *total| {
                try std.testing.expect(along >= -0.5 and along < 0.5);
                total.* += along;
            }
            // The next turn has it too, among the same four.
            const four = (age - 1) / 4 * 4 + 1 + places;
            for (four..four + 4) |again| {
                if (std.meta.eql(place, Temporal.jitter(@intCast(again), size))) break;
            } else return error.APlaceDoesNotComeBack;
        }
        // Balanced around the middle, or the whole picture would be moved.
        for (sum) |total| try std.testing.expect(@abs(total) / @as(f32, @floatFromInt(places)) < 0.08);
    }
}

test "temporal: a frame goes on from the one right before it, of the same world and the same view, and from no other" {
    const Frame = struct {
        what: []const u8 = "",
        goes_on: bool = false,
        frame: u64 = 41,
        world: u64 = 7,
        seconds: f32 = 2.0 + 1.0 / 60.0,
        asked_for: bool = false,
        scale: f32 = 0.5,
        shown: [2]u32 = .{ 1920, 1080 },
        /// In degrees.
        turned: f32 = 0,

        fn now(self: @This()) temporal_upscaler.Now {
            return .{
                .frame = self.frame,
                .world = self.world,
                .time = self.seconds,
                .readback = self.asked_for,
                .size = .of(.{ .scale = self.scale }, self.shown[0], self.shown[1]),
                .view = math.rotationY(math.toRadians(self.turned)),
            };
        }
    };
    const nexts = [_]Frame{
        .{ .what = "the next frame", .goes_on = true },
        .{ .what = "the next frame, drawn smaller", .goes_on = true, .scale = 0.4 },
        .{ .what = "the next frame of a camera that turns", .goes_on = true, .turned = 20 },
        .{ .what = "the next picture of a film", .goes_on = true, .asked_for = true },
        .{ .what = "a window's next frame of a game that is paused", .goes_on = true, .seconds = 2 },
        .{ .what = "a second picture of the same moment", .seconds = 2, .asked_for = true },
        .{ .what = "a frame after one that was not rebuilt", .frame = 42 },
        .{ .what = "the same frame once more", .frame = 40 },
        .{ .what = "a frame of another world", .world = 8 },
        .{ .what = "a frame of another window size", .shown = .{ 1280, 720 } },
        .{ .what = "a look back", .turned = 180 },
        .{ .what = "a frame half a second later", .seconds = 2.5 },
        .{ .what = "a frame of a moment before", .seconds = 1.9 },
    };
    for (nexts) |next| {
        // Only `begin` is asked, which needs no device.
        var upscaler: Temporal = undefined;
        upscaler.last = null;
        try std.testing.expectEqual(@as(u32, 0), upscaler.begin((Frame{ .frame = 40, .seconds = 2 }).now()));
        // What `add` leaves behind.
        upscaler.last = upscaler.now;
        const age = upscaler.begin(next.now());
        errdefer std.debug.print("\n[temporal] {s} has {d} frames before it\n", .{ next.what, age });
        try std.testing.expectEqual(@as(u32, @intFromBool(next.goes_on)), age);
    }
}

test "temporal: nothing that every read of a picture goes through branches, and no loop is left to a driver" {
    // The gather reads two pictures fourteen times a pixel. With an `if` on a
    // uniform in what each read goes through it had 37 branches on a Radeon, and
    // the upscaler took a fifth longer (docs/RENDERING.md -> "What a lit pixel
    // costs").
    const over_time = @embedFile("../shaders/temporal.wgsl");
    for ([_][]const u8{ over_time, @embedFile("../shaders/upscale.wgsl") }) |shader| {
        for ([_][]const u8{ "fn bounded(", "fn drawn_at(" }) |name| {
            const start = std.mem.indexOf(u8, shader, name) orelse return error.NoSuchFunction;
            const end = std.mem.indexOfPos(u8, shader, start, "\n}\n").?;
            try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, shader[start..end], "if ("));
        }
    }
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, over_time, "for ("));
}

test {
    _ = @import("temporal_upscaler_render_tests.zig");
}
