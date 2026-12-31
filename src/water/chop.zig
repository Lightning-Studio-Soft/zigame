//! **The small waves of water one sees into** (docs/RENDERING.md → "Water one sees
//! into"): nine of them, each as fast as deep water carries a wave of its length.
//! `shaders/water.wgsl` has the same nine as a table of its own, and for a lower picture
//! quality they are drawn once a frame from here (`gpu/water_chops.zig`).
const std = @import("std");

pub const count = 9;
/// The longest, metres. Each is `shorter` times the one before.
const longest: f64 = 2.3;
const shorter: f64 = 0.71;
const gravity: f64 = 9.81;

const Wave = struct {
    /// Which way it goes in a wind along X, of length one.
    way: [2]f64,
    /// Radians a metre.
    number: f64,
    /// Where it is at first, radians.
    start: f64,

    /// Radians a second, as fast as deep water carries a wave with this many a metre.
    fn speed(number: f64) f64 {
        return @sqrt(gravity * number);
    }
};

/// No two go the same way, and the shorter ones turn further from the wind.
fn waveOf(index: usize) Wave {
    const nth: f64 = @floatFromInt(index);
    const spread = nth * 0.618034 + 0.31;
    const turn = ((spread - @floor(spread)) * 2 - 1) * (0.6 + 0.07 * nth);
    return .{
        .way = .{ @cos(turn), @sin(turn) },
        .number = 2 * std.math.pi / (longest * std.math.pow(f64, shorter, nth)),
        .start = nth * 1.7,
    };
}

/// For a lower picture quality the waves are drawn once a frame, three to a square
/// (`gpu/water_chops.zig`), and each is bent and stretched a little to fit its square a
/// whole number of times. No square goes into another, so all of them together never come
/// round.
pub const square_count = 3;
const on_each = count / square_count;

/// Metres along the square `index`: eight of its longest wave.
pub fn squareSide(index: usize) f32 {
    return @floatCast(8 * longest * std.math.pow(f64, shorter, @as(f64, @floatFromInt(index * on_each))));
}

/// The waves on their squares at `time`, in a wind along these: how often each goes round
/// along its square and across it, where it is now, radians, and a turn as radians a metre.
pub fn onSquares(time: f32) [count][4]f32 {
    var out: [count][4]f32 = undefined;
    for (&out, 0..) |*to, index| {
        const free = waveOf(index);
        const turn = 2 * std.math.pi / @as(f64, squareSide(index / on_each));
        const along = @round(free.way[0] * free.number / turn);
        const across = @round(free.way[1] * free.number / turn);
        // Whole turns of it say nothing, and take the last digits.
        const now = @mod(free.start - Wave.speed(@sqrt(along * along + across * across) * turn) * @as(f64, time), 2 * std.math.pi);
        to.* = .{ @floatCast(along), @floatCast(across), @floatCast(now), @floatCast(turn) };
    }
    return out;
}

test "water chop: the shader's table is these waves, and no two go the same way" {
    const source = @embedFile("../shaders/water.wgsl");
    const table = source[std.mem.indexOf(u8, source, "const WATER_CHOP_WAVES").?..];
    var rows = std.mem.splitSequence(u8, table[0..std.mem.indexOf(u8, table, ");\n").?], "vec4<f32>(");
    _ = rows.next();
    for (0..count) |index| {
        const wave = waveOf(index);
        const row = rows.next().?;
        var numbers = std.mem.splitSequence(u8, row[0..std.mem.indexOfScalar(u8, row, ')').?], ", ");
        for ([_]f64{ wave.way[0] * wave.number, wave.way[1] * wave.number, wave.number, Wave.speed(wave.number) }) |expected| {
            try std.testing.expectApproxEqRel(expected, try std.fmt.parseFloat(f64, numbers.next().?), 1e-6);
        }
        try std.testing.expect(wave.way[0] > 0);
        for (0..index) |other| try std.testing.expect(@abs(wave.way[0] - waveOf(other).way[0]) + @abs(wave.way[1] - waveOf(other).way[1]) > 0.02);
    }
    try std.testing.expect(rows.next() == null);
}

test "water chop: on its square each small wave is nearly the one it stands for, and goes round whole" {
    for (onSquares(0), 0..) |fitted, index| {
        const free = waveOf(index);
        try std.testing.expectEqual(@round(fitted[0]), fitted[0]);
        try std.testing.expectEqual(@round(fitted[1]), fitted[1]);
        const x = fitted[0] * fitted[3] - free.way[0] * free.number;
        const z = fitted[1] * fitted[3] - free.way[1] * free.number;
        // Less than a tenth of it off, wherever that is.
        try std.testing.expect(@sqrt(x * x + z * z) < free.number / 11.0);
        // More than six texels of 128 on the shortest.
        try std.testing.expect(128.0 / @sqrt(fitted[0] * fitted[0] + fitted[1] * fitted[1]) > 6);
    }
    // No square goes into the one before a whole number of times.
    for (1..square_count) |index| {
        const times = squareSide(index - 1) / squareSide(index);
        try std.testing.expect(@abs(times - @round(times)) > 0.1);
    }
}

test "water chop: hours into a scene a small wave still runs as smoothly as at its start" {
    const late: f32 = 20_000;
    const now = onSquares(late);
    const next = onSquares(late + 1.0 / 128.0);
    for (now, next) |one, two| {
        const speed = Wave.speed(@sqrt(one[0] * one[0] + one[1] * one[1]) * one[3]);
        try std.testing.expectApproxEqAbs(speed / 128.0, @mod(one[2] - two[2], 2 * std.math.pi), 1e-3);
    }
}
