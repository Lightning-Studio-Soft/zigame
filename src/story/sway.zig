//! **A camera held by hand, and one that is shaken** (docs/STORY.md →
//! "Cameras"): noise from a whole-number hash, smooth between its points.
//!
//! It reads the time and nothing else, so the same moment sways the same way
//! played, scrubbed or on another machine, and nothing is remembered between
//! ticks.
const std = @import("std");

/// How a moment moves the camera, before its strength: metres along its own
/// right, up and back, and degrees about them.
pub const Sway = struct {
    shift: [3]f32 = .{ 0, 0, 0 },
    turn: [3]f32 = .{ 0, 0, 0 },
};

/// A person holding a camera: slow weight from foot to foot, and a small
/// tremble over it. `seed` sets two shots apart.
pub fn handheld(time: f64, strength: f32, seed: u32) Sway {
    if (!(strength > 0)) return .{};
    var sway: Sway = .{};
    for (0..3) |axis| {
        const channel: u32 = @intCast(axis);
        const slow = noise(time * 0.55, seed, channel);
        const quick = noise(time * 1.9, seed, channel + 3);
        sway.shift[axis] = (slow * 0.028 + quick * 0.006) * strength;
        const slow_turn = noise(time * 0.7, seed, channel + 6);
        const quick_turn = noise(time * 2.6, seed, channel + 9);
        sway.turn[axis] = (slow_turn * 0.75 + quick_turn * 0.22) * strength;
    }
    // A held camera tilts less than it pans.
    sway.turn[2] *= 0.5;
    return sway;
}

/// A blow: strongest at once and dying away. `along` is how much of it has
/// gone, 0 to 1; `strength` its metres at the start.
pub fn shake(time: f64, along: f64, strength: f32, seed: u32) Sway {
    if (!(strength > 0) or along < 0 or along >= 1) return .{};
    const left: f32 = @floatCast(1 - along);
    const now = strength * left * left;
    var sway: Sway = .{};
    for (0..3) |axis| {
        const channel: u32 = @intCast(axis);
        sway.shift[axis] = noise(time * 17, seed, channel + 12) * now;
        // A metre of shake turns the head about six degrees as well.
        sway.turn[axis] = noise(time * 14, seed, channel + 15) * now * 6;
    }
    sway.shift[2] *= 0.4;
    return sway;
}

/// Smooth noise from -1 to 1, a new direction every whole number of `place`.
pub fn noise(place: f64, seed: u32, channel: u32) f32 {
    const whole = @floor(place);
    const part = place - whole;
    // Far past any time line's end; keeps the cast honest for a wild clock.
    const cell: u32 = @intFromFloat(@mod(whole, 1_000_000_000));
    const before = cellValue(cell, seed, channel);
    const after = cellValue(cell +% 1, seed, channel);
    const smooth = part * part * part * (part * (part * 6 - 15) + 10);
    return @floatCast(before + (after - before) * smooth);
}

/// A number from -1 to 1 for one cell, from its bits alone.
fn cellValue(cell: u32, seed: u32, channel: u32) f64 {
    var bits = cell *% 0x9E37_79B1 ^ seed *% 0x85EB_CA77 ^ channel *% 0xC2B2_AE3D;
    bits ^= bits >> 15;
    bits *%= 0x2C1B_3C6D;
    bits ^= bits >> 12;
    bits *%= 0x297A_2D39;
    bits ^= bits >> 15;
    return @as(f64, @floatFromInt(bits)) / @as(f64, std.math.maxInt(u32)) * 2 - 1;
}

test {
    _ = @import("sway_tests.zig");
}
