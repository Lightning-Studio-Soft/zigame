//! One-shots an effect plays (docs/EFFECTS.md -> "Sounds"): sounds that are no
//! file, ones that go round, and how far they are heard. On a `no_device`
//! engine, like every audio test.
const std = @import("std");
const audio = @import("audio.zig");
const World = @import("../ecs/world.zig").World;
const math = @import("../math/vec.zig");

const testing = std.testing;
const rate = 48_000;

/// A quarter of a second of a 440 Hz tone.
fn tone() [rate / 4]f32 {
    var samples: [rate / 4]f32 = undefined;
    for (&samples, 0..) |*sample, index| sample.* = 0.5 * @sin(@as(f32, @floatFromInt(index)) * 440.0 * std.math.tau / rate);
    return samples;
}

/// How loud the mix is over the next `frames` sixtieths of a second.
fn loudness(engine: *audio.AudioEngine, world: *World, frames: usize) !f64 {
    var sum: f64 = 0;
    var count: usize = 0;
    for (0..frames) |_| {
        engine.update(world, 1.0 / 60.0);
        var block: [2 * rate / 60]f32 = undefined;
        _ = engine.readFrames(&block);
        for (block) |sample| sum += @as(f64, sample) * sample;
        count += block.len;
    }
    return @sqrt(sum / @as(f64, @floatFromInt(count)));
}

test "effects: a sound that is no file plays by its name, once it is given" {
    const engine = try audio.AudioEngine.create(testing.allocator, .{ .project_dir = "" });
    defer engine.destroy();
    var world = World.init(testing.allocator);
    defer world.deinit();

    try testing.expect(!engine.hasMade("made:tone"));
    const samples = tone();
    try testing.expect(engine.addMade("made:tone", &samples, rate));
    try testing.expect(engine.addMade("made:tone", &samples, rate));
    try testing.expect(engine.hasMade("made:tone"));
    try testing.expect(engine.playOneShot("made:tone", .{}) != 0);
    try testing.expect(try loudness(engine, &world, 8) > 0.05);
    _ = try loudness(engine, &world, 30);
    try testing.expectEqual(@as(usize, 0), engine.oneShotCount());
}

test "effects: a sound that goes round is heard until it is stopped" {
    const engine = try audio.AudioEngine.create(testing.allocator, .{ .project_dir = "" });
    defer engine.destroy();
    var world = World.init(testing.allocator);
    defer world.deinit();
    const samples = tone();
    try testing.expect(engine.addMade("made:tone", &samples, rate));

    const crackle = engine.playOneShot("made:tone", .{ .looping = true });
    // Four times its length later.
    _ = try loudness(engine, &world, 60);
    try testing.expect(try loudness(engine, &world, 8) > 0.05);
    // As many as there is room for: the one that goes round is not the one cut.
    for (0..audio.AudioEngine.max_one_shots + 4) |_| _ = engine.playOneShot("made:tone", .{ .volume = 0 });
    try testing.expect(engine.isSoundPlaying(crackle));
    try testing.expect(engine.stopSound(crackle));
    _ = try loudness(engine, &world, 30);
    try testing.expect(try loudness(engine, &world, 8) < 0.001);
}

test "effects: a linear falloff is silent at its reach" {
    const engine = try audio.AudioEngine.create(testing.allocator, .{ .project_dir = "" });
    defer engine.destroy();
    var world = World.init(testing.allocator);
    defer world.deinit();
    const samples = tone();
    try testing.expect(engine.addMade("made:tone", &samples, rate));

    const near: audio.engine.OneShotOptions = .{ .position = math.Vec{ 2, 0, 0, 0 }, .max_distance = 40, .attenuation = .linear, .looping = true };
    var far = near;
    far.position = math.Vec{ 41, 0, 0, 0 };
    const beside = engine.playOneShot("made:tone", near);
    try testing.expect(try loudness(engine, &world, 8) > 0.05);
    _ = engine.stopSound(beside);
    _ = engine.playOneShot("made:tone", far);
    _ = try loudness(engine, &world, 4);
    try testing.expect(try loudness(engine, &world, 8) < 0.001);
}
