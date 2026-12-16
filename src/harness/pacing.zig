//! **How evenly frames reach the screen** — the pacing line a window host logs
//! every five seconds (docs/RENDERING.md -> "Smooth motion", docs/TESTING.md ->
//! "The perf monitor").
//!
//! A frame counter that reads 60 fps says how MANY frames were shown, not how
//! evenly the game moved in them. The game simulates in fixed 1/60 s steps
//! (`ops.Session.advance`), and a frame shows what the steps before it left.
//! When the display's frames and the steps drift — a 59.94 Hz panel, a 144 Hz
//! one, a frame that took 18 ms — some frames run two steps and some none, and
//! the picture judders while the counter still says 60. So a host notes, for
//! every frame it puts on screen:
//!
//! - its **interval**: the real time since the frame before;
//! - how many fixed **steps** it ran;
//! - the simulated time it **shows** — the last step's end, or a point between
//!   the last two steps when the host draws interpolated (`scene/smooth_motion.zig`);
//! - how long each of the host's own **parts** of the frame took (the editor's
//!   phases, the game window's tick / render / present).
//!
//! The report says the interval's mean, p50, p95, p99 and worst; how many
//! frames ran 0, 1, 2 and 3 or more steps; and **how evenly the shown time
//! advanced**: its p5, p50 and p95 from one frame to the next, and how many
//! frames advanced it by more than a quarter step (4.2 ms) away from the mean
//! interval. On a fixed-refresh display each frame is one refresh, so an even
//! game advances every frame by the same amount — the mean interval — even
//! where the loop's own timer jitters (a compositor at another rate wakes it
//! 14 or 21 ms apart for a 60 Hz panel); a frame that showed no new step reads
//! 0, one that showed two 33.3. And the worst frame's parts, so a spike names
//! its cause.
//!
//! ```
//! pacing 300 frames: interval mean 16.69 · p50 14.03 · p95 21.38 · p99 21.68 · max 23.12 ms;
//!   steps 0×91 1×118 2×91 3+×0; shown advance p5 0.00 · p50 16.68 · p95 33.33 ms,
//!   uneven on 182 of 299 frames; worst 23.12 ms: input 0.01 · tick 0.44 · wait 9.95 · draw 1.06 · present 0.04
//! ```
//!
//! Pure and allocation-free (fixed histograms, so one record holds a
//! five-second window or a whole run alike), so it is held in the fast tier
//! and a host's frame costs nothing extra to note.
const std = @import("std");

/// The histograms' resolution: 0.05 ms, so a percentile is read to the
/// nearest 0.05 ms (its bin's middle).
pub const bin_ns: u64 = 50_000;

/// Bins up to 100 ms; a longer frame lands in the last bin, and the exact
/// worst is kept beside the histogram.
pub const bin_count: usize = 2000;

/// One fixed step, in nanoseconds (`ops.Session.fixed_dt` is 1/60 s).
pub const step_ns: u64 = 16_666_667;

/// A frame whose shown time advanced by more than this away from the mean
/// interval counts as uneven: a quarter of a step, 4.2 ms. A frame that
/// showed no new step at 60 Hz is 16.7 ms off, one that showed two steps
/// 16.7 the other way; at 144 Hz a frame that showed none is 6.9 ms off.
pub const uneven_threshold_ns: u64 = step_ns / 4;

/// Frames that ran 0, 1, 2 and 3 or more steps.
pub const step_buckets: usize = 4;

/// A histogram of nanosecond spans in `bin_ns` bins, its exact worst kept.
pub const Histogram = struct {
    bins: [bin_count]u32 = @splat(0),
    count: u32 = 0,
    sum_ns: u64 = 0,
    max_ns: u64 = 0,

    pub fn add(self: *Histogram, ns: u64) void {
        const bin: usize = @intCast(@min(ns / bin_ns, bin_count - 1));
        self.bins[bin] +|= 1;
        self.count +|= 1;
        self.sum_ns +|= ns;
        self.max_ns = @max(self.max_ns, ns);
    }

    /// The nearest-rank percentile: the middle of the bin the `rank`-th
    /// percent of the spans falls into, never past the exact worst.
    pub fn percentile(self: *const Histogram, rank: u64) u64 {
        if (self.count == 0) return 0;
        const wanted: u64 = @max((rank * self.count + 99) / 100, 1);
        var seen: u64 = 0;
        for (self.bins, 0..) |count, bin| {
            seen += count;
            if (seen >= wanted) return @min(@as(u64, bin) * bin_ns + bin_ns / 2, self.max_ns);
        }
        return self.max_ns;
    }

    pub fn mean(self: *const Histogram) u64 {
        if (self.count == 0) return 0;
        return self.sum_ns / self.count;
    }

    /// How many spans lie more than `distance` away from `centre`, by their
    /// bins' middles.
    pub fn countAway(self: *const Histogram, centre: u64, distance: u64) u32 {
        var total: u32 = 0;
        for (self.bins, 0..) |count, bin| {
            if (count == 0) continue;
            const middle: u64 = @as(u64, bin) * bin_ns + bin_ns / 2;
            const away = if (middle > centre) middle - centre else centre - middle;
            if (away > distance) total +|= count;
        }
        return total;
    }
};

/// The pacing record of a host whose frame is split into the parts of `Part`
/// (an enum): the editor's phases, the game window's own.
pub fn Pacing(comptime Part: type) type {
    return struct {
        const Self = @This();

        /// How many parts a frame is split into.
        pub const part_count = std.enums.values(Part).len;

        /// What one rendered frame says about itself.
        pub const Frame = struct {
            /// Real nanoseconds since the previous frame was noted.
            interval_ns: u64,
            /// Fixed steps this frame ran.
            steps: u32 = 0,
            /// Whole steps the frame owed and dropped, because its steps had
            /// already cost a step's worth of real time (`runtime/frame_steps.zig`).
            dropped: u32 = 0,
            /// The simulated nanoseconds since Play this frame SHOWS; null
            /// while nothing plays (stopped, paused, a menu up), which keeps
            /// the frame out of the motion figures.
            shown_ns: ?u64 = null,
            /// Simulated seconds per real second (`set_time_controls`): at
            /// 0.25 an even frame advances a quarter of its interval, and the
            /// shown advance is counted divided by it.
            time_scale: f32 = 1,
            /// Nanoseconds each part of the host's frame took.
            parts_ns: [part_count]u64 = @splat(0),
        };

        /// The real intervals between frames.
        intervals: Histogram = .{},
        /// Frames that ran 0, 1, 2 and 3+ steps.
        steps: [step_buckets]u32 = @splat(0),
        /// Steps dropped in the window.
        dropped: u64 = 0,
        /// How far the shown time advanced from one playing frame to the
        /// next (in real time: divided by the time scale).
        shown: Histogram = .{},
        /// The slowest frame of the window, with its parts.
        worst: ?Frame = null,
        /// What the previous frame showed, across windows (a report must not
        /// cost the next frame its measurement).
        last_shown_ns: ?u64 = null,

        /// Note one rendered frame.
        pub fn note(self: *Self, frame: Frame) void {
            self.intervals.add(frame.interval_ns);
            self.steps[@min(frame.steps, step_buckets - 1)] +|= 1;
            self.dropped +|= frame.dropped;
            if (self.worst == null or frame.interval_ns > self.worst.?.interval_ns) self.worst = frame;

            const shown = frame.shown_ns orelse {
                self.last_shown_ns = null;
                return;
            };
            defer self.last_shown_ns = shown;
            // The first playing frame, or a new play (Stop, a scene load:
            // the shown time starts again from 0), has nothing to compare.
            const previous = self.last_shown_ns orelse return;
            if (shown < previous) return;
            const scale: f64 = if (std.math.isFinite(frame.time_scale) and frame.time_scale > 0) frame.time_scale else 1;
            self.shown.add(@intFromFloat(@as(f64, @floatFromInt(shown - previous)) / scale));
        }

        /// Start a new window (what the motion figures compare against is kept).
        pub fn reset(self: *Self) void {
            const shown = self.last_shown_ns;
            self.* = .{};
            self.last_shown_ns = shown;
        }

        /// The window's figures.
        pub fn summary(self: *const Self) Summary {
            var result = Summary{ .frames = self.intervals.count, .steps = self.steps, .dropped = self.dropped };
            if (self.intervals.count > 0) {
                result.mean_ns = self.intervals.mean();
                result.p50_ns = self.intervals.percentile(50);
                result.p95_ns = self.intervals.percentile(95);
                result.p99_ns = self.intervals.percentile(99);
                result.max_ns = self.intervals.max_ns;
            }
            if (self.shown.count > 0) {
                result.motion_frames = self.shown.count;
                result.shown_p5_ns = self.shown.percentile(5);
                result.shown_p50_ns = self.shown.percentile(50);
                result.shown_p95_ns = self.shown.percentile(95);
                result.uneven_frames = self.shown.countAway(result.mean_ns, uneven_threshold_ns);
            }
            if (self.worst) |worst| {
                result.worst_ns = worst.interval_ns;
                result.worst_parts_ns = worst.parts_ns;
            }
            return result;
        }

        /// The window's figures, for a `{f}` in a log line.
        pub const Summary = struct {
            frames: u32 = 0,
            mean_ns: u64 = 0,
            p50_ns: u64 = 0,
            p95_ns: u64 = 0,
            p99_ns: u64 = 0,
            max_ns: u64 = 0,
            steps: [step_buckets]u32 = @splat(0),
            /// Steps dropped: the game ran slower than real time.
            dropped: u64 = 0,
            /// Frames whose shown advance was measured.
            motion_frames: u32 = 0,
            shown_p5_ns: u64 = 0,
            shown_p50_ns: u64 = 0,
            shown_p95_ns: u64 = 0,
            /// Frames whose shown advance strayed more than
            /// `uneven_threshold_ns` from the mean interval.
            uneven_frames: u32 = 0,
            worst_ns: u64 = 0,
            worst_parts_ns: [part_count]u64 = @splat(0),

            pub fn format(self: Summary, writer: *std.Io.Writer) std.Io.Writer.Error!void {
                try writer.print("pacing {d} frames: interval mean {d:.2} · p50 {d:.2} · p95 {d:.2} · p99 {d:.2} · max {d:.2} ms; steps 0×{d} 1×{d} 2×{d} 3+×{d}", .{
                    self.frames,
                    ms(self.mean_ns),
                    ms(self.p50_ns),
                    ms(self.p95_ns),
                    ms(self.p99_ns),
                    ms(self.max_ns),
                    self.steps[0],
                    self.steps[1],
                    self.steps[2],
                    self.steps[3],
                });
                if (self.dropped > 0) try writer.print(", {d} dropped (the steps cost more than the time they simulate: the game ran slow)", .{self.dropped});
                if (self.motion_frames > 0) {
                    try writer.print("; shown advance p5 {d:.2} · p50 {d:.2} · p95 {d:.2} ms, uneven on {d} of {d} frames", .{
                        ms(self.shown_p5_ns),
                        ms(self.shown_p50_ns),
                        ms(self.shown_p95_ns),
                        self.uneven_frames,
                        self.motion_frames,
                    });
                }
                if (self.frames > 0) {
                    try writer.print("; worst {d:.2} ms:", .{ms(self.worst_ns)});
                    for (std.enums.values(Part), 0..) |part, index| {
                        try writer.print("{s} {s} {d:.2}", .{ if (index == 0) "" else " ·", @tagName(part), ms(self.worst_parts_ns[index]) });
                    }
                }
            }
        };
    };
}

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

test {
    _ = @import("pacing_tests.zig");
}
