//! **Arithmetic a tick can share between machines** (docs/TESTING.md →
//! "Determinism"): nothing says how a C library rounds the last bit of `exp`
//! or `log10`, and two machines whose libraries differ there would move a body
//! apart by it. These are made of additions, multiplications and divisions,
//! which every machine rounds alike; so are `zmath`'s sines and std's
//! arctangents.
const std = @import("std");

/// What is left of 1 when it dies out by a factor of e for each 1 of `over`:
/// e to the power minus `over`. 1 for nothing and less.
pub fn fading(over: f32) f32 {
    if (!(over > 0)) return 1;
    if (over > 100) return 0;
    // Halved until a few terms of the series say it, and squared back.
    var small: f64 = over;
    var halvings: u32 = 0;
    while (small > 0.0625) : (halvings += 1) small *= 0.5;
    var left = 1 - small * (1 - small / 2 * (1 - small / 3 * (1 - small / 4 * (1 - small / 5))));
    for (0..halvings) |_| left *= left;
    return @floatCast(left);
}

/// The power of ten `value` begins with: 0 from 1 to below 10, 1 from 10 to
/// below 100, -1 from 0.1 to below 1. 0 for what is not above 0.
pub fn magnitude(value: f64) i32 {
    if (!(value > 0) or std.math.isInf(value)) return 0;
    var power: i32 = 0;
    var at = value;
    while (at >= 10) : (power += 1) at /= 10;
    while (at < 1) : (power -= 1) at *= 10;
    return power;
}

test {
    _ = @import("steady_tests.zig");
}
