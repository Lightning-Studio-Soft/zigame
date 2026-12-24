//! **The sound designer** (`/sounds`): its sliders map to the parameters and
//! back; what it sends is exactly what it shows; and, through both panes with
//! a real mouse at 1.0 and 1.75, `/sounds` opens it, a preset chip picks the
//! preset, Play is heard through the preview's mixer with nothing written
//! under `assets/`, Save writes the file and its recipe, the music side makes
//! a track, and the layout lint finds nothing in it.
//!
//! Run first with `openSounds` a no-op (2026-10-17): the pane test failed on
//! its first look for the `sound-sheet` tag.
const std = @import("std");
const harness_mod = @import("pane_test_harness.zig");
const window_keys_tests = @import("window_keys_tests.zig");
const sound_sheet = @import("sound_sheet.zig");
const sound_design = @import("../sound_design/sound_design.zig");
const blur = @import("sheet_blur_tests.zig");

const Fixture = window_keys_tests.Fixture;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "every slider maps its parameter to a position and back" {
    for (sound_sheet.knobs) |knob| {
        for ([_]f32{ 0.1, 0.35, 0.5, 0.8, 1.0 }) |fraction| {
            const value = sound_sheet.valueAt(knob, fraction);
            try std.testing.expectApproxEqAbs(fraction, sound_sheet.fractionOf(knob, value), 1e-4);
        }
    }
    // A cutoff at the far left is off, and off sits at the far left.
    const lowpass = sound_sheet.knobs[7];
    try expectEqualStrings("lowpass", lowpass.field);
    try expectEqual(@as(f32, 0), sound_sheet.valueAt(lowpass, 0));
    try expectEqual(@as(f32, 0), sound_sheet.fractionOf(lowpass, 0));
    // Pitch is logarithmic: the middle of 60..4000 Hz is their geometric mean.
    try std.testing.expectApproxEqRel(@as(f32, @sqrt(60.0 * 4000.0)), sound_sheet.valueAt(sound_sheet.knobs[0], 0.5), 1e-4);
}

test "what the sheet sends is what it shows" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sheet = sound_sheet.SoundSheet{};
    sheet.show();
    sheet.choosePreset(.laser);
    sheet.chooseSeed(4);
    sheet.params.vibrato_depth = 1.5;
    const request = try sheet.soundRequest(arena, true);
    try expectEqualStrings("laser", request.preset);
    try expectEqual(@as(?u32, 4), request.seed);
    try expect(request.preview);
    // The params object is every parameter: applied over anything, it is
    // the sheet's.
    var parsed = try std.json.parseFromSlice(std.json.Value, arena, request.params, .{});
    defer parsed.deinit();
    var applied = sound_design.sfx.Params{};
    var diag = sound_design.recipe.Diag{};
    try sound_design.recipe.applySound(&applied, parsed.value, &diag);
    try expectEqual(sheet.params, applied);

    sheet.chooseMood(.tense);
    try expectEqualStrings("D harmonic_minor", std.mem.sliceTo(&sheet.key_text, 0));
    sheet.track.drums = false;
    sheet.track.bars = 4;
    const track = try sheet.musicRequest(arena, false);
    try expectEqualStrings("tense", track.mood);
    try expectEqualStrings("D harmonic_minor", track.key);
    try expectEqualStrings("melody,bass,pads", track.instruments);
    try expectEqual(@as(?u32, 4), track.bars);
    // Nothing chosen to play: every one off, for the op to refuse in words.
    sheet.track.melody = false;
    sheet.track.bass = false;
    sheet.track.pads = false;
    const silent = try sheet.musicRequest(arena, false);
    try expectEqualStrings("", silent.instruments);
    try expect(std.mem.indexOf(u8, silent.params, "\"melody\":false") != null);
}

fn openAt(scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(1400 * scale), @intFromFloat(900 * scale));
    harness.scale = scale;
    return harness;
}

/// Click a tagged widget in one frame (press) and the next (release).
fn click(fixture: *Fixture, tag: []const u8) !void {
    const harness = fixture.harness;
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.moveToTag(tag);
    try harness.press();
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.release();
    fixture.draw();
    try harness.close();
    try fixture.settle(3);
}

test "/sounds in the smallest window: the list has room and both buttons are whole, at 1.0 and 1.75" {
    var wrong: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try blur.Editor.create("platformer_game", 642, 360, scale);
        defer editor.destroy();
        editor.harness.drawn = false;
        const sheet = &editor.scene.preview.sound_sheet;
        try editor.frames(8);
        editor.scene.preview.openSounds();
        for (std.enums.values(sound_sheet.Mode)) |mode| {
            sheet.mode = mode;
            // With nothing said yet, and with an answer that is long.
            for ([_][]const u8{ "", "Saved assets/sounds/coin.wav and assets/sounds/coin.wav.recipe.json" }) |answer| {
                @memcpy(sheet.status[0..answer.len], answer);
                sheet.status_len = answer.len;
                try editor.frames(8);
                editor.scene.pass = .only;
                var lint = try editor.harness.lintUi(&editor.scene, allocator);
                defer lint.dump.deinit();
                defer lint.findings.deinit();
                for (lint.findings.items) |finding| {
                    if (!std.mem.endsWith(u8, finding.src_file, "sound_sheet.zig")) continue;
                    std.debug.print("sounds {s} @{d}: {s}:{d}: {s}: {s}\n", .{ @tagName(mode), scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
                    wrong += 1;
                }
                for ([_][]const u8{ sound_sheet.play_tag, sound_sheet.save_tag, sound_sheet.list_tag }, [_]f32{ 28, 28, 80 }) |tag, least| {
                    const found = editor.harness.window().tags.get(tag) orelse return error.NotDrawn;
                    const tall = found.rect.h / scale;
                    if (tall > least - 0.6) continue;
                    std.debug.print("sounds {s} @{d}: \"{s}\" is {d:.1} px tall\n", .{ @tagName(mode), scale, tag, tall });
                    wrong += 1;
                }
            }
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "/sounds: a preset, Play heard through the mixer, Save into assets, a track, at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(6);

        // The chat's `/sounds` asks for the sheet; the shell hands it over.
        try fixture.typeInComposer("/sounds");
        try fixture.chord(.enter, .none);
        const request = fixture.chat.takeSheetRequest() orelse return error.NoSheetRequest;
        try expectEqual(.sounds, request.which);
        fixture.preview.openSounds();
        try fixture.settle(4);
        try expect(harness.window().tags.get(sound_sheet.sheet_tag) != null);

        // A preset chip, then Play: heard, and nothing under assets/.
        try click(&fixture, "sounds.preset.coin");
        try expectEqual(sound_design.sfx.Preset.coin, fixture.preview.sound_sheet.preset);
        const engine = fixture.session.audio orelse return error.NoAudioEngine;
        const before = engine.oneShotCount();
        try click(&fixture, sound_sheet.play_tag);
        try expect(std.mem.startsWith(u8, fixture.preview.sound_sheet.statusText(), "Playing"));
        try expect(!fixture.preview.sound_sheet.refused);
        try expect(engine.oneShotCount() > before);
        try expect(!fixture.session.project.exists("assets/sounds/coin.wav"));

        // Save: the file and its recipe.
        try click(&fixture, sound_sheet.save_tag);
        try expect(std.mem.startsWith(u8, fixture.preview.sound_sheet.statusText(), "Saved assets/sounds/coin.wav"));
        try expect(fixture.session.project.exists("assets/sounds/coin.wav"));
        try expect(fixture.session.project.exists("assets/sounds/coin.wav.recipe.json"));

        // The music side: a mood, a short loop, Save.
        try click(&fixture, "sounds.mode.music");
        try click(&fixture, "sounds.mood.calm");
        fixture.preview.sound_sheet.track.bars = 2;
        try fixture.settle(2);
        try click(&fixture, sound_sheet.save_tag);
        try expect(std.mem.startsWith(u8, fixture.preview.sound_sheet.statusText(), "Saved assets/music/calm.wav"));
        try expect(fixture.session.project.exists("assets/music/calm.wav.import.json"));

        // The layout, on both sides, at this scale.
        for ([_][]const u8{ "sounds.mode.music", "sounds.mode.sound" }) |side| {
            try click(&fixture, side);
            try fixture.settle(4);
            var lint = try harness.lintUi(&fixture, allocator);
            defer lint.dump.deinit();
            defer lint.findings.deinit();
            var ours: usize = 0;
            for (lint.findings.items) |finding| {
                if (!std.mem.endsWith(u8, finding.src_file, "sound_sheet.zig")) continue;
                std.debug.print("sound sheet lint @{d} ({s}): {s}:{d}: {s}: {s}\n", .{ scale, side, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
                ours += 1;
            }
            try expectEqual(@as(usize, 0), ours);
        }

        // Esc closes it.
        try fixture.chord(.escape, .none);
        try expect(!fixture.preview.sound_sheet.open);
    }
}
