//! The weather's sound by its numbers: nobody listens in a test. Thunder is
//! loud and bright close by and soft and low from far away, it ends, it never
//! goes past full, the same strike sounds the same, and a roof takes what is
//! high. Rain, wind and sand are louder in more of them, each with a pitch of its
//! own, and nothing at all is made when there is none.
const std = @import("std");
const weather_sound = @import("weather_sound.zig");
const WeatherSound = weather_sound.WeatherSound;
const Clap = weather_sound.Clap;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const rate = 48_000;

const Heard = struct {
    /// Root of the mean square, and the loudest sample.
    loud: f32,
    peak: f32,
    /// How often it goes through zero in a second: more is higher.
    pitch: f32,

    fn of(samples: []const f32, channel: usize) Heard {
        var sum: f64 = 0;
        var peak: f32 = 0;
        var turns: f32 = 0;
        var before: f32 = 0;
        const frames = samples.len / 2;
        for (0..frames) |frame| {
            const sample = samples[frame * 2 + channel];
            sum += @as(f64, sample) * sample;
            peak = @max(peak, @abs(sample));
            if (sample * before < 0) turns += 1;
            if (sample != 0) before = sample;
        }
        return .{
            .loud = @floatCast(@sqrt(sum / @as(f64, @floatFromInt(frames)))),
            .peak = peak,
            .pitch = turns * rate / @as(f32, @floatFromInt(frames)),
        };
    }
};

fn play(sound: *WeatherSound, seconds: usize) ![]f32 {
    const out = try allocator.alloc(f32, seconds * rate * 2);
    sound.fill(out, 2);
    return out;
}

fn clapOf(clap: Clap, roof: f32) !Heard {
    var sound = WeatherSound.init(rate);
    sound.roof = roof;
    sound.roof_to = roof;
    sound.thunder(clap);
    const out = try play(&sound, 1);
    defer allocator.free(out);
    return .of(out, 0);
}

test "thunder close by is a crack, and from far away a low roll" {
    const near = try clapOf(.{ .seed = 5, .distance = 150 }, 0);
    const far = try clapOf(.{ .seed = 5, .distance = 4500 }, 0);
    try expect(near.loud > 0.1 and near.peak < 1);
    try expect(near.loud > far.loud * 3 and far.loud > 0.005);
    try expect(near.pitch > far.pitch * 1.8);
}

test "a strike sounds the same twice, another does not, and it ends" {
    var one = WeatherSound.init(rate);
    var two = WeatherSound.init(rate);
    var other = WeatherSound.init(rate);
    one.thunder(.{ .seed = 9, .distance = 800 });
    two.thunder(.{ .seed = 9, .distance = 800 });
    other.thunder(.{ .seed = 10, .distance = 800 });
    const first = try play(&one, 6);
    defer allocator.free(first);
    const second = try play(&two, 6);
    defer allocator.free(second);
    const third = try play(&other, 6);
    defer allocator.free(third);
    try std.testing.expectEqualSlices(f32, first, second);
    try expect(!std.mem.eql(f32, first, third));
    // Loud first, then less and less, then nothing at all.
    const second_long = rate * 2;
    try expect(Heard.of(first[0..second_long], 0).loud > Heard.of(first[4 * second_long ..][0..second_long], 0).loud * 3);
    for (one.claps) |held| try expect(held == null);
}

test "a roof takes what is high and some of the rest" {
    const outside = try clapOf(.{ .seed = 5, .distance = 150 }, 0);
    const inside = try clapOf(.{ .seed = 5, .distance = 150 }, 1);
    try expect(inside.loud < outside.loud * 0.7 and inside.loud > outside.loud * 0.1);
    try expect(inside.pitch < outside.pitch * 0.7);
}

test "thunder from the right is louder there, and many at once stay under full" {
    var sound = WeatherSound.init(rate);
    sound.thunder(.{ .seed = 3, .distance = 300, .side = 1 });
    const out = try play(&sound, 1);
    defer allocator.free(out);
    try expect(Heard.of(out, 1).loud > Heard.of(out, 0).loud * 1.5);

    for (0..weather_sound.most_claps + 3) |seed| sound.thunder(.{ .seed = @intCast(seed), .distance = 1500 });
    var held: usize = 0;
    for (sound.claps) |clap| held += @intFromBool(clap != null);
    try expect(held == weather_sound.most_claps);
    const many = try play(&sound, 1);
    defer allocator.free(many);
    try expect(Heard.of(many, 0).peak < 1.2);
}

test "told to be silent it fades, and has nothing left when it comes back" {
    var sound = WeatherSound.init(rate);
    sound.thunder(.{ .seed = 3, .distance = 300 });
    sound.level_to = 0;
    const out = try play(&sound, 1);
    defer allocator.free(out);
    try expect(Heard.of(out[rate..], 0).loud < 1e-2 and Heard.of(out[out.len - 2000 ..], 0).loud < 1e-3);
    sound.level_to = 1;
    const later = try play(&sound, 1);
    defer allocator.free(later);
    for (later) |sample| try expect(sample == 0);
}

fn airOf(air: weather_sound.Air, roof: f32) !Heard {
    var sound = WeatherSound.init(rate);
    sound.air = air;
    sound.air_to = air;
    sound.roof = roof;
    sound.roof_to = roof;
    const out = try play(&sound, 2);
    defer allocator.free(out);
    const left = Heard.of(out, 0);
    const right = Heard.of(out, 1);
    // The same weather at both ears, and not the same noise.
    try expect(left.loud == 0 or (@abs(left.loud / right.loud - 1) < 0.35 and left.peak != right.peak));
    return left;
}

test "more rain and more wind are louder, a harder wind is higher, and sand is the highest" {
    const drizzle = try airOf(.{ .rain = 0.2 }, 0);
    const pour = try airOf(.{ .rain = 1 }, 0);
    try expect(drizzle.loud > 0.005 and pour.loud > drizzle.loud * 1.6 and pour.loud < 0.2);
    const breeze = try airOf(.{ .wind = 4 }, 0);
    const gale = try airOf(.{ .wind = 22 }, 0);
    try expect(gale.loud > breeze.loud * 4 and gale.loud < 0.25);
    try expect(gale.pitch > breeze.pitch * 1.4);
    try expect(pour.pitch > gale.pitch * 1.5);
    const sand = try airOf(.{ .sand = 1, .wind = 0 }, 0);
    try expect(sand.pitch > pour.pitch);
    // All of it at once is not past full.
    try expect((try airOf(.{ .rain = 1, .sand = 1, .wind = 40 }, 0)).peak < 1);
}

test "a roof makes rain duller, and still air has no sound" {
    const outside = try airOf(.{ .rain = 1 }, 0);
    const inside = try airOf(.{ .rain = 1 }, 1);
    try expect(inside.loud < outside.loud * 0.7 and inside.loud > outside.loud * 0.05);
    try expect(inside.pitch < outside.pitch * 0.6);
    try expect((try airOf(.{}, 0)).peak == 0);
}

test "rain that begins comes up slowly, and one that ends is gone" {
    var sound = WeatherSound.init(rate);
    sound.air_to = .{ .rain = 1 };
    const first = try play(&sound, 3);
    defer allocator.free(first);
    try expect(Heard.of(first[0 .. rate / 25], 0).loud < Heard.of(first[first.len - rate ..], 0).loud * 0.5);
    sound.air_to = .{};
    const last = try play(&sound, 6);
    defer allocator.free(last);
    try expect(Heard.of(last[last.len - rate ..], 0).loud < 1e-3);
}
