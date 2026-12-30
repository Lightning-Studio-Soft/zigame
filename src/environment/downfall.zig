//! **What falls out of the sky** (docs/RENDERING.md → "Rain, snow and sand"):
//! how many drops, flakes and grains there are around the camera, how fast they
//! fall and how they look, from what the `Weather` is, and where the map from
//! above lies that knows which places have a roof. Pure numbers: `gpu/downfall.zig`
//! draws them, `shaders/downfall.wgsl` places each one.
const std = @import("std");
const weather = @import("weather.zig");
const wind_mod = @import("wind.zig");
const cloud_cover = @import("cloud_cover.zig");

pub const Ground = cloud_cover.Ground;

/// `rendering.weather_quality` in `project.json`.
pub const Quality = enum(u8) {
    /// By the graphics card: high on one of its own, medium on one inside the
    /// processor and in a browser.
    auto = 0,
    low = 1,
    medium = 2,
    high = 3,

    /// What this quality means; `slow` is what `auto` asks.
    pub fn picture(self: Quality, slow: bool) Picture {
        return switch (self) {
            .auto => if (slow) Quality.medium.picture(slow) else Quality.high.picture(slow),
            .low => .{ .part = 4, .texels = 512, .puddles = false },
            .medium => .{ .part = 2, .texels = 1024, .puddles = false },
            .high => .{ .part = 1, .texels = 1024, .puddles = true },
        };
    }
};

pub const Picture = struct {
    /// There are as many drops as there can be, over this.
    part: u32,
    /// Texels along each side of the map from above.
    texels: u32,
    /// Whether wet ground has water standing on it with rings in it and snow
    /// comes in patches, or both are plain (`forward_pipeline.Weathering`).
    puddles: bool,
};

/// What one of them is (`FALL_*` in `shaders/downfall_frame.wgsl`).
pub const Kind = enum(u8) { drop = 0, flake = 1, splash = 2, veil = 3, bolt = 4 };

/// `FallLayer` in `shaders/downfall_frame.wgsl`: so many of one kind in a box
/// around the camera.
pub const Layer = extern struct {
    velocity: [4]f32,
    moved: [4]f32,
    shape: [4]f32,
    color: [4]f32,
    places: [4]u32,
};

pub const most_layers = 10;

/// What a kind of weather lets fall, at its full strength.
const Made = struct {
    kind: Kind,
    count: u32,
    /// Metres along a side of its box: a power of two, so that the wind's
    /// `longest_way` is a whole number of them.
    box: f32,
    /// Half as thick as one, in metres.
    thick: f32,
    /// How many seconds of its way it shows.
    seconds: f32,
    hides: f32,
    color: [3]f32,
    /// How much of a light goes straight on through it.
    straight: f32,
};

/// Metres a second down, and the share of the wind it goes along with.
const Way = struct { down: f32, wind: f32 };

const rain_way = Way{ .down = 8.5, .wind = 0.5 };
const snow_way = Way{ .down = 1.1, .wind = 1 };
const sand_way = Way{ .down = 0.6, .wind = 1 };

const water = [3]f32{ 1.15, 1.15, 1.2 };
const white = [3]f32{ 1.6, 1.6, 1.65 };
const sand = [3]f32{ 1.15, 0.86, 0.53 };
// Grains of its haze's own colour would not be seen before it.
const bright_sand = [3]f32{ 1.6, 1.24, 0.8 };
const dark_sand = [3]f32{ 0.34, 0.23, 0.13 };

const rain_layers = [_]Made{
    .{ .kind = .drop, .count = 8192, .box = 16, .thick = 0.0016, .seconds = 1.0 / 45.0, .hides = 0.6, .color = water, .straight = 0.6 },
    .{ .kind = .drop, .count = 16384, .box = 64, .thick = 0.012, .seconds = 1.0 / 18.0, .hides = 0.3, .color = water, .straight = 0.6 },
    .{ .kind = .splash, .count = 2048, .box = 16, .thick = 0.035, .seconds = 0, .hides = 0.5, .color = water, .straight = 0.5 },
};
const snow_layers = [_]Made{
    // A few large ones by the eye.
    .{ .kind = .flake, .count = 512, .box = 8, .thick = 0.014, .seconds = 1.0 / 90.0, .hides = 0.8, .color = white, .straight = 0.1 },
    .{ .kind = .flake, .count = 12288, .box = 16, .thick = 0.009, .seconds = 1.0 / 90.0, .hides = 0.95, .color = white, .straight = 0.1 },
    .{ .kind = .flake, .count = 16384, .box = 64, .thick = 0.028, .seconds = 1.0 / 90.0, .hides = 0.8, .color = white, .straight = 0.1 },
};
const sand_layers = [_]Made{
    .{ .kind = .drop, .count = 6144, .box = 16, .thick = 0.003, .seconds = 1.0 / 90.0, .hides = 0.7, .color = bright_sand, .straight = 0.4 },
    .{ .kind = .drop, .count = 6144, .box = 16, .thick = 0.003, .seconds = 1.0 / 90.0, .hides = 0.7, .color = dark_sand, .straight = 0.4 },
    .{ .kind = .veil, .count = 2048, .box = 64, .thick = 0.6, .seconds = 0.25, .hides = 0.22, .color = sand, .straight = 0.4 },
};

comptime {
    for (rain_layers ++ snow_layers ++ sand_layers) |made| {
        // Half the wind too starts over at a whole number of boxes.
        std.debug.assert(@rem(wind_mod.longest_way * rain_way.wind, made.box) == 0);
    }
    std.debug.assert(rain_layers.len + snow_layers.len + sand_layers.len + 1 <= most_layers);
}

/// A bolt of lightning on its way from a cloud to the ground.
pub const Bolt = struct {
    from: [3]f32,
    to: [3]f32,
    color: [3]f32,
    /// How much of what is behind it hides: 0 is no longer there.
    hides: f32,
    number: u32,
};
/// The straight pieces of one: 64 down and four branches of 16.
const bolt_pieces: u32 = 128;
/// Half as thick as one, in metres, with the light around it.
const bolt_thick: f32 = 1.2;

/// One moment of the weather, as what falls has to know it.
pub const Moment = struct {
    now: weather.Now,
    /// Metres the wind has come, or null where nobody plays and it stands: then
    /// the clock says how far.
    carried: ?[2]f32,
    seconds: f64,
    /// Away from the ground.
    up: [3]f32 = .{ 0, 1, 0 },
    /// How much of it there is where the camera is: none over the clouds.
    share: f32 = 1,
    bolt: ?Bolt = null,
};

pub const Falling = struct {
    layers: [most_layers]Layer = undefined,
    len: u32 = 0,
    /// Drops in all of them.
    total: u32 = 0,

    pub fn slice(self: *const Falling) []const Layer {
        return self.layers[0..self.len];
    }

    fn add(self: *Falling, made: []const Made, way: Way, amount: f32, moment: *const Moment, part: u32) void {
        if (!(amount > 0)) return;
        const blown = along(moment.now.wind, moment.up);
        var velocity: [3]f32 = undefined;
        for (&velocity, blown, moment.up) |*out, push, up| out.* = push * way.wind - up * way.down;
        const come = along(moment.carried orelse .{ 0, 0 }, moment.up);
        for (made, 0..) |one, own| {
            var moved: [3]f32 = undefined;
            for (&moved, 0..) |*out, axis| {
                const wind: f64 = if (moment.carried == null) @as(f64, blown[axis]) * moment.seconds else come[axis];
                const far = wind * way.wind - @as(f64, moment.up[axis]) * way.down * moment.seconds;
                out.* = @floatCast(@mod(far, @as(f64, one.box)));
            }
            const count = one.count / part;
            self.layers[self.len] = .{
                .velocity = .{ velocity[0], velocity[1], velocity[2], one.box },
                .moved = .{ moved[0], moved[1], moved[2], @floatFromInt(@backingInt(one.kind)) },
                .shape = .{ one.thick, one.seconds, one.hides, @min(amount, 1) },
                .color = .{ one.color[0], one.color[1], one.color[2], one.straight },
                // Its places are its own: they stay where they are when
                // something else begins to fall, or ends.
                .places = .{ self.total, count, 0, @intCast(own) },
            };
            self.len += 1;
            self.total += count;
        }
    }

    /// There all through a storm, seen or not: a strike makes no new buffer.
    fn addBolt(self: *Falling, bolt: ?Bolt) void {
        const one = bolt orelse Bolt{ .from = .{ 0, 1, 0 }, .to = .{ 0, 0, 0 }, .color = .{ 0, 0, 0 }, .hides = 0, .number = 0 };
        self.layers[self.len] = .{
            .velocity = .{ one.from[0], one.from[1], one.from[2], 0 },
            .moved = .{ one.to[0], one.to[1], one.to[2], @floatFromInt(@backingInt(Kind.bolt)) },
            .shape = .{ bolt_thick, 0, one.hides, 1 },
            .color = .{ one.color[0], one.color[1], one.color[2], 0 },
            .places = .{ self.total, bolt_pieces, one.number, 0 },
        };
        self.len += 1;
        self.total += bolt_pieces;
    }
};

/// Everything that falls at this moment; empty is nothing at all.
pub fn falling(moment: *const Moment, part: u32) Falling {
    var all: Falling = .{};
    const share = std.math.clamp(moment.share, 0, 1);
    all.add(&rain_layers, rain_way, moment.now.rain * share, moment, @max(part, 1));
    all.add(&snow_layers, snow_way, moment.now.snow * share, moment, @max(part, 1));
    all.add(&sand_layers, sand_way, moment.now.sand * share, moment, @max(part, 1));
    if (moment.now.lightning > 0) all.addBolt(moment.bolt);
    return all;
}

/// The wind over the ground there: what of X and Z is not up or down.
fn along(flat: [2]f32, up: [3]f32) [3]f32 {
    const rise = flat[0] * up[0] + flat[1] * up[2];
    return .{ flat[0] - up[0] * rise, -up[1] * rise, flat[1] - up[2] * rise };
}

/// How much falls `height` metres up under clouds from `bottom` to `top`: all
/// of it under them, none over them.
pub fn shareAt(height: f32, bottom: f32, top: f32) f32 {
    return 1 - std.math.clamp((height - bottom) / @max(top - bottom, 1), 0, 1);
}

/// Seconds a splash lives.
pub const splash_seconds: f64 = 0.3;
/// Seconds after which every flake has swayed a whole number of times.
const sway_seconds: f64 = 6;

/// The splashes' whole lives so far, and how far the next one is.
pub fn splashAt(seconds: f64) [2]f32 {
    const lives = @max(seconds, 0) / splash_seconds;
    // Whole numbers a float holds, and the same picture an hour later.
    return .{ @floatCast(@mod(@floor(lives), 65_536)), @floatCast(lives - @floor(lives)) };
}

pub fn swayAt(seconds: f64) f32 {
    return @floatCast(@mod(seconds / sway_seconds, 1) * std.math.tau);
}

/// **The map from above**: what stands highest at each place around the camera,
/// seen straight down. It stays where it is until the camera has left the
/// middle of it, so what stands still is drawn into it once.
pub const Above = struct {
    middle: [3]f32,
    /// Along its columns, along its rows, and away from the ground.
    u: [3]f32,
    v: [3]f32,
    up: [3]f32,

    /// Metres along a side: what falls in the largest box, and the way the
    /// camera goes in one cell.
    pub const side: f32 = 96;
    /// Whole texels of a map of either size, so that a roof's edge is at the same
    /// spot of the world in the map before and the one after.
    const cell: f32 = 12;
    const story: f32 = 64;
    /// Metres it sees over its middle and under it.
    pub const over: f32 = 1000;
    pub const under: f32 = 400;

    pub fn around(eye: [3]f32, ground: Ground) Above {
        if (ground.radius <= 0) return .{
            .middle = .{ snapped(eye[0], cell), snapped(eye[1], story), snapped(eye[2], cell) },
            .u = .{ 1, 0, 0 },
            .v = .{ 0, 0, 1 },
            .up = .{ 0, 1, 0 },
        };
        var from: [3]f32 = undefined;
        for (&from, eye, ground.centre) |*out, here, centre| out.* = here - centre;
        const radius = @max(length(from), 1e-3);
        var up: [3]f32 = undefined;
        for (&up, from) |*out, part| out.* = snapped(part / radius * ground.radius, cell);
        up = normalized(up);
        const aside = if (@abs(up[2]) < 0.9) [3]f32{ 0, 0, 1 } else [3]f32{ 1, 0, 0 };
        const u = normalized(cross(up, aside));
        const far = snapped(radius, story);
        return .{
            .middle = .{ ground.centre[0] + up[0] * far, ground.centre[1] + up[1] * far, ground.centre[2] + up[2] * far },
            .u = u,
            .v = cross(u, up),
            .up = up,
        };
    }

    /// Whether a camera at `eye` goes on with this map: it is two metres over the
    /// border of its cell before it takes the next, so one that sways there has
    /// none drawn again. The two and the half of a cell are the eight metres
    /// `env_open_sky` counts with.
    pub fn stillAround(self: *const Above, eye: [3]f32) bool {
        for ([_][3]f32{ self.u, self.v, self.up }, [_]f32{ cell, cell, story }) |axis, size| {
            if (!(@abs(dot(axis, eye) + self.row(axis)[3]) <= size / 2 + 2)) return false;
        }
        return true;
    }

    /// An axis as the shader reads it: `dot(axis.xyz, point) + axis.w` metres
    /// from the middle.
    pub fn row(self: *const Above, axis: [3]f32) [4]f32 {
        return .{ axis[0], axis[1], axis[2], -dot(axis, self.middle) };
    }

    /// World to clip space, in the engine's row-vector order; the nearest is
    /// what stands highest.
    pub fn viewProj(self: *const Above) [4][4]f32 {
        const across = self.row(self.u);
        const down = self.row(self.v);
        const high = self.row(self.up);
        var out: [4][4]f32 = undefined;
        for (&out, 0..) |*lane, index| lane.* = .{ across[index] * 2 / side, -down[index] * 2 / side, -high[index] / (over + under), 0 };
        out[3][2] += over / (over + under);
        out[3][3] = 1;
        return out;
    }

    /// Whether a box of the world can be in it.
    pub fn holds(self: *const Above, min: [3]f32, max: [3]f32) bool {
        for ([_][3]f32{ self.u, self.v }) |axis| {
            const line = self.row(axis);
            var least = line[3];
            var most = line[3];
            for (0..3) |lane| {
                const ends = [2]f32{ line[lane] * min[lane], line[lane] * max[lane] };
                least += @min(ends[0], ends[1]);
                most += @max(ends[0], ends[1]);
            }
            // A box without an end is not a number here, and may be anywhere.
            if (least > side / 2 or most < -side / 2) return false;
        }
        return true;
    }
};

/// **Where a camera without perspective looks**: the place the map from above is laid around for it.
/// Such a camera may stand anywhere along the way it looks, and shows the same: around its own place the
/// map would miss the ground of a game seen from above as soon as it stands far enough back.
///
/// How high that ground lies, the things around say: each says how far one has to go along the middle of
/// the view to come down to its height, and the place is at their mean. What the picture shows counts, and
/// less and less what lies farther outside it. Nothing comes in or leaves at once, so the place never
/// jumps and glides as the camera does. From the side nothing comes down: there a thing says how far off
/// it stands, the farther the less it counts, or a mountain behind the game would draw the place away.
pub const Looked = struct {
    eye: [3]f32,
    forward: [3]f32,
    up: [3]f32,
    /// How far what is under the camera is along the middle of the view, for a metre it is lower.
    onward: f32,
    /// 1 looking down at the ground, 0 from the side, and between them for a camera that turns.
    down: f32,
    sum: f64 = 0,
    weights: f64 = 0,

    /// Metres down for a metre of the way: from the side up to the one, from above from the other on (12 and 17 degrees).
    const level: f32 = 0.2;
    const steep: f32 = 0.3;

    pub fn from(eye: [3]f32, forward: [3]f32, ground: Ground) Looked {
        var away: [3]f32 = undefined;
        for (&away, eye, ground.centre) |*out, here, centre| out.* = here - centre;
        const up: [3]f32 = if (ground.radius > 0) normalized(away) else .{ 0, 1, 0 };
        const sinks = -dot(forward, up);
        return .{
            .eye = eye,
            .forward = forward,
            .up = up,
            .onward = 1 / @max(sinks, level),
            .down = std.math.clamp((sinks - level) / (steep - level), 0, 1),
        };
    }

    /// A thing stands at `point`, which the picture shows at `shown`: its middle is 0, its edges are -1 and
    /// 1, and what is farther out lies beside it.
    pub fn add(self: *Looked, point: [3]f32, shown: [2]f32) void {
        const out: f64 = shown[0] * shown[0] + shown[1] * shown[1];
        const near = 1 / (1 + out * out);
        var to: [3]f32 = undefined;
        for (&to, point, self.eye) |*lane, there, here| lane.* = there - here;
        const off = dot(to, self.forward);
        const beside = 1 / (1 + off * off / 400);
        // Behind the camera it is in no picture.
        const weight = near * near * std.math.clamp(off, 0, 1) * (beside + (1 - beside) * self.down);
        const way = off + (-dot(to, self.up) * self.onward - off) * self.down;
        if (!std.math.isFinite(way) or !std.math.isFinite(weight)) return;
        self.sum += way * weight;
        self.weights += weight;
    }

    /// The place, never nearer than the camera and not farther than it sees. With nothing around it is on the flat land.
    pub fn place(self: *const Looked, ground: Ground, far: f32) [3]f32 {
        const mean: f32 = if (self.weights > 0) @floatCast(self.sum / self.weights) else ground.heightOf(self.eye) * self.onward * self.down;
        const way = if (std.math.isFinite(mean)) std.math.clamp(mean, 0, @max(far, 0)) else 0;
        var out: [3]f32 = undefined;
        for (&out, self.eye, self.forward) |*lane, here, along_it| lane.* = here + along_it * way;
        return out;
    }
};

fn snapped(value: f32, step: f32) f32 {
    return @round(value / step) * step;
}

fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn length(a: [3]f32) f32 {
    return @sqrt(dot(a, a));
}

fn normalized(a: [3]f32) [3]f32 {
    const size = length(a);
    if (!(size > 1e-6)) return .{ 0, 1, 0 };
    return .{ a[0] / size, a[1] / size, a[2] / size };
}

test {
    _ = @import("downfall_tests.zig");
}
