//! **`make_sound` and `make_music`** (docs/AUDIO.md → "Making sounds and
//! music"): the engine's own synthesiser and composer (`sound_design/`)
//! behind one op each. `Session` wires them into the vtable; the CLI's
//! `zigame sfx` / `zigame music`, the MCP tools, the `/` rows and the sound
//! designer sheet are these two functions.
//!
//! Both share one shape: work out the parameters (a preset or a mood, a
//! made file's recipe for `from`, then whatever the caller set over them),
//! refuse in a sentence what the generator would refuse, make the samples,
//! measure them (so an agent that cannot hear knows what it made), then
//! either PLAY them through the session's mixer (`preview`: a file under the
//! git-ignored `.zigame/sound_design/`, nothing else) or WRITE them: the WAV
//! under `assets/`, its recipe beside it (`<file>.recipe.json`), for a track
//! its import sidecar's `loop_start`, a `credits.json` record (licence
//! `own`, made for this game), and ONE `edit:` checkpoint. A refusal is an
//! answer (`refused`), never an error.
//!
//! A path that holds a file the engine did not make (no recipe beside it) is
//! never replaced: an imported recording is the person's.
const std = @import("std");
const api = @import("api.zig");
const Session = @import("ops.zig").Session;
const sound_design = @import("../sound_design/sound_design.zig");
const credits_mod = @import("../assets/credits.zig");
const import_settings = @import("../assets/import_settings.zig");
const asset_path = @import("../assets/asset_path.zig");
const blocking_io = @import("../util/blocking_io.zig");
const newer_file = @import("../project/newer_file.zig");

const sfx = sound_design.sfx;
const music = sound_design.music;
const recipe = sound_design.recipe;
const synth = sound_design.synth;
const analysis = sound_design.analysis;
const wave_file = sound_design.wave_file;

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.audio);

/// Where a sound goes when no path is given.
pub const sounds_dir = "assets/sounds";
/// Where a track goes when no path is given.
pub const music_dir = "assets/music";
/// Where previews are written (git-ignored, never an asset).
pub const preview_dir = ".zigame/sound_design";

/// `make_sound` (the vtable entry).
pub fn opMakeSound(ctx: *anyopaque, allocator: Allocator, request: api.MakeSoundRequest) api.Error!api.MadeAudio {
    const session = sessionOf(ctx);
    var result = api.MadeAudio{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();

    // ─── The parameters ─────────────────────────────────────────────────
    var params: sfx.Params = undefined;
    var preset: ?sfx.Preset = null;
    var variation: u32 = 0;
    var source: ?Source = null;
    if (request.preset.len > 0) {
        preset = std.meta.stringToEnum(sfx.Preset, request.preset) orelse {
            result.refused = try std.fmt.allocPrint(arena, "preset: \"{s}\" is not one of {s}", .{ request.preset, sfx.preset_list });
            return result;
        };
    }
    if (request.from.len > 0) {
        source = try readSource(session, arena, request.from, &result) orelse return result;
        const document = source.?.document;
        const stored = switch (document.recipe) {
            .sound => |sound| sound,
            .music => {
                result.refused = try std.fmt.allocPrint(arena, "{s} is a track make_music made: make it again with make_music", .{source.?.path});
                return result;
            },
        };
        params = stored.params;
        variation = stored.seed;
        if (preset) |which| {
            variation = request.seed orelse 0;
            params = sfx.preset(which, variation);
        } else if (request.seed) |seed| {
            variation = seed;
            if (stored.preset) |which| params = sfx.preset(which, seed) else params.seed = seed;
            preset = stored.preset;
        } else {
            preset = stored.preset;
        }
    } else {
        const which = preset orelse {
            result.refused = try std.fmt.allocPrint(arena, "name a preset ({s}), or a sound make_sound made with from", .{sfx.preset_list});
            return result;
        };
        variation = request.seed orelse 0;
        params = sfx.preset(which, variation);
    }
    if (request.params.len > 0) {
        if (try applyJson(arena, request.params, &result, .sound, &params)) return result;
    }
    var check = sfx.Diag{};
    params.validate(&check) catch {
        result.refused = try arena.dupe(u8, check.message());
        return result;
    };

    // ─── The sound, measured ────────────────────────────────────────────
    var sound = try sfx.render(session.allocator, params);
    defer sound.deinit(session.allocator);
    const wav = try wave_file.encode(session.allocator, 1, synth.sample_rate, sound.samples);
    defer session.allocator.free(wav);
    const heard_seconds = analysis.audibleSeconds(sound.samples, 0.001);
    const heard: usize = @max(1, @min(sound.samples.len, @as(usize, @intFromFloat(heard_seconds * synth.rate))));
    result.seconds = heard_seconds;
    result.peak = analysis.peak(sound.samples);
    result.rms = analysis.rms(sound.samples[0..heard]);
    result.start_hz = pitchNear(sound.samples, heard, 0.1);
    result.end_hz = pitchNear(sound.samples, heard, 0.7);
    result.bytes = wav.len;
    result.seed = variation;
    result.preset = if (preset) |which| @tagName(which) else "";
    result.params = try paramsJson(arena, .{ .sound = .{ .params = params } });
    if (sound.gain < 1) try addWarning(arena, &result, "the parameters would have clipped: the whole sound was scaled by {d:.2}", .{sound.gain});
    if (sound.cut) try addWarning(arena, &result, "the pitch fell below min_frequency and ended the sound at {d:.2} s", .{@as(f32, @floatFromInt(sound.samples.len)) / synth.rate});

    if (request.preview) {
        try preview(session, arena, &result, wav, "sfx");
        return result;
    }

    // ─── The file, its recipe, its credit, one checkpoint ───────────────
    const target = try targetPath(session, arena, &result, request.path, source, sounds_dir, result.preset, "sound") orelse return result;
    result.path = target.path;
    result.remade = target.remade;
    const document = recipe.Document{
        .recipe = .{ .sound = .{ .preset = preset, .seed = variation, .params = params } },
        .made = recipe.Made.of(wav),
    };
    if (!try writeMade(session, arena, &result, target.path, wav, document)) return result;
    const source_text = if (preset) |which|
        try std.fmt.allocPrint(arena, "made with zigame's make_sound ({s}, seed {d})", .{ @tagName(which), variation })
    else
        "made with zigame's make_sound";
    result.credited = try credit(session, arena, &result, target.path, source_text);
    log.info("make_sound: {s} ({s}, {d:.2} s, peak {d:.2})", .{ target.path, result.preset, heard_seconds, result.peak });
    if (request.checkpoint) {
        const caption = if (target.remade)
            try std.fmt.allocPrint(arena, "Made {s} again", .{target.path})
        else
            try std.fmt.allocPrint(arena, "Made sound {s}", .{target.path});
        checkpoint(session, caption);
    }
    return result;
}

/// `make_music` (the vtable entry).
pub fn opMakeMusic(ctx: *anyopaque, allocator: Allocator, request: api.MakeMusicRequest) api.Error!api.MadeAudio {
    const session = sessionOf(ctx);
    var result = api.MadeAudio{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();

    // ─── The parameters ─────────────────────────────────────────────────
    var mood: ?music.Mood = null;
    if (request.mood.len > 0) {
        mood = std.meta.stringToEnum(music.Mood, request.mood) orelse {
            result.refused = try std.fmt.allocPrint(arena, "mood: \"{s}\" is not one of {s}", .{ request.mood, music.mood_list });
            return result;
        };
    }
    var params: music.Params = undefined;
    var source: ?Source = null;
    if (request.from.len > 0) {
        source = try readSource(session, arena, request.from, &result) orelse return result;
        params = switch (source.?.document.recipe) {
            .music => |track| track.params,
            .sound => {
                result.refused = try std.fmt.allocPrint(arena, "{s} is a sound make_sound made: make it again with make_sound", .{source.?.path});
                return result;
            },
        };
        if (mood) |chosen| params = music.preset(chosen, params.seed);
    } else {
        params = music.preset(mood orelse .upbeat, 0);
    }
    if (request.seed) |seed| params.seed = seed;
    if (request.key.len > 0) {
        const key = music.parseKey(request.key) orelse {
            result.refused = try std.fmt.allocPrint(arena, "key: \"{s}\" is not a key (C, F#, Bb minor, D dorian; modes: {s})", .{ request.key, music.mode_list });
            return result;
        };
        params.tonic = key.tonic;
        if (key.mode) |mode| params.mode = mode;
    }
    if (request.tempo) |tempo| params.tempo = tempo;
    if (request.bars) |bars| params.bars = @intCast(@min(bars, 255));
    if (request.intro_bars) |intro| params.intro_bars = @intCast(@min(intro, 255));
    if (request.volume) |volume| params.volume = volume;
    if (request.lead.len > 0) {
        params.lead = std.meta.stringToEnum(synth.Wave, request.lead) orelse {
            result.refused = try std.fmt.allocPrint(arena, "lead: \"{s}\" is not one of square, saw, triangle, sine, noise", .{request.lead});
            return result;
        };
    }
    if (request.instruments.len > 0) {
        if (try applyInstruments(arena, &result, request.instruments, &params)) return result;
    }
    if (request.params.len > 0) {
        if (try applyJson(arena, request.params, &result, .music, &params)) return result;
    }
    var check = music.Diag{};
    params.validate(&check) catch {
        result.refused = try arena.dupe(u8, check.message());
        return result;
    };

    // ─── The track, measured ────────────────────────────────────────────
    var track = try music.render(session.allocator, params);
    defer track.deinit(session.allocator);
    const wav = try wave_file.encode(session.allocator, 2, synth.sample_rate, track.samples);
    defer session.allocator.free(wav);
    const body = try track.mono(session.allocator, track.loop_start, track.frames);
    defer session.allocator.free(body);
    var key_buffer: [32]u8 = undefined;
    result.preset = @tagName(params.mood);
    result.seed = params.seed;
    result.seconds = track.seconds();
    result.peak = analysis.peak(track.samples);
    result.rms = analysis.rms(body);
    result.key = try arena.dupe(u8, music.keyName(&key_buffer, params.tonic, params.mode));
    result.tempo = track.tempo;
    result.bars = params.bars;
    result.intro_bars = params.intro_bars;
    result.loop_start = @floatCast(track.loopStartSeconds());
    result.chords = try chordNames(session.allocator, arena, params);
    result.bytes = wav.len;
    result.params = try paramsJson(arena, .{ .music = .{ .params = params } });
    if (params.intro_bars == 0) try addWarning(arena, &result, "no intro: the file starts mid-sound, so give the Music a fade_in", .{});

    if (request.preview) {
        try preview(session, arena, &result, wav, "music");
        return result;
    }

    const target = try targetPath(session, arena, &result, request.path, source, music_dir, result.preset, "track") orelse return result;
    result.path = target.path;
    result.remade = target.remade;
    const document = recipe.Document{
        .recipe = .{ .music = .{ .params = params } },
        .made = recipe.Made.of(wav),
        .loop_start = track.loopStartSeconds(),
    };
    if (!try writeMade(session, arena, &result, target.path, wav, document)) return result;
    // The loop point, where `Music` reads it: the import sidecar (the other
    // settings a person set there are kept).
    var settings = import_settings.read(session.allocator, &session.project, target.path);
    settings.loop_start = @floatCast(track.loopStartSeconds());
    settings.loop_end = 0;
    import_settings.write(session.allocator, &session.project, target.path, settings) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => try addWarning(arena, &result, "{s}: the loop point was not written ({s}); Music will loop the intro too", .{ target.path, @errorName(err) }),
    };
    const sidecar = try import_settings.sidecarPath(arena, target.path);
    if (session.project.exists(sidecar)) result.import_settings = sidecar;
    const source_text = try std.fmt.allocPrint(arena, "made with zigame's make_music ({s}, {s}, {d:.0} bpm, seed {d})", .{ result.preset, result.key, params.tempo, params.seed });
    result.credited = try credit(session, arena, &result, target.path, source_text);
    log.info("make_music: {s} ({s}, {s}, {d:.1} bpm, {d} bars, {d:.1} s)", .{ target.path, result.preset, result.key, track.tempo, params.bars, result.seconds });
    if (request.checkpoint) {
        const caption = if (target.remade)
            try std.fmt.allocPrint(arena, "Made {s} again", .{target.path})
        else
            try std.fmt.allocPrint(arena, "Made music {s}", .{target.path});
        checkpoint(session, caption);
    }
    return result;
}

// ─── The shared half ────────────────────────────────────────────────────────

/// A made file named by `from`, and its recipe.
const Source = struct {
    path: []const u8,
    document: recipe.Document,
};

/// The made file `from` names and its recipe, or null with `result.refused`
/// set.
fn readSource(session: *Session, arena: Allocator, from: []const u8, result: *api.MadeAudio) api.Error!?Source {
    const path = try canonicalWav(arena, from) orelse {
        result.refused = try std.fmt.allocPrint(arena, "from: \"{s}\" is not a .wav under assets/", .{from});
        return null;
    };
    const sidecar = try recipe.sidecarPath(arena, path);
    const bytes = session.project.readFile(arena, sidecar, recipe.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            result.refused = try std.fmt.allocPrint(arena, "{s} has no recipe ({s}): only a file make_sound or make_music made can be made again", .{ path, sidecar });
            return null;
        },
    };
    var diag = recipe.Diag{};
    const document = recipe.parse(arena, bytes, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            result.refused = try std.fmt.allocPrint(arena, "{s}: {s}", .{ sidecar, diag.message() });
            return null;
        },
    };
    return .{ .path = path, .document = document };
}

/// `path` as `assets/…/x.wav` (forward slashes), or null when it is not a
/// WAV inside `assets/`.
fn canonicalWav(arena: Allocator, path: []const u8) error{OutOfMemory}!?[]const u8 {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const normalized = asset_path.normalize(&buffer, path) orelse return null;
    if (asset_path.escapesProject(normalized)) return null;
    if (!std.ascii.endsWithIgnoreCase(normalized, ".wav")) return null;
    const stem = std.fs.path.basenamePosix(normalized);
    if (stem.len <= ".wav".len) return null;
    return try arena.dupe(u8, normalized);
}

const Target = struct { path: []const u8, remade: bool };

/// Where the file goes: `from`'s own path, the caller's (replacing only a
/// MADE file), or the first free `<folder>/<stem>.wav`, `<stem>_2.wav`, ….
fn targetPath(session: *Session, arena: Allocator, result: *api.MadeAudio, requested: []const u8, source: ?Source, folder: []const u8, stem: []const u8, what: []const u8) api.Error!?Target {
    if (requested.len == 0) {
        if (source) |made| return .{ .path = made.path, .remade = true };
        const name = if (stem.len > 0) stem else what;
        var attempt: u32 = 1;
        while (attempt < 1000) : (attempt += 1) {
            const candidate = if (attempt == 1)
                try std.fmt.allocPrint(arena, "{s}/{s}.wav", .{ folder, name })
            else
                try std.fmt.allocPrint(arena, "{s}/{s}_{d}.wav", .{ folder, name, attempt });
            if (!session.project.exists(candidate)) return .{ .path = candidate, .remade = false };
        }
        result.refused = try std.fmt.allocPrint(arena, "{s}/ already holds a thousand {s} files: give a path", .{ folder, name });
        return null;
    }
    const path = try canonicalWav(arena, requested) orelse {
        result.refused = try std.fmt.allocPrint(arena, "path: \"{s}\" is not a .wav under assets/ (assets/sounds/jump.wav)", .{requested});
        return null;
    };
    if (!session.project.exists(path)) return .{ .path = path, .remade = false };
    const sidecar = try recipe.sidecarPath(arena, path);
    if (!session.project.exists(sidecar)) {
        result.refused = try std.fmt.allocPrint(arena, "{s} is already there and was not made by the engine (it has no recipe): pick another path", .{path});
        return null;
    }
    // Before the sound: a new one beside the old recipe could not be made again.
    const beside = session.project.resolve(arena, sidecar) catch return .{ .path = path, .remade = true };
    var words: [newer_file.max_words]u8 = undefined;
    if (newer_file.why(arena, session.io, .recipe, beside, &words)) |why| {
        result.refused = try std.fmt.allocPrint(arena, "{s}: {s}", .{ sidecar, why });
        return null;
    }
    return .{ .path = path, .remade = true };
}

/// Write the WAV and its recipe; false (with `result.refused`) when the
/// project cannot be written.
fn writeMade(session: *Session, arena: Allocator, result: *api.MadeAudio, path: []const u8, wav: []const u8, document: recipe.Document) api.Error!bool {
    const sidecar = try recipe.sidecarPath(arena, path);
    const text = try recipe.write(arena, document);
    session.project.writeFile(path, wav) catch |err| {
        result.refused = switch (err) {
            error.ReadOnlyProject => "this project is open read-only",
            else => try std.fmt.allocPrint(arena, "{s} could not be written ({s})", .{ path, @errorName(err) }),
        };
        return false;
    };
    session.project.writeFile(sidecar, text) catch |err| {
        try addWarning(arena, result, "{s} could not be written ({s}): the file cannot be made again from it", .{ sidecar, @errorName(err) });
        return true;
    };
    result.recipe = sidecar;
    // A sound playing the old file hears the new one from its next start.
    if (session.audio) |engine| engine.invalidateAsset(path);
    return true;
}

/// Record the file in `credits.json` as made for this game. Whether it was.
fn credit(session: *Session, arena: Allocator, result: *api.MadeAudio, path: []const u8, source: []const u8) api.Error!bool {
    var diag = credits_mod.Diag{};
    var credits = credits_mod.read(session.allocator, &session.project, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try addWarning(arena, result, "{s} could not be read ({s}); no credit was recorded", .{ credits_mod.file_name, diag.message() });
            return false;
        },
    };
    defer credits.deinit();
    const title = std.fs.path.stem(std.fs.path.basenamePosix(path));
    credits.set(.{ .path = path, .title = title, .source = source, .license = "own" }, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try addWarning(arena, result, "{s}: credit not recorded ({s})", .{ path, diag.message() });
            return false;
        },
    };
    credits_mod.write(session.allocator, &session.project, &credits) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try addWarning(arena, result, "{s} not written ({s})", .{ credits_mod.file_name, @errorName(err) });
            return false;
        },
    };
    return true;
}

/// Play `wav` through the session's mixer from a preview file named by its
/// content (a changed sound never plays a stale decode), clearing the older
/// previews.
fn preview(session: *Session, arena: Allocator, result: *api.MadeAudio, wav: []const u8, bus: []const u8) api.Error!void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(wav, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
    const path = try std.fmt.allocPrint(arena, "{s}/preview-{s}.wav", .{ preview_dir, &hex });
    clearPreviews(session, std.fs.path.basenamePosix(path));
    session.project.writeFile(path, wav) catch |err| {
        result.refused = switch (err) {
            error.ReadOnlyProject => "this project is open read-only",
            else => try std.fmt.allocPrint(arena, "{s} could not be written ({s})", .{ path, @errorName(err) }),
        };
        return;
    };
    result.path = path;
    const engine = session.audio orelse {
        try addWarning(arena, result, "this session has no audio engine: nothing was heard", .{});
        return;
    };
    engine.invalidateAsset(path);
    _ = engine.playOneShot(path, .{ .bus = bus });
    result.played = true;
}

/// Delete every older preview file (best effort: one still being decoded is
/// left for the next time).
fn clearPreviews(session: *Session, keep: []const u8) void {
    const io = blocking_io.io();
    const absolute = session.project.resolve(session.allocator, preview_dir) catch return;
    defer session.allocator.free(absolute);
    var dir = std.Io.Dir.cwd().openDir(io, absolute, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var names: [32][64]u8 = undefined;
    var lengths: [32]usize = undefined;
    var count: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.name, "preview-") or !std.mem.endsWith(u8, entry.name, ".wav")) continue;
        if (std.mem.eql(u8, entry.name, keep) or entry.name.len > 64 or count == names.len) continue;
        @memcpy(names[count][0..entry.name.len], entry.name);
        lengths[count] = entry.name.len;
        count += 1;
    }
    for (names[0..count], lengths[0..count]) |*name, length| dir.deleteFile(io, name[0..length]) catch {};
}

const Kind = enum { sound, music };

/// Apply a JSON `params` object; true (with `result.refused`) when refused.
fn applyJson(arena: Allocator, text: []const u8, result: *api.MadeAudio, comptime kind: Kind, params: anytype) api.Error!bool {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            result.refused = try std.fmt.allocPrint(arena, "params: not a JSON object ({s})", .{@errorName(err)});
            return true;
        },
    };
    var diag = recipe.Diag{};
    const applied = switch (kind) {
        .sound => recipe.applySound(params, value, &diag),
        .music => recipe.applyMusic(params, value, &diag),
    };
    applied catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            result.refused = try arena.dupe(u8, diag.message());
            return true;
        },
    };
    return false;
}

/// `melody,bass,drums`: exactly those play. True (refused) on an unknown name.
fn applyInstruments(arena: Allocator, result: *api.MadeAudio, text: []const u8, params: *music.Params) api.Error!bool {
    params.melody = false;
    params.bass = false;
    params.pads = false;
    params.drums = false;
    params.arpeggio = false;
    var names = std.mem.tokenizeAny(u8, text, ", ");
    while (names.next()) |name| {
        if (std.mem.eql(u8, name, "melody")) {
            params.melody = true;
        } else if (std.mem.eql(u8, name, "bass")) {
            params.bass = true;
        } else if (std.mem.eql(u8, name, "pads")) {
            params.pads = true;
        } else if (std.mem.eql(u8, name, "drums")) {
            params.drums = true;
        } else if (std.mem.eql(u8, name, "arpeggio")) {
            params.arpeggio = true;
        } else {
            result.refused = try std.fmt.allocPrint(arena, "instruments: \"{s}\" is not one of melody, bass, pads, drums, arpeggio", .{name});
            return true;
        }
    }
    return false;
}

/// Every parameter as a JSON object, in the arena.
fn paramsJson(arena: Allocator, made: recipe.Recipe) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    switch (made) {
        .sound => |sound| recipe.writeSoundParams(&json, sound.params) catch return error.OutOfMemory,
        .music => |track| recipe.writeMusicParams(&json, track.params) catch return error.OutOfMemory,
    }
    return out.written();
}

/// The highest pitch the answer reports, Hz.
const highest_pitch: f32 = 4000;

/// The pitch around `fraction` of the heard part, Hz; 0 where it is noise.
/// A "pitch" at the very top of the search is no pitch: low-passed noise
/// correlates best at the shortest lag tried (an explosion read 4009 Hz).
fn pitchNear(samples: []const f32, heard: usize, fraction: f32) f32 {
    const window: usize = std.math.clamp(heard / 4, 256, 1024);
    const start: usize = @intFromFloat(@as(f32, @floatFromInt(heard)) * fraction);
    const found = analysis.pitch(samples, start, window, 80, highest_pitch);
    if (found.clarity < 0.6 or found.hz > highest_pitch * 0.9) return 0;
    return found.hz;
}

/// The chords of the loop's first bars, a change at a time: "C G Am F".
fn chordNames(scratch: Allocator, arena: Allocator, params: music.Params) error{OutOfMemory}![]const u8 {
    var score = try music.compose(scratch, params);
    defer score.deinit(scratch);
    const intervals = params.mode.intervals();
    var out: std.ArrayList(u8) = .empty;
    var previous: ?u3 = null;
    for (score.chords[0..@min(score.chords.len, 8)]) |chord| {
        if (previous != null and previous.? == chord) continue;
        previous = chord;
        const root = @mod(@as(i32, params.tonic) + intervals[chord], 12);
        const third = @mod(intervals[@intCast((@as(u32, chord) + 2) % 7)] - intervals[chord], 12);
        const fifth = @mod(intervals[@intCast((@as(u32, chord) + 4) % 7)] - intervals[chord], 12);
        const quality: []const u8 = if (fifth == 6) "dim" else if (third == 3) "m" else "";
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, music.note_names[@intCast(root)]);
        try out.appendSlice(arena, quality);
    }
    return out.items;
}

fn addWarning(arena: Allocator, result: *api.MadeAudio, comptime format: []const u8, arguments: anytype) error{OutOfMemory}!void {
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(arena, result.warnings);
    try list.append(arena, try std.fmt.allocPrint(arena, format, arguments));
    result.warnings = list.items;
}

fn checkpoint(session: *Session, caption: []const u8) void {
    const done = session.ops().checkpoint(session.allocator, .{ .summary = caption, .kind = .direct_edit }) catch |err| {
        log.warn("make: no checkpoint ({s}); the files are still there", .{@errorName(err)});
        return;
    };
    Session.freeCheckpointResult(session.allocator, done);
}

fn sessionOf(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

test {
    _ = @import("sound_design_ops_tests.zig");
}
