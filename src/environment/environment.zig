//! The scene's environment, everything but the GPU (docs/RENDERING.md →
//! "Environment"): the sky as a function (`sky.zig`), the
//! image-based lighting built from it (`ibl.zig`), the sun presets as plain
//! component values (`presets.zig`) and the shader's uniform block with the
//! CPU mirror of the fog (`uniforms.zig`). The component itself is
//! `components/environment.zig`; the GPU half is `gpu/environment_maps.zig`
//! and `shaders/environment.wgsl`.
//!
//! Pure Zig with no C or GPU dependency, so `zig build test` covers every
//! number and the browser tier can carry it.
const std = @import("std");

pub const sky = @import("sky.zig");
pub const ibl = @import("ibl.zig");
pub const presets = @import("presets.zig");
pub const uniforms = @import("uniforms.zig");
pub const atmosphere = @import("atmosphere.zig");
pub const air = @import("air.zig");
pub const weather = @import("weather.zig");
pub const wind = @import("wind.zig");
pub const lightning = @import("lightning.zig");
pub const daylight = @import("daylight.zig");
pub const clouds = @import("clouds.zig");
pub const cloud_cover = @import("cloud_cover.zig");
pub const downfall = @import("downfall.zig");
pub const haze = @import("haze.zig");
pub const wet_ground = @import("wet_ground.zig");
pub const sky_model = @import("sky_model.zig");

pub const Preset = presets.Preset;
pub const EnvUniforms = uniforms.EnvUniforms;

test {
    std.testing.refAllDecls(@This());
    _ = @import("sky.zig");
    _ = @import("ibl.zig");
    _ = @import("presets.zig");
    _ = @import("uniforms.zig");
    _ = @import("atmosphere.zig");
    _ = @import("air.zig");
    _ = @import("weather.zig");
    _ = @import("wind.zig");
    _ = @import("plant_wind.zig");
    _ = @import("lightning.zig");
    _ = @import("daylight.zig");
    _ = @import("clouds.zig");
    _ = @import("cloud_cover.zig");
    _ = @import("downfall.zig");
    _ = @import("haze.zig");
    _ = @import("wet_ground.zig");
    _ = @import("sky_model.zig");
}
