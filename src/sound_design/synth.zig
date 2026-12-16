//! **The synthesiser's parts** (docs/AUDIO.md → "Making sounds and music"):
//! a seeded random number generator, a sine and a power of two from
//! polynomials, band-limited oscillators, a filter, the equal-tempered scale.
//!
//! Every function here uses IEEE arithmetic only — `+ - * /`, `@sqrt`,
//! `@floor` — and never libm, so a recipe makes the same bytes on every
//! machine and in the browser build: a `sin` or an `exp2` from a C library may
//! differ in its last bit between platforms, and a sound made from a recipe on
//! one machine must be the sound `zigame check` makes again on another.
//!
//! Core tier and pure: no I/O, no allocation.
const std = @import("std");

/// The rate every made sound and track is written at: CD quality, which every
/// player and the engine's mixer (48 kHz) resample from without a second
/// thought.
pub const sample_rate: u32 = 44_100;

/// `sample_rate` as a float.
pub const rate: f32 = @floatFromInt(sample_rate);

/// **SplitMix64**: a seed in, the same stream of numbers out on every
/// platform and every Zig version (std's generators may change their
/// algorithm in a bump; this cannot).
pub const Rng = struct {
    state: u64,

    /// A generator for `seed`; two seeds that differ by one give unrelated
    /// streams.
    pub fn init(seed: u64) Rng {
        var rng = Rng{ .state = seed ^ 0x2545F4914F6CDD1D };
        _ = rng.next();
        return rng;
    }

    /// The next 64 bits.
    pub fn next(self: *Rng) u64 {
        self.state +%= 0x9E3779B97F4A7C15;
        var mixed = self.state;
        mixed = (mixed ^ (mixed >> 30)) *% 0xBF58476D1CE4E5B9;
        mixed = (mixed ^ (mixed >> 27)) *% 0x94D049BB133111EB;
        return mixed ^ (mixed >> 31);
    }

    /// A number in [0, 1), from 24 bits (exact in an `f32`).
    pub fn unit(self: *Rng) f32 {
        return @as(f32, @floatFromInt(self.next() >> 40)) * (1.0 / 16777216.0);
    }

    /// A number in [-1, 1).
    pub fn signed(self: *Rng) f32 {
        return self.unit() * 2.0 - 1.0;
    }

    /// A number in [low, high).
    pub fn between(self: *Rng, low: f32, high: f32) f32 {
        return low + (high - low) * self.unit();
    }

    /// A whole number in [0, count). `count` must be at least 1.
    pub fn below(self: *Rng, count: u32) u32 {
        return @intCast(self.next() % count);
    }

    /// True with probability `chance` (0..1).
    pub fn chance(self: *Rng, probability: f32) bool {
        return self.unit() < probability;
    }
};

/// sin(2π · `cycles`): a ninth-order odd polynomial over a quarter wave
/// (error under 4e-6, −108 dB), mirrored to the rest.
pub fn sine(cycles: f32) f32 {
    var turn = cycles - @floor(cycles);
    var sign: f32 = 1;
    if (turn >= 0.5) {
        turn -= 0.5;
        sign = -1;
    }
    var quarter = turn * 4.0;
    if (quarter > 1.0) quarter = 2.0 - quarter;
    const squared = quarter * quarter;
    const value = quarter * (1.5707963 + squared * (-0.64596409 + squared * (0.079692626 + squared * (-0.0046817541 + squared * 0.00016044118))));
    return sign * value;
}

/// cos(2π · `cycles`).
pub fn cosine(cycles: f32) f32 {
    return sine(cycles + 0.25);
}

/// 2^`exponent`: the nearest whole power put straight into the exponent bits,
/// and an eighth-order series for the rest (within ±½, so the series' error
/// is under 1e-8 — a per-sample decay factor multiplied 44,100 times a second
/// needs that). Clamped to ±126 (an `f32`'s normal range).
pub fn pow2(exponent: f32) f32 {
    const clamped = std.math.clamp(exponent, -126.0, 126.0);
    const whole = @floor(clamped + 0.5);
    const fraction = (clamped - whole) * 0.69314718;
    var series: f32 = 1.0 + fraction * (1.0 / 8.0);
    series = 1.0 + fraction * (1.0 / 7.0) * series;
    series = 1.0 + fraction * (1.0 / 6.0) * series;
    series = 1.0 + fraction * (1.0 / 5.0) * series;
    series = 1.0 + fraction * (1.0 / 4.0) * series;
    series = 1.0 + fraction * (1.0 / 3.0) * series;
    series = 1.0 + fraction * (1.0 / 2.0) * series;
    series = 1.0 + fraction * series;
    const bits: u32 = @as(u32, @intCast(@as(i32, @intFromFloat(whole)) + 127)) << 23;
    return series * @as(f32, @bitCast(bits));
}

/// The frequency ratio of `count` semitones (12 is an octave, 2.0).
pub fn semitones(count: f32) f32 {
    return pow2(count / 12.0);
}

/// The equal-tempered octave from C4 (MIDI 60) to B4 (71), A4 = 440 Hz.
const octave_four = [12]f32{ 261.62558, 277.18263, 293.66477, 311.12698, 329.62756, 349.22823, 369.99442, 391.99544, 415.30469, 440.0, 466.16376, 493.8833 };

/// The frequency of MIDI note `note` (60 is middle C, 69 is A 440): a table
/// for the twelve semitones and an exact power of two for the octave.
pub fn noteHz(note: i32) f32 {
    const pitch_class: usize = @intCast(@mod(note, 12));
    const octave = @divFloor(note, 12) - 5;
    var hz = octave_four[pitch_class];
    if (octave > 0) {
        var step: i32 = 0;
        while (step < octave) : (step += 1) hz *= 2.0;
    } else {
        var step: i32 = 0;
        while (step > octave) : (step -= 1) hz *= 0.5;
    }
    return hz;
}

/// The waveforms every voice can play.
pub const Wave = enum {
    /// Hollow and bright: the classic chip lead (its width is `duty`).
    square,
    /// Buzzy and full: brass, strings, a growl.
    saw,
    /// Soft and round: a flute, a chip bass.
    triangle,
    /// Pure: a bell, a whistle, a sub.
    sine,
    /// Hiss and crunch: explosions, hits, drums. Pitched — the frequency is
    /// how fast the noise changes.
    noise,
};

/// The two-sample polynomial correction that takes the alias out of a hard
/// edge at phase 0 (PolyBLEP): `phase` and `increment` in cycles.
fn polyBlep(phase: f32, increment: f32) f32 {
    if (increment <= 0) return 0;
    if (phase < increment) {
        const offset = phase / increment;
        return offset + offset - offset * offset - 1.0;
    }
    if (phase > 1.0 - increment) {
        const offset = (phase - 1.0) / increment;
        return offset * offset + offset + offset + 1.0;
    }
    return 0;
}

/// One oscillator: a phase in cycles and, for noise, the values it holds.
pub const Oscillator = struct {
    phase: f32 = 0,
    noise: [32]f32 = @splat(0),
    noise_ready: bool = false,

    /// The next sample of `wave` at `increment` cycles a sample (frequency
    /// over rate), in [-1, 1]. `duty` is the square's high fraction (0.5 an
    /// even square); `rng` refills the noise each cycle.
    pub fn next(self: *Oscillator, wave: Wave, increment: f32, duty: f32, rng: *Rng) f32 {
        if (wave == .noise and !self.noise_ready) {
            self.refill(rng);
            self.noise_ready = true;
        }
        const phase = self.phase;
        const value: f32 = switch (wave) {
            .square => blk: {
                const width = std.math.clamp(duty, 0.02, 0.98);
                var square: f32 = if (phase < width) 1.0 else -1.0;
                square += polyBlep(phase, increment);
                var falling = phase - width;
                if (falling < 0) falling += 1.0;
                square -= polyBlep(falling, increment);
                break :blk square;
            },
            .saw => 2.0 * phase - 1.0 - polyBlep(phase, increment),
            .triangle => 1.0 - 4.0 * @abs(phase - 0.5),
            .sine => sine(phase),
            .noise => self.noise[@min(@as(usize, @intFromFloat(phase * 32.0)), 31)],
        };
        self.phase += increment;
        if (self.phase >= 1.0) {
            self.phase -= @floor(self.phase);
            if (wave == .noise) self.refill(rng);
        }
        return value;
    }

    fn refill(self: *Oscillator, rng: *Rng) void {
        for (&self.noise) |*slot| slot.* = rng.signed();
    }
};

/// A state-variable filter (Simper's trapezoidal form): stable at every
/// cutoff and every resonance, low-pass, band-pass and high-pass at once.
pub const Filter = struct {
    first: f32 = 0,
    second: f32 = 0,
    coefficient_one: f32 = 1,
    coefficient_two: f32 = 0,
    coefficient_three: f32 = 0,
    damping: f32 = std.math.sqrt2,

    /// What one sample through the filter gives.
    pub const Output = struct { low: f32, band: f32, high: f32 };

    /// Set the cutoff (Hz) and the damping: 2 is gentle, √2 a Butterworth
    /// curve, towards 0 a ringing peak at the cutoff.
    pub fn tune(self: *Filter, cutoff: f32, damping: f32) void {
        const limited = std.math.clamp(cutoff, 10.0, rate * 0.45);
        // tan(π fc / fs) from the polynomial sine and cosine.
        const cycles = limited / (2.0 * rate);
        const gain = sine(cycles) / cosine(cycles);
        self.damping = damping;
        self.coefficient_one = 1.0 / (1.0 + gain * (gain + damping));
        self.coefficient_two = gain * self.coefficient_one;
        self.coefficient_three = gain * self.coefficient_two;
    }

    /// One sample through the filter.
    pub fn process(self: *Filter, input: f32) Output {
        const delta = input - self.second;
        const band = self.coefficient_one * self.first + self.coefficient_two * delta;
        const low = self.second + self.coefficient_two * self.first + self.coefficient_three * delta;
        self.first = 2.0 * band - self.first;
        self.second = 2.0 * low - self.second;
        return .{ .low = low, .band = band, .high = input - self.damping * band - low };
    }
};

/// The factor a value multiplied every sample falls by so that it reaches
/// 1/e after `seconds` (an exponential decay without an `exp` a sample).
pub fn decayFactor(seconds: f32) f32 {
    if (!(seconds > 0)) return 0;
    // e^(-x) for the tiny x of one sample: the series to x³ is exact in an
    // f32 below x = 0.01 (a decay longer than 2.3 ms).
    const step = 1.0 / (seconds * rate);
    if (step < 0.01) return 1.0 - step * (1.0 - step * (0.5 - step * (1.0 / 6.0)));
    // e^(-x) = 2^(-x / ln 2)
    return pow2(-step * 1.442695);
}

/// Left and right gains for `pan` in [-1, 1] at equal power.
pub fn panGains(pan: f32) [2]f32 {
    const clamped = std.math.clamp(pan, -1.0, 1.0);
    return .{ @sqrt(0.5 * (1.0 - clamped)), @sqrt(0.5 * (1.0 + clamped)) };
}

test {
    _ = @import("synth_tests.zig");
}
