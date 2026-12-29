//! **Environment** — the world around the scene: the sky, the light that sky
//! throws on everything (ambient and image-based reflections, so a metal crate
//! reflects the sky instead of reading flat grey), fog, and how good the sun's
//! shadow is (docs/RENDERING.md → "Environment").
//!
//! One per scene, like `Variables`: a second is a `zigame check` warning and
//! the lookup always takes the lowest entity id, so a scene that has two
//! renders the same way twice. **A scene with no `Environment` renders exactly
//! as it did before this component existed** — the flat 0.18 ambient, the
//! fixed clear colour, the 4096² tent-filtered sun shadow — which is what
//! keeps every older project and fixture byte-identical.
//!
//! Every colour here is **linear radiance**, the same space a `Light.color ×
//! intensity` is in: the sky is tone-mapped with the rest of the picture, so a
//! metal sphere's reflection of the sky and the sky behind it are the same
//! colour. `sky_intensity` scales the whole sky (background, ambient and
//! reflections together); `ambient_intensity` and `reflection_intensity` scale
//! the two halves of the lighting it throws.
//!
//! The sun presets (`noon`, `sunset`, `night`) are not a mode stored here: the
//! `set_environment` op writes plain values into this component AND into the
//! scene's directional `Light` (`environment/presets.zig`), so what a preset
//! did is exactly what the scene file then says.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
const Vec = math.Vec;

/// Bytes an HDRI path may hold (`assets/skies/dusk.hdr`), the NUL included.
pub const hdri_path_capacity: usize = 128;
/// The longest HDRI path, in bytes.
pub const max_hdri_path_len: usize = hdri_path_capacity - 1;

/// What the sky is.
pub const Sky = enum(u8) {
    /// One colour in every direction (`sky_color`).
    color = 0,
    /// Zenith overhead, horizon at eye level, ground below: the default.
    gradient = 1,
    /// A Radiance `.hdr` panorama under `assets/` (equirectangular, 2:1).
    hdri = 2,
    /// The light a planet's air scatters (Rayleigh and Mie), from orbit to
    /// the ground, with a sun placed by `time_of_day` (docs/RENDERING.md →
    /// "Atmosphere").
    atmosphere = 3,
};

/// How an `atmosphere` sky is worked out.
pub const AtmosphereModel = enum(u8) {
    /// Light scattered once, and lighting from three of its colours.
    simple = 0,
    /// Light scattered again and again, the haze in front of far hills, a sun
    /// that sets, a moon with phases and stars (docs/RENDERING.md → "The full
    /// sky").
    full = 1,
};

/// How distance fades what is far away.
pub const Fog = enum(u8) {
    /// No fog.
    none = 0,
    /// Clear up to `fog_start`, fully fog at `fog_end` and beyond.
    linear = 1,
    /// Thickens with distance at `fog_density` per metre, thinning with
    /// height when `fog_height_falloff` is above 0.
    exponential = 2,
};

/// How good the sun's shadow is, and what it costs.
pub const ShadowQuality = enum(u8) {
    /// 1024² map, one hardware-filtered tap: blocky, cheapest.
    low = 0,
    /// 2048² map, 3×3 tent filter.
    medium = 1,
    /// 4096² map, 3×3 tent filter — what a scene without an Environment gets.
    high = 2,

    /// Side of the sun's shadow map, in texels.
    pub fn mapSize(self: ShadowQuality) u32 {
        return switch (self) {
            .low => 1024,
            .medium => 2048,
            .high => 4096,
        };
    }

    /// How many depth comparisons one shaded pixel makes.
    pub fn taps(self: ShadowQuality) u32 {
        return switch (self) {
            .low => 1,
            .medium, .high => 9,
        };
    }
};

/// Light that bounces off one surface onto the next (docs/RENDERING.md →
/// "Bounced light"), and how much is spent on it.
pub const BouncedLight = enum(u8) {
    /// None: the sky lights every surface as if nothing stood between them.
    off = 0,
    /// Probes a metre apart around the camera, for small GPUs.
    low = 1,
    medium = 2,
    /// Probes half a metre apart around the camera.
    high = 3,
};

/// `Environment.shadow_memory` where a scene has no Environment: two cascades of
/// 4096², or four of 2048² and most lamps.
pub const default_shadow_memory: u32 = 128;

/// Whether the sun was up in the step before, as far as anybody looked.
pub const SunWas = enum(u8) { unknown, up, down };

/// The defaults are a clear daytime sky — the `noon` preset's colours, so
/// adding the component and picking noon agree: what `Environment{}` looks like
/// is what a person adding the component expects to see.
pub const Environment = struct {
    sky: Sky = .gradient,
    /// The sky when `sky` is `color`.
    sky_color: Vec = .{ 0.30, 0.45, 0.70, 1 },
    /// Straight up (gradient).
    zenith_color: Vec = .{ 0.06, 0.16, 0.45, 1 },
    /// At eye level (gradient). Fog of the same colour melts into it.
    horizon_color: Vec = .{ 0.32, 0.40, 0.52, 1 },
    /// Straight down (gradient): what the underside of everything reflects.
    ground_color: Vec = .{ 0.10, 0.09, 0.08, 1 },
    /// The panorama when `sky` is `hdri`: a project-relative `.hdr` under `assets/`.
    hdri: [hdri_path_capacity]u8 = @splat(0),
    hdri_len: u8 = 0,
    /// Turns the panorama about the vertical axis, degrees.
    hdri_rotation: f32 = 0,
    /// Multiplies the whole sky: what you see, what it lights, what reflects it.
    sky_intensity: f32 = 1,
    /// Multiplies the soft light the sky throws on every surface.
    ambient_intensity: f32 = 1,
    /// Multiplies the sky's reflection in shiny and metal surfaces.
    reflection_intensity: f32 = 1,
    fog: Fog = .none,
    /// The colour far things fade to (linear radiance, like the sky).
    fog_color: Vec = .{ 0.32, 0.40, 0.52, 1 },
    /// Linear fog: metres from the camera where it begins.
    fog_start: f32 = 10,
    /// Linear fog: metres from the camera where it is complete.
    fog_end: f32 = 80,
    /// Exponential fog: how much it thickens per metre.
    fog_density: f32 = 0.02,
    /// Exponential fog: the height (metres) at which it has `fog_density`.
    fog_height: f32 = 0,
    /// Exponential fog: how fast it thins going up (0 = the same everywhere).
    fog_height_falloff: f32 = 0,
    shadow_quality: ShadowQuality = .high,
    /// Megabytes the second pictures of kept shadow maps may take (docs/RENDERING.md
    /// → "Kept shadow maps"); 0 is none of them.
    shadow_memory: u32 = default_shadow_memory,
    /// How many point and spot lights have a shadow at once, the most important
    /// first; 0 is eight of each, or what `gpu/lamp_count.zig` says where light bounces.
    shadow_lights: u32 = 0,
    /// How far contact shadows reach, in metres; 0 is none.
    contact_shadows: f32 = 0,
    /// Atmosphere: the hour (0…24) that places the sun — 6 rises in +X, 12 is
    /// overhead at the top of the world, 18 sets in −X.
    time_of_day: f32 = 12,
    /// Atmosphere: seconds a whole day takes while playing; 0 holds the clock.
    day_length: f32 = 0,
    /// Runtime only (never in a file or a digest): what `environment/daylight.zig`
    /// last saw of the sun, so that `dawn` and `dusk` are told once each.
    sun_was: SunWas = .unknown,
    /// Atmosphere: degrees the sun's path leans from straight overhead, toward +Z.
    sun_tilt: f32 = 25,
    /// Atmosphere: how bright the sunlight the air scatters is.
    sun_intensity: f32 = 20,
    /// Atmosphere: metres of air over the planet's ground; 0 is a tenth of
    /// the planet's radius (earth's 60 km in a scene with no planet).
    atmosphere_height: f32 = 0,
    /// Atmosphere: above 1 thickens the air, below thins it.
    atmosphere_density: f32 = 1,
    /// Whether light bounces off surfaces, and how well. It is here, beside the
    /// sky, because it takes the place of what the sky throws on everything:
    /// a scene has one of both, and whoever draws it reads them together.
    bounced_light: BouncedLight = .off,
    /// **Air that light shines through** (docs/RENDERING.md): fog in depth, lit
    /// by the sun with its shadows, by every lamp and by the sky. What
    /// `FogVolume`s add to. Beside `fog`, not instead of it.
    air: bool = false,
    /// Fog per metre at and below `air_height`.
    air_density: f32 = 0.02,
    /// What the fog scatters: white keeps the light's own colour.
    air_color: Vec = .{ 1, 1, 1, 1 },
    /// Metres up to which the fog is even; above, it thins.
    air_height: f32 = 0,
    /// How fast it thins above `air_height`, per metre (0 = never).
    air_height_falloff: f32 = 0.05,
    /// How much of the light goes on ahead: 0 all around, near 1 a bright halo
    /// when looking toward the light, below 0 back at it.
    air_anisotropy: f32 = 0.5,
    /// How far ahead shadows and lamps shine through it, metres; the sun and
    /// the sky alone light what lies beyond.
    air_distance: f32 = 100,
    /// Multiplies the sky's light in the fog.
    air_ambient: f32 = 1,
    /// Multiplies the sun's and the lamps' light in the fog.
    air_light: f32 = 1,
    /// How ragged it is: 0 is even, 1 opens clear gaps.
    air_noise: f32 = 0,
    /// Metres across one patch of the noise.
    air_noise_size: f32 = 12,
    /// Metres a second the noise drifts.
    air_wind: Vec = .{ 0, 0, 0, 0 },
    /// Atmosphere: how the sky is worked out.
    atmosphere_model: AtmosphereModel = .simple,
    /// Full sky: how strong the haze in front of far things is.
    aerial_perspective: f32 = 1,
    /// Full sky: degrees across the sun and the moon (0.53 from an earth).
    sun_size: f32 = 0.53,
    /// Full sky: how much of a day the moon stands behind the sun. 0 is a new
    /// moon, 0.5 a full one that rises as the sun sets, 0.25 a half.
    moon_phase: f32 = 0.5,
    /// Full sky: multiplies the moon's light and its face.
    moon_intensity: f32 = 1,
    /// Full sky: how bright the stars are; 0 shows none.
    stars: f32 = 1,

    /// The HDRI path.
    pub fn getHdri(self: *const Environment) []const u8 {
        return self.hdri[0..@min(self.hdri_len, max_hdri_path_len)];
    }

    /// Set the HDRI path (cut at `max_hdri_path_len`).
    pub fn setHdri(self: *Environment, path: []const u8) void {
        const copy_len = @min(path.len, max_hdri_path_len);
        @memcpy(self.hdri[0..copy_len], path[0..copy_len]);
        @memset(self.hdri[copy_len..], 0);
        self.hdri_len = @intCast(copy_len);
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "sky", .display_name = "Sky", .field_type = .enum_field, .tooltip = "color is one colour everywhere, gradient runs zenith to horizon to ground, hdri is a .hdr panorama, atmosphere is the light a planet's air scatters." },
    .{ .name = "sky_color", .display_name = "Sky Color", .field_type = .color, .tooltip = "The sky when Sky is color. Linear light, tone-mapped with the scene." },
    .{ .name = "zenith_color", .display_name = "Zenith Color", .field_type = .color, .tooltip = "Gradient: the sky straight overhead." },
    .{ .name = "horizon_color", .display_name = "Horizon Color", .field_type = .color, .tooltip = "Gradient: the sky at eye level. Fog of the same colour melts into it." },
    .{ .name = "ground_color", .display_name = "Ground Color", .field_type = .color, .tooltip = "Gradient: below the horizon, which the underside of everything reflects." },
    .{ .name = "hdri", .display_name = "HDRI", .field_type = .string, .len_field = "hdri_len", .tooltip = "Hdri: a Radiance .hdr panorama under assets/, e.g. assets/skies/dusk.hdr." },
    .{ .name = "hdri_rotation", .display_name = "HDRI Rotation", .field_type = .float, .min = -360.0, .max = 360.0, .speed = 1.0, .tooltip = "Hdri: turns the panorama about the vertical axis, in degrees." },
    .{ .name = "sky_intensity", .display_name = "Sky Intensity", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.05, .tooltip = "Multiplies the whole sky: what you see, the light it throws and its reflections." },
    .{ .name = "ambient_intensity", .display_name = "Ambient Intensity", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.05, .tooltip = "Multiplies the soft light the sky throws on every surface. 0 leaves only the lights." },
    .{ .name = "reflection_intensity", .display_name = "Reflection Intensity", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.05, .tooltip = "Multiplies the sky's reflection in shiny and metal surfaces. 0 turns reflections off." },
    .{ .name = "fog", .display_name = "Fog", .field_type = .enum_field, .tooltip = "none, linear (from Fog Start to Fog End) or exponential (Fog Density per metre)." },
    .{ .name = "fog_color", .display_name = "Fog Color", .field_type = .color, .tooltip = "The colour far things fade to. Match the horizon for a seamless distance." },
    .{ .name = "fog_start", .display_name = "Fog Start", .field_type = .float, .min = 0.0, .max = 100000.0, .speed = 0.5, .tooltip = "Linear fog: metres from the camera where it begins." },
    .{ .name = "fog_end", .display_name = "Fog End", .field_type = .float, .min = 0.0, .max = 100000.0, .speed = 0.5, .tooltip = "Linear fog: metres from the camera where it is complete. Must be past Fog Start." },
    .{ .name = "fog_density", .display_name = "Fog Density", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.001, .tooltip = "Exponential fog: how much it thickens per metre. 0.02 hides things ~150 m away." },
    .{ .name = "fog_height", .display_name = "Fog Height", .field_type = .float, .min = -100000.0, .max = 100000.0, .speed = 0.1, .tooltip = "Exponential fog: the height in metres at which it has Fog Density." },
    .{ .name = "fog_height_falloff", .display_name = "Fog Height Falloff", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Exponential fog: how fast it thins going up, per metre. 0 is the same at every height." },
    .{ .name = "shadow_quality", .display_name = "Shadow Quality", .field_type = .enum_field, .tooltip = "The sun's shadow: low (1024², one tap), medium (2048², 3x3 filter) or high (4096², 3x3 filter)." },
    .{ .name = "shadow_memory", .display_name = "Shadow Memory", .field_type = .int, .min = 0.0, .max = 4096.0, .speed = 1, .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "How many megabytes of graphics memory shadows may use to draw faster while something moves among many things that stand still. The picture is the same with less. 0 uses none." },
    .{ .name = "shadow_lights", .display_name = "Shadow Lights", .field_type = .int, .min = 0.0, .max = 64.0, .speed = 1, .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "How many lamps and spot lights can have a shadow at once, up to 64. The ones that matter most in the picture come first. 0 is eight of each, or up to 16 in all where light bounces and the scene has more." },
    .{ .name = "contact_shadows", .display_name = "Contact Shadows", .field_type = .float, .min = 0.0, .max = 5.0, .speed = 0.01, .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "Small shadows where things touch, such as under a cup on a table: how many metres they reach. 0.3 suits a room, 0 is off." },
    .{ .name = "time_of_day", .display_name = "Time of Day", .field_type = .float, .min = 0.0, .max = 24.0, .speed = 0.05, .tooltip = "Atmosphere: the hour that places the sun. 6 rises in +X, 12 is overhead at the top of the world, 18 sets." },
    .{ .name = "day_length", .display_name = "Day Length", .field_type = .float, .min = 0.0, .max = 86400.0, .speed = 1.0, .tooltip = "Atmosphere: seconds a whole day takes while playing. 0 holds the clock." },
    .{ .name = "sun_tilt", .display_name = "Sun Tilt", .field_type = .float, .min = -89.0, .max = 89.0, .speed = 0.5, .tooltip = "Atmosphere: degrees the sun's path leans from straight overhead, toward +Z." },
    .{ .name = "sun_intensity", .display_name = "Sun Intensity", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.5, .tooltip = "Atmosphere: how bright the sunlight the air scatters is." },
    .{ .name = "atmosphere_height", .display_name = "Atmosphere Height", .field_type = .float, .min = 0.0, .max = 1000000.0, .speed = 1.0, .tooltip = "Atmosphere: metres of air over the planet's ground. 0 is a tenth of its radius (60 km with no planet)." },
    .{ .name = "atmosphere_density", .display_name = "Atmosphere Density", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.05, .tooltip = "Atmosphere: above 1 thickens the air, below thins it." },
    .{ .name = "bounced_light", .display_name = "Bounced Light", .field_type = .enum_field, .presentation = true, .omit_default = true, .since = "1.1.0", .tooltip = "Light goes on from surface to surface, live, without lightmaps or a ray tracing card. Turn it on for rooms, caves and streets, and give each a window or a lamp: they get only the light that comes in. Costs GPU time, and GPU memory: at low about 100 MB in Full HD, at high 180, in 4K 380." },
    .{ .name = "air", .display_name = "Air", .field_type = .bool, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Air", .tooltip = "Fog in depth that light shines through: shafts of sun, cones under lamps. FogVolumes add to it." },
    .{ .name = "air_density", .display_name = "Air Density", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.001, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Air", .tooltip = "Fog per metre at and below Air Height. 0.02 is haze, 0.1 thick fog." },
    .{ .name = "air_color", .display_name = "Air Color", .field_type = .color, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Air", .tooltip = "What the fog scatters. White keeps the colour of the light in it." },
    .{ .name = "air_height", .display_name = "Air Height", .field_type = .float, .min = -100000.0, .max = 100000.0, .speed = 0.1, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Air", .tooltip = "The height in metres up to which the fog is even; above, it thins." },
    .{ .name = "air_height_falloff", .display_name = "Air Height Falloff", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.005, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Air", .tooltip = "How fast the fog thins above Air Height, per metre. 0 never thins, and hides the sky." },
    .{ .name = "air_anisotropy", .display_name = "Air Anisotropy", .field_type = .float, .min = -0.9, .max = 0.9, .speed = 0.01, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Air", .tooltip = "How much light goes on ahead: 0 all around, 0.8 a bright halo toward the light." },
    .{ .name = "air_distance", .display_name = "Air Distance", .field_type = .float, .min = 1.0, .max = 2000.0, .speed = 1.0, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Air", .tooltip = "How far ahead shadows and lamps shine through the fog, in metres. Nearer is finer." },
    .{ .name = "air_ambient", .display_name = "Air Ambient", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.05, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Air", .tooltip = "Multiplies the sky's light in the fog." },
    .{ .name = "air_light", .display_name = "Air Light", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.05, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Air", .tooltip = "Multiplies the sun's and the lamps' light in the fog." },
    .{ .name = "air_noise", .display_name = "Air Noise", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Air", .tooltip = "How ragged the fog is: 0 even, 1 with clear gaps." },
    .{ .name = "air_noise_size", .display_name = "Air Noise Size", .field_type = .float, .min = 0.1, .max = 10000.0, .speed = 0.1, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Air", .tooltip = "Metres across one patch of the noise." },
    .{ .name = "air_wind", .display_name = "Air Wind", .field_type = .vec3, .speed = 0.05, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Air", .tooltip = "Metres a second the noise drifts." },
    .{ .name = "atmosphere_model", .display_name = "Atmosphere Model", .field_type = .enum_field, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Full sky", .tooltip = "Atmosphere: simple, or full: true dusk and dawn, haze before far hills, a moon and stars." },
    .{ .name = "aerial_perspective", .display_name = "Aerial Perspective", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.05, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Full sky", .tooltip = "Full sky: how strong the haze in front of far things is." },
    .{ .name = "sun_size", .display_name = "Sun Size", .field_type = .float, .min = 0.05, .max = 20.0, .speed = 0.01, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Full sky", .tooltip = "Full sky: degrees across the sun and the moon. 0.53 is the real one." },
    .{ .name = "moon_phase", .display_name = "Moon Phase", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Full sky", .tooltip = "Full sky: 0 new, 0.25 half, 0.5 full (rises as the sun sets), 0.75 half." },
    .{ .name = "moon_intensity", .display_name = "Moon Intensity", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.05, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Full sky", .tooltip = "Full sky: multiplies the moonlight and the moon's face." },
    .{ .name = "stars", .display_name = "Stars", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.05, .omit_default = true, .since = "1.1.0", .presentation = true, .section = "Full sky", .tooltip = "Full sky: how bright the stars are. 0 shows none." },
};

pub const meta = component_meta.describe(Environment, .{
    .name = "Environment",
    .category = "Rendering",
    .description = "The scene's sky (colour, gradient, HDRI or atmosphere; atmosphere_model full has a true sunset), its light and reflections, fog, air that light shines through (god rays), and sun shadows. One per scene.",
    .also = "background weather day night sun ambient",
}, &fields);

// ─── Finding it ─────────────────────────────────────────────────────────────

/// The entity carrying the scene's `Environment`, or null. Always the lowest
/// id, so a scene that (wrongly) has two renders the same way on every run.
pub fn owner(world: *const World) ?Entity {
    var found: ?Entity = null;
    for (world.entitiesWith(Environment)) |entity| {
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

/// How many `Environment` components the world holds (`zigame check` warns
/// past one).
pub fn count(world: *const World) usize {
    return world.entitiesWith(Environment).len;
}

/// The scene's environment, read-only, or null when it has none.
pub fn active(world: *const World) ?*const Environment {
    const entity = owner(world) orelse return null;
    return world.getComponent(entity, Environment);
}

test {
    _ = @import("environment_tests.zig");
}
