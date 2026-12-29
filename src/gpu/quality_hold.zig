//! Choose the picture from the cost of drawing it. The trials only step
//! down. Once settled only ScaleHold can change the resolution.
//! Neither the simulation nor a saved game sees a device's measurements.
const std = @import("std");
const ScaleHold = @import("scale_hold.zig").ScaleHold;
const Quality = @import("../project/rendering_settings.zig").Resolution.Quality;

/// One window's trials. The GPU answers a few pictures late. Every trial,
/// including a change at the same scale, gets its own ScaleHold number.
pub const QualityHold = struct {
    const sample_count = 9;

    /// The view last measured. Compare it with the next view that can be measured.
    pub const Request = struct {
        world: u64,
        width: u32,
        height: u32,
        scale: ScaleHold.Asked,
    };

    request: ?Request = null,
    level: Quality = .standard,
    fixed: bool = false,
    frozen: bool = false,
    /// The frames lack light that is on its way (`lack`). One that is too slow without it is
    /// too slow, but none is quick enough yet.
    lacking: bool = false,
    /// As far as such frames tell, this level will do. The size follows them meanwhile.
    will_do: bool = false,
    /// The gate was open while a light was on its way. It can't hold a choice that nobody could
    /// make, so the trials go on behind it until one is made with the light. Loading a scene
    /// makes no choice either.
    late: bool = false,
    samples: [sample_count + 2]f32 = @splat(0),
    count: usize = 0,
    /// The last finished choice, for a gate that shuts before the next one is.
    kept: ?Kept = null,

    const Kept = struct { request: Request, level: Quality, hold: ScaleHold, lacking: bool, late: bool };

    /// Start or resume measurement. A closed gate holds both the quality
    /// and the size, including when delayed replies are still arriving.
    pub fn begin(self: *QualityHold, hold: *ScaleHold, request: Request, allowed: bool) void {
        // Keep the title's choice through scene loads and resizes. Leaving
        // the old request in place makes the next open view start afresh
        // if anything changed while the gate was closed.
        if (self.request == null or (allowed and !std.meta.eql(self.request.?, request))) {
            const kept: ?Kept = if (self.fixed) .{ .request = self.request.?, .level = self.level, .hold = hold.*, .lacking = self.lacking, .late = self.late } else self.kept;
            self.* = .{ .request = request, .kept = kept, .late = self.late and !self.fixed };
            self.start(hold, .standard);
        }
        // A loaded scene is drawn once before its scripts can shut the gate,
        // and a pause menu may open it for a moment. That is no new choice.
        if (!allowed and !self.fixed) if (self.kept) |kept| {
            const number = hold.number;
            self.* = .{ .request = kept.request, .level = kept.level, .fixed = true, .lacking = kept.lacking, .late = kept.late };
            hold.* = kept.hold;
            hold.number = number +% 1;
        };
        self.freeze(hold, !allowed and !self.late);
    }

    /// Whether the frames from here on lack light that is on its way.
    pub fn lack(self: *QualityHold, hold: *ScaleHold, lacking: bool) void {
        if (lacking) {
            if (self.fixed) return;
            self.lacking = true;
            self.waits();
        } else if (self.lacking) {
            self.lacking = false;
            // What fits without the light tells nothing about it. Measure the level anew, at the
            // project's own size. The smallest picture is the last level, and grows by itself.
            if (self.level == .minimum) hold.again() else self.start(hold, self.level);
        }
    }

    /// The next frames have another light than their level will, or none. They can't choose it.
    pub fn waits(self: *QualityHold) void {
        if (!self.fixed and !self.frozen) self.late = true;
    }

    pub fn freeze(self: *QualityHold, hold: *ScaleHold, frozen: bool) void {
        if (self.frozen == frozen) return;
        self.frozen = frozen;
        hold.number +%= 1;
    }

    fn start(self: *QualityHold, hold: *ScaleHold, level: Quality) void {
        self.level = level;
        self.count = 0;
        self.will_do = false;
        var scale = self.request.?.scale;
        if (level == .minimum) {
            // Begin small on a very slow device. The scale can grow from
            // there without another sequence of over-budget frames.
            scale.frame_rate = @min(scale.frame_rate, 30);
            scale.start = scale.least;
            self.fixed = true;
        }
        hold.* = .{ .number = hold.number };
        _ = hold.begin(scale);
    }

    /// One completed picture. A median rejects compilation and upload spikes.
    /// Leave room for a closer view than the one the game opens on.
    pub fn heardOf(self: *QualityHold, hold: *ScaleHold, ms: f32, number: u32) void {
        if (self.frozen or number != hold.number or !(ms > 0) or !std.math.isFinite(ms)) return;
        if (self.fixed or self.will_do) {
            hold.heardOf(ms, number);
            if (self.late and self.fixed and !self.lacking and hold.fits()) self.late = false;
            return;
        }
        self.samples[self.count] = ms;
        self.count += 1;
        const budget = hold.budget();
        // Do not spend several seconds trying intermediate levels on a
        // device where even the quickest picture is many frames late.
        if (self.count == 3 and @min(self.samples[0], self.samples[1], self.samples[2]) > 6 * budget)
            return self.start(hold, .minimum);
        if (self.count != sample_count and self.count != self.samples.len) return;
        const times = self.samples[0..self.count];
        std.mem.sort(f32, times, {}, std.sort.asc(f32));
        const middle = times.len / 2;
        const usual = times[middle];
        const limit = if (self.level == .low) 2 * budget else 0.82 * budget;
        if (usual > limit) {
            // Five slow frames can be startup work. When only one vote
            // separates the two choices, take two more times to decide.
            if (self.count == sample_count and times[middle - 1] <= limit) return;
            return self.start(hold, switch (self.level) {
                .standard => .balanced,
                .balanced => .low,
                .low => .minimum,
                else => unreachable,
            });
        }
        if (self.lacking) self.will_do = true else self.fixed = true;
        // Hand the steady cost of this level to the existing size controller.
        for (0..3) |_| hold.heardOf(usual, number);
    }
};

test {
    _ = @import("quality_hold_tests.zig");
}
