//! **What a frame of the last second takes on the CPU** (docs/TESTING.md →
//! "Why is it slow?"), from the monitor's samples or a run's: the steps of
//! the game one picture owes at the budget, and that picture. A sample may
//! have either without the other, for a display is not as fast as the game's
//! own clock. Those that stood out are left out (`steady.zig`), for they are
//! told as stutters.
const std = @import("std");
const perf = @import("perf.zig");
const steady = @import("steady.zig");
const stepsOwed = @import("frame_report.zig").stepsOwed;

comptime {
    std.debug.assert(steady.frames == perf.window_frames);
}

pub const Window = struct {
    /// Samples that count whole. 0: nothing says yet how fast the game is.
    frames: u64 = 0,
    /// Steps of the game one picture owes.
    owed: u32 = 1,
    /// The slowest of all of them, whether it counts or not, with the steps
    /// it owed and did not have.
    worst_ms: f64 = 0,
    /// The steps and the pictures that count, and what they took together.
    steps: Sums = .{},
    pictures: Sums = .{},

    const Sums = struct {
        count: u64 = 0,
        ns: u64 = 0,
        systems_ns: [perf.system_count]u64 = @splat(0),
        screens_ns: u64 = 0,
        others_ns: u64 = 0,

        /// Of one of them, in milliseconds.
        fn mean(self: *const Sums, sum_ns: u64) f64 {
            return perf.nsToMs(sum_ns) / @as(f64, @floatFromInt(@max(self.count, 1)));
        }
    };

    /// What of the samples is looked at, and which of them count.
    const Marks = struct {
        costs: [steady.frames]u64 = undefined,
        len: usize = 0,
        counts: [steady.frames]bool = undefined,
        read: usize = 0,

        fn add(self: *Marks, cost_ns: u64) void {
            self.costs[self.len] = cost_ns;
            self.len += 1;
        }

        fn mark(self: *Marks, from_start: bool) void {
            steady.mark(self.costs[0..self.len], from_start, self.counts[0..self.len]);
        }

        fn next(self: *Marks) bool {
            defer self.read += 1;
            return self.counts[self.read];
        }
    };

    /// `samples`: the oldest first. `from_start`: the first of them is the
    /// first since Play or since a level was loaded. It makes what every
    /// later one finds ready, and alone it says nothing.
    pub fn of(samples: []const perf.Sample, from_start: bool, budget_ms: f64) Window {
        var window = Window{ .owed = stepsOwed(budget_ms) };
        if (samples.len <= @intFromBool(from_start)) return window;
        var steps = Marks{};
        var pictures = Marks{};
        for (samples) |*sample| {
            if (sample.steps != 0) steps.add(sample.tick_ns / sample.steps);
            if (sample.pictures != 0) pictures.add(sample.systemNs(.render) / sample.pictures);
        }
        steps.mark(from_start);
        pictures.mark(from_start);
        for (samples) |*sample| {
            const step_counts = sample.steps == 0 or steps.next();
            const picture_counts = sample.pictures == 0 or pictures.next();
            window.frames += @intFromBool(step_counts and picture_counts);
            if (step_counts) window.addStep(sample);
            if (picture_counts) window.addPicture(sample);
        }
        if (window.steps.count + window.pictures.count != 0) window.frames = @max(window.frames, 1);
        const step_ms = window.steps.mean(window.steps.ns);
        for (samples) |*sample| {
            const missing: f64 = @floatFromInt(window.owed -| sample.steps);
            window.worst_ms = @max(window.worst_ms, sample.costMs() + missing * step_ms);
        }
        return window;
    }

    fn addStep(self: *Window, sample: *const perf.Sample) void {
        const sums = &self.steps;
        sums.count += sample.steps;
        sums.ns += sample.tick_ns;
        sums.others_ns += sample.others_ns -| sample.picture_others_ns;
        for (&sums.systems_ns, sample.systems) |*sum, ns| sum.* += ns;
    }

    fn addPicture(self: *Window, sample: *const perf.Sample) void {
        const sums = &self.pictures;
        sums.count += sample.pictures;
        sums.ns += sample.systemNs(.render);
        sums.screens_ns += sample.screens_ns;
        sums.others_ns += sample.picture_others_ns;
    }

    /// What is `ms` in a step, in a frame.
    pub fn ofFrame(self: *const Window, step_ms: f64) f64 {
        return step_ms * @as(f64, @floatFromInt(self.owed));
    }

    /// The steps of a frame.
    pub fn tickMs(self: *const Window) f64 {
        return self.ofFrame(self.steps.mean(self.steps.ns));
    }

    /// Its picture.
    pub fn drawMs(self: *const Window) f64 {
        return self.pictures.mean(self.pictures.ns);
    }

    /// Of the picture, the game's screens.
    pub fn screensMs(self: *const Window) f64 {
        return self.pictures.mean(self.pictures.screens_ns);
    }

    /// One system of its steps, or the picture.
    pub fn systemMs(self: *const Window, system: perf.System) f64 {
        if (system == .render) return self.drawMs();
        return self.ofFrame(self.steps.mean(self.steps.systems_ns[@backingInt(system)]));
    }

    /// What other programs had the processor for.
    pub fn othersMs(self: *const Window) f64 {
        return self.ofFrame(self.steps.mean(self.steps.others_ns)) + self.pictures.mean(self.pictures.others_ns);
    }
};

test {
    _ = @import("frame_window_tests.zig");
}
