//! **Esc during Play, in the editor** (docs/UI.md -> "Pausing and capturing").
//!
//! The live drive of 2026-09-24 pressed Esc over the playing platformer in the
//! preview and got no pause screen (`dry-editor/15-editor-pause.png`). The pane
//! test that already covered Esc passed, because a harness key event is down
//! for ONE frame and a person's key is down for four to seven: the pause screen
//! came up on the first frame of the press and the same press took it down on
//! the second. These tests hold the key the way the keyboard does
//! (`PreviewPane.device_input`), in the whole shell — chat and preview — so the
//! composer's claim on the keyboard is part of what is measured.
const std = @import("std");
const dvui = @import("dvui");
const ops = @import("../ops/ops.zig");
const input_map = @import("../runtime/input_map.zig");
const local_players = @import("../runtime/local_players.zig");
const events_mod = @import("../harness/events.zig");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const pointer_lock = @import("pointer_lock.zig");
const preview_pane = @import("preview_pane.zig");
const behaviour = @import("../project/behaviour.zig");

const Harness = harness_mod.Harness;
const Session = ops.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A person's quick tap, in frames (90 ms at 60 Hz).
const tap_frames: usize = 5;

/// The shell (chat | preview) over the platformer, with the one thing
/// `game.runEditor` does between frames that decides who owns the keyboard:
/// the text-input flag, read back off dvui after every frame.
const Shell = struct {
    tmp: std.testing.TmpDir,
    session: *Session,
    scene: *ui_dump.Scene,
    harness: *Harness,
    /// What the keyboard holds, as the OS would report it.
    held: input_map.HostInput = .{},

    fn init(harness: *Harness) !*Shell {
        const self = try allocator.create(Shell);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], "platformer", "Esc", .{ .git = false });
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
        self.scene.preview.device_input = &self.held;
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

    /// The middle of the picture, in physical pixels.
    fn pictureCentre(self: *Shell) dvui.Point.Physical {
        const rect = self.scene.preview.content_rect.?;
        return .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 };
    }

    fn hoverPicture(self: *Shell) !void {
        const centre = self.pictureCentre();
        try self.harness.open();
        try self.harness.moveTo(centre.x, centre.y);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    /// Esc the way a keyboard does it: one `down` event, the key reported as
    /// held for `tap_frames` frames, then the `up`.
    fn holdEscape(self: *Shell) !void {
        self.held.add("Escape");
        try self.harness.open();
        _ = self.harness.window().addEventKey(.{ .code = .escape, .mod = .none, .action = .down }) catch return error.OutOfMemory;
        self.draw();
        try self.harness.close();
        try self.settle(tap_frames - 1);
        self.held.clear();
        try self.harness.open();
        _ = self.harness.window().addEventKey(.{ .code = .escape, .mod = .none, .action = .up }) catch return error.OutOfMemory;
        self.draw();
        try self.harness.close();
        try self.settle(10);
    }

    fn pauseEvents(self: *Shell, word: []const u8) usize {
        var records: [events_mod.default_capacity]events_mod.Record = undefined;
        const found = self.session.event_log.collect(.{ .kind = .script_event, .max = records.len }, &records);
        var count: usize = 0;
        for (found) |*record| {
            const detail = record.detail();
            if (std.mem.indexOf(u8, detail, word) != null and std.mem.indexOf(u8, detail, "\"pause\"") != null) count += 1;
        }
        return count;
    }

    /// The composer's text entry, found in a captured frame by what it is
    /// (dvui's `TextEntry` inside the design system's composer), so this test
    /// needs no tag in the chat pane.
    fn composerCentre(self: *Shell) !dvui.Point.Physical {
        var dump = try ui_dump.captureUi(allocator, self.harness, self, .{ .scale = self.harness.scale });
        defer dump.deinit();
        for (dump.frame.widgets) |widget| {
            if (!std.mem.eql(u8, widget.name, "TextEntry")) continue;
            if (!std.mem.eql(u8, widget.src_file, "composer.zig")) continue;
            return .{ .x = widget.physical.x + widget.physical.w / 2, .y = widget.physical.y + widget.physical.h / 2 };
        }
        return error.NoComposer;
    }

    /// The pointer over the chat's message list: not a text field, not the
    /// picture.
    fn moveOverChat(self: *Shell) !void {
        const scale = self.harness.scale;
        try self.harness.open();
        try self.harness.moveTo(60 * scale, 120 * scale);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    /// Whether the "Esc releases the mouse" hint is on the picture.
    fn lockHintShown(self: *Shell) !bool {
        var dump = try ui_dump.captureUi(allocator, self.harness, self, .{ .scale = self.harness.scale });
        defer dump.deinit();
        for (dump.frame.widgets) |widget| {
            if (std.mem.eql(u8, widget.tag, preview_pane.lock_hint_tag)) return true;
        }
        return false;
    }
};

fn openPlaying(scale: f32) !struct { harness: *Harness, shell: *Shell } {
    const harness = try allocator.create(Harness);
    errdefer allocator.destroy(harness);
    harness.* = try harness_mod.openShared(allocator, 1280, 720);
    errdefer harness.deinit();
    harness.scale = scale;
    const shell = try Shell.init(harness);
    errdefer shell.deinit();
    try shell.settle(10);
    try shell.session.ops().setPlayState(.playing);
    // The player falls onto the floor; the pause screen is not up.
    try shell.settle(40);
    try expect(shell.session.screens.find("pause") == null);
    return .{ .harness = harness, .shell = shell };
}

fn close(opened: anytype) void {
    opened.shell.deinit();
    opened.harness.deinit();
    allocator.destroy(opened.harness);
}

test "Esc held over the playing preview shows the pause screen and leaves it up at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try openPlaying(scale);
        defer close(opened);
        const shell = opened.shell;
        try shell.hoverPicture();
        try shell.holdEscape();
        if (shell.session.screens.find("pause") == null) {
            std.debug.print("@{d}: no pause screen after a {d}-frame Esc ({d} shown, {d} hidden)\n", .{ scale, tap_frames, shell.pauseEvents("screen_shown"), shell.pauseEvents("screen_hidden") });
            return error.PauseNotUp;
        }
        try expectEqual(@as(usize, 1), shell.pauseEvents("screen_shown"));
        try expectEqual(@as(usize, 0), shell.pauseEvents("screen_hidden"));
        // …and the next Esc resumes, once.
        try shell.holdEscape();
        try expect(shell.session.screens.find("pause") == null);
        try expectEqual(@as(usize, 1), shell.pauseEvents("screen_hidden"));
    }
}

test "the playing preview hands the second controller to player 2, and lets go of it at Stop" {
    const opened = try openPlaying(1);
    defer close(opened);
    const shell = opened.shell;
    try shell.hoverPicture();
    var others: [local_players.max_players - 1]input_map.HostInput = @splat(.{});
    others[0].add("south");
    shell.scene.preview.device_others = &others;
    try shell.settle(2);
    try expect(shell.session.playerInput(2).?.isDown("south"));
    try expect(!shell.session.playerInput(1).?.isDown("south"));
    try shell.session.ops().setPlayState(.stopped);
    try shell.settle(2);
    try expect(!shell.session.playerInput(2).?.isDown("south"));
}

test "after typing in the composer, a click on the playing picture hands Esc back to the game" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const opened = try openPlaying(scale);
        defer close(opened);
        const shell = opened.shell;

        // Type into the composer: a message in progress owns the keyboard,
        // even with the pointer over the picture.
        const composer = try shell.composerCentre();
        try shell.harness.clickAt(shell, composer.x, composer.y);
        try shell.harness.open();
        try shell.harness.typeText("make the coins bigger");
        shell.draw();
        try shell.harness.close();
        try shell.settle(2);
        try expect(!shell.scene.chat.composerIsEmpty());
        try expect(shell.scene.ctx.text_input_active);
        try shell.hoverPicture();
        try expect(shell.scene.ctx.text_input_active);
        try shell.holdEscape();
        try expect(shell.session.screens.find("pause") == null);

        // A click on the picture during Play is the person turning to the
        // game: it takes the keyboard off the composer (the message stays), and
        // the next Esc pauses.
        const centre = shell.pictureCentre();
        try shell.harness.clickAt(shell, centre.x, centre.y);
        try expect(!shell.scene.ctx.text_input_active);
        try expect(!shell.scene.chat.composerIsEmpty());
        try shell.holdEscape();
        if (shell.session.screens.find("pause") == null) {
            std.debug.print("@{d}: no pause screen after the click ({d} shown, {d} hidden)\n", .{ scale, shell.pauseEvents("screen_shown"), shell.pauseEvents("screen_hidden") });
            return error.PauseNotUp;
        }
    }
}

test "while playing, the game keeps the keyboard with the pointer over the chat, and a click on the chat gives it back" {
    const opened = try openPlaying(1.75);
    defer close(opened);
    const shell = opened.shell;
    // Play was started and nothing was clicked since: the game has the
    // keyboard. The pointer goes over the chat's message list, not a field.
    try shell.moveOverChat();
    try expect(!shell.scene.preview.hovered);
    try expect(!shell.scene.ctx.text_input_active);
    try shell.holdEscape();
    if (shell.session.screens.find("pause") == null) {
        std.debug.print("no pause screen: Esc with the pointer over the chat did not reach the playing game\n", .{});
        return error.PauseNotUp;
    }
    try shell.holdEscape();
    try expect(shell.session.screens.find("pause") == null);

    // A click on the chat is the person turning to the editor: the next Esc
    // is not the game's.
    const scale = shell.harness.scale;
    try shell.harness.clickAt(shell, 60 * scale, 120 * scale);
    try shell.holdEscape();
    try expect(shell.session.screens.find("pause") == null);
    try expectEqual(@as(usize, 1), shell.pauseEvents("screen_shown"));

    // A click on the picture hands it back, and it stays with the game when
    // the pointer leaves.
    const centre = shell.pictureCentre();
    try shell.harness.clickAt(shell, centre.x, centre.y);
    try shell.moveOverChat();
    try shell.holdEscape();
    try expect(shell.session.screens.find("pause") != null);
}

test "a game that locks the pointer gets it from a click on the picture; Esc gives it back and does not pause" {
    const opened = try openPlaying(1.75);
    defer close(opened);
    const shell = opened.shell;
    var probe: pointer_lock.Probe = .{};
    shell.scene.preview.lock_probe = &probe;
    shell.session.cursor_locked = true;
    try shell.hoverPicture();
    // Asking is not taking: the pointer stays the person's until they click.
    try expect(!probe.relative);
    try expect(!try shell.lockHintShown());

    const centre = shell.pictureCentre();
    try shell.harness.clickAt(shell, centre.x, centre.y);
    if (!probe.relative) {
        std.debug.print("a click on the playing picture did not lock the pointer the game asked for\n", .{});
        return error.NotLocked;
    }
    try expect(try shell.lockHintShown());

    // Locked, the motion is the game's wherever the pointer was left: over
    // the chat, here.
    try shell.moveOverChat();
    probe.motion = .{ 40, -20 };
    try shell.settle(1);
    try expect(shell.session.playerInput(1).?.axis("mousedx") > 0);
    try expect(shell.session.playerInput(1).?.axis("mousedy") < 0);

    // Esc gives it back, and that press is not also the game's: no pause.
    try shell.holdEscape();
    try expect(!probe.relative);
    try expect(shell.session.screens.find("pause") == null);
    try expect(!try shell.lockHintShown());
    // The next Esc is the game's again.
    try shell.holdEscape();
    try expect(shell.session.screens.find("pause") != null);
}

test "behaviour even_mouse_look: the preview of a game of 1.0.0 loses what the mouse moved in a picture without a step, as it did, and keeps it once that is on" {
    // 50 pictures of 4 pixels are 10 full deflections.
    const Case = struct { engine: ?[]const u8 = null, block: ?[]const u8 = null, wanted: f32 };
    for ([_]Case{
        .{ .wanted = 10 },
        .{ .engine = "\"1.0.0\"", .wanted = 4 },
        .{ .engine = "\"1.0.0\"", .block = "{\"even_mouse_look\":true}", .wanted = 10 },
    }) |case| {
        const opened = try openPlaying(1);
        defer close(opened);
        const shell = opened.shell;
        try shell.session.ops().setPlayState(.stopped);
        if (case.engine) |version| try shell.session.project.setManifestKey(allocator, "engine", version);
        if (case.block) |said| try shell.session.project.setManifestKey(allocator, behaviour.key, said);
        try shell.session.ops().setPlayState(.playing);
        try shell.settle(40);

        var probe: pointer_lock.Probe = .{};
        shell.scene.preview.lock_probe = &probe;
        shell.session.cursor_locked = true;
        try shell.hoverPicture();
        const centre = shell.pictureCentre();
        try shell.harness.clickAt(shell, centre.x, centre.y);
        try expect(probe.relative);

        // Two steps every five pictures, as on a screen of 150 pictures a second.
        shell.session.time_scale = 0.4;
        try shell.settle(5);
        var turned: f32 = 0;
        for (0..50) |_| {
            const before = shell.session.frame;
            probe.motion = .{ 4, 0 };
            try shell.frame();
            const steps: f32 = @floatFromInt(shell.session.frame - before);
            turned += shell.session.playerInput(1).?.axis("mousedx") * steps;
        }
        std.testing.expectApproxEqAbs(case.wanted, turned, 0.65) catch |err| {
            std.debug.print("engine {s}, {s}: {d:.2} deflections\n", .{ case.engine orelse "this one", case.block orelse "no block", turned });
            return err;
        };
    }
}

test "the pointer lock never starts in an unfocused window, and focus loss or Stop lets go" {
    const opened = try openPlaying(1);
    defer close(opened);
    const shell = opened.shell;
    var probe: pointer_lock.Probe = .{ .window_focused = false };
    shell.scene.preview.lock_probe = &probe;
    shell.session.cursor_locked = true;
    const centre = shell.pictureCentre();
    try shell.harness.clickAt(shell, centre.x, centre.y);
    try expect(!probe.relative);

    probe.window_focused = true;
    try shell.harness.clickAt(shell, centre.x, centre.y);
    try expect(probe.relative);
    probe.window_focused = false;
    try shell.settle(1);
    try expect(!probe.relative);

    probe.window_focused = true;
    try shell.harness.clickAt(shell, centre.x, centre.y);
    try expect(probe.relative);
    try shell.session.ops().setPlayState(.stopped);
    try shell.settle(2);
    try expect(!probe.relative);
}
