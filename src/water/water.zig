//! **Water that is waded in** (docs/RENDERING.md → "Wading"): the ripples on its
//! surface, what pushes them, and what is thrown into the air. The surface itself
//! is `components/water.zig`, how it looks `gpu/water_pipeline.zig`.
pub const plane = @import("plane.zig");
pub const surface = @import("surface.zig");
pub const ripples = @import("ripples.zig");
pub const chop = @import("chop.zig");
pub const wading = @import("wading.zig");
pub const drops = @import("drops.zig");
pub const system = @import("system.zig");
pub const depth = @import("depth.zig");
pub const sound = @import("sound.zig");

pub const Plane = plane.Plane;
pub const Surface = surface.Surface;
pub const Waters = system.Waters;
pub const Handle = system.Handle;

test {
    _ = plane;
    _ = surface;
    _ = ripples;
    _ = chop;
    _ = wading;
    _ = drops;
    _ = system;
    _ = depth;
    _ = sound;
}
