//! **The sounds an effect can have without a file** (docs/EFFECTS.md ->
//! "Sounds"): `made:<name>` is one of the engine's own, made from numbers when
//! it is first heard — the short ones of `sound_design/sfx.zig`, and here the
//! ones that go round: a fire's crackle, rain, wind, a portal's hum.
//!
//! What goes round is built from whole turns and from noise folded over its
//! own end, so where it starts again cannot be heard.
const std = @import("std");
const synth = @import("../sound_design/synth.zig");
const sfx = @import("../sound_design/sfx.zig");

const Allocator = std.mem.Allocator;

/// The ones that go round.
pub const Loop = enum { crackle, rain, wind, hum, fizz };

const loop_seconds = 4;
const loop_frames: usize = loop_seconds * synth.sample_rate;
/// How much of the end is laid over the start.
const fold_frames: usize = synth.sample_rate / 2;

/// Every sound there is, the ones that go round first.
pub fn names() []const []const u8 {
    return comptime @typeInfo(Loop).@"enum".field_names ++ @typeInfo(sfx.Preset).@"enum".field_names;
}

pub fn exists(name: []const u8) bool {
    return std.meta.stringToEnum(Loop, name) != null or std.meta.stringToEnum(sfx.Preset, name) != null;
}

/// The samples of `made:<name>`: mono, `synth.sample_rate` a second. Free
/// them with `allocator`.
pub fn render(allocator: Allocator, name: []const u8) error{ OutOfMemory, NoSuchSound }![]f32 {
    if (std.meta.stringToEnum(Loop, name)) |loop| return renderLoop(allocator, loop);
    const preset = std.meta.stringToEnum(sfx.Preset, name) orelse return error.NoSuchSound;
    const sound = try sfx.render(allocator, sfx.preset(preset, 1));
    return sound.samples;
}

fn renderLoop(allocator: Allocator, loop: Loop) error{OutOfMemory}![]f32 {
    const long = try allocator.alloc(f32, loop_frames + fold_frames);
    defer allocator.free(long);
    @memset(long, 0);
    switch (loop) {
        .crackle => {
            addNoise(long, 11, .{ .low = 60, .high = 320, .gain = 0.9, .sway = 0.35 });
            addNoise(long, 12, .{ .low = 900, .high = 5200, .gain = 0.05, .sway = 0.2 });
            addPops(long, 13, .{ .each_second = 14, .low = 900, .high = 5200, .seconds = 0.012, .gain = 0.55 });
            addPops(long, 14, .{ .each_second = 2.5, .low = 260, .high = 900, .seconds = 0.03, .gain = 0.7 });
        },
        .rain => {
            addNoise(long, 21, .{ .low = 1400, .high = 9000, .gain = 0.32, .sway = 0.08 });
            addNoise(long, 22, .{ .low = 250, .high = 1100, .gain = 0.18, .sway = 0.12 });
            addPops(long, 23, .{ .each_second = 60, .low = 2200, .high = 7500, .seconds = 0.004, .gain = 0.22 });
        },
        .wind => {
            addNoise(long, 31, .{ .low = 160, .high = 520, .gain = 1.1, .sway = 0.6 });
            addNoise(long, 32, .{ .low = 600, .high = 1500, .gain = 0.22, .sway = 0.75 });
        },
        .hum => addNoise(long, 41, .{ .low = 1800, .high = 6000, .gain = 0.045, .sway = 0.8 }),
        .fizz => {
            addNoise(long, 51, .{ .low = 3000, .high = 11000, .gain = 0.3, .sway = 0.3 });
            addPops(long, 52, .{ .each_second = 45, .low = 2500, .high = 9000, .seconds = 0.005, .gain = 0.4 });
        },
    }
    const out = try allocator.alloc(f32, loop_frames);
    @memcpy(out, long[0..loop_frames]);
    // What runs past the end goes on under the start, fading as it comes in.
    for (0..fold_frames) |index| {
        const share = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(fold_frames));
        out[index] = out[index] * @sqrt(share) + long[loop_frames + index] * @sqrt(1 - share);
    }
    // Tones fit the loop as they are.
    if (loop == .hum) addTones(out, &.{ 55, 55.25, 82.5, 110.25, 165, 220.5 }, 0.12);
    level(out);
    return out;
}

/// Noise between `low` and `high` hertz that swells and falls `sway` of its
/// strength, a whole number of times in the loop.
const Noise = struct { low: f32, high: f32, gain: f32, sway: f32 };

fn addNoise(out: []f32, seed: u64, noise: Noise) void {
    var rng = synth.Rng.init(seed);
    var above: synth.Filter = .{};
    var below: synth.Filter = .{};
    above.tune(noise.low, std.math.sqrt2);
    below.tune(noise.high, std.math.sqrt2);
    const slow: f32 = @floatFromInt(1 + rng.below(2));
    const quick: f32 = @floatFromInt(3 + rng.below(4));
    const first = rng.unit();
    const second = rng.unit();
    for (out, 0..) |*sample, index| {
        const turns = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(loop_frames));
        const swell = 1 + noise.sway * (0.65 * synth.sine(first + turns * slow) + 0.35 * synth.sine(second + turns * quick));
        const passed = below.process(above.process(rng.signed()).high).low;
        sample.* += passed * noise.gain * swell;
    }
}

/// Short bursts of noise at uneven moments.
const Pops = struct { each_second: f32, low: f32, high: f32, seconds: f32, gain: f32 };

fn addPops(out: []f32, seed: u64, pops: Pops) void {
    var rng = synth.Rng.init(seed);
    const count: usize = @intFromFloat(pops.each_second * @as(f32, @floatFromInt(out.len)) / synth.rate);
    for (0..count) |_| {
        const start: usize = @intFromFloat(rng.unit() * @as(f32, @floatFromInt(out.len)));
        const pitch = rng.between(pops.low, pops.high);
        const loud = rng.unit();
        const strength = pops.gain * (0.15 + 0.85 * loud * loud * loud);
        const frames: usize = @intFromFloat(pops.seconds * rng.between(0.5, 1.8) * synth.rate);
        var filter: synth.Filter = .{};
        filter.tune(pitch, 0.35);
        for (0..frames) |index| {
            const left = 1 - @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(frames));
            // Round the end of the long take, so none is cut in half there.
            const at = (start + index) % out.len;
            out[at] += filter.process(rng.signed()).band * strength * left * left * @min(@as(f32, @floatFromInt(index)) / 20, 1);
        }
    }
}

/// Tones that fit the loop: each frequency is moved to the nearest whole
/// number of turns.
fn addTones(out: []f32, tones: []const f32, gain: f32) void {
    for (tones, 0..) |tone, nth| {
        const turns = @round(tone * loop_seconds);
        const swell: f32 = @floatFromInt(1 + nth % 3);
        const softer = gain / @as(f32, @floatFromInt(1 + nth / 2));
        for (out, 0..) |*sample, index| {
            const round = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(loop_frames));
            const phase = round * turns;
            sample.* += synth.sine(phase - @floor(phase)) * softer * (0.75 + 0.25 * synth.sine(round * swell + @as(f32, @floatFromInt(nth)) * 0.17));
        }
    }
}

/// Bring a loop to the loudness its neighbours have, with no peak past full.
fn level(out: []f32) void {
    var sum: f64 = 0;
    var peak: f32 = 0;
    for (out) |sample| {
        sum += @as(f64, sample) * sample;
        peak = @max(peak, @abs(sample));
    }
    const loud: f32 = @floatCast(@sqrt(sum / @as(f64, @floatFromInt(out.len))));
    if (!(loud > 0)) return;
    const gain = @min(0.14 / loud, sfx.ceiling / peak);
    for (out) |*sample| sample.* *= gain;
}

test {
    _ = @import("made_sounds_tests.zig");
}
