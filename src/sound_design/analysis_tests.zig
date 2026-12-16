//! The measurements on signals whose answers are known: a sine's level and
//! frequency, a square's pitch, noise's lack of one, clicks' times, a chord's
//! notes.
const std = @import("std");
const synth = @import("synth.zig");
const analysis = @import("analysis.zig");

const testing = std.testing;

fn tone(allocator: std.mem.Allocator, wave: synth.Wave, hz: f32, seconds: f32) ![]f32 {
    const samples = try allocator.alloc(f32, @intFromFloat(seconds * synth.rate));
    var oscillator = synth.Oscillator{};
    var rng = synth.Rng.init(9);
    for (samples) |*sample| sample.* = oscillator.next(wave, hz / synth.rate, 0.5, &rng);
    return samples;
}

test "a sine's level, peak, length and frequency" {
    const allocator = testing.allocator;
    const samples = try tone(allocator, .sine, 440, 1);
    defer allocator.free(samples);
    try testing.expectApproxEqAbs(@as(f32, 0.7071), analysis.rms(samples), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1), analysis.peak(samples), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1), analysis.audibleSeconds(samples, 0.001), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 440), analysis.zeroCrossingHz(samples), 2);
}

test "a square has a clear pitch and noise has none" {
    const allocator = testing.allocator;
    const square = try tone(allocator, .square, 330, 0.5);
    defer allocator.free(square);
    const found = analysis.pitch(square, 2000, 1024, 60, 4000);
    try testing.expectApproxEqAbs(@as(f32, 330), found.hz, 3);
    try testing.expect(found.clarity > 0.95);

    const noise = try allocator.alloc(f32, 22050);
    defer allocator.free(noise);
    var rng = synth.Rng.init(4);
    for (noise) |*sample| sample.* = rng.signed();
    try testing.expect(analysis.pitch(noise, 2000, 1024, 60, 4000).clarity < 0.3);
}

test "clicks are found where they are" {
    const allocator = testing.allocator;
    const samples = try allocator.alloc(f32, 44100);
    defer allocator.free(samples);
    @memset(samples, 0);
    const times = [_]f32{ 0.1, 0.35, 0.6, 0.85 };
    for (times) |time| {
        const at: usize = @intFromFloat(time * synth.rate);
        for (0..2000) |offset| samples[at + offset] = 0.8 * synth.sine(@as(f32, @floatFromInt(offset)) * 440.0 / synth.rate) * (1.0 - @as(f32, @floatFromInt(offset)) / 2000.0);
    }
    const found = try analysis.onsets(allocator, samples, 2.0, 0.01, 0.05);
    defer allocator.free(found);
    try testing.expectEqual(times.len, found.len);
    for (times, found) |expected, time| try testing.expectApproxEqAbs(expected, time, 0.003);
}

test "a C major chord sounds C, E and G" {
    const allocator = testing.allocator;
    const samples = try allocator.alloc(f32, 44100);
    defer allocator.free(samples);
    @memset(samples, 0);
    for ([_]i32{ 60, 64, 67 }) |note| {
        const hz = synth.noteHz(note);
        for (samples, 0..) |*sample, index| sample.* += 0.3 * synth.sine(@as(f32, @floatFromInt(index)) * hz / synth.rate);
    }
    const classes = analysis.chroma(samples, 55, 84, 8192);
    var total: f64 = 0;
    for (classes) |energy| total += energy;
    const chord = classes[0] + classes[4] + classes[7];
    try testing.expect(chord / total > 0.95);
}
