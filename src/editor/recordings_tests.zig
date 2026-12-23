//! The shelf behind a recording's cards, with a maker that starts nothing: one
//! video at a time, what is on disk decides whether it is ready, and an earlier
//! session's recording finds its own.
const std = @import("std");
const recordings = @import("recordings.zig");
const recording_card = @import("recording_card.zig");
const reveal = @import("reveal.zig");
const video_maker = @import("video_maker.zig");
const harness = @import("../harness/harness.zig");
const ops_mod = @import("../ops/ops.zig");

const Session = ops_mod.Session;
const Shelf = recordings.Shelf;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A video maker a test drives by hand (`record_flow_tests.zig` too).
pub const FakeMaker = struct {
    started: usize = 0,
    stopped: usize = 0,
    refuses: bool = false,
    status: video_maker.Status = .{ .running = .{} },
    words: []const u8 = "",
    video_buffer: [160]u8 = undefined,
    video_len: usize = 0,
    width: u32 = 0,
    height: u32 = 0,

    pub fn maker(self: *FakeMaker) video_maker.Maker {
        return .{ .ctx = self, .vtable = &.{ .start = start, .poll = poll, .reason = reason, .stop = stop } };
    }

    /// The file it was asked for.
    pub fn video(self: *const FakeMaker) []const u8 {
        return self.video_buffer[0..self.video_len];
    }

    /// The process is gone; `bytes` is what it left at its `.avi` or `.mp4`.
    pub fn finish(self: *FakeMaker, session: *Session, extension: []const u8, bytes: []const u8) !void {
        var buffer: [160]u8 = undefined;
        const asked = self.video();
        const path = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ asked[0 .. asked.len - 4], extension });
        try session.project.writeFile(path, bytes);
        self.status = .ended;
    }

    fn start(ctx: *anyopaque, request: video_maker.Request) bool {
        const self: *FakeMaker = @ptrCast(@alignCast(ctx));
        if (self.refuses) return false;
        self.started += 1;
        self.status = .{ .running = .{} };
        self.video_len = request.video.len;
        @memcpy(self.video_buffer[0..self.video_len], request.video);
        self.width = request.width;
        self.height = request.height;
        return true;
    }

    fn poll(ctx: *anyopaque) video_maker.Status {
        const self: *FakeMaker = @ptrCast(@alignCast(ctx));
        return self.status;
    }

    fn reason(ctx: *anyopaque, buffer: []u8) []const u8 {
        const self: *FakeMaker = @ptrCast(@alignCast(ctx));
        @memcpy(buffer[0..self.words.len], self.words);
        return buffer[0..self.words.len];
    }

    fn stop(ctx: *anyopaque) void {
        const self: *FakeMaker = @ptrCast(@alignCast(ctx));
        self.stopped += 1;
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    shelf: Shelf,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Shelf", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session, .shelf = .init(allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.shelf.deinit(self.session);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// A `.replay` whose picture was `viewport`.
    fn replay(self: *Fixture, path: []const u8, viewport: [2]u32) !void {
        return self.replayOf(path, viewport, "");
    }

    /// The same, recorded on zigame `engine`.
    fn replayOf(self: *Fixture, path: []const u8, viewport: [2]u32, engine: []const u8) !void {
        var recording = try harness.Replay.init(allocator, .{ .scene = "scenes/main.json", .step = Session.fixed_dt, .viewport = viewport, .engine = engine });
        defer recording.deinit();
        try recording.addDigest(120, 1);
        const text = try recording.toOwnedText(allocator);
        defer allocator.free(text);
        try self.session.project.writeFile(path, text);
    }

    fn exists(self: *Fixture, path: []const u8) !bool {
        const absolute = try self.session.project.resolve(allocator, path);
        defer allocator.free(absolute);
        std.Io.Dir.cwd().access(io, absolute, .{}) catch return false;
        return true;
    }
};

test "videos are made one at a time, the way the picture was, and are ready when the file is there" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const shelf = &fixture.shelf;
    var fake: FakeMaker = .{};
    shelf.maker = fake.maker();
    try fixture.replay("replays/one.replay", .{ 877, 630 });
    try fixture.replay("replays/two.replay", .{ 0, 0 });
    const one = try shelf.add(session, "replays/one.replay", 121);
    const two = try shelf.add(session, "replays/two.replay", 121);
    for (0..3) |_| shelf.step(session);
    try expectEqual(@as(usize, 1), fake.started);
    try expectEqual(recordings.State.making, one.state);
    try expectEqual(recordings.State.waiting, two.state);
    try expectEqualStrings(".zigame/videos/one.mp4", fake.video());
    try expectEqual(@as(u32, 1002), fake.width);
    try expectEqual(@as(u32, 720), fake.height);

    fake.status = .{ .running = .{ .done = 30, .total = 60 } };
    shelf.step(session);
    var buffer: [240]u8 = undefined;
    try expectEqualStrings("Making the video… 50%", recording_card.statusText(&buffer, one));

    // No ffmpeg: the file is an .avi, whatever was asked for.
    try fake.finish(session, ".avi", "0123456789");
    shelf.step(session);
    try expectEqual(recordings.State.ready, one.state);
    try expectEqualStrings(".zigame/videos/one.avi", one.video());
    try expectEqual(@as(u64, 10), one.bytes);
    // A short one of a still scene is far under a megabyte, and says so.
    try expectEqualStrings("Video ready · AVI · 10 B", recording_card.statusText(&buffer, one));
    shelf.step(session);
    try expectEqual(recordings.State.making, two.state);
    try expectEqual(@as(u32, 1280), fake.width);
    try expectEqual(@as(usize, 2), fake.started);
}

test "a video is as wide as the picture was, however much its players had changed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var fake: FakeMaker = .{};
    fixture.shelf.maker = fake.maker();
    // The first line holds what the players had changed for themselves too:
    // here as much as eight people who each gave everything another key.
    const changed: [60_000]u8 = @splat('k');
    var recording = try harness.Replay.init(allocator, .{
        .scene = "scenes/main.json",
        .step = Session.fixed_dt,
        .viewport = .{ 877, 630 },
        .player_settings = "{\"zigame_player_settings\":1,\"note\":\"" ++ changed ++ "\"}",
    });
    defer recording.deinit();
    try recording.addDigest(120, 1);
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try fixture.session.project.writeFile("replays/changed.replay", text);
    _ = try fixture.shelf.add(fixture.session, "replays/changed.replay", 121);
    fixture.shelf.step(fixture.session);
    try expectEqual(@as(u32, 1002), fake.width);
    try expectEqual(@as(u32, 720), fake.height);
}

test "a video that could not be made says why, and can be asked for again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const shelf = &fixture.shelf;
    var fake: FakeMaker = .{ .words = "no GPU for the capture" };
    shelf.maker = fake.maker();
    try fixture.replay("replays/one.replay", .{ 1280, 720 });
    const item = try shelf.add(session, "replays/one.replay", 121);
    shelf.step(session);
    try session.project.writeFile(".zigame/videos/one.part", "half of it");
    fake.status = .ended;
    shelf.step(session);
    try expectEqual(recordings.State.failed, item.state);
    var buffer: [240]u8 = undefined;
    try expectEqualStrings("No video: no GPU for the capture", recording_card.statusText(&buffer, item));
    try expect(!try fixture.exists(".zigame/videos/one.part"));

    shelf.make(item);
    shelf.step(session);
    try expectEqual(recordings.State.making, item.state);
    fake.refuses = true;
    fake.status = .ended;
    shelf.step(session);
    shelf.make(item);
    shelf.step(session);
    try expectEqual(recordings.State.failed, item.state);
}

test "closing the project ends the video being made and leaves nothing half made" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var fake: FakeMaker = .{};
    fixture.shelf.maker = fake.maker();
    try fixture.replay("replays/one.replay", .{ 1280, 720 });
    _ = try fixture.shelf.add(fixture.session, "replays/one.replay", 121);
    fixture.shelf.step(fixture.session);
    try fixture.session.project.writeFile(".zigame/videos/one.part", "half of it");
    fixture.shelf.deinit(fixture.session);
    try expectEqual(@as(usize, 1), fake.stopped);
    try expect(!try fixture.exists(".zigame/videos/one.part"));
    fixture.shelf = .init(allocator);
}

test "a recording of an earlier session finds its video, and one without can have it made" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    var fake: FakeMaker = .{};
    fixture.shelf.maker = fake.maker();
    try fixture.replay("replays/old.replay", .{ 1280, 720 });
    try fixture.replay("replays/bare.replay", .{ 1280, 720 });
    try session.project.writeFile(".zigame/videos/old.mp4", "a whole video");
    try session.project.writeFile(".zigame/videos/old.png", "its picture");
    const old = fixture.shelf.open(session, "replays/old.replay", 121).?;
    try expectEqual(recordings.State.ready, old.state);
    try expectEqualStrings("its picture", old.still);
    try expectEqual(old, fixture.shelf.open(session, "replays/old.replay", 121).?);
    const bare = fixture.shelf.open(session, "replays/bare.replay", 121).?;
    try expectEqual(recordings.State.none, bare.state);

    // Show in folder: the video, or the recording itself where there is none.
    var shown: reveal.Recorder = .{};
    fixture.shelf.revealed = &shown;
    fixture.shelf.show(session, old);
    try expect(std.mem.endsWith(u8, shown.path(), "old.mp4"));
    fixture.shelf.show(session, bare);
    try expect(std.mem.endsWith(u8, shown.path(), "bare.replay"));
}

test "a recording of another zigame's says so on its card, and one of this zigame's or of nobody's does not" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    var buffer: [120]u8 = undefined;
    for ([_][3][]const u8{
        .{ "replays/old.replay", "1.0.0", "Recorded on zigame 1.0.0, so it may play out differently here" },
        .{ "replays/ours.replay", session.engine_versions_host.ours, "" },
        .{ "replays/nobody.replay", "", "" },
    }) |case| {
        try fixture.replayOf(case[0], .{ 1280, 720 }, case[1]);
        const item = fixture.shelf.open(session, case[0], 121).?;
        try expectEqualStrings(case[2], recording_card.recorderText(&buffer, item));
    }
    // Its file is gone: the card is there as it was.
    const gone = fixture.shelf.open(session, "replays/gone.replay", 121).?;
    try expectEqualStrings("", recording_card.recorderText(&buffer, gone));
}

test "a video is 720 tall and as wide as the picture was, on even pixels" {
    try expectEqual([2]u32{ 1280, 720 }, recordings.videoSize(.{ 0, 0 }));
    try expectEqual([2]u32{ 1280, 720 }, recordings.videoSize(.{ 1920, 1080 }));
    try expectEqual([2]u32{ 1002, 720 }, recordings.videoSize(.{ 877, 630 }));
    try expectEqual([2]u32{ 320, 720 }, recordings.videoSize(.{ 10, 4000 }));
    try expectEqual([2]u32{ 2560, 720 }, recordings.videoSize(.{ 9000, 100 }));
}

test "how long a recording is reads as a clock" {
    var buffer: [24]u8 = undefined;
    try expectEqualStrings("0:00", recording_card.clock(&buffer, 59));
    try expectEqualStrings("0:07", recording_card.clock(&buffer, 7 * 60));
    try expectEqualStrings("12:34", recording_card.clock(&buffer, (12 * 60 + 34) * 60));
}
