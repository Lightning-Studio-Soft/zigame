//! The overlay-bar recorder, driven against a real `Session` over a real
//! project — the same way `standalone.zig` tests `recordKeys`, and for the same
//! reason: the recorder is pure over a session and two key sets, so none of the
//! editor's dvui/GPU machinery is needed to prove what it writes.
const std = @import("std");
const recorder_mod = @import("recorder.zig");
const harness = @import("../harness/harness.zig");
const input_map = @import("../runtime/input_map.zig");
const ops_mod = @import("../ops/ops.zig");
const ExactFixture = @import("../ops/frame_report_fixture.zig").Fixture;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Recorder = recorder_mod.Recorder;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        return initTemplate("empty");
    }

    fn initTemplate(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.ops().setPlayState(.playing);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

fn heldWith(names: []const []const u8) input_map.HeldKeys {
    var held = input_map.HeldKeys{};
    for (names) |name| held.add(name);
    return held;
}

test "a recorded pointer and controller preserve changed axes exactly once" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: Recorder = .{};
    defer recorder.cancel();
    try recorder.start(allocator, fixture.session);
    var held: input_map.HostInput = .{};
    held.pointer(80, 90, .{ true, false, false });
    held.setAxis("leftx", 1);
    recorder.note(fixture.session, &held, &.{});
    try expectEqual(@as(usize, 5), recorder.replay.?.entries.items.len);
    fixture.session.tick(Session.fixed_dt);
    recorder.note(fixture.session, &held, &.{});
    try expectEqual(@as(usize, 5), recorder.replay.?.entries.items.len);
    held.clear();
    held.pointer(120, 90, .{ true, false, false });
    held.setAxis("leftx", 0.5);
    recorder.note(fixture.session, &held, &.{});
    try expectEqual(@as(usize, 7), recorder.replay.?.entries.items.len);
    try expectEqualStrings("MouseX", recorder.replay.?.entries.items[5].name());
    try expectEqual(@as(f32, 120), recorder.replay.?.entries.items[5].value);
    held.clear();
    recorder.note(fixture.session, &held, &.{});
    const rows = recorder.replay.?.entries.items;
    try expectEqual(@as(usize, 12), rows.len);
    try expectEqual(harness.input.Phase.release, rows[7].phase);
    for (rows[8..]) |row| try expectEqual(@as(f32, 0), row.value);
}

test "a recorded menu click and resize replay at their actual viewport sizes" {
    var fixture = try Fixture.initTemplate("top_down_2d");
    defer fixture.deinit();
    const session = fixture.session;
    session.ui_width = 800;
    session.ui_height = 600;
    session.showStartScreens();
    var recorder: Recorder = .{};
    defer recorder.cancel();
    try recorder.start(allocator, session);
    const title = try session.ops().screenLayout(allocator, .{ .screen = "title", .width = 800, .height = 600 });
    defer Session.freeScreenLayout(allocator, title);
    var play_point: ?[2]f32 = null;
    for (title.widgets) |widget| {
        if (std.mem.eql(u8, widget.kind, "Button") and std.mem.eql(u8, widget.text, "Play")) {
            play_point = .{ widget.x + widget.w / 2, widget.y + widget.h / 2 };
        }
    }
    var point = play_point orelse return error.PlayButtonMissing;
    var feed: input_map.KeyFeed = .{};
    var held: input_map.HostInput = .{};
    for (0..35) |frame| {
        held.clear();
        held.add("D");
        if (frame == 10) {
            session.ui_width = 1100;
            session.ui_height = 800;
        }
        if (frame == 12) held.add("Escape");
        if (frame == 16) {
            const pause = try session.ops().screenLayout(allocator, .{ .screen = "pause", .width = session.ui_width, .height = session.ui_height });
            defer Session.freeScreenLayout(allocator, pause);
            var found_resume = false;
            for (pause.widgets) |widget| {
                if (!std.mem.eql(u8, widget.text, "Resume")) continue;
                point = .{ widget.x + widget.w / 2, widget.y + widget.h / 2 };
                found_resume = true;
            }
            try expect(found_resume);
        }
        if (frame >= 5) held.pointer(point[0], point[1], .{ frame == 5 or frame == 16, false, false });
        feed.apply(session.scriptInput().?, &held);
        recorder.note(session, &held, &.{});
        try session.ops().step(1);
        if (frame == 4) try expect(session.screens.isShown("title"));
        if (frame == 5) try expect(!session.screens.isShown("title"));
        if (frame == 12) try expect(session.screens.isShown("pause"));
        if (frame == 16) try expect(!session.screens.isShown("pause"));
    }
    const finished = try recorder.finish(allocator, session, 0);
    defer allocator.free(finished.path);
    const result = try session.ops().replay(allocator, .{ .path = finished.path });
    defer Session.freeReplayResult(allocator, result);
    try expect(result.reproduced());
}

test "a key gets one hold row when it goes down and one release row when it comes up" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: Recorder = .{};
    defer recorder.cancel();

    try expect(!recorder.isRecording());
    try recorder.start(allocator, fixture.session);
    try expect(recorder.isRecording());

    var held = heldWith(&.{"D"});
    recorder.note(fixture.session, &held, &.{});
    // Still held next frame: still one row, not one per frame.
    fixture.session.tick(Session.fixed_dt);
    recorder.note(fixture.session, &held, &.{});
    const rows = recorder.replay.?.entries.items;
    try expectEqual(@as(usize, 1), rows.len);
    try expectEqualStrings("D", rows[0].name());
    try expectEqual(harness.input.Phase.hold, rows[0].phase);

    held.clear();
    fixture.session.tick(Session.fixed_dt);
    recorder.note(fixture.session, &held, &.{});
    try expectEqual(@as(usize, 2), recorder.replay.?.entries.items.len);
    try expectEqual(harness.input.Phase.release, recorder.replay.?.entries.items[1].phase);

    // An idle frame writes nothing at all.
    fixture.session.tick(Session.fixed_dt);
    recorder.note(fixture.session, &held, &.{});
    try expectEqual(@as(usize, 2), recorder.replay.?.entries.items.len);
}

test "rows are numbered from the frame Record was pressed, not from the session's" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // Play for a while before recording, as a person would.
    for (0..25) |_| fixture.session.tick(Session.fixed_dt);
    try expect(fixture.session.frame >= 25);

    var recorder: Recorder = .{};
    defer recorder.cancel();
    try recorder.start(allocator, fixture.session);
    for (0..3) |_| fixture.session.tick(Session.fixed_dt);
    var held = heldWith(&.{"Space"});
    recorder.note(fixture.session, &held, &.{});

    const rows = recorder.replay.?.entries.items;
    try expectEqual(@as(usize, 1), rows.len);
    // Frame 3 of the RECORDING, not frame 28 of the session: a replay run
    // starts the scene at zero, so a row at 28 would fire 25 frames late.
    try expectEqual(@as(u64, 3), rows[0].frame);
}

test "nothing is recorded while the scene is paused" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: Recorder = .{};
    defer recorder.cancel();
    try recorder.start(allocator, fixture.session);

    try fixture.session.ops().setPlayState(.paused);
    var held = heldWith(&.{"D"});
    recorder.note(fixture.session, &held, &.{});
    try expectEqual(@as(usize, 0), recorder.replay.?.entries.items.len);

    // …and it resumes cleanly: the key is still down, so it is written once.
    try fixture.session.ops().setPlayState(.playing);
    recorder.note(fixture.session, &held, &.{});
    try expectEqual(@as(usize, 1), recorder.replay.?.entries.items.len);
}

test "a digest checkpoint lands every digest_interval frames" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: Recorder = .{};
    defer recorder.cancel();
    try recorder.start(allocator, fixture.session);

    const held = input_map.HeldKeys{};
    for (0..Recorder.digest_interval * 2 + 1) |_| {
        recorder.note(fixture.session, &held, &.{});
        fixture.session.tick(Session.fixed_dt);
    }
    var digests: usize = 0;
    for (recorder.replay.?.entries.items) |row| {
        if (row.digest != null) digests += 1;
    }
    try expectEqual(@as(usize, 2), digests);
}

test "finishing writes a replay file the parser reads back" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: Recorder = .{};
    defer recorder.cancel();
    try recorder.start(allocator, fixture.session);

    var held = heldWith(&.{"Space"});
    recorder.note(fixture.session, &held, &.{});
    for (0..10) |_| fixture.session.tick(Session.fixed_dt);
    held.clear();
    recorder.note(fixture.session, &held, &.{});

    const finished = try recorder.finish(allocator, fixture.session, 1_757_000_000_000);
    defer allocator.free(finished.path);
    try expect(std.mem.startsWith(u8, finished.path, "replays/"));
    // Ten ticks: the closing digest is frame 10, and the span from frame 0 is 11.
    try expectEqual(@as(u64, 11), finished.frames);
    // Two input rows plus the closing digest.
    try expectEqual(@as(usize, 3), finished.rows);
    try expect(!recorder.isRecording());

    const text = try fixture.session.project.readFile(allocator, finished.path, harness.replay.max_bytes);
    defer allocator.free(text);
    var parsed = try harness.replay.parse(allocator, text);
    defer parsed.deinit();
    try expectEqualStrings("proj", parsed.header.project);
    try expectEqualStrings("scenes/main.json", parsed.header.scene);
    try expect(parsed.header.project_hash != 0);
    try expectEqual(@as(u64, 10), parsed.lastFrame());
    try expectEqual(@as(usize, 3), parsed.entries.items.len);
    try expect(parsed.entries.items[2].digest != null);
}

test "what the frames took is saved beside the recording, when the host keeps them" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    var recorder: Recorder = .{};
    defer recorder.cancel();
    try recorder.start(allocator, session);
    for (0..10) |_| session.tick(Session.fixed_dt);
    const without = try recorder.finish(allocator, session, 1_757_000_000_000);
    defer allocator.free(without.path);
    try std.testing.expectError(error.FileNotFound, session.project.readFile(allocator, "replays/20250904-153320.replay.perf.json", 1 << 20));

    try session.keepFrames();
    try recorder.start(allocator, session);
    for (0..10) |_| session.tick(Session.fixed_dt);
    const finished = try recorder.finish(allocator, session, 1_757_000_000_000);
    defer allocator.free(finished.path);
    try expectEqualStrings("replays/20250904-153320.replay", finished.path);
    const text = try session.project.readFile(allocator, "replays/20250904-153320.replay.perf.json", 1 << 20);
    defer allocator.free(text);
    const Saved = struct { why: []const u8, machine: struct { engine: []const u8, cores: u32 }, slowest_ms_of_every_2_seconds: []const f64 };
    const saved = try std.json.parseFromSlice(Saved, allocator, text, .{ .ignore_unknown_fields = true });
    defer saved.deinit();
    try expect(saved.value.why.len > 0);
    try expect(saved.value.machine.engine.len > 0);
    try expectEqual(@as(usize, 1), saved.value.slowest_ms_of_every_2_seconds.len);
}

test "the file beside a recording tells of the recording, and of no play before it" {
    const ms = std.time.ns_per_ms;
    var fixture = try ExactFixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    // Pictures as a window has them: sixty a second, one of them slow.
    const Window = struct {
        fn picture(card: anytype, on: *Session, took_ns: u64) !void {
            on.pictureBegins();
            card.spent_ns += took_ns;
            on.noteRender(.{ .ns = took_ns });
            card.spent_ns += 14 * ms;
            try on.ops().step(1);
            try on.ops().setPlayState(.playing);
        }
    };
    try session.keepFrames();
    try session.ops().setPlayState(.playing);
    for (0..300) |index| try Window.picture(fixture.card, session, if (index == 100) 90 * ms else 2 * ms);
    // Record stops the play before it, and starts again.
    try session.ops().setPlayState(.stopped);
    var recorder: Recorder = .{};
    defer recorder.cancel();
    try recorder.start(allocator, session);
    try session.ops().setPlayState(.playing);
    for (0..60) |index| {
        recorder.note(session, &.{}, &.{});
        try Window.picture(fixture.card, session, if (index == 40) 70 * ms else 2 * ms);
    }
    const finished = try recorder.finish(allocator, session, 1_757_000_000_000);
    defer allocator.free(finished.path);
    const text = try session.project.readFile(allocator, "replays/20250904-153320.replay.perf.json", 1 << 20);
    defer allocator.free(text);
    errdefer std.debug.print("{s}\n", .{text});
    const Saved = struct {
        why: []const u8,
        hitches: struct { count: u64, worst: []const struct { frame: u64, ms: f64 } },
        slowest_ms_of_every_2_seconds: []const f64,
    };
    const saved = try std.json.parseFromSlice(Saved, allocator, text, .{ .ignore_unknown_fields = true });
    defer saved.deinit();
    try expectEqual(@as(u64, 1), saved.value.hitches.count);
    try expectEqual(@as(usize, 1), saved.value.hitches.worst.len);
    try expectEqual(@as(u64, 40), saved.value.hitches.worst[0].frame);
    try expect(std.mem.indexOf(u8, saved.value.why, "once in the last 2 seconds") != null);
    // One second of it: the five before are not in the curve either.
    try expectEqual(@as(usize, 1), saved.value.slowest_ms_of_every_2_seconds.len);
    try std.testing.expectApproxEqAbs(@as(f64, 70), saved.value.slowest_ms_of_every_2_seconds[0], 0.5);
    // The Why page still has all of it.
    const page = try session.ops().perfReport(allocator, .{ .only_look = true });
    defer page.deinit();
    try expectEqual(@as(usize, 2), page.report.hitches.list.len);
}

test "the card's frame count is the one /replays lists and the replay's verdict says" {
    // Found by the Phase 13 live drive (2026-09-25): "Recorded 331 frames" on
    // the card, and "reproduced: 332 frames" right under it. A replay walks
    // frame 0 through the closing digest's frame, and `list_replays` counts
    // the same span; the card counted the ticks between them.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: Recorder = .{};
    defer recorder.cancel();
    try recorder.start(allocator, fixture.session);
    var held = heldWith(&.{"Space"});
    recorder.note(fixture.session, &held, &.{});
    for (0..10) |_| fixture.session.tick(Session.fixed_dt);
    held.clear();
    recorder.note(fixture.session, &held, &.{});
    const finished = try recorder.finish(allocator, fixture.session, 1_757_000_000_000);
    defer allocator.free(finished.path);

    const listed = try fixture.session.ops().listReplays(allocator);
    defer Session.freeReplaySummaries(allocator, listed);
    try expectEqual(@as(usize, 1), listed.len);
    try expectEqual(listed[0].frames, finished.frames);
    const result = try fixture.session.ops().replay(allocator, .{ .path = finished.path });
    defer Session.freeReplayResult(allocator, result);
    try expectEqual(result.frames, finished.frames);
}

test "input the agent injects mid-recording is part of the recording" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: Recorder = .{};
    defer recorder.cancel();
    try recorder.start(allocator, fixture.session);
    // The seam: the session writes every injection into the same file.
    try expect(fixture.session.recorder == &recorder.replay.?);

    for (0..5) |_| fixture.session.tick(Session.fixed_dt);
    try fixture.session.ops().injectInput(.{ .kind = .action, .name = "jump", .phase = .press, .frames = 2 });

    const rows = recorder.replay.?.entries.items;
    try expectEqual(@as(usize, 1), rows.len);
    try expectEqualStrings("jump", rows[0].name());
    // The session writes the ABSOLUTE frame and this recorder writes the
    // relative one; Record stops first and Stop zeroes the counter, so they are
    // the same number (docs/TESTING.md -> "Frame numbering").
    try expectEqual(@as(u64, 5), rows[0].frame);
    try expectEqual(fixture.session.frame -| recorder.start_frame, rows[0].frame);

    // …and cancelling clears the seam before the Replay is freed.
    recorder.cancel();
    try expect(fixture.session.recorder == null);
}

test "the closing digest is the world at the frame the row names" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: Recorder = .{};
    defer recorder.cancel();
    try recorder.start(allocator, fixture.session);

    const held = input_map.HeldKeys{};
    recorder.note(fixture.session, &held, &.{});
    // Frames pass with nothing pressed, so `note` writes no row and its idea
    // of "now" stops moving. Stop lands between two ticks.
    for (0..5) |_| fixture.session.tick(Session.fixed_dt);
    const digest_now = fixture.session.stateDigest();

    const finished = try recorder.finish(allocator, fixture.session, 0);
    defer allocator.free(finished.path);
    // Frames 0 through 5.
    try expectEqual(@as(u64, 6), finished.frames);
    const text = try fixture.session.project.readFile(allocator, finished.path, harness.replay.max_bytes);
    defer allocator.free(text);
    var parsed = try harness.replay.parse(allocator, text);
    defer parsed.deinit();
    try expectEqual(@as(usize, 1), parsed.entries.items.len);
    // A replay checks a digest row BEFORE stepping that frame, so the row's
    // frame and its digest have to describe the same instant.
    try expectEqual(@as(u64, 5), parsed.entries.items[0].frame);
    try expectEqual(@as(?u64, digest_now), parsed.entries.items[0].digest);
}

test "a recording finished after Stop carries no digest of the restored world" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: Recorder = .{};
    defer recorder.cancel();
    try recorder.start(allocator, fixture.session);
    var held = heldWith(&.{"Space"});
    recorder.note(fixture.session, &held, &.{});

    // Stop restores the world from the play snapshot: a digest taken now
    // describes the edit-mode scene and would fail every replay of a
    // perfectly deterministic session.
    try fixture.session.ops().setPlayState(.stopped);
    const finished = try recorder.finish(allocator, fixture.session, 0);
    defer allocator.free(finished.path);
    try expectEqual(@as(usize, 1), finished.rows);

    const text = try fixture.session.project.readFile(allocator, finished.path, harness.replay.max_bytes);
    defer allocator.free(text);
    var parsed = try harness.replay.parse(allocator, text);
    defer parsed.deinit();
    for (parsed.entries.items) |row| try expect(row.digest == null);
}

test "a recording stopped from elsewhere is as long as it was played" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: Recorder = .{};
    defer recorder.cancel();
    try recorder.start(allocator, fixture.session);
    var held = heldWith(&.{"Space"});
    for (0..90) |_| {
        recorder.note(fixture.session, &held, &.{});
        fixture.session.tick(Session.fixed_dt);
    }
    // The agent's `stop`, `/stop`: the session's frame is back at 0 before the
    // recorder hears of it.
    try fixture.session.ops().setPlayState(.stopped);
    const finished = try recorder.finish(allocator, fixture.session, 0);
    defer allocator.free(finished.path);
    try expectEqual(@as(u64, 90), finished.frames);
}

test "finish without a recording refuses instead of writing an empty file" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var recorder: Recorder = .{};
    try std.testing.expectError(error.NotRecording, recorder.finish(allocator, fixture.session, 0));
    try recorder.start(allocator, fixture.session);
    try std.testing.expectError(error.AlreadyRecording, recorder.start(allocator, fixture.session));
    recorder.cancel();
    try expect(!recorder.isRecording());
}
