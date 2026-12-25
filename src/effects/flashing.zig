//! **What of an effect flashes**, for eyes that take less of that
//! (docs/EFFECTS.md -> "Shakes"): the light of a blast, the restless light of
//! a flame, the large white star at the start of an explosion. The player's
//! `flash` (docs/CONTROLS.md -> "The options") says how much of it is left; it
//! changes the picture and nothing else.
const std = @import("std");
const definition_mod = @import("definition.zig");

/// A light that is on for less than this many seconds is a flash and nothing
/// else; one that is on for as long as the other is none.
const sudden_for: f32 = 1.5;
const steady_from: f32 = 3;

/// The most a flash is without anything sudden in it, as a share of itself:
/// a weak light that swells and goes.
const gentle: f32 = 0.2;

/// What is left of a light that is on for `seconds`, `along` of that time in,
/// for eyes that take `flash` of what flashes. What is over in a moment is as
/// good as gone at 0; what glows for a second swells weakly.
pub fn lightShare(seconds: f32, along: f32, flash: f32) f32 {
    if (shareOf(flash) == 1) return 1;
    const place = std.math.clamp((seconds - sudden_for) / (steady_from - sudden_for), 0, 1);
    if (place == 1) return 1;
    const steady = place * place * (3 - 2 * place);
    const inside = std.math.clamp(along, 0, 1);
    const long = @min(@max(seconds, 0), 1);
    const swell = gentle * long * long * 4 * inside * (1 - inside);
    const left = swell + (1 - swell) * shareOf(flash);
    return left + (1 - left) * steady;
}

/// How far a light that wanders between 0 and 1 is, `at` where it would be.
pub fn calmed(at: f32, flash: f32) f32 {
    return if (shareOf(flash) == 1) at else 0.5 + (at - 0.5) * shareOf(flash);
}

/// Whether an emitter is a flash: large, only light, gone within a quarter of a
/// second, and thrown at once. (What goes on being born is a steady glow.)
pub fn isFlash(from: *const definition_mod.Emitter) bool {
    return from.blend == .additive and !(from.rate > 0) and from.life.high <= 0.25 and from.size.high >= 1 and from.glow >= 4;
}

/// A share a player or a game may have given: 0 to 1, and all of it when it is
/// no number.
pub fn shareOf(flash: f32) f32 {
    return if (std.math.isFinite(flash)) std.math.clamp(flash, 0, 1) else 1;
}

test {
    _ = @import("flashing_tests.zig");
}
