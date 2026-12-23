//! The render scale that holds a frame rate, against a GPU made of two
//! numbers (`scale_hold.zig`): what a frame costs whatever its size, and what
//! its pixels cost.
const std = @import("std");
const ScaleHold = @import("scale_hold.zig").ScaleHold;

const sixty = ScaleHold.Asked{ .frame_rate = 60, .least = 0.5, .most = 1, .start = 1 };

/// A GPU whose answers come three frames late, as on a window.
const Gpu = struct {
    /// Milliseconds a frame takes whatever its size, and what the pixels of a
    /// scale of 1 take on top.
    fixed: f32,
    pixels: f32,
    late: [3]Answer = @splat(.{}),
    drawn: u32 = 0,
    /// The number of the last frame's size: the first at a new one takes three
    /// times as long.
    size: u32 = 0,
    /// Every so many frames one takes twice as long.
    hiccup: u32 = 0,
    /// Every so many frames the GPU runs at half its speed for half a second:
    /// something else uses it, or the processor takes the power.
    slowed: u32 = 0,
    /// How far two frames of the same picture may differ, as a share.
    wavers: f32 = 0,
    random: std.Random.DefaultPrng = .init(7),

    const Answer = struct { milliseconds: f32 = 0, number: u32 = 0 };

    fn frame(self: *Gpu, hold: *ScaleHold, asked: ScaleHold.Asked) Drawn {
        hold.heardOf(self.late[0].milliseconds, self.late[0].number);
        self.late[0] = self.late[1];
        self.late[1] = self.late[2];
        const scale = hold.begin(asked);
        self.drawn += 1;
        const stumbles = self.hiccup > 0 and self.drawn % self.hiccup == 0;
        const slow = self.slowed > 0 and self.drawn % self.slowed < 30;
        const made = self.size != hold.number;
        self.size = hold.number;
        const wavers = 1 + self.wavers * (self.random.random().float(f32) - 0.5);
        const milliseconds = self.cost(scale) * wavers * @as(f32, if (made) 3 else if (stumbles or slow) 2 else 1);
        self.late[2] = .{ .milliseconds = milliseconds, .number = hold.number };
        return .{ .scale = scale, .milliseconds = milliseconds };
    }

    fn cost(self: *const Gpu, scale: f32) f32 {
        return self.fixed + self.pixels * scale * scale;
    }
};

const Drawn = struct { scale: f32, milliseconds: f32 };

/// The scales of `seconds` seconds at 60 frames each, and how often they
/// changed.
const Run = struct {
    last: f32 = 0,
    changes: u32 = 0,
    /// Frames until the last change.
    settled: u32 = 0,
    /// The largest step from one frame to the next, as a share.
    step_down: f32 = 1,
    step_up: f32 = 1,
    /// Frames that took longer than there was.
    late: u32 = 0,

    fn of(gpu: *Gpu, hold: *ScaleHold, asked: ScaleHold.Asked, seconds: u32) !Run {
        var run = Run{};
        for (0..seconds * 60) |frame| {
            const drawn = gpu.frame(hold, asked);
            const scale = drawn.scale;
            try std.testing.expect(scale >= asked.least and scale <= asked.most);
            if (drawn.milliseconds > 1000 / asked.frame_rate) run.late += 1;
            if (run.last != 0 and scale != run.last) {
                run.changes += 1;
                run.settled = @intCast(frame);
                run.step_down = @min(run.step_down, scale / run.last);
                run.step_up = @max(run.step_up, scale / run.last);
            }
            run.last = scale;
        }
        return run;
    }

    fn print(run: Run, what: []const u8) void {
        std.debug.print("\n{s}: at {d:.3} after {d} changes, the last at frame {d}; {d:.3} down and {d:.3} up at the most, {d} frames late\n", .{ what, run.last, run.changes, run.settled, run.step_down, run.step_up, run.late });
    }
};

test "scale hold: a scene the GPU has time for stays at the most" {
    var hold = ScaleHold{};
    var gpu = Gpu{ .fixed = 2, .pixels = 8 };
    const run = try Run.of(&gpu, &hold, sixty, 60);
    try std.testing.expectEqual(@as(f32, 1), run.last);
    try std.testing.expectEqual(@as(u32, 0), run.changes);
}

test "scale hold: a scene twice too dear is drawn in time after a third of a second, and stays there" {
    var hold = ScaleHold{};
    var gpu = Gpu{ .fixed = 3, .pixels = 25 };
    const first = try Run.of(&gpu, &hold, sixty, 1);
    errdefer first.print("twice too dear");
    try std.testing.expect(first.settled <= 20);
    try std.testing.expect(gpu.cost(first.last) <= hold.budget());
    // Not smaller than it has to be: two of the smallest steps more would not fit.
    try std.testing.expect(gpu.cost(first.last * 1.11) > hold.budget() * 0.95);
    const rest = try Run.of(&gpu, &hold, sixty, 120);
    try std.testing.expectEqual(@as(u32, 0), rest.changes);
    try std.testing.expectEqual(@as(u32, 0), rest.late);
}

test "scale hold: it goes back up when there is time again, a second between two steps" {
    // A frame that comes late now and then does not keep it down.
    for ([_]u32{ 0, 45 }) |hiccup| {
        var hold = ScaleHold{};
        var gpu = Gpu{ .fixed = 3, .pixels = 25 };
        _ = try Run.of(&gpu, &hold, sixty, 2);
        gpu.pixels = 7;
        gpu.hiccup = hiccup;
        const up = try Run.of(&gpu, &hold, sixty, 6);
        errdefer up.print("time again");
        try std.testing.expectEqual(@as(f32, 1), up.last);
        try std.testing.expect(up.step_up < 1.21);
        try std.testing.expectEqual(@as(f32, 1), up.step_down);
        try std.testing.expect(up.changes >= 2 and up.settled >= (up.changes - 1) * 60);
    }
}

test "scale hold: a frame that comes late now and then changes nothing" {
    var hold = ScaleHold{};
    var gpu = Gpu{ .fixed = 2, .pixels = 8, .hiccup = 45 };
    const run = try Run.of(&gpu, &hold, sixty, 60);
    try std.testing.expectEqual(@as(u32, 0), run.changes);
}

test "scale hold: frames that waver change nothing while they are in time on the whole" {
    // Of the 14.2 ms there are, 13 on the whole and 10.4 to 15.6 one by one; and
    // every tenth one twice as long.
    for ([_]Gpu{
        .{ .fixed = 2, .pixels = 11, .wavers = 0.4 },
        .{ .fixed = 2, .pixels = 9.5, .hiccup = 10 },
    }) |shaky| {
        var hold = ScaleHold{};
        var gpu = shaky;
        const run = try Run.of(&gpu, &hold, sixty, 60);
        errdefer run.print("wavers");
        try std.testing.expectEqual(@as(u32, 0), run.changes);
        // Nor do they keep it from going up.
        gpu.pixels = 40;
        _ = try Run.of(&gpu, &hold, sixty, 2);
        gpu.pixels = shaky.pixels;
        const up = try Run.of(&gpu, &hold, sixty, 8);
        errdefer up.print("wavers, and has time again");
        try std.testing.expectEqual(@as(f32, 1), up.last);
    }
}

test "scale hold: a scene on the edge does not swing" {
    // Whatever the pixels cost: near some of these a larger picture just does
    // not fit.
    var steps: u32 = 0;
    for (0..40) |step| {
        var hold = ScaleHold{};
        var gpu = Gpu{ .fixed = 2, .pixels = 12.2 + @as(f32, @floatFromInt(step)) * 0.6, .hiccup = 97, .wavers = 0.08 };
        steps += (try Run.of(&gpu, &hold, sixty, 3)).changes;
        const run = try Run.of(&gpu, &hold, sixty, 120);
        errdefer run.print("on the edge");
        try std.testing.expect(run.changes <= 2);
    }
    // And each was there after two steps.
    errdefer std.debug.print("\n{d} steps for 40 scenes\n", .{steps});
    try std.testing.expect(steps <= 80);
}

test "scale hold: a GPU at half speed every few seconds is given what fits then, and more again a minute after it is over" {
    // Half a second in every four, and in every nine.
    for ([_]u32{ 240, 540 }) |slowed| {
        var hold = ScaleHold{};
        var gpu = Gpu{ .fixed = 2, .pixels = 10, .slowed = slowed };
        _ = try Run.of(&gpu, &hold, sixty, 180);
        const settled = try Run.of(&gpu, &hold, sixty, 240);
        errdefer settled.print("settled");
        // It tries a larger one once a minute: four frames are late, and the
        // first of each new size. With no memory every slow stretch would cost
        // that.
        try std.testing.expect(settled.changes <= 20);
        try std.testing.expect(settled.late <= settled.changes + 20);
        try std.testing.expect(gpu.cost(settled.last) * 2 <= hold.budget());
        gpu.slowed = 0;
        const over = try Run.of(&gpu, &hold, sixty, 70);
        errdefer over.print("over");
        try std.testing.expectEqual(@as(f32, 1), over.last);
    }
}

test "scale hold: a scene no scale is small enough for stays at the least" {
    var hold = ScaleHold{};
    var gpu = Gpu{ .fixed = 20, .pixels = 25 };
    const run = try Run.of(&gpu, &hold, sixty, 30);
    try std.testing.expectEqual(@as(f32, 0.5), run.last);
    try std.testing.expect(run.changes <= 3);
}

test "scale hold: another rate or other limits start afresh, and no answer is no time" {
    var hold = ScaleHold{};
    var gpu = Gpu{ .fixed = 3, .pixels = 25 };
    _ = try Run.of(&gpu, &hold, sixty, 2);
    const before = hold.number;
    const thirty = ScaleHold.Asked{ .frame_rate = 30, .least = 0.5, .most = 1, .start = 0.8 };
    try std.testing.expectEqual(@as(f32, 0.8), hold.begin(thirty));
    for (0..200) |_| {
        _ = hold.begin(thirty);
        hold.heardOf(0, hold.number);
        hold.heardOf(std.math.nan(f32), hold.number);
        // A frame of the sizes before.
        hold.heardOf(500, before);
    }
    try std.testing.expectEqual(@as(f32, 0.8), hold.scale);
    try std.testing.expectEqual(@as(?f32, null), hold.usual());
}
