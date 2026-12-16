//! **The atmosphere sky** (docs/RENDERING.md → "Atmosphere"): an `Environment`
//! whose `sky` is `atmosphere` is the light a planet's air scatters — blue
//! overhead, pale at the horizon, red where the sun sets, black past the top
//! of the air from orbit with a glowing limb — from one single-scattering
//! model (Rayleigh and Mie, after Nishita), and a sun that moves with a day.
//!
//! **The air wraps the scene's first `Planet`** (the lowest id): its ground
//! is the planet's nominal radius and its top `atmosphere_height` above it
//! (0 is a tenth of the radius). A scene with no planet stands on an
//! earth-sized one, 6,360 km across with 60 km of air, whose ground is y = 0.
//! The scattering is scaled to the air's thickness — earth's coefficients
//! times 60 km over the thickness — so a 60 m sky over a 240 m planet reads
//! like earth's from its ground, and `atmosphere_density` thins or thickens
//! it.
//!
//! **The day.** `time_of_day` (hours) places the sun: 6 rises in +X, 12 is
//! overhead at the top of the world (+Y), 18 sets in −X, 0 is under the
//! world; `sun_tilt` leans that path toward +Z. While playing, the tick moves
//! the clock by 24 hours every `day_length` seconds (`advanceDay`, f32
//! arithmetic in the tick: part of the simulation, the same on every peer).
//! The renderer re-aims the scene's first directional light at the sun and
//! reddens and dims it by the air between the camera and the sun — no
//! component is written for that, so the scene file keeps what the person
//! set.
//!
//! This file is the CPU half and the reference: `radiance` is
//! `shaders/environment.wgsl`'s `atmosphere_radiance` line for line, and the
//! image-based lighting is built from the gradient it gives at the camera
//! (`gradientAt`), so what a metal sphere reflects is the sky behind it.
//! Pure Zig, core tier: `@sqrt`, `@exp` and the arithmetic, nothing else.
const std = @import("std");
const components = @import("../components/mod.zig");
const sky = @import("sky.zig");

const Environment = components.Environment;
const Vec3 = [3]f32;

/// Earth's air: the reference every sky here is scaled from.
pub const earth_ground_radius: f32 = 6_360_000;
pub const earth_thickness: f32 = 60_000;
const earth_rayleigh = Vec3{ 5.802e-6, 13.558e-6, 33.1e-6 };
const earth_rayleigh_height: f32 = 8_000;
const earth_mie: f32 = 3.996e-6;
/// Mie extinction over scattering (a little is absorbed).
const mie_extinction_ratio: f32 = 1.11;
const earth_mie_height: f32 = 1_200;
const mie_g: f32 = 0.8;
/// The night: a floor of light the sky never goes below (starlight).
pub const night_floor = Vec3{ 0.0015, 0.002, 0.005 };

/// A planet's air, as a share of its radius, when `atmosphere_height` is 0.
/// Thin enough that a low sun crosses several thicknesses of it — what
/// makes a sunset red on a small world — and thick enough to glow at the
/// limb from orbit.
pub const default_thickness: f32 = 0.1;

/// Samples along a view ray, and along each sample's ray to the sun.
pub const view_samples: u32 = 16;
pub const light_samples: u32 = 4;

/// Everything one frame's sky needs: the camera over the planet and the sun.
pub const Frame = struct {
    /// The camera relative to the planet's centre, metres.
    camera: Vec3,
    ground_radius: f32,
    top_radius: f32,
    /// Scattering per metre at the ground (already scaled and densified).
    rayleigh: Vec3,
    mie: f32,
    rayleigh_height: f32,
    mie_height: f32,
    /// Unit vector toward the sun.
    sun: Vec3,
    sun_intensity: f32,

    /// The frame for `environment` seen from `camera` (world space), over
    /// the planet centred at `planet_center` with `planet_radius` — or, with
    /// no planet, over an earth-sized one whose ground is y = 0.
    pub fn of(environment: *const Environment, camera: Vec3, planet: ?Planet) Frame {
        const density = std.math.clamp(finite(environment.atmosphere_density, 1), 0, 100);
        var ground_radius: f32 = earth_ground_radius;
        var thickness: f32 = earth_thickness;
        var centre = Vec3{ 0, -earth_ground_radius, 0 };
        if (planet) |world| {
            ground_radius = @max(finite(world.radius, 1), 1);
            const height = finite(environment.atmosphere_height, 0);
            thickness = if (height > 0) height else ground_radius * default_thickness;
            centre = world.center;
        } else if (finite(environment.atmosphere_height, 0) > 0) {
            thickness = environment.atmosphere_height;
        }
        thickness = std.math.clamp(thickness, 1, 1_000_000);
        const shrink = earth_thickness / thickness;
        return .{
            .camera = .{ camera[0] - centre[0], camera[1] - centre[1], camera[2] - centre[2] },
            .ground_radius = ground_radius,
            .top_radius = ground_radius + thickness,
            .rayleigh = .{ earth_rayleigh[0] * shrink * density, earth_rayleigh[1] * shrink * density, earth_rayleigh[2] * shrink * density },
            .mie = earth_mie * shrink * density,
            .rayleigh_height = earth_rayleigh_height / shrink,
            .mie_height = earth_mie_height / shrink,
            .sun = sunDirection(environment.time_of_day, environment.sun_tilt),
            .sun_intensity = std.math.clamp(finite(environment.sun_intensity, 20), 0, 1000),
        };
    }

    /// What the scattered light along `direction` adds up to (linear
    /// radiance, before `sky_intensity`). `environment.wgsl`'s
    /// `atmosphere_radiance`, line for line.
    pub fn radiance(self: *const Frame, direction: Vec3) Vec3 {
        const view = normalize(direction) orelse return night_floor;
        const top = intersectSphere(self.camera, view, self.top_radius) orelse return night_floor;
        var start = @max(top[0], 0);
        var end = top[1];
        if (end <= 0) return night_floor;
        if (intersectSphere(self.camera, view, self.ground_radius)) |ground| {
            if (ground[0] > 0) end = @min(end, ground[0]);
        }
        if (end <= start) start = end;
        const step = (end - start) / @as(f32, @floatFromInt(view_samples));
        var rayleigh_sum = Vec3{ 0, 0, 0 };
        var mie_sum = Vec3{ 0, 0, 0 };
        var depth_rayleigh: f32 = 0;
        var depth_mie: f32 = 0;
        const mu = dot(view, self.sun);
        for (0..view_samples) |index| {
            const t = start + (@as(f32, @floatFromInt(index)) + 0.5) * step;
            const point = add(self.camera, scale(view, t));
            const height = length(point) - self.ground_radius;
            const density_rayleigh = @exp(-height / self.rayleigh_height) * step;
            const density_mie = @exp(-height / self.mie_height) * step;
            depth_rayleigh += density_rayleigh;
            depth_mie += density_mie;
            const light = self.lightDepth(point) orelse continue;
            var attenuation: Vec3 = undefined;
            for (0..3) |channel| {
                const optical = self.rayleigh[channel] * (depth_rayleigh + light[0]) + self.mie * mie_extinction_ratio * (depth_mie + light[1]);
                attenuation[channel] = @exp(-optical);
            }
            for (0..3) |channel| {
                rayleigh_sum[channel] += density_rayleigh * attenuation[channel];
                mie_sum[channel] += density_mie * attenuation[channel];
            }
        }
        const phase_rayleigh = 3.0 / (16.0 * std.math.pi) * (1 + mu * mu);
        const g2 = mie_g * mie_g;
        const denominator = @max(1 + g2 - 2 * mie_g * mu, 1e-4);
        const phase_mie = 3.0 / (8.0 * std.math.pi) * ((1 - g2) * (1 + mu * mu)) / ((2 + g2) * denominator * @sqrt(denominator));
        var out: Vec3 = undefined;
        for (0..3) |channel| {
            const scattered = self.sun_intensity * (self.rayleigh[channel] * phase_rayleigh * rayleigh_sum[channel] + self.mie * phase_mie * mie_sum[channel]);
            out[channel] = scattered + night_floor[channel];
        }
        return out;
    }

    /// Optical depths (Rayleigh, Mie) from `point` to the top of the air
    /// toward the sun, or null when the planet is in the way.
    fn lightDepth(self: *const Frame, point: Vec3) ?[2]f32 {
        if (intersectSphere(point, self.sun, self.ground_radius)) |ground| {
            if (ground[0] > 0) return null;
        }
        const top = intersectSphere(point, self.sun, self.top_radius) orelse return .{ 0, 0 };
        const reach = @max(top[1], 0);
        const step = reach / @as(f32, @floatFromInt(light_samples));
        var depth = [2]f32{ 0, 0 };
        for (0..light_samples) |index| {
            const t = (@as(f32, @floatFromInt(index)) + 0.5) * step;
            const sample = add(point, scale(self.sun, t));
            const height = length(sample) - self.ground_radius;
            depth[0] += @exp(-height / self.rayleigh_height) * step;
            depth[1] += @exp(-height / self.mie_height) * step;
        }
        return depth;
    }

    /// The sunlight that reaches the camera through the air, per channel,
    /// 0 when the planet hides the sun — relative to the sun straight over
    /// the camera, so a noon sun keeps the light's own colour and a setting
    /// one turns it red.
    pub fn sunlight(self: *const Frame) Vec3 {
        const through = self.transmittance(self.camera) orelse return .{ 0, 0, 0 };
        // The same air with the sun straight over the camera, where it is.
        var zenith_frame = self.*;
        zenith_frame.camera = .{ 0, @max(length(self.camera), self.ground_radius + 0.5), 0 };
        zenith_frame.sun = .{ 0, 1, 0 };
        const noon = zenith_frame.transmittance(zenith_frame.camera) orelse Vec3{ 1, 1, 1 };
        var out: Vec3 = undefined;
        for (0..3) |channel| out[channel] = std.math.clamp(through[channel] / @max(noon[channel], 1e-6), 0, 1.5);
        return out;
    }

    /// Transmittance from `point` to the sun, or null when the planet hides it.
    fn transmittance(self: *const Frame, point: Vec3) ?Vec3 {
        const depth = self.lightDepth(point) orelse return null;
        var out: Vec3 = undefined;
        for (0..3) |channel| out[channel] = @exp(-(self.rayleigh[channel] * depth[0] + self.mie * mie_extinction_ratio * depth[1]));
        return out;
    }

    /// The sky as a gradient at the camera — zenith along the camera's up,
    /// the horizon the mean of four level directions, the ground a dim share
    /// of the horizon — what the image-based lighting is built from.
    pub fn gradientAt(self: *const Frame) sky.Gradient {
        const up = normalize(self.camera) orelse Vec3{ 0, 1, 0 };
        const tangents = tangentsOf(up);
        const zenith = self.radiance(up);
        var horizon = Vec3{ 0, 0, 0 };
        const level = [4]Vec3{ tangents[0], scale(tangents[0], -1), tangents[1], scale(tangents[1], -1) };
        for (level) |direction| {
            // A touch above level: exactly level grazes the ground sphere.
            const probe = self.radiance(add(direction, scale(up, 0.05)));
            for (0..3) |channel| horizon[channel] += probe[channel] * 0.25;
        }
        return .{
            .zenith = zenith,
            .horizon = horizon,
            .ground = .{ horizon[0] * 0.25, horizon[1] * 0.25, horizon[2] * 0.25 },
        };
    }
};

/// Where a sky's air sits: the planet it wraps.
pub const Planet = struct {
    center: Vec3,
    radius: f32,
};

/// The unit vector toward the sun at `hours` (0…24) with the path leaned
/// `tilt_degrees` toward +Z: 6 rises in +X, 12 is overhead, 18 sets in −X.
pub fn sunDirection(hours: f32, tilt_degrees: f32) Vec3 {
    const time = @mod(finite(hours, 12), 24);
    const angle = time / 24 * (2 * std.math.pi);
    const tilt = std.math.clamp(finite(tilt_degrees, 0), -89, 89) * (std.math.pi / 180.0);
    const x = @sin(angle);
    const y = -@cos(angle);
    return .{ x, y * @cos(tilt), y * @sin(tilt) };
}

/// **The day passes**: the scene's `Environment` clock moves 24 hours every
/// `day_length` seconds (0 holds it). Called from the tick while playing.
pub fn advanceDay(world: *@import("../ecs/world.zig").World, dt: f32) void {
    const entity = components.environment_mod.owner(world) orelse return;
    const environment = world.getComponent(entity, Environment) orelse return;
    const length_seconds = environment.day_length;
    if (!(length_seconds > 0) or !std.math.isFinite(length_seconds)) return;
    const live = world.getComponentMut(entity, Environment) orelse return;
    const next = finite(live.time_of_day, 12) + dt * 24 / length_seconds;
    live.time_of_day = @mod(next, 24);
}

/// A number, or `fallback` when it is NaN or infinite.
fn finite(value: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) value else fallback;
}

/// The two distances along a ray from `origin` in unit `direction` where it
/// crosses a sphere of `radius` about zero, nearest first; null on a miss.
pub fn intersectSphere(origin: Vec3, direction: Vec3, radius: f32) ?[2]f32 {
    const b = dot(origin, direction);
    const c = dot(origin, origin) - radius * radius;
    const discriminant = b * b - c;
    if (discriminant < 0) return null;
    const root = @sqrt(discriminant);
    return .{ -b - root, -b + root };
}

fn tangentsOf(normal: Vec3) [2]Vec3 {
    const helper: Vec3 = if (@abs(normal[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 0, 1 };
    const t1 = normalize(cross(helper, normal)) orelse Vec3{ 1, 0, 0 };
    return .{ t1, cross(normal, t1) };
}

fn add(a: Vec3, b: Vec3) Vec3 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn scale(a: Vec3, factor: f32) Vec3 {
    return .{ a[0] * factor, a[1] * factor, a[2] * factor };
}

fn dot(a: Vec3, b: Vec3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn length(a: Vec3) f32 {
    return @sqrt(dot(a, a));
}

fn normalize(a: Vec3) ?Vec3 {
    const len = length(a);
    if (!(len > 1e-9)) return null;
    return scale(a, 1 / len);
}

test {
    _ = @import("atmosphere_tests.zig");
}
