//! **What one hears under water** (docs/AUDIO.md → "Under water"): with the
//! listener under the surface of a `Water` one sees into, all that sounds in the
//! world is dull and a little quieter. Music and the interface are not in the world.
//! It reads the world and writes nothing there.
const std = @import("std");
const World = @import("../ecs/world.zig").World;
const depth = @import("../water/depth.zig");
const nodes = @import("nodes.zig");
const AudioEngine = @import("engine.zig").AudioEngine;

/// What is above this the water keeps, hertz.
pub const cutoff: f32 = 600;
/// Seconds from ears in the air to ears full of water.
const goes_under: f32 = 0.12;

/// After the listener was placed, `heard` when there is one.
pub fn sync(self: *AudioEngine, world: *const World, heard: bool, dt: f32) void {
    const at = self.listener_position;
    const under = heard and depth.over(world, .{ at[0], at[1], at[2] }, self.scene_time) > 0;
    const step = if (dt > 0) dt / goes_under else 0;
    self.under_water = std.math.clamp(self.under_water + if (under) step else -step, 0, 1);
    // Geometric, as the ear has it; and out of the way altogether in the dry.
    self.water.setCutoff(if (self.under_water > 0) nodes.Lowpass.open_cutoff * std.math.pow(f32, cutoff / nodes.Lowpass.open_cutoff, self.under_water) else 0);
}

test {
    _ = @import("under_water_tests.zig");
}
