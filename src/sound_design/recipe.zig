//! **`<file>.recipe.json`** — how a made sound or track is made again
//! (docs/AUDIO.md → "Making sounds and music", docs/ASSETS.md → "Made
//! assets"). `make_sound` and `make_music` write one beside every file they
//! make:
//!
//! ```json
//! {
//!   "generator": "sound",
//!   "version": 1,
//!   "preset": "jump",
//!   "seed": 3,
//!   "params": { "wave": "square", "frequency": 352.7, … every parameter … },
//!   "made": { "bytes": 22094, "sha256": "4f…" }
//! }
//! ```
//!
//! - `params` holds **every** parameter, so the file is made again exactly
//!   even after a preset's numbers change in a later engine; `preset` and
//!   `seed` say where it started (and what "another variation" starts from).
//! - `made` is the made file's size and SHA-256: `zigame check` warns when the
//!   file beside the recipe is no longer what the recipe made (edited by
//!   hand, or replaced), since re-making it would then throw that away.
//! - `version` is the generator's: a later engine that changes how a recipe
//!   sounds moves it, and `check` says so.
//! - The format is strict like the import sidecar: an unknown key, a value
//!   out of range or of the wrong type is an error that names it.
//!
//! The same readers apply a PARTIAL `params` object — what `make_sound`'s
//! `params` argument and the CLI's `--params` take — over a preset.
//!
//! Pure: bytes in, bytes out (the browser tier compiles it).
const std = @import("std");
const sfx = @import("sfx.zig");
const music = @import("music.zig");
const synth = @import("synth.zig");
const formats = @import("../project/formats.zig");

const Allocator = std.mem.Allocator;

/// The suffix of a recipe sidecar (`jump.wav.recipe.json`).
pub const suffix = ".recipe.json";

/// The largest recipe read.
pub const max_bytes: usize = 64 * 1024;

/// The generator version this engine writes. Moves when the same recipe
/// would make a different sound.
pub const version: u32 = 1;

/// Whether `path` names a recipe sidecar.
pub fn isRecipe(path: []const u8) bool {
    return path.len > suffix.len and std.ascii.endsWithIgnoreCase(path, suffix);
}

/// The sidecar path for a made file (`assets/sounds/x.wav` → `….recipe.json`).
/// Caller frees.
pub fn sidecarPath(allocator: Allocator, asset: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ asset, suffix });
}

/// The made file a sidecar describes, or null when `path` is not one.
pub fn assetOf(path: []const u8) ?[]const u8 {
    if (!isRecipe(path)) return null;
    return path[0 .. path.len - suffix.len];
}

/// What went wrong, naming the key.
pub const Diag = struct {
    buffer: [512]u8 = undefined,
    length: usize = 0,

    /// Say what went wrong.
    pub fn set(self: *Diag, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.buffer, fmt, args) catch return;
        self.length = written.len;
    }

    /// The sentence.
    pub fn message(self: *const Diag) []const u8 {
        return self.buffer[0..self.length];
    }
};

/// A sound's recipe.
pub const Sound = struct {
    /// The preset it started from (null: from the defaults).
    preset: ?sfx.Preset = null,
    /// The variation of that preset.
    seed: u32 = 0,
    params: sfx.Params = .{},
};

/// A track's recipe.
pub const Music = struct {
    params: music.Params = .{},
};

/// What a recipe makes.
pub const Recipe = union(enum) {
    sound: Sound,
    music: Music,
};

/// The made file's size and SHA-256 (lowercase hex).
pub const Made = struct {
    bytes: u64,
    sha256: [64]u8,

    /// The record for `contents`.
    pub fn of(contents: []const u8) Made {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(contents, &digest, .{});
        return .{ .bytes = contents.len, .sha256 = std.fmt.bytesToHex(digest, .lower) };
    }

    /// Whether `contents` is still what was made.
    pub fn matches(self: Made, contents: []const u8) bool {
        const now = of(contents);
        return now.bytes == self.bytes and std.mem.eql(u8, &now.sha256, &self.sha256);
    }
};

/// A whole sidecar.
pub const Document = struct {
    recipe: Recipe,
    /// The generator version it was made by.
    version: u32 = version,
    /// What it made (null in a hand-written recipe).
    made: ?Made = null,
    /// A track's loop start, seconds (what the import sidecar says too).
    loop_start: f64 = 0,
};

pub const Error = error{ InvalidJson, InvalidField, OutOfMemory };

// ─── Reading ────────────────────────────────────────────────────────────────

/// Parse a sidecar. Unknown keys and bad values are errors naming them.
pub fn parse(allocator: Allocator, bytes: []const u8, diag: *Diag) Error!Document {
    if (bytes.len > max_bytes) {
        diag.set("larger than {d} KB", .{max_bytes / 1024});
        return error.InvalidJson;
    }
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diag.set("not JSON ({s})", .{@errorName(err)});
            return error.InvalidJson;
        },
    };
    defer parsed.deinit();
    const today = formats.today(parsed.arena.allocator(), .recipe, parsed.value) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var words: [256]u8 = undefined;
        diag.set("{s}", .{formats.why(&words, .recipe, parsed.value, err)});
        return error.InvalidJson;
    };
    const root = switch (today) {
        .object => |object| object,
        else => {
            diag.set("not a JSON object", .{});
            return error.InvalidJson;
        },
    };
    const generator = stringField(root, "generator", diag) catch return error.InvalidField;
    var document: Document = undefined;
    if (std.mem.eql(u8, generator, "sound")) {
        document = .{ .recipe = .{ .sound = .{} } };
    } else if (std.mem.eql(u8, generator, "music")) {
        document = .{ .recipe = .{ .music = .{} } };
    } else {
        diag.set("generator: \"{s}\" is neither \"sound\" nor \"music\"", .{generator});
        return error.InvalidField;
    }
    var params_value: ?std.json.Value = null;
    var it = root.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "generator")) continue;
        if (std.mem.eql(u8, key, "version")) {
            const generator_version = try integer(value, key, 1, 1000, diag);
            document.version = @intCast(generator_version);
        } else if (std.mem.eql(u8, key, "params")) {
            params_value = value;
        } else if (std.mem.eql(u8, key, "made")) {
            document.made = try madeOf(value, diag);
        } else if (document.recipe == .sound and std.mem.eql(u8, key, "preset")) {
            const name = try text(value, key, diag);
            if (name.len == 0) {
                document.recipe.sound.preset = null;
            } else {
                document.recipe.sound.preset = std.meta.stringToEnum(sfx.Preset, name) orelse {
                    diag.set("preset: \"{s}\" is not one of {s}", .{ name, sfx.preset_list });
                    return error.InvalidField;
                };
            }
        } else if (document.recipe == .sound and std.mem.eql(u8, key, "seed")) {
            document.recipe.sound.seed = @intCast(try integer(value, key, 0, std.math.maxInt(u32), diag));
        } else if (document.recipe == .music and std.mem.eql(u8, key, "loop_start")) {
            document.loop_start = try seconds(value, key, diag);
        } else {
            const allowed = if (document.recipe == .sound) "generator, version, preset, seed, params, made" else "generator, version, params, loop_start, made";
            diag.set("unknown key \"{s}\" ({s})", .{ key, allowed });
            return error.InvalidField;
        }
    }
    const params = params_value orelse {
        diag.set("no \"params\"", .{});
        return error.InvalidField;
    };
    switch (document.recipe) {
        .sound => |*sound| {
            try applySound(&sound.params, params, diag);
            var check = sfx.Diag{};
            sound.params.validate(&check) catch {
                diag.set("params: {s}", .{check.message()});
                return error.InvalidField;
            };
        },
        .music => |*track| {
            // The mood first: it is the base every other key sits on.
            track.params = music.preset(try moodIn(params, diag), 0);
            try applyMusic(&track.params, params, diag);
            var check = music.Diag{};
            track.params.validate(&check) catch {
                diag.set("params: {s}", .{check.message()});
                return error.InvalidField;
            };
        },
    }
    return document;
}

/// The mood a music `params` object names (`upbeat` when it names none).
pub fn moodIn(value: std.json.Value, diag: *Diag) Error!music.Mood {
    const object = try objectOf(value, "params", diag);
    const mood_value = object.get("mood") orelse return .upbeat;
    const name = try text(mood_value, "mood", diag);
    return std.meta.stringToEnum(music.Mood, name) orelse {
        diag.set("mood: \"{s}\" is not one of {s}", .{ name, music.mood_list });
        return error.InvalidField;
    };
}

const sound_keys = "wave, frequency, slide, slide_change, min_frequency, vibrato_depth, vibrato_rate, arpeggio, arpeggio_step, duty, duty_sweep, repeat, attack, sustain, punch, decay, phaser_offset, phaser_sweep, lowpass, lowpass_sweep, resonance, highpass, highpass_sweep, volume, seed";

/// Set the keys `value` (a JSON object) names on `params`, leaving the rest.
/// Ranges are `sfx.Params.validate`'s to judge; this judges keys and types.
pub fn applySound(params: *sfx.Params, value: std.json.Value, diag: *Diag) Error!void {
    const object = try objectOf(value, "params", diag);
    var it = object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const field = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "wave")) {
            params.wave = try waveOf(field, key, diag);
        } else if (std.mem.eql(u8, key, "seed")) {
            params.seed = @intCast(try integer(field, key, 0, std.math.maxInt(u32), diag));
        } else if (std.mem.eql(u8, key, "arpeggio")) {
            const list = switch (field) {
                .array => |array| array.items,
                else => {
                    diag.set("arpeggio: a list of semitones ([0, 7])", .{});
                    return error.InvalidField;
                },
            };
            if (list.len > sfx.max_arpeggio) {
                diag.set("arpeggio holds at most {d} notes", .{sfx.max_arpeggio});
                return error.InvalidField;
            }
            var notes: [sfx.max_arpeggio]f32 = @splat(0);
            for (list, 0..) |item, index| notes[index] = try number(item, key, diag);
            params.setArpeggio(notes[0..list.len]);
        } else {
            var matched = false;
            inline for (.{ "frequency", "slide", "slide_change", "min_frequency", "vibrato_depth", "vibrato_rate", "arpeggio_step", "duty", "duty_sweep", "repeat", "attack", "sustain", "punch", "decay", "phaser_offset", "phaser_sweep", "lowpass", "lowpass_sweep", "resonance", "highpass", "highpass_sweep", "volume" }) |name| {
                if (std.mem.eql(u8, key, name)) {
                    @field(params, name) = try number(field, key, diag);
                    matched = true;
                }
            }
            if (!matched) {
                diag.set("params: unknown key \"{s}\" ({s})", .{ key, sound_keys });
                return error.InvalidField;
            }
        }
    }
}

const music_keys = "mood, key, tempo, bars, intro_bars, seed, melody, bass, pads, drums, arpeggio, lead, volume";

/// Set the keys `value` (a JSON object) names on `params`. `mood` here only
/// renames the mood — start from `music.preset` for its defaults.
pub fn applyMusic(params: *music.Params, value: std.json.Value, diag: *Diag) Error!void {
    const object = try objectOf(value, "params", diag);
    var it = object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const field = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "mood")) {
            params.mood = try moodIn(value, diag);
        } else if (std.mem.eql(u8, key, "key")) {
            const name = try text(field, key, diag);
            const parsed = music.parseKey(name) orelse {
                diag.set("key: \"{s}\" is not a key (C, F#, Bb minor, D dorian; modes: {s})", .{ name, music.mode_list });
                return error.InvalidField;
            };
            params.tonic = parsed.tonic;
            if (parsed.mode) |mode| params.mode = mode;
        } else if (std.mem.eql(u8, key, "tempo")) {
            params.tempo = try number(field, key, diag);
        } else if (std.mem.eql(u8, key, "volume")) {
            params.volume = try number(field, key, diag);
        } else if (std.mem.eql(u8, key, "bars")) {
            params.bars = @intCast(try integer(field, key, 0, 255, diag));
        } else if (std.mem.eql(u8, key, "intro_bars")) {
            params.intro_bars = @intCast(try integer(field, key, 0, 255, diag));
        } else if (std.mem.eql(u8, key, "seed")) {
            params.seed = @intCast(try integer(field, key, 0, std.math.maxInt(u32), diag));
        } else if (std.mem.eql(u8, key, "lead")) {
            params.lead = try waveOf(field, key, diag);
        } else {
            var matched = false;
            inline for (.{ "melody", "bass", "pads", "drums", "arpeggio" }) |name| {
                if (std.mem.eql(u8, key, name)) {
                    @field(params, name) = switch (field) {
                        .bool => |flag| flag,
                        else => {
                            diag.set("{s}: true or false", .{key});
                            return error.InvalidField;
                        },
                    };
                    matched = true;
                }
            }
            if (!matched) {
                diag.set("params: unknown key \"{s}\" ({s})", .{ key, music_keys });
                return error.InvalidField;
            }
        }
    }
}

fn objectOf(value: std.json.Value, what: []const u8, diag: *Diag) Error!std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => {
            diag.set("{s}: not a JSON object", .{what});
            return error.InvalidField;
        },
    };
}

fn stringField(object: std.json.ObjectMap, key: []const u8, diag: *Diag) Error![]const u8 {
    const value = object.get(key) orelse {
        diag.set("no \"{s}\"", .{key});
        return error.InvalidField;
    };
    return text(value, key, diag);
}

fn text(value: std.json.Value, key: []const u8, diag: *Diag) Error![]const u8 {
    return switch (value) {
        .string => |string| string,
        else => {
            diag.set("{s}: not a string", .{key});
            return error.InvalidField;
        },
    };
}

fn number(value: std.json.Value, key: []const u8, diag: *Diag) Error!f32 {
    const wide = try number64(value, key, diag);
    if (!std.math.isFinite(wide) or @abs(wide) > 1e9) {
        diag.set("{s}: {d} is not a usable number", .{ key, wide });
        return error.InvalidField;
    }
    return @floatCast(wide);
}

/// A time in the track: zero or more seconds, as the import sidecar's
/// `loop_start` is. `1e309` reads as infinity, which the writer would write
/// as `inf`, and that is not JSON (fuzz `sound_recipe`).
fn seconds(value: std.json.Value, key: []const u8, diag: *Diag) Error!f64 {
    const time = try number64(value, key, diag);
    if (!std.math.isFinite(time) or time < 0) {
        diag.set("{s}: {d} is not zero or more seconds", .{ key, time });
        return error.InvalidField;
    }
    return time;
}

fn number64(value: std.json.Value, key: []const u8, diag: *Diag) Error!f64 {
    return switch (value) {
        .integer => |whole| @floatFromInt(whole),
        .float => |float| float,
        .number_string => |string| std.fmt.parseFloat(f64, string) catch {
            diag.set("{s}: \"{s}\" is not a number", .{ key, string });
            return error.InvalidField;
        },
        else => {
            diag.set("{s}: not a number", .{key});
            return error.InvalidField;
        },
    };
}

fn integer(value: std.json.Value, key: []const u8, low: i64, high: i64, diag: *Diag) Error!i64 {
    const whole: i64 = switch (value) {
        .integer => |whole| whole,
        .float => |float| blk: {
            if (float != @floor(float) or !std.math.isFinite(float) or @abs(float) > 1e15) {
                diag.set("{s}: {d} is not a whole number", .{ key, float });
                return error.InvalidField;
            }
            break :blk @intFromFloat(float);
        },
        else => {
            diag.set("{s}: not a whole number", .{key});
            return error.InvalidField;
        },
    };
    if (whole < low or whole > high) {
        diag.set("{s}: {d} is outside {d} to {d}", .{ key, whole, low, high });
        return error.InvalidField;
    }
    return whole;
}

fn waveOf(value: std.json.Value, key: []const u8, diag: *Diag) Error!synth.Wave {
    const name = try text(value, key, diag);
    return std.meta.stringToEnum(synth.Wave, name) orelse {
        diag.set("{s}: \"{s}\" is not one of square, saw, triangle, sine, noise", .{ key, name });
        return error.InvalidField;
    };
}

fn madeOf(value: std.json.Value, diag: *Diag) Error!Made {
    const object = try objectOf(value, "made", diag);
    var made = Made{ .bytes = 0, .sha256 = @splat('0') };
    var have_bytes = false;
    var have_digest = false;
    var it = object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "bytes")) {
            made.bytes = @intCast(try integer(entry.value_ptr.*, "made.bytes", 0, std.math.maxInt(i64), diag));
            have_bytes = true;
        } else if (std.mem.eql(u8, key, "sha256")) {
            const digest = try text(entry.value_ptr.*, "made.sha256", diag);
            if (digest.len != 64) {
                diag.set("made.sha256: 64 hexadecimal digits", .{});
                return error.InvalidField;
            }
            for (digest, 0..) |char, index| {
                if (!std.ascii.isHex(char)) {
                    diag.set("made.sha256: 64 hexadecimal digits", .{});
                    return error.InvalidField;
                }
                made.sha256[index] = std.ascii.toLower(char);
            }
            have_digest = true;
        } else {
            diag.set("made: unknown key \"{s}\" (bytes, sha256)", .{key});
            return error.InvalidField;
        }
    }
    if (!have_bytes or !have_digest) {
        diag.set("made: needs both bytes and sha256", .{});
        return error.InvalidField;
    }
    return made;
}

// ─── Writing ────────────────────────────────────────────────────────────────

/// The sidecar's text: every parameter, keys in a fixed order, two-space
/// indents, a newline at the end. Caller frees.
pub fn write(allocator: Allocator, document: Document) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeDocument(&json, document) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeDocument(json: *std.json.Stringify, document: Document) std.Io.Writer.Error!void {
    try json.beginObject();
    try formats.write(json, .recipe);
    try json.objectField("generator");
    try json.write(@tagName(document.recipe));
    try json.objectField("version");
    try json.write(document.version);
    switch (document.recipe) {
        .sound => |sound| {
            try json.objectField("preset");
            try json.write(if (sound.preset) |which| @tagName(which) else "");
            try json.objectField("seed");
            try json.write(sound.seed);
            try json.objectField("params");
            try writeSoundParams(json, sound.params);
        },
        .music => |track| {
            try json.objectField("params");
            try writeMusicParams(json, track.params);
            try json.objectField("loop_start");
            try json.write(document.loop_start);
        },
    }
    if (document.made) |made| {
        try json.objectField("made");
        try json.beginObject();
        try json.objectField("bytes");
        try json.write(made.bytes);
        try json.objectField("sha256");
        try json.write(&made.sha256);
        try json.endObject();
    }
    try json.endObject();
}

/// Every sound parameter as a JSON object (what the recipe and the tool's
/// answer carry).
pub fn writeSoundParams(json: *std.json.Stringify, params: sfx.Params) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("wave");
    try json.write(@tagName(params.wave));
    inline for (.{ "frequency", "slide", "slide_change", "min_frequency", "vibrato_depth", "vibrato_rate" }) |name| {
        try json.objectField(name);
        try json.write(@field(params, name));
    }
    try json.objectField("arpeggio");
    try json.beginArray();
    for (params.arpeggioNotes()) |note| try json.write(note);
    try json.endArray();
    inline for (.{ "arpeggio_step", "duty", "duty_sweep", "repeat", "attack", "sustain", "punch", "decay", "phaser_offset", "phaser_sweep", "lowpass", "lowpass_sweep", "resonance", "highpass", "highpass_sweep", "volume" }) |name| {
        try json.objectField(name);
        try json.write(@field(params, name));
    }
    try json.objectField("seed");
    try json.write(params.seed);
    try json.endObject();
}

/// Every music parameter as a JSON object.
pub fn writeMusicParams(json: *std.json.Stringify, params: music.Params) std.Io.Writer.Error!void {
    var key_buffer: [32]u8 = undefined;
    try json.beginObject();
    try json.objectField("mood");
    try json.write(@tagName(params.mood));
    try json.objectField("key");
    try json.write(music.keyName(&key_buffer, params.tonic, params.mode));
    try json.objectField("tempo");
    try json.write(params.tempo);
    try json.objectField("bars");
    try json.write(params.bars);
    try json.objectField("intro_bars");
    try json.write(params.intro_bars);
    try json.objectField("seed");
    try json.write(params.seed);
    inline for (.{ "melody", "bass", "pads", "drums", "arpeggio" }) |name| {
        try json.objectField(name);
        try json.write(@field(params, name));
    }
    try json.objectField("lead");
    try json.write(@tagName(params.lead));
    try json.objectField("volume");
    try json.write(params.volume);
    try json.endObject();
}

test {
    _ = @import("recipe_tests.zig");
}
