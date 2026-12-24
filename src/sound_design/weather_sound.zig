//! **What the weather sounds like** (docs/AUDIO.md → "The weather"), made as
//! it is heard: no file, and no two claps of thunder alike. Thunder is noise
//! from the many pieces of a bolt that reach an ear one after another: a crack
//! close by, and from far away, where the air has taken all that is high, a long
//! roll. Rain is a hiss with single drops in it, wind a noise about a note that
//! rises as it blows harder, sand a hiss higher than the rain's. Under a roof
//! everything is duller and lower, and the rain drums on it.
//!
//! Core tier and pure: `fill` makes samples from what it was told. The mixer
//! asks for them on its own thread through `audio/nodes.zig`'s `Weather`.
const std = @import("std");
const synth = @import("synth.zig");

/// Claps that are heard at the same time; another takes the oldest's place.
pub const most_claps = 4;

/// One strike as an ear hears it, from the moment its sound arrives.
pub const Clap = struct {
    seed: u32,
    /// Metres to it.
    distance: f32,
    /// 0 to 1.
    strength: f32 = 1,
    /// -1 all from the left, 1 all from the right.
    side: f32 = 0,
};

/// What is in the air around an ear.
pub const Air = struct {
    /// 0 to 1.
    rain: f32 = 0,
    sand: f32 = 0,
    /// Metres a second.
    wind: f32 = 0,

    fn silent(self: *const Air) bool {
        return self.rain < 1e-4 and self.sand < 1e-4 and self.wind < 0.05;
    }
};

/// Samples between two looks at how a filter has to stand.
const block = 64;
const most_pieces = 9;

const Thunder = struct {
    rng: synth.Rng,
    filter: synth.Filter = .{},
    rate: f32,
    age: u32 = 0,
    length: u32,
    /// When each piece of the bolt arrives, and how loud it is.
    pieces: [most_pieces]Piece = @splat(.{}),
    count: u32,
    target: f32 = 0,
    level: f32 = 0,
    /// The share of the level that is left after one sample, and how much of
    /// the way to a louder one is gone in one.
    fall: f32,
    rise: f32,
    /// Hertz: at the start, and how loud noise under it has to be made.
    cutoff: f32,
    even: f32 = 0,
    loud: f32,
    sides: [2]f32,

    const Piece = struct { at: u32 = 0, height: f32 = 0 };

    fn init(clap: Clap, rate: f32) Thunder {
        var rng = synth.Rng.init(clap.seed);
        const far = std.math.clamp(clap.distance, 0, 20_000);
        const near = 1 / (1 + far / 900);
        const seconds = 2.5 + @min(far / 1200, 4) + rng.between(0, 1.5);
        var self = Thunder{
            .rng = undefined,
            .rate = rate,
            .length = @intFromFloat(seconds * rate),
            .count = 5 + rng.below(most_pieces - 5 + 1),
            .fall = 1 - 1 / (rate * (0.22 + 0.5 * (1 - near))),
            .rise = 1 / (rate * (0.0015 + 0.12 * (1 - near))),
            .cutoff = 110 + 5200 / (1 + far / 260),
            .loud = 0.85 * std.math.clamp(clap.strength, 0, 1) * near,
            .sides = undefined,
        };
        // From far away the pieces are as loud as each other: it rolls.
        for (self.pieces[0..self.count], 0..) |*piece, index| {
            piece.* = if (index == 0)
                .{ .at = 0, .height = 1 }
            else
                .{ .at = @intFromFloat(rng.between(0.05, 0.6) * seconds * rate), .height = rng.between(0.25, 1 - 0.4 * near) };
        }
        const side = std.math.clamp(clap.side, -1, 1) * 0.7;
        self.sides = .{ @sqrt((1 - side) * 0.5) * std.math.sqrt2, @sqrt((1 + side) * 0.5) * std.math.sqrt2 };
        for (&self.sides) |*one| one.* = @min(one.*, 1.1);
        self.rng = rng;
        return self;
    }

    /// The next sample, or null once it is over.
    fn next(self: *Thunder) ?f32 {
        if (self.age >= self.length) return null;
        if (self.age % block == 0) {
            // What is high in it goes first.
            const seconds = @as(f32, @floatFromInt(self.age)) / self.rate;
            const cutoff = 70 + (self.cutoff - 70) * (0.25 + 0.75 * synth.pow2(-seconds / 0.7));
            self.filter.tune(cutoff * synth.rate / self.rate, std.math.sqrt2);
            // White noise under a filter is quieter by what the filter takes.
            self.even = 1 / (0.577 * @sqrt(1.11 * cutoff / (self.rate * 0.5)));
        }
        for (self.pieces[0..self.count]) |piece| {
            if (piece.at == self.age) self.target = @min(self.target + piece.height, 1.4);
        }
        self.target *= self.fall;
        self.level += (self.target - self.level) * self.rise;
        const noise = self.filter.process(self.rng.signed()).low * self.even * self.level;
        const left = @as(f32, @floatFromInt(self.length - self.age)) / (self.rate * 0.5);
        self.age += 1;
        // Loud pieces lean on each other, and none is past full.
        return noise / (1 + @abs(noise)) * self.loud * @min(left, 1);
    }
};

/// Rain, wind and sand, each side its own noise.
const Blowing = struct {
    rng: synth.Rng,
    rate: f32,
    age: u32 = 0,
    hiss: [2]synth.Filter = @splat(.{}),
    drops: [2]synth.Filter = @splat(.{}),
    drumming: [2]synth.Filter = @splat(.{}),
    gust: [2]synth.Filter = @splat(.{}),
    grains: [2]synth.Filter = @splat(.{}),
    wind_loud: f32 = 0,

    /// Hertz the drops ring at, and how many reach each ear in a second of the
    /// hardest rain.
    const drop_pitch = [2]f32{ 2300, 2700 };
    const most_drops: f32 = 160;

    fn init(rate: f32) Blowing {
        var self = Blowing{ .rng = .init(0x3A1), .rate = rate };
        const same = synth.rate / rate;
        for (&self.hiss, &self.drops, &self.drumming, &self.grains, drop_pitch) |*hiss, *drops, *drumming, *grains, pitch| {
            drumming.tune(420 * same, 1);
            hiss.tune(3000 * same, 2);
            drops.tune(pitch * same, 0.25);
            grains.tune(4200 * same, std.math.sqrt2);
        }
        return self;
    }

    fn next(self: *Blowing, air: *const Air, roof: f32) [2]f32 {
        if (self.age % block == 0) {
            const speed = std.math.clamp(air.wind, 0, 40);
            // How wide the noise about the note is, and so how loud.
            const note = 120 + 22 * speed;
            for (&self.gust) |*filter| filter.tune(note * synth.rate / self.rate, 0.5);
            const part = speed / 20;
            const even = 1 / (0.577 * @sqrt(0.785 * note / (self.rate * 0.5)));
            self.wind_loud = @min(0.12 * part * @sqrt(part), 0.17) * even * 0.5;
        }
        self.age +%= 1;
        const rain = 0.28 * @sqrt(air.rain);
        const sand = 0.09 * air.sand * @min(0.3 + air.wind / 20, 1.2);
        const drums = 0.4 * air.rain * roof;
        var both: [2]f32 = undefined;
        for (&both, 0..) |*side, index| {
            const noise = self.rng.signed();
            var drop: f32 = 0;
            if (self.rng.unit() * self.rate < air.rain * most_drops) {
                const size = self.rng.signed();
                drop = size * @abs(size);
            }
            side.* = self.hiss[index].process(noise).band * rain +
                self.drops[index].process(drop).band * 0.6 +
                self.drumming[index].process(noise).band * drums +
                self.gust[index].process(noise).band * self.wind_loud +
                self.grains[index].process(noise).high * sand;
        }
        return both;
    }
};

/// Everything of the weather that is heard. One thread's own.
pub const WeatherSound = struct {
    rate: f32,
    /// 0 silent … 1, and how much of the sky is roofed over: where they go.
    level_to: f32 = 1,
    roof_to: f32 = 0,
    air_to: Air = .{},
    level: f32 = 1,
    roof: f32 = 0,
    air: Air = .{},
    blowing: Blowing,
    claps: [most_claps]?Thunder = @splat(null),
    under: [2]synth.Filter = @splat(.{}),

    pub fn init(sample_rate: u32) WeatherSound {
        const rate: f32 = @floatFromInt(@max(sample_rate, 8000));
        var self = WeatherSound{ .rate = rate, .blowing = .init(rate) };
        for (&self.under) |*filter| filter.tune(650 * synth.rate / self.rate, std.math.sqrt2);
        return self;
    }

    pub fn thunder(self: *WeatherSound, clap: Clap) void {
        var slot: usize = 0;
        var oldest: u32 = 0;
        for (&self.claps, 0..) |*held, index| {
            const age = if (held.*) |*one| one.age else {
                slot = index;
                break;
            };
            if (age >= oldest) {
                oldest = age;
                slot = index;
            }
        }
        self.claps[slot] = .init(clap, self.rate);
    }

    /// The next samples, one behind the other for each of `channels`.
    pub fn fill(self: *WeatherSound, out: []f32, channels: usize) void {
        if (channels == 0) return;
        const slow = 1 / (self.rate * 0.12);
        const slower = 1 / (self.rate * 0.4);
        const calm = self.air.silent() and self.air_to.silent();
        var at: usize = 0;
        while (at + channels <= out.len) : (at += channels) {
            self.level += (self.level_to - self.level) * slow;
            self.roof += (self.roof_to - self.roof) * slow;
            self.air.rain += (self.air_to.rain - self.air.rain) * slower;
            self.air.sand += (self.air_to.sand - self.air.sand) * slower;
            self.air.wind += (self.air_to.wind - self.air.wind) * slower;
            var both: [2]f32 = if (calm) .{ 0, 0 } else self.blowing.next(&self.air, self.roof);
            for (&self.claps) |*held| if (held.*) |*clap| {
                const sample = clap.next() orelse {
                    held.* = null;
                    continue;
                };
                for (&both, clap.sides) |*side, share| side.* += sample * share;
            };
            for (&both, &self.under) |*side, *filter| {
                const dull = filter.process(side.*).low;
                side.* = (side.* + (dull * 0.7 - side.*) * self.roof) * self.level;
            }
            const frame = out[at..][0..channels];
            if (channels == 1) {
                frame[0] = (both[0] + both[1]) * 0.5;
            } else for (frame, 0..) |*sample, channel| {
                sample.* = if (channel < 2) both[channel] else 0;
            }
        }
        // Told to be silent, it has nothing to go on with later.
        if (self.level_to == 0 and self.level < 1e-3) self.claps = @splat(null);
    }
};

test {
    _ = @import("weather_sound_tests.zig");
}
