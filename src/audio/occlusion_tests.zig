//! Occlusion tests (docs/AUDIO.md → "Occlusion"), on a `no_device` engine with
//! a stand-in for physics (`Occluder`): an open source sounds bit for bit like
//! one with no `AudioOcclusion`, a blocked one is quieter by the component's
//! gain and muffled by its low-pass (a high tone loses far more than a low one),
//! the change is smoothed, and the ray budget holds. The same thing against a
//! real wall in a Session is `src/ops/audiophys_tests.zig`.
const std = @import("std");
const audio = @import("audio.zig");
const wav = @import("wav.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const AudioSource = components.AudioSource;
const allocator = std.testing.allocator;
const Entity = u32;

/// A project with a low and a high tone, one second each.
pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    pub fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buf);
        const root = try allocator.dupe(u8, buf[0..len]);
        errdefer allocator.free(root);
        try tmp.dir.createDirPath(std.testing.io, "assets");
        for ([_]struct { name: []const u8, hertz: f32 }{ .{ .name = "low.wav", .hertz = 200 }, .{ .name = "high.wav", .hertz = 4000 } }) |tone| {
            const clip = try std.fs.path.join(allocator, &.{ root, "assets", tone.name });
            defer allocator.free(clip);
            try wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 1.0, tone.hertz);
        }
        return .{ .tmp = tmp, .root = root };
    }

    pub fn deinit(self: *Fixture) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// A physics stand-in: answers `wall`, and remembers what it was asked.
const FakeWall = struct {
    wall: bool,
    asked: usize = 0,
    from: math.Vec = math.vec3_zero,
    to: math.Vec = math.vec3_zero,
    source: Entity = 0,
    listener: Entity = 0,

    fn blocked(ctx: *anyopaque, from: math.Vec, to: math.Vec, source: Entity, listener: Entity) bool {
        const self: *FakeWall = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        self.from = from;
        self.to = to;
        self.source = source;
        self.listener = listener;
        return self.wall;
    }

    fn hook(self: *FakeWall) audio.engine.Occluder {
        return .{ .ctx = self, .blocked = blocked };
    }
};

/// A listener at the origin and one flat source 4 m away playing `clip`,
/// with `occlusion` (or none).
pub fn scene(world: *World, clip: []const u8, occlusion: ?components.AudioOcclusion) !struct { ears: Entity, speaker: Entity } {
    const ears = try world.createNamedEntity("Ears");
    try world.setComponent(ears, Transform, .{});
    try world.setComponent(ears, components.AudioListener, .{});
    const speaker = try world.createNamedEntity("Speaker");
    try world.setComponent(speaker, Transform, .{ .position = math.vec3(4, 0, 0) });
    var source = AudioSource{};
    source.setClip(clip);
    try world.setComponent(speaker, AudioSource, source);
    if (occlusion) |settings| try world.setComponent(speaker, components.AudioOcclusion, settings);
    return .{ .ears = ears, .speaker = speaker };
}

/// Tick `ticks` times, pulling 800 frames each, and keep the last pull.
pub fn play(engine: *audio.AudioEngine, world: *World, ticks: usize, out: *[800 * 2]f32) !void {
    for (0..ticks) |_| {
        engine.update(world, 1.0 / 60.0);
        if (engine.readFrames(out) != 800) return error.ShortRead;
    }
}

pub fn rms(block: []const f32) f64 {
    var sum: f64 = 0;
    for (block) |sample| sum += @as(f64, sample) * @as(f64, sample);
    return @sqrt(sum / @as(f64, @floatFromInt(block.len)));
}

/// The last 800 frames of `ticks` ticks of `clip`, with `occlusion` and a wall
/// that is `wall`.
fn hear(fixture: *Fixture, clip: []const u8, occlusion: ?components.AudioOcclusion, wall: bool, ticks: usize) ![800 * 2]f32 {
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var fake = FakeWall{ .wall = wall };
    engine.occluder = fake.hook();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try scene(&world, clip, occlusion);
    var block: [800 * 2]f32 = undefined;
    try play(engine, &world, ticks, &block);
    return block;
}

test "an open occluded source sounds bit for bit like one with no AudioOcclusion" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const plain = try hear(&fixture, "assets/high.wav", null, false, 6);
    const open = try hear(&fixture, "assets/high.wav", .{}, false, 6);
    try std.testing.expect(rms(&plain) > 0.05);
    try std.testing.expectEqualSlices(f32, &plain, &open);
}

test "blocked: quieter by the component's gain, and muffled — a high tone loses far more than a low one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const walls = components.AudioOcclusion{ .volume = 0.4, .cutoff = 1200, .smoothing = 0 };
    const low_open = rms(&try hear(&fixture, "assets/low.wav", walls, false, 6));
    const low_blocked = rms(&try hear(&fixture, "assets/low.wav", walls, true, 6));
    const high_open = rms(&try hear(&fixture, "assets/high.wav", walls, false, 6));
    const high_blocked = rms(&try hear(&fixture, "assets/high.wav", walls, true, 6));
    // 200 Hz sits well under the 1.2 kHz cutoff: it is the gain, 0.4, and
    // the filter's own few per cent (two one-poles: 1 / (1 + (f/fc)^2) = 0.97).
    const low_ratio = low_blocked / low_open;
    try std.testing.expect(low_ratio > 0.36 and low_ratio < 0.41);
    // 4 kHz is 1.7 octaves above it: the wall takes it down to a few per cent.
    const high_ratio = high_blocked / high_open;
    try std.testing.expect(high_ratio < 0.06);
    try std.testing.expect(high_ratio < low_ratio / 5);
}

test "the occlusion moves over smoothing seconds, not at once" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var fake = FakeWall{ .wall = true };
    engine.occluder = fake.hook();
    var world = World.init(allocator);
    defer world.deinit();
    const made = try scene(&world, "assets/low.wav", .{ .smoothing = 0.1 });
    var block: [800 * 2]f32 = undefined;
    try play(engine, &world, 1, &block);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 6.0), engine.occlusionOf(made.speaker).?, 1e-5);
    try play(engine, &world, 2, &block);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), engine.occlusionOf(made.speaker).?, 1e-5);
    try play(engine, &world, 4, &block);
    try std.testing.expectEqual(@as(f32, 1), engine.occlusionOf(made.speaker).?);
    // The wall opens: back down at the same pace.
    fake.wall = false;
    try play(engine, &world, 3, &block);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), engine.occlusionOf(made.speaker).?, 1e-5);
}

test "the ray is asked from the listener to the source, naming both so neither blocks itself" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var fake = FakeWall{ .wall = false };
    engine.occluder = fake.hook();
    var world = World.init(allocator);
    defer world.deinit();
    const made = try scene(&world, "assets/low.wav", .{});
    var block: [800 * 2]f32 = undefined;
    try play(engine, &world, 2, &block);
    try std.testing.expectEqual(@as(usize, 2), fake.asked);
    try std.testing.expectEqual(math.vec3(0, 0, 0), fake.from);
    try std.testing.expectEqual(math.vec3(4, 0, 0), fake.to);
    try std.testing.expectEqual(made.speaker, fake.source);
    try std.testing.expectEqual(made.ears, fake.listener);
}

test "with no physics to ask, nothing ever blocks" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    const made = try scene(&world, "assets/low.wav", .{ .smoothing = 0 });
    var block: [800 * 2]f32 = undefined;
    try play(engine, &world, 3, &block);
    try std.testing.expectEqual(@as(f32, 0), engine.occlusionOf(made.speaker).?);
}

test "past the ray budget the occluded sources take turns" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var fake = FakeWall{ .wall = false };
    engine.occluder = fake.hook();
    var world = World.init(allocator);
    defer world.deinit();
    const ears = try world.createNamedEntity("Ears");
    try world.setComponent(ears, Transform, .{});
    try world.setComponent(ears, components.AudioListener, .{});
    const total = audio.engine.max_occlusion_rays + 16;
    for (0..total) |index| {
        const speaker = try world.createNamedEntity("Speaker");
        try world.setComponent(speaker, Transform, .{ .position = math.vec3(@floatFromInt(index), 0, 1) });
        var source = AudioSource{ .volume = 0.01 };
        source.setClip("assets/low.wav");
        try world.setComponent(speaker, AudioSource, source);
        try world.setComponent(speaker, components.AudioOcclusion, .{});
    }
    var block: [800 * 2]f32 = undefined;
    // The first frame knows no count yet: it tests the first batch.
    try play(engine, &world, 1, &block);
    try std.testing.expectEqual(audio.engine.max_occlusion_rays, fake.asked);
    // Every frame after casts exactly the budget, and two frames cover all.
    fake.asked = 0;
    try play(engine, &world, 2, &block);
    try std.testing.expectEqual(2 * audio.engine.max_occlusion_rays, fake.asked);
}
