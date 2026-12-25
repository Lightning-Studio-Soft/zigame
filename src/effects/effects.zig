//! **Effects** (docs/EFFECTS.md): fire, smoke, magic, hits, explosions — each
//! one a file, `effects/<name>.effect.json`, of emitters, beams, ribbons,
//! lights, decals, sounds, camera shake and screen effects on one time line.
//!
//! - `definition.zig` declares what a file may say, `format.zig` reads and
//!   writes it, `settings.zig` is what a game changes by name.
//!
//! Pure Zig, no C and no GPU: the core tier, so `zig build test` covers it.
//! Effects are presentation: nothing here is world state, nothing is hashed,
//! saved or sent but a name, a place, a seed and a start.
const std = @import("std");
const World = @import("../ecs/world.zig").World;

pub const curve = @import("curve.zig");
pub const definition = @import("definition.zig");
pub const format = @import("format.zig");
pub const settings = @import("settings.zig");
pub const random = @import("random.zig");
pub const noise = @import("noise.zig");
pub const params = @import("params.zig");
pub const sprites = @import("sprites.zig");
pub const compile = @import("compile.zig");
pub const sim = @import("sim.zig");
pub const ready = @import("ready.zig");
pub const library = @import("library.zig");
pub const ahead = @import("ahead.zig");
pub const budget = @import("budget.zig");
pub const detail = @import("detail.zig");
pub const extent = @import("extent.zig");
pub const pool = @import("pool.zig");
pub const instance = @import("instance.zig");
pub const system = @import("system.zig");
pub const played = @import("played.zig");
pub const rewind = @import("rewind.zig");
pub const parts = @import("parts.zig");
pub const flashing = @import("flashing.zig");
pub const shaking = @import("shaking.zig");
pub const placed = @import("placed.zig");
pub const bone_places = @import("bone_places.zig");
pub const made_sounds = @import("made_sounds.zig");
pub const reference = @import("reference.zig");
pub const flow = @import("flow.zig");
pub const bake = @import("bake.zig");
pub const six_file = @import("six_file.zig");
pub const picture_files = @import("picture_files.zig");
pub const event_name = @import("event_name.zig");
pub const told = @import("told.zig");
pub const sheets = @import("sheets.zig");
pub const stage = @import("stage.zig");
pub const look_over = @import("look_over.zig");
pub const sentence = @import("sentence.zig");
pub const manner = @import("manner.zig");
pub const words = @import("words.zig");

pub const System = system.System;
pub const Handle = system.Handle;
pub const Start = system.Start;

pub const Definition = definition.Definition;

/// The system that plays the effects of `world`; null in a world no session
/// ticks (a preview of a model).
pub fn of(world: *const World) ?*System {
    return @ptrCast(@alignCast(world.effects orelse return null));
}

/// **The one call of everything that plays an effect**: a skill, a time line,
/// a behaviour in Zig. Null when there is no effect of that name, no room, or
/// nobody to play it. With the handle, `of(world).?` stops, moves, aims and
/// seeks it (`System`).
pub fn play(world: *World, start: *const Start) ?Handle {
    const own = of(world) orelse return null;
    var from = start.*;
    // An entity made after this moment is another one, whatever its id.
    if (from.since == std.math.maxInt(u64)) from.since = world.write_revision;
    return own.play(&from);
}

test {
    std.testing.refAllDecls(@This());
}
