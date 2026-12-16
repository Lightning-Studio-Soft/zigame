//! The recipe sidecar: what is written reads back as the same parameters and
//! so makes the same bytes; a partial `params` object sets only what it names;
//! a misspelt key, a wrong type and an out-of-range value are refused naming
//! them; `made` says whether a file is still what was made.
const std = @import("std");
const recipe = @import("recipe.zig");
const sfx = @import("sfx.zig");
const music = @import("music.zig");

const testing = std.testing;

fn parseText(text: []const u8, diag: *recipe.Diag) recipe.Error!recipe.Document {
    return recipe.parse(testing.allocator, text, diag);
}

test "a sound's recipe reads back as the parameters it was written from" {
    const allocator = testing.allocator;
    var params = sfx.preset(.coin, 7);
    params.vibrato_depth = 0.25;
    const made = recipe.Made.of("pretend wave bytes");
    const document = recipe.Document{ .recipe = .{ .sound = .{ .preset = .coin, .seed = 7, .params = params } }, .made = made };
    const text = try recipe.write(allocator, document);
    defer allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "{\n  \"generator\": \"sound\",\n  \"version\": 1,\n  \"preset\": \"coin\",\n  \"seed\": 7,\n"));
    try testing.expect(std.mem.endsWith(u8, text, "}\n"));

    var diag = recipe.Diag{};
    const back = try parseText(text, &diag);
    try testing.expectEqual(sfx.Preset.coin, back.recipe.sound.preset.?);
    try testing.expectEqual(@as(u32, 7), back.recipe.sound.seed);
    try testing.expectEqual(params, back.recipe.sound.params);
    try testing.expect(back.made.?.matches("pretend wave bytes"));
    try testing.expect(!back.made.?.matches("pretend wave bytes!"));

    // The same parameters make the same sound.
    var first = try sfx.render(allocator, params);
    defer first.deinit(allocator);
    var again = try sfx.render(allocator, back.recipe.sound.params);
    defer again.deinit(allocator);
    try testing.expectEqualSlices(f32, first.samples, again.samples);
}

test "a track's recipe reads back as its parameters and its loop" {
    const allocator = testing.allocator;
    var params = music.preset(.heroic, 5);
    params.tonic = 3;
    params.mode = .dorian;
    params.bars = 12;
    params.arpeggio = true;
    params.lead = .triangle;
    const document = recipe.Document{ .recipe = .{ .music = .{ .params = params } }, .loop_start = 2.142857 };
    const text = try recipe.write(allocator, document);
    defer allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"key\": \"Eb dorian\"") != null);
    var diag = recipe.Diag{};
    const back = try parseText(text, &diag);
    try testing.expectEqual(params, back.recipe.music.params);
    try testing.expectEqual(@as(f64, 2.142857), back.loop_start);
    try testing.expectEqual(@as(?recipe.Made, null), back.made);
}

test "a partial params object sets only what it names" {
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"frequency\": 500, \"wave\": \"sine\", \"arpeggio\": [0, 12]}", .{});
    defer parsed.deinit();
    var params = sfx.preset(.jump, 0);
    const before = params;
    var diag = recipe.Diag{};
    try recipe.applySound(&params, parsed.value, &diag);
    try testing.expectEqual(@as(f32, 500), params.frequency);
    try testing.expectEqual(sfx.Wave.sine, params.wave);
    try testing.expectEqualSlices(f32, &.{ 0, 12 }, params.arpeggioNotes());
    try testing.expectEqual(before.slide, params.slide);
    try testing.expectEqual(before.decay, params.decay);

    var track_json = try std.json.parseFromSlice(std.json.Value, testing.allocator, "{\"key\": \"A minor\", \"tempo\": 90, \"drums\": false}", .{});
    defer track_json.deinit();
    var track = music.preset(.calm, 0);
    try recipe.applyMusic(&track, track_json.value, &diag);
    try testing.expectEqual(@as(u8, 9), track.tonic);
    try testing.expectEqual(music.Mode.minor, track.mode);
    try testing.expectEqual(@as(f32, 90), track.tempo);
    try testing.expect(!track.drums);
    try testing.expect(track.pads);
}

test "misspelt keys, wrong types and out-of-range values are refused naming them" {
    const Case = struct { text: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .text = "{\"generator\":\"sound\",\"params\":{\"freq\":500}}", .message = "params: unknown key \"freq\" (wave, frequency, slide, slide_change, min_frequency, vibrato_depth, vibrato_rate, arpeggio, arpeggio_step, duty, duty_sweep, repeat, attack, sustain, punch, decay, phaser_offset, phaser_sweep, lowpass, lowpass_sweep, resonance, highpass, highpass_sweep, volume, seed)" },
        .{ .text = "{\"generator\":\"sound\",\"params\":{},\"licence\":\"CC0\"}", .message = "unknown key \"licence\" (generator, version, preset, seed, params, made)" },
        .{ .text = "{\"generator\":\"sound\",\"params\":{\"wave\":\"sawtooth\"}}", .message = "wave: \"sawtooth\" is not one of square, saw, triangle, sine, noise" },
        .{ .text = "{\"generator\":\"sound\",\"params\":{\"frequency\":\"high\"}}", .message = "frequency: not a number" },
        .{ .text = "{\"generator\":\"sound\",\"params\":{\"frequency\":90000}}", .message = "params: frequency: 90000 Hz is outside 20 to 20000" },
        .{ .text = "{\"generator\":\"sound\",\"preset\":\"boing\",\"params\":{}}", .message = "preset: \"boing\" is not one of jump, coin, pickup, powerup, hit, hurt, explosion, laser, shoot, blip, select, land, step, spring, portal, magic, win, lose" },
        .{ .text = "{\"generator\":\"music\",\"params\":{\"mood\":\"jazzy\"}}", .message = "mood: \"jazzy\" is not one of calm, upbeat, tense, heroic, chiptune, ambient, playful, mysterious" },
        .{ .text = "{\"generator\":\"music\",\"params\":{\"key\":\"H minor\"}}", .message = "key: \"H minor\" is not a key (C, F#, Bb minor, D dorian; modes: major, minor, dorian, mixolydian, lydian, phrygian, harmonic_minor)" },
        .{ .text = "{\"generator\":\"music\",\"params\":{\"bars\":2.5}}", .message = "bars: 2.5 is not a whole number" },
        .{ .text = "{\"generator\":\"music\",\"params\":{\"tempo\":20}}", .message = "params: tempo: 20 bpm is outside 40 to 240" },
        .{ .text = "{\"generator\":\"music\",\"params\":{\"drums\":\"yes\"}}", .message = "drums: true or false" },
        .{ .text = "{\"generator\":\"noise\",\"params\":{}}", .message = "generator: \"noise\" is neither \"sound\" nor \"music\"" },
        .{ .text = "{\"generator\":\"sound\"}", .message = "no \"params\"" },
        .{ .text = "{\"generator\":\"sound\",\"params\":{},\"made\":{\"bytes\":3}}", .message = "made: needs both bytes and sha256" },
    };
    for (cases) |case| {
        var diag = recipe.Diag{};
        if (parseText(case.text, &diag)) |_| {
            std.debug.print("accepted: {s}\n", .{case.text});
            return error.TestUnexpectedResult;
        } else |_| {}
        testing.expectEqualStrings(case.message, diag.message()) catch |err| {
            std.debug.print("for {s}\n", .{case.text});
            return err;
        };
    }
    var diag = recipe.Diag{};
    try testing.expectError(error.InvalidJson, parseText("{not json", &diag));
    try testing.expectError(error.InvalidJson, parseText("[1]", &diag));
}

test "a loop start no double holds, or before the track starts, is refused rather than written back as inf" {
    // The fuzz step's finding as it came (`tests/fuzz/sound_recipe/repro-loop-start-1e309.recipe.json`):
    // 1e309 read as infinity, and the writer wrote `inf`, which is not JSON.
    const found = "{\"generator\":\"music\",\"version\":1,\"params\":{\"mood\":\"heroic\"},\"loop_start\":1e309}";
    const Case = struct { text: []const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .text = found, .message = "loop_start: inf is not zero or more seconds" },
        .{ .text = "{\"generator\":\"music\",\"params\":{},\"loop_start\":-1e309}", .message = "loop_start: -inf is not zero or more seconds" },
        .{ .text = "{\"generator\":\"music\",\"params\":{},\"loop_start\":-0.5}", .message = "loop_start: -0.5 is not zero or more seconds" },
    };
    for (cases) |case| {
        var diag = recipe.Diag{};
        testing.expectError(error.InvalidField, parseText(case.text, &diag)) catch |err| {
            std.debug.print("for {s}\n", .{case.text});
            return err;
        };
        try testing.expectEqualStrings(case.message, diag.message());
    }

    // Every loop start the reader takes, the writer writes as one it takes back.
    for ([_][]const u8{ "0", "-0.0", "2.142857", "1e308", "5e-324", "99999999999999999999" }) |seconds| {
        const text = try std.fmt.allocPrint(testing.allocator, "{{\"generator\":\"music\",\"params\":{{}},\"loop_start\":{s}}}", .{seconds});
        defer testing.allocator.free(text);
        var diag = recipe.Diag{};
        const first = try recipe.write(testing.allocator, try parseText(text, &diag));
        defer testing.allocator.free(first);
        const second = try recipe.write(testing.allocator, try parseText(first, &diag));
        defer testing.allocator.free(second);
        try testing.expectEqualStrings(first, second);
    }
}

test "where a recipe lives beside its file" {
    const allocator = testing.allocator;
    const path = try recipe.sidecarPath(allocator, "assets/sounds/jump.wav");
    defer allocator.free(path);
    try testing.expectEqualStrings("assets/sounds/jump.wav.recipe.json", path);
    try testing.expect(recipe.isRecipe(path));
    try testing.expect(!recipe.isRecipe("assets/sounds/jump.wav"));
    try testing.expect(!recipe.isRecipe(".recipe.json"));
    try testing.expectEqualStrings("assets/sounds/jump.wav", recipe.assetOf(path).?);
    try testing.expectEqual(@as(?[]const u8, null), recipe.assetOf("assets/sounds/jump.wav.import.json"));
}
