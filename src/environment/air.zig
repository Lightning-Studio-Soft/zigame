//! **The air, as numbers** (docs/RENDERING.md → "Air that light shines
//! through"): how the view-shaped grid is cut into slices, what an
//! `Environment` and its `FogVolume`s say to the shaders, and how fine the
//! grid is on which card. Pure Zig, core tier; `gpu/air.zig` owns the textures
//! and the passes, `shaders/air.wgsl` and `environment.wgsl` mirror the
//! formulas here line for line.
//!
//! Every number is sanitised on the way in: a scene file is range-checked, but
//! a script can still write a NaN or an infinity.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const clouds = @import("clouds.zig");
const uniforms = @import("uniforms.zig");
const weather_rules = @import("weather.zig");

const Environment = components.Environment;
const FogVolume = components.FogVolume;
const finite = uniforms.finite;

/// How fine the air's grid is (`rendering.air_quality` in `project.json`).
pub const Quality = enum(u8) {
    /// By the graphics card: high on one of its own, low on one inside the
    /// processor and in a browser.
    auto = 0,
    low = 1,
    medium = 2,
    high = 3,

    /// The grid this quality means; `slow` is what `auto` asks.
    pub fn grid(self: Quality, slow: bool) Grid {
        return switch (self) {
            .auto => if (slow) Quality.low.grid(slow) else Quality.high.grid(slow),
            .low => .{ .width = 80, .height = 45, .slices = 32, .columns = 8, .fresh_samples = 4 },
            .medium => .{ .width = 128, .height = 72, .slices = 48, .columns = 8, .fresh_samples = 6 },
            .high => .{ .width = 160, .height = 90, .slices = 64, .columns = 8, .fresh_samples = 8 },
        };
    }
};

/// The grid's cells: across, down, and slices ahead of the camera.
pub const Grid = struct {
    width: u32,
    height: u32,
    slices: u32,
    /// Slices side by side in the atlas the scene's shaders read.
    columns: u32,
    /// Samples a cell takes in a frame with no frame before it.
    fresh_samples: u32,

    /// The atlas's size, the air's part of it alone.
    pub fn atlas(self: Grid) [2]u32 {
        return .{ self.width * self.columns, self.height * ((self.slices + self.columns - 1) / self.columns) };
    }
};

/// How strongly the slices thicken with distance: near ones are thin.
pub const slice_curve: f32 = 3.5;

/// The view depth where slice boundary `at` (0 … 1) lies, `reach` metres deep.
pub fn depthAt(at: f32, reach: f32) f32 {
    return reach * (@exp(slice_curve * at) - 1) / (@exp(slice_curve) - 1);
}

/// `depthAt`'s inverse: where in the grid (0 … 1) a view depth lies.
pub fn sliceAt(depth: f32, reach: f32) f32 {
    return @log(1 + @max(depth, 0) / reach * (@exp(slice_curve) - 1)) / slice_curve;
}

/// Most `FogVolume`s one view draws: the nearest.
pub const max_volumes: usize = 128;

/// One `FogVolume` as `shaders/air.wgsl`'s `AirVolume` reads it.
pub const GpuVolume = extern struct {
    /// World to the volume's own frame, where its sides are at ±1: three rows.
    rows: [3][4]f32,
    /// `.xyz` the middle, `.w` the radius of a ball around all of it.
    bounds: [4]f32,
    /// `.rgb` the colour, `.w` the density per metre.
    medium: [4]f32,
    /// `.x` 1 for a sphere, `.y` the softness.
    shape: [4]f32,
};

comptime {
    std.debug.assert(@sizeOf(GpuVolume) == 96);
}

/// `volume` standing at `matrix` (row vectors, world), or null when it holds no
/// fog: no size, no density, or a number that is not one.
pub fn packVolume(volume: *const FogVolume, matrix: math.Mat) ?GpuVolume {
    const density = std.math.clamp(finite(volume.density, 0), -10, 10);
    if (density == 0) return null;
    var axes: [3][3]f32 = undefined;
    var radius_squared: f32 = 0;
    const size: [4]f32 = volume.size;
    for (0..3) |axis| {
        const half = std.math.clamp(finite(size[axis], 0), 0, 100_000) * 0.5;
        const row: [4]f32 = matrix[axis];
        for (0..3) |lane| {
            axes[axis][lane] = row[lane] * half;
            radius_squared += axes[axis][lane] * axes[axis][lane];
        }
    }
    const origin: [4]f32 = matrix[3];
    // The inverse of the 3x3 the axes make, by cofactors.
    const across = [3][3]f32{ cross(axes[1], axes[2]), cross(axes[2], axes[0]), cross(axes[0], axes[1]) };
    const determinant = axes[0][0] * across[0][0] + axes[0][1] * across[0][1] + axes[0][2] * across[0][2];
    if (!std.math.isFinite(determinant) or @abs(determinant) < 1e-12) return null;
    var out: GpuVolume = undefined;
    for (0..3) |axis| {
        var offset: f32 = 0;
        for (0..3) |lane| {
            out.rows[axis][lane] = across[axis][lane] / determinant;
            offset -= out.rows[axis][lane] * origin[lane];
        }
        out.rows[axis][3] = offset;
        for (out.rows[axis]) |value| if (!std.math.isFinite(value)) return null;
    }
    out.bounds = .{ origin[0], origin[1], origin[2], @sqrt(radius_squared) };
    if (!std.math.isFinite(out.bounds[3])) return null;
    const color = uniforms.radiance(volume.color, 1);
    out.medium = .{ @min(color[0], 1), @min(color[1], 1), @min(color[2], 1), density };
    out.shape = .{ if (volume.shape == .sphere) 1 else 0, std.math.clamp(finite(volume.softness, 0.5), 0, 1), 0, 0 };
    return out;
}

fn cross(left: [3]f32, right: [3]f32) [3]f32 {
    return .{
        left[1] * right[2] - left[2] * right[1],
        left[2] * right[0] - left[0] * right[2],
        left[0] * right[1] - left[1] * right[0],
    };
}

/// **The rays the cells of a view's grid lie on**, as `cell_point` in
/// `shaders/air.wgsl` reads them. They are solved from the rows of the camera's
/// matrix, and never come from a point of the far plane: its `w` out of the whole
/// inverse is one over that distance, left of two numbers near one over the near
/// plane's. Between 0.1 and 60,000 m 32 bits get it wrong by a tenth, another
/// tenth at every turn of the camera, and every cell with it.
pub const Rays = extern struct {
    /// `.xyz` the camera, `.w` 1 when all rays go its way (orthographic).
    eye: [4]f32,
    /// `.xyz` the camera's forward axis.
    forward: [4]f32,
    /// `.xyz` in the middle of the picture, and what a whole NDC x and y add to it:
    /// the way for a metre of view depth, or, orthographic, from the camera to
    /// where the ray begins.
    middle: [4]f32,
    across: [4]f32,
    up: [4]f32,

    pub fn of(view_proj: math.Mat, eye: [3]f32, forward: [3]f32) Rays {
        const to_x = [3]f32{ view_proj[0][0], view_proj[1][0], view_proj[2][0] };
        const to_y = [3]f32{ view_proj[0][1], view_proj[1][1], view_proj[2][1] };
        const to_w = [3]f32{ view_proj[0][3], view_proj[1][3], view_proj[2][3] };
        // A perspective view divides by the view depth, an orthographic one by 1.
        const parallel = dot(to_w, to_w) == 0;
        const ahead = if (parallel) forward else to_w;
        const across = cross(to_y, ahead);
        const up = cross(ahead, to_x);
        const middle = cross(to_x, to_y);
        const size = dot(to_x, across);
        // Where the picture has the camera itself: not in its middle for a shifted view.
        const own = [2]f32{ dot(to_x, eye) + view_proj[3][0], dot(to_y, eye) + view_proj[3][1] };
        var out = Rays{
            .eye = .{ eye[0], eye[1], eye[2], if (parallel) 1 else 0 },
            .forward = .{ forward[0], forward[1], forward[2], 0 },
            .middle = @splat(0),
            .across = @splat(0),
            .up = @splat(0),
        };
        // A matrix that shows nothing: every ray is the camera's.
        const shows = std.math.isFinite(size) and size != 0;
        for (0..3) |axis| {
            if (shows) {
                out.across[axis] = across[axis] / size;
                out.up[axis] = up[axis] / size;
            }
            out.middle[axis] = if (parallel)
                -(own[0] * out.across[axis] + own[1] * out.up[axis])
            else if (shows) middle[axis] / size else forward[axis];
        }
        return out;
    }

    /// The point of the world at `ndc` (y up) and `depth` metres of view depth.
    pub fn point(self: *const Rays, ndc: [2]f32, depth: f32) [3]f32 {
        var out: [3]f32 = undefined;
        for (&out, 0..) |*lane, axis| {
            const ray = self.middle[axis] + self.across[axis] * ndc[0] + self.up[axis] * ndc[1];
            const from_eye = if (self.eye[3] > 0.5) ray + self.forward[axis] * depth else ray * depth;
            lane.* = self.eye[axis] + from_eye;
        }
        return out;
    }
};

fn dot(left: [3]f32, right: [3]f32) f32 {
    return left[0] * right[0] + left[1] * right[1] + left[2] * right[2];
}

/// What the scene's own air is made of, clean numbers only.
pub const Medium = struct {
    /// Fog per metre at `height`.
    density: f32,
    height: f32,
    falloff: f32,
    color: [3]f32,
    /// How much of the light goes on ahead (Henyey-Greenstein's g).
    anisotropy: f32,
    /// How far ahead the grid reaches, metres.
    reach: f32,
    ambient: f32,
    light: f32,
    noise: f32,
    noise_size: f32,
    wind: [3]f32,

    pub fn of(environment: *const Environment) Medium {
        const tint = uniforms.radiance(environment.air_color, 1);
        const wind: [4]f32 = environment.air_wind;
        return .{
            .density = std.math.clamp(finite(environment.air_density, 0), 0, 10),
            .height = std.math.clamp(finite(environment.air_height, 0), -100_000, 100_000),
            .falloff = std.math.clamp(finite(environment.air_height_falloff, 0), 0, 10),
            .color = .{ @min(tint[0], 1), @min(tint[1], 1), @min(tint[2], 1) },
            .anisotropy = std.math.clamp(finite(environment.air_anisotropy, 0), -0.9, 0.9),
            .reach = std.math.clamp(finite(environment.air_distance, 100), 1, 2000),
            .ambient = std.math.clamp(finite(environment.air_ambient, 1), 0, 10),
            .light = std.math.clamp(finite(environment.air_light, 1), 0, 100),
            .noise = std.math.clamp(finite(environment.air_noise, 0), 0, 1),
            .noise_size = std.math.clamp(finite(environment.air_noise_size, 12), 0.1, 10_000),
            .wind = .{ clampWind(wind[0]), clampWind(wind[1]), clampWind(wind[2]) },
        };
    }

    fn clampWind(value: f32) f32 {
        return std.math.clamp(finite(value, 0), -1000, 1000);
    }

    /// Fog per metre at world height `y`: even up to `height`, thinning above.
    pub fn densityAt(self: *const Medium, y: f32) f32 {
        return self.density * @exp(-self.falloff * @max(y - self.height, 0));
    }

    /// Metres of fog at full density between `height` and `y`: `densityAt`
    /// added up on the way, over `density`.
    pub fn column(self: *const Medium, y: f32) f32 {
        const above = y - self.height;
        if (above <= 0 or self.falloff < 1e-5) return above;
        return (1 - @exp(-self.falloff * above)) / self.falloff;
    }

    /// How much fog lies on the straight line of `length` metres between the
    /// heights `from` and `to`; `exp` of its negative is what shines through.
    pub fn opticalDepth(self: *const Medium, from: f32, to: f32, length: f32) f32 {
        const rise = to - from;
        if (@abs(rise) < 0.01) return self.densityAt((from + to) * 0.5) * length;
        return self.density * length * (self.column(to) - self.column(from)) / rise;
    }
};

/// The noise's drift after `time` seconds, wrapped so that hours of play keep
/// the fractions a cell needs (the lattice repeats every 256 cells). `carried`
/// is what else has moved it (`carriedIn`).
pub fn windOffset(medium: *const Medium, time: f32, carried: [3]f64) [3]f32 {
    const period = medium.noise_size * 256;
    var out: [3]f32 = undefined;
    for (0..3) |axis| {
        const way = if (std.math.isFinite(carried[axis])) carried[axis] else 0;
        const moved = @as(f64, medium.wind[axis]) * finite(time, 0) + way;
        out[axis] = @floatCast(@mod(moved, period));
    }
    return out;
}

/// How far the noise has come besides its own wind, metres: the way of the
/// weather's wind, and against the way a `FloatingOrigin` went, so that every
/// lump stays where it is over the land. The weather's way knows where the origin
/// is along X and Z (`weather.shiftOrigin`), and nothing of its height.
pub fn carriedIn(world: *const World) [3]f64 {
    const zero = clouds.zeroOf(world);
    if (weather_rules.windOf(world)) |wind| return .{ wind.carried[0], 0 - zero[1], wind.carried[1] };
    return .{ 0 - zero[0], 0 - zero[1], 0 - zero[2] };
}

/// How far a ray to the sky is followed through the fog, metres: fog that
/// never thins ends the view there anyway.
pub const sky_distance: f32 = 20_000;

/// What the scene's shaders look the air up with: the tail of `EnvUniforms`
/// (`shaders/scene_uniforms.wgsl`). All zero is no air.
pub const Lookup = extern struct {
    /// `.x` 1 when there is air, `.y` the grid's reach in metres of view depth,
    /// `.z` its slices, `.w` the atlas's columns.
    grid: [4]f32 = @splat(0),
    /// `.xy` a slice's size in the atlas in texels; `.zw` spare.
    tile: [4]f32 = @splat(0),
    /// `.xyz` the camera's forward axis, `.w` the anisotropy.
    forward: [4]f32 = @splat(0),
    /// `.x` density, `.y` height, `.z` falloff, `.w` `sky_distance`.
    medium: [4]f32 = @splat(0),
    /// `.rgb` what the air shows of the ambient light past the grid.
    ambient: [4]f32 = @splat(0),
    /// `.xyz` toward the sun.
    sun: [4]f32 = @splat(0),
    /// `.rgb` the sun's light times the air's colour.
    sun_color: [4]f32 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(Lookup) == 112);
}

/// The sun as the air needs it.
pub const Sun = struct {
    /// Unit vector toward it.
    toward: [3]f32 = .{ 0, 1, 0 },
    /// Colour × intensity; black for none.
    light: [3]f32 = .{ 0, 0, 0 },
};

/// The numbers the scene's shaders look `medium` up with. `sky_light` is the
/// mean light from all around (the band-0 irradiance ÷ π).
pub fn lookup(medium: *const Medium, grid: Grid, forward: [3]f32, sun: Sun, sky_light: [3]f32) Lookup {
    var out = Lookup{
        .grid = .{ 1, medium.reach, @floatFromInt(grid.slices), @floatFromInt(grid.columns) },
        .tile = .{ @floatFromInt(grid.width), @floatFromInt(grid.height), 0, 0 },
        .forward = .{ forward[0], forward[1], forward[2], medium.anisotropy },
        .medium = .{ medium.density, medium.height, medium.falloff, sky_distance },
        .sun = .{ sun.toward[0], sun.toward[1], sun.toward[2], 0 },
    };
    for (0..3) |channel| {
        out.ambient[channel] = std.math.clamp(finite(medium.color[channel] * sky_light[channel] * medium.ambient, 0), 0, 60000);
        out.sun_color[channel] = std.math.clamp(finite(medium.color[channel] * sun.light[channel] * medium.light, 0), 0, 60000);
    }
    return out;
}

/// The share of light sent on by an angle whose cosine is `cosine`
/// (Henyey-Greenstein, over the whole sphere).
pub fn phase(cosine: f32, anisotropy: f32) f32 {
    const squared = anisotropy * anisotropy;
    const base = @max(1 + squared - 2 * anisotropy * cosine, 1e-3);
    return (1 - squared) / (4 * std.math.pi * base * @sqrt(base));
}

/// Points spread evenly through a cell, one a frame (the plastic number's
/// sequence, which fills the cell evenly however many are taken): the same for
/// the same count, so a render repeats. Each cell adds an offset of its own
/// (`cell_offset` in `shaders/air.wgsl`).
pub fn jitter(index: u32) [3]f32 {
    const steps = [3]f64{ 0.8191725133961645, 0.6710436067037893, 0.5497004779019703 };
    var out: [3]f32 = undefined;
    for (steps, &out) |step, *place| place.* = @floatCast(@mod(0.5 + step * @as(f64, @floatFromInt(index)), 1));
    return out;
}

/// Samples a cell takes for a picture by itself.
pub const picture_samples: u32 = 16;

/// The frames a cell remembers whose fog or light is uneven: a few while the
/// camera moves, more the longer it rests, so that a still picture is still, but
/// only some while something else that gives light or shade moves. All others know
/// their light (`EVEN` in `shaders/air.wgsl`) and remember nothing: a shaft that
/// moves leaves no trail.
pub const moving_memory: u32 = 3;
pub const changing_memory: u32 = 8;
pub const resting_memory: u32 = 48;
/// Frames without a change before that grows: the far maps of a sun, and lamps
/// that wait for their turn in the atlas, are drawn some frames after what moved.
const rest_after = 8;

/// The share of the older frame it keeps, `rested` frames after the camera last
/// moved and `lit_alike` after the scene's light last changed.
pub fn keptShare(rested: u32, lit_alike: u32) f32 {
    const frames = @min(moving_memory + rested, changing_memory + (lit_alike -| rest_after), resting_memory);
    return 1 - 1 / @as(f32, @floatFromInt(frames));
}

test {
    _ = @import("air_tests.zig");
}
