//! **AudioOcclusion** — a sound heard through walls (docs/AUDIO.md →
//! "Occlusion").
//!
//! Put it on an entity that has an `AudioSource` (and a `Transform`): every
//! frame a ray is cast from the listener to the source through the physics
//! world, and while something solid is in the way the sound is heard quieter
//! (`volume`, the gain when fully blocked) and muffled (`cutoff`, a low-pass in
//! hertz). It moves between open and blocked over `smoothing` seconds, so a
//! door swinging shut is a fade, not a click. Triggers, character probes, the
//! source's own body and the listener's own body never block.
//!
//! It needs a running simulation: while stopped (no bodies) nothing blocks.
//! Audio stays one-way — the amount of occlusion is the mixer's, never written
//! back to the world.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

pub const AudioOcclusion = struct {
    /// Gain while fully blocked, 0 … 1 (1: walls only muffle it).
    volume: f32 = 0.4,
    /// Low-pass cutoff while fully blocked, hertz (20000: walls only quieten it).
    cutoff: f32 = 1200,
    /// Seconds to move between open and fully blocked.
    smoothing: f32 = 0.1,
    /// Off: heard as if nothing were ever in the way.
    enabled: bool = true,
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "volume", .display_name = "Blocked Volume", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Gain while something solid is between the listener and the sound, 0 to 1." },
    .{ .name = "cutoff", .display_name = "Blocked Cutoff", .field_type = .float, .min = 20.0, .max = 20000.0, .speed = 10.0, .tooltip = "Low-pass cutoff in hertz while blocked: how muffled a wall makes it. 20000 does not muffle." },
    .{ .name = "smoothing", .display_name = "Smoothing", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Seconds to move between open and blocked, so a closing door fades." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off: heard as if nothing were ever in the way." },
};

pub const meta = component_meta.describe(AudioOcclusion, .{
    .name = "AudioOcclusion",
    .category = "Audio",
    .description = "This AudioSource is heard through walls: a physics ray from the listener finds what is in the way, and a blocked sound is quieter and muffled.",
}, &fields);

/// The full-open cutoff: at or above it the low-pass is out of the way.
pub const open_cutoff: f32 = 20000;

/// **The gain and the cutoff at an occlusion `amount`** (0 open … 1 fully
/// blocked): the gain linear between 1 and `volume`, the cutoff geometric
/// between 20 kHz and `cutoff` (an octave is an octave wherever it is).
pub fn at(occlusion: AudioOcclusion, amount: f32) struct { gain: f32, cutoff: f32 } {
    const share = std.math.clamp(amount, 0, 1);
    const blocked = std.math.clamp(occlusion.cutoff, 20, open_cutoff);
    const gain = 1 + (std.math.clamp(occlusion.volume, 0, 1) - 1) * share;
    const cutoff = open_cutoff * std.math.pow(f32, blocked / open_cutoff, share);
    return .{ .gain = gain, .cutoff = cutoff };
}

/// One step of the smoothing towards `target` (0 or 1) over `dt` seconds.
pub fn approach(current: f32, target: f32, smoothing: f32, dt: f32) f32 {
    if (!(smoothing > 0) or !(dt > 0)) return target;
    const step = @min(dt / smoothing, 1);
    if (current < target) return @min(current + step, target);
    return @max(current - step, target);
}

test "open is gain 1 at 20 kHz, blocked is the component's numbers, halfway is geometric" {
    const walls = AudioOcclusion{ .volume = 0.2, .cutoff = 200 };
    try std.testing.expectEqual(@as(f32, 1), at(walls, 0).gain);
    try std.testing.expectEqual(open_cutoff, at(walls, 0).cutoff);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), at(walls, 1).gain, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 200), at(walls, 1).cutoff, 1e-2);
    try std.testing.expectApproxEqAbs(@as(f32, 2000), at(walls, 0.5).cutoff, 1e-1);
}

test "the smoothing moves a step of dt / smoothing and never overshoots" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), approach(0, 1, 0.1, 0.025), 1e-6);
    try std.testing.expectEqual(@as(f32, 1), approach(0.9, 1, 0.1, 0.05));
    try std.testing.expectEqual(@as(f32, 0), approach(0.1, 0, 0.1, 0.05));
    try std.testing.expectEqual(@as(f32, 1), approach(0, 1, 0, 1.0 / 60.0));
}
