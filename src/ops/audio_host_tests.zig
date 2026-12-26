//! The Session's half of "a game you play makes sound" (docs/AUDIO.md →
//! "Devices"): `openWith` takes the host's word for what it is, a test build
//! never opens the platform's device whatever it is told, and — the reason a
//! device may be the default at all — **audio is one-way**: a session whose
//! mixer is consumed in real time by an audio thread steps exactly the same
//! world, digest for digest, as one whose mixer nobody pulls.
const std = @import("std");
const ops_mod = @import("ops.zig");
const audio_mod = @import("../audio/audio.zig");
const wav = @import("../audio/wav.zig");
const behaviour = @import("../project/behaviour.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A project made from `template` in a temp dir, for sessions to open.
const TempProject = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init(template: []const u8) !TempProject {
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "proj", .{ .git = false });
        project.deinit();
        return .{ .tmp = tmp, .root = root };
    }

    fn open(self: *const TempProject, options: Session.OpenOptions) !*Session {
        const session = try Session.openWith(std.testing.allocator, std.testing.io, self.root, options);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return session;
    }

    fn deinit(self: *TempProject) void {
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "plain open is a headless host: the silent mixer, exactly as before" {
    var project = try TempProject.init("empty");
    defer project.deinit();
    const session = try Session.open(std.testing.allocator, std.testing.io, project.root);
    defer session.deinit();
    try expectEqual(audio_mod.Mode.no_device, session.audio.?.mode);
    try expectEqual(audio_mod.Mode.no_device, session.audio_mode);
    try expectEqualStrings("<none>", session.audio.?.backendName());
}

test "a window host in a test build still opens no device" {
    var project = try TempProject.init("empty");
    defer project.deinit();
    // What `zigame run`, a packaged game and the editor pass. Outside a test
    // this is the platform's device (`host_mode_tests.zig` has the table);
    // here it must be nothing at all, or a test run would make noise.
    const session = try project.open(.{ .audio_host = .window });
    defer session.deinit();
    try expectEqual(audio_mod.Mode.no_device, session.audio.?.mode);
    try expectEqualStrings("<none>", session.audio.?.backendName());
}

test "behaviour sounds_end_once: music of 1.0.0 that isn't to repeat begins again at its end, as it did, and is over once that is on" {
    for ([_]?[]const u8{ null, "{\"sounds_end_once\":true}" }, [_]bool{ true, false }) |block, again| {
        var project = try TempProject.init("empty");
        defer project.deinit();
        const session = try project.open(.{});
        defer session.deinit();
        const allocator = std.testing.allocator;
        try session.project.setManifestKey(allocator, "engine", "\"1.0.0\"");
        if (block) |said| try session.project.setManifestKey(allocator, behaviour.key, said);
        try session.project.writeFile("assets/jingle.wav", "");
        const clip = try std.fs.path.join(allocator, &.{ project.root, "assets", "jingle.wav" });
        defer allocator.free(clip);
        try wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 0.25, 440);
        _ = try session.ops().spawn(.{ .name = "Band", .components_json = "{\"Music\":{\"track\":\"assets/jingle.wav\",\"looping\":false,\"fade_in\":0}}" });
        try session.ops().setPlayState(.playing);
        const sound = session.audio.?;
        var frames: [2 * 800]f32 = undefined;
        var late: f32 = 0;
        for (0..90) |tick| {
            session.tick(Session.fixed_dt);
            const read = sound.readFrames(&frames);
            if (tick >= 30) for (frames[0 .. read * 2]) |sample| {
                late = @max(late, @abs(sample));
            };
        }
        try expectEqual(again, late > 0.01);
    }
}

test "a mode passed by name: the null backend runs, the platform device is refused in a test" {
    var project = try TempProject.init("empty");
    defer project.deinit();

    const threaded = try project.open(.{ .audio = .null_backend });
    defer threaded.deinit();
    try expectEqual(audio_mod.Mode.null_backend, threaded.audio.?.mode);
    try expectEqual(audio_mod.Mode.null_backend, threaded.audio_mode);
    try expectEqualStrings("Null", threaded.audio.?.backendName());

    const refused = try project.open(.{ .audio = .device, .audio_host = .window });
    defer refused.deinit();
    try expectEqual(audio_mod.Mode.no_device, refused.audio.?.mode);
    try expectEqual(audio_mod.Mode.no_device, refused.audio_mode);
}

test "a mixer rebuilt by set_audio_settings keeps the mode the host asked for" {
    var project = try TempProject.init("empty");
    defer project.deinit();
    const session = try project.open(.{ .audio = .null_backend });
    defer session.deinit();
    try session.ops().setAudioSettings("{\"buses\":{\"music\":0.5}}");
    try expectEqual(audio_mod.Mode.null_backend, session.audio.?.mode);
    try expectEqual(@as(?f32, 0.5), session.audio.?.busVolume("music"));
}

test "audio is one-way: a mixer consumed in real time steps the same world as one nobody pulls" {
    // The sandbox's Sphere carries an `AudioSource` (the coin, 0.2 s). Both
    // sessions get the same edits and the same steps; the ONLY difference is
    // the mode — one mixer is never pulled, the other is drained by the null
    // backend's audio thread in real time, so its sounds really end. If any
    // playback state flowed back into the world (a finished sound switching
    // its source off, a one-shot's end emitting an event, a script reading a
    // cursor), the digests would part on the frame it did.
    var project = try TempProject.init("sandbox3d");
    defer project.deinit();
    const silent = try project.open(.{ .audio = .no_device });
    defer silent.deinit();
    const threaded = try project.open(.{ .audio = .null_backend });
    defer threaded.deinit();
    try expectEqual(audio_mod.Mode.no_device, silent.audio.?.mode);
    try expectEqual(audio_mod.Mode.null_backend, threaded.audio.?.mode);

    const sessions = [_]*Session{ silent, threaded };
    for (sessions) |session| {
        const sphere = session.findEntityByName("Sphere") orelse return error.NoSphere;
        try session.ops().setComponent(.{
            .entity = sphere,
            .component = "AudioSource",
            .fields_json = "{\"play_on_start\": true}",
        });
    }
    try expectEqual(silent.stateDigest(), threaded.stateDigest());

    // At least 120 frames, and on until the audio thread has played the
    // one-shot out and it was reaped: no deadline, since a busy machine runs
    // that thread late.
    const frames: u32 = 120;
    var reaped_at: ?u32 = null;
    var frame: u32 = 0;
    var patience: Patience = .start(std.testing.io, "the audio thread to play the one-shot out");
    while (frame < frames or reaped_at == null) : (frame += 1) {
        if (patience.due()) std.debug.print("  frame {d}, one-shots left: {d}\n", .{ frame, threaded.audio.?.oneShotCount() });
        for (sessions) |session| {
            try session.ops().step(1);
            // A one-shot on top of the component's sound, in both.
            if (frame == 0) try session.ops().playSound(.{ .clip = "assets/coin.wav" });
        }
        try expectEqual(silent.stateDigest(), threaded.stateDigest());
        if (reaped_at == null and threaded.audio.?.oneShotCount() == 0) reaped_at = frame;
        // Real time for the audio thread: 5 ms a frame is 0.6 s over the
        // 120 frames, three times the clip, on a machine that keeps up.
        std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake) catch {};
    }
    // The control: the thread really consumed the mix — its one-shot ended
    // and was reaped — while the unpulled mixer's never moved. Without this
    // the equal digests could mean nothing had played in either.
    try expect(reaped_at.? > 0);
    try expectEqual(@as(usize, 1), silent.audio.?.oneShotCount());
    try expectEqual(@as(usize, 0), threaded.audio.?.oneShotCount());
}
