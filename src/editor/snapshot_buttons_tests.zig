//! **Snapshot and Load snapshot in the editor**, through the pane
//! harness with a real mouse and real keys, at 1.0 and 1.75.
//!
//! What a person does: while the game runs, **Snapshot** names and writes the
//! live world through `ops.snapshot`; **Load snapshot** lists what
//! `ops.listSnapshots` answers and makes one the live world through
//! `ops.loadSnapshot` — and from a STOPPED editor it is how a late level is
//! tested without playing to it: Play starts from the snapshot, and Stop comes
//! back to the scene being edited, exactly as it does after an ordinary Play.
//! Every answer here is a number (the state digest, the frame, the file's
//! header), never a picture.
const std = @import("std");
const dvui = @import("dvui");
const api = @import("../ops/api.zig");
const ops = @import("../ops/ops.zig");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane = @import("preview_pane.zig");

const Harness = harness_mod.Harness;
const Session = ops.Session;
const Tool = preview_pane.Tool;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scales = [_]f32{ 1.0, 1.75 };

/// The shell (chat | preview) over a template project, ticking the session one
/// fixed frame per harness frame the way the editor's loop does.
const Shell = struct {
    tmp: std.testing.TmpDir,
    session: *Session,
    scene: *ui_dump.Scene,
    harness: *Harness,

    fn init(harness: *Harness, template: []const u8) !*Shell {
        const self = try allocator.create(Shell);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], template, "Snap", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        self.* = .{
            .tmp = tmp,
            .session = session,
            .scene = try ui_dump.Scene.create(allocator, harness, session),
            .harness = harness,
        };
        self.scene.claim_window_keys = true;
        return self;
    }

    fn deinit(self: *Shell) void {
        self.scene.destroy();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Shell) void {
        self.scene.draw();
        self.scene.ctx.text_input_active = self.harness.window().textInputRequested() != null;
    }

    fn frame(self: *Shell) !void {
        try self.harness.open();
        self.draw();
        try self.harness.close();
    }

    fn settle(self: *Shell, frames: usize) !void {
        for (0..frames) |_| try self.frame();
    }

    fn preview(self: *Shell) *preview_pane.PreviewPane {
        return &self.scene.preview;
    }

    /// Press a tagged widget one frame and release it the next — a person's
    /// click, found by the control's NAME.
    fn clickTag(self: *Shell, name: []const u8) !void {
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.moveToTag(name);
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.press();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.park();
    }

    /// The pointer off every control, so a chip's tooltip is not up over the
    /// next click.
    fn park(self: *Shell) !void {
        try self.harness.open();
        try self.harness.moveTo(2, 2);
        self.draw();
        try self.harness.close();
    }

    fn pressKey(self: *Shell, key: dvui.enums.Key) !void {
        try self.harness.open();
        try self.harness.pressKey(key);
        self.draw();
        try self.harness.close();
    }

    fn typeText(self: *Shell, text: []const u8) !void {
        try self.harness.open();
        try self.harness.typeText(text);
        self.draw();
        try self.harness.close();
    }

    fn notice(self: *Shell) []const u8 {
        return self.scene.preview.notice[0..self.scene.preview.notice_len];
    }

    /// The header `list_snapshots` reads for `name`, or null.
    fn snapshotDigest(self: *Shell, name: []const u8) !?u64 {
        const summaries = try self.session.ops().listSnapshots(allocator);
        defer Session.freeSnapshotSummaries(allocator, summaries);
        for (summaries) |summary| {
            if (std.mem.eql(u8, summary.name, name) and summary.reason.len == 0) return summary.digest;
        }
        return null;
    }

    fn fileExists(self: *Shell, relative: []const u8) bool {
        const path = std.fs.path.join(allocator, &.{ self.session.project.root, relative }) catch return false;
        defer allocator.free(path);
        std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch return false;
        return true;
    }

    /// Findings in the files this feature draws, printed with their lines.
    fn lintFindings(self: *Shell, label: []const u8, scale: f32) !usize {
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!preview_pane.ownsSourceFile(finding.src_file)) continue;
            std.debug.print("snapshot lint ({s} @{d}): {s}:{d}: {s}: {s}\n", .{ label, scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        return ours;
    }
};

const Opened = struct { harness: *Harness, shell: *Shell };

/// Wide enough for the whole tool bar at both scales (LOGICAL pixels).
const logical_width: f32 = 1400;
const logical_height: f32 = 860;

fn open(scale: f32) !Opened {
    return openSized(scale, @intFromFloat(logical_width * scale), @intFromFloat(logical_height * scale));
}

fn openSized(scale: f32, width: u32, height: u32) !Opened {
    const harness = try allocator.create(Harness);
    errdefer allocator.destroy(harness);
    harness.* = try harness_mod.openShared(allocator, width, height);
    errdefer harness.deinit();
    harness.scale = scale;
    // `sandbox3d`: a ball that falls and a spinner that turns, so every frame
    // of play is a state the scene file does not describe.
    const shell = try Shell.init(harness, "sandbox3d");
    errdefer shell.deinit();
    try shell.settle(10);
    return .{ .harness = harness, .shell = shell };
}

fn close(opened: Opened) void {
    opened.shell.deinit();
    opened.harness.deinit();
    allocator.destroy(opened.harness);
}

test "Snapshot while playing opens a named field, and Enter writes the live world through the op" {
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const shell = opened.shell;
        try shell.clickTag(Tool.play.tagName().?);
        try expectEqual(api.PlayState.playing, shell.session.play_state);
        try shell.settle(20);

        try shell.clickTag(Tool.snapshot.tagName().?);
        try expect(shell.preview().snapshot_naming);
        // Enter is a complete action: the field opened holding a name.
        try expectEqualStrings("snapshot-1", std.mem.sliceTo(&shell.preview().snapshot_name, 0));
        try shell.settle(2);
        // The bar with the field open lints clean: the field sits in the row
        // of chips without making it taller.
        try expectEqual(@as(usize, 0), try shell.lintFindings("field open", scale));
        try shell.pressKey(.enter);
        try expect(!shell.preview().snapshot_naming);
        try expect(shell.fileExists("snapshots/snapshot-1.json"));
        try expect(std.mem.indexOf(u8, shell.notice(), "snapshots/snapshot-1.json") != null);
        try expect((try shell.snapshotDigest("snapshot-1")) != null);

        // The slow path: a name that means something, typed over the suggestion.
        try shell.clickTag(Tool.snapshot.tagName().?);
        try expectEqualStrings("snapshot-2", std.mem.sliceTo(&shell.preview().snapshot_name, 0));
        try shell.settle(1);
        // Select what is there and type over it, as a person would.
        try shell.harness.open();
        try shell.harness.selectAll();
        shell.draw();
        try shell.harness.close();
        try shell.typeText("mid-jump");
        try shell.pressKey(.enter);
        try expect(shell.fileExists("snapshots/mid-jump.json"));

        // …and closed again, the bar is the bar it was.
        try shell.settle(2);
        try expectEqual(@as(usize, 0), try shell.lintFindings("field closed", scale));
    }
}

test "Load snapshot while playing makes it the live world, and Stop still restores the edit-mode scene" {
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const shell = opened.shell;
        const edit_digest = shell.session.stateDigest();

        try shell.clickTag(Tool.play.tagName().?);
        try shell.settle(30);
        try shell.clickTag(Tool.snapshot.tagName().?);
        try shell.settle(1);
        try shell.pressKey(.enter);
        const saved = (try shell.snapshotDigest("snapshot-1")) orelse return error.SnapshotMissing;
        // The game runs on past it.
        try shell.settle(30);
        try expect(shell.session.stateDigest() != saved);

        try shell.clickTag(Tool.load.tagName().?);
        try expect(shell.preview().show_snapshots);
        try shell.settle(2);
        try expectEqual(@as(usize, 0), try shell.lintFindings("Load sheet, playing", scale));
        try shell.clickTag(preview_pane.snapshot_row_tag);
        try expect(!shell.preview().show_snapshots);
        // The live world IS the snapshot, from its frame 0, and still playing.
        try expectEqual(api.PlayState.playing, shell.session.play_state);
        try expect(shell.session.frame <= 2);
        try expect(std.mem.indexOf(u8, shell.notice(), "snapshots/snapshot-1.json") != null);

        try shell.clickTag(Tool.stop.tagName().?);
        try expectEqual(api.PlayState.stopped, shell.session.play_state);
        try expectEqual(edit_digest, shell.session.stateDigest());
    }
}

test "from a stopped editor, Load snapshot plays FROM it, and Stop comes back to the scene being edited" {
    // the plan: "Load snapshot makes it the starting state for a Play,
    // so a late level or a boss can be tested without playing from the start".
    // The chip was disabled while stopped, so the only way to start from a
    // snapshot was to play to it first.
    for (scales) |scale| {
        const opened = try open(scale);
        defer close(opened);
        const shell = opened.shell;
        const edit_digest = shell.session.stateDigest();

        // A snapshot from an earlier run (the op the agent's tool calls).
        try shell.session.ops().setPlayState(.playing);
        try shell.session.ops().step(45);
        try shell.session.ops().snapshot(.{ .name = "boss" });
        try shell.session.ops().setPlayState(.stopped);
        const saved = (try shell.snapshotDigest("boss")) orelse return error.SnapshotMissing;
        try expect(saved != edit_digest);
        try shell.settle(2);

        try shell.clickTag(Tool.load.tagName().?);
        try expect(shell.preview().show_snapshots);
        try shell.settle(2);
        try expectEqual(@as(usize, 0), try shell.lintFindings("Load sheet, stopped", scale));

        try shell.clickTag(preview_pane.snapshot_row_tag);
        try expectEqual(api.PlayState.playing, shell.session.play_state);
        try expect(std.mem.indexOf(u8, shell.notice(), "snapshots/boss.json") != null);

        // Stop: the scene being edited, not the snapshot, and the file never
        // held the snapshot's world either.
        try shell.clickTag(Tool.stop.tagName().?);
        try expectEqual(api.PlayState.stopped, shell.session.play_state);
        try expectEqual(edit_digest, shell.session.stateDigest());
    }
}

test "from a stopped editor the played world starts as the snapshot's, digest for digest" {
    // The state the first played frame starts from, checked before the frame
    // runs: Pause right after the click, then compare.
    const opened = try open(1.75);
    defer close(opened);
    const shell = opened.shell;
    try shell.session.ops().setPlayState(.playing);
    try shell.session.ops().step(45);
    try shell.session.ops().snapshot(.{ .name = "late" });
    try shell.session.ops().setPlayState(.stopped);
    const saved = (try shell.snapshotDigest("late")) orelse return error.SnapshotMissing;

    // Freeze time so no frame runs between the click and the comparison.
    try shell.session.ops().setTimeControls(.{ .scale = 0.05 });
    try shell.clickTag(Tool.load.tagName().?);
    try shell.settle(2);
    try shell.clickTag(preview_pane.snapshot_row_tag);
    try expectEqual(api.PlayState.playing, shell.session.play_state);
    try shell.session.ops().setPlayState(.paused);
    // At 0.05x the clicks' few harness frames hold under one fixed step.
    try expectEqual(@as(u64, 0), shell.session.frame);
    try expectEqual(saved, shell.session.stateDigest());
}

test "in a narrow preview the ⋯ menu offers Play from a snapshot while stopped" {
    // 1280 x 720 at 175 %: the bar takes its narrow plan and the snapshot
    // controls live in `⋯`.
    const opened = try openSized(1.75, 1280, 720);
    defer close(opened);
    const shell = opened.shell;
    try shell.session.ops().setPlayState(.playing);
    try shell.session.ops().step(10);
    try shell.session.ops().snapshot(.{ .name = "narrow" });
    try shell.session.ops().setPlayState(.stopped);
    try shell.settle(2);

    try shell.clickTag(Tool.overflow.tagName().?);
    try expect(shell.preview().show_overflow);
    try shell.settle(2);
    try expectEqual(@as(usize, 0), try shell.lintFindings("⋯ menu, stopped", 1.75));
    try shell.clickTag(preview_pane.overflow_load_tag);
    try expect(shell.preview().show_snapshots);
    try shell.settle(2);
    try shell.clickTag(preview_pane.snapshot_row_tag);
    try expectEqual(api.PlayState.playing, shell.session.play_state);
}
