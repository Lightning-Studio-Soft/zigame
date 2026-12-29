//! A recording as one video file, with a renderer that draws a flat shade: the
//! file is whole and named only then, its pictures and its sound last as long as
//! the recording, and the run leaves the person's progress alone. What the
//! pictures look like is the renderer's (`gpu/capture_render_tests.zig`).
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const capture_ops = @import("capture_ops.zig");
const video_capture = @import("video_capture.zig");
const harness = @import("../harness/harness.zig");
const wav = @import("../audio/wav.zig");
const World = @import("../ecs/world.zig").World;

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Shade = struct {
    renders: u32 = 0,
    /// Fail from this render on.
    fail_at: u32 = std.math.maxInt(u32),
    /// Which film each of the first renders was a picture of.
    films: [16]u64 = @splat(0),

    const vtable: ops_mod.Renderer.VTable = .{ .render = render, .renderSession = renderSession };

    fn renderSession(ctx: *anyopaque, into: std.mem.Allocator, session: *Session, choice: api.CameraChoice, width: u32, height: u32) anyerror![]u8 {
        const self: *Shade = @ptrCast(@alignCast(ctx));
        if (self.renders < self.films.len) self.films[self.renders] = session.film;
        return render(ctx, into, &session.world, choice, width, height, session.elapsed);
    }

    fn render(ctx: *anyopaque, into: std.mem.Allocator, _: *const World, _: api.CameraChoice, width: u32, height: u32, _: f32) anyerror![]u8 {
        const self: *Shade = @ptrCast(@alignCast(ctx));
        self.renders += 1;
        if (self.renders >= self.fail_at) return error.DeviceLost;
        const pixels = try into.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 0x60);
        return pixels;
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    shade: *Shade,

    /// A project with a tone that loops, and a recording of `frames` frames.
    fn init(frames: u64) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const shade = try allocator.create(Shade);
        shade.* = .{};
        session.setRenderer(.{ .ctx = @ptrCast(shade), .vtable = &Shade.vtable });

        const samples = try allocator.alloc(i16, 24_000);
        defer allocator.free(samples);
        for (samples, 0..) |*sample, index| {
            const angle = @as(f32, @floatFromInt(index)) / 48_000 * 440 * 2 * std.math.pi;
            sample.* = @intFromFloat(@sin(angle) * 16_000);
        }
        const clip = try wav.encode(allocator, .{ .sample_rate = 48_000, .channels = 1 }, samples);
        defer allocator.free(clip);
        try session.project.writeFile("assets/tone.wav", clip);
        _ = try session.ops().spawn(.{ .name = "Tone", .components_json = "{\"Transform\":{},\"AudioSource\":{\"clip\":\"assets/tone.wav\",\"looping\":true,\"spatial\":false,\"play_on_start\":true}}" });
        try session.ops().saveScene("scenes/main.json");

        var recording = try harness.Replay.init(allocator, .{ .scene = "scenes/main.json", .step = 1.0 / 60.0, .viewport = .{ 640, 360 } });
        defer recording.deinit();
        try recording.addInput(0, .{ .kind = .key, .name = "w", .phase = .hold });
        try recording.addInput(frames - 1, .{ .kind = .key, .name = "w", .phase = .release });
        const text = try recording.toOwnedText(allocator);
        defer allocator.free(text);
        try session.project.writeFile("replays/run.replay", text);
        return .{ .tmp = tmp, .root = root, .session = session, .shade = shade };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.destroy(self.shade);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The names in `videos/`, sorted and joined with a space.
    fn names(self: *Fixture, buffer: []u8) ![]const u8 {
        const folder = try std.fs.path.join(allocator, &.{ self.root, "videos" });
        defer allocator.free(folder);
        var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return "";
        defer dir.close(io);
        var out: std.Io.Writer = .fixed(buffer);
        var walker = dir.iterate();
        while (try walker.next(io)) |entry| try out.print("{s} ", .{entry.name});
        return std.mem.trimEnd(u8, out.buffered(), " ");
    }
};

fn wordAt(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

/// Who hears how far it is.
const Heard = struct {
    count: u64 = 0,
    done: u64 = 0,
    total: u64 = 0,

    fn report(ctx: *anyopaque, done: u64, total: u64) void {
        const self: *Heard = @ptrCast(@alignCast(ctx));
        self.count += 1;
        self.done = done;
        self.total = total;
    }
};

test "a recording becomes one video: thirty pictures a second, and the sound the game made" {
    var fixture = try Fixture.init(61);
    defer fixture.deinit();
    var heard: Heard = .{};
    const result = try fixture.session.ops().capture(allocator, .{
        .out = "videos/run.avi",
        .replay = "replays/run.replay",
        .width = 64,
        .height = 36,
        .fps = 30,
        .progress = .{ .ctx = @ptrCast(&heard), .reportFn = Heard.report },
    });
    defer Session.freeCaptureResult(allocator, result);
    // Frames 0, 2, ... 60.
    try expectEqual(@as(u32, 31), result.frames);
    try expectEqual(api.VideoStatus.written, result.video);
    try expect(std.mem.endsWith(u8, result.path, "run.avi"));
    try expectEqual(@as(?u64, null), result.diverged_frame);
    try expectEqual(@as(u64, 31), heard.count);
    try expectEqual(heard.done, heard.total);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, result.path, allocator, .limited(1 << 24));
    defer allocator.free(bytes);
    const video = std.mem.indexOf(u8, bytes, "vidsMJPG").?;
    try expectEqual(@as(u32, 30), wordAt(bytes, video + 24));
    try expectEqual(@as(u32, 31), wordAt(bytes, video + 32));
    // 61 steps of 1/60 s at 48 kHz: the sound is as long as the play was.
    const sound = std.mem.indexOf(u8, bytes, "auds").?;
    try expectEqual(@as(u32, 61 * 800), wordAt(bytes, sound + 32));

    // The tone is in it, not silence.
    var loudest: u16 = 0;
    var at = std.mem.indexOf(u8, bytes, "movi").?;
    while (std.mem.indexOfPos(u8, bytes, at, "01wb")) |chunk| : (at = chunk + 8) {
        if (chunk + 8 + 3200 * 2 > bytes.len) break;
        for (0..1600) |index| {
            const level = std.mem.readInt(i16, bytes[chunk + 8 + index * 2 ..][0..2], .little);
            loudest = @max(loudest, @abs(level));
        }
    }
    try expect(loudest > 1000);
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("run.avi", try fixture.names(&buffer));
}

test "an .mp4 with ffmpeg left out is the engine's own .avi, and the answer says so" {
    var fixture = try Fixture.init(12);
    defer fixture.deinit();
    const result = try fixture.session.ops().capture(allocator, .{ .out = "videos/run.mp4", .replay = "replays/run.replay", .width = 32, .height = 18, .fps = 30, .video = false });
    defer Session.freeCaptureResult(allocator, result);
    try expect(std.mem.endsWith(u8, result.video_path, "run.avi"));
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("run.avi", try fixture.names(&buffer));
}

test "a video that could not be finished is not there" {
    var fixture = try Fixture.init(60);
    defer fixture.deinit();
    fixture.shade.fail_at = 5;
    try std.testing.expectError(error.RenderFailed, fixture.session.ops().capture(allocator, .{ .out = "videos/run.avi", .replay = "replays/run.replay", .width = 32, .height = 18, .fps = 30 }));
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("", try fixture.names(&buffer));
}

test "the pictures of one recording are one film, and those of another run another" {
    var fixture = try Fixture.init(12);
    defer fixture.deinit();
    const shade = fixture.shade;
    var films: [2]u64 = undefined;
    for (&films, [_][]const u8{ "videos/run.avi", "captures/run" }) |*film, out| {
        shade.renders = 0;
        const result = try fixture.session.ops().capture(allocator, .{ .out = out, .replay = "replays/run.replay", .width = 32, .height = 18, .fps = 30, .video = false });
        defer Session.freeCaptureResult(allocator, result);
        try expectEqual(@as(u32, 6), shade.renders);
        film.* = shade.films[0];
        for (shade.films[0..shade.renders]) |same| try expectEqual(film.*, same);
    }
    try expect(films[0] != 0 and films[1] != 0 and films[0] != films[1]);
    // A picture of the session itself stands alone.
    shade.renders = 0;
    const still = try fixture.session.ops().capture(allocator, .{ .out = "captures/still.png", .width = 32, .height = 18 });
    defer Session.freeCaptureResult(allocator, still);
    try expectEqual(@as(u64, 0), shade.films[0]);
}

test "a run for its pictures starts from no progress and keeps none" {
    var fixture = try Fixture.init(4);
    defer fixture.deinit();
    var run: capture_ops.Run = try .open(fixture.session, allocator, .{ .out = "x", .fps = 60 }, "replays/run.replay");
    defer run.close();
    // `replay` always played this way; a capture wrote the player's own file.
    try expect(run.runner.gameflow.scratch);
}

test "what names a video" {
    try expect(video_capture.isVideoPath("a/clip.AVI") and video_capture.isVideoPath("clip.mp4"));
    try expect(!video_capture.isVideoPath("captures/clip") and !video_capture.isVideoPath("clip.png"));
}
