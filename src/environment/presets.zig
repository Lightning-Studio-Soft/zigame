//! **Sun presets** — noon, sunset and night as plain component values
//! (docs/RENDERING.md → "Environment").
//!
//! A preset is not a mode the renderer remembers. `apply` writes numbers into
//! the scene's `Environment` (the sky, the ambient and reflection strengths,
//! the fog's colour) and into its sun — the first directional `Light`, turned
//! by its `Transform` — and after that the scene file says exactly what the
//! preset did: a person can tweak one value, `zigame check` reads it back, a
//! diff shows it. What a preset leaves alone is equally deliberate: the fog's
//! mode and distances, the shadow quality, an HDRI path, and the sun's own
//! position and shadow switch are the person's choices, not the time of day's.
//!
//! A scene with no `Environment` gets one on a new entity called
//! `Environment`; a scene with no directional light gets a `Sun`.
const std = @import("std");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Environment = components.Environment;
const Vec = math.Vec;

/// The times of day a person can pick with one click.
pub const Preset = enum(u8) {
    noon = 0,
    sunset = 1,
    night = 2,

    /// The preset called `name` (`noon`, `sunset`, `night`), or null.
    pub fn fromName(name: []const u8) ?Preset {
        return std.meta.stringToEnum(Preset, name);
    }
};

/// Every preset's name, in the order the drawer shows them.
pub const names = [_][]const u8{ "noon", "sunset", "night" };

/// What one preset sets.
pub const Values = struct {
    zenith: Vec,
    horizon: Vec,
    ground: Vec,
    fog_color: Vec,
    sky_intensity: f32,
    ambient_intensity: f32,
    reflection_intensity: f32,
    /// Degrees above the horizon the sun (or moon) stands.
    sun_elevation: f32,
    /// Degrees about +Y from straight ahead (-Z) to where the sun stands,
    /// counter-clockwise seen from above: 90 is on the left (-X).
    sun_azimuth: f32,
    sun_color: Vec,
    sun_intensity: f32,
};

/// The numbers behind each preset.
pub fn values(preset: Preset) Values {
    return switch (preset) {
        // High sun, blue sky, crisp white light.
        .noon => .{
            .zenith = .{ 0.06, 0.16, 0.45, 1 },
            .horizon = .{ 0.32, 0.40, 0.52, 1 },
            .ground = .{ 0.10, 0.09, 0.08, 1 },
            .fog_color = .{ 0.32, 0.40, 0.52, 1 },
            .sky_intensity = 1,
            .ambient_intensity = 1,
            .reflection_intensity = 1,
            .sun_elevation = 60,
            .sun_azimuth = 150,
            .sun_color = .{ 1.0, 0.96, 0.90, 1 },
            .sun_intensity = 2.5,
        },
        // A low orange sun behind the scene on the left, a warm horizon under
        // a deepening sky, long shadows reaching toward the camera.
        .sunset => .{
            .zenith = .{ 0.10, 0.12, 0.30, 1 },
            .horizon = .{ 1.00, 0.45, 0.18, 1 },
            .ground = .{ 0.10, 0.07, 0.06, 1 },
            .fog_color = .{ 0.90, 0.45, 0.25, 1 },
            .sky_intensity = 1,
            .ambient_intensity = 1,
            .reflection_intensity = 1,
            .sun_elevation = 8,
            .sun_azimuth = 50,
            .sun_color = .{ 1.0, 0.55, 0.25, 1 },
            .sun_intensity = 2,
        },
        // A pale blue moon over a near-black sky.
        .night => .{
            .zenith = .{ 0.004, 0.006, 0.02, 1 },
            .horizon = .{ 0.02, 0.03, 0.06, 1 },
            .ground = .{ 0.01, 0.01, 0.015, 1 },
            .fog_color = .{ 0.02, 0.03, 0.06, 1 },
            .sky_intensity = 1,
            .ambient_intensity = 1,
            .reflection_intensity = 1,
            .sun_elevation = 40,
            .sun_azimuth = 210,
            .sun_color = .{ 0.55, 0.65, 1.0, 1 },
            .sun_intensity = 0.35,
        },
    };
}

/// The way the light travels (from the sun toward the ground) for a sun at
/// `elevation` degrees above the horizon and `azimuth` degrees about +Y from
/// straight ahead.
pub fn sunDirection(elevation: f32, azimuth: f32) Vec {
    const up = math.toRadians(elevation);
    const around = math.toRadians(azimuth);
    // Where the sun stands, seen from the origin: -Z turned `around` about +Y
    // (so 90 is -X), raised `up` above the horizon.
    const toward_sun = math.vec3(-@sin(around) * @cos(up), @sin(up), -@cos(around) * @cos(up));
    return -toward_sun;
}

/// A rotation whose forward (-Z, what a directional `Light` shines along)
/// points along unit `direction`. The shortest arc from -Z, so the roll is
/// whatever that gives — a directional light has no roll to speak of.
pub fn rotationToward(direction: Vec) Vec {
    const from = math.vec3_forward;
    const to = math.normalize3(direction);
    const cosine = math.dot3(from, to)[0];
    if (cosine < -0.9999) {
        // Straight back: half a turn about +Y.
        return math.quatFromNormAxisAngle(math.vec3_up, std.math.pi);
    }
    const axis = math.cross3(from, to);
    const quat = math.vec4(axis[0], axis[1], axis[2], 1.0 + cosine);
    const length = @sqrt(quat[0] * quat[0] + quat[1] * quat[1] + quat[2] * quat[2] + quat[3] * quat[3]);
    // `+ 0` turns a -0 lane into 0, so a scene file never says `-0`.
    return quat / math.splat(length) + math.splat(0);
}

/// What `apply` touched, so the caller can say so.
pub const Applied = struct {
    environment: Entity,
    sun: Entity,
    /// True when `apply` had to make the entity.
    created_environment: bool,
    created_sun: bool,
};

/// Write `preset` into the scene: the `Environment` (made if missing) and
/// the first directional light (made if missing).
pub fn apply(world: *World, preset: Preset) !Applied {
    const chosen = values(preset);
    var created_environment = false;
    const environment_entity = components.environment_mod.owner(world) orelse blk: {
        const entity = try world.createNamedEntity("Environment");
        try world.setComponent(entity, Environment, .{});
        created_environment = true;
        break :blk entity;
    };
    const environment = world.getComponentMut(environment_entity, Environment).?;
    environment.sky = .gradient;
    environment.zenith_color = chosen.zenith;
    environment.horizon_color = chosen.horizon;
    environment.ground_color = chosen.ground;
    environment.fog_color = chosen.fog_color;
    environment.sky_intensity = chosen.sky_intensity;
    environment.ambient_intensity = chosen.ambient_intensity;
    environment.reflection_intensity = chosen.reflection_intensity;

    var created_sun = false;
    const sun = firstDirectional(world) orelse blk: {
        const entity = try world.createNamedEntity("Sun");
        try world.setComponent(entity, Transform, Transform.ident.translate(math.vec3(0, 10, 0)));
        try world.setComponent(entity, components.LightComponent, .{ .kind = .directional });
        created_sun = true;
        break :blk entity;
    };
    if (world.getComponent(sun, Transform) == null) try world.setComponent(sun, Transform, Transform.ident);
    // The WORLD rotation is what shines; a sun parented to something turned
    // gets the local rotation that lands it there.
    var wanted = world_matrices.transformOf(world, sun);
    wanted.rotation = rotationToward(sunDirection(chosen.sun_elevation, chosen.sun_azimuth));
    const local = world_matrices.localOf(world, sun, wanted);
    const transform = world.getComponentMut(sun, Transform).?;
    transform.rotation = local.rotation;
    const light = world.getComponentMut(sun, components.LightComponent).?;
    light.color = chosen.sun_color;
    light.intensity = chosen.sun_intensity;

    return .{
        .environment = environment_entity,
        .sun = sun,
        .created_environment = created_environment,
        .created_sun = created_sun,
    };
}

/// The lowest-id entity whose `Light` is directional — the one a preset turns.
pub fn firstDirectional(world: *const World) ?Entity {
    var found: ?Entity = null;
    for (world.entitiesWith(components.LightComponent)) |entity| {
        const light = world.getComponent(entity, components.LightComponent) orelse continue;
        if (light.kind != .directional) continue;
        if (found == null or entity < found.?) found = entity;
    }
    return found;
}

test {
    _ = @import("presets_tests.zig");
}
