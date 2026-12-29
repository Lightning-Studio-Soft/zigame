//! Audio (Phase 5). One engine, one seam:
//!
//! - **`AudioEngine`** — miniaudio 0.11.25's high-level engine (mixing,
//!   resampling, the spatializer, per-bus groups) driven by the `AudioSource`
//!   and `AudioListener` components. This is what `ops.Session` creates,
//!   updates every tick and silences on Stop.
//!
//! miniaudio is vendored as plain C (`vendor/miniaudio/README.md`) and compiled
//! by Zig for whatever target is being built, like Lua and physics, so this
//! module lives inside the **core** tree and `zig build test` covers audio with
//! no sound card and no GPU.
//!
//! `docs/AUDIO.md` is the reference: components, buses, units, the device rule,
//! formats, the Lua surface and what is left.
const std = @import("std");

/// miniaudio's translated declarations. Nothing outside `engine.zig` should
/// need them; they are exported so a test can assert the vendored version.
pub const c = @import("miniaudio");

pub const engine = @import("engine.zig");
/// A tiny 16-bit PCM WAVE writer: the tests generate their own clip with it.
pub const wav = @import("wav.zig");

pub const AudioEngine = engine.AudioEngine;
/// Where the mix goes: `no_device` (tests pull it), `null_backend`, `device`.
pub const Mode = engine.Mode;
pub const Options = engine.Options;
/// Which mode a host opens: a window plays sound, everything headless and
/// every test build stays silent, `ZIGAME_AUDIO` overrides (docs/AUDIO.md →
/// "Devices").
pub const host_mode = @import("host_mode.zig");
/// What a fire-and-forget `playOneShot` can vary.
pub const OneShotOptions = engine.OneShotOptions;
/// A meter reading: RMS and peak over the last 50 ms (docs/AUDIO.md → "Meters").
pub const Level = engine.Level;
/// zigame's own miniaudio nodes: the meters, the room's reverb, the occlusion
/// low-pass.
pub const nodes = @import("nodes.zig");

/// The mix buses a project has, and the volume each starts at
/// (`docs/AUDIO.md` -> "Buses").
pub const buses = @import("buses.zig");
/// One strip of the mixer.
pub const Bus = buses.Bus;
/// Every bus a project has.
pub const BusTable = buses.Table;

/// The miniaudio version this tree is built against, as the library reports it.
pub fn version() []const u8 {
    return std.mem.span(c.ma_version_string());
}

test {
    _ = @import("buses.zig");
    _ = @import("host_mode.zig");
    _ = @import("rerun.zig");
    _ = @import("kept.zig");
    _ = @import("kept_tests.zig");
    _ = @import("kept_random_tests.zig");
    std.testing.refAllDecls(@This());
    _ = @import("audio_tests.zig");
    _ = @import("meter_tests.zig");
    _ = @import("reverb_tests.zig");
    _ = @import("occlusion_tests.zig");
    _ = @import("made_tests.zig");
    _ = @import("weather_audio.zig");
    _ = @import("under_water.zig");
    _ = @import("held_clips.zig");
}
