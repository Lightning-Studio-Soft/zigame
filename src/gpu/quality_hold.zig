//! Choose the picture from the cost of drawing it. The trials only step
//! down. Once settled only ScaleHold can change the resolution.
//! Neither the simulation nor a saved game sees a device's measurements.
const std = @import("std");
const ScaleHold = @import("scale_hold.zig").ScaleHold;
const Quality = @import("../project/rendering_settings.zig").Resolution.Quality;

/// One window's trials. The GPU answers a few pictures late. Every trial,
/// including a change at the same scale, gets its own ScaleHold number.
pub const QualityHold = struct {
    /// A change of world, target size, budget or limits starts new trials.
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
    samples: [9]f32 = @splat(0),
    count: usize = 0,

    /// Start or resume measurement. A closed gate holds both the quality
    /// and the size, including when delayed replies are still arriving.
    pub fn begin(self: *QualityHold, hold: *ScaleHold, request: Request, allowed: bool) void {
        // Defer a resize until the next safe opportunity. A new world
        // cannot inherit a previous game's choice, even with the gate shut.
        if (self.request == null or self.request.?.world != request.world or
            (allowed and !std.meta.eql(self.request.?, request)))
        {
            self.* = .{ .request = request };
            self.start(hold, .standard);
        }
        self.freeze(hold, !allowed);
    }

    pub fn freeze(self: *QualityHold, hold: *ScaleHold, frozen: bool) void {
        if (self.frozen == frozen) return;
        self.frozen = frozen;
        hold.number +%= 1;
    }

    fn start(self: *QualityHold, hold: *ScaleHold, level: Quality) void {
        self.level = level;
        self.count = 0;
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
        if (self.fixed) return hold.heardOf(ms, number);
        self.samples[self.count] = ms;
        self.count += 1;
        const budget = hold.budget();
        // Do not spend several seconds trying intermediate levels on a
        // device where even the quickest picture is many frames late.
        if (self.count == 3 and @min(self.samples[0], self.samples[1], self.samples[2]) > 6 * budget)
            return self.start(hold, .minimum);
        if (self.count < self.samples.len) return;
        std.mem.sort(f32, &self.samples, {}, std.sort.asc(f32));
        const usual = self.samples[self.samples.len / 2];
        if (usual > 0.82 * budget) switch (self.level) {
            .standard => return self.start(hold, .balanced),
            .balanced => return self.start(hold, .low),
            .low => if (usual > 2 * budget) return self.start(hold, .minimum),
            else => unreachable,
        };
        self.fixed = true;
        // Hand the steady cost of this level to the existing size controller.
        for (0..3) |_| hold.heardOf(usual, number);
    }
};

test {
    _ = @import("quality_hold_tests.zig");
}
