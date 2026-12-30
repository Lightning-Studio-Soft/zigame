//! The `Environment` component as the shader reads it: one 1104-byte uniform
//! block (`EnvUniforms`, `shaders/scene_uniforms.wgsl`'s `EnvUniforms`, group 0
//! binding 8), plus the CPU mirror of the fog formula the shaders apply.
//!
//! **All zero means "no Environment"**: the shader then takes exactly the path
//! it took before this block existed — the flat `scene.ambient` term, no fog,
//! the 3×3 tent shadow filter — which is what keeps a scene without the
//! component byte-identical (`gpu/environment_render_tests.zig`).
//!
//! Every number is sanitised on the way in, the same rule `activePostParams`
//! follows: the schema range-checks a scene file, but a Lua write or an
//! editor drag can still hand a NaN or an infinity to a float, and `clamp`
//! alone launders a NaN into its upper bound (docs/RENDERING.md → "Traps").
//! Pure Zig and `extern`: the byte layout is asserted here, in the core tier.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const sky = @import("sky.zig");
const atmosphere = @import("atmosphere.zig");
const air = @import("air.zig");
const sky_model = @import("sky_model.zig");
const cloud_cover = @import("cloud_cover.zig");
const wet_ground = @import("wet_ground.zig");

const Environment = components.Environment;

/// Mirrors `EnvUniforms` in `shaders/scene_uniforms.wgsl` byte for byte.
pub const EnvUniforms = extern struct {
    /// The camera's inverse view-projection (column-major), so the sky pass
    /// can turn a pixel into the direction it looks along. In a frame with air
    /// or the full sky it is `skyProjection`'s: there the camera stands at zero.
    inv_view_proj: [16]f32 = @splat(0),
    /// Sky zenith radiance (× `sky_intensity`); `.w` is the sky kind:
    /// 0 none, 1 analytic (colour or gradient), 2 HDRI.
    sky_zenith: [4]f32 = @splat(0),
    /// Sky horizon radiance (× `sky_intensity`).
    sky_horizon: [4]f32 = @splat(0),
    /// Sky ground radiance (× `sky_intensity`).
    sky_ground: [4]f32 = @splat(0),
    /// `.x`/`.y` cos/sin of the HDRI yaw, `.z` the HDRI's radiance scale
    /// (`sky_intensity`), `.w` the prefiltered chain's last mip level.
    rotation: [4]f32 = @splat(0),
    /// `.x` 1 when image-based lighting replaces the flat ambient, `.y` the
    /// diffuse (ambient) scale, `.z` the specular (reflection) scale, `.w` the
    /// sun shadow filter: 0 the 3×3 tent, 1 a single tap.
    lighting: [4]f32 = @splat(0),
    /// Fog radiance; `.w` the mode: 0 none, 1 linear, 2 exponential.
    fog_color: [4]f32 = @splat(0),
    /// `.x` start, `.y` end (linear), `.z` density, `.w` height falloff
    /// (exponential).
    fog_params: [4]f32 = @splat(0),
    /// `.x` the fog's reference height, `.y` the share of the full sky's haze
    /// that a closed layer of clouds leaves without light, `.z` the weather's haze
    /// before the sky straight up (`haze.zig`), `.w` how much brighter
    /// `clouds_under` is straight up.
    fog_params2: [4]f32 = @splat(0),
    /// Irradiance ÷ π, nine RGB coefficients (`ibl.projectSh`) — already
    /// scaled by `sky_intensity`.
    sh: [9][4]f32 = @splat(@splat(0)),
    /// The atmosphere sky (`sky_zenith.w` 3, `atmosphere.zig`): `.xyz` the
    /// camera relative to the planet's centre, `.w` the ground radius.
    atmosphere_camera: [4]f32 = @splat(0),
    /// `.x` the top of the air's radius, `.y` the sun's intensity, `.z` the
    /// Rayleigh and `.w` the Mie scale height.
    atmosphere_shape: [4]f32 = @splat(0),
    /// `.rgb` Rayleigh scattering per metre at the ground, `.w` Mie.
    atmosphere_scatter: [4]f32 = @splat(0),
    /// `.xyz` the unit vector toward the sun.
    sun: [4]f32 = @splat(0),
    /// The air (`Environment.air`), written by `gpu/world_air.zig`.
    air: air.Lookup = .{},
    /// The full sky (`Environment.atmosphere_model`).
    full_sky: sky_model.Lookup = .{},
    /// The clouds (`Clouds`, `Weather`), written by `gpu/world_clouds.zig`.
    clouds: cloud_cover.Lookup = .{},
    /// What the weather leaves on every surface (`Weather`), written by
    /// `gpu/world_downfall.zig`.
    wet: wet_ground.Lookup = .{},
    /// Lightning (`lightning.zig`), written by `gpu/world_lightning.zig`:
    /// `.xyz` where in the clouds, `.w` how much light it sends; 0 is none.
    lightning: [4]f32 = @splat(0),
    /// A closed sky from below (`cloud_cover.zig`'s `Under`): `.rgb` the
    /// clouds' own light, `.w` how much of the sky it takes the place of, in
    /// what mirrors it.
    clouds_under: [4]f32 = @splat(0),
    /// The light probes (`gpu/light_probes.zig`), read by nothing while they
    /// are off. A level each: `.xyz` the grid's number of its lowest probe,
    /// `.w` metres between two.
    probe_levels: [5][4]f32 = @splat(@splat(0)),
    /// `.xyz` probes along a level's sides, `.w` how many levels.
    probe_size: [4]f32 = @splat(0),
    /// `.x` 1 when the specular chain is a picture of this very place (a
    /// reflection probe's), `.yz` one texel of the probes' texture.
    probe_flags: [4]f32 = @splat(0),
    /// The part of each level surfaces ask: `.xyz` its middle, `.w` how far it
    /// has drawn in from the level's edges, 0 to 1.
    probe_bands: [5][4]f32 = @splat(@splat(0)),
    /// `.xyz` where the levels' grids begin: not at the world's zero once its
    /// origin has moved. `.w` how much of their light isn't here yet, while it comes into a window.
    probe_origin: [4]f32 = @splat(0),
    /// The picture of the light that has bounced (`gpu/light_picture.zig`), in the probes'
    /// texture: `.x` the row it begins at, `.yz` the sides of the whole picture, `.w` how many of
    /// its pixels a texel is wide and high; 0 is none.
    probe_picture: [4]f32 = @splat(0),
    /// The light in the air before it, below it: `.x` the row it begins at, `.y` how many metres
    /// away its first cells are, `.z` how often that doubles from one step to the next, or with
    /// `.w` 1, where all rays go one way, how many metres more it is; 0 is none.
    probe_air: [4]f32 = @splat(0),
    /// `.xyz` the place the map from above lies around (`downfall.Looked`) before a camera without
    /// perspective; one with perspective has it around itself.
    rain_around: [4]f32 = @splat(0),
    /// What toon surfaces ask the probes (`light_picture.zig`), below what `probe_air` tells of: `.x` the row it begins at, 0 is
    /// none, `.y` how many pixels a texel of it is wide and high, `.z` the brightest that a probe may say it is
    /// around, `.w` how many times four numbers the scene's lamps have (`gpu/lamp_numbers.zig`), 0 where toon surfaces ask nothing.
    probe_toon: [4]f32 = @splat(0),
    /// The part of the finest level that surfaces ask for who stands: `.xyz` its middle.
    probe_rest: [4]f32 = @splat(0),
    /// `.xyz` how far that reaches from there, in the level's steps, `.w` 0 for who stands and 1 for who walks.
    probe_reach: [4]f32 = @splat(0),
    /// The part of it for who walks: `.xyz` its middle and how far it reaches from there. It is narrower where the level lags behind them.
    probe_walk: [4]f32 = @splat(0),
    probe_walk_reach: [4]f32 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(EnvUniforms) == 1104);
    std.debug.assert(@offsetOf(EnvUniforms, "sky_zenith") == 64);
    std.debug.assert(@offsetOf(EnvUniforms, "lighting") == 128);
    std.debug.assert(@offsetOf(EnvUniforms, "fog_color") == 144);
    std.debug.assert(@offsetOf(EnvUniforms, "sh") == 192);
    std.debug.assert(@offsetOf(EnvUniforms, "atmosphere_camera") == 336);
    std.debug.assert(@offsetOf(EnvUniforms, "sun") == 384);
    std.debug.assert(@offsetOf(EnvUniforms, "air") == 400);
    std.debug.assert(@offsetOf(EnvUniforms, "full_sky") == 512);
    std.debug.assert(@offsetOf(EnvUniforms, "clouds") == 592);
    std.debug.assert(@offsetOf(EnvUniforms, "lightning") == 736);
    std.debug.assert(@offsetOf(EnvUniforms, "clouds_under") == 752);
    std.debug.assert(@offsetOf(EnvUniforms, "probe_levels") == 768);
    std.debug.assert(@offsetOf(EnvUniforms, "probe_size") == 848);
}

/// What a scene with no `Environment` uploads.
pub const disabled = EnvUniforms{};

/// Sky kinds as the shader's `sky_zenith.w` spells them.
pub const sky_kind_analytic: f32 = 1;
pub const sky_kind_hdri: f32 = 2;
pub const sky_kind_atmosphere: f32 = 3;

/// The largest radiance any colour or intensity product may reach — past
/// `f16`'s 65504 the HDR intermediate stores an infinity.
const max_radiance: f32 = 60000;

/// `value`, or `fallback` when it is NaN or infinite.
pub fn finite(value: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) value else fallback;
}

/// A colour field (`math.Vec`, alpha ignored) times `scale`, sanitised.
pub fn radiance(color: math.Vec, scale: f32) [3]f32 {
    var out: [3]f32 = undefined;
    const lanes: [4]f32 = color;
    for (0..3) |index| out[index] = std.math.clamp(finite(lanes[index], 0) * scale, 0, max_radiance);
    return out;
}

/// The gradient an `Environment` describes (`color` is the gradient with
/// three equal colours), BEFORE `sky_intensity` — the IBL cache keys on this,
/// and the intensity is applied in the shader so dimming the sky never
/// rebuilds anything.
pub fn gradientOf(environment: *const Environment) sky.Gradient {
    return switch (environment.sky) {
        .color => sky.Gradient.uniform(radiance(environment.sky_color, 1)),
        else => .{
            .zenith = radiance(environment.zenith_color, 1),
            .horizon = radiance(environment.horizon_color, 1),
            .ground = radiance(environment.ground_color, 1),
        },
    };
}

/// `sky_intensity`, sanitised: 0..100, a NaN is 1.
pub fn skyIntensity(environment: *const Environment) f32 {
    return std.math.clamp(finite(environment.sky_intensity, 1), 0, 100);
}

/// Pack `environment` for the shader. `sh` is the irradiance of the sky the
/// prefiltered chain was built from (unscaled); `max_lod` that chain's last
/// level; `hdri_ready` is false when the HDRI could not be loaded, which draws
/// the gradient instead (the same colours `check` reports).
pub fn pack(environment: *const Environment, sh: *const [9][3]f32, max_lod: f32, hdri_ready: bool) EnvUniforms {
    var out = EnvUniforms{};
    const intensity = skyIntensity(environment);
    const gradient = gradientOf(environment);
    const kind = if (environment.sky == .hdri and hdri_ready) sky_kind_hdri else sky_kind_analytic;
    out.sky_zenith = .{ gradient.zenith[0] * intensity, gradient.zenith[1] * intensity, gradient.zenith[2] * intensity, kind };
    out.sky_horizon = .{ gradient.horizon[0] * intensity, gradient.horizon[1] * intensity, gradient.horizon[2] * intensity, 0 };
    out.sky_ground = .{ gradient.ground[0] * intensity, gradient.ground[1] * intensity, gradient.ground[2] * intensity, 0 };

    const yaw = if (kind == sky_kind_hdri) math.toRadians(std.math.clamp(finite(environment.hdri_rotation, 0), -360, 360)) else 0;
    out.rotation = .{ @cos(yaw), @sin(yaw), intensity, max_lod };

    out.lighting = .{
        1,
        std.math.clamp(finite(environment.ambient_intensity, 1), 0, 10),
        std.math.clamp(finite(environment.reflection_intensity, 1), 0, 10),
        if (environment.shadow_quality.taps() == 1) 1 else 0,
    };

    const fog_mode: f32 = switch (environment.fog) {
        .none => 0,
        .linear => 1,
        .exponential => 2,
    };
    const fog = radiance(environment.fog_color, 1);
    out.fog_color = .{ fog[0], fog[1], fog[2], fog_mode };
    const start = std.math.clamp(finite(environment.fog_start, 10), 0, 100000);
    const end = std.math.clamp(finite(environment.fog_end, 80), 0, 100000);
    out.fog_params = .{
        start,
        // `check` refuses end <= start; the renderer keeps the division finite.
        @max(end, start + 0.001),
        std.math.clamp(finite(environment.fog_density, 0.02), 0, 10),
        std.math.clamp(finite(environment.fog_height_falloff, 0), 0, 10),
    };
    out.fog_params2 = .{ std.math.clamp(finite(environment.fog_height, 0), -100000, 100000), 0, 0, 0 };

    for (0..9) |term| {
        for (0..3) |channel| out.sh[term][channel] = std.math.clamp(finite(sh[term][channel], 0) * intensity, -max_radiance, max_radiance);
    }
    return out;
}

/// **The atmosphere sky's frame into packed uniforms**: the sky kind becomes
/// 3 and the four atmosphere lanes carry the camera over the planet, the
/// air's shape and scattering and the sun (`environment.wgsl`'s
/// `atmosphere_radiance` reads them). Everything else — the gradient the
/// lighting was built from, fog, the SH — stays what `pack` wrote.
pub fn packAtmosphere(out: *EnvUniforms, frame: *const atmosphere.Frame) void {
    out.sky_zenith[3] = sky_kind_atmosphere;
    out.atmosphere_camera = .{ frame.camera[0], frame.camera[1], frame.camera[2], frame.ground_radius };
    out.atmosphere_shape = .{ frame.top_radius, frame.sun_intensity, frame.rayleigh_height, frame.mie_height };
    out.atmosphere_scatter = .{ frame.rayleigh[0], frame.rayleigh[1], frame.rayleigh[2], frame.mie };
    out.sun = .{ frame.sun[0], frame.sun[1], frame.sun[2], 0 };
}

/// `view` then `projection` for a direction instead of a point: the camera
/// turned as it is and standing at zero. Its inverse gives the way a pixel looks
/// within a thousandth of a degree wherever the camera is; out of the whole one
/// 32 bits get it wrong by up to a degree five kilometres from zero.
pub fn skyProjection(view: math.Mat, projection: math.Mat) math.Mat {
    var turned = view;
    turned[3] = math.vec4(0, 0, 0, 1);
    return math.mul(turned, projection);
}

/// The fog the shaders apply at `point` seen from `camera`: 0 clear, 1 all fog.
/// `shaders/environment.wgsl`'s `fog_factor` is this line for line, before a camera with perspective.
pub fn fogFactor(uniforms: *const EnvUniforms, camera: [3]f32, point: [3]f32) f32 {
    const mode = uniforms.fog_color[3];
    if (mode < 0.5) return 0;
    const offset = [3]f32{ point[0] - camera[0], point[1] - camera[1], point[2] - camera[2] };
    const distance = @sqrt(offset[0] * offset[0] + offset[1] * offset[1] + offset[2] * offset[2]);
    if (mode < 1.5) {
        const start = uniforms.fog_params[0];
        const end = uniforms.fog_params[1];
        return std.math.clamp((distance - start) / @max(end - start, 1e-4), 0, 1);
    }
    const density = uniforms.fog_params[2];
    if (density <= 0) return 0;
    const falloff = uniforms.fog_params[3];
    var optical = density * distance;
    if (falloff > 0) {
        // The density at height h is density * exp(-falloff * (h - base));
        // integrated along the straight line from the camera to the point.
        // The exponents are clamped to ±30 so the product can never reach
        // infinity (and `0 * inf` a NaN) for a camera far below the base.
        const start_height = camera[1] - uniforms.fog_params2[0];
        const rise = offset[1];
        const base = @exp(std.math.clamp(-falloff * start_height, -30, 30));
        const spread = falloff * rise;
        const average = if (@abs(spread) > 1e-4) base * (1 - @exp(std.math.clamp(-spread, -30, 30))) / spread else base;
        optical = density * distance * average;
    }
    return 1 - @exp(-optical);
}

test {
    _ = @import("uniforms_tests.zig");
}
