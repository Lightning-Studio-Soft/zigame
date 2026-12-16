//! Fuzz target: a sound/music recipe sidecar (`*.recipe.json`,
//! `sound_design/recipe.zig`) — a project file read by `zigame check` and
//! `make_sound`/`make_music`. What loads is written back, parsed again and
//! written again: the bytes must not move.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const recipe_mod = @import("../../sound_design/recipe.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// A sound/music generator recipe (`sound_design/recipe.zig`).
pub const target = Target{
    .name = "sound_recipe",
    .format = .json,
    .run = runSoundRecipe,
    .dictionary = &.{
        "generator",     "sound",          "music",         "version",
        "preset",        "seed",           "params",        "made",
        "bytes",         "sha256",         "loop_start",    "wave",
        "square",        "saw",            "triangle",      "sine",
        "noise",         "jump",           "coin",          "hit",
        "laser",         "explosion",      "powerup",       "blip",
        "frequency",     "slide",          "slide_change",  "min_frequency",
        "vibrato_depth", "vibrato_rate",   "arpeggio",      "arpeggio_step",
        "duty",          "duty_sweep",     "repeat",        "attack",
        "sustain",       "punch",          "decay",         "phaser_offset",
        "phaser_sweep",  "lowpass",        "lowpass_sweep", "resonance",
        "highpass",      "highpass_sweep", "volume",        "mood",
        "calm",          "upbeat",         "tense",         "heroic",
        "chiptune",      "ambient",        "playful",       "mysterious",
        "key",           "tempo",          "bars",          "intro_bars",
        "melody",        "bass",           "pads",          "drums",
        "lead",
    },
};

fn runSoundRecipe(allocator: Allocator, input: []const u8) anyerror!void {
    var diag: recipe_mod.Diag = .{};
    const document = try recipe_mod.parse(allocator, input, &diag);

    const first = try recipe_mod.write(allocator, document);
    defer allocator.free(first);

    var again_diag: recipe_mod.Diag = .{};
    const again = recipe_mod.parse(allocator, first, &again_diag) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("sound_recipe: the engine refused the recipe it wrote", first, err);
    };
    const second = try recipe_mod.write(allocator, again);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) {
        return common.oracle("sound_recipe: re-encoding wrote different bytes", first, second);
    }
}
