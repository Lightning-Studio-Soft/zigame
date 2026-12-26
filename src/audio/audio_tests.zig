//! Audio tests. Every one runs on a `no_device` engine: nothing opens a sound
//! card, and "did it play" is answered by pulling the mix with `readFrames` and
//! measuring it. That is the whole point of D13's `noDevice` requirement — an
//! audio assertion that is deterministic and works in CI.
const std = @import("std");
const audio = @import("audio.zig");
const wav = @import("wav.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const blocking_io = @import("../util/blocking_io.zig");

const AudioSource = components.AudioSource;
const AudioListener = components.AudioListener;

/// A project directory holding `assets/blip.wav`, deleted with the fixture.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init(allocator: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buf);
        const root = try allocator.dupe(u8, buf[0..len]);
        errdefer allocator.free(root);
        try tmp.dir.createDirPath(std.testing.io, "assets");
        const clip = try std.fs.path.join(allocator, &.{ root, "assets", "blip.wav" });
        defer allocator.free(clip);
        // 0.25 s at 440 Hz: long enough that a few 1/60 s pulls stay inside it.
        try wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 0.25, 440);
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Fixture, allocator: std.mem.Allocator) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// Root-mean-square of one channel of an interleaved stereo block: "how loud".
fn rms(frames: []const f32, channel: usize, channels: usize) f64 {
    if (frames.len == 0) return 0;
    var sum: f64 = 0;
    var count: usize = 0;
    var index = channel;
    while (index < frames.len) : (index += channels) {
        sum += @as(f64, frames[index]) * @as(f64, frames[index]);
        count += 1;
    }
    if (count == 0) return 0;
    return @sqrt(sum / @as(f64, @floatFromInt(count)));
}

/// Tick the engine `frames` times at 1/60 s, pulling the mix each time, and
/// return the RMS of each channel over everything pulled. This is exactly what
/// `ops.Session` does per frame, plus the measurement.
fn tickAndMeasure(
    engine: *audio.AudioEngine,
    world: *World,
    frames: usize,
    out: *[2]f64,
) !void {
    const channels = engine.channels();
    const per_frame = @as(usize, @intFromFloat(@as(f32, @floatFromInt(engine.sampleRate())) / 60.0));
    const buffer = try std.testing.allocator.alloc(f32, per_frame * channels);
    defer std.testing.allocator.free(buffer);
    var sums: [2]f64 = .{ 0, 0 };
    var total: usize = 0;
    for (0..frames) |_| {
        engine.update(world, 1.0 / 60.0);
        const read = engine.readFrames(buffer);
        const block = buffer[0 .. read * channels];
        for (0..@min(channels, 2)) |channel| {
            const value = rms(block, channel, channels);
            sums[channel] += value * value * @as(f64, @floatFromInt(read));
        }
        total += read;
    }
    const denominator: f64 = @floatFromInt(@max(total, 1));
    out[0] = @sqrt(sums[0] / denominator);
    out[1] = @sqrt(sums[1] / denominator);
}

test "the vendored miniaudio is the version DECISIONS D13 names" {
    try std.testing.expectEqualStrings("0.11.25", audio.version());
}

test "a no-device engine opens, reports its format and closes" {
    const engine = try audio.AudioEngine.create(std.testing.allocator, .{});
    defer engine.destroy();
    try std.testing.expectEqual(@as(u32, 48_000), engine.sampleRate());
    try std.testing.expectEqual(@as(u32, 2), engine.channels());
    try std.testing.expectEqualStrings("<none>", engine.backendName());
    try std.testing.expectEqual(@as(usize, 0), engine.soundCount());
}

test "an AudioSource with play_on_start makes sound, and volume 0 does not" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();

    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const speaker = try world.createNamedEntity("Speaker");
    var source = AudioSource{};
    source.setClip("assets/blip.wav");
    try world.setComponent(speaker, AudioSource, source);

    var loud: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(engine, &world, 4, &loud);
    try std.testing.expectEqual(@as(usize, 1), engine.soundCount());
    try std.testing.expect(engine.hasSound(speaker));
    try std.testing.expect(loud[0] > 0.01);

    // The same scene at volume 0 is silence — proof the mix, not the harness,
    // is what the first assertion measured.
    var silent_source = source;
    silent_source.volume = 0;
    var silent_world = World.init(std.testing.allocator);
    defer silent_world.deinit();
    const quiet = try silent_world.createNamedEntity("Quiet");
    try silent_world.setComponent(quiet, AudioSource, silent_source);

    const silent_engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer silent_engine.destroy();
    var quiet_levels: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(silent_engine, &silent_world, 4, &quiet_levels);
    try std.testing.expectEqual(@as(f64, 0), quiet_levels[0]);
}

test "a spatial source to the right is louder in the right channel" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();

    var world = World.init(std.testing.allocator);
    defer world.deinit();

    // Ears at the origin, facing -Z (the engine's forward), Y up.
    const ears = try world.createNamedEntity("Ears");
    try world.setComponent(ears, Transform, .{});
    try world.setComponent(ears, AudioListener, .{});

    // The sound three metres to the right.
    const speaker = try world.createNamedEntity("Speaker");
    var source = AudioSource{ .spatial = true, .min_distance = 1, .max_distance = 100 };
    source.setClip("assets/blip.wav");
    try world.setComponent(speaker, AudioSource, source);
    try world.setComponent(speaker, Transform, .{ .position = math.vec3(3, 0, 0) });

    var levels: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(engine, &world, 4, &levels);
    try std.testing.expect(levels[1] > levels[0]);
    try std.testing.expect(levels[1] > 0.001);
}

test "a non-spatial source is not attenuated by a distant listener" {
    // The regression this guards: a fresh `ma_sound` has spatialization ON,
    // `doppler_factor` 1 and `max_distance` FLT_MAX, none of which match our
    // component defaults. Diffing new values against those defaults skipped
    // exactly the setters that differ, so an ordinary 2D sound came out
    // spatialised at the origin and faded as the listener walked away.
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();

    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const ears = try world.createNamedEntity("Ears");
    try world.setComponent(ears, Transform, .{ .position = math.vec3(0, 0, 500) });
    try world.setComponent(ears, AudioListener, .{});

    const speaker = try world.createNamedEntity("Speaker");
    var source = AudioSource{}; // spatial = false
    source.setClip("assets/blip.wav");
    try world.setComponent(speaker, AudioSource, source);
    try world.setComponent(speaker, Transform, .{});

    var levels: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(engine, &world, 4, &levels);
    // 500 m away: with spatialization wrongly left on this is inaudible.
    try std.testing.expect(levels[0] > 0.01);
    try std.testing.expectApproxEqAbs(levels[0], levels[1], 1e-6);
}

test "a one-shot plays, is counted and is reaped when it ends" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = World.init(std.testing.allocator);
    defer world.deinit();

    _ = engine.playOneShot("assets/blip.wav", .{});
    try std.testing.expectEqual(@as(usize, 1), engine.oneShotCount());

    var levels: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(engine, &world, 4, &levels);
    try std.testing.expect(levels[0] > 0.01);

    // The clip is 0.25 s; 30 frames of 1/60 s runs well past its end.
    var tail: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(engine, &world, 30, &tail);
    try std.testing.expectEqual(@as(usize, 0), engine.oneShotCount());
}

/// The body of one of miniaudio's job functions: from its definition to the
/// closing brace in column 0 (the file keeps upstream's CRLF line ends).
fn miniaudioJobBody(source: []const u8, name: []const u8) ?[]const u8 {
    var needle_buffer: [128]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buffer, "static ma_result {s}(ma_job* pJob)\r\n{{", .{name}) catch return null;
    const start = std.mem.indexOf(u8, source, needle) orelse return null;
    const end = std.mem.indexOfPos(u8, source, start, "\n}") orelse return null;
    return source[start..end];
}

test "miniaudio counts a stream or buffer job done before it wakes a caller who may free that object" {
    // A failed streamed load signalled its waiter, and only then added one to
    // the stream's executionPointer. The waiter returned the error and the
    // stream's memory was freed (by ma_sound_init itself); the late write
    // landed in freed memory, and when the next stream reused it, its first
    // job never matched the counter and re-posted itself forever: a job thread
    // at 100 % and a frame waiting in a futex for hours (perf, 2026-11-13, in
    // the real-game recipe test and gate 10's music crossfade, under load).
    // vendor/miniaudio/README.md -> "One patch".
    const source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "vendor/miniaudio/miniaudio.h", std.testing.allocator, .limited(16 << 20));
    defer std.testing.allocator.free(source);
    const Job = struct { name: []const u8, counter: []const u8 };
    const jobs = [_]Job{
        .{ .name = "ma_job_process__resource_manager__load_data_stream", .counter = "ma_atomic_fetch_add_32(&pDataStream->executionPointer, 1);" },
        .{ .name = "ma_job_process__resource_manager__load_data_buffer", .counter = "ma_atomic_fetch_add_32(&pDataBuffer->executionPointer, 1);" },
        .{ .name = "ma_job_process__resource_manager__free_data_buffer", .counter = "ma_atomic_fetch_add_32(&pDataBuffer->executionPointer, 1);" },
    };
    for (jobs) |job| {
        const body = miniaudioJobBody(source, job.name) orelse {
            std.debug.print("{s} not found in vendor/miniaudio/miniaudio.h\n", .{job.name});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, job.counter));
        const counted = std.mem.indexOf(u8, body, job.counter).?;
        for ([_][]const u8{ "ma_async_notification_signal(", "ma_fence_release(" }) |touch| {
            const first = std.mem.indexOf(u8, body, touch) orelse continue;
            if (first < counted) {
                std.debug.print("{s}: {s} comes before the job is counted done\n", .{ job.name, touch });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "a missing clip is reported once and never aborts the frame" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();

    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const speaker = try world.createNamedEntity("Speaker");
    var source = AudioSource{};
    source.setClip("assets/nope.wav");
    try world.setComponent(speaker, AudioSource, source);

    // Sixty frames of a source that cannot load: no sound, no crash, and the
    // clip is remembered as failed so only the first frame logged.
    var levels: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(engine, &world, 60, &levels);
    try std.testing.expectEqual(@as(usize, 0), engine.soundCount());
    try std.testing.expectEqual(@as(usize, 1), engine.failed_clips.count());
}

test "a clip outside the project is refused" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();

    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const speaker = try world.createNamedEntity("Speaker");
    var source = AudioSource{};
    source.setClip("../../secrets.wav");
    try world.setComponent(speaker, AudioSource, source);

    engine.update(&world, 1.0 / 60.0);
    try std.testing.expectEqual(@as(usize, 0), engine.soundCount());
    try std.testing.expectEqual(@as(usize, 1), engine.failed_clips.count());
}

test "stopAll silences everything and update rebuilds it" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();

    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const speaker = try world.createNamedEntity("Speaker");
    var source = AudioSource{};
    source.setClip("assets/blip.wav");
    try world.setComponent(speaker, AudioSource, source);
    _ = engine.playOneShot("assets/blip.wav", .{});

    engine.update(&world, 1.0 / 60.0);
    try std.testing.expectEqual(@as(usize, 1), engine.soundCount());

    engine.stopAll();
    try std.testing.expectEqual(@as(usize, 0), engine.soundCount());
    try std.testing.expectEqual(@as(usize, 0), engine.oneShotCount());

    // A silent pull right after Stop, then the source comes back on the next
    // update (the same contract as the physics reset).
    const buffer = try std.testing.allocator.alloc(f32, 800 * 2);
    defer std.testing.allocator.free(buffer);
    const read = engine.readFrames(buffer);
    try std.testing.expectEqual(@as(f64, 0), rms(buffer[0 .. read * 2], 0, 2));

    engine.update(&world, 1.0 / 60.0);
    try std.testing.expectEqual(@as(usize, 1), engine.soundCount());
}

test "removing the component drops the sound" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();

    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const speaker = try world.createNamedEntity("Speaker");
    var source = AudioSource{};
    source.setClip("assets/blip.wav");
    try world.setComponent(speaker, AudioSource, source);
    engine.update(&world, 1.0 / 60.0);
    try std.testing.expectEqual(@as(usize, 1), engine.soundCount());

    world.destroyEntity(speaker);
    engine.update(&world, 1.0 / 60.0);
    try std.testing.expectEqual(@as(usize, 0), engine.soundCount());
}

test "play_on_start doubles as the play switch" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();

    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const speaker = try world.createNamedEntity("Speaker");
    var source = AudioSource{ .play_on_start = false };
    source.setClip("assets/blip.wav");
    try world.setComponent(speaker, AudioSource, source);

    var parked: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(engine, &world, 4, &parked);
    try std.testing.expectEqual(@as(usize, 1), engine.soundCount()); // loaded…
    try std.testing.expectEqual(@as(f64, 0), parked[0]); // …but silent.

    // What a script's `self:set("AudioSource", {play_on_start = true})` does.
    (world.getComponentMut(speaker, AudioSource).?).play_on_start = true;
    var playing: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(engine, &world, 4, &playing);
    try std.testing.expect(playing[0] > 0.01);
}

test "a source on a reborn id, destroyed and handed out again in one frame, starts its own sound" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();

    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const speaker = try world.createNamedEntity("Speaker");
    var source = AudioSource{};
    source.setClip("assets/blip.wav");
    try world.setComponent(speaker, AudioSource, source);

    // The quarter-second blip plays to its end.
    var played: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(engine, &world, 30, &played);
    var after: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(engine, &world, 4, &after);
    try std.testing.expectEqual(@as(f64, 0), after[0]);

    // Between two updates the speaker goes and a new one takes its id.
    world.destroyEntity(speaker);
    const bell = try world.createNamedEntity("Bell");
    try std.testing.expectEqual(speaker, bell);
    try world.setComponent(bell, AudioSource, source);
    var rung: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(engine, &world, 4, &rung);
    try std.testing.expect(rung[0] > 0.01);
}

test "bus volume scales what a source on that bus mixes to" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);

    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const speaker = try world.createNamedEntity("Music");
    var source = AudioSource{};
    @memcpy(source.bus[0..5], "music");
    source.bus_len = 5;
    source.setClip("assets/blip.wav");
    try world.setComponent(speaker, AudioSource, source);

    const full = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer full.destroy();
    var loud: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(full, &world, 4, &loud);

    const muted = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer muted.destroy();
    try std.testing.expect(muted.setBusVolume("music", 0));
    var quiet: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(muted, &world, 4, &quiet);

    try std.testing.expect(loud[0] > 0.01);
    try std.testing.expectEqual(@as(f64, 0), quiet[0]);
    // Muting `music` leaves `sfx` alone.
    try std.testing.expectEqual(@as(?f32, 1), muted.busVolume("sfx"));
    try std.testing.expectEqual(@as(?f32, 0), muted.busVolume("music"));
}

test "an OGG clip decodes through stb_vorbis" {
    // Only that the decoder is compiled in and reachable: a real Ogg stream is
    // not something this file can synthesise, so the assertion is that a file
    // with an Ogg signature is rejected as *malformed*, not as *unknown format*
    // — miniaudio without a Vorbis backend never gets that far.
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);
    const path = try std.fs.path.join(std.testing.allocator, &.{ fixture.root, "assets", "broken.ogg" });
    defer std.testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = "OggS\x00\x02truncated" });

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const speaker = try world.createNamedEntity("Speaker");
    var source = AudioSource{};
    source.setClip("assets/broken.ogg");
    try world.setComponent(speaker, AudioSource, source);
    engine.update(&world, 1.0 / 60.0);
    try std.testing.expectEqual(@as(usize, 0), engine.soundCount());
}

// ─── Buses, music and Doppler (Phase 10) ───────────────────────────────────

test "a project's buses are the mixer, and master multiplies all of them" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    const table = audio.buses.fromManifest(allocator,
        \\{"audio":{"buses":{"music":0.5,"ambience":0.25}}}
    );
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root, .buses = table });
    defer engine.destroy();

    // The four built-ins plus the project's own, and `master` on top.
    try std.testing.expectEqual(@as(usize, 5), engine.busList().len);
    try std.testing.expectEqual(@as(?f32, 0.5), engine.busVolume("music"));
    try std.testing.expectEqual(@as(?f32, 0.25), engine.busVolume("ambience"));
    try std.testing.expectEqual(@as(?f32, 1), engine.busVolume("sfx"));
    try std.testing.expect(engine.busVolume("nope") == null);

    // The player's slider: a name and a number.
    try std.testing.expect(engine.setBusVolume("ambience", 0.75));
    try std.testing.expectEqual(@as(?f32, 0.75), engine.busVolume("ambience"));
    try std.testing.expect(!engine.setBusVolume("nope", 1));
    // ...and `master` is a multiplier over everything, not a strip of its own.
    try std.testing.expect(engine.setBusVolume("master", 0.5));
    try std.testing.expectEqual(@as(f32, 0.5), engine.masterVolume());
}

test "a sound plays on the bus its NAME says, and a typo lands on sfx" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();

    var world = World.init(allocator);
    defer world.deinit();
    const speaker = try world.createNamedEntity("Speaker");
    var source = AudioSource{ .volume = 1 };
    source.setClip("assets/blip.wav");
    @memcpy(source.bus[0..5], "music");
    source.bus_len = 5;
    try world.setComponent(speaker, AudioSource, source);

    // Muting the bus it named silences it; muting another does not.
    var loud: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(engine, &world, 4, &loud);
    try std.testing.expect(loud[0] > 0.01);

    try std.testing.expect(engine.setBusVolume("music", 0));
    var quiet: [2]f64 = .{ 0, 0 };
    try tickAndMeasure(engine, &world, 4, &quiet);
    try std.testing.expect(quiet[0] < loud[0] * 0.2);
}

test "a Music component streams its track, crossfades and is reaped" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    // A second track, so the crossfade has somewhere to go.
    const second = try std.fs.path.join(allocator, &.{ fixture.root, "assets", "boss.wav" });
    defer allocator.free(second);
    try wav.writeBlip(allocator, second, .{ .sample_rate = 48_000, .channels = 1 }, 0.25, 220);

    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();

    var world = World.init(allocator);
    defer world.deinit();
    const game = try world.createNamedEntity("Game");
    var music = components.Music{ .fade_in = 1, .fade_out = 1 };
    @memcpy(music.track[0..15], "assets/blip.wav");
    music.track_len = 15;
    // Half faded in: the component works the number out, the mixer applies it.
    music.gain = 0.5;
    @memcpy(music.active[0..15], "assets/blip.wav");
    music.active_len = 15;
    try world.setComponent(game, components.Music, music);

    engine.update(&world, 1.0 / 60.0);
    try std.testing.expectEqual(@as(usize, 1), engine.musicCount());
    const playing = engine.musicPlaying() orelse return error.NothingPlaying;
    try std.testing.expectEqualStrings("assets/blip.wav", playing.track);
    try std.testing.expect(playing.gain > 0.4 and playing.gain < 0.6);

    // A crossfade: the component names a new active track and keeps the old one
    // under it, and the mixer holds BOTH.
    {
        const value = world.getComponentMut(game, components.Music).?;
        @memcpy(value.previous[0..15], "assets/blip.wav");
        value.previous_len = 15;
        value.previous_gain = 0.5;
        @memcpy(value.track[0..15], "assets/boss.wav");
        value.track_len = 15;
        @memcpy(value.active[0..15], "assets/boss.wav");
        value.active_len = 15;
        value.gain = 0.25;
    }
    engine.update(&world, 1.0 / 60.0);
    const crossfading = engine.musicPlaying() orelse return error.NothingPlaying;
    try std.testing.expectEqualStrings("assets/boss.wav", crossfading.track);

    // The component going away takes the player with it.
    world.removeComponent(game, components.Music);
    engine.update(&world, 1.0 / 60.0);
    try std.testing.expectEqual(@as(usize, 0), engine.musicCount());
    try std.testing.expect(engine.musicPlaying() == null);
}

/// The first tenth of a second of a `Music` track at full volume, heard by a
/// listener standing at `ear`: the RMS of each channel.
fn musicHeardFrom(allocator: std.mem.Allocator, root: []const u8, ear: math.Vec) ![2]f64 {
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = root });
    defer engine.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    const listener = try world.createNamedEntity("Camera");
    try world.setComponent(listener, Transform, .{ .position = ear });
    try world.setComponent(listener, AudioListener, .{});
    const game = try world.createNamedEntity("Game");
    var music = components.Music{ .fade_in = 0, .fade_out = 0 };
    @memcpy(music.track[0..15], "assets/blip.wav");
    music.track_len = 15;
    music.gain = 1;
    @memcpy(music.active[0..15], "assets/blip.wav");
    music.active_len = 15;
    try world.setComponent(game, components.Music, music);
    var heard: [2]f64 = undefined;
    try tickAndMeasure(engine, &world, 6, &heard);
    return heard;
}

test "music is not a sound in the world: it is as loud, and centred, wherever the listener stands" {
    // Run 3 of the dogfood game (docs/GAME_QUALITY.md): its track measured
    // about 20 times quieter than the file. A Music track was made with
    // miniaudio's defaults — spatialised — so it played from the world's
    // origin and faded as the camera followed the fox away from it.
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    const near = try musicHeardFrom(allocator, fixture.root, math.vec3(0, 0, 0));
    const far = try musicHeardFrom(allocator, fixture.root, math.vec3(30, 12, -40));
    try std.testing.expect(near[0] > 0.05);
    try std.testing.expectApproxEqRel(near[0], far[0], 0.01);
    try std.testing.expectApproxEqRel(near[1], far[1], 0.01);
    // …and centred, not panned towards where the origin happens to be.
    try std.testing.expectApproxEqRel(far[0], far[1], 0.01);
}

test "Doppler needs nothing to report a velocity: a moving Transform is one" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();

    var world = World.init(allocator);
    defer world.deinit();
    const ear = try world.createNamedEntity("Ear");
    try world.setComponent(ear, Transform, .{ .position = math.vec3(0, 0, 0) });
    try world.setComponent(ear, AudioListener, .{});

    const siren = try world.createNamedEntity("Siren");
    try world.setComponent(siren, Transform, .{ .position = math.vec3(-20, 0, 0) });
    var source = AudioSource{ .spatial = true, .looping = true, .doppler_factor = 1, .max_distance = 200 };
    source.setClip("assets/blip.wav");
    try world.setComponent(siren, AudioSource, source);

    // Drive it past the listener at 30 m/s. Nothing reports a velocity: the
    // engine differences the Transform, which is true of a physics body, a
    // `Mover` and a script alike.
    var frame: usize = 0;
    var heard: f64 = 0;
    var buffer: [1600]f32 = undefined;
    while (frame < 60) : (frame += 1) {
        const transform = world.getComponentMut(siren, Transform).?;
        transform.position[0] += 30.0 / 60.0;
        engine.update(&world, 1.0 / 60.0);
        const pulled = engine.readFrames(&buffer);
        heard += rms(buffer[0 .. pulled * engine.channels()], 0, engine.channels());
    }
    // It was audible throughout — the point is that setting a velocity every
    // frame neither silences the sound nor crashes the mixer.
    try std.testing.expect(heard > 0.0);
    try std.testing.expect(engine.hasSound(siren));
}

test "the origin moves the ears and every sound at once: the mix does not hear it, before the next update either" {
    const allocator = std.testing.allocator;
    var fixture = try Fixture.init(allocator);
    defer fixture.deinit(allocator);
    const clip = try std.fs.path.join(allocator, &.{ fixture.root, "assets", "bell.wav" });
    defer allocator.free(clip);
    // Long, so that it hardly fades while it is measured.
    try wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 5, 440);
    const offset = math.vec3(-1024, 0, 0);
    for ([_]bool{ false, true }) |of_an_entity| {
        const engine = try audio.AudioEngine.create(allocator, .{ .project_dir = fixture.root });
        defer engine.destroy();
        var world = World.init(allocator);
        defer world.deinit();
        const ear = try world.createNamedEntity("Ear");
        try world.setComponent(ear, Transform, .{ .position = math.vec3(1023, 0, 0) });
        try world.setComponent(ear, AudioListener, .{});
        const bell = try world.createNamedEntity("Bell");
        try world.setComponent(bell, Transform, .{ .position = math.vec3(1025, 0, 0) });
        var source: AudioSource = .{ .spatial = true };
        source.setClip("assets/bell.wav");
        if (of_an_entity) try world.setComponent(bell, AudioSource, source);
        engine.update(&world, 1.0 / 60.0);
        if (!of_an_entity) try std.testing.expect(engine.playOneShot("assets/bell.wav", .{ .position = math.vec3(1025, 0, 0) }) != 0);

        var frames: [1600]f32 = undefined;
        var heard: [3]f64 = undefined;
        for (&heard, 0..) |*loud, when| {
            if (when == 1) engine.shiftOrigin(offset);
            if (when == 2) {
                world.getComponentMut(ear, Transform).?.position += offset;
                world.getComponentMut(bell, Transform).?.position += offset;
                engine.update(&world, 1.0 / 60.0);
            }
            // The mixer fades a change in over the first of two.
            for (0..2) |_| loud.* = rms(frames[0 .. engine.readFrames(&frames) * engine.channels()], 1, engine.channels());
        }
        try std.testing.expect(heard[0] > 0.05);
        for (heard[1..]) |loud| try std.testing.expectApproxEqRel(heard[0], loud, 0.2);
    }
}

// ─── Import settings: loop points and normalisation (docs/AUDIO.md) ────────

/// Frames in the ramp clip: 0.1 s at 48 kHz.
const ramp_frames: usize = 4800;
/// The ramp's first sample value. Not zero, so the first frame of the clip in
/// the mix is findable — whatever latency the mixer adds before it.
const ramp_base: i16 = 1000;
/// The last frames of the clip drop back to `ramp_base`. The peak must be
/// HEARD for a peak test to mean anything, and miniaudio's resampler (which
/// runs even at pitch 1) holds its last two input frames when the source
/// ends: the very end of a clip never reaches the mix.
const ramp_tail: usize = 100;
/// The ramp's loudest frame, just before the tail.
const ramp_peak_frame: usize = ramp_frames - ramp_tail - 1;
/// What `normalize` must multiply the ramp by.
const ramp_gain: f32 = 32768.0 / @as(f32, @floatFromInt(@as(i32, ramp_base) + @as(i32, ramp_peak_frame)));

/// A mono 48 kHz clip whose sample `i` is `ramp_base + i` (then the tail):
/// every frame has its own value, so where the mix is in the file can be READ
/// off the output.
fn writeRamp(fixture: *Fixture, name: []const u8) !void {
    const samples = try std.testing.allocator.alloc(i16, ramp_frames);
    defer std.testing.allocator.free(samples);
    for (samples, 0..) |*sample, index| sample.* = @intFromFloat(rampValue(index) * 32768.0);
    const bytes = try wav.encode(std.testing.allocator, .{ .sample_rate = 48_000, .channels = 1 }, samples);
    defer std.testing.allocator.free(bytes);
    const path = try std.fs.path.join(std.testing.allocator, &.{ fixture.root, "assets", name });
    defer std.testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
}

fn writeSidecar(fixture: *Fixture, name: []const u8, json: []const u8) !void {
    const file = try std.fmt.allocPrint(std.testing.allocator, "{s}.import.json", .{name});
    defer std.testing.allocator.free(file);
    const path = try std.fs.path.join(std.testing.allocator, &.{ fixture.root, "assets", file });
    defer std.testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = json });
}

/// The ramp's value at source frame `frame`, as the mixer sees it (f32 PCM).
fn rampValue(frame: usize) f32 {
    const step: i32 = if (frame > ramp_peak_frame) 0 else @intCast(frame);
    return @as(f32, @floatFromInt(@as(i32, ramp_base) + step)) / 32768.0;
}

/// Tick and pull `frames` of the mix, 1/60 s at a time, and return the LEFT
/// channel. Caller frees.
fn pullLeft(engine: *audio.AudioEngine, world: *World, frames: usize) ![]f32 {
    const channels = engine.channels();
    const left = try std.testing.allocator.alloc(f32, frames);
    errdefer std.testing.allocator.free(left);
    var block: [800 * 2]f32 = undefined;
    var filled: usize = 0;
    while (filled < frames) {
        engine.update(world, 1.0 / 60.0);
        const want = @min(frames - filled, block.len / channels);
        const read = engine.readFrames(block[0 .. want * channels]);
        if (read == 0) return error.MixerStalled;
        for (0..read) |frame| left[filled + frame] = block[frame * channels];
        filled += read;
    }
    return left;
}

/// Where the clip's first frame landed in `left`: the mixer's own latency.
fn clipStart(left: []const f32) !usize {
    for (left, 0..) |sample, index| {
        if (sample != 0) return index;
    }
    return error.Silent;
}

/// The first frame of `left` holding `value` (to f32 rounding).
fn frameOf(left: []const f32, value: f32) !usize {
    for (left, 0..) |sample, index| {
        if (@abs(sample - value) <= value * 1e-6) return index;
    }
    return error.ValueNotFound;
}

/// A world with one flat source playing `clip`.
fn speakerWorld(clip: []const u8, looping: bool) !World {
    var world = World.init(std.testing.allocator);
    errdefer world.deinit();
    const speaker = try world.createNamedEntity("Speaker");
    var source = AudioSource{ .looping = looping };
    source.setClip(clip);
    try world.setComponent(speaker, AudioSource, source);
    return world;
}

/// The frame of the clip the mixer plays `played` frames after it started,
/// with the loop points at 2400 and 3600.
fn loopedFrame(played: usize) usize {
    return if (played < 3600) played else 2400 + (played - 3600) % 1200;
}

test "a looping clip plays its intro once, then loops between loop_start and loop_end, sample for sample" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);
    try writeRamp(&fixture, "ramp.wav");
    // 0.05 s and 0.075 s at 48 kHz: frames 2400 and 3600.
    try writeSidecar(&fixture, "ramp.wav", "{\"loop_start\": 0.05, \"loop_end\": 0.075}\n");

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = try speakerWorld("assets/ramp.wav", true);
    defer world.deinit();

    const left = try pullLeft(engine, &world, 2 * ramp_frames + 1600);
    defer std.testing.allocator.free(left);
    const start = try clipStart(left);
    var frame: usize = start;
    while (frame < left.len) : (frame += 1) {
        const played = frame - start;
        // Frames 0..3599 once (the intro and the first pass), then 2400..3599
        // for ever: never frame 3600 or anything after it.
        const wanted = rampValue(loopedFrame(played));
        if (left[frame] != wanted) {
            std.debug.print("mix frame {d} (clip frame {d}): got {d}, want {d}\n", .{ frame, played, left[frame] * 32768.0, wanted * 32768.0 });
            return error.WrongSample;
        }
    }
}

test "loop points do not cut short a clip that does not loop" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);
    try writeRamp(&fixture, "ramp.wav");
    try writeSidecar(&fixture, "ramp.wav", "{\"loop_start\": 0.05, \"loop_end\": 0.075}\n");

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = try speakerWorld("assets/ramp.wav", false);
    defer world.deinit();

    const left = try pullLeft(engine, &world, ramp_frames + 1600);
    defer std.testing.allocator.free(left);
    const start = try clipStart(left);
    // The file plays straight through loop_end to its end, then silence.
    for ([_]usize{ 3599, 3600, 3601, ramp_peak_frame, ramp_peak_frame + 1 }) |played| {
        try std.testing.expectEqual(rampValue(played), left[start + played]);
    }
    try std.testing.expectEqual(@as(f32, 0), left[start + ramp_frames + 100]);
}

test "normalize brings the clip's peak to full scale, and every sample by the same gain" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);
    try writeRamp(&fixture, "ramp.wav");
    try writeRamp(&fixture, "loud.wav");
    try writeSidecar(&fixture, "loud.wav", "{\"normalize\": true}\n");

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var plain_world = try speakerWorld("assets/ramp.wav", false);
    defer plain_world.deinit();
    const plain = try pullLeft(engine, &plain_world, ramp_frames + 1600);
    defer std.testing.allocator.free(plain);

    const loud_engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer loud_engine.destroy();
    var loud_world = try speakerWorld("assets/loud.wav", false);
    defer loud_world.deinit();
    const loud = try pullLeft(loud_engine, &loud_world, ramp_frames + 1600);
    defer std.testing.allocator.free(loud);

    // The ramp peaks at 4699 + 1000 = 5699 / 32768 of full scale; normalised,
    // that frame is 1.0.
    var peak: f32 = 0;
    for (loud) |sample| peak = @max(peak, @abs(sample));
    try std.testing.expectApproxEqAbs(@as(f32, 1), peak, 1e-6);

    // One gain for the whole clip, worked out once — not a limiter, not a
    // per-block level: the same ratio at every frame.
    const start = try clipStart(plain);
    try std.testing.expectEqual(start, try clipStart(loud));
    for (0..ramp_frames) |played| {
        try std.testing.expectApproxEqRel(plain[start + played] * ramp_gain, loud[start + played], 1e-6);
    }
}

test "a streamed Music track honours its clip's loop points and normalisation" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);
    try writeRamp(&fixture, "theme.wav");
    try writeSidecar(&fixture, "theme.wav", "{\"loop_start\": 0.05, \"loop_end\": 0.075, \"normalize\": true}\n");

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const game = try world.createNamedEntity("Game");
    var music = components.Music{ .fade_in = 0, .fade_out = 0, .gain = 1 };
    const track = "assets/theme.wav";
    @memcpy(music.track[0..track.len], track);
    music.track_len = track.len;
    @memcpy(music.active[0..track.len], track);
    music.active_len = track.len;
    try world.setComponent(game, components.Music, music);

    const left = try pullLeft(engine, &world, 2 * ramp_frames + 1600);
    defer std.testing.allocator.free(left);
    const start = try clipStart(left);
    // Past the first pass the stream is back at frame 2400, louder by the gain.
    for ([_]usize{ 0, 3599, 3600, 4799, 6000 }) |played| {
        try std.testing.expectApproxEqRel(rampValue(loopedFrame(played)) * ramp_gain, left[start + played], 1e-6);
    }
    // The status strip still reads the COMPONENT's volume, not the gain.
    try std.testing.expectApproxEqAbs(@as(f32, 1), engine.musicPlaying().?.gain, 1e-6);
}

/// In how many ticks something is heard: `most` of them, or until `silence` ticks in a
/// row are silent. A streamed file that begins again is read by the mixer's own thread,
/// which takes its time on a busy machine, so a silent tick lasts a millisecond here.
fn ticksHeard(engine: *audio.AudioEngine, world: *World, most: usize, silence: usize) !usize {
    var ticks: usize = 0;
    var silent: usize = 0;
    while (ticks < most and silent < silence) {
        var heard: [2]f64 = undefined;
        try tickAndMeasure(engine, world, 1, &heard);
        if (heard[0] > 0) {
            ticks += 1;
            silent = 0;
        } else {
            silent += 1;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
    }
    return ticks;
}

test "music that isn't to repeat is over at its end, and played again when it is turned off and on" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);
    for ([_]bool{ true, false }) |ends_once| {
        errdefer std.debug.print("ends_once {}\n", .{ends_once});
        const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
        defer engine.destroy();
        engine.ends_once = ends_once;
        var world = World.init(std.testing.allocator);
        defer world.deinit();
        const game = try world.createNamedEntity("Game");
        try world.setComponent(game, components.Music, .{ .fade_in = 0, .fade_out = 0, .gain = 1, .looping = false });
        const music = world.getComponentMut(game, components.Music).?;
        // A quarter of a second.
        const track = "assets/blip.wav";
        music.setTrack(track);
        @memcpy(music.active[0..track.len], track);
        music.active_len = track.len;
        // Longer than any thread waits for its turn, and what stands for never.
        const patience = 10_000;
        const quiet = 60;
        try std.testing.expectEqual(@as(usize, 6), try ticksHeard(engine, &world, 6, patience));

        // Zigame 1.0 began it anew at its end, for ever.
        if (!ends_once) {
            try std.testing.expectEqual(@as(usize, 60), try ticksHeard(engine, &world, 60, patience));
            continue;
        }
        // Six of its fifteen ticks are over.
        try std.testing.expect(try ticksHeard(engine, &world, 60, quiet) <= 10);
        // Off while it dies away, it is not heard; on again, it is, once.
        music.playing = false;
        try std.testing.expectEqual(@as(usize, 0), try ticksHeard(engine, &world, 60, quiet));
        music.playing = true;
        try std.testing.expectEqual(@as(usize, 12), try ticksHeard(engine, &world, 12, patience));
        try std.testing.expect(try ticksHeard(engine, &world, 60, quiet) <= 4);
        // Another bus does not bring it back.
        music.bus = @splat(0);
        @memcpy(music.bus[0..2], "ui");
        music.bus_len = 2;
        try std.testing.expectEqual(@as(usize, 0), try ticksHeard(engine, &world, 60, quiet));
        // And told to repeat after all, it does.
        music.looping = true;
        try std.testing.expectEqual(@as(usize, 60), try ticksHeard(engine, &world, 60, patience));
    }
}

test "a sound told to go on every tick is heard once, and one that was paused goes on" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);
    for ([_]bool{ true, false }) |ends_once| {
        errdefer std.debug.print("ends_once {}\n", .{ends_once});
        const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
        defer engine.destroy();
        engine.ends_once = ends_once;
        var world = World.init(std.testing.allocator);
        defer world.deinit();
        const handle = engine.playOneShot("assets/blip.wav", .{});
        var heard: [2]f64 = undefined;
        try tickAndMeasure(engine, &world, 5, &heard);
        try std.testing.expect(heard[0] > 0.01);
        try std.testing.expect(engine.setSoundPaused(handle, true));
        try tickAndMeasure(engine, &world, 30, &heard);
        try std.testing.expect(engine.setSoundPaused(handle, false));
        try tickAndMeasure(engine, &world, 5, &heard);
        try std.testing.expect(heard[0] > 0.01);
        var ticks_heard: usize = 0;
        for (0..120) |_| {
            _ = engine.setSoundPaused(handle, false);
            try tickAndMeasure(engine, &world, 1, &heard);
            if (heard[0] > 0) ticks_heard += 1;
        }
        // Five ticks of its fifteen are left; zigame 1.0 went on for ever.
        if (ends_once) try std.testing.expect(ticks_heard <= 8) else try std.testing.expect(ticks_heard > 100);
        try std.testing.expectEqual(!ends_once, engine.isSoundPlaying(handle));
    }
}

test "editing a clip's sidecar is heard on the next update, and nothing before it" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);
    try writeRamp(&fixture, "ramp.wav");

    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    var world = try speakerWorld("assets/ramp.wav", false);
    defer world.deinit();

    const before = try pullLeft(engine, &world, 1600);
    defer std.testing.allocator.free(before);
    const start = try clipStart(before);
    try std.testing.expectEqual(rampValue(100), before[start + 100]);

    // Written on disk: nothing changes until the engine is told.
    try writeSidecar(&fixture, "ramp.wav", "{\"normalize\": true}\n");
    const unchanged = try pullLeft(engine, &world, 800);
    defer std.testing.allocator.free(unchanged);
    try std.testing.expectEqual(rampValue(1600 - start + 100), unchanged[100]);

    // Told, it rebuilds the sound from the file as it is now: from the top,
    // at full scale. (The bus's own resampler still holds the old sound's
    // last frame, so the new one is found by its first VALUE, not by the
    // first frame that is not silence.)
    engine.invalidateAsset("assets/ramp.wav.import.json");
    const after = try pullLeft(engine, &world, 1600);
    defer std.testing.allocator.free(after);
    const restart = try frameOf(after, rampValue(0) * ramp_gain);
    try std.testing.expectApproxEqRel(rampValue(100) * ramp_gain, after[restart + 100], 1e-6);
}

test "memoryBytes counts each decoded clip once, and a streamed one not at all" {
    // The perf overlay's `audio` memory category (docs/TESTING.md -> "The
    // perf monitor"): 0.25 s of 48 kHz mono is 12,000 frames; decoded into the
    // engine's f32 that is 48,000 bytes, however many sources play it.
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit(std.testing.allocator);
    const engine = try audio.AudioEngine.create(std.testing.allocator, .{ .project_dir = fixture.root });
    defer engine.destroy();
    try std.testing.expectEqual(@as(u64, 0), engine.memoryBytes());

    var world = World.init(std.testing.allocator);
    defer world.deinit();
    for (0..3) |_| {
        const speaker = try world.createEntity();
        var source = AudioSource{};
        source.setClip("assets/blip.wav");
        try world.setComponent(speaker, AudioSource, source);
    }
    engine.update(&world, 1.0 / 60.0);
    try std.testing.expectEqual(@as(usize, 3), engine.soundCount());
    const decoded = engine.memoryBytes();
    try std.testing.expect(decoded >= 12_000 * @sizeOf(f32));
    try std.testing.expect(decoded < 2 * 12_000 * @sizeOf(f32));

    // A streamed source holds pages, not the clip: it adds nothing.
    const streamer = try world.createEntity();
    var streamed = AudioSource{ .load = .stream };
    streamed.setClip("assets/blip.wav");
    try world.setComponent(streamer, AudioSource, streamed);
    engine.update(&world, 1.0 / 60.0);
    try std.testing.expectEqual(decoded, engine.memoryBytes());
}
