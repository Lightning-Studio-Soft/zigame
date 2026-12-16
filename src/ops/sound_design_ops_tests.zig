//! `make_sound` and `make_music` end to end on a real project (docs/AUDIO.md
//! → "Making sounds and music"): the WAV, its recipe and its credit as ONE
//! checkpoint; a second sound beside the first and `from` making a made one
//! again in place; a person's own file never replaced; refusals answered in
//! words with nothing written; a track's loop point where `Music` reads it; a
//! preview heard through the mixer and written nowhere under `assets/`;
//! `check` and `list_assets` knowing what a recipe is.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const sound_design_ops = @import("sound_design_ops.zig");
const sound_design = @import("../sound_design/sound_design.zig");
const credits_mod = @import("../assets/credits.zig");
const import_settings = @import("../assets/import_settings.zig");
const validate = @import("../project/validate.zig");
const blocking_io = @import("../util/blocking_io.zig");

const recipe = sound_design.recipe;
const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A project with git, so checkpoints are real.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "SoundOps", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    /// The captions of the person's (`edit:`) checkpoints, newest first.
    fn editCaptions(self: *Fixture, arena: std.mem.Allocator) ![]const []const u8 {
        const log = try self.ops().history(allocator, .{});
        defer log.deinit();
        var captions: std.ArrayList([]const u8) = .empty;
        for (log.checkpoints) |checkpoint| {
            if (checkpoint.kind != .direct_edit) continue;
            try captions.append(arena, try arena.dupe(u8, checkpoint.caption));
        }
        return captions.items;
    }

    fn read(self: *Fixture, rel: []const u8) ![]u8 {
        return self.session.project.readFile(allocator, rel, 64 * 1024 * 1024);
    }

    fn exists(self: *Fixture, rel: []const u8) bool {
        return self.session.project.exists(rel);
    }

    fn diagnostics(self: *Fixture) ![]api.Diagnostic {
        return validate.validateProject(allocator, &self.session.project, &self.session.registry);
    }
};

fn findCredit(fixture: *Fixture, path: []const u8) !?credits_mod.Entry {
    var diag = credits_mod.Diag{};
    var credits = try credits_mod.read(allocator, &fixture.session.project, &diag);
    defer credits.deinit();
    const entry = credits.find(path) orelse return null;
    // Only the licence is compared after the record is gone.
    return .{ .path = "", .license = if (std.mem.eql(u8, entry.license, "own")) "own" else "other" };
}

test "make_sound writes the WAV, its recipe and its credit as one checkpoint" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const before = (try fixture.editCaptions(arena)).len;

    var made = try fixture.ops().makeSound(allocator, .{ .preset = "jump", .seed = 2 });
    defer made.deinit();
    try expectEqualStrings("", made.refused);
    try expectEqualStrings("assets/sounds/jump.wav", made.path);
    try expectEqualStrings("assets/sounds/jump.wav.recipe.json", made.recipe);
    try expectEqualStrings("jump", made.preset);
    try expectEqual(@as(u32, 2), made.seed);
    try expect(made.credited);
    try expect(!made.remade);
    // A jump rises, and the answer says so without anyone hearing it.
    try expect(made.seconds > 0.15 and made.seconds < 0.4);
    try expect(made.start_hz > 100 and made.end_hz > made.start_hz);
    try expect(made.peak > 0.2 and made.peak <= sound_design.sfx.ceiling);

    const wav = try fixture.read(made.path);
    defer allocator.free(wav);
    try expectEqualStrings("RIFF", wav[0..4]);
    try expectEqual(made.bytes, wav.len);
    const recipe_text = try fixture.read(made.recipe);
    defer allocator.free(recipe_text);
    var diag = recipe.Diag{};
    const document = try recipe.parse(allocator, recipe_text, &diag);
    try expectEqual(sound_design.sfx.Preset.jump, document.recipe.sound.preset.?);
    try expectEqual(@as(u32, 2), document.recipe.sound.seed);
    try expect(document.made.?.matches(wav));
    // The recipe makes the same bytes again.
    var again = try sound_design.sfx.render(allocator, document.recipe.sound.params);
    defer again.deinit(allocator);
    const remade = try sound_design.wave_file.encode(allocator, 1, sound_design.synth.sample_rate, again.samples);
    defer allocator.free(remade);
    try std.testing.expectEqualSlices(u8, wav, remade);

    const credit = (try findCredit(&fixture, made.path)).?;
    try expectEqualStrings("own", credit.license);
    try expect(fixture.exists("CREDITS.md"));

    const captions = try fixture.editCaptions(arena);
    try expectEqual(before + 1, captions.len);
    try expectEqualStrings("Made sound assets/sounds/jump.wav", captions[0]);
}

test "an explosion's answer says noise at both ends, a laser's a falling pitch" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // Low-passed noise correlates at the shortest lag the pitch search
    // tries; that is no pitch, and the answer must not say 4 kHz.
    var boom = try fixture.ops().makeSound(allocator, .{ .preset = "explosion", .preview = true });
    defer boom.deinit();
    try expectEqual(@as(f32, 0), boom.start_hz);
    try expectEqual(@as(f32, 0), boom.end_hz);
    var zap = try fixture.ops().makeSound(allocator, .{ .preset = "laser", .preview = true });
    defer zap.deinit();
    try expect(zap.start_hz > 400 and zap.end_hz > 0 and zap.end_hz < zap.start_hz);
}

test "a second jump goes beside the first, and from makes the first again in place" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    var first = try fixture.ops().makeSound(allocator, .{ .preset = "jump" });
    defer first.deinit();
    var second = try fixture.ops().makeSound(allocator, .{ .preset = "jump", .seed = 5 });
    defer second.deinit();
    try expectEqualStrings("assets/sounds/jump_2.wav", second.path);
    const original = try fixture.read("assets/sounds/jump.wav");
    defer allocator.free(original);

    var tweaked = try fixture.ops().makeSound(allocator, .{ .from = "assets/sounds/jump.wav", .params = "{\"frequency\": 600, \"wave\": \"triangle\"}" });
    defer tweaked.deinit();
    try expectEqualStrings("", tweaked.refused);
    try expectEqualStrings("assets/sounds/jump.wav", tweaked.path);
    try expect(tweaked.remade);
    const now = try fixture.read("assets/sounds/jump.wav");
    defer allocator.free(now);
    try expect(!std.mem.eql(u8, original, now));
    const recipe_text = try fixture.read("assets/sounds/jump.wav.recipe.json");
    defer allocator.free(recipe_text);
    var diag = recipe.Diag{};
    const document = try recipe.parse(allocator, recipe_text, &diag);
    try expectEqual(@as(f32, 600), document.recipe.sound.params.frequency);
    try expectEqual(sound_design.synth.Wave.triangle, document.recipe.sound.params.wave);
    // Everything else is the recipe's: the slide the jump started with.
    try expectEqual(sound_design.sfx.preset(.jump, 0).slide, document.recipe.sound.params.slide);
    try expect(document.made.?.matches(now));

    const captions = try fixture.editCaptions(arena);
    try expectEqualStrings("Made assets/sounds/jump.wav again", captions[0]);

    // A path naming a made file also makes it again; the same request makes
    // the same bytes.
    var replay = try fixture.ops().makeSound(allocator, .{ .preset = "jump", .seed = 5, .path = "assets/sounds/jump.wav" });
    defer replay.deinit();
    try expect(replay.remade);
    const jump = try fixture.read("assets/sounds/jump.wav");
    defer allocator.free(jump);
    const jump_2 = try fixture.read("assets/sounds/jump_2.wav");
    defer allocator.free(jump_2);
    try std.testing.expectEqualSlices(u8, jump_2, jump);
}

test "refusals are answered in a sentence, and nothing is written" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // A recording the person brought in: never replaced.
    try fixture.session.project.writeFile("assets/sounds/door.wav", "RIFF....WAVEnot really");
    const before = (try fixture.editCaptions(arena)).len;

    const SoundCase = struct { request: api.MakeSoundRequest, refused: []const u8 };
    const sound_cases = [_]SoundCase{
        .{ .request = .{ .preset = "boing" }, .refused = "preset: \"boing\" is not one of jump, coin, pickup, powerup, hit, hurt, explosion, laser, shoot, blip, select, land, step, spring, portal, magic, win, lose" },
        .{ .request = .{}, .refused = "name a preset (jump, coin, pickup, powerup, hit, hurt, explosion, laser, shoot, blip, select, land, step, spring, portal, magic, win, lose), or a sound make_sound made with from" },
        .{ .request = .{ .preset = "coin", .params = "{\"freq\": 3}" }, .refused = "params: unknown key \"freq\" (wave, frequency, slide, slide_change, min_frequency, vibrato_depth, vibrato_rate, arpeggio, arpeggio_step, duty, duty_sweep, repeat, attack, sustain, punch, decay, phaser_offset, phaser_sweep, lowpass, lowpass_sweep, resonance, highpass, highpass_sweep, volume, seed)" },
        .{ .request = .{ .preset = "coin", .params = "{\"frequency\": 90000}" }, .refused = "frequency: 90000 Hz is outside 20 to 20000" },
        .{ .request = .{ .preset = "coin", .params = "[1]" }, .refused = "params: not a JSON object" },
        .{ .request = .{ .preset = "coin", .path = "assets/sounds/coin.ogg" }, .refused = "path: \"assets/sounds/coin.ogg\" is not a .wav under assets/ (assets/sounds/jump.wav)" },
        .{ .request = .{ .preset = "coin", .path = "../outside.wav" }, .refused = "path: \"../outside.wav\" is not a .wav under assets/ (assets/sounds/jump.wav)" },
        .{ .request = .{ .preset = "coin", .path = "assets/sounds/door.wav" }, .refused = "assets/sounds/door.wav is already there and was not made by the engine (it has no recipe): pick another path" },
        .{ .request = .{ .from = "assets/sounds/door.wav" }, .refused = "assets/sounds/door.wav has no recipe (assets/sounds/door.wav.recipe.json): only a file make_sound or make_music made can be made again" },
    };
    for (sound_cases) |case| {
        var made = try fixture.ops().makeSound(allocator, case.request);
        defer made.deinit();
        expectEqualStrings(case.refused, made.refused) catch |err| {
            std.debug.print("for preset \"{s}\" params \"{s}\" path \"{s}\"\n", .{ case.request.preset, case.request.params, case.request.path });
            return err;
        };
    }
    const MusicCase = struct { request: api.MakeMusicRequest, refused: []const u8 };
    const music_cases = [_]MusicCase{
        .{ .request = .{ .mood = "jazzy" }, .refused = "mood: \"jazzy\" is not one of calm, upbeat, tense, heroic, chiptune, ambient, playful, mysterious" },
        .{ .request = .{ .key = "H" }, .refused = "key: \"H\" is not a key (C, F#, Bb minor, D dorian; modes: major, minor, dorian, mixolydian, lydian, phrygian, harmonic_minor)" },
        .{ .request = .{ .tempo = 400 }, .refused = "tempo: 400 bpm is outside 40 to 240" },
        .{ .request = .{ .instruments = "melody,kazoo" }, .refused = "instruments: \"kazoo\" is not one of melody, bass, pads, drums, arpeggio" },
        .{ .request = .{ .lead = "violin" }, .refused = "lead: \"violin\" is not one of square, saw, triangle, sine, noise" },
    };
    for (music_cases) |case| {
        var made = try fixture.ops().makeMusic(allocator, case.request);
        defer made.deinit();
        try expectEqualStrings(case.refused, made.refused);
    }
    // A sound's recipe is not a track's.
    var jump = try fixture.ops().makeSound(allocator, .{ .preset = "blip" });
    defer jump.deinit();
    var wrong = try fixture.ops().makeMusic(allocator, .{ .from = jump.path });
    defer wrong.deinit();
    try expectEqualStrings("assets/sounds/blip.wav is a sound make_sound made: make it again with make_sound", wrong.refused);

    // Only the blip was made: no other file, one checkpoint.
    try expect(!fixture.exists("assets/sounds/coin.wav"));
    try expect(!fixture.exists("assets/music"));
    try expectEqual(before + 1, (try fixture.editCaptions(arena)).len);
    const door = try fixture.read("assets/sounds/door.wav");
    defer allocator.free(door);
    try expectEqualStrings("RIFF....WAVEnot really", door);
}

test "make_music writes the track, its recipe, its loop point and its credit" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const before = (try fixture.editCaptions(arena)).len;

    var made = try fixture.ops().makeMusic(allocator, .{ .mood = "calm", .bars = 2, .seed = 1 });
    defer made.deinit();
    try expectEqualStrings("", made.refused);
    try expectEqualStrings("assets/music/calm.wav", made.path);
    try expectEqualStrings("assets/music/calm.wav.recipe.json", made.recipe);
    try expectEqualStrings("assets/music/calm.wav.import.json", made.import_settings);
    try expectEqualStrings("F major", made.key);
    try expectEqual(@as(u32, 2), made.bars);
    try expectEqual(@as(u32, 1), made.intro_bars);
    try expect(made.chords.len > 0);
    try expect(made.tempo > 83.9 and made.tempo < 84.1);
    // One bar of intro at 84 bpm: 60 / 84 × 4 seconds.
    try std.testing.expectApproxEqAbs(@as(f32, 60.0 / 84.0 * 4.0), made.loop_start, 0.001);
    try std.testing.expectApproxEqAbs(made.loop_start * 3, made.seconds, 0.001);

    const wav = try fixture.read(made.path);
    defer allocator.free(wav);
    try expectEqual(@as(u16, 2), std.mem.readInt(u16, wav[22..24], .little));
    const settings = import_settings.read(allocator, &fixture.session.project, made.path);
    try expectEqual(made.loop_start, settings.loop_start);
    try expectEqual(@as(f32, 0), settings.loop_end);
    // The loop point lands on the exact frame (as the mixer rounds it).
    const frames_in = @round(@as(f64, settings.loop_start) * 44_100.0);
    const intro_frames = @as(f64, @floatFromInt(16 * sound_design.music.stepFrames(84)));
    try expectEqual(intro_frames, frames_in);
    try expectEqualStrings("own", (try findCredit(&fixture, made.path)).?.license);

    const captions = try fixture.editCaptions(arena);
    try expectEqual(before + 1, captions.len);
    try expectEqualStrings("Made music assets/music/calm.wav", captions[0]);

    // Made again with another key: the loop point stays where Music reads it.
    var again = try fixture.ops().makeMusic(allocator, .{ .from = made.path, .key = "A minor" });
    defer again.deinit();
    try expect(again.remade);
    try expectEqualStrings("A minor", again.key);
    try expectEqualStrings("calm", again.preset);
}

test "a preview plays through the mixer and writes nothing under assets/" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const before = (try fixture.editCaptions(arena)).len;
    const engine = fixture.session.audio orelse return error.SkipZigTest;

    var made = try fixture.ops().makeSound(allocator, .{ .preset = "coin", .preview = true });
    defer made.deinit();
    try expectEqualStrings("", made.refused);
    try expect(made.played);
    try expect(std.mem.startsWith(u8, made.path, ".zigame/sound_design/preview-"));
    try expectEqualStrings("", made.recipe);
    try expect(fixture.exists(made.path));
    try expect(!fixture.exists("assets/sounds"));
    try expect(!fixture.exists("credits.json"));
    try expectEqual(before, (try fixture.editCaptions(arena)).len);

    // The mixer has it: the next frames pulled are not silence.
    try expectEqual(@as(usize, 1), engine.oneShotCount());
    const channels = engine.channels();
    const buffer = try allocator.alloc(f32, 4800 * channels);
    defer allocator.free(buffer);
    const read = engine.readFrames(buffer);
    try expect(read > 0);
    try expect(sound_design.analysis.rms(buffer[0 .. read * channels]) > 0.01);

    // Another preview replaces the first file.
    var other = try fixture.ops().makeSound(allocator, .{ .preset = "coin", .seed = 3, .preview = true });
    defer other.deinit();
    try expect(!std.mem.eql(u8, made.path, other.path));
    try expect(fixture.exists(other.path));
    try expect(!fixture.exists(made.path));
}

test "check knows a recipe: broken is an error, a changed or missing file a warning" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var made = try fixture.ops().makeSound(allocator, .{ .preset = "hit" });
    defer made.deinit();
    {
        const diagnostics = try fixture.diagnostics();
        defer validate.freeDiagnostics(allocator, diagnostics);
        for (diagnostics) |diagnostic| {
            if (diagnostic.path) |path| try expect(!std.mem.endsWith(u8, path, ".recipe.json"));
        }
    }
    // The file replaced by hand: a warning that making it again would lose it.
    try fixture.session.project.writeFile(made.path, "RIFF....WAVEhand-made");
    {
        const diagnostics = try fixture.diagnostics();
        defer validate.freeDiagnostics(allocator, diagnostics);
        try expect(hasDiagnostic(diagnostics, .warn, "assets/sounds/hit.wav is no longer the file this recipe made (edited or replaced since): make_sound with from would replace it"));
    }
    // A recipe whose file is gone, and one that does not parse.
    try fixture.session.project.writeFile("assets/sounds/gone.wav.recipe.json", "{\"generator\":\"sound\",\"params\":{}}");
    try fixture.session.project.writeFile("assets/sounds/bad.wav.recipe.json", "{\"generator\":\"sound\",\"params\":{\"freq\":1}}");
    try fixture.session.project.writeFile("assets/sounds/bad.wav", "RIFF");
    {
        const diagnostics = try fixture.diagnostics();
        defer validate.freeDiagnostics(allocator, diagnostics);
        try expect(hasDiagnostic(diagnostics, .warn, "there is no assets/sounds/gone.wav for this recipe: make it again (make_sound with from assets/sounds/gone.wav) or delete the recipe"));
        try expect(hasDiagnostic(diagnostics, .err, "params: unknown key \"freq\""));
    }
}

fn hasDiagnostic(diagnostics: []const api.Diagnostic, severity: api.Severity, prefix: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == severity and std.mem.startsWith(u8, diagnostic.message, prefix)) return true;
    }
    return false;
}

test "list_assets shows a made file as made and never lists its recipe; remove_asset takes the recipe too" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var made = try fixture.ops().makeSound(allocator, .{ .preset = "pickup" });
    defer made.deinit();
    {
        const list = try fixture.ops().listAssets(allocator);
        defer Session.freeAssetSummaries(allocator, list);
        var found = false;
        for (list) |summary| {
            try expect(!std.mem.endsWith(u8, summary.path, ".recipe.json"));
            if (std.mem.eql(u8, summary.path, made.path)) {
                found = true;
                try expect(summary.made);
                try expectEqual(api.AssetKind.sound, summary.kind);
                try expectEqualStrings("own", summary.license);
            }
        }
        try expect(found);
    }
    try fixture.ops().removeAsset(.{ .path = made.path });
    try expect(!fixture.exists(made.path));
    try expect(!fixture.exists(made.recipe));
}

test "the tool schemas list exactly the generator's presets, moods and waves" {
    const Expect = struct { tool: []const u8, property: []const u8, names: []const []const u8 };
    const expectations = [_]Expect{
        .{ .tool = "make_sound", .property = "preset", .names = @typeInfo(sound_design.sfx.Preset).@"enum".field_names },
        .{ .tool = "make_music", .property = "mood", .names = @typeInfo(sound_design.music.Mood).@"enum".field_names },
        .{ .tool = "make_music", .property = "lead", .names = @typeInfo(sound_design.synth.Wave).@"enum".field_names },
    };
    for (expectations) |want| {
        const row = for (api.tools) |tool| {
            if (std.mem.eql(u8, tool.name, want.tool)) break tool;
        } else return error.TestUnexpectedResult;
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, row.input_schema, .{});
        defer parsed.deinit();
        const listed = parsed.value.object.get("properties").?.object.get(want.property).?.object.get("enum").?.array.items;
        try expectEqual(want.names.len, listed.len);
        for (want.names, listed) |name, item| try expectEqualStrings(name, item.string);
    }
}
