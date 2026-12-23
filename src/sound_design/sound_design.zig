//! **Sounds and music made for the game** (docs/AUDIO.md → "Making sounds and
//! music"): the engine's own synthesiser, so "create every asset" includes
//! the audio — a jump, a coin, an explosion, a looping track in a key and a
//! tempo — with no Python, no numpy and no outside tool.
//!
//! - `sfx.zig` — sound effects from parameters (sfxr-style), with presets.
//! - `music.zig` — music loops from a mood, a key, a tempo and a seed.
//! - `recipe.zig` — the `<file>.recipe.json` sidecar a made file is re-made from.
//! - `wave_file.zig` — float samples to a 16-bit WAVE.
//! - `analysis.zig` — how loud, how long, what pitch, which notes.
//! - `weather_sound.zig` — thunder, made as it is heard.
//! - `synth.zig` — the parts: oscillators, a filter, the scale, a seeded
//!   random stream, a sine with no libm (the same bytes everywhere).
//!
//! Core tier and pure: no I/O, no C, and it compiles for the browser
//! (`core_web.zig` names it, `zig build web-check` holds it to zero imports).
//! The ops that write the files are `ops/sound_design_ops.zig`.
const std = @import("std");

pub const synth = @import("synth.zig");
pub const sfx = @import("sfx.zig");
pub const music = @import("music.zig");
pub const recipe = @import("recipe.zig");
pub const wave_file = @import("wave_file.zig");
pub const analysis = @import("analysis.zig");
pub const weather_sound = @import("weather_sound.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("synth.zig");
    _ = @import("sfx.zig");
    _ = @import("music.zig");
    _ = @import("recipe.zig");
    _ = @import("wave_file.zig");
    _ = @import("analysis.zig");
    _ = @import("weather_sound.zig");
    _ = @import("golden_tests.zig");
}
