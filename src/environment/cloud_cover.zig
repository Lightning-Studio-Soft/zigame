//! **Where a cloud stands and what it takes from the light under it**
//! (docs/RENDERING.md → "Clouds"): the numbers `gpu/world_clouds.zig` packs for
//! the shaders, and the CPU twins of `shaders/environment.wgsl`'s
//! `env_cloud_*`, line for line. Pure numbers: which clouds there are is
//! `clouds.zig`'s to say.
const std = @import("std");
const World = @import("../ecs/world.zig").World;
const clouds = @import("clouds.zig");

pub const pattern_size = clouds.pattern_size;

/// `rendering.cloud_quality` in `project.json`.
pub const Quality = enum(u8) {
    /// By the graphics card: high on one of its own, low on one inside the
    /// processor and in a browser.
    auto = 0,
    low = 1,
    medium = 2,
    high = 3,

    /// What this quality means; `slow` is what `auto` asks.
    pub fn picture(self: Quality, slow: bool) Picture {
        return switch (self) {
            .auto => if (slow) Quality.low.picture(slow) else Quality.high.picture(slow),
            .low => .{ .part = 4, .samples = 32 },
            .medium => .{ .part = 3, .samples = 64 },
            .high => .{ .part = 2, .samples = 96 },
        };
    }
};

/// The picture the clouds are drawn into before they are laid over the scene.
pub const Picture = struct {
    /// Its width and height are the scene's over this.
    part: u32,
    /// Samples along a ray.
    samples: u32,

    pub fn size(self: Picture, scene: [2]u32) [2]u32 {
        return .{ @max((scene[0] + self.part - 1) / self.part, 1), @max((scene[1] + self.part - 1) / self.part, 1) };
    }
};

/// The ground the clouds are over: a planet, or flat ground as high as `centre`.
pub const Ground = struct {
    centre: [3]f32 = .{ 0, 0, 0 },
    /// 0 is flat.
    radius: f32 = 0,

    pub fn flat(world: *const World) Ground {
        return .{ .centre = .{ 0, clouds.landHeight(world), 0 } };
    }

    /// Metres `point` is over it.
    pub fn heightOf(self: Ground, point: [3]f32) f32 {
        if (self.radius <= 0) return point[1] - self.centre[1];
        var sum: f32 = 0;
        for (point, self.centre) |here, centre| sum += (here - centre) * (here - centre);
        return @sqrt(sum) - self.radius;
    }

    /// Metres of the scene one of the pattern's stands for. A small planet
    /// has small clouds: on one of 20 km they are as large as over flat ground.
    pub fn scale(self: Ground) f32 {
        return if (self.radius <= 0) 1 else std.math.clamp(self.radius / 20_000, 1e-3, 1);
    }
};

/// `EnvUniforms`' last lanes (`shaders/scene_uniforms.wgsl`): all zero is no
/// clouds.
pub const Lookup = extern struct {
    /// `.x` what the pattern has to be over, `.y` the kind, `.z` how dark the
    /// shadow is, `.w` how much a metre of cloud takes away.
    cover: [4]f32 = @splat(0),
    /// `.x` bottom, `.y` top, `.z` the high thin ones, `.w` the detail.
    layer: [4]f32 = @splat(0),
    /// `.xy` how far the pattern moved, `.z` its seed, `.w` its scale.
    moved: [4]f32 = @splat(0),
    /// `.xyz` the planet's centre, `.w` its radius; 0 is flat land, `.y` high.
    planet: [4]f32 = @splat(0),
};

/// How much a metre of cloud of density 1 takes away: fog's thickness ends at
/// a hundredth of it.
const extinction: f32 = 0.03;
/// The pattern never comes near it: a sky with the thin ones alone.
const no_cover: f32 = 2;

pub fn lookup(sky: *const clouds.Sky, ground: Ground) Lookup {
    const scale = ground.scale();
    return .{
        // Thin clouds alone still take something: 0 says there are none.
        .cover = .{ threshold(sky.coverage), sky.heap, sky.shadow, @max(extinction * sky.density, 1e-6) / scale },
        .layer = .{ sky.bottom, sky.top, sky.high, sky.detail },
        // A float holds this many seeds exactly.
        .moved = .{ sky.moved[0], sky.moved[1], @floatFromInt(@as(u32, @bitCast(sky.seed)) & 0xffff), scale },
        .planet = .{ ground.centre[0], ground.centre[1], ground.centre[2], @max(ground.radius, 0) },
    };
}

/// What the pattern has to be over for clouds to stand over `coverage` of the
/// ground: a logistic curve, fitted to the pattern's own spread.
pub fn threshold(coverage: f32) f32 {
    if (!(coverage > 0)) return no_cover;
    if (coverage >= 1) return -0.2;
    return 0.5 - 0.115 * std.math.clamp(@log(coverage / (1 - coverage)) / 1.702, -4, 4);
}

fn lattice(cell: [3]i32, cells: i32, octave: u32, seed: f32) f32 {
    var at: [3]u32 = undefined;
    for (&at, cell) |*out, value| out.* = @bitCast(value & (cells - 1));
    var hash = (at[0] *% 1597334677) ^ (at[1] *% 3812015801) ^ (at[2] *% 2798796415) ^ ((@as(u32, @intFromFloat(seed)) +% octave) *% 2654435769);
    hash = (hash ^ (hash >> 15)) *% 2246822519;
    hash = hash ^ (hash >> 13);
    return @as(f32, @floatFromInt(hash & 0xffff)) / 65535.0;
}

fn octaveAt(at: [3]f32, cell: f32, octave: u32, look: *const Lookup) f32 {
    const cells: i32 = @intFromFloat(pattern_size / cell);
    var base: [3]i32 = undefined;
    var s: [3]f32 = undefined;
    for (0..3) |axis| {
        const scaled = at[axis] / cell;
        base[axis] = @intFromFloat(@floor(scaled));
        const part = scaled - @floor(scaled);
        s[axis] = part * part * (3 - 2 * part);
    }
    var levels: [2]f32 = undefined;
    for (&levels, 0..) |*level, up| {
        var rows: [2]f32 = undefined;
        for (&rows, 0..) |*row, onward| {
            const here = [3]i32{ base[0], base[1] + @as(i32, @intCast(up)), base[2] + @as(i32, @intCast(onward)) };
            row.* = mix(lattice(here, cells, octave, look.moved[2]), lattice(.{ here[0] + 1, here[1], here[2] }, cells, octave, look.moved[2]), s[0]);
        }
        level.* = mix(rows[0], rows[1], s[2]);
        if (look.planet[3] <= 0) return level.*;
    }
    return mix(levels[0], levels[1], s[1]);
}

/// `env_cloud_cover` with no blur: how much of a cloud stands at `at`, a place
/// of the pattern.
pub fn cover(look: *const Lookup, at: [3]f32) f32 {
    const sum = 0.22 * octaveAt(at, 8192, 0, look) + 0.38 * octaveAt(at, 2048, 1, look) +
        0.25 * octaveAt(at, 1024, 2, look) + 0.15 * octaveAt(at, 512, 3, look);
    return std.math.clamp((sum - look.cover[0]) / 0.2, 0, 1);
}

/// `env_cloud_tall`: the share of the layer such a cloud fills.
pub fn tall(kind: f32, covered: f32) f32 {
    const round = @sqrt(covered * (2 - covered));
    if (kind <= 0.5) return mix(0.22 * @min(covered * 4, 1), round * 0.7, kind * 2);
    return mix(round * 0.7, @sqrt(round), kind * 2 - 1);
}

/// `env_cloud_shade` near the camera, over flat ground: the share of the sun's
/// light that comes through the clouds to `point`.
pub fn shade(look: *const Lookup, point: [3]f32, toward: [3]f32) f32 {
    if (look.cover[3] <= 0 or look.cover[2] <= 0) return 1;
    const bottom = look.layer[0];
    const layer = look.layer[1] - bottom;
    const height = point[1] - look.planet[1];
    if (height >= look.layer[1]) return 1;
    const ahead = @max(bottom + layer * 0.3 - height, 0) / @max(toward[1], 0.08);
    const scale = look.moved[3];
    const at = [3]f32{ (point[0] + toward[0] * ahead) / scale - look.moved[0], 0, (point[2] + toward[2] * ahead) / scale - look.moved[1] };
    const covered = cover(look, at);
    const thick = tall(look.cover[1], std.math.clamp(covered * 1.35 - 0.35, 0, 1)) * layer;
    if (thick <= 0) return 1;
    const over = thick * std.math.clamp((bottom + thick - height) / thick, 0, 1) * @min(covered * 1.5, 1);
    return mix(1, @exp(-0.125 * look.cover[3] * over), look.cover[2]);
}

/// How closed the sky is for the light from all around, 0 to 1: a few clouds
/// leave it as it is, a closed one greys and dims it.
pub fn closed(sky: *const clouds.Sky) f32 {
    const thick = (sky.top - sky.bottom) * tall(sky.heap, 1);
    return sky.coverage * sky.coverage * sky.shadow * (1 - @exp(-0.125 * extinction * sky.density * thick));
}

/// How much of the sky such a layer takes over an eye `height` metres up where
/// it ends far away: all of it under a closed one, nothing under one with gaps
/// or from over it.
pub fn veil(sky: *const clouds.Sky, height: f32) f32 {
    const share = std.math.clamp((sky.coverage - 0.8) / 0.15, 0, 1);
    const through = std.math.clamp((height - sky.bottom) / @max(sky.top - sky.bottom, 1), 0, 1);
    return share * share * (3 - 2 * share) * (1 - through);
}

/// The sun's mean share over the land, for what has no place of its own.
pub fn meanShade(sky: *const clouds.Sky) f32 {
    const thick = (sky.top - sky.bottom) * tall(sky.heap, 1);
    return 1 - sky.coverage * sky.shadow * (1 - @exp(-0.125 * extinction * sky.density * thick));
}

/// How much of the light from all around comes from the clouds and no longer
/// from the sky over them, for an eye `height` metres up: all of it under a
/// layer that has no gaps, none over the clouds.
pub fn shut(sky: *const clouds.Sky, height: f32) f32 {
    const through = std.math.clamp((height - sky.bottom) / @max(sky.top - sky.bottom, 1), 0, 1);
    return mix(closed(sky), 1, veil(sky, sky.bottom) * std.math.clamp(sky.shadow, 0, 1)) * (1 - through);
}

/// **A layer of clouds from below**: what `shaders/clouds.wgsl` draws of a
/// closed one, to a tenth of it, so that water mirrors the sky that is seen and
/// snow is lit by it.
pub const Under = struct {
    /// Toward the horizon.
    light: [3]f32,
    /// How much brighter it is straight up: the sun through a thin layer.
    gain: f32,

    /// How bright this makes a white thing that faces up, in units of `light`.
    pub fn onGround(self: *const Under) f32 {
        return 1 + 0.7 * self.gain;
    }

    /// `env_clouds_under` in the shader.
    pub fn at(self: *const Under, rise: f32, roughness: f32) [3]f32 {
        const wide = 0.02 + 0.6 * roughness;
        const part = std.math.clamp((rise + wide) / (2 * wide), 0, 1);
        const up = @max(rise, 0) * @max(rise, 0);
        const sees = mix(from_ground, 1 + self.gain * mix(up, 0.5, roughness), part * part * (3 - 2 * part));
        return .{ self.light[0] * sees, self.light[1] * sees, self.light[2] * sees };
    }
};

/// What the ground under a closed sky sends back up, over the sky's own.
const from_ground: f32 = 0.25;

/// `sun` is its light and `sun_up` how high it stands (a sine), `around` the
/// sky's over the clouds and `below` the ground's.
pub fn under(sky: *const clouds.Sky, look: *const Lookup, sun: [3]f32, sun_up: f32, around: [3]f32, below: [3]f32) Under {
    const high = @max(sun_up, 0);
    const deep = look.cover[3] * (look.layer[1] - look.layer[0]) * tall(look.cover[1], 1) * 0.6;
    var out = Under{ .light = undefined, .gain = 0 };
    for (&out.light, sun, around, below, sky.color) |*light, direct, from_sky, from_below, color| {
        light.* = @max((from_sky + direct * high * 0.1) / (1 + 0.055 * deep) + from_below * 0.5, 0) * color;
    }
    const straight = 0.115 * high * high * @exp(-deep / 22) * (sun[0] + sun[1] + sun[2]) / 3;
    const mean = (out.light[0] + out.light[1] + out.light[2]) / 3;
    if (mean > 1e-6) out.gain = straight / mean;
    return out;
}

/// The light from all around under this sky, as nine coefficients: `share` of
/// it is the clouds' own, from above and thrown back by the ground.
pub fn overcast(sh: *[9][4]f32, from: *const Under, up: [3]f32, share: f32) void {
    const top = from.onGround();
    const even = (top + from_ground) * 0.5 / 0.282095;
    const leans = (top - from_ground) * 0.5 / 0.488603;
    const parts = [9]f32{ even, leans * up[1], leans * up[2], leans * up[0], 0, 0, 0, 0, 0 };
    for (sh, parts) |*coefficient, part| for (coefficient[0..3], from.light) |*channel, light| {
        channel.* = mix(channel.*, light * part, share);
    };
}

fn mix(from: f32, to: f32, share: f32) f32 {
    return from + (to - from) * share;
}

test {
    _ = @import("cloud_cover_tests.zig");
}
