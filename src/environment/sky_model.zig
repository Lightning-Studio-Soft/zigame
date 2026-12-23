//! **The full sky** (docs/RENDERING.md → "The full sky"): the tables and the
//! arithmetic behind `Environment.atmosphere_model = full`. Light that bounced
//! in the air more than once is part of it, which is what keeps a horizon
//! bright, a dusk blue and the side away from the sun lit.
//!
//! After S. Hillaire, "A Scalable and Production Ready Sky and Atmosphere
//! Rendering Technique" (EGSR 2020), with E. Bruneton and F. Neyret's mapping
//! of the transmittance table ("Precomputed Atmospheric Scattering", 2008):
//!
//! - **`transmittance`**: the share of light that crosses the air from a height
//!   along a direction;
//! - **`scattering`**: for a height and a sun, what every further bounce adds
//!   for one unit of scattering, taken as the same in all directions.
//!
//! Neither depends on where the camera or the sun stands, so they are built
//! once for a kind of air (`Tables.build`) and the same numbers go to the GPU,
//! where `shaders/sky_model.wgsl` walks a view ray line for line as
//! `Sky.radiance` does here. The image-based lighting is built from this half,
//! so what a metal ball mirrors is the sky behind it.
//!
//! **The moon** goes round once in 24 hours, `moon_phase` of a day behind the
//! sun: 0 is a new moon beside it, 0.5 a full one that rises as it sets.
//! Pure Zig, core tier.
const std = @import("std");
const components = @import("../components/mod.zig");
const atmosphere = @import("atmosphere.zig");

const Environment = components.Environment;
const Vec3 = [3]f32;
const pi = std.math.pi;

/// Ozone's absorption at its thickest, per metre: what keeps a dusk blue.
const earth_ozone = Vec3{ 0.650e-6, 1.881e-6, 0.085e-6 };
const earth_ozone_height: f32 = 25_000;
const earth_ozone_spread: f32 = 15_000;
const mie_extinction_ratio: f32 = 1.11;
const mie_g: f32 = 0.8;
/// The share of light the ground sends back up into the air.
const ground_albedo: f32 = 0.2;
/// Samples along a view ray.
pub const view_samples: u32 = 16;
/// Half the sun's and the moon's real width, in radians.
pub const disc_radius: f32 = 0.004675;
/// What a full moon gives for each unit the sun does, at `moon_intensity` 1:
/// far over the real four hundred thousandth, for a night one can play in.
pub const moon_share: f32 = 0.025;

/// The air's shape alone: what the tables depend on.
pub const Air = struct {
    ground: f32,
    top: f32,
    rayleigh: Vec3,
    mie: f32,
    rayleigh_height: f32,
    mie_height: f32,
    ozone: Vec3,
    ozone_height: f32,
    ozone_spread: f32,

    pub fn of(frame: *const atmosphere.Frame) Air {
        const stretch = (frame.top_radius - frame.ground_radius) / atmosphere.earth_thickness;
        // Density and stretch, as the frame already holds them.
        const scaled = frame.rayleigh[2] / 33.1e-6;
        return .{
            .ground = frame.ground_radius,
            .top = frame.top_radius,
            .rayleigh = frame.rayleigh,
            .mie = frame.mie,
            .rayleigh_height = frame.rayleigh_height,
            .mie_height = frame.mie_height,
            .ozone = .{ earth_ozone[0] * scaled, earth_ozone[1] * scaled, earth_ozone[2] * scaled },
            .ozone_height = earth_ozone_height * stretch,
            .ozone_spread = earth_ozone_spread * stretch,
        };
    }

    pub fn thickness(self: *const Air) f32 {
        return self.top - self.ground;
    }

    pub fn at(self: *const Air, height: f32) Medium {
        const above = @max(height, 0);
        const thin = @exp(-above / self.rayleigh_height);
        const haze = @exp(-above / self.mie_height) * self.mie;
        const ozone = @max(1 - @abs(above - self.ozone_height) / self.ozone_spread, 0);
        var out: Medium = .{ .rayleigh = undefined, .mie = haze, .extinction = undefined };
        for (0..3) |channel| {
            out.rayleigh[channel] = self.rayleigh[channel] * thin;
            out.extinction[channel] = out.rayleigh[channel] + haze * mie_extinction_ratio + self.ozone[channel] * ozone;
        }
        return out;
    }
};

const Medium = struct {
    rayleigh: Vec3,
    mie: f32,
    extinction: Vec3,
};

pub const Tables = struct {
    pub const transmittance_width = 128;
    pub const transmittance_height = 32;
    pub const scattering_side = 32;

    air: Air,
    transmittance: [transmittance_width * transmittance_height]Vec3,
    scattering: [scattering_side * scattering_side]Vec3,

    /// A few milliseconds of arithmetic, in place: some 60 KB.
    pub fn build(self: *Tables, air: Air) void {
        self.air = air;
        for (0..transmittance_height) |row| for (0..transmittance_width) |column| {
            const place = placeOf(&air, share(column, transmittance_width), share(row, transmittance_height));
            self.transmittance[row * transmittance_width + column] = walkOut(&air, place.height, place.cosine);
        };
        for (0..scattering_side) |row| for (0..scattering_side) |column| {
            const sun_cosine = share(column, scattering_side) * 2 - 1;
            const height = @max(share(row, scattering_side), 1e-4) * air.thickness();
            self.scattering[row * scattering_side + column] = self.bounces(height, sun_cosine);
        };
    }

    /// The share of light that crosses the air from `height` along a direction
    /// whose cosine with straight up is `cosine`, past the ground's edge or not.
    pub fn through(self: *const Tables, height: f32, cosine: f32) Vec3 {
        const at = transmittanceAt(&self.air, height, cosine);
        return sampled(&self.transmittance, transmittance_width, transmittance_height, at);
    }

    /// The same toward the sun or the moon: 0 once the ground hides the whole
    /// disc, and part of it while it sets.
    pub fn disc(self: *const Tables, height: f32, cosine: f32) Vec3 {
        const seen = discShown(&self.air, height, cosine);
        if (seen <= 0) return .{ 0, 0, 0 };
        return scale(self.through(height, cosine), seen);
    }

    pub fn bounced(self: *const Tables, height: f32, sun_cosine: f32) Vec3 {
        return sampled(&self.scattering, scattering_side, scattering_side, .{ sun_cosine * 0.5 + 0.5, height / self.air.thickness() });
    }

    /// One texel of `scattering`: light once scattered, gathered from all
    /// around, and the share of it each further bounce hands on, summed to
    /// infinity as a geometric series.
    fn bounces(self: *const Tables, height: f32, sun_cosine: f32) Vec3 {
        const turns = 8;
        const steps = 16;
        const air = &self.air;
        const eye = Vec3{ 0, air.ground + height, 0 };
        const sun = Vec3{ @sqrt(@max(1 - sun_cosine * sun_cosine, 0)), sun_cosine, 0 };
        var light: Vec3 = .{ 0, 0, 0 };
        var handed: Vec3 = .{ 0, 0, 0 };
        for (0..turns) |ring| for (0..turns) |spoke| {
            const cosine = 1 - (@as(f32, @floatFromInt(ring)) + 0.5) / turns * 2;
            const sine = @sqrt(@max(1 - cosine * cosine, 0));
            const angle = (@as(f32, @floatFromInt(spoke)) + 0.5) / turns * 2 * pi;
            const direction = Vec3{ sine * @cos(angle), cosine, sine * @sin(angle) };
            const span = rayThrough(air, eye, direction) orelse continue;
            const step = (span.end - span.start) / steps;
            var passed: Vec3 = .{ 1, 1, 1 };
            for (0..steps) |index| {
                const point = add(eye, scale(direction, span.start + (@as(f32, @floatFromInt(index)) + 0.5) * step));
                const radius = length(point);
                const medium = air.at(radius - air.ground);
                const shine = self.disc(radius - air.ground, dot(point, sun) / radius);
                for (0..3) |channel| {
                    const scatter = medium.rayleigh[channel] + medium.mie;
                    const stays = @exp(-medium.extinction[channel] * step);
                    const gathered = passed[channel] * (1 - stays) / @max(medium.extinction[channel], 1e-12) * scatter;
                    light[channel] += gathered * shine[channel] / (4 * pi);
                    handed[channel] += gathered;
                    passed[channel] *= stays;
                }
            }
            if (span.ground) {
                const point = add(eye, scale(direction, span.end));
                const facing = dot(point, sun) / air.ground;
                const shine = self.disc(0, facing);
                for (0..3) |channel| light[channel] += passed[channel] * shine[channel] * @max(facing, 0) * ground_albedo / pi;
            }
        };
        var out: Vec3 = undefined;
        for (0..3) |channel| {
            const mean = 1.0 / @as(f32, turns * turns);
            out[channel] = light[channel] * mean / @max(1 - handed[channel] * mean, 0.05);
        }
        return out;
    }
};

/// One light in the sky: which way it stands, and what of it arrives outside
/// the air.
pub const Lamp = struct {
    toward: Vec3,
    light: Vec3,
};

/// `EnvUniforms`' last lanes (`shaders/scene_uniforms.wgsl`): all zero is the
/// sky as it was before.
pub const Lookup = extern struct {
    /// `.x` 1 while the full sky is drawn, `.y` its first row in the atlas,
    /// `.z` the metres its haze was worked out to, `.w` the haze's strength.
    model: [4]f32 = @splat(0),
    /// `.rgb` ozone's absorption per metre, `.w` the height it is thickest at.
    ozone: [4]f32 = @splat(0),
    /// `.xyz` toward the moon, `.w` the light it sends.
    moon: [4]f32 = @splat(0),
    /// `.x` half the discs' width in radians, `.y` the stars' brightness, `.z`
    /// how bright the moon's own face is, `.w` `duskGain`.
    disc: [4]f32 = @splat(0),
    /// `.xy` cos and sin of how far the stars have turned, `.zw` of how far
    /// their axis leans.
    stars: [4]f32 = @splat(0),
};

/// The picture of the sky all around, `environment.wgsl`'s `SKY_VIEW`.
pub const view_width = 160;
pub const view_height = 90;

/// Rows of the atlas the full sky fills, and how wide (`environment.wgsl`).
pub const atlas_width = view_width + 256;
pub const atlas_height = 160;
/// The longest the haze is worked out, metres.
const longest_haze: f32 = 128_000;

/// What the shaders look the sky up with, its part of the atlas beginning at
/// `row`, for a camera that sees `far` metres.
pub fn lookup(environment: *const Environment, frame: *const atmosphere.Frame, row: u32, far: f32) Lookup {
    const air = Air.of(frame);
    const moon = moonLamp(environment, frame);
    const turn = @mod(finite(environment.time_of_day, 12), 24) / 24 * 2 * pi;
    const tilt = std.math.clamp(finite(environment.sun_tilt, 0), -89, 89) * (pi / 180.0);
    return .{
        .model = .{ 1, @floatFromInt(row), std.math.clamp(finite(far, 1000), 1, longest_haze), std.math.clamp(finite(environment.aerial_perspective, 1), 0, 10) },
        .ozone = .{ air.ozone[0], air.ozone[1], air.ozone[2], air.ozone_height },
        .moon = .{ moon.toward[0], moon.toward[1], moon.toward[2], moon.light[1] },
        .disc = .{
            std.math.clamp(finite(environment.sun_size, 0.53), 0.05, 20) * (pi / 360.0),
            std.math.clamp(finite(environment.stars, 1), 0, 100),
            std.math.clamp(finite(environment.moon_intensity, 1), 0, 1000),
            duskGain(frame),
        },
        .stars = .{ @cos(turn), @sin(turn), @cos(tilt), @sin(tilt) },
    };
}

/// **What the image-based lighting is built from**: a sky's frame and moon,
/// rounded, so the sun has to move by a noticeable step (a quarter of a
/// degree) before it is built again.
pub const Moment = struct {
    frame: atmosphere.Frame,
    moon: Lamp,

    pub fn of(environment: *const Environment, frame: *const atmosphere.Frame) Moment {
        var out = Moment{ .frame = frame.*, .moon = moonLamp(environment, frame) };
        out.frame.sun = rounded(frame.sun, 256);
        out.moon.toward = rounded(out.moon.toward, 256);
        const span = frame.top_radius - frame.ground_radius;
        const height = @max(length(frame.camera) - frame.ground_radius, 0);
        // Finer near the ground, where a step up shows.
        const step = @round(@sqrt(@min(height / span, 1e4)) * 32) / 32;
        out.frame.camera = scale(rounded(normalize(frame.camera), 64), frame.ground_radius + @max(step * step * span, span * 1e-4));
        return out;
    }

    pub fn sky(self: *const Moment, tables: *const Tables) Sky {
        return .{ .tables = tables, .camera = self.frame.camera, .sun = sunLamp(&self.frame), .moon = self.moon, .gain = duskGain(&self.frame) };
    }
};

/// Whether the sun went from `before` to `now` in a jump, more than two degrees
/// at once, and not the way a day goes by: then the light of before is wrong.
pub fn sunJumped(before: Vec3, now: Vec3) bool {
    return !(before[0] * now[0] + before[1] * now[1] + before[2] * now[2] > @cos(std.math.degreesToRadians(2.0)));
}

/// A number that changes each degree the sun moves: when what a reflection
/// probe holds is worth taking again.
pub fn probeStep(environment: *const Environment) u32 {
    const sun = atmosphere.sunDirection(environment.time_of_day, environment.sun_tilt);
    var out: u32 = 1;
    for (sun) |axis| out = out *% 256 +% @as(u32, @intFromFloat(@round((axis + 1) * 57)));
    return out;
}

fn rounded(direction: Vec3, steps: f32) Vec3 {
    return normalize(.{ @round(direction[0] * steps) / steps, @round(direction[1] * steps) / steps, @round(direction[2] * steps) / steps });
}

/// The sky of one moment, for one camera.
pub const Sky = struct {
    tables: *const Tables,
    /// The camera from the planet's centre, metres.
    camera: Vec3,
    sun: Lamp,
    moon: Lamp,
    /// `duskGain`, which `sun` has and the scene's own light does not.
    gain: f32,

    pub fn of(environment: *const Environment, frame: *const atmosphere.Frame, tables: *const Tables) Sky {
        return .{ .tables = tables, .camera = frame.camera, .sun = sunLamp(frame), .moon = moonLamp(environment, frame), .gain = duskGain(frame) };
    }

    /// The scattered light along unit `direction`, the discs and stars left
    /// out: linear radiance before `sky_intensity`.
    pub fn radiance(self: *const Sky, direction: Vec3) Vec3 {
        const air = &self.tables.air;
        const span = rayThrough(air, self.camera, direction) orelse return .{ 0, 0, 0 };
        const reach = span.end - span.start;
        const lamps = [2]Lamp{ self.sun, self.moon };
        var phases: [2][2]f32 = undefined;
        for (lamps, &phases) |lamp, *of_lamp| of_lamp.* = phasesOf(dot(direction, lamp.toward));
        var out: Vec3 = .{ 0, 0, 0 };
        var passed: Vec3 = .{ 1, 1, 1 };
        var before: f32 = 0;
        for (0..view_samples) |index| {
            // Closer together near the camera, where the air is thickest.
            const share_end = @as(f32, @floatFromInt(index + 1)) / view_samples;
            const end = reach * share_end * share_end;
            const step = end - before;
            const point = add(self.camera, scale(direction, span.start + before + step * 0.5));
            before = end;
            const radius = length(point);
            const height = radius - air.ground;
            const medium = air.at(height);
            var source: Vec3 = .{ 0, 0, 0 };
            for (lamps, phases) |lamp, of_lamp| {
                const cosine = dot(point, lamp.toward) / radius;
                const shine = self.tables.disc(height, cosine);
                const further = self.tables.bounced(height, cosine);
                for (0..3) |channel| {
                    const once = shine[channel] * (medium.rayleigh[channel] * of_lamp[0] + medium.mie * of_lamp[1]);
                    source[channel] += lamp.light[channel] * (once + further[channel] * (medium.rayleigh[channel] + medium.mie));
                }
            }
            for (0..3) |channel| {
                const stays = @exp(-medium.extinction[channel] * step);
                out[channel] += passed[channel] * source[channel] * (1 - stays) / @max(medium.extinction[channel], 1e-12);
                passed[channel] *= stays;
            }
        }
        if (span.ground) {
            const point = add(self.camera, scale(direction, span.end));
            for (lamps) |lamp| {
                const facing = dot(point, lamp.toward) / air.ground;
                const shine = self.tables.disc(0, facing);
                const further = self.tables.bounced(0, facing);
                for (0..3) |channel| {
                    const arrives = shine[channel] * @max(facing, 0) / pi + further[channel];
                    out[channel] += passed[channel] * lamp.light[channel] * arrives * ground_albedo;
                }
            }
        }
        return out;
    }

    /// `radiance` and the starlight that is always there: what the lighting is
    /// built from.
    pub fn lit(self: *const Sky, direction: Vec3) Vec3 {
        return add(self.radiance(direction), atmosphere.night_floor);
    }

    /// The mean of a few directions: how bright the sky is as a whole, cheap
    /// enough for every frame.
    pub fn level(self: *const Sky) Vec3 {
        const up = normalize(self.camera);
        const side = tangentOf(up);
        const other = cross(up, side);
        var sum = self.radiance(up);
        for ([4]Vec3{ side, scale(side, -1), other, scale(other, -1) }) |direction| {
            const seen = self.radiance(normalize(add(direction, scale(up, 0.25))));
            for (0..3) |channel| sum[channel] += seen[channel];
        }
        return scale(sum, 0.2);
    }

    /// The light the scene's first directional light becomes: from where, and
    /// its own light times what. The sun, and once it has set the moon.
    pub fn directLight(self: *const Sky) Lamp {
        const radius = @max(length(self.camera), 1e-3);
        // A camera under the ground still sees the day over it.
        const height = @max(radius - self.tables.air.ground, 0);
        const sun_cosine = dot(self.camera, self.sun.toward) / radius;
        const overhead = self.tables.through(height, 1);
        const by_sun = self.tables.disc(height, sun_cosine);
        const sun = relative(by_sun, overhead);
        if (sun[0] + sun[1] + sun[2] > 1e-4) return .{ .toward = self.sun.toward, .light = sun };
        // Faded in after the sun's own disc has gone, so neither jumps.
        const dark = std.math.clamp((edgeCosine(&self.tables.air, height) - disc_radius - sun_cosine) / 0.08, 0, 1);
        const moon = relative(self.tables.disc(height, dot(self.camera, self.moon.toward) / radius), overhead);
        const strength = dark * if (self.sun.light[1] > 0) self.moon.light[1] / self.sun.light[1] * self.gain else 0;
        // Moonlight is sunlight off grey rock; a cool cast is how eyes see it.
        return .{ .toward = self.moon.toward, .light = .{ moon[0] * strength * 0.75, moon[1] * strength * 0.88, moon[2] * strength * 1.1 } };
    }
};

fn relative(light: Vec3, overhead: Vec3) Vec3 {
    var out: Vec3 = undefined;
    for (0..3) |channel| out[channel] = std.math.clamp(light[channel] / @max(overhead[channel], 1e-6), 0, 1.5);
    return out;
}

/// How much brighter the sun is made while it stands under the horizon. A dusk
/// is a hundredth of a day, eyes open to it and this engine's exposure does
/// not: 1 by day, up to 8 at six degrees under, and 1 from high above.
pub fn duskGain(frame: *const atmosphere.Frame) f32 {
    const radius = @max(length(frame.camera), 1e-3);
    const under = std.math.clamp(-dot(frame.camera, frame.sun) / radius / 0.1, 0, 1);
    const span = @max(frame.top_radius - frame.ground_radius, 1e-3);
    const low = 1 - std.math.clamp((radius - frame.ground_radius) / span * 4, 0, 1);
    return 1 + 7 * under * under * (3 - 2 * under) * low;
}

pub fn sunLamp(frame: *const atmosphere.Frame) Lamp {
    return .{ .toward = frame.sun, .light = @splat(frame.sun_intensity * duskGain(frame)) };
}

/// The moon's place and light: full when it stands across from the sun.
pub fn moonLamp(environment: *const Environment, frame: *const atmosphere.Frame) Lamp {
    const toward = moonDirection(environment);
    const strength = std.math.clamp(finite(environment.moon_intensity, 1), 0, 1000);
    return .{ .toward = toward, .light = @splat(frame.sun_intensity * moon_share * strength * litShare(environment)) };
}

pub fn moonDirection(environment: *const Environment) Vec3 {
    return atmosphere.sunDirection(finite(environment.time_of_day, 12) - phaseOf(environment) * 24, environment.sun_tilt);
}

/// The part of the moon's face that is lit, 0 new to 1 full.
pub fn litShare(environment: *const Environment) f32 {
    return 0.5 - 0.5 * @cos(phaseOf(environment) * 2 * pi);
}

fn phaseOf(environment: *const Environment) f32 {
    const phase = finite(environment.moon_phase, 0.5);
    return phase - @floor(phase);
}

/// Rayleigh's and the haze's phase toward `cosine`.
fn phasesOf(cosine: f32) [2]f32 {
    const squared = mie_g * mie_g;
    const base = @max(1 + squared - 2 * mie_g * cosine, 1e-4);
    return .{
        3.0 / (16.0 * pi) * (1 + cosine * cosine),
        3.0 / (8.0 * pi) * ((1 - squared) * (1 + cosine * cosine)) / ((2 + squared) * base * @sqrt(base)),
    };
}

const Span = struct { start: f32, end: f32, ground: bool };

/// Where a ray is in the air: to the ground or the top. Null when it misses.
fn rayThrough(air: *const Air, eye: Vec3, direction: Vec3) ?Span {
    const top = crossings(eye, direction, air.top) orelse return null;
    if (top[1] <= 0) return null;
    const start = @max(top[0], 0);
    if (crossings(eye, direction, air.ground)) |ground| {
        if (ground[0] > 0) return .{ .start = start, .end = @max(ground[0], start), .ground = true };
    }
    return .{ .start = start, .end = top[1], .ground = false };
}

/// `atmosphere.intersectSphere` with the distance kept as a difference of
/// radii: at an earth's size `r² − R²` has no digits left for a camera's
/// height.
fn crossings(eye: Vec3, direction: Vec3, radius: f32) ?[2]f32 {
    const along = dot(eye, direction);
    // The ray's closest point to the centre.
    const nearest = length(add(eye, scale(direction, -along)));
    const inside = (radius - nearest) * (radius + nearest);
    if (inside < 0) return null;
    const half = @sqrt(inside);
    return .{ -along - half, -along + half };
}

/// The cosine with straight up at which a ray from `height` grazes the ground.
fn edgeCosine(air: *const Air, height: f32) f32 {
    const above = @max(height, 0);
    return -@sqrt(above * (2 * air.ground + above)) / (air.ground + above);
}

/// How much of a disc half a degree wide stands over the ground's edge.
fn discShown(air: *const Air, height: f32, cosine: f32) f32 {
    const at = std.math.clamp((cosine - edgeCosine(air, height)) / (2 * disc_radius) + 0.5, 0, 1);
    return at * at * (3 - 2 * at);
}

const Place = struct { height: f32, cosine: f32 };

/// The height and direction of a texel of the transmittance table.
fn placeOf(air: *const Air, across: f32, down: f32) Place {
    const span = air.thickness();
    const longest = @sqrt(span * (2 * air.ground + span));
    const rho = longest * down;
    const radius = @sqrt(rho * rho + air.ground * air.ground);
    // The height without the difference of two large radii.
    const height = rho * rho / (radius + air.ground);
    const nearest = span - height;
    const distance = nearest + across * (rho + longest - nearest);
    if (distance < 1e-3) return .{ .height = height, .cosine = 1 };
    const cosine = ((span - height) * (air.top + radius) - distance * distance) / (2 * radius * distance);
    return .{ .height = height, .cosine = std.math.clamp(cosine, -1, 1) };
}

/// `placeOf` the other way round.
fn transmittanceAt(air: *const Air, height_in: f32, cosine: f32) [2]f32 {
    const span = air.thickness();
    const height = std.math.clamp(height_in, 0, span);
    const radius = air.ground + height;
    const longest = @sqrt(span * (2 * air.ground + span));
    const rho = @sqrt(height * (2 * air.ground + height));
    const along = radius * cosine;
    const nearest = span - height;
    const distance = @max(@sqrt(@max(along * along + nearest * (air.top + radius), 0)) - along, 0);
    return .{ (distance - nearest) / @max(rho + longest - nearest, 1e-3), rho / longest };
}

/// What is left of a light that crosses the air from `height` to its top.
fn walkOut(air: *const Air, height: f32, cosine: f32) Vec3 {
    const steps = 40;
    const radius = air.ground + height;
    const along = radius * cosine;
    const reach = @max(@sqrt(@max(along * along + (air.top - radius) * (air.top + radius), 0)) - along, 0);
    const step = reach / steps;
    var depth: Vec3 = .{ 0, 0, 0 };
    for (0..steps) |index| {
        const distance = (@as(f32, @floatFromInt(index)) + 0.5) * step;
        // The height gained, again without two large numbers' difference.
        const gained = distance * (2 * along + distance);
        const there = height + gained / (@sqrt(@max(radius * radius + gained, 0)) + radius);
        const medium = air.at(there);
        for (0..3) |channel| depth[channel] += medium.extinction[channel] * step;
    }
    return .{ @exp(-depth[0]), @exp(-depth[1]), @exp(-depth[2]) };
}

/// The place of texel `index` of `count`, the first at 0 and the last at 1.
fn share(index: usize, count: usize) f32 {
    return @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(count - 1));
}

fn sampled(table: []const Vec3, comptime width: usize, comptime height: usize, at: [2]f32) Vec3 {
    const x = std.math.clamp(finite(at[0], 0), 0, 1) * (width - 1);
    const y = std.math.clamp(finite(at[1], 0), 0, 1) * (height - 1);
    const left: usize = @intFromFloat(x);
    const top: usize = @intFromFloat(y);
    const right = @min(left + 1, width - 1);
    const bottom = @min(top + 1, height - 1);
    const across = x - @as(f32, @floatFromInt(left));
    const down = y - @as(f32, @floatFromInt(top));
    var out: Vec3 = undefined;
    for (0..3) |channel| {
        const upper = table[top * width + left][channel] * (1 - across) + table[top * width + right][channel] * across;
        const lower = table[bottom * width + left][channel] * (1 - across) + table[bottom * width + right][channel] * across;
        out[channel] = upper * (1 - down) + lower * down;
    }
    return out;
}

fn finite(value: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) value else fallback;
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

fn normalize(a: Vec3) Vec3 {
    const long = length(a);
    return if (long > 1e-9) scale(a, 1 / long) else .{ 0, 1, 0 };
}

/// A direction level with the ground: the sun's own plane where it can be, so
/// both halves of a table agree on where its azimuth starts.
pub fn tangentOf(up: Vec3) Vec3 {
    const helper: Vec3 = if (@abs(up[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 0, 1 };
    return normalize(add(helper, scale(up, -dot(helper, up))));
}

test {
    _ = @import("sky_model_tests.zig");
}
