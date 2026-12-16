//! Reverb zone tests (docs/AUDIO.md → "Reverb zones"): a click is played and
//! the mix is pulled; in a room the click RINGS — there is sound after the
//! clip has ended — and anywhere else the end of the clip is exact silence.
//! Every assertion is a number off the pulled frames.
const std = @import("std");
const audio = @import("audio.zig");
const wav = @import("wav.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const AudioSource = components.AudioSource;
const allocator = std.testing.allocator;

/// A project with `assets/click.wav`: 50 ms of 880 Hz, over long before the
/// measurements that follow it.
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
        const clip = try std.fs.path.join(allocator, &.{ root, "assets", "click.wav" });
        defer allocator.free(clip);
        try wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 0.05, 880);
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Fixture) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// A listener at `at`, a click on `bus` next to it, and (optionally) a zone
/// around the origin.
fn scene(world: *World, bus: []const u8, listener_at: math.Vec, zone: ?components.ReverbZone) !void {
    const ears = try world.createNamedEntity("Ears");
    try world.setComponent(ears, Transform, .{ .position = listener_at });
    try world.setComponent(ears, components.AudioListener, .{});
    const clicker = try world.createNamedEntity("Click");
    var source = AudioSource{};
    source.setClip("assets/click.wav");
    source.bus = @splat(0);
    @memcpy(source.bus[0..bus.len], bus);
    source.bus_len = @intCast(bus.len);
    try world.setComponent(clicker, AudioSource, source);
    if (zone) |room| {
        const hall = try world.createNamedEntity("Hall");
        try world.setComponent(hall, Transform, .{});
        try world.setComponent(hall, components.ReverbZone, room);
    }
}

/// Tick once, pull `frames` (stereo) and answer their RMS.
fn pullRms(engine: *audio.AudioEngine, world: *World, frames: usize) !f64 {
    const block = try allocator.alloc(f32, frames * 2);
    defer allocator.free(block);
    engine.update(world, 1.0 / 60.0);
    if (engine.readFrames(block) != frames) return error.ShortRead;
    var sum: f64 = 0;
    for (block) |sample| sum += @as(f64, sample) * @as(f64, sample);
    return @sqrt(sum / @as(f64, @floatFromInt(block.len)));
}

/// The click (the first 60 ms), then what is left 60…460 ms after it.
const Heard = struct { click: f64, tail: f64 };

fn listen(fixture: *Fixture, bus: []const u8, listener_at: math.Vec, zone: ?components.ReverbZone) !Heard {
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    try scene(&world, bus, listener_at, zone);
    const click = try pullRms(engine, &world, 2880);
    const tail = try pullRms(engine, &world, 19200);
    return .{ .click = click, .tail = tail };
}

test "in a reverb zone a click rings on after it ends; outside one the end is silence" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const hall = components.ReverbZone{ .size = .{ 10, 5, 10, 0 }, .wet = 0.5, .room_size = 0.8, .fade = 0 };
    const dry = try listen(&fixture, "sfx", math.vec3(0, 1, 0), null);
    const wet = try listen(&fixture, "sfx", math.vec3(0, 1, 0), hall);
    try std.testing.expect(dry.click > 0.05);
    // No zone: once the 50 ms clip is over, not one sample is left.
    try std.testing.expectEqual(@as(f64, 0), dry.tail);
    // In the hall: the room is still ringing 60–460 ms later…
    try std.testing.expect(wet.tail > 0.002);
    // …and the click itself is as loud as it was (the room adds, it never
    // takes the dry sound away).
    try std.testing.expect(wet.click >= dry.click * 0.99);
}

test "a listener outside the zone hears the room dry" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const hall = components.ReverbZone{ .size = .{ 10, 5, 10, 0 }, .wet = 0.5, .fade = 0 };
    const outside = try listen(&fixture, "sfx", math.vec3(30, 1, 0), hall);
    try std.testing.expect(outside.click > 0.05);
    try std.testing.expectEqual(@as(f64, 0), outside.tail);
}

test "music and ui are not in the room" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const hall = components.ReverbZone{ .size = .{ 10, 5, 10, 0 }, .wet = 0.5, .fade = 0 };
    for ([_][]const u8{ "music", "ui" }) |bus| {
        const heard = try listen(&fixture, bus, math.vec3(0, 1, 0), hall);
        try std.testing.expect(heard.click > 0.05);
        try std.testing.expectEqual(@as(f64, 0), heard.tail);
    }
    // …while a bus the project adds is (anything but music and ui is a world bus).
    try std.testing.expect(audio.engine.inRoom("ambience"));
    try std.testing.expect(audio.engine.inRoom("voice"));
}

test "a bigger room rings longer" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const small = try listen(&fixture, "sfx", math.vec3(0, 1, 0), .{ .size = .{ 10, 5, 10, 0 }, .wet = 0.5, .room_size = 0.1, .fade = 0 });
    const large = try listen(&fixture, "sfx", math.vec3(0, 1, 0), .{ .size = .{ 10, 5, 10, 0 }, .wet = 0.5, .room_size = 0.95, .fade = 0 });
    try std.testing.expect(large.tail > small.tail * 1.5);
}

test "the room fades in with the listener's depth inside the zone" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    // 1 m inside a face with a 2 m fade: half the room.
    try scene(&world, "sfx", math.vec3(9, 0, 0), .{ .size = .{ 10, 5, 10, 0 }, .wet = 0.4, .fade = 2 });
    _ = try pullRms(engine, &world, 960);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), engine.currentRoom().wet, 1e-5);
    // The reverb glides to it over the block it was told in.
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), engine.reverb.currentWet(), 1e-5);
}

test "the same click in the same room rings the same samples twice (determinism)" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const hall = components.ReverbZone{ .size = .{ 10, 5, 10, 0 }, .wet = 0.6, .room_size = 0.7, .fade = 0 };
    const first = try listen(&fixture, "sfx", math.vec3(0, 1, 0), hall);
    const second = try listen(&fixture, "sfx", math.vec3(0, 1, 0), hall);
    try std.testing.expectEqual(first.tail, second.tail);
}
