//! **Music loops made for the game** (docs/AUDIO.md → "Making sounds and
//! music"): a small procedural composer over the same synthesiser as the
//! sound effects. A mood (calm, upbeat, tense, heroic, chiptune, ambient,
//! playful, mysterious) picks a key, a tempo, chord progressions, rhythms and
//! instruments; a seed picks among them and writes the melody; any of it can
//! be set over the mood.
//!
//! It does not rival a composer. It is built to be **in key** (every note is
//! one of the mode's seven, chords are the mode's own triads, the melody lands
//! on chord tones on strong beats), **in time** (every note starts on a
//! sixteenth of the tempo, which is quantised to a whole number of samples a
//! step so the loop is exactly so many bars long) and to **loop without a
//! click**:
//!
//! - The loop is rendered in its *steady state*: every note's release and
//!   every echo that rings past the loop's end is folded back onto its start,
//!   so the start sounds exactly as it does when the loop has just played.
//!   The render is linear (voices summed, filters per note, one delay), so
//!   that fold is exact, not an approximation — `music_tests` compares it
//!   with three loops rendered end to end.
//! - The **intro** (`intro_bars`, 1 by default) is the same steady state's
//!   last bars, faded in per instrument: the pads and bass swell from
//!   silence, the drums come in for the fill, the melody's echoes in the last
//!   moment. Every fade reaches 1 exactly where the loop starts, so the intro
//!   runs into bar one as the loop's end does, and the file starts at
//!   silence. `loop_start` is the intro's length; the import sidecar carries
//!   it so `Music` loops the body.
//!
//! **Deterministic**: the same `Params` make the same samples on every
//! machine (`synth.zig` uses no libm; the random stream is SplitMix64).
//!
//! Core tier and pure: no I/O; the only allocations are the score, scratch
//! buffers and the returned samples.
const std = @import("std");
const synth = @import("synth.zig");

const Allocator = std.mem.Allocator;
const Wave = synth.Wave;

/// The longest track a recipe may describe, intro included, in seconds.
pub const max_seconds: f32 = 120;

/// The most bars in a loop.
pub const max_bars: u8 = 64;

/// The most bars of intro.
pub const max_intro_bars: u8 = 4;

/// The peak a track at `volume` 1 reaches (−1 dBFS).
pub const full_scale: f32 = 0.89;

/// Sixteenths in a bar (every track is in 4/4).
pub const steps_per_bar: u32 = 16;

/// The character of a track: each picks a key, a tempo, progressions,
/// rhythms and instruments.
pub const Mood = enum {
    calm,
    upbeat,
    tense,
    heroic,
    chiptune,
    ambient,
    playful,
    mysterious,

    /// What the mood sounds like, for the tool's description and the sheet.
    pub fn description(self: Mood) []const u8 {
        return switch (self) {
            .calm => "gentle and warm: soft pads, a triangle melody, light drums (F major, 84 bpm)",
            .upbeat => "bright and driving: four-on-the-floor, a square lead (C major, 124 bpm)",
            .tense => "dark and urgent: pulsing bass, half-time drums (D harmonic minor, 138 bpm)",
            .heroic => "bold: a brassy saw lead, galloping bass, a flat-seven lift (G mixolydian, 112 bpm)",
            .chiptune => "an 8-bit game: square lead, arpeggios, noise drums (C major, 150 bpm)",
            .ambient => "spacious: long pads, a sine melody, no drums, deep echoes (E lydian, 72 bpm)",
            .playful => "bouncy: staccato triangle, root-fifth bass (F major, 116 bpm)",
            .mysterious => "uneasy and sparse: a flat-two colour, soft pulses (A phrygian, 92 bpm)",
        };
    }
};

/// The scales a track can be in. Chords are the mode's own triads.
pub const Mode = enum {
    major,
    minor,
    dorian,
    mixolydian,
    lydian,
    phrygian,
    harmonic_minor,

    /// The seven pitch classes above the tonic, in semitones.
    pub fn intervals(self: Mode) [7]i32 {
        return switch (self) {
            .major => .{ 0, 2, 4, 5, 7, 9, 11 },
            .minor => .{ 0, 2, 3, 5, 7, 8, 10 },
            .dorian => .{ 0, 2, 3, 5, 7, 9, 10 },
            .mixolydian => .{ 0, 2, 4, 5, 7, 9, 10 },
            .lydian => .{ 0, 2, 4, 6, 7, 9, 11 },
            .phrygian => .{ 0, 1, 3, 5, 7, 8, 10 },
            .harmonic_minor => .{ 0, 2, 3, 5, 7, 8, 11 },
        };
    }

    /// The degrees a pentatonic melody steps over rather than lands on (the
    /// ones a half step from a chord tone): the fourth and seventh of a
    /// major-like mode, the second and sixth of a minor-like one.
    fn avoided(self: Mode) [2]i32 {
        return switch (self) {
            .major, .mixolydian, .lydian => .{ 3, 6 },
            .minor, .dorian, .phrygian, .harmonic_minor => .{ 1, 5 },
        };
    }
};

/// The pitch-class names a key is written with.
pub const note_names = [12][]const u8{ "C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B" };

/// A key: a tonic pitch class (C = 0) and, when given, a mode.
pub const Key = struct { tonic: u8, mode: ?Mode };

/// Read a key a person types: `C`, `f#`, `Bb`, `A minor`, `D dorian`,
/// `E harmonic_minor` (`harmonic minor` too). Null when it is none.
pub fn parseKey(text: []const u8) ?Key {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return null;
    const letter = std.ascii.toUpper(trimmed[0]);
    var tonic: i32 = switch (letter) {
        'C' => 0,
        'D' => 2,
        'E' => 4,
        'F' => 5,
        'G' => 7,
        'A' => 9,
        'B' => 11,
        else => return null,
    };
    var rest = trimmed[1..];
    if (rest.len > 0 and (rest[0] == '#' or rest[0] == 'b')) {
        // "b" after the letter is a flat unless it starts a word ("B blues"
        // is not a key we know anyway).
        tonic += if (rest[0] == '#') 1 else -1;
        rest = rest[1..];
    }
    const pitch_class: u8 = @intCast(@mod(tonic, 12));
    const word = std.mem.trim(u8, rest, " \t");
    if (word.len == 0) return .{ .tonic = pitch_class, .mode = null };
    var spelled: [24]u8 = undefined;
    if (word.len > spelled.len) return null;
    for (word, 0..) |char, index| spelled[index] = if (char == ' ' or char == '-') '_' else std.ascii.toLower(char);
    const name = spelled[0..word.len];
    if (std.mem.eql(u8, name, "m") or std.mem.eql(u8, name, "min")) return .{ .tonic = pitch_class, .mode = .minor };
    if (std.mem.eql(u8, name, "maj")) return .{ .tonic = pitch_class, .mode = .major };
    const mode = std.meta.stringToEnum(Mode, name) orelse return null;
    return .{ .tonic = pitch_class, .mode = mode };
}

/// "C major", "F# dorian": the key as `parseKey` reads it back.
pub fn keyName(buffer: []u8, tonic: u8, mode: Mode) []const u8 {
    return std.fmt.bufPrint(buffer, "{s} {s}", .{ note_names[tonic % 12], @tagName(mode) }) catch "C major";
}

/// Everything a track is made from. `preset` fills it from a mood.
pub const Params = struct {
    mood: Mood = .upbeat,
    /// The key's tonic pitch class: C = 0 … B = 11.
    tonic: u8 = 0,
    mode: Mode = .major,
    /// Beats a minute (quarter notes). Rounded so a sixteenth is a whole
    /// number of samples; `Track.tempo` is the exact one.
    tempo: f32 = 124,
    /// The loop's length.
    bars: u8 = 8,
    /// Bars of intro before the loop (0: the file is the loop and starts
    /// mid-sound — give the `Music` a `fade_in`).
    intro_bars: u8 = 1,
    /// Picks the progression, the drum pattern and writes the melody.
    seed: u32 = 0,
    melody: bool = true,
    bass: bool = true,
    pads: bool = true,
    drums: bool = true,
    /// Fast broken chords over the pads (chiptune's).
    arpeggio: bool = false,
    /// The melody's waveform.
    lead: Wave = .square,
    /// Peak level, above 0 up to 1 (1 is −1 dBFS).
    volume: f32 = 0.8,

    /// Seconds from the first sample to the last, intro included, at this
    /// tempo.
    pub fn seconds(self: *const Params) f32 {
        const step = stepFrames(self.tempo);
        const total = @as(f32, @floatFromInt(@as(u32, self.intro_bars) + self.bars)) * @as(f32, @floatFromInt(steps_per_bar * step));
        return total / synth.rate;
    }

    /// Why these parameters cannot make a track, in a sentence (`diag`).
    pub fn validate(self: *const Params, diag: *Diag) error{InvalidField}!void {
        if (!std.math.isFinite(self.tempo) or self.tempo < 40 or self.tempo > 240) {
            diag.set("tempo: {d} bpm is outside 40 to 240", .{self.tempo});
            return error.InvalidField;
        }
        if (self.bars < 1 or self.bars > max_bars) {
            diag.set("bars: {d} is outside 1 to {d}", .{ self.bars, max_bars });
            return error.InvalidField;
        }
        if (self.intro_bars > max_intro_bars) {
            diag.set("intro_bars: {d} is outside 0 to {d}", .{ self.intro_bars, max_intro_bars });
            return error.InvalidField;
        }
        if (self.tonic > 11) {
            diag.set("the key's tonic {d} is not a pitch class (0 to 11)", .{self.tonic});
            return error.InvalidField;
        }
        if (!std.math.isFinite(self.volume) or !(self.volume > 0) or self.volume > 1) {
            diag.set("volume: {d} is outside 0 (not included) to 1", .{self.volume});
            return error.InvalidField;
        }
        if (!self.melody and !self.bass and !self.pads and !self.drums and !self.arpeggio) {
            diag.set("every instrument is off: turn on at least one of melody, bass, pads, drums, arpeggio", .{});
            return error.InvalidField;
        }
        const total = self.seconds();
        if (total > max_seconds) {
            diag.set("{d} bars at {d} bpm is {d:.1} s: at most {d} s (fewer bars or a faster tempo)", .{ @as(u32, self.intro_bars) + self.bars, self.tempo, total, max_seconds });
            return error.InvalidField;
        }
    }
};

/// What went wrong, in words a person can act on.
pub const Diag = struct {
    buffer: [192]u8 = undefined,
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

/// The comma-separated mood names (for diagnostics and the tool schema).
pub const mood_list = blk: {
    var text: []const u8 = "";
    for (@typeInfo(Mood).@"enum".field_names, 0..) |name, index| {
        if (index > 0) text = text ++ ", ";
        text = text ++ name;
    }
    break :blk text;
};

/// The comma-separated mode names.
pub const mode_list = blk: {
    var text: []const u8 = "";
    for (@typeInfo(Mode).@"enum".field_names, 0..) |name, index| {
        if (index > 0) text = text ++ ", ";
        text = text ++ name;
    }
    break :blk text;
};

// ─── Moods ───────────────────────────────────────────────────────────────────

/// Which sixteenths of a bar a drum plays (bit n = step n).
const DrumPattern = struct { kick: u16, snare: u16, hat: u16, open_hat: u16 = 0 };

/// One bass note of a bar's pattern: where, how long, which chord tone.
const BassHit = struct { step: u8, steps: u8, tone: enum { root, fifth, octave } };

fn bits(comptime steps: []const u4) u16 {
    var mask: u16 = 0;
    for (steps) |step| mask |= @as(u16, 1) << step;
    return mask;
}

const Style = struct {
    tonic: u8,
    mode: Mode,
    tempo: f32,
    /// Scale degrees (0 = the tonic's chord), four chords a cycle.
    progressions: []const [4]u3,
    bars_per_chord: u8,
    lead: Wave,
    lead_duty: f32,
    lead_cutoff: f32,
    lead_attack: f32,
    lead_release: f32,
    /// How much of a melody note's length it holds (1 legato, 0.5 staccato).
    lead_gate: f32,
    /// The chance of a melody note on a bar's downbeat, the half bar, a
    /// beat, an eighth and a sixteenth.
    onset_chance: [5]f32,
    pentatonic: bool,
    bass_wave: Wave,
    bass_cutoff: f32,
    bass_patterns: []const []const BassHit,
    bass_gate: f32,
    pad_wave: Wave,
    pad_attack: f32,
    pad_release: f32,
    pad_cutoff: f32,
    pad_sevenths: bool,
    drums: []const DrumPattern,
    /// Chiptune's drums are noise bursts rather than a kit.
    chip_drums: bool = false,
    /// The fill at the end of the loop in sixteenths (else eighths).
    sixteenth_fill: bool,
    melody: bool = true,
    bass: bool = true,
    pads: bool = true,
    drum_kit: bool = true,
    arpeggio: bool = false,
    delay_feedback: f32,
    delay_mix: f32,
    lead_send: f32,
};

const pulse_eighths = [_]BassHit{
    .{ .step = 0, .steps = 2, .tone = .root },    .{ .step = 2, .steps = 2, .tone = .root },
    .{ .step = 4, .steps = 2, .tone = .octave },  .{ .step = 6, .steps = 2, .tone = .root },
    .{ .step = 8, .steps = 2, .tone = .root },    .{ .step = 10, .steps = 2, .tone = .root },
    .{ .step = 12, .steps = 2, .tone = .octave }, .{ .step = 14, .steps = 2, .tone = .fifth },
};
const octave_eighths = [_]BassHit{
    .{ .step = 0, .steps = 2, .tone = .root },  .{ .step = 2, .steps = 2, .tone = .octave },
    .{ .step = 4, .steps = 2, .tone = .root },  .{ .step = 6, .steps = 2, .tone = .octave },
    .{ .step = 8, .steps = 2, .tone = .root },  .{ .step = 10, .steps = 2, .tone = .octave },
    .{ .step = 12, .steps = 2, .tone = .root }, .{ .step = 14, .steps = 2, .tone = .octave },
};
const root_eighths = [_]BassHit{
    .{ .step = 0, .steps = 2, .tone = .root },  .{ .step = 2, .steps = 2, .tone = .root },
    .{ .step = 4, .steps = 2, .tone = .root },  .{ .step = 6, .steps = 2, .tone = .root },
    .{ .step = 8, .steps = 2, .tone = .root },  .{ .step = 10, .steps = 2, .tone = .root },
    .{ .step = 12, .steps = 2, .tone = .root }, .{ .step = 14, .steps = 2, .tone = .fifth },
};
const halves = [_]BassHit{ .{ .step = 0, .steps = 8, .tone = .root }, .{ .step = 8, .steps = 8, .tone = .fifth } };
const dotted_halves = [_]BassHit{ .{ .step = 0, .steps = 6, .tone = .root }, .{ .step = 6, .steps = 2, .tone = .fifth }, .{ .step = 8, .steps = 8, .tone = .root } };
const wholes = [_]BassHit{.{ .step = 0, .steps = 16, .tone = .root }};
const gallop = [_]BassHit{
    .{ .step = 0, .steps = 3, .tone = .root }, .{ .step = 3, .steps = 3, .tone = .root },  .{ .step = 6, .steps = 2, .tone = .root },
    .{ .step = 8, .steps = 3, .tone = .root }, .{ .step = 11, .steps = 3, .tone = .root }, .{ .step = 14, .steps = 2, .tone = .fifth },
};
const bounce = [_]BassHit{
    .{ .step = 0, .steps = 2, .tone = .root },    .{ .step = 4, .steps = 2, .tone = .fifth },
    .{ .step = 8, .steps = 2, .tone = .root },    .{ .step = 12, .steps = 2, .tone = .fifth },
    .{ .step = 14, .steps = 2, .tone = .octave },
};
const sparse = [_]BassHit{ .{ .step = 0, .steps = 10, .tone = .root }, .{ .step = 10, .steps = 2, .tone = .fifth }, .{ .step = 12, .steps = 4, .tone = .root } };

/// Every mood's style, built at compile time: the slices in a `Style` point
/// into this table's static memory (built at run time, they pointed into a
/// returned function's stack and the drum patterns read back as garbage).
const style_table = blk: {
    var table: [std.enums.values(Mood).len]Style = undefined;
    for (std.enums.values(Mood), 0..) |mood, index| table[index] = styleDefinition(mood);
    break :blk table;
};

fn styleOf(mood: Mood) Style {
    return style_table[@backingInt(mood)];
}

fn styleDefinition(comptime mood: Mood) Style {
    return switch (mood) {
        .calm => .{
            .tonic = 5,
            .mode = .major,
            .tempo = 84,
            .progressions = &.{ .{ 0, 5, 3, 4 }, .{ 0, 3, 0, 4 }, .{ 3, 4, 2, 5 } },
            .bars_per_chord = 2,
            .lead = .triangle,
            .lead_duty = 0.5,
            .lead_cutoff = 3500,
            .lead_attack = 0.02,
            .lead_release = 0.25,
            .lead_gate = 0.95,
            .onset_chance = .{ 1.0, 0.7, 0.5, 0.2, 0.0 },
            .pentatonic = true,
            .bass_wave = .triangle,
            .bass_cutoff = 900,
            .bass_patterns = &.{ &halves, &dotted_halves },
            .bass_gate = 0.9,
            .pad_wave = .saw,
            .pad_attack = 0.3,
            .pad_release = 0.8,
            .pad_cutoff = 1100,
            .pad_sevenths = true,
            .drums = &.{
                .{ .kick = bits(&.{ 0, 8 }), .snare = bits(&.{12}), .hat = bits(&.{ 0, 4, 8, 12 }) },
                .{ .kick = bits(&.{ 0, 10 }), .snare = bits(&.{ 4, 12 }), .hat = bits(&.{ 2, 6, 10, 14 }) },
            },
            .sixteenth_fill = false,
            .delay_feedback = 0.35,
            .delay_mix = 0.3,
            .lead_send = 0.35,
        },
        .upbeat => .{
            .tonic = 0,
            .mode = .major,
            .tempo = 124,
            .progressions = &.{ .{ 0, 4, 5, 3 }, .{ 5, 3, 0, 4 }, .{ 0, 3, 4, 3 } },
            .bars_per_chord = 1,
            .lead = .square,
            .lead_duty = 0.5,
            .lead_cutoff = 4500,
            .lead_attack = 0.005,
            .lead_release = 0.08,
            .lead_gate = 0.85,
            .onset_chance = .{ 1.0, 0.9, 0.75, 0.45, 0.0 },
            .pentatonic = true,
            .bass_wave = .saw,
            .bass_cutoff = 700,
            .bass_patterns = &.{ &pulse_eighths, &root_eighths },
            .bass_gate = 0.8,
            .pad_wave = .saw,
            .pad_attack = 0.03,
            .pad_release = 0.3,
            .pad_cutoff = 1400,
            .pad_sevenths = false,
            .drums = &.{
                .{ .kick = bits(&.{ 0, 4, 8, 12 }), .snare = bits(&.{ 4, 12 }), .hat = bits(&.{ 0, 4, 8, 12 }), .open_hat = bits(&.{ 2, 6, 10, 14 }) },
                .{ .kick = bits(&.{ 0, 6, 8 }), .snare = bits(&.{ 4, 12 }), .hat = bits(&.{ 0, 2, 4, 6, 8, 10, 12, 14 }) },
            },
            .sixteenth_fill = true,
            .delay_feedback = 0.3,
            .delay_mix = 0.25,
            .lead_send = 0.25,
        },
        .tense => .{
            .tonic = 2,
            .mode = .harmonic_minor,
            .tempo = 138,
            .progressions = &.{ .{ 0, 5, 0, 4 }, .{ 0, 0, 5, 4 }, .{ 0, 3, 5, 4 } },
            .bars_per_chord = 1,
            .lead = .saw,
            .lead_duty = 0.5,
            .lead_cutoff = 2400,
            .lead_attack = 0.01,
            .lead_release = 0.12,
            .lead_gate = 0.9,
            .onset_chance = .{ 1.0, 0.6, 0.45, 0.3, 0.05 },
            .pentatonic = false,
            .bass_wave = .saw,
            .bass_cutoff = 550,
            .bass_patterns = &.{ &root_eighths, &pulse_eighths },
            .bass_gate = 0.7,
            .pad_wave = .saw,
            .pad_attack = 0.15,
            .pad_release = 0.5,
            .pad_cutoff = 900,
            .pad_sevenths = false,
            .drums = &.{
                .{ .kick = bits(&.{ 0, 10 }), .snare = bits(&.{8}), .hat = 0xFFFF },
                .{ .kick = bits(&.{ 0, 3, 10 }), .snare = bits(&.{8}), .hat = bits(&.{ 0, 2, 4, 6, 8, 10, 12, 14 }) },
            },
            .sixteenth_fill = true,
            .delay_feedback = 0.35,
            .delay_mix = 0.25,
            .lead_send = 0.3,
        },
        .heroic => .{
            .tonic = 7,
            .mode = .mixolydian,
            .tempo = 112,
            .progressions = &.{ .{ 0, 6, 3, 0 }, .{ 0, 3, 6, 3 }, .{ 0, 5, 6, 0 } },
            .bars_per_chord = 1,
            .lead = .saw,
            .lead_duty = 0.5,
            .lead_cutoff = 2200,
            .lead_attack = 0.02,
            .lead_release = 0.15,
            .lead_gate = 0.95,
            .onset_chance = .{ 1.0, 0.85, 0.7, 0.35, 0.05 },
            .pentatonic = false,
            .bass_wave = .saw,
            .bass_cutoff = 650,
            .bass_patterns = &.{ &gallop, &root_eighths },
            .bass_gate = 0.85,
            .pad_wave = .saw,
            .pad_attack = 0.08,
            .pad_release = 0.5,
            .pad_cutoff = 1500,
            .pad_sevenths = false,
            .drums = &.{
                .{ .kick = bits(&.{ 0, 3, 8, 10 }), .snare = bits(&.{ 4, 12 }), .hat = bits(&.{ 0, 2, 4, 6, 8, 10, 12, 14 }) },
                .{ .kick = bits(&.{ 0, 8, 11 }), .snare = bits(&.{ 4, 12 }), .hat = bits(&.{ 0, 2, 4, 6, 8, 10, 12, 14 }) },
            },
            .sixteenth_fill = true,
            .delay_feedback = 0.3,
            .delay_mix = 0.25,
            .lead_send = 0.25,
        },
        .chiptune => .{
            .tonic = 0,
            .mode = .major,
            .tempo = 150,
            .progressions = &.{ .{ 0, 5, 3, 4 }, .{ 0, 4, 5, 3 }, .{ 5, 3, 0, 4 } },
            .bars_per_chord = 1,
            .lead = .square,
            .lead_duty = 0.25,
            .lead_cutoff = 7000,
            .lead_attack = 0.002,
            .lead_release = 0.04,
            .lead_gate = 0.75,
            .onset_chance = .{ 1.0, 0.9, 0.8, 0.6, 0.15 },
            .pentatonic = true,
            .bass_wave = .triangle,
            .bass_cutoff = 2500,
            .bass_patterns = &.{ &octave_eighths, &pulse_eighths },
            .bass_gate = 0.7,
            .pad_wave = .square,
            .pad_attack = 0.01,
            .pad_release = 0.1,
            .pad_cutoff = 2000,
            .pad_sevenths = false,
            .drums = &.{
                .{ .kick = bits(&.{ 0, 6, 8 }), .snare = bits(&.{ 4, 12 }), .hat = bits(&.{ 2, 6, 10, 14 }) },
                .{ .kick = bits(&.{ 0, 8 }), .snare = bits(&.{ 4, 12 }), .hat = bits(&.{ 0, 2, 4, 6, 8, 10, 12, 14 }) },
            },
            .chip_drums = true,
            .sixteenth_fill = true,
            .pads = false,
            .arpeggio = true,
            .delay_feedback = 0.2,
            .delay_mix = 0.15,
            .lead_send = 0.15,
        },
        .ambient => .{
            .tonic = 4,
            .mode = .lydian,
            .tempo = 72,
            .progressions = &.{ .{ 0, 1, 0, 1 }, .{ 0, 1, 5, 4 }, .{ 0, 4, 1, 0 } },
            .bars_per_chord = 2,
            .lead = .sine,
            .lead_duty = 0.5,
            .lead_cutoff = 3000,
            .lead_attack = 0.08,
            .lead_release = 0.6,
            .lead_gate = 0.95,
            .onset_chance = .{ 1.0, 0.4, 0.15, 0.0, 0.0 },
            .pentatonic = true,
            .bass_wave = .sine,
            .bass_cutoff = 600,
            .bass_patterns = &.{ &wholes, &halves },
            .bass_gate = 0.95,
            .pad_wave = .saw,
            .pad_attack = 0.7,
            .pad_release = 1.5,
            .pad_cutoff = 900,
            .pad_sevenths = true,
            .drums = &.{
                .{ .kick = bits(&.{0}), .snare = 0, .hat = bits(&.{8}) },
            },
            .sixteenth_fill = false,
            .drum_kit = false,
            .delay_feedback = 0.5,
            .delay_mix = 0.4,
            .lead_send = 0.5,
        },
        .playful => .{
            .tonic = 5,
            .mode = .major,
            .tempo = 116,
            .progressions = &.{ .{ 0, 3, 4, 0 }, .{ 0, 1, 4, 0 }, .{ 0, 5, 1, 4 } },
            .bars_per_chord = 1,
            .lead = .triangle,
            .lead_duty = 0.5,
            .lead_cutoff = 5000,
            .lead_attack = 0.003,
            .lead_release = 0.05,
            .lead_gate = 0.55,
            .onset_chance = .{ 1.0, 0.8, 0.7, 0.5, 0.0 },
            .pentatonic = true,
            .bass_wave = .triangle,
            .bass_cutoff = 1500,
            .bass_patterns = &.{ &bounce, &halves },
            .bass_gate = 0.5,
            .pad_wave = .triangle,
            .pad_attack = 0.02,
            .pad_release = 0.2,
            .pad_cutoff = 2000,
            .pad_sevenths = false,
            .drums = &.{
                .{ .kick = bits(&.{ 0, 7, 8 }), .snare = bits(&.{ 4, 12 }), .hat = bits(&.{ 0, 2, 4, 6, 8, 10, 12, 14 }) },
                .{ .kick = bits(&.{ 0, 8 }), .snare = bits(&.{ 4, 12 }), .hat = bits(&.{ 2, 6, 10, 14 }) },
            },
            .sixteenth_fill = false,
            .delay_feedback = 0.25,
            .delay_mix = 0.2,
            .lead_send = 0.2,
        },
        .mysterious => .{
            .tonic = 9,
            .mode = .phrygian,
            .tempo = 92,
            .progressions = &.{ .{ 0, 1, 0, 6 }, .{ 0, 5, 1, 0 }, .{ 0, 6, 5, 1 } },
            .bars_per_chord = 2,
            .lead = .triangle,
            .lead_duty = 0.5,
            .lead_cutoff = 2500,
            .lead_attack = 0.03,
            .lead_release = 0.4,
            .lead_gate = 0.9,
            .onset_chance = .{ 1.0, 0.5, 0.35, 0.15, 0.0 },
            .pentatonic = false,
            .bass_wave = .sine,
            .bass_cutoff = 500,
            .bass_patterns = &.{ &sparse, &wholes },
            .bass_gate = 0.9,
            .pad_wave = .saw,
            .pad_attack = 0.4,
            .pad_release = 1.0,
            .pad_cutoff = 800,
            .pad_sevenths = true,
            .drums = &.{
                .{ .kick = bits(&.{ 0, 11 }), .snare = bits(&.{8}), .hat = bits(&.{ 4, 12 }) },
                .{ .kick = bits(&.{0}), .snare = 0, .hat = bits(&.{ 2, 6, 10, 14 }) },
            },
            .sixteenth_fill = false,
            .delay_feedback = 0.45,
            .delay_mix = 0.35,
            .lead_send = 0.4,
        },
    };
}

/// The parameters of `mood`, with `seed` (which picks the progression, the
/// drums and the melody when the track is made).
pub fn preset(mood: Mood, seed: u32) Params {
    const style = styleOf(mood);
    return .{
        .mood = mood,
        .tonic = style.tonic,
        .mode = style.mode,
        .tempo = style.tempo,
        .seed = seed,
        .melody = style.melody,
        .bass = style.bass,
        .pads = style.pads,
        .drums = style.drum_kit,
        .arpeggio = style.arpeggio,
        .lead = style.lead,
    };
}

// ─── The score ───────────────────────────────────────────────────────────────

/// Who plays a note. The groups are rendered as separate stems so the intro
/// can bring each in on its own.
pub const Instrument = enum { lead, arp, bass, pad, kick, snare, hat, open_hat };

/// The instruments mixed together for one intro fade.
pub const Stem = enum {
    melody,
    bass,
    pads,
    drums,

    fn of(instrument: Instrument) Stem {
        return switch (instrument) {
            .lead, .arp => .melody,
            .bass => .bass,
            .pad => .pads,
            .kick, .snare, .hat, .open_hat => .drums,
        };
    }
};

/// One note of the loop, in sixteenths from its start.
pub const Note = struct {
    instrument: Instrument,
    step: u32,
    /// How many sixteenths the note is held for (before its release).
    steps: u32,
    /// MIDI note number (ignored by the drums).
    pitch: i32,
    velocity: f32,
};

/// The loop as notes, and how long a sixteenth is.
pub const Score = struct {
    notes: []Note,
    /// Samples a sixteenth (the tempo, quantised).
    step_frames: u32,
    /// Sixteenths in the loop.
    loop_steps: u32,
    /// The chord degree of each bar (for tests and the report).
    chords: []u3,

    /// Free it.
    pub fn deinit(self: *Score, allocator: Allocator) void {
        allocator.free(self.notes);
        allocator.free(self.chords);
        self.* = undefined;
    }
};

/// Samples a sixteenth at `tempo`: rounded to whole samples so every bar is
/// exactly as long as every other and the loop ends on a sample boundary.
pub fn stepFrames(tempo: f32) u32 {
    const exact = synth.rate * 60.0 / (std.math.clamp(tempo, 40.0, 240.0) * 4.0);
    return @intFromFloat(@round(exact));
}

/// The tempo a quantised sixteenth really plays at.
pub fn exactTempo(step_frames: u32) f32 {
    return synth.rate * 60.0 / (@as(f32, @floatFromInt(step_frames)) * 4.0);
}

/// Pitches in a mode, as scale degrees counted from a base note.
const Scale = struct {
    intervals: [7]i32,
    /// MIDI of degree 0.
    base: i32,
    mode: Mode,

    fn midi(self: Scale, degree: i32) i32 {
        return self.base + 12 * @divFloor(degree, 7) + self.intervals[@intCast(@mod(degree, 7))];
    }

    /// Whether `degree` is a tone of the triad (or seventh chord) on `chord`.
    fn inChord(degree: i32, chord: i32, sevenths: bool) bool {
        const offset = @mod(degree - chord, 7);
        return offset == 0 or offset == 2 or offset == 4 or (sevenths and offset == 6);
    }

    fn avoided(self: Scale, degree: i32) bool {
        const position = @mod(degree, 7);
        const pair = self.mode.avoided();
        return position == pair[0] or position == pair[1];
    }
};

/// The base note of the melody's scale: the tonic between G3 and F#4, so the
/// melody (degrees 2 to 12 above it) sits between about A4 and C6.
fn melodyBase(tonic: u8) i32 {
    const pitch_class: i32 = tonic;
    return 48 + pitch_class + @as(i32, if (pitch_class < 7) 12 else 0);
}

/// **Write the loop**: the chords, the bass, the pads, the melody, the
/// arpeggio and the drums of `params`, in sixteenths. Caller frees.
pub fn compose(allocator: Allocator, params: Params) error{OutOfMemory}!Score {
    const style = styleOf(params.mood);
    var rng = synth.Rng.init(@as(u64, params.seed) *% 0xD1B54A32D192ED03 +% @backingInt(params.mood));
    const bars: u32 = params.bars;
    const loop_steps = bars * steps_per_bar;
    var notes: std.ArrayList(Note) = .empty;
    errdefer notes.deinit(allocator);

    // ─── Chords: one progression, cycled ────────────────────────────────
    const variation = if (params.seed == 0) 0 else rng.below(@intCast(style.progressions.len));
    const progression = style.progressions[variation];
    const chords = try allocator.alloc(u3, bars);
    errdefer allocator.free(chords);
    for (chords, 0..) |*chord, bar| {
        const index = (bar / style.bars_per_chord) % progression.len;
        chord.* = progression[index];
    }

    const scale = Scale{ .intervals = params.mode.intervals(), .base = melodyBase(params.tonic), .mode = params.mode };
    const bass_pattern = style.bass_patterns[if (params.seed == 0) 0 else rng.below(@intCast(style.bass_patterns.len))];
    const drum_pattern = style.drums[if (params.seed == 0) 0 else rng.below(@intCast(style.drums.len))];

    // ─── Bass ────────────────────────────────────────────────────────────
    if (params.bass) {
        for (chords, 0..) |chord, bar| {
            const root_class = @mod(@as(i32, params.tonic) + scale.intervals[chord], 12);
            const root = 36 + root_class;
            const fifth_degree: i32 = @as(i32, chord) + 4;
            const fifth_class = @mod(@as(i32, params.tonic) + scale.intervals[@intCast(@mod(fifth_degree, 7))], 12);
            var fifth = 36 + fifth_class;
            if (fifth < root) fifth += 12;
            for (bass_pattern) |hit| {
                const pitch = switch (hit.tone) {
                    .root => root,
                    .fifth => fifth,
                    .octave => root + 12,
                };
                const accent: f32 = if (hit.step % 4 == 0) 1.0 else 0.82;
                try notes.append(allocator, .{ .instrument = .bass, .step = @as(u32, @intCast(bar)) * steps_per_bar + hit.step, .steps = hit.steps, .pitch = pitch, .velocity = accent });
            }
        }
    }

    // ─── Pads: each chord voiced near the last ───────────────────────────
    if (params.pads) {
        var previous: [4]i32 = .{ 60, 64, 67, 72 };
        var bar: u32 = 0;
        while (bar < bars) {
            const chord = chords[bar];
            var length: u32 = 1;
            while (bar + length < bars and chords[bar + length] == chord and length < style.bars_per_chord) length += 1;
            const voicing = voice(scale, params.tonic, chord, style.pad_sevenths, previous);
            const count: usize = if (style.pad_sevenths) 4 else 3;
            for (voicing[0..count]) |pitch| {
                try notes.append(allocator, .{ .instrument = .pad, .step = bar * steps_per_bar, .steps = length * steps_per_bar, .pitch = pitch, .velocity = 1 });
            }
            previous = voicing;
            bar += length;
        }
    }

    // ─── Arpeggio: chord tones going up, a sixteenth each ────────────────
    if (params.arpeggio) {
        for (chords, 0..) |chord, bar| {
            const tones = [4]i32{ 0, 2, 4, 7 };
            var step: u32 = 0;
            while (step < steps_per_bar) : (step += 1) {
                const degree = @as(i32, chord) + tones[step % 4] + 7;
                const accent: f32 = if (step % 4 == 0) 1.0 else 0.75;
                try notes.append(allocator, .{ .instrument = .arp, .step = @as(u32, @intCast(bar)) * steps_per_bar + step, .steps = 1, .pitch = scale.midi(degree) + 12, .velocity = accent });
            }
        }
    }

    // ─── Melody: two-bar phrases, A A' B A'' ─────────────────────────────
    if (params.melody) try writeMelody(allocator, &notes, &rng, style, scale, chords);

    // ─── Drums: the pattern, a fill to end the loop ──────────────────────
    if (params.drums) {
        for (0..bars) |bar_index| {
            const bar: u32 = @intCast(bar_index);
            const last = bar + 1 == bars;
            var step: u32 = 0;
            while (step < steps_per_bar) : (step += 1) {
                const bit = @as(u16, 1) << @intCast(step);
                const at = bar * steps_per_bar + step;
                const in_fill = last and step >= 12;
                if (in_fill) {
                    const fill_step = style.sixteenth_fill or step % 2 == 0;
                    if (fill_step) {
                        const rise = 0.55 + 0.15 * @as(f32, @floatFromInt(step - 12));
                        try notes.append(allocator, .{ .instrument = .snare, .step = at, .steps = 1, .pitch = 0, .velocity = rise });
                    }
                    if (drum_pattern.kick & bit != 0 and step == 12) try notes.append(allocator, .{ .instrument = .kick, .step = at, .steps = 1, .pitch = 0, .velocity = 1 });
                    continue;
                }
                const downbeat: f32 = if (step % 4 == 0) 1.0 else 0.8;
                if (drum_pattern.kick & bit != 0) try notes.append(allocator, .{ .instrument = .kick, .step = at, .steps = 1, .pitch = 0, .velocity = downbeat });
                if (drum_pattern.snare & bit != 0) try notes.append(allocator, .{ .instrument = .snare, .step = at, .steps = 1, .pitch = 0, .velocity = 0.9 });
                if (drum_pattern.open_hat & bit != 0) {
                    try notes.append(allocator, .{ .instrument = .open_hat, .step = at, .steps = 1, .pitch = 0, .velocity = 0.8 });
                } else if (drum_pattern.hat & bit != 0) {
                    const accent: f32 = if (step % 2 == 0) 0.9 else 0.55;
                    try notes.append(allocator, .{ .instrument = .hat, .step = at, .steps = 1, .pitch = 0, .velocity = accent });
                }
            }
        }
    }

    const owned = try notes.toOwnedSlice(allocator);
    return .{ .notes = owned, .step_frames = stepFrames(params.tempo), .loop_steps = loop_steps, .chords = chords };
}

/// The voicing of `chord` (three or four notes between E3 and E5) that moves
/// least from `previous`.
fn voice(scale: Scale, tonic: u8, chord: u3, sevenths: bool, previous: [4]i32) [4]i32 {
    const count: usize = if (sevenths) 4 else 3;
    var classes: [4]i32 = undefined;
    const offsets = [4]i32{ 0, 2, 4, 6 };
    for (0..count) |index| {
        const degree = @as(i32, chord) + offsets[index];
        classes[index] = @mod(@as(i32, tonic) + scale.intervals[@intCast(@mod(degree, 7))], 12);
    }
    var best: [4]i32 = .{ 0, 0, 0, 0 };
    var best_cost: i32 = std.math.maxInt(i32);
    // Every inversion: the lowest note is each chord tone in turn, in each
    // octave that keeps the chord between E3 (52) and E5 (76).
    for (0..count) |lowest| {
        var octave: i32 = 48;
        while (octave <= 60) : (octave += 12) {
            var notes: [4]i32 = .{ 0, 0, 0, 0 };
            var floor = octave + classes[lowest];
            for (0..count) |index| {
                const class = classes[(lowest + index) % count];
                var pitch = octave + class;
                while (pitch < floor) pitch += 12;
                notes[index] = pitch;
                floor = pitch + 1;
            }
            if (notes[0] < 52 or notes[count - 1] > 76) continue;
            var cost: i32 = 0;
            for (0..count) |index| cost += @intCast(@abs(notes[index] - previous[index]));
            if (cost < best_cost) {
                best_cost = cost;
                best = notes;
            }
        }
    }
    if (best_cost == std.math.maxInt(i32)) {
        // Nothing fitted (cannot happen for a triad); root position at C4.
        for (0..count) |index| best[index] = 60 + classes[index] + @as(i32, if (index > 0 and classes[index] < classes[0]) 12 else 0);
    }
    return best;
}

/// One melody note of a motif: where in the two bars, how long, and its
/// degree relative to the chord root under it.
const MotifNote = struct { step: u32, steps: u32, relative: i32 };

const max_motif_notes = 32;

const Motif = struct {
    notes: [max_motif_notes]MotifNote = undefined,
    count: usize = 0,
};

/// The rhythm of a two-bar motif: onsets by beat strength, the last beat a
/// rest (a breath, and a quiet moment where the loop wraps).
fn motifRhythm(rng: *synth.Rng, style: Style) Motif {
    var motif = Motif{};
    var onsets: [33]bool = @splat(false);
    var step: u32 = 0;
    while (step < 2 * steps_per_bar) : (step += 1) {
        const strength: usize = if (step % 16 == 0) 0 else if (step % 8 == 0) 1 else if (step % 4 == 0) 2 else if (step % 2 == 0) 3 else 4;
        var chance = style.onset_chance[strength];
        if (step >= 26) chance *= 0.4;
        if (step >= 28) chance = 0;
        if (step == 0) chance = 1;
        onsets[step] = rng.chance(chance);
    }
    step = 0;
    while (step < 2 * steps_per_bar) : (step += 1) {
        if (!onsets[step]) continue;
        var next = step + 1;
        while (next < 2 * steps_per_bar and !onsets[next]) next += 1;
        // A note holds to the next one, but never into the breath.
        const end = @min(next, 28);
        if (end <= step) continue;
        if (motif.count == max_motif_notes) break;
        motif.notes[motif.count] = .{ .step = step, .steps = end - step, .relative = 0 };
        motif.count += 1;
    }
    return motif;
}

/// The chord degree under `step` of a phrase starting at `bar`.
fn chordAt(chords: []const u3, bar: usize, step: u32) i32 {
    const index = @min(bar + step / steps_per_bar, chords.len - 1);
    return chords[index];
}

/// Fill a motif's pitches over the chords it is first heard on: chord tones
/// on strong beats and long notes, mostly steps between, a contour that
/// keeps its direction, within the melody's range.
fn motifPitches(rng: *synth.Rng, style: Style, scale: Scale, chords: []const u3, bar: usize, motif: *Motif) void {
    var previous: i32 = 7 + chordAt(chords, bar, 0);
    if (previous > 9) previous -= 7;
    var direction: i32 = if (rng.chance(0.5)) 1 else -1;
    for (motif.notes[0..motif.count]) |*note| {
        const chord = chordAt(chords, bar, note.step);
        const strong = note.step % 8 == 0 or note.steps >= 6;
        var degree: i32 = previous;
        if (strong) {
            degree = nearestChordTone(previous + direction, chord, style.pad_sevenths);
        } else {
            if (rng.chance(0.3)) direction = -direction;
            const size: i32 = if (rng.chance(0.75)) 1 else 2;
            degree = previous + direction * size;
            if (style.pentatonic and scale.avoided(degree) and !Scale.inChord(degree, chord, false)) degree += direction;
        }
        // Keep it in range, turning the contour at the edges.
        if (degree > 12) {
            degree -= 2;
            direction = -1;
        }
        if (degree < 2) {
            degree += 2;
            direction = 1;
        }
        if (strong and !Scale.inChord(degree, chord, style.pad_sevenths)) degree = nearestChordTone(degree, chord, style.pad_sevenths);
        note.relative = degree - chord;
        previous = degree;
    }
}

fn nearestChordTone(degree: i32, chord: i32, sevenths: bool) i32 {
    var distance: i32 = 0;
    while (distance < 7) : (distance += 1) {
        if (Scale.inChord(degree + distance, chord, sevenths)) return degree + distance;
        if (Scale.inChord(degree - distance, chord, sevenths)) return degree - distance;
    }
    return degree;
}

/// The melody over every two-bar slot: A, A' (A moved onto its chords), B,
/// A'' (A ending on the chord tone nearest the tonic, which leads back to
/// bar one).
fn writeMelody(allocator: Allocator, notes: *std.ArrayList(Note), rng: *synth.Rng, style: Style, scale: Scale, chords: []const u3) error{OutOfMemory}!void {
    var first = motifRhythm(rng, style);
    motifPitches(rng, style, scale, chords, 0, &first);
    var second = motifRhythm(rng, style);
    motifPitches(rng, style, scale, chords, @min(4, chords.len - 1), &second);

    const slots = (chords.len + 1) / 2;
    for (0..slots) |slot| {
        const bar = slot * 2;
        const kind = slot % 4;
        const motif = if (kind == 2) second else first;
        const final_slot = slot + 1 == slots;
        for (motif.notes[0..motif.count], 0..) |note, index| {
            // A one-bar loop's second bar does not exist.
            if (bar + note.step / steps_per_bar >= chords.len) continue;
            const chord = chordAt(chords, bar, note.step);
            var degree = chord + note.relative;
            while (degree > 12) degree -= 7;
            while (degree < 2) degree += 7;
            const strong = note.step % 8 == 0 or note.steps >= 6;
            if (strong and !Scale.inChord(degree, chord, style.pad_sevenths)) degree = nearestChordTone(degree, chord, style.pad_sevenths);
            if (!strong and style.pentatonic and scale.avoided(degree) and !Scale.inChord(degree, chord, false)) degree -= 1;
            const last = index + 1 == motif.count;
            if (last and (kind == 3 or final_slot)) {
                // The cadence: the chord tone nearest the tonic above.
                degree = nearestChordTone(7, chord, false);
            }
            const accent: f32 = if (note.step % 4 == 0) 1.0 else 0.8;
            try notes.append(allocator, .{
                .instrument = .lead,
                .step = @as(u32, @intCast(bar)) * steps_per_bar + note.step,
                .steps = note.steps,
                .pitch = scale.midi(degree),
                .velocity = accent,
            });
        }
    }
}

// ─── The sound ───────────────────────────────────────────────────────────────

/// A made track: interleaved stereo samples at `synth.sample_rate`.
pub const Track = struct {
    samples: []f32,
    /// Frames (stereo pairs) in the file.
    frames: usize,
    /// Where the loop starts (the intro's length), in frames. The loop ends at
    /// the end of the file.
    loop_start: usize,
    /// Samples a sixteenth.
    step_frames: u32,
    /// The tempo the quantised sixteenth plays at.
    tempo: f32,
    /// The gain that brought the peak to `volume`.
    gain: f32,

    /// Free the samples.
    pub fn deinit(self: *Track, allocator: Allocator) void {
        allocator.free(self.samples);
        self.* = undefined;
    }

    /// Where the loop starts, in seconds.
    pub fn loopStartSeconds(self: *const Track) f64 {
        return @as(f64, @floatFromInt(self.loop_start)) / @as(f64, synth.rate);
    }

    /// The file's length, in seconds.
    pub fn seconds(self: *const Track) f32 {
        return @as(f32, @floatFromInt(self.frames)) / synth.rate;
    }

    /// One channel (0 left, 1 right) of frames `from..to`, copied out.
    pub fn channel(self: *const Track, allocator: Allocator, which: usize, from: usize, to: usize) error{OutOfMemory}![]f32 {
        const out = try allocator.alloc(f32, to - from);
        for (out, from..) |*sample, frame| sample.* = self.samples[frame * 2 + which];
        return out;
    }

    /// Both channels averaged, frames `from..to`.
    pub fn mono(self: *const Track, allocator: Allocator, from: usize, to: usize) error{OutOfMemory}![]f32 {
        const out = try allocator.alloc(f32, to - from);
        for (out, from..) |*sample, frame| sample.* = 0.5 * (self.samples[frame * 2] + self.samples[frame * 2 + 1]);
        return out;
    }
};

/// How each instrument sounds in a style.
const Voices = struct {
    style: Style,
    lead: Wave,
    tempo_step: u32,
    seed: u32,
};

const Tone = struct {
    wave: Wave,
    duty: f32 = 0.5,
    hz: f32,
    hold: usize,
    attack: usize,
    decay: usize,
    sustain: f32,
    release: usize,
    level: f32,
    gains: [2]f32,
    send: f32,
    cutoff: f32,
    vibrato: f32 = 0,
};

fn frames(seconds: f32) usize {
    return @intFromFloat(@max(1.0, @round(seconds * synth.rate)));
}

/// The frames past a note's start it can still sound (hold + release, or a
/// drum's decay to −60 dB).
fn toneOf(voices: Voices, note: Note) Tone {
    const style = voices.style;
    const step: f32 = @floatFromInt(voices.tempo_step);
    const held: f32 = @as(f32, @floatFromInt(note.steps)) * step;
    const hz = synth.noteHz(note.pitch);
    return switch (note.instrument) {
        .lead => .{
            .wave = voices.lead,
            .duty = style.lead_duty,
            .hz = hz,
            .hold = @intFromFloat(@max(1.0, held * style.lead_gate)),
            .attack = frames(style.lead_attack),
            .decay = frames(0.15),
            .sustain = 0.7,
            .release = frames(style.lead_release),
            .level = 0.36 * note.velocity * leadLevel(voices.lead),
            .gains = synth.panGains(0.15),
            .send = style.lead_send,
            .cutoff = @min(style.lead_cutoff, hz * 10),
            .vibrato = 0.18,
        },
        .arp => .{
            .wave = .square,
            .duty = 0.125,
            .hz = hz,
            .hold = @intFromFloat(@max(1.0, held * 0.5)),
            .attack = frames(0.002),
            .decay = frames(0.06),
            .sustain = 0.35,
            .release = frames(0.03),
            .level = 0.08 * note.velocity,
            .gains = synth.panGains(-0.35),
            .send = 0.3,
            .cutoff = 6000,
        },
        .bass => .{
            .wave = style.bass_wave,
            .hz = hz,
            .hold = @intFromFloat(@max(1.0, held * style.bass_gate)),
            .attack = frames(0.004),
            .decay = frames(0.2),
            .sustain = 0.75,
            .release = frames(0.06),
            .level = 0.26 * note.velocity * bassLevel(style.bass_wave),
            .gains = synth.panGains(0),
            .send = 0,
            .cutoff = style.bass_cutoff,
        },
        .pad => .{
            .wave = style.pad_wave,
            .duty = 0.5,
            .hz = hz,
            .hold = @intFromFloat(held),
            .attack = frames(style.pad_attack),
            .decay = frames(0.3),
            .sustain = 0.85,
            .release = frames(style.pad_release),
            .level = 0.065 * padLevel(style.pad_wave),
            .gains = .{ 1, 1 },
            .send = 0.15,
            .cutoff = style.pad_cutoff,
        },
        .kick, .snare, .hat, .open_hat => unreachable,
    };
}

fn leadLevel(wave: Wave) f32 {
    return switch (wave) {
        .square => 0.7,
        .saw => 0.8,
        .triangle, .sine => 1.25,
        .noise => 0.5,
    };
}

fn bassLevel(wave: Wave) f32 {
    return switch (wave) {
        .square => 0.6,
        .saw => 1.0,
        .triangle, .sine => 1.3,
        .noise => 0.4,
    };
}

fn padLevel(wave: Wave) f32 {
    return switch (wave) {
        .square => 0.6,
        .saw => 1.0,
        .triangle, .sine => 1.6,
        .noise => 0.3,
    };
}

/// The frames a tone sounds for, release included.
fn toneLength(tone: Tone) usize {
    return tone.hold + tone.release;
}

/// Add one pitched note into `dry` and `send` (interleaved stereo) from
/// frame `start`, wrapping past `limit` frames when `limit` is not null.
fn renderTone(dry: []f32, send: []f32, start: usize, tone: Tone, detune: f32) void {
    var rng = synth.Rng.init(1);
    var oscillator = synth.Oscillator{};
    var filter = synth.Filter{};
    filter.tune(tone.cutoff, std.math.sqrt2);
    const increment = tone.hz * detune / synth.rate;
    const total = toneLength(tone);
    const capacity = dry.len / 2;
    var release_from: f32 = 0;
    var index: usize = 0;
    while (index < total) : (index += 1) {
        const frame = start + index;
        if (frame >= capacity) break;
        var level: f32 = undefined;
        if (index < tone.hold) {
            level = envelopeAt(tone, index);
            release_from = level;
        } else {
            const into = index - tone.hold;
            level = release_from * (1.0 - @as(f32, @floatFromInt(into)) / @as(f32, @floatFromInt(tone.release)));
        }
        var step = increment;
        if (tone.vibrato > 0 and index > frames(0.18)) {
            const seconds = @as(f32, @floatFromInt(index)) / synth.rate;
            step *= synth.semitones(tone.vibrato * synth.sine(seconds * 5.5));
        }
        const raw = oscillator.next(tone.wave, step, tone.duty, &rng);
        const sample = filter.process(raw).low * level * tone.level;
        dry[frame * 2] += sample * tone.gains[0];
        dry[frame * 2 + 1] += sample * tone.gains[1];
        if (tone.send > 0) {
            send[frame * 2] += sample * tone.gains[0] * tone.send;
            send[frame * 2 + 1] += sample * tone.gains[1] * tone.send;
        }
    }
}

fn envelopeAt(tone: Tone, index: usize) f32 {
    if (index < tone.attack) return @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(tone.attack));
    const into_decay = index - tone.attack;
    if (into_decay < tone.decay) return 1.0 - (1.0 - tone.sustain) * @as(f32, @floatFromInt(into_decay)) / @as(f32, @floatFromInt(tone.decay));
    return tone.sustain;
}

/// A drum hit's length: until its loudest part is under −60 dB, then a 5 ms
/// fade (so nothing is cut off with a step).
fn drumLength(instrument: Instrument, chip: bool) usize {
    const decay: f32 = switch (instrument) {
        .kick => 0.12,
        .snare => if (chip) 0.07 else 0.1,
        .hat => 0.03,
        .open_hat => 0.14,
        else => 0.1,
    };
    return frames(decay * 6.9) + frames(0.005);
}

fn renderDrum(dry: []f32, start: usize, note: Note, chip: bool, seed: u64) void {
    var rng = synth.Rng.init(seed);
    const total = drumLength(note.instrument, chip);
    const fade = frames(0.005);
    const capacity = dry.len / 2;
    var amplitude: f32 = 1;
    var pitch_drop: f32 = 1;
    var tone_amplitude: f32 = 1;
    var phase: f32 = 0;
    var filter = synth.Filter{};
    switch (note.instrument) {
        .snare => filter.tune(if (chip) 700 else 1500, std.math.sqrt2),
        .hat, .open_hat => filter.tune(7000, std.math.sqrt2),
        else => {},
    }
    const decay = synth.decayFactor(switch (note.instrument) {
        .kick => 0.12,
        .snare => if (chip) 0.07 else 0.1,
        .hat => 0.03,
        .open_hat => 0.14,
        else => 0.1,
    });
    const drop = synth.decayFactor(0.03);
    const tone_decay = synth.decayFactor(0.05);
    const gains: [2]f32 = switch (note.instrument) {
        .kick => synth.panGains(0),
        .snare => synth.panGains(-0.1),
        else => synth.panGains(0.3),
    };
    const level: f32 = note.velocity * @as(f32, switch (note.instrument) {
        .kick => 0.6,
        .snare => if (chip) 0.3 else 0.32,
        .hat => 0.1,
        .open_hat => 0.08,
        else => 0.2,
    });
    const attack = frames(0.0015);
    var index: usize = 0;
    while (index < total) : (index += 1) {
        const frame = start + index;
        if (frame >= capacity) break;
        var sample: f32 = 0;
        switch (note.instrument) {
            .kick => {
                const hz = 46.0 + 110.0 * pitch_drop;
                sample = synth.sine(phase) * amplitude;
                phase += hz / synth.rate;
                if (phase >= 1) phase -= 1;
                pitch_drop *= drop;
            },
            .snare => {
                const noise = filter.process(rng.signed()).high;
                sample = noise * amplitude;
                if (!chip) {
                    sample += 0.5 * synth.sine(phase) * tone_amplitude;
                    phase += 185.0 / synth.rate;
                    if (phase >= 1) phase -= 1;
                    tone_amplitude *= tone_decay;
                }
            },
            .hat, .open_hat => sample = filter.process(rng.signed()).high * amplitude,
            else => {},
        }
        amplitude *= decay;
        var shape: f32 = 1;
        if (index < attack) shape = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(attack));
        if (index + fade >= total) shape *= @as(f32, @floatFromInt(total - index)) / @as(f32, @floatFromInt(fade + 1));
        const out = sample * shape * level;
        dry[frame * 2] += out * gains[0];
        dry[frame * 2 + 1] += out * gains[1];
    }
}

/// The echo: a ping-pong delay three sixteenths long, its repeats darkened.
const Echo = struct {
    delay: usize,
    feedback: f32,
    mix: f32,

    /// Frames until the echo of a sound has fallen under −80 dB.
    fn tail(self: Echo) usize {
        var level: f32 = 1;
        var repeats: usize = 1;
        while (level > 1e-4 and repeats < 400) : (repeats += 1) level *= self.feedback;
        return repeats * self.delay;
    }

    /// Add the echo of `send` into `dry` (both interleaved stereo, the same
    /// length). `scratch` holds 2 × `delay` floats.
    fn apply(self: Echo, dry: []f32, send: []const f32, scratch: []f32) void {
        const left = scratch[0..self.delay];
        const right = scratch[self.delay .. 2 * self.delay];
        @memset(left, 0);
        @memset(right, 0);
        var darken_left: f32 = 0;
        var darken_right: f32 = 0;
        var cursor: usize = 0;
        const count = dry.len / 2;
        for (0..count) |frame| {
            const wet_left = left[cursor];
            const wet_right = right[cursor];
            dry[frame * 2] += wet_left * self.mix;
            dry[frame * 2 + 1] += wet_right * self.mix;
            const input = 0.5 * (send[frame * 2] + send[frame * 2 + 1]);
            // Ping-pong: the left line feeds the right and back.
            darken_left += 0.45 * (input + self.feedback * wet_right - darken_left);
            darken_right += 0.45 * (self.feedback * wet_left - darken_right);
            left[cursor] = darken_left;
            right[cursor] = darken_right;
            cursor += 1;
            if (cursor == self.delay) cursor = 0;
        }
    }
};

fn echoOf(style: Style, step_frames: u32) Echo {
    return .{ .delay = 3 * @as(usize, step_frames), .feedback = style.delay_feedback, .mix = style.delay_mix };
}

/// The frames past its start any note of `score` may still sound.
fn longestTail(score: *const Score, voices: Voices) usize {
    var longest: usize = 0;
    for (score.notes) |note| {
        const length = switch (note.instrument) {
            .kick, .snare, .hat, .open_hat => drumLength(note.instrument, voices.style.chip_drums),
            else => toneLength(toneOf(voices, note)),
        };
        const end = @as(usize, note.step) * score.step_frames + length;
        const loop_frames = @as(usize, score.loop_steps) * score.step_frames;
        if (end > loop_frames) longest = @max(longest, end - loop_frames);
    }
    return longest;
}

/// Render the notes of `stem`, the loop repeated `passes` times end to end,
/// into a buffer of `passes` loops plus every tail, its echo added. Caller
/// frees. (`passes` 1 and a fold is the steady state; more is the reference
/// `music_tests` holds the fold to.)
pub fn renderStem(allocator: Allocator, params: Params, score: *const Score, stem: Stem, passes: u32) error{OutOfMemory}![]f32 {
    const style = styleOf(params.mood);
    const voices = Voices{ .style = style, .lead = params.lead, .tempo_step = score.step_frames, .seed = params.seed };
    const echo = echoOf(style, score.step_frames);
    const loop_frames = @as(usize, score.loop_steps) * score.step_frames;
    const tail = longestTail(score, voices) + echo.tail();
    const length = loop_frames * passes + tail;
    const dry = try allocator.alloc(f32, length * 2);
    errdefer allocator.free(dry);
    @memset(dry, 0);
    const send = try allocator.alloc(f32, length * 2);
    defer allocator.free(send);
    @memset(send, 0);
    var any_send = false;
    for (0..passes) |pass| {
        for (score.notes, 0..) |note, index| {
            if (Stem.of(note.instrument) != stem) continue;
            const start = pass * loop_frames + @as(usize, note.step) * score.step_frames;
            switch (note.instrument) {
                .kick, .snare, .hat, .open_hat => {
                    // Each hit's noise is its own, from its place in the score.
                    renderDrum(dry, start, note, style.chip_drums, @as(u64, params.seed) << 32 | index);
                },
                .pad => {
                    var tone = toneOf(voices, note);
                    any_send = any_send or tone.send > 0;
                    // Two voices a few cents apart, one each side: a chorus.
                    tone.gains = synth.panGains(-0.6);
                    renderTone(dry, send, start, tone, synth.semitones(-0.07));
                    tone.gains = synth.panGains(0.6);
                    renderTone(dry, send, start, tone, synth.semitones(0.07));
                },
                else => {
                    const tone = toneOf(voices, note);
                    any_send = any_send or tone.send > 0;
                    renderTone(dry, send, start, tone, 1);
                },
            }
        }
    }
    if (any_send) {
        const scratch = try allocator.alloc(f32, echo.delay * 2);
        defer allocator.free(scratch);
        echo.apply(dry, send, scratch);
    }
    return dry;
}

/// Fold everything past `loop_frames` back onto the start (modulo the loop),
/// in place, and give back the first `loop_frames`.
pub fn fold(buffer: []f32, loop_frames: usize) []f32 {
    const total = buffer.len / 2;
    var frame = loop_frames;
    while (frame < total) : (frame += 1) {
        const into = frame % loop_frames;
        buffer[into * 2] += buffer[frame * 2];
        buffer[into * 2 + 1] += buffer[frame * 2 + 1];
    }
    return buffer[0 .. loop_frames * 2];
}

/// How much of a stem is heard at `frame` of an intro `length` frames long:
/// pads and bass swell from silence; the drums come in for the fill (the
/// last beat); the melody's echoes in the last 60 ms. All reach 1 at the end.
fn introFade(stem: Stem, frame: usize, length: usize, step_frames: u32) f32 {
    const position = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(length));
    switch (stem) {
        .pads => return position,
        .bass => return position * position,
        .drums, .melody => {
            const ramp: usize = if (stem == .drums) frames(0.01) else frames(0.06);
            const enter: usize = if (stem == .drums) length -| 4 * @as(usize, step_frames) else length -| ramp;
            if (frame + ramp < enter) return 0;
            if (frame >= enter) return 1;
            return 1.0 - @as(f32, @floatFromInt(enter - frame)) / @as(f32, @floatFromInt(ramp));
        },
    }
}

/// **Make the track** `params` describe (they must pass `validate`). Caller
/// frees with `Track.deinit`.
pub fn render(allocator: Allocator, params: Params) error{OutOfMemory}!Track {
    var score = try compose(allocator, params);
    defer score.deinit(allocator);
    const loop_frames = @as(usize, score.loop_steps) * score.step_frames;
    const intro_frames = @as(usize, params.intro_bars) * steps_per_bar * score.step_frames;
    const total = intro_frames + loop_frames;
    const samples = try allocator.alloc(f32, total * 2);
    errdefer allocator.free(samples);
    @memset(samples, 0);

    const body = samples[intro_frames * 2 ..];
    const intro = samples[0 .. intro_frames * 2];
    inline for (.{ Stem.melody, Stem.bass, Stem.pads, Stem.drums }) |stem| {
        const rendered = try renderStem(allocator, params, &score, stem, 1);
        defer allocator.free(rendered);
        const steady = fold(rendered, loop_frames);
        for (body, steady) |*out, sample| out.* += sample;
        // The intro: the loop's own last bars, this stem faded in.
        for (0..intro_frames) |frame| {
            const source = (loop_frames - (intro_frames % loop_frames) + frame) % loop_frames;
            const weight = introFade(stem, frame, intro_frames, score.step_frames);
            intro[frame * 2] += steady[source * 2] * weight;
            intro[frame * 2 + 1] += steady[source * 2 + 1] * weight;
        }
    }

    var loudest: f32 = 0;
    for (samples) |sample| loudest = @max(loudest, @abs(sample));
    const gain = if (loudest > 0) params.volume * full_scale / loudest else 1;
    for (samples) |*sample| sample.* *= gain;
    return .{
        .samples = samples,
        .frames = total,
        .loop_start = intro_frames,
        .step_frames = score.step_frames,
        .tempo = exactTempo(score.step_frames),
        .gain = gain,
    };
}

test {
    _ = @import("music_tests.zig");
}
