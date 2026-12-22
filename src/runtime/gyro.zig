//! **Turning the controller, as two axes** (docs/CONTROLS.md -> "Aiming by
//! tilting"). A controller that feels itself turn says how fast, about three
//! axes; this makes of it two axes like a stick's, `gyrox` to the right and
//! `gyroy` down, and leaves out what a hand did not do: a cheap sensor says a
//! little while it lies on the table, and a hand is never quite still.
//!
//! Which actions it moves, and when, is the player's own setting
//! (`player_settings.effective`); a controller is asked to feel it only while
//! somebody's map does (`ops/pad_ops.zig`).
//!
//! Pure: `platform/gamepad.zig` has one `Gyro` for each controller.
const std = @import("std");

/// What it reports as, beside a pad's sticks and triggers.
pub const x_axis = "gyrox";
pub const y_axis = "gyroy";

/// The speed that reads as 1, in degrees a second: how fast a view of the
/// usual speed (a `PlayerController`'s) turns with the stick all the way over.
/// So at 100% the view turns as far as the hands do, however many frames the
/// screen draws.
pub const full_speed: f32 = 180;

/// Slower than this, in degrees a second, is a hand that wants to hold still:
/// the slower, the less of it counts.
const calm_speed: f32 = 1.5;

/// What it reads at rest is learned while it says nearly the same, this long.
const still_seconds: f32 = 1.5;
/// How much it may say meanwhile, and how much of an error it can have: a
/// hand trembles more than the first, and no sensor is out by the second.
const still_wobble: f32 = 0.012;
const most_wrong: f32 = 0.08;

pub const Gyro = struct {
    /// What it says while nothing turns it, radians a second.
    zero: [3]f32 = @splat(0),
    lowest: [3]f32 = @splat(0),
    highest: [3]f32 = @splat(0),
    /// Seconds it has said nearly the same.
    still: f32 = 0,

    /// **How fast it turns**, right and down, 1 being `full_speed`. `rates` is
    /// radians a second about the axis to its right, up and towards the player,
    /// against the clock seen from their ends, `seconds` how long since the
    /// last.
    pub fn step(self: *Gyro, rates: [3]f32, seconds: f32) [2]f32 {
        for (rates) |rate| if (!std.math.isFinite(rate)) return .{ 0, 0 };
        // A frame that took long says nothing of the time it does not know.
        if (seconds > 0) self.learn(rates, @min(seconds, 0.1));
        const right = -std.math.radiansToDegrees(rates[1] - self.zero[1]);
        const down = -std.math.radiansToDegrees(rates[0] - self.zero[0]);
        const speed = std.math.hypot(right, down);
        const share = (if (speed < calm_speed) speed / calm_speed else 1) / full_speed;
        return .{ right * share, down * share };
    }

    fn learn(self: *Gyro, rates: [3]f32, seconds: f32) void {
        var near = self.still > 0;
        for (rates, &self.lowest, &self.highest) |rate, *low, *high| {
            low.* = @min(low.*, rate);
            high.* = @max(high.*, rate);
            if (high.* - low.* > still_wobble or @abs(rate) > most_wrong) near = false;
        }
        if (!near) {
            self.lowest = rates;
            self.highest = rates;
            self.still = seconds;
            return;
        }
        self.still += seconds;
        if (self.still < still_seconds) return;
        for (&self.zero, self.lowest, self.highest) |*zero, low, high| zero.* = (low + high) / 2;
        self.still = seconds;
        self.lowest = rates;
        self.highest = rates;
    }
};

test {
    _ = @import("gyro_tests.zig");
}
