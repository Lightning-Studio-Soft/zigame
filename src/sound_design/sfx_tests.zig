//! The sound-effect generator held to what a game needs from it: the same
//! recipe makes the same bytes, every preset is heard, never clips and lasts
//! as long as its kind of sound does, a laser falls and a jump rises, an
//! explosion is noise and a coin is a tone, and no two presets are the same
//! sound.
const std = @import("std");
const sfx = @import("sfx.zig");
const synth = @import("synth.zig");
const analysis = @import("analysis.zig");

const testing = std.testing;
const Preset = sfx.Preset;

fn bytesOf(samples: []const f32) []const u8 {
    return std.mem.sliceAsBytes(samples);
}

test "the same parameters make the same bytes, and another seed another sound" {
    const allocator = testing.allocator;
    for (std.enums.values(Preset)) |which| {
        var first = try sfx.render(allocator, sfx.preset(which, 3));
        defer first.deinit(allocator);
        var again = try sfx.render(allocator, sfx.preset(which, 3));
        defer again.deinit(allocator);
        try testing.expectEqualSlices(u8, bytesOf(first.samples), bytesOf(again.samples));

        var other = try sfx.render(allocator, sfx.preset(which, 4));
        defer other.deinit(allocator);
        try testing.expect(!std.mem.eql(u8, bytesOf(first.samples), bytesOf(other.samples)));
    }
}

test "seed 0 is the preset's own middle and every other seed varies it" {
    const middle = sfx.preset(.jump, 0);
    try testing.expectApproxEqAbs(@as(f32, 370), middle.frequency, 0.001);
    try testing.expectEqual(sfx.Wave.square, middle.wave);
    try testing.expectEqual(@as(u32, 0), middle.seed);
    const one = sfx.preset(.jump, 1);
    const two = sfx.preset(.jump, 2);
    try testing.expect(one.frequency != two.frequency);
    try testing.expect(one.frequency >= 280 and one.frequency <= 460);
    try testing.expectEqual(@as(u32, 2), two.seed);
}

/// How long each preset's sound is heard, in seconds, over every seed.
const lengths = std.enums.EnumArray(Preset, [2]f32).init(.{
    .jump = .{ 0.15, 0.40 },
    .coin = .{ 0.18, 0.50 },
    .pickup = .{ 0.20, 0.50 },
    .powerup = .{ 0.50, 1.00 },
    .hit = .{ 0.08, 0.25 },
    .hurt = .{ 0.14, 0.38 },
    .explosion = .{ 0.50, 1.30 },
    .laser = .{ 0.05, 0.25 },
    .shoot = .{ 0.08, 0.22 },
    .blip = .{ 0.04, 0.12 },
    .select = .{ 0.08, 0.20 },
    .land = .{ 0.09, 0.25 },
    .step = .{ 0.02, 0.09 },
    .spring = .{ 0.30, 0.70 },
    .portal = .{ 0.70, 1.50 },
    .magic = .{ 0.40, 0.85 },
    .win = .{ 0.70, 1.20 },
    .lose = .{ 0.80, 1.40 },
});

test "every preset is audible, unclipped and as long as its kind of sound" {
    const allocator = testing.allocator;
    for (std.enums.values(Preset)) |which| {
        var seed: u32 = 0;
        while (seed < 6) : (seed += 1) {
            const params = sfx.preset(which, seed);
            var diag = sfx.Diag{};
            params.validate(&diag) catch {
                std.debug.print("{s} seed {d}: {s}\n", .{ @tagName(which), seed, diag.message() });
                return error.TestUnexpectedResult;
            };
            var sound = try sfx.render(allocator, params);
            defer sound.deinit(allocator);
            const loudest = analysis.peak(sound.samples);
            const seconds = analysis.audibleSeconds(sound.samples, 0.001);
            const level = analysis.rms(sound.samples[0..@intFromFloat(seconds * synth.rate)]);
            const bounds = lengths.get(which);
            if (loudest < 0.2 or loudest > sfx.ceiling or level < 0.04 or seconds < bounds[0] or seconds > bounds[1] or sound.gain != 1) {
                std.debug.print("{s} seed {d}: peak {d:.3} rms {d:.3} {d:.3} s gain {d:.3} (wanted {d:.2}..{d:.2} s)\n", .{ @tagName(which), seed, loudest, level, seconds, sound.gain, bounds[0], bounds[1] });
                return error.TestUnexpectedResult;
            }
        }
    }
}

/// The zero-crossing frequency over `from`..`to` of the heard part (fractions).
fn crossingHz(samples: []const f32, from: f32, to: f32) f32 {
    const heard: f32 = analysis.audibleSeconds(samples, 0.001) * synth.rate;
    const start: usize = @intFromFloat(heard * from);
    const end: usize = @intFromFloat(heard * to);
    return analysis.zeroCrossingHz(samples[start..end]);
}

test "a jump, a coin and a fanfare rise; a laser, a hit and a sigh fall" {
    const allocator = testing.allocator;
    const rising = [_]Preset{ .jump, .coin, .pickup, .powerup, .spring, .portal, .magic, .win };
    const falling = [_]Preset{ .hit, .hurt, .laser, .land, .lose };
    for (rising) |which| {
        var sound = try sfx.render(allocator, sfx.preset(which, 0));
        defer sound.deinit(allocator);
        const early = crossingHz(sound.samples, 0.1, 0.4);
        const late = crossingHz(sound.samples, 0.6, 0.9);
        if (!(late > early * 1.1)) {
            std.debug.print("{s} should rise: {d:.0} Hz then {d:.0} Hz\n", .{ @tagName(which), early, late });
            return error.TestUnexpectedResult;
        }
    }
    for (falling) |which| {
        var sound = try sfx.render(allocator, sfx.preset(which, 0));
        defer sound.deinit(allocator);
        const early = crossingHz(sound.samples, 0.1, 0.4);
        const late = crossingHz(sound.samples, 0.6, 0.9);
        if (!(late < early * 0.9)) {
            std.debug.print("{s} should fall: {d:.0} Hz then {d:.0} Hz\n", .{ @tagName(which), early, late });
            return error.TestUnexpectedResult;
        }
    }
}

/// How periodic the middle of the heard sound is (1 a pure tone, low noise).
fn clarity(samples: []const f32) f32 {
    const heard: usize = @intFromFloat(analysis.audibleSeconds(samples, 0.001) * synth.rate);
    const window: usize = 1024;
    const longest: usize = @intFromFloat(@ceil(synth.rate / 60.0));
    const middle = heard / 3;
    if (middle + window + longest > samples.len) return analysis.pitch(samples, 0, @min(window, samples.len / 3), 200, 4000).clarity;
    return analysis.pitch(samples, middle, window, 60, 4000).clarity;
}

test "an explosion, a shot and a footstep are noise; the tonal presets are tones" {
    const allocator = testing.allocator;
    const noisy = [_]Preset{ .explosion, .shoot, .step };
    for (std.enums.values(Preset)) |which| {
        var sound = try sfx.render(allocator, sfx.preset(which, 0));
        defer sound.deinit(allocator);
        const value = clarity(sound.samples);
        const is_noise = std.mem.indexOfScalar(Preset, &noisy, which) != null;
        const ok = if (is_noise) value < 0.6 else value > 0.8;
        if (!ok) {
            std.debug.print("{s}: clarity {d:.3} ({s} expected)\n", .{ @tagName(which), value, if (is_noise) "noise" else "a tone" });
            return error.TestUnexpectedResult;
        }
    }
}

/// What tells two sounds apart: length, pitch early and late (octaves),
/// periodicity and loudness.
fn features(samples: []const f32) [5]f32 {
    const seconds = analysis.audibleSeconds(samples, 0.001);
    return .{
        std.math.log2(seconds),
        std.math.log2(crossingHz(samples, 0.1, 0.4) + 1),
        std.math.log2(crossingHz(samples, 0.6, 0.9) + 1),
        clarity(samples),
        analysis.rms(samples[0..@intFromFloat(seconds * synth.rate)]) * 4,
    };
}

test "no two presets make the same sound" {
    const allocator = testing.allocator;
    const presets = std.enums.values(Preset);
    var table: [presets.len][5]f32 = undefined;
    for (presets, 0..) |which, index| {
        var sound = try sfx.render(allocator, sfx.preset(which, 0));
        defer sound.deinit(allocator);
        table[index] = features(sound.samples);
    }
    var closest: f32 = std.math.inf(f32);
    for (presets, 0..) |left, first| {
        for (presets[first + 1 ..], first + 1..) |right, second| {
            var sum: f32 = 0;
            for (table[first], table[second]) |a, b| sum += (a - b) * (a - b);
            const distance = @sqrt(sum);
            closest = @min(closest, distance);
            if (!(distance >= 0.3)) {
                std.debug.print("{s} and {s} are too alike: {d:.3}\n", .{ @tagName(left), @tagName(right), distance });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "out-of-range parameters are refused in a sentence that names them" {
    var diag = sfx.Diag{};
    var params = sfx.Params{ .frequency = 50000 };
    try testing.expectError(error.InvalidField, params.validate(&diag));
    try testing.expectEqualStrings("frequency: 50000 Hz is outside 20 to 20000", diag.message());

    params = .{ .volume = 0 };
    try testing.expectError(error.InvalidField, params.validate(&diag));
    try testing.expectEqualStrings("volume must be above 0 (0 makes silence)", diag.message());

    params = .{ .sustain = 6 };
    try testing.expectError(error.InvalidField, params.validate(&diag));
    try testing.expectEqualStrings("sustain: 6 s is outside 0 to 5", diag.message());

    params = .{ .attack = 4, .sustain = 4, .decay = 4 };
    try testing.expectError(error.InvalidField, params.validate(&diag));
    try testing.expectEqualStrings("attack + sustain + decay is 12 s: at most 10 s", diag.message());

    params = .{ .lowpass = 5 };
    try testing.expectError(error.InvalidField, params.validate(&diag));
    try testing.expectEqualStrings("lowpass: 5 Hz is below 20 (0 turns the filter off)", diag.message());

    params = .{ .frequency = std.math.nan(f32) };
    try testing.expectError(error.InvalidField, params.validate(&diag));
    try testing.expectEqualStrings("frequency must be a number", diag.message());

    params = .{};
    params.setArpeggio(&.{ 0, 60 });
    try testing.expectError(error.InvalidField, params.validate(&diag));
    try testing.expectEqualStrings("arpeggio: 60 semitones is outside -48 to 48", diag.message());
}

test "a sound that would clip is scaled down whole, to the ceiling" {
    const allocator = testing.allocator;
    var sound = try sfx.render(allocator, .{ .wave = .square, .volume = 1, .punch = 1, .sustain = 0.1, .decay = 0.1 });
    defer sound.deinit(allocator);
    try testing.expect(sound.gain < 0.5);
    try testing.expectApproxEqAbs(sfx.ceiling, analysis.peak(sound.samples), 1e-6);
}

test "a pitch that falls below min_frequency ends the sound there" {
    const allocator = testing.allocator;
    var sound = try sfx.render(allocator, .{ .frequency = 1600, .slide = -8, .min_frequency = 400, .sustain = 1, .decay = 0.5 });
    defer sound.deinit(allocator);
    try testing.expect(sound.cut);
    // Two octaves at eight a second: a quarter of a second.
    const seconds = @as(f32, @floatFromInt(sound.samples.len)) / synth.rate;
    try testing.expectApproxEqAbs(@as(f32, 0.25), seconds, 0.002);
    // And it ends on a fade, not a click.
    try testing.expect(@abs(sound.samples[sound.samples.len - 1]) < 0.01);
}

test "every sound starts and ends at silence" {
    const allocator = testing.allocator;
    for (std.enums.values(Preset)) |which| {
        var sound = try sfx.render(allocator, sfx.preset(which, 0));
        defer sound.deinit(allocator);
        try testing.expectEqual(@as(f32, 0), sound.samples[0]);
        try testing.expect(@abs(sound.samples[sound.samples.len - 1]) < 0.01);
    }
}
