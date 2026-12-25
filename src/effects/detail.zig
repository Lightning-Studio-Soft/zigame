//! **How much there is to see in a picture**: a puff of smoke of 128 pixels
//! looks the same made of 64, a rune does not. What can be drawn with half the
//! pixels follows from it (`gpu/effects_half.zig`).
const std = @import("std");
const mip_chain = @import("../assets/mip_chain.zig");

/// How far a smaller copy may be from its picture, laid over it at the same
/// size, before an eye tells them apart: 1 is all of the way from black to
/// white, squared, averaged and rooted.
pub const told_apart = 0.012;
/// The same of smoke, which is seen through more smoke.
pub const told_apart_in_smoke = 0.025;
/// Every how many pixels a picture is looked at, across and down.
const stride = 3;
const most_levels = 5;

/// How many times the sides of a picture may be halved, 0 to 4, and still be
/// no further from it than `most`.
pub fn spare(chain: *const mip_chain.Chain, most: f32) u3 {
    const levels = chain.levels();
    var fine: u3 = 0;
    for (1..@min(levels.len, most_levels)) |level| {
        if (off(&levels[0], &levels[level]) > most) break;
        fine = @intCast(level);
    }
    return fine;
}

/// How far `small`, stretched smoothly to the size of `large`, is from it, in
/// the lane that is furthest.
fn off(large: *const mip_chain.Level, small: *const mip_chain.Level) f32 {
    var sums: @Vector(4, f64) = @splat(0);
    var count: f64 = 0;
    var row: usize = 0;
    while (row < large.height) : (row += stride) {
        var column: usize = 0;
        while (column < large.width) : (column += stride) {
            const apart = at(large, column, row) - between(small, scaled(column, large.width, small.width), scaled(row, large.height, small.height));
            const wide: @Vector(4, f64) = apart;
            sums += wide * wide;
            count += 1;
        }
    }
    return @floatCast(@sqrt(@reduce(.Max, sums) / @max(count, 1)) / 255);
}

fn scaled(place: usize, from: u32, to: u32) f32 {
    return (@as(f32, @floatFromInt(place)) + 0.5) * @as(f32, @floatFromInt(to)) / @as(f32, @floatFromInt(from)) - 0.5;
}

fn at(level: *const mip_chain.Level, column: usize, row: usize) @Vector(4, f32) {
    const bytes: @Vector(4, u8) = level.rgba[(row * level.width + column) * 4 ..][0..4].*;
    return @floatFromInt(bytes);
}

fn between(level: *const mip_chain.Level, across: f32, down: f32) @Vector(4, f32) {
    const x = std.math.clamp(across, 0, @as(f32, @floatFromInt(level.width - 1)));
    const y = std.math.clamp(down, 0, @as(f32, @floatFromInt(level.height - 1)));
    const left: usize = @intFromFloat(x);
    const top: usize = @intFromFloat(y);
    const right = @min(left + 1, level.width - 1);
    const bottom = @min(top + 1, level.height - 1);
    const over: @Vector(4, f32) = @splat(x - @floor(x));
    const under: @Vector(4, f32) = @splat(y - @floor(y));
    const upper = std.math.lerp(at(level, left, top), at(level, right, top), over);
    const lower = std.math.lerp(at(level, left, bottom), at(level, right, bottom), over);
    return std.math.lerp(upper, lower, under);
}

test {
    _ = @import("detail_tests.zig");
}
