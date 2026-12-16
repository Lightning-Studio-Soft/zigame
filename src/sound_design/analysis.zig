//! **Measuring a made sound** (docs/AUDIO.md → "Making sounds and music"):
//! how loud, how long, what pitch, how noisy, where the notes start and which
//! notes sound. The ops report the first three in every answer — so an agent
//! that cannot hear knows what it made — and the tests hold the generators to
//! all of them (a laser falls, an explosion is noise, a track is in tempo and
//! in key).
//!
//! Pure: slices in, numbers out. Every function reads mono samples at
//! `synth.sample_rate`.
const std = @import("std");
const synth = @import("synth.zig");

/// The largest absolute sample.
pub fn peak(samples: []const f32) f32 {
    var largest: f32 = 0;
    for (samples) |sample| largest = @max(largest, @abs(sample));
    return largest;
}

/// Root-mean-square over every sample (0 for none).
pub fn rms(samples: []const f32) f32 {
    if (samples.len == 0) return 0;
    var sum: f64 = 0;
    for (samples) |sample| sum += @as(f64, sample) * sample;
    return @floatCast(@sqrt(sum / @as(f64, @floatFromInt(samples.len))));
}

/// Seconds until the last sample louder than `floor` (linear): how long the
/// sound is heard.
pub fn audibleSeconds(samples: []const f32, floor: f32) f32 {
    var last: usize = 0;
    for (samples, 0..) |sample, index| {
        if (@abs(sample) > floor) last = index + 1;
    }
    return @as(f32, @floatFromInt(last)) / synth.rate;
}

/// Sign changes a second over `samples`, halved: the frequency of a tone.
pub fn zeroCrossingHz(samples: []const f32) f32 {
    if (samples.len < 2) return 0;
    var crossings: u32 = 0;
    var previous = samples[0] >= 0;
    for (samples[1..]) |sample| {
        const now = sample >= 0;
        if (now != previous) crossings += 1;
        previous = now;
    }
    const seconds = @as(f32, @floatFromInt(samples.len)) / synth.rate;
    return @as(f32, @floatFromInt(crossings)) / seconds / 2.0;
}

/// A pitch estimate over one window: the frequency, and how periodic the
/// window is (the normalised autocorrelation at that lag: near 1 for a tone,
/// low for noise).
pub const Pitch = struct { hz: f32, clarity: f32 };

/// The pitch of `samples[start..start+window]` from its autocorrelation,
/// searched between `low_hz` and `high_hz`. The first lag within 10 % of the
/// best is taken, so a tone is not read an octave low.
pub fn pitch(samples: []const f32, start: usize, window: usize, low_hz: f32, high_hz: f32) Pitch {
    const shortest: usize = @intFromFloat(@floor(synth.rate / high_hz));
    const longest: usize = @intFromFloat(@ceil(synth.rate / low_hz));
    if (start + window + longest > samples.len or shortest < 1) return .{ .hz = 0, .clarity = 0 };
    const base = samples[start .. start + window];
    var scores_buffer: [2048]f32 = undefined;
    const count = @min(longest - shortest + 1, scores_buffer.len);
    var best: f32 = 0;
    for (0..count) |offset| {
        const lag = shortest + offset;
        const shifted = samples[start + lag .. start + lag + window];
        var cross: f64 = 0;
        var energy_a: f64 = 0;
        var energy_b: f64 = 0;
        for (base, shifted) |left, right| {
            cross += @as(f64, left) * right;
            energy_a += @as(f64, left) * left;
            energy_b += @as(f64, right) * right;
        }
        const denominator = @sqrt(energy_a * energy_b);
        const score: f32 = if (denominator > 0) @floatCast(cross / denominator) else 0;
        scores_buffer[offset] = score;
        best = @max(best, score);
    }
    if (best <= 0) return .{ .hz = 0, .clarity = 0 };
    for (scores_buffer[0..count], 0..) |score, offset| {
        if (score < best * 0.9) continue;
        // A local maximum at or above 90 % of the best: the period.
        const left = if (offset > 0) scores_buffer[offset - 1] else score;
        const right = if (offset + 1 < count) scores_buffer[offset + 1] else score;
        if (score >= left and score >= right) {
            return .{ .hz = synth.rate / @as(f32, @floatFromInt(shortest + offset)), .clarity = score };
        }
    }
    return .{ .hz = 0, .clarity = best };
}

/// Where notes start: an energy envelope over 256-sample hops, an onset
/// wherever it rises by more than `rise` times the hop before and above
/// `floor`, at most one per `gap_seconds`. Seconds from the start.
pub fn onsets(allocator: std.mem.Allocator, samples: []const f32, rise: f32, floor: f32, gap_seconds: f32) ![]f32 {
    const hop: usize = 256;
    var times: std.ArrayList(f32) = .empty;
    errdefer times.deinit(allocator);
    var previous: f32 = 0;
    var last_onset: f32 = -1000;
    var index: usize = 0;
    while (index + hop <= samples.len) : (index += hop) {
        const energy = rms(samples[index .. index + hop]);
        const time = @as(f32, @floatFromInt(index)) / synth.rate;
        if (energy > floor and energy > previous * rise and time - last_onset >= gap_seconds) {
            // Refine to the first sample of the hop above half its peak, so a
            // note's time is not quantised to the hop.
            const hop_peak = peak(samples[index .. index + hop]);
            var at = index;
            if (index >= hop) at = index - hop;
            while (at < index + hop and @abs(samples[at]) < hop_peak * 0.5) at += 1;
            const refined = @as(f32, @floatFromInt(at)) / synth.rate;
            try times.append(allocator, refined);
            last_onset = time;
        }
        previous = energy;
    }
    return times.toOwnedSlice(allocator);
}

/// The energy of each pitch class (C = 0 … B = 11) over `samples`, from
/// Goertzel filters at every equal-tempered note between MIDI `low` and
/// `high`, over Hann-windowed blocks of 8192 samples (5.4 Hz apart, so notes
/// from G3 up are told apart) taken every `stride` samples.
pub fn chroma(samples: []const f32, low: i32, high: i32, stride: usize) [12]f64 {
    var classes: [12]f64 = @splat(0);
    const window: usize = 8192;
    var start: usize = 0;
    while (start + window <= samples.len) : (start += @max(stride, window)) {
        const block = samples[start .. start + window];
        var note = low;
        while (note <= high) : (note += 1) {
            const omega = synth.noteHz(note) / synth.rate;
            const coefficient: f64 = 2.0 * synth.cosine(omega);
            var previous: f64 = 0;
            var before: f64 = 0;
            for (block, 0..) |sample, index| {
                const hann = 0.5 - 0.5 * synth.cosine(@as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(window)));
                const value = sample * hann + coefficient * previous - before;
                before = previous;
                previous = value;
            }
            const power = previous * previous + before * before - coefficient * previous * before;
            classes[@intCast(@mod(note, 12))] += power;
        }
    }
    return classes;
}

test {
    _ = @import("analysis_tests.zig");
}
