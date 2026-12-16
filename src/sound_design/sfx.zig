//! **Sound effects from parameters** (docs/AUDIO.md → "Making sounds and
//! music"): an sfxr-style generator — one oscillator whose pitch slides,
//! jumps (an arpeggio) and wobbles (vibrato), shaped by an envelope, a
//! resonant low-pass, a high-pass and a flanger — with presets for the sounds
//! games need. Every parameter is in a unit a person reads: Hz, seconds,
//! octaves a second, semitones.
//!
//! **Deterministic**: the same `Params` make the same samples, bit for bit,
//! on every machine (`synth.zig` uses no libm). A preset plus a seed makes the
//! same `Params` too, so `make_sound {preset: "jump", seed: 3}` is a name for
//! one sound, and its recipe (`recipe.zig`) makes it again.
//!
//! Core tier and pure: the only allocation is the returned samples.
const std = @import("std");
const synth = @import("synth.zig");

pub const Wave = synth.Wave;

/// The longest sound a recipe may describe, in seconds.
pub const max_seconds: f32 = 10;

/// The most notes an arpeggio holds.
pub const max_arpeggio: usize = 8;

/// The loudest sample a made sound reaches: a sound whose parameters would
/// clip is scaled down to it whole (one gain, never a limiter).
pub const ceiling: f32 = 0.98;

/// Everything a sound is made from. The defaults are a short, plain beep.
pub const Params = struct {
    /// The oscillator's waveform.
    wave: Wave = .square,
    /// The starting pitch, Hz.
    frequency: f32 = 440,
    /// The pitch slide, octaves a second: positive rises, negative falls.
    slide: f32 = 0,
    /// How the slide itself changes, octaves a second per second.
    slide_change: f32 = 0,
    /// The sound ends when its pitch falls below this, Hz; 0 never.
    min_frequency: f32 = 0,
    /// Vibrato depth, semitones either way; 0 none.
    vibrato_depth: f32 = 0,
    /// Vibrato speed, Hz.
    vibrato_rate: f32 = 6,
    /// The arpeggio: semitones above the pitch, one after another every
    /// `arpeggio_step` seconds, the last held. `[0, 7]` jumps a fifth.
    arpeggio: [max_arpeggio]f32 = @splat(0),
    /// How many of `arpeggio` are used; 0 none.
    arpeggio_len: u8 = 0,
    /// Seconds each arpeggio note lasts.
    arpeggio_step: f32 = 0.1,
    /// The square's high fraction: 0.5 an even square, 0.125 a thin pulse.
    duty: f32 = 0.5,
    /// How the duty changes, per second.
    duty_sweep: f32 = 0,
    /// Every `repeat` seconds the pitch, slide, arpeggio and duty start over
    /// (a power-up's rising stairs); 0 never.
    repeat: f32 = 0,
    /// Seconds the sound fades in.
    attack: f32 = 0,
    /// Seconds it holds.
    sustain: f32 = 0.1,
    /// How much louder the hold starts, 0..1 (a punch on the attack).
    punch: f32 = 0,
    /// Seconds it fades out.
    decay: f32 = 0.2,
    /// The flanger's delay, milliseconds; 0 none.
    phaser_offset: f32 = 0,
    /// How the flanger's delay moves, milliseconds a second.
    phaser_sweep: f32 = 0,
    /// The low-pass cutoff, Hz; 0 none.
    lowpass: f32 = 0,
    /// How the low-pass cutoff moves, octaves a second.
    lowpass_sweep: f32 = 0,
    /// The low-pass resonance, 0..1: a peak at the cutoff.
    resonance: f32 = 0,
    /// The high-pass cutoff, Hz; 0 none.
    highpass: f32 = 0,
    /// How the high-pass cutoff moves, octaves a second.
    highpass_sweep: f32 = 0,
    /// The output level, above 0 up to 1.
    volume: f32 = 0.5,
    /// Seeds the noise (and, with a preset, the variation it was made from).
    seed: u32 = 0,

    /// The arpeggio's notes in use.
    pub fn arpeggioNotes(self: *const Params) []const f32 {
        return self.arpeggio[0..@min(self.arpeggio_len, max_arpeggio)];
    }

    /// Set the arpeggio from a list (at most `max_arpeggio`).
    pub fn setArpeggio(self: *Params, notes: []const f32) void {
        const count = @min(notes.len, max_arpeggio);
        self.arpeggio = @splat(0);
        @memcpy(self.arpeggio[0..count], notes[0..count]);
        self.arpeggio_len = @intCast(count);
    }

    /// Seconds from the attack to the end of the decay.
    pub fn seconds(self: *const Params) f32 {
        return self.attack + self.sustain + self.decay;
    }

    /// Why these parameters cannot make a sound, in a sentence a person can
    /// act on (`diag`); `error.InvalidField` then.
    pub fn validate(self: *const Params, diag: *Diag) error{InvalidField}!void {
        const Range = struct { name: []const u8, value: f32, low: f32, high: f32, unit: []const u8 };
        const ranges = [_]Range{
            .{ .name = "frequency", .value = self.frequency, .low = 20, .high = 20000, .unit = " Hz" },
            .{ .name = "slide", .value = self.slide, .low = -40, .high = 40, .unit = " octaves a second" },
            .{ .name = "slide_change", .value = self.slide_change, .low = -200, .high = 200, .unit = "" },
            .{ .name = "min_frequency", .value = self.min_frequency, .low = 0, .high = 20000, .unit = " Hz" },
            .{ .name = "vibrato_depth", .value = self.vibrato_depth, .low = 0, .high = 24, .unit = " semitones" },
            .{ .name = "vibrato_rate", .value = self.vibrato_rate, .low = 0, .high = 100, .unit = " Hz" },
            .{ .name = "arpeggio_step", .value = self.arpeggio_step, .low = 0, .high = 2, .unit = " s" },
            .{ .name = "duty", .value = self.duty, .low = 0, .high = 1, .unit = "" },
            .{ .name = "duty_sweep", .value = self.duty_sweep, .low = -10, .high = 10, .unit = "" },
            .{ .name = "repeat", .value = self.repeat, .low = 0, .high = 5, .unit = " s" },
            .{ .name = "attack", .value = self.attack, .low = 0, .high = 5, .unit = " s" },
            .{ .name = "sustain", .value = self.sustain, .low = 0, .high = 5, .unit = " s" },
            .{ .name = "punch", .value = self.punch, .low = 0, .high = 1, .unit = "" },
            .{ .name = "decay", .value = self.decay, .low = 0, .high = 5, .unit = " s" },
            .{ .name = "phaser_offset", .value = self.phaser_offset, .low = 0, .high = 20, .unit = " ms" },
            .{ .name = "phaser_sweep", .value = self.phaser_sweep, .low = -100, .high = 100, .unit = " ms a second" },
            .{ .name = "lowpass", .value = self.lowpass, .low = 0, .high = 20000, .unit = " Hz" },
            .{ .name = "lowpass_sweep", .value = self.lowpass_sweep, .low = -20, .high = 20, .unit = " octaves a second" },
            .{ .name = "resonance", .value = self.resonance, .low = 0, .high = 1, .unit = "" },
            .{ .name = "highpass", .value = self.highpass, .low = 0, .high = 20000, .unit = " Hz" },
            .{ .name = "highpass_sweep", .value = self.highpass_sweep, .low = -20, .high = 20, .unit = " octaves a second" },
            .{ .name = "volume", .value = self.volume, .low = 0, .high = 1, .unit = "" },
        };
        for (ranges) |range| {
            if (!std.math.isFinite(range.value)) {
                diag.set("{s} must be a number", .{range.name});
                return error.InvalidField;
            }
            if (range.value < range.low or range.value > range.high) {
                diag.set("{s}: {d}{s} is outside {d} to {d}", .{ range.name, range.value, range.unit, range.low, range.high });
                return error.InvalidField;
            }
        }
        if (!(self.volume > 0)) {
            diag.set("volume must be above 0 (0 makes silence)", .{});
            return error.InvalidField;
        }
        if (self.lowpass != 0 and self.lowpass < 20) {
            diag.set("lowpass: {d} Hz is below 20 (0 turns the filter off)", .{self.lowpass});
            return error.InvalidField;
        }
        if (self.highpass != 0 and self.highpass < 20) {
            diag.set("highpass: {d} Hz is below 20 (0 turns the filter off)", .{self.highpass});
            return error.InvalidField;
        }
        if (self.arpeggio_len > max_arpeggio) {
            diag.set("arpeggio holds at most {d} notes", .{max_arpeggio});
            return error.InvalidField;
        }
        for (self.arpeggioNotes()) |note| {
            if (!std.math.isFinite(note) or note < -48 or note > 48) {
                diag.set("arpeggio: {d} semitones is outside -48 to 48", .{note});
                return error.InvalidField;
            }
        }
        const total = self.seconds();
        if (total < 0.01) {
            diag.set("attack + sustain + decay is {d} s: a sound needs at least 0.01 s", .{total});
            return error.InvalidField;
        }
        if (total > max_seconds) {
            diag.set("attack + sustain + decay is {d} s: at most {d} s", .{ total, max_seconds });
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

/// The sounds games need. A preset is a starting point: a seed varies it
/// within its character, and any parameter can be set over it.
pub const Preset = enum {
    jump,
    coin,
    pickup,
    powerup,
    hit,
    hurt,
    explosion,
    laser,
    shoot,
    blip,
    select,
    land,
    step,
    spring,
    portal,
    magic,
    win,
    lose,

    /// What the preset sounds like, for the tool's description and the sheet.
    pub fn description(self: Preset) []const u8 {
        return switch (self) {
            .jump => "a rising square hop",
            .coin => "a bright two-note chime",
            .pickup => "a soft rising major arpeggio",
            .powerup => "a long climbing sweep",
            .hit => "a short falling crack",
            .hurt => "a growling falling yelp",
            .explosion => "a long low rumble of noise",
            .laser => "a fast falling zap",
            .shoot => "a short burst of noise",
            .blip => "the shortest beep, for menus",
            .select => "a confirming two-note beep",
            .land => "a low thump",
            .step => "a soft tick of noise",
            .spring => "a wobbling boing",
            .portal => "a slow shimmering whoosh",
            .magic => "a sparkling arpeggio",
            .win => "a rising major fanfare",
            .lose => "a falling minor sigh",
        };
    }
};

/// The comma-separated preset names (for diagnostics and the tool schema).
pub const preset_list = blk: {
    var text: []const u8 = "";
    for (@typeInfo(Preset).@"enum".field_names, 0..) |name, index| {
        if (index > 0) text = text ++ ", ";
        text = text ++ name;
    }
    break :blk text;
};

/// A preset's variation: seed 0 is the preset's own middle, every other seed
/// a random point within its ranges.
const Variation = struct {
    rng: synth.Rng,
    canonical: bool,

    fn init(seed: u32) Variation {
        return .{ .rng = synth.Rng.init(@as(u64, seed) *% 0x9E3779B97F4A7C15 +% 17), .canonical = seed == 0 };
    }

    /// A value in [low, high]: the middle for seed 0.
    fn pick(self: *Variation, low: f32, high: f32) f32 {
        if (self.canonical) return (low + high) * 0.5;
        return self.rng.between(low, high);
    }

    /// One of `options`: the first for seed 0.
    fn choose(self: *Variation, comptime T: type, options: []const T) T {
        if (self.canonical) return options[0];
        return options[self.rng.below(@intCast(options.len))];
    }

    /// True `probability` of the time; false for seed 0.
    fn sometimes(self: *Variation, probability: f32) bool {
        if (self.canonical) return false;
        return self.rng.chance(probability);
    }
};

/// The parameters of `preset`'s variation `seed`.
pub fn preset(which: Preset, seed: u32) Params {
    var vary = Variation.init(seed);
    var params = Params{ .seed = seed };
    switch (which) {
        .jump => {
            params.wave = vary.choose(Wave, &.{ .square, .square, .triangle });
            params.duty = vary.pick(0.3, 0.5);
            params.frequency = vary.pick(280, 460);
            params.slide = vary.pick(1.4, 2.8);
            params.sustain = vary.pick(0.06, 0.12);
            params.decay = vary.pick(0.12, 0.22);
            params.punch = vary.pick(0.0, 0.2);
            if (vary.sometimes(0.5)) params.lowpass = vary.pick(3000, 8000);
            params.highpass = 60;
            params.volume = 0.45;
        },
        .coin => {
            params.wave = vary.choose(Wave, &.{ .square, .saw, .square });
            params.frequency = vary.pick(900, 1400);
            params.sustain = vary.pick(0.04, 0.09);
            params.decay = vary.pick(0.18, 0.34);
            params.punch = vary.pick(0.3, 0.6);
            params.setArpeggio(&.{ 0, vary.choose(f32, &.{ 5, 7, 4 }) });
            params.arpeggio_step = vary.pick(0.05, 0.09);
            params.volume = 0.36;
        },
        .pickup => {
            params.wave = vary.choose(Wave, &.{ .triangle, .sine });
            params.frequency = vary.pick(600, 900);
            params.slide = vary.pick(0.3, 0.8);
            params.setArpeggio(&.{ 0, 4, 7 });
            params.arpeggio_step = vary.pick(0.04, 0.06);
            params.sustain = vary.pick(0.1, 0.16);
            params.decay = vary.pick(0.15, 0.28);
            params.punch = vary.pick(0.2, 0.4);
            params.volume = 0.55;
        },
        .powerup => {
            params.wave = vary.choose(Wave, &.{ .square, .saw, .square });
            params.duty = vary.pick(0.25, 0.5);
            params.frequency = vary.pick(260, 380);
            params.slide = vary.pick(0.8, 1.6);
            params.setArpeggio(&.{ 0, 4, 7, 12 });
            params.arpeggio_step = vary.pick(0.09, 0.13);
            if (vary.sometimes(0.4)) {
                params.repeat = vary.pick(0.1, 0.16);
                params.arpeggio_len = 0;
            }
            params.vibrato_depth = vary.pick(0.0, 0.4);
            params.vibrato_rate = 8;
            params.sustain = vary.pick(0.4, 0.55);
            params.decay = vary.pick(0.2, 0.35);
            params.volume = 0.38;
        },
        .hit => {
            params.wave = vary.choose(Wave, &.{ .saw, .noise, .square });
            params.frequency = vary.pick(300, 600);
            params.slide = vary.pick(-7, -4);
            params.sustain = vary.pick(0.015, 0.04);
            params.decay = vary.pick(0.08, 0.16);
            params.punch = vary.pick(0.2, 0.5);
            params.highpass = vary.pick(80, 260);
            params.volume = 0.3;
        },
        .hurt => {
            params.wave = vary.choose(Wave, &.{ .square, .saw });
            params.duty = vary.pick(0.4, 0.5);
            params.frequency = vary.pick(420, 680);
            params.slide = vary.pick(-4.5, -2.5);
            params.vibrato_depth = vary.pick(1.0, 2.5);
            params.vibrato_rate = vary.pick(22, 38);
            params.sustain = vary.pick(0.05, 0.1);
            params.decay = vary.pick(0.12, 0.22);
            params.lowpass = vary.pick(2500, 5000);
            params.volume = 0.5;
        },
        .explosion => {
            params.wave = .noise;
            params.frequency = vary.pick(70, 170);
            params.slide = vary.pick(-1.4, -0.4);
            params.punch = vary.pick(0.4, 0.7);
            params.sustain = vary.pick(0.12, 0.28);
            params.decay = vary.pick(0.5, 0.9);
            params.lowpass = vary.pick(1400, 3200);
            params.lowpass_sweep = vary.pick(-2.0, -0.8);
            if (vary.sometimes(0.5)) {
                params.phaser_offset = vary.pick(1, 6);
                params.phaser_sweep = vary.pick(-10, 10);
            }
            params.volume = 0.25;
        },
        .laser => {
            params.wave = vary.choose(Wave, &.{ .square, .saw, .sine });
            params.duty = vary.pick(0.2, 0.5);
            params.duty_sweep = vary.pick(-0.6, 0.6);
            params.frequency = vary.pick(1100, 1800);
            params.slide = vary.pick(-10, -6);
            params.sustain = vary.pick(0.04, 0.08);
            params.decay = vary.pick(0.07, 0.15);
            params.min_frequency = vary.pick(140, 260);
            params.highpass = vary.pick(100, 260);
            params.volume = 0.38;
        },
        .shoot => {
            params.wave = .noise;
            params.frequency = vary.pick(900, 1500);
            params.slide = vary.pick(-5, -3);
            params.sustain = vary.pick(0.02, 0.05);
            params.decay = vary.pick(0.08, 0.14);
            params.punch = vary.pick(0.3, 0.5);
            params.highpass = vary.pick(400, 900);
            params.volume = 0.4;
        },
        .blip => {
            params.wave = vary.choose(Wave, &.{ .square, .sine, .triangle });
            params.frequency = vary.pick(700, 1100);
            params.sustain = vary.pick(0.02, 0.04);
            params.decay = vary.pick(0.03, 0.06);
            params.highpass = 100;
            params.volume = 0.34;
        },
        .select => {
            params.wave = vary.choose(Wave, &.{ .square, .sine });
            params.frequency = vary.pick(500, 800);
            params.setArpeggio(&.{ 0, vary.choose(f32, &.{ 7, 12, 5 }) });
            params.arpeggio_step = vary.pick(0.035, 0.05);
            params.sustain = vary.pick(0.05, 0.08);
            params.decay = vary.pick(0.05, 0.1);
            params.highpass = 100;
            params.volume = 0.34;
        },
        .land => {
            params.wave = vary.choose(Wave, &.{ .sine, .triangle });
            params.frequency = vary.pick(120, 180);
            params.slide = vary.pick(-4, -2);
            params.sustain = vary.pick(0.01, 0.03);
            params.decay = vary.pick(0.1, 0.18);
            params.punch = vary.pick(0.5, 0.8);
            params.lowpass = vary.pick(600, 1200);
            params.volume = 0.42;
        },
        .step => {
            params.wave = .noise;
            params.frequency = vary.pick(300, 600);
            params.sustain = vary.pick(0.005, 0.015);
            params.decay = vary.pick(0.03, 0.06);
            params.lowpass = vary.pick(1500, 3000);
            params.highpass = vary.pick(100, 250);
            params.volume = 0.5;
        },
        .spring => {
            params.wave = vary.choose(Wave, &.{ .square, .triangle });
            params.duty = 0.4;
            params.frequency = vary.pick(180, 260);
            params.slide = vary.pick(1.5, 2.5);
            params.vibrato_depth = vary.pick(1, 2);
            params.vibrato_rate = vary.pick(10, 14);
            params.sustain = vary.pick(0.08, 0.15);
            params.decay = vary.pick(0.3, 0.5);
            params.volume = 0.45;
        },
        .portal => {
            params.wave = vary.choose(Wave, &.{ .triangle, .sine, .saw });
            params.frequency = vary.pick(300, 480);
            params.slide = vary.pick(0.4, 0.9);
            params.vibrato_depth = vary.pick(0.3, 0.8);
            params.vibrato_rate = vary.pick(5, 7);
            params.phaser_offset = vary.pick(2, 6);
            params.phaser_sweep = vary.pick(5, 15);
            params.attack = vary.pick(0.08, 0.15);
            params.sustain = vary.pick(0.35, 0.55);
            params.decay = vary.pick(0.4, 0.7);
            params.lowpass = vary.pick(3000, 6000);
            params.volume = 0.45;
        },
        .magic => {
            params.wave = vary.choose(Wave, &.{ .sine, .square, .triangle });
            params.duty = 0.25;
            params.frequency = vary.pick(800, 1200);
            params.setArpeggio(&.{ 0, 7, 12, 19 });
            params.arpeggio_step = vary.pick(0.05, 0.08);
            params.vibrato_depth = vary.pick(0.2, 0.5);
            params.vibrato_rate = 8;
            params.phaser_offset = vary.pick(1, 3);
            params.phaser_sweep = vary.pick(3, 8);
            params.sustain = vary.pick(0.15, 0.3);
            params.decay = vary.pick(0.3, 0.5);
            params.volume = 0.36;
        },
        .win => {
            params.wave = vary.choose(Wave, &.{ .square, .triangle, .saw });
            params.duty = vary.pick(0.25, 0.5);
            params.frequency = synth.noteHz(72 + @as(i32, @intFromFloat(@round(vary.pick(-3, 3)))));
            params.setArpeggio(&.{ 0, 4, 7, 12 });
            params.arpeggio_step = vary.pick(0.11, 0.14);
            params.vibrato_depth = 0.15;
            params.vibrato_rate = 6;
            params.sustain = vary.pick(0.45, 0.6);
            params.decay = vary.pick(0.35, 0.5);
            params.punch = vary.pick(0.1, 0.2);
            params.lowpass = 6000;
            params.volume = 0.4;
        },
        .lose => {
            params.wave = vary.choose(Wave, &.{ .saw, .square, .triangle });
            params.frequency = synth.noteHz(67 + @as(i32, @intFromFloat(@round(vary.pick(-2, 2)))));
            params.setArpeggio(&.{ 0, -3, -6, -10 });
            params.arpeggio_step = vary.pick(0.16, 0.2);
            params.slide = -0.3;
            params.vibrato_depth = 0.3;
            params.vibrato_rate = 5;
            params.sustain = vary.pick(0.6, 0.8);
            params.decay = vary.pick(0.3, 0.5);
            params.lowpass = vary.pick(2500, 4000);
            params.volume = 0.45;
        },
    }
    return params;
}

/// A made sound: mono samples at `synth.sample_rate`.
pub const Sound = struct {
    samples: []f32,
    /// The gain the sound was scaled by so its peak stays under `ceiling`; 1
    /// when it never reached it.
    gain: f32 = 1,
    /// True when the pitch fell below `min_frequency` and ended the sound
    /// before its envelope did.
    cut: bool = false,

    /// Free the samples.
    pub fn deinit(self: *Sound, allocator: std.mem.Allocator) void {
        allocator.free(self.samples);
        self.* = undefined;
    }
};

/// Samples of a fade-in every sound starts with (1.5 ms) and of the fade-out
/// it ends with (5 ms): a sound never starts or stops on a click.
const fade_in_frames: usize = 66;
const fade_out_frames: usize = 220;

/// **Make the sound** `params` describe. `params` must pass `validate`
/// (out-of-range values are clamped rather than trusted). Caller frees with
/// `Sound.deinit`.
pub fn render(allocator: std.mem.Allocator, params: Params) error{OutOfMemory}!Sound {
    const total_seconds = std.math.clamp(params.seconds(), 0.01, max_seconds);
    const frame_count: usize = @intFromFloat(@ceil(total_seconds * synth.rate));
    const samples = try allocator.alloc(f32, frame_count);
    errdefer allocator.free(samples);

    var rng = synth.Rng.init(@as(u64, params.seed) +% 0xA5A5);
    var oscillator = synth.Oscillator{};
    var lowpass = synth.Filter{};
    var highpass = synth.Filter{};
    var flanger: [1024]f32 = @splat(0);

    const step = 1.0 / synth.rate;
    const attack_end = params.attack;
    const sustain_end = params.attack + params.sustain;
    const arpeggio = params.arpeggioNotes();

    // The pitch's own state: what a `repeat` starts over.
    var octaves: f32 = 0;
    var slide = params.slide;
    var arpeggio_index: usize = 0;
    var arpeggio_time: f32 = 0;
    var since_repeat: f32 = 0;
    var vibrato_phase: f32 = 0;
    var written: usize = frame_count;
    var cut = false;

    for (samples, 0..) |*out, index| {
        const time = @as(f32, @floatFromInt(index)) * step;
        if (params.repeat > 0 and since_repeat >= params.repeat) {
            octaves = 0;
            slide = params.slide;
            arpeggio_index = 0;
            arpeggio_time = 0;
            since_repeat = 0;
        }

        // ─── Pitch ───────────────────────────────────────────────────────
        slide += params.slide_change * step;
        octaves += slide * step;
        if (arpeggio.len > 1 and params.arpeggio_step > 0) {
            arpeggio_time += step;
            while (arpeggio_time >= params.arpeggio_step and arpeggio_index + 1 < arpeggio.len) {
                arpeggio_time -= params.arpeggio_step;
                arpeggio_index += 1;
            }
        }
        var semitone_offset: f32 = if (arpeggio.len > 0) arpeggio[arpeggio_index] else 0;
        if (params.vibrato_depth > 0) {
            semitone_offset += params.vibrato_depth * synth.sine(vibrato_phase);
            vibrato_phase += params.vibrato_rate * step;
            if (vibrato_phase >= 1) vibrato_phase -= 1;
        }
        var frequency = params.frequency * synth.pow2(octaves + semitone_offset / 12.0);
        if (params.min_frequency > 0 and frequency < params.min_frequency) {
            written = index;
            cut = true;
            break;
        }
        frequency = std.math.clamp(frequency, 10.0, 20000.0);
        const duty = std.math.clamp(params.duty + params.duty_sweep * since_repeat, 0.02, 0.98);
        since_repeat += step;

        var sample = oscillator.next(params.wave, frequency * step, duty, &rng);

        // ─── Filters ─────────────────────────────────────────────────────
        if (params.lowpass > 0) {
            lowpass.tune(params.lowpass * synth.pow2(params.lowpass_sweep * time), 2.0 - 1.9 * params.resonance);
            sample = lowpass.process(sample).low;
        }
        if (params.highpass > 0) {
            highpass.tune(params.highpass * synth.pow2(params.highpass_sweep * time), std.math.sqrt2);
            sample = highpass.process(sample).high;
        }
        if (params.phaser_offset > 0 or params.phaser_sweep != 0) {
            flanger[index & 1023] = sample;
            const delay = std.math.clamp((params.phaser_offset + params.phaser_sweep * time) * synth.rate / 1000.0, 0.0, 1022.0);
            const whole: usize = @intFromFloat(@floor(delay));
            const fraction = delay - @floor(delay);
            const newer = flanger[(index + 1024 - whole) & 1023];
            const older = flanger[(index + 1024 - whole - 1) & 1023];
            sample += newer + (older - newer) * fraction;
        }

        // ─── Envelope ────────────────────────────────────────────────────
        const envelope: f32 = if (time < attack_end)
            time / attack_end
        else if (time < sustain_end)
            1.0 + 2.0 * params.punch * (1.0 - (time - attack_end) / @max(params.sustain, step))
        else
            @max(0.0, 1.0 - (time - sustain_end) / @max(params.decay, step));

        out.* = sample * envelope * params.volume;
    }

    // A clean start and end: the fades, then nothing past a cut.
    const kept = samples[0..written];
    for (kept[0..@min(fade_in_frames, kept.len)], 0..) |*sample, index| {
        sample.* *= @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(fade_in_frames));
    }
    const fade_out = @min(fade_out_frames, kept.len);
    for (kept[kept.len - fade_out ..], 0..) |*sample, index| {
        sample.* *= @as(f32, @floatFromInt(fade_out - index)) / @as(f32, @floatFromInt(fade_out + 1));
    }

    var sound = Sound{ .samples = samples, .cut = cut };
    if (written < frame_count) {
        sound.samples = try allocator.realloc(samples, @max(written, 1));
        if (written == 0) sound.samples[0] = 0;
    }
    var loudest: f32 = 0;
    for (sound.samples) |sample| loudest = @max(loudest, @abs(sample));
    if (loudest > ceiling) {
        sound.gain = ceiling / loudest;
        for (sound.samples) |*sample| sample.* *= sound.gain;
    }
    return sound;
}

test {
    _ = @import("sfx_tests.zig");
}
