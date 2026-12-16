//! Meter tests (docs/AUDIO.md → "Meters"): a `no_device` engine is ticked and
//! pulled, the same frames the meter saw are measured here, and the two
//! numbers must agree — so a meter is proved against the mix itself, not
//! against a number someone expected.
const std = @import("std");
const audio = @import("audio.zig");
const wav = @import("wav.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;

const AudioSource = components.AudioSource;
const allocator = std.testing.allocator;

/// A project directory with `assets/blip.wav` (0.25 s, 440 Hz, peak 0.8).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buf);
        const root = try allocator.dupe(u8, buf[0..len]);
        errdefer allocator.free(root);
        try tmp.dir.createDirPath(std.testing.io, "assets");
        const clip = try std.fs.path.join(allocator, &.{ root, "assets", "blip.wav" });
        defer allocator.free(clip);
        try wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 0.25, 440);
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Fixture) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// 50 ms at 48 kHz: one meter window.
const window: usize = 2400;

/// Tick once and pull exactly one window (interleaved stereo) into `out`.
fn pullWindow(engine: *audio.AudioEngine, world: *World, out: *[window * 2]f32) !void {
    engine.update(world, 1.0 / 20.0);
    const read = engine.readFrames(out);
    if (read != window) return error.ShortRead;
}

/// RMS and peak over every sample of a block — what a meter must report.
fn measure(block: []const f32) audio.Level {
    var sum: f64 = 0;
    var peak: f32 = 0;
    for (block) |sample| {
        sum += @as(f64, sample) * @as(f64, sample);
        peak = @max(peak, @abs(sample));
    }
    return .{ .rms = @floatCast(@sqrt(sum / @as(f64, @floatFromInt(block.len)))), .peak = peak };
}

fn speaker(world: *World, bus: []const u8, volume: f32) !u32 {
    const entity = try world.createNamedEntity("Speaker");
    var source = AudioSource{ .volume = volume };
    source.setClip("assets/blip.wav");
    source.bus = @splat(0);
    @memcpy(source.bus[0..bus.len], bus);
    source.bus_len = @intCast(bus.len);
    try world.setComponent(entity, AudioSource, source);
    return entity;
}

test "a bus meter reads the RMS and peak of exactly the window the mix put out" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try speaker(&world, "sfx", 1);

    var block: [window * 2]f32 = undefined;
    try pullWindow(engine, &world, &block);
    try std.testing.expectEqual(@as(u32, 1), engine.meterWindows());
    const expected = measure(&block);
    // The blip's first 50 ms: a real, loud signal (it decays from 0.8).
    try std.testing.expect(expected.rms > 0.2);
    const sfx = engine.busLevel("sfx").?;
    try std.testing.expectApproxEqRel(expected.rms, sfx.rms, 1e-4);
    try std.testing.expectApproxEqAbs(expected.peak, sfx.peak, 1e-6);
    // Two windows on, the decaying blip is quieter, and the meter follows it.
    for (0..2) |_| try pullWindow(engine, &world, &block);
    const later = measure(&block);
    try std.testing.expect(later.rms < expected.rms * 0.5);
    try std.testing.expectApproxEqRel(later.rms, engine.busLevel("sfx").?.rms, 1e-4);
    // Only sfx is playing, so the whole mix reads the same…
    const master = engine.busLevel("master").?;
    try std.testing.expectApproxEqRel(later.rms, master.rms, 1e-4);
    // …and a bus with nothing on it reads silence, exactly.
    try std.testing.expectEqual(@as(f32, 0), engine.busLevel("music").?.rms);
    try std.testing.expectEqual(@as(f32, 0), engine.busLevel("music").?.peak);
    try std.testing.expect(engine.busLevel("nonsense") == null);
}

test "a meter falls to zero once the sound has ended" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try speaker(&world, "sfx", 1);
    var block: [window * 2]f32 = undefined;
    try pullWindow(engine, &world, &block);
    try std.testing.expect(engine.busLevel("sfx").?.rms > 0.2);
    // The clip is 0.25 s: five windows. Two more and it is long gone.
    for (0..7) |_| try pullWindow(engine, &world, &block);
    try std.testing.expectEqual(@as(f32, 0), measure(&block).rms);
    try std.testing.expectEqual(@as(f32, 0), engine.busLevel("sfx").?.rms);
    try std.testing.expectEqual(@as(f32, 0), engine.masterLevel().peak);
}

test "turning a bus down reads quieter on its meter by exactly its gain" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try speaker(&world, "voice", 1);
    var block: [window * 2]f32 = undefined;
    try pullWindow(engine, &world, &block);
    const loud = engine.busLevel("voice").?;

    const quiet_engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer quiet_engine.destroy();
    try std.testing.expect(quiet_engine.setBusVolume("voice", 0.25));
    var quiet_world = World.init(allocator);
    defer quiet_world.deinit();
    _ = try speaker(&quiet_world, "voice", 1);
    try pullWindow(quiet_engine, &quiet_world, &block);
    const quiet = quiet_engine.busLevel("voice").?;
    try std.testing.expectApproxEqRel(loud.rms * 0.25, quiet.rms, 1e-4);
    try std.testing.expectApproxEqRel(loud.peak * 0.25, quiet.peak, 1e-4);
}

test "the master meter is every strip together" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try speaker(&world, "sfx", 0.5);
    _ = try speaker(&world, "music", 0.25);
    var block: [window * 2]f32 = undefined;
    for (0..2) |_| try pullWindow(engine, &world, &block);
    const mix = measure(&block);
    try std.testing.expectApproxEqRel(mix.rms, engine.masterLevel().rms, 1e-4);
    try std.testing.expectApproxEqAbs(mix.peak, engine.masterLevel().peak, 1e-6);
    // The same clip at half and at a quarter: the strips read 2 : 1.
    const sfx = engine.busLevel("sfx").?.rms;
    const music = engine.busLevel("music").?.rms;
    try std.testing.expectApproxEqRel(@as(f32, 2), sfx / music, 1e-3);
}
