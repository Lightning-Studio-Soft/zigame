//! The composer held to what a game needs from a music loop: the same recipe
//! makes the same bytes; every mood is heard, in its key and at its level;
//! every note is on the sixteenth grid and in the mode; the drums keep the
//! tempo asked for; the loop is its own steady state, so the sample after
//! the last is exactly what continuous music would play; the intro starts at
//! silence and runs into bar one as the loop's end does.
const std = @import("std");
const music = @import("music.zig");
const synth = @import("synth.zig");
const analysis = @import("analysis.zig");

const testing = std.testing;
const Mood = music.Mood;

fn shortPreset(mood: Mood, seed: u32) music.Params {
    var params = music.preset(mood, seed);
    params.bars = 4;
    return params;
}

test "the same parameters make the same bytes, and another seed another track" {
    const allocator = testing.allocator;
    var params = shortPreset(.upbeat, 3);
    params.bars = 2;
    var first = try music.render(allocator, params);
    defer first.deinit(allocator);
    var again = try music.render(allocator, params);
    defer again.deinit(allocator);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(first.samples), std.mem.sliceAsBytes(again.samples));

    params.seed = 4;
    var other = try music.render(allocator, params);
    defer other.deinit(allocator);
    try testing.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(first.samples), std.mem.sliceAsBytes(other.samples)));
}

/// The share of the pitched energy that falls on the key's seven pitch classes.
fn inKey(classes: [12]f64, tonic: u8, mode: music.Mode) f64 {
    var total: f64 = 0;
    var inside: f64 = 0;
    const intervals = mode.intervals();
    for (classes, 0..) |energy, class| {
        total += energy;
        for (intervals) |interval| {
            if (@mod(@as(i32, tonic) + interval, 12) == class) inside += energy;
        }
    }
    return inside / total;
}

fn chromaOf(allocator: std.mem.Allocator, track: *const music.Track) ![12]f64 {
    const body = try track.mono(allocator, track.loop_start, track.frames);
    defer allocator.free(body);
    return analysis.chroma(body, 55, 96, 4096);
}

test "every mood is in its key with the drums out, and at its level with them in" {
    const allocator = testing.allocator;
    for (std.enums.values(Mood)) |mood| {
        var pitched = shortPreset(mood, 0);
        pitched.drums = false;
        var track = try music.render(allocator, pitched);
        defer track.deinit(allocator);
        const share = inKey(try chromaOf(allocator, &track), pitched.tonic, pitched.mode);
        if (share < 0.9) {
            std.debug.print("{s}: {d:.3} of the energy is in {s} {s}\n", .{ @tagName(mood), share, music.note_names[pitched.tonic], @tagName(pitched.mode) });
            return error.TestUnexpectedResult;
        }

        const full = shortPreset(mood, 0);
        var whole = try music.render(allocator, full);
        defer whole.deinit(allocator);
        const body = try whole.mono(allocator, whole.loop_start, whole.frames);
        defer allocator.free(body);
        const loudest = analysis.peak(whole.samples);
        const level = analysis.rms(body);
        if (@abs(loudest - full.volume * music.full_scale) > 1e-4 or level < 0.05 or level > 0.45) {
            std.debug.print("{s}: peak {d:.4} rms {d:.3}\n", .{ @tagName(mood), loudest, level });
            return error.TestUnexpectedResult;
        }
    }
}

test "another key moves every note with it" {
    const allocator = testing.allocator;
    var params = shortPreset(.upbeat, 0);
    params.drums = false;
    params.tonic = 4; // E major: four sharps, three classes shared with C
    var track = try music.render(allocator, params);
    defer track.deinit(allocator);
    const classes = try chromaOf(allocator, &track);
    try testing.expect(inKey(classes, 4, .major) > 0.9);
    try testing.expect(inKey(classes, 0, .major) < 0.75);
}

test "every note is on the sixteenth grid, inside the loop and in the mode" {
    const allocator = testing.allocator;
    for (std.enums.values(Mood)) |mood| {
        var seed: u32 = 0;
        while (seed < 4) : (seed += 1) {
            var params = music.preset(mood, seed);
            params.bars = 8;
            params.arpeggio = true;
            var score = try music.compose(allocator, params);
            defer score.deinit(allocator);
            try testing.expectEqual(@as(u32, 8 * music.steps_per_bar), score.loop_steps);
            var melody_notes: usize = 0;
            for (score.notes) |note| {
                try testing.expect(note.step < score.loop_steps);
                try testing.expect(note.steps >= 1);
                switch (note.instrument) {
                    .kick, .snare, .hat, .open_hat => continue,
                    else => {},
                }
                const class = @mod(note.pitch - params.tonic, 12);
                const intervals = params.mode.intervals();
                if (std.mem.indexOfScalar(i32, &intervals, class) == null) {
                    std.debug.print("{s} seed {d}: {s} note {d} is not in {s}\n", .{ @tagName(mood), seed, @tagName(note.instrument), note.pitch, @tagName(params.mode) });
                    return error.TestUnexpectedResult;
                }
                if (note.instrument == .lead) {
                    melody_notes += 1;
                    try testing.expect(note.pitch >= 55 and note.pitch <= 96);
                    // A note never rings into the next phrase's first beat.
                    try testing.expect(note.step % 32 + note.steps <= 28);
                }
            }
            // A melody: at least a note a bar.
            try testing.expect(melody_notes >= 8);
        }
    }
}

test "the drums keep the tempo asked for, on its sixteenths" {
    const allocator = testing.allocator;
    var params = shortPreset(.upbeat, 0);
    params.melody = false;
    params.bass = false;
    params.pads = false;
    params.tempo = 97;
    var track = try music.render(allocator, params);
    defer track.deinit(allocator);
    try testing.expectApproxEqAbs(@as(f32, 97), track.tempo, 0.01);
    const body = try track.mono(allocator, track.loop_start, track.frames);
    defer allocator.free(body);
    const found = try analysis.onsets(allocator, body, 2.0, 0.01, 0.05);
    defer allocator.free(found);

    const step_seconds = @as(f32, @floatFromInt(track.step_frames)) / synth.rate;
    // Four on the floor: a hit every beat, so at least as many onsets as beats.
    if (found.len < 4 * params.bars) {
        std.debug.print("{d} onsets in {d} bars: ", .{ found.len, params.bars });
        for (found) |time| std.debug.print("{d:.3} ", .{time});
        std.debug.print("\n", .{});
        return error.TestUnexpectedResult;
    }
    var spacing_total: f32 = 0;
    var spacings: usize = 0;
    for (found, 0..) |time, index| {
        const steps = time / step_seconds;
        const off = @abs(steps - @round(steps)) * step_seconds;
        if (off > 0.004) {
            std.debug.print("onset at {d:.4} s is {d:.1} ms off the grid\n", .{ time, off * 1000 });
            return error.TestUnexpectedResult;
        }
        if (index > 0) {
            spacing_total += time - found[index - 1];
            spacings += 1;
        }
    }
    // The onsets average a beat apart or closer (hats between the kicks).
    const beat = 60.0 / 97.0;
    try testing.expect(spacing_total / @as(f32, @floatFromInt(spacings)) <= beat + 0.01);
}

test "the loop is its own steady state: folded, it is three loops end to end" {
    const allocator = testing.allocator;
    for ([_]Mood{ .upbeat, .ambient, .chiptune }) |mood| {
        var params = shortPreset(mood, 1);
        params.bars = 2;
        params.arpeggio = true;
        var score = try music.compose(allocator, params);
        defer score.deinit(allocator);
        const loop_frames = @as(usize, score.loop_steps) * score.step_frames;
        inline for (.{ music.Stem.melody, music.Stem.bass, music.Stem.pads, music.Stem.drums }) |stem| {
            const once = try music.renderStem(allocator, params, &score, stem, 1);
            defer allocator.free(once);
            const passes: u32 = @intCast(once.len / 2 / loop_frames + 2);
            const steady = music.fold(once, loop_frames);
            const continuous = try music.renderStem(allocator, params, &score, stem, passes);
            defer allocator.free(continuous);
            const last_whole = (passes - 1) * loop_frames;
            var worst: f32 = 0;
            var loudest: f32 = 0;
            for (steady, 0..) |sample, index| {
                worst = @max(worst, @abs(sample - continuous[last_whole * 2 + index]));
                loudest = @max(loudest, @abs(sample));
            }
            if (worst > 1e-4 * @max(loudest, 1e-3)) {
                std.debug.print("{s} {s}: folded differs from continuous by {e} (peak {d:.3})\n", .{ @tagName(mood), @tagName(stem), worst, loudest });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "the file loops without a click and the intro runs into bar one" {
    const allocator = testing.allocator;
    for ([_]Mood{ .heroic, .ambient }) |mood| {
        var params = shortPreset(mood, 2);
        params.bars = 2;
        var track = try music.render(allocator, params);
        defer track.deinit(allocator);
        try testing.expectEqual(@as(usize, music.steps_per_bar * track.step_frames), track.loop_start);
        // The file starts at silence.
        try testing.expectEqual(@as(f32, 0), track.samples[0]);
        try testing.expectEqual(@as(f32, 0), track.samples[1]);

        // Across the loop point: the last frames then the loop's first, as
        // continuous music plays them (the loop repeated, the same gain).
        var score = try music.compose(allocator, params);
        defer score.deinit(allocator);
        const loop_frames = track.frames - track.loop_start;
        const reference = try allocator.alloc(f32, loop_frames * 2 * 3);
        defer allocator.free(reference);
        @memset(reference, 0);
        const passes: u32 = 6;
        inline for (.{ music.Stem.melody, music.Stem.bass, music.Stem.pads, music.Stem.drums }) |stem| {
            const continuous = try music.renderStem(allocator, params, &score, stem, passes);
            defer allocator.free(continuous);
            const from = (passes - 3) * loop_frames * 2;
            for (reference, continuous[from .. from + reference.len]) |*out, sample| out.* += sample * track.gain;
        }
        const join = 64;
        var index: usize = 0;
        while (index < 2 * join) : (index += 1) {
            // Frames `loop_frames - join .. loop_frames + join` of the reference
            // straddle the join between its first and second loop.
            const frame = loop_frames - join + index;
            const played = if (index < join) track.frames - join + index else track.loop_start + (index - join);
            for (0..2) |side| {
                const difference = @abs(track.samples[played * 2 + side] - reference[frame * 2 + side]);
                if (difference > 2e-4) {
                    std.debug.print("{s}: {d} frames from the loop point, {e} off continuous\n", .{ @tagName(mood), @as(i64, @intCast(index)) - join, difference });
                    return error.TestUnexpectedResult;
                }
            }
        }
        // The intro's last frames are the loop's last frames (every fade at 1).
        index = 1;
        while (index <= 32) : (index += 1) {
            for (0..2) |side| {
                const intro = track.samples[(track.loop_start - index) * 2 + side];
                const loop_end = track.samples[(track.frames - index) * 2 + side];
                try testing.expectApproxEqAbs(loop_end, intro, 2e-3);
            }
        }
    }
}

test "a track with no intro is the loop alone" {
    const allocator = testing.allocator;
    var params = shortPreset(.calm, 0);
    params.bars = 1;
    params.intro_bars = 0;
    var track = try music.render(allocator, params);
    defer track.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), track.loop_start);
    try testing.expectEqual(@as(usize, music.steps_per_bar * track.step_frames), track.frames);
}

test "out-of-range parameters are refused in a sentence that names them" {
    var diag = music.Diag{};
    var params = music.preset(.upbeat, 0);
    params.tempo = 300;
    try testing.expectError(error.InvalidField, params.validate(&diag));
    try testing.expectEqualStrings("tempo: 300 bpm is outside 40 to 240", diag.message());

    params = music.preset(.upbeat, 0);
    params.bars = 0;
    try testing.expectError(error.InvalidField, params.validate(&diag));
    try testing.expectEqualStrings("bars: 0 is outside 1 to 64", diag.message());

    params = music.preset(.upbeat, 0);
    params.melody = false;
    params.bass = false;
    params.pads = false;
    params.drums = false;
    params.arpeggio = false;
    try testing.expectError(error.InvalidField, params.validate(&diag));
    try testing.expectEqualStrings("every instrument is off: turn on at least one of melody, bass, pads, drums, arpeggio", diag.message());

    params = music.preset(.ambient, 0);
    params.tempo = 40;
    params.bars = 64;
    try testing.expectError(error.InvalidField, params.validate(&diag));
    try testing.expect(std.mem.startsWith(u8, diag.message(), "65 bars at 40 bpm is 390.0 s: at most 120 s"));

    params = music.preset(.upbeat, 0);
    try params.validate(&diag);
}

test "keys are read as a person writes them" {
    try testing.expectEqual(music.Key{ .tonic = 0, .mode = null }, music.parseKey("C").?);
    try testing.expectEqual(music.Key{ .tonic = 6, .mode = null }, music.parseKey("f#").?);
    try testing.expectEqual(music.Key{ .tonic = 10, .mode = .minor }, music.parseKey("Bb minor").?);
    try testing.expectEqual(music.Key{ .tonic = 9, .mode = .harmonic_minor }, music.parseKey("A harmonic minor").?);
    try testing.expectEqual(music.Key{ .tonic = 2, .mode = .dorian }, music.parseKey(" D Dorian ").?);
    try testing.expectEqual(music.Key{ .tonic = 11, .mode = .minor }, music.parseKey("Cb m").?);
    try testing.expectEqual(@as(?music.Key, null), music.parseKey("H"));
    try testing.expectEqual(@as(?music.Key, null), music.parseKey("C blues"));
    try testing.expectEqual(@as(?music.Key, null), music.parseKey(""));
    var buffer: [32]u8 = undefined;
    const name = music.keyName(&buffer, 3, .mixolydian);
    try testing.expectEqualStrings("Eb mixolydian", name);
    try testing.expectEqual(music.Key{ .tonic = 3, .mode = .mixolydian }, music.parseKey(name).?);
}
