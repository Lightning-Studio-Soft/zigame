//! **How a value travels between two moments** (docs/STORY.md → "Curves"): the
//! named eases a time line's rows use, and the drawn curve of four numbers.
//!
//! Everything here is `+ - * /` alone, so a door half open at tick 100 is half
//! open to the last bit on every machine: what a time line writes is world
//! state, and the state digest reads it.
const std = @import("std");

pub const Ease = enum {
    /// Between two keys: starts and stops softly. Through several: flows on,
    /// and never goes past a key's value (`timeline_eval.zig`).
    smooth,
    /// The same speed all the way.
    linear,
    /// Holds, then jumps at the end.
    step,
    /// Starts slowly.
    in,
    /// Stops slowly.
    out,
    /// Starts and stops slowly, at every key.
    in_out,
    /// Goes a little too far and comes back.
    overshoot,
    /// Lands, and bounces twice.
    bounce,
};

/// How far along (0 to 1) something is when `progress` (0 to 1) of its time has gone.
pub fn apply(ease: Ease, progress: f64) f64 {
    const amount = std.math.clamp(progress, 0, 1);
    const left = 1 - amount;
    return switch (ease) {
        .smooth => amount * amount * (3 - 2 * amount),
        .linear => amount,
        .step => if (amount >= 1) 1 else 0,
        .in => amount * amount * amount,
        .out => 1 - left * left * left,
        .in_out => if (amount < 0.5) 4 * amount * amount * amount else 1 - 4 * left * left * left,
        // The cubic that passes 1 by a tenth on its way to it.
        .overshoot => 1 - left * left * ((overshoot_pull + 1) * left - overshoot_pull),
        .bounce => bounceOut(amount),
    };
}

/// What makes `overshoot` pass its end by 10 %.
const overshoot_pull: f64 = 1.70158;

/// Three parabolas: a fall, and two smaller bounces.
fn bounceOut(amount: f64) f64 {
    const steepness = 7.5625;
    const span = 2.75;
    if (amount < 1.0 / span) return steepness * amount * amount;
    if (amount < 2.0 / span) return steepness * (amount - 1.5 / span) * (amount - 1.5 / span) + 0.75;
    if (amount < 2.5 / span) return steepness * (amount - 2.25 / span) * (amount - 2.25 / span) + 0.9375;
    return steepness * (amount - 2.625 / span) * (amount - 2.625 / span) + 0.984375;
}

/// A curve drawn as its two handles, `x1, y1, x2, y2`: the cubic from (0, 0)
/// to (1, 1) that art tools and web pages write the same way. `x` is time and
/// is kept inside 0 to 1, so the curve never runs backwards.
pub fn drawn(curve: [4]f32, progress: f64) f64 {
    const amount = std.math.clamp(progress, 0, 1);
    if (amount <= 0) return 0;
    if (amount >= 1) return 1;
    const first_x: f64 = std.math.clamp(curve[0], 0, 1);
    const second_x: f64 = std.math.clamp(curve[2], 0, 1);
    var low: f64 = 0;
    var high: f64 = 1;
    // Halving finds the place on the curve to more digits than an f32 keeps,
    // in the same number of steps for every curve.
    for (0..40) |_| {
        const middle = (low + high) * 0.5;
        if (cubic(first_x, second_x, middle) < amount) low = middle else high = middle;
    }
    return cubic(curve[1], curve[3], (low + high) * 0.5);
}

/// The cubic with ends 0 and 1 and handles `first` and `second`, at `along`.
fn cubic(first: f64, second: f64, along: f64) f64 {
    const left = 1 - along;
    return 3 * left * left * along * first + 3 * left * along * along * second + along * along * along;
}

test {
    _ = @import("ease_tests.zig");
}
