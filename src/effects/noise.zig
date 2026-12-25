//! **Air that curls** (docs/EFFECTS.md -> "Forces"): a field of directions
//! that turns and folds and never runs together or apart, so smoke in it
//! swirls and does not clump.
//!
//! It is the cross product of the slopes of two smooth noises, which has no
//! divergence by construction (I. DeWolf, "Divergence-Free Noise", 2005; the
//! idea of curl noise: R. Bridson et al., 2007). The noise is gradient noise
//! (K. Perlin, 2002) with its slope worked out exactly. The shader's copy is
//! in `shaders/effects_common.wgsl`; a test holds the two together.
const std = @import("std");
const random = @import("random.zig");

const Eight = @Vector(8, f32);
const EightBits = @Vector(8, u32);

/// Which corner of a cell each lane is: x is bit 0, y bit 1, z bit 2.
const corner_x: EightBits = .{ 0, 1, 0, 1, 0, 1, 0, 1 };
const corner_y: EightBits = .{ 0, 0, 1, 1, 0, 0, 1, 1 };
const corner_z: EightBits = .{ 0, 0, 0, 0, 1, 1, 1, 1 };

/// Brings the curl to a mean length of 1 (its own is 0.508, measured).
const usual_length: f32 = 1.0 / 0.508;

fn hashEight(value: EightBits) EightBits {
    const state = value *% @as(EightBits, @splat(747796405)) +% @as(EightBits, @splat(2891336453));
    const shift: @Vector(8, u5) = @intCast((state >> @splat(28)) + @as(EightBits, @splat(4)));
    const word = ((state >> shift) ^ state) *% @as(EightBits, @splat(277803737));
    return (word >> @splat(22)) ^ word;
}

fn cellOf(value: f32) struct { u32, f32 } {
    const floor = @floor(value);
    // A place far past any world wraps instead of failing the cast.
    const whole: i32 = if (@abs(floor) < 2e9) @intFromFloat(floor) else 0;
    return .{ @bitCast(whole), value - floor };
}

/// 10 bits as -1 to 1.
fn slopeLane(bits: EightBits) Eight {
    const whole: Eight = @floatFromInt(bits & @as(EightBits, @splat(1023)));
    return whole * @as(Eight, @splat(1.0 / 511.5)) - @as(Eight, @splat(1));
}

/// The slope of a smooth noise at `place`: which way it rises, and how fast.
pub fn slope(place: [3]f32, seed: u32) [3]f32 {
    const cell_x, const x = cellOf(place[0]);
    const cell_y, const y = cellOf(place[1]);
    const cell_z, const z = cellOf(place[2]);
    const mixed = ((@as(EightBits, @splat(cell_x)) +% corner_x) *% @as(EightBits, @splat(73856093))) ^
        ((@as(EightBits, @splat(cell_y)) +% corner_y) *% @as(EightBits, @splat(19349663))) ^
        ((@as(EightBits, @splat(cell_z)) +% corner_z) *% @as(EightBits, @splat(83492791)));
    const bits = hashEight(mixed ^ @as(EightBits, @splat(seed)));
    const gx = slopeLane(bits);
    const gy = slopeLane(bits >> @splat(10));
    const gz = slopeLane(bits >> @splat(20));
    // From each corner to the place.
    const dx = @as(Eight, @splat(x)) - @as(Eight, @floatFromInt(corner_x));
    const dy = @as(Eight, @splat(y)) - @as(Eight, @floatFromInt(corner_y));
    const dz = @as(Eight, @splat(z)) - @as(Eight, @floatFromInt(corner_z));
    const height = gx * dx + gy * dy + gz * dz;
    // Quintic fades and their slopes, per axis and side.
    const wx: Eight, const sx: Eight = fade(x, corner_x);
    const wy: Eight, const sy: Eight = fade(y, corner_y);
    const wz: Eight, const sz: Eight = fade(z, corner_z);
    return .{
        @reduce(.Add, wx * wy * wz * gx + sx * wy * wz * height),
        @reduce(.Add, wx * wy * wz * gy + wx * sy * wz * height),
        @reduce(.Add, wx * wy * wz * gz + wx * wy * sz * height),
    };
}

/// Each corner's weight along one axis and the slope of that weight. Plain
/// numbers, not `Eight`: so wide a vector is never a field
/// (.claude/rules/zig-conventions.md -> "Types").
fn fade(share: f32, corner: EightBits) [2][8]f32 {
    const weight = share * share * share * (share * (share * 6 - 15) + 10);
    const rise = 30 * share * share * (share * (share - 2) + 1);
    const far = corner == @as(EightBits, @splat(1));
    return .{
        @select(f32, far, @as(Eight, @splat(weight)), @as(Eight, @splat(1 - weight))),
        @select(f32, far, @as(Eight, @splat(rise)), @as(Eight, @splat(-rise))),
    };
}

/// **The curling air at `place`** (in curls: divide metres by the curl's
/// width first), `time` along: about 1 long, a different field for every
/// seed. More octaves add finer curls of half the strength.
pub fn curl(place: [3]f32, time: f32, seed: u32, octaves: u32) [3]f32 {
    var out: [3]f32 = .{ 0, 0, 0 };
    var at = place;
    var moment = time;
    var strength: f32 = usual_length;
    for (0..octaves) |octave| {
        const own = seed +% @as(u32, @intCast(octave)) *% 0x9E3779B9;
        // The two noises slide past each other: the curls change, and the
        // field as a whole goes nowhere.
        const first = slope(.{ at[0], at[1] + moment, at[2] }, own);
        const second = slope(.{ at[0] - moment * 0.7, at[1], at[2] - moment * 0.7 }, own ^ 0x5bd1e995);
        out[0] += (first[1] * second[2] - first[2] * second[1]) * strength;
        out[1] += (first[2] * second[0] - first[0] * second[2]) * strength;
        out[2] += (first[0] * second[1] - first[1] * second[0]) * strength;
        for (&at) |*lane| lane.* *= 2;
        moment *= 1.7;
        strength *= 0.5;
    }
    return out;
}

test {
    _ = @import("noise_tests.zig");
}
