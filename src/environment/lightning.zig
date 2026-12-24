//! **When and where lightning strikes** (docs/RENDERING.md → "Lightning"): a
//! function of the `Weather`'s seed, its ticks and the place on the land, so a
//! strike is the same one on every machine, in a replay and after a load, and
//! nothing has to be kept of it. Its light is made of the ticks since; the
//! thunder comes as much later as sound takes (`thunderAfter`).
//!
//! Integer hashes and plain arithmetic decide a strike. How it is shown and
//! heard is each viewer's own and may read `Viewer.flash`; a strike may not.
const std = @import("std");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const weather_rules = @import("weather.zig");
const clouds = @import("clouds.zig");
const cloud_cover = @import("cloud_cover.zig");

/// The land is laid out in squares of this many metres; each has at most one
/// strike in a turn.
pub const square: f32 = 3000;
/// Ticks in a turn. All that strikes in one, strikes together, so however many
/// squares are seen there are never more than `most_strokes` flashes a second.
pub const turn_ticks: u32 = 150;
/// The chance of a square in a turn of the worst storm: over the nine around a
/// viewer about one strike in five seconds.
const chance: f32 = 0.055;
pub const most_strokes = 3;
/// The latest a strike begins in its turn, and the longest its strokes go on:
/// together they leave a second before the next turn's.
const latest_begin: u32 = 53;
const longest: u32 = 36;
comptime {
    std.debug.assert(latest_begin + longest + 60 < turn_ticks);
}

/// Metres a second.
pub const speed_of_sound: f32 = 343;
const ticks_a_second: f32 = 60;

/// How the scene lies on the land.
pub const Land = struct {
    /// Where the scene's zero is, in metres along X and Z (`FloatingOrigin`).
    origin: [2]f64 = .{ 0, 0 },
    ground: cloud_cover.Ground = .{},

    pub fn of(world: *const World, ground: cloud_cover.Ground) Land {
        return .{ .origin = clouds.originOf(world), .ground = ground };
    }
};

pub const Strike = struct {
    /// The `Weather.age` it begins at.
    began: u32,
    /// The ground under it, in the scene, and the way up from there.
    place: [3]f32,
    up: [3]f32,
    /// Whether a bolt comes down; most stay inside the clouds.
    bolt: bool,
    /// How bright and loud: 0.5 to 1, less where the storm is only just enough.
    strength: f32,
    /// Its own number: another strike, another one.
    number: u32,
    /// Ticks from the beginning to each stroke; the first is 0.
    strokes: [most_strokes]u32,
    count: u32,

    /// Its light `ticks` after it began, 0 to 1: strokes that come at once and
    /// go in a tenth of a second, and a glow behind them.
    pub fn sharp(self: *const Strike, ticks: f32) f32 {
        if (!(ticks >= 0)) return 0;
        var most: f32 = 0;
        for (self.strokes[0..self.count], 0..) |stroke, index| {
            const since = ticks - @as(f32, @floatFromInt(stroke));
            if (since < 0) break;
            const height: f32 = if (index == 0) 1 else 0.55 + 0.4 * share(self.number, @intCast(20 + index));
            most = @max(most, height * (0.85 * @exp(-since / 4) + 0.15 * @exp(-since / 14)));
        }
        return most * self.strength;
    }

    /// The same strike for eyes that take no flash: it comes in half a second,
    /// goes in one and a half, and is weak.
    pub fn slow(self: *const Strike, ticks: f32) f32 {
        const rise = smooth(ticks / 36);
        const fall = 1 - smooth((ticks - 36) / 90);
        return 0.22 * rise * fall * self.strength;
    }

    /// Its light for a viewer who has `flash` of what flashes.
    pub fn light(self: *const Strike, ticks: f32, flash: f32) f32 {
        const part = std.math.clamp(finite(flash, 1), 0, 1);
        return self.slow(ticks) * (1 - part) + self.sharp(ticks) * part;
    }
};

/// The strikes of one turn around a viewer, at most one in each of the squares
/// that touch the viewer's own (cubes, around a planet).
pub const Strikes = struct {
    items: [27]Strike = undefined,
    len: usize = 0,

    pub fn slice(self: *const Strikes) []const Strike {
        return self.items[0..self.len];
    }
};

/// What strikes around `eye` in turn `turn` of a storm this strong. The number
/// of `turn` is `age / turn_ticks`.
pub fn inTurn(seed: i32, strong: f32, turn: u32, eye: [3]f32, land: Land) Strikes {
    var all: Strikes = .{};
    if (!(strong > 0)) return all;
    const round = land.ground.radius > 0;
    var here: [3]f64 = undefined;
    for (&here, eye, 0..) |*lane, value, axis| {
        lane.* = @floatCast(finite(value, 0));
        if (round) lane.* -= land.ground.centre[axis];
    }
    if (!round) {
        here[0] += land.origin[0];
        here[1] = 0;
        here[2] += land.origin[1];
    }
    const whole = hash(@bitCast(seed), turn, .{ 0, 0, 0 });
    const began = turn *% turn_ticks +% mixed(whole, 1) % (latest_begin + 1);
    const count = 1 + mixed(whole, 2) % most_strokes;
    var strokes: [most_strokes]u32 = @splat(0);
    for (1..most_strokes) |index| strokes[index] = strokes[index - 1] + 7 + mixed(whole, @intCast(2 + index)) % 12;
    std.debug.assert(strokes[most_strokes - 1] <= longest);

    var step: [3]i32 = undefined;
    step[1] = if (round) -1 else 0;
    while (step[1] <= @as(i32, if (round) 1 else 0)) : (step[1] += 1) {
        step[0] = -1;
        while (step[0] <= 1) : (step[0] += 1) {
            step[2] = -1;
            while (step[2] <= 1) : (step[2] += 1) {
                var cell: [3]i32 = undefined;
                for (&cell, here, step) |*lane, at, aside| {
                    lane.* = @as(i32, @intFromFloat(std.math.clamp(@floor(at / square), -5e8, 5e8))) + aside;
                }
                const own = hash(whole, 7, cell);
                const needed = share(own, 1) / chance;
                if (needed >= strong) continue;
                var point: [3]f64 = undefined;
                for (&point, cell, 0..) |*lane, number, axis| {
                    lane.* = (@as(f64, @floatFromInt(number)) + share(own, @intCast(2 + axis))) * square;
                }
                var up = [3]f32{ 0, 1, 0 };
                var place: [3]f32 = undefined;
                if (round) {
                    const far = @sqrt(point[0] * point[0] + point[1] * point[1] + point[2] * point[2]);
                    // A cube counts for the piece of the ground beside it.
                    if (far < 1 or @abs(far - land.ground.radius) >= square * 0.5) continue;
                    for (&up, &place, point, land.ground.centre) |*away, *lane, at, centre| {
                        away.* = @floatCast(at / far);
                        lane.* = away.* * land.ground.radius + centre;
                    }
                } else {
                    place = .{ @floatCast(point[0] - land.origin[0]), land.ground.centre[1], @floatCast(point[2] - land.origin[1]) };
                }
                all.items[all.len] = .{
                    .began = began,
                    .place = place,
                    .up = up,
                    .bolt = mixed(own, 6) % 5 < 2,
                    // One the storm is only just strong enough for grows with it.
                    .strength = (0.5 + 0.5 * share(own, 7)) * @min((strong - needed) * 10, 1),
                    .number = own,
                    .strokes = strokes,
                    .count = count,
                };
                all.len += 1;
            }
        }
    }
    return all;
}

/// The strike to show at one moment, or null where the sky is dark.
pub const Shown = struct {
    strike: Strike,
    /// 0 to 1.
    light: f32,
};

/// What lights the clouds around `eye` now: the brightest there. Nothing in a
/// scene that does not play, whose weather has no ticks yet.
pub fn shown(world: *const World, eye: [3]f32, land: Land) ?Shown {
    const weather = components.weather_mod.active(world) orelse return null;
    if (!weather.begun or weather.age == 0) return null;
    const strong = weather_rules.nowOf(weather).lightning;
    if (!(strong > 0)) return null;
    // The strokes are apart by ticks, and a flash is a person's: in a game that
    // goes faster than life more than three would come in a second. It is the
    // slow light then, and weaker by as much as it is faster.
    const pace = @max(finite(world.viewer.pace, 1), 1);
    const flash = if (pace > 1) 0 else world.viewer.flash;
    var best: ?Shown = null;
    var most: f32 = 0;
    const turn = weather.age / turn_ticks;
    // The slow light of the turn before may still be there.
    for ([_]u32{ turn, turn -% 1 }) |one| {
        if (one > turn) continue;
        for (inTurn(weather.seed, strong, one, eye, land).slice()) |strike| {
            if (strike.began > weather.age) continue;
            const light = strike.light(@floatFromInt(weather.age - strike.began), flash) / pace;
            if (light < 0.002) continue;
            const seen = light / (1 + squared(eye, strike.place) / (square * square));
            if (seen <= most) continue;
            most = seen;
            best = .{ .strike = strike, .light = light };
        }
    }
    return best;
}

/// Seconds after a strike at `place` until its thunder is heard at `ear`.
pub fn thunderAfter(ear: [3]f32, place: [3]f32) f32 {
    return @sqrt(squared(ear, place)) / speed_of_sound;
}

fn squared(a: [3]f32, b: [3]f32) f32 {
    var sum: f32 = 0;
    for (a, b) |one, other| sum += (one - other) * (one - other);
    return sum;
}

fn smooth(value: f32) f32 {
    const x = std.math.clamp(value, 0, 1);
    return x * x * (3 - 2 * x);
}

fn finite(value: f32, fallback: f32) f32 {
    return if (std.math.isFinite(value)) value else fallback;
}

fn hash(seed: u32, turn: u32, cell: [3]i32) u32 {
    var value = mixed(seed, turn);
    for (cell) |lane| value = mixed(value, @bitCast(lane));
    return value;
}

/// One more number out of a number: a round of MurmurHash3 and its finish.
fn mixed(value: u32, more: u32) u32 {
    var k = more *% 0xcc9e2d51;
    k = std.math.rotl(u32, k, 15) *% 0x1b873593;
    var out = std.math.rotl(u32, value ^ k, 13) *% 5 +% 0xe6546b64;
    out = (out ^ (out >> 16)) *% 0x85ebca6b;
    out = (out ^ (out >> 13)) *% 0xc2b2ae35;
    return out ^ (out >> 16);
}

/// 0 to 1, from 24 bits.
fn share(value: u32, more: u32) f32 {
    return @as(f32, @floatFromInt(mixed(value, more) >> 8)) / 16_777_216.0;
}

test {
    _ = @import("lightning_tests.zig");
}
