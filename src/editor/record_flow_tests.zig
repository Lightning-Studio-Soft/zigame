//! **Record, as a person meets it**: the shell over a real project, Record and
//! Stop pressed with a mouse, and what is on the screen afterwards. A finished
//! recording has to say so where the person is looking.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const preview_pane = @import("preview_pane.zig");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const blocking_io = @import("../util/blocking_io.zig");
const input_map = @import("../runtime/input_map.zig");
const ops_mod = @import("../ops/ops.zig");
const max_replay_bytes = @import("../harness/replay.zig").max_bytes;

const chat_pane = @import("chat_pane.zig");
const preview_recording = @import("preview_recording.zig");
const recordings = @import("recordings.zig");
const recording_card = @import("recording_card.zig");
const reveal = @import("reveal.zig");
const theme_dvui = @import("theme_dvui.zig");
const ui_lint = @import("ui_lint.zig");
const Shell = @import("shell.zig").Shell;
const FakeMaker = @import("recordings_tests.zig").FakeMaker;

const Harness = harness_mod.Harness;
const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Tool = preview_pane.Tool;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The shell (chat | preview) over a platformer, with `Shell.update`'s
/// hand-overs between the panes every frame.
const Stage = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    scene: *ui_dump.Scene,
    harness: *Harness,
    held: input_map.HostInput = .{},
    maker: FakeMaker = .{},
    revealed: reveal.Recorder = .{},

    fn init(harness: *Harness) !*Stage {
        const self = try allocator.create(Stage);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "platformer", "Platformer", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        self.* = .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .scene = try ui_dump.Scene.create(allocator, harness, session),
            .harness = harness,
        };
        self.scene.live_preview = true;
        self.scene.renders = .when_drawn;
        self.scene.preview.device_input = &self.held;
        // As the editor does: the session's pictures come from the preview's
        // own renderer.
        session.setRenderer(self.scene.preview.scene.sessionRenderer());
        self.scene.preview.recordings.maker = self.maker.maker();
        self.scene.preview.recordings.revealed = &self.revealed;
        return self;
    }

    fn deinit(self: *Stage) void {
        self.session.setRenderer(null);
        self.scene.destroy();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Stage) void {
        self.scene.chat.selection = &self.scene.preview.drawer.state.selection;
        self.scene.draw();
        if (self.scene.preview.takeRecordingOffer()) |recording| {
            defer allocator.free(recording.path);
            self.scene.chat.offerRecording(recording.frames, recording.rows, recording.path);
        }
        self.scene.chat.followRecordings(&self.scene.preview.recordings);
    }

    fn settle(self: *Stage, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    fn click(self: *Stage, tag: []const u8) !void {
        if (self.harness.window().tags.get(tag) == null) {
            std.debug.print("@{d}: nothing is tagged \"{s}\"\n", .{ self.harness.scale, tag });
            return error.NoSuchTag;
        }
        try self.harness.open();
        try self.harness.moveToTag(tag);
        try self.harness.press();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    /// **`ZIGAME_RECORD_SHOTS=<folder>`**: write the shell as a PNG at the
    /// named moments. Off by default: a normal run writes nothing.
    fn shot(self: *Stage, name: []const u8) !void {
        const folder = std.c.getenv("ZIGAME_RECORD_SHOTS") orelse return;
        const harness = self.harness;
        const pixels = try harness.readback(allocator);
        defer allocator.free(pixels);
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}@{d:.2}.png", .{ std.mem.span(folder), name, harness.scale });
        try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = harness.width, .height = harness.height }, path);
    }

    /// The mouse off every control, so no tooltip is in the picture or the lint.
    fn rest(self: *Stage) !void {
        try self.harness.open();
        try self.harness.moveTo(2, 2);
        self.draw();
        try self.harness.close();
        try self.settle(8);
    }

    fn tagged(self: *Stage, tag: []const u8) bool {
        return self.harness.window().tags.get(tag) != null;
    }

    /// Nothing the lint measures is off, in the frame as it is.
    fn clean(self: *Stage, label: []const u8) !void {
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("{s} @{d}: {s}:{d} {s}: {s}\n", .{ label, self.harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try expectEqual(@as(usize, 0), lint.findings.items.len);
    }

    /// How many times the frame says `words`.
    fn says(self: *Stage, words: []const u8) !usize {
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var count: usize = 0;
        for (lint.dump.frame.widgets) |*widget| {
            if (widget.visible and std.mem.indexOf(u8, widget.text, words) != null) count += 1;
        }
        return count;
    }

    /// The recording at `from`, at `to` as zigame `engine` would have made it.
    fn recordedOn(self: *Stage, engine: []const u8, from: []const u8, to: []const u8) !void {
        const text = try self.session.project.readFile(allocator, from, max_replay_bytes);
        defer allocator.free(text);
        var buffers: [2][64]u8 = undefined;
        const ours = try std.fmt.bufPrint(&buffers[0], "\"engine\":\"{s}\"", .{self.session.engine_versions_host.ours});
        const theirs = try std.fmt.bufPrint(&buffers[1], "\"engine\":\"{s}\"", .{engine});
        try expectEqual(@as(usize, 1), std.mem.count(u8, text, ours));
        const made = try std.mem.replaceOwned(u8, allocator, text, ours, theirs);
        defer allocator.free(made);
        try self.session.project.writeFile(to, made);
    }

    fn record(self: *Stage, frames: usize) !void {
        self.scene.preview.toggleRecord();
        try self.settle(frames);
        try expectEqual(api.PlayState.playing, self.session.play_state);
    }

    /// Files under `folder`, 0 when there is no such folder.
    fn files(self: *Stage, folder: []const u8) !usize {
        const absolute = try self.session.project.resolve(allocator, folder);
        defer allocator.free(absolute);
        var dir = std.Io.Dir.cwd().openDir(std.testing.io, absolute, .{ .iterate = true }) catch return 0;
        defer dir.close(std.testing.io);
        var count: usize = 0;
        var walker = dir.iterate();
        while (try walker.next(std.testing.io)) |entry| if (entry.kind == .file) {
            count += 1;
        };
        return count;
    }
};

const Opened = struct {
    harness: *Harness,
    stage: *Stage,

    fn open(scale: f32) !Opened {
        return openIn(1280, 720, scale);
    }

    fn openIn(width: f32, height: f32, scale: f32) !Opened {
        const harness = try allocator.create(Harness);
        errdefer allocator.destroy(harness);
        harness.* = try harness_mod.openShared(allocator, @intFromFloat(@round(width * scale)), @intFromFloat(@round(height * scale)));
        errdefer harness.deinit();
        harness.scale = scale;
        harness.drawn = std.c.getenv("ZIGAME_RECORD_SHOTS") != null;
        const stage = try Stage.init(harness);
        errdefer stage.deinit();
        try stage.settle(ui_dump.Run.settle_frames);
        return .{ .harness = harness, .stage = stage };
    }

    fn close(self: Opened) void {
        self.stage.deinit();
        self.harness.deinit();
        allocator.destroy(self.harness);
    }
};

test "record_flow: Stop after a recording says what was recorded, where the person is looking" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try Opened.open(scale);
        defer opened.close();
        const stage = opened.stage;
        const preview = &stage.scene.preview;
        try stage.shot("stopped");
        try stage.record(150);
        try stage.rest();
        try stage.clean("recording");
        try stage.shot("recording");
        try stage.click(Tool.stop.tagName().?);
        try expectEqual(api.PlayState.stopped, stage.session.play_state);
        try stage.rest();
        // The strip no longer says that it records.
        try expectEqual(@as(?[]const u8, null), preview.shownNotice());

        // The notice over the picture and the chat's card, with a picture.
        if (!stage.tagged(preview_recording.notice_tag)) return error.NothingSaid;
        const item = preview.recording_notice.item.?;
        try expect(item.frames >= 150 and item.still.len > 0);
        try expect(stage.tagged(chat_pane.recording_tags.watch.?));
        try expectEqual(recordings.State.making, item.state);
        stage.maker.status = .{ .running = .{ .done = 30, .total = 75 } };
        try stage.settle(3);
        try stage.clean("making the video");
        try stage.shot("recorded");

        // It is still there long after, and says the video is ready.
        const pretend = try allocator.alloc(u8, 4_200_000);
        defer allocator.free(pretend);
        @memset(pretend, 0x55);
        try stage.maker.finish(stage.session, ".mp4", pretend);
        try stage.settle(5);
        try expectEqual(recordings.State.ready, item.state);
        try stage.clean("the video is ready");
        try stage.shot("video-ready");
        try stage.click(preview_recording.notice_tags.show.?);
        try expect(std.mem.endsWith(u8, stage.revealed.path(), ".mp4"));
        try stage.click(preview_recording.notice_tags.attach.?);
        try expect(std.mem.indexOf(u8, std.mem.sliceTo(&stage.scene.chat.composer_buffer, 0), item.path) != null);
        try stage.click(preview_recording.notice_tags.corner.?);
        try stage.settle(30);
        try expect(!stage.tagged(preview_recording.notice_tag));
        // Dismissed there, the chat keeps it.
        try expect(stage.tagged(chat_pane.recording_tags.show.?));
    }
}

test "record_flow: Watch plays the recording in the preview, and its end brings the notice back" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try Opened.open(scale);
        defer opened.close();
        const stage = opened.stage;
        const preview = &stage.scene.preview;
        try stage.record(100);
        try stage.click(Tool.stop.tagName().?);
        const item = preview.recording_notice.item.?;
        try stage.click(preview_recording.notice_tags.watch.?);
        try expectEqual(api.PlayState.playing, stage.session.play_state);
        try expect(stage.session.watching != null);
        // A key the person holds is not the recording's.
        stage.held.add("Space");
        try stage.rest();
        try stage.settle(20);
        try expect(!preview.held_keys.contains("Space"));
        try expect(stage.tagged(preview_recording.watching_tag));
        try expect(!stage.tagged(preview_recording.notice_tag));
        try stage.clean("watching");
        try stage.shot("watching");
        try stage.settle(@intCast(item.frames));
        try expectEqual(api.PlayState.stopped, stage.session.play_state);
        try expect(stage.session.watching == null);
        try stage.settle(10);
        try expect(stage.tagged(preview_recording.notice_tag));
        try expectEqual(item, preview.recording_notice.item.?);
        try expect(preview.escapeStack(0));
        try expect(!preview.recording_notice.open);

        // Record while one is watched: the notice after it is the new one's.
        preview.recordings.watch = item;
        try stage.settle(10);
        try expect(stage.session.watching != null);
        try stage.record(80);
        try expect(stage.session.watching == null);
        try stage.click(Tool.stop.tagName().?);
        try expect(preview.recording_notice.item.? != item);
    }
}

test "record_flow: a recording from another zigame says so on its card, while it is watched, and on the notice after" {
    const on_its_card = "Recorded on zigame 1.0.0, so it may play out differently here";
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try Opened.open(scale);
        defer opened.close();
        const stage = opened.stage;
        const preview = &stage.scene.preview;
        try stage.record(100);
        try stage.click(Tool.stop.tagName().?);
        const ours = preview.recording_notice.item.?;
        try expectEqual(@as(usize, 0), try stage.says("Recorded on zigame"));
        // As `/replays` puts one of an earlier session in the chat.
        const old = "replays/old.replay";
        try stage.recordedOn("1.0.0", ours.path, old);
        preview.recording_notice.open = false;
        stage.scene.chat.offerRecording(ours.frames, 0, old);
        try stage.settle(20);
        try stage.rest();
        try expectEqual(@as(usize, 1), try stage.says(on_its_card));
        try stage.clean("the card of another zigame's");
        try stage.shot("from-another-zigame");

        try stage.click(chat_pane.recording_tags.watch.?);
        try stage.rest();
        try stage.settle(20);
        try expectEqual(@as(usize, 1), try stage.says("· recorded on zigame 1.0.0, so it may differ"));
        try stage.clean("watching another zigame's");
        try stage.shot("watching-another-zigames");
        try stage.settle(@intCast(ours.frames));
        try stage.settle(10);
        try expect(stage.tagged(preview_recording.notice_tag));
        try expectEqual(@as(usize, 2), try stage.says(on_its_card));
        try stage.clean("the notice of another zigame's");
        try stage.shot("notice-of-another-zigames");
    }
}

test "record_flow: the line of a watched recording is whole in the smallest window too" {
    var failed: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try Opened.openIn(Shell.min_window_width, Shell.min_window_height, scale);
        defer opened.close();
        const stage = opened.stage;
        const preview = &stage.scene.preview;
        try stage.record(100);
        preview.stopPlay();
        try stage.settle(4);
        preview.recordings.watch = preview.recording_notice.item.?;
        try stage.settle(20);
        for ([_]struct { engine: []const u8, changed: bool, end: []const u8 }{
            .{ .engine = "", .changed = false, .end = "Esc or Stop ends it" },
            .{ .engine = "", .changed = true, .end = "it may differ" },
            .{ .engine = "1.10.0-rc.12", .changed = false, .end = "it may differ" },
        }) |one| {
            const watch = &stage.session.watching.?;
            watch.recorded_on = one.engine;
            watch.project_changed = one.changed;
            try stage.settle(2);
            try stage.shot("watching-in-the-smallest-window");
            var lint = try stage.harness.lintUi(stage, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            const line = for (lint.dump.frame.widgets) |*widget| {
                if (widget.visible and std.mem.endsWith(u8, widget.text, one.end)) break widget;
            } else return error.NoLine;
            const cut = ui_lint.labelCut(line);
            if (cut <= 1) continue;
            std.debug.print("@{d}: \"{s}\" is cut by {d:.0} px\n", .{ scale, line.text, cut });
            failed += 1;
        }
    }
    try expectEqual(@as(usize, 0), failed);
}

test "record_flow: a slip of the finger says so and leaves no file" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try Opened.open(scale);
        defer opened.close();
        const stage = opened.stage;
        const preview = &stage.scene.preview;
        try stage.record(20);
        try stage.click(Tool.stop.tagName().?);
        try stage.rest();
        try expect(stage.tagged(preview_recording.notice_tag));
        try expect(std.mem.startsWith(u8, preview.recording_notice.text(), "Too short to keep"));
        try stage.clean("too short");
        try stage.shot("too-short");
        // Its ✕ is on it, whole, and closes it.
        const tags = &stage.harness.window().tags;
        const notice = tags.get(preview_recording.notice_tag).?.rect;
        const close = tags.get(preview_recording.notice_tags.corner.?) orelse return error.NoCloseButton;
        try expect(close.visible and close.rect.w >= 20 * scale);
        try expect(close.rect.x >= notice.x and close.rect.x + close.rect.w <= notice.x + notice.w);
        try expectEqual(@as(usize, 0), try stage.files("replays"));
        try expectEqual(@as(usize, 0), try stage.files(recordings.folder));
        try expect(!stage.tagged(chat_pane.recording_tags.watch.?));
        try stage.click(preview_recording.notice_tags.corner.?);
        try expect(!preview.recording_notice.open);
    }
}

test "record_flow: the room kept for a notice's words, and for a recording's card, is the room they take" {
    const sentences = [_][]const u8{
        "Too short to keep: it ran for 0.4 seconds. Record plays the game and records until you stop it.",
        "The recording could not be played (see the log drawer)",
        "No video: the disk is full, so the run that makes it ended early, and nothing of it was kept in the project's folder of videos",
    };
    const width: f32 = 356;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try Opened.open(scale);
        defer opened.close();
        const harness = opened.harness;
        for (sentences, 0..) |sentence, index| {
            var kept: f32 = 0;
            for (0..3) |_| {
                try harness.open();
                var box = dvui.box(@src(), .{}, .{ .id_extra = index, .min_size_content = .{ .w = width, .h = 0 }, .max_size_content = .width(width) });
                theme_dvui.words(@src(), sentence, .{ .font = ds.font(ds.tokens.current.font_size_md), .padding = .{}, .tag = "words-probe" });
                box.deinit();
                kept = recording_card.wordsHeight(sentence, width);
                try harness.close();
            }
            const taken = harness.window().tags.get("words-probe").?.rect.h / scale;
            if (@abs(kept - taken) > 1 or taken < 10) {
                std.debug.print("@{d}: {d:.1} kept for words that take {d:.1}: \"{s}\"\n", .{ scale, kept, taken, sentence });
                return error.AnotherHeight;
            }
        }
        try cardsFit(harness);
    }
}

/// The notice's card in each of its states, of this zigame's recording and of
/// another one's, in a wide preview and in a narrow one, inside the height its
/// panel is given.
fn cardsFit(harness: *Harness) !void {
    const corner: recording_card.Corner = .{ .icon = ds.icons.x, .tip = "Close (Esc)" };
    const looks = [_]recording_card.Look{
        .{ .width = 394, .still_width = 160, .corner = corner },
        .{ .width = 280, .still_width = 96, .corner = corner },
    };
    const reason = "the disk is full";
    var item: recordings.Item = .{ .path = "replays/a.replay", .frames = 700, .done = 30, .total = 75, .reason_len = reason.len };
    @memcpy(item.reason_buffer[0..reason.len], reason);
    var wrong: usize = 0;
    for (looks) |look| for (std.enums.values(recordings.State)) |state| for ([_][]const u8{ "", "1.0.0" }) |recorder| {
        item.state = state;
        item.recorder_len = recorder.len;
        @memcpy(item.recorder_buffer[0..recorder.len], recorder);
        var kept: f32 = 0;
        for (0..3) |_| {
            try harness.open();
            var box = dvui.box(@src(), .{}, .{ .min_size_content = .{ .w = look.width, .h = 0 }, .max_size_content = .width(look.width), .tag = "card-probe" });
            _ = recording_card.draw(@src(), &item, look, 0);
            box.deinit();
            kept = recording_card.height(look, &item);
            try harness.close();
        }
        const taken = harness.window().tags.get("card-probe").?.rect.h / harness.scale;
        if (@abs(kept - taken) <= 1 and taken > look.still_width * 9 / 16) continue;
        std.debug.print("@{d}: {d:.1} kept for a card {d} wide that takes {d:.1}, {s}, recorded on \"{s}\"\n", .{ harness.scale, kept, look.width, taken, @tagName(state), recorder });
        wrong += 1;
    };
    try expectEqual(@as(usize, 0), wrong);
}

test "record_flow: however Play stops, the recording is as long as it was played" {
    const opened = try Opened.open(1);
    defer opened.close();
    const stage = opened.stage;
    try stage.record(120);
    // The agent's `stop`.
    try stage.session.ops().setPlayState(.stopped);
    try stage.settle(3);
    const item = stage.scene.preview.recording_notice.item orelse return error.NothingSaid;
    try expect(item.frames >= 118 and item.frames <= 124);
}

test "record_flow: while it records the bar says how to stop it, in the place it was started from" {
    const opened = try Opened.open(1);
    defer opened.close();
    const stage = opened.stage;
    const preview = &stage.scene.preview;
    const tag = Tool.record.tagName().?;
    const before = stage.harness.window().tags.get(tag).?.rect;
    try stage.click(tag);
    try expect(preview.isRecording());
    const during = stage.harness.window().tags.get(tag).?.rect;
    try expectEqual(before.x, during.x);
    try expect(during.w > before.w * 2);
    inline for (.{ preview_pane.BarTier.wide, .narrow, .compact }) |tier| {
        var buffer: [preview_pane.max_tools]Tool = undefined;
        const plan = preview.toolbarPlan(tier, .playing, &buffer);
        try expect(std.mem.indexOfScalar(Tool, plan, .recording) != null);
    }
    // The compact bar is no wider for it.
    var recording_buffer: [preview_pane.max_tools]Tool = undefined;
    var idle_buffer: [preview_pane.max_tools]Tool = undefined;
    const recording_width = preview_pane.toolbarWidth(preview.toolbarPlan(.compact, .playing, &recording_buffer), 1);
    try stage.settle(80);
    try stage.click(tag);
    try expect(!preview.isRecording());
    // Record ends the recording and the game goes on.
    try expectEqual(api.PlayState.playing, stage.session.play_state);
    try expect(preview.recording_notice.open);
    try expect(recording_width <= preview_pane.toolbarWidth(preview.toolbarPlan(.compact, .playing, &idle_buffer), 1));
}
