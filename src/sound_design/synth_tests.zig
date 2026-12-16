//! The synthesiser's parts against the functions they stand in for: the
//! polynomial sine and power of two against std's, the note table against
//! A 440, the oscillators in range and band-limited, the filter's response.
const std = @import("std");
const synth = @import("synth.zig");

const testing = std.testing;

test "the polynomial sine is within 4e-6 of sin over a cycle and either side" {
    var index: i32 = -2000;
    while (index <= 2000) : (index += 1) {
        const cycles = @as(f32, @floatFromInt(index)) / 997.0;
        const expected: f32 = @floatCast(@sin(@as(f64, cycles) * 2.0 * std.math.pi));
        try testing.expectApproxEqAbs(expected, synth.sine(cycles), 4e-6);
        const cosine: f32 = @floatCast(@cos(@as(f64, cycles) * 2.0 * std.math.pi));
        try testing.expectApproxEqAbs(cosine, synth.cosine(cycles), 4e-6);
    }
}

test "pow2 is within a part in a million of exp2, whole powers exact" {
    var index: i32 = -400;
    while (index <= 400) : (index += 1) {
        const exponent = @as(f32, @floatFromInt(index)) / 37.0;
        const expected: f32 = @floatCast(std.math.exp2(@as(f64, exponent)));
        try testing.expectApproxEqRel(expected, synth.pow2(exponent), 1e-6);
    }
    try testing.expectEqual(@as(f32, 8), synth.pow2(3));
    try testing.expectEqual(@as(f32, 0.25), synth.pow2(-2));
    try testing.expectApproxEqRel(@as(f32, 2), synth.semitones(12), 1e-6);
}

test "the note table is equal-tempered around A 440" {
    try testing.expectEqual(@as(f32, 440), synth.noteHz(69));
    try testing.expectEqual(@as(f32, 220), synth.noteHz(57));
    try testing.expectEqual(@as(f32, 880), synth.noteHz(81));
    try testing.expectApproxEqRel(@as(f32, 261.6256), synth.noteHz(60), 1e-6);
    try testing.expectApproxEqRel(@as(f32, 32.7032), synth.noteHz(24), 1e-5);
    var note: i32 = 21;
    while (note < 108) : (note += 1) {
        try testing.expectApproxEqRel(synth.semitones(1), synth.noteHz(note + 1) / synth.noteHz(note), 1e-5);
    }
}

test "the random stream is the same for a seed and different for the next" {
    var first = synth.Rng.init(42);
    var again = synth.Rng.init(42);
    var other = synth.Rng.init(43);
    var differs = false;
    for (0..64) |_| {
        const value = first.next();
        try testing.expectEqual(value, again.next());
        if (value != other.next()) differs = true;
    }
    try testing.expect(differs);
    // It IS SplitMix64: the reference's first output from a zero state.
    var reference = synth.Rng{ .state = 0 };
    try testing.expectEqual(@as(u64, 0xe220a8397b1dcdaf), reference.next());
    // Pinned: the seeding must not change, or every recipe changes its sound.
    var pinned = synth.Rng.init(0);
    try testing.expectEqual(@as(u64, 0x890acd8dd443c47c), pinned.next());
    for (0..1000) |_| {
        const unit = first.unit();
        try testing.expect(unit >= 0 and unit < 1);
    }
}

test "every wave stays within -1..1 and a square has its duty" {
    var rng = synth.Rng.init(1);
    inline for (.{ synth.Wave.square, synth.Wave.saw, synth.Wave.triangle, synth.Wave.sine, synth.Wave.noise }) |wave| {
        var oscillator = synth.Oscillator{};
        for (0..44100) |_| {
            const value = oscillator.next(wave, 440.0 / synth.rate, 0.5, &rng);
            try testing.expect(value >= -1.0001 and value <= 1.0001);
        }
    }
    // A 25 % pulse at a low frequency (so the edges are a small part): about
    // a quarter of the samples high.
    var oscillator = synth.Oscillator{};
    var high: usize = 0;
    for (0..44100) |_| {
        if (oscillator.next(.square, 100.0 / synth.rate, 0.25, &rng) > 0) high += 1;
    }
    try testing.expectApproxEqAbs(@as(f32, 0.25), @as(f32, @floatFromInt(high)) / 44100.0, 0.01);
}

test "the low-pass passes the band below its cutoff and cuts the one above" {
    var rng = synth.Rng.init(2);
    var low_level: f32 = 0;
    var high_level: f32 = 0;
    inline for (.{ 200.0, 8000.0 }, 0..) |hz, which| {
        var filter = synth.Filter{};
        filter.tune(1000, std.math.sqrt2);
        var oscillator = synth.Oscillator{};
        var sum: f32 = 0;
        for (0..8820) |index| {
            const out = filter.process(oscillator.next(.sine, hz / synth.rate, 0.5, &rng)).low;
            if (index > 4410) sum += out * out;
        }
        const level = @sqrt(sum / 4409.0);
        if (which == 0) low_level = level else high_level = level;
    }
    // A sine's RMS is 0.707; one octave-and-a-bit under 1 kHz passes, three
    // octaves over is down by ~36 dB (12 dB an octave).
    try testing.expect(low_level > 0.65);
    try testing.expect(high_level < 0.02);
}

test "a decay factor reaches 1/e after its seconds" {
    const factor = synth.decayFactor(0.1);
    var level: f32 = 1;
    for (0..4410) |_| level *= factor;
    try testing.expectApproxEqAbs(@as(f32, 0.36788), level, 0.001);
    const gains = synth.panGains(0);
    try testing.expectApproxEqAbs(gains[0], gains[1], 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 1), gains[0] * gains[0] + gains[1] * gains[1], 1e-6);
}
