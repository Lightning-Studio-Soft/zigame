//! The capture op on a device (docs/RENDERING.md → "Capture"): a still at
//! the asked size through each camera door, and a replay as a sequence whose
//! frames are the ones asked for at `fps` with the recording's own digests,
//! and a video only when ffmpeg is there to make it. The 4K, 120-frame
//! sequence is the gate (`gate22_tests.zig`).
const std = @import("std");
const headless = @import("headless.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const player_ops = @import("../ops/player_ops.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const harness = @import("../harness/harness.zig");
const png = @import("../image/png.zig");
const picture_error = @import("picture_error.zig");
const program_path = @import("../util/program_path.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    renderer: headless.SessionRenderer,

    fn init(device: *headless.HeadlessDevice) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const cube = try session.world.createNamedEntity("Spinner");
        try session.world.setComponent(cube, Transform, Transform.ident.translate(math.vec3(0, 0.5, 0)));
        var renderer = components.MeshRenderer{};
        renderer.setMesh("cube");
        renderer.setMaterial("orange");
        try session.world.setComponent(cube, components.MeshRenderer, renderer);
        try session.world.setComponent(cube, components.Spinner, .{ .degrees_per_second = 90 });
        try session.ops().saveScene("scenes/main.json");
        const session_renderer = try headless.SessionRenderer.initOn(allocator, device, root);
        return .{ .tmp = tmp, .root = root, .session = session, .renderer = session_renderer };
    }

    /// Hand the session the renderer — from the fixture's final place, never
    /// from `init`'s local: `Renderer.ctx` points INTO the `SessionRenderer`,
    /// and the one `init` returned by value has moved (a segfault at
    /// 0xffffffffffffffff in every test here until 2026-09-29).
    fn attach(self: *Fixture) void {
        self.session.setRenderer(self.renderer.renderer());
    }

    fn deinit(self: *Fixture) void {
        self.session.setRenderer(null);
        self.renderer.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn readPng(self: *Fixture, rel: []const u8) !png.Image {
        const path = try std.fs.path.join(allocator, &.{ self.root, rel });
        defer allocator.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(64 * 1024 * 1024));
        defer allocator.free(bytes);
        return png.decode(allocator, bytes);
    }
};

test "a still lands at the asked size, from the game camera and from the editor's" {
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init(device);
    defer fixture.deinit();
    fixture.attach();
    const result = try fixture.session.ops().capture(allocator, .{ .out = "captures/still.png", .width = 320, .height = 180 });
    defer Session.freeCaptureResult(allocator, result);
    try std.testing.expectEqual(@as(u32, 1), result.frames);
    try std.testing.expectEqual(api.VideoStatus.not_asked, result.video);
    var image = try fixture.readPng("captures/still.png");
    defer image.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 320), image.width);
    try std.testing.expectEqual(@as(u32, 180), image.height);
    const editor = try fixture.session.ops().capture(allocator, .{ .out = "captures/editor.png", .width = 64, .height = 64, .camera = .editor });
    defer Session.freeCaptureResult(allocator, editor);
    var editor_image = try fixture.readPng("captures/editor.png");
    defer editor_image.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 64), editor_image.width);
    // A bookmark nobody saved is NotFound.
    try std.testing.expectError(error.NotFound, fixture.session.ops().capture(allocator, .{ .out = "captures/x.png", .width = 8, .height = 8, .bookmark = "Tower" }));
}

test "a still has every pixel, however small the project draws the game" {
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init(device);
    defer fixture.deinit();
    fixture.attach();
    const Photo = struct {
        fn take(of: *Fixture, name: []const u8) !png.Image {
            const result = try of.session.ops().capture(allocator, .{ .out = name, .width = 320, .height = 180 });
            defer Session.freeCaptureResult(allocator, result);
            return of.readPng(name);
        }
    };
    var whole = try Photo.take(&fixture, "captures/whole.png");
    defer whole.deinit(allocator);
    for ([_][]const u8{
        "{\"resolution\":{\"scale\":0.5}}",
        "{\"resolution\":{\"scale\":0.33,\"upscaler\":\"spatial\"}}",
        "{\"resolution\":{\"scale\":0.7,\"min_scale\":0.4,\"frame_rate\":60}}",
    }) |settings| {
        try fixture.session.ops().setRenderingSettings(settings);
        var photo = try Photo.take(&fixture, "captures/photo.png");
        defer photo.deinit(allocator);
        errdefer std.debug.print("\n[capture] a still of a project with {s} is {d:.2} of 255 off one with every pixel\n", .{ settings, picture_error.rms(whole.rgba, photo.rgba) });
        try std.testing.expectEqualSlices(u8, whole.rgba, photo.rgba);
        // The scene was drawn that large, not enlarged.
        try std.testing.expectEqual(@as(u32, 320), fixture.renderer.world.pipeline.width);
    }
}

test "a replay as a sequence: every second frame at fps 30, the recording's digests, a video only with ffmpeg" {
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init(device);
    defer fixture.deinit();
    fixture.attach();
    // Twelve frames of play, a digest each.
    var recording = try harness.Replay.init(allocator, .{ .scene = "scenes/main.json", .step = 1.0 / 60.0 });
    defer recording.deinit();
    var recorded: [12]u64 = undefined;
    try fixture.session.ops().setPlayState(.playing);
    for (0..12) |frame| {
        recorded[frame] = fixture.session.stateDigest();
        try recording.addDigest(@intCast(frame), recorded[frame]);
        try fixture.session.ops().step(1);
    }
    try fixture.session.ops().setPlayState(.stopped);
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    const replays = try std.fs.path.join(allocator, &.{ fixture.root, "replays" });
    defer allocator.free(replays);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, replays);
    const replay_path = try std.fs.path.join(allocator, &.{ replays, "spin.replay" });
    defer allocator.free(replay_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = replay_path, .data = text });

    const result = try fixture.session.ops().capture(allocator, .{ .out = "captures/spin", .replay = "replays/spin.replay", .width = 64, .height = 36, .fps = 30 });
    defer Session.freeCaptureResult(allocator, result);
    // Frames 0, 2, 4, 6, 8, 10: six of them, each the recording's own digest.
    try std.testing.expectEqual(@as(u32, 6), result.frames);
    try std.testing.expectEqual(@as(?u64, null), result.diverged_frame);
    try std.testing.expectEqual(@as(usize, 6), result.digests.len);
    for (result.digests, 0..) |digest, index| try std.testing.expectEqual(recorded[index * 2], digest);
    var first = try fixture.readPng("captures/spin/frame_00001.png");
    defer first.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 64), first.width);
    var last = try fixture.readPng("captures/spin/frame_00006.png");
    defer last.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 36), last.height);
    // The seventh frame does not exist: the rate was honoured.
    try std.testing.expectError(error.FileNotFound, fixture.readPng("captures/spin/frame_00007.png"));
    // A video exactly when ffmpeg is on this machine's PATH.
    const ffmpeg = try program_path.find(allocator, std.testing.io, "ffmpeg");
    defer if (ffmpeg) |path| allocator.free(path);
    if (ffmpeg != null) {
        try std.testing.expectEqual(api.VideoStatus.written, result.video);
        try std.testing.expect(std.mem.endsWith(u8, result.video_path, "capture.mp4"));
    } else {
        try std.testing.expectEqual(api.VideoStatus.no_ffmpeg, result.video);
        try std.testing.expectEqual(@as(usize, 0), result.video_path.len);
    }
    std.debug.print("\n[capture] 6 frames of 64x36; video: {s}\n", .{@tagName(result.video)});
}

test "a replay's players and join screen reach the sequence: the world waits on it as it did when recorded" {
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init(device);
    defer fixture.deinit();
    fixture.attach();
    const session = fixture.session;
    // A one-player project two people played (the header says so), the join
    // screen up from the first frame: the spinner waits on it.
    var recording = try harness.Replay.init(allocator, .{ .scene = "scenes/main.json", .step = 1.0 / 60.0, .local_players = 2 });
    defer recording.deinit();
    try session.ops().setPlayState(.playing);
    session.controllers.setPlayers(2);
    session.controllers.openJoin(1);
    try recording.addInput(0, .{ .kind = .join, .phase = .hold, .value = 1 });
    for (0..8) |frame| {
        try recording.addDigest(@intCast(frame), session.stateDigest());
        try session.ops().step(1);
    }
    try std.testing.expect(session.screens.isShown("join"));
    try session.ops().setPlayState(.stopped);
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    const replays = try std.fs.path.join(allocator, &.{ fixture.root, "replays" });
    defer allocator.free(replays);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, replays);
    const replay_path = try std.fs.path.join(allocator, &.{ replays, "join.replay" });
    defer allocator.free(replay_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = replay_path, .data = text });

    const result = try session.ops().capture(allocator, .{ .out = "captures/join", .replay = "replays/join.replay", .width = 32, .height = 18, .video = false });
    defer Session.freeCaptureResult(allocator, result);
    try std.testing.expectEqual(@as(u32, 8), result.frames);
    try std.testing.expectEqual(@as(?u64, null), result.diverged_frame);
}

test "a sequence reports the first frame that disagrees with the recording" {
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init(device);
    defer fixture.deinit();
    fixture.attach();
    var recording = try harness.Replay.init(allocator, .{ .scene = "scenes/main.json", .step = 1.0 / 60.0 });
    defer recording.deinit();
    try recording.addDigest(0, fixture.session.stateDigest());
    // A wrong digest at frame 2.
    try recording.addDigest(2, 0xdead_beef);
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    const replays = try std.fs.path.join(allocator, &.{ fixture.root, "replays" });
    defer allocator.free(replays);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, replays);
    const replay_path = try std.fs.path.join(allocator, &.{ replays, "wrong.replay" });
    defer allocator.free(replay_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = replay_path, .data = text });
    const result = try fixture.session.ops().capture(allocator, .{ .out = "captures/wrong", .replay = "replays/wrong.replay", .width = 16, .height = 9, .video = false });
    defer Session.freeCaptureResult(allocator, result);
    try std.testing.expectEqual(@as(?u64, 2), result.diverged_frame);
    try std.testing.expectEqual(@as(?u64, 0xdead_beef), result.expected_digest);
    try std.testing.expectEqual(@as(u32, 3), result.frames);
}

test "a picture that is kept has the game's own colours: what somebody sees by is over their window alone" {
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init(device);
    defer fixture.deinit();
    fixture.attach();
    const session = fixture.session;
    const ops = session.ops();
    const runs = [_]struct { colors: []const u8, still: []const u8, recording: []const u8, video: []const u8, first: []const u8 }{
        .{ .colors = "off", .still = "captures/plain.png", .recording = "replays/plain.replay", .video = "captures/plain", .first = "captures/plain/frame_00001.png" },
        .{ .colors = "deutan", .still = "captures/theirs.png", .recording = "replays/theirs.replay", .video = "captures/theirs", .first = "captures/theirs/frame_00001.png" },
    };
    for (runs) |run| {
        try ops.setPlayState(.playing);
        const settings = try ops.playerSettings(allocator, .{ .option = "colors", .value = run.colors });
        settings.deinit();
        var recording = try harness.Replay.init(allocator, .{ .scene = "scenes/main.json", .step = 1.0 / 60.0 });
        defer recording.deinit();
        player_ops.noteSettings(session, &recording);
        try recording.addDigest(0, session.stateDigest());
        try ops.screenshot(.{ .path = run.still, .width = 64, .height = 36 });
        try std.testing.expectEqual(!std.mem.eql(u8, run.colors, "off"), player_ops.colorChange(session) != null);
        try ops.setPlayState(.stopped);
        const text = try recording.toOwnedText(allocator);
        defer allocator.free(text);
        try session.project.writeFile(run.recording, text);
        const result = try ops.capture(allocator, .{ .out = run.video, .replay = run.recording, .width = 64, .height = 36, .video = false });
        defer Session.freeCaptureResult(allocator, result);
        try std.testing.expectEqual(@as(?u64, null), result.diverged_frame);
    }
    for ([_][2][]const u8{ .{ runs[0].still, runs[1].still }, .{ runs[0].first, runs[1].first } }) |pair| {
        var plain = try fixture.readPng(pair[0]);
        defer plain.deinit(allocator);
        var theirs = try fixture.readPng(pair[1]);
        defer theirs.deinit(allocator);
        if (!std.mem.eql(u8, plain.rgba, theirs.rgba)) std.debug.print("{s} is not {s}\n", .{ pair[1], pair[0] });
        try std.testing.expectEqualSlices(u8, plain.rgba, theirs.rgba);
    }
}
