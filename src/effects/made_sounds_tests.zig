//! The engine's own sounds for effects.
const std = @import("std");
const synth = @import("../sound_design/synth.zig");
const made_sounds = @import("made_sounds.zig");
const testing = std.testing;

/// How loud `samples` are.
fn loudness(samples: []const f32) f64 {
    var sum: f64 = 0;
    for (samples) |sample| sum += @as(f64, sample) * sample;
    return @sqrt(sum / @as(f64, @floatFromInt(samples.len)));
}

test "effects: a sound that goes round is as loud where it starts again, without a click" {
    for (std.enums.values(made_sounds.Loop)) |loop| {
        const samples = try made_sounds.render(testing.allocator, @tagName(loop));
        defer testing.allocator.free(samples);
        try testing.expectEqual(4 * synth.sample_rate, samples.len);
        const whole = loudness(samples);
        errdefer std.debug.print("{s}: {d}\n", .{ @tagName(loop), whole });
        try testing.expect(whole > 0.04 and whole < 0.2);
        var steps: f64 = 0;
        for (samples[1..], samples[0 .. samples.len - 1]) |now, before| {
            try testing.expect(@abs(now) <= 1);
            steps += @abs(@as(f64, now) - before);
        }
        // Over its end the next sample is no further than any other is.
        const usual = steps / @as(f64, @floatFromInt(samples.len - 1));
        try testing.expect(@abs(samples[0] - samples[samples.len - 1]) < 8 * usual);
        const tenth = synth.sample_rate / 10;
        const start = loudness(samples[0..tenth]);
        const end = loudness(samples[samples.len - tenth ..]);
        try testing.expect(start > 0.4 * end and end > 0.4 * start);
    }
}

test "effects: every sound the engine makes for effects has a name, and no other name does" {
    try testing.expect(made_sounds.exists("explosion"));
    try testing.expect(made_sounds.exists("crackle"));
    try testing.expect(!made_sounds.exists("explosions"));
    try testing.expectError(error.NoSuchSound, made_sounds.render(testing.allocator, "explosions"));
    const samples = try made_sounds.render(testing.allocator, "explosion");
    defer testing.allocator.free(samples);
    try testing.expect(loudness(samples) > 0.02);
}
