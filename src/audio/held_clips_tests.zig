//! The sounds that are kept unpacked: each clip once, with its length and who
//! plays it, and together what the engine's own count says.
const std = @import("std");
const held_clips = @import("held_clips.zig");
const audio = @import("audio.zig");
const wav = @import("wav.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;

const testing = std.testing;
const allocator = std.testing.allocator;
const AudioSource = components.AudioSource;

fn speaker(world: *World, clip: []const u8, load: components.LoadMode) !u32 {
    const entity = try world.createEntity();
    var source = AudioSource{ .load = load };
    source.setClip(clip);
    try world.setComponent(entity, AudioSource, source);
    return entity;
}

test "each clip kept unpacked is told once, with its length and the first who plays it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    try tmp.dir.createDirPath(testing.io, "assets");
    for ([_]struct { []const u8, f32 }{ .{ "assets/blip.wav", 0.25 }, .{ "assets/song.wav", 2 }, .{ "assets/rain.wav", 1 } }) |clip| {
        const path = try std.fs.path.join(allocator, &.{ root, clip[0] });
        defer allocator.free(path);
        try wav.writeBlip(allocator, path, .{ .sample_rate = 48_000, .channels = 1 }, clip[1], 440);
    }
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = root });
    defer engine.destroy();
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var world = World.init(allocator);
    defer world.deinit();
    _ = try speaker(&world, "assets/rain.wav", .stream);
    const first = try speaker(&world, "assets/blip.wav", .decode);
    _ = try speaker(&world, "assets/blip.wav", .decode);
    const jukebox = try speaker(&world, "assets/song.wav", .decode);
    engine.update(&world, 1.0 / 60.0);

    const clips = try held_clips.collect(arena.allocator(), engine);
    try testing.expectEqual(2, clips.len);
    var total: u64 = 0;
    for (clips) |clip| {
        total += clip.bytes;
        const long = std.mem.eql(u8, clip.file, "assets/song.wav");
        if (!long) try testing.expectEqualStrings("assets/blip.wav", clip.file);
        try testing.expectApproxEqAbs(if (long) @as(f64, 2) else 0.25, clip.seconds, 0.01);
        try testing.expectEqual(if (long) jukebox else first, clip.entity);
    }
    try testing.expectEqual(engine.memoryBytes(), total);
}
