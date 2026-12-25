//! The ops contract's types for effects (docs/EFFECTS.md): what effects a
//! project has (`effects`), making one from a sentence, from another or from
//! its own text (`make_effect`), looking at one as a strip of pictures
//! (`effect_strip`) and turning simulated smoke or fire into a sheet of frames
//! (`bake_effect`).
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const freeArena = api.freeArena;

/// `effects`: every effect there is, or the one called `name` with its file.
pub const EffectsRequest = struct {
    name: []const u8 = "",
    /// Say what is wrong as well (`findings`).
    check: bool = false,
};

/// One effect.
pub const EffectRow = struct {
    name: []const u8,
    about: []const u8 = "",
    /// Its file in the project; "" when it is one every project has.
    file: []const u8 = "",
    /// Seconds it is seen: until nothing of it moves any more, with all that
    /// its particles play. Of one that goes on, the length of one turn.
    seconds: f32 = 0,
    loops: bool = false,
    /// The most particles it has alive at once.
    particles: u32 = 0,
    /// The settings a game sets, with what they are by themselves:
    /// `color=#ff8800 strength=1`.
    settings: []const u8 = "",
    /// Why it cannot be played.
    problem: []const u8 = "",
};

/// What `effects` found. Free with `deinit`.
pub const EffectsReport = struct {
    arena: *std.heap.ArenaAllocator,
    refused: []const u8 = "",
    rows: []const EffectRow = &.{},
    /// The file of the one asked for.
    text: []const u8 = "",
    /// What `zigame check` says of the files under `effects/`, or of the one
    /// asked for.
    findings: []const api.Diagnostic = &.{},

    pub fn deinit(self: EffectsReport) void {
        freeArena(self.arena);
    }
};

/// `make_effect`: a new file under `effects/`.
pub const MakeEffectRequest = struct {
    /// What it is called: `boss_slam`, `traps/spikes`; "" is taken from the
    /// words.
    name: []const u8 = "",
    /// One sentence on what it looks like: "a small blue fire with no smoke".
    words: []const u8 = "",
    /// The effect it starts from; "" is the ready one nearest to the words.
    like: []const u8 = "",
    /// Settings that become its own: `size=2 color=#3388ff`.
    settings: []const u8 = "",
    /// The whole file, in place of `like`.
    json: []const u8 = "",
    /// Write over a file that is there.
    replace: bool = false,
    /// Draw a strip of it as well, when there is something to draw with.
    strip: bool = true,
    checkpoint: bool = true,
};

/// What `make_effect` wrote. Free with `deinit`.
pub const MadeEffect = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why nothing was made ("" when it ran).
    refused: []const u8 = "",
    name: []const u8 = "",
    path: []const u8 = "",
    /// What it started from; "" when the whole text was given.
    like: []const u8 = "",
    /// What the words and settings changed, one short sentence each.
    changes: []const []const u8 = &.{},
    /// Words nothing was made of.
    unused: []const u8 = "",
    replaced: bool = false,
    /// It is called like a ready effect, and the project had none of that
    /// name: wherever it plays that one it plays this file now.
    instead_of_ready: bool = false,
    commit: []const u8 = "",
    /// The strip of it; "" without one.
    strip: []const u8 = "",
    /// What `zigame check` says of the file, then what stands out in the strip.
    notes: []const []const u8 = &.{},

    pub fn deinit(self: MadeEffect) void {
        freeArena(self.arena);
    }
};

/// `effect_strip`: pictures of one effect, from its start to its end.
pub const EffectStripRequest = struct {
    name: []const u8,
    /// `size=2 color=#3388ff`.
    settings: []const u8 = "",
    /// How many pictures (1 to 24), and over how many seconds; 0 is the whole
    /// of it, a loop's first turn.
    frames: u32 = 8,
    seconds: f32 = 0,
    /// Of one picture.
    width: u32 = 400,
    height: u32 = 300,
    /// `day`, `dusk`, `night`, or `auto`: dusk for what shines, else day.
    light: []const u8 = "auto",
    /// `auto`, `still`, `swing` (a blade) or `fly` (something thrown).
    motion: []const u8 = "auto",
    /// Metres above the floor; null is chosen from what it is.
    lift: ?f32 = null,
    seed: u32 = 1,
    /// Drawn the simple way, as a browser does (docs/EFFECTS.md -> "In a
    /// browser").
    simple: bool = false,
    /// A PNG under `.zigame/`; "" is `.zigame/captures/effects/<name>.png`,
    /// or `<name>-simple.png`.
    out: []const u8 = "",
};

/// One picture's numbers.
pub const EffectStripFrame = struct {
    seconds: f32,
    /// The share of the picture it covers, how much it changes it there, and
    /// how much of it is plain white.
    covered: f32,
    strong: f32,
    blown: f32,
};

/// What `effect_strip` drew. Free with `deinit`.
pub const EffectStrip = struct {
    arena: *std.heap.ArenaAllocator,
    refused: []const u8 = "",
    path: []const u8 = "",
    width: u32 = 0,
    height: u32 = 0,
    frames: []const EffectStripFrame = &.{},
    notes: []const []const u8 = &.{},

    pub fn deinit(self: EffectStrip) void {
        freeArena(self.arena);
    }
};

/// `bake_effect`: a fluid of an effect as a sheet of frames.
pub const BakeEffectRequest = struct {
    /// The effect, and which of its `fluids`; "" is the only one.
    name: []const u8,
    fluid: []const u8 = "",
    /// Frames across and down, and pixels of one.
    columns: u32 = 8,
    rows: u32 = 8,
    side: u32 = 128,
    /// Seconds into it the first frame is, and seconds to the last; 0 is to
    /// its end.
    from: f32 = 0,
    seconds: f32 = 0,
    /// Where it goes; "" is `assets/effects/<name>-<fluid>.six.jpg`.
    out: []const u8 = "",
    checkpoint: bool = true,
};

/// What `bake_effect` wrote. Free with `deinit`.
pub const BakedEffect = struct {
    arena: *std.heap.ArenaAllocator,
    refused: []const u8 = "",
    path: []const u8 = "",
    bytes: u64 = 0,
    /// An emitter that plays it, to put in a file.
    emitter: []const u8 = "",
    notes: []const []const u8 = &.{},

    pub fn deinit(self: BakedEffect) void {
        freeArena(self.arena);
    }
};
